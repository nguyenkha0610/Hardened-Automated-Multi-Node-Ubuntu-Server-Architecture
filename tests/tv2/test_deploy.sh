#!/usr/bin/env bash
# tests/tv2/test_deploy.sh - Kiểm thử scripts/deploy.sh: deploy thành công, các nhánh lỗi, rollback (TV2).
# CHỈ chạy trên VM lab của TV2 (thay đổi /etc/nginx, /var/www/status, /opt/webapp).
# Dùng: sudo bash tests/tv2/test_deploy.sh [--nginx-only]
#   --nginx-only  chỉ chạy kịch bản -n (khi chưa có ứng dụng/CSDL của TV3)
# Kịch bản app cần: user webapp, /opt/webapp/venv, webapp.service, PostgreSQL đang chạy.
# shellcheck disable=SC2015  # ok()/ko() luôn trả 0 nên mẫu "A && ok || ko" an toàn
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
DEPLOY="$ROOT/scripts/deploy.sh"
NGINX_SRC="$ROOT/configs/vm1/nginx"
APP_SRC="$ROOT/app"
BROOT="/var/backups/webapp-deploy"
ONLY_NGINX=0; [[ "${1:-}" == "--nginx-only" ]] && ONLY_NGINX=1
[[ $EUID -eq 0 ]] || { echo "Cần sudo"; exit 2; }
W="$(mktemp -d)"; trap 'rm -rf -- "$W"' EXIT
PASS=0; FAIL=0
ok() { echo "PASS: $*"; PASS=$((PASS + 1)); }
ko() { echo "FAIL: $*"; FAIL=$((FAIL + 1)); }
section() { echo; echo "=== $*"; }

# Dấu vân tay nội dung (đường dẫn, quyền, symlink, sha256) - không phụ thuộc mtime
fp() {
    local d
    for d in "$@"; do
        [[ -e "$d" ]] || { echo "ABSENT $d"; continue; }
        # bỏ venv/ (không thuộc deploy) và __pycache__/ (Python sinh lúc chạy)
        (cd "$d" && find . \( -path ./venv -o -name __pycache__ \) -prune -o -printf '%P|%y|%m|%u:%g|%l\n' | sort
         find . \( -path ./venv -o -name __pycache__ \) -prune -o -type f -print0 | sort -z | xargs -0 -r sha256sum)
    done | sha256sum | cut -c1-16
}
code() { local p=80; [[ "$1" == https ]] && p=443
         curl -sk -o /dev/null -w '%{http_code}' --max-time 5 --resolve "$2:$p:127.0.0.1" "$1://$2$3"; }
run_deploy() { bash "$DEPLOY" "$@" > "$W/out.txt" 2>&1; local rc=$?; tail -n 4 "$W/out.txt" | sed 's/^/    | /'; return $rc; }
nbackups() { find "$BROOT" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | wc -l; }
broken_nginx_src() { rm -rf "$W/ng"; cp -a "$NGINX_SRC" "$W/ng"; }

# ---------------------------------------------------------------- Nginx (-n)
section "1. Deploy Nginx thành công (-n)"
run_deploy -n; rc=$?
[[ $rc -eq 0 ]] && ok "deploy -n exit 0" || ko "deploy -n exit $rc"
[[ "$(code http lab.local /)" == 301 && "$(code https status.lab.local /)" == 200 ]] && ok "301 + status 200 sau deploy" || ko "vhost sai sau deploy"
[[ ! -e /etc/nginx/sites-enabled/default ]] && ok "site default đã tắt" || ko "site default còn bật"
GOOD_FP="$(fp /etc/nginx /var/www/status)"

section "2. Chạy lại lần 2 (idempotent)"
run_deploy -n; rc=$?
[[ $rc -eq 0 && "$(fp /etc/nginx /var/www/status)" == "$GOOD_FP" ]] && ok "deploy lặp lại không đổi nội dung" || ko "deploy lặp lại rc=$rc hoặc nội dung đổi"

section "3. Config Nginx sai cú pháp -> nginx -t fail -> rollback"
broken_nginx_src; echo "this_is_not_a_directive on;" >> "$W/ng/webapp.conf"
run_deploy -n -c "$W/ng"; rc=$?
[[ $rc -eq 1 ]] && ok "exit 1" || ko "exit $rc (mong đợi 1)"
grep -q "nginx -t thất bại" "$W/out.txt" && ok "phát hiện ở bước nginx -t" || ko "không thấy lỗi nginx -t"
grep -q "ROLLBACK hoàn tất" "$W/out.txt" && ok "rollback hoàn tất" || ko "rollback không hoàn tất"
[[ "$(fp /etc/nginx /var/www/status)" == "$GOOD_FP" ]] && ok "cấu hình trở về đúng bản trước" || ko "cấu hình khác bản trước"
systemctl is-active --quiet nginx && [[ "$(code https status.lab.local /)" == 200 ]] && ok "Nginx vẫn phục vụ bình thường" || ko "Nginx hỏng sau rollback"

