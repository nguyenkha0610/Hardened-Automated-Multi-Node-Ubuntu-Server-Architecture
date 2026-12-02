#!/usr/bin/env bash
# gen-cert.sh - Tạo chứng chỉ TLS tự ký (self-signed) cho Nginx, có SAN cho cả 2 vhost.
# Tác giả: TV2
# Lý do dùng tự ký thay Let's Encrypt: xem docs/sections/02_tv2_proxy_tls_deploy.md.
#
# Mặc định KHÔNG ghi đè cặp khóa đã có. Muốn tạo lại phải dùng -f và xác nhận
# (gõ "yes", hoặc thêm -y khi chạy không tương tác).
set -euo pipefail

KEY="/etc/ssl/private/lab-selfsigned.key"
CRT="/etc/ssl/certs/lab-selfsigned.crt"
CN="lab.local"
SAN_DNS=("lab.local" "status.lab.local")
SAN_IP=()
DAYS=365
FORCE=0
ASSUME_YES=0
TMPDIR_GC=""

log() { printf '%s [gen-cert] [%s] %s\n' "$(date '+%F %T')" "$1" "${*:2}" >&2; }
die() { log ERROR "$*"; exit 1; }

usage() {
    cat <<USAGE
Dùng: sudo $0 [-k file.key] [-c file.crt] [-n CN] [-d tên_miền]... [-i IP]... [-D ngày] [-f [-y]] [-h]
  -k  Đường dẫn private key   (mặc định: $KEY)
  -c  Đường dẫn chứng chỉ     (mặc định: $CRT)
  -n  Common Name             (mặc định: $CN)
  -d  Thêm SAN DNS (lặp lại được; mặc định: ${SAN_DNS[*]})
  -i  Thêm SAN IP  (lặp lại được, ví dụ -i 192.168.56.42)
  -D  Số ngày hiệu lực        (mặc định: $DAYS)
  -f  Cho phép GHI ĐÈ cặp khóa đã tồn tại (bắt buộc xác nhận)
  -y  Tự xác nhận khi dùng -f (cho chạy không tương tác)
  -h, --help  Trợ giúp
Ví dụ: sudo $0                      # tạo mới nếu chưa có, không đụng khóa cũ
       sudo $0 -i 192.168.56.42 -f  # tạo lại, thêm SAN IP, hỏi xác nhận
USAGE
}

cleanup() { [[ -n "$TMPDIR_GC" && -d "$TMPDIR_GC" ]] && rm -rf -- "$TMPDIR_GC"; return 0; }
trap 'log ERROR "Lỗi (exit=$?) tại dòng $LINENO"' ERR
trap cleanup EXIT

[[ "${1:-}" == "--help" ]] && { usage; exit 0; }
custom_dns=()
while getopts ":k:c:n:d:i:D:fyh" opt; do
    case "$opt" in
        k) KEY="$OPTARG" ;;
        c) CRT="$OPTARG" ;;
        n) CN="$OPTARG" ;;
        d) custom_dns+=("$OPTARG") ;;
        i) SAN_IP+=("$OPTARG") ;;
        D) DAYS="$OPTARG" ;;
        f) FORCE=1 ;;
        y) ASSUME_YES=1 ;;
        h) usage; exit 0 ;;
        :) usage; die "Thiếu giá trị cho -$OPTARG" ;;
        *) usage; die "Tùy chọn không hợp lệ: -$OPTARG" ;;
    esac
done
[[ ${#custom_dns[@]} -gt 0 ]] && SAN_DNS=("${custom_dns[@]}")

# --- Kiểm tra đầu vào, quyền và phụ thuộc ---
command -v openssl >/dev/null 2>&1 || die "Thiếu openssl (sudo apt install openssl)"
[[ "$DAYS" =~ ^[0-9]+$ && "$DAYS" -ge 1 ]] || die "-D phải là số nguyên >= 1"
for ip in "${SAN_IP[@]}"; do
    [[ "$ip" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || die "IP không hợp lệ: $ip"
    IFS=. read -r o1 o2 o3 o4 <<< "$ip"
    for o in "$o1" "$o2" "$o3" "$o4"; do
        (( 10#$o <= 255 )) || die "IP không hợp lệ (octet > 255): $ip"
    done
done
for d in "${SAN_DNS[@]}"; do
    [[ "$d" =~ ^[A-Za-z0-9.-]+$ ]] || die "Tên miền không hợp lệ: $d"
done
key_dir="$(dirname -- "$KEY")"; crt_dir="$(dirname -- "$CRT")"
[[ -d "$key_dir" && -d "$crt_dir" ]] || die "Thư mục đích không tồn tại: $key_dir / $crt_dir"
[[ -w "$key_dir" && -w "$crt_dir" ]] || die "Không có quyền ghi vào $key_dir hoặc $crt_dir (cần sudo)"

# --- Không ghi đè khóa cũ nếu không có -f + xác nhận ---
if [[ -e "$KEY" || -e "$CRT" ]]; then
    if [[ $FORCE -ne 1 ]]; then
        log INFO "Đã có chứng chỉ/khóa ($CRT, $KEY) - giữ nguyên. Dùng -f để tạo lại."
        exit 0
    fi
    if [[ $ASSUME_YES -ne 1 ]]; then
        [[ -t 0 ]] || die "-f cần xác nhận: chạy trong terminal hoặc thêm -y"
        read -r -p "GHI ĐÈ $KEY và $CRT? Gõ 'yes' để tiếp tục: " ans
        [[ "$ans" == "yes" ]] || { log INFO "Đã hủy, không thay đổi gì"; exit 0; }
    fi
    log WARN "Sẽ ghi đè cặp khóa hiện có"
fi

# --- Tạo vào thư mục tạm cạnh đích rồi đổi tên nguyên tử ---
san=""
for d in "${SAN_DNS[@]}"; do san+="${san:+,}DNS:$d"; done
for ip in "${SAN_IP[@]}"; do san+=",IP:$ip"; done

TMPDIR_GC="$(mktemp -d "$key_dir/.gen-cert.XXXXXX")"
chmod 700 "$TMPDIR_GC"
(
    umask 077
    openssl req -x509 -nodes -days "$DAYS" -newkey rsa:2048 \
        -keyout "$TMPDIR_GC/new.key" -out "$TMPDIR_GC/new.crt" \
        -subj "/C=VN/ST=HCMC/O=HCMUS-Lab/CN=$CN" \
        -addext "subjectAltName=$san" \
        -addext "basicConstraints=critical,CA:FALSE" \
        -addext "keyUsage=critical,digitalSignature,keyEncipherment" \
        -addext "extendedKeyUsage=serverAuth" 2>/dev/null
)
# Kiểm tra cặp khóa khớp nhau trước khi thay thế
[[ "$(openssl x509 -noout -pubkey -in "$TMPDIR_GC/new.crt")" == "$(openssl pkey -pubout -in "$TMPDIR_GC/new.key")" ]] \
    || die "Chứng chỉ và khóa mới không khớp"

chmod 600 "$TMPDIR_GC/new.key"
chmod 644 "$TMPDIR_GC/new.crt"
mv -f -- "$TMPDIR_GC/new.key" "$KEY"
if [[ "$crt_dir" == "$key_dir" ]]; then
    mv -f -- "$TMPDIR_GC/new.crt" "$CRT"
else
    install -m 644 "$TMPDIR_GC/new.crt" "$CRT"
fi

log INFO "Đã tạo $CRT (hạn $DAYS ngày, SAN: $san) và $KEY (600)"
openssl x509 -in "$CRT" -noout -subject -enddate >&2
