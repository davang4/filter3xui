#!/usr/bin/env python3
"""Tests for filter3xui sub-rewrite.py (v0.4.0). No root, no network
(except localhost), no live server. Run: python3 tests/test_sub_rewrite.py
Exits 0 when every check passes; prints one line per check."""
import base64
import io
import json
import os
import sqlite3
import sys
import threading
import urllib.error
import urllib.request

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))
import sub_rewrite  # noqa: E402
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer  # noqa: E402

PASS = 0
FAIL = 0


def check(name, cond):
    global PASS, FAIL
    if cond:
        PASS += 1
        print("ok - " + name)
    else:
        FAIL += 1
        print("FAIL - " + name)


# The panel-generated link for one client (the shape the 3x-ui panel
# actually produces): the panel hostname, the raw inbound port, an
# empty security, and the per-client <uuid>-vx path plus the xmux
# `extra` blob.
PANEL_LINK = (
    "vless://11111111-2222-3333-4444-555555555555"
    "@sub.vpn.example.com:2097"
    "?mode=packet-up&path=11111111-2222-3333-4444-555555555555-vx"
    "&security=&encryption=none"
    "&extra=%7B%22mode%22%3A%22packet-up%22%7D"
    "&type=xhttp#main")
SHARED_PATH = "11111111-2222-3333-4444-555555555555-vx"
TUNNEL_HOST = "vpn.example.com"


def b64(text):
    return base64.b64encode(text.encode("utf-8")).decode("ascii")


# --- pure functions -------------------------------------------------------
# v0.4.3: an env value that is present but EMPTY (e.g. F3X_XUI_DB=
# written by a hand-made unit file) must fall back to the default —
# the live 2026-12-06 case opened a temp DB with no tables and every
# fetch 502d with "no such table: inbounds".
os.environ["F3X_XUI_DB"] = ""
check("an empty F3X_XUI_DB falls back to the panel DB path",
      sub_rewrite._env("F3X_XUI_DB", "/etc/x-ui/x-ui.db")
      == "/etc/x-ui/x-ui.db")
del os.environ["F3X_XUI_DB"]
check("an unset F3X_XUI_DB falls back to the panel DB path",
      sub_rewrite._env("F3X_XUI_DB", "/etc/x-ui/x-ui.db")
      == "/etc/x-ui/x-ui.db")
os.environ["F3X_XUI_DB"] = "/tmp/some.db"
check("a set F3X_XUI_DB is kept",
      sub_rewrite._env("F3X_XUI_DB", "/etc/x-ui/x-ui.db") == "/tmp/some.db")
del os.environ["F3X_XUI_DB"]
check("_env keeps an empty default when unset",
      sub_rewrite._env("F3X_XUI_DB") == "")

check("decode_sub_body decodes a base64 body",
      sub_rewrite.decode_sub_body(b64(PANEL_LINK)) == PANEL_LINK)
check("decode_sub_body keeps a raw body",
      sub_rewrite.decode_sub_body(PANEL_LINK) == PANEL_LINK)
check("decode_sub_body is empty on an empty body",
      sub_rewrite.decode_sub_body("") == "")

rewritten = sub_rewrite.rewrite_vless_link(
    PANEL_LINK, TUNNEL_HOST, SHARED_PATH, "packet-up")
check("rewrite sets the tunnel host + 443",
      "@vpn.example.com:443?" in rewritten)
check("rewrite sets security=tls with sni/host/fp",
      "security=tls" in rewritten and "sni=vpn.example.com" in rewritten
      and "host=vpn.example.com" in rewritten and "fp=chrome" in rewritten)
check("rewrite keeps the inbound's shared path",
      "path=" + SHARED_PATH in rewritten)
check("rewrite drops the extra blob", "extra=" not in rewritten)
check("rewrite keeps encryption=none and mode=packet-up",
      "encryption=none" in rewritten and "mode=packet-up" in rewritten)
check("rewrite keeps the client uuid and name",
      rewritten.startswith(
          "vless://11111111-2222-3333-4444-555555555555@")
      and rewritten.endswith("#main"))

