// Node tests for the filter3xui subscription Worker (worker.js).
// Run: node tests/test_worker.mjs <rendered-worker.mjs>
// The rendered worker is worker.js with the __F3X_*__ placeholders
// filled in (render_worker_script in install.sh, or sed). No network,
// no Cloudflare: the upstream sub server is stubbed by replacing
// globalThis.fetch. Exits 0 when every check passes, 1 otherwise.
import { createRequire } from "node:module";

const workerPath = process.argv[2];
if (!workerPath) {
  console.error("usage: node tests/test_worker.mjs <rendered-worker.mjs>");
  process.exit(2);
}
const worker = await import(workerPath);
const { rewriteVlessLink, rewriteSub, decodeSubBody, singboxProfileFromLink, firstXhttpLink } = worker;
const handler = worker.default;

let pass = 0;
let fail = 0;
function check(name, cond, extra = "") {
  if (cond) { pass++; console.log(`ok - ${name}`); }
  else { fail++; console.log(`FAIL - ${name} ${extra}`); }
}

// The panel's own subscription for one client: the link the sub server
// generates (wrong host, raw port, empty security, per-client path,
// xmux extra blob) plus a WS link from another inbound, which must
// pass through untouched.
const PANEL_LINK = "vless://11111111-2222-3333-4444-555555555555@sub.vpn.example.com:13088?mode=packet-up&path=22222222-3333-4444-5555-666666666666-vx&security=&encryption=none&extra=%7B%22mode%22%3A%22packet-up%22%2C%22xPaddingBytes%22%3A%22100-1000%22%2C%22xmux%22%3A%7B%22maxConcurrency%22%3A8%7D%7D&type=xhttp#alice";
const WS_LINK = "vless://aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee@sub.vpn.example.com:13088?type=ws&security=&path=/ws#wsnode";
const B64_BODY = Buffer.from(PANEL_LINK + "\n" + WS_LINK).toString("base64");

// 1. One link: the three faults are fixed, the shared inbound path is used.
const out = rewriteVlessLink(PANEL_LINK);
const u = new URL(out);
check("rewrite: tunnel host", u.hostname === "vpn.example.com", out);
check("rewrite: port 443", u.port === "443", out);
check("rewrite: security=tls", u.searchParams.get("security") === "tls");
check("rewrite: sni/host/fp", u.searchParams.get("sni") === "vpn.example.com"
  && u.searchParams.get("host") === "vpn.example.com"
  && u.searchParams.get("fp") === "chrome");
check("rewrite: shared inbound path, not the client UUID",
  u.searchParams.get("path") === "11111111-2222-3333-4444-555555555555-vx", out);
check("rewrite: mode packet-up", u.searchParams.get("mode") === "packet-up");
check("rewrite: encryption=none", u.searchParams.get("encryption") === "none");
check("rewrite: extra blob dropped", u.searchParams.get("extra") === null);
check("rewrite: uuid + remark kept", u.username === "11111111-2222-3333-4444-555555555555"
  && decodeURIComponent(u.hash.slice(1)) === "alice");

// 2. A non-XHTTP link passes through unchanged.
check("rewrite: non-xhttp link unchanged", rewriteVlessLink(WS_LINK) === WS_LINK);
check("rewrite: garbage passes through", rewriteVlessLink("not a link") === "not a link");

// 3. The whole subscription body: base64 in, rewritten links out.
const rw = rewriteSub(B64_BODY);
const lines = rw.split("\n");
check("rewriteSub: two links out", lines.length === 2, rw);
check("rewriteSub: xhttp link rewritten", lines[0].includes("@vpn.example.com:443?")
  && lines[0].includes("security=tls"));
check("rewriteSub: ws link untouched", lines[1] === WS_LINK);
// A raw (non-base64) body works too.
const rwRaw = rewriteSub(PANEL_LINK + "\n" + WS_LINK);
check("rewriteSub: raw body works", rwRaw.split("\n")[0].includes("@vpn.example.com:443?"));
check("decodeSubBody: empty body", decodeSubBody("") === "");
check("decodeSubBody: base64 decoded", decodeSubBody(B64_BODY).includes("vless://"));
check("firstXhttpLink finds the xhttp link",
  firstXhttpLink(rw) !== null && firstXhttpLink(rw).includes("@vpn.example.com:443?"));

