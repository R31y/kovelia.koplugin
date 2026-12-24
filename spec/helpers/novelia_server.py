"""Loopback Novelia for the Stage 3 native tests: the endpoint contract of docs/endpoints.md with the
semantics that matter to sync (favorites move, DELETE ignores the folder, a paused account accepts and
drops history writes, personal fields only for signed-in readers) plus fault injection.

One origin serves all three hosts (the worker maps api/auth/forum to it in test mode).
Control: POST /__ctl {"op": ...}; GET /__ctl/state returns users and the request log.
argv: port_file
"""
import base64
import hashlib
import http.server
import io
import os
import struct
import zipfile
import zlib
import json
import socketserver
import sys
import threading
import time
import urllib.parse

port_file = sys.argv[1]
lock = threading.Lock()

USERS = {"alice": {"password": "pw-a", "uid": "u-alice"}, "bob": {"password": "pw-b", "uid": "u-bob"}}
WEB = {
    "hameln/100": {"title": "测试网络小说", "chapters": ["1", "2", "3", "4", "5", "img10", "partial", "untranslated"]},
    "syosetu/n200": {"title": "第二部", "chapters": ["a1", "a2"]},
    "kakuyomu/300": {"title": "第三部", "chapters": ["k1"]},
}
WENKU = {"64a0000000000000000000a1": {"title": "测试文库", "volumes": ["第二卷.txt", "第一卷.epub"]}}  # Out of order, like the site.


def fresh_users():
    return {name: {"fav_web": {}, "fav_wenku": {}, "history": {}, "paused": False,
                   "folders_web": [{"id": "default", "title": "默认收藏夹"}, {"id": "fb", "title": "收藏夹B"}],
                   "folders_wenku": [{"id": "default", "title": "默认收藏夹"}]} for name in USERS}


def png(w, h, shade):
    raw = b"".join(b"\x00" + bytes([(shade + x // 8 + y // 8) % 256 for x in range(w)]) for y in range(h))
    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data) & 0xffffffff)
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 0, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(raw, 6)) + chunk(b"IEND", b""))


IMAGES = {"big": png(2400, 3200, 40)}
for i in range(1, 11):
    IMAGES["i%d" % i] = png(320, 240, i * 20)


def chapter_dto(cid, base):
    if cid == "imgbudget":
        # 5 images x ~13 MiB = ~65 MiB total: first 4 fit under 64 MiB MAX_TOTAL_IMAGE_BYTES, 5th
        # exceeds remaining budget and becomes a placeholder.
        paras = ["插图预算前"] + ["<图片>%s/img/budget%d.png" % (base, i) for i in range(1, 6)] + ["插图预算后"]
        zh = ["插图预算前"] + ["" for _ in range(5)] + ["插图预算后"]
        return {"titleJp": "挿絵予算", "titleZh": "插图预算话", "novelTitleJp": "x", "paragraphs": paras,
                "sakuraParagraphs": zh}
    if cid == "img10":
        paras = ["插图の前"] + ["<图片>%s/img/i%d.png" % (base, i) for i in range(1, 11)] + \
                ["<图片>%s/img/big.png" % base, "<图片>%s/img/missing.png" % base, "插图の後"]
        zh = ["插图之前"] + ["" for _ in range(12)] + ["插图之后"]
        return {"titleJp": "挿絵JP", "titleZh": "插图话", "novelTitleJp": "x", "paragraphs": paras,
                "sakuraParagraphs": zh}
    if cid == "partial":
        paras = ["一段目", "二段目", "", "三段目"]
        return {"titleJp": "部分JP", "titleZh": "部分译", "novelTitleJp": "x", "paragraphs": paras,
                "gptParagraphs": ["第一段", "", "", "第三段"], "youdaoParagraphs": ["只有一段"]}
    if cid == "untranslated":
        return {"titleJp": "未訳JP", "novelTitleJp": "x", "paragraphs": ["原文だけ", "まだ訳なし"]}
    n = int(cid) if cid.isdigit() else 1
    paras = ["第%d話の本文 %d & <tag>" % (n, i) for i in range(1, 31)]
    return {"titleJp": "第%d話" % n, "titleZh": "第%d话" % n, "novelTitleJp": "x", "paragraphs": paras,
            "sakuraParagraphs": ["第%d话正文 %d & <tag>" % (n, i) for i in range(1, 31)],
            "gptParagraphs": ["GPT 第%d话 %d" % (n, i) for i in range(1, 31)],
            "prevId": str(n - 1) if n > 1 else None, "nextId": str(n + 1) if n < 5 else None}


