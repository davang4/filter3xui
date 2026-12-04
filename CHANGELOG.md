# Changelog

## 0.1.4 — 2026-12-04

- FIX: panel API login failed 403 with an empty body on 3x-ui 3.12.
  The 3.x login is JSON + CSRF, not the old form POST: the installer now
  mints a CSRF token (GET /<base>/csrf-token), then POSTs a JSON body
  {username, password, twoFactorCode} with the X-CSRF-Token header, and
  sends the same header on unsafe API calls (add inbound). The token is
  re-minted after login, because 3.12 starts a fresh session on login
  and the pre-login token is dead for later calls. Verified against the
  3.x OpenAPI-generated client, a stub panel in tests, and a live 3.12
  panel. A bare form POST is rejected by the CSRF middleware before
  credentials are even checked, so the 403 did not mean a wrong password.
- FIX: an upstream RE-install regenerates the DB password but does not
  rewrite install-result.env, so after a re-run the file and the DB
  disagree and API login fails. The installer now forces the DB
  credentials to the file's values (`x-ui setting -username -password`)
  while x-ui is stopped, before creating the inbound. On a fresh install
  both already agree, so this is a no-op there.

## 0.1.3 — 2026-12-04

- FIX: on a server that already runs s-ui, 3x-ui died at startup because
  its subscription server tried to bind port 2096, which s-ui already
  holds — and x-ui exits entirely when the sub server cannot bind, so
  the whole panel stayed down (proven on a live server 2026-12-04).
  The installer now picks a free subscription port (first free in
  2097–2120, or the port already in the 3x-ui DB on a re-run), writes
  it into the DB before the first start, and proves the panel answers
  HTTP before creating the inbound. Re-running the installer repairs
  an install broken by this clash.
- FIX: 3x-ui 3.12 names its core binary xray-linux-amd64, not xray, so
  `xray vlessenc` found nothing and every inbound fell back to plain
  VLESS. The installer now resolves the binary name.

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