// 4. sing-box JSON profile from the rewritten link.
const profile = singboxProfileFromLink(firstXhttpLink(rw), "https://filter3xui-sub.testsub.workers.dev");
check("sing-box: profile built", profile !== null);
if (profile) {
  const ob = profile.outbounds[0];
  check("sing-box: vless outbound on the tunnel host :443",
    ob.type === "vless" && ob.server === "vpn.example.com" && ob.server_port === 443);
  check("sing-box: xhttp transport with path + mode",
    ob.transport.type === "xhttp"
    && ob.transport.path === "11111111-2222-3333-4444-555555555555-vx"
    && ob.transport.mode === "packet-up", JSON.stringify(ob.transport));
  check("sing-box: tls with sni + chrome utls",
    ob.tls.enabled === true && ob.tls.server_name === "vpn.example.com"
    && ob.tls.utls.fingerprint === "chrome");
  check("sing-box: tag is the client name", ob.tag === "alice");
  check("sing-box: final is the client outbound", profile.route.final === "alice");
  check("sing-box: Iran bypass rule-set present",
    profile.route.rule_set.some((rs) => rs.tag === "site-ir")
    && profile.route.rule_set.some((rs) => rs.tag === "geoip-ir"));
}
check("sing-box: non-vless link gives no profile",
  singboxProfileFromLink("https://example.com/", "https://x.example.com") === null);

// 5. The fetch handler, with the upstream sub server stubbed.
const SUB_ID = "AAAAAAAAAAAAAAAA";
globalThis.fetch = async (url, init) => {
  const s = String(url);
  if (s === `https://sub.vpn.example.com/AbCdEfGhIjKlMnOp/${SUB_ID}`) {
    // The panel answers base64 (subEncrypt on) with subscription headers.
    return new Response(B64_BODY, {
      status: 200,
      headers: {
        "Subscription-Userinfo": "upload=0; download=0; total=0; expire=0",
        "Profile-Update-Interval": "12",
      },
    });
  }
  return new Response("", { status: 404 });
};
const origin = "https://filter3xui-sub.testsub.workers.dev";

// v2rayNG UA -> base64, rewritten, headers passed through.
let r = await handler.fetch(new Request(`${origin}/sub/${SUB_ID}`, {
  headers: { "user-agent": "v2rayNG/1.0" },
}));
check("handler: v2rayNG gets 200", r.status === 200, `got ${r.status}`);
check("handler: v2rayNG gets the userinfo header",
  r.headers.get("subscription-userinfo") === "upload=0; download=0; total=0; expire=0");
const decoded = Buffer.from(await r.text(), "base64").toString();
check("handler: v2rayNG body is the rewritten link",
  decoded.split("\n")[0].includes("@vpn.example.com:443?") && decoded.split("\n")[1] === WS_LINK, decoded);

// sing-box UA -> JSON profile.
r = await handler.fetch(new Request(`${origin}/sub/${SUB_ID}`, {
  headers: { "user-agent": "sing-box 1.12.0" },
}));
check("handler: sing-box gets 200", r.status === 200, `got ${r.status}`);
check("handler: sing-box gets JSON",
  (r.headers.get("content-type") || "").includes("application/json"));
const j = await r.json();
check("handler: sing-box JSON has the xhttp outbound",
  j.outbounds[0].transport.type === "xhttp" && j.outbounds[0].server === "vpn.example.com");

// Unknown subId -> 404, like the panel.
r = await handler.fetch(new Request(`${origin}/sub/ZZZZZZZZZZZZZZZZ`, {
  headers: { "user-agent": "v2rayNG/1.0" },
}));
check("handler: unknown subId is 404", r.status === 404, `got ${r.status}`);

// Health + root answer 200; anything else is 404.
r = await handler.fetch(new Request(`${origin}/health`));
check("handler: /health is ok", r.status === 200 && (await r.text()).trim() === "ok");
r = await handler.fetch(new Request(`${origin}/`));
check("handler: / is 200", r.status === 200);
r = await handler.fetch(new Request(`${origin}/nope`));
check("handler: unknown path is 404", r.status === 404);

console.log(`\n${pass} passed, ${fail} failed`);
process.exit(fail === 0 ? 0 : 1);
