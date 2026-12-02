# Checklist theo đề (đánh dấu khi có bằng chứng)

## Hệ thống & lưu trữ
- [x] Ubuntu 22.04 Server, hostname có ý nghĩa
- [x] User non-root có sudo
- [x] Phân vùng backup mount qua /etc/fstab, sống sót sau reboot
- [x] ≥ 2 VM, có sơ đồ trong báo cáo
## Bảo mật
- [x] UFW mặc định chặn vào; giải thích từng cổng mở
- [x] SSH: tắt root, khóa, đổi cổng/AllowUsers
- [x] fail2ban ban được trực tiếp
- [x] auditd theo dõi /etc/passwd, /etc/shadow
- [x] Lynis: điểm trước/sau, khắc phục ≥ 3 mục
- [x] DB chỉ nghe 127.0.0.1 (ảnh `ss -ltnp`)
- [x] app.env quyền 600 (ảnh `ls -l`)
## Web & TLS
- [x] Nginx reverse proxy + header đúng
- [x] ≥ 2 virtual host (curl -H "Host: ...")
- [x] TLS tự ký, 80→443, mở 443
## App & systemd
- [x] GET + POST hoạt động đầu-cuối
- [x] systemctl status: active + enabled
- [x] kill app → tự restart (journalctl)
## Tự động hóa & sao lưu
- [x] deploy: lỗi → rollback
- [x] backup: nén, timestamp, retention, rsync sang VM2
- [x] lịch cron/systemd timer
- [x] restore trực tiếp, dữ liệu nguyên vẹn
- [x] health-check + cảnh báo mail/msmtp thật
- [x] menu xử lý nhập sai
- [x] set -euo pipefail + trap ERR/EXIT; --help; shellcheck sạch
## Nộp bài
- [x] Báo cáo PDF 6–12 trang
- [x] README đủ: hướng, sơ đồ, phân công, tái tạo
- [x] Snapshot VM1+VM2
- [x] File MSSV1_MSSV2_MSSV3_MSSV4.tar.gz
