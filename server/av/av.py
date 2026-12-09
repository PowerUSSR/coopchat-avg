#!/usr/bin/env python3
"""АлХиТех Чат — проверка отпечатков файлов (SHA-256) по базам вирусов.

Приложение присылает только отпечатки, сам файл сюда не попадает
(в чате сквозное шифрование). Отвечает, какие из отпечатков опасны.

POST /share  {"group": true|false} -> {"allowed": bool, "active": N, "limit": 3}
     (не больше 3 показов экрана на весь сервер в звонках от 3 человек
      и не больше 3 — в звонках 1 на 1)

POST /check  {"sha256": ["<64 hex>", ...]}
     заголовок Authorization: Bearer <токен пользователя Matrix>
  -> {"malicious": {"<sha256>": "<название угрозы>"}}

Источники (включаются переменными окружения):
  - свой список   /data/blocklist.txt   (строка: sha256 [название])
  - MalwareBazaar MB_AUTH_KEY=<ключ>    (abuse.ch)
Только стандартная библиотека Python.
"""
import base64
import hashlib
import hmac
import json
import os
import re
import threading
import time
import urllib.parse
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PORT = int(os.environ.get("PORT", "8095"))
WHOAMI_URL = os.environ.get(
    "WHOAMI_URL", "https://chatcoop.a-vago.ru/_matrix/client/v3/account/whoami")
MB_AUTH_KEY = os.environ.get("MB_AUTH_KEY", "").strip()
BLOCKLIST = os.environ.get("BLOCKLIST", "/data/blocklist.txt")
MAX_HASHES = 20
UA = "alchetech-av/1.0 (+https://chatcoop.a-vago.ru)"
# Ограничение показа экрана (на весь сервер)
LK_URL = os.environ.get("LK_URL", "https://chatcoop.a-vago.ru/livekit/sfu").rstrip("/")
LK_KEY = os.environ.get("LK_KEY", "").strip()
LK_SECRET = os.environ.get("LK_SECRET", "").strip()
SHARE_LIMIT_GROUP = int(os.environ.get("SHARE_LIMIT_GROUP", "3"))  # звонки от 3 человек
SHARE_LIMIT_PAIR = int(os.environ.get("SHARE_LIMIT_PAIR", "3"))    # звонки 1 на 1
HEX64 = re.compile(r"^[0-9a-f]{64}$")

_lock = threading.Lock()
_tokens = {}      # токен -> (время, ок)
_results = {}     # sha256 -> (время, название или "")
_rate = {}        # токен -> [время запросов]
_blocklist = ({}, 0.0)


def log(*a):
    print(time.strftime("%Y-%m-%d %H:%M:%S"), *a, flush=True)


def load_blocklist():
    global _blocklist
    try:
        mtime = os.path.getmtime(BLOCKLIST)
    except OSError:
        return {}
    data, loaded = _blocklist
    if mtime == loaded:
        return data
    data = {}
    with open(BLOCKLIST, encoding="utf-8", errors="replace") as f:
        for line in f:
            parts = line.strip().split(None, 1)
            if parts and HEX64.match(parts[0].lower()):
                data[parts[0].lower()] = parts[1] if len(parts) > 1 else "свой список"
    _blocklist = (data, mtime)
    log("blocklist loaded:", len(data))
    return data


def token_ok(token):
    now = time.time()
    with _lock:
        hit = _tokens.get(token)
        if hit and now - hit[0] < 600:
            return hit[1]
    ok = False
    try:
        req = urllib.request.Request(WHOAMI_URL, headers={"Authorization": "Bearer " + token,
                                                          "User-Agent": UA})
        with urllib.request.urlopen(req, timeout=5) as r:
            ok = r.status == 200 and "user_id" in json.loads(r.read())
    except Exception:
        ok = False
    with _lock:
        _tokens[token] = (now, ok)
        if len(_tokens) > 5000:
            _tokens.clear()
    return ok


def rate_ok(token):
    now = time.time()
    with _lock:
        q = [t for t in _rate.get(token, []) if now - t < 60]
        if len(q) >= 60:
            _rate[token] = q
            return False
        q.append(now)
        _rate[token] = q
    return True


def mb_lookup(h):
    data = urllib.parse.urlencode({"query": "get_info", "hash": h}).encode()
    req = urllib.request.Request("https://mb-api.abuse.ch/api/v1/", data=data,
                                 headers={"Auth-Key": MB_AUTH_KEY, "User-Agent": UA})
    # Ответ базы бывает очень большим и приходит медленно, а нам нужны
    # только первые поля: статус и название угрозы. Читаем начало ответа.
    # Читаем кусками и останавливаемся, как только увидели нужное
    # (не дожидаясь всего ответа). Не больше 8 КБ и не дольше 10 секунд.
    head = ""
    deadline = time.time() + 10
    with urllib.request.urlopen(req, timeout=10) as r:
        while len(head) < 8192 and time.time() < deadline:
            chunk = r.read1(2048)
            if not chunk:
                break
            head += chunk.decode("utf-8", "replace")
            status = re.search(r'"query_status"\s*:\s*"(\w+)"', head)
            if status and status.group(1) != "ok":
                return ""
            if re.search(r'"signature"\s*:\s*(null|"[^"]*")', head):
                break
    status = re.search(r'"query_status"\s*:\s*"(\w+)"', head)
    if not status or status.group(1) != "ok":
        return ""
    sig = re.search(r'"signature"\s*:\s*"([^"]+)"', head)
    ftype = re.search(r'"file_type"\s*:\s*"([^"]+)"', head)
    return (sig and sig.group(1)) or (ftype and "опасный файл ." + ftype.group(1)) or "MalwareBazaar"


