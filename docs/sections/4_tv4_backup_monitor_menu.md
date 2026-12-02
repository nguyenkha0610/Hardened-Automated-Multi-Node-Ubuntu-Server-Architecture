# 4. Sao lưu, khôi phục, giám sát và menu điều phối

**Phụ trách:** Thành viên 4 — TV4

## 4.1. Kiến trúc sao lưu và tự động hóa

Hệ thống sử dụng hai máy ảo: VM1 (`vm1-service`) chạy Nginx, ứng dụng Flask/Gunicorn và PostgreSQL; VM2 (`vm2-backup`) tiếp nhận bản sao dự phòng. Mỗi VM có ổ đĩa sao lưu riêng, định dạng ext4, được mount tại `/mnt/backup` thông qua UUID trong `/etc/fstab`. Cách tổ chức này tách dữ liệu sao lưu khỏi phân vùng hệ điều hành và duy trì điểm mount sau khi khởi động lại.

| Thành phần | Cấu hình triển khai |
|---|---|
| CSDL | PostgreSQL, `webappdb`, cổng nội bộ 5432 |
| Ứng dụng | `/opt/webapp`, cổng nội bộ 8000 |
| Kho backup | `/mnt/backup` trên VM1 và VM2 |
| Kết nối dự phòng | SSH key, `sysadmin@vm2-backup`, cổng 2222 |
| Lịch backup | 02:00 hằng ngày, múi giờ Asia/Ho_Chi_Minh |
| Retention | 7 ngày trên VM1 |
| Nhật ký | `/var/log/webapp-tools.log` |

Script `scripts/backup.sh` đọc cấu hình kết nối từ `/etc/webapp/app.env`, kiểm tra quyền thực thi, trạng thái mount, dung lượng trống và dùng `flock` để tránh chạy đồng thời với tác vụ sao lưu hoặc khôi phục khác. CSDL được xuất bằng `pg_dump` thành `db.sql`, kết hợp với thư mục ứng dụng để tạo gói `webapp_backup_YYYYMMDD_HHMMSS.tar.gz`. File được tạo trong thư mục tạm, kiểm tra bằng `gzip -t` trước khi chuyển sang tên chính thức; `umask 077` và quyền 600 hạn chế truy cập dữ liệu.

Sau khi xác minh kho dự phòng trên VM2 đã mount và có quyền ghi, script đồng bộ riêng file backup vừa tạo bằng `rsync` qua SSH, không dùng `--delete` cho kho dự phòng. Khi đồng bộ thành công, script dùng `find` để xóa các bản backup cục bộ vượt thời hạn lưu giữ. VM2 giữ bản sao độc lập; chính sách dọn dẹp riêng cho VM2 cần được thống nhất khi tích hợp để tránh đầy đĩa. Có thể dùng SHA256 để đối chiếu hai file cùng tên và xác nhận dữ liệu truyền nguyên vẹn.

Hai unit `backup.service` (kiểu `oneshot`) và `backup.timer` tự động gọi script tại `/opt/linux-final-project/scripts/backup.sh`. `RequiresMountsFor=/mnt/backup` đảm bảo phụ thuộc điểm mount; `Persistent=true` cho phép timer kích hoạt bù lịch đã bỏ lỡ. VM1 phải hoạt động để thực thi và VM2 phải sẵn sàng để nhận bản sao. Trạng thái `inactive (dead)` của service sau khi kết thúc là bình thường nếu `Result=success` và `ExecMainStatus=0`.

![Hình 4.1. Sao lưu, rsync và lịch chạy systemd timer](../images/tv4_01_backup_rsync_timer.png)

## 4.2. Quy trình khôi phục dữ liệu

Script `scripts/restore.sh` hỗ trợ chọn bản sao lưu bằng `-f`, mặc định chọn bản mới nhất theo tên file và yêu cầu xác nhận trước khi ghi đè. Script kiểm tra gzip, dùng khóa chung với backup, giải nén vào thư mục tạm và kiểm tra sự tồn tại của `db.sql`, mã nguồn và môi trường chạy ứng dụng. Chỉ sử dụng bản sao lưu đáng tin cậy do hệ thống tạo.

Quy trình diễn tập trên VM cá nhân gồm: tạm dừng timer và webapp; ghi nhận dữ liệu bảng `notes` và checksum file kiểm thử; tạo bản sao lưu mới và đối chiếu với VM2; xóa dữ liệu và file thử nghiệm đã được sao lưu; sau đó thực thi restore từ đúng bản sao đã kiểm tra. Trong lần chụp lại minh chứng, sử dụng ghi chú riêng có tiền tố `TV4 Restore Evidence` và file thử nghiệm riêng để tránh ảnh hưởng các ghi chú demo cũ.

Khi phục hồi, script dùng `psql --single-transaction -v ON_ERROR_STOP=1` để dừng và hoàn tác giao dịch SQL khi gặp lỗi. Tiếp theo, `rsync -a --delete` phục hồi thư mục `/opt/webapp` theo bản sao lưu. Webapp được khởi động lại, Health API được kiểm tra với cơ chế retry nhằm xử lý độ trễ khi Gunicorn bắt đầu lắng nghe cổng 8000. Transaction SQL không hoàn tác được thay đổi file ứng dụng; cần có bản sao an toàn trước khi diễn tập.

Tính toàn vẹn được đánh giá qua đối chiếu dữ liệu bảng `notes` trước và sau bằng `diff`, checksum SHA256 của file ứng dụng và phản hồi HTTP 200 của Health API. Bản sao từ VM2 cũng được tải về và đối chiếu với bản gốc; đây là kiểm thử lấy lại file backup, không đồng nghĩa với một lần restore trực tiếp từ VM2. Sau kiểm thử, timer được kích hoạt lại và các bản backup thật được giữ nguyên.

