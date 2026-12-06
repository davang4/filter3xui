#!/usr/bin/env python3
"""filter3xui subscription rewrite service (v0.4.0).

A small stdlib-only HTTP service that runs on the server (systemd
filter3xui-sub.service, localhost only) and serves each user's
subscription on the user's OWN domain through the Cloudflare Tunnel —
no workers.dev address anywhere.

Why a local service, not the panel and not a Worker (2026-12-06):
the 3x-ui panel's own subscription has the SAME three faults as its
direct links (proven live, and in 3x-ui v3.12 source, subService.go
genVlessLink): (1) host = the hostname the sub server was reached on,
not the XHTTP tunnel hostname; (2) port = the inbound's raw port
(13088, localhost-only), never 443; (3) security = empty (the
inbound's stream security is none, because TLS ends at the Cloudflare
edge, not at Xray). No panel setting fixes all three. And the panel's
displayed sub URL carries the sub port (e.g. x3panel.<zone>:2097/...),
which a tunnel cannot route — the ingress routes by hostname, not
port — so the sub gets its OWN second-level hostname (SUB_HOST) on
port 443, and this service answers it. The v0.3.0 Cloudflare Worker
did the same rewrite on workers.dev; the user asked for his own
domain instead, so the rewrite moved onto the server.

Flow: a client app fetches https://<sub-host>/<subPath>/<subId>
(or /sub/<subId>) -> the tunnel -> this service -> the panel's sub
server on localhost (http://127.0.0.1:<subPort>/<subPath>/<subId>)
-> every XHTTP vless:// link is rewritten to the tunnel form
(tunnel hostname, :443, security=tls with sni/host/fp, the inbound's
shared xhttp path, encryption=none, no `extra` blob) -> base64 for
v2rayNG / Hiddify, or a sing-box JSON profile for a sing-box / SFA
User-Agent.

Everything panel-side is read LIVE from the 3x-ui DB on every fetch
(subPort, subPath, the inbound's xhttp path + mode), so a client
created in the panel works with NO service restart. The only config
is environment (set by the systemd unit the installer writes):
  F3X_TUNNEL_HOST   the XHTTP tunnel hostname (required)
  F3X_XUI_DB        panel DB path (default /etc/x-ui/x-ui.db)
  F3X_INBOUND_ID    XHTTP inbound id (optional locator)
  F3X_XHTTP_PORT    XHTTP inbound port (optional fallback locator)
  F3X_SUB_HOST      the public sub hostname, for the geoip-ir URL in
                    the sing-box profile (default: the request Host)
  F3X_SUB_SCHEME    scheme of the panel's sub server: http | https
                    (default http; https when the panel has a cert)
  F3X_GEOIP_CACHE_DIR  directory for the geoip-ir.srs cache
                    (default: this script's directory)

GET /               -> a short banner
GET /health         -> plain "ok" (the installer's live check)
GET /geoip-ir.srs   -> the geoip-ir rule-set, disk-cached (fresh 24 h,
                       stale 30 d), fetched from GitHub on a miss
GET /<subPath>/<subId> | /sub/<subId> -> the rewritten subscription
Anything else       -> 404. A failed upstream fetch -> a clear 502.

The service holds NO panel credentials: it reaches the sub server on
localhost, and the per-user subId in the URL is the secret.

XHTTP + sing-box caveat (search-verified 2026-12-06): upstream
sing-box has NO xhttp transport — it is an Xray-only transport, so
stock SFA cannot use an XHTTP config at all, in any format. The
sing-box JSON this service serves carries a faithful `xhttp`
transport, so it loads only in sing-box builds that add XHTTP support
(forks such as sing-box-lx / NekoBox). v2rayNG and Hiddify (Xray
based) are the clients that work, and they use the base64 form.

Usage: python3 sub-rewrite.py [port]   (default port 13090, or
F3X_PORT). Only the pure functions are importable for the tests;
the server starts only under __main__.
"""
import base64
import json
import os
import sqlite3
import ssl
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