def lookup(h):
    now = time.time()
    with _lock:
        hit = _results.get(h)
        if hit and now - hit[0] < 6 * 3600:
            return hit[1]
    verdict = load_blocklist().get(h, "")
    if not verdict and MB_AUTH_KEY:
        try:
            verdict = mb_lookup(h)
        except Exception as e:
            log("MalwareBazaar error:", e)
    with _lock:
        _results[h] = (now, verdict)
        if len(_results) > 50000:
            _results.clear()
    return verdict


def _b64(data):
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode()


def lk_token(video):
    now = int(time.time())
    header = _b64(json.dumps({"alg": "HS256", "typ": "JWT"}).encode())
    payload = _b64(json.dumps({"iss": LK_KEY, "nbf": now - 10, "exp": now + 60,
                               "video": video}).encode())
    sig = hmac.new(LK_SECRET.encode(), (header + "." + payload).encode(),
                   hashlib.sha256).digest()
    return header + "." + payload + "." + _b64(sig)


def lk_call(method, body, video):
    req = urllib.request.Request(
        LK_URL + "/twirp/livekit.RoomService/" + method,
        data=json.dumps(body).encode(),
        headers={"Authorization": "Bearer " + lk_token(video),
                 "Content-Type": "application/json", "User-Agent": UA})
    with urllib.request.urlopen(req, timeout=5) as r:
        return json.loads(r.read() or b"{}")


_share_cache = (0.0, (0, 0))


def count_shares():
    """Сколько экранов показывают сейчас: (в звонках от 3 человек, в звонках 1 на 1)."""
    global _share_cache
    now = time.time()
    if now - _share_cache[0] < 3:
        return _share_cache[1]
    group = pair = 0
    for room in lk_call("ListRooms", {}, {"roomList": True}).get("rooms", []):
        name = room.get("name", "")
        parts = lk_call("ListParticipants", {"room": name},
                        {"roomAdmin": True, "room": name}).get("participants", [])
        shares = sum(1 for pa in parts for t in pa.get("tracks", [])
                     if t.get("source") in ("SCREEN_SHARE", 3) and not t.get("muted"))
        if len(parts) >= 3:
            group += shares
        else:
            pair += shares
    _share_cache = (now, (group, pair))
    return group, pair


class Handler(BaseHTTPRequestHandler):
    server_version = "alchetech-av"

    def _send(self, code, obj):
        body = json.dumps(obj, ensure_ascii=False).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path == "/health":
            return self._send(200, {"ok": True, "malwarebazaar": bool(MB_AUTH_KEY),
                                    "share_limit": bool(LK_KEY and LK_SECRET),
                                    "blocklist": len(load_blocklist())})
        self._send(404, {"error": "not found"})

    def do_POST(self):
        path = self.path.rstrip("/")
        if path not in ("/check", "/av/v1/check", "/share", "/av/v1/share"):
            return self._send(404, {"error": "not found"})
        auth = self.headers.get("Authorization", "")
        token = auth[7:].strip() if auth.startswith("Bearer ") else ""
        if not token or not token_ok(token):
            return self._send(401, {"error": "unauthorized"})
        if not rate_ok(token):
            return self._send(429, {"error": "too many requests"})
        if path.endswith("/share"):
            return self.share()
        try:
            n = min(int(self.headers.get("Content-Length", "0")), 8192)
            hashes = json.loads(self.rfile.read(n)).get("sha256", [])
            hashes = [h.lower() for h in hashes if isinstance(h, str)][:MAX_HASHES]
        except Exception:
            return self._send(400, {"error": "bad request"})
        bad = {}
        for h in hashes:
            if HEX64.match(h):
                v = lookup(h)
                if v:
                    bad[h] = v
        if bad:
            log("malicious:", ", ".join("%s (%s)" % (k[:16], v) for k, v in bad.items()))
        self._send(200, {"malicious": bad})

    def share(self):
        """Можно ли сейчас начать показ экрана. Тело: {"group": true|false}."""
        try:
            n = min(int(self.headers.get("Content-Length", "0")), 1024)
            group = bool(json.loads(self.rfile.read(n) or b"{}").get("group"))
        except Exception:
            return self._send(400, {"error": "bad request"})
        limit = SHARE_LIMIT_GROUP if group else SHARE_LIMIT_PAIR
        if not (LK_KEY and LK_SECRET):
            return self._send(200, {"allowed": True, "active": 0, "limit": limit})
        try:
            g, p = count_shares()
        except Exception as e:
            log("LiveKit error:", e)
            return self._send(200, {"allowed": True, "active": 0, "limit": limit})
        active = g if group else p
        allowed = active < limit
        if not allowed:
            log("screen share denied:", "group" if group else "pair", active, "/", limit)
        self._send(200, {"allowed": allowed, "active": active, "limit": limit})

    def log_message(self, fmt, *args):
        pass


if __name__ == "__main__":
    log("alchetech-av on port", PORT, "| MalwareBazaar:", bool(MB_AUTH_KEY),
        "| blocklist:", len(load_blocklist()),
        "| share limit:", bool(LK_KEY and LK_SECRET), SHARE_LIMIT_GROUP, SHARE_LIMIT_PAIR)
    ThreadingHTTPServer(("0.0.0.0", PORT), Handler).serve_forever()
