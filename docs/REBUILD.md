# Hướng Dẫn Dựng Lại Hệ Thống Từ Đầu (REBUILD GUIDE)

Tài liệu này mô tả chi tiết quy trình triển khai, cấu hình bảo mật, vận hành dịch vụ và tự động hóa sao lưu/giám sát cho kiến trúc 2 máy chủ Ubuntu Server 22.04 LTS từ trạng thái cài đặt mới.

---

## 1. Tổng Quan Kiến Trúc & Yêu Cầu Hạ Tầng

### 1.1. Thông số máy ảo (Oracle VM VirtualBox)
Tạo 2 máy ảo cài đặt **Ubuntu Server 22.04 LTS** với thông số chuẩn:

| Thông số | `vm1-app` (Application & Proxy Node) | `vm2-backup` (Backup Storage Node) |
| :--- | :--- | :--- |
| **CPU / RAM** | 2 vCPU / 2048 MB RAM | 1–2 vCPU / 1024–2048 MB RAM |
| **Ổ đĩa 1 (OS)** | 20 GB (VDI, Dynamically allocated) | 20 GB (VDI, Dynamically allocated) |
| **Ổ đĩa 2 (Backup)** | 10 GB (`/dev/sdb` $\rightarrow$ `/mnt/backup`) | 10 GB (`/dev/sdb` $\rightarrow$ `/mnt/backup`) |
| **Adapter 1** | NAT (truy cập Internet cài gói) | NAT (truy cập Internet cài gói) |
| **Adapter 2** | Host-only Adapter (`192.168.56.101/24`) | Host-only Adapter (`192.168.56.102/24`) |
| **Tài khoản quản trị** | `sysadmin` (nhóm `sudo`) | `sysadmin` (nhóm `sudo`) |

### 1.2. Ma trận cổng mạng & Dịch vụ
* **`vm1-app` (`192.168.56.101`):**
  * Mở ra ngoài (UFW Allow): `2222/tcp` (SSH), `80/tcp` (HTTP Redirect), `443/tcp` (Nginx HTTPS Reverse Proxy).
  * Chỉ lắng nghe nội bộ (`127.0.0.1`): `8000/tcp` (Gunicorn/Flask), `5432/tcp` (PostgreSQL 14).
* **`vm2-backup` (`192.168.56.102`):**
  * Mở ra ngoài (UFW Allow): `2222/tcp` (chỉ cho phép từ dải nội bộ `192.168.56.0/24`).

---

## 2. Thiết Lập Hạ Tầng Cơ Bản (Cả 2 VM)

### 2.1. Đặt Hostname, Mạng Tĩnh & Tối ưu Kho Gói
Thực hiện trên từng máy ảo để định danh máy chủ và cấu hình IP tĩnh trên card `enp0s8`:

* **Trên `vm1-app`:**
  ```bash
  sudo hostnamectl set-hostname vm1-app
  ```
* **Trên `vm2-backup`:**
  ```bash
  sudo hostnamectl set-hostname vm2-backup
  ```

Cấu hình Netplan (`/etc/netplan/00-installer-config.yaml`) đảm bảo card `enp0s8` nhận đúng IP tĩnh (`192.168.56.101/24` cho `vm1-app` và `192.168.56.102/24` cho `vm2-backup`), sau đó áp dụng và khai báo `/etc/hosts`:

```bash
sudo netplan apply
cat << 'EOF' | sudo tee -a /etc/hosts
192.168.56.101  vm1-app
192.168.56.102  vm2-backup
EOF
```

Chuyển kho gói về máy chủ gốc quốc tế để tránh lỗi gián đoạn kết nối khi cài đặt:
```bash
sudo sed -i 's|http://vn\.archive\.ubuntu\.com/ubuntu|[http://archive.ubuntu.com/ubuntu](http://archive.ubuntu.com/ubuntu)|g' /etc/apt/sources.list
sudo apt update
```

### 2.2. Phân Vùng & Gắn Tự Động Ổ Đĩa Phụ `/mnt/backup`
Thực hiện trên **cả `vm1-app` và `vm2-backup`** đối với ổ đĩa phụ 10 GB (`/dev/sdb`):

```bash
sudo parted -s /dev/sdb mklabel gpt
sudo parted -s /dev/sdb mkpart primary ext4 0% 100%
sudo mkfs.ext4 -F /dev/sdb1

sudo mkdir -p /mnt/backup
UUID_BACKUP=$(sudo blkid -s UUID -o value /dev/sdb1)
echo "UUID=${UUID_BACKUP} /mnt/backup ext4 defaults,nofail 0 2" | sudo tee -a /etc/fstab
sudo mount -a
df -h /mnt/backup
```