GEOIP_SRS_URL = "https://raw.githubusercontent.com/SagerNet/sing-geoip/rule-set/geoip-ir.srs"
GEOIP_SRS_PATH = "/geoip-ir.srs"
GEOIP_CACHE_TTL = 86400        # 24 h: the fresh copy
GEOIP_STALE_TTL = 30 * 86400   # 30 d: the stale fallback copy

# Headers the panel sub server sends that client apps read (traffic
# info, refresh interval, profile title). Passed through on the
# rewritten subscription so the apps keep showing them.
PASSTHROUGH_HEADERS = [
    "Subscription-Userinfo",
    "Profile-Update-Interval",
    "Profile-Title",
    "Support-Url",
]


def _env(name, default=""):
    # An env value that is present but EMPTY (e.g. F3X_XUI_DB= written
    # by a hand-made unit file) means "unset": fall back to the
    # default, or the service opens a temp DB with no tables and every
    # fetch 502s.
    return os.environ.get(name) or default


def decode_sub_body(body):
    """The panel sub server returns the link list base64 encoded when
    subEncrypt is on (the default) and raw otherwise. Try base64
    first; when the decoded text is not links, use the raw body."""
    trimmed = (body or "").strip()
    if not trimmed:
        return ""
    try:
        compact = "".join(trimmed.split())
        padded = compact + "=" * (-len(compact) % 4)
        decoded = base64.b64decode(padded).decode("utf-8")
        if "://" in decoded:
            return decoded
    except Exception:
        pass
    return trimmed


def rewrite_vless_link(link, tunnel_host, xhttp_path, xhttp_mode):
    """One panel-generated vless:// link -> the tunnel form. Only
    XHTTP links are rewritten; any other link (another inbound the
    user added in the panel) passes through unchanged, so a non-XHTTP
    inbound is never broken by this service. The path is the INBOUND's
    shared xhttp path: every client of one inbound shares it, and the
    panel's per-client <uuid>-vx path is wrong for all but the main
    client (proven 2026-12-06). The xmux `extra` blob is dropped."""
    try:
        u = urllib.parse.urlparse(link.strip())
    except Exception:
        return link
    if u.scheme != "vless":
        return link
    params = dict(urllib.parse.parse_qsl(u.query, keep_blank_values=True))
    if params.get("type") != "xhttp":
        return link
    params["security"] = "tls"
    params["sni"] = tunnel_host
    params["host"] = tunnel_host
    params["fp"] = "chrome"
    params["type"] = "xhttp"
    params["mode"] = xhttp_mode
    params["path"] = xhttp_path
    params["encryption"] = "none"
    params.pop("extra", None)
    netloc = u.netloc
    if "@" in netloc:
        userinfo, _ = netloc.rsplit("@", 1)
        netloc = userinfo + "@" + tunnel_host + ":443"
    else:
        netloc = tunnel_host + ":443"
    return urllib.parse.urlunparse(
        (u.scheme, netloc, u.path, u.params,
         urllib.parse.urlencode(params), u.fragment))


def rewrite_sub(body, tunnel_host, xhttp_path, xhttp_mode):
    """The whole subscription body (base64 or raw) -> the rewritten
    link list as plain text (the caller base64-encodes it for the
    response, or picks the first XHTTP link for the sing-box JSON)."""
    return "\n".join(
        rewrite_vless_link(line, tunnel_host, xhttp_path, xhttp_mode)
        for line in decode_sub_body(body).split("\n")
        if line.strip())


def first_xhttp_link(rewritten):
    """The first rewritten XHTTP vless:// link in a rewritten
    subscription, or None when there is none."""
    for line in rewritten.split("\n"):
        trimmed = line.strip()
        if not trimmed.startswith("vless://"):
            continue
        try:
            u = urllib.parse.urlparse(trimmed)
        except Exception:
            continue
        params = dict(urllib.parse.parse_qsl(u.query, keep_blank_values=True))
        if params.get("type") == "xhttp":
            return trimmed
    return None


