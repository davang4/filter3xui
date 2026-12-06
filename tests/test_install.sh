#!/bin/bash
# Tests for filter3xui install.sh helpers. No root, no network, no server.
# Run: bash tests/test_install.sh
set -u
cd "$(dirname "$0")/.." || exit 1
PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); echo "ok - $1"; }
bad()  { FAIL=$((FAIL+1)); echo "FAIL - $1"; }

# 1. Script syntax.
if bash -n install.sh; then ok "install.sh syntax"; else bad "install.sh syntax"; fi

# 2. The inbound payload builder produces valid JSON with the PROVEN shape:
# plain VLESS (decryption none), XHTTP mode packet-up, path <uuid>-vx.
export VLESS_UUID=11111111-2222-3333-4444-555555555555
export CLIENT_SUBID=AbCdEfGh12345678
export XHTTP_PORT=13088
# Source only the function definitions: strip the dispatch block at the end.
sed '/^# ---------------------------------------------------------------- dispatch$/,$d' install.sh > /tmp/filter3xui-funcs.sh
# shellcheck disable=SC1091
source /tmp/filter3xui-funcs.sh
if build_inbound_payload /tmp/inbound-plain.json \
  && python3 -c '
import json
b = json.load(open("/tmp/inbound-plain.json"))
s = json.loads(b["settings"]); t = json.loads(b["streamSettings"]); n = json.loads(b["sniffing"])
assert b["protocol"] == "vless" and b["listen"] == "127.0.0.1" and b["port"] == 13088
assert s["clients"][0]["flow"] == "", "Vision flow must be empty on XHTTP"
assert s["decryption"] == "none", "the proven config is plain VLESS, no ML-KEM"
assert t["network"] == "xhttp" and t["xhttpSettings"]["mode"] == "packet-up", "the proven mode is packet-up"
assert t["xhttpSettings"]["host"] == ""
assert t["xhttpSettings"]["path"] == "11111111-2222-3333-4444-555555555555-vx"
assert n["enabled"] is True and n["destOverride"] == ["http", "tls", "quic"]
'; then ok "plain packet-up inbound payload shape"; else bad "plain packet-up inbound payload shape"; fi

# 3. Client link: no Vision flow param, mode from state, plain link carries
# no encryption param (exactly the phone-proven link).
export TUNNEL_HOST=vpn.example.com VLESS_ENC=none XHTTP_MODE=packet-up
LINK=$(client_link main)
case "$LINK" in
  *'flow='*) bad "client link must not carry a flow param" ;;
  *'encryption='*) bad "plain client link must not carry an encryption param: $LINK" ;;
  *'type=xhttp'*'security=tls'*'sni=vpn.example.com'*'mode=packet-up'*'fp=chrome#main'*) ok "client link shape (plain, packet-up)" ;;
  *) bad "client link shape (plain, packet-up): $LINK" ;;
esac
# Old v0.1.x installs keep their ML-KEM link (mode + encryption from state).
export VLESS_ENKEY='mlkem768:TESTCLIENTKEY:0rtt' VLESS_ENC=mlkem XHTTP_MODE=stream-one
LINK=$(client_link main)
case "$LINK" in
  *'encryption=mlkem768:TESTCLIENTKEY:0rtt'*'mode=stream-one'*) ok "client link shape (old mlkem install)" ;;
  *) bad "client link shape (old mlkem install): $LINK" ;;
esac
# No XHTTP_MODE in state (old install): the mode stays stream-one.
unset XHTTP_MODE
LINK=$(client_link main)
case "$LINK" in *'mode=stream-one'*) ok "client link defaults to stream-one without XHTTP_MODE" ;; *) bad "client link defaults to stream-one without XHTTP_MODE: $LINK" ;; esac
export XHTTP_MODE=packet-up VLESS_ENC=none; unset VLESS_ENKEY

# 4. No bare `exit` outside the subshell-safe dispatch (paste-block rule).
if grep -n '^exit\|^[[:space:]]*exit [0-9]' install.sh | grep -v 'exit 1 ;;' | grep -v 'return 1' >/dev/null; then
  bad "bare exit found in install.sh (must live inside the dispatch case only)"
else
  ok "no stray bare exit"
fi

# 6. Install-time naming: hostname/tunnel validation + ask defaults.
if valid_hostname "vpn.example.com" && valid_hostname "a-b.example.co.uk" \
  && ! valid_hostname "bad name" && ! valid_hostname "-bad.example.com" \
  && ! valid_hostname "example.com/" && ! valid_hostname "no-dot"; then
  ok "hostname validation"
else
  bad "hostname validation"
fi
if valid_tunnel_name "filter3xui" && valid_tunnel_name "my_tunnel-1" \
  && ! valid_tunnel_name "bad name" && ! valid_tunnel_name "bad/name"; then
  ok "tunnel name validation"
else
  bad "tunnel name validation"
fi
unset ASK_TEST_VAR
ask_with_default ASK_TEST_VAR "Test prompt" "vpn.example.com" </dev/null
[ "${ASK_TEST_VAR:-}" = "vpn.example.com" ] && ok "ask default on non-TTY" || bad "ask default on non-TTY"
ASK_TEST_VAR="custom.example.com"
ask_with_default ASK_TEST_VAR "Test prompt" "vpn.example.com" </dev/null
[ "$ASK_TEST_VAR" = "custom.example.com" ] && ok "ask keeps preset value" || bad "ask keeps preset value"

# 7. db_inbound_check reads the stored inbound back from the panel DB.
export XUI_DB=/tmp/f3x-inbound.db
rm -f "$XUI_DB"
python3 -c 'import sqlite3,json; db=sqlite3.connect("/tmp/f3x-inbound.db"); db.execute("CREATE TABLE inbounds(id INTEGER PRIMARY KEY, settings TEXT, stream_settings TEXT)"); db.execute("INSERT INTO inbounds VALUES(?,?,?)", (1, json.dumps({"decryption":"none","clients":[]}), json.dumps({"xhttpSettings":{"mode":"packet-up","path":"x-vx"}}))); db.commit()'
OUT=$(db_inbound_check 1); CHECK_RC=$?
if [ "$CHECK_RC" -eq 0 ] && case "$OUT" in *'decryption=none'*'mode=packet-up'*) true ;; *) false ;; esac; then
  ok "db_inbound_check passes on the proven settings"
else
  bad "db_inbound_check passes on the proven settings (rc=$CHECK_RC, got [$OUT])"
fi
python3 -c 'import sqlite3,json; db=sqlite3.connect("/tmp/f3x-inbound.db"); db.execute("UPDATE inbounds SET stream_settings=? WHERE id=1", (json.dumps({"xhttpSettings":{"mode":"stream-one","path":"x-vx"}}),)); db.commit()'
if db_inbound_check 1 >/dev/null 2>&1; then bad "db_inbound_check must fail on stream-one"; else ok "db_inbound_check fails on stream-one"; fi
python3 -c 'import sqlite3,json; db=sqlite3.connect("/tmp/f3x-inbound.db"); db.execute("UPDATE inbounds SET settings=? WHERE id=1", (json.dumps({"decryption":"mlkem768:KEY:600s","clients":[]}),)); db.commit()'
if db_inbound_check 1 >/dev/null 2>&1; then bad "db_inbound_check must fail on ML-KEM"; else ok "db_inbound_check fails on ML-KEM"; fi
if db_inbound_check 99 >/dev/null 2>&1; then bad "db_inbound_check must fail on a missing inbound"; else ok "db_inbound_check fails on a missing inbound"; fi
unset XUI_DB

# 8. Subscription port in the 3x-ui DB: read + write, plain and JSON shapes.
export XUI_DB=/tmp/f3x-test.db
rm -f "$XUI_DB"
python3 -c 'import sqlite3; db=sqlite3.connect("/tmp/f3x-test.db"); db.execute("CREATE TABLE settings(key TEXT PRIMARY KEY, value TEXT)"); db.execute("INSERT INTO settings VALUES(?,?)", ("subPort","2096")); db.commit()'
[ "$(db_sub_port)" = "2096" ] && ok "db_sub_port reads plain value" || bad "db_sub_port reads plain value"
set_db_sub_port 2097 && [ "$(db_sub_port)" = "2097" ] && ok "set_db_sub_port updates plain value" || bad "set_db_sub_port updates plain value"
python3 -c 'import sqlite3; db=sqlite3.connect("/tmp/f3x-test.db"); db.execute("UPDATE settings SET value=? WHERE key=?", ("\"2096\"", "subPort")); db.commit()'
set_db_sub_port 2098
RAW=$(python3 -c 'import sqlite3; print(sqlite3.connect("/tmp/f3x-test.db").execute("SELECT value FROM settings WHERE key=\"subPort\"").fetchone()[0])')
[ "$RAW" = '"2098"' ] && ok "set_db_sub_port keeps JSON-string shape" || bad "set_db_sub_port keeps JSON-string shape (got $RAW)"
python3 -c 'import sqlite3; db=sqlite3.connect("/tmp/f3x-test.db"); db.execute("DELETE FROM settings WHERE key=\"subPort\""); db.commit()'
set_db_sub_port 2099 && [ "$(db_sub_port)" = "2099" ] && ok "set_db_sub_port inserts missing key" || bad "set_db_sub_port inserts missing key"
unset XUI_DB

# 9. wait_panel: live port answers, dead port fails.
python3 -m http.server 18099 --bind 127.0.0.1 >/dev/null 2>&1 &
HTTP_PID=$!
sleep 1
if wait_panel 18099 3; then ok "wait_panel sees a live panel"; else bad "wait_panel sees a live panel"; fi
kill $HTTP_PID 2>/dev/null; wait $HTTP_PID 2>/dev/null
if wait_panel 18098 2; then bad "wait_panel must fail on a dead port"; else ok "wait_panel fails on a dead port"; fi

# 10. first_free_port skips a bound port.
python3 -c 'import socket,time; s=socket.socket(); s.bind(("127.0.0.1",18931)); s.listen(1); time.sleep(8)' &
SOCK_PID=$!
sleep 1
FREE_PORT=$(first_free_port 18931 18933)
kill $SOCK_PID 2>/dev/null; wait $SOCK_PID 2>/dev/null
[ "$FREE_PORT" = "18932" ] && ok "first_free_port skips a bound port" || bad "first_free_port skips a bound port (got $FREE_PORT)"

# 5. No secret is echoed to stdout by save_state / show paths (static check).
if grep -n 'echo.*VLESS_SERVER_KEY\|echo.*TUNNEL_TOKEN\|echo.*PANEL_PASS\|echo.*CF_API_TOKEN' install.sh >/dev/null; then
  bad "a secret is echoed somewhere in install.sh"
else
  ok "no secret echoed in install.sh"
fi

# 11. Panel login (3.x JSON + CSRF) against a stub panel.
cat > /tmp/f3x-stub.py <<'PYEOF'
import json
from http.server import BaseHTTPRequestHandler, HTTPServer
class H(BaseHTTPRequestHandler):
    def _json(self, code, obj):
        self.send_response(code)
        self.send_header('Content-Type', 'application/json')
        self.end_headers()
        self.wfile.write(json.dumps(obj).encode())
    def do_GET(self):
        if self.path.endswith('/csrf-token'):
            # A fresh token per session: PRELOGIN before login, POSTLOGIN after.
            token = 'POSTLOGIN' if 'session=AUTH' in self.headers.get('Cookie', '') else 'PRELOGIN'
            self.send_response(200)
            self.send_header('Content-Type', 'application/json')
            # The refresh must not clobber the authenticated session (as on
            # the real panel); only an anonymous call gets a session cookie.
            if 'session=AUTH' not in self.headers.get('Cookie', ''):
                self.send_header('Set-Cookie', 'session=FAKESESSION; Path=/')
            self.end_headers()
            self.wfile.write(('{"success":true,"msg":"","obj":"%s"}' % token).encode())
        elif self.path.endswith('/panel/api/inbounds/list'):
            if 'session=AUTH' in self.headers.get('Cookie', ''):
                self._json(200, {"success": True, "msg": "", "obj": []})
            else:
                self.send_response(401); self.end_headers()
        else:
            self.send_response(404); self.end_headers()
    def do_POST(self):
        ln = int(self.headers.get('Content-Length', '0'))
        raw = self.rfile.read(ln)
        if self.path.endswith('/login'):
            ok = (self.headers.get('Content-Type', '').startswith('application/json')
                  and self.headers.get('X-CSRF-Token') == 'PRELOGIN')
            try:
                d = json.loads(raw)
                ok = ok and d.get('username') == 'admin' and d.get('password') == 's3cret!' and d.get('twoFactorCode') == ''
            except Exception:
                ok = False
            if ok:
                self.send_response(200)
                self.send_header('Content-Type', 'application/json')
                self.send_header('Set-Cookie', 'session=AUTH; Path=/')
                self.end_headers()
                self.wfile.write(b'{"success":true,"msg":"","obj":null}')
            else:
                self._json(400, {"success": False, "msg": "bad login", "obj": None})
        elif self.path.endswith('/panel/api/inbounds/add'):
            # Only the POST-login token works for API calls, like the real panel.
            if (self.headers.get('X-CSRF-Token') == 'POSTLOGIN'
                    and 'session=AUTH' in self.headers.get('Cookie', '')):
                self._json(200, {"success": True, "msg": "", "obj": {"id": 1}})
            else:
                self.send_response(403); self.end_headers()
        else:
            self.send_response(404); self.end_headers()
    def log_message(self, *a):
        pass
HTTPServer(('127.0.0.1', 18097), H).serve_forever()
PYEOF
mkdir -p /tmp/f3x-panel-test
D=/tmp/f3x-panel-test
export PANEL_PORT=18097 PANEL_USER=admin PANEL_PASS='s3cret!'
python3 /tmp/f3x-stub.py >/dev/null 2>&1 &
STUB_PID=$!
sleep 1
if panel_login testbase && panel_list_ok testbase; then ok "panel login JSON+CSRF, list ok"; else bad "panel login JSON+CSRF, list ok"; fi
echo '{}' > /tmp/f3x-add.json
RESP=$(panel_api_post "add" /tmp/f3x-add.json)
case "$RESP" in *'"success":true'*|*'"success": true'*) ok "panel api post carries CSRF token" ;; *) bad "panel api post carries CSRF token (got $RESP)" ;; esac
PANEL_PASS='wrong'
if panel_login testbase; then bad "panel login must fail on a wrong password"; else ok "panel login fails on a wrong password"; fi
# 11b. panel_detect must still log in when state holds a stale PANEL_API_BASE
# (v0.1.4 returned early and the add call went out with no session).
printf 'XUI_USERNAME=admin\nXUI_PASSWORD=s3cret!\nXUI_PANEL_PORT=18097\nXUI_WEB_BASE_PATH=testbase\n' > /tmp/f3x-result2.env
export XUI_RESULT=/tmp/f3x-result2.env
PANEL_API_BASE="bogus/stale/path"
panel_detect
DETECT_RC=$?
if [ "$DETECT_RC" -eq 0 ] && [ "$PANEL_API_BASE" = "testbase/panel/api/inbounds" ]; then ok "panel_detect logs in despite a stale PANEL_API_BASE"; else bad "panel_detect logs in despite a stale PANEL_API_BASE (rc=$DETECT_RC, PANEL_API_BASE=$PANEL_API_BASE)"; fi
# 11c. panel_detect keeps the already-proved PANEL_PORT (v0.2.2): a
# re-install keeps the old webPort while install-result.env may hold
# the requested one, so the file must not override the proved port.
printf 'XUI_USERNAME=admin\nXUI_PASSWORD=s3cret!\nXUI_PANEL_PORT=9999\nXUI_WEB_BASE_PATH=testbase\n' > /tmp/f3x-result3.env
export XUI_RESULT=/tmp/f3x-result3.env
PANEL_PORT=18097
panel_detect
DETECT_RC=$?
if [ "$DETECT_RC" -eq 0 ] && [ "$PANEL_PORT" = "18097" ]; then ok "panel_detect keeps the proved panel port over the file"; else bad "panel_detect keeps the proved panel port over the file (rc=$DETECT_RC, PANEL_PORT=$PANEL_PORT)"; fi
unset XUI_RESULT
kill $STUB_PID 2>/dev/null; wait $STUB_PID 2>/dev/null
unset PANEL_PORT PANEL_USER PANEL_PASS
# CSRF token parser: string obj and dict obj shapes.
parse_csrf_token '{"success":true,"obj":"TOK123"}' | grep -qx TOK123 && ok "csrf token parse (string obj)" || bad "csrf token parse (string obj)"
parse_csrf_token '{"success":true,"obj":{"csrfToken":"TOK456"}}' | grep -qx TOK456 && ok "csrf token parse (dict obj)" || bad "csrf token parse (dict obj)"
parse_csrf_token '{"success":false,"obj":""}' | grep -qx '' && ok "csrf token parse (empty)" || bad "csrf token parse (empty)"

# 12. reset_panel_credentials syncs the DB creds to install-result.env.
cat > /tmp/f3x-fake-xui <<'SHEOF'
#!/bin/bash
printf '%s\n' "$*" >> /tmp/f3x-fake-xui.args
exit 0
SHEOF
chmod +x /tmp/f3x-fake-xui
printf 'XUI_USERNAME=testuser\nXUI_PASSWORD=testpass123\n' > /tmp/f3x-result.env
rm -f /tmp/f3x-fake-xui.args
XUI_BIN=/tmp/f3x-fake-xui XUI_RESULT=/tmp/f3x-result.env reset_panel_credentials
if grep -qx 'setting -username testuser -password testpass123' /tmp/f3x-fake-xui.args 2>/dev/null; then ok "reset_panel_credentials calls x-ui setting with file creds"; else bad "reset_panel_credentials calls x-ui setting with file creds"; fi
XUI_BIN=/tmp/f3x-fake-xui XUI_DB=/tmp/f3x-no-such-db XUI_RESULT=/tmp/f3x-no-such-file reset_panel_credentials && ok "reset_panel_credentials is a no-op without result file or DB user" || bad "reset_panel_credentials is a no-op without result file or DB user"