![Hình 4.2. Diễn tập mất dữ liệu và khôi phục](../images/tv4_02_restore_demo.png)

## 4.3. Giám sát và cảnh báo

Script `scripts/health-check.sh` thu thập thông số thực tế và so sánh với ngưỡng cấu hình được. Các tham số `-c`, `-m`, `-d`, `-s` và `-p` lần lượt điều chỉnh ngưỡng CPU, RAM, đĩa, danh sách dịch vụ và cổng TCP.

| Hạng mục | Phương pháp | Điều kiện cảnh báo mặc định |
|---|---|---|
| CPU | Hai mẫu `/proc/stat` cách nhau một giây | Trên 85% |
| RAM | `MemTotal`, `MemAvailable` | Trên 85% |
| Disk | `df -P`, `mountpoint` | Trên 85% hoặc ổ backup chưa mount |
| Ports | `ss -H -ltn` | Cổng 80, 443, 8000 hoặc 5432 không lắng nghe |
| Services | `systemctl is-active` | Nginx, webapp hoặc PostgreSQL không active |

Các vấn đề được tổng hợp, ghi log mức WARN và chuyển đến hàm `send_alert()` trong `scripts/lib/common.sh`. Hàm ưu tiên Telegram Bot API và giữ mail/msmtp làm phương thức dự phòng. Token và Chat ID được lưu tại `/etc/webapp/telegram.env` với quyền 600, chủ sở hữu root; không đưa giá trị thật vào Git.

Kịch bản kiểm thử gồm hệ thống bình thường, giảm ngưỡng RAM/đĩa để tạo cảnh báo an toàn, nhập tham số không hợp lệ và dừng thử Nginx. Khi Nginx dừng, script có thể phát hiện dịch vụ inactive và cổng 80/443 không lắng nghe, đồng thời gửi thông báo Telegram. Sau khi bật lại Nginx, hệ thống được kiểm tra với ngưỡng mặc định. Exit code 0 biểu thị trạng thái bình thường, exit code 1 biểu thị phát hiện bất thường hoặc lỗi thực thi. Hiện tại health-check gửi cảnh báo khi được gọi; chưa có lịch giám sát định kỳ riêng.

![Hình 4.3. Phát hiện sự cố và cảnh báo Telegram](../images/tv4_03_healthcheck_alert.png)

## 4.4. Menu điều phối và kiểm soát chất lượng

Script `scripts/menu.sh` cung cấp giao diện CLI tập trung, điều phối Deploy (có rollback), Backup, Restore, Health-check và Log-rotate. Menu kiểm tra quyền root, sự tồn tại và quyền thực thi của script con, xác nhận trước Deploy/Restore, kiểm tra tham số Log-rotate và xử lý lựa chọn không hợp lệ. Mã thoát của script con được ghi log để phân biệt kết quả thực thi; khi script con báo lỗi, menu vẫn cho phép tiếp tục thao tác.

Các công cụ TV4 áp dụng `#!/usr/bin/env bash`, `set -euo pipefail`, `trap` xử lý lỗi/dọn dẹp hoặc ghi nhật ký, tùy chọn `--help` và `getopts` khi phù hợp. Kiểm tra Bash syntax bằng `bash -n`, phân tích tĩnh bằng ShellCheck, đối chiếu bản triển khai bằng `cmp` và kiểm thử thực tế trên hai VM. Phạm vi rà soát chéo gồm cả `deploy.sh`, `log-rotate.sh` của TV2 và các script TV4:

```bash
shellcheck -x -P SCRIPTDIR scripts/*.sh scripts/lib/common.sh
```

![Hình 4.4. Giao diện menu và kết quả ShellCheck](../images/tv4_04_menu_shellcheck.png)

## 4.5. Tổng kết kiểm thử và bàn giao

| Hạng mục | Kết quả ghi nhận theo quá trình thực hiện |
|---|---|
| Backup, rsync, SHA256 và retention | Đã hoàn thành kiểm thử cá nhân |
| Systemd Timer và lịch sau reboot | Đã hoàn thành kiểm thử cá nhân |
| Restore CSDL và file ứng dụng | Đã hoàn thành diễn tập cá nhân |
| Health-check, Telegram Alert | Đã hoàn thành kiểm thử cá nhân |
| Menu, xử lý nhập sai và lỗi script con | Đã hoàn thành kiểm thử cá nhân |
| ShellCheck chéo TV2 và TV4 | Đối chiếu ảnh 4.4; PASS — Exit code 0 |

Bộ công cụ cung cấp quy trình sao lưu, phục hồi và giám sát tập trung trên mô hình hai VM. Môi trường VM cá nhân sử dụng Python 3.14, đã điều chỉnh phiên bản `psycopg2-binary` trong bản triển khai để tương thích; cần đối chiếu lại phiên bản Ubuntu và thư viện trên cụm demo chuẩn Ubuntu 22.04 LTS của nhóm. Deploy thật và rollback cần phối hợp kiểm thử tích hợp với TV2; phần kiểm thử cá nhân chỉ xác nhận menu gọi trợ giúp Deploy và hủy an toàn. Trước khi ghép, cần thống nhất cấu hình SSH, quyền truy cập kho backup, bí mật Telegram và chính sách lưu giữ trên VM2.

**Minh chứng bổ sung:** xem [Phụ lục ảnh kiểm thử TV4](4_tv4_phu_luc_minh_chung.md), gồm danh mục 27 ảnh chính và bổ sung. Các ảnh là minh chứng chụp lại trên môi trường đã triển khai; kết quả kiểm thử cần được đối chiếu với nội dung ảnh gốc trước khi nộp.
