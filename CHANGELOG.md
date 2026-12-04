# Changelog

## 0.1.2 — 2026-12-04

- Removed every personal address from the repo: no real domain, account
  name or server reference remains in the installer, docs or tests
  (`vpn.example.com` is used as an example only). The hostname is now
  required input at install time — there is no example default to accept
  by mistake. The installer variable is renamed HOSTNAME → TUNNEL_HOST
  (the old name collided with bash's own HOSTNAME).

## 0.1.1 — 2026-12-04

- Install now asks for the public hostname and the tunnel name at
  install time: pressing Enter keeps the default, typing another name
  uses it. A preset value or a non-TTY run keeps the defaults, so an
  unattended install never hangs on a question. Both answers are
  validated.

## 0.1.0 — 2026-12-04

- First release.
- One-command install of MHSanaei 3x-ui (pinned stable, non-interactive)
  beside an existing filtersui/s-ui setup, with zero interference:
  separate ports (panel 2053, sub 2096, XHTTP first free 13088+),
  services, directories, database and Cloudflare tunnel.
- Automatic `filter3xui-xhttp` inbound via the panel API: VLESS + XHTTP,
  mode `stream-one`, no Vision flow, ML-KEM VLESS encryption
  (`xray vlessenc`), path `<uuid>-vx`, listen 127.0.0.1 only.
  Plain-VLESS fallback when `vlessenc` produces no keys.
- `filter3xui` numbered menu (English), `status` health checks,
  `show` with the client link, `tunnel-setup` (token at a hidden prompt,
  stored mode 600), `backup` / `restore` (on-server list by number),
  `update-3xui` (already-latest short-circuit + major-jump guard),
  pre-change snapshots before install/update, `uninstall` (asks first,
  removes only filter3xui components).
- Docs: README (EN) + README-fa (FA), ARCHITECTURE, SECURITY,
  TROUBLESHOOTING.

### Known limitations (0.1.0)

- The panel-API inbound payload (paths `/panel/inbound/add` vs
  `/panel/api/inbounds/add`, `/managepanel/` variants) is probed at
  install time; if the panel does not accept it, the installer prints
  the exact manual steps instead of failing the install.
- Subscription port is left at the 3x-ui default (2096). If that port is
  taken on the server, the installer warns and the port must be changed
  in Panel Settings → Subscription (panel restart required).
- Per-client IP limits are not reliable behind the tunnel (X-Forwarded-For
  handling, xray-core v26.6.22+); see docs/SECURITY.md.
- XHTTP over a named Cloudflare tunnel is still unproven end-to-end
  (the standalone server-3 v7 test has not run yet). First install must
  be on the test server.
