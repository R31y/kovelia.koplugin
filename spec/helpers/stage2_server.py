"""Loopback HTTP/1.1 server for the Stage 2 worker tests.

Keep-alive by default; records connections and, per path, whether an Authorization header came in.
argv: port_file stats_file
"""
import gzip
import hashlib
import http.server
import json
import os
import socketserver
import sys
import threading
import time

port_file, stats_file = sys.argv[1], sys.argv[2]
lock = threading.Lock()
stats = {"connections": 0, "requests": 0, "auth": {}, "paths": []}


def volume_bytes(size):
    block = hashlib.sha256(b"kovelia-volume").digest() * 2048  # 64 KiB of fixed bytes
    out = bytearray()
    while len(out) < size:
        out += block
    return bytes(out[:size])


VOLUME = volume_bytes(4 * 1024 * 1024)
stats["volume_sha256"] = hashlib.sha256(VOLUME).hexdigest()
stats["slow_sha256"] = hashlib.sha256(VOLUME[:2 * 1024 * 1024]).hexdigest()


def save():
    with open(stats_file + ".tmp", "w") as fp:
        json.dump(stats, fp)
    os.replace(stats_file + ".tmp", stats_file)


class Server(socketserver.ThreadingMixIn, http.server.HTTPServer):
    allow_reuse_address = True
    daemon_threads = True

    def get_request(self):
        conn, addr = super().get_request()
        with lock:
            stats["connections"] += 1
            save()
        return conn, addr


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def reply(self, status, body=b"", headers=None):
        self.send_response(status)
        for k, v in (headers or {}).items():
            self.send_header(k, v)
        if "Transfer-Encoding" not in (headers or {}):
            self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if body:
            self.wfile.write(body)

    def record(self):
        path = self.path.split("?")[0]
        with lock:
            stats["requests"] += 1
            stats["paths"].append(path)
            stats["auth"][path] = self.headers.get("Authorization") or ""
            save()
        return path

    def do_PUT(self):
        path = self.record()
        length = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(length)
        if path == "/api/write-redirect":
            return self.reply(302, b"", {"Location": "/api/elsewhere"})
        self.reply(200, b"put:" + body)

    def do_GET(self):
        path = self.record()
        if path.startswith("/api/item/"):
            return self.reply(200, ("ok:" + path).encode())
        if path == "/api/gzip":
            plain = ("Kovelia 压缩测试 0123456789\n" * 2000).encode("utf-8")
            gz = gzip.compress(plain)
            self.send_response(200)
            self.send_header("Content-Encoding", "gzip")
            self.send_header("Transfer-Encoding", "chunked")
            self.end_headers()
            mid = len(gz) // 2
            for part in (gz[:mid], gz[mid:]):
                self.wfile.write(f"{len(part):x}\r\n".encode() + part + b"\r\n")
            self.wfile.write(b"0\r\n\r\n")
            return
        if path == "/api/big-json":
            items = [{"chapterId": str(i), "titleZh": "第%d话 合成标题" % i} for i in range(3000)]
            return self.reply(200, json.dumps({"toc": items}, ensure_ascii=False).encode("utf-8"),
                              {"Content-Type": "application/json"})
        if path == "/api/close":
            return self.reply(200, b"closing", {"Connection": "close"})
        if path == "/api/rate":
            return self.reply(429, b"slow down", {"Retry-After": "120"})
        if path == "/api/missing":
            return self.reply(404, "未找到小说".encode("utf-8"), {"Content-Type": "text/plain; charset=utf-8"})
        if path == "/api/xredirect":
            return self.reply(302, b"", {"Location": "https://evil.invalid/api/steal"})
        if path == "/api/wenku/volume":
            # A redirect with a body that must never reach the download file.
            return self.reply(302, b"DISTRACTOR" * 100, {"Location": "/files-temp/volume.bin"})
        if path == "/files-temp/volume.bin":
            return self.reply(200, VOLUME, {"Content-Type": "application/epub+zip"})
        if path == "/api/wenku/slow":
            return self.reply(302, b"", {"Location": "/files-temp/slow.bin"})
        if path == "/files-temp/slow.bin":
            body = VOLUME[:2 * 1024 * 1024]
            self.send_response(200)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            for i in range(0, len(body), 131072):
                self.wfile.write(body[i:i + 131072])
                self.wfile.flush()
                time.sleep(0.15)
            return
        if path == "/api/wenku/trickle":
            return self.reply(302, b"", {"Location": "/files-temp/trickle.bin"})
        if path == "/files-temp/trickle.bin":
            body = VOLUME[:24 * 131072]
            self.send_response(200)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            for i in range(0, len(body), 131072):
                self.wfile.write(body[i:i + 131072])
                self.wfile.flush()
                time.sleep(0.25)
            return
        if path == "/api/stall":
            time.sleep(3)
            return self.reply(200, b"late")
        if path == "/api/v1/auth/refresh":
            return self.reply(200, b"token-renewed", {"Set-Cookie": "refresh=r2; Path=/; HttpOnly"})
        if path == "/api/v1/auth/cookie":
            return self.reply(200, (self.headers.get("Cookie") or "NONE").encode())
        self.reply(404, b"no such path")


srv = Server(("127.0.0.1", 0), Handler)
with open(port_file + ".tmp", "w") as fp:
    fp.write(str(srv.server_address[1]))
os.replace(port_file + ".tmp", port_file)
save()
srv.serve_forever()
