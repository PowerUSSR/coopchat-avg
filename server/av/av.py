#!/usr/bin/env python3
"""АлХиТех Чат — проверка отпечатков файлов (SHA-256) по базам вирусов.

Приложение присылает только отпечатки, сам файл сюда не попадает
(в чате сквозное шифрование). Отвечает, какие из отпечатков опасны.

POST /share  {"group": true|false} -> {"allowed": bool, "active": N, "limit": 3}
     (не больше 3 показов экрана на весь сервер в звонках от 3 человек
      и не больше 3 — в звонках 1 на 1)

POST /report {...технический отчёт телефона/ПК...} -> {"ok": true}
     (модель, версия приложения, разрешения, последние ошибки — без переписки)
     просмотр на сервере: docker exec alchetech-av python /app/av.py report [логин]

POST /store-report {...отчёт магазина «АлХиТех Приложения»...} -> {"ok": true}
     заголовок X-Store-Key: alchetech-store-v1 (магазин работает без входа в чат)
     в таблице такие строки видны с логином «магазин»

POST /check  {"sha256": ["<64 hex>", ...]}
     заголовок Authorization: Bearer <токен пользователя Matrix>
  -> {"malicious": {"<sha256>": "<название угрозы>"}}

Источники (включаются переменными окружения):
  - свой список   /data/blocklist.txt   (строка: sha256 [название])
  - MalwareBazaar MB_AUTH_KEY=<ключ>    (abuse.ch)
Только стандартная библиотека Python.
"""
import base64
import calendar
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
REPORTS = os.environ.get("REPORTS", "/data/reports")
STORE_KEY = os.environ.get("STORE_KEY", "alchetech-store-v1")
MAX_REPORT = 96 * 1024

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


def token_user(token):
    """Логин Matrix владельца токена (кэш 10 минут) или None."""
    now = time.time()
    with _lock:
        hit = _tokens.get(token)
        if hit and now - hit[0] < 600:
            return hit[1]
    user = None
    try:
        req = urllib.request.Request(WHOAMI_URL, headers={"Authorization": "Bearer " + token,
                                                          "User-Agent": UA})
        with urllib.request.urlopen(req, timeout=5) as r:
            if r.status == 200:
                user = json.loads(r.read()).get("user_id")
    except Exception:
        user = None
    with _lock:
        _tokens[token] = (now, user)
        if len(_tokens) > 5000:
            _tokens.clear()
    return user


def token_ok(token):
    return token_user(token) is not None


def _safe_name(user):
    return re.sub(r"[^A-Za-z0-9._=-]", "_", user.lstrip("@").split(":")[0])[:64] or "unknown"


def save_report(user, report):
    os.makedirs(REPORTS, exist_ok=True)
    report = dict(report)
    report["user"] = user
    report["received"] = time.strftime("%Y-%m-%d %H:%M:%S")
    report["receivedAt"] = round(time.time(), 1)
    dev = str(report.get("deviceId") or "device")[:40]
    name = "%s__%s.json" % (_safe_name(user), re.sub(r"[^A-Za-z0-9_-]", "_", dev))
    tmp = os.path.join(REPORTS, name + ".tmp")
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(report, f, ensure_ascii=False, indent=1)
    os.replace(tmp, os.path.join(REPORTS, name))
    hist = os.path.join(REPORTS, "history.jsonl")
    if os.path.exists(hist) and os.path.getsize(hist) > 5 * 1024 * 1024:
        os.replace(hist, hist + ".old")
    with open(hist, "a", encoding="utf-8") as f:
        f.write(json.dumps(report, ensure_ascii=False) + "\n")


def _yn(v):
    return "да" if v is True else ("НЕТ" if v is False else "?")


def _ago(r):
    """Как давно пришёл отчёт: по старому судить о телефоне нельзя."""
    try:
        t = r.get("receivedAt") or calendar.timegm(
            time.strptime(str(r.get("received")), "%Y-%m-%d %H:%M:%S"))
        h = (time.time() - float(t)) / 3600
    except (TypeError, ValueError):
        return "?"
    if h < 1:
        return "только что"
    return "%d ч назад" % h if h < 48 else "%d дн назад" % (h / 24)