def singbox_profile_from_link(link, origin, xhttp_mode="packet-up"):
    """A full sing-box client profile from one (rewritten) vless://
    link. Ported from the v0.3.0 Worker (itself adapted from the
    filtersui worker): same Iran bypass (inline .ir domains + geoip-ir
    served by this service), same DNS shape, same tun + mixed inbounds.
    The transport is xhttp (host/path/mode from the link) — see the
    caveat at the top: stock sing-box has no xhttp transport, so this
    profile loads only in sing-box builds with XHTTP support."""
    try:
        u = urllib.parse.urlparse(link)
        if u.scheme != "vless":
            return None
        uuid = urllib.parse.unquote(u.username or "")
        host = u.hostname or ""
        params = dict(urllib.parse.parse_qsl(u.query, keep_blank_values=True))
        path = params.get("path") or "/"
        mode = params.get("mode") or xhttp_mode
        sni = params.get("sni") or host
        name = urllib.parse.unquote(u.fragment) or "filter3xui"
    except Exception:
        return None
    return {
        "log": {"level": "info"},
        # sing-box 1.14: rule-set downloads go through a named HTTP
        # client, not the deprecated download_detour (removed in 1.16).
        # "direct-http" has no detour: it downloads straight from the
        # internet, which is how the geoip-ir rule-set is fetched from
        # this service itself (serve_geoip_srs) — the download must not
        # depend on the VPN being up.
        "http_clients": [{"tag": "proxy-http", "detour": name},
                         {"tag": "direct-http"}],
        "dns": {
            # New (sing-box >= 1.12) DNS server format: legacy address
            # strings were removed in 1.14, so servers must carry an
            # explicit "type".
            "servers": [
                {"tag": "remote", "type": "https", "server": "1.1.1.1",
                 "detour": name},
                {"tag": "local", "type": "local", "detour": "direct"},
            ],
            # 1.12+ dns rules use action-based routing (no "outbound"
            # field). Iranian domains resolve through the local resolver
            # (direct), everything else through the remote DoH server
            # (via proxy).
            "rules": [
                {"rule_set": "site-ir", "action": "route", "server": "local"},
                {"action": "route", "server": "remote"},
            ],
            "final": "local",
        },
        "inbounds": [
            {"type": "tun", "tag": "tun-in", "address": ["172.19.0.1/30"],
             "auto_route": True, "strict_route": True, "stack": "mixed"},
            {"type": "mixed", "tag": "mixed-in", "listen": "127.0.0.1",
             "listen_port": 2080},
        ],
        "outbounds": [
            {
                "type": "vless",
                "tag": name,
                "server": host,
                "server_port": 443,
                "uuid": uuid,
                "tls": {
                    "enabled": True,
                    "server_name": sni,
                    "utls": {"enabled": True, "fingerprint": "chrome"},
                },
                "transport": {"type": "xhttp", "host": host,
                              "path": path, "mode": mode},
            },
            {"type": "direct", "tag": "direct"},
        ],
        "route": {
            # Iran bypass (sing-box >= 1.12 only knows rule-sets: the old
            # geosite/geoip databases were removed in 1.12, and there is
            # no geosite-ir.srs file — verified 404 — so domains are
            # matched by an inline rule-set: every .ir domain plus the big
            # Iranian services on .com/.org, and IPs by the geoip-ir .srs,
            # which does exist). Iranian traffic goes direct, never via
            # the VPN.
            "rule_set": [
                {"tag": "site-ir", "type": "inline", "rules": [
                    {"domain_suffix": [".ir", "digikala.com", "aparat.com",
                                      "filimo.com", "torob.com",
                                      "sheypoor.com", "varzesh3.com",
                                      "tgju.org", "snapptrip.com",
                                      "flightio.com", "zarinpal.com",
                                      "tamasha.com", "telewebion.com",
                                      "bale.ai", "gap.im", "igap.net",
                                      "eitaa.com"]}]},
                # Served by this service itself (serve_geoip_srs),
                # downloaded directly — the phone already reaches this
                # sub hostname without the VPN (it fetches the
                # subscription here), so the rule-set download works
                # even while the server is rebooting and the tunnel is
                # down.
                {"tag": "geoip-ir", "type": "remote", "format": "binary",
                 "url": origin + GEOIP_SRS_PATH,
                 "http_client": "direct-http"},
            ],
            # sing-box >= 1.11 rule actions: the legacy "dns" and "block"
            # special outbounds were removed in 1.13, so DNS is
            # intercepted with hijack-dns and multicast is rejected
            # with a rule action.
            "rules": [
                {"protocol": "dns", "action": "hijack-dns"},
                {"rule_set": ["site-ir", "geoip-ir"], "outbound": "direct"},
                {"ip_is_private": True, "outbound": "direct"},
                {"ip_cidr": ["224.0.0.0/3", "ff00::/8"], "action": "reject"},
            ],
            "final": name,
            "default_domain_resolver": "local",
            "default_http_client": "proxy-http",
            "auto_detect_interface": True,
        },
    }