section "4. Config qua nginx -t nhưng sai hành vi -> smoke test fail -> rollback"
broken_nginx_src; sed -i 's#root /var/www/status;#root /var/www/khong-ton-tai;#' "$W/ng/status.conf"
run_deploy -n -c "$W/ng"; rc=$?
[[ $rc -eq 1 ]] && ok "exit 1" || ko "exit $rc"
grep -q "status.lab.local/ trả 404" "$W/out.txt" && ok "smoke test bắt được 404" || ko "smoke test không bắt được"
[[ "$(fp /etc/nginx /var/www/status)" == "$GOOD_FP" ]] && ok "cấu hình trở về đúng bản trước" || ko "cấu hình khác bản trước"
[[ "$(code https status.lab.local /)" == 200 ]] && ok "status lại 200 sau rollback" || ko "status không 200"

section "5. Reload thất bại (Nginx đang dừng) -> rollback, giữ trạng thái dừng"
systemctl stop nginx
broken_nginx_src; echo "# thay đổi vô hại" >> "$W/ng/status.conf"
run_deploy -n -c "$W/ng"; rc=$?
[[ $rc -eq 1 ]] && ok "exit 1" || ko "exit $rc"
grep -q "reload nginx thất bại" "$W/out.txt" && ok "phát hiện ở bước reload" || ko "không thấy lỗi reload"
[[ "$(fp /etc/nginx /var/www/status)" == "$GOOD_FP" ]] && ok "cấu hình trở về đúng bản trước" || ko "cấu hình khác bản trước"
systemctl is-active --quiet nginx && ko "Nginx bị bật dù trước đó đang dừng" || ok "Nginx giữ trạng thái dừng như trước deploy"
systemctl start nginx && ok "khởi động lại Nginx cho các test sau" || ko "không start được Nginx"

section "6. Lỗi trước khi thay đổi (thiếu file nguồn) -> không rollback, không tạo backup"
before="$(nbackups)"
broken_nginx_src; rm -f "$W/ng/status.conf"
run_deploy -n -c "$W/ng"; rc=$?
[[ $rc -eq 1 ]] && ok "exit 1" || ko "exit $rc"
grep -q "TRƯỚC khi thay đổi" "$W/out.txt" && ok "báo dừng trước khi thay đổi" || ko "thông báo sai"
grep -q "ROLLBACK" "$W/out.txt" && ko "không được rollback" || ok "không chạy rollback"
[[ "$(nbackups)" -eq "$before" ]] && ok "không tạo backup thừa" || ko "có backup mới"

section "7. Đang có deploy khác (flock) -> từ chối"
( flock 9; sleep 4 ) 9>/run/lock/webapp-deploy.lock &
sleep 0.5
run_deploy -n; rc=$?
wait
[[ $rc -eq 1 ]] && grep -q "Đang có một deploy khác" "$W/out.txt" && ok "từ chối chạy chồng" || ko "không chặn chạy chồng (rc=$rc)"

section "8. Không có quyền root"
if su -s /bin/bash nobody -c "bash '$DEPLOY' -n" >/dev/null 2>&1; then ko "user thường deploy được"; else ok "user thường bị từ chối"; fi

if [[ $ONLY_NGINX -eq 1 ]]; then
    echo; echo "TỔNG (nginx-only): PASS=$PASS FAIL=$FAIL"; [[ $FAIL -eq 0 ]]; exit
fi

# ---------------------------------------------------------------- Ứng dụng
section "9. Deploy đầy đủ (nginx + app) thành công"
run_deploy; rc=$?
[[ $rc -eq 0 ]] && ok "deploy đầy đủ exit 0" || ko "deploy đầy đủ exit $rc"
[[ -x /opt/webapp/venv/bin/gunicorn ]] && ok "gunicorn vẫn có quyền thực thi" || ko "gunicorn mất quyền thực thi"
[[ "$(stat -c '%a %U:%G' /opt/webapp/app.py)" == "640 webapp:webapp" ]] && ok "app.py 640 webapp:webapp" || ko "app.py: $(stat -c '%a %U:%G' /opt/webapp/app.py)"
[[ "$(stat -c '%a' /opt/webapp)" == "750" ]] && ok "/opt/webapp 750" || ko "/opt/webapp $(stat -c '%a' /opt/webapp)"
[[ "$(code https lab.local /health)" == 200 ]] && ok "https://lab.local/health 200 qua proxy" || ko "health qua proxy lỗi"
GOOD_APP="$(fp /opt/webapp)"; GOOD_FP="$(fp /etc/nginx /var/www/status)"
venv_fp="$(find /opt/webapp/venv -printf '%P|%m\n' | sort | sha256sum | cut -c1-16)"

