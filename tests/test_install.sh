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

# 5. No secret is echoed to stdout by save_state / show paths (static check).
if grep -n 'echo.*VLESS_SERVER_KEY\|echo.*TUNNEL_TOKEN\|echo.*PANEL_PASS' install.sh >/dev/null; then
  bad "a secret is echoed somewhere in install.sh"
else
  ok "no secret echoed in install.sh"
fi

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