def _setting(db, key):
    """One value from the panel DB settings table (plain, JSON string
    or JSON dict shapes), or "" when missing."""
    try:
        row = db.execute(
            "SELECT value FROM settings WHERE key=?", (key,)).fetchone()
    except Exception:
        return ""
    if not row or row[0] is None:
        return ""
    v = row[0]
    try:
        j = json.loads(v)
        if isinstance(j, dict):
            return str(j.get(key, "") or "")
        if isinstance(j, str):
            return j
        return str(j)
    except Exception:
        return str(v)


def read_panel_config(db_path, inbound_id="", xhttp_port=""):
    """Read the live panel config from the 3x-ui DB: the subscription
    server's port + base path, and the XHTTP inbound's shared path +
    mode. Returns a dict; a missing/empty subPath defaults to "sub"
    (the panel's own default for a panel that never stored it), other
    missing values are "". Raises on a missing or unreadable DB so the
    caller can answer 502."""
    db = sqlite3.connect(db_path)
    try:
        sub_port = _setting(db, "subPort")
        # A panel that never stored subPath uses its own default
        # "/sub/" — match it instead of yielding "" (which made the
        # handler send a silent 502 for a healthy panel).
        sub_path = str(_setting(db, "subPath") or "").strip("/") or "sub"
        if inbound_id and str(inbound_id).isdigit():
            row = db.execute(
                "SELECT settings, stream_settings FROM inbounds WHERE id=?",
                (int(inbound_id),)).fetchone()
        elif xhttp_port and str(xhttp_port).isdigit():
            row = db.execute(
                "SELECT settings, stream_settings FROM inbounds WHERE port=?",
                (int(xhttp_port),)).fetchone()
        else:
            row = None
        if not row:
            # Fall back to the first VLESS inbound with an xhttp
            # network (the installer creates exactly one).
            for cand in db.execute(
                    "SELECT settings, stream_settings FROM inbounds"):
                try:
                    t = json.loads(cand[1] or "{}")
                except Exception:
                    continue
                if t.get("network") == "xhttp":
                    row = cand
                    break
        xhttp_path = ""
        xhttp_mode = ""
        if row:
            try:
                t = json.loads(row[1] or "{}")
            except Exception:
                t = {}
            xhttp = t.get("xhttpSettings") or {}
            xhttp_path = xhttp.get("path", "") or ""
            xhttp_mode = xhttp.get("mode", "") or ""
    finally:
        db.close()
    return {"sub_port": sub_port, "sub_path": sub_path,
            "xhttp_path": xhttp_path, "xhttp_mode": xhttp_mode}