section "10. App lỗi cú pháp -> service không chạy/health lỗi -> rollback app"
rm -rf "$W/app"; cp -a "$APP_SRC" "$W/app"; echo "def broken(:" >> "$W/app/app.py"
run_deploy -s "$W/app"; rc=$?
[[ $rc -eq 1 ]] && ok "exit 1" || ko "exit $rc"
grep -q "ROLLBACK hoàn tất" "$W/out.txt" && ok "rollback hoàn tất" || ko "rollback không hoàn tất"
[[ "$(fp /opt/webapp)" == "$GOOD_APP" ]] && ok "mã nguồn app trở về bản trước" || ko "mã nguồn app khác bản trước"
[[ "$(find /opt/webapp/venv -printf '%P|%m\n' | sort | sha256sum | cut -c1-16)" == "$venv_fp" ]] && ok "venv không bị đụng tới" || ko "venv bị thay đổi"
systemctl is-active --quiet webapp && [[ "$(code https lab.local /health)" == 200 ]] && ok "service + health OK sau rollback" || ko "service/health lỗi sau rollback"

section "11. CSDL dừng -> /health 503 -> rollback"
# webapp.service (TV3) có Wants=postgresql.service: restart app sẽ tự bật lại CSDL.
# Để mô phỏng CSDL KHÔNG thể lên, mask tạm (runtime, mất khi reboot) unit cluster.
PG_UNIT="$(systemctl list-units --plain --no-legend 'postgresql@*' | awk '{print $1; exit}')"
systemctl mask --runtime --now "$PG_UNIT" >/dev/null 2>&1
echo "    (đã mask tạm $PG_UNIT: $(systemctl is-active "$PG_UNIT"))"
rm -rf "$W/app"; cp -a "$APP_SRC" "$W/app"; echo "# thay đổi vô hại" >> "$W/app/app.py"
run_deploy -s "$W/app"; rc=$?
[[ $rc -eq 1 ]] && grep -q "Health .* không trả 200" "$W/out.txt" && ok "health 503 -> deploy thất bại" || ko "health không chặn deploy (rc=$rc)"
[[ "$(fp /opt/webapp)" == "$GOOD_APP" ]] && ok "app trở về bản trước" || ko "app khác bản trước"
systemctl unmask --runtime "$PG_UNIT" >/dev/null 2>&1
systemctl start postgresql "$PG_UNIT"
sleep 2
[[ "$(code https lab.local /health)" == 200 ]] && ok "health 200 khi CSDL chạy lại" || ko "health vẫn lỗi"

section "12. Dữ liệu CSDL không bị ảnh hưởng bởi deploy/rollback"
n1="$(sudo -u postgres psql -tAc 'SELECT count(*) FROM notes' webappdb 2>/dev/null)"
curl -sk --resolve lab.local:443:127.0.0.1 -X POST https://lab.local/api/notes -H 'Content-Type: application/json' -d '{"content":"tv2 deploy test"}' >/dev/null
broken_nginx_src; echo "bad_directive;" >> "$W/ng/webapp.conf"
run_deploy -c "$W/ng" >/dev/null
n2="$(sudo -u postgres psql -tAc 'SELECT count(*) FROM notes' webappdb 2>/dev/null)"
[[ -n "$n1" && "$n2" -eq $((n1 + 1)) ]] && ok "số ghi chú $n1 -> $n2 (giữ nguyên sau rollback)" || ko "dữ liệu thay đổi bất thường ($n1 -> $n2)"

section "13. Deploy lần đầu (thư mục đích chưa có) + lỗi -> không để lại rác, không xóa dữ liệu"
rm -rf /opt/webapp-first
broken_nginx_src; echo "bad_directive;" >> "$W/ng/webapp.conf"
run_deploy -t /opt/webapp-first -c "$W/ng"; rc=$?
[[ $rc -eq 1 ]] && ok "exit 1" || ko "exit $rc"
[[ ! -e /opt/webapp-first ]] && ok "thư mục đích mới được thu hồi (không còn tồn tại)" || ko "còn /opt/webapp-first"
last="$(find "$BROOT" -mindepth 1 -maxdepth 1 -type d | sort | tail -n1)"
[[ -f "$last/failed-app/app.py" ]] && ok "bản deploy lỗi được dời vào backup, không xóa ($last/failed-app)" || ko "không thấy failed-app"

section "14. Giữ đúng số backup (-k 3)"
run_deploy -n -k 3 >/dev/null
[[ "$(nbackups)" -le 3 ]] && ok "còn $(nbackups) backup (<= 3)" || ko "còn $(nbackups) backup"

[[ "$(fp /etc/nginx /var/www/status)" == "$GOOD_FP" ]] && ok "trạng thái cuối = bản deploy tốt" || ko "trạng thái cuối khác bản tốt"
echo; echo "TỔNG: PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
