#!/usr/bin/env python3
"""Brain dashboard server.

Serves the dashboard in web/ and forwards /api/* to the Brain's edge function, adding the
Brain's secret key on the way. The key stays in this process: no browser sees it, and nothing
here prints it.

On this Mac:
    ./dashboard.sh          your real Brain at http://localhost:4747 (no password: only this Mac can open it)
    ./dashboard.sh --demo   made-up memories, nothing leaves this Mac

On a server (say brain.example.com), settings come from the environment (an env file):
    BRAIN_URL               the Brain's connector address, ending in /mcp
    BRAIN_PUBLIC_HOST       brain.example.com
    BRAIN_PASSWORD_HASH     from:  python3 serve.py --hash-password   (reads the password from stdin)
    BRAIN_STATE_DIR         where signed-in sessions are kept (default /var/lib/brain)

Protection:
- Listens on 127.0.0.1 only; the public reaches it through the Cloudflare Tunnel.
- With a public host set, every /api route except sign-in needs a session cookie
  (HttpOnly, Secure, SameSite=Strict, 30 days). Passwords are checked with scrypt.
- Wrong passwords: 5 per address per 15 minutes, 30 in all per 15 minutes, then a wait.
- Every /api request must carry the X-Brain-Dashboard header, which no other site can send
  without a CORS preflight this server never approves, and the Host must be ours.
- The Mac app pairs once with the password (POST /api/app/pair, same limits as sign-in) and gets
  two long-lived tokens, kept only as hashes here: an app token (Authorization: Bearer, full
  access, like a session) and a widget token that can read nothing but GET /api/widget (counts,
  map dots and open task titles; no memory text). Unpairing drops both.
"""

import base64
import colorsys
import hashlib
import hmac
import json
import math
import os
import random
import re
import secrets
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from collections import deque
from datetime import datetime, timedelta, timezone
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from zoneinfo import ZoneInfo

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))  # python -I leaves the script's folder off the path; claude.py lives here
import claude  # noqa: E402
WEB = HERE / "web"
PORT = int(os.environ.get("BRAIN_PORT", "4747"))
DEMO = "--demo" in sys.argv
PUBLIC_HOST = os.environ.get("BRAIN_PUBLIC_HOST", "").strip().lower() or None
PASSWORD_HASH = os.environ.get("BRAIN_PASSWORD_HASH", "").strip() or None
STATE_DIR = Path(os.environ.get("BRAIN_STATE_DIR", "/var/lib/brain"))
MAX_BODY = 16 * 1024
SESSION_DAYS = 30

ALLOWED_HOSTS = {f"127.0.0.1:{PORT}", f"localhost:{PORT}"} | ({PUBLIC_HOST} if PUBLIC_HOST else set())
ALLOWED_ORIGINS = {f"http://127.0.0.1:{PORT}", f"http://localhost:{PORT}"} | (
    {f"https://{PUBLIC_HOST}"} if PUBLIC_HOST else set()
)
COOKIE = "__Host-brain" if PUBLIC_HOST else "brain"
# Served under a path (the public demo is /demo on the same host); "" means the site root.
BASE_PATH = os.environ.get("BRAIN_BASE_PATH", "").strip().rstrip("/")
if BASE_PATH and not re.fullmatch(r"/[a-z0-9-]{1,30}", BASE_PATH):
    raise SystemExit("BRAIN_BASE_PATH must look like /demo")
DEMO_COOKIE = "brain-demo"

CSP = (
    "default-src 'self'; script-src 'self'; style-src 'self'; img-src 'self' data:; "
    "connect-src 'self'; font-src 'self'; object-src 'none'; base-uri 'none'; "
    "form-action 'self'; frame-ancestors 'none'"
)

SCRYPT = {"n": 2**15, "r": 8, "p": 1}


# ---------------------------------------------------------------------------------------------
# Passwords

def hash_password(password: str) -> str:
    salt = secrets.token_bytes(16)
    dk = hashlib.scrypt(password.encode(), salt=salt, maxmem=64 * 1024 * 1024, dklen=32, **SCRYPT)
    b64 = lambda b: base64.b64encode(b).decode()  # noqa: E731
    return f"scrypt${SCRYPT['n']}${SCRYPT['r']}${SCRYPT['p']}${b64(salt)}${b64(dk)}"


def check_password(password: str, stored: str) -> bool:
    try:
        kind, n, r, p, salt, want = stored.split("$")
        if kind != "scrypt":
            return False
        got = hashlib.scrypt(password.encode(), salt=base64.b64decode(salt), n=int(n), r=int(r), p=int(p),
                             maxmem=64 * 1024 * 1024, dklen=32)
        return hmac.compare_digest(got, base64.b64decode(want))
    except Exception:  # noqa: BLE001
        return False


# ---------------------------------------------------------------------------------------------
# Sessions: random tokens; only their hashes are kept (on disk on the server, so a restart
# doesn't sign you out).

class Sessions:
    def __init__(self, path: Path | None) -> None:
        self.path = path
        self.lock = threading.Lock()
        self.items: dict[str, float] = {}
        if path and path.exists():
            try:
                self.items = {k: float(v) for k, v in json.loads(path.read_text()).items()}
            except Exception:  # noqa: BLE001
                self.items = {}

    @staticmethod
    def _key(token: str) -> str:
        return hashlib.sha256(token.encode()).hexdigest()

    def _save(self) -> None:
        if not self.path:
            return
        tmp = self.path.with_suffix(".tmp")
        tmp.write_text(json.dumps(self.items))
        os.chmod(tmp, 0o600)
        tmp.replace(self.path)

    def create(self) -> str:
        token = secrets.token_urlsafe(32)
        with self.lock:
            now = time.time()
            self.items = {k: v for k, v in self.items.items() if v > now}
            self.items[self._key(token)] = now + SESSION_DAYS * 86400
            self._save()
        return token

    def valid(self, token: str | None) -> bool:
        if not token or len(token) > 100:
            return False
        with self.lock:
            exp = self.items.get(self._key(token))
        return exp is not None and exp > time.time()

    def drop_keys(self, keys: list[str]) -> None:
        with self.lock:
            if any(self.items.pop(k, None) is not None for k in list(keys)):
                self._save()

    def drop(self, token: str | None) -> None:
        if not token:
            return
        with self.lock:
            if self.items.pop(self._key(token), None) is not None:
                self._save()


class Limiter:
    """Wrong-password limits: per address, and for everyone together."""

    WINDOW = 15 * 60
    PER_ADDR = 5
    TOTAL = 30

    def __init__(self) -> None:
        self.lock = threading.Lock()
        self.by_addr: dict[str, deque] = {}
        self.all: deque = deque()

    def _trim(self, q: deque, now: float) -> None:
        while q and q[0] < now - self.WINDOW:
            q.popleft()

    def wait_for(self, addr: str) -> int:
        """Seconds until this address may try again; 0 if it may now."""
        now = time.time()
        with self.lock:
            q = self.by_addr.get(addr, deque())
            self._trim(q, now)
            self._trim(self.all, now)
            waits = []
            if len(q) >= self.PER_ADDR:
                waits.append(q[0] + self.WINDOW - now)
            if len(self.all) >= self.TOTAL:
                waits.append(self.all[0] + self.WINDOW - now)
            return int(max(waits)) + 1 if waits else 0

    def fail(self, addr: str) -> None:
        now = time.time()
        with self.lock:
            self.by_addr.setdefault(addr, deque()).append(now)
            self.all.append(now)
            if len(self.by_addr) > 5000:
                self.by_addr = {k: v for k, v in self.by_addr.items() if v and v[-1] > now - self.WINDOW}

    def ok(self, addr: str) -> None:
        with self.lock:
            self.by_addr.pop(addr, None)


SCRYPT_SLOTS = threading.BoundedSemaphore(2)  # scrypt uses ~32 MB each; at most two at once


# ---------------------------------------------------------------------------------------------
# Where the Brain is

class AppTokens:
    """Paired Mac apps: {hash: {"kind": "app"|"widget", "pair": id, "name": str, "created": t}}."""

    def __init__(self, path: Path | None) -> None:
        self.path = path
        self.lock = threading.Lock()
        self.items: dict[str, dict] = {}
        if path and path.exists():
            try:
                self.items = {k: v for k, v in json.loads(path.read_text()).items() if isinstance(v, dict)}
            except Exception:  # noqa: BLE001
                self.items = {}

    def _save(self) -> None:
        if not self.path:
            return
        tmp = self.path.with_suffix(".tmp")
        tmp.write_text(json.dumps(self.items))
        os.chmod(tmp, 0o600)
        tmp.replace(self.path)

    def pair(self, name: str) -> dict:
        pair = secrets.token_hex(8)
        app, widget = secrets.token_urlsafe(32), secrets.token_urlsafe(32)
        with self.lock:
            now = time.time()
            for token, kind in ((app, "app"), (widget, "widget")):
                self.items[Sessions._key(token)] = {"kind": kind, "pair": pair, "name": name, "created": now}
            self._save()
        return {"app": app, "widget": widget}

    def kind(self, token: str | None) -> tuple[str, str] | None:
        if not token or len(token) > 100:
            return None
        with self.lock:
            item = self.items.get(Sessions._key(token))
        return (item["kind"], item["pair"]) if item else None

    def add_session(self, pair: str, session_key: str) -> None:
        """Remembers a dashboard session made for this pairing, so unpairing ends it too."""
        with self.lock:
            for v in self.items.values():
                if v.get("pair") == pair and v.get("kind") == "app":
                    v["sessions"] = (v.get("sessions") or [])[-20:] + [session_key]
            self._save()

    def unpair(self, pair: str) -> list[str]:
        """Drops both keys of a pairing; returns the session hashes made for it."""
        with self.lock:
            gone = [k for v in self.items.values() if v.get("pair") == pair for k in (v.get("sessions") or [])]
            self.items = {k: v for k, v in self.items.items() if v.get("pair") != pair}
            self._save()
        return gone


