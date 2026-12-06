// filter3xui subscription worker: per-user subscriptions, rewritten for
// the Cloudflare Tunnel — the filtersui pattern, for 3x-ui.
//
// The 3x-ui panel's own subscription has the SAME three faults as its
// direct links (proven live 2026-12-06, and in 3x-ui v3.12 source,
// internal/sub/service.go genVlessLink + resolveInboundAddress):
//   (1) host = the hostname the sub server was reached on (the sub
//       hostname), not the XHTTP tunnel hostname;
//   (2) port = the inbound's raw port (13088, localhost-only), never 443;
//   (3) security = empty (the inbound's stream security is none, because
//       TLS ends at the Cloudflare edge, not at Xray).
// No panel setting fixes all three: subDomain / Share address strategy
// = Custom only change the HOST. So this worker fetches the panel's
// subscription through the tunnel and rewrites every XHTTP vless://
// link to the tunnel form before the client app ever sees it.
//
// GET /sub/<subId>  -> the client's subscription, rewritten:
//                      base64 link list for v2rayNG / Hiddify, and a
//                      sing-box JSON profile when the User-Agent is
//                      sing-box / SFA (see the XHTTP caveat below).
// GET /health       -> plain "ok"
// GET /geoip-ir.srs -> the geoip-ir rule-set, served from this worker
//                      (fetched from GitHub once, edge-cached) so the
//                      sing-box profile's Iran bypass does not depend on
//                      GitHub or on the tunnel being up.
// Anything else     -> 404.
//
// The worker holds NO panel credentials: it reaches the sub server
// through its public tunnel hostname, and the per-user subId in the URL
// is the secret (same model as filtersui). The config below is baked
// in at deploy time by the installer (render_worker_script): public
// hostnames and the inbound's xhttp path, nothing secret. The subPath
// is the panel's random subscription base path, read from the panel DB;
// knowing it alone gives nothing without a valid subId.
//
// XHTTP + sing-box caveat (search-verified 2026-12-06): upstream
// sing-box has NO xhttp transport — it is an Xray-only transport, so
// stock SFA cannot use an XHTTP config at all, in any format. The
// sing-box JSON this worker serves carries a faithful `xhttp`
// transport, so it loads only in sing-box builds that add XHTTP support
// (forks such as sing-box-lx / NekoBox). v2rayNG and Hiddify (Xray
// based) are the clients that work, and they use the base64 form.
//
// Placeholders below (F3X_*) are replaced by the installer at
// deploy time. The pure functions are exported so the repo's tests can
// run them in node without a Worker runtime.
const TUNNEL_HOST = "__F3X_TUNNEL_HOST__";
const XHTTP_PATH = "__F3X_XHTTP_PATH__";
const XHTTP_MODE = "__F3X_XHTTP_MODE__";
const SUB_HOST = "__F3X_SUB_HOST__";
const SUB_PATH = "__F3X_SUB_PATH__";

const UPSTREAM_PATH = "/" + SUB_PATH.replace(/^\/+|\/+$/g, "") + "/";

// decodeSubBody: the panel sub server returns the link list base64
// encoded when subEncrypt is on (the default) and raw otherwise. Try
// base64 first; when the decoded text is not links, use the raw body.
function decodeSubBody(body) {
  const trimmed = (body || "").trim();
  if (!trimmed) return "";
  try {
    const decoded = atob(trimmed.replace(/\s+/g, ""));
    if (decoded.indexOf("://") !== -1) return decoded;
  } catch {
    // Not base64: fall through to the raw body.
  }
  return trimmed;
}

// rewriteVlessLink: one panel-generated vless:// link -> the tunnel
// form. Only XHTTP links are rewritten; any other link (another
// inbound the user added in the panel) passes through unchanged, so a
// non-XHTTP inbound is never broken by this worker. The path is the
// INBOUND's shared xhttp path: every client of one inbound shares it,
// and the panel's per-client <uuid>-vx path is wrong for all but the
// main client (proven 2026-12-06). The xmux `extra` blob is dropped.
function rewriteVlessLink(link) {
  let u;
  try {
    u = new URL(link.trim());
  } catch {
    return link;
  }
  if (u.protocol !== "vless:" || u.searchParams.get("type") !== "xhttp") {
    return link;
  }
  u.hostname = TUNNEL_HOST;
  u.port = "443";
  u.searchParams.set("security", "tls");
  u.searchParams.set("sni", TUNNEL_HOST);
  u.searchParams.set("host", TUNNEL_HOST);
  u.searchParams.set("fp", "chrome");
  u.searchParams.set("type", "xhttp");
  u.searchParams.set("mode", XHTTP_MODE);
  u.searchParams.set("path", XHTTP_PATH);
  u.searchParams.set("encryption", "none");
  u.searchParams.delete("extra");
  return u.toString();
}

// rewriteSub: the whole subscription body (base64 or raw) -> the
// rewritten link list as plain text (the caller base64-encodes it for
// the response, or picks the first XHTTP link for the sing-box JSON).
function rewriteSub(body) {
  return decodeSubBody(body)
    .split("\n")
    .map((line) => line.trim())
    .filter((line) => line.length > 0)
    .map(rewriteVlessLink)
    .join("\n");
}

