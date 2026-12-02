# Thành phần 1: Hạ tầng, Mạng & Gia cố Bảo mật Lõi

## 1. Kiến trúc cụm 2 máy ảo & Mạng nội bộ
Hệ thống triển khai trên Oracle VirtualBox gồm 2 máy ảo chạy **Ubuntu 22.04 LTS Server** (không giao diện đồ họa), quản trị hoàn toàn qua tài khoản non-root `sysadmin` có quyền `sudo`:
* **VM1 (`vm1-app`):** Máy chủ dịch vụ chính (2 vCPU, 4GB RAM, ổ OS 20GB `/dev/sda`, ổ dữ liệu phụ 10GB `/dev/sdb` mount tại `/mnt/backup`).
* **VM2 (`vm2-backup`):** Máy nhận bản sao lưu từ xa & Bastion (1 vCPU, 2GB RAM, ổ OS 15GB `/dev/sda`, ổ dữ liệu phụ 10GB `/dev/sdb` mount tại `/mnt/backup`).

Mỗi máy ảo sử dụng 2 giao diện mạng:
* **Adapter 1 (`enp0s3` – NAT):** Kết nối Internet để cài đặt gói phần mềm và cập nhật hệ thống.
* **Adapter 2 (`enp0s8` – Host-Only `192.168.56.0/24`):** Mạng nội bộ cô lập giữa máy Host (`192.168.56.1`), `vm1-app` (`192.168.56.101`) và `vm2-backup` (`192.168.56.102`).
* **Lưu trữ bền vững (`/etc/fstab`):** Phân vùng `/dev/sdb1` (ext4) được khai báo bằng `UUID` với tùy chọn `defaults,nofail` trong `/etc/fstab` nhằm đảm bảo tự động mount vào `/mnt/backup` sau mỗi lần khởi động lại mà không phụ thuộc thứ tự nhận diện thiết bị `/dev/sdX`.

## 2. Chính sách tường lửa UFW
Cả 2 máy ảo thiết lập chính sách mặc định **chặn toàn bộ lưu lượng chiều vào (`default deny incoming`)** và cho phép chiều ra (`default allow outgoing`):
* **Trên `vm1-app`:** Chỉ mở đúng 3 cổng:
  * `2222/tcp`: Quản trị từ xa qua SSH cổng tùy chỉnh.
  * `80/tcp`: Tiếp nhận lưu lượng HTTP để Nginx chuyển hướng 301 sang HTTPS.
  * `443/tcp`: Tiếp nhận lưu lượng HTTPS từ client tới Nginx Reverse Proxy.
  * *Lý do không mở cổng `8000` (App) và `5432`/`3306` (CSDL):* Ứng dụng và CSDL chỉ lắng nghe trên `127.0.0.1`, mọi truy cập từ bên ngoài bắt buộc đi qua lớp bảo vệ và TLS của Nginx.
* **Trên `vm2-backup`:** Chỉ mở cổng `2222/tcp` giới hạn nguồn từ dải mạng nội bộ `192.168.56.0/24` phục vụ đồng bộ `rsync` qua SSH từ `vm1-app`.

## 3. Gia cố SSH & Đánh đổi bảo mật
Cấu hình `/etc/ssh/sshd_config` trên cả 2 VM được siết chặt:
* `Port 2222`: Đổi khỏi cổng mặc định `22` để giảm nhiễu từ các công cụ quét tự động.
* `PermitRootLogin no`: Cấm đăng nhập trực tiếp bằng tài khoản `root`.
* `PubkeyAuthentication yes`: Bật xác thực bằng khóa mật mã Ed25519 phục vụ kết nối tự động không mật khẩu cho `rsync` từ `vm1-app` sang `vm2-backup`.
* `AllowUsers sysadmin` & `MaxAuthTries 3`: Chỉ cho phép duy nhất tài khoản `sysadmin` đăng nhập SSH và giới hạn tối đa 3 lần thử mỗi phiên.
* **Đánh đổi bảo mật (`PasswordAuthentication yes`):** Tham số xác thực bằng mật khẩu tạm thời được giữ bật để phục vụ kịch bản mô phỏng tấn công dò mật khẩu kích hoạt `fail2ban` trực tiếp khi demo. Trong môi trường vận hành thực tế, tham số này cần đặt thành `no` để loại bỏ hoàn toàn nguy cơ tấn công brute-force.

## 4. Giám sát xâm nhập (`fail2ban`) & Kiểm toán hệ thống (`auditd`)
* **`fail2ban` (`/etc/fail2ban/jail.local`):** Kích hoạt jail `[sshd]` theo dõi `/var/log/auth.log` trên cổng `2222`, tự động chặn IP nguồn trong `10m` (`bantime`) nếu đăng nhập sai quá `3` lần (`maxretry`) trong vòng `10m` (`findtime`).
* **`auditd` (`/etc/audit/rules.d/audit.rules`):** Theo dõi toàn bộ thao tác đọc, ghi và thay đổi thuộc tính (`-p rwa`) đối với hai tệp định danh nhạy cảm `/etc/passwd` (key `identity_passwd`) và `/etc/shadow` (key `identity_shadow`), truy xuất được dấu vết chi tiết qua `ausearch -i`.

## 5. Đánh giá bảo mật với Lynis & Các mục đã khắc phục
* **Điểm Hardening Index trước khi tối ưu:** `[Điền điểm từ ~/lynis-before.txt]`
* **Điểm Hardening Index sau khi tối ưu:** `[Điền điểm từ ~/lynis-after.txt]`
* **4 hạng mục cảnh báo đã khắc phục:**
  1. Thiết lập thông báo cảnh báo pháp lý (Legal Banner) tại `/etc/issue` và `/etc/issue.net` (`BANN-7126`, `BANN-7130`).
  2. Gia cố các tham số nhân Linux chống giả mạo IP, vô hiệu hóa ICMP redirect và ẩn con trỏ kernel trong `/etc/sysctl.d/99-hardening.conf` (`KRNL-6000`).
  3. Siết chặt quyền tạo tệp mặc định `UMASK 027` và đặt số vòng băm tối thiểu `SHA_CRYPT_MIN_ROUNDS 5000` trong `/etc/login.defs` (`AUTH-9230`, `AUTH-9328`).
  4. Vô hiệu hóa các module hệ thống tệp cũ không sử dụng (`cramfs`, `freevxfs`, `hfs`, `hfsplus`, `udf`) trong `/etc/modprobe.d/hardening.conf` (`STRG-1840`).
