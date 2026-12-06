# filter3xui — 3x-ui panel with VLESS-XHTTP over a Cloudflare named tunnel

MHSanaei 3x-ui (Xray core) with a VLESS-XHTTP inbound served through a
Cloudflare named tunnel (Argo). The server IP never appears anywhere, and
configs are built directly in the panel.

```
phone ──▶ vpn.example.com ──▶ Cloudflare ──▶ named tunnel ──▶ cloudflared
      ──▶ 3x-ui XHTTP inbound (127.0.0.1:13088) ──▶ internet
```

One script does the whole journey: it asks for a Cloudflare API token
and the public hostnames, creates the named tunnel and both DNS records
by API, installs 3x-ui, creates the XHTTP inbound, starts cloudflared,
and prints the panel URL with username/password plus the client config
link. No information is assumed — everything the installer needs is
asked for, or fetched from the API, during the run.

## Why 3x-ui and not s-ui?

s-ui runs on sing-box, and sing-box has no XHTTP in any version. 3x-ui
runs on Xray, which has XHTTP. So the Chinese-tutorial method (XHTTP over
a Cloudflare tunnel) needs the 3x-ui panel.

## Install

On the server (root):

```
curl -fsSL https://github.com/davang4/filter3xui/archive/refs/heads/main.tar.gz | tar xz
cd filter3xui-main && sudo bash install.sh install
```

Then `sudo filter3xui` opens the numbered menu. The installer asks, in
order:

1. **Cloudflare API token** (hidden prompt). It is used once to create
   the tunnel + DNS and is never stored, printed or logged. Open this
   link — it prefills the three permissions, just press Create Token:
   https://dash.cloudflare.com/profile/api-tokens?permissionGroupKeys=%5B%7B%22key%22%3A%22zone%22%2C%22type%22%3A%22read%22%7D%2C%7B%22key%22%3A%22dns%22%2C%22type%22%3A%22edit%22%7D%2C%7B%22key%22%3A%22argotunnel%22%2C%22type%22%3A%22edit%22%7D%5D&accountId=*&zoneId=all&name=filter3xui
   with these permissions:
   - Zone | Zone Settings | Read
   - Zone | DNS | Edit
   - Account | Cloudflare Tunnel | Edit
   - Zone Resources: Include — All zones (or the zone of your domain).

   The installer validates the token live (zones list) and shows the
   Cloudflare account name. Leave it empty to skip the API path (see
   below).
2. **XHTTP hostname** (required — no default; type your own domain,
   e.g. `vpn.example.com`).
3. **Tunnel name** (default `filter3xui`; pressing Enter keeps it).
4. **Panel hostname** (default `panel.<xhttp-hostname>`, e.g.
   `panel.vpn.example.com`). Note: if the XHTTP hostname is itself a
   subdomain (e.g. `x3.example.com`), the default
   `panel.x3.example.com` is a THIRD-level name — Cloudflare's free
   Universal SSL wildcard does NOT cover it, so the panel URL fails in
   the browser with ERR_SSL_VERSION_OR_CIPHER_MISMATCH. The installer
   warns and suggests the sibling name (`x3panel.example.com`).
5. **Panel port** (default 2053) and **XHTTP port** (default: first
   free port in 13088–13099). If a 3x-ui is already on the server, the
   installer shows its real panel port first and keeps it — the
   upstream installer ignores a different requested port. A port held
   by the x-ui process itself is accepted (the installer stops and
   restarts it); only a port held by something else stops the install.

Everything else is generated: the VLESS UUID, the panel credentials
(upstream installer), the subscription port (a free one — see below).

Non-interactive runs use environment variables instead of prompts:
`CF_API_TOKEN`, `TUNNEL_HOST`, `TUNNEL_NAME`, `PANEL_HOST`,
`PANEL_PORT`, `XHTTP_PORT`. A run without `TUNNEL_HOST` fails; a run
without `CF_API_TOKEN` installs panel-only (see below).

## What the installer does with the API token

- Lists zones and matches the longest zone that is a suffix of your
  hostname (the domain must be on the account the token belongs to).
- Creates the named tunnel (or reuses the one already in state on a
  re-run) and sets its ingress in one PUT — the ingress PUT replaces
  the whole config, so the list is always complete:
  `<xhttp-host>` → `http://127.0.0.1:<xhttp-port>`,
  `<panel-host>` → `http://127.0.0.1:<panel-port>` (or `https://`
  with No TLS Verify when the panel serves HTTPS only, e.g. a
  pre-existing install with SSL — the scheme is detected from the
  running panel before the first PUT),
  `<sub-host>` → `http://127.0.0.1:<rewrite-port>` (the local
  subscription rewrite service, `filter3xui-sub.service`),
  plus an `http_status:404` catch-all.
- Runs the local subscription rewrite service (sub_rewrite.py, Python
  standard library only) as a systemd service on the server; it fetches
  the panel's subscription on localhost and rewrites it into correct
  tunnel configs (see Clients). No Cloudflare Worker is used — the
  subscription lives on your own domain.
- Fetches the tunnel run token from the API and writes it to
  `~/filter3xui/tunnel-token.env` (mode 600) without ever printing it.
- Creates (or updates) all three proxied DNS CNAMEs pointing at
  `<tunnel-id>.cfargotunnel.com`.

## No API token? Two fallbacks, in order

1. **Dashboard tunnel run token.** The installer prints the exact
   dashboard steps (tunnel name, both hostnames and services) and
   asks for the run token at a hidden prompt. You create the tunnel +
   DNS in the dashboard yourself; the installer then starts
   cloudflared for you.
2. **Panel only.** Leave the run-token prompt empty: the panel and the
   inbound are installed, and the final summary tells you to run
   `sudo filter3xui tunnel-setup` later. The panel install never
   blocks on the tunnel.