# 13. Tunnel config JSON: both hostnames + the 404 catch-all, in order.
# The ingress PUT replaces the WHOLE config, so the list must be complete.
if build_tunnel_config_json vpn.example.com 13088 panel.vpn.example.com 2053 > /tmp/f3x-ingress.json \
  && python3 -c '
import json
d = json.load(open("/tmp/f3x-ingress.json"))
ing = d["config"]["ingress"]
assert len(ing) == 3, ing
assert ing[0] == {"hostname": "vpn.example.com", "service": "http://127.0.0.1:13088"}, ing[0]
assert ing[1] == {"hostname": "panel.vpn.example.com", "service": "http://127.0.0.1:2053"}, ing[1]
assert ing[2] == {"service": "http_status:404"}, ing[2]
assert d["config"]["warp-routing"] == {"enabled": False}
'; then ok "tunnel config JSON has both hostnames + 404 catch-all"; else bad "tunnel config JSON has both hostnames + 404 catch-all"; fi

# 14. Cloudflare API flow against a LOCAL stub only (never the real API).
cat > /tmp/f3x-cf-stub.py <<'PYEOF'
import json
from http.server import BaseHTTPRequestHandler, HTTPServer
LOG = open('/tmp/f3x-cf-requests.log', 'a')
class H(BaseHTTPRequestHandler):
    def _json(self, code, obj):
        self.send_response(code)
        self.send_header('Content-Type', 'application/json')
        self.end_headers()
        self.wfile.write(json.dumps(obj).encode())
    def _log(self, body):
        LOG.write('%s %s auth=[%s] body=%s\n' % (self.command, self.path, self.headers.get('Authorization', ''), body))
        LOG.flush()
    def _auth_ok(self):
        return self.headers.get('Authorization', '') == 'Bearer test-token'
    def _bad(self):
        self._json(403, {"success": False, "errors": [{"code": 9109, "message": "Invalid access token"}], "messages": [], "result": None})
    def do_GET(self):
        self._log('')
        if not self._auth_ok():
            return self._bad()
        if self.path.startswith('/client/v4/zones?') or self.path == '/client/v4/zones':
            self._json(200, {"success": True, "errors": [], "messages": [], "result": [{"id": "zone-1", "name": "example.com", "account": {"id": "acc-1", "name": "Test Account"}}], "result_info": {"page": 1, "per_page": 100, "count": 1, "total_count": 1}})
        elif self.path.startswith('/client/v4/zones/zone-1/dns_records'):
            self._json(200, {"success": True, "errors": [], "messages": [], "result": []})
        elif self.path == '/client/v4/accounts/acc-1/cfd_tunnel/tun-1/token':
            self._json(200, {"success": True, "errors": [], "messages": [], "result": "SECRET-RUN-TOKEN-XYZ"})
        elif self.path == '/client/v4/accounts/acc-1/cfd_tunnel/tun-1':
            self._json(200, {"success": True, "errors": [], "messages": [], "result": {"id": "tun-1", "name": "filter3xui"}})
        else:
            self.send_response(404); self.end_headers()
    def do_POST(self):
        ln = int(self.headers.get('Content-Length', '0') or '0')
        raw = self.rfile.read(ln).decode() if ln else ''
        self._log(raw)
        if not self._auth_ok():
            return self._bad()
        if self.path == '/client/v4/accounts/acc-1/cfd_tunnel':
            self._json(200, {"success": True, "errors": [], "messages": [], "result": {"id": "tun-1", "name": "filter3xui"}})
        elif self.path == '/client/v4/zones/zone-1/dns_records':
            self._json(200, {"success": True, "errors": [], "messages": [], "result": {"id": "dns-1"}})
        else:
            self.send_response(404); self.end_headers()
    def do_PUT(self):
        ln = int(self.headers.get('Content-Length', '0') or '0')
        raw = self.rfile.read(ln).decode() if ln else ''
        self._log(raw)
        if not self._auth_ok():
            return self._bad()
        if self.path == '/client/v4/accounts/acc-1/cfd_tunnel/tun-1/configurations':
            self._json(200, {"success": True, "errors": [], "messages": [], "result": {}})
        elif self.path == '/client/v4/zones/zone-1/dns_records/dns-1':
            self._json(200, {"success": True, "errors": [], "messages": [], "result": {"id": "dns-1"}})
        else:
            self.send_response(404); self.end_headers()
    def log_message(self, *a):
        pass
HTTPServer(('127.0.0.1', 18096), H).serve_forever()
PYEOF
rm -f /tmp/f3x-cf-requests.log
python3 /tmp/f3x-cf-stub.py >/dev/null 2>&1 &
CF_STUB_PID=$!
sleep 1
export CF_API_BASE="http://127.0.0.1:18096/client/v4" CF_API_TOKEN="test-token"
D=/tmp/f3x-cf-test; rm -rf "$D"; mkdir -p "$D"
if cf_validate_token 2>/dev/null | grep -q "Test Account"; then ok "cf_validate_token shows the account name"; else bad "cf_validate_token shows the account name"; fi
ZONE_INFO=$(cf_find_zone "vpn.example.com")
[ "$ZONE_INFO" = "$(printf 'zone-1\texample.com\tacc-1\tTest Account')" ] && ok "cf_find_zone matches the longest zone suffix" || bad "cf_find_zone matches the longest zone suffix (got [$ZONE_INFO])"
if cf_find_zone "other.org" >/dev/null 2>&1; then bad "cf_find_zone must fail with no matching zone"; else ok "cf_find_zone fails with no matching zone"; fi
TUNNEL_ID=$(cf_create_tunnel acc-1 filter3xui)
[ "$TUNNEL_ID" = "tun-1" ] && ok "cf_create_tunnel returns the tunnel id" || bad "cf_create_tunnel returns the tunnel id (got [$TUNNEL_ID])"
if cf_tunnel_exists acc-1 tun-1; then ok "cf_tunnel_exists sees the tunnel"; else bad "cf_tunnel_exists sees the tunnel"; fi
if cf_set_ingress acc-1 tun-1 vpn.example.com 13088 panel.vpn.example.com 2053; then ok "cf_set_ingress succeeds"; else bad "cf_set_ingress succeeds"; fi
if grep -q 'POST\|PUT' /tmp/f3x-cf-requests.log && grep -q '"hostname": "vpn.example.com"' /tmp/f3x-cf-requests.log \
  && grep -q '"hostname": "panel.vpn.example.com"' /tmp/f3x-cf-requests.log \
  && grep -q '"service": "http_status:404"' /tmp/f3x-cf-requests.log; then ok "ingress PUT carries both hostnames + 404 catch-all"; else bad "ingress PUT carries both hostnames + 404 catch-all"; fi
RUN_TOK=$(cf_tunnel_token acc-1 tun-1)
OUT=$(save_tunnel_token "$RUN_TOK" 2>&1)
if [ "$RUN_TOK" = "SECRET-RUN-TOKEN-XYZ" ] && [ "$(stat -c %a "$D/tunnel-token.env" 2>/dev/null)" = "600" ] \
  && grep -qx 'FILTER3XUI_TUNNEL_TOKEN=SECRET-RUN-TOKEN-XYZ' "$D/tunnel-token.env" \
  && ! printf '%s' "$OUT" | grep -q 'SECRET-RUN-TOKEN-XYZ'; then
  ok "run token fetched, stored mode 600, never printed"
else
  bad "run token fetched, stored mode 600, never printed (RUN_TOK=[$RUN_TOK] OUT=[$OUT])"
fi
if cf_ensure_dns zone-1 vpn.example.com tun-1 && cf_ensure_dns zone-1 panel.vpn.example.com tun-1; then ok "cf_ensure_dns creates both records"; else bad "cf_ensure_dns creates both records"; fi
if grep -q '"name": "vpn.example.com"' /tmp/f3x-cf-requests.log \
  && grep -q '"name": "panel.vpn.example.com"' /tmp/f3x-cf-requests.log \
  && grep -q '"content": "tun-1.cfargotunnel.com"' /tmp/f3x-cf-requests.log \
  && grep -q '"proxied": true' /tmp/f3x-cf-requests.log; then ok "DNS records are proxied CNAMEs to the tunnel"; else bad "DNS records are proxied CNAMEs to the tunnel"; fi
if grep -q 'auth=\[Bearer test-token\]' /tmp/f3x-cf-requests.log; then ok "API calls carry the Bearer token"; else bad "API calls carry the Bearer token"; fi
# 14b. cf_setup_all runs the whole Cloudflare journey against the stub.
D=/tmp/f3x-cf-setup; rm -rf "$D"; mkdir -p "$D"
unset TUNNEL_ID
export TUNNEL_HOST=vpn.example.com PANEL_HOST=panel.vpn.example.com TUNNEL_NAME=filter3xui XHTTP_PORT=13088 PANEL_PORT=2053
if cf_setup_all >/dev/null 2>&1; then ok "cf_setup_all completes the Cloudflare journey"; else bad "cf_setup_all completes the Cloudflare journey"; fi
[ "${TUNNEL_ID:-}" = "tun-1" ] && ok "cf_setup_all records the tunnel id" || bad "cf_setup_all records the tunnel id (got [${TUNNEL_ID:-}])"
[ "$(stat -c %a "$D/tunnel-token.env" 2>/dev/null)" = "600" ] && ok "cf_setup_all stores the run token mode 600" || bad "cf_setup_all stores the run token mode 600"
CF_API_TOKEN="bad-token"
if cf_validate_token >/dev/null 2>&1; then bad "cf_validate_token must fail on a bad token"; else ok "cf_validate_token fails on a bad token"; fi
CF_API_TOKEN="test-token"
# 14c. The panel-port correction re-applies the ingress with the corrected
# port (v0.2.2): the DB says :2020 while :2010 was requested.
if cf_set_ingress acc-1 tun-1 vpn.example.com 13088 panel.vpn.example.com 2020 \
  && grep -q '"service": "http://127.0.0.1:2020"' /tmp/f3x-cf-requests.log; then
  ok "ingress re-apply carries the corrected panel port"
else
  bad "ingress re-apply carries the corrected panel port"
fi
kill $CF_STUB_PID 2>/dev/null; wait $CF_STUB_PID 2>/dev/null
unset CF_API_BASE CF_API_TOKEN TUNNEL_ID

# 15. Prompt helpers: hidden input keeps presets, ports validate, token cleaning.
unset HIDDEN_TEST
ask_hidden HIDDEN_TEST "prompt" </dev/null
[ -z "${HIDDEN_TEST:-}" ] && ok "ask_hidden stays empty on non-TTY" || bad "ask_hidden stays empty on non-TTY"
HIDDEN_TEST="preset-value"
ask_hidden HIDDEN_TEST "prompt" </dev/null
[ "$HIDDEN_TEST" = "preset-value" ] && ok "ask_hidden keeps a preset value" || bad "ask_hidden keeps a preset value"
unset PORT_TEST
ask_port PORT_TEST "Port" "2053" </dev/null
[ "${PORT_TEST:-}" = "2053" ] && ok "ask_port uses the default on non-TTY" || bad "ask_port uses the default on non-TTY"
PORT_TEST="notaport"
if ask_port PORT_TEST "Port" "2053" </dev/null 2>/dev/null; then bad "ask_port must reject a non-numeric port"; else ok "ask_port rejects a non-numeric port"; fi
PORT_TEST="70000"
if ask_port PORT_TEST "Port" "2053" </dev/null 2>/dev/null; then bad "ask_port must reject an out-of-range port"; else ok "ask_port rejects an out-of-range port"; fi
[ "$(clean_token 'cloudflared tunnel run --token ABC.DEF.GHI')" = "ABC.DEF.GHI" ] && ok "clean_token strips a pasted dashboard command" || bad "clean_token strips a pasted dashboard command"
[ "$(clean_token 'ABC.DEF.GHI')" = "ABC.DEF.GHI" ] && ok "clean_token keeps a bare token" || bad "clean_token keeps a bare token"

# 16. No personal values anywhere in the deliverable files (the test file
# itself is excluded: it holds the patterns). The checks are generic on
# purpose — they catch the user's real domain, account, servers and IPs
# without naming any of them in this repo: no .loc.cc or .ir hostname, no
# gmail, no public IPv4 address (only the localhost 127.0.0.1 the
# installer itself uses), no numbered-server reference, no old tunnel
# name. For workers.dev the pattern is a CONCRETE label before it
# ([A-Za-z0-9_-]+\.workers\.dev): v0.4.0 builds no Worker URLs at
# all, but the migration note legitimately mentions the bare platform
# string, and docs may use a variable (\${subdomain}.workers.dev) or a
# placeholder (<name>.<subdomain>.workers.dev) — those must pass, while
# only a real leaked subdomain (a literal label directly before
# .workers.dev) fails.
PERSONAL_HITS=$(grep -rInE '\.loc\.cc|[A-Za-z0-9-]+\.ir([^A-Za-z0-9]|$)|gmail|[A-Za-z0-9_-]+\.workers\.dev|server [123]\b|xhttp-tunnel' install.sh sub_rewrite.py README.md README-fa.md docs/ CHANGELOG.md 2>/dev/null || true)
OTHER_IPS=$(grep -rEoh '[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+' install.sh README.md README-fa.md docs/ CHANGELOG.md 2>/dev/null | grep -v '^127\.0\.0\.1$' | sort -u || true)
if [ -n "$PERSONAL_HITS" ] || [ -n "$OTHER_IPS" ]; then
  bad "personal values found in the repo: ${PERSONAL_HITS:-} ${OTHER_IPS:-}"
else
  ok "no personal values in the repo"
fi
# The refined workers.dev pattern still catches a concrete leaked
# subdomain (fake label, clearly a test value) and still allows the
# legitimate variable and placeholder forms the installer uses.
if printf 'https://example-sub.workers.dev\n' | grep -qE '[A-Za-z0-9_-]+\.workers\.dev'; then
  ok "workers.dev pattern catches a concrete leaked subdomain"
else
  bad "workers.dev pattern must catch a concrete leaked subdomain"
fi
if printf 'https://${worker}.${subdomain}.workers.dev\nhttps://<name>.<subdomain>.workers.dev\nthe workers.dev host\n' | grep -qE '[A-Za-z0-9_-]+\.workers\.dev'; then
  bad "workers.dev pattern must allow variable/placeholder/bare forms"
else
  ok "workers.dev pattern allows variable/placeholder/bare forms"
fi

# 17. Panel port in the 3x-ui DB: read plain and JSON shapes, missing key.
export XUI_DB=/tmp/f3x-panel.db
rm -f "$XUI_DB"
python3 -c 'import sqlite3; db=sqlite3.connect("/tmp/f3x-panel.db"); db.execute("CREATE TABLE settings(key TEXT PRIMARY KEY, value TEXT)"); db.execute("INSERT INTO settings VALUES(?,?)", ("webPort","2020")); db.commit()'
[ "$(db_panel_port)" = "2020" ] && ok "db_panel_port reads plain value" || bad "db_panel_port reads plain value (got [$(db_panel_port)])"
python3 -c 'import sqlite3; db=sqlite3.connect("/tmp/f3x-panel.db"); db.execute("UPDATE settings SET value=? WHERE key=?", ("\"2021\"", "webPort")); db.commit()'
[ "$(db_panel_port)" = "2021" ] && ok "db_panel_port reads JSON-string value" || bad "db_panel_port reads JSON-string value (got [$(db_panel_port)])"
python3 -c 'import sqlite3; db=sqlite3.connect("/tmp/f3x-panel.db"); db.execute("UPDATE settings SET value=? WHERE key=?", ("2022", "webPort")); db.commit()'
[ "$(db_panel_port)" = "2022" ] && ok "db_panel_port reads JSON-number value" || bad "db_panel_port reads JSON-number value (got [$(db_panel_port)])"
python3 -c 'import sqlite3; db=sqlite3.connect("/tmp/f3x-panel.db"); db.execute("DELETE FROM settings WHERE key=\"webPort\""); db.commit()'
[ -z "$(db_panel_port)" ] && ok "db_panel_port is empty without the key" || bad "db_panel_port is empty without the key"
rm -f "$XUI_DB"
[ -z "$(db_panel_port)" ] && ok "db_panel_port is empty without a DB" || bad "db_panel_port is empty without a DB"
unset XUI_DB

# 18. Pre-existing 3x-ui detection prints the real panel + sub ports.
export XUI_DB=/tmp/f3x-panel.db
rm -f "$XUI_DB"
python3 -c 'import sqlite3; db=sqlite3.connect("/tmp/f3x-panel.db"); db.execute("CREATE TABLE settings(key TEXT PRIMARY KEY, value TEXT)"); db.execute("INSERT INTO settings VALUES(?,?)", ("webPort","2020")); db.execute("INSERT INTO settings VALUES(?,?)", ("subPort","2096")); db.commit()'
detect_existing_xui > /tmp/f3x-detect.out
OUT=$(cat /tmp/f3x-detect.out)
if [ "$EXISTING_PANEL_PORT" = "2020" ] && [ "$EXISTING_SUB_PORT" = "2096" ] \
  && case "$OUT" in *'existing 3x-ui found: panel on :2020, subscription on :2096'*) true ;; *) false ;; esac; then
  ok "detect_existing_xui reports the real panel + sub ports"
else
  bad "detect_existing_xui reports the real panel + sub ports (got [$OUT] panel=[$EXISTING_PANEL_PORT] sub=[$EXISTING_SUB_PORT])"
fi
rm -f "$XUI_DB"
detect_existing_xui > /tmp/f3x-detect.out
OUT=$(cat /tmp/f3x-detect.out)
if [ -z "$EXISTING_PANEL_PORT" ] && [ -z "$EXISTING_SUB_PORT" ] && [ -z "$OUT" ]; then
  ok "detect_existing_xui is silent without a 3x-ui"
