#!/usr/bin/env bash
# deploy.sh - Triển khai cấu hình Nginx (2 vhost + default) và mã nguồn ứng dụng,
#             kiểm tra cấu hình, reload an toàn, tự rollback khi lỗi.
# Tác giả: TV2
#
# Luồng: preflight -> backup (xác minh) -> áp nginx -> áp app -> nginx -t -> reload
#        -> smoke test HTTP/HTTPS -> restart app -> /health -> dọn backup cũ.
# Rollback chỉ chạy khi ĐÃ bắt đầu thay đổi VÀ có backup hợp lệ.
# Phạm vi: /etc/nginx, /var/www/status, $APP_DIR (trừ venv/). Không tạo/sửa
# webapp.service, venv, CSDL hay /etc/webapp/app.env (thuộc TV1/TV3).
set -euo pipefail

export SCRIPT_NAME="deploy"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
# shellcheck source-path=SCRIPTDIR source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

SRC="$REPO_DIR/app"
NGINX_SRC="$REPO_DIR/configs/vm1/nginx"
OWNER="webapp:webapp"
SERVICE="webapp"
HEALTH_URL="http://127.0.0.1:8000/health"
NGINX_ONLY=0
SKIP_HEALTH=0
KEEP_BACKUPS=5
BACKUP_ROOT="${DEPLOY_BACKUP_ROOT:-/var/backups/webapp-deploy}"
NGINX_ETC="/etc/nginx"
STATUS_ROOT="/var/www/status"
SITES=(00-default.conf webapp.conf status.conf)
LOCK_FILE="/run/lock/webapp-deploy.lock"

usage() {
    cat <<USAGE
Dùng: sudo $0 [-n] [-H] [-s nguồn_app] [-c nguồn_nginx] [-t đích_app] [-o owner:group]
              [-S service] [-u health_url] [-b thư_mục_backup] [-k số_bản] [-h]
  -n  Chỉ triển khai Nginx (vhost + trang status), không đụng ứng dụng
  -H  Bỏ qua kiểm tra health endpoint (khi CSDL/app chưa sẵn sàng)
  -s  Mã nguồn app          (mặc định: $SRC)
  -c  Cấu hình nginx nguồn  (mặc định: $NGINX_SRC)
  -t  Thư mục chạy app      (mặc định: $APP_DIR)
  -o  Chủ sở hữu app        (mặc định: $OWNER)
  -S  Service systemd app   (mặc định: $SERVICE)
  -u  Health URL            (mặc định: $HEALTH_URL)
  -b  Nơi lưu backup        (mặc định: $BACKUP_ROOT)
  -k  Số bản backup giữ lại (mặc định: $KEEP_BACKUPS)
  -h, --help  Trợ giúp
Mã thoát: 0 thành công | 1 lỗi, đã rollback hoặc chưa thay đổi gì | 2 sai tham số
          | 3 lỗi VÀ rollback không hoàn tất (cần xử lý tay, xem log)
USAGE
}

[[ "${1:-}" == "--help" ]] && { usage; exit 0; }
while getopts ":nHs:c:t:o:S:u:b:k:h" opt; do
    case "$opt" in
        n) NGINX_ONLY=1 ;;
        H) SKIP_HEALTH=1 ;;
        s) SRC="$OPTARG" ;;
        c) NGINX_SRC="$OPTARG" ;;
        t) APP_DIR="$OPTARG" ;;
        o) OWNER="$OPTARG" ;;
        S) SERVICE="$OPTARG" ;;
        u) HEALTH_URL="$OPTARG" ;;
        b) BACKUP_ROOT="$OPTARG" ;;
        k) KEEP_BACKUPS="$OPTARG" ;;
        h) usage; exit 0 ;;
        *) usage; exit 2 ;;
    esac
done

# ---------------- Trạng thái dùng cho trap ----------------
STAGE="init"          # bước hiện tại, để log biết lỗi ở đâu
CHANGED=0             # 1 = đã bắt đầu sửa hệ thống
BACKUP_OK=0           # 1 = backup đã tạo và xác minh
DEPLOY_OK=0
BACKUP_DIR=""
APP_EXISTED=0
STATUS_EXISTED=0
NGINX_WAS_ACTIVE=0
SERVICE_WAS_ACTIVE=0