def print_reports(who=None):
    """Таблица по всем устройствам или полный отчёт по одному логину."""
    if not os.path.isdir(REPORTS):
        print("Отчётов пока нет.")
        return
    files = sorted(f for f in os.listdir(REPORTS) if f.endswith(".json"))
    rows = []
    for f in files:
        try:
            with open(os.path.join(REPORTS, f), encoding="utf-8") as fh:
                rows.append(json.load(fh))
        except Exception:
            continue
    if who:
        who = who.lstrip("@").split(":")[0].lower()
        rows = [r for r in rows if _safe_name(r.get("user", "")).lower() == who]
        if not rows:
            print("Нет отчётов для", who)
        for r in rows:
            print(json.dumps(r, ensure_ascii=False, indent=2))
            print()
        return
    print("%-14s %-30s %-12s %-7s %-6s %-9s %-6s %-17s %-7s %s" % (
        "логин", "устройство", "система", "сборка", "уведом", "весьэкран", "фон", "последний пуш", "ошибок",
        "отчёт пришёл"))
    for r in rows:
        d = r.get("device", {}) or {}
        p = r.get("permissions", {}) or {}
        push = r.get("lastPush", {}) or {}
        if r.get("source") == "store":
            inst = r.get("installed", {}) or {}
            print("%-14s %-30s %-12s %-7s %-6s %-9s %-6s %-17s %-7s %s" % (
                "магазин",
                ("%s %s" % (d.get("manufacturer", ""), d.get("model", ""))).strip()[:30],
                str(d.get("os", ""))[:12],
                str(inst.get("ru.alchetech.chat", "—"))[:7],
                _yn(p.get("notifications")),
                "уст:" + _yn(p.get("installApps")),
                _yn(p.get("battery")),
                str(r.get("lastCheck") or "—")[:17],
                len(r.get("errors", []) or []), _ago(r)))
            continue
        print("%-14s %-30s %-12s %-7s %-6s %-9s %-6s %-17s %-7s %s" % (
            _safe_name(r.get("user", ""))[:14],
            ("%s %s" % (d.get("manufacturer", ""), d.get("model", ""))).strip()[:30],
            str(d.get("os", ""))[:12],
            str((r.get("app", {}) or {}).get("build", ""))[:7],
            _yn(p.get("notifications")),
            _yn(p.get("fullScreen")),
            _yn(p.get("battery")),
            str(push.get("at", "—"))[:17],
            len(r.get("errors", []) or []), _ago(r)))
    print()
    print("Подробно по одному: docker exec alchetech-av python /app/av.py report <логин>")
    print("Звонки и уведомления: docker exec alchetech-av python /app/av.py stats")


# ---------- Сводка по звонкам и уведомлениям ----------

def _read_history():
    """Все отчёты чата по порядку: старая история, новая, последние файлы.

    Отдаём по одному, а не списком: у контейнера всего 128 МБ памяти."""
    for name in ("history.jsonl.old", "history.jsonl"):
        try:
            with open(os.path.join(REPORTS, name), encoding="utf-8") as f:
                for line in f:
                    try:
                        r = json.loads(line)
                    except ValueError:
                        continue
                    if isinstance(r, dict) and r.get("source") != "store":
                        yield r
        except OSError:
            continue
    try:
        names = sorted(n for n in os.listdir(REPORTS) if n.endswith(".json"))
    except OSError:
        return
    for n in names:
        try:
            with open(os.path.join(REPORTS, n), encoding="utf-8") as f:
                r = json.load(f)
        except (OSError, ValueError):
            continue
        if isinstance(r, dict) and r.get("source") != "store":
            yield r


def _num(v):
    return v if isinstance(v, (int, float)) and not isinstance(v, bool) else None


def _median(values):
    v = sorted(x for x in values if x is not None)
    if not v:
        return None
    m = len(v) // 2
    return v[m] if len(v) % 2 else (v[m - 1] + v[m]) / 2


def _sec(v):
    if v is None:
        return "—"
    if abs(v) < 60:
        return "%.1f с" % v
    if abs(v) < 3600:
        return "%.0f мин" % (v / 60)
    return "%.1f ч" % (v / 3600)


def _collect(days):
    """Собирает журналы всех телефонов: повторы из разных отчётов убирает."""
    since = time.time() - days * 86400
    devices = {}
    for r in _read_history():
        key = (r.get("user"), r.get("deviceId"))
        d = devices.setdefault(key, {"calls": {}, "pushes": {}, "last": {}})
        d["last"] = r
        # Насколько спешат часы телефона относительно сервера.
        skew = 0.0
        sent, got = _num(r.get("collectedAtMs")), _num(r.get("receivedAt"))
        if sent is not None and got is not None:
            skew = sent / 1000 - got
            if abs(skew) < 3:   # обычное время доставки отчёта
                skew = 0.0
        for c in r.get("calls") or []:
            if not isinstance(c, dict) or (_num(c.get("t")) or 0) < since:
                continue
            c = dict(c)
            if _num(c.get("push")) is not None:
                c["push"] = c["push"] - skew
            d["calls"][c.get("id")] = c
        for p in r.get("pushes") or []:
            if not isinstance(p, dict) or (_num(p.get("t")) or 0) < since:
                continue
            p = dict(p)
            if _num(p.get("d")) is not None:
                p["d"] = p["d"] - skew
            d["pushes"][(p.get("t"), p.get("k"), p.get("ms"))] = p
    return devices