Riêng trên **`vm2-backup`**, cấp quyền ghi thư mục `/mnt/backup` cho tài khoản `sysadmin` để phục vụ luồng đồng bộ `rsync`:
```bash
sudo chown -R sysadmin:sysadmin /mnt/backup
```

### 2.3. Tải Mã Nguồn Dự Án & Thiết Lập SSH Không Mật Khẩu
Trên **`vm1-app`**, clone repository về thư mục `~/project-repo` và tạo cặp khóa `ed25519` để kết nối sang `vm2-backup`:

```bash
sudo apt install -y git
git clone <URL_GITHUB_REPO_CUA_NHOM> ~/project-repo

ssh-keygen -t ed25519 -N "" -f ~/.ssh/id_ed25519
ssh-copy-id -i ~/.ssh/id_ed25519.pub sysadmin@vm2-backup

cat << 'EOF' > ~/.ssh/config
Host vm2-backup
    HostName 192.168.56.102
    User sysadmin
    Port 2222
    IdentityFile ~/.ssh/id_ed25519
EOF
chmod 600 ~/.ssh/config
```

---

## 3. Gia Cố Bảo Mật Hệ Thống (Hardening - Cả 2 VM)

### 3.1. Gia Cố Dịch Vụ SSH (Cổng `2222`)
Chỉnh sửa `/etc/ssh/sshd_config` trên cả 2 máy với các tham số bảo mật bắt buộc:

```bash
sudo sed -i 's/^#\?Port .*/Port 2222/' /etc/ssh/sshd_config
sudo sed -i 's/^#\?PermitRootLogin .*/PermitRootLogin no/' /etc/ssh/sshd_config
sudo sed -i 's/^#\?PubkeyAuthentication .*/PubkeyAuthentication yes/' /etc/ssh/sshd_config
sudo sed -i 's/^#\?MaxAuthTries .*/MaxAuthTries 3/' /etc/ssh/sshd_config
grep -q "^AllowUsers" /etc/ssh/sshd_config || echo "AllowUsers sysadmin" | sudo tee -a /etc/ssh/sshd_config

sudo sshd -t && sudo systemctl restart ssh
```

### 3.2. Cấu Hình Tường Lửa UFW
* **Trên `vm1-app`:**
  ```bash
  sudo ufw default deny incoming
  sudo ufw default allow outgoing
  sudo ufw allow 2222/tcp
  sudo ufw allow 80/tcp
  sudo ufw allow 443/tcp
  sudo ufw --force enable
  sudo ufw status verbose
  ```
* **Trên `vm2-backup`:**
  ```bash
  sudo ufw default deny incoming
  sudo ufw default allow outgoing
  sudo ufw allow from 192.168.56.0/24 to any port 2222 proto tcp
  sudo ufw --force enable
  sudo ufw status verbose
  ```

### 3.3. Cấu Hình Fail2Ban Chống Brute-Force SSH
Cài đặt `fail2ban` và cấu hình mục `[sshd]` sử dụng `backend = polling` đọc trực tiếp `/var/log/auth.log` (tương thích chuẩn với dịch vụ `ssh.service` trên Ubuntu 22.04):

```bash
sudo apt install -y fail2ban
cat << 'EOF' | sudo tee /etc/fail2ban/jail.local
[DEFAULT]
bantime  = 10m
findtime = 10m
maxretry = 3

[sshd]
enabled  = true
port     = 2222
filter   = sshd
backend  = polling
logpath  = /var/log/auth.log
maxretry = 3
EOF

sudo systemctl enable --now fail2ban
sudo systemctl restart fail2ban
sudo fail2ban-client status sshd
```

### 3.4. Giám Sát Tệp Nhạy Cảm Với Auditd & Gia Cố Lynis
1. **Kích hoạt `auditd` theo dõi `/etc/passwd` và `/etc/shadow`:**
   ```bash
   sudo apt install -y auditd audispd-plugins
   cat << 'EOF' | sudo tee /etc/audit/rules.d/identity.rules
   -w /etc/passwd -p rwa -k identity_passwd
   -w /etc/shadow -p rwa -k identity_shadow
   EOF
   sudo augenrules --load
   sudo systemctl enable --now auditd
   sudo auditctl -l
   ```

