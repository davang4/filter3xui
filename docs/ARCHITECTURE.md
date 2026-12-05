# Architecture

## The chain

```
phone (v2rayNG / Hiddify)
  -> https://<hostname> (e.g. vpn.example.com) :443
  -> Cloudflare edge (named tunnel, TLS terminates at the edge)
  -> cloudflared on the server (outbound-only, --protocol quic)
  -> 127.0.0.1:<xhttp-port>  (3x-ui Xray VLESS-XHTTP inbound)
  -> freedom outbound -> internet
```

The filtered VPS IP appears nowhere: not in DNS (the hostname is a CNAME
to `<tunnel-id>.cfargotunnel.com`), not in the client link, not in the
subscription. The XHTTP inbound listens on localhost only. The panel is
reached through the same tunnel at `https://panel.<hostname>/<base>/`.

## The install journey (v0.2.2)

`install` is the whole journey; nothing is assumed. It prompts, in
order, for a Cloudflare API token (hidden, used once, never stored),
the XHTTP hostname (required, no default), the tunnel name (default
`filter3xui`), the panel hostname (default `panel.<xhttp-host>`), the
panel port (2053) and the XHTTP port (first free in 13088–13099). On a
non-TTY run the same values come from `CF_API_TOKEN`, `TUNNEL_HOST`,
`TUNNEL_NAME`, `PANEL_HOST`, `PANEL_PORT`, `XHTTP_PORT`. When a 3x-ui
is already on the server, the installer first reads its real panel +
subscription ports from its DB and prints them; the existing panel
port becomes the prompt default and a stale preset from an earlier run
never overrides it — the upstream installer keeps an existing
install's panel port and ignores a different requested one. Port
checks exempt the x-ui process's own ports: a port held by x-ui (or
one of the existing install's panel/sub ports from the DB, when no
other process is identifiably holding it) is ours, so a re-run keeps
the existing panel and subscription ports instead of rejecting or
bumping them.

With the API token it then, by API:

1. Lists zones and matches the longest zone that is a suffix of the
   hostname (the domain must be on the token's account).
2. Creates the named tunnel (or reuses the one already in state on a
   re-run) and PUTs the full ingress: XHTTP hostname →
   `http://127.0.0.1:<xhttp-port>`, panel hostname →
   `http://127.0.0.1:<panel-port>`, plus an `http_status:404` catch-all.
   The ingress PUT replaces the whole config, so the list is always
   complete — never a single-hostname PUT.
3. Fetches the tunnel run token and writes it to
   `~/filter3xui/tunnel-token.env` (600) without ever printing it.
4. Creates (or updates) both proxied DNS CNAMEs.

Without an API token it falls back, in order, to a dashboard tunnel
run token (the installer prints the exact dashboard steps and asks for
the token at a hidden prompt), or to panel-only install with
`filter3xui tunnel-setup` later. The panel install never blocks on the
tunnel.

Then it installs 3x-ui (self-installing the `filter3xui` command first,
right after the pre-change snapshot, so a later abort still leaves
`filter3xui status` / `show` usable), fixes the subscription port and
the DB credentials, reads the actual panel port back from the DB and
uses it for everything downstream — the wait, the tunnel ingress
(re-applied by API when it changed), and the summary — detects
whether the panel serves HTTP or HTTPS (a pre-existing install with
SSL serves HTTPS only) and uses that scheme for the wait, the panel
API calls and the status check, updating the tunnel ingress to
https:// with No TLS Verify when the panel is HTTPS-only, creates
the VLESS-XHTTP inbound through the panel API, reads the stored
inbound back from the panel DB and prints its decryption + mode,
starts cloudflared, and prints the final summary: panel URL,
username, password, and the client config link.
`show` prints the same summary.

## Components on the server

| Component | Location | Notes |
| --- | --- | --- |
| 3x-ui panel | /usr/local/x-ui, /etc/x-ui/x-ui.db | service `x-ui.service`, port 2053 by default (an existing install keeps its own port — the installer reads it from the DB), random web base path, creds in /etc/x-ui/install-result.env (600) |
| Xray core | /usr/local/x-ui/bin/xray-linux-amd64 | bundled with the panel (3.12 names it xray-linux-amd64, not xray) |
| XHTTP inbound | inside the panel DB | VLESS, network xhttp, mode packet-up, path `<uuid>-vx`, decryption `none` (plain) |
| cloudflared | /usr/local/bin/cloudflared | service `filter3xui-tunnel.service`, token from ~/filter3xui/tunnel-token.env (600) |
| filter3xui state | ~/filter3xui/state.env (600) | ports, hostnames, tunnel name + id, UUID, inbound id, XHTTP_MODE |
| backups | ~/filter3xui-backup-*.tar.gz + ~/filter3xui/backups/pre-change-*.tar.gz | DB + state + tunnel token env, mode 600, last 5 pre-change kept |

## Why XHTTP, why this exact shape

- s-ui runs sing-box: no XHTTP in any version. 3x-ui runs Xray: XHTTP
  exists. That is the whole reason for a second panel.
- **Plain VLESS, no ML-KEM.** The inbound uses `decryption: "none"`.
  ML-KEM was the v0.1.x default and was removed in v0.2.0.
- **mode packet-up, not auto and not stream-one.** `auto` has confirmed
  bugs (xray-core #5635: auto+Reality version mismatch; Hiddify/sing-box
  #2082: auto silently falls back to packet-up).
- **No Vision flow on XHTTP.** Xray returns error -1 when a flow is set
  on an XHTTP inbound (3x-ui #4897). The ArgoSBX video's recipe lists
  `flow: xtls-rprx-vision` on the XHTTP inbound; current 3x-ui/Xray
  sources say that is the #1 misconfiguration.
- **Listen 127.0.0.1 only.** The inbound is reachable solely through the
  tunnel. Nothing new is exposed on the public IP.

### Why plain + packet-up: the phone evidence

The plain + packet-up config was phone-tested twice on 2026-12-04 and
worked both times: once as a standalone Xray test, once as a direct
restore after the panel was removed. The panel-managed ML-KEM /
stream-one inbound never connected on the phone — and neither did the
panel-managed plain / packet-up inbound, for a reason that was never
identified. So the installer uses the settings that are proven to work
when they reach the phone, and it verifies the stored inbound from the
panel DB (decryption + mode) right after creating it, so a panel that
stores something else is caught immediately instead of on the phone.
The client link carries no `encryption` param (exactly the proven
link) and its mode comes from state (`XHTTP_MODE`), never hardcoded.

## Coexistence with filtersui (s-ui)

- Ports are disjoint by construction and verified free before binding:
  panel 2053, sub first free in 2097–2120 (s-ui holds 2096), XHTTP first
  free in 13088–13099 (13087 is skipped: the old standalone test used it).
- Services are disjoint: `x-ui.service` + `filter3xui-tunnel.service`
  vs `sui-panel.service` and the s-ui tunnel units. The installer never
  restarts sui-panel.
- Files are disjoint: /usr/local/x-ui, /etc/x-ui, ~/filter3xui vs
  ~/sui-vpn. No shared state, no shared workers/KV.
- Cloudflare resources are disjoint: its own tunnel (distinct name per
  server) and its own DNS hostnames.
- Uninstall removes only the rows above.

## Panel API use

The installer logs in to the panel (GET /<base>/csrf-token, then POST
/login with a JSON body {username, password, twoFactorCode} and the
X-CSRF-Token header; the token is re-minted after login, because 3.12
starts a fresh session on login) and creates the inbound with the
panel's add-inbound endpoint, sending the same header. The exact path
varies by 3x-ui version, so the installer probes
`/<webpath>/panel/api/inbounds/` and the `/managepanel/` variant and
uses the first that answers with success. `settings`, `streamSettings`
and `sniffing` are sent as JSON strings, as the panel expects. If none
answers, the installer leaves the panel installed and prints the exact
manual inbound values.

`panel_detect` always logs in fresh: a `PANEL_API_BASE` saved by an
earlier run must never skip the login, or the add call would go out
with no session (a latent v0.1.4 bug, fixed in v0.2.0).

## Cloudflare API use

The installer calls `api.cloudflare.com/client/v4` directly with curl
and a Bearer token (passed through a mode-600 curl config file, never
on the command line). Endpoints used:

- `GET /zones?per_page=100` — token validation + zone matching.
- `POST /accounts/{id}/cfd_tunnel` — create the named tunnel.
- `GET /accounts/{id}/cfd_tunnel/{tunnel-id}` — reuse check on re-runs.
- `PUT /accounts/{id}/cfd_tunnel/{tunnel-id}/configurations` — the full
  ingress (both hostnames + 404 catch-all).
- `GET /accounts/{id}/cfd_tunnel/{tunnel-id}/token` — the run token.
- `GET /zones/{id}/dns_records?type=CNAME&name={host}` then `POST` or
  `PUT /zones/{id}/dns_records[/...]` — the proxied CNAMEs.

The API token is used once during install and then unset; it is never
written to disk. `CF_API_BASE` is overridable so tests can point the
same code at a local stub — tests never touch the real API.

## What the installer never does

- Never restarts sui-panel, never touches ~/sui-vpn, state.env, workers
  or KV namespaces.
- Never kills a process holding a port; it stops and names the process.
- Never writes a secret (tunnel token, panel password, API token) to a
  log, to stdout, or to a file looser than mode 600.
- Never stores the Cloudflare API token anywhere; the run token goes to
  tunnel-token.env (600) only.
- Never changes the subscription port silently: on a clash it warns and
  picks a free one, and records it in state.env.
