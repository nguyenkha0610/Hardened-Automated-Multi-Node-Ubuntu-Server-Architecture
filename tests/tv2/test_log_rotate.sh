#!/usr/bin/env bash
# tests/tv2/test_log_rotate.sh - Kiểm thử scripts/log-rotate.sh (TV2).
# Chạy bằng user thường, mọi file nằm trong thư mục tạm; KHÔNG đụng log hệ thống.
# Dùng: bash tests/tv2/test_log_rotate.sh
# shellcheck disable=SC2015  # ok()/ko() luôn trả 0 nên mẫu "A && ok || ko" an toàn
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
LR="$ROOT/scripts/log-rotate.sh"
T="$(mktemp -d)"
trap 'rm -rf -- "$T"' EXIT
export LOG_FILE="$T/tools.log"   # log của chính script, tránh ghi vào /var/tmp
L="$T/app.log"
PASS=0; FAIL=0
ok() { echo "PASS: $*"; PASS=$((PASS + 1)); }
ko() { echo "FAIL: $*"; FAIL=$((FAIL + 1)); }
# Chỉ các thế hệ do log-rotate.sh tạo (<file>.YYYYmmdd-HHMMSS-nnnnnnnnn.gz), không tính file lạ
own() { find "$T" -maxdepth 1 -type f -regextype posix-extended -regex '.*/app\.log\.[0-9]{8}-[0-9]{6}-[0-9]{9}\.gz' "$@"; }
gens() { own | wc -l; }
lines_all() { { own -exec zcat {} +; cat "$L" 2>/dev/null; } | wc -l; }
clear_gens() { own -delete; }
run() { bash "$LR" "$@" 2>>"$T/stderr.txt"; }

# 1. --help
if bash "$LR" --help >/dev/null 2>&1; then ok "--help trả 0"; else ko "--help"; fi

# 2. File không tồn tại
if run -f "$T/khong-co.log"; then ko "file không tồn tại phải lỗi"; else ok "file không tồn tại -> exit khác 0"; fi

# 3. Tham số sai
: > "$L"
if run -f "$L" -n 0; then ko "-n 0 phải bị từ chối"; else ok "-n 0 bị từ chối"; fi
if run -f "$L" -n abc; then ko "-n abc phải bị từ chối"; else ok "-n abc bị từ chối"; fi
if run -f "$L" -m xyz; then ko "-m xyz phải bị từ chối"; else ok "-m xyz bị từ chối"; fi

# 4. Symlink bị từ chối
ln -s "$L" "$T/link.log"
if run -f "$T/link.log"; then ko "symlink phải bị từ chối"; else ok "symlink bị từ chối"; fi

# 5. File rỗng: bỏ qua mặc định, -e thì vẫn xoay
: > "$L"
run -f "$L" -n 3
[[ "$(gens)" -eq 0 ]] && ok "file rỗng được bỏ qua" || ko "file rỗng vẫn bị xoay"
run -f "$L" -n 3 -e
[[ "$(gens)" -eq 1 ]] && ok "-e xoay cả file rỗng" || ko "-e không xoay file rỗng"
clear_gens

# 6. File lạ cùng thư mục KHÔNG bị đụng (mẫu của logrotate hệ thống, file khác tên)
echo old1 > "$T/app.log.1"
echo old2 | gzip > "$T/app.log.2.gz"
echo x | gzip > "$T/other.log.20200101-000000-000000000.gz"

# 7. Chạy 7 lần liên tiếp với N=3, mỗi lần 100 dòng, quyền 640
chmod 640 "$L"
for r in 1 2 3 4 5 6 7; do
    for i in $(seq 1 100); do echo "round-$r line-$i"; done >> "$L"
    run -f "$L" -n 3
done
[[ "$(gens)" -eq 3 ]] && ok "N=3: còn đúng 3 thế hệ sau 7 lần xoay" || ko "N=3: còn $(gens) thế hệ"
[[ ! -s "$L" ]] && ok "file log gốc được làm rỗng" || ko "file gốc chưa rỗng"
mapfile -t kept < <(own | sort)
expect="$(for r in 5 6 7; do for i in $(seq 1 100); do echo "round-$r line-$i"; done; done)"
got="$(for f in "${kept[@]}"; do zcat "$f"; done)"
[[ "$got" == "$expect" ]] && ok "3 thế hệ giữ lại là vòng 5,6,7, đủ 300 dòng, đúng thứ tự" || ko "nội dung thế hệ giữ lại sai"
names_unique="$(printf '%s\n' "${kept[@]}" | sort -u | wc -l)"
[[ "$names_unique" -eq 3 ]] && ok "tên thế hệ không trùng" || ko "tên trùng"
mode="$(stat -c %a "${kept[0]}")"
[[ "$mode" == "640" ]] && ok "bản .gz giữ quyền 640 của file gốc" || ko "bản .gz có quyền $mode"
for f in app.log.1 app.log.2.gz other.log.20200101-000000-000000000.gz; do
    [[ -e "$T/$f" ]] && ok "không đụng file lạ $f" || ko "đã xóa nhầm $f"