2. **Áp dụng các khuyến nghị gia cố hệ thống (Banner, Kernel Module, Umask):**
   ```bash
   sudo apt install -y lynis
   echo "Authorized access only. All activity is monitored and logged." | sudo tee /etc/issue.net
   cat << 'EOF' | sudo tee /etc/modprobe.d/hardening.conf
   install cramfs /bin/true
   install freevxfs /bin/true
   install jffs2 /bin/true
   install hfs /bin/true
   install hfsplus /bin/true
   install udf /bin/true
   install usb-storage /bin/true
   EOF
   sudo sed -i 's/^UMASK.*/UMASK           027/' /etc/login.defs
   ```
   *(Lưu ý: Do `UMASK 027` được kích hoạt, các tệp cấu hình sao chép bằng `sudo` ở các bước sau cần được cấp lại quyền đọc chuẩn `644`/`755` cho tiến trình dịch vụ).*

---

## 4. Triển Khai Stack Ứng Dụng, CSDL & Reverse Proxy (`vm1-app`)

### 4.1. Cài Đặt Các Gói Dịch Vụ Nền Tảng
```bash
sudo apt install -y postgresql postgresql-contrib python3-venv python3-pip nginx msmtp msmtp-mta mailutils rsync
```

### 4.2. Bảo Mật PostgreSQL 14 & Khởi Tạo Cơ Sở Dữ Liệu
1. **Nạp cấu hình giới hạn lắng nghe `127.0.0.1:5432` và xác thực `scram-sha-256`:**
   ```bash
   cd ~/project-repo
   sudo cp configs/vm1/db/postgresql-bind.conf /etc/postgresql/14/main/conf.d/99-localhost.conf
   sudo cp configs/vm1/db/pg_hba.conf /etc/postgresql/14/main/pg_hba.conf
   sudo chown postgres:postgres /etc/postgresql/14/main/pg_hba.conf /etc/postgresql/14/main/conf.d/99-localhost.conf
   sudo chmod 640 /etc/postgresql/14/main/pg_hba.conf
   sudo chmod 644 /etc/postgresql/14/main/conf.d/99-localhost.conf
   sudo systemctl restart postgresql
   ```

2. **Tạo tài khoản `webapp_user` (không có quyền Superuser), DB `webappdb` và bảng `notes`:**
   ```bash
   cp ~/project-repo/configs/vm1/db/setup.sql ~/project-repo/app/schema.sql /tmp/
   chmod 644 /tmp/setup.sql /tmp/schema.sql
   cd /tmp
   sudo -u postgres psql -f /tmp/setup.sql
   sudo -u postgres psql -d webappdb -f /tmp/schema.sql
   rm -f /tmp/setup.sql /tmp/schema.sql
   cd ~/project-repo
   ```

### 4.3. Triển Khai Web Application (Flask/Gunicorn) Qua `systemd`
1. **Tạo tài khoản hệ thống không đặc quyền `webapp` và cài đặt mã nguồn:**
   ```bash
   sudo useradd --system --no-create-home --shell /usr/sbin/nologin webapp
   sudo mkdir -p /opt/webapp /etc/webapp
   sudo cp -r ~/project-repo/app/* /opt/webapp/
   sudo cp ~/project-repo/app/.env.example /etc/webapp/app.env
   ```
   *(Cập nhật mật khẩu của `webapp_user` trong `/etc/webapp/app.env` cho khớp với `configs/vm1/db/setup.sql`).*

2. **Cài đặt môi trường ảo Python và khóa quyền truy cập:**
   ```bash
   sudo python3 -m venv /opt/webapp/venv
   sudo /opt/webapp/venv/bin/pip install -r /opt/webapp/requirements.txt
   sudo chown -R webapp:webapp /opt/webapp
   sudo chown root:webapp /etc/webapp/app.env
   sudo chmod 640 /etc/webapp/app.env
   ```

3. **Cài đặt và kích hoạt `webapp.service`:**
   ```bash
   sudo cp ~/project-repo/configs/vm1/systemd/webapp.service /etc/systemd/system/
   sudo chmod 644 /etc/systemd/system/webapp.service
   sudo sed -i 's/\r$//' /etc/systemd/system/webapp.service
   sudo systemctl daemon-reload
   sudo systemctl enable --now webapp.service
   ```