stage() { STAGE="$1"; log INFO "== [$STAGE] ${2:-}"; }

# PID các worker hiện tại của Nginx master (rỗng nếu Nginx không chạy)
nginx_workers() {
    local m
    m="$(cat /run/nginx.pid 2>/dev/null)" || return 0
    pgrep -P "$m" | sort || true
}
# systemctl reload chỉ GỬI tín hiệu rồi trả về ngay. Nginx tạo worker mới TRƯỚC, rồi mới
# bảo worker cũ dừng nhận kết nối; trong khoảng đó worker cũ (cấu hình cũ) vẫn trả lời.
# Chỉ coi là xong khi: đã có worker mới VÀ mọi worker cũ đã thoát hoặc đã chuyển sang
# "worker process is shutting down" (đã đóng socket lắng nghe).
reload_nginx() {
    local before p old_busy
    before="$(nginx_workers)"
    systemctl reload nginx || return 1
    for _ in $(seq 1 40); do
        old_busy=0
        for p in $before; do
            if [[ -r "/proc/$p/cmdline" ]] && ! tr '\0' ' ' < "/proc/$p/cmdline" | grep -q 'shutting down'; then
                old_busy=1; break
            fi
        done
        if [[ $old_busy -eq 0 ]] && comm -13 <(echo "$before") <(nginx_workers) | grep -q .; then
            return 0
        fi
        sleep 0.25
    done
    log WARN "Worker cũ chưa dừng nhận kết nối sau 10s kể từ reload"
    return 1
}

# ---------------- Rollback ----------------
restore_nginx() {
    local stage_dir
    stage_dir="$(mktemp -d "$(dirname "$NGINX_ETC")/.nginx-restore.XXXXXX")" || return 1
    tar -xpf "$BACKUP_DIR/nginx-etc.tar" -C "$stage_dir" || return 1
    [[ -d "$stage_dir/$(basename "$NGINX_ETC")" ]] || return 1
    mv -- "$NGINX_ETC" "$BACKUP_DIR/failed-nginx-etc" || return 1
    mv -- "$stage_dir/$(basename "$NGINX_ETC")" "$NGINX_ETC" || return 1
    rmdir -- "$stage_dir" 2>/dev/null || true
    log WARN "Đã khôi phục $NGINX_ETC (bản lỗi giữ ở $BACKUP_DIR/failed-nginx-etc)"

    if [[ -d "$STATUS_ROOT" ]]; then
        mv -- "$STATUS_ROOT" "$BACKUP_DIR/failed-status-www" || return 1
    fi
    if [[ $STATUS_EXISTED -eq 1 ]]; then
        mkdir -p "$(dirname "$STATUS_ROOT")"
        tar -xpf "$BACKUP_DIR/status-www.tar" -C "$(dirname "$STATUS_ROOT")" || return 1
        log WARN "Đã khôi phục $STATUS_ROOT"
    else
        log WARN "$STATUS_ROOT không có trước deploy - đã dời bản mới ra $BACKUP_DIR/failed-status-www"
    fi
}

restore_app() {
    local tmp
    if [[ -d "$APP_DIR" ]]; then
        mkdir -p "$BACKUP_DIR/failed-app"
        # Dời các file đã deploy ra chỗ khác, giữ nguyên venv/
        find "$APP_DIR" -mindepth 1 -maxdepth 1 ! -name venv -exec mv -t "$BACKUP_DIR/failed-app" -- {} + || return 1
    fi
    if [[ $APP_EXISTED -eq 1 ]]; then
        tmp="$(mktemp -d "$BACKUP_DIR/app-restore.XXXXXX")" || return 1
        tar -xpf "$BACKUP_DIR/app.tar" -C "$tmp" || return 1
        cp -a -- "$tmp/app/." "$APP_DIR/" || return 1
        rm -rf -- "$tmp"
        log WARN "Đã khôi phục mã nguồn $APP_DIR (venv/ không bị đụng tới)"
    else
        rmdir -- "$APP_DIR" 2>/dev/null || true
        log WARN "Deploy lần đầu: $APP_DIR không có trước đó - bản mới đã dời ra $BACKUP_DIR/failed-app"
    fi
}