else
  bad "detect_existing_xui is silent without a 3x-ui (got [$OUT])"
fi
unset XUI_DB

# 19. effective_panel_port: the DB webPort wins, otherwise the request.
export XUI_DB=/tmp/f3x-panel.db
rm -f "$XUI_DB"
python3 -c 'import sqlite3; db=sqlite3.connect("/tmp/f3x-panel.db"); db.execute("CREATE TABLE settings(key TEXT PRIMARY KEY, value TEXT)"); db.execute("INSERT INTO settings VALUES(?,?)", ("webPort","2020")); db.commit()'
[ "$(effective_panel_port 2010)" = "2020" ] && ok "effective_panel_port uses the DB port over the requested one" || bad "effective_panel_port uses the DB port over the requested one (got [$(effective_panel_port 2010)])"
python3 -c 'import sqlite3; db=sqlite3.connect("/tmp/f3x-panel.db"); db.execute("UPDATE settings SET value=? WHERE key=?", ("notaport", "webPort")); db.commit()'
[ "$(effective_panel_port 2010)" = "2010" ] && ok "effective_panel_port falls back on a bad DB value" || bad "effective_panel_port falls back on a bad DB value (got [$(effective_panel_port 2010)])"
python3 -c 'import sqlite3; db=sqlite3.connect("/tmp/f3x-panel.db"); db.execute("UPDATE settings SET value=? WHERE key=?", ("70000", "webPort")); db.commit()'
[ "$(effective_panel_port 2010)" = "2010" ] && ok "effective_panel_port falls back on an out-of-range DB value" || bad "effective_panel_port falls back on an out-of-range DB value (got [$(effective_panel_port 2010)])"
python3 -c 'import sqlite3; db=sqlite3.connect("/tmp/f3x-panel.db"); db.execute("DELETE FROM settings WHERE key=\"webPort\""); db.commit()'
[ "$(effective_panel_port 2010)" = "2010" ] && ok "effective_panel_port falls back without a DB value" || bad "effective_panel_port falls back without a DB value (got [$(effective_panel_port 2010)])"
rm -f "$XUI_DB"
[ "$(effective_panel_port 2010)" = "2010" ] && ok "effective_panel_port falls back without a DB" || bad "effective_panel_port falls back without a DB (got [$(effective_panel_port 2010)])"
unset XUI_DB

# 20. The filter3xui command is self-installed BEFORE the panel is waited
# on (v0.2.2): a later abort still leaves `filter3xui status` usable.
# (v0.4.1: the wait is inside start_xui, called in step 5.)
SELF_LINE=$(grep -n 'cp "\$src" /usr/local/bin/filter3xui' install.sh | head -1 | cut -d: -f1)
SELF_COUNT=$(grep -c 'cp "\$src" /usr/local/bin/filter3xui' install.sh)
WAIT_LINE=$(grep -n 'start_xui || return 1' install.sh | head -1 | cut -d: -f1)
if [ "$SELF_COUNT" = "1" ] && [ -n "$SELF_LINE" ] && [ -n "$WAIT_LINE" ] && [ "$SELF_LINE" -lt "$WAIT_LINE" ]; then
  ok "filter3xui command is installed before the panel is waited on (start_xui)"
else
  bad "filter3xui command is installed before the panel is waited on (start_xui) (self=$SELF_LINE count=$SELF_COUNT wait=$WAIT_LINE)"
fi

# 21. Port checks exempt x-ui's own ports (v0.2.3): a port held by the
# x-ui process is ours, not a clash; a port held by anything else still
# stops the install with the owner named. A fake `ss` prints canned
# listeners; the real `ss` is restored afterwards.
FAKE_SS_FILE=/tmp/f3x-ss-listeners
ss() { cat "$FAKE_SS_FILE" 2>/dev/null || true; }
export EXISTING_PANEL_PORT=2020 EXISTING_SUB_PORT=2097
cat > "$FAKE_SS_FILE" <<'SHEOF'
LISTEN 0 65535 [::]:2020 [::]:* users:(("x-ui",pid=1215627,fd=10))
LISTEN 0 65535 127.0.0.1:2095 0.0.0.0:* users:(("sui",pid=131496,fd=10))
LISTEN 0 65535 *:2097 *:* users:(("x-ui",pid=1213406,fd=11))
SHEOF
if port_held_by_xui 2020; then ok "port held by x-ui itself is ours (panel)"; else bad "port held by x-ui itself is ours (panel)"; fi
if port_held_by_xui 2097; then ok "port held by x-ui itself is ours (sub)"; else bad "port held by x-ui itself is ours (sub)"; fi
if port_held_by_xui 2095; then bad "port held by another process is not ours"; else ok "port held by another process is not ours"; fi
if require_port_free_or_xui 2020 "3x-ui panel" 2>/dev/null; then ok "panel port held by x-ui passes the check"; else bad "panel port held by x-ui passes the check"; fi
if require_port_free_or_xui 2095 "3x-ui panel" 2>/tmp/f3x-err.out; then
  bad "panel port held by another process must fail"
else
  ERR_OUT=$(cat /tmp/f3x-err.out)
  case "$ERR_OUT" in *'already in use'*'sui'*) ok "panel port held by another process fails naming the owner" ;; *) bad "panel port held by another process fails naming the owner (got [$ERR_OUT])" ;; esac
fi
if require_port_free 2020 "XHTTP inbound" 2>/dev/null; then bad "strict require_port_free must still reject an x-ui-held port"; else ok "strict require_port_free still rejects an x-ui-held port"; fi
# The subscription-port keep logic: x-ui's own sub port is kept, not bumped.
SUB_PORT=2097
if [ -n "$SUB_PORT" ] && { port_free "$SUB_PORT" || port_held_by_xui "$SUB_PORT"; }; then
  ok "subscription port held by x-ui is kept, not bumped"
else
  bad "subscription port held by x-ui is kept, not bumped"
fi
# ... and a sub port held by another process is NOT kept.
cat > "$FAKE_SS_FILE" <<'SHEOF'
LISTEN 0 65535 *:2097 *:* users:(("sui",pid=131496,fd=11))
SHEOF
if port_held_by_xui 2097; then bad "sub port held by another process is not ours"; else ok "sub port held by another process is not ours"; fi
if [ -n "$SUB_PORT" ] && { port_free "$SUB_PORT" || port_held_by_xui "$SUB_PORT"; }; then
  bad "subscription port held by another process must not be kept"
else
  ok "subscription port held by another process is not kept"
fi
# DB fallback: a listener with no identifiable process is ours only when
# the port is one of the existing install's panel/sub ports.
cat > "$FAKE_SS_FILE" <<'SHEOF'
LISTEN 0 65535 [::]:2020 [::]:*
SHEOF
if port_held_by_xui 2020; then ok "unidentifiable listener on a DB port is ours"; else bad "unidentifiable listener on a DB port is ours"; fi
unset EXISTING_PANEL_PORT EXISTING_SUB_PORT
if port_held_by_xui 2020; then bad "unidentifiable listener is not ours without a DB port"; else ok "unidentifiable listener is not ours without a DB port"; fi
export EXISTING_PANEL_PORT=2020 EXISTING_SUB_PORT=2097
cat > "$FAKE_SS_FILE" <<'SHEOF'
LISTEN 0 65535 [::]:2020 [::]:* users:(("sui",pid=131496,fd=10))
SHEOF
if port_held_by_xui 2020; then bad "identifiable other process wins over the DB port"; else ok "identifiable other process wins over the DB port"; fi
unset -f ss
unset EXISTING_PANEL_PORT EXISTING_SUB_PORT SUB_PORT
# The "press Enter" hint must not appear when no prompt follows:
# detect_existing_xui only reports the ports; the hint lives where the
# prompt really happens.
export XUI_DB=/tmp/f3x-panel.db
rm -f "$XUI_DB"
python3 -c 'import sqlite3; db=sqlite3.connect("/tmp/f3x-panel.db"); db.execute("CREATE TABLE settings(key TEXT PRIMARY KEY, value TEXT)"); db.execute("INSERT INTO settings VALUES(?,?)", ("webPort","2020")); db.execute("INSERT INTO settings VALUES(?,?)", ("subPort","2096")); db.commit()'
detect_existing_xui > /tmp/f3x-detect2.out
OUT=$(cat /tmp/f3x-detect2.out)
if case "$OUT" in *'press Enter'*) false ;; *) true ;; esac; then
  ok "detect_existing_xui does not promise a prompt it never shows"
else
  bad "detect_existing_xui does not promise a prompt it never shows (got [$OUT])"
fi
rm -f "$XUI_DB"
unset XUI_DB
# A preset port means ask_port never prompts (so the hint must be conditional).
PORT_TEST="2020"
ask_port PORT_TEST "Port" "2053" </dev/null
[ "${PORT_TEST:-}" = "2020" ] && ok "ask_port keeps a valid preset without prompting" || bad "ask_port keeps a valid preset without prompting (got [${PORT_TEST:-}])"
unset PORT_TEST

# 22. Panel scheme detection (v0.2.3): an HTTPS-only panel (pre-existing
# install with SSL) must be detected and used for every panel call.
# An HTTPS stub panel (self-signed cert) + the plain-HTTP stub.
openssl req -x509 -newkey rsa:2048 -keyout /tmp/f3x-key.pem -out /tmp/f3x-cert.pem -days 1 -nodes -subj "/CN=127.0.0.1" >/dev/null 2>&1
cat > /tmp/f3x-stub-https.py <<'PYEOF'
import json, ssl
from http.server import BaseHTTPRequestHandler, HTTPServer
class H(BaseHTTPRequestHandler):
    def _json(self, code, obj):
        self.send_response(code)
        self.send_header('Content-Type', 'application/json')
        self.end_headers()
        self.wfile.write(json.dumps(obj).encode())
    def do_GET(self):
        if self.path.endswith('/csrf-token'):
            token = 'POSTLOGIN' if 'session=AUTH' in self.headers.get('Cookie', '') else 'PRELOGIN'
            self.send_response(200)
            self.send_header('Content-Type', 'application/json')
            if 'session=AUTH' not in self.headers.get('Cookie', ''):
                self.send_header('Set-Cookie', 'session=FAKESESSION; Path=/')
            self.end_headers()
            self.wfile.write(('{"success":true,"msg":"","obj":"%s"}' % token).encode())
        elif self.path.endswith('/panel/api/inbounds/list'):
            if 'session=AUTH' in self.headers.get('Cookie', ''):
                self._json(200, {"success": True, "msg": "", "obj": []})
            else:
                self.send_response(401); self.end_headers()
        else:
            self.send_response(404); self.end_headers()
    def do_POST(self):
        ln = int(self.headers.get('Content-Length', '0'))
        raw = self.rfile.read(ln)
        if self.path.endswith('/login'):
            ok = (self.headers.get('Content-Type', '').startswith('application/json')
                  and self.headers.get('X-CSRF-Token') == 'PRELOGIN')
            try:
                d = json.loads(raw)
                ok = ok and d.get('username') == 'admin' and d.get('password') == 's3cret!' and d.get('twoFactorCode') == ''
            except Exception:
                ok = False
            if ok:
                self.send_response(200)
                self.send_header('Content-Type', 'application/json')
                self.send_header('Set-Cookie', 'session=AUTH; Path=/')
                self.end_headers()
                self.wfile.write(b'{"success":true,"msg":"","obj":null}')
            else:
                self._json(400, {"success": False, "msg": "bad login", "obj": None})
        elif self.path.endswith('/panel/api/inbounds/add'):
            if (self.headers.get('X-CSRF-Token') == 'POSTLOGIN'
                    and 'session=AUTH' in self.headers.get('Cookie', '')):
                self._json(200, {"success": True, "msg": "", "obj": {"id": 1}})
            else:
                self.send_response(403); self.end_headers()
        else:
            self.send_response(404); self.end_headers()
    def log_message(self, *a):
        pass
ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
ctx.load_cert_chain('/tmp/f3x-cert.pem', '/tmp/f3x-key.pem')
srv = HTTPServer(('127.0.0.1', 18095), H)
srv.socket = ctx.wrap_socket(srv.socket, server_side=True)
srv.serve_forever()
PYEOF
mkdir -p /tmp/f3x-panel-https
D=/tmp/f3x-panel-https
python3 /tmp/f3x-stub-https.py >/dev/null 2>&1 &
HTTPS_PID=$!
python3 /tmp/f3x-stub.py >/dev/null 2>&1 &
STUB2_PID=$!
sleep 1
# panel_scheme: https-only stub -> https, plain stub -> http, dead port -> fail.
[ "$(panel_scheme 18095)" = "https" ] && ok "panel_scheme detects an HTTPS-only panel" || bad "panel_scheme detects an HTTPS-only panel (got [$(panel_scheme 18095)])"
[ "$(panel_scheme 18097)" = "http" ] && ok "panel_scheme detects a plain HTTP panel" || bad "panel_scheme detects a plain HTTP panel (got [$(panel_scheme 18097)])"
if panel_scheme 18094 >/dev/null 2>&1; then bad "panel_scheme must fail when nothing answers"; else ok "panel_scheme fails when nothing answers"; fi
# wait_panel sets PANEL_SCHEME from the probe.
PANEL_SCHEME=""
if wait_panel 18095 3 && [ "${PANEL_SCHEME:-}" = "https" ]; then ok "wait_panel sets PANEL_SCHEME=https on an HTTPS-only panel"; else bad "wait_panel sets PANEL_SCHEME=https on an HTTPS-only panel (PANEL_SCHEME=[${PANEL_SCHEME:-}])"; fi
PANEL_SCHEME=""
if wait_panel 18097 3 && [ "${PANEL_SCHEME:-}" = "http" ]; then ok "wait_panel sets PANEL_SCHEME=http on a plain panel"; else bad "wait_panel sets PANEL_SCHEME=http on a plain panel (PANEL_SCHEME=[${PANEL_SCHEME:-}])"; fi
if wait_panel 18094 2; then bad "wait_panel must fail when nothing answers"; else ok "wait_panel fails when nothing answers"; fi
# panel_detect + API calls work against the HTTPS-only stub (proves every
# panel call uses the detected scheme, not plain http).
printf 'XUI_USERNAME=admin\nXUI_PASSWORD=s3cret!\nXUI_PANEL_PORT=18095\nXUI_WEB_BASE_PATH=testbase\n' > /tmp/f3x-result-https.env
export XUI_RESULT=/tmp/f3x-result-https.env
export PANEL_PORT=18095 PANEL_USER=admin PANEL_PASS='s3cret!'
PANEL_SCHEME=""
D=/tmp/f3x-panel-https
if panel_detect; then ok "panel_detect logs in to an HTTPS-only panel"; else bad "panel_detect logs in to an HTTPS-only panel"; fi
echo '{}' > /tmp/f3x-add-https.json
RESP=$(panel_api_post "add" /tmp/f3x-add-https.json)
case "$RESP" in *'"success":true'*|*'"success": true'*) ok "panel api post works over https" ;; *) bad "panel api post works over https (got $RESP)" ;; esac
unset XUI_RESULT
kill $HTTPS_PID $STUB2_PID 2>/dev/null; wait $HTTPS_PID $STUB2_PID 2>/dev/null
unset PANEL_PORT PANEL_USER PANEL_PASS PANEL_SCHEME
# panel_url builds the URL from the detected scheme.
export PANEL_PORT=2020 PANEL_SCHEME=https
[ "$(panel_url "/x")" = "https://127.0.0.1:2020/x" ] && ok "panel_url uses https when detected" || bad "panel_url uses https when detected (got [$(panel_url "/x")])"
unset PANEL_SCHEME
[ "$(panel_url "/x")" = "http://127.0.0.1:2020/x" ] && ok "panel_url defaults to http" || bad "panel_url defaults to http (got [$(panel_url "/x")])"
unset PANEL_PORT
# Ingress JSON: https panel rule carries noTLSVerify; http default unchanged.
if build_tunnel_config_json vpn.example.com 13088 panel.vpn.example.com 2020 https > /tmp/f3x-ingress-https.json \
  && python3 -c '
import json
d = json.load(open("/tmp/f3x-ingress-https.json"))
ing = d["config"]["ingress"]
assert len(ing) == 3, ing
assert ing[0] == {"hostname": "vpn.example.com", "service": "http://127.0.0.1:13088"}, ing[0]
assert ing[1] == {"hostname": "panel.vpn.example.com", "service": "https://127.0.0.1:2020", "originRequest": {"noTLSVerify": True}}, ing[1]
assert ing[2] == {"service": "http_status:404"}, ing[2]
'; then ok "ingress JSON uses https + noTLSVerify for an HTTPS-only panel"; else bad "ingress JSON uses https + noTLSVerify for an HTTPS-only panel"; fi
if build_tunnel_config_json vpn.example.com 13088 panel.vpn.example.com 2053 > /tmp/f3x-ingress-http.json \
  && python3 -c '
import json
d = json.load(open("/tmp/f3x-ingress-http.json"))
ing = d["config"]["ingress"]
assert ing[1] == {"hostname": "panel.vpn.example.com", "service": "http://127.0.0.1:2053"}, ing[1]
'; then ok "ingress JSON stays plain http by default"; else bad "ingress JSON stays plain http by default"; fi

# 23. BUG 1 (v0.2.4): the post-install ingress re-PUT must still carry
# the API token, and the FIRST ingress PUT must already use the panel
# scheme detected from the running panel. Restart both stubs fresh.
rm -f /tmp/f3x-cf-requests.log
python3 /tmp/f3x-cf-stub.py >/dev/null 2>&1 &
CF_STUB_PID=$!
python3 /tmp/f3x-stub-https.py >/dev/null 2>&1 &
HTTPS_PID=$!
sleep 1
export CF_API_BASE="http://127.0.0.1:18096/client/v4" CF_API_TOKEN="test-token"
# 23a. early_panel_scheme: an HTTPS-only panel already running is
# detected before the Cloudflare setup, and the first ingress PUT uses it.
export EXISTING_PANEL_PORT=18095 PANEL_PORT=18095 PANEL_SCHEME=""
early_panel_scheme
[ "${PANEL_SCHEME:-}" = "https" ] && ok "early_panel_scheme detects https from the running panel" || bad "early_panel_scheme detects https from the running panel (got [${PANEL_SCHEME:-}])"
# No existing panel: the scheme stays unset (fresh install defaults to http).
export EXISTING_PANEL_PORT="" PANEL_SCHEME=""
early_panel_scheme
[ -z "${PANEL_SCHEME:-}" ] && ok "early_panel_scheme is a no-op without an existing panel" || bad "early_panel_scheme is a no-op without an existing panel (got [${PANEL_SCHEME:-}])"
# A scheme already known (e.g. from state) is not re-probed.
export EXISTING_PANEL_PORT=18095 PANEL_SCHEME="http"
early_panel_scheme
[ "${PANEL_SCHEME:-}" = "http" ] && ok "early_panel_scheme keeps an already-known scheme" || bad "early_panel_scheme keeps an already-known scheme (got [${PANEL_SCHEME:-}])"
# 23b. cf_setup_all with PANEL_SCHEME=https: the FIRST configurations PUT
# already carries https + noTLSVerify for the panel rule.
export PANEL_SCHEME="https"
D=/tmp/f3x-cf-23; rm -rf "$D"; mkdir -p "$D"
unset TUNNEL_ID
export TUNNEL_HOST=vpn.example.com PANEL_HOST=panel.vpn.example.com TUNNEL_NAME=filter3xui XHTTP_PORT=13088 PANEL_PORT=18095
if cf_setup_all >/dev/null 2>&1; then ok "cf_setup_all completes with an https panel"; else bad "cf_setup_all completes with an https panel"; fi
if grep -q 'PUT /client/v4/accounts/acc-1/cfd_tunnel/tun-1/configurations auth=\[Bearer test-token\]' /tmp/f3x-cf-requests.log \
  && grep -q '"service": "https://127.0.0.1:18095"' /tmp/f3x-cf-requests.log \
  && grep -q '"noTLSVerify": true' /tmp/f3x-cf-requests.log; then
  ok "first ingress PUT already uses https + noTLSVerify for the panel"
else
  bad "first ingress PUT already uses https + noTLSVerify for the panel"
fi
# 23c. The post-install re-PUT (same call, after the setup phase) still
# succeeds with the token in scope: the stub rejects any PUT without a
# valid Bearer token, exactly like the live "Missing X-Auth-Key..."
# failure. Two configurations PUTs with auth must be in the log.
if cf_set_ingress acc-1 tun-1 vpn.example.com 13088 panel.vpn.example.com 18095 https; then
  ok "ingress re-PUT succeeds after the setup phase"
else
  bad "ingress re-PUT succeeds after the setup phase"
fi
PUT_COUNT=$(grep -c 'PUT /client/v4/accounts/acc-1/cfd_tunnel/tun-1/configurations auth=\[Bearer test-token\]' /tmp/f3x-cf-requests.log)
[ "$PUT_COUNT" = "2" ] && ok "both ingress PUTs carried the Bearer token" || bad "both ingress PUTs carried the Bearer token (got $PUT_COUNT)"
# 23d. Structural: the token is unset exactly once, AFTER the last
# ingress re-PUT in cmd_install — never between the setup and the re-PUT.
UNSET_COUNT=$(grep -c 'unset CF_API_TOKEN' install.sh)
UNSET_LINE=$(grep -n 'unset CF_API_TOKEN' install.sh | head -1 | cut -d: -f1)
REPUT_LINE=$(grep -n 'cf_set_ingress' install.sh | tail -1 | cut -d: -f1)
if [ "$UNSET_COUNT" = "1" ] && [ -n "$UNSET_LINE" ] && [ -n "$REPUT_LINE" ] && [ "$UNSET_LINE" -gt "$REPUT_LINE" ]; then
  ok "CF_API_TOKEN is unset once, after the last ingress re-PUT"
else
  bad "CF_API_TOKEN is unset once, after the last ingress re-PUT (count=$UNSET_COUNT unset=$UNSET_LINE reput=$REPUT_LINE)"
fi
# 23e. With no scheme detected, the first ingress PUT stays plain http.
export PANEL_SCHEME=""
kill $CF_STUB_PID 2>/dev/null; wait $CF_STUB_PID 2>/dev/null
rm -f /tmp/f3x-cf-requests.log
python3 /tmp/f3x-cf-stub.py >/dev/null 2>&1 &
CF2_PID=$!
sleep 1
D=/tmp/f3x-cf-23e; rm -rf "$D"; mkdir -p "$D"
unset TUNNEL_ID
if cf_setup_all >/dev/null 2>&1 \
  && grep -q '"service": "http://127.0.0.1:18095"' /tmp/f3x-cf-requests.log; then
  ok "first ingress PUT stays plain http without a detected scheme"
else
  bad "first ingress PUT stays plain http without a detected scheme"
fi
kill $CF2_PID $HTTPS_PID 2>/dev/null; wait $CF2_PID $HTTPS_PID 2>/dev/null
unset CF_API_BASE CF_API_TOKEN TUNNEL_ID PANEL_SCHEME EXISTING_PANEL_PORT

# 24. BUG 2 (v0.2.4): a pre-existing install with no install-result.env.
# The username comes from the DB users table, a fresh password is
# generated and set, and the file is written (mode 600) — then the
# panel API login works with those credentials.
export XUI_DB=/tmp/f3x-nofile.db
rm -f "$XUI_DB"
python3 -c 'import sqlite3; db=sqlite3.connect("/tmp/f3x-nofile.db"); db.execute("CREATE TABLE settings(key TEXT PRIMARY KEY, value TEXT)"); db.execute("INSERT INTO settings VALUES(?,?)", ("webPort","2020")); db.execute("INSERT INTO settings VALUES(?,?)", ("webBasePath","/RoIzEiZWm30dSgvKY2/")); db.execute("CREATE TABLE users(id INTEGER PRIMARY KEY, username TEXT, password TEXT, login_epoch INTEGER)"); db.execute("INSERT INTO users VALUES(?,?,?,?)", (1, "paneladmin", "old-bcrypt-hash", 0)); db.commit()'
[ "$(db_panel_user)" = "paneladmin" ] && ok "db_panel_user reads the first user from the DB" || bad "db_panel_user reads the first user from the DB (got [$(db_panel_user)])"
[ "$(db_panel_base_path)" = "/RoIzEiZWm30dSgvKY2/" ] && ok "db_panel_base_path reads the base path from the DB" || bad "db_panel_base_path reads the base path from the DB (got [$(db_panel_base_path)])"
rm -f /tmp/f3x-fake-xui.args /tmp/f3x-nofile-result.env
export XUI_BIN=/tmp/f3x-fake-xui XUI_RESULT=/tmp/f3x-nofile-result.env PANEL_PORT=2020
OUT=$(reset_panel_credentials 2>&1); RESET_RC=$?
GEN_PASS=$(grep -o 'setting -username paneladmin -password [A-Za-z0-9]*' /tmp/f3x-fake-xui.args 2>/dev/null | awk '{print $NF}')
if [ "$RESET_RC" -eq 0 ] && [ "${#GEN_PASS}" = "16" ] \
  && [ "$(stat -c %a /tmp/f3x-nofile-result.env 2>/dev/null)" = "600" ] \
  && ! printf '%s' "$OUT" | grep -q "$GEN_PASS"; then
  ok "missing result file: password generated, set via x-ui, file mode 600, password never printed"
else
  bad "missing result file: password generated, set via x-ui, file mode 600, password never printed (rc=$RESET_RC pass=[$GEN_PASS] OUT=[$OUT])"
fi
# The file sources back to the same credentials the installer reads.
FILE_CREDS=$(XUI_RESULT=/tmp/f3x-nofile-result.env panel_creds)
FILE_BASE=$(XUI_RESULT=/tmp/f3x-nofile-result.env panel_base_path)
if [ "$FILE_CREDS" = "$(printf 'paneladmin\t%s' "$GEN_PASS")" ] && [ "$FILE_BASE" = "RoIzEiZWm30dSgvKY2" ]; then
  ok "generated result file reads back as panel creds + base path"
else
  bad "generated result file reads back as panel creds + base path (creds=[$FILE_CREDS] base=[$FILE_BASE])"
fi
# End-to-end: the generated credentials log in to a stub panel and the
# add call succeeds. The stub reads the expected password from a file
# (so the generated one can be used) and 404s on any '//' path.
cat > /tmp/f3x-stub93.py <<'PYEOF'
import json
from http.server import BaseHTTPRequestHandler, HTTPServer
class H(BaseHTTPRequestHandler):
    def _json(self, code, obj):
        self.send_response(code)
        self.send_header('Content-Type', 'application/json')
        self.end_headers()
        self.wfile.write(json.dumps(obj).encode())
    def _log(self):
        with open('/tmp/f3x-stub93-paths.log', 'a') as f:
            f.write('%s %s\n' % (self.command, self.path))
    def do_GET(self):
        self._log()
        if '//' in self.path:
            self.send_response(404); self.end_headers(); return
        if self.path.endswith('/csrf-token'):
            token = 'POSTLOGIN' if 'session=AUTH' in self.headers.get('Cookie', '') else 'PRELOGIN'
            self.send_response(200)
            self.send_header('Content-Type', 'application/json')
            if 'session=AUTH' not in self.headers.get('Cookie', ''):
                self.send_header('Set-Cookie', 'session=FAKESESSION; Path=/')
            self.end_headers()
            self.wfile.write(('{"success":true,"msg":"","obj":"%s"}' % token).encode())
        elif self.path.endswith('/panel/api/inbounds/list'):
            if 'session=AUTH' in self.headers.get('Cookie', ''):
                self._json(200, {"success": True, "msg": "", "obj": []})
            else:
                self.send_response(401); self.end_headers()
        else:
            self.send_response(404); self.end_headers()
    def do_POST(self):
        self._log()
        if '//' in self.path:
            self.send_response(404); self.end_headers(); return
        ln = int(self.headers.get('Content-Length', '0'))
        raw = self.rfile.read(ln)
        if self.path.endswith('/login'):
            try:
                expect = open('/tmp/f3x-expect-pass.txt').read().strip()
            except Exception:
                expect = ''
            ok = (self.headers.get('Content-Type', '').startswith('application/json')
                  and self.headers.get('X-CSRF-Token') == 'PRELOGIN')
            try:
                d = json.loads(raw)
                ok = ok and d.get('username') == 'paneladmin' and d.get('password') == expect and d.get('twoFactorCode') == ''
            except Exception:
                ok = False
            if ok:
                self.send_response(200)
                self.send_header('Content-Type', 'application/json')
                self.send_header('Set-Cookie', 'session=AUTH; Path=/')
                self.end_headers()
                self.wfile.write(b'{"success":true,"msg":"","obj":null}')
            else:
                self._json(400, {"success": False, "msg": "bad login", "obj": None})
        elif self.path.endswith('/panel/api/inbounds/add'):
            if (self.headers.get('X-CSRF-Token') == 'POSTLOGIN'
                    and 'session=AUTH' in self.headers.get('Cookie', '')):
                self._json(200, {"success": True, "msg": "", "obj": {"id": 7}})
            else:
                self.send_response(403); self.end_headers()
        else:
            self.send_response(404); self.end_headers()
    def log_message(self, *a):
        pass
HTTPServer(('127.0.0.1', 18093), H).serve_forever()
PYEOF
rm -f /tmp/f3x-stub93-paths.log
printf '%s' "$GEN_PASS" > /tmp/f3x-expect-pass.txt
mkdir -p /tmp/f3x-panel-93
D=/tmp/f3x-panel-93
python3 /tmp/f3x-stub93.py >/dev/null 2>&1 &
STUB93_PID=$!
sleep 1
export PANEL_PORT=18093 PANEL_USER=paneladmin PANEL_PASS="$GEN_PASS" PANEL_SCHEME=""
if panel_detect; then ok "panel_detect logs in with the generated credentials"; else bad "panel_detect logs in with the generated credentials"; fi
echo '{}' > /tmp/f3x-add93.json
RESP=$(panel_api_post "add" /tmp/f3x-add93.json)
case "$RESP" in *'"success":true'*|*'"success": true'*) ok "panel api add works with the generated credentials" ;; *) bad "panel api add works with the generated credentials (got $RESP)" ;; esac
# An empty base path in the result file must be skipped, not requested
# as '//csrf-token': panel_detect falls through to /managepanel.
printf 'XUI_USERNAME=paneladmin\nXUI_PASSWORD=%s\nXUI_PANEL_PORT=18093\nXUI_WEB_BASE_PATH=\n' "$GEN_PASS" > /tmp/f3x-result-empty-base.env
export XUI_RESULT=/tmp/f3x-result-empty-base.env
rm -f /tmp/f3x-stub93-paths.log
if panel_detect; then ok "panel_detect works with an empty base path in the file"; else bad "panel_detect works with an empty base path in the file"; fi
if grep -q '//' /tmp/f3x-stub93-paths.log 2>/dev/null; then bad "panel_detect must never request a '//' path (got [$(cat /tmp/f3x-stub93-paths.log)])"; else ok "panel_detect never requests a '//' path"; fi
kill $STUB93_PID 2>/dev/null; wait $STUB93_PID 2>/dev/null
unset XUI_DB XUI_BIN XUI_RESULT PANEL_PORT PANEL_USER PANEL_PASS PANEL_SCHEME

# 25. The summary panel URL must never have a double slash (v0.2.4):
# with an empty base path it ends in a single '/', with a base path it
# is /<base>/. A fake systemctl stands in for the tunnel service.
systemctl() { case "$*" in *is-active*) return 0 ;; *) return 1 ;; esac; }
D=/tmp/f3x-summary; rm -rf "$D"; mkdir -p "$D"
STATE="$D/state.env"  # STATE is frozen from D at source time; move it with D.
cat > "$D/state.env" <<'SHEOF'
PANEL_HOST=panel.vpn.example.com
TUNNEL_HOST=vpn.example.com
VLESS_UUID=11111111-2222-3333-4444-555555555555
VLESS_ENC=none
XHTTP_MODE=packet-up
PANEL_PORT=2053
PANEL_SCHEME=https
SHEOF
export XUI_RESULT=/tmp/f3x-summary-result.env
printf 'XUI_USERNAME=paneladmin\nXUI_PASSWORD=somepass123\nXUI_WEB_BASE_PATH=\n' > "$XUI_RESULT"
# Tunnel down: direct URL, single trailing slash (scheme from state: the
# panel serves https, so the direct URL is https too).
SUM_OUT=$(print_summary 2>&1)
SUM_URL=$(printf '%s\n' "$SUM_OUT" | grep '^ Panel:' | awk '{print $2}')
if [ "$SUM_URL" = "https://<server-ip>:2053/" ]; then ok "summary URL has no double slash with an empty base (tunnel down)"; else bad "summary URL has no double slash with an empty base (tunnel down) (got [$SUM_URL])"; fi
# Tunnel up: https panel URL, single trailing slash.
printf 'FILTER3XUI_TUNNEL_TOKEN=tok\n' > "$D/tunnel-token.env"
SUM_OUT=$(print_summary 2>&1)
SUM_URL=$(printf '%s\n' "$SUM_OUT" | grep '^ Panel:' | awk '{print $2}')
if [ "$SUM_URL" = "https://panel.vpn.example.com/" ]; then ok "summary URL has no double slash with an empty base (tunnel up)"; else bad "summary URL has no double slash with an empty base (tunnel up) (got [$SUM_URL])"; fi
# With a base path: /<base>/, still no double slash.
printf 'XUI_USERNAME=paneladmin\nXUI_PASSWORD=somepass123\nXUI_WEB_BASE_PATH=/RoIzEiZWm30dSgvKY2/\n' > "$XUI_RESULT"
SUM_OUT=$(print_summary 2>&1)
SUM_URL=$(printf '%s\n' "$SUM_OUT" | grep '^ Panel:' | awk '{print $2}')
if [ "$SUM_URL" = "https://panel.vpn.example.com/RoIzEiZWm30dSgvKY2/" ]; then ok "summary URL is /<base>/ with a base path"; else bad "summary URL is /<base>/ with a base path (got [$SUM_URL])"; fi
unset -f systemctl
unset XUI_RESULT

# 26. XHTTP inbound reuse on a re-run (v0.2.4): the strict port check
# used to abort when the inbound already sat on 13088.
export XUI_DB=/tmp/f3x-reuse.db
rm -f "$XUI_DB"
python3 -c 'import sqlite3,json; db=sqlite3.connect("/tmp/f3x-reuse.db"); db.execute("CREATE TABLE inbounds(id INTEGER PRIMARY KEY, port INTEGER, settings TEXT, stream_settings TEXT)"); db.execute("INSERT INTO inbounds VALUES(?,?,?,?)", (7, 13088, json.dumps({"decryption":"none","clients":[{"id":"aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee","flow":"","email":"main","subId":"SubId1234567890"}]}), json.dumps({"network":"xhttp","xhttpSettings":{"mode":"packet-up","path":"aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee-vx"}}))); db.commit()'
REUSE_OUT=$(db_inbound_on_port 13088)
if [ "$REUSE_OUT" = "$(printf 'reuse\t7\taaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee\tSubId1234567890')" ]; then
  ok "db_inbound_on_port reports a reusable inbound with its uuid + subId"
else
  bad "db_inbound_on_port reports a reusable inbound with its uuid + subId (got [$REUSE_OUT])"
fi
if db_inbound_on_port 13089 >/dev/null 2>&1; then bad "db_inbound_on_port must be empty on a port with no inbound"; else ok "db_inbound_on_port is empty on a port with no inbound"; fi
# The port looks busy (xray listens on it): the reuse-aware check passes.
FAKE_SS_FILE=/tmp/f3x-ss-reuse
ss() { cat "$FAKE_SS_FILE" 2>/dev/null || true; }
printf 'LISTEN 0 65535 127.0.0.1:13088 0.0.0.0:* users:(("xray",pid=999,fd=3))\n' > "$FAKE_SS_FILE"
if require_xhttp_port 13088 2>/dev/null | grep -q 'reusing the existing XHTTP inbound on :13088'; then
  ok "require_xhttp_port passes on a busy port with a reusable inbound"
else
  bad "require_xhttp_port passes on a busy port with a reusable inbound"
fi
# A non-proven inbound on the same port is not reusable and still stops
# the install.
python3 -c 'import sqlite3,json; db=sqlite3.connect("/tmp/f3x-reuse.db"); db.execute("UPDATE inbounds SET stream_settings=? WHERE id=7", (json.dumps({"network":"xhttp","xhttpSettings":{"mode":"stream-one","path":"x-vx"}}),)); db.commit()'
REUSE_OUT=$(db_inbound_on_port 13088)
[ "$REUSE_OUT" = "$(printf 'other\t7')" ] && ok "db_inbound_on_port reports a stream-one inbound as other" || bad "db_inbound_on_port reports a stream-one inbound as other (got [$REUSE_OUT])"
if require_xhttp_port 13088 2>/tmp/f3x-reuse-err.out; then
  bad "require_xhttp_port must fail on a busy port with a foreign inbound"
else
  ERR_OUT=$(cat /tmp/f3x-reuse-err.out)
  case "$ERR_OUT" in *'different settings'*) ok "require_xhttp_port fails naming the foreign inbound" ;; *) bad "require_xhttp_port fails naming the foreign inbound (got [$ERR_OUT])" ;; esac
fi
python3 -c 'import sqlite3,json; db=sqlite3.connect("/tmp/f3x-reuse.db"); db.execute("UPDATE inbounds SET stream_settings=? WHERE id=7", (json.dumps({"network":"xhttp","xhttpSettings":{"mode":"packet-up","path":"aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee-vx"}}),)); db.commit()'
# reuse_existing_inbound adopts the stored inbound into state.
D=/tmp/f3x-reuse; rm -rf "$D"; mkdir -p "$D"
STATE="$D/state.env"  # STATE is frozen from D at source time; move it with D.
export XHTTP_PORT=13088 INBOUND_ID="" VLESS_UUID="fresh-generated-uuid" CLIENT_SUBID="fresh-subid"
if reuse_existing_inbound; then ok "reuse_existing_inbound adopts the stored inbound"; else bad "reuse_existing_inbound adopts the stored inbound"; fi
if [ "${INBOUND_ID:-}" = "7" ] && [ "${VLESS_UUID:-}" = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee" ] && [ "${CLIENT_SUBID:-}" = "SubId1234567890" ]; then
  ok "reuse_existing_inbound sets id + uuid + subId from the DB"
else
  bad "reuse_existing_inbound sets id + uuid + subId from the DB (id=[${INBOUND_ID:-}] uuid=[${VLESS_UUID:-}] sub=[${CLIENT_SUBID:-}])"
fi
if grep -qx 'INBOUND_ID=7' "$D/state.env" && grep -qx 'VLESS_UUID=aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee' "$D/state.env"; then
  ok "reuse_existing_inbound persists the adopted inbound in state"
else
  bad "reuse_existing_inbound persists the adopted inbound in state"
fi
if ! reuse_existing_inbound 2>/dev/null; then bad "reuse_existing_inbound must still succeed on a second call"; else ok "reuse_existing_inbound is idempotent"; fi
# No inbound at all: reuse returns 1.
python3 -c 'import sqlite3; db=sqlite3.connect("/tmp/f3x-reuse.db"); db.execute("DELETE FROM inbounds"); db.commit()'
if reuse_existing_inbound 2>/dev/null; then bad "reuse_existing_inbound must fail with no inbound"; else ok "reuse_existing_inbound fails with no inbound"; fi
# default_xhttp_port prefers the reusable inbound's port, else the first free.
python3 -c 'import sqlite3,json; db=sqlite3.connect("/tmp/f3x-reuse.db"); db.execute("INSERT INTO inbounds VALUES(?,?,?,?)", (7, 13088, json.dumps({"decryption":"none","clients":[{"id":"aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee","flow":"","email":"main","subId":"SubId1234567890"}]}), json.dumps({"network":"xhttp","xhttpSettings":{"mode":"packet-up","path":"aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee-vx"}}))); db.commit()'
[ "$(default_xhttp_port)" = "13088" ] && ok "default_xhttp_port prefers the reusable inbound port" || bad "default_xhttp_port prefers the reusable inbound port (got [$(default_xhttp_port)])"
python3 -c 'import sqlite3; db=sqlite3.connect("/tmp/f3x-reuse.db"); db.execute("DELETE FROM inbounds"); db.commit()'
[ "$(default_xhttp_port)" = "13089" ] && ok "default_xhttp_port falls back to the first free port" || bad "default_xhttp_port falls back to the first free port (got [$(default_xhttp_port)])"
# 27. v0.2.5: the panel login must survive a slashed base path (the live
# v0.2.4 failure: the DB value "/PJijnbqzKZJrRqKqmS/" went verbatim into
# install-result.env and panel_detect requested //base//csrf-token, which
# Go 301s and curl never followed — "tried //PJijnbqzKZJrRqKqmS/").
# 27a. write_panel_result_file strips the slashes on write.
export XUI_RESULT=/tmp/f3x-result-slashed.env
rm -f "$XUI_RESULT"
write_panel_result_file "paneladmin" "somepass123" "2020" "/RoIzEiZWm30dSgvKY2/"
if grep -qx "XUI_WEB_BASE_PATH='RoIzEiZWm30dSgvKY2'" "$XUI_RESULT"; then
  ok "write_panel_result_file strips slashes from the base path"
else
  bad "write_panel_result_file strips slashes from the base path (got [$(grep XUI_WEB_BASE_PATH "$XUI_RESULT" 2>/dev/null)])"
fi
# 27b. panel_detect with a file ALREADY written with slashes (server 2's
# current file) must still log in — no user edit needed. The stub serves
# only the real base, 404s /managepanel, and 301-redirects any '//' path
# the way Go's ServeMux does.
cat > /tmp/f3x-stub94.py <<'PYEOF'
import json, re
from http.server import BaseHTTPRequestHandler, HTTPServer
BASE = 'RoIzEiZWm30dSgvKY2'
class H(BaseHTTPRequestHandler):
    def _json(self, code, obj):
        self.send_response(code)
        self.send_header('Content-Type', 'application/json')
        self.end_headers()
        self.wfile.write(json.dumps(obj).encode())
    def _log(self):
        with open('/tmp/f3x-stub94-paths.log', 'a') as f:
            f.write('%s %s\n' % (self.command, self.path))
    def _redirect_double_slash(self):
        if '//' in self.path:
            self.send_response(301)
            self.send_header('Location', re.sub('/+', '/', self.path))
            self.end_headers()
            return True
        return False
    def do_GET(self):
        self._log()
        if self._redirect_double_slash():
            return
        if self.path.startswith('/managepanel'):
            self.send_response(404); self.end_headers(); return
        if self.path == '/' + BASE + '/csrf-token':
            token = 'POSTLOGIN' if 'session=AUTH' in self.headers.get('Cookie', '') else 'PRELOGIN'
            self.send_response(200)
            self.send_header('Content-Type', 'application/json')
            if 'session=AUTH' not in self.headers.get('Cookie', ''):
                self.send_header('Set-Cookie', 'session=FAKESESSION; Path=/')
            self.end_headers()
            self.wfile.write(('{"success":true,"msg":"","obj":"%s"}' % token).encode())
        elif self.path == '/' + BASE + '/panel/api/inbounds/list':
            if 'session=AUTH' in self.headers.get('Cookie', ''):
                self._json(200, {"success": True, "msg": "", "obj": []})
            else:
                self.send_response(401); self.end_headers()
        else:
            self.send_response(404); self.end_headers()
    def do_POST(self):
        self._log()
        if self._redirect_double_slash():
            return
        if self.path.startswith('/managepanel'):
            self.send_response(404); self.end_headers(); return
        ln = int(self.headers.get('Content-Length', '0'))
        raw = self.rfile.read(ln)
        if self.path == '/' + BASE + '/login':
            try:
                expect = open('/tmp/f3x-expect-pass.txt').read().strip()
            except Exception:
                expect = ''
            ok = (self.headers.get('Content-Type', '').startswith('application/json')
                  and self.headers.get('X-CSRF-Token') == 'PRELOGIN')
            try:
                d = json.loads(raw)
                ok = ok and d.get('username') == 'paneladmin' and d.get('password') == expect and d.get('twoFactorCode') == ''
            except Exception:
                ok = False
            if ok:
                self.send_response(200)
                self.send_header('Content-Type', 'application/json')
                self.send_header('Set-Cookie', 'session=AUTH; Path=/')
                self.end_headers()
                self.wfile.write(b'{"success":true,"msg":"","obj":null}')
            else:
                self._json(400, {"success": False, "msg": "bad login", "obj": None})
        elif self.path == '/' + BASE + '/panel/api/inbounds/add':
            if (self.headers.get('X-CSRF-Token') == 'POSTLOGIN'
                    and 'session=AUTH' in self.headers.get('Cookie', '')):
                self._json(200, {"success": True, "msg": "", "obj": {"id": 7}})
            else:
                self.send_response(403); self.end_headers()
        else:
            self.send_response(404); self.end_headers()
    def log_message(self, *a):
        pass
HTTPServer(('127.0.0.1', 18094), H).serve_forever()
PYEOF
printf 'somepass123' > /tmp/f3x-expect-pass.txt
printf 'XUI_USERNAME=paneladmin\nXUI_PASSWORD=somepass123\nXUI_PANEL_PORT=18094\nXUI_WEB_BASE_PATH=/RoIzEiZWm30dSgvKY2/\n' > /tmp/f3x-result-slashed94.env
rm -f /tmp/f3x-stub94-paths.log
mkdir -p /tmp/f3x-panel-94
D=/tmp/f3x-panel-94
python3 /tmp/f3x-stub94.py >/dev/null 2>&1 &
STUB94_PID=$!
sleep 1
export XUI_RESULT=/tmp/f3x-result-slashed94.env PANEL_PORT=18094 PANEL_USER=paneladmin PANEL_PASS='somepass123' PANEL_SCHEME=""
if panel_detect; then ok "panel_detect logs in with a slashed base path in the file"; else bad "panel_detect logs in with a slashed base path in the file"; fi
if grep -q '//' /tmp/f3x-stub94-paths.log 2>/dev/null; then bad "panel_detect must never request a '//' path with a slashed file (got [$(cat /tmp/f3x-stub94-paths.log)])"; else ok "panel_detect never requests a '//' path with a slashed file"; fi
echo '{}' > /tmp/f3x-add94.json
RESP=$(panel_api_post "add" /tmp/f3x-add94.json)
case "$RESP" in *'"success":true'*|*'"success": true'*) ok "panel api add works after a slashed-base login" ;; *) bad "panel api add works after a slashed-base login (got $RESP)" ;; esac
# 27b2. A double-slash URL that reaches the panel anyway must still log
# in: the 301 is followed (-L) and the POST keeps its method (--post301).
rm -f /tmp/f3x-stub94-paths.log
if panel_login "/RoIzEiZWm30dSgvKY2/"; then ok "panel_login follows a 301 redirect and keeps the POST"; else bad "panel_login follows a 301 redirect and keeps the POST"; fi
if grep -q '//' /tmp/f3x-stub94-paths.log 2>/dev/null; then ok "the redirect test really exercised double-slash URLs"; else bad "the redirect test really exercised double-slash URLs (no '//' in [$(cat /tmp/f3x-stub94-paths.log 2>/dev/null)])"; fi
kill $STUB94_PID 2>/dev/null; wait $STUB94_PID 2>/dev/null
unset XUI_RESULT PANEL_PORT PANEL_USER PANEL_PASS PANEL_SCHEME
# 27c. tunnel_registered: a tunnel connected from an earlier run must
# report as registered even when the registration line is far back in
# the journal (the live v0.2.4 failure: the API showed the tunnel
# healthy, but the last-50-lines grep found nothing and the install
# warned "tunnel has not registered yet").
systemctl() {
  case "$*" in
    *is-active*filter3xui-tunnel*) return 0 ;;
    *show*MainPID*) printf '1234\n' ;;
    *) return 0 ;;
  esac
}
journalctl() {
  case "$*" in
    *"_PID=1234"*) printf 'Dec 05 19:27:43 linux cloudflared[1234]: Registered tunnel connection\n' ;;
    *) for _ in $(seq 1 60); do printf 'Dec 05 19:38:01 linux cloudflared[1234]: INF Connection established\n'; done ;;
  esac
}
if tunnel_registered; then ok "tunnel_registered sees an old registration via the current PID"; else bad "tunnel_registered sees an old registration via the current PID"; fi
# The tail alone must NOT find it (the old check's flaw): the 60 filler
# lines above hold no registration line.
if journalctl -u filter3xui-tunnel.service --no-pager -n 50 2>/dev/null | grep -q "Registered tunnel connection"; then bad "tail-only check must miss the old registration (test setup broken)"; else ok "tail-only check misses the old registration (the old check's flaw)"; fi
# Fallback: MainPID unreadable, the last-500-lines search still finds it.
systemctl() {
  case "$*" in
    *is-active*filter3xui-tunnel*) return 0 ;;
    *show*MainPID*) printf '' ;;
    *) return 0 ;;
  esac
}
journalctl() { printf 'Dec 05 19:27:43 linux cloudflared[1234]: Registered tunnel connection\n'; }
if tunnel_registered; then ok "tunnel_registered falls back to the journal tail without a PID"; else bad "tunnel_registered falls back to the journal tail without a PID"; fi
# Never registered: false, and the wait gives up instead of hanging.
journalctl() { printf 'Dec 05 19:38:01 linux cloudflared[1234]: INF starting up\n'; }
if tunnel_registered; then bad "tunnel_registered must fail when nothing registered"; else ok "tunnel_registered fails when nothing registered"; fi
if wait_tunnel_registered 2; then bad "wait_tunnel_registered must give up when nothing registers"; else ok "wait_tunnel_registered gives up when nothing registers"; fi
# Slow registration: the first poll sees nothing, the second sees the
# line — the wait must keep polling instead of failing on the first try.
rm -f /tmp/f3x-journal-calls
journalctl() {
  n=$(cat /tmp/f3x-journal-calls 2>/dev/null || echo 0)
  n=$((n+1)); printf '%s' "$n" > /tmp/f3x-journal-calls
  if [ "$n" -ge 2 ]; then printf 'Dec 05 19:38:04 linux cloudflared[1234]: Registered tunnel connection\n'; else printf 'Dec 05 19:38:02 linux cloudflared[1234]: INF starting up\n'; fi
}
if wait_tunnel_registered 3; then ok "wait_tunnel_registered polls until a slow registration appears"; else bad "wait_tunnel_registered polls until a slow registration appears"; fi
unset -f systemctl journalctl
rm -f /tmp/f3x-journal-calls

# 28. v0.2.6: the `clients` command prints WORKING tunnel links, and the
# panel hostname depth warning (the live 2026-12-06 findings).
# A stub panel DB: inbound 9 on :13088, two clients. The inbound's xhttp
# path is the MAIN client's UUID + "-vx" — every client shares it.
export STATE=/tmp/f3x-no-state-28.env
rm -f "$STATE"
export XUI_DB=/tmp/f3x-clients.db TUNNEL_HOST=vpn.example.com PANEL_HOST=panel.vpn.example.com
export INBOUND_ID=9 XHTTP_PORT=13088 XHTTP_MODE=packet-up VLESS_ENC=none
rm -f "$XUI_DB"
python3 - <<'PYEOF'
import json, sqlite3
db = sqlite3.connect("/tmp/f3x-clients.db")
db.execute("CREATE TABLE inbounds(id INTEGER PRIMARY KEY, port INTEGER, protocol TEXT, settings TEXT, stream_settings TEXT)")
settings = {"decryption": "none", "clients": [
    {"id": "11111111-2222-3333-4444-555555555555", "email": "main", "enable": True, "subId": "AAAAAAAAAAAAAAAA"},
    {"id": "22222222-3333-4444-5555-666666666666", "email": "alice", "enable": True, "subId": "BBBBBBBBBBBBBBBB"},
]}
stream = {"network": "xhttp", "security": "none",
          "xhttpSettings": {"path": "11111111-2222-3333-4444-555555555555-vx", "host": "", "mode": "packet-up"}}
db.execute("INSERT INTO inbounds VALUES(?,?,?,?,?)",
           (9, 13088, "vless", json.dumps(settings), json.dumps(stream)))
db.commit()
PYEOF
OUT=$(cmd_clients 2>&1)
# Both clients get a link on the TUNNEL host :443 with security=tls.
case "$OUT" in
  *'vless://11111111-2222-3333-4444-555555555555@vpn.example.com:443?type=xhttp&host=vpn.example.com&path=11111111-2222-3333-4444-555555555555-vx&security=tls&sni=vpn.example.com&mode=packet-up&fp=chrome#main'*)
    ok "clients prints the main client's working tunnel link" ;;
  *) bad "clients prints the main client's working tunnel link (got [$OUT])" ;;
esac
# The second client uses the SHARED inbound path (the main UUID's -vx),
# NOT its own UUID as the path — that is the panel's own mistake.
case "$OUT" in
  *'vless://22222222-3333-4444-5555-666666666666@vpn.example.com:443?type=xhttp&host=vpn.example.com&path=11111111-2222-3333-4444-555555555555-vx&security=tls&sni=vpn.example.com&mode=packet-up&fp=chrome#alice'*)
    ok "clients gives a second client the shared inbound path" ;;
  *) bad "clients gives a second client the shared inbound path (got [$OUT])" ;;