### 4.4. Cấu Hình Nginx Reverse Proxy & Chứng Chỉ TLS Tự Ký
```bash
cd ~/project-repo
chmod +x configs/vm1/nginx/gen-cert.sh
sudo bash configs/vm1/nginx/gen-cert.sh

sudo mkdir -p /etc/nginx/snippets /var/www/status
sudo cp -r configs/vm1/nginx/snippets/* /etc/nginx/snippets/
sudo cp configs/vm1/nginx/*.conf /etc/nginx/conf.d/
sudo cp -r configs/vm1/nginx/www/status/* /var/www/status/

sudo chmod -R 755 /var/www/status
sudo chmod 644 /var/www/status/index.html /etc/nginx/conf.d/*.conf /etc/nginx/snippets/*
sudo rm -f /etc/nginx/sites-enabled/default

sudo nginx -t && sudo systemctl enable --now nginx && sudo systemctl restart nginx
```

---

## 5. Tự Động Hóa Sao Lưu, Phục Hồi & Giám Sát (`vm1-app`)

### 5.1. Triển Khai Bộ Script Vận Hành Vào `/opt/linux-final-project`
```bash
sudo mkdir -p /opt/linux-final-project
sudo cp -r ~/project-repo/* /opt/linux-final-project/
sudo find /opt/linux-final-project -type d -exec chmod 755 {} +
sudo find /opt/linux-final-project/scripts -type f -name "*.sh" -exec sed -i 's/\r$//' {} +
sudo find /opt/linux-final-project/scripts -type f -name "*.sh" -exec chmod 755 {} +
```

### 5.2. Kích Hoạt Sao Lưu Tự Động (`backup.timer` & `rsync` Sang VM2)
1. **Cấp khóa SSH cho tài khoản `root` (tiến trình chạy `backup.service`):**
   ```bash
   sudo mkdir -p /root/.ssh && sudo chmod 700 /root/.ssh
   sudo cp /home/sysadmin/.ssh/id_ed25519 /home/sysadmin/.ssh/config /root/.ssh/
   sudo chmod 600 /root/.ssh/id_ed25519 /root/.ssh/config
   sudo ssh -o StrictHostKeyChecking=accept-new -p 2222 sysadmin@vm2-backup "hostname"
   ```

2. **Nạp `backup.service` và `backup.timer`:**
   ```bash
   sudo cp ~/project-repo/configs/vm1/systemd/backup.service /etc/systemd/system/
   sudo cp ~/project-repo/configs/vm1/systemd/backup.timer /etc/systemd/system/
   sudo chmod 644 /etc/systemd/system/backup.service /etc/systemd/system/backup.timer
   sudo sed -i 's/\r$//' /etc/systemd/system/backup.service /etc/systemd/system/backup.timer
   sudo systemctl daemon-reload
   sudo systemctl enable --now backup.timer
   ```

### 5.3. Cấu Hình Cảnh Báo `msmtp` & Lịch Giám Sát `cron`
```bash
sudo cp ~/project-repo/configs/vm1/db/msmtprc.example /etc/msmtprc
sudo chmod 600 /etc/msmtprc

sudo cp ~/project-repo/configs/vm1/systemd/healthcheck.cron.example /etc/cron.d/webapp-healthcheck
sudo chmod 644 /etc/cron.d/webapp-healthcheck
sudo sed -i 's/\r$//' /etc/cron.d/webapp-healthcheck
sudo sed -i 's|^# \*/5|\*/5|' /etc/cron.d/webapp-healthcheck
sudo systemctl restart cron
```

---

## 6. Kiểm Thử Xác Minh Toàn Diện (Verification Checklist)

Chạy lần lượt các lệnh sau trên **`vm1-app`** để xác nhận toàn bộ hệ thống sẵn sàng hoạt động:

```bash
# 1. Kiểm tra trạng thái toàn bộ dịch vụ lõi
sudo systemctl is-active postgresql webapp nginx fail2ban auditd cron backup.timer

# 2. Kiểm tra cổng mạng nội bộ và công khai
sudo ss -tulpn | grep -E "2222|80|443|8000|5432"

# 3. Kiểm tra truy cập Web HTTPS qua Reverse Proxy
curl -skI [https://192.168.56.101](https://192.168.56.101) | head -n 5

# 4. Chạy thử sao lưu thủ công và xác nhận bản nén trên vm2-backup
sudo systemctl start backup.service
ssh vm2-backup "ls -lh /mnt/backup"

# 5. Chạy thử phục hồi thảm họa không cần tương tác
sudo /opt/linux-final-project/scripts/restore.sh -y

# 6. Chạy kiểm tra sức khỏe hệ thống
sudo /opt/linux-final-project/scripts/health-check.sh
```

Sau khi toàn bộ 6 bước kiểm thử đạt kết quả chuẩn, tắt an toàn hai máy ảo (`sudo poweroff`) và tạo Snapshot **`Ready-For-Demo`** trên VirtualBox Manager.