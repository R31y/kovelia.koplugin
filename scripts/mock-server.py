"""Loopback-only synthetic Novelia HTTP contracts. Contains no real account data."""
import base64
import collections
import io
import json
import threading
import time
import urllib.parse
import zipfile
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


def epub_bytes():
    target = io.BytesIO()
    with zipfile.ZipFile(target, "w") as archive:
        archive.writestr("mimetype", "application/epub+zip", compress_type=zipfile.ZIP_STORED)
        archive.writestr("META-INF/container.xml", '<?xml version="1.0"?><container xmlns="urn:oasis:names:tc:opendocument:xmlns:container"><rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles></container>')
        archive.writestr("OEBPS/content.opf", '<?xml version="1.0"?><package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="id"><metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:identifier id="id">synthetic-novelia</dc:identifier><dc:title>合成文库</dc:title><dc:language>zh</dc:language><meta property="dcterms:modified">2026-10-28T00:00:00Z</meta></metadata><manifest><item id="c" href="chapter.xhtml" media-type="application/xhtml+xml"/><item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/></manifest><spine><itemref idref="c"/></spine></package>')
        archive.writestr("OEBPS/nav.xhtml", '<html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops"><head><title>目录</title></head><body><nav epub:type="toc"><ol><li><a href="chapter.xhtml">合成第一章</a></li></ol></nav></body></html>')
        paragraphs = "".join(f"<p>合成文库段落 {i}：用于文件重定向、原生阅读与本机断点恢复验证。</p>" for i in range(150))
        archive.writestr("OEBPS/chapter.xhtml", '<html xmlns="http://www.w3.org/1999/xhtml"><head><title>合成第一章</title></head><body><h1>合成第一章</h1>' + paragraphs + "</body></html>")
    return target.getvalue()


class State:
    def __init__(self):
        self.counts = collections.Counter()
        self.tokens = {}
        self.cookies = {}
        self.lock = threading.Lock()
        self.expire_tokens = False
        self.epub = epub_bytes()

    def token(self, uid):
        def encode(value):
            return base64.urlsafe_b64encode(json.dumps(value).encode()).decode().rstrip("=")
        token = encode({"alg": "synthetic"}) + "." + encode({"uid": uid, "exp": int(time.time()) + 7200, "iat": time.time_ns()}) + ".synthetic"
        self.tokens[token] = uid
        return token