rollback() {
    local ok=1
    set +e
    trap - ERR   # rollback là best-effort: tự kiểm tra từng bước, không để ERR trap ghi lỗi giả
    log WARN "ROLLBACK bắt đầu (lỗi ở bước: $STAGE, backup: $BACKUP_DIR)"

    restore_nginx || { ok=0; log ERROR "Khôi phục cấu hình Nginx THẤT BẠI"; }
    if nginx -t >/dev/null 2>&1; then
        if [[ $NGINX_WAS_ACTIVE -eq 1 ]]; then
            if reload_nginx || systemctl restart nginx; then
                log WARN "Nginx đã nạp lại cấu hình cũ"
            else
                ok=0; log ERROR "Không reload/restart được Nginx sau rollback"
            fi
        else
            log WARN "Nginx không chạy trước deploy - giữ nguyên trạng thái dừng"
        fi
    else
        ok=0; log ERROR "Cấu hình sau khôi phục KHÔNG qua nginx -t - KHÔNG reload"
    fi

    if [[ $NGINX_ONLY -eq 0 ]]; then
        restore_app || { ok=0; log ERROR "Khôi phục ứng dụng THẤT BẠI"; }
        if [[ $SERVICE_WAS_ACTIVE -eq 1 ]]; then
            systemctl restart "$SERVICE"
            sleep 2
            if systemctl is-active --quiet "$SERVICE"; then
                log WARN "Service $SERVICE chạy lại với bản cũ"
            else
                ok=0; log ERROR "Service $SERVICE KHÔNG active sau rollback (xem journalctl -u $SERVICE)"
            fi
        elif systemctl is-active --quiet "$SERVICE"; then
            systemctl stop "$SERVICE" && log WARN "Service $SERVICE không chạy trước deploy - đã dừng lại"
        fi
    fi

    if [[ $ok -eq 1 ]]; then
        log WARN "ROLLBACK hoàn tất - hệ thống về trạng thái trước deploy"
        return 0
    fi
    log ERROR "ROLLBACK KHÔNG HOÀN TẤT - xử lý tay với backup $BACKUP_DIR"
    return 1
}

on_exit() {
    local rc=$?
    [[ $DEPLOY_OK -eq 1 ]] && return 0
    if [[ $CHANGED -eq 0 ]]; then
        log ERROR "Deploy dừng ở bước [$STAGE] TRƯỚC khi thay đổi hệ thống - không cần rollback"
        exit "$rc"
    fi
    if [[ $BACKUP_OK -ne 1 ]]; then
        log ERROR "Đã thay đổi nhưng KHÔNG có backup hợp lệ - không thể rollback tự động"
        exit 3
    fi
    if rollback; then exit 1; else exit 3; fi
}

trap 'on_err "$?" "$LINENO"' ERR
trap on_exit EXIT
trap 'log ERROR "Bị ngắt (signal)"; exit 130' INT TERM

# ---------------- 1. Preflight (chưa thay đổi gì) ----------------
stage preflight "kiểm tra quyền, phụ thuộc, nguồn"
[[ $EUID -eq 0 ]] || die "Cần chạy bằng sudo"
[[ "$KEEP_BACKUPS" =~ ^[0-9]+$ && "$KEEP_BACKUPS" -ge 1 ]] || die "-k phải là số nguyên >= 1"
for cmd in nginx systemctl tar rsync curl flock find; do
    command -v "$cmd" >/dev/null 2>&1 || die "Thiếu lệnh: $cmd"
done
[[ -d "$NGINX_ETC/sites-available" && -d "$NGINX_ETC/sites-enabled" ]] || die "Không thấy $NGINX_ETC/sites-*"
for f in "${SITES[@]}" snippets/self-signed.conf www/status/index.html; do
    [[ -f "$NGINX_SRC/$f" ]] || die "Thiếu file nguồn: $NGINX_SRC/$f"