// firstXhttpLink: the first rewritten XHTTP vless:// link in a
// rewritten subscription, or null when there is none.
function firstXhttpLink(rewritten) {
  for (const line of rewritten.split("\n")) {
    const trimmed = line.trim();
    if (!trimmed.startsWith("vless://")) continue;
    try {
      const u = new URL(trimmed);
      if (u.searchParams.get("type") === "xhttp") return trimmed;
    } catch {
      continue;
    }
  }
  return null;
}

// singboxProfileFromLink: a full sing-box client profile from one
// (rewritten) vless:// link. Adapted from the filtersui worker's
// singboxProfile: same Iran bypass (inline .ir domains + geoip-ir
// served by this worker), same DNS shape, same tun + mixed inbounds.
// The transport is xhttp (host/path/mode from the link) — see the
// caveat at the top: stock sing-box has no xhttp transport, so this
// profile loads only in sing-box builds with XHTTP support.
function singboxProfileFromLink(link, origin) {
  try {
    const u = new URL(link);
    if (u.protocol !== "vless:") return null;
    const uuid = decodeURIComponent(u.username);
    const host = u.hostname;
    const path = u.searchParams.get("path") || "/";
    const mode = u.searchParams.get("mode") || XHTTP_MODE;
    const sni = u.searchParams.get("sni") || host;
    const name = decodeURIComponent(u.hash ? u.hash.slice(1) : "filter3xui") || "filter3xui";
    return {
      log: { level: "info" },
      // sing-box 1.14: rule-set downloads go through a named HTTP
      // client, not the deprecated download_detour (removed in 1.16).
      // "direct-http" has no detour: it downloads straight from the
      // internet, which is how the geoip-ir rule-set is fetched from
      // this worker itself (serveGeoipSrs) — the download must not
      // depend on the VPN being up.
      http_clients: [{ tag: "proxy-http", detour: name }, { tag: "direct-http" }],
      dns: {
        // New (sing-box >= 1.12) DNS server format: legacy address
        // strings were removed in 1.14, so servers must carry an
        // explicit "type".
        servers: [
          { tag: "remote", type: "https", server: "1.1.1.1", detour: name },
          { tag: "local", type: "local", detour: "direct" },
        ],
        // 1.12+ dns rules use action-based routing (no "outbound"
        // field). Iranian domains resolve through the local resolver
        // (direct), everything else through the remote DoH server
        // (via proxy).
        rules: [
          { rule_set: "site-ir", action: "route", server: "local" },
          { action: "route", server: "remote" },
        ],
        final: "local",
      },
      inbounds: [
        { type: "tun", tag: "tun-in", address: ["172.19.0.1/30"], auto_route: true, strict_route: true, stack: "mixed" },
        { type: "mixed", tag: "mixed-in", listen: "127.0.0.1", listen_port: 2080 },
      ],
      outbounds: [
        {
          type: "vless",
          tag: name,
          server: host,
          server_port: 443,
          uuid,
          tls: {
            enabled: true,
            server_name: sni,
            utls: { enabled: true, fingerprint: "chrome" },
          },
          transport: { type: "xhttp", host, path, mode },
        },
        { type: "direct", tag: "direct" },
      ],
      route: {
        // Iran bypass (sing-box >= 1.12 only knows rule-sets: the old
        // geosite/geoip databases were removed in 1.12, and there is
        // no geosite-ir.srs file — verified 404 — so domains are
        // matched by an inline rule-set: every .ir domain plus the big
        // Iranian services on .com/.org, and IPs by the geoip-ir .srs,
        // which does exist). Iranian traffic goes direct, never via
        // the VPN.
        rule_set: [
          { tag: "site-ir", type: "inline", rules: [{ domain_suffix: [".ir", "digikala.com", "aparat.com", "filimo.com", "torob.com", "sheypoor.com", "varzesh3.com", "tgju.org", "snapptrip.com", "flightio.com", "zarinpal.com", "tamasha.com", "telewebion.com", "bale.ai", "gap.im", "igap.net", "eitaa.com"] }] },
          // Served by this worker itself (serveGeoipSrs), downloaded
          // directly — the phone already reaches this workers.dev host
          // without the VPN (it fetches the subscription here), so the
          // rule-set download works even while the server is rebooting
          // and the tunnel is down.
          { tag: "geoip-ir", type: "remote", format: "binary", url: origin + GEOIP_SRS_PATH, http_client: "direct-http" },
        ],
        // sing-box >= 1.11 rule actions: the legacy "dns" and "block"
        // special outbounds were removed in 1.13, so DNS is intercepted
        // with hijack-dns and multicast is rejected with a rule action.
        rules: [
          { protocol: "dns", action: "hijack-dns" },
          { rule_set: ["site-ir", "geoip-ir"], outbound: "direct" },
          { ip_is_private: true, outbound: "direct" },
          { ip_cidr: ["224.0.0.0/3", "ff00::/8"], action: "reject" },
        ],
        final: name,
        default_domain_resolver: "local",
        default_http_client: "proxy-http",
        auto_detect_interface: true,
      },
    };
  } catch {
    return null;
  }
}