## What you get at the end

```
==================================================
 filter3xui is ready
--------------------------------------------------
 Panel:    https://panel.vpn.example.com/RoIzEiZWm30dSgvKY2/
 Username: G1VMeZfxwK
 Password: <from /etc/x-ui/install-result.env>
--------------------------------------------------
 Config:
 vless://<uuid>@vpn.example.com:443?type=xhttp&host=vpn.example.com&path=<uuid>-vx&security=tls&sni=vpn.example.com&mode=packet-up&fp=chrome#main
 Subscription:
 https://<sub-host>/<subPath>/<subId>
==================================================
```

`sudo filter3xui show` prints the same summary again. The panel URL
goes through the tunnel (https) when the tunnel is up; otherwise it
prints the direct `<scheme>://<server-ip>:<panel-port>/` address
(http, or https when the panel serves HTTPS only). A re-run after a
successful install reuses the existing XHTTP inbound on its port
instead of creating a second one, and a pre-existing 3x-ui without
`install-result.env` gets one: the installer reads the panel username
from the DB, generates a fresh password and writes the file.

## Clients

The installer creates the `filter3xui-xhttp` inbound. Add clients in the
panel (Inbounds → +). **Do NOT copy the link from the panel UI — it does
not work behind a tunnel.** The panel builds links for a direct
connection: its own access hostname, the inbound's raw port (13088,
localhost-only), and no TLS at all (security is empty, because TLS ends
at the Cloudflare edge, not at Xray). No panel setting fixes this — the
generated link's port is always `inbound.Port` and its security always
comes from the inbound's stream settings (3x-ui v3.12 source). Instead,
run:

```bash
sudo filter3xui clients
```

It prints one working tunnel link per client (tunnel hostname :443,
`security=tls`, sni/host/fp, the inbound's shared xhttp path), and each
client's subscription URL (`https://<sub-host>/<subPath>/<subId>`).
Add the subscription URL in v2rayNG/Hiddify and the app fetches the
correct config — a small local service on the server
(`filter3xui-sub.service`) fetches the panel's subscription on
localhost and rewrites it into the tunnel form. The subscription lives
on your own domain (the sub hostname), not on a Cloudflare address.
The panel's own subscription URL now shows the same working URL, too:
the installer sets the panel's `subURI` setting to the rewrite-service
base (`https://<sub-host>/<subPath>/`), so the sub you copy FROM THE
PANEL works — the same copy-paste workflow as s-ui. (The panel's own
LINKS still do not work behind a tunnel — wrong host, raw port, no TLS;
only the subscription was fixed.) A client added in the panel
appears on the next run. Client apps: **v2rayNG or
Hiddify**. XHTTP does NOT work in SFA/sing-box. The 3x-ui subscription
serves Xray JSON, not sing-box JSON.

## Three XHTTP facts that matter

- **Plain VLESS, no ML-KEM.** The inbound uses `decryption: "none"`.
- **mode is packet-up, not auto and not stream-one.** `auto` has
  confirmed bugs (xray-core #5635) and silently falls back to
  packet-up.
- **No Vision flow on XHTTP.** Xray rejects flow on XHTTP (error -1;
  3x-ui #4897).

Why plain + packet-up, and why not ML-KEM/stream-one: those exact
settings were phone-tested twice on 2026-12-04 (a standalone Xray test
and a direct restore, both working), while the panel-managed
ML-KEM/stream-one inbound never connected on the phone — and neither
did the panel-managed plain/packet-up inbound, for a reason that was
never identified. So the installer uses the proven settings, and after
creating the inbound it reads the stored inbound back from the panel
database and prints its decryption + mode, so a mismatch is visible
immediately instead of on the phone.

## Coexistence with filtersui (s-ui)

Separate panel port (2053), panel hostname, subscription port (a free
one in 2097–2120 — s-ui already holds 2096 on a shared server, and x-ui
exits entirely when its subscription server cannot bind), XHTTP port
(13088+), services (`x-ui` + `filter3xui-tunnel`), directories
(`/usr/local/x-ui`, `/etc/x-ui`, `~/filter3xui`), database
(`/etc/x-ui/x-ui.db`), and its own Cloudflare tunnel + DNS records.
The installer checks every port is free before binding and never
restarts sui-panel or touches `~/sui-vpn`. Uninstall removes only
filter3xui components and asks first.

## Commands

```
sudo filter3xui               numbered menu
sudo filter3xui install       the full journey (token + hostnames + tunnel + panel + link)
sudo filter3xui tunnel-setup  save a dashboard tunnel run token and start the tunnel
sudo filter3xui status        health: panel, XHTTP inbound, tunnel
sudo filter3xui show          panel URL + login, ports, tunnel hostname, client link
sudo filter3xui clients       working tunnel links + each client's subscription URL,
                              one per client of the XHTTP inbound
                              (the panel's own links do not work behind a tunnel)
sudo filter3xui backup        back up the 3x-ui DB + state on the server
sudo filter3xui restore       restore (lists on-server backups by number)
sudo filter3xui update-3xui  update 3x-ui (stops when already latest;
                              major jumps ask first)
sudo filter3xui uninstall     remove only filter3xui (asks first)
sudo filter3xui version       versions
```

A pre-change snapshot (DB + state, last 5 kept) is taken before install
and update.

## Honest caveat

XHTTP over a **named** tunnel is phone-proven. Still, install first on
a test server, never on the important server first.

Also: a 2026 field report says Iranian DPI extracts SNI on CDN-fronted
VLESS/WS and blocks such domains within ~24h despite clean-IP rotation.
Treat Cloudflare as a working but rotating fix, not a permanent one.
