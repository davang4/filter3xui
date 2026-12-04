# filter3xui — 3x-ui panel with VLESS-XHTTP over a Cloudflare named tunnel

MHSanaei 3x-ui (Xray core) with a VLESS-XHTTP inbound served through a
Cloudflare named tunnel (Argo). The server IP never appears anywhere, and
configs are built directly in the panel.

```
phone ──▶ vpn.example.com ──▶ Cloudflare ──▶ named tunnel ──▶ cloudflared
      ──▶ 3x-ui XHTTP inbound (127.0.0.1:13088) ──▶ internet
```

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

Then `sudo filter3xui` opens the numbered menu. At install time the
installer asks for the public hostname (required — no default; type your
own domain, e.g. `vpn.example.com`) and the tunnel name (default
`filter3xui`; pressing Enter keeps it). A non-TTY run needs TUNNEL_HOST
set in the environment and never asks.

## Tunnel setup

1. Cloudflare dashboard: Zero Trust → Networks → Tunnels → Create →
   Cloudflared → name: `filter3xui`.
2. Add a Public Hostname: `vpn.example.com` → `http://127.0.0.1:13088`
   (the port the installer printed). DNS is created automatically.
3. On the server: `sudo filter3xui tunnel-setup` and type the tunnel run
   token at the hidden prompt. It is stored mode 600 and never printed.

## Clients

The installer creates the `filter3xui-xhttp` inbound. Add clients in the
panel (Inbounds → +). Client apps: **v2rayNG or Hiddify**. XHTTP does NOT
work in SFA/sing-box. The 3x-ui subscription serves Xray JSON, not
sing-box JSON.

## Two XHTTP facts that matter

- **No Vision flow on XHTTP.** Xray rejects flow on XHTTP (error -1;
  3x-ui #4897). Auth/encryption is the VLESS ML-KEM layer (`xray
  vlessenc`), not Vision.
- **mode is stream-one, not auto.** `auto` has confirmed bugs
  (xray-core #5635) and silently falls back to packet-up.

## Coexistence with filtersui (s-ui)

Separate panel port (2053), subscription port (2096), XHTTP port
(13088+), services (`x-ui` + `filter3xui-tunnel`), directories
(`/usr/local/x-ui`, `/etc/x-ui`, `~/filter3xui`), database
(`/etc/x-ui/x-ui.db`), and its own Cloudflare tunnel + DNS record.
The installer checks every port is free before binding and never
restarts sui-panel or touches `~/sui-vpn`. Uninstall removes only
filter3xui components and asks first.

## Commands

```
sudo filter3xui               numbered menu
sudo filter3xui status        health: panel, XHTTP inbound, tunnel
sudo filter3xui show          panel URL, ports, tunnel hostname, client link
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

XHTTP over a **named** tunnel is still unproven: the server-3 v7 test
(same recipe, standalone Xray) has not run yet. So install first on the
test server (server 2), never on the important server first. If named
tunnel XHTTP fails the same way the quick tunnel did, the tunnel is not
the cause and the recipe needs rethinking, not blind repetition.
