# 2. Reverse Proxy, TLS/HTTPS và Tự động hóa Triển khai/Log

**Phụ trách:** Thành viên 2 — Bùi Quang Tiến (MSSV: `24120462`)  
**Tệp tham chiếu:** `configs/vm1/nginx/{00-default,webapp,status}.conf`, `configs/vm1/nginx/snippets/self-signed.conf`, `configs/vm1/nginx/www/status/index.html`, `configs/vm1/nginx/gen-cert.sh`, `scripts/deploy.sh`, `scripts/log-rotate.sh`, `tests/tv2/`.

---

## 2.1. Kiến trúc Reverse Proxy và luồng xử lý request

Nginx là thành phần duy nhất của VM1 nhận kết nối từ bên ngoài (UFW chỉ mở 80/443). Ứng dụng Flask/Gunicorn của TV3 chỉ lắng nghe `127.0.0.1:8000`, nên mọi request đều phải đi qua Nginx:

```
Client ─HTTP :80─▶ Nginx ─301─▶ Client ─HTTPS :443─▶ Nginx (kết thúc TLS)
                                                        │ proxy_pass (HTTP trên loopback)
                                                        ▼
                                          gunicorn 127.0.0.1:8000 ─▶ PostgreSQL 127.0.0.1:5432
```

Vì ứng dụng chỉ thấy kết nối đến từ `127.0.0.1`, Nginx chuyển tiếp 4 header (TV3 đọc bằng `werkzeug ProxyFix`):

| Header | Giá trị | Ý nghĩa |
|---|---|---|
| `Host` | `$host` | Tên miền client yêu cầu; thiếu nó ứng dụng thấy `127.0.0.1:8000` và sinh URL sai. |
| `X-Real-IP` | `$remote_addr` | IP thật của client (ghi log, giới hạn truy cập). |
| `X-Forwarded-For` | `$proxy_add_x_forwarded_for` | Chuỗi IP đi qua các proxy, Nginx nối thêm IP client. |
| `X-Forwarded-Proto` | `$scheme` | Client dùng `https`; ứng dụng sinh link/redirect đúng giao thức. |

## 2.2. Thiết kế 2 Virtual Host và vhost mặc định

| Tệp | `server_name` | Cổng 80 | Cổng 443 |
|---|---|---|---|
| `webapp.conf` | `lab.local` | `301` → `https://$host$request_uri` | `proxy_pass http://127.0.0.1:8000` |
| `status.conf` | `status.lab.local` | `301` → HTTPS | Trang tĩnh `/var/www/status` (`try_files … =404`) |
| `00-default.conf` | `_` (`default_server`) | `444` | `444` |

Nginx chọn vhost theo `Host` (HTTP) hoặc SNI (HTTPS). Request có tên lạ hoặc truy cập thẳng bằng IP rơi vào `00-default.conf` và bị đóng kết nối bằng `444` (không gửi phản hồi), nên không vhost nào phục vụ nhầm; site `default` của Ubuntu được tắt. Mỗi vhost có log riêng (`/var/log/nginx/{webapp,status,default}.access.log`). Nginx 1.18 chưa có `ssl_reject_handshake`, nên khối 443 mặc định vẫn cần chứng chỉ.

## 2.3. TLS tự ký và chuyển hướng HTTP → HTTPS

`gen-cert.sh` tạo chứng chỉ RSA 2048, hạn 365 ngày, **SAN** `DNS:lab.local, DNS:status.lab.local` (thêm IP bằng `-i`), kèm `CA:FALSE` và `extendedKeyUsage=serverAuth`. Script **không ghi đè** khóa đang dùng; muốn tạo lại phải có `-f` và gõ `yes` (hoặc `-y`). Khóa mới được tạo trong thư mục tạm với `umask 077`, kiểm tra **cert khớp private key**, rồi mới đổi tên vào vị trí (key quyền `600`). `snippets/self-signed.conf` dùng chung cho các khối 443, chỉ bật TLS 1.2/1.3. Chuyển hướng dùng `return 301` để trình duyệt nhớ và giữ nguyên đường dẫn, tham số.

