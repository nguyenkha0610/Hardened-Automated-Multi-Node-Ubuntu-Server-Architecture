# Phụ lục minh chứng kiểm thử — TV4

Phụ lục của [báo cáo thành viên 4](4_tv4_backup_monitor_menu.md). Danh mục gồm 27 ảnh theo danh sách chụp lại. Bốn ảnh chính được nhúng trong báo cáo; 23 ảnh bổ sung được trình bày ở đây. Tên và mô tả là mục tiêu minh chứng; chỉ xác nhận kết quả sau khi kiểm tra ảnh gốc.

## Ảnh bắt buộc (đã nhúng trong báo cáo)

- [Sao lưu, đồng bộ VM2 và lịch timer](../images/tv4_01_backup_rsync_timer.png)
- [Diễn tập mất và khôi phục dữ liệu](../images/tv4_02_restore_demo.png)
- [Giám sát sự cố và cảnh báo Telegram](../images/tv4_03_healthcheck_alert.png)
- [Menu quản trị và ShellCheck](../images/tv4_04_menu_shellcheck.png)

## A. Hạ tầng và môi trường

**Thông tin hệ điều hành, mạng và tài khoản VM1**

![Thông tin hệ điều hành, mạng và tài khoản VM1](../images/tv4_05_vm1_environment.png)

**Thông tin môi trường VM2**

![Thông tin môi trường VM2](../images/tv4_06_vm2_environment.png)

**Ổ đĩa, điểm mount và fstab**

![Ổ đĩa, điểm mount và fstab](../images/tv4_07_storage_fstab.png)

**Kết nối SSH VM1 → VM2**

![Kết nối SSH VM1 → VM2](../images/tv4_08_ssh_connection.png)

**PostgreSQL và các dịch vụ ứng dụng**

![PostgreSQL và các dịch vụ ứng dụng](../images/tv4_09_database_webapp.png)


## B. Sao lưu và phục hồi

**Kiểm tra nội dung file backup và SHA256**

![Kiểm tra nội dung file backup và SHA256](../images/tv4_10_backup_integrity.png)

**Kiểm thử retention 7 ngày**

![Kiểm thử retention 7 ngày](../images/tv4_11_backup_retention.png)

**Dữ liệu trước sự cố**

![Dữ liệu trước sự cố](../images/tv4_02a_restore_before.png)

**Dữ liệu và file thử nghiệm sau khi xóa**

![Dữ liệu và file thử nghiệm sau khi xóa](../images/tv4_02b_restore_data_loss.png)

**Khôi phục dữ liệu — phần 1**

![Khôi phục dữ liệu — phần 1](../images/tv4_02c_restore_success_1.png)

**Khôi phục dữ liệu — phần 2**

![Khôi phục dữ liệu — phần 2](../images/tv4_02c_restore_success_2.png)

**Tải bản sao từ VM2 và đối chiếu**

![Tải bản sao từ VM2 và đối chiếu](../images/tv4_12_remote_recovery.png)


## C. Giám sát và cảnh báo

**Health-check ở trạng thái bình thường**

![Health-check ở trạng thái bình thường](../images/tv4_13_healthcheck_normal.png)

**Cảnh báo vượt ngưỡng tài nguyên**

![Cảnh báo vượt ngưỡng tài nguyên](../images/tv4_14_telegram_threshold.png)


## D. Kiểm thử menu

**Xử lý lựa chọn không hợp lệ**

![Xử lý lựa chọn không hợp lệ](../images/tv4_04a_menu_invalid.png)

**Gọi chức năng Backup**

![Gọi chức năng Backup](../images/tv4_04b_menu_backup.png)

**Gọi Restore và kiểm tra xác nhận/hủy**

![Gọi Restore và kiểm tra xác nhận/hủy](../images/tv4_04c_menu_restore.png)

**Gọi Health-check**

![Gọi Health-check](../images/tv4_04d_menu_healthcheck.png)

**Kiểm tra điều phối Deploy (không xác nhận deploy thật)**

![Kiểm tra điều phối Deploy (không xác nhận deploy thật)](../images/tv4_04e_menu_deploy.png)

**Thoát menu**

![Thoát menu](../images/tv4_04f_menu_exit.png)


## E. Bảo mật và kiểm tra cuối

**Kiểm tra quyền file nhạy cảm và dịch vụ**

![Kiểm tra quyền file nhạy cảm và dịch vụ](../images/tv4_15_security_permissions.png)

**Kiểm tra tổng thể hai VM**

![Kiểm tra tổng thể hai VM](../images/tv4_16_final_system_check.png)

**Nhật ký các công cụ**

![Nhật ký các công cụ](../images/tv4_17_system_logs.png)
