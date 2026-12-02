# Hệ Thống Máy Chủ Linux Đa Nút Tăng Cường Bảo Mật & Tự Động Hóa Vận Hành

> **Đồ án cuối kỳ – Môn: Hệ điều hành Linux & Ứng dụng**  
> **Trường Đại học Khoa học Tự nhiên, ĐHQG-HCM – Khoa Công nghệ Thông tin**

---

## 1. Hướng Đồ Án Đã Chọn & Mục Tiêu

Nhóm lựa chọn triển khai **Dự án hợp nhất trên kiến trúc máy chủ Linux đa nút (Multi-Node Ubuntu Server 22.04 LTS)**, xây dựng một hệ thống web hoàn chỉnh có khả năng chịu lỗi, gia cố bảo mật nhiều lớp và tự động hóa toàn bộ vòng đời vận hành:

* **Nền tảng ảo hóa & Hệ điều hành:** Oracle VM VirtualBox, chạy 02 máy ảo **Ubuntu Server 22.04 LTS** (không giao diện đồ họa).
* **Thành phần 1 – Hạ tầng, Web & Bảo mật:** Tách biệt máy chủ dịch vụ (`vm1-app`) và máy chủ lưu trữ sao lưu (`vm2-backup`); triển khai Nginx Reverse Proxy phục vụ $\ge 2$ Virtual Host (`app` + `status` page) qua giao thức **HTTPS (TLS tự ký)**, chuyển hướng tự động `HTTP -> HTTPS`; gia cố hệ thống toàn diện bằng **UFW**, **SSH Key/Port Hardening**, **Fail2Ban**, **Auditd** và **Lynis**.
* **Thành phần 2 – Ứng dụng & Cơ sở dữ liệu:** Ứng dụng web **Python Flask** chạy qua **Gunicorn** dưới sự quản lý của `systemd` (`Restart=on-failure`, tách bí mật ra `EnvironmentFile`), kết nối tới **PostgreSQL 14** chỉ lắng nghe trên `127.0.0.1:5432` với tài khoản đặc quyền tối thiểu (`webapp_user`).
* **Thành phần 3 – Vận hành & Tự động hóa:** Bộ công cụ **Bash CLI** chuẩn hóa (`set -euo pipefail`, `trap`, `getopts`, `--help`, vượt qua `shellcheck`), cung cấp menu điều phối tập trung cho các tác vụ: triển khai an toàn có rollback (`deploy.sh`), sao lưu nén theo lịch `systemd timer` và đồng bộ `rsync` sang VM2 kèm chính sách lưu giữ 7 ngày (`backup.sh`), phục hồi thảm họa (`restore.sh`), giám sát tài nguyên/dịch vụ kèm cảnh báo (`health-check.sh`) và xoay vòng log (`log-rotate.sh`).

---

## 2. Kiến Trúc & Sơ Đồ Kết Nối Hệ Thống

### 2.1. Thông số kỹ thuật các máy ảo (VM)

| Máy ảo (Hostname) | Vai trò | IP Host-Only (`enp0s8`) | IP NAT (`enp0s3`) | Phân vùng dữ liệu (`/etc/fstab`) | Dịch vụ & Cổng lắng nghe |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **`vm1-app`** | Application, Reverse Proxy & Automation Node | `192.168.56.101/24` | DHCP (Internet) | `/dev/sdb1` (10GB ext4) $\rightarrow$ `/mnt/backup` | • Công khai (UFW): `2222` (SSH), `80` (HTTP), `443` (HTTPS)<br>• Nội bộ (`127.0.0.1`): `8000` (Gunicorn), `5432` (PostgreSQL) |
| **`vm2-backup`** | Off-site Backup Storage Node | `192.168.56.102/24` | DHCP (Internet) | `/dev/sdb1` (10GB ext4) $\rightarrow$ `/mnt/backup` | • Nội bộ dải `192.168.56.0/24`: `2222` (SSH/Rsync) |