**Vì sao tự ký thay vì Let's Encrypt.** Let's Encrypt chỉ cấp chứng chỉ sau khi xác minh quyền kiểm soát tên miền qua ACME: HTTP-01 cần máy chủ ACME truy cập được `http://<tên-miền>/.well-known/acme-challenge/` từ Internet; DNS-01 cần tạo bản ghi TXT trên DNS công khai. Đồ án không đáp ứng được: `lab.local` không phải tên miền công khai (đuôi `.local` dành cho mạng nội bộ) và VM nằm sau Host-Only/NAT (`192.168.56.0/24`), cổng 80/443 không mở ra Internet.

Chứng chỉ tự ký vẫn **mã hóa** đầy đủ (cùng TLS 1.2/1.3) nhưng **không được xác thực** bởi CA mà trình duyệt tin: trình duyệt cảnh báo `NET::ERR_CERT_AUTHORITY_INVALID`, `curl` cần `-k` hoặc `--cacert`. Người dùng chỉ tin được nếu tự đối chiếu fingerprint hoặc cài chứng chỉ vào kho tin cậy, nên giải pháp này chỉ hợp với lab/demo; bước trung gian tốt hơn là **CA nội bộ**. Khi triển khai thật, chuyển sang Let's Encrypt cần: (1) tên miền công khai có bản ghi A trỏ tới IP công khai; (2) cổng 80 mở cho HTTP-01, hoặc quyền sửa DNS cho DNS-01; (3) `certbot --nginx -d <tên-miền>` rồi đổi 2 dòng `ssl_certificate*` sang `/etc/letsencrypt/live/<tên-miền>/{fullchain,privkey}.pem`; (4) giữ redirect 301 và bật `certbot.timer` để tự gia hạn (chứng chỉ hạn 90 ngày).

## 2.4. Quy trình triển khai `scripts/deploy.sh`

`deploy.sh` triển khai **cấu hình Nginx** (3 vhost, snippet TLS, trang status) và **mã nguồn ứng dụng** vào `/opt/webapp`; không tạo/sửa `webapp.service`, venv, CSDL hay `app.env` (thuộc TV1/TV3). `-n` chỉ triển khai Nginx, `-H` bỏ qua health check.

| Bước (`STAGE`) | Việc làm | Đã thay đổi hệ thống? |
|---|---|---|
| `preflight` | Kiểm tra root, lệnh cần thiết, file nguồn, user `webapp`, unit `webapp.service`; khóa `flock` chống chạy chồng; ghi lại Nginx/service đang chạy hay dừng | Chưa |
| `backup` | `tar` `/etc/nginx`, `/var/www/status`, `/opt/webapp` (**trừ `venv/`**) vào `/var/backups/webapp-deploy/<thời-điểm>/`; đọc lại bằng `tar -tf` rồi mới đặt `BACKUP_OK=1` | Chưa |
| `apply-nginx` | Cài vhost + snippet, symlink `sites-enabled`, tắt site `default`, đồng bộ trang status | **Có** (`CHANGED=1`) |
| `apply-app` | `rsync` mã nguồn; `chown webapp:webapp`, thư mục `750`, file `640`, **bỏ qua `venv/`** nên `gunicorn` giữ quyền thực thi | Có |
| `nginx-test` | `nginx -t`; lỗi thì dừng, **không reload** | Có |
| `nginx-reload` | `systemctl reload nginx`, **chờ worker mới thay worker cũ** (xem 2.7), xác nhận `active` | Có |
| `smoke-test` | Qua `127.0.0.1`: 2 vhost HTTP → `301`, `https://status.lab.local` → `200`; bắt cả cấu hình qua `nginx -t` nhưng sai hành vi | Có |
| `app-restart`, `health` | Restart `webapp`, chờ `GET /health` = `200` (10 lần thử), rồi kiểm tra đầu-cuối `https://lab.local/health` | Có |
| `finish` | Giữ `-k` bản backup mới nhất (mặc định 5). Lần deploy thất bại không dọn backup (giữ để điều tra); lần thành công kế tiếp sẽ dọn | — |

## 2.5. Cơ chế rollback

Trap `EXIT` quyết định theo trạng thái: **lỗi khi chưa thay đổi gì** (`CHANGED=0`) thì chỉ báo lỗi, không rollback, không tạo backup thừa; **đã thay đổi mà không có backup hợp lệ** (không xảy ra theo thứ tự các bước) thì thoát mã `3`, không khôi phục từ dữ liệu không chắc chắn; **đã thay đổi và có backup** thì `rollback()`:

1. Giải nén backup `/etc/nginx` vào thư mục tạm rồi đổi chỗ; bản lỗi được **dời** vào `<backup>/failed-nginx-etc` (không xóa). Khôi phục tương tự `/var/www/status`.
2. Chạy lại `nginx -t`; **chỉ reload khi cấu hình khôi phục hợp lệ** và Nginx đang chạy trước deploy (nếu trước đó dừng thì giữ dừng).
3. Ứng dụng: dời file đã deploy vào `<backup>/failed-app`, chép lại bản cũ, không đụng `venv/`. **Deploy lần đầu** không có bản cũ: thư mục mới được thu hồi, nội dung lỗi nằm trong `failed-app`; không bao giờ `rsync --delete` từ nguồn rỗng.
4. Đưa service về trạng thái trước deploy (chạy lại hoặc dừng), kiểm tra `is-active`, ghi log từng bước. Rollback đầy đủ → mã `1`; có bước rollback lỗi → mã `3` kèm đường dẫn backup để xử lý tay.

Rollback chỉ bao phủ `/etc/nginx`, `/var/www/status` và mã nguồn `/opt/webapp`; CSDL, venv, `/etc/ssl` và unit systemd không thuộc phạm vi vì deploy không sửa chúng.

## 2.6. Xoay vòng log `scripts/log-rotate.sh`

`log-rotate.sh -f <file> -n <N> [-m copy|rename] [-p "lệnh"] [-e]`: kiểm tra tham số, quyền, từ chối symlink, khóa `flock` trên file log; bỏ qua file rỗng (trừ `-e`). Thế hệ mới tên `<file>.<YYYYmmdd-HHMMSS-nano giây>.gz` nên chạy liên tiếp không trùng tên và sắp theo tên cũng là theo thời gian.

- `copy` (mặc định, *copytruncate*): `cp -p` → làm rỗng file gốc → nén bản sao. Inode giữ nguyên nên tiến trình đang mở file vẫn ghi tiếp; dòng ghi đúng lúc `cp` chạy có thể mất.
- `rename`: `mv` → tạo file mới cùng quyền/chủ → chạy `-p` (ví dụ `nginx -s reopen`) → nén. Không mất dòng nào, tiến trình ghi phải mở lại file.

Bản nén được `gzip -t`, giữ quyền/chủ của file gốc (log `640` không thành `644`). Chỉ giữ N thế hệ mới nhất và chỉ xét file đúng mẫu tên của script, không đụng `x.log.1`, `x.log.2.gz` của `logrotate` hệ thống. Nếu user thường không ghi được log chung `/var/tmp/webapp-tools.log` (do root tạo), script ghi vào `${TMPDIR:-/tmp}/webapp-tools.<user>.log`. Ví dụ: `sudo scripts/log-rotate.sh -f /var/log/nginx/webapp.access.log -n 7 -m rename -p "nginx -s reopen"`.

## 2.7. Kết quả kiểm thử

Trên VM lab Ubuntu 22.04.5 (Nginx 1.18.0, OpenSSL 3.0.2, ShellCheck 0.8.0, IP `192.168.56.42`); tầng ứng dụng/CSDL dựng bằng **nguyên văn** file của TV3 (`tests/tv2/lab_setup_tv3_stack.sh`). Kết quả cuối, 30/11/2026:

| Bộ kiểm thử | Nội dung chính | Kết quả |
|---|---|---|
| `shellcheck -x` | 3 script + `tests/tv2/*.sh` | 0 cảnh báo |
| `gen-cert.sh` | key `600`, cert khớp key, SAN, không ghi đè khi thiếu `-f`/xác nhận (cả qua TTY), chặn IP sai | 20/20 |
| `test_nginx.sh` | 301 + `Location` 2 vhost, status `200`/`404`, proxy + 4 header (backend echo), Host lạ → `444`, lệnh của `DEMO_SCRIPT.md` (`curl -k -H "Host: status.lab.local" https://<IP>` → `200`), SAN, TLS 1.2/1.3, từ chối TLS 1.1 | 25/25 (echo) · 19/19 (app TV3) |
| `test_log_rotate.sh` | tham số sai, symlink, file rỗng, N=3 sau 7 lần xoay, thứ tự/nội dung, quyền `640`, file lạ, chạy liên tiếp, `flock`, log chung không ghi được | 25/25 |
| `test_deploy.sh` | 14 kịch bản: deploy Nginx/đầy đủ, lặp lại, config sai cú pháp, config qua `nginx -t` nhưng sai hành vi, reload lỗi, lỗi trước khi thay đổi, chạy chồng, không root, app lỗi cú pháp, CSDL không lên (`503`), dữ liệu CSDL nguyên vẹn, deploy lần đầu lỗi, giữ `-k` backup | 43/43 (×2) |

