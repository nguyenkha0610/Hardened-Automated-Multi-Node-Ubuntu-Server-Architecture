#!/usr/bin/env bash
# backup.sh - Dump CSDL + nén web/app, gắn nhãn thời gian, retention, rsync sang VM2.
# Tác giả: TV4
set -euo pipefail
umask 077
export LOG_FILE="${LOG_FILE:-/var/log/webapp-tools.log}"

export SCRIPT_NAME="backup"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

RETENTION_DAYS=7
REMOTE="sysadmin@vm2-backup:/mnt/backup/"
SSH_PORT=2222
MIN_FREE_MB=500
WORKDIR=""

usage() {
    cat <<USAGE
Dùng: $0 [-r số_ngày] [-d thư_mục_backup] [-R user@host:/path/] [-p ssh_port] [-h]
  -r  Số ngày lưu giữ        (mặc định: $RETENTION_DAYS)
  -d  Thư mục backup cục bộ  (mặc định: $BACKUP_DIR)
  -R  Đích rsync trên VM2    (mặc định: $REMOTE)
  -p  Cổng SSH của VM2       (mặc định: $SSH_PORT)
  -h, --help  Trợ giúp
USAGE
}

[[ "${1:-}" == "--help" ]] && { usage; exit 0; }
while getopts ":r:d:R:p:h" opt; do
    case "$opt" in
        r) RETENTION_DAYS="$OPTARG" ;;
        d) BACKUP_DIR="$OPTARG" ;;
        R) REMOTE="$OPTARG" ;;
        p) SSH_PORT="$OPTARG" ;;
        h) usage; exit 0 ;;
        *) usage; exit 2 ;;
    esac
done

cleanup() { [[ -n "$WORKDIR" && -d "$WORKDIR" ]] && rm -rf "$WORKDIR"; return 0; }
fail() {
    on_err "$1" "$2"
    send_alert "[BACKUP FAILED] $(hostname)" "Backup lỗi tại dòng $2 (exit $1). Xem $LOG_FILE" || true
}
trap 'fail "$?" "$LINENO"' ERR
trap cleanup EXIT

# Nạp thông tin kết nối cơ sở dữ liệu
load_env

# Kiểm tra quyền thực thi
[[ "$EUID" -eq 0 ]] || die "Backup phải chạy bằng sudo hoặc root"

# Kiểm tra tham số retention
[[ "$RETENTION_DAYS" =~ ^[1-9][0-9]{0,2}$ ]] \
    || die "Retention phải là số nguyên từ 1 đến 999"

# Kiểm tra ổ backup cục bộ
mountpoint -q "$BACKUP_DIR" \
    || die "Ổ backup chưa được mount: $BACKUP_DIR"

# Kiểm tra thư mục ứng dụng
[[ -d "$APP_DIR" ]] \
    || die "Không tìm thấy thư mục ứng dụng: $APP_DIR"

# Kiểm tra dung lượng trống
free_mb="$(df -Pm "$BACKUP_DIR" | awk 'NR==2 {print $4}')"

[[ "$free_mb" -ge "$MIN_FREE_MB" ]] \
    || die "Ổ backup gần đầy: còn ${free_mb}MB"

# Ngăn hai tiến trình backup chạy đồng thời
exec 9>"$BACKUP_DIR/.backup.lock"
flock -n 9 || die "Một tiến trình backup khác đang chạy"

# Tạo nhãn thời gian và thư mục làm việc tạm
TS="$(date '+%Y%m%d_%H%M%S')"
WORKDIR="$(mktemp -d "$BACKUP_DIR/.backup-work.XXXXXX")"

ARCHIVE="$BACKUP_DIR/webapp_backup_${TS}.tar.gz"

[[ ! -e "$ARCHIVE" ]] \
    || die "File backup đã tồn tại: $ARCHIVE"

# Sao lưu PostgreSQL
log INFO "Dump CSDL $DB_NAME"

PGPASSWORD="$DB_PASSWORD" pg_dump \
    -h "$DB_HOST" \
    -p "${DB_PORT:-5432}" \
    -U "$DB_USER" \
    --clean \
    --if-exists \
    "$DB_NAME" > "$WORKDIR/db.sql"

[[ -s "$WORKDIR/db.sql" ]] \
    || die "File dump database bị trống"

# Nén database và mã nguồn ứng dụng
log INFO "Đang nén database và $APP_DIR"

tar -czf "$WORKDIR/archive.tar.gz" \
    -C "$WORKDIR" db.sql \
    -C / "${APP_DIR#/}"

# Kiểm tra file nén
gzip -t "$WORKDIR/archive.tar.gz"

# Chỉ công bố file backup khi đã nén thành công
mv "$WORKDIR/archive.tar.gz" "$ARCHIVE"
chmod 600 "$ARCHIVE"

log INFO "Đã tạo backup: $ARCHIVE"
log INFO "Dung lượng: $(du -h "$ARCHIVE" | cut -f1)"

# Kiểm tra ổ đĩa trên VM2
[[ "${REMOTE#*:}" == "/mnt/backup/" ]] \
    || die "Đích backup phải là /mnt/backup/"

log INFO "Kiểm tra ổ backup trên VM2"

ssh -p "$SSH_PORT" \
    -o BatchMode=yes \
    -o ConnectTimeout=10 \
    "${REMOTE%%:*}" \
    'mountpoint -q /mnt/backup && test -w /mnt/backup' \
    || die "VM2 không sẵn sàng nhận backup"

# Đồng bộ file backup vừa tạo sang VM2
log INFO "Đồng bộ backup sang $REMOTE"

rsync -avz \
    --no-owner \
    --no-group \
    --chmod=F600 \
    -e "ssh -p $SSH_PORT -o BatchMode=yes -o ConnectTimeout=10" \
    "$ARCHIVE" "$REMOTE"


# Xóa backup cục bộ quá hạn
log INFO "Retention: $RETENTION_DAYS ngày"

find "$BACKUP_DIR" \
    -maxdepth 1 \
    -type f \
    -name 'webapp_backup_*.tar.gz' \
    -mmin "+$((RETENTION_DAYS * 1440 - 1))" \
    -delete -print |
while IFS= read -r old_backup; do
    log INFO "Đã xóa backup cũ: $old_backup"
done

log INFO "Backup HOÀN TẤT"
