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

# 2. Inbound payload builders produce valid JSON with the right shape.
export VLESS_UUID=11111111-2222-3333-4444-555555555555
export CLIENT_SUBID=AbCdEfGh12345678
export VLESS_SERVER_KEY='mlkem768:TESTSERVERKEY:600s'
export XHTTP_PORT=13088
# Source only the function definitions: strip the dispatch block at the end.
sed '/^# ---------------------------------------------------------------- dispatch$/,$d' install.sh > /tmp/filter3xui-funcs.sh
# shellcheck disable=SC1091
source /tmp/filter3xui-funcs.sh
if build_inbound_payload /tmp/inbound-mlkem.json \
  && python3 -c '
import json
b = json.load(open("/tmp/inbound-mlkem.json"))
s = json.loads(b["settings"]); t = json.loads(b["streamSettings"]); n = json.loads(b["sniffing"])
assert b["protocol"] == "vless" and b["listen"] == "127.0.0.1" and b["port"] == 13088
assert s["clients"][0]["flow"] == "", "Vision flow must be empty on XHTTP"
assert s["decryption"].startswith("mlkem768:"), "server key must be ML-KEM"
assert t["network"] == "xhttp" and t["xhttpSettings"]["mode"] == "stream-one"
assert t["xhttpSettings"]["path"] == "11111111-2222-3333-4444-555555555555-vx"
assert n["enabled"] is True
'; then ok "mlkem inbound payload shape"; else bad "mlkem inbound payload shape"; fi
if build_plain_inbound_payload /tmp/inbound-plain.json \
  && python3 -c '
import json
b = json.load(open("/tmp/inbound-plain.json"))
s = json.loads(b["settings"])
assert s["decryption"] == "none" and s["clients"][0]["flow"] == ""
'; then ok "plain inbound payload shape"; else bad "plain inbound payload shape"; fi

# 3. Client link: no Vision flow param, mode stream-one, TLS + SNI = hostname.
export TUNNEL_HOST=vpn.example.com VLESS_ENKEY='mlkem768:TESTCLIENTKEY:0rtt' VLESS_ENC=mlkem
LINK=$(client_link main)
case "$LINK" in
  *'flow='*) bad "client link must not carry a flow param" ;;
  *'type=xhttp'*'security=tls'*'sni=vpn.example.com'*'mode=stream-one'*) ok "client link shape" ;;
  *) bad "client link shape: $LINK" ;;
esac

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

# 7. xray binary resolution: 3.12 names it xray-linux-amd64, not xray.
mkdir -p /tmp/f3x-bin
printf '#!/bin/sh\necho "decryption: mlkem768:FAKESERVER:600s"\necho "encryption: mlkem768:FAKECLIENT:0rtt"\n' > /tmp/f3x-bin/xray-linux-amd64
chmod +x /tmp/f3x-bin/xray-linux-amd64
export XUI_BIN_DIR=/tmp/f3x-bin
KEYS=$(vlessenc_keys)
case "$KEYS" in
  'mlkem768:FAKESERVER:600s'*'mlkem768:FAKECLIENT:0rtt'*) ok "xray-linux-amd64 found, keys parsed" ;;
  *) bad "xray binary resolution: got [$KEYS]" ;;
esac
unset XUI_BIN_DIR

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
if grep -n 'echo.*VLESS_SERVER_KEY\|echo.*TUNNEL_TOKEN\|echo.*PANEL_PASS' install.sh >/dev/null; then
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
XUI_BIN=/tmp/f3x-fake-xui XUI_RESULT=/tmp/f3x-no-such-file reset_panel_credentials && ok "reset_panel_credentials is a no-op without result file" || bad "reset_panel_credentials is a no-op without result file"

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