PALETTE = {
    "person": "#ff5fa8", "project": "#5b8cff", "cars": "#ff9a3c", "preference": "#a77bff", "tennis": "#b6ff3c",
    "sport": "#4dff8f", "tech": "#2ff0d8", "identity": "#ffd84a", "school": "#3fd6ff", "music": "#ff4f6d",
    "health": "#6bff6b", "family": "#f39bff", "work": "#8fb8ff", "money": "#ffe94a", "goal": "#ff8a7a",
    "career": "#9da8ff", "test": "#94a3b8", "general": "#cfd8e6", "hobby": "#ffb25c",
}


def color_of(cat: str) -> str:
    """Same colours as the map (web/app.js colorOf)."""
    if cat in PALETTE:
        return PALETTE[cat]
    h = 0
    for ch in cat:
        h = (h * 31 + ord(ch)) % 360
    r, g, b = colorsys.hls_to_rgb(h / 360, 0.70, 0.85)
    return "#%02x%02x%02x" % (round(r * 255), round(g * 255), round(b * 255))


def widget_payload(memories: list[dict], links: list, tasks: list[dict]) -> dict:
    """What the desktop widget may show: counts, dots and open task titles. No memory text."""
    index = {m["id"]: i for i, m in enumerate(memories)}
    try:  # BRAIN_TZ (e.g. America/New_York) decides when "today" starts; else the server's own zone
        local = ZoneInfo(os.environ["BRAIN_TZ"]) if os.environ.get("BRAIN_TZ") else datetime.now().astimezone().tzinfo
    except Exception:  # noqa: BLE001 - unknown zone or no time zone data
        local = timezone.utc
    today = datetime.now(local).date()
    def day(iso: str) -> object:
        try:
            return datetime.fromisoformat(iso.replace("Z", "+00:00")).astimezone(local).date()
        except ValueError:
            return None
    counts: dict[str, int] = {}
    for m in memories:
        counts[m["category"]] = counts.get(m["category"], 0) + 1
    open_tasks = [t for t in tasks if not t.get("done")]
    return {
        "count": len(memories),
        "newToday": sum(1 for m in memories if day(str(m.get("created_at") or "")) == today),
        "topics": [{"name": k, "count": v, "color": color_of(k)} for k, v in sorted(counts.items(), key=lambda kv: -kv[1])],
        "dots": [[round(float(m.get("x", 0)), 3), round(float(m.get("y", 0)), 3), color_of(m["category"])] for m in memories],
        "links": [[index[a], index[b]] for a, b, *_ in links if a in index and b in index],
        "openTasks": len(open_tasks),
        "tasks": [{"id": t["id"], "title": t["title"], "due": t.get("due"), "priority": t.get("priority", 0)}
                  for t in open_tasks[:8]],
        "at": datetime.now(timezone.utc).isoformat(timespec="seconds"),
    }


def brain_base() -> str:
    """The function's address up to and including the key, without the trailing /mcp."""
    url = os.environ.get("BRAIN_URL", "").strip()
    if not url:
        path = HERE / "connector-url.txt"
        if not path.exists():
            raise SystemExit("Set BRAIN_URL, or put the Brain's connector address in connector-url.txt.")
        url = path.read_text().strip()
    if not url.startswith("https://") or not url.endswith("/mcp"):
        raise SystemExit("The Brain's address should be the connector address, ending in /mcp.")
    return url[: -len("/mcp")]


# ---------------------------------------------------------------------------------------------
# Demo data: made up, kept in memory, gone when the server stops.