### 2.2. Sơ đồ luồng dữ liệu & kiến trúc mạng

```text
+-----------------------------------------------------------------------------------+
|                               MÁY THẬT (HOST - WINDOWS)                           |
|                     Trình duyệt / curl  |  SSH Client (Port 2222)                 |
+------------------------------------+------------------------+---------------------+
                                     | HTTPS (443)            | SSH (2222)
                                     v                        v
+-----------------------------------------------------------------------------------+
|  VM1: vm1-app (192.168.56.101) - [UFW: Default Deny | Allow 2222, 80, 443]        |
|                                                                                   |
|  +-----------------------------------------------------------------------------+  |
|  | Nginx Reverse Proxy (TLS Self-Signed, HTTP 301 -> HTTPS 443)                |  |
|  |  ├── Virtual Host 1 (webapp.conf):   /        -> proxy_pass 127.0.0.1:8000  |  |
|  |  └── Virtual Host 2 (status.conf):   /status  -> /var/www/status/index.html |  |
|  +--------------------------------------+--------------------------------------+  |
|                                         | HTTP (127.0.0.1:8000)                   |
|                                         v                                         |
|  +-----------------------------------------------------------------------------+  |
|  | Web Application: Python Flask + Gunicorn (systemd: webapp.service)          |  |
|  |  └── User: webapp (non-login) | Secrets: /etc/webapp/app.env (chmod 640)    |  |
|  +--------------------------------------+--------------------------------------+  |
|                                         | TCP (127.0.0.1:5432 - scram-sha-256)    |
|                                         v                                         |
|  +-----------------------------------------------------------------------------+  |
|  | Database: PostgreSQL 14 (DB: webappdb | Role: webapp_user - No Superuser)   |  |
|  +-----------------------------------------------------------------------------+  |
|                                                                                   |
|  [Bảo mật] Fail2Ban (sshd:2222) | Auditd (/etc/passwd, /etc/shadow) | Lynis       |
|  [Tự động] menu.sh | deploy.sh | backup.sh (systemd timer) | restore.sh           |
|            health-check.sh (cron + msmtp alert) | log-rotate.sh                   |
+-----------------------------------------+-----------------------------------------+
                                          | rsync over SSH (Port 2222, Ed25519 Key)
                                          v
+-----------------------------------------------------------------------------------+
|  VM2: vm2-backup (192.168.56.102) - [UFW: Allow 2222 from 192.168.56.0/24]        |
|                                                                                   |
|  +-----------------------------------------------------------------------------+  |
|  | Kho lưu trữ sao lưu tập trung: /mnt/backup (/dev/sdb1 - ext4)               |  |
|  |  └── webapp_backup_YYYYMMDD_HHMMSS.tar.gz (Chính sách lưu giữ 7 ngày)       |  |
|  +-----------------------------------------------------------------------------+  |
+-----------------------------------------------------------------------------------+
```

---

## 3. Bảng Phân Công Thành Viên

| STT | MSSV | Thành phần phụ trách (Theo đề bài) | Nhiệm vụ chi tiết & Sản phẩm bàn giao |
| :--- | :--- | :--- | :--- |
| 1 | `24120329` | **Hạ tầng, Mạng & Gia cố Bảo mật** (Nền tảng & Mục 3) | Thiết lập 2 VM VirtualBox, cấu hình mạng tĩnh Netplan, phân vùng `/mnt/backup` qua `/etc/fstab`, SSH Key-based Auth (cổng `2222`), cấu hình UFW, Fail2Ban, Auditd và tối ưu điểm gia cố Lynis. |
| 2 | `24120462` | **Reverse Proxy & Bảo mật Web TLS** (Mục 3 & Mục 6) | Sinh chứng chỉ TLS tự ký OpenSSL, cấu hình Nginx Reverse Proxy với $\ge 2$ Virtual Host (`webapp.conf`, `status.conf`), chuyển hướng `HTTP -> HTTPS`, thiết lập các security headers. |
| 3 | `24120478` | **Ứng dụng Web, CSDL & Dịch vụ `systemd`** (Mục 4) | Phát triển ứng dụng Flask + Gunicorn, thiết kế schema và phân quyền tối thiểu PostgreSQL (`webapp_user`), cấu hình `webapp.service` (`Restart=on-failure`, `EnvironmentFile`), kiểm thử sự cố tiến trình. |
| 4 | `24120342` | **Sao lưu, Khôi phục & Tự động hóa Vận hành** (Mục 2.3, 2.4 & Mục 5) | Xây dựng bộ công cụ Bash CLI (`menu.sh`, `deploy.sh`, `backup.sh`, `restore.sh`, `health-check.sh`, `log-rotate.sh`), cấu hình `systemd timer`, `rsync` sang VM2, cảnh báo `msmtp` và kiểm tra sạch `shellcheck`. |

