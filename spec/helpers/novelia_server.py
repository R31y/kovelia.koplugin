"""Loopback Novelia for the Stage 3 native tests: the endpoint contract of docs/endpoints.md with the
semantics that matter to sync (favorites move, DELETE ignores the folder, a paused account accepts and
drops history writes, personal fields only for signed-in readers) plus fault injection.

One origin serves all three hosts (the worker maps api/auth/forum to it in test mode).
Control: POST /__ctl {"op": ...}; GET /__ctl/state returns users and the request log.
argv: port_file
"""
import base64
import http.server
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
    "hameln/100": {"title": "测试网络小说", "chapters": ["1", "2", "3", "4", "5"]},
    "syosetu/n200": {"title": "第二部", "chapters": ["a1", "a2"]},
    "kakuyomu/300": {"title": "第三部", "chapters": ["k1"]},
}
WENKU = {"64a0000000000000000000a1": {"title": "测试文库", "volumes": ["第一卷.epub", "第二卷.txt"]}}


def fresh_users():
    return {name: {"fav_web": {}, "fav_wenku": {}, "history": {}, "paused": False,
                   "folders_web": [{"id": "default", "title": "默认收藏夹"}, {"id": "fb", "title": "收藏夹B"}],
                   "folders_wenku": [{"id": "default", "title": "默认收藏夹"}]} for name in USERS}


state = {"users": fresh_users(), "tokens": {}, "refresh": {}, "faults": [], "log": [], "ttl": 7200, "seq": 0}


def b64(obj):
    return base64.urlsafe_b64encode(json.dumps(obj).encode()).decode().rstrip("=")


def issue(name):
    state["seq"] += 1
    token = b64({"alg": "HS256"}) + "." + b64({"uid": USERS[name]["uid"], "exp": int(time.time()) + state["ttl"],
                                               "iat": int(time.time()), "role": "member", "n": state["seq"]}) + ".sig"
    state["tokens"][token] = name
    return token


def outline(key, user):
    provider, novel = key.split("/")
    w = WEB[key]
    item = {"providerId": provider, "novelId": novel, "titleJp": w["title"] + "JP", "titleZh": w["title"],
            "attentions": [], "keywords": ["k"], "total": len(w["chapters"]), "jp": len(w["chapters"]), "baidu": 0,
            "youdao": 1, "gpt": 2, "sakura": len(w["chapters"]), "updateAt": 1700000000}
    if user and key in user["fav_web"]:
        item["favored"] = user["fav_web"][key]
    return item


def wenku_outline(nid, user):
    return {"id": nid, "title": WENKU[nid]["title"] + "JP", "titleZh": WENKU[nid]["title"]}