def fetch_panel_sub(sub_port, sub_path, sub_id, scheme="http"):
    """Fetch one client's subscription from the panel's sub server on
    localhost. Returns (status, body-bytes, headers-dict). Raises
    URLError on a connection failure so the caller can answer 502.
    An HTTP error status (e.g. 404 for an unknown subId) is returned,
    not raised — VPN clients only look at the status."""
    url = "%s://127.0.0.1:%s/%s/%s" % (
        scheme, sub_port, sub_path, urllib.parse.quote(sub_id))
    req = urllib.request.Request(url, headers={
        "User-Agent": "filter3xui-sub/1.0", "Accept": "*/*"})
    ctx = None
    if scheme == "https":
        # The panel's cert is for its own domain (or self-signed); the
        # fetch is on localhost, so never verify it.
        ctx = ssl._create_unverified_context()
    try:
        with urllib.request.urlopen(req, timeout=10, context=ctx) as resp:
            return resp.status, resp.read(), dict(resp.headers)
    except urllib.error.HTTPError as e:
        return e.code, e.read(), dict(e.headers)
    except Exception:
        raise


def geoip_cache_path(cache_dir):
    return os.path.join(cache_dir, "geoip-ir.srs")


def serve_geoip_srs(cache_dir):
    """The geoip-ir rule-set, served from this service itself. Fetched
    from GitHub once and kept on disk (fresh 24 h, stale 30 d), so a
    client starting up never depends on GitHub or on the tunnel.
    Returns (status, body-bytes, content-type)."""
    cache = geoip_cache_path(cache_dir)
    now = time.time()
    try:
        age = now - os.path.getmtime(cache)
    except OSError:
        age = None
    if age is not None and age < GEOIP_CACHE_TTL:
        try:
            with open(cache, "rb") as f:
                return 200, f.read(), "application/octet-stream"
        except OSError:
            pass
    try:
        req = urllib.request.Request(
            GEOIP_SRS_URL,
            headers={"User-Agent": "filter3xui-sub/1.0"})
        with urllib.request.urlopen(req, timeout=15) as resp:
            body = resp.read()
        if resp.status == 200 and body:
            try:
                with open(cache, "wb") as f:
                    f.write(body)
            except OSError:
                pass
            return 200, body, "application/octet-stream"
    except Exception:
        pass
    if age is not None and age < GEOIP_STALE_TTL:
        try:
            with open(cache, "rb") as f:
                return 200, f.read(), "application/octet-stream"
        except OSError:
            pass
    return 502, b"geoip-ir rule-set unavailable\n", "text/plain"


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.0"

    def log_message(self, *args):
        # Keep the journal clean: only errors are logged, by the
        # handler itself.
        pass

    def _send(self, status, body, content_type="text/plain; charset=utf-8",
              extra_headers=None):
        if isinstance(body, str):
            body = body.encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        for k, v in (extra_headers or {}).items():
            if v:
                self.send_header(k, v)
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        parsed = urllib.parse.urlparse(self.path)
        path = parsed.path
        if path == "/":
            self._send(200, "filter3xui subscription rewrite service\n")
            return
        if path == "/health":
            self._send(200, "ok\n")
            return
        if path == GEOIP_SRS_PATH:
            cache_dir = _env("F3X_GEOIP_CACHE_DIR",
                             os.path.dirname(os.path.abspath(__file__)))
            status, body, ctype = serve_geoip_srs(cache_dir)
            self._send(status, body, ctype)
            return
        # /<subPath>/<subId> or /sub/<subId>.
        parts = [p for p in path.split("/") if p]
        if len(parts) != 2:
            self._send(404, "not found\n")
            return
        tunnel_host = _env("F3X_TUNNEL_HOST")
        if not tunnel_host:
            self._send(502, "subscription unavailable: no tunnel hostname configured\n")
            return
        db_path = _env("F3X_XUI_DB", "/etc/x-ui/x-ui.db")
        try:
            cfg = read_panel_config(
                db_path, _env("F3X_INBOUND_ID"), _env("F3X_XHTTP_PORT"))
        except Exception as e:
            sys.stderr.write("filter3xui-sub: cannot read panel DB: %s\n" % e)
            self._send(502, "subscription unavailable: panel DB unreadable\n")
            return
        if not cfg["sub_port"] or not cfg["sub_path"]:
            sys.stderr.write(
                "filter3xui-sub: no subscription path in the panel DB "
                "(sub_port=%r sub_path=%r)\n"
                % (cfg["sub_port"], cfg["sub_path"]))
            self._send(502, "subscription unavailable: no subscription path in the panel DB\n")
            return
        if not cfg["xhttp_path"]:
            sys.stderr.write(
                "filter3xui-sub: no XHTTP inbound in the panel DB\n")
            self._send(502, "subscription unavailable: no XHTTP inbound in the panel DB\n")
            return
        if parts[0] == "sub":
            sub_id = urllib.parse.unquote(parts[1])
        elif parts[0] == cfg["sub_path"]:
            sub_id = urllib.parse.unquote(parts[1])
        else:
            self._send(404, "not found\n")
            return
        try:
            status, body, headers = fetch_panel_sub(
                cfg["sub_port"], cfg["sub_path"], sub_id,
                _env("F3X_SUB_SCHEME", "http"))
        except Exception as e:
            sys.stderr.write("filter3xui-sub: upstream fetch failed: %s\n" % e)
            self._send(502, "subscription unavailable\n")
            return
        if status != 200:
            # Unknown subId (deleted client, typo): the panel answers
            # 404 with no body — pass the status through, VPN clients
            # only look at the status.
            self._send(status, "not found\n")
            return
        rewritten = rewrite_sub(
            body.decode("utf-8", "replace"), tunnel_host,
            cfg["xhttp_path"], cfg["xhttp_mode"] or "packet-up")
        passthrough = {}
        for h in PASSTHROUGH_HEADERS:
            v = headers.get(h) or headers.get(h.lower())
            if v:
                passthrough[h] = v
        ua = (self.headers.get("User-Agent") or "").lower()
        if "sing-box" in ua or "sfa" in ua:
            link = first_xhttp_link(rewritten)
            sub_host = _env("F3X_SUB_HOST")
            origin = ("https://" + sub_host) if sub_host else (
                "http://" + (self.headers.get("Host") or "127.0.0.1"))
            profile = (singbox_profile_from_link(
                link, origin, cfg["xhttp_mode"] or "packet-up")
                if link else None)
            if profile is not None:
                self._send(200, json.dumps(profile),
                           "application/json; charset=utf-8", passthrough)
                return
            # No XHTTP link to build a profile from: fall through to
            # the base64 form instead of an empty profile.
        encoded = base64.b64encode(rewritten.encode("utf-8")).decode("ascii")
        self._send(200, encoded, "text/plain; charset=utf-8", passthrough)


def main(argv):
    port = 13090
    if len(argv) > 1:
        try:
            port = int(argv[1])
        except ValueError:
            sys.stderr.write("filter3xui-sub: bad port: %s\n" % argv[1])
            return 2
    elif _env("F3X_PORT"):
        try:
            port = int(_env("F3X_PORT"))
        except ValueError:
            pass
    if not _env("F3X_TUNNEL_HOST"):
        sys.stderr.write(
            "filter3xui-sub: F3X_TUNNEL_HOST is not set — refusing to start\n")
        return 2
    server = ThreadingHTTPServer(("127.0.0.1", port), Handler)
    sys.stderr.write(
        "filter3xui-sub: listening on 127.0.0.1:%d (tunnel host %s)\n"
        % (port, _env("F3X_TUNNEL_HOST")))
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