class Demo:
    TOPICS = {
        "identity": ["Alex is 17 and lives near the coast.", "Alex goes by Lex with friends.",
                     "Alex is a night owl who does best work after 9pm."],
        "preference": ["Alex wants short, direct answers first, details after.",
                       "Alex prefers dark mode in every app.", "Alex likes code examples in TypeScript.",
                       "Alex dislikes long bullet lists."],
        "project": ["Alex is building a weather app for surfers.", "Alex runs a home lab on an old laptop.",
                    "Alex is writing a Discord bot for the school robotics team.",
                    "Alex wants the surf app to show tide charts.", "Alex's home lab runs Jellyfin and Pi-hole."],
        "music": ["Alex plays bass in a garage band.", "Alex is learning slap bass.",
                  "Alex's favourite album this year is a lo-fi jazz record."],
        "sport": ["Alex surfs most weekend mornings.", "Alex is training for a 10k in March.",
                  "Alex's best 5k time is 22 minutes."],
        "school": ["Alex takes AP Computer Science and AP Physics.", "Alex wants to study robotics in college.",
                   "Alex is captain of the robotics team."],
        "person": ["Sam is Alex's best friend and bandmate.", "Jordan is Alex's older sister, at university.",
                   "Ms. Rivera is Alex's robotics coach.", "Sam drums in the garage band."],
        "goal": ["Alex wants to ship the surf app before summer.", "Alex wants to run a sub-50 10k."],
        "health": ["Alex is allergic to peanuts."],
        "money": ["Alex is saving for a new surfboard."],
    }

    def __init__(self) -> None:
        self.lock = threading.Lock()
        self.rows: dict[int, dict] = {}
        self.next_id = 1
        self.start = "core"   # Start every chat with: "core" or "everything", in memory like the rest
        today = datetime.now(timezone.utc).date()
        self.tasks: list[dict] = []
        self.next_task = 0
        for title, days, pr in [("Finish the tide chart for the surf app", 3, 3), ("Restring the bass", None, 1),
                                ("Long run: 8k easy", 1, 2), ("Email Ms. Rivera about the robotics trip", 0, 2),
                                ("Back up the home lab", None, 0)]:
            self.task_create({"title": title, "due": (today + timedelta(days=days)).isoformat() if days is not None else None,
                              "priority": pr, "source": "claude"})
        rnd = random.Random(7)
        now = datetime.now(timezone.utc)
        for cat, facts in self.TOPICS.items():
            for fact in facts:
                when = now - timedelta(days=rnd.randint(0, 60), minutes=rnd.randint(0, 1440))
                self._insert(fact, cat, rnd.choice(["claude", "chatgpt", "claude-code", "import"]), when)
        # A small core to start with, so the demo shows what every AI loads first.
        for r in self.rows.values():
            r["pinned"] = r["content"] in self.PINNED

    PINNED = {"Alex goes by Lex with friends.", "Alex wants short, direct answers first, details after."}
    STARTS = ("core", "everything")

    def settings(self) -> dict:
        """What a no-query recall starts every chat with, like the connector's GET /api/settings."""
        return {"start": self.start}

    def set_settings(self, body) -> tuple[int, dict]:
        """PATCH /api/settings: {"start": "core"|"everything"} and nothing else, or 400."""
        if not isinstance(body, dict) or set(body) != {"start"} or body["start"] not in self.STARTS:
            return 400, {"error": "invalid", "message": 'Choose "core" or "everything".'}
        with self.lock:
            self.start = body["start"]
            return 200, {"start": self.start}

    def _insert(self, content: str, category: str, source: str, when: datetime) -> int:
        mid = self.next_id
        self.next_id += 1
        self.rows[mid] = {"id": mid, "content": content, "category": category, "source": source,
                          "created_at": when.isoformat(), "updated_at": when.isoformat(), "pinned": False}
        return mid

    @staticmethod
    def _words(s: str) -> set[str]:
        return {w for w in "".join(ch.lower() if ch.isalnum() else " " for ch in s).split() if len(w) > 2}

    def _similar(self, a: dict, b: dict) -> float:
        wa, wb = self._words(a["content"]), self._words(b["content"])
        overlap = len(wa & wb) / max(1, min(len(wa), len(wb)))
        return 0.8 + 0.12 * (a["category"] == b["category"]) + 0.08 * min(1.0, overlap * 2)

    def _position(self, row: dict) -> tuple[float, float]:
        cats = list(dict.fromkeys(list(self.TOPICS) + sorted({r["category"] for r in self.rows.values()})))
        k = cats.index(row["category"]) if row["category"] in cats else 0
        angle = k / len(cats) * math.tau
        rnd = random.Random(row["id"] * 7919)
        spread = 0.22
        return (round(math.cos(angle) * 0.62 + rnd.uniform(-spread, spread), 4),
                round(math.sin(angle) * 0.62 + rnd.uniform(-spread, spread), 4))

    def tasks_list(self, show: str) -> dict:
        with self.lock:
            rows = [dict(t) for t in self.tasks]
        if show == "open":
            rows = [t for t in rows if not t["done"]]
        elif show == "done":
            rows = [t for t in rows if t["done"]]
        rows.sort(key=lambda t: (t["done"], t["due"] or "9999", -t["priority"], t["id"]))
        return {"tasks": rows}

    @staticmethod
    def _task_ok(body: dict) -> bool:
        pr = body.get("priority", 0)
        due = body.get("due")
        if not (isinstance(pr, int) and not isinstance(pr, bool) and 0 <= pr <= 3):
            return False
        if due is not None:
            try:
                datetime.strptime(str(due), "%Y-%m-%d")
            except ValueError:
                return False
        if "done" in body and not isinstance(body["done"], bool):
            return False
        return all(body.get(k) is None or isinstance(body[k], str) for k in ("title", "notes"))

    def task_create(self, body: dict) -> tuple[int, dict]:
        title = " ".join(str(body.get("title", "")).split())
        if not self._task_ok(body):
            return 400, {"error": "invalid", "message": "Check the priority (0 to 3) and the due date (YYYY-MM-DD)."}
        if not 1 <= len(title) <= 300:
            return 400, {"error": "invalid", "message": "Give the task a title of 1 to 300 characters."}
        if len(self.tasks) >= 80:
            return 400, {"error": "invalid", "message": "This demo holds up to 80 tasks. Delete some first."}
        now = datetime.now(timezone.utc).isoformat()
        with self.lock:
            self.next_task += 1
            t = {"id": self.next_task, "title": title, "notes": body.get("notes") or None, "due": body.get("due") or None,
                 "priority": int(body.get("priority") or 0), "done": False, "done_at": None,
                 "source": str(body.get("source") or "app")[:40], "created_at": now, "updated_at": now}
            self.tasks.append(t)
        return 201, dict(t)

    def task_patch(self, tid: int, body: dict) -> tuple[int, dict]:
        with self.lock:
            t = next((t for t in self.tasks if t["id"] == tid), None)
            if t is None:
                return 404, {"error": "not_found"}
            if not self._task_ok(body) or ("title" in body and not str(body["title"]).strip()):
                return 400, {"error": "invalid", "message": "Nothing valid to change."}
            for k in ("title", "notes", "due", "priority"):
                if k in body:
                    t[k] = body[k]
            if "done" in body:
                t["done"] = bool(body["done"])
                t["done_at"] = datetime.now(timezone.utc).isoformat() if t["done"] else None
            t["updated_at"] = datetime.now(timezone.utc).isoformat()
            return 200, dict(t)

    def task_delete(self, tid: int) -> tuple[int, dict | None]:
        with self.lock:
            before = len(self.tasks)
            self.tasks = [t for t in self.tasks if t["id"] != tid]
            return (204, None) if len(self.tasks) < before else (404, {"error": "not_found"})

    def map(self) -> dict:
        with self.lock:
            rows = sorted(self.rows.values(), key=lambda r: r["updated_at"], reverse=True)
            links, seen = [], set()
            for a in rows:
                near = sorted(((self._similar(a, b), b["id"]) for b in rows if b["id"] != a["id"]), reverse=True)
                for s, bid in near[:2]:
                    key = tuple(sorted((a["id"], bid)))
                    if s >= 0.9 and key not in seen:
                        seen.add(key)
                        links.append([a["id"], bid, round(s, 3)])
            memories = [{**r, "x": self._position(r)[0], "y": self._position(r)[1]} for r in rows]
            return {"memories": memories, "links": links, "demo": True}

    def search(self, q: str) -> dict:
        words = self._words(q)
        with self.lock:
            scored = []
            for r in self.rows.values():
                hay = self._words(r["content"] + " " + r["category"])
                hits = len(words & hay) + sum(1 for w in words for h in hay if w != h and (w in h or h in w))
                if hits or q.lower() in r["content"].lower():
                    scored.append({"id": r["id"], "score": round(min(0.99, 0.8 + 0.06 * max(hits, 1)), 3)})
        return {"results": sorted(scored, key=lambda x: -x["score"])[:30]}

    def create(self, body: dict) -> tuple[int, dict]:
        content = str(body.get("content", "")).strip()
        if not 1 <= len(content) <= 2000:
            return 400, {"error": "invalid", "message": "Write the memory as 1 to 2000 characters."}
        if len(self.rows) >= 150:
            return 400, {"error": "invalid", "message": "This demo holds up to 150 memories. Forget some first."}
        with self.lock:
            for r in self.rows.values():
                if r["content"].lower() == content.lower():
                    return 409, {"error": "duplicate", "id": r["id"], "content": r["content"]}
            mid = self._insert(content, str(body.get("category") or "general").lower()[:40], "dashboard",
                               datetime.now(timezone.utc))
        return 201, {"id": mid}

    def patch(self, mid: int, body: dict) -> tuple[int, dict]:
        """Like the connector: content, category and pinned, alone or together. Pinning alone keeps updated_at."""
        if not isinstance(body, dict) or ("pinned" in body and not isinstance(body["pinned"], bool)):
            return 400, {"error": "invalid", "message": "pinned is true or false."}
        content = str(body.get("content") or "").strip()
        if len(content) > 2000:   # refused, never cut
            return 400, {"error": "invalid", "message": "Write the memory as 1 to 2000 characters."}
        with self.lock:
            row = self.rows.get(mid)
            if row is None:
                return 404, {"error": "not_found"}
            if content:
                row["content"] = content
            if body.get("category"):
                row["category"] = str(body["category"]).lower()[:40]
            if "pinned" in body:
                row["pinned"] = body["pinned"]
            if content or body.get("category"):
                row["updated_at"] = datetime.now(timezone.utc).isoformat()
        return 200, {"id": mid}

    def delete(self, mid: int) -> tuple[int, dict | None]:
        with self.lock:
            return (204, None) if self.rows.pop(mid, None) else (404, {"error": "not_found"})


class DemoPool:
    """One private copy of the demo per visitor (a cookie picks it), so on a public demo nobody sees what
    anyone else typed. Copies are forgotten after two idle hours, oldest first past MAX."""
    MAX = 400
    IDLE = 2 * 3600

    def __init__(self) -> None:
        self.lock = threading.Lock()
        self.items: dict[str, tuple[Demo, float]] = {}
        self.local = threading.local()

    def pick(self, key: str | None) -> str | None:
        """Makes this thread's requests use the visitor's copy; returns a new key when one was made."""
        now = time.time()
        with self.lock:
            for k in [k for k, (_, t) in self.items.items() if now - t > self.IDLE]:
                del self.items[k]
            if key and re.fullmatch(r"[A-Za-z0-9_-]{20,64}", key) and key in self.items:
                d = self.items[key][0]
                self.items[key] = (d, now)
                self.local.demo = d
                return None
            while len(self.items) >= self.MAX:
                del self.items[min(self.items, key=lambda k: self.items[k][1])]
            key = secrets.token_urlsafe(24)
            d = Demo()
            self.items[key] = (d, now)
            self.local.demo = d
            return key

    def __getattr__(self, name):
        return getattr(self.local.demo, name)


# ---------------------------------------------------------------------------------------------

demo: Demo | None = None
BASE: str | None = None
sessions: Sessions
limiter = Limiter()
ai = None          # claude.Claude, or claude.FakeClaude in demo mode
app_tokens = None  # AppTokens
auto_tidy = None  # AutoTidy, or None on the public demo
questions = None  # Questions, or None on the public demo
mirror = None     # Mirror, or None on the public demo
usage: claude.Usage