done
for f in "${kept[@]}"; do gzip -t "$f" || ko "gzip hỏng: $f"; done
ok "mọi bản .gz qua gzip -t"
[[ -z "$(find "$T" -maxdepth 1 -name '.app.log.*')" ]] && ok "không còn file tạm" || ko "còn file tạm"

# 8. Hai lần chạy sát nhau (cùng giây) không ghi đè
clear_gens
echo a >> "$L"; run -f "$L" -n 10
echo b >> "$L"; run -f "$L" -n 10
[[ "$(gens)" -eq 2 ]] && ok "2 lần chạy liên tiếp tạo 2 file riêng" || ko "chạy liên tiếp: $(gens) file"
[[ "$(lines_all)" -eq 2 ]] && ok "không mất dòng nào khi chạy liên tiếp" || ko "mất dòng: còn $(lines_all)/2"

# 9. Chế độ rename với tiến trình ghi liên tục (mở file theo từng lần ghi): không mất dòng
#    Bắt buộc có >= 3 lần xoay xảy ra TRONG lúc đang ghi thì kết quả mới có ý nghĩa.
#    Có nhịp (writer nghỉ mỗi 100 dòng, xoay cách nhau 0,2s) để không làm quá tải VM nhỏ.
N_LINES=5000
clear_gens; : > "$L"
( for i in $(seq 1 "$N_LINES"); do echo "w-$i" >> "$L"; (( i % 100 )) || sleep 0.05; done ) &
writer=$!
while kill -0 "$writer" 2>/dev/null; do run -f "$L" -n 1000 -m rename || true; sleep 0.2; done
wait "$writer"
total="$(lines_all)"; g="$(gens)"
[[ "$g" -ge 3 ]] && ok "rename: có $g lần xoay trong lúc đang ghi" || ko "rename: chỉ $g lần xoay - test không đủ ý nghĩa"
[[ "$total" -eq "$N_LINES" ]] && ok "rename + ghi đồng thời: đủ $total/$N_LINES dòng" || ko "rename + ghi đồng thời: $total/$N_LINES dòng"
dups="$( { own -exec zcat {} +; cat "$L"; } | sort | uniq -d | wc -l)"
[[ "$dups" -eq 0 ]] && ok "rename: không có dòng bị lặp" || ko "rename: $dups dòng bị lặp"

# 10. Chế độ copy với tiến trình giữ file mở (O_APPEND): đo mất mát, chỉ ghi nhận (giới hạn đã biết)
clear_gens; : > "$L"
( exec 3>>"$L"; for i in $(seq 1 "$N_LINES"); do echo "c-$i" >&3; (( i % 100 )) || sleep 0.05; done ) &
writer=$!
while kill -0 "$writer" 2>/dev/null; do run -f "$L" -n 1000 || true; sleep 0.2; done
wait "$writer"
total="$(lines_all)"
echo "INFO: copy + ghi đồng thời liên tục: còn $total/$N_LINES dòng sau $(gens) lần xoay (giới hạn của copytruncate)"

# 11. Khóa: tiến trình khác đang giữ khóa -> từ chối
echo z >> "$L"
( flock 9; sleep 3 ) 9<"$L" &
holder=$!
sleep 0.5
if run -f "$L" -n 3; then ko "phải từ chối khi file đang bị khóa"; else ok "từ chối khi đang có tiến trình xoay khác"; fi
wait "$holder"

# 12. User thường + log chung /var/tmp/webapp-tools.log do root tạo (không ghi được):
#     script vẫn chạy trọn (xoay + dọn thế hệ cũ), exit 0
if [[ $EUID -ne 0 && -e /var/tmp/webapp-tools.log && ! -w /var/tmp/webapp-tools.log ]]; then
    clear_gens; for r in 1 2 3; do echo "u-$r" >> "$L"; env -u LOG_FILE bash "$LR" -f "$L" -n 2 2>/dev/null || break; done
    rc=$?
    [[ $rc -eq 0 && "$(gens)" -eq 2 ]] && ok "log chung không ghi được -> vẫn exit 0 và giữ đúng 2 thế hệ" \
        || ko "log chung không ghi được: rc=$rc, $(gens) thế hệ"
else
    echo "SKIP: cần chạy bằng user thường khi /var/tmp/webapp-tools.log thuộc root"
fi

echo "----"
echo "TỔNG: PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
