#!/usr/bin/env python3
"""tests/tv2/echo_backend.py - Backend GIẢ LẬP chỉ dùng cho kiểm thử của TV2.

Lắng nghe 127.0.0.1:8000 và trả về JSON các header nhận được, để chứng minh Nginx
chuyển tiếp đúng Host / X-Real-IP / X-Forwarded-For / X-Forwarded-Proto.
KHÔNG phải ứng dụng thật (ứng dụng thật là app/app.py của TV3). Chỉ chạy khi cổng 8000 trống.
"""
import json
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer

WANTED = ("Host", "X-Real-IP", "X-Forwarded-For", "X-Forwarded-Proto")


class Echo(BaseHTTPRequestHandler):
    def do_GET(self):  # noqa: N802 (tên do http.server quy định)
        body = json.dumps(
            {
                "backend": "tv2-echo-stub",
                "path": self.path,
                "client_addr": self.client_address[0],
                "headers": {k: self.headers.get(k) for k in WANTED},
            }
        ).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, fmt, *args):
        sys.stderr.write("echo-stub: " + (fmt % args) + "\n")


if __name__ == "__main__":
    HTTPServer(("127.0.0.1", 8000), Echo).serve_forever()