ws_link = ("vless://11111111-2222-3333-4444-555555555555"
           "@sub.vpn.example.com:2097?type=ws&security=&path=/ws#ws")
check("a non-XHTTP link passes through unchanged",
      sub_rewrite.rewrite_vless_link(
          ws_link, TUNNEL_HOST, SHARED_PATH, "packet-up") == ws_link)
check("a non-vless link passes through unchanged",
      sub_rewrite.rewrite_vless_link(
          "trojan://x@sub.vpn.example.com:2097#t",
          TUNNEL_HOST, SHARED_PATH, "packet-up")
      == "trojan://x@sub.vpn.example.com:2097#t")
check("a malformed link passes through unchanged",
      sub_rewrite.rewrite_vless_link(
          "not a link", TUNNEL_HOST, SHARED_PATH, "packet-up") == "not a link")

body = b64(PANEL_LINK + "\n" + ws_link + "\n")
out = sub_rewrite.rewrite_sub(body, TUNNEL_HOST, SHARED_PATH, "packet-up")
lines = out.split("\n")
check("rewrite_sub rewrites the XHTTP link and keeps the other one",
      len(lines) == 2 and "@vpn.example.com:443?" in lines[0]
      and lines[1] == ws_link)
check("first_xhttp_link picks the rewritten XHTTP link",
      sub_rewrite.first_xhttp_link(out) == lines[0])
check("first_xhttp_link is None without an XHTTP link",
      sub_rewrite.first_xhttp_link(ws_link) is None)

profile = sub_rewrite.singbox_profile_from_link(
    lines[0], "https://sub.vpn.example.com", "packet-up")
check("sing-box profile has a vless outbound on 443 with TLS + xhttp",
      profile is not None
      and profile["outbounds"][0]["type"] == "vless"
      and profile["outbounds"][0]["server"] == "vpn.example.com"
      and profile["outbounds"][0]["server_port"] == 443
      and profile["outbounds"][0]["uuid"]
      == "11111111-2222-3333-4444-555555555555"
      and profile["outbounds"][0]["tls"]["enabled"] is True
      and profile["outbounds"][0]["transport"]["type"] == "xhttp"
      and profile["outbounds"][0]["transport"]["path"] == SHARED_PATH
      and profile["outbounds"][0]["transport"]["mode"] == "packet-up")
check("sing-box profile keeps the Iran bypass (site-ir + geoip-ir)",
      profile is not None
      and any(r.get("tag") == "site-ir" for r in profile["route"]["rule_set"])
      and any(r.get("tag") == "geoip-ir" for r in profile["route"]["rule_set"])
      and profile["route"]["rule_set"][1]["url"]
      == "https://sub.vpn.example.com/geoip-ir.srs")


# --- read_panel_config against a fake panel DB ----------------------------
DB = "/tmp/f3x-subrewrite.db"
if os.path.exists(DB):
    os.remove(DB)
db = sqlite3.connect(DB)
db.execute("CREATE TABLE settings(key TEXT PRIMARY KEY, value TEXT)")
db.execute("INSERT INTO settings VALUES(?,?)", ("subPort", "2097"))
db.execute("INSERT INTO settings VALUES(?,?)", ("subPath", "AbCdEfGhIjKlMnOp"))
db.execute("CREATE TABLE inbounds(id INTEGER PRIMARY KEY, port INTEGER, "
           "protocol TEXT, settings TEXT, stream_settings TEXT)")
settings = {"decryption": "none", "clients": [
    {"id": "11111111-2222-3333-4444-555555555555", "email": "main",
     "enable": True, "subId": "AAAAAAAAAAAAAAAA"}]}
stream = {"network": "xhttp", "security": "none",
          "xhttpSettings": {"path": SHARED_PATH, "host": "",
                            "mode": "packet-up"}}
db.execute("INSERT INTO inbounds VALUES(?,?,?,?,?)",
           (9, 13088, "vless", json.dumps(settings), json.dumps(stream)))
db.commit()
db.close()