esac
# None of the panel link's three faults may appear: raw port, panel
# hostname, empty security, or the xmux `extra` blob.
case "$OUT" in
  *':13088'*|*'panel.vpn.example.com'*|*'security=&'*|*'security=none'*|*'extra='*)
    bad "clients output must not carry the panel link's faults (got [$OUT])" ;;
  *) ok "clients output has no raw port, panel host, empty security, or extra blob" ;;
esac
# 28b. A client added to the DB after install appears on the next run.
python3 - <<'PYEOF'
import json, sqlite3
db = sqlite3.connect("/tmp/f3x-clients.db")
s = json.loads(db.execute("SELECT settings FROM inbounds WHERE id=9").fetchone()[0])
s["clients"].append({"id": "33333333-4444-5555-6666-777777777777", "email": "bob", "enable": True, "subId": "CCCCCCCCCCCCCCCC"})
db.execute("UPDATE inbounds SET settings=? WHERE id=9", (json.dumps(s),))
db.commit()
PYEOF
OUT=$(cmd_clients 2>&1)
case "$OUT" in *'vless://33333333-4444-5555-6666-777777777777@vpn.example.com:443?'*'#bob'*) ok "a client added later appears in clients" ;; *) bad "a client added later appears in clients (got [$OUT])" ;; esac
# 28c. A disabled client is skipped.
python3 - <<'PYEOF'
import json, sqlite3
db = sqlite3.connect("/tmp/f3x-clients.db")
s = json.loads(db.execute("SELECT settings FROM inbounds WHERE id=9").fetchone()[0])
for c in s["clients"]:
    if c["email"] == "alice":
        c["enable"] = False
db.execute("UPDATE inbounds SET settings=? WHERE id=9", (json.dumps(s),))
db.commit()
PYEOF
OUT=$(cmd_clients 2>&1)
case "$OUT" in *'#alice'*) bad "a disabled client must be skipped by clients" ;; *) ok "a disabled client is skipped by clients" ;; esac
case "$OUT" in *'#main'*'#bob'*) ok "enabled clients still listed after one is disabled" ;; *) bad "enabled clients still listed after one is disabled (got [$OUT])" ;; esac
# 28d. Missing DB / missing inbound: clients fails with a clear warning.
export XUI_DB=/tmp/f3x-no-such-db.db
rm -f "$XUI_DB"
if cmd_clients >/dev/null 2>&1; then bad "clients must fail when the panel DB is missing"; else ok "clients fails when the panel DB is missing"; fi
export XUI_DB=/tmp/f3x-clients.db
# 28e. Third-level panel hostname warning: panel.<tunnel-host> warns and
# suggests the sibling name; a second-level panel hostname does not.
OUT=$(warn_panel_host_depth "panel.x3.example.com" "x3.example.com" 2>&1)
case "$OUT" in *'ERR_SSL_VERSION_OR_CIPHER_MISMATCH'*'x3panel.example.com'*) ok "third-level panel hostname warns and suggests the sibling name" ;; *) bad "third-level panel hostname warns and suggests the sibling name (got [$OUT])" ;; esac
OUT=$(warn_panel_host_depth "x3panel.example.com" "x3.example.com" 2>&1)
[ -z "$OUT" ] && ok "second-level panel hostname does not warn" || bad "second-level panel hostname does not warn (got [$OUT])"
OUT=$(warn_panel_host_depth "panel.example.com" "x3.example.com" 2>&1)
[ -z "$OUT" ] && ok "panel hostname on another parent does not warn" || bad "panel hostname on another parent does not warn (got [$OUT])"
# 28f. client_link_for honours an explicit inbound path (XHTTP_PATH).
OUT=$(XHTTP_PATH="11111111-2222-3333-4444-555555555555-vx" client_link_for "22222222-3333-4444-5555-666666666666" "alice")
case "$OUT" in *'22222222-3333-4444-5555-666666666666@vpn.example.com:443'*'path=11111111-2222-3333-4444-555555555555-vx'*'#alice'*) ok "client_link_for uses the inbound path, not the client UUID" ;; *) bad "client_link_for uses the inbound path, not the client UUID (got [$OUT])" ;; esac
unset STATE XUI_DB TUNNEL_HOST PANEL_HOST INBOUND_ID XHTTP_PORT XHTTP_MODE VLESS_ENC
rm -f /tmp/f3x-clients.db /tmp/f3x-no-state-28.env

# 29. v0.3.0: per-user subscriptions through the Cloudflare Worker.
# 29a. db_sub_path reads the subscription base path from the DB.
export XUI_DB=/tmp/f3x-subpath.db
rm -f "$XUI_DB"
python3 -c 'import sqlite3; db=sqlite3.connect("/tmp/f3x-subpath.db"); db.execute("CREATE TABLE settings(key TEXT PRIMARY KEY, value TEXT)"); db.execute("INSERT INTO settings VALUES(?,?)", ("subPath","AbCdEfGhIjKlMnOp")); db.commit()'
[ "$(db_sub_path)" = "AbCdEfGhIjKlMnOp" ] && ok "db_sub_path reads a plain value" || bad "db_sub_path reads a plain value (got [$(db_sub_path)])"
python3 -c 'import sqlite3; db=sqlite3.connect("/tmp/f3x-subpath.db"); db.execute("UPDATE settings SET value=? WHERE key=?", ("\"XyZ12345\"", "subPath")); db.commit()'
[ "$(db_sub_path)" = "XyZ12345" ] && ok "db_sub_path reads a JSON-string value" || bad "db_sub_path reads a JSON-string value (got [$(db_sub_path)])"
python3 -c 'import sqlite3; db=sqlite3.connect("/tmp/f3x-subpath.db"); db.execute("UPDATE settings SET value=? WHERE key=?", ("/SlAsHeD/", "subPath")); db.commit()'
[ "$(db_sub_path)" = "SlAsHeD" ] && ok "db_sub_path strips slashes" || bad "db_sub_path strips slashes (got [$(db_sub_path)])"
python3 -c 'import sqlite3; db=sqlite3.connect("/tmp/f3x-subpath.db"); db.execute("DELETE FROM settings WHERE key=\"subPath\""); db.commit()'
[ "$(db_sub_path)" = "sub" ] && ok "db_sub_path defaults to sub without a value" || bad "db_sub_path defaults to sub without a value (got [$(db_sub_path)])"
python3 -c 'import sqlite3; db=sqlite3.connect("/tmp/f3x-subpath.db"); db.execute("INSERT INTO settings VALUES(?,?)", ("subPath","")); db.commit()'
[ "$(db_sub_path)" = "sub" ] && ok "db_sub_path defaults to sub on an empty value" || bad "db_sub_path defaults to sub on an empty value (got [$(db_sub_path)])"
unset XUI_DB
# 29b. sibling_host derives the second-level sibling name.
[ "$(sibling_host "x3.example.com" "sub")" = "x3sub.example.com" ] && ok "sibling_host derives the sub hostname" || bad "sibling_host derives the sub hostname (got [$(sibling_host "x3.example.com" "sub")])"
[ "$(sibling_host "x3.example.com" "panel")" = "x3panel.example.com" ] && ok "sibling_host derives the panel hostname" || bad "sibling_host derives the panel hostname (got [$(sibling_host "x3.example.com" "panel")])"
# 29c. Third-level subscription hostname warning: sub.<tunnel-host>
# warns and suggests the sibling name; a second-level one does not.
OUT=$(warn_sub_host_depth "sub.x3.example.com" "x3.example.com" 2>&1)
case "$OUT" in *'ERR_SSL_VERSION_OR_CIPHER_MISMATCH'*'x3sub.example.com'*) ok "third-level sub hostname warns and suggests the sibling name" ;; *) bad "third-level sub hostname warns and suggests the sibling name (got [$OUT])" ;; esac
OUT=$(warn_sub_host_depth "x3sub.example.com" "x3.example.com" 2>&1)
[ -z "$OUT" ] && ok "second-level sub hostname does not warn" || bad "second-level sub hostname does not warn (got [$OUT])"
# 29d. Ingress JSON with the sub rule: four rules in order (xhttp,
# panel, sub, 404); the sub rule points at the LOCAL rewrite service
# (plain HTTP on the rewrite port), never at the panel's sub server.
if build_tunnel_config_json vpn.example.com 13088 panel.vpn.example.com 2053 http sub.vpn.example.com 13090 http > /tmp/f3x-ingress-sub.json \
  && python3 -c '
import json
d = json.load(open("/tmp/f3x-ingress-sub.json"))
ing = d["config"]["ingress"]
assert len(ing) == 4, ing
assert ing[0] == {"hostname": "vpn.example.com", "service": "http://127.0.0.1:13088"}, ing[0]
assert ing[1] == {"hostname": "panel.vpn.example.com", "service": "http://127.0.0.1:2053"}, ing[1]
assert ing[2] == {"hostname": "sub.vpn.example.com", "service": "http://127.0.0.1:13090"}, ing[2]
assert ing[3] == {"service": "http_status:404"}, ing[3]
'; then ok "ingress JSON carries the sub rule to the rewrite port + 404 catch-all"; else bad "ingress JSON carries the sub rule to the rewrite port + 404 catch-all"; fi
if build_tunnel_config_json vpn.example.com 13088 panel.vpn.example.com 2020 https sub.vpn.example.com 13090 http > /tmp/f3x-ingress-sub-https.json \
  && python3 -c '
import json
d = json.load(open("/tmp/f3x-ingress-sub-https.json"))
ing = d["config"]["ingress"]
assert ing[1] == {"hostname": "panel.vpn.example.com", "service": "https://127.0.0.1:2020", "originRequest": {"noTLSVerify": True}}, ing[1]
assert ing[2] == {"hostname": "sub.vpn.example.com", "service": "http://127.0.0.1:13090"}, ing[2]
'; then ok "ingress JSON uses https + noTLSVerify for an HTTPS-only panel, plain http for the rewrite service"; else bad "ingress JSON uses https + noTLSVerify for an HTTPS-only panel, plain http for the rewrite service"; fi
# 29e. cf_setup_all with a sub hostname: the ingress PUT carries all
# three hostnames, the sub rule points at the rewrite port (never the
# sub server port), and the sub DNS record is created (stub).
rm -f /tmp/f3x-cf-requests.log
python3 /tmp/f3x-cf-stub.py >/dev/null 2>&1 &
CF_STUB_PID=$!
sleep 1
export CF_API_BASE="http://127.0.0.1:18096/client/v4" CF_API_TOKEN="test-token"
D=/tmp/f3x-cf-sub; rm -rf "$D"; mkdir -p "$D"
unset TUNNEL_ID
export TUNNEL_HOST=vpn.example.com PANEL_HOST=panel.vpn.example.com SUB_HOST=sub.vpn.example.com TUNNEL_NAME=filter3xui XHTTP_PORT=13088 PANEL_PORT=2053 SUB_PORT=2097 SUB_REWRITE_PORT=13090 PANEL_SCHEME=http SUB_SCHEME=http
if cf_setup_all >/dev/null 2>&1; then ok "cf_setup_all completes with a sub hostname"; else bad "cf_setup_all completes with a sub hostname"; fi
if grep -q '"hostname": "sub.vpn.example.com"' /tmp/f3x-cf-requests.log \
  && grep -q '"name": "sub.vpn.example.com"' /tmp/f3x-cf-requests.log \
  && grep -q '"service": "http://127.0.0.1:13090"' /tmp/f3x-cf-requests.log \
  && ! grep -q '"service": "http://127.0.0.1:2097"' /tmp/f3x-cf-requests.log; then
  ok "ingress PUT + DNS carry the sub hostname to the rewrite port, not the sub server"
else
  bad "ingress PUT + DNS carry the sub hostname to the rewrite port, not the sub server"
fi
kill $CF_STUB_PID 2>/dev/null; wait $CF_STUB_PID 2>/dev/null
unset CF_API_BASE CF_API_TOKEN TUNNEL_ID
# 29i. `clients` prints a subscription URL per user on the user's OWN
# domain (same DB as 28, rebuilt here so the test stands alone).
export STATE=/tmp/f3x-no-state-29.env
rm -f "$STATE"
export XUI_DB=/tmp/f3x-clients29.db TUNNEL_HOST=vpn.example.com PANEL_HOST=panel.vpn.example.com SUB_HOST=sub.vpn.example.com SUB_PATH=AbCdEfGhIjKlMnOp
export INBOUND_ID=9 XHTTP_PORT=13088 XHTTP_MODE=packet-up VLESS_ENC=none
rm -f "$XUI_DB"
python3 - <<'PYEOF'
import json, sqlite3
db = sqlite3.connect("/tmp/f3x-clients29.db")
db.execute("CREATE TABLE inbounds(id INTEGER PRIMARY KEY, port INTEGER, protocol TEXT, settings TEXT, stream_settings TEXT)")
settings = {"decryption": "none", "clients": [
    {"id": "11111111-2222-3333-4444-555555555555", "email": "main", "enable": True, "subId": "AAAAAAAAAAAAAAAA"},
    {"id": "22222222-3333-4444-5555-666666666666", "email": "alice", "enable": True, "subId": "BBBBBBBBBBBBBBBB"},
]}
stream = {"network": "xhttp", "security": "none",
          "xhttpSettings": {"path": "11111111-2222-3333-4444-555555555555-vx", "host": "", "mode": "packet-up"}}
db.execute("INSERT INTO inbounds VALUES(?,?,?,?,?)",
           (9, 13088, "vless", json.dumps(settings), json.dumps(stream)))
db.commit()
PYEOF
OUT=$(cmd_clients 2>&1)
case "$OUT" in
  *'https://sub.vpn.example.com/AbCdEfGhIjKlMnOp/AAAAAAAAAAAAAAAA'*)
    ok "clients prints the main client's subscription URL on the own domain" ;;
  *) bad "clients prints the main client's subscription URL on the own domain (got [$OUT])" ;;
esac
case "$OUT" in
  *'https://sub.vpn.example.com/AbCdEfGhIjKlMnOp/BBBBBBBBBBBBBBBB'*)
    ok "clients prints the second client's own subscription URL" ;;
  *) bad "clients prints the second client's own subscription URL (got [$OUT])" ;;
esac
# Each user's subId stays with that user (no cross-wiring).
case "$OUT" in
  *'alice:'*'AAAAAAAAAAAAAAAA'*) bad "alice must not get main's subId" ;;
  *) ok "each client keeps its own subId" ;;
esac
# No workers.dev anywhere in the clients output.
case "$OUT" in
  *'workers.dev'*) bad "clients output must not contain a workers.dev address" ;;
  *) ok "clients output has no workers.dev address" ;;
esac
# db_xhttp_clients now carries the subId as the fifth column.
LINE=$(db_xhttp_clients | grep '^22222222-3333-4444-5555-666666666666')
[ "$LINE" = "$(printf '22222222-3333-4444-5555-666666666666\talice\t11111111-2222-3333-4444-555555555555-vx\tpacket-up\tBBBBBBBBBBBBBBBB')" ] \
  && ok "db_xhttp_clients prints uuid, email, path, mode, subId" \
  || bad "db_xhttp_clients prints uuid, email, path, mode, subId (got [$LINE])"
unset STATE XUI_DB TUNNEL_HOST PANEL_HOST SUB_HOST SUB_PATH INBOUND_ID XHTTP_PORT XHTTP_MODE VLESS_ENC
rm -f /tmp/f3x-clients29.db /tmp/f3x-no-state-29.env /tmp/f3x-deploy.db
# 30. v0.4.0: the local subscription rewrite service (no Worker).
# 30a. The rewrite service's own Python tests pass (pure rewrite
# functions + end-to-end against a stub panel sub server).
if python3 tests/test_sub_rewrite.py > /tmp/f3x-subrewrite-test.out 2>&1; then
  SUB_CHECKS=$(grep -c '^ok - ' /tmp/f3x-subrewrite-test.out)
  ok "sub_rewrite.py tests pass ($SUB_CHECKS checks)"
else
  bad "sub_rewrite.py tests pass (got [$(cat /tmp/f3x-subrewrite-test.out)])"
fi
# 30b. sub_url_for prints the own-domain sub URL (no workers.dev), and
# it does so even with a v0.3.0 state that still holds a Worker URL —
# the migration: the output is own-domain either way.
export SUB_HOST=sub.vpn.example.com SUB_PATH=AbCdEfGhIjKlMnOp WORKER_URL="https://filter3xui-sub.testsub.workers.dev"
[ "$(sub_url_for AAAAAAAAAAAAAAAA)" = "https://sub.vpn.example.com/AbCdEfGhIjKlMnOp/AAAAAAAAAAAAAAAA" ] \
  && ok "sub_url_for prints the own-domain sub URL" \
  || bad "sub_url_for prints the own-domain sub URL (got [$(sub_url_for AAAAAAAAAAAAAAAA)])"
case "$(sub_url_for AAAAAAAAAAAAAAAA)" in *'workers.dev'*) bad "sub_url_for must not contain workers.dev" ;; *) ok "sub_url_for has no workers.dev" ;; esac
[ -z "$(sub_url_for '')" ] && ok "sub_url_for prints nothing without a subId" || bad "sub_url_for prints nothing without a subId"
unset SUB_HOST SUB_PATH WORKER_URL
# 30c. The prefilled token link carries exactly THREE permission groups
# (zone read, dns edit, argotunnel edit) — no Workers permissions.
LINK=$(grep -o 'https://dash.cloudflare.com/profile/api-tokens[^"]*' install.sh | head -1)
if python3 - "$LINK" <<'PYEOF'
import json, sys, urllib.parse
url = sys.argv[1]
q = urllib.parse.parse_qs(urllib.parse.urlparse(url).query)
groups = json.loads(q["permissionGroupKeys"][0])
keys = sorted((g["key"], g["type"]) for g in groups)
assert keys == [("argotunnel", "edit"), ("dns", "edit"), ("zone", "read")], keys
print("three permissions")
PYEOF
then ok "prefilled token link has exactly three permissions (no Workers)"; else bad "prefilled token link must have exactly three permissions (no Workers)"; fi
# 30d. No Worker is deployed anywhere in install.sh: no deploy call, no
# Worker URL being SET to a real value (the migration clearing
# WORKER_URL="" is intentional), no workers.dev string at all.
if grep -q 'cf_deploy_worker\|deploy_subscription_worker\|WORKER_URL=[^"]\|workers\.dev' install.sh; then
  bad "install.sh must not deploy a Worker or mention workers.dev"