done
if [[ $NGINX_ONLY -eq 0 ]]; then
    [[ -f "$SRC/app.py" ]] || die "Không thấy mã nguồn app: $SRC/app.py"
    [[ "$APP_DIR" == /* && "$APP_DIR" != "/" ]] || die "APP_DIR phải là đường dẫn tuyệt đối khác /: $APP_DIR"
    id -u "${OWNER%%:*}" >/dev/null 2>&1 || die "User ${OWNER%%:*} chưa tồn tại (TV1/TV3 tạo)"
    systemctl cat "$SERVICE" >/dev/null 2>&1 || die "Chưa có unit $SERVICE (TV3 cài webapp.service)"
    [[ -x "$APP_DIR/venv/bin/gunicorn" ]] || log WARN "Chưa có $APP_DIR/venv/bin/gunicorn - service có thể không chạy"
fi

exec 9>"$LOCK_FILE"
flock -n 9 || die "Đang có một deploy khác chạy (khóa $LOCK_FILE)"

systemctl is-active --quiet nginx && NGINX_WAS_ACTIVE=1
if [[ $NGINX_ONLY -eq 0 ]] && systemctl is-active --quiet "$SERVICE"; then SERVICE_WAS_ACTIVE=1; fi
[[ -d "$STATUS_ROOT" ]] && STATUS_EXISTED=1
[[ -d "$APP_DIR" ]] && APP_EXISTED=1
log INFO "Trạng thái trước deploy: nginx_active=$NGINX_WAS_ACTIVE service_active=$SERVICE_WAS_ACTIVE app_dir=$APP_EXISTED status_dir=$STATUS_EXISTED"

# ---------------- 2. Backup (chưa thay đổi gì) ----------------
stage backup "lưu cấu hình hiện tại"
install -d -m 700 "$BACKUP_ROOT"
BACKUP_DIR="$(mktemp -d "$BACKUP_ROOT/$(date '+%Y%m%d_%H%M%S').XXXX")"
chmod 700 "$BACKUP_DIR"
tar -cpf "$BACKUP_DIR/nginx-etc.tar" -C "$(dirname "$NGINX_ETC")" "$(basename "$NGINX_ETC")"
if [[ $STATUS_EXISTED -eq 1 ]]; then
    tar -cpf "$BACKUP_DIR/status-www.tar" -C "$(dirname "$STATUS_ROOT")" "$(basename "$STATUS_ROOT")"
fi
if [[ $NGINX_ONLY -eq 0 && $APP_EXISTED -eq 1 ]]; then
    # Lưu dưới tên app/ để khôi phục độc lập với tên thư mục đích
    tar -cpf "$BACKUP_DIR/app.tar" --exclude='./venv' --transform 's,^\.,app,' -C "$APP_DIR" .
fi
# Xác minh backup đọc được
tar -tf "$BACKUP_DIR/nginx-etc.tar" >/dev/null
[[ $STATUS_EXISTED -eq 0 ]] || tar -tf "$BACKUP_DIR/status-www.tar" >/dev/null
[[ $NGINX_ONLY -eq 1 || $APP_EXISTED -eq 0 ]] || tar -tf "$BACKUP_DIR/app.tar" >/dev/null
{
    echo "created=$(date '+%F %T')"
    echo "source_rev=$(git -C "$REPO_DIR" rev-parse --short HEAD 2>/dev/null || echo unknown)"
    echo "nginx_only=$NGINX_ONLY app_existed=$APP_EXISTED status_existed=$STATUS_EXISTED"
} > "$BACKUP_DIR/MANIFEST"
BACKUP_OK=1
log INFO "Backup hợp lệ: $BACKUP_DIR"

# ---------------- 3. Áp cấu hình Nginx ----------------
stage apply-nginx "cài vhost, snippet, trang status"
CHANGED=1
install -d -m 755 "$NGINX_ETC/snippets"
install -m 644 "$NGINX_SRC/snippets/self-signed.conf" "$NGINX_ETC/snippets/self-signed.conf"
for site in "${SITES[@]}"; do
    install -m 644 "$NGINX_SRC/$site" "$NGINX_ETC/sites-available/$site"
    ln -sfn "$NGINX_ETC/sites-available/$site" "$NGINX_ETC/sites-enabled/$site"
done
if [[ -e "$NGINX_ETC/sites-enabled/default" || -L "$NGINX_ETC/sites-enabled/default" ]]; then
    rm -f -- "$NGINX_ETC/sites-enabled/default"
    log INFO "Đã tắt site default của Ubuntu (00-default.conf thay thế)"
fi
install -d -m 755 "$STATUS_ROOT"
rsync -a --delete --chmod=D755,F644 "$NGINX_SRC/www/status/" "$STATUS_ROOT/"
chown -R root:root "$STATUS_ROOT"

# ---------------- 4. Áp mã nguồn ứng dụng ----------------
if [[ $NGINX_ONLY -eq 0 ]]; then
    stage apply-app "copy mã nguồn, phân quyền"
    install -d -m 750 "$APP_DIR"
    rsync -a --delete --exclude 'venv/' --exclude '.env*' --exclude '__pycache__/' "$SRC/" "$APP_DIR/"
    # Phân quyền mọi thứ TRỪ venv/ (giữ nguyên quyền thực thi của gunicorn)
    find "$APP_DIR" -path "$APP_DIR/venv" -prune -o -exec chown "$OWNER" {} +
    find "$APP_DIR" -path "$APP_DIR/venv" -prune -o -type d -exec chmod 750 {} +
    find "$APP_DIR" -path "$APP_DIR/venv" -prune -o -type f -exec chmod 640 {} +
    log INFO "Đã copy mã nguồn vào $APP_DIR (owner $OWNER, thư mục 750, file 640, bỏ qua venv/)"
fi

# ---------------- 5. Kiểm tra cấu hình + reload an toàn ----------------
stage nginx-test "nginx -t"
if ! test_out="$(nginx -t 2>&1)"; then
    while IFS= read -r l; do log ERROR "nginx -t: $l"; done <<< "$test_out"
    die "nginx -t thất bại - cấu hình mới không hợp lệ"
fi
while IFS= read -r l; do log INFO "nginx -t: $l"; done <<< "$test_out"

stage nginx-reload "reload Nginx"
reload_nginx || die "reload nginx thất bại (nginx có đang chạy không?)"
systemctl is-active --quiet nginx || die "Nginx không active sau reload"

stage smoke-test "kiểm tra 2 vhost qua 127.0.0.1"
check_code() { # $1=url $2=host $3=mã mong đợi
    local port code
    port=$([[ "$1" == https* ]] && echo 443 || echo 80)
    code="$(curl -sk -o /dev/null -w '%{http_code}' --max-time 5 --resolve "$2:$port:127.0.0.1" "$1" || true)"
    [[ "$code" == "$3" ]] || die "$1 trả $code, mong đợi $3"
    log INFO "OK $1 -> $code"
}
check_code "http://lab.local/" lab.local 301
check_code "http://status.lab.local/" status.lab.local 301
check_code "https://status.lab.local/" status.lab.local 200

# ---------------- 6. Khởi động lại app + health ----------------
if [[ $NGINX_ONLY -eq 0 ]]; then
    stage app-restart "restart $SERVICE"
    systemctl restart "$SERVICE" || die "Không restart được $SERVICE"
    sleep 2
    systemctl is-active --quiet "$SERVICE" || die "Service $SERVICE không active sau deploy"

    if [[ $SKIP_HEALTH -eq 0 ]]; then
        stage health "$HEALTH_URL"
        ok=0
        for _ in 1 2 3 4 5 6 7 8 9 10; do
            if curl -fsS --max-time 3 "$HEALTH_URL" >/dev/null 2>&1; then ok=1; break; fi
            sleep 1
        done
        [[ $ok -eq 1 ]] || die "Health $HEALTH_URL không trả 200 sau 10 lần thử"
        log INFO "Health OK"
        check_code "https://lab.local/health" lab.local 200   # đầu-cuối qua reverse proxy
    else
        log WARN "Bỏ qua health check theo -H"
    fi
fi

# ---------------- 7. Hoàn tất ----------------
DEPLOY_OK=1
stage finish "dọn backup cũ (giữ $KEEP_BACKUPS bản)"
mapfile -t old < <(find "$BACKUP_ROOT" -mindepth 1 -maxdepth 1 -type d -name '20[0-9][0-9]*' | sort -r | tail -n +"$((KEEP_BACKUPS + 1))")
for d in "${old[@]}"; do
    rm -rf -- "$d"
    log INFO "Đã xóa backup cũ: $d"
done
log INFO "Deploy THÀNH CÔNG (backup của lần này: $BACKUP_DIR)"