cfg = sub_rewrite.read_panel_config(DB, "9", "13088")
check("read_panel_config reads subPort/subPath + the inbound path/mode",
      cfg == {"sub_port": "2097", "sub_path": "AbCdEfGhIjKlMnOp",
              "xhttp_path": SHARED_PATH, "xhttp_mode": "packet-up"})
cfg2 = sub_rewrite.read_panel_config(DB)
check("read_panel_config finds the xhttp inbound without a locator",
      cfg2["xhttp_path"] == SHARED_PATH)
try:
    sub_rewrite.read_panel_config("/tmp/f3x-no-such-db.db")
    check("read_panel_config raises on a missing DB", False)
except Exception:
    check("read_panel_config raises on a missing DB", True)


def make_panel_db(path, sub_port="2097", sub_path="AbCdEfGhIjKlMnOp",
                  with_inbound=True):
    """A fake panel DB. sub_port=None omits the subPort row,
    sub_path=None omits the subPath row, sub_path="" stores an empty
    subPath value, with_inbound=False leaves the inbounds table empty."""
    if os.path.exists(path):
        os.remove(path)
    d = sqlite3.connect(path)
    d.execute("CREATE TABLE settings(key TEXT PRIMARY KEY, value TEXT)")
    if sub_port is not None:
        d.execute("INSERT INTO settings VALUES(?,?)", ("subPort", sub_port))
    if sub_path is not None:
        d.execute("INSERT INTO settings VALUES(?,?)", ("subPath", sub_path))
    d.execute("CREATE TABLE inbounds(id INTEGER PRIMARY KEY, port INTEGER, "
              "protocol TEXT, settings TEXT, stream_settings TEXT)")
    if with_inbound:
        d.execute("INSERT INTO inbounds VALUES(?,?,?,?,?)",
                  (9, 13088, "vless", json.dumps(settings),
                   json.dumps(stream)))
    d.commit()
    d.close()


# v0.4.3: the live panel had subPort but NO subPath row (it uses its own
# default "/sub/"). The service must default a missing/empty subPath
# to "sub" and return the config, not a silent 502.
DB_NOSUBPATH = "/tmp/f3x-subrewrite-nosubpath.db"
make_panel_db(DB_NOSUBPATH, sub_path=None)
cfg_np = sub_rewrite.read_panel_config(DB_NOSUBPATH, "9", "13088")
check("read_panel_config defaults a missing subPath to 'sub'",
      cfg_np == {"sub_port": "2097", "sub_path": "sub",
                 "xhttp_path": SHARED_PATH, "xhttp_mode": "packet-up"})
DB_EMPTYSUBPATH = "/tmp/f3x-subrewrite-emptysubpath.db"
make_panel_db(DB_EMPTYSUBPATH, sub_path="")
cfg_es = sub_rewrite.read_panel_config(DB_EMPTYSUBPATH, "9", "13088")
check("read_panel_config defaults an empty subPath to 'sub'",
      cfg_es["sub_path"] == "sub"
      and cfg_es["xhttp_path"] == SHARED_PATH)


# --- end to end: stub panel sub server + the rewrite service ------------
class StubPanel(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def do_GET(self):
        # Serves both the configured subPath and the panel's default
        # "/sub/" (a panel that never stored subPath): the rewrite
        # service fetches from whichever path the DB (or its default)
        # says, so the stub must answer both.
        parts = [p for p in self.path.split("/") if p]
        if len(parts) == 2 and parts[0] in ("AbCdEfGhIjKlMnOp", "sub"):
            if parts[1] == "UNKNOWN-SUBID":
                self.send_response(404)
                self.end_headers()
                return
            body = b64(PANEL_LINK + "\n" + ws_link + "\n").encode()
            self.send_response(200)
            self.send_header("Content-Type", "text/plain")
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Subscription-Userinfo",
                             "upload=0; download=0; total=100; expire=0")
            self.end_headers()
            self.wfile.write(body)
            return
        self.send_response(404)
        self.end_headers()


panel_server = ThreadingHTTPServer(("127.0.0.1", 0), StubPanel)
panel_port = panel_server.server_address[1]
threading.Thread(target=panel_server.serve_forever, daemon=True).start()
# Point the fake DB at the stub sub server's real port.
db = sqlite3.connect(DB)
db.execute("UPDATE settings SET value=? WHERE key=?",
           (str(panel_port), "subPort"))
