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
subscription. The XHTTP inbound listens on localhost only.

## Components on the server

| Component | Location | Notes |
| --- | --- | --- |
| 3x-ui panel | /usr/local/x-ui, /etc/x-ui/x-ui.db | service `x-ui.service`, port 2053, random web base path, creds in /etc/x-ui/install-result.env (600) |
| Xray core | /usr/local/x-ui/bin/xray | bundled with the panel; also provides `xray vlessenc` for the ML-KEM keys |
| XHTTP inbound | inside the panel DB | VLESS, network xhttp, mode stream-one, path `<uuid>-vx`, decryption = ML-KEM server key (or `none` fallback) |
| cloudflared | /usr/local/bin/cloudflared | service `filter3xui-tunnel.service`, token from ~/filter3xui/tunnel-token.env (600) |
| filter3xui state | ~/filter3xui/state.env (600) | ports, hostname, tunnel name, UUID, client enkey, inbound id |
| backups | ~/filter3xui-backup-*.tar.gz + ~/filter3xui/backups/pre-change-*.tar.gz | DB + state + tunnel token env, mode 600, last 5 pre-change kept |

## Why XHTTP, why this exact shape

- s-ui runs sing-box: no XHTTP in any version. 3x-ui runs Xray: XHTTP
  exists. That is the whole reason for a second panel.
- **No Vision flow on XHTTP.** Xray returns error -1 when a flow is set
  on an XHTTP inbound (3x-ui #4897). The ArgoSBX video's recipe lists
  `flow: xtls-rprx-vision` on the XHTTP inbound; current 3x-ui/Xray
  sources say that is the #1 misconfiguration. Auth and encryption come
  from the VLESS ML-KEM layer instead (`xray vlessenc`: server
  decryption key with `600s`, client encryption key with `0rtt`).
- **mode stream-one, not auto.** `auto` has confirmed bugs (xray-core
  #5635: auto+Reality version mismatch; Hiddify/sing-box #2082: auto
  silently falls back to packet-up).
- **Listen 127.0.0.1 only.** The inbound is reachable solely through the
  tunnel. Nothing new is exposed on the public IP.

## Coexistence with filtersui (s-ui)

- Ports are disjoint by construction and verified free before binding:
  panel 2053, sub 2096, XHTTP first free in 13088–13099 (13087 is skipped).
- Services are disjoint: `x-ui.service` + `filter3xui-tunnel.service`
  vs `sui-panel.service` and the s-ui tunnel units. The installer never
  restarts sui-panel.
- Files are disjoint: /usr/local/x-ui, /etc/x-ui, ~/filter3xui vs
  ~/sui-vpn. No shared state, no shared workers/KV.
- Cloudflare resources are disjoint: its own tunnel (`filter3xui`,
  distinct name per server) and its own DNS hostname.
- Uninstall removes only the rows above.

## Panel API use

The installer logs in to the panel (GET /<base>/csrf-token, then POST
/login with a JSON body {username, password, twoFactorCode} and the
X-CSRF-Token header; the token is re-minted after login, because 3.12
starts a fresh session on login) and creates the inbound with the
panel's add-inbound endpoint, sending the same header.
The exact path varies by 3x-ui version, so the installer probes
`/<webpath>/panel/inbound/add`, `/<webpath>/panel/api/inbounds/add`
and the `/managepanel/` variants, and uses the first that answers with
success. `settings`, `streamSettings` and `sniffing` are sent as JSON
strings, as the panel expects. If none answers, the installer leaves
the panel installed and prints the exact manual inbound values.

## What the installer never does

- Never restarts sui-panel, never touches ~/sui-vpn, state.env, workers
  or KV namespaces.
- Never kills a process holding a port; it stops and names the process.
- Never writes a secret (tunnel token, panel password, ML-KEM server
  key) to a log, to stdout, or to a file looser than mode 600.
- Never changes the subscription port silently: on a clash it warns and
  the change is a manual panel step.
