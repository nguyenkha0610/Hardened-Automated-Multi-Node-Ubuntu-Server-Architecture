#!/usr/bin/env bash
# tests/tv2/test_nginx.sh - Kiểm thử Nginx reverse proxy, 2 vhost, default_server, TLS (TV2).
# Chạy trên VM đã deploy cấu hình (scripts/deploy.sh). Không thay đổi hệ thống.
# Dùng: bash tests/tv2/test_nginx.sh [IP_đích] [--expect-echo]
#   IP_đích      mặc định 127.0.0.1 (có thể dùng IP Host-Only, ví dụ 192.168.56.42)
#   --expect-echo  backend 127.0.0.1:8000 là tests/tv2/echo_backend.py -> kiểm tra header
# shellcheck disable=SC2015  # ok()/ko() luôn trả 0 nên mẫu "A && ok || ko" an toàn
set -uo pipefail

IP="127.0.0.1"; ECHO=0
for a in "$@"; do
    case "$a" in
        --expect-echo) ECHO=1 ;;
        -h|--help) sed -n '2,7p' "$0"; exit 0 ;;
        *) IP="$a" ;;
    esac
done
CRT="/etc/ssl/certs/lab-selfsigned.crt"
PASS=0; FAIL=0
ok() { echo "PASS: $*"; PASS=$((PASS + 1)); }
ko() { echo "FAIL: $*"; FAIL=$((FAIL + 1)); }
code() { # $1=scheme $2=host $3=path -> in mã HTTP (000 nếu không có phản hồi)
    local port=80; [[ "$1" == https ]] && port=443
    curl -sk -o /dev/null -w '%{http_code}' --max-time 5 --resolve "$2:$port:$IP" "$1://$2$3"
}
expect() { # $1=mô tả $2=thực tế $3=mong đợi
    if [[ "$2" == "$3" ]]; then ok "$1 -> $2"; else ko "$1 -> $2 (mong đợi $3)"; fi
}

echo "== Đích: $IP"
# Cú pháp cấu hình (cần root)
if [[ $EUID -eq 0 ]]; then
    nginx -t >/dev/null 2>&1 && ok "nginx -t" || ko "nginx -t"
fi

# 1. HTTP -> HTTPS 301 cho cả 2 vhost, Location đúng
for h in lab.local status.lab.local; do
    expect "http://$h/ redirect" "$(code http "$h" /)" 301
    loc="$(curl -s -o /dev/null -w '%{redirect_url}' --resolve "$h:80:$IP" "http://$h/abc?x=1")"
    expect "Location của http://$h/abc?x=1" "$loc" "https://$h/abc?x=1"
done

# 2. Vhost status: 200, nội dung tĩnh đúng vhost
expect "https://status.lab.local/" "$(code https status.lab.local /)" 200
body="$(curl -sk --resolve "status.lab.local:443:$IP" https://status.lab.local/)"
[[ "$body" == *"status.lab.local"* ]] && ok "status vhost trả trang tĩnh đúng" || ko "status vhost sai nội dung"
expect "https://status.lab.local/khong-co" "$(code https status.lab.local /khong-co)" 404

# 3. Vhost app: proxy tới 127.0.0.1:8000
app_code="$(code https lab.local /)"
if [[ $ECHO -eq 1 ]]; then
    expect "https://lab.local/ qua proxy" "$app_code" 200
    j="$(curl -sk --resolve "lab.local:443:$IP" https://lab.local/kiem-tra)"
    echo "    backend nhận: $j"
    [[ "$j" == *'"backend": "tv2-echo-stub"'* ]] && ok "request tới đúng backend 127.0.0.1:8000" || ko "không tới backend"
    [[ "$j" == *'"Host": "lab.local"'* ]] && ok "Host được giữ nguyên" || ko "Host sai"
    [[ "$j" == *'"X-Forwarded-Proto": "https"'* ]] && ok "X-Forwarded-Proto = https" || ko "X-Forwarded-Proto sai"
    [[ "$j" == *'"X-Real-IP": "'* && "$j" != *'"X-Real-IP": null'* ]] && ok "có X-Real-IP" || ko "thiếu X-Real-IP"
    [[ "$j" == *'"X-Forwarded-For": "'* && "$j" != *'"X-Forwarded-For": null'* ]] && ok "có X-Forwarded-For" || ko "thiếu X-Forwarded-For"
else
    echo "INFO: https://lab.local/ -> $app_code (phụ thuộc ứng dụng TV3; 502 nghĩa là app chưa chạy)"
fi

# 4. default_server: Host lạ / truy cập bằng IP -> 444 (đóng kết nối, curl báo 000)
expect "http Host lạ (evil.example)" "$(code http evil.example /)" 000
expect "https Host lạ (evil.example)" "$(code https evil.example /)" 000
expect "http://$IP/ không có tên miền" "$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "http://$IP/")" 000

# 4b. Lệnh trong docs/DEMO_SCRIPT.md: gọi thẳng IP (không SNI) + header Host hợp lệ.
#     Bắt tay TLS dùng vhost mặc định (cùng chứng chỉ), Nginx chọn vhost theo Host -> vẫn đúng site.
expect "DEMO: curl -k -H 'Host: status.lab.local' https://$IP/" \
    "$(curl -sk -o /dev/null -w '%{http_code}' --max-time 5 -H 'Host: status.lab.local' "https://$IP/")" 200
expect "DEMO: curl -I -H 'Host: lab.local' http://$IP/" \
    "$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 -H 'Host: lab.local' "http://$IP/")" 301

# 5. TLS
if [[ -r "$CRT" ]]; then
    san="$(openssl x509 -in "$CRT" -noout -ext subjectAltName 2>/dev/null | tail -n +2 | tr -d ' ')"
    echo "    SAN: $san"
    [[ "$san" == *"DNS:lab.local"* && "$san" == *"DNS:status.lab.local"* ]] && ok "SAN có lab.local + status.lab.local" || ko "SAN thiếu tên miền"
    openssl x509 -in "$CRT" -noout -checkend 86400 >/dev/null && ok "chứng chỉ còn hạn > 1 ngày" || ko "chứng chỉ sắp/đã hết hạn"
fi
# -brief in "Protocol version:" ngay sau bắt tay (dòng "Protocol :" của khối SSL-Session
# chỉ có khi kịp nhận session ticket -> không ổn định)
tls_ver() { echo | openssl s_client -brief "$@" -connect "$IP:443" 2>&1 | awk -F': *' '/^Protocol version/ {print $2; exit}'; }
for h in lab.local status.lab.local; do
    proto="$(tls_ver -servername "$h")"
    [[ "$proto" == "TLSv1.3" || "$proto" == "TLSv1.2" ]] && ok "TLS $h bắt tay bằng $proto" || ko "TLS $h: '$proto'"
done
[[ "$(tls_ver -servername lab.local -tls1_2)" == "TLSv1.2" ]] && ok "TLSv1.2 được chấp nhận" || ko "TLSv1.2 bị từ chối"
if echo | openssl s_client -connect "$IP:443" -servername lab.local -tls1_1 >/dev/null 2>&1; then
    ko "TLSv1.1 vẫn được chấp nhận"
else
    ok "TLSv1.1 bị từ chối"
fi

echo "----"
echo "TỔNG: PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