db.commit()
db.close()

os.environ["F3X_TUNNEL_HOST"] = TUNNEL_HOST
os.environ["F3X_XUI_DB"] = DB
os.environ["F3X_INBOUND_ID"] = "9"
os.environ["F3X_XHTTP_PORT"] = "13088"
os.environ["F3X_SUB_HOST"] = "sub.vpn.example.com"
os.environ["F3X_SUB_SCHEME"] = "http"
os.environ["F3X_GEOIP_CACHE_DIR"] = "/tmp/f3x-geoip-cache"
os.makedirs("/tmp/f3x-geoip-cache", exist_ok=True)

rewrite_server = ThreadingHTTPServer(
    ("127.0.0.1", 0), sub_rewrite.Handler)
rewrite_port = rewrite_server.server_address[1]
threading.Thread(target=rewrite_server.serve_forever, daemon=True).start()


def get(path, ua=None):
    req = urllib.request.Request(
        "http://127.0.0.1:%d%s" % (rewrite_port, path),
        headers={"User-Agent": ua or "v2rayNG/1.0"})
    try:
        with urllib.request.urlopen(req, timeout=5) as resp:
            return resp.status, resp.read(), dict(resp.headers)
    except urllib.error.HTTPError as e:
        return e.code, e.read(), dict(e.headers)


status, body, headers = get("/health")
check("/health answers ok", status == 200 and body == b"ok\n")
status, body, headers = get("/")
check("the root answers a banner", status == 200
      and b"filter3xui" in body)
status, body, headers = get("/nope")
check("an unknown path is a 404", status == 404)

status, body, headers = get("/AbCdEfGhIjKlMnOp/AAAAAAAAAAAAAAAA")
check("the sub fetch answers 200",
      status == 200)
decoded = base64.b64decode(body).decode("utf-8")
check("the sub body is the rewritten link list",
      "@vpn.example.com:443?" in decoded
      and "security=tls" in decoded and "extra=" not in decoded
      and "path=" + SHARED_PATH in decoded)
check("the Subscription-Userinfo header passes through",
      headers.get("Subscription-Userinfo", "").startswith("upload=0"))

status, body, headers = get("/sub/AAAAAAAAAAAAAAAA")
decoded2 = base64.b64decode(body).decode("utf-8")
check("the /sub/<subId> form answers the same rewritten list",
      status == 200 and decoded2 == decoded)

status, body, headers = get("/AbCdEfGhIjKlMnOp/AAAAAAAAAAAAAAAA",
                            ua="sing-box 1.12.0")
profile2 = json.loads(body)
check("a sing-box UA gets a JSON profile",
      status == 200 and profile2["outbounds"][0]["type"] == "vless"
      and profile2["outbounds"][0]["server"] == "vpn.example.com"
      and profile2["route"]["rule_set"][1]["url"]
      == "https://sub.vpn.example.com/geoip-ir.srs")

status, body, headers = get("/AbCdEfGhIjKlMnOp/UNKNOWN-SUBID")
check("an unknown subId passes the panel's 404 through",
      status == 404)

# A client added to the DB after the service started works with NO
# restart (the service reads the DB live on every fetch).
db = sqlite3.connect(DB)
row = db.execute("SELECT settings FROM inbounds WHERE id=9").fetchone()
s = json.loads(row[0])
s["clients"].append(
    {"id": "22222222-3333-4444-5555-666666666666", "email": "alice",
     "enable": True, "subId": "BBBBBBBBBBBBBBBB"})
db.execute("UPDATE inbounds SET settings=? WHERE id=9",
           (json.dumps(s),))
db.commit()
db.close()
status, body, headers = get("/sub/BBBBBBBBBBBBBBBB")
check("a client added after start works with no restart",
      status == 200 and b"@vpn.example.com:443?" in base64.b64decode(body))