def brain_memories() -> list[dict] | None:
    """Every memory, straight from the Brain (or the local demo); None if it can't be reached."""
    if demo is not None:
        return demo.map()["memories"]
    req = urllib.request.Request(BASE + "/api/memories", headers={"Accept": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=60) as r:
            rows = json.loads(r.read()).get("memories", [])
    except Exception:  # noqa: BLE001
        return None
    return [m for m in rows if isinstance(m, dict) and isinstance(m.get("id"), int) and isinstance(m.get("content"), str)]


def brain_send(method: str, path: str, body: dict | None = None) -> int:
    """One change to the Brain (or the local demo). Returns the status code, 0 if unreachable."""
    if demo is not None:
        parts = path.strip("/").split("/")
        if method == "POST":
            return demo.create(body or {})[0]
        mid = int(parts[-1])
        return (demo.patch(mid, body or {}) if method == "PATCH" else demo.delete(mid))[0]
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(BASE + path, data=data, method=method,
                                 headers={"Content-Type": "application/json", "Accept": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=60) as r:
            return r.status
    except urllib.error.HTTPError as e:
        return e.code
    except Exception:  # noqa: BLE001
        return 0


class Questions:
    """The Questions tab: Claude asks 5 questions on one area of the user's life, and the answers go
    straight into the Brain as new or improved memories. The current round is kept here so the
    website and the Mac app share it. Only question texts and topics are kept, never the answers.
    """

    def __init__(self, path: Path | None) -> None:
        self.path = path
        self.lock = threading.Lock()
        self.busy = False
        self.state = {"round": None, "asked": [], "topics": [], "skipped": [], "answered": 0, "learned": 0, "rounds": 0}
        if path and path.exists():
            try:
                saved = json.loads(path.read_text())
                if isinstance(saved, dict):
                    self.state.update({k: v for k, v in saved.items() if k in self.state})
            except Exception:  # noqa: BLE001
                pass

    def _save(self) -> None:
        if not self.path:
            return
        tmp = self.path.with_suffix(".tmp")
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "w") as f:
            json.dump(self.state, f)
        tmp.replace(self.path)

    def status(self) -> dict:
        with self.lock:
            st = self.state
            covered = list(dict.fromkeys(t["topic"] for t in reversed(st["topics"]) if isinstance(t, dict)))[:10]
            return {"round": st["round"], "answered": st["answered"], "learned": st["learned"], "rounds": st["rounds"],
                    "topics": covered, "busy": self.busy}

    def claim(self) -> bool:
        with self.lock:
            if self.busy:
                return False
            self.busy = True
            return True

    def release(self) -> None:
        with self.lock:
            self.busy = False

    def context(self, skip: bool) -> tuple[list[str], list[str], list[str]]:
        with self.lock:
            st = self.state
            if skip and st["round"]:
                st["skipped"] = (st["skipped"] + [st["round"]["topic"]])[-12:]
            return list(st["asked"]), [t["topic"] for t in st["topics"]], list(st["skipped"])

    def start_round(self, found: dict) -> dict:
        with self.lock:
            st = self.state
            rnd = {"id": secrets.token_urlsafe(9), **found}
            st["round"] = rnd
            st["rounds"] += 1
            st["asked"] = (st["asked"] + [q["text"] for q in found["questions"]])[-200:]
            st["topics"] = (st["topics"] + [{"topic": found["topic"], "at": int(time.time())}])[-50:]
            self._save()
            return rnd

    def current(self, round_id: str) -> dict | None:
        with self.lock:
            rnd = self.state["round"]
            return rnd if rnd and rnd["id"] == round_id else None

    def finish(self, answered: int, learned: int) -> None:
        with self.lock:
            st = self.state
            st["round"] = None
            st["answered"] += answered
            st["learned"] += learned
            self._save()


class Mirror:
    """The Mirror tab: Claude reads the whole Brain and gives a brutally honest reading of up to 5
    insights. That's Me saves one as a memory; Not Me records its headline so later readings skip it.
    The latest reading is kept here so the website and the Mac app share it, and so is the portrait at
    the top of the You tab (a plain summary of the whole Brain, with the fingerprint it was written from)."""

    def __init__(self, path: Path | None) -> None:
        self.path = path
        self.lock = threading.Lock()
        self.busy = False
        self.portrait_busy = False
        self.state = {"reading": None, "rejected": [], "kept": [], "readings": 0, "portrait": None}
        if path and path.exists():
            try:
                saved = json.loads(path.read_text())
                if isinstance(saved, dict):
                    self.state.update({k: v for k, v in saved.items() if k in self.state})
            except Exception:  # noqa: BLE001
                pass

    def _save(self) -> None:
        if not self.path:
            return
        tmp = self.path.with_suffix(".tmp")
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "w") as f:
            json.dump(self.state, f)
        tmp.replace(self.path)

    def status(self) -> dict:
        with self.lock:
            st = self.state
            return {"reading": st["reading"], "kept": len(st["kept"]), "rejected": len(st["rejected"]),
                    "readings": st["readings"], "busy": self.busy, "portrait": st["portrait"],
                    "portraitBusy": self.portrait_busy}

    def claim(self, portrait: bool = False) -> bool:
        with self.lock:
            flag = "portrait_busy" if portrait else "busy"
            if getattr(self, flag):
                return False
            setattr(self, flag, True)
            return True

    def release(self, portrait: bool = False) -> None:
        with self.lock:
            setattr(self, "portrait_busy" if portrait else "busy", False)

    def set_portrait(self, portrait: dict, fingerprint: str) -> dict:
        with self.lock:
            self.state["portrait"] = {**portrait, "fingerprint": fingerprint,
                                      "when": datetime.now(timezone.utc).isoformat(timespec="seconds")}
            self._save()
            return self.state["portrait"]

    def context(self) -> tuple[list[str], list[str]]:
        with self.lock:
            return list(self.state["rejected"]), list(self.state["kept"])

    def start(self, insights: list[dict]) -> dict:
        with self.lock:
            st = self.state
            st["reading"] = {"id": secrets.token_urlsafe(9), "when": datetime.now(timezone.utc).isoformat(timespec="seconds"),
                             "insights": [{**i, "status": "", "memoryId": 0} for i in insights]}
            st["readings"] += 1
            self._save()
            return st["reading"]

    def insight(self, reading_id: str, index: object) -> dict | None:
        with self.lock:
            r = self.state["reading"]
            if not r or r["id"] != reading_id or not isinstance(index, int) or not 0 <= index < len(r["insights"]):
                return None
            return dict(r["insights"][index])

    def mark(self, reading_id: str, index: int, status: str, memory_id: int = 0) -> None:
        with self.lock:
            st = self.state
            r = st["reading"]
            if not r or r["id"] != reading_id:
                return
            i = r["insights"][index]
            i["status"], i["memoryId"] = status, memory_id
            key = "kept" if status == "kept" else "rejected"
            st[key] = (st[key] + [i["headline"]])[-60:]
            self._save()


