# Troubleshooting

## `install` stops: "port 2053 is already in use"

Something else holds the panel port. The installer names the process.
Free the port, or edit the port in `~/filter3xui/state.env` (PANEL_PORT)
and re-run. The installer never kills anything by itself.

## `install` warns: "subscription port 2096 is taken"

The 3x-ui subscription server cannot bind 2096. The XHTTP inbound is
unaffected. Change it in the panel: Panel Settings → Subscription →
Subscription Port → pick a free port (e.g. 2097) → restart the panel
from the panel UI. Record the new port in `~/filter3xui/state.env`
(SUB_PORT).

## "panel API unreachable — create the XHTTP inbound by hand"

The installer could not log in to the panel API (the API path differs
between 3x-ui versions). The panel itself is installed and usable.
Create the inbound in the panel UI (Inbounds → Add):

- Protocol VLESS, Port = the XHTTP port from `sudo filter3xui show`,
  Listen 127.0.0.1
- Transmission: XHTTP, Path `<uuid>-vx`, Mode `stream-one`
- Flow: leave empty (no Vision on XHTTP — Xray rejects it)
- VLESS Encryption: paste the server decryption key from
  `~/filter3xui/state.env` (VLESS_SERVER_KEY); if it is `none`, set
  Decryption to `none`
- Sniffing on, destOverride http, tls, quic
- Add a client; its UUID must be the VLESS_UUID in state.env (or update
  state.env with the new UUID and re-run `show` for the link)

## Tunnel service fails: "Registered tunnel connection" never appears

Check the log: `journalctl -u filter3xui-tunnel.service -n 50`.
Common causes: wrong run token (re-run `sudo filter3xui tunnel-setup`
and paste the token from Tunnels → filter3xui → Configure), or the
tunnel's public hostname has no ingress rule (dashboard → the tunnel →
Public Hostname → `<hostname>` → `http://127.0.0.1:<xhttp-port>`).

## The client never connects, but the tunnel is up

1. In v2rayNG/Hiddify, fully disconnect and reconnect (a stale xmux
   session after a server-side restart hangs silently).
2. Check the inbound is listening: `ss -tln | grep 1308`.
3. Check the panel: the inbound must show as running, and the client
   must exist with the same UUID as the link.
4. Do NOT test with SFA — sing-box has no XHTTP, in any version.

## App shows "connected" but nothing loads

Same symptom as the quick-tunnel XHTTP test: sessions establish and
pass a little traffic, then die. That points at the Cloudflare edge
killing the long-lived XHTTP stream, not at the config. Report the
exact symptom with the time it worked before dying; do not keep
re-installing — it will not change the outcome.

## `update-3xui` says "already the latest version"

That is the intended short-circuit: nothing is downloaded, restarted
or changed. A major-version jump asks first; answering no leaves the
current binary untouched. A pre-change snapshot is in
`~/filter3xui/backups/` before any real update.

## Panel exits at startup: `Error starting sub server: listen tcp :2096: bind: address already in use`

The 3x-ui subscription server shares the panel process: when its port is
taken (s-ui already holds 2096 on a shared server), x-ui exits entirely
and the panel never stays up — the web server comes up for a second and
then the process dies. The installer (v0.1.3+) picks a free subscription
port automatically and proves the panel answers before creating the
inbound. Repair an install broken by this clash by re-running the
one-line install: it keeps the database and panel credentials, moves the
subscription port to the first free port in 2097–2120, and restarts.

## Panel API login fails with 403 and an empty body

On 3x-ui 3.x the login is JSON + CSRF, not the old form POST. A bare
form POST is rejected 403 by the CSRF middleware before credentials are
checked, so the 403 does not mean a wrong password. The installer
(v0.1.4+) mints a CSRF token first (GET /<base>/csrf-token) and POSTs a
JSON body with the X-CSRF-Token header. Re-run the one-line install to
repair an install whose inbound was never created for this reason.
