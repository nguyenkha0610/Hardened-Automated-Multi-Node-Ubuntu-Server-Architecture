#!/usr/bin/env bash
# restore.sh - Khôi phục PostgreSQL và ứng dụng web.
# Tác giả: TV4

set -euo pipefail
umask 077

export LOG_FILE="${LOG_FILE:-/var/log/webapp-tools.log}"
export SCRIPT_NAME="restore"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

FILE=""
ASSUME_YES=0
WORKDIR=""

usage() {
    cat <<USAGE
Dùng: $0 [-f file.tar.gz] [-y] [-h]
  -f  File backup cần khôi phục
      Mặc định: bản mới nhất trong $BACKUP_DIR
  -y  Không hỏi xác nhận
  -h, --help  Trợ giúp
USAGE
}

[[ "${1:-}" == "--help" ]] && { usage; exit 0; }

while getopts ":f:yh" opt; do
    case "$opt" in
        f) FILE="$OPTARG" ;;
        y) ASSUME_YES=1 ;;
        h) usage; exit 0 ;;
        *) usage; exit 2 ;;
    esac
done

cleanup() {
    if [[ -n "$WORKDIR" && -d "$WORKDIR" ]]; then
        rm -rf -- "$WORKDIR"
    fi
    return 0
}

trap 'on_err "$?" "$LINENO"' ERR
trap cleanup EXIT

# Kiểm tra quyền thực thi
[[ "$EUID" -eq 0 ]] || {
    echo "Restore phải chạy bằng sudo hoặc root" >&2
    exit 1
}

# Nạp thông tin kết nối CSDL
load_env

# Kiểm tra ổ đĩa backup
mountpoint -q "$BACKUP_DIR" \
    || die "Ổ backup chưa được mount: $BACKUP_DIR"

# Giới hạn thư mục khôi phục đúng theo đồ án
[[ "$APP_DIR" == "/opt/webapp" ]] \
    || die "APP_DIR không hợp lệ: $APP_DIR"

[[ -d "$APP_DIR" && ! -L "$APP_DIR" ]] \
    || die "Thư mục ứng dụng không hợp lệ"

# Tìm file backup mới nhất nếu không có tham số -f
if [[ -z "$FILE" ]]; then
    FILE="$(find "$BACKUP_DIR" \
        -maxdepth 1 \
        -type f \
        -name 'webapp_backup_*.tar.gz' |
        sort | tail -n 1)"
fi

[[ -n "$FILE" && -f "$FILE" ]] \
    || die "Không tìm thấy file backup"

log INFO "File backup: $FILE"

# Kiểm tra tính toàn vẹn file nén
gzip -t "$FILE" \
    || die "File backup bị lỗi hoặc không hợp lệ"

log INFO "Kiểm tra file nén thành công"

# Xác nhận trước khi ghi đè dữ liệu
if [[ "$ASSUME_YES" -ne 1 ]]; then
    echo "CẢNH BÁO: Restore sẽ thay thế dữ liệu hiện tại."
    read -r -p "Khôi phục từ $FILE ? [y/N]: " ans

    if [[ ! "$ans" =~ ^[yY]$ ]]; then
        log INFO "Đã hủy restore"
        exit 0
    fi
fi

# Ngăn backup và restore chạy đồng thời
exec 9>"$BACKUP_DIR/.backup.lock"
flock -n 9 \
    || die "Backup hoặc restore khác đang chạy"

# Giải nén vào thư mục tạm
WORKDIR="$(mktemp -d)"

log INFO "Đang giải nén file backup"

tar -xzf "$FILE" -C "$WORKDIR"

# Kiểm tra đầy đủ dữ liệu cần khôi phục
[[ -s "$WORKDIR/db.sql" ]] \
    || die "Backup không có db.sql hợp lệ"

RESTORE_APP="$WORKDIR/${APP_DIR#/}"

[[ -d "$RESTORE_APP" ]] \
    || die "Backup không chứa thư mục ứng dụng"

[[ -f "$RESTORE_APP/app.py" ]] \
    || die "Backup thiếu file app.py"

[[ -x "$RESTORE_APP/venv/bin/gunicorn" ]] \
    || die "Backup thiếu Gunicorn có quyền thực thi"

# Dừng ứng dụng để tránh ghi dữ liệu khi restore
log INFO "Đang dừng webapp"

systemctl stop webapp

# Khôi phục PostgreSQL
log INFO "Khôi phục CSDL $DB_NAME"

PGPASSWORD="$DB_PASSWORD" psql \
    -X \
    -h "$DB_HOST" \
    -p "${DB_PORT:-5432}" \
    -U "$DB_USER" \
    -d "$DB_NAME" \
    --single-transaction \
    -v ON_ERROR_STOP=1 \
    -q \
    -f "$WORKDIR/db.sql"

log INFO "Khôi phục CSDL thành công"

# Khôi phục file ứng dụng
log INFO "Khôi phục file web/app vào $APP_DIR"

rsync -a --delete \
    "$RESTORE_APP/" "$APP_DIR/"

log INFO "Khôi phục file ứng dụng thành công"

# Khởi động lại ứng dụng
log INFO "Khởi động lại webapp"

systemctl start webapp
systemctl is-active --quiet webapp

# Kiểm tra Health API
log INFO "Kiểm tra Health API"

curl -fsS \
    --retry 5 \
    --retry-connrefused \
    --retry-delay 2 \
    --max-time 10 \
    http://127.0.0.1:8000/health >/dev/null

log INFO "Health API hoạt động bình thường"

log INFO "Restore HOÀN TẤT từ $(basename "$FILE")"
