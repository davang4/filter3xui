# Security

## Secrets and where they live

| Secret | Location | Mode |
| --- | --- | --- |
| Panel login + API token | /etc/x-ui/install-result.env | 600, root only |
| Tunnel run token | ~/filter3xui/tunnel-token.env | 600 |
| Cloudflare API token | nowhere — used once, then unset | never stored, printed or logged |
| Client UUID | ~/filter3xui/state.env, client link | 600 on disk; the link itself is a credential — share it only with the intended client |
| Client subId | panel DB (inbounds clients), sub URL on your own domain | the subId is that client's secret — anyone with the sub URL fetches that client's config; the local rewrite service holds no panel credentials |

The local subscription rewrite service (`filter3xui-sub.service`) has
no panel login and no API token: it only fetches the panel's
subscription server on localhost, and the per-user subId in the URL is
the only credential. Do not share a client's sub URL with anyone else.

Rules the installer follows: a secret is never printed, never logged,
never pasted into chat, and never written to a file looser than 600.
The API token and the tunnel run token are typed at hidden prompts
(`read -s`); in a pasted Termius block a `read` consumes the next pasted
line, so a token must be typed, not pasted — the installer is run as a
file, not a paste, so the prompt works. The API token is passed to curl
through a mode-600 config file, never on the command line.

Note: the tunnel service passes the token on the cloudflared command
line, so it is visible in `ps` output to root on the server. That is
the same exposure as the standalone xhttp-test setup. The server is
single-admin; if that ever changes, switch the unit to a credentials
file (`cloudflared tunnel --config`).

## Exposure

- The XHTTP inbound listens on 127.0.0.1 only. Nothing new listens on
  the public IP except the 3x-ui panel port (2053) and the subscription
  port (2096) — the same exposure model as the s-ui panel ports. The
  panel login is a random username/password on a random web base path.
- The tunnel is outbound-only: no inbound port is opened for it.
- The domain hides the server IP, but it does not hide the server from
  Cloudflare or from anyone who already knows the IP.

## Known limitations

- **Per-client IP limits are unreliable behind the tunnel.** Since
  xray-core v26.6.22, ws/httpupgrade/xhttp/grpc inbounds ignore
  X-Forwarded-For unless `sockopt.trusted_x_forwarded_for` lists a
  header, and behind Cloudflare the first entry can be forged. Do not
  rely on `limitIp` for security on this inbound.
- **Cloudflare-fronted domains are a rotating fix, not a permanent
  one.** A 2026 field report says Iranian DPI extracts SNI on
  CDN-fronted VLESS/WS and blocks such domains within ~24h despite
  clean-IP rotation. Expect to rotate the hostname when that happens.
- **XHTTP does not work in sing-box/SFA.** Clients must be v2rayNG or
  Hiddify. Anyone on SFA needs the existing VLESS+WS subscription
  (filtersui), not this panel.
- The 3x-ui subscription serves a full Xray JSON config, not a sing-box
  profile. That is an upstream 3x-ui property, not a bug in this repo.