else
  ok "install.sh deploys no Worker and mentions no workers.dev"
fi
# wait_port <port> — wait until something accepts TCP on
# localhost:<port> (up to ~10s). The background services below need a
# moment to start; a fixed sleep is flaky under load.
wait_port() {
  local i
  for i in $(seq 1 50); do
    (exec 3<>/dev/tcp/127.0.0.1/$1) 2>/dev/null && { exec 3<&- 3>&-; return 0; }
    sleep 0.2
  done
  return 1
}
# 30e. port_held_by_sub_service: a plain HTTP server (no /health) does
# not hold the port, a dead port does not, and a real rewrite service
# answering /health does.
python3 -m http.server 18099 --bind 127.0.0.1 >/dev/null 2>&1 &
HTTP_PID=$!
wait_port 18099
if port_held_by_sub_service 18099; then bad "port_held_by_sub_service must not claim a plain HTTP server"; else ok "port_held_by_sub_service does not claim a plain HTTP server"; fi
kill $HTTP_PID 2>/dev/null; wait $HTTP_PID 2>/dev/null
if port_held_by_sub_service 18098; then bad "port_held_by_sub_service must not claim a dead port"; else ok "port_held_by_sub_service does not claim a dead port"; fi
F3X_TUNNEL_HOST=vpn.example.com F3X_XUI_DB=/tmp/f3x-no-db.db python3 sub_rewrite.py 18097 >/dev/null 2>&1 &
SUB_PID=$!
wait_port 18097
if port_held_by_sub_service 18097; then ok "port_held_by_sub_service claims a service answering /health"; else bad "port_held_by_sub_service must claim a service answering /health"; fi
kill $SUB_PID 2>/dev/null; wait $SUB_PID 2>/dev/null
# 30f. Migration at the state level: save_state drops the v0.3.0
# WORKER_* vars, so a re-run's state has no Worker left in it.
D=/tmp/f3x-migrate; rm -rf "$D"; mkdir -p "$D"
STATE="$D/state.env"
printf 'WORKER_NAME=filter3xui-sub\nWORKER_URL=https://filter3xui-sub.testsub.workers.dev\nTUNNEL_HOST=vpn.example.com\n' > "$STATE"
load_state
[ -n "${WORKER_URL:-}" ] && ok "migration setup: a v0.3.0 state loads a Worker URL" || bad "migration setup: a v0.3.0 state loads a Worker URL"
save_state
if grep -q 'WORKER' "$STATE"; then bad "save_state must drop the v0.3.0 WORKER vars"; else ok "save_state drops the v0.3.0 WORKER vars"; fi
[ "$(grep -c 'TUNNEL_HOST=vpn.example.com' "$STATE")" = "1" ] && ok "save_state keeps the other state" || bad "save_state keeps the other state"
unset STATE
# 30g. deploy_sub_service end to end: a fake panel DB (subPath +
# inbound with two clients), the systemd calls stubbed, and the
# service started manually so the /health check passes.
export XUI_DB=/tmp/f3x-deploy-sub.db TUNNEL_HOST=vpn.example.com PANEL_HOST=panel.vpn.example.com SUB_HOST=sub.vpn.example.com TUNNEL_NAME=filter3xui XHTTP_PORT=13088 PANEL_PORT=2053 SUB_PORT=2097 SUB_REWRITE_PORT=18095 PANEL_SCHEME=http SUB_SCHEME=http
rm -f "$XUI_DB"
python3 - <<'PYEOF'
import json, sqlite3
db = sqlite3.connect("/tmp/f3x-deploy-sub.db")
db.execute("CREATE TABLE settings(key TEXT PRIMARY KEY, value TEXT)")
db.execute("INSERT INTO settings VALUES(?,?)", ("subPath", "AbCdEfGhIjKlMnOp"))
db.execute("CREATE TABLE inbounds(id INTEGER PRIMARY KEY, port INTEGER, protocol TEXT, settings TEXT, stream_settings TEXT)")
settings = {"decryption": "none", "clients": [
    {"id": "11111111-2222-3333-4444-555555555555", "email": "main", "enable": True, "subId": "AAAAAAAAAAAAAAAA"},
    {"id": "22222222-3333-4444-5555-666666666666", "email": "alice", "enable": True, "subId": "BBBBBBBBBBBBBBBB"},
]}
stream = {"network": "xhttp", "security": "none",
          "xhttpSettings": {"path": "11111111-2222-3333-4444-555555555555-vx", "host": "", "mode": "packet-up"}}
db.execute("INSERT INTO inbounds VALUES(?,?,?,?,?)",
           (9, 13088, "vless", json.dumps(settings), json.dumps(stream)))
db.commit()
PYEOF
D=/tmp/f3x-deploy-sub; rm -rf "$D"; mkdir -p "$D"
STATE="$D/state.env"
SUB_UNIT=/tmp/f3x-sub-test.service
rm -f "$SUB_UNIT" /tmp/f3x-systemctl.log
cp sub_rewrite.py "$D/sub-rewrite-template.py"
export INBOUND_ID=9 XHTTP_MODE=packet-up VLESS_ENC=none
# Stub systemd: record the calls, pretend they succeed. The service
# itself is started manually below so the /health check passes.
systemctl() { echo "systemctl $*" >> /tmp/f3x-systemctl.log; return 0; }
F3X_TUNNEL_HOST=vpn.example.com F3X_XUI_DB="$XUI_DB" F3X_INBOUND_ID=9 F3X_XHTTP_PORT=13088 F3X_SUB_HOST=sub.vpn.example.com F3X_SUB_SCHEME=http python3 sub_rewrite.py 18095 >/dev/null 2>&1 &
SUB_PID=$!
wait_port 18095
if deploy_sub_service >/tmp/f3x-deploy-sub.out 2>&1; then
  ok "deploy_sub_service deploys against the stub"
else
  bad "deploy_sub_service deploys against the stub (got [$(cat /tmp/f3x-deploy-sub.out)])"
fi
if [ -f "$D/sub_rewrite.py" ] && ! grep -q '__F3X_' "$D/sub_rewrite.py" 2>/dev/null; then
  ok "deploy installs sub_rewrite.py in the state dir"
else
  bad "deploy installs sub_rewrite.py in the state dir"
fi
if [ -f "$SUB_UNIT" ] \
  && grep -q 'Environment=F3X_TUNNEL_HOST=vpn.example.com' "$SUB_UNIT" \
  && grep -q 'Environment=F3X_SUB_SCHEME=http' "$SUB_UNIT" \
  && grep -q "ExecStart=/usr/bin/python3 $D/sub_rewrite.py 18095" "$SUB_UNIT" \
  && grep -q 'Restart=always' "$SUB_UNIT"; then
  ok "deploy writes the filter3xui-sub.service unit with the right env + ExecStart"
else
  bad "deploy writes the filter3xui-sub.service unit with the right env + ExecStart"
fi
if grep -q 'systemctl daemon-reload' /tmp/f3x-systemctl.log \
  && grep -q 'systemctl enable filter3xui-sub.service' /tmp/f3x-systemctl.log \
  && grep -q 'systemctl restart filter3xui-sub.service' /tmp/f3x-systemctl.log; then
  ok "deploy reloads systemd, enables and restarts the sub service"
else
  bad "deploy reloads systemd, enables and restarts the sub service"
fi
if grep -qx 'SUB_PATH=AbCdEfGhIjKlMnOp' "$D/state.env" \
  && grep -qx 'SUB_REWRITE_PORT=18095' "$D/state.env" \
  && grep -qx 'SUB_HOST=sub.vpn.example.com' "$D/state.env" \
  && ! grep -q 'WORKER' "$D/state.env"; then
  ok "deploy persists SUB_PATH + SUB_REWRITE_PORT + SUB_HOST, no WORKER vars"
else
  bad "deploy persists SUB_PATH + SUB_REWRITE_PORT + SUB_HOST, no WORKER vars"
fi
kill $SUB_PID 2>/dev/null; wait $SUB_PID 2>/dev/null
unset -f systemctl
unset XUI_DB TUNNEL_HOST PANEL_HOST SUB_HOST TUNNEL_NAME XHTTP_PORT PANEL_PORT SUB_PORT SUB_REWRITE_PORT PANEL_SCHEME SUB_SCHEME INBOUND_ID XHTTP_MODE VLESS_ENC STATE SUB_UNIT
rm -f /tmp/f3x-deploy-sub.db /tmp/f3x-sub-test.service
# 31. v0.4.1: the re-run that left x-ui stopped (proven live 2026-12-06).
# 31a. start_xui starts a stopped x-ui and the panel answers.
export PANEL_PORT=18093
rm -f /tmp/f3x-31a-xui-active /tmp/f3x-31a-systemctl.log
python3 -m http.server 18093 --bind 127.0.0.1 >/dev/null 2>&1 &
PANEL_PID=$!
wait_port 18093
systemctl() {
  case "$*" in
    *is-active*--quiet*x-ui.service*) [ -f /tmp/f3x-31a-xui-active ] && return 0 || return 1 ;;
    *enable*--now*x-ui.service*|*restart*x-ui.service*|*start*x-ui.service*) touch /tmp/f3x-31a-xui-active; echo "systemctl $*" >> /tmp/f3x-31a-systemctl.log; return 0 ;;
    *) return 0 ;;
  esac
}
journalctl() { return 0; }
if start_xui >/tmp/f3x-31a.out 2>&1; then
  ok "start_xui starts a stopped x-ui and the panel answers"
else
  bad "start_xui starts a stopped x-ui and the panel answers (got [$(cat /tmp/f3x-31a.out)])"
fi
[ -f /tmp/f3x-31a-xui-active ] && ok "x-ui is active after start_xui" || bad "x-ui is active after start_xui"
grep -q 'systemctl enable --now x-ui.service' /tmp/f3x-31a-systemctl.log && ok "start_xui uses enable --now (not a silent 2>/dev/null start)" || bad "start_xui uses enable --now (not a silent 2>/dev/null start)"
kill $PANEL_PID 2>/dev/null; wait $PANEL_PID 2>/dev/null
unset -f systemctl journalctl
unset PANEL_PORT
rm -f /tmp/f3x-31a-xui-active /tmp/f3x-31a-systemctl.log
# 31b. start_xui fails LOUDLY when the start fails: it prints the
# journal tail and returns 1, never silently continuing.
systemctl() { return 1; }
journalctl() { printf 'Dec 06 06:28:30 linux x-ui[1227314]: FATAL test journal line\n'; }
export PANEL_PORT=18093
if start_xui >/tmp/f3x-31b.out 2>&1; then
  bad "start_xui must fail when the service cannot start"
else
  if grep -q "could not start x-ui.service" /tmp/f3x-31b.out \
    && grep -q "FATAL test journal line" /tmp/f3x-31b.out; then
    ok "start_xui fails loudly with the journal tail when the start fails"
  else
    bad "start_xui fails loudly with the journal tail when the start fails (got [$(cat /tmp/f3x-31b.out)])"
  fi
fi
unset -f systemctl journalctl
unset PANEL_PORT
# 31c. Re-run simulation: both services stopped after the v0.4.0 abort;
# run the start + deploy logic and assert both are active and the
# status checks pass.
export XUI_DB=/tmp/f3x-rerun.db TUNNEL_HOST=vpn.example.com PANEL_HOST=panel.vpn.example.com SUB_HOST=sub.vpn.example.com TUNNEL_NAME=filter3xui XHTTP_PORT=13088 PANEL_PORT=18093 SUB_PORT=2097 SUB_REWRITE_PORT=18096 PANEL_SCHEME=http SUB_SCHEME=http
rm -f "$XUI_DB"
python3 - <<'PYEOF'
import json, sqlite3
db = sqlite3.connect("/tmp/f3x-rerun.db")
db.execute("CREATE TABLE settings(key TEXT PRIMARY KEY, value TEXT)")
db.execute("INSERT INTO settings VALUES(?,?)", ("subPath", "AbCdEfGhIjKlMnOp"))
db.execute("CREATE TABLE inbounds(id INTEGER PRIMARY KEY, port INTEGER, protocol TEXT, settings TEXT, stream_settings TEXT)")
settings = {"decryption": "none", "clients": [
    {"id": "11111111-2222-3333-4444-555555555555", "email": "main", "enable": True, "subId": "AAAAAAAAAAAAAAAA"},
    {"id": "22222222-3333-4444-5555-666666666666", "email": "alice", "enable": True, "subId": "BBBBBBBBBBBBBBBB"},
]}
stream = {"network": "xhttp", "security": "none",
          "xhttpSettings": {"path": "11111111-2222-3333-4444-555555555555-vx", "host": "", "mode": "packet-up"}}
db.execute("INSERT INTO inbounds VALUES(?,?,?,?,?)",
           (9, 13088, "vless", json.dumps(settings), json.dumps(stream)))
db.commit()
PYEOF
D=/tmp/f3x-rerun; rm -rf "$D"; mkdir -p "$D"
STATE="$D/state.env"
SUB_UNIT=/tmp/f3x-rerun-sub.service
rm -f "$SUB_UNIT" /tmp/f3x-rerun-systemctl.log /tmp/f3x-rerun-xui-active /tmp/f3x-rerun-sub-active
cp sub_rewrite.py "$D/sub-rewrite-template.py"
export INBOUND_ID=9 XHTTP_MODE=packet-up VLESS_ENC=none
python3 -m http.server 18093 --bind 127.0.0.1 >/dev/null 2>&1 &
PANEL_PID=$!
wait_port 18093
systemctl() {
  case "$*" in
    *is-active*--quiet*x-ui.service*) [ -f /tmp/f3x-rerun-xui-active ] && return 0 || return 1 ;;
    *is-active*--quiet*filter3xui-sub.service*) [ -f /tmp/f3x-rerun-sub-active ] && return 0 || return 1 ;;
    *is-active*--quiet*filter3xui-tunnel.service*) return 0 ;;
    *show*MainPID*filter3xui-tunnel*) printf '1234\n' ;;
    *enable*--now*x-ui.service*|*restart*x-ui.service*|*start*x-ui.service*) touch /tmp/f3x-rerun-xui-active; echo "systemctl $*" >> /tmp/f3x-rerun-systemctl.log; return 0 ;;
    *enable*filter3xui-sub.service*|*restart*filter3xui-sub.service*|*start*filter3xui-sub.service*) touch /tmp/f3x-rerun-sub-active; echo "systemctl $*" >> /tmp/f3x-rerun-systemctl.log; return 0 ;;
    *daemon-reload*) return 0 ;;
    *) echo "systemctl $*" >> /tmp/f3x-rerun-systemctl.log; return 0 ;;
  esac
}
journalctl() { printf 'Dec 06 06:28:30 linux cloudflared[1234]: Registered tunnel connection\n'; }
ss() { printf 'tcp LISTEN 0 4096 127.0.0.1:13088 0.0.0.0:* users:(("xray",pid=1,fd=1))\n'; }
[ ! -f /tmp/f3x-rerun-xui-active ] && [ ! -f /tmp/f3x-rerun-sub-active ] && ok "re-run setup: both services start stopped" || bad "re-run setup: both services start stopped"
if start_xui >/tmp/f3x-rerun-start.out 2>&1; then
  ok "re-run: start_xui starts a stopped x-ui and the panel answers"
else
  bad "re-run: start_xui starts a stopped x-ui and the panel answers (got [$(cat /tmp/f3x-rerun-start.out)])"
fi
[ -f /tmp/f3x-rerun-xui-active ] && ok "re-run: x-ui is active after start_xui" || bad "re-run: x-ui is active after start_xui"
F3X_TUNNEL_HOST=vpn.example.com F3X_XUI_DB="$XUI_DB" F3X_INBOUND_ID=9 F3X_XHTTP_PORT=13088 F3X_SUB_HOST=sub.vpn.example.com F3X_SUB_SCHEME=http python3 sub_rewrite.py 18096 >/dev/null 2>&1 &
SUB_PID=$!
wait_port 18096
if deploy_sub_service >/tmp/f3x-rerun-deploy.out 2>&1; then
  ok "re-run: deploy_sub_service deploys the rewrite service"
else
  bad "re-run: deploy_sub_service deploys the rewrite service (got [$(cat /tmp/f3x-rerun-deploy.out)])"