_RES = {
    "answered": "ответил", "accepted": "принял", "declined": "отклонил",
    "missed": "не взял трубку", "cancelled": "звонящий положил трубку",
    "late": "пришёл поздно", "elsewhere": "ответил на другом устройстве",
    "noanswer": "не ответили", "failed": "ошибка", "ringing": "мелодия оборвалась",
    "calling": "оборвался вызов",
}


def _problems(d):
    """Что на этом телефоне мешает звонкам, простыми словами."""
    r, out = d["last"], []
    perm, st = r.get("permissions") or {}, r.get("state") or {}
    if perm.get("notifications") is False:
        out.append("уведомления запрещены")
    if perm.get("fullScreen") is False:
        out.append("нет разрешения «звонок на весь экран»")
    if perm.get("battery") is False:
        out.append("чату ограничена батарея")
    if st.get("bgRestricted"):
        out.append("телефон запретил чату работать в фоне")
    if (_num(st.get("bucket")) or 0) >= 40:
        out.append("Android считает чат редко нужным и будит его с задержкой")
    if st.get("saver"):
        out.append("включено энергосбережение")
    if st.get("dataSaver"):
        out.append("включена экономия трафика")
    if st.get("dnd"):
        out.append("режим «Не беспокоить»")
    if st.get("ringer") in ("без звука", "вибрация"):
        out.append("звук звонка выключен (%s)" % st["ringer"])
    vol, top = _num(st.get("ringVolume")), _num(st.get("ringVolumeMax"))
    if vol is not None and top and st.get("ringer") == "обычный" and vol * 3 <= top:
        out.append("тихая мелодия: %d из %d" % (vol, top))
    if st.get("miuiAutoStart") is False:
        out.append("Xiaomi: выключен автозапуск")
    if st.get("miuiLockScreen") is False:
        out.append("Xiaomi: запрещён показ на экране блокировки")
    if st and r.get("platform") == "android" and not st.get("gms"):
        out.append("не найдены сервисы Google: уведомления могут не приходить")
    if r.get("platform") == "android" and r.get("pushers") == []:
        out.append("телефон не зарегистрирован для уведомлений")
    week = time.time() - 7 * 86400
    kills = [e for e in st.get("exits") or [] if isinstance(e, dict)
             and (_num(e.get("t")) or 0) > week
             # «Закрыт системой» и «закрыт человеком» не считаем: туда же
             # попадают обновления и смахивание чата с экрана.
             and str(e.get("why", "")).startswith("нехватка")]
    if len(kills) >= 3:
        out.append("чат закрывается из-за нехватки памяти: %d раз за неделю" % len(kills))
    if st.get("storeBackground") is False:
        out.append("магазину не разрешена работа в фоне: обновления опаздывают")
    late = [p for p in d["pushes"].values() if (_num(p.get("d")) or 0) > 60]
    if len(late) >= 3:
        out.append("уведомления опаздывают: %d раз больше минуты" % len(late))
    broken = [c for c in d["calls"].values() if c.get("res") == "ringing"
              and time.time() - (_num(c.get("t")) or 0) > 300]
    if broken:
        out.append("мелодия обрывалась сама: %d раз" % len(broken))
    return out


def _print_store_stats():
    """Магазин: как часто его будит Android и ставит ли он обновления сам."""
    rows = []
    try:
        names = sorted(n for n in os.listdir(REPORTS) if n.endswith(".json"))
    except OSError:
        return
    for n in names:
        try:
            with open(os.path.join(REPORTS, n), encoding="utf-8") as f:
                r = json.load(f)
        except (OSError, ValueError):
            continue
        if isinstance(r, dict) and r.get("source") == "store":
            rows.append(r)
    if not rows:
        return
    print()
    print("== Обновления через магазин ==")
    row = "%-26s %-7s %-6s %-14s %-22s %s"
    print(row % ("устройство", "чат", "фон", "проверяет", "последняя установка", "отчёт"))
    for r in rows:
        dev = r.get("device") or {}
        checks = sorted(t for t in (r.get("checks") or []) if _num(t) is not None)
        gap = _median([b - a for a, b in zip(checks, checks[1:])])
        last = next((h for h in r.get("history") or [] if isinstance(h, dict)
                     and h.get("package") == "ru.alchetech.chat"), None)
        print(row % (
            ("%s %s" % (dev.get("manufacturer", ""), dev.get("model", ""))).strip()[:26],
            (r.get("installed") or {}).get("ru.alchetech.chat", "—"),
            _yn((r.get("permissions") or {}).get("battery")),
            "раз в " + _sec(gap) if gap else "нет данных",
            "%s, %s" % (last.get("build"), "без вопросов" if last.get("silent") else "с нажатием")
            if last else "—",
            _ago(r)))