def small_epub(padding=0):
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w") as z:
        z.writestr(zipfile.ZipInfo("mimetype"), "application/epub+zip")
        z.writestr("META-INF/container.xml", '<?xml version="1.0"?><container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container"><rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles></container>')
        if padding:
            z.writestr("OEBPS/padding.bin", bytes(padding))
        z.writestr("OEBPS/stored.txt", "STORED-MEMBER " * 50)
        z.writestr("OEBPS/content.opf", '<?xml version="1.0" encoding="utf-8"?><package xmlns="http://www.idpf.org/2007/opf" '
                   'version="3.0" unique-identifier="id"><metadata xmlns:dc="http://purl.org/dc/elements/1.1/">'
                   '<dc:identifier id="id">kovelia-test-wenku</dc:identifier><dc:title>文库卷</dc:title><dc:language>zh-CN</dc:language>'
                   '<meta property="dcterms:modified">2026-01-01T00:00:00Z</meta></metadata><manifest>'
                   '<item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>'
                   '<item id="c1" href="c1.xhtml" media-type="application/xhtml+xml"/>'
                   '<item id="c2" href="c2.xhtml" media-type="application/xhtml+xml"/></manifest>'
                   '<spine><itemref idref="c1"/><itemref idref="c2"/></spine></package>', zipfile.ZIP_DEFLATED)
        head = '<?xml version="1.0" encoding="utf-8"?><html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops"><head><title>%s</title></head><body>%s</body></html>'
        z.writestr("OEBPS/nav.xhtml", head % ("目录", '<nav epub:type="toc"><ol><li><a href="c1.xhtml">第一章</a></li><li><a href="c2.xhtml">第二章</a></li></ol></nav>'), zipfile.ZIP_DEFLATED)
        for n in (1, 2):
            body = "<h1>第%d章</h1>" % n + "".join("<p>文库正文 第%d章 第%d段。</p>" % (n, i) for i in range(1, 121))
            z.writestr("OEBPS/c%d.xhtml" % n, head % ("第%d章" % n, body), zipfile.ZIP_DEFLATED)
    return buf.getvalue()


def tampered(data):
    # One stored (uncompressed) byte changed is a CRC mismatch: the data member is stored.
    i = data.find(b"STORED-MEMBER")
    return data[:i] + b"X" + data[i + 1:] if i > 0 else data


IMAGE_FILES = {}
VOLUME_FILES = {}
# Real cover samples for benchmarks are kept outside the repository (KOVELIA_COVER_DIR).
COVER_DIR = os.environ.get("KOVELIA_COVER_DIR")

state = {"users": fresh_users(), "tokens": {}, "refresh": {}, "faults": [], "log": [], "ttl": 7200, "seq": 0}


def b64(obj):
    return base64.urlsafe_b64encode(json.dumps(obj).encode()).decode().rstrip("=")


def issue(name):
    state["seq"] += 1
    token = b64({"alg": "HS256"}) + "." + b64({"uid": USERS[name]["uid"], "exp": int(time.time()) + state["ttl"],
                                               "iat": int(time.time()), "role": "member", "n": state["seq"]}) + ".sig"
    state["tokens"][token] = name
    return token


def load_catalog(directory, port):
    def read(name):
        with open(os.path.join(directory, name + ".json"), encoding="utf-8") as f:
            return json.load(f)

    web, wenku = read("web-list")["items"], read("wenku-list")["items"]
    books, volumes = [], []
    for i in range(90):
        item = web[i % len(web)].copy()
        if i >= len(web):
            item["novelId"] += "-" + str(i)
        books.append(item)
        volume = wenku[i % 18].copy()
        if i >= 18:
            volume["id"] = "%024x" % i
        volume["cover"] = "http://127.0.0.1:%d/cover/%02d.jpg" % (port, i % 18)
        volumes.append(volume)
    detail = read("wenku-detail")
    detail["cover"] = volumes[0]["cover"]
    return {"web": books, "wenku": volumes, "detail": read("web-detail"), "volume": detail}