// serveGeoipSrs: the geoip-ir rule-set, served from this worker itself
// (copied from the filtersui worker). Fetched from GitHub once and kept
// on the edge cache (fresh 24 h, stale 30 d), so a client starting up
// never depends on GitHub or on the tunnel.
const GEOIP_SRS_URL = "https://raw.githubusercontent.com/SagerNet/sing-geoip/rule-set/geoip-ir.srs";
const GEOIP_SRS_PATH = "/geoip-ir.srs";
const GEOIP_CACHE_TTL = 86400;       // 24 h: the fresh copy
const GEOIP_STALE_TTL = 30 * 86400;  // 30 d: the stale fallback copy

async function serveGeoipSrs(url) {
  const cache = typeof caches !== "undefined" ? caches.default : null;
  const key = new Request(url.origin + GEOIP_SRS_PATH);
  const staleKey = new Request(url.origin + GEOIP_SRS_PATH + "?stale=1");
  if (cache) {
    const hit = await cache.match(key);
    if (hit) return hit;
  }
  let upstream = null;
  try {
    upstream = await fetch(GEOIP_SRS_URL, { headers: { "user-agent": "filter3xui-worker/1.0" } });
  } catch {
    upstream = null;
  }
  if (upstream && upstream.ok) {
    const body = await upstream.arrayBuffer();
    const fresh = new Response(body, {
      headers: {
        "content-type": "application/octet-stream",
        "cache-control": "public, max-age=" + GEOIP_CACHE_TTL,
      },
    });
    if (cache) {
      try {
        await cache.put(key, fresh.clone());
        await cache.put(staleKey, new Response(body, {
          headers: {
            "content-type": "application/octet-stream",
            "cache-control": "public, max-age=" + GEOIP_STALE_TTL,
          },
        }));
      } catch {
        // A cache write must never break serving the file.
      }
    }
    return fresh;
  }
  if (cache) {
    const stale = await cache.match(staleKey);
    if (stale) return stale;
  }
  return new Response("geoip-ir rule-set unavailable\n", { status: 502 });
}

// Headers the panel sub server sends that client apps read (traffic
// info, refresh interval, profile title). Passed through on the
// rewritten subscription so the apps keep showing them.
const PASSTHROUGH_HEADERS = [
  "Subscription-Userinfo",
  "Profile-Update-Interval",
  "Profile-Title",
  "Support-Url",
];

export default {
  async fetch(request) {
    const url = new URL(request.url);
    if (url.pathname === "/") {
      return new Response("filter3xui subscription worker\n", {
        headers: { "content-type": "text/plain" },
      });
    }
    if (url.pathname === "/health") {
      return new Response("ok\n", { headers: { "content-type": "text/plain" } });
    }
    if (url.pathname === GEOIP_SRS_PATH) {
      return serveGeoipSrs(url);
    }
    const m = url.pathname.match(/^\/sub\/([^/]+)$/);
    if (!m) {
      return new Response("not found\n", { status: 404 });
    }
    const subId = decodeURIComponent(m[1]);
    // Fetch the panel's own subscription through the tunnel. The
    // Accept header is set explicitly: the sub server answers
    // `Accept: text/html` (or ?html=1) with a human-readable info page
    // instead of the raw body, and a browser-like client may send
    // exactly that — so never forward the client's Accept header.
    let upstream;
    try {
      upstream = await fetch("https://" + SUB_HOST + UPSTREAM_PATH + encodeURIComponent(subId), {
        headers: {
          "user-agent": "filter3xui-worker/1.0",
          accept: "*/*",
        },
      });
    } catch {
      return new Response("subscription unavailable\n", { status: 502 });
    }
    if (!upstream.ok) {
      // Unknown subId (deleted client, typo): the panel answers 404
      // with no body — pass the status through, VPN clients only look
      // at the status.
      return new Response("not found\n", { status: upstream.status });
    }
    const rewritten = rewriteSub(await upstream.text());
    const headers = { "cache-control": "no-store" };
    for (const h of PASSTHROUGH_HEADERS) {
      const v = upstream.headers.get(h);
      if (v) headers[h.toLowerCase()] = v;
    }
    const ua = (request.headers.get("user-agent") || "").toLowerCase();
    if (ua.includes("sing-box") || ua.includes("sfa")) {
      const link = firstXhttpLink(rewritten);
      const profile = link ? singboxProfileFromLink(link, url.origin) : null;
      if (profile) {
        return new Response(JSON.stringify(profile), {
          headers: {
            ...headers,
            "content-type": "application/json; charset=utf-8",
          },
        });
      }
      // No XHTTP link to build a profile from: fall through to the
      // base64 form instead of answering an empty profile.
    }
    return new Response(btoa(rewritten), {
      headers: {
        ...headers,
        "content-type": "text/plain; charset=utf-8",
      },
    });
  },
};

export { decodeSubBody, rewriteVlessLink, rewriteSub, firstXhttpLink, singboxProfileFromLink };