def print_stats(days=7):
    devices = _collect(days)
    if not devices:
        print("Отчётов пока нет.")
        return
    fresh = {k: d for k, d in devices.items() if d["calls"] or d["pushes"]}
    print("Сводка за %d дн. Устройств с журналом: %d из %d." % (
        days, len(fresh), len(devices)))
    if not fresh:
        print("Журнал появится после обновления чата до сборки, которая его ведёт.")

    # 1. Дошёл ли звонок: сверяем номера звонков у звонящего и у собеседника.
    seen = {}
    for (user, _), d in devices.items():
        for c in d["calls"].values():
            if c.get("dir") == "in" and c.get("ring"):
                seen.setdefault(c["ring"], []).append(c)
    outgoing = [c for d in devices.values() for c in d["calls"].values()
                if c.get("dir") == "out" and c.get("ring")]
    reached = [c for c in outgoing if c["ring"] in seen]
    rung = [c for c in outgoing if any(_num(s.get("show")) is not None
                                       for s in seen.get(c["ring"], []))]
    print()
    print("== Доходят ли звонки ==")
    print("Позвонили: %d. Отметились на телефоне собеседника: %d, зазвонили: %d." % (
        len(outgoing), len(reached), len(rung)))
    if len(reached) < len(outgoing):
        print("Остальные %d: телефон звонка не видел, либо собеседник был за ПК, либо"
              % (len(outgoing) - len(reached)))
        print("его телефон ещё не прислал свежий отчёт (отчёт уходит раз в сутки).")

    # 2. Таблица по телефонам.
    print()
    print("== По телефонам ==")
    row = "%-14s %-22s %-6s %-7s %-10s %-10s %-9s %-9s %-10s %-8s %s"
    print(row % ("логин", "устройство", "сборка", "уведом.", "обычно за", "дольше всех",
                 "сбоев", "входящих", "звонит за", "соедин.", "обрывов"))
    order = sorted(devices.items(), key=lambda kv: str(kv[0][0]))
    for (user, _), d in order:
        r = d["last"]
        dev = r.get("device") or {}
        pushes = [p for p in d["pushes"].values() if p.get("k") != "clear"]
        delays = [_num(p.get("d")) for p in pushes if _num(p.get("d")) is not None]
        calls = list(d["calls"].values())
        incoming = [c for c in calls if c.get("dir") == "in"]
        # От нажатия «Позвонить» до мелодии: путь уведомления + показ.
        ring = [c["push"] + c["show"] / 1000 for c in incoming
                if _num(c.get("push")) is not None and _num(c.get("show")) is not None]
        conn = [c["conn"] / 1000 for c in calls if _num(c.get("conn")) is not None]
        drops = sum(int(_num(c.get("rec")) or 0) for c in calls) + \
            sum(1 for c in calls if c.get("drop"))
        print(row % (
            _safe_name(str(user or ""))[:14],
            ("%s %s" % (dev.get("manufacturer", ""), dev.get("model", ""))).strip()[:22],
            str((r.get("app") or {}).get("build", ""))[:6],
            len(pushes), _sec(_median(delays)), _sec(max(delays) if delays else None),
            sum(1 for p in pushes if p.get("err")), len(incoming),
            _sec(_median(ring)), _sec(_median(conn)), drops))

    # 3. Уведомления при выключенном экране и во сне — самое трудное место.
    print()
    print("== Когда экран выключен ==")
    any_row = False
    for (user, _), d in order:
        off = [_num(p.get("d")) for p in d["pushes"].values()
               if p.get("screen") is False and _num(p.get("d")) is not None]
        if not off:
            continue
        any_row = True
        print("%-14s уведомлений: %d, обычно за %s, дольше всех %s" % (
            _safe_name(str(user or ""))[:14], len(off), _sec(_median(off)), _sec(max(off))))
    if not any_row:
        print("Данных пока нет.")

    # 4. Чем кончались звонки.
    print()
    print("== Чем кончались звонки ==")
    for title, way in (("Входящие", "in"), ("Исходящие", "out")):
        count = {}
        for d in devices.values():
            for c in d["calls"].values():
                if c.get("dir") == way:
                    name = _RES.get(c.get("res"), "неизвестно")
                    count[name] = count.get(name, 0) + 1
        print("%s: %s" % (title, ", ".join("%s — %d" % kv for kv in sorted(
            count.items(), key=lambda kv: -kv[1])) or "нет"))
    nets = {}
    for d in devices.values():
        for c in d["calls"].values():
            n = nets.setdefault(str(c.get("net") or "?"), [0, 0])
            n[0] += 1
            n[1] += c.get("res") == "failed"
    if nets:
        print("По сети: " + ", ".join("%s — %d (ошибок %d)" % (k, v[0], v[1])
                                      for k, v in sorted(nets.items())))

    _print_store_stats()

    # 5. Что поправить.
    print()
    print("== На что обратить внимание ==")
    clean = True
    for (user, _), d in order:
        for text in _problems(d):
            clean = False
            print("%-14s %s" % (_safe_name(str(user or ""))[:14], text))
    if clean:
        print("Замечаний нет.")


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
        if path in ("/store-report", "/av/v1/store-report"):
            return self.store_report()
        if path not in ("/check", "/av/v1/check", "/share", "/av/v1/share",
                        "/report", "/av/v1/report"):
            return self._send(404, {"error": "not found"})
        auth = self.headers.get("Authorization", "")
        token = auth[7:].strip() if auth.startswith("Bearer ") else ""
        user = token_user(token) if token else None
        if not user:
            return self._send(401, {"error": "unauthorized"})
        if not rate_ok(token):
            return self._send(429, {"error": "too many requests"})
        if path.endswith("/share"):
            return self.share()
        if path.endswith("/report"):
            return self.report(user)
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

    def report(self, user):
        """Технический отчёт устройства: сохраняем последний по каждому устройству."""
        try:
            n = int(self.headers.get("Content-Length", "0"))
            if n <= 0 or n > MAX_REPORT:
                return self._send(413, {"error": "too large"})
            data = json.loads(self.rfile.read(n))
            if not isinstance(data, dict):
                raise ValueError("not an object")
        except Exception:
            return self._send(400, {"error": "bad request"})
        try:
            save_report(user, data)
        except Exception as e:
            log("report save error:", e)
            return self._send(500, {"error": "save failed"})
        d = data.get("device", {}) or {}
        log("report:", user, d.get("manufacturer", ""), d.get("model", ""),
            "reason=%s" % data.get("reason", ""))
        self._send(200, {"ok": True})

    def store_report(self):
        """Отчёт магазина: без токена чата, по общему ключу магазина."""
        if self.headers.get("X-Store-Key", "") != STORE_KEY:
            return self._send(401, {"error": "unauthorized"})
        try:
            n = int(self.headers.get("Content-Length", "0"))
            if n <= 0 or n > MAX_REPORT:
                return self._send(413, {"error": "too large"})
            data = json.loads(self.rfile.read(n))
            if not isinstance(data, dict):
                raise ValueError("not an object")
        except Exception:
            return self._send(400, {"error": "bad request"})
        dev = re.sub(r"[^A-Za-z0-9_-]", "_", str(data.get("deviceId") or "device"))[:40]
        if not rate_ok("store:" + dev):
            return self._send(429, {"error": "too many requests"})
        data["source"] = "store"
        data["deviceId"] = dev
        try:
            save_report("store", data)
        except Exception as e:
            log("store report save error:", e)
            return self._send(500, {"error": "save failed"})
        d = data.get("device", {}) or {}
        log("store report:", d.get("manufacturer", ""), d.get("model", ""),
            "reason=%s" % data.get("reason", ""))
        self._send(200, {"ok": True})

    def log_message(self, fmt, *args):
        pass


if __name__ == "__main__":
    import sys
    if len(sys.argv) > 1 and sys.argv[1] == "report":
        print_reports(sys.argv[2] if len(sys.argv) > 2 else None)
        sys.exit(0)
    if len(sys.argv) > 1 and sys.argv[1] == "stats":
        arg = sys.argv[2] if len(sys.argv) > 2 else "7"
        print_stats(int(arg) if arg.isdigit() and int(arg) > 0 else 7)
        sys.exit(0)
    log("alchetech-av on port", PORT, "| MalwareBazaar:", bool(MB_AUTH_KEY),
        "| blocklist:", len(load_blocklist()),
        "| share limit:", bool(LK_KEY and LK_SECRET), SHARE_LIMIT_GROUP, SHARE_LIMIT_PAIR)
    ThreadingHTTPServer(("0.0.0.0", PORT), Handler).serve_forever()
