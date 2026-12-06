# Changelog

## 0.4.3 — 2026-12-06

- FIX: the rewrite service returned 502 for every sub fetch when the
  panel never stored a subPath. The live panel had subPort=2097 but NO
  subPath row at all (it uses its own default "/sub/"), so
  read_panel_config yielded "" and the handler sent a silent 502 "no
  subscription path in the panel DB" — silent because that 502 wrote
  nothing to stderr, so the journal stayed empty while the sub kept
  failing (proven live 2026-12-06). Now read_panel_config defaults a
  missing/empty subPath to "sub" (the panel's own default), the
  installer's db_sub_path helper does the same, and sub_uri_base keeps
  its /sub/ fallback — all three agree, so a panel that never stored
  subPath gets a working subscription instead of a 502.
- FIX: `_env` in sub_rewrite.py returned an EMPTY env value as "" instead
  of the default, so a hand-made unit file with F3X_XUI_DB= made the
  service open a temp DB with no tables ("no such table: inbounds",
  proven live 2026-12-06). `_env` now returns the default when the
  value is missing OR empty.
- FIX: the handler's 502s for a missing subscription config and for a
  missing XHTTP inbound now write one line to stderr (like the DB-read
  failure already did), so a silent 502 is diagnosable from the
  journal instead of leaving an empty log.
- Tests: a stub DB with no subPath row (the service returns the config,
  not 502), a stub DB with an empty subPath value, an empty F3X_XUI_DB
  env falling back to /etc/x-ui/x-ui.db, and the missing-config 502 now
  being logged to stderr (plus the missing-inbound 502).

## 0.4.2 — 2026-12-06

- NEW: the panel's own subscription URL now works — copy it from the
  panel and paste it in v2rayNG/Hiddify, the sui workflow. While the
  panel's subURI setting is empty the panel shows
  https://<panel-host>:<subPort>/sub/<subId>, and a Cloudflare Tunnel
  routes by hostname only on 443, so that :2097 address can never work
  (the edge never listens on 2097; proven live 2026-12-06). The
  installer now sets the panel's subURI setting (DB key "subURI") to
  the rewrite-service base https://<sub-host>/<subPath>/ after step 9
  (and in `filter3xui deploy-sub`): the panel's BuildURLs uses subURI
  verbatim as the subscription base (configuredURI + subId; 3x-ui
  subService.go buildSingleURL/joinPathWithID), so the panel's own sub
  URL becomes the working one. The panel reads subURI from the DB on
  every subscription request (getSetting does a DB query, no cache —
  3x-ui setting.go), so no panel restart is needed. The write is a
  direct DB upsert with a busy timeout + retry (x-ui is running at
  that point) and is verified by reading it back; it is idempotent
  (skipped when already correct). subPort stays 2097 and
  subJsonURI/subClashURI are untouched (base64 /sub/ only). On failure
  it warns loudly with the exact fallback (the URL from `sudo
  filter3xui clients` still works) instead of silently continuing.
  `show` / `clients` now note whether the panel's own subscription
  works. The panel's own LINKS still do not work behind a tunnel
  (wrong host, raw port, no TLS) — only the subscription was fixed.
- Tests: subURI exact value (host + live subPath, trailing slash,
  plain string), the /sub/ fallback for an empty subPath, a loud
  failure with the fallback (missing DB), a DB lock waited out
  (busy timeout) and a lock held past the retry budget failing
  loudly, the install calling it after step 9, deploy-sub calling
  it, and the show/summary note flipping with the DB state.

## 0.4.1 — 2026-12-06

- FIX: a re-run left x-ui STOPPED and the rewrite service never deployed.
  The v0.4.0 installer stopped x-ui in step 5 (credential reset /
  sub-port setup) and its restart was silent (2>/dev/null): when the
  start failed, wait_panel failed, the install returned 1, and step 9
  (deploy_sub_service) was never reached — the unit file was never
  written ("Unit filter3xui-sub.service not found") and there were no
  journal entries. The panel and DB were fine (the user started x-ui
  by hand and it worked). Now the post-stop start is loud and verified
  (new `start_xui`: prints the systemctl output and the journal tail
  on failure, proves the panel answers, returns 1 on failure), a
  failed `set_db_sub_port` restarts x-ui before aborting (the only
  abort point between the stop and the start), and a final gate
  (`verify_services`) re-checks the panel + rewrite service before the
  install reports success. A deploy failure is now a hard fail (was a
  quiet warning), with the retry pointed at the new command.
- NEW: `filter3xui deploy-sub` (menu 11) deploys (or redeploys) just
  the subscription rewrite service, without re-running the whole
  install — the retry for a failed deploy, or for an install that
  aborted before step 9. `status` now prints what to do for each
  stopped service (start x-ui, deploy-sub, journal to check).
- Tests: a re-run simulation (stop both services, run the start +
  deploy logic, assert both active and the status checks pass), a
  loud-failure test for `start_xui`, and a template test (saved on a
  fresh tarball install, found from /usr/local/bin/filter3xui).

## 0.4.0 — 2026-12-06

- CHANGED: the subscription no longer uses a Cloudflare Worker. v0.3.0's
  Worker served the sub on a workers.dev address; the user does not want
  the sub on a Cloudflare address. v0.4.0 replaces it with a local
  rewrite service on the server (sub_rewrite.py, Python standard library
  only, systemd `filter3xui-sub.service` on localhost, first free port
  in 13090–13099). The tunnel's sub hostname now points at the rewrite
  service instead of the panel's sub server, and `show` / `clients`
  print the sub URL on the user's own domain
  (https://<sub-host>/<subPath>/<subId>). The service reads subPort/
  subPath and the inbound's shared xhttp path live from the panel DB,
  so a client created in the panel works with no restart. The panel's
  own sub address carries the sub port, which a tunnel cannot route by
  hostname — that is why the sub has its own hostname. A v0.3.0 Worker,
  if one exists, is unused and can be deleted from the Cloudflare
  dashboard; the installer no longer deploys one.
- CHANGED: the API token link is back to THREE permissions (zone read,
  dns edit, argotunnel edit) — workers_scripts edit and account_settings
  read are no longer needed. No new token is required; an existing
  three-permission token works.
- REMOVED: worker.js and tests/test_worker.mjs.
- Tests: 188 install tests + 33 sub_rewrite tests, all green.

## 0.3.0 — 2026-12-06

- NEW: per-user subscriptions, the filtersui pattern. The panel's own
  subscription has the SAME three faults as its direct links (same
  generator: subService.go genVlessLink — host from the request,
  port = inbound.Port, security from streamSettings), so the
  installer now deploys a Cloudflare Worker (worker.js) that fetches
  the panel's subscription through the tunnel and rewrites every XHTTP
  vless:// link to the tunnel form on every fetch: tunnel hostname,
  :443, security=tls with sni/host/fp, the inbound's shared xhttp
  path, encryption=none, no `extra` blob. Non-XHTTP links pass through
  unchanged. Research (3x-ui v3.12 source + docs.sanaei.dev): the
  subscription server is a SEPARATE server from the panel (subPort,
  default 2096), the fetch path is /<subPath>/<subId>, the body is
  base64 when subEncrypt is on (the default), and the panel web server
  does NOT serve the sub endpoint — so the installer adds a third
  tunnel hostname (the subscription hostname, default
  <first-label>sub.<parent>) pointing at the sub server, with its own
  DNS record. The sub hostname must be second-level (same Universal
  SSL depth trap as the panel rename); the installer warns on a
  third-level one.
- NEW: `filter3xui clients` now prints each client's subscription URL
  (https://<worker>.workers.dev/sub/<subId>) next to the direct link,
  and the install summary + `show` print the main client's. Add the
  sub URL in v2rayNG / Hiddify (Add subscription) — the app refreshes
  it and always gets the corrected config. The Worker holds NO panel
  credentials: it reaches the sub server through its public tunnel
  hostname, and the per-user subId in the URL is the secret.
- NEW: sing-box JSON for sing-box / SFA user-agents (same UA detection
  as filtersui), with the Iran bypass (inline .ir domains + geoip-ir
  served by the Worker itself). CAVEAT, search-verified: upstream
  sing-box has NO xhttp transport — it is Xray-only — so stock SFA
  cannot use an XHTTP config in any format; the JSON is for sing-box
  builds with XHTTP support (forks). v2rayNG / Hiddify (Xray) are the
  clients that work, and they use the base64 form.
- The prefilled API-token link now also prefills Workers Scripts Edit
  + Account Settings Read (the Worker deploy needs them). A token made
  with the older link cannot deploy the Worker: create a new one from
  the updated link. Without an API token the installer still works —
  it renders worker.js into ~/filter3xui/worker.js with manual deploy
  instructions instead of deploying it.
- The Workers deploy is idempotent by name (<tunnel-name>-sub):
  re-running the installer re-uploads the same script, so the
  subscription URL never changes. The existing inbound, tunnel and DNS
  are reused on re-runs, never recreated.
- Tests: 151 → 181 (db_sub_path, sibling_host, sub-host depth
  warning, ingress JSON with the sub rule incl. https + noTLSVerify,
  cf_setup_all with a sub hostname, Worker API against the stub,
  render_worker_script, deploy_subscription_worker end to end, clients
  prints a sub URL per user with the right subId, prefilled link
  permissions, and 36 node checks for the Worker rewrite + fetch
  handler). The section-16 personal-values check now matches a
  CONCRETE label before .workers.dev only, so the legitimate Worker
  URL forms (variables, placeholders, the bare platform string) pass
  while a real leaked subdomain still fails.

## 0.2.6 — 2026-12-06

- FIX: links copied from the 3x-ui panel UI do NOT work behind a Cloudflare
  Tunnel (proven live 2026-12-06: the installer's own link worked, the
  panel's link for the same client did not). Three things are wrong with
  a panel link: (1) the host is the PANEL hostname instead of the XHTTP
  tunnel hostname, (2) the port is the inbound's raw port (13088, only
  reachable on localhost) instead of 443, (3) security is empty — no
  TLS, no SNI, no Host header, no fingerprint. Root cause, verified
  against the 3x-ui v3.12 source: the panel generates links for a DIRECT
  connection — the subscription generator (subService.go genVlessLink)
  always uses inbound.Port and takes security/sni/fp only from the
  inbound's streamSettings, and the UI copy-link (frontend
  inbound-link.ts resolveAddr) resolves the host from the panel access
  host / share-address override / subDomain / webDomain. A per-inbound
  Share address strategy = Custom or the subDomain setting fixes ONLY
  the host — the port stays 13088 and security stays empty — so no
  panel setting can emit the correct tunnel link. The installer does
  NOT set any of those (and never sets webDomain: it installs a strict
  Host-header check on the panel, wrong host → 403).
- NEW: `filter3xui clients` (menu item 10) prints the WORKING tunnel
  link for every client of the XHTTP inbound, read from the panel DB
  (UUID + email). One link per client: tunnel hostname :443,
  security=tls, sni/host/fp, mode from the inbound, and — important —
  the path is the INBOUND's xhttp path (shared by all clients), not
  per-client <uuid>-vx (the panel's links make that mistake too). A
  client added in the panel UI appears on the next run; disabled
  clients are skipped. `show` already printed the main client's link;
  the summary now also points at `clients` for users created in the
  panel.
- WARN: the installer now warns when the panel hostname is a subdomain
  of the tunnel hostname (e.g. panel.x3.example.com under
  x3.example.com). Cloudflare's free Universal SSL wildcard covers only
  ONE label below the zone apex, so a third-level panel hostname has no
  valid edge certificate and the panel URL fails in the browser with
  ERR_SSL_VERSION_OR_CIPHER_MISMATCH (proven live 2026-12-06; renaming
  to the sibling x3panel.example.com fixed it). A warning, not a
  refusal — a paid Advanced Certificate covers deeper names.
- Tests: 140 → 151 (clients output shape, shared inbound path, later
  client appears, disabled client skipped, missing DB, third-level
  warning triggers / second-level does not, client_link_for path
  override). Also fixed a real bug the new tests caught: in
  client_link_for, ${XHTTP_PATH:-$uuid-vx} inside a single `local`
  statement expanded $uuid BEFORE the sibling assignment took effect,
  producing "path=-vx" — the path default is now a separate `local`.

## 0.2.5 — 2026-12-05

- FIX: the panel API login failed on a pre-existing install ("could not
  log in to the 3x-ui panel API (tried //PJijnbqzKZJrRqKqmS/ and
  /managepanel)"). v0.2.4's rebuild of install-result.env wrote the
  DB's webBasePath verbatim, WITH slashes ("/base/"), while the
  upstream installer writes it without; panel_detect then used the raw
  value and requested //base//csrf-token, which Go 301-redirects and
  curl never followed, so no token was ever minted. Belt and braces:
  write_panel_result_file now strips leading/trailing slashes before
  writing (matching the upstream format), panel_detect reads the base
  path through panel_base_path() (stripped) so a file already written
  with slashes still logs in on the next run with no user edit, and
  every panel curl call follows redirects (-L, with --post301 on the
  POSTs so a redirect keeps the method instead of resending as GET).
- FIX: a healthy tunnel was reported as failed. start_tunnel_service
  and `status` grepped only the last 50 / 100 journal lines for
  "Registered tunnel connection", but that line is logged once, at
  process start — a tunnel connected from an earlier run has it far
  back in the journal, so the install warned "tunnel has not
  registered yet" while the API showed the tunnel healthy with 4
  connections. The check now scopes the journal search to the current
  cloudflared process (MainPID), so an old registration still counts,
  with a 500-line tail as fallback; the wait is 60s instead of 30s and
  passes immediately when the tunnel is already connected.

## 0.2.4 — 2026-12-05

- FIX: the tunnel ingress re-PUT failed with "Missing X-Auth-Key,
  X-Auth-Email or Authorization headers". The installer unset
  CF_API_TOKEN right after the Cloudflare setup phase, but the
  post-install re-PUTs (panel-port correction and panel-scheme
  correction) still call the API — cf_call then sent an empty Bearer
  header and Cloudflare rejected it, so the stored ingress kept the
  panel rule as http:// against an HTTPS-only panel and the panel URL
  502d. The token is now kept for the whole install (it lives only in
  a shell variable, never stored, printed or logged) and unset only at
  the very end. Also, the panel scheme is now detected from the
  already-running panel BEFORE the Cloudflare setup, so the FIRST
  ingress PUT already carries the right scheme (https + noTLSVerify
  for an HTTPS-only panel); the re-PUT after wait_panel stays as a
  fallback. The dashboard instructions print the detected scheme too.
- FIX: a pre-existing install with no install-result.env broke the
  panel login. An install the user made himself never had that file,
  and the upstream re-install does not create it, so panel_detect
  failed ("no /etc/x-ui/install-result.env"), no inbound was created
  and the summary printed Username: ? Password: ? with a double slash
  in the panel URL. The installer now reads the username from the DB
  users table and the base path from the DB settings, generates a
  fresh password, sets it with `x-ui setting` while x-ui is stopped,
  and writes install-result.env (mode 600) — the password is never
  printed or logged. The summary URL no longer doubles the slash when
  the base path is empty, and panel_detect skips an empty base path
  instead of requesting `//csrf-token`.
- FIX: a re-run after a successful install no longer aborts on the
  XHTTP port. The strict check rejected the port because the inbound
  already listened on it. The installer now detects the existing
  VLESS-XHTTP inbound on the port (decryption none, mode packet-up),
  reuses it — adopting its client UUID and subId into state so the
  printed link matches what the panel serves — and suggests that port
  as the default. A foreign inbound on the port still stops the
  install with a clear message.

## 0.2.3 — 2026-12-05

- FIX: the port check rejected x-ui's own ports. v0.2.2 correctly
  detected the existing panel on :2020 and kept that port, then its
  own check aborted with "port 2020 is already in use" because the
  running x-ui held it. Port checks now exempt x-ui's own ports: a
  port whose listener is the x-ui process (or one of the existing
  install's panel/sub ports from the DB, when no other process is
  identifiably holding it) is ours — the installer stops/restarts
  that process. Only a port held by something else (e.g. s-ui) stops
  the install, naming the owner. The same exemption stops the
  subscription port ping-ponging (2097 -> 2098 -> 2097) between runs.
  Also fixed: the "press Enter to keep these ports" hint now only
  prints when a prompt really follows — with a preset, ask_port does
  not ask at all, and v0.2.2 printed the hint and never waited.
- FIX: an HTTPS-only panel (pre-existing install with SSL) broke every
  panel call. An existing install with SSL serves HTTPS only ("Web
  server running HTTPS on [::]:2020") while the installer curled plain
  http://, so wait_panel always got 000 and the install aborted even
  with x-ui stopped first. The installer now detects the panel scheme
  (panel_scheme: http first, then https with -k) and uses it for
  wait_panel, the CSRF/login/API calls and the status check, and the
  tunnel ingress uses https:// with noTLSVerify for such a panel so
  the panel URL through the tunnel does not 502.

## 0.2.2 — 2026-12-05

- FIX: the panel-port mismatch that broke a real v0.2.1 install. The
  upstream installer keeps an existing install's panel port (webPort)
  instead of applying the requested one, so the installer asked for
  :2010 while the panel stayed on its old :2020 and aborted checking
  :2010. Now it detects a pre-existing 3x-ui before asking for ports
  (reads the real panel + subscription ports from its DB and prints
  them; the existing panel port becomes the default and a stale preset
  from an earlier run never overrides it), reads the actual webPort
  back from the DB after the upstream install and uses THAT for
  wait_panel, the tunnel ingress (re-applied by API when it changed,
  with a dashboard warning on the manual path) and the summary, and
  panel_detect keeps the already-proved PANEL_PORT instead of the
  file's. The `filter3xui` command is now self-installed right after
  the pre-change snapshot, so a later abort still leaves `filter3xui
  status` / `show` usable instead of "command not found".

## 0.2.1 — 2026-12-05

- FIX: the Cloudflare API token prompt and docs now give a prefilled
  token-creation link (permissionGroupKeys zone:read, dns:edit,
  argotunnel:edit; accountId=*&zoneId=all; name filter3xui) — clicking
  it opens the form with the three permissions already filled in, so
  the user only presses Create Token and copies the token back. The
  plain api-tokens page link is replaced everywhere.

## 0.2.0 — 2026-12-04

- NEW: `install` is now the whole journey. It prompts, in order, for a
  Cloudflare API token (hidden prompt; validated live against the zones
  list, account name shown; required scopes Zone:Read, DNS:Edit,
  Cloudflare Tunnel:Edit, with the dashboard token-creation link in the
  prompt and in README), the XHTTP hostname (required, no default), the
  tunnel name (default `filter3xui`), the panel hostname (default
  `panel.<xhttp-host>`), the panel port (2053) and the XHTTP port (first
  free in 13088–13099). Non-TTY runs take the same values from
  `CF_API_TOKEN`, `TUNNEL_HOST`, `TUNNEL_NAME`, `PANEL_HOST`,
  `PANEL_PORT`, `XHTTP_PORT`. Everything else is generated.
- NEW: the installer does the Cloudflare work itself by API (curl +
  Bearer token, no helper binary): list zones, match the hostname's
  zone, create the named tunnel (reused on re-runs via the stored
  tunnel id), PUT the full ingress (XHTTP hostname, panel hostname,
  http_status:404 catch-all — the PUT replaces the whole config),
  fetch the run token into `~/filter3xui/tunnel-token.env` (600, never
  printed), and create/update both proxied DNS CNAMEs.
- NEW: fallbacks, in order, when there is no API token: a dashboard
  tunnel run token (the installer prints the exact dashboard steps and
  asks for the token hidden), or panel-only install with instructions
  to run `sudo filter3xui tunnel-setup` later. The panel install never
  blocks on the tunnel.
- NEW: the final summary is the deliverable — panel URL
  (`https://<panel-host>/<base>/` when the tunnel is up, otherwise the
  direct `http://<server-ip>:<panel-port>/` address), panel username
  and password (from install-result.env), and the client config link.
  `show` prints the same summary.
- CHANGE: the inbound is now plain VLESS + XHTTP mode `packet-up` —
  the phone-proven settings. The plain + packet-up config was
  phone-tested twice on 2026-12-04 (a standalone Xray test and a direct
  restore, both working), while the panel-managed ML-KEM / stream-one
  inbound never connected on the phone. ML-KEM key generation
  (`xray vlessenc`) and the ML-KEM payload builder are removed; the
  plain link carries no `encryption` param, exactly like the proven
  link. The mode is recorded in state (`XHTTP_MODE`) and the client
  link uses it (fixing the hardcoded `mode=stream-one` bug); installs
  without it in state keep `stream-one` so old links stay correct.
- NEW: after creating the inbound, the installer reads the stored
  inbound back from the panel DB and prints `stored inbound:
  decryption=..., mode=...`, warning loudly on any mismatch — so a
  panel that stored something else is caught immediately, not on the
  phone.
- FIX: `panel_detect` always logs in fresh. A `PANEL_API_BASE` saved by
  an earlier run used to skip the login, so the add call went out with
  no session (latent v0.1.4 bug, never exercised live).
- Tests: 52 checks (was 26), all against local stubs — a stub
  Cloudflare API (zones, tunnel, ingress, token, DNS) and the existing
  stub panel. New coverage: plain/packet-up payload, mode in state +
  client link, ingress rule completeness, the full Cloudflare flow
  (Bearer header, token stored mode 600 and never printed, bad-token
  failure), `db_inbound_check`, `panel_detect` with a stale API base,
  prompt helpers, and a repo-wide grep for personal values.
- Docs: README.md, README-fa.md and ARCHITECTURE.md rewritten for the
  new flow and the plain/packet-up default (with the phone-test
  evidence); TROUBLESHOOTING updated (manual inbound values, API
  token / zone / tunnel-name errors); SECURITY.md updated (API token
  never stored, ML-KEM row removed).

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