fi
[ -f /tmp/f3x-rerun-sub-active ] && ok "re-run: rewrite service is active after deploy" || bad "re-run: rewrite service is active after deploy"
[ "$(curl -s --max-time 2 "http://127.0.0.1:18096/health" 2>/dev/null)" = "ok" ] && ok "re-run: rewrite /health answers ok after deploy" || bad "re-run: rewrite /health answers ok after deploy"
if verify_services >/tmp/f3x-rerun-verify.out 2>&1; then
  ok "re-run: the final gate (verify_services) passes"
else
  bad "re-run: the final gate (verify_services) passes (got [$(cat /tmp/f3x-rerun-verify.out)])"
fi
save_state
if cmd_status >/tmp/f3x-rerun-status.out 2>&1; then
  if grep -q "All checks passed" /tmp/f3x-rerun-status.out; then
    ok "re-run: status checks pass after the start + deploy"
  else
    bad "re-run: status checks pass after the start + deploy (got [$(cat /tmp/f3x-rerun-status.out)])"
  fi
else
  bad "re-run: status checks pass after the start + deploy (cmd_status failed)"
fi
kill $PANEL_PID $SUB_PID 2>/dev/null; wait $PANEL_PID $SUB_PID 2>/dev/null
unset -f systemctl journalctl ss
unset XUI_DB TUNNEL_HOST PANEL_HOST SUB_HOST TUNNEL_NAME XHTTP_PORT PANEL_PORT SUB_PORT SUB_REWRITE_PORT PANEL_SCHEME SUB_SCHEME INBOUND_ID XHTTP_MODE VLESS_ENC STATE SUB_UNIT
rm -f /tmp/f3x-rerun.db /tmp/f3x-rerun-sub.service /tmp/f3x-rerun-systemctl.log /tmp/f3x-rerun-xui-active /tmp/f3x-rerun-sub-active
# 31d. Template: saved on a fresh tarball install, found from the
# installed command (v0.4.1).
FAKE_TARBALL=/tmp/f3x-tarball; rm -rf "$FAKE_TARBALL"; mkdir -p "$FAKE_TARBALL"
cp sub_rewrite.py "$FAKE_TARBALL/sub_rewrite.py"
cp install.sh "$FAKE_TARBALL/install.sh"
export XUI_DB=/tmp/f3x-tarball.db TUNNEL_HOST=vpn.example.com PANEL_HOST=panel.vpn.example.com SUB_HOST=sub.vpn.example.com TUNNEL_NAME=filter3xui XHTTP_PORT=13088 PANEL_PORT=2053 SUB_PORT=2097 SUB_REWRITE_PORT=18097 PANEL_SCHEME=http SUB_SCHEME=http
rm -f "$XUI_DB"
python3 - <<'PYEOF'
import json, sqlite3
db = sqlite3.connect("/tmp/f3x-tarball.db")
db.execute("CREATE TABLE settings(key TEXT PRIMARY KEY, value TEXT)")
db.execute("INSERT INTO settings VALUES(?,?)", ("subPath", "AbCdEfGhIjKlMnOp"))
db.execute("CREATE TABLE inbounds(id INTEGER PRIMARY KEY, port INTEGER, protocol TEXT, settings TEXT, stream_settings TEXT)")
settings = {"decryption": "none", "clients": [
    {"id": "11111111-2222-3333-4444-555555555555", "email": "main", "enable": True, "subId": "AAAAAAAAAAAAAAAA"},
]}
stream = {"network": "xhttp", "security": "none",
          "xhttpSettings": {"path": "11111111-2222-3333-4444-555555555555-vx", "host": "", "mode": "packet-up"}}
db.execute("INSERT INTO inbounds VALUES(?,?,?,?,?)",
           (9, 13088, "vless", json.dumps(settings), json.dumps(stream)))
db.commit()
PYEOF
D=/tmp/f3x-tarball-state; rm -rf "$D"; mkdir -p "$D"
STATE="$D/state.env"
SUB_UNIT=/tmp/f3x-tarball-sub.service
rm -f "$SUB_UNIT" /tmp/f3x-tarball-systemctl.log
export INBOUND_ID=9 XHTTP_MODE=packet-up VLESS_ENC=none
systemctl() { echo "systemctl $*" >> /tmp/f3x-tarball-systemctl.log; return 0; }
export -f systemctl
F3X_TUNNEL_HOST=vpn.example.com F3X_XUI_DB="$XUI_DB" F3X_INBOUND_ID=9 F3X_XHTTP_PORT=13088 F3X_SUB_HOST=sub.vpn.example.com F3X_SUB_SCHEME=http python3 sub_rewrite.py 18097 >/dev/null 2>&1 &
SUB_PID=$!
wait_port 18097
if bash -c 'source /tmp/filter3xui-funcs.sh; D="$1"; STATE="$2"; SUB_UNIT="$3"; XUI_DB="$4"; deploy_sub_service' "$FAKE_TARBALL/install.sh" "$D" "$STATE" "$SUB_UNIT" "$XUI_DB" >/tmp/f3x-tarball-deploy.out 2>&1; then
  ok "fresh tarball: deploy_sub_service runs from the tarball"
else
  bad "fresh tarball: deploy_sub_service runs from the tarball (got [$(cat /tmp/f3x-tarball-deploy.out)])"
fi
[ -f "$D/sub-rewrite-template.py" ] && ok "fresh tarball install saves sub-rewrite-template.py in the state dir" || bad "fresh tarball install saves sub-rewrite-template.py in the state dir"
TEMPLATE_FOUND=$(bash -c 'source /tmp/filter3xui-funcs.sh; D="$1"; sub_rewrite_template_path' "/usr/local/bin/filter3xui" "$D" 2>/dev/null)
[ "$TEMPLATE_FOUND" = "$D/sub-rewrite-template.py" ] && ok "re-run from /usr/local/bin/filter3xui finds the saved template" || bad "re-run from /usr/local/bin/filter3xui finds the saved template (got [$TEMPLATE_FOUND])"
kill $SUB_PID 2>/dev/null; wait $SUB_PID 2>/dev/null
unset -f systemctl
unset XUI_DB TUNNEL_HOST PANEL_HOST SUB_HOST TUNNEL_NAME XHTTP_PORT PANEL_PORT SUB_PORT SUB_REWRITE_PORT PANEL_SCHEME SUB_SCHEME INBOUND_ID XHTTP_MODE VLESS_ENC STATE SUB_UNIT
rm -f /tmp/f3x-tarball.db /tmp/f3x-tarball-sub.service /tmp/f3x-tarball-systemctl.log
rm -rf "$FAKE_TARBALL" "$D"
# 31e. The final gate and status report a stopped service loudly, with
# what to do (v0.4.1).
export PANEL_PORT=18093 SUB_REWRITE_PORT=18096 PANEL_SCHEME=http
systemctl() { return 1; }
journalctl() { return 0; }
if verify_services >/tmp/f3x-31e-verify.out 2>&1; then
  bad "verify_services must fail when x-ui is stopped"
else
  grep -q "final check: x-ui.service is not active" /tmp/f3x-31e-verify.out \
    && grep -q "sudo systemctl start x-ui.service" /tmp/f3x-31e-verify.out \
    && ok "verify_services fails loudly with the remedy when x-ui is stopped" \
    || bad "verify_services fails loudly with the remedy when x-ui is stopped (got [$(cat /tmp/f3x-31e-verify.out)])"
fi
D=/tmp/f3x-31e; rm -rf "$D"; mkdir -p "$D"
STATE="$D/state.env"
save_state
if cmd_status >/tmp/f3x-31e-status.out 2>&1; then
  if grep -q "FAIL 3x-ui panel service" /tmp/f3x-31e-status.out \
    && grep -q "x-ui is stopped: sudo systemctl start x-ui.service" /tmp/f3x-31e-status.out \
    && grep -q "sudo filter3xui deploy-sub" /tmp/f3x-31e-status.out; then
    ok "status reports a stopped service with what to do"
  else
    bad "status reports a stopped service with what to do (got [$(cat /tmp/f3x-31e-status.out)])"
  fi
else
  bad "status reports a stopped service with what to do (cmd_status failed)"
fi
unset -f systemctl journalctl
unset PANEL_PORT SUB_REWRITE_PORT PANEL_SCHEME STATE
rm -rf /tmp/f3x-31e
# 31f. The deploy-sub command exists (dispatch, menu, help).
grep -q 'deploy-sub)   cmd_deploy_sub' install.sh && ok "dispatch has a deploy-sub command" || bad "dispatch has a deploy-sub command"
grep -q '11) cmd_deploy_sub' install.sh && ok "menu has deploy-sub (11)" || bad "menu has deploy-sub (11)"
grep -q 'deploy-sub     Deploy (or redeploy) just the subscription rewrite' install.sh && ok "help lists deploy-sub" || bad "help lists deploy-sub"

# 32. v0.4.2: the panel's own subscription works via subURI.
# 32a. set_panel_sub_uri writes the exact expected value (host + live
# subPath, trailing slash) as a plain string, and is idempotent.
export XUI_DB=/tmp/f3x-suburi.db SUB_HOST=sub.vpn.example.com
rm -f "$XUI_DB"
python3 -c 'import sqlite3; db=sqlite3.connect("/tmp/f3x-suburi.db"); db.execute("CREATE TABLE settings(key TEXT PRIMARY KEY, value TEXT)"); db.execute("INSERT INTO settings VALUES(?,?)", ("subPath", "AbCdEfGhIjKlMnOp")); db.commit()'
[ "$(sub_uri_base)" = "https://sub.vpn.example.com/AbCdEfGhIjKlMnOp/" ] && ok "sub_uri_base is https://<sub-host>/<subPath>/ with trailing slash" || bad "sub_uri_base is https://<sub-host>/<subPath>/ with trailing slash (got [$(sub_uri_base)])"
if set_panel_sub_uri >/tmp/f3x-32a.out 2>&1; then
  ok "set_panel_sub_uri succeeds on a stub DB"
else
  bad "set_panel_sub_uri succeeds on a stub DB (got [$(cat /tmp/f3x-32a.out)])"
fi
[ "$(db_sub_uri)" = "https://sub.vpn.example.com/AbCdEfGhIjKlMnOp/" ] && ok "db_sub_uri reads back the exact expected value" || bad "db_sub_uri reads back the exact expected value (got [$(db_sub_uri)])"
RAW=$(python3 -c 'import sqlite3; print(sqlite3.connect("/tmp/f3x-suburi.db").execute("SELECT value FROM settings WHERE key=\"subURI\"").fetchone()[0])')
[ "$RAW" = "https://sub.vpn.example.com/AbCdEfGhIjKlMnOp/" ] && ok "subURI is stored as a plain string (not JSON-encoded)" || bad "subURI is stored as a plain string (got [$RAW])"
if set_panel_sub_uri >/tmp/f3x-32a2.out 2>&1 && grep -q "already points at the rewrite service" /tmp/f3x-32a2.out; then
  ok "set_panel_sub_uri is idempotent (second run skips the write)"
else
  bad "set_panel_sub_uri is idempotent (got [$(cat /tmp/f3x-32a2.out)])"
fi
panel_sub_fixed && ok "panel_sub_fixed is true after the write" || bad "panel_sub_fixed is true after the write"
# 32b. An empty or missing subPath falls back to /sub/.
python3 -c 'import sqlite3; db=sqlite3.connect("/tmp/f3x-suburi.db"); db.execute("DELETE FROM settings WHERE key=\"subPath\""); db.execute("DELETE FROM settings WHERE key=\"subURI\""); db.commit()'
[ "$(sub_uri_base)" = "https://sub.vpn.example.com/sub/" ] && ok "sub_uri_base falls back to /sub/ when the DB has no subPath" || bad "sub_uri_base falls back to /sub/ (got [$(sub_uri_base)])"
if set_panel_sub_uri >/tmp/f3x-32b.out 2>&1 && [ "$(db_sub_uri)" = "https://sub.vpn.example.com/sub/" ]; then
  ok "set_panel_sub_uri writes the /sub/ fallback"
else
  bad "set_panel_sub_uri writes the /sub/ fallback (got [$(db_sub_uri)], out [$(cat /tmp/f3x-32b.out)])"
fi
# 32c. A failed write warns LOUDLY (never silently) and names the fallback.
export XUI_DB=/tmp/f3x-suburi-missing.db
rm -f "$XUI_DB"
if set_panel_sub_uri >/tmp/f3x-32c.out 2>&1; then
  bad "set_panel_sub_uri must fail when the DB is missing"
else
  if grep -q "sudo filter3xui clients" /tmp/f3x-32c.out && grep -q "could not set the panel's subscription URL" /tmp/f3x-32c.out; then
    ok "set_panel_sub_uri fails loudly with the fallback when the DB is missing"
  else
    bad "set_panel_sub_uri fails loudly with the fallback (got [$(cat /tmp/f3x-32c.out)])"
  fi
fi
panel_sub_fixed && bad "panel_sub_fixed must be false when subURI is not set" || ok "panel_sub_fixed is false when subURI is not set"
# 32d. A locked DB: the write waits out the lock (busy timeout) and
# succeeds. The lock is held by a background writer that signals when
# the lock is actually held.
export XUI_DB=/tmp/f3x-suburi.db
python3 -c 'import sqlite3; db=sqlite3.connect("/tmp/f3x-suburi.db"); db.execute("DELETE FROM settings WHERE key=\"subURI\""); db.commit()'
rm -f /tmp/f3x-lock-held
python3 -c '
import sqlite3, time
db = sqlite3.connect("/tmp/f3x-suburi.db")
db.execute("BEGIN IMMEDIATE")
open("/tmp/f3x-lock-held", "w").close()
time.sleep(2)
db.commit()
' &
LOCK_PID=$!
for _ in $(seq 1 50); do [ -f /tmp/f3x-lock-held ] && break; sleep 0.1; done
if F3X_SUBURI_DB_TIMEOUT=10 F3X_SUBURI_RETRIES=3 set_panel_sub_uri >/tmp/f3x-32d.out 2>&1 && [ "$(db_sub_uri)" = "https://sub.vpn.example.com/sub/" ]; then
  ok "set_panel_sub_uri waits out a short DB lock and succeeds"
else
  bad "set_panel_sub_uri waits out a short DB lock and succeeds (got [$(db_sub_uri)], out [$(cat /tmp/f3x-32d.out)])"
fi
wait $LOCK_PID 2>/dev/null
rm -f /tmp/f3x-lock-held
# 32e. A lock held past the retry budget fails LOUDLY with the fallback,
# and the value stays unset.
python3 -c 'import sqlite3; db=sqlite3.connect("/tmp/f3x-suburi.db"); db.execute("DELETE FROM settings WHERE key=\"subURI\""); db.commit()'
rm -f /tmp/f3x-lock-held2
python3 -c '
import sqlite3, time
db = sqlite3.connect("/tmp/f3x-suburi.db")
db.execute("BEGIN IMMEDIATE")
open("/tmp/f3x-lock-held2", "w").close()
time.sleep(6)
db.commit()
' &
LOCK_PID=$!
for _ in $(seq 1 50); do [ -f /tmp/f3x-lock-held2 ] && break; sleep 0.1; done
if F3X_SUBURI_DB_TIMEOUT=1 F3X_SUBURI_RETRIES=2 set_panel_sub_uri >/tmp/f3x-32e.out 2>&1; then
  bad "set_panel_sub_uri must fail when the DB stays locked past the retry budget"
else
  if grep -q "sudo filter3xui clients" /tmp/f3x-32e.out && [ -z "$(db_sub_uri)" ]; then
    ok "a lock held past the budget fails loudly with the fallback, value stays unset"
  else
    bad "a lock held past the budget fails loudly (got [$(cat /tmp/f3x-32e.out)], value [$(db_sub_uri)])"
  fi
fi
kill $LOCK_PID 2>/dev/null; wait $LOCK_PID 2>/dev/null
rm -f /tmp/f3x-lock-held2
# 32f. The install points the panel sub at the rewrite service after
# step 9 (deploy_sub_service), and deploy-sub does the same.
STEP9_LINE=$(grep -n 'deploy_sub_service ||' install.sh | head -1 | cut -d: -f1)
VERIFY_LINE=$(grep -n 'verify_services || return 1' install.sh | head -1 | cut -d: -f1)
if sed -n "${STEP9_LINE},${VERIFY_LINE}p" install.sh | grep -q 'set_panel_sub_uri'; then
  ok "install sets the panel subURI after step 9 (before the final gate)"
else
  bad "install sets the panel subURI after step 9"
fi
if sed -n '/^cmd_deploy_sub()/,/^}/p' install.sh | grep -q 'set_panel_sub_uri'; then
  ok "deploy-sub also points the panel sub at the rewrite service"
else
  bad "deploy-sub also points the panel sub at the rewrite service"
fi
# 32g. show/summary notes the panel sub works when subURI is set, and
# that it does not work when it is not.
D=/tmp/f3x-32g; rm -rf "$D"; mkdir -p "$D"
STATE="$D/state.env"
export TUNNEL_HOST=vpn.example.com PANEL_HOST=panel.vpn.example.com PANEL_PORT=2053 PANEL_SCHEME=http CLIENT_SUBID=AAAAAAAAAAAAAAAA VLESS_UUID=11111111-2222-3333-4444-555555555555 XHTTP_MODE=packet-up VLESS_ENC=none
python3 -c 'import sqlite3; db=sqlite3.connect("/tmp/f3x-suburi.db"); db.execute("INSERT OR REPLACE INTO settings VALUES(?,?)", ("subURI", "https://sub.vpn.example.com/sub/")); db.commit()'
save_state
XUI_RESULT=/tmp/f3x-32g-result.env
printf 'XUI_USERNAME=davang\nXUI_PASSWORD=testpass123\nXUI_PANEL_PORT=2053\nXUI_WEB_BASE_PATH=/AbCdEfGh/\n' > "$XUI_RESULT"
OUT=$(print_summary 2>&1)
if echo "$OUT" | grep -q "panel's own subscription URL now works"; then
  ok "summary notes the panel sub works when subURI is set"
else
  bad "summary notes the panel sub works when subURI is set (got [$OUT])"
fi
python3 -c 'import sqlite3; db=sqlite3.connect("/tmp/f3x-suburi.db"); db.execute("DELETE FROM settings WHERE key=\"subURI\""); db.commit()'
OUT=$(print_summary 2>&1)
if echo "$OUT" | grep -q "panel's own subscription URL does NOT work yet"; then
  ok "summary notes the panel sub does not work when subURI is not set"
else
  bad "summary notes the panel sub does not work when subURI is not set (got [$OUT])"
fi
unset XUI_DB SUB_HOST TUNNEL_HOST PANEL_HOST PANEL_PORT PANEL_SCHEME CLIENT_SUBID VLESS_UUID XHTTP_MODE VLESS_ENC STATE XUI_RESULT D
rm -rf /tmp/f3x-32g /tmp/f3x-32g-result.env /tmp/f3x-suburi.db /tmp/f3x-suburi-missing.db

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