class Server(socketserver.ThreadingMixIn, http.server.HTTPServer):
    allow_reuse_address = True
    daemon_threads = True


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def reply(self, status, body=b"", ctype="application/json", headers=None):
        if isinstance(body, (dict, list, bool)):
            body = json.dumps(body, ensure_ascii=False).encode()
        elif isinstance(body, str):
            body = body.encode()
            ctype = "text/plain; charset=utf-8"
        self.send_response(status)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        for k, v in (headers or {}).items():
            self.send_header(k, v)
        self.end_headers()
        if body:
            self.wfile.write(body)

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
        with lock:
            delay = None
            for f in state["faults"]:
                if f["kind"] == "delay" and f["times"] > 0 and f.get("method") in (None, method) and path.startswith(f["prefix"]):
                    f["times"] -= 1
                    delay = f["seconds"]
                    break
        if delay:
            time.sleep(delay)
        with lock:
            name, sent_bearer = self.user_name()
            state["log"].append({"method": method, "path": path, "query": parsed.query, "user": name,
                                 "bearer": sent_bearer, "body": body.decode("utf-8", "replace"),
                                 "ctype": self.headers.get("Content-Type") or ""})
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
        self.reply(status, out, headers=extra)

    def control(self, method, path, body):
        with lock:
            if method == "GET":
                return self.reply(200, {"users": state["users"], "log": state["log"]})
            c = json.loads(body or b"{}")
            op = c["op"]
            if op == "reset":
                state.update(users=fresh_users(), tokens={}, refresh={}, faults=[], log=[], ttl=7200)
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
            elif op == "set_favorite":
                favs = state["users"][c["user"]]["fav_" + c["kind"]]
                if c.get("folder") is None:
                    favs.pop(c["key"], None)
                else:
                    favs[c["key"]] = c["folder"]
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
        # Forum.
        if path.startswith("/api/v1/external/comment/novel/"):
            page, size = int(q["page"]), int(q["page_size"])
            if page < 1:
                return 400, "页码无效", None
            total = 3
            items = [{"id": i, "subjectKey": parts[5], "rootId": None, "content": "评论%d" % i, "authorId": "x",
                      "authorUsername": "读者%d" % i, "authorBlocked": i == 3, "status": 1 if i == 2 else 0,
                      "createdAt": "2026-01-01", "updatedAt": "2026-01-01", "replyCount": 0}
                     for i in range(1, total + 1)][(page - 1) * size: page * size]
            return 200, {"total": total, "items": items}, None
        # Novels.
        if path == "/api/novel":
            level = int(q.get("level", "0"))
            if level != 1 and not user:
                return 401, "游客没有权限执行此操作", None
            if q.get("provider", "") == "":
                return 200, {"items": [], "pageNumber": 0}, None
            keys = [k for k in WEB if k.split("/")[0] in q["provider"].split(",")]
            if q.get("query"):
                keys = [k for k in keys if q["query"] in WEB[k]["title"]]
            return 200, {"items": [outline(k, user) for k in keys], "pageNumber": 1 if keys else 0}, None
        if len(parts) == 4 and parts[:3] == ["api", "novel", "rank"]:
            provider = parts[3]
            if provider not in ("syosetu", "kakuyomu", "hameln", "pixiv", "novelup", "alphapolis"):
                return 500, "500: NullPointerException", None
            if provider not in ("syosetu", "kakuyomu") or "range" not in q or "status" not in q:
                return 200, {"items": [], "pageNumber": 0}, None
            if provider == "kakuyomu":
                return 200, {"items": [dict(outline("kakuyomu/300", None), total=0)], "pageNumber": 1}, None
            page = int(q.get("page", "1"))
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
                if user:
                    if key in user["fav_web"]:
                        dto["favored"] = user["fav_web"][key]
                    if key in user["history"]:
                        dto["lastReadChapterId"] = user["history"][key]
                return 200, dto, None
            if len(parts) == 6 and parts[4] == "chapter":
                if parts[5] not in w["chapters"]:
                    return 500, "500: 章节不在目录中", None
                return 200, {"titleJp": "话JP", "novelTitleJp": "x", "paragraphs": ["日本語"],
                             "sakuraParagraphs": ["中文"]}, None
        if path == "/api/wenku":
            return 200, {"items": [wenku_outline(n, user) for n in WENKU], "pageNumber": 1}, None
        if len(parts) >= 3 and parts[:2] == ["api", "wenku"]:
            nid = parts[2]
            if len(parts) == 4 and parts[3] == "exist":
                return (204 if nid in WENKU else 404), b"", None
            if nid not in WENKU:
                return 404, "小说不存在", None
            w = WENKU[nid]
            dto = {"title": w["title"] + "JP", "titleZh": w["title"], "authors": [], "artists": [], "keywords": [],
                   "level": "一般向", "introduction": "x", "glossary": {}, "webIds": [], "volumes": [], "visited": 1,
                   "volumeZh": [], "volumeJp": [{"volumeId": v, "total": 10, "baidu": 0, "youdao": 10, "gpt": 0,
                                                 "sakura": 10} for v in w["volumes"]]}
            if user and nid in user["fav_wenku"]:
                dto["favored"] = user["fav_wenku"][nid]
            return 200, dto, None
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
            items = [dict(outline(k, user), lastReadAt=1700000000) for k in user["history"]]
            return 200, {"items": items, "pageNumber": 1 if items else 0}, None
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