# The inbound path is read live too: change it, the next fetch uses
# the new one.
db = sqlite3.connect(DB)
row = db.execute("SELECT stream_settings FROM inbounds WHERE id=9").fetchone()
t = json.loads(row[0])
t["xhttpSettings"]["path"] = "NEW-PATH-vx"
db.execute("UPDATE inbounds SET stream_settings=? WHERE id=9",
           (json.dumps(t),))
db.commit()
db.close()
status, body, headers = get("/sub/AAAAAAAAAAAAAAAA")
decoded3 = base64.b64decode(body).decode("utf-8")
check("a changed inbound path is picked up live, no restart",
      "path=NEW-PATH-vx" in decoded3)

# The geoip-ir rule-set: a pre-seeded fresh cache file is served.
with open("/tmp/f3x-geoip-cache/geoip-ir.srs", "wb") as f:
    f.write(b"FAKE-SRS-BYTES")
status, body, headers = get("/geoip-ir.srs")
check("geoip-ir.srs serves the cached file",
      status == 200 and body == b"FAKE-SRS-BYTES")

# v0.4.3 end to end: a missing/empty subPath must return the config,
# not a 502. The service reads F3X_XUI_DB on every fetch, so switch
# it to the no-subPath DBs (pointing their subPort at the stub panel
# first) and switch it back afterwards.
for _db in (DB_NOSUBPATH, DB_EMPTYSUBPATH):
    _d = sqlite3.connect(_db)
    _d.execute("UPDATE settings SET value=? WHERE key=?",
               (str(panel_port), "subPort"))
    _d.commit()
    _d.close()
os.environ["F3X_XUI_DB"] = DB_NOSUBPATH
status, body, headers = get("/sub/AAAAAAAAAAAAAAAA")
check("a missing subPath row still returns the config (default /sub/)",
      status == 200
      and b"@vpn.example.com:443?" in base64.b64decode(body)
      and b"security=tls" in base64.b64decode(body))
os.environ["F3X_XUI_DB"] = DB_EMPTYSUBPATH
status, body, headers = get("/sub/AAAAAAAAAAAAAAAA")
check("an empty subPath value still returns the config (default /sub/)",
      status == 200
      and b"@vpn.example.com:443?" in base64.b64decode(body))
os.environ["F3X_XUI_DB"] = DB

# v0.4.3: a 502 for a missing subscription config must be logged to
# stderr instead of staying silent (the live 2026-12-06 journal was
# empty while every fetch 502d). A DB with no subPort row hits that
# branch; a DB with no inbound hits the missing-inbound branch.
DB_NOPORT = "/tmp/f3x-subrewrite-noport.db"
make_panel_db(DB_NOPORT, sub_port=None, sub_path=None)
DB_NOINBOUND = "/tmp/f3x-subrewrite-noinbound.db"
make_panel_db(DB_NOINBOUND, with_inbound=False)
for _db, _label, _want in ((DB_NOPORT, "no subPort row",
                             "no subscription path"),
                            (DB_NOINBOUND, "no inbound",
                             "no XHTTP inbound")):
    os.environ["F3X_XUI_DB"] = _db
    _old_err = sys.stderr
    sys.stderr = io.StringIO()
    try:
        status, body, headers = get("/sub/AAAAAAAAAAAAAAAA")
        _logged = sys.stderr.getvalue()
    finally:
        sys.stderr = _old_err
    check("a DB with %s gives a 502" % _label,
          status == 502 and b"subscription unavailable" in body)
    check("the 502 for %s is logged to stderr" % _label,
          _want in _logged)
os.environ["F3X_XUI_DB"] = DB

# The upstream fetch failing gives a clear 502. Shut the stub panel
# server down AND close its socket, so the next connection is refused
# immediately (shutdown() alone leaves the socket bound and the
# connection hangs in the backlog until the fetch timeout).
panel_server.shutdown()
panel_server.server_close()
status, body, headers = get("/sub/AAAAAAAAAAAAAAAA")
check("a dead panel sub server gives a clear 502",
      status == 502 and b"subscription unavailable" in body)

rewrite_server.shutdown()
print()
print("%d passed, %d failed" % (PASS, FAIL))
sys.exit(1 if FAIL else 0)