def brain_create(content: str, category: str, dupe_ok: bool = False) -> int | None:
    """Saves one new memory; returns its id (0 if the Brain didn't say), or None if it wasn't saved.
    With dupe_ok, a memory the Brain turns away as a near-copy of one it has gives that one's id."""
    body = {"content": content, "category": category}

    def the_id(out) -> int:
        mid = out.get("id", 0) if isinstance(out, dict) else 0
        return mid if isinstance(mid, int) and not isinstance(mid, bool) else 0

    if demo is not None:
        code, out = demo.create(body)
        if code in (200, 201) or (dupe_ok and code == 409 and out.get("error") == "duplicate"):
            return the_id(out)
        return None
    req = urllib.request.Request(BASE + "/api/memories", data=json.dumps(body).encode(), method="POST",
                                 headers={"Content-Type": "application/json", "Accept": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=60) as r:
            if r.status not in (200, 201):
                return None
            try:
                return the_id(json.loads(r.read() or b"{}"))
            except json.JSONDecodeError:
                return 0
    except urllib.error.HTTPError as e:
        if dupe_ok and e.code == 409:
            try:
                out = json.loads(e.read(4096) or b"{}")
            except (json.JSONDecodeError, OSError):
                return None
            if isinstance(out, dict) and out.get("error") == "duplicate":
                return the_id(out)
        return None
    except Exception:  # noqa: BLE001
        return None


class AutoTidy:
    """Auto Tidy: once a day, when turned on, asks Claude for Tidy suggestions and applies the merges
    and rewordings itself. It never forgets a memory outright (those wait in the Tidy tab), removes at
    most MAX_REMOVED memories a run, only touches memories that haven't changed since Claude read them,
    and keeps what it changed for KEEP_DAYS so the last run can be undone. Logs counts, never text."""

    EVERY = 24 * 3600        # between runs
    RETRY = 3600             # after a run that couldn't happen (busy, daily limit, Brain unreachable)
    MAX_REMOVED = 10
    KEEP_DAYS = 30

    def __init__(self, path: Path | None) -> None:
        self.path = path
        self.lock = threading.Lock()
        self.running = False
        self.data: dict = {"on": False, "runs": [], "tried": ""}
        if path and path.exists():
            try:
                saved = json.loads(path.read_text())
                if isinstance(saved, dict) and isinstance(saved.get("runs"), list):
                    self.data.update(saved)
            except Exception:  # noqa: BLE001
                pass

    def _save(self) -> None:
        cutoff = (datetime.now(timezone.utc) - timedelta(days=self.KEEP_DAYS)).isoformat()
        self.data["runs"] = [r for r in self.data["runs"] if r.get("when", "") >= cutoff][-30:]
        if self.path:
            tmp = self.path.with_suffix(".tmp")
            tmp.write_text(json.dumps(self.data))
            os.chmod(tmp, 0o600)
            tmp.replace(self.path)

    def status(self) -> dict:
        with self.lock:
            runs = self.data["runs"]
            last = runs[-1] if runs else None
            out = {"on": bool(self.data.get("on")), "running": self.running, "available": bool(ai and ai.on),
                   "maxRemoved": self.MAX_REMOVED, "last": None, "left": []}
            if last:
                out["last"] = {k: last.get(k) for k in ("when", "merged", "updated", "removed", "undone")}
                out["last"]["canUndo"] = bool(last.get("changes")) and not last.get("undone")
                out["left"] = last.get("left", [])
            out["error"] = self.data.get("lastError")
            out["checked"] = self.data.get("lastRun")
            return out

    def set_on(self, on: bool) -> None:
        with self.lock:
            self.data["on"] = on
            self._save()

    def clear_left(self) -> None:
        with self.lock:
            if self.data["runs"]:
                self.data["runs"][-1]["left"] = []
                self._save()

    def due(self) -> bool:
        with self.lock:
            if not self.data.get("on") or self.running:
                return False
            now = time.time()
            last_ok = datetime.fromisoformat(self.data["lastRun"]).timestamp() if self.data.get("lastRun") else 0
            tried = datetime.fromisoformat(self.data["tried"]).timestamp() if self.data.get("tried") else 0
            return now - last_ok >= self.EVERY and now - tried >= self.RETRY

    def start(self) -> bool:
        """Runs once in the background. False if a run is already going."""
        with self.lock:
            if self.running:
                return False
            self.running = True
        threading.Thread(target=self._run_guarded, daemon=True).start()
        return True

    def _run_guarded(self) -> None:
        try:
            self._run()
        except Exception as e:  # noqa: BLE001
            sys.stderr.write(f"auto tidy: failed ({type(e).__name__})\n")
        finally:
            with self.lock:
                self.running = False

    def _finish(self, run: dict) -> None:
        with self.lock:
            self.data["tried"] = run["when"]
            if run.get("error"):
                # A run that couldn't happen is tried again in an hour; the last real run stays undoable.
                self.data["lastError"] = {"when": run["when"], "error": run["error"]}
            else:
                self.data["lastRun"] = run["when"]
                self.data.pop("lastError", None)
                # A run that changed nothing doesn't replace the last one that did, so it stays undoable.
                if run["changes"] or run["left"]:
                    self.data["runs"].append(run)
            self._save()
        sys.stderr.write(f"auto tidy: merged {run.get('merged', 0)} updated {run.get('updated', 0)} "
                         f"removed {run.get('removed', 0)} left {len(run.get('left', []))}"
                         f"{' error ' + run['error'] if run.get('error') else ''}\n")

    def _run(self) -> None:
        run = {"when": datetime.now(timezone.utc).isoformat(timespec="seconds"), "merged": 0, "updated": 0,
               "removed": 0, "changes": [], "left": [], "undone": False}
        if not (ai and ai.on):
            run["error"] = "claude_off"
            return self._finish(run)
        if not claude.SLOTS.acquire(blocking=False):
            run["error"] = "busy"
            return self._finish(run)
        try:
            seen = brain_memories()
            if seen is None:
                run["error"] = "unreachable"
                return self._finish(run)
            if not usage.take():
                run["error"] = "daily_limit"
                return self._finish(run)
            try:
                found = ai.tidy(seen)
            except claude.ClaudeError as e:
                run["error"] = e.code
                return self._finish(run)
        finally:
            claude.SLOTS.release()

        before = {m["id"]: m for m in seen}
        now = brain_memories()
        if now is None:
            run["error"] = "unreachable"
            return self._finish(run)
        current = {m["id"]: m for m in now}
        touched: set[int] = set()
        for s in found:
            ids = s["ids"]
            unchanged = all(i in current and current[i]["content"] == before[i]["content"]
                            and current[i]["category"] == before[i]["category"] for i in ids)
            if not unchanged or touched & set(ids):
                continue
            removes = len(ids) - 1 if s["kind"] == "merge" else 0
            if s["kind"] == "forget" or run["removed"] + removes > self.MAX_REMOVED:
                run["left"].append(s)  # yours to decide, in the Tidy tab
                continue
            keep, rest = ids[0], ids[1:] if s["kind"] == "merge" else []
            change = {"kind": s["kind"], "reason": s["reason"],
                      "before": [{"id": i, "content": current[i]["content"], "category": current[i]["category"]} for i in ids],
                      "after": {"content": s["content"], "category": s["category"]}, "deleted": []}
            patch = {"content": s["content"], "category": s["category"]}
            if any(current[i].get("pinned") is True for i in rest) and current[keep].get("pinned") is False:
                patch["pinned"] = True   # a pin on a note merged away stays with the note that keeps its fact
            if brain_send("PATCH", f"/api/memories/{keep}", patch) != 200:
                break
            touched.update(ids)
            for i in rest:
                if brain_send("DELETE", f"/api/memories/{i}") in (204, 404):
                    change["deleted"].append(i)
            run["changes"].append(change)
            run["removed"] += len(change["deleted"])
            run["merged" if s["kind"] == "merge" else "updated"] += 1
        self._finish(run)

    def undo(self) -> dict:
        """Puts back what the last run changed. Memories it removed are saved again (with new ids)."""
        with self.lock:
            if self.running:
                return {"error": "busy"}
            runs = self.data["runs"]
            run = runs[-1] if runs else None
            if run is None or not run.get("changes") or run.get("undone"):
                return {"error": "nothing_to_undo"}
            self.running = True
        restored = already = failed = skipped = 0
        now = {m["id"]: m for m in (brain_memories() or [])}
        try:
            for change in reversed(run["changes"]):
                keep = change["before"][0]
                cur = now.get(keep["id"])
                if cur is not None and (cur["content"], cur["category"]) != (change["after"]["content"], change["after"]["category"]):
                    skipped += 1  # edited since: leave your edit alone, but still bring back what was merged away
                else:
                    code = brain_send("PATCH", f"/api/memories/{keep['id']}",
                                      {"content": keep["content"], "category": keep["category"]})
                    if code == 404:
                        code = brain_send("POST", "/api/memories", {"content": keep["content"], "category": keep["category"]})
                    restored += code in (200, 201)
                    already += code == 409
                    failed += code not in (200, 201, 409)
                for b in change["before"][1:]:
                    if b["id"] not in change["deleted"]:
                        continue
                    code = brain_send("POST", "/api/memories", {"content": b["content"], "category": b["category"]})
                    restored += code == 201
                    already += code == 409
                    failed += code not in (201, 409)
        finally:
            with self.lock:
                run["undone"] = failed == 0
                self.running = False
                self._save()
        sys.stderr.write(f"auto tidy: undo restored {restored} already {already} skipped {skipped} failed {failed}\n")
        return {"restored": restored, "already": already, "skipped": skipped, "failed": failed}

    def loop(self) -> None:
        while True:
            time.sleep(600)
            if self.due():
                self.start()


class Handler(SimpleHTTPRequestHandler):
    server_version = "Brain"
    sys_version = ""
    protocol_version = "HTTP/1.1"

    def __init__(self, *args, **kwargs):
        super().__init__(*args, directory=str(WEB), **kwargs)

    def log_message(self, fmt, *args):  # one short line per API call; never an address or a cookie
        if self.path.startswith("/api/"):
            sys.stderr.write(f"{self.command} {self.path.split('?')[0]} -> {args[1] if len(args) > 1 else ''}\n")

    def end_headers(self):
        self.send_header("Content-Security-Policy", CSP)
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Referrer-Policy", "no-referrer")
        # Vendored libraries live in versioned folders, so they can be cached for good.
        if self.command == "GET" and self.path.startswith("/vendor/") and ".." not in self.path:
            self.send_header("Cache-Control", "public, max-age=31536000, immutable")
        else:
            self.send_header("Cache-Control", "no-store")
        self.send_header("Permissions-Policy", "camera=(), microphone=(), geolocation=(), interest-cohort=()")
        self.send_header("Cross-Origin-Opener-Policy", "same-origin")
        if PUBLIC_HOST:
            self.send_header("Strict-Transport-Security", "max-age=31536000")
        if getattr(self, "_new_demo", None):
            attrs = [f"{DEMO_COOKIE}={self._new_demo}", f"Path={BASE_PATH or '/'}", f"Max-Age={DemoPool.IDLE}",
                     "HttpOnly", "SameSite=Strict"] + (["Secure"] if PUBLIC_HOST else [])
            self.send_header("Set-Cookie", "; ".join(attrs))
            self._new_demo = None
        super().end_headers()

    # --- helpers --------------------------------------------------------------------------

    def _host_ok(self) -> bool:
        if (self.headers.get("Host") or "").lower() not in ALLOWED_HOSTS:
            self._send_json(421, {"error": "wrong_host"})
            return False
        return True

    def _client(self) -> str:
        # Behind the tunnel every request comes from 127.0.0.1; Cloudflare names the real address.
        if self.client_address[0] == "127.0.0.1" and self.headers.get("CF-Connecting-IP"):
            return self.headers["CF-Connecting-IP"][:64]
        return self.client_address[0]

    def _cookie(self, want: str = COOKIE) -> str | None:
        for part in (self.headers.get("Cookie") or "").split(";"):
            name, _, value = part.strip().partition("=")
            if name == want:
                return value
        return None

    def _set_cookie(self, value: str, max_age: int) -> None:
        attrs = [f"{COOKIE}={value}", "Path=/", f"Max-Age={max_age}", "HttpOnly", "SameSite=Strict"]
        if PUBLIC_HOST:
            attrs.append("Secure")
        self.send_header("Set-Cookie", "; ".join(attrs))

    def _send_json(self, status: int, payload, cookie: tuple[str, int] | None = None, extra: dict | None = None) -> None:
        body = b"" if payload is None else json.dumps(payload).encode()
        self.send_response(status)
        if payload is not None:
            self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        if cookie is not None:
            self._set_cookie(*cookie)
        for k, v in (extra or {}).items():
            self.send_header(k, v)
        self.end_headers()
        if body:
            self.wfile.write(body)

    def _api_ok(self) -> bool:
        origin = self.headers.get("Origin")
        if self.headers.get("X-Brain-Dashboard") != "1" or (origin is not None and origin not in ALLOWED_ORIGINS):
            self._send_json(403, {"error": "forbidden"})
            return False
        return True

    def _read_body(self) -> bytes | None:
        try:
            length = int(self.headers.get("Content-Length") or 0)
        except ValueError:
            length = MAX_BODY + 1
        if length > MAX_BODY or length < 0:
            self._send_json(413, {"error": "too_large"})
            self.close_connection = True
            return None
        return self.rfile.read(length) if length else b""

    def _bearer(self) -> tuple[str, str] | None:
        """(kind, pair) for a paired Mac app's token, else None."""
        auth = self.headers.get("Authorization") or ""
        return app_tokens.kind(auth[7:].strip()) if auth.startswith("Bearer ") else None

    def _authed(self) -> bool:
        if PASSWORD_HASH is None or sessions.valid(self._cookie()):
            return True
        b = self._bearer()
        return b is not None and b[0] == "app"

    def _widget_tick(self, path: str, body: bytes) -> bool:
        """The widget's one write: ticking a task done or not done (PATCH /api/tasks/<id> {"done": bool})."""
        b = self._bearer()
        parts = path.split("/")
        if b is None or b[0] != "widget" or self.command != "PATCH" or len(parts) != 4 or parts[2] != "tasks" or not parts[3].isdigit():
            return False
        try:
            data = json.loads(body or b"{}")
        except json.JSONDecodeError:
            return False
        return isinstance(data, dict) and set(data) == {"done"} and isinstance(data["done"], bool)

    def _password_ok(self, body: bytes) -> bool:
        """Checks {"password"} with the sign-in limits; sends the refusal itself when it fails."""
        addr = self._client()
        wait = limiter.wait_for(addr)
        if wait:
            self._send_json(429, {"error": "locked", "retryAfter": wait}, extra={"Retry-After": str(wait)})
            return False
        try:
            password = json.loads(body or b"{}").get("password", "")
        except (json.JSONDecodeError, AttributeError):
            password = ""
        if not isinstance(password, str) or not 1 <= len(password) <= 256:
            self._send_json(400, {"error": "invalid"})
            return False
        with SCRYPT_SLOTS:
            good = check_password(password, PASSWORD_HASH)
        if not good:
            limiter.fail(addr)
            sys.stderr.write(f"wrong password from {addr}\n")
            time.sleep(0.4)
            self._send_json(401, {"error": "wrong_password"})
            return False
        limiter.ok(addr)
        return True

    def _fetch(self, path: str) -> dict | None:
        """GET from the Brain (or the demo) as JSON; None if it can't be reached."""
        if demo is not None:
            if path.startswith("/api/tasks"):
                return demo.tasks_list(urllib.parse.parse_qs(urllib.parse.urlsplit(path).query).get("show", ["open"])[0])
            return demo.map()
        req = urllib.request.Request(BASE + path, headers={"Accept": "application/json"})
        try:
            with urllib.request.urlopen(req, timeout=60) as r:
                data = json.loads(r.read())
        except Exception:  # noqa: BLE001
            return None
        return data if isinstance(data, dict) else None

    def _app_routes(self, path: str, body: bytes) -> bool:
        """Mac app pairing and the widget. True when the request was handled."""
        if path == "/api/app/pair" and self.command == "POST":
            if PASSWORD_HASH is not None and not self._password_ok(body):
                return True
            try:
                name = str(json.loads(body or b"{}").get("name", "Mac"))[:60]
            except (json.JSONDecodeError, AttributeError):
                name = "Mac"
            self._send_json(201, app_tokens.pair(name))
            return True
        b = self._bearer()
        if path == "/api/app/unpair" and self.command == "POST":
            if b is None or b[0] != "app":
                self._send_json(401, {"error": "signed_out"})
            else:
                sessions.drop_keys(app_tokens.unpair(b[1]))
                self._send_json(204, None)
            return True
        if path == "/api/app/session" and self.command == "POST":
            # Lets the app's built-in browser open the dashboard without a second sign-in.
            if b is None or b[0] != "app":
                self._send_json(401, {"error": "signed_out"})
            else:
                token = sessions.create()
                app_tokens.add_session(b[1], Sessions._key(token))
                self._send_json(200, {"cookie": COOKIE, "value": token, "maxAge": SESSION_DAYS * 86400})
            return True
        if path == "/api/widget" and self.command == "GET":
            if not (b is not None or self._authed()):
                self._send_json(401, {"error": "signed_out"})
                return True
            brain, tasks = self._fetch("/api/memories"), self._fetch("/api/tasks?show=open")
            if brain is None or tasks is None:
                self._send_json(502, {"error": "unreachable"})
                return True
            mems = [m for m in brain.get("memories", []) if isinstance(m, dict) and isinstance(m.get("id"), int)
                    and isinstance(m.get("category"), str)]
            self._send_json(200, widget_payload(mems, brain.get("links", []), tasks.get("tasks", [])))
            return True
        return False

    # --- API ------------------------------------------------------------------------------

    def _api(self) -> None:
        if not self._api_ok():
            return
        body = self._read_body()
        if body is None:
            return
        parsed = urllib.parse.urlsplit(self.path)

        if parsed.path == "/api/session" and self.command == "GET":
            authed = self._authed()
            info = {"authed": authed, "passwordRequired": PASSWORD_HASH is not None}
            if authed:
                info["claude"] = {"on": bool(ai and ai.on), "left": max(0, usage.left()), "demo": DEMO}
            return self._send_json(200, info)
        if parsed.path == "/api/login" and self.command == "POST":
            return self._login(body)
        if parsed.path == "/api/logout" and self.command == "POST":
            sessions.drop(self._cookie())
            return self._send_json(204, None, cookie=("", 0))

        if parsed.path.startswith("/api/app/") or parsed.path == "/api/widget":
            if self._app_routes(parsed.path, body):
                return
        if not (self._authed() or self._widget_tick(parsed.path, body)):
            return self._send_json(401, {"error": "signed_out"})
        if parsed.path in ("/api/ask", "/api/tidy", "/api/tasks/suggest") and self.command == "POST":
            return self._claude(parsed.path, body)
        if parsed.path.startswith("/api/tidy/auto"):
            return self._auto_tidy(parsed.path, body)
        if parsed.path.startswith("/api/questions"):
            return self._questions(parsed.path, body)
        if parsed.path.startswith("/api/mirror"):
            return self._mirror(parsed.path, body)
        if demo is not None:
            return self._demo(parsed, body)
        settings = parsed.path == "/api/settings" and self.command in ("GET", "PATCH")
        if not (settings or parsed.path.startswith(("/api/memories", "/api/search", "/api/tasks"))):
            return self._send_json(404, {"error": "not found"})

        target = BASE + parsed.path + (f"?{parsed.query}" if parsed.query else "")
        req = urllib.request.Request(target, data=body if self.command in ("POST", "PATCH") else None,
                                     method=self.command,
                                     headers={"Content-Type": "application/json", "Accept": "application/json"})
        try:
            with urllib.request.urlopen(req, timeout=60) as r:
                status, data, ctype = r.status, r.read(), r.headers.get("Content-Type", "application/json")
        except urllib.error.HTTPError as e:
            status, data, ctype = e.code, e.read(), e.headers.get("Content-Type", "application/json")
        except Exception:  # noqa: BLE001 - never echo the error, it can contain the address
            return self._send_json(502, {"error": "unreachable"})
        self.send_response(status)
        if data:
            self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    # --- Claude -----------------------------------------------------------------------------

    def _auto_tidy(self, path: str, body: bytes) -> None:
        if auto_tidy is None:
            return self._send_json(404, {"error": "not found"})
        if path == "/api/tidy/auto" and self.command == "GET":
            return self._send_json(200, auto_tidy.status())
        if self.command != "POST":
            return self._send_json(404, {"error": "not found"})
        try:
            payload = json.loads(body or b"{}")
        except json.JSONDecodeError:
            payload = None
        if path == "/api/tidy/auto":
            if not isinstance(payload, dict) or not isinstance(payload.get("on"), bool):
                return self._send_json(400, {"error": "invalid"})
            auto_tidy.set_on(payload["on"])
            return self._send_json(200, auto_tidy.status())
        if path == "/api/tidy/auto/run":
            if not (ai and ai.on):
                return self._send_json(503, {"error": "claude_off"})
            if not auto_tidy.start():
                return self._send_json(409, {"error": "busy"})
            return self._send_json(202, auto_tidy.status())
        if path == "/api/tidy/auto/undo":
            result = auto_tidy.undo()
            return self._send_json(409 if "error" in result else 200, {**result, "status": auto_tidy.status()})
        if path == "/api/tidy/auto/seen":
            auto_tidy.clear_left()
            return self._send_json(204, None)
        return self._send_json(404, {"error": "not found"})

    def _memories(self) -> list[dict] | None:
        return brain_memories()

    def _questions(self, path: str, body: bytes) -> None:
        if questions is None:
            return self._send_json(404, {"error": "not found"})
        if path == "/api/questions" and self.command == "GET":
            return self._send_json(200, questions.status())
        if self.command != "POST" or path not in ("/api/questions/new", "/api/questions/answer"):
            return self._send_json(404, {"error": "not found"})
        if not (ai and ai.on):
            return self._send_json(503, {"error": "claude_off"})
        try:
            payload = json.loads(body or b"{}")
        except json.JSONDecodeError:
            payload = None
        if not isinstance(payload, dict):
            return self._send_json(400, {"error": "invalid"})

        pairs: list[dict] = []
        rnd = None
        if path == "/api/questions/answer":
            answers = payload.get("answers")
            rnd = questions.current(str(payload.get("round", "")))
            if rnd is None:
                return self._send_json(409, {"error": "stale"})
            if not isinstance(answers, list) or len(answers) > 10:
                return self._send_json(400, {"error": "invalid"})
            texts = {q["id"]: q["text"] for q in rnd["questions"]}
            for a in answers:
                if not (isinstance(a, dict) and isinstance(a.get("id"), int) and isinstance(a.get("answer"), str)):
                    return self._send_json(400, {"error": "invalid"})
                text = a["answer"].strip()[:1000]
                if a["id"] in texts and text:
                    pairs.append({"q": texts[a["id"]], "a": text})
            if not pairs:   # everything skipped: no Claude request needed
                questions.finish(0, 0)
                return self._stream(iter([{"t": "result", "saved": [], "status": questions.status()}]), left=usage.left())
        elif not isinstance(payload.get("skip", False), bool):
            return self._send_json(400, {"error": "invalid"})

        if not questions.claim():
            return self._send_json(409, {"error": "busy"})
        if not claude.SLOTS.acquire(blocking=False):
            questions.release()
            return self._send_json(429, {"error": "busy"})
        try:
            memories = self._memories()
            if memories is None:
                return self._send_json(502, {"error": "unreachable"})
            if not usage.take():
                return self._send_json(429, {"error": "daily_limit"})
            if path == "/api/questions/new":
                asked, recent, skipped = questions.context(bool(payload.get("skip")))
                def make_round() -> dict:
                    found = ai.questions(memories, asked, recent, skipped)
                    return {"t": "result", "round": questions.start_round(found), "status": {**questions.status(), "busy": False}}
                return self._stream(self._in_thread(make_round), left=usage.left())

            def learn() -> dict:
                changes = ai.learn(memories, rnd["topic"], pairs)
                saved = []
                for c in changes:
                    if c["kind"] == "add":
                        mid = brain_create(c["content"], c["category"])
                        if mid is not None:
                            saved.append({**c, "kind": "new", "id": mid})
                    else:
                        code = brain_send("PATCH", f"/api/memories/{c['id']}", {"content": c["content"], "category": c["category"]})
                        if code in (200, 204):
                            saved.append({**c, "kind": "updated"})
                questions.finish(len(pairs), len(saved))
                sys.stderr.write(f"questions: {len(pairs)} answers, {len(saved)} saved\n")
                return {"t": "result", "saved": saved, "status": {**questions.status(), "busy": False}}
            return self._stream(self._in_thread(learn), left=usage.left())
        finally:
            claude.SLOTS.release()
            questions.release()

    def _mirror(self, path: str, body: bytes) -> None:
        if mirror is None:
            return self._send_json(404, {"error": "not found"})
        if path == "/api/mirror" and self.command == "GET":
            return self._send_json(200, mirror.status())
        if self.command != "POST" or path not in ("/api/mirror/new", "/api/mirror/keep", "/api/mirror/reject",
                                                  "/api/mirror/portrait"):
            return self._send_json(404, {"error": "not found"})
        try:
            payload = json.loads(body or b"{}")
        except json.JSONDecodeError:
            payload = None
        if not isinstance(payload, dict):
            return self._send_json(400, {"error": "invalid"})

        if path in ("/api/mirror/keep", "/api/mirror/reject"):   # no Claude request
            rid, index = str(payload.get("reading", "")), payload.get("index")
            found = mirror.insight(rid, index)
            if found is None:
                return self._send_json(409, {"error": "stale"})
            if found["status"]:
                return self._send_json(200, {"status": found["status"], "memoryId": found["memoryId"]})
            if path == "/api/mirror/reject":
                mirror.mark(rid, index, "rejected")
                return self._send_json(200, {"status": "rejected", "memoryId": 0})
            # Already in the Brain in other words (the connector turns near-copies away): that counts too.
            mid = brain_create(found["memory"], "insight", dupe_ok=True)
            if mid is None:
                return self._send_json(502, {"error": "unreachable"})
            mirror.mark(rid, index, "kept", mid)
            return self._send_json(200, {"status": "kept", "memoryId": mid})

        if not (ai and ai.on):
            return self._send_json(503, {"error": "claude_off"})
        portrait = path == "/api/mirror/portrait"
        if not mirror.claim(portrait):
            return self._send_json(409, {"error": "busy"})
        if not claude.SLOTS.acquire(blocking=False):
            mirror.release(portrait)
            return self._send_json(429, {"error": "busy"})
        try:
            memories = self._memories()
            if memories is None:
                return self._send_json(502, {"error": "unreachable"})
            if not usage.take():
                return self._send_json(429, {"error": "daily_limit"})
            if portrait:
                def write() -> dict:
                    found = mirror.set_portrait(ai.portrait(memories), claude.fingerprint(memories))
                    sys.stderr.write(f"portrait: {len(found['parts'])} parts\n")
                    return {"t": "result", "portrait": found}
                return self._stream(self._in_thread(write), left=usage.left())
            rejected, kept = mirror.context()
            def read() -> dict:
                reading = mirror.start(ai.mirror(memories, rejected, kept))
                sys.stderr.write(f"mirror: {len(reading['insights'])} insights\n")
                return {"t": "result", "reading": reading, "status": {**mirror.status(), "busy": False}}
            return self._stream(self._in_thread(read), left=usage.left())
        finally:
            claude.SLOTS.release()
            mirror.release(portrait)

    @staticmethod
    def _in_thread(fn):
        """Runs fn in a thread and sends a tick every few seconds, so the tunnel keeps the line open."""
        box: dict = {}
        def run() -> None:
            try:
                box["result"] = fn()
            except claude.ClaudeError as e:
                box["error"] = e
            except Exception:  # noqa: BLE001
                box["error"] = claude.ClaudeError("failed")
        th = threading.Thread(target=run, daemon=True)
        th.start()
        while th.is_alive():
            th.join(5)
            if th.is_alive():
                yield {"t": "tick"}
        if "error" in box:
            raise box["error"]
        yield box["result"]

    def _claude(self, path: str, body: bytes) -> None:
        if not (ai and ai.on):
            return self._send_json(503, {"error": "claude_off"})
        try:
            payload = json.loads(body or b"{}")
        except json.JSONDecodeError:
            payload = None
        if not isinstance(payload, dict):
            return self._send_json(400, {"error": "invalid"})
        if path == "/api/ask":
            question = payload.get("question")
            history = payload.get("history") or []
            if not isinstance(question, str) or not 1 <= len(question.strip()) <= 600 or not isinstance(history, list):
                return self._send_json(400, {"error": "invalid"})
            turns = []
            for h in history[-4:]:
                if not (isinstance(h, dict) and isinstance(h.get("q"), str) and isinstance(h.get("a"), str)):
                    return self._send_json(400, {"error": "invalid"})
                turns.append({"q": h["q"][:600], "a": h["a"][:2000]})
        if not claude.SLOTS.acquire(blocking=False):
            return self._send_json(429, {"error": "busy"})
        try:
            memories = self._memories()
            if memories is None:
                return self._send_json(502, {"error": "unreachable"})
            if not usage.take():
                return self._send_json(429, {"error": "daily_limit"})
            if path == "/api/tasks/suggest":
                tasks = self._fetch("/api/tasks?show=open")
                if tasks is None:
                    return self._send_json(502, {"error": "unreachable"})
                try:
                    found = ai.suggest_tasks(memories, tasks.get("tasks", []))
                except claude.ClaudeError as e:
                    return self._send_json(502, {"error": e.code})
                return self._send_json(200, {"suggestions": found, "left": usage.left()})
            if path == "/api/ask":
                return self._stream(ai.ask(question.strip(), turns, memories), left=usage.left())
            return self._stream(self._tidy_events(memories, payload.get("all") is True), left=usage.left())
        finally:
            claude.SLOTS.release()

    @staticmethod
    def _tidy_events(memories: list[dict], full: bool = False):
        """Runs Tidy in a thread and sends a tick every few seconds, so the tunnel keeps the line open.
        full is one pass of Tidy Everything: up to 40 changes over the whole Brain."""
        box: dict = {}
        def run() -> None:
            try:
                box["result"] = ai.tidy(memories, full)
            except claude.ClaudeError as e:
                box["error"] = e
        th = threading.Thread(target=run, daemon=True)
        th.start()
        while th.is_alive():
            th.join(5)
            if th.is_alive():
                yield {"t": "tick"}
        if "error" in box:
            raise box["error"]
        yield {"t": "result", "suggestions": box.get("result", [])}

    def _stream(self, events, left: int) -> None:
        """Server-sent events over a chunked response; the last event is done or error."""
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Cache-Control", "no-store, no-transform")
        self.send_header("X-Accel-Buffering", "no")
        self.send_header("Transfer-Encoding", "chunked")
        self.end_headers()

        def send(event: dict) -> None:
            data = f"data: {json.dumps(event)}\n\n".encode()
            self.wfile.write(f"{len(data):x}\r\n".encode() + data + b"\r\n")
            self.wfile.flush()

        try:
            send({"t": "start", "left": left})
            try:
                for event in events:
                    send(event)
                send({"t": "done"})
            except claude.ClaudeError as e:
                send({"t": "error", "code": e.code})
            self.wfile.write(b"0\r\n\r\n")
            self.wfile.flush()
        except (BrokenPipeError, ConnectionResetError):
            self.close_connection = True

    def _login(self, body: bytes) -> None:
        if PASSWORD_HASH is None:
            return self._send_json(204, None)
        if not self._password_ok(body):
            return
        token = sessions.create()
        self._send_json(204, None, cookie=(token, SESSION_DAYS * 86400))

    def _demo(self, parsed, body: bytes) -> None:
        parts = parsed.path.strip("/").split("/")  # api, memories, [id]
        try:
            payload = json.loads(body or b"{}")
        except json.JSONDecodeError:
            payload = {}
        if self.command == "GET" and parsed.path == "/api/memories":
            return self._send_json(200, demo.map())
        if parsed.path == "/api/settings":
            if self.command == "GET":
                return self._send_json(200, demo.settings())
            if self.command == "PATCH":
                return self._send_json(*demo.set_settings(payload))
        if self.command == "GET" and parsed.path == "/api/search":
            q = urllib.parse.parse_qs(parsed.query).get("q", [""])[0][:200]
            return self._send_json(200, demo.search(q))
        if self.command == "POST" and parsed.path == "/api/memories":
            return self._send_json(*demo.create(payload))
        if parsed.path == "/api/tasks":
            if self.command == "GET":
                return self._send_json(200, demo.tasks_list(urllib.parse.parse_qs(parsed.query).get("show", ["open"])[0]))
            if self.command == "POST":
                return self._send_json(*demo.task_create(payload if isinstance(payload, dict) else {}))
        if len(parts) == 3 and parts[1] == "tasks" and parts[2].isdigit():
            if self.command == "PATCH":
                return self._send_json(*demo.task_patch(int(parts[2]), payload if isinstance(payload, dict) else {}))
            if self.command == "DELETE":
                return self._send_json(*demo.task_delete(int(parts[2])))
        if len(parts) == 3 and parts[1] == "memories" and parts[2].isdigit():
            if self.command == "PATCH":
                return self._send_json(*demo.patch(int(parts[2]), payload))
            if self.command == "DELETE":
                return self._send_json(*demo.delete(int(parts[2])))
        self._send_json(404, {"error": "not found"})

    # --- methods --------------------------------------------------------------------------

    def _enter(self) -> bool:
        """Host check, the base path (stripped here, so the rest of the server never sees it) and,
        on a public demo, which visitor's copy to use."""
        self._new_demo = None
        if not self._host_ok():
            return False
        if BASE_PATH:
            if self.path.split("?")[0] == BASE_PATH:
                self.send_response(301)
                self.send_header("Location", BASE_PATH + "/")
                self.send_header("Content-Length", "0")
                self.end_headers()
                return False
            if not self.path.startswith(BASE_PATH + "/"):
                self._send_json(404, {"error": "not found"})
                return False
            self.path = self.path[len(BASE_PATH):]
        if isinstance(demo, DemoPool):
            self._new_demo = demo.pick(self._cookie(DEMO_COOKIE))
        return True

    def do_GET(self):
        if not self._enter():
            return
        if self.path.startswith("/api/"):
            return self._api()
        return super().do_GET()

    def do_HEAD(self):
        if self._enter():
            super().do_HEAD()

    def do_POST(self):
        if self._enter():
            self._api() if self.path.startswith("/api/") else self._send_json(404, {"error": "not found"})

    do_PATCH = do_POST
    do_DELETE = do_POST

    def list_directory(self, path):  # never list folders
        self.send_error(404)
        return None


def main() -> None:
    global demo, BASE, sessions, ai, usage, app_tokens, auto_tidy, questions, mirror
    if "--new-key" in sys.argv:
        # A connector key: printed once here, stored in the Brain only as its SHA-256.
        label = " ".join(a for a in sys.argv[1:] if not a.startswith("--"))[:60] or "connector"
        key = secrets.token_urlsafe(32)
        digest = hashlib.sha256(key.encode()).hexdigest()
        print(f"Key (copy it now, it isn't kept anywhere): {key}\n")
        print("Run this in Supabase (SQL Editor) to switch it on:")
        print(f"  insert into public.brain_keys (key_hash, label) values ('{digest}', '{label.replace(chr(39), '')}');")
        return
    if "--hash-password" in sys.argv:
        password = sys.stdin.readline().rstrip("\n")
        if len(password) < 12:
            raise SystemExit("Use a password of at least 12 characters.")
        print(hash_password(password))
        return
    if PUBLIC_HOST and PASSWORD_HASH is None and not DEMO:
        raise SystemExit("BRAIN_PUBLIC_HOST is set, so BRAIN_PASSWORD_HASH must be set too.")
    if PASSWORD_HASH is not None and not PASSWORD_HASH.startswith("scrypt$"):
        raise SystemExit("BRAIN_PASSWORD_HASH doesn't look right. Make one with --hash-password.")

    # On a public host each visitor gets a private copy of the demo; on this Mac one copy is enough.
    demo = (DemoPool() if PUBLIC_HOST else Demo()) if DEMO else None
    BASE = None if DEMO else brain_base()
    state = None
    if PUBLIC_HOST:
        STATE_DIR.mkdir(parents=True, exist_ok=True)
        state = STATE_DIR / "sessions.json"
    sessions = Sessions(state)
    app_tokens = AppTokens(STATE_DIR / "app-tokens.json" if PUBLIC_HOST else None)
    ai = claude.FakeClaude() if DEMO else claude.Claude()
    usage = claude.Usage(STATE_DIR / "claude-usage.json" if PUBLIC_HOST else None, claude.DAILY_LIMIT)
    # Auto Tidy changes the real Brain, so the public demo (a copy per visitor) doesn't have it.
    auto_tidy = None if (DEMO and PUBLIC_HOST) else AutoTidy(STATE_DIR / "auto-tidy.json" if PUBLIC_HOST else None)
    questions = None if (DEMO and PUBLIC_HOST) else Questions(STATE_DIR / "questions.json" if PUBLIC_HOST else None)
    mirror = None if (DEMO and PUBLIC_HOST) else Mirror(STATE_DIR / "mirror.json" if PUBLIC_HOST else None)
    if auto_tidy is not None:
        threading.Thread(target=auto_tidy.loop, daemon=True).start()

    server = ThreadingHTTPServer(("127.0.0.1", PORT), Handler)
    server.daemon_threads = True
    mode = ("public demo, a private copy per visitor" if PUBLIC_HOST else "demo data (nothing leaves this Mac)") if DEMO else "your Brain"
    where = (f"https://{PUBLIC_HOST}" if PUBLIC_HOST else f"http://localhost:{PORT}") + (BASE_PATH or "") + (f" via 127.0.0.1:{PORT}" if PUBLIC_HOST else "")
    lock = "password on" if PASSWORD_HASH else ("no password" if DEMO else "no password (this Mac only)")
    smart = "Claude on" if ai.on else "Claude off (no key)"
    print(f"Brain dashboard: {where}  ({mode}, {lock}, {smart})", flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        print()


if __name__ == "__main__":
    main()