def outline(key, user):
    provider, novel = key.split("/")
    w = WEB[key]
    item = {"providerId": provider, "novelId": novel, "titleJp": w["title"] + "JP", "titleZh": w["title"],
            "attentions": [], "keywords": ["k"], "total": len(w["chapters"]), "jp": len(w["chapters"]), "baidu": 0,
            "youdao": 1, "gpt": 2, "sakura": len(w["chapters"]), "updateAt": 1700000000}
    if state.get("ui_catalog"):
        item.update(type="连载", updateAt=1700000100 + list(WEB).index(key))
    if user and key in user["fav_web"]:
        item["favored"] = user["fav_web"][key]
    return item


def wenku_outline(nid, user):
    return {"id": nid, "title": WENKU[nid]["title"] + "JP", "titleZh": WENKU[nid]["title"]}


class Server(socketserver.ThreadingMixIn, http.server.HTTPServer):
    allow_reuse_address = True
    daemon_threads = True


class Handler(http.server.BaseHTTPRequestHandler):
    # Headers and body are separate writes; like production servers (nginx tcp_nodelay), send them at
    # once instead of letting Nagle wait for the client's delayed ACK on a reused connection.
    disable_nagle_algorithm = True
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def reply(self, status, body=b"", ctype="application/json", headers=None):
        if isinstance(body, (dict, list, bool)):
            body = json.dumps(body, ensure_ascii=False).encode()
        elif isinstance(body, str):
            body = body.encode()
            ctype = "text/plain; charset=utf-8"
        headers = dict(headers or {})
        self.send_response(status)
        self.send_header("Content-Type", headers.pop("Content-Type", ctype))
        self.send_header("Content-Length", str(len(body)))
        for k, v in headers.items():
            self.send_header(k, v)
        self.end_headers()
        if body:
            self.wfile.write(body)

    def send_file(self, data):
        if isinstance(data, str):
            return "stream", data, None
        return 200, data, {"Content-Type": "application/epub+zip"}

    def stream_file(self, data):
        if True:
            size = os.path.getsize(data)
            self.send_response(200)
            self.send_header("Content-Type", "application/epub+zip")
            self.send_header("Content-Length", str(size))
            self.end_headers()
            with open(data, "rb") as fp:
                while True:
                    chunk = fp.read(1 << 20)
                    if not chunk:
                        break
                    self.wfile.write(chunk)
                    if state.get("chunk_delay"):
                        time.sleep(state["chunk_delay"])

    def user_name(self):
        auth = self.headers.get("Authorization") or ""
        if auth.startswith("Bearer "):
            return state["tokens"].get(auth[7:]), True
        return None, False

    def fault(self, method, path):
        for f in state["faults"]:
            if f["kind"] != "delay" and f["times"] > 0 and (f.get("method") in (None, method)) and path.startswith(f["prefix"]):
                f["times"] -= 1
                return f
        return None

    def handle_any(self, method):
        parsed = urllib.parse.urlsplit(self.path)
        path, q = parsed.path, dict(urllib.parse.parse_qsl(parsed.query))
        length = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(length) if length else b""
        if path.startswith("/__ctl"):
            return self.control(method, path, body)
        # Arrival must be visible to a paint-window snapshot even while the reply is delayed.
        with lock:
            name, sent_bearer = self.user_name()
            entry = {"method": method, "path": path, "query": parsed.query, "user": name,
                     "bearer": sent_bearer, "body": body.decode("utf-8", "replace"),
                     "ctype": self.headers.get("Content-Type") or "", "arrived": time.monotonic()}
            state["log"].append(entry)
            delay = None
            for f in state["faults"]:
                if f["kind"] == "delay" and f["times"] > 0 and f.get("method") in (None, method) and path.startswith(f["prefix"]):
                    f["times"] -= 1
                    delay = f["seconds"]
                    break
        try:
            if delay:
                time.sleep(delay)
            self.respond(method, path, q, body, entry)
        except (BrokenPipeError, ConnectionResetError):
            entry["disconnected"] = True
            self.close_connection = True
        finally:
            with lock:
                entry["ts"] = time.monotonic()

    def respond(self, method, path, q, body, entry):
        with lock:
            name, sent_bearer = self.user_name()
            f = self.fault(method, path)
            if f and f["kind"] == "status":
                headers = {"Retry-After": str(f["retry_after"])} if f.get("retry_after") else None
                return self.reply(f["status"], f.get("body", "故障注入"), headers=headers)
            if sent_bearer and name is None and path.startswith("/api/") and not path.startswith("/api/v1/"):
                return self.reply(401, "Token不合法或者过期", headers={"WWW-Authenticate": 'Bearer error="invalid_token"'})
            status, out, extra = self.route(method, path, q, body, name)
            if f and f["kind"] == "drop":
                # The write happened; the client never learns it.
                self.close_connection = True
                self.connection.shutdown(2)
                return
            prefix = state.get("slow_prefix")
            slow = prefix and path.startswith(prefix)
            if slow:
                state.pop("slow_prefix")
            elif path == state.get("retry_path"):
                state.pop("retry_path")
                out = state.pop("retry_body")
        if slow:
            chapter = isinstance(out, dict)
            data = json.dumps(out).encode() + b" " * (512 << 10) if chapter else small_epub(32 << 20)
            with lock:
                state.update(retry_path=path, retry_body=data)
            step = 4096 if chapter else 131072
            self.send_response(200)
            self.send_header("Content-Type", "application/json" if chapter else "application/epub+zip")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            for start in range(0, len(data), step):
                chunk = data[start:start + step]
                self.wfile.write(chunk)
                entry["sent"] = start + len(chunk)
                time.sleep(0.02)
            return
        if status == "stream":
            return self.stream_file(out)
        self.reply(status, out, headers=extra)

    def control(self, method, path, body):
        with lock:
            if method == "GET":
                return self.reply(200, {"users": state["users"], "log": state["log"]})
            c = json.loads(body or b"{}")
            op = c["op"]
            if op == "reset":
                state.update(users=fresh_users(), tokens={}, refresh={}, faults=[], log=[], ttl=7200, ui_catalog=False)
            elif op == "fixture_catalog":
                state["catalog"] = load_catalog(c["directory"], self.server.server_port)
                WENKU[state["catalog"]["wenku"][0]["id"]] = state["catalog"]["volume"]
                state["limit"] = c.get("limit", 90)
            elif op == "ui_catalog":
                state["ui_catalog"] = True
            elif op == "paged_catalog":
                state["paged"] = True
                for i in range(50):
                    WEB["hameln/%d" % (1000 + i)] = WEB["hameln/100"]
                    WENKU["%024x" % (1000 + i)] = next(iter(WENKU.values()))
            elif op == "serial":
                WEB[c["key"]] = {"title": c.get("title", "连载"), "chapter_title": c.get("chapter_title"),
                                 "chapters": [str(i + 1) for i in range(c["count"])],
                                 "first": c.get("first", "1"), "untranslated": c.get("untranslated", False),
                                 "tags": c.get("tags", []), "intro": c.get("intro")}
            elif op == "clear_log":
                state["log"] = []
            elif op in ("status", "drop", "delay"):
                state["faults"].append({"kind": op, "method": c.get("method"), "prefix": c["prefix"],
                                        "times": c.get("times", 1), "status": c.get("status"),
                                        "retry_after": c.get("retry_after"), "body": c.get("body", "故障注入"),
                                        "seconds": c.get("seconds")})
            elif op == "expire_tokens":
                state["tokens"] = {}
            elif op == "revoke_refresh":
                state["refresh"] = {k: v for k, v in state["refresh"].items() if v != c["user"]}
            elif op == "set_history":
                if c.get("chapter") is None:
                    state["users"][c["user"]]["history"].pop(c["key"], None)
                else:
                    state["users"][c["user"]]["history"][c["key"]] = c["chapter"]
                    if "at" in c:
                        state["users"][c["user"]].setdefault("history_at", {})[c["key"]] = c["at"]
            elif op == "set_favorite":
                favs = state["users"][c["user"]]["fav_" + c["kind"]]
                if c.get("folder") is None:
                    favs.pop(c["key"], None)
                else:
                    favs[c["key"]] = c["folder"]
            elif op == "slow_transfer":
                state["slow_prefix"] = c["prefix"]
            elif op == "volume_file":
                VOLUME_FILES[c["volume"]] = c["path"]
                state["chunk_delay"] = c.get("chunk_delay", 0)
            elif op == "image_file":
                IMAGE_FILES[c["name"]] = c["path"]
            elif op == "set_paused":
                state["users"][c["user"]]["paused"] = bool(c["value"])
            elif op == "ttl":
                state["ttl"] = c["seconds"]
            return self.reply(200, {"ok": True})

    def route(self, method, path, q, body, name):
        user = state["users"].get(name) if name else None
        parts = [urllib.parse.unquote(p) for p in path.strip("/").split("/")]
        need = lambda: (401, "Token不合法或者过期", None)
        # Authentication host.
        if path == "/api/v1/auth/login" and method == "POST":
            c = json.loads(body)
            u = USERS.get(c.get("username"))
            if not u or u["password"] != c.get("password") or c.get("app") != "n":
                return 401, "用户名或密码错误", None
            state["seq"] += 1
            cookie = "r%d" % state["seq"]
            state["refresh"][cookie] = c["username"]
            return 200, issue(c["username"]), {"Set-Cookie": "refresh=%s; Path=/; HttpOnly" % cookie}
        if path == "/api/v1/auth/refresh" and method == "POST":
            cookie = (self.headers.get("Cookie") or "").replace("refresh=", "").strip()
            who = state["refresh"].get(cookie)
            if not who or q.get("app") != "n":
                return 401, "登录已失效", None
            return 200, issue(who), None
        catalog = state.get("catalog")
        if catalog and method == "GET":
            if path == "/api/novel/syosetu/n8439ed":
                return 200, catalog["detail"], None
            if path == "/api/wenku/" + catalog["wenku"][0]["id"]:
                return 200, catalog["volume"], None
            for i, b in enumerate(catalog["web"]):
                if path == "/api/novel/%s/%s" % (b["providerId"], b["novelId"]):
                    return 200, dict(b, authors=[], toc=[], introductionJp="", points=104222 // (i + 1)), None
            if path in ("/api/novel", "/api/wenku"):
                items = catalog["wenku" if path == "/api/wenku" else "web"]
                return 200, {"items": items[:state["limit"]], "pageNumber": 1}, None
            if path.startswith("/api/novel/rank/"):
                states = {"已完结": "完結済(全%d", "短篇": "短編"}
                items = []
                for i, b in enumerate(catalog["web"][:10]):
                    kind = states.get(b.get("type"), "連載中(全%d")
                    kind = kind % b["total"] + "エピソード)" if "%d" in kind else kind
                    # The ranking has no type of its own; the text of its site says it.
                    items.append(dict(b, type=None, extra="{:,}pt / {} / 50,840文字".format(1054222 - i * 90001, kind)))
                return 200, {"items": items, "pageNumber": 1}, None
            if user and path.startswith("/api/user/favored-web/"):
                items = catalog["web"][:9] if parts[3] != "fb" else []
                items.extend(outline(k, user) for k, folder in user["fav_web"].items() if parts[3] in ("all", folder))
                return 200, {"items": items, "pageNumber": 1}, None
        # Forum.
        if path.startswith("/api/v1/external/comment/novel/"):
            page, size = int(q["page"]), int(q["page_size"])
            if page < 1:
                return 400, "页码无效", None
            replies = path.endswith("/reply")
            total = (12 if replies else 13) if state.get("ui_catalog") else 3
            items = [{"id": i, "subjectKey": parts[5], "rootId": None, "content": "评论%d" % i, "authorId": "x",
                      "authorUsername": "读者%d" % i, "authorBlocked": i == 3, "status": 1 if i == 2 else 0,
                      "createdAt": "2026-01-01", "updatedAt": "2026-01-01", "replyCount": 0}
                     # A comment written since page 1 was read pushes its last one onto the next page.
                     for i in range(1, total + 1)][(page - 1) * size - (page > 1 and not replies and bool(state.get("ui_catalog"))): page * size]
            if state.get("ui_catalog"):
                for item in items:
                    if replies:
                        item.update(rootId=int(parts[-2]), content="回复%d" % item["id"])
                    else:
                        count = {1: 12, 4: 1, 6: 1}.get(item["id"], 0)
                        item.update(replyCount=count, createdAt="2026-01-01T12:00:%02dZ" % item["id"], replies={"total": count, "items": [
                            {"id": 100 + n, "rootId": item["id"], "content": "很长的回复" * 40 if item["id"] == 6 else "回复%d" % n, "authorUsername": "回复者%d" % n, "status": 0,
                             "createdAt": "2026-01-02T12:00:00Z", "replyCount": 0} for n in range(1, count + 1)]})
                        if item["id"] == 1:
                            item["content"] = "长评论𠀀😀" * 100 + "末尾"
                        elif item["id"] == 5:
                            item["content"] = "😀"
                        elif item["id"] == 7:
                            item["replyCount"] = 5  # The count without the replies.
            if catalog:
                for item in items:
                    item["content"] = ("谢谢翻译，期待下一话！", "前面埋下的伏笔终于回收了。", "从第一卷一路读到这里，辛苦了。",
                                       "这一话的对话很有意思。", "原来是这样的结局啊。")[item["id"] % 5]
            return 200, {"total": total, "items": items}, None
        if state.get("paged") and path in ("/api/novel", "/api/wenku"):
            page, size = int(q["page"]), int(q["pageSize"])
            # Model a list that shifted by one book while the reader was offline.
            start = 1000 + page * (size - 1)
            items = [outline("hameln/%d" % n, user) if path == "/api/novel" else wenku_outline("%024x" % n, user)
                     for n in range(start, start + size)]
            return 200, {"items": items, "pageNumber": 2}, None
        # Novels.
        if path == "/api/novel":
            level = int(q.get("level", "0"))
            if level != 1 and not user:
                return 401, "游客没有权限执行此操作", None
            if q.get("provider", "") == "":
                return 200, {"items": [], "pageNumber": 0}, None
            keys = [k for k in WEB if k.split("/")[0] in q["provider"].split(",")]
            if q.get("query"):
                # "tag$" is an exact tag; words are combined with "and".
                keys = [k for k in keys if all(word[:-1] in WEB[k].get("tags", []) if word.endswith("$") else word in WEB[k]["title"]
                                               for word in q["query"].split(" "))]
            page, size = int(q.get("page", 0)), int(q.get("pageSize", 20))
            return 200, {"items": [outline(k, user) for k in keys[page * size:(page + 1) * size]], "pageNumber": -(-len(keys) // size)}, None
        if len(parts) == 4 and parts[:3] == ["api", "novel", "rank"]:
            provider = parts[3]
            if provider not in ("syosetu", "kakuyomu", "hameln", "pixiv", "novelup", "alphapolis"):
                return 500, "500: NullPointerException", None
            if provider not in ("syosetu", "kakuyomu") or "range" not in q or "status" not in q:
                return 200, {"items": [], "pageNumber": 0}, None
            if provider == "kakuyomu":
                return 200, {"items": [dict(outline("kakuyomu/300", None), total=0)], "pageNumber": 1}, None
            page = int(q.get("page", "1"))
            if state.get("ui_catalog"):
                items = [dict(outline("syosetu/n200", None), total=0, novelId="n%d" % i,
                              extra="10,000pt / %s / 50,840文字" % ("連載中(全18エピソード)", "短編", "完結済(全9エピソード)")[i % 3])
                         for i in range((page - 1) * 10, page * 10)]
                return 200, {"items": items, "pageNumber": 2}, None
            return 200, {"items": [dict(outline("syosetu/n200", None), total=0, extra="page %d" % page)],
                         "pageNumber": 3}, None
        if len(parts) >= 4 and parts[:2] == ["api", "novel"]:
            key = parts[2] + "/" + parts[3]
            if parts[2] == "syosetu" and parts[3] != parts[3].lower():
                return 400, "成为小说家id应当小写", None
            if len(parts) == 5 and parts[4] == "exist":
                return (204 if key in WEB else 404), b"", None
            if key not in WEB:
                return 404, "小说不存在", None
            w = WEB[key]
            if len(parts) == 4:
                toc = [{"titleJp": "第一章JP", "titleZh": "第一章"}]
                toc += [{"titleJp": "话%sJP" % c, "titleZh": "话%s" % c, "chapterId": c, "createAt": 1700000000 + i}
                        for i, c in enumerate(w["chapters"])]
                dto = {"titleJp": w["title"] + "JP", "titleZh": w["title"], "authors": [{"name": "作者"}],
                       "attentions": [], "keywords": [], "introductionJp": "简介", "glossary": {}, "toc": toc,
                       "visited": 1, "syncAt": 1700000000, "jp": 5, "baidu": 0, "youdao": 1, "gpt": 2, "sakura": 5}
                if w.get("untranslated"):
                    dto.update(youdao=0, gpt=0, sakura=0)
                if parts[2] != "pixiv":
                    dto["points"] = 9636
                if state.get("ui_catalog"):
                    dto.update(type="连载", totalCharacters=12345, keywords=w.get("tags") or ["冒险", "魔法"])
                    if w.get("intro"):
                        dto["introductionZh"] = w["intro"]
                    if key == "syosetu/n200":
                        dto.update(titleZh=w["title"] * 100, toc=toc[:1] + [
                            {"titleZh": "话%d" % i, "chapterId": "a%d" % i} for i in range(1, 81)])
                        dto["toc"].insert(41, {"titleZh": "第二章"})
                if user:
                    if key in user["fav_web"]:
                        dto["favored"] = user["fav_web"][key]
                    if key in user["history"]:
                        dto["lastReadChapterId"] = user["history"][key]
                return 200, dto, None
            if len(parts) == 6 and parts[4] == "chapter":
                if parts[5] not in w["chapters"] and parts[5] != "imgbudget":
                    return 500, "500: 章节不在目录中", None
                cid = w.get("first", "1") if parts[5] == "1" else parts[5]
                dto = chapter_dto(cid, "http://127.0.0.1:%d" % self.server.server_address[1])
                if w.get("chapter_title"):
                    dto["titleZh"] = w["chapter_title"]
                return 200, {k: v for k, v in dto.items() if v is not None}, None
        if path == "/api/wenku":
            items = [wenku_outline(n, user) for n in WENKU]
            if state.get("ui_catalog"):
                items.extend({"id": "volume%d" % i, "title": "テスト%d" % i, "titleZh": "测试文库%d" % i}
                             for i in range(2, 10))
                for i, item in enumerate(items, 1):
                    item["cover"] = "http://127.0.0.1:%d/img/i%d.png" % (self.server.server_port, i)
                items = [item for item in items if q.get("query", "") in item["titleZh"]]
            return 200, {"items": items, "pageNumber": 1 if items else 0}, None
        if len(parts) >= 3 and parts[:2] == ["api", "wenku"]:
            nid = parts[2]
            if len(parts) == 4 and parts[3] == "exist":
                return (204 if nid in WENKU else 404), b"", None
            if nid not in WENKU:
                return 404, "小说不存在", None
            if len(parts) == 5 and parts[3] == "file":
                vol = parts[4]
                if q.get("mode") == "jp" or "translations" not in urllib.parse.parse_qs(urllib.parse.urlsplit(self.path).query):
                    return 400, "不支持的类型", None
                return 302, b"", {"Location": "/files-temp/wenku/%s?filename=%s" % (urllib.parse.quote(vol), urllib.parse.quote(q.get("filename", "")))}
            w = WENKU[nid]
            dto = {"title": w["title"] + "JP", "titleZh": w["title"], "authors": [], "artists": [], "keywords": [],
                   "level": "一般向", "introduction": "x", "glossary": {}, "webIds": [], "volumes": [], "visited": 1,
                   "volumeZh": [], "volumeJp": [{"volumeId": v, "total": 10, "baidu": 0, "youdao": 10, "gpt": 0,
                                                 "sakura": 10} for v in w["volumes"]]}
            if state.get("ui_catalog"):
                dto["cover"] = "http://127.0.0.1:%d/img/i10.png" % self.server.server_port
            if user and nid in user["fav_wenku"]:
                dto["favored"] = user["fav_wenku"][nid]
            return 200, dto, None
        if parts[:2] == ["files-temp", "wenku"] and len(parts) == 3:
            vol = parts[2]
            if self.headers.get("Authorization"):
                return 400, "files-temp must not carry a token", None
            data = VOLUME_FILES.get(vol)
            if data is None:
                if vol.endswith(".txt"):
                    data = ("第一章\n" + "文库正文。\n" * 2000).encode("utf-8")
                elif vol.startswith("tampered"):
                    data = tampered(small_epub())
                elif vol.startswith("html"):
                    return 200, b"<!doctype html><html></html>", {"Content-Type": "text/html"}
                else:
                    data = small_epub()
            return self.send_file(data)
        if parts[0] == "cover" and len(parts) == 2 and COVER_DIR and parts[1].replace(".", "").isalnum():
            path = os.path.join(COVER_DIR, parts[1])
            if not os.path.isfile(path):
                return 404, "no cover", None
            with open(path, "rb") as fp:
                return 200, fp.read(), {"Content-Type": "image/jpeg"}
        if parts[0] == "img" and len(parts) == 2 and parts[1] in IMAGE_FILES:
            with open(IMAGE_FILES[parts[1]], "rb") as fp:
                return 200, fp.read(), {"Content-Type": "image/jpeg"}
        if parts[0] == "img" and len(parts) == 2:
            data = IMAGES.get(parts[1].rsplit(".", 1)[0])
            if data is None:
                return 404, "no image", None
            return 200, data, {"Content-Type": "application/octet-stream"}
        # Signed-in only below.
        if not user:
            return need()
        if path == "/api/user/favored":
            return 200, {"favoredWeb": user["folders_web"], "favoredWenku": user["folders_wenku"]}, None
        if parts[:2] == ["api", "user"] and parts[2] in ("favored-web", "favored-wenku"):
            web = parts[2] == "favored-web"
            folders = user["folders_web" if web else "folders_wenku"]
            favs = user["fav_web" if web else "fav_wenku"]
            if len(parts) == 3 and method == "POST":
                title = json.loads(body)["title"]
                if len(title) > 20:
                    return 400, "收藏夹标题至多为20个字符", None
                state["seq"] += 1
                fid = "f%d" % state["seq"]
                folders.append({"id": fid, "title": title})
                return 200, fid, None
            fid = parts[3]
            if len(parts) == 4:
                if method == "GET":
                    if q.get("sort") not in ("update", "create"):
                        return 500, "500: sort", None
                    keys = [k for k, f in favs.items() if fid == "all" or f == fid]
                    if web:
                        items = [dict(outline(k, user), favored=favs[k]) if fid == "all" else
                                 {k2: v for k2, v in outline(k, user).items() if k2 != "favored"} for k in keys]
                    else:
                        items = [wenku_outline(k, user) for k in keys]
                    return 200, {"items": items, "pageNumber": 1 if items else 0}, None
                if method == "PUT":
                    for f in folders:
                        if f["id"] == fid:
                            f["title"] = json.loads(body)["title"]
                    return 200, b"", None
                if method == "DELETE":
                    if fid == "default":
                        return 400, "不可以删除默认收藏夹", None
                    folders[:] = [f for f in folders if f["id"] != fid]
                    return 200, b"", None
            key = "/".join(parts[4:]) if web else parts[4]
            if (web and key not in WEB) or (not web and key not in WENKU):
                return 404, "小说不存在", None
            if method == "PUT":
                favs[key] = fid
            elif method == "DELETE":
                favs.pop(key, None)
            return 200, b"", None
        if path == "/api/user/read-history" and method == "GET":
            items = [dict(outline(k, user), lastReadAt=user.get("history_at", {}).get(k, 1700000000)) for k in user["history"]]
            page, size = int(q["page"]), int(q["pageSize"])
            return 200, {"items": items[page*size:(page+1)*size], "pageNumber": (len(items)+size-1)//size}, None
        if path == "/api/user/read-history" and method == "DELETE":
            user["history"].clear()
            return 200, b"", None
        if path == "/api/user/read-history/paused":
            if method == "GET":
                return 200, user["paused"], None
            user["paused"] = method == "PUT"
            return 200, b"", None
        if parts[:3] == ["api", "user", "read-history"] and len(parts) == 5:
            key = parts[3] + "/" + parts[4]
            if method == "PUT":
                if user["paused"]:
                    return 200, b"", None
                if key not in WEB:
                    return 404, "小说不存在", None
                raw = body.decode()
                chapter = json.loads(raw) if "json" in (self.headers.get("Content-Type") or "") else raw
                user["history"][key] = chapter
                return 200, b"", None
            if method == "DELETE":
                user["history"].pop(key, None)
                return 200, b"", None
        return 404, "未知接口", None

    def do_GET(self):
        self.handle_any("GET")

    def do_POST(self):
        self.handle_any("POST")

    def do_PUT(self):
        self.handle_any("PUT")

    def do_DELETE(self):
        self.handle_any("DELETE")


server = Server(("127.0.0.1", 0), Handler)
with open(port_file + ".tmp", "w") as fp:
    fp.write(str(server.server_address[1]))
import os
os.replace(port_file + ".tmp", port_file)
server.serve_forever()