---

## 4. Cấu Trúc Thư Mục Dự Án

```text
.
├── README.md                          # Tài liệu tổng quan kiến trúc, phân công & hướng dẫn tái tạo
├── app/                               # Mã nguồn ứng dụng web Python Flask & schema CSDL
│   ├── app.py                         # Ứng dụng Flask (endpoints: /, /health, /api/notes)
│   ├── requirements.txt               # Thư viện Python (Flask, Gunicorn, psycopg2-binary)
│   ├── schema.sql                     # Khởi tạo bảng notes và ràng buộc dữ liệu
│   └── .env.example                   # Mẫu biến môi trường kết nối CSDL
├── configs/                           # Toàn bộ tệp cấu hình dịch vụ thật của hệ thống
│   └── vm1/
│       ├── db/                        # postgresql-bind.conf, pg_hba.conf, setup.sql, msmtprc.example
│       ├── nginx/                     # 00-default.conf, webapp.conf, status.conf, gen-cert.sh, snippets/
│       ├── security/                  # jail.local (Fail2Ban), audit.rules (Auditd)
│       ├── systemd/                   # webapp.service, backup.service, backup.timer, healthcheck.cron.example
│       └── system/                    # 01-hostonly.yaml (Netplan), 99-hardening.conf (Kernel/Sysctl)
├── scripts/                           # Bộ công cụ Bash tự động hóa vận hành (đã qua shellcheck)
│   ├── lib/common.sh                  # Thư viện dùng chung (logging, error trap, kiểm tra quyền)
│   ├── menu.sh                        # Menu CLI tương tác điều phối toàn bộ công cụ
│   ├── deploy.sh                      # Triển khai ứng dụng & cấu hình an toàn (có rollback tự động)
│   ├── backup.sh                      # Dump PostgreSQL + nén mã nguồn + retention 7 ngày + rsync sang VM2
│   ├── restore.sh                     # Khôi phục toàn vẹn CSDL và mã nguồn từ bản sao lưu
│   ├── health-check.sh                # Giám sát CPU, RAM, Disk, Port, Service & gửi cảnh báo
│   └── log-rotate.sh                  # Xoay vòng, nén log và dọn dẹp theo số thế hệ lưu giữ
└── docs/                              # Báo cáo kỹ thuật & tài liệu hướng dẫn chi tiết
    ├── Report_24120329_24120462_24120478_24120342.pdf  # Báo cáo kỹ thuật chính thức (PDF)
    ├── REBUILD.md                     # Hướng dẫn từng bước dựng lại hệ thống từ đầu
    ├── CHECKLIST.md                   # Bảng kiểm đối chiếu các tiêu chí chấm điểm
    ├── DEMO_SCRIPT.md                 # Kịch bản trình diễn trực tiếp 12-15 phút
    ├── evidence/                      # Kết quả quét Lynis trước và sau khi gia cố
    └── images/                        # Ảnh chụp màn hình minh chứng kiểm thử hệ thống
```

---

## 5. Hướng Dẫn Tái Tạo Hệ Thống Từ Đầu (Quick Rebuild)