class Handler(BaseHTTPRequestHandler):
    server_version = "NoveliaSynthetic/1"

    def log_message(self, *_args):
        pass  # Never log Authorization, cookies, login bodies or account input.

    @property
    def state(self):
        return self.server.state

    def reply(self, status, value=None, headers=None):
        if isinstance(value, bytes):
            body, content_type = value, "application/octet-stream"
        elif isinstance(value, str):
            body, content_type = value.encode(), "text/plain; charset=utf-8"
        else:
            body, content_type = json.dumps(value, ensure_ascii=False).encode(), "application/json"
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        for key, item in (headers or {}).items():
            self.send_header(key, item)
        self.end_headers()
        try:
            self.wfile.write(body)
        except (BrokenPipeError, ConnectionResetError):
            pass

    def parsed(self):
        parsed = urllib.parse.urlsplit(self.path)
        parts = [urllib.parse.unquote(part) for part in parsed.path.split("/") if part]
        query = urllib.parse.parse_qs(parsed.query, keep_blank_values=True)
        self.state.counts[parsed.path] += 1
        return parts, query

    def user(self):
        return self.state.tokens.get(self.headers.get("Authorization", "").removeprefix("Bearer "))

    @staticmethod
    def web(index=0, owner=None):
        return {"providerId": "kakuyomu", "novelId": f"web-{index}", "titleJp": "合成原題", "titleZh": f"{owner or '合成'} · 网络小说 {index + 1}", "total": 3}

    @staticmethod
    def wenku(index=0):
        return {"id": f"wenku-{index}", "title": "合成文库原題", "titleZh": f"合成文库 {index + 1}", "cover": ""}

    def do_GET(self):
        parts, query = self.parsed()
        if parts == ["__stats"]:
            return self.reply(200, dict(self.state.counts))
        if parts[:2] == ["files-temp", "wenku"]:
            if self.headers.get("Authorization") or self.headers.get("Cookie"):
                return self.reply(400, {"error": "credentials must not reach file storage"})
            return self.reply(200, self.state.epub)
        if parts[:5] == ["api", "v1", "external", "comment", "novel"]:
            if len(parts) not in (6, 8) or len(parts) == 8 and parts[7] != "reply":
                return self.reply(404, {"error": "invalid comment route"})
            if self.headers.get("Cookie"):
                return self.reply(400, {"error": "auth cookie reached forum"})
            if "pageSize" in query or not all(key in query for key in ("page", "page_size")):
                return self.reply(400, {"error": "invalid comment pagination"})
            page, size = int(query["page"][0]), int(query["page_size"][0])
            if page < 1:
                return self.reply(400, {"error": "comments are one-based"})
            total = 4 if len(parts) == 8 else 7
            items = []
            for i in range((page - 1) * size, min(total, page * size)):
                items.append({"id": i + 1, "subjectKey": parts[5], "rootId": int(parts[6]) if len(parts) == 8 else None,
                              "authorUsername": "合成读者", "authorId": 1, "status": 1 if i == 1 else 0,
                              "authorBlocked": i == 2, "content": "合成评论正文", "createdAt": "2026-10-29T00:00:00Z",
                              "updatedAt": "2026-10-29T00:00:00Z", "replyCount": 4 if len(parts) == 6 else 0})
            return self.reply(200, {"items": items, "total": total})
        if parts[:2] == ["api", "user"]:
            uid = self.user()
            if not uid or self.state.expire_tokens:
                return self.reply(401, {"error": "expired"})
            if parts[2:] == ["favored"]:
                return self.reply(200, {"favoredWeb": [{"id": uid + "-shelf-α", "title": "自定义收藏夹"}, {"id": uid + "-other", "title": "第二收藏夹"}], "favoredWenku": [{"id": uid + "-wenku", "title": "文库收藏"}]})
            if parts[2:] == ["read-history", "paused"]:
                return self.reply(200, False)
            if parts[2:] == ["read-history"]:
                item = self.web(owner=uid)
                item["lastReadAt"] = 1234567890
                return self.reply(200, {"items": [item], "pageNumber": 1})
            if len(parts) == 4 and parts[2] in ("favored-web", "favored-wenku"):
                if not all(key in query for key in ("page", "pageSize", "sort")):
                    return self.reply(404, {"error": "missing pagination"})
                if not parts[3].startswith(uid + "-"):
                    return self.reply(403, {"error": "wrong account"})
                return self.reply(200, {"items": [self.web(owner=uid)] if parts[2] == "favored-web" else [], "pageNumber": 1})
        if len(parts) == 2 and parts[0] == "api" and parts[1] in ("novel", "wenku"):
            kind = parts[1]
            search = query.get("query", [""])[0]
            if search == "filters-contract":
                expected = {"provider": "hameln,pixiv", "type": "2", "level": "2", "translate": "2", "sort": "0"} if kind == "novel" else {"level": "6"}
                if any(query.get(key) != [value] for key, value in expected.items()):
                    return self.reply(400, {"error": "search filter mismatch"})
                if kind == "wenku" and any(key in query for key in ("provider", "type", "translate", "sort")):
                    return self.reply(400, {"error": "web filters leaked to wenku"})
            if kind == "novel" and not query.get("provider", [""])[0]:
                return self.reply(200, {"items": [], "pageNumber": 0})
            if search == "slow":
                time.sleep(0.65 if kind == "novel" else 0.06)
            if search == "partial" and kind == "wenku":
                return self.reply(503, {"error": "synthetic partial failure"})
            size = int(query.get("pageSize", ["6"])[0])
            page = int(query.get("page", ["0"])[0])
            count = 18 if kind == "novel" else 9
            make = self.web if kind == "novel" else self.wenku
            items = [make(i) for i in range(page * size, min(count, (page + 1) * size))]
            return self.reply(200, {"items": items, "pageNumber": (count + size - 1) // size})
        if parts[:2] == ["api", "novel"] and len(parts) == 4:
            result = self.web(int(parts[3].split("-")[-1]))
            result.update({"authors": [{"name": "合成作者"}], "introductionZh": "这是本机契约服务器提供的合成作品，用于测试完整阅读流程。",
                           "introductionJp": "日本語の合成紹介", "type": "连载中", "totalCharacters": 1388000, "visited": 63000,
                           "points": 7800, "keywords": ["病娇", "勘違い"], "attentions": ["暴力描写"],
                           "toc": [{"titleJp": "第一部"}] + [{"titleJp": f"合成章节 {i}", "chapterId": f"chapter-{i}", "createAt": 1700000000 + i} for i in range(1, 4)]})
            if self.user():
                result["lastReadChapterId"] = "chapter-2"
            return self.reply(200, result)
        if parts[:2] == ["api", "novel"] and len(parts) == 6 and parts[4] == "chapter":
            index = int(parts[5].split("-")[-1])
            result = {"titleJp": "合成章节", "paragraphs": [f"原文段落 {i}" for i in range(160)], "sakuraParagraphs": [f"合成译文第 {index} 章，第 {i} 段：保持本机阅读位置，章节切换不会跳回书架。" for i in range(160)]}
            if index > 1:
                result["prevId"] = f"chapter-{index - 1}"
            if index < 3:
                result["nextId"] = f"chapter-{index + 1}"
            return self.reply(200, result)
        if parts[:2] == ["api", "wenku"] and len(parts) == 3:
            result = self.wenku(int(parts[2].split("-")[-1]))
            result.update({"introduction": "合成文库简介", "authors": ["合成作者"], "volumes": [{"asin": "not-a-volume"}], "volumeZh": ["admin-only.epub"], "volumeJp": [{"volumeId": "合成 第1卷.epub", "total": 1, "sakura": 1}]})
            return self.reply(200, result)
        if parts[:2] == ["api", "wenku"] and len(parts) == 5 and parts[3] == "file":
            if query.get("translations") != ["sakura", "gpt", "youdao"]:
                return self.reply(400, {"error": "repeated translations required"})
            name = parts[4]
            if name == "html.epub":
                return self.reply(200, b"<!doctype html><html>error</html>")
            if name == "bad.epub":
                damaged = bytearray(self.state.epub)
                marker = damaged.find("合成文库段落".encode())
                damaged[marker] ^= 1
                return self.reply(200, bytes(damaged))
            if name == "plain.txt":
                return self.reply(200, "合成 TXT 内容\n" * 150)
            return self.reply(302, b"", {"Location": "/files-temp/wenku/ready.epub"})
        return self.reply(404, {"error": "no synthetic route"})

    def do_POST(self):
        parts, _query = self.parsed()
        body = self.rfile.read(int(self.headers.get("Content-Length", "0")))
        if parts == ["__expire"]:
            self.state.expire_tokens = True
            return self.reply(200, True)
        if parts == ["api", "v1", "auth", "login"]:
            value = json.loads(body)
            if value.get("password") != "synthetic-password" or value.get("app") != "n":
                return self.reply(401, {"error": "invalid synthetic login"})
            uid = value.get("username", "alpha")
            cookie = "synthetic-" + uid
            self.state.cookies[cookie] = uid
            return self.reply(200, self.state.token(uid), {"Set-Cookie": f"refresh={cookie}; Path=/api/v1/auth; HttpOnly; Max-Age=86400"})
        if parts == ["api", "v1", "auth", "refresh"]:
            cookie = self.headers.get("Cookie", "").removeprefix("refresh=")
            uid = self.state.cookies.get(cookie)
            if not uid:
                return self.reply(401, {"error": "missing refresh cookie"})
            self.state.expire_tokens = False
            return self.reply(200, self.state.token(uid), {"Set-Cookie": f"refresh={cookie}; Path=/api/v1/auth; HttpOnly; Max-Age=86400"})
        return self.reply(405, {"error": "writes are not implemented by this fixture"})


def start_server():
    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    server.daemon_threads = True
    server.state = State()
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    return server
