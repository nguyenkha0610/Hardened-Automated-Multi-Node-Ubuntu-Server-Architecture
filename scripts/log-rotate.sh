#!/usr/bin/env bash
# log-rotate.sh - Xoay vòng + nén 1 file log, giữ N thế hệ gần nhất, xóa bản cũ hơn.
# Tác giả: TV2
#
# Tên thế hệ: <file>.<YYYYmmdd-HHMMSS-nanogiây>.gz -> không trùng khi chạy liên tiếp,
# sắp xếp theo tên = sắp xếp theo thời gian. Chỉ đếm/xóa các file đúng mẫu này
# (không đụng file do logrotate hệ thống tạo như <file>.1, <file>.2.gz).
#
# Hai chế độ:
#   copy   (mặc định) copytruncate: cp -> truncate -> nén bản sao. Dùng được với mọi
#          tiến trình đang giữ file mở. Dòng ghi đúng trong lúc cp có thể bị mất
#          (cửa sổ = thời gian cp, rất ngắn); phần nén chậm nằm ngoài cửa sổ.
#   rename mv -> tạo file mới cùng quyền -> chạy lệnh postrotate (-p) -> nén.
#          Không mất dòng nào; tiến trình ghi phải mở lại file (nginx -s reopen,
#          hoặc chương trình mở file theo từng lần ghi như log() của common.sh).
set -euo pipefail

export SCRIPT_NAME="log-rotate"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# log() của common.sh ghi bằng `tee -a` vào /var/tmp/webapp-tools.log (mặc định). Script này
# có thể chạy bằng user thường (xoay log của chính user); nếu file chung do root tạo và user
# không ghi được, tee lỗi + `set -e` sẽ dừng script giữa chừng. Khi đó dùng log riêng của user.
if [[ -z "${LOG_FILE:-}" ]]; then
    _default_log="/var/tmp/webapp-tools.log"
    if { [[ -e "$_default_log" ]] && [[ ! -w "$_default_log" ]]; } || { [[ ! -e "$_default_log" ]] && [[ ! -w /var/tmp ]]; }; then
        LOG_FILE="${TMPDIR:-/tmp}/webapp-tools.$(id -un).log"
        export LOG_FILE
    fi
fi
# shellcheck source-path=SCRIPTDIR source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

LOGFILE=""
KEEP=5
MODE="copy"
POSTROTATE=""
ROTATE_EMPTY=0
STAGING=""

usage() {
    cat <<USAGE
Dùng: $0 -f /đường/dẫn/file.log [-n số_thế_hệ] [-m copy|rename] [-p "lệnh"] [-e] [-h]
  -f  File log cần xoay (bắt buộc, file thường, không phải symlink)
  -n  Số thế hệ .gz giữ lại (mặc định: $KEEP)
  -m  Chế độ: copy (copytruncate, mặc định) | rename (không mất log, cần -p nếu
      tiến trình giữ file mở)
  -p  Lệnh chạy sau khi đổi tên (chế độ rename), ví dụ: "nginx -s reopen"
  -e  Xoay cả khi file rỗng (mặc định: bỏ qua file rỗng)
  -h, --help  Trợ giúp
Ví dụ: $0 -f /var/log/nginx/webapp.access.log -n 7 -m rename -p "nginx -s reopen"
USAGE
}

cleanup() {
    # Bản sao tạm chỉ còn lại khi có lỗi -> giữ lại để không mất log, chỉ báo đường dẫn
    if [[ -n "$STAGING" && -e "$STAGING" ]]; then
        log WARN "Còn bản tạm chưa nén (giữ lại để không mất log): $STAGING"
    fi
    log INFO "Kết thúc log-rotate"
}

[[ "${1:-}" == "--help" ]] && { usage; exit 0; }
while getopts ":f:n:m:p:eh" opt; do
    case "$opt" in
        f) LOGFILE="$OPTARG" ;;
        n) KEEP="$OPTARG" ;;
        m) MODE="$OPTARG" ;;
        p) POSTROTATE="$OPTARG" ;;
        e) ROTATE_EMPTY=1 ;;
        h) usage; exit 0 ;;
        *) usage; exit 2 ;;
    esac
done

trap 'on_err "$?" "$LINENO"' ERR
trap cleanup EXIT