Chi tiết đầy đủ từng lệnh cấu hình từ máy ảo trống được trình bày trong tệp **[`docs/REBUILD.md`](docs/REBUILD.md)**. Tóm tắt 5 bước triển khai chính:

1. **Khởi tạo 2 máy ảo Ubuntu 22.04 Server (`vm1-app` & `vm2-backup`):**
   * Cấu hình 2 card mạng (NAT + Host-only `192.168.56.101` và `192.168.56.102`), định dạng ổ đĩa thứ hai `/dev/sdb1` (`ext4`) và gắn tự động vào `/mnt/backup` trong `/etc/fstab`.
   * Tạo khóa SSH `ed25519` trên `vm1-app` và sao chép sang `vm2-backup` để đồng bộ `rsync` không cần mật khẩu.

2. **Gia cố bảo mật nền tảng trên cả 2 VM:**
   * Đổi cổng SSH sang `2222`, vô hiệu hóa `PermitRootLogin`, giới hạn `AllowUsers sysadmin`.
   * Kích hoạt tường lửa `ufw` mặc định chặn chiều vào (`default deny incoming`), chỉ mở cổng `2222, 80, 443` trên `vm1-app` và `2222` (từ `192.168.56.0/24`) trên `vm2-backup`.
   * Cài đặt `fail2ban` bảo vệ SSH, nạp luật `auditd` giám sát `/etc/passwd` và `/etc/shadow`, áp dụng các khuyến nghị gia cố từ `lynis`.

3. **Triển khai PostgreSQL 14 & Web App (`vm1-app`):**
   * Nạp cấu hình `configs/vm1/db/` để khóa PostgreSQL chỉ nghe tại `127.0.0.1:5432`, chạy `setup.sql` và `app/schema.sql` tạo DB `webappdb` cùng role `webapp_user` không có quyền Superuser.
   * Cài đặt mã nguồn `app/` vào `/opt/webapp`, cấu hình bí mật kết nối tại `/etc/webapp/app.env` (`chmod 640`), kích hoạt dịch vụ `webapp.service`.

4. **Cấu hình Nginx Reverse Proxy & TLS (`vm1-app`):**
   * Chạy `configs/vm1/nginx/gen-cert.sh` tạo chứng chỉ tự ký, nạp cấu hình Virtual Host từ `configs/vm1/nginx/` vào `/etc/nginx/conf.d/` và khởi động lại Nginx.

5. **Kích hoạt bộ công cụ tự động hóa (`vm1-app`):**
   * Sao chép `scripts/` vào `/opt/linux-final-project/scripts/`, cấp quyền thực thi `chmod 755`.
   * Kích hoạt `backup.timer` chạy sao lưu định kỳ lúc 02:00 hằng ngày và nạp lịch `cron` chạy `health-check.sh` mỗi 5 phút.

---

## 6. Kiểm Thử Xác Minh Nhanh (Verification)

Sau khi triển khai, chạy các lệnh sau trên `vm1-app` để xác minh toàn bộ hệ thống hoạt động ổn định:

```bash
# 1. Kiểm tra trạng thái toàn bộ dịch vụ lõi
sudo systemctl is-active postgresql webapp nginx fail2ban auditd cron backup.timer

# 2. Kiểm tra phân quyền cổng mạng (8000 và 5432 chỉ nghe trên localhost)
sudo ss -tulpn | grep -E "2222|80|443|8000|5432"

# 3. Kiểm tra giao tiếp HTTPS qua Nginx Reverse Proxy
curl -skI https://192.168.56.101 | head -n 5

# 4. Kiểm tra sao lưu tự động sang vm2-backup & khôi phục dữ liệu
sudo systemctl start backup.service && ssh vm2-backup "ls -lh /mnt/backup"
sudo /opt/linux-final-project/scripts/restore.sh -y

# 5. Mở menu điều phối tập trung hoặc kiểm tra sức khỏe hệ thống
sudo /opt/linux-final-project/scripts/health-check.sh
sudo /opt/linux-final-project/scripts/menu.sh
```