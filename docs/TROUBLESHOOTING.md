# Troubleshooting

## `install` stops: "port 2053 is already in use"

Something other than x-ui holds the panel port. The installer names
the process. Free the port, or edit the port in
`~/filter3xui/state.env` (PANEL_PORT) and re-run. The installer never
kills anything by itself. (Since v0.2.3 a port held by the x-ui
process itself is accepted — the installer stops/restarts that
process — so this error can no longer be triggered by the panel's
own port.)

## `install` stops: "3x-ui panel did not come up on :<port>"

The panel is almost certainly running on a different port: the
upstream installer keeps an existing install's panel port (webPort)
instead of applying the requested one. Since v0.2.2 the installer
detects the existing install first, prints its real panel port, and
uses that port for the wait, the tunnel ingress and the summary — so
re-running the install picks the right port by itself. Since v0.2.3
it also detects whether the panel serves HTTP or HTTPS (a
pre-existing install with SSL serves HTTPS only) and uses the right
scheme for the wait and the API calls; for an HTTPS-only panel the
tunnel ingress is updated to https:// with No TLS Verify. If you
still see this, run `sudo filter3xui status` (the command is
installed before the panel wait since v0.2.2) and check the journal:
`journalctl -u x-ui --no-pager -n 50` — the line "Web server running
HTTPS on [::]:<port>" tells you the real port.

## `install` warns: "subscription port 2096 is taken"

Outdated: the installer (v0.1.3+) picks a free subscription port
automatically (first free in 2097–2120) and writes it into the 3x-ui DB
before the first start. Since v0.2.3 it also keeps the subscription
port the running x-ui already holds instead of bumping it to the next
free one on every re-run. If you still see this, the DB port and the
running port disagree — re-run the one-line install: it keeps the
database and panel credentials, moves the subscription port, and
restarts.

## "no zone on this Cloudflare account matches <hostname>"

The API token belongs to a different Cloudflare account than the one
holding your domain. Check the account name the installer printed
during token validation, and that the domain is on that account
(Cloudflare dashboard → the domain must be Active). Or create the API
token on the account that holds the domain.

## Cloudflare API error: "Invalid access token" / 403

The token is wrong, expired, or lacks a permission. It needs all three:
Zone | Zone Settings | Read, Zone | DNS | Edit, Account | Cloudflare
Tunnel | Edit. Create a fresh one from the prefilled link (the three
permissions are already filled in, just press Create Token):
https://dash.cloudflare.com/profile/api-tokens?permissionGroupKeys=%5B%7B%22key%22%3A%22zone%22%2C%22type%22%3A%22read%22%7D%2C%7B%22key%22%3A%22dns%22%2C%22type%22%3A%22edit%22%7D%2C%7B%22key%22%3A%22argotunnel%22%2C%22type%22%3A%22edit%22%7D%5D&accountId=*&zoneId=all&name=filter3xui
and re-run the install — the token is asked for again on every
run, it is never stored.

## Cloudflare API error: "Missing X-Auth-Key, X-Auth-Email or Authorization headers"

A v0.2.3 bug, fixed in 0.2.4: the installer forgot the API token
before the post-install ingress re-PUT, so Cloudflare got an empty
Authorization header. Upgrade to 0.2.4 (re-run the one-command
install) — the token is now kept until the install is fully done, and
the panel scheme is detected from the running panel before the
Cloudflare setup, so the first ingress PUT already uses the right
scheme for the panel rule.

## "no /etc/x-ui/install-result.env — is 3x-ui installed?"

The 3x-ui on this server was installed by hand (not by this
installer), so the file never existed, and the upstream re-install
does not create it. Since 0.2.4 the installer handles that: it reads
the panel username from the 3x-ui DB, generates a fresh password, sets
it in the DB and writes the file (mode 600), so the summary prints a
real username and password. If it still warns, the DB has no panel
user at all — log in to the panel once in a browser and check that an
admin user exists, then re-run the install.

## Re-running the install after a successful one

Since 0.2.4 a re-run reuses the existing XHTTP inbound on its port
instead of failing on "port 13088 is already in use": it adopts the
stored inbound (client UUID and subId included), so the printed link
stays the same. If the port holds an inbound with different settings
(e.g. an old ML-KEM / stream-one inbound), the install stops and says
so — remove that inbound in the panel UI, or re-run with another
XHTTP port.

## "could not create tunnel <name>"

A tunnel with that name already exists on the account. Pick another
name (re-run with `TUNNEL_NAME=another-name`) or delete the old tunnel
in the dashboard (Zero Trust → Networks → Tunnels) and re-run. On a
re-run the installer reuses the tunnel already recorded in
`~/filter3xui/state.env` (TUNNEL_ID), so this only happens for a new
name.

## "panel API unreachable — create the XHTTP inbound by hand"

The installer could not log in to the panel API (the API path differs
between 3x-ui versions). The panel itself is installed and usable.
Create the inbound in the panel UI (Inbounds → Add):

- Protocol VLESS, Port = the XHTTP port from `sudo filter3xui show`,
  Listen 127.0.0.1
- Transmission: XHTTP, Path `<uuid>-vx`, Mode `packet-up`
- Flow: leave empty (no Vision on XHTTP — Xray rejects it)
- VLESS Encryption: `none` (plain VLESS — the proven settings)
- Sniffing on, destOverride http, tls, quic
- Add a client; its UUID must be the VLESS_UUID in state.env (or update
  state.env with the new UUID and re-run `show` for the link)

## "the panel stored different settings than requested"

After creating the inbound, the installer reads it back from the panel
DB and prints `stored inbound: decryption=..., mode=...`. If either is
not `none` / `packet-up`, the panel stored something else than the
proven settings. Check the inbound in the panel UI (Inbounds → the
filter3xui-xhttp inbound): set Decryption to `none` and XHTTP Mode to
`packet-up`, save, and restart the panel. Do not test with the old link
until `sudo filter3xui show` prints `mode=packet-up`.

## Tunnel service fails: "Registered tunnel connection" never appears

Check the log: `journalctl -u filter3xui-tunnel.service -n 50`.
Common causes: wrong run token (re-run `sudo filter3xui tunnel-setup`
and paste the token from Tunnels → filter3xui → Configure), or the
tunnel's public hostname has no ingress rule (dashboard → the tunnel →
Public Hostname → `<hostname>` → `http://127.0.0.1:<xhttp-port>`; the
panel hostname must have one too, pointing at the panel port).
Since 0.2.5 the installer and `status` no longer grep only the last
50 / 100 journal lines for the registration line: it is logged once,
at process start, so a tunnel connected from an earlier run was
wrongly reported as failed ("tunnel has not registered yet" while the
API showed it healthy). The check now looks at the current cloudflared
process's own journal entries, and the install waits up to 60s. If it
still warns, the tunnel really has not connected — check the token and
the ingress rules above.

## The client never connects, but the tunnel is up

1. In v2rayNG/Hiddify, fully disconnect and reconnect (a stale xmux
   session after a server-side restart hangs silently).
2. Check the inbound is listening: `ss -tln | grep 1308`.
3. Check the panel: the inbound must show as running, and the client
   must exist with the same UUID as the link.
4. Check `sudo filter3xui show` prints `mode=packet-up` in the link.
5. Do NOT test with SFA — sing-box has no XHTTP, in any version.

## A link copied from the panel UI does not work

Expected — the panel's own links never work behind a tunnel. The
panel builds links for a DIRECT connection: its access hostname
(the panel hostname), the inbound's raw port (13088, localhost-only),
and an empty `security` (no TLS, no SNI, no Host, no fingerprint —
because TLS ends at the Cloudflare edge, not at Xray). It also uses
path=<client-uuid>-vx per client, but the xhttp path is an
inbound-level setting shared by all clients, so that is wrong for
every client but the main one.

No panel setting fixes this (verified against the 3x-ui v3.12 source):
the subscription generator always uses `inbound.Port` and takes
security/sni/fp only from the inbound's streamSettings; a per-inbound
Share address strategy = Custom, or the subDomain setting, changes
ONLY the host. Do NOT set webDomain — it installs a strict Host-header
check on the panel (wrong host → 403). Run this instead:

```bash
sudo filter3xui clients
```

It prints one working tunnel link per client of the XHTTP inbound
(tunnel hostname :443, `security=tls`, sni/host/fp, the inbound's
shared xhttp path). A client created in the panel UI appears on the
next run.

## The panel's own subscription shows a :2097 address (fixed in v0.4.2)

The panel's subscription is generated by the same code as its links,
so its configs carry the same three problems (panel hostname, raw
inbound port 13088, empty security) — and its address also carries the
sub port, which a tunnel cannot route by hostname (the edge listens on
443 only), so `https://<panel-host>:2097/sub/<subId>` can never work.
Since v0.4.2 the installer sets the panel's `subURI` setting to the
rewrite-service base (`https://<sub-host>/<subPath>/`): the panel's
BuildURLs uses subURI verbatim as the subscription base, so the sub URL
the panel shows is the working one on your own domain — copy it from
the panel and paste it in v2rayNG/Hiddify. If the panel still shows a
:2097 address, subURI was not set: run `sudo filter3xui deploy-sub`
(or re-run the install), which sets it and verifies it. The per-user
URL from `sudo filter3xui clients`
(`https://<sub-host>/<subPath>/<subId>`) is the same URL and always
works. A small local service on the server
(`filter3xui-sub.service`) fetches the panel's subscription on
localhost and rewrites every link to the tunnel form (tunnel hostname
:443, `security=tls`, sni/host/fp, the inbound's shared xhttp path).
If the sub URL returns 502, the rewrite service cannot reach the
panel's sub server: check `sudo systemctl status filter3xui-sub` and
`sudo journalctl -u filter3xui-sub -n 30`. (v0.3.0 used a Cloudflare
Worker for this; v0.4.0 replaced it with the local service, so no
Workers permission is needed and a v0.3.0 Worker, if one exists, is
unused and can be deleted from the Cloudflare dashboard.)

## The panel URL fails with ERR_SSL_VERSION_OR_CIPHER_MISMATCH

The panel hostname is a THIRD-level subdomain (e.g.
`panel.x3.example.com` under `x3.example.com`). Cloudflare's free
Universal SSL wildcard (`*.example.com`) covers only ONE label below
the zone apex, so the edge has no valid certificate for a third-level
name and the browser's TLS handshake fails. A certificate on the panel
itself (the origin) does NOT fix this — the browser's TLS is with
Cloudflare's edge. Fix: rename the panel to a SECOND-level hostname
in the same zone (e.g. `x3panel.example.com`), then update the tunnel
ingress and the DNS record to the new name. The installer warns about
this at install time (a warning, not a refusal — a paid Advanced
Certificate covers deeper names). If the installer was already run
with the old name, update `PANEL_HOST=` in `~/filter3xui/state.env`
before re-running, or it recreates the old hostname.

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

## Panel API login fails: "could not log in ... (tried //.../ and /managepanel)"

A v0.2.4 bug, fixed in 0.2.5: when the installer rebuilt
install-result.env from the 3x-ui DB, it wrote the web base path
verbatim, WITH slashes ("/base/"), while the upstream installer writes
it without. The login then requested `//base//csrf-token`, which Go's
web server 301-redirects and curl never followed, so no token was
minted and both the real base path and /managepanel failed. Since
0.2.5 the file is written without slashes, the login reads the base
path stripped, and every panel call follows redirects — so a file
already written with slashes (by a 0.2.4 run) still logs in on the
next run with no edit. Upgrade to 0.2.5 (re-run the one-command
install); do not edit the file by hand.