# --- Kiểm tra tham số, phụ thuộc, quyền ---
[[ -n "$LOGFILE" ]] || { usage; die "Thiếu -f"; }
[[ "$KEEP" =~ ^[0-9]+$ && "$KEEP" -ge 1 ]] || die "-n phải là số nguyên >= 1"
[[ "$MODE" == "copy" || "$MODE" == "rename" ]] || die "-m chỉ nhận copy hoặc rename"
[[ -z "$POSTROTATE" || "$MODE" == "rename" ]] || die "-p chỉ dùng với -m rename"
for cmd in gzip flock find stat cp date; do
    command -v "$cmd" >/dev/null 2>&1 || die "Thiếu lệnh: $cmd"
done
[[ ! -L "$LOGFILE" ]] || die "Từ chối xoay symlink: $LOGFILE"
[[ -f "$LOGFILE" ]] || die "Không thấy file: $LOGFILE"
DIR="$(cd "$(dirname -- "$LOGFILE")" && pwd)"
BASE="$(basename -- "$LOGFILE")"
LOGFILE="$DIR/$BASE"
[[ -r "$LOGFILE" && -w "$LOGFILE" && -w "$DIR" ]] || die "Không đủ quyền đọc/ghi $LOGFILE hoặc thư mục $DIR (cần sudo?)"

# Khóa: không cho 2 tiến trình xoay cùng 1 file
exec 9<"$LOGFILE"
flock -n 9 || die "Đang có tiến trình khác xoay $LOGFILE"

size="$(stat -c %s -- "$LOGFILE")"
if [[ "$size" -eq 0 && $ROTATE_EMPTY -eq 0 ]]; then
    log INFO "Bỏ qua: $LOGFILE rỗng (dùng -e để vẫn xoay)"
    exit 0
fi

# --- Tên thế hệ mới, đảm bảo chưa tồn tại ---
while :; do
    stamp="$(date '+%Y%m%d-%H%M%S-%N')"
    ROTATED="$DIR/$BASE.$stamp.gz"
    [[ -e "$ROTATED" || -e "$DIR/.$BASE.$stamp.tmp" ]] || break
done
STAGING="$DIR/.$BASE.$stamp.tmp"

# --- Xoay ---
if [[ "$MODE" == "copy" ]]; then
    cp -p -- "$LOGFILE" "$STAGING"      # giữ mode/owner/time
    : > "$LOGFILE"                      # copytruncate: inode giữ nguyên cho tiến trình đang ghi
else
    mv -- "$LOGFILE" "$STAGING"
    : >> "$LOGFILE"   # >> chứ không >: nếu tiến trình ghi đã tự tạo lại file thì không xóa dòng mới
    chmod --reference="$STAGING" "$LOGFILE"
    chown --reference="$STAGING" "$LOGFILE" 2>/dev/null || log WARN "Không chown được file mới (không phải root?)"
    if [[ -n "$POSTROTATE" ]]; then
        log INFO "postrotate: $POSTROTATE"
        bash -c "$POSTROTATE" || log WARN "Lệnh postrotate lỗi: $POSTROTATE"
    fi
fi

gzip -c -- "$STAGING" > "$ROTATED.part"
gzip -t -- "$ROTATED.part"                                   # xác minh bản nén
chmod --reference="$STAGING" "$ROTATED.part"
chown --reference="$STAGING" "$ROTATED.part" 2>/dev/null || true
mv -- "$ROTATED.part" "$ROTATED"
rm -f -- "$STAGING"
STAGING=""
log INFO "Đã xoay ($MODE): $LOGFILE -> $(basename -- "$ROTATED") ($size byte gốc)"

# --- Giữ N thế hệ mới nhất (chỉ file đúng mẫu của script này) ---
gens=()
while IFS= read -r -d '' f; do
    suffix="${f#"$DIR/$BASE."}"
    [[ "$suffix" =~ ^[0-9]{8}-[0-9]{6}-[0-9]{9}\.gz$ ]] && gens+=("$f")
done < <(find "$DIR" -maxdepth 1 -type f -name "$BASE.*.gz" -print0)

if [[ ${#gens[@]} -gt $KEEP ]]; then
    mapfile -t old < <(printf '%s\n' "${gens[@]}" | sort -r | tail -n +"$((KEEP + 1))")
    for f in "${old[@]}"; do
        rm -f -- "$f"
        log INFO "Đã xóa thế hệ cũ: $(basename -- "$f")"
    done
fi
log INFO "Hiện giữ $(( ${#gens[@]} < KEEP ? ${#gens[@]} : KEEP ))/$KEEP thế hệ của $BASE"
