#!/usr/bin/env bash
# tests/tv2/lab_setup_tv3_stack.sh - Dựng tầng ứng dụng/CSDL của TV3 trên VM LAB của TV2
# để kiểm thử deploy.sh đầu-cuối. Dùng NGUYÊN VĂN file của TV3 trong repo, không sửa chúng.
# KHÔNG dùng trên VM demo của nhóm (TV1/TV3 có quy trình chính thức riêng).
#  - Tạo user hệ thống webapp, venv /opt/webapp/venv (pip install -r app/requirements.txt)
#  - Tạo role/DB theo configs/vm1/db/setup.sql + app/schema.sql, mật khẩu NGẪU NHIÊN
#    chỉ lưu trong /etc/webapp/app.env (root:root 600), không in ra màn hình
#  - Cài configs/vm1/systemd/webapp.service
# Idempotent: bước nào đã có thì bỏ qua. Dùng: sudo bash tests/tv2/lab_setup_tv3_stack.sh
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
[[ $EUID -eq 0 ]] || { echo "Cần sudo"; exit 1; }
log() { printf '[lab-setup] %s\n' "$*"; }
cd /   # user postgres không vào được thư mục home của sysadmin
pg() { sudo -u postgres psql -q -v ON_ERROR_STOP=1 "$@"; }   # SQL đưa qua stdin (root mở file)

log "Cài gói (postgresql, python3-venv)"
DEBIAN_FRONTEND=noninteractive apt-get install -y -q postgresql python3-venv >/dev/null

if ! id webapp >/dev/null 2>&1; then
    useradd --system --home-dir /opt/webapp --no-create-home --shell /usr/sbin/nologin webapp
    log "Đã tạo user hệ thống webapp"
fi

install -d -m 750 -o webapp -g webapp /opt/webapp
if [[ ! -x /opt/webapp/venv/bin/gunicorn ]]; then
    log "Tạo venv và cài requirements của TV3"
    python3 -m venv /opt/webapp/venv
    /opt/webapp/venv/bin/pip install -q --disable-pip-version-check -r "$ROOT/app/requirements.txt"
fi

install -d -m 750 -o root -g root /etc/webapp
pw=""
if ! pg -tAc "SELECT 1 FROM pg_roles WHERE rolname='webapp_user'" | grep -q 1; then
    log "Tạo role/DB từ configs/vm1/db/setup.sql với mật khẩu ngẫu nhiên"
    pw="$(openssl rand -hex 24)"
    sed "s/CHANGE_ME_STRONG_PASSWORD/$pw/" "$ROOT/configs/vm1/db/setup.sql" | pg >/dev/null
elif [[ ! -f /etc/webapp/app.env ]]; then
    log "Role đã có nhưng thiếu app.env -> đặt lại mật khẩu ngẫu nhiên"
    pw="$(openssl rand -hex 24)"
    printf "ALTER ROLE webapp_user PASSWORD '%s';\n" "$pw" | pg >/dev/null
fi
if ! pg -d webappdb -tAc "SELECT to_regclass('public.notes')" | grep -q notes; then
    log "Nạp app/schema.sql"
    pg -d webappdb < "$ROOT/app/schema.sql" >/dev/null
fi
if [[ -n "$pw" ]]; then
    ( umask 077; sed "s/^DB_PASSWORD=.*/DB_PASSWORD=$pw/" "$ROOT/app/.env.example" > /etc/webapp/app.env )
    chmod 600 /etc/webapp/app.env
    log "Đã ghi /etc/webapp/app.env (600)"
fi
unset pw

install -m 644 "$ROOT/configs/vm1/systemd/webapp.service" /etc/systemd/system/webapp.service
systemctl daemon-reload
systemctl enable webapp >/dev/null 2>&1
log "Đã cài webapp.service (chưa start; deploy.sh sẽ copy mã nguồn và restart)"