Từ máy host (client thật): ứng dụng nhận kết nối từ `127.0.0.1` nhưng `X-Real-IP`/`X-Forwarded-For` = `192.168.56.1`, đúng mục 2.1; `curl` không có `-k` bị từ chối (mã `60`), dùng `--cacert` thì xác minh thành công.

Kiểm thử hồi quy riêng cho các lỗi đã sửa (19/19): lặp 5 lần deploy cấu hình sai hành vi (lần nào cũng bị bắt, rollback, status `200` ngay); 7 kiểu IP sai bị chặn trước khi gọi OpenSSL; nạp `schema.sql` qua stdin (tái hiện được lỗi cũ `Permission denied` với `psql -f`). Ngoài ra đã thử cố ý áp cấu hình mạng sai trên VM lab: timer tự khôi phục đưa IP `192.168.56.42` trở lại sau ~150 giây.

**Lỗi do kiểm thử phát hiện và đã sửa.** (1) `systemctl reload nginx` trả về ngay sau khi gửi tín hiệu, Nginx tạo worker mới **trước** khi worker cũ ngừng nhận kết nối; smoke test có thể gặp worker cũ và coi cấu hình lỗi là thành công (đã tái hiện bằng kịch bản 4). `reload_nginx` nay chờ đến khi có worker mới **và** mọi worker cũ đã thoát/`shutting down`. (2) `log-rotate.sh` chạy bằng user thường bị `set -e` dừng giữa chừng khi `tee` không ghi được log chung; đã thêm log dự phòng.

**Mất log khi xoay** (ghi liên tục, nhiều lần xoay trong lúc ghi): `rename` đủ 5000/5000 dòng qua 12 lần xoay, không lặp; `copy` đủ 5000/5000 khi ghi có nhịp, nhưng 2965/3000 (mất ~1,2%) khi ghi liên tục tốc độ tối đa — giới hạn vốn có của *copytruncate*.

**Phối hợp TV3:** `webapp.service` có `Wants=postgresql.service`, nên restart ứng dụng sẽ tự bật lại PostgreSQL đang dừng; để kiểm thử nhánh "CSDL không lên" cần tạm `mask --runtime` unit cluster.

> ![HTTP 301 → HTTPS cho 2 vhost, chứng chỉ tự ký](../images/tv2_01_https_vhost.png)  
> *Hình 2.1: `nginx -t`; cả `lab.local` và `status.lab.local` chuyển hướng 301 sang HTTPS; status `200`, `/health` qua proxy `200`; Host lạ bị đóng kết nối (444); subject, SAN, hạn chứng chỉ và bắt tay TLSv1.3 (`self-signed certificate`).*

> ![deploy.sh thành công và tự rollback khi config lỗi](../images/tv2_02_deploy_rollback.png)  
> *Hình 2.2: Trên: `deploy.sh` đầy đủ, health `200`. Dưới: directive sai → `nginx -t` thất bại → rollback `/etc/nginx`, trang status, mã nguồn và service; sau đó `nginx -t` OK, status `200`.*

> ![log-rotate.sh giữ đúng 3 thế hệ](../images/tv2_03_log_rotate.png)  
> *Hình 2.3: 3 bản `.gz` sau 3 lần xoay; lần thứ 4 tạo bản mới, xóa bản cũ nhất, vẫn giữ 3/3; bản mới nhất chứa đúng dữ liệu vòng 4.*

## 2.8. Giới hạn và hướng cải tiến

- Chứng chỉ tự ký bị trình duyệt cảnh báo; nên dùng CA nội bộ, hoặc Let's Encrypt khi có tên miền công khai (2.3).
- Chế độ `copy` có thể mất một ít log khi tiến trình ghi liên tục; với Nginx nên dùng `-m rename -p "nginx -s reopen"`.
- `deploy.sh` restart Gunicorn nên ứng dụng gián đoạn vài giây; có thể dùng reload (HUP) nếu TV3 bổ sung `ExecReload` trong `webapp.service`.
- Rollback không bao phủ thay đổi lược đồ CSDL; nếu có migration cần backup CSDL (`backup.sh` của TV4) trước khi deploy.
