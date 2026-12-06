#!/bin/bash
# filter3xui — 3x-ui panel + VLESS-XHTTP over a Cloudflare named tunnel.
# One script, one run: it asks for a Cloudflare API token and the public
# hostnames, creates the named tunnel + DNS records by API, installs
# MHSanaei 3x-ui, creates the VLESS-XHTTP inbound (plain, packet-up — the
# phone-proven settings), starts cloudflared, starts a small local
# rewrite service that serves each user a rewritten subscription on the
# user's OWN domain (the panel's own subscription has the same three
# faults as its direct links, so the service fetches it from the panel
# on localhost and rewrites it to the tunnel form; v0.4.2 also sets the
# panel's subURI setting to the rewrite-service base, so the sub URL the
# panel itself shows is the working one), and prints the panel
# URL with username/password plus the client config link and the main
# client's subscription URL. Without an API token it falls back to a
# dashboard tunnel run token, or to panel-only install with
# `filter3xui tunnel-setup` later. Never touches ~/sui-vpn or sui-panel.
# One-command install:
#   curl -fsSL https://github.com/davang4/filter3xui/archive/refs/heads/main.tar.gz | tar xz
#   cd filter3xui-main && sudo bash install.sh install
# After install the global command is: sudo filter3xui

FILTER3XUI_VERSION="0.4.3"
XUI_PIN_FALLBACK="v3.11.0"

if [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != "root" ]; then
  TARGET_HOME=$(eval echo "~$SUDO_USER")
else
  TARGET_HOME=${HOME:-/root}
fi
D="$TARGET_HOME/filter3xui"
STATE="$D/state.env"
BACKUP_DIR="$D/backups"

XUI_DIR="/usr/local/x-ui"
XUI_DB="/etc/x-ui/x-ui.db"
XUI_RESULT="/etc/x-ui/install-result.env"
XUI_BIN="/usr/local/x-ui/x-ui"
XUI_DB=${XUI_DB:-/etc/x-ui/x-ui.db}
CLOUDFLARED_BIN="/usr/local/bin/cloudflared"
TUNNEL_UNIT="/etc/systemd/system/filter3xui-tunnel.service"
SUB_UNIT="/etc/systemd/system/filter3xui-sub.service"

# ---------------------------------------------------------------- helpers
info()  { echo "[filter3xui] $*"; }
warn()  { echo "[filter3xui] WARNING: $*" >&2; }
fail()  { echo "[filter3xui] ERROR: $*" >&2; }

need_root() {
  if [ "$EUID" -ne 0 ]; then fail "run as root (sudo)"; return 1; fi
  return 0
}

load_state() { [ -f "$STATE" ] && . "$STATE"; return 0; }

save_state() {
  mkdir -p "$D"
  {
    printf 'PANEL_PORT=%s\n' "${PANEL_PORT:-}"
    printf 'PANEL_SCHEME=%s\n' "${PANEL_SCHEME:-http}"
    printf 'PANEL_HOST=%s\n' "${PANEL_HOST:-}"
    printf 'SUB_PORT=%s\n' "${SUB_PORT:-}"
    printf 'SUB_HOST=%s\n' "${SUB_HOST:-}"
    printf 'SUB_SCHEME=%s\n' "${SUB_SCHEME:-http}"
    printf 'SUB_PATH=%s\n' "${SUB_PATH:-}"
    printf 'SUB_REWRITE_PORT=%s\n' "${SUB_REWRITE_PORT:-}"
    printf 'XHTTP_PORT=%s\n' "${XHTTP_PORT:-}"
    printf 'XHTTP_MODE=%s\n' "${XHTTP_MODE:-stream-one}"
    printf 'TUNNEL_HOST=%s\n' "${TUNNEL_HOST:-}"
    printf 'TUNNEL_NAME=%s\n' "${TUNNEL_NAME:-filter3xui}"
    printf 'TUNNEL_ID=%s\n' "${TUNNEL_ID:-}"
    printf 'CF_ACCOUNT_ID=%s\n' "${CF_ACCOUNT_ID:-}"
    printf 'CF_MODE=%s\n' "${CF_MODE:-none}"
    printf 'VLESS_UUID=%s\n' "${VLESS_UUID:-}"
    printf 'VLESS_ENKEY=%s\n' "${VLESS_ENKEY:-}"
    printf 'VLESS_ENC=%s\n' "${VLESS_ENC:-none}"
    printf 'INBOUND_ID=%s\n' "${INBOUND_ID:-}"
    printf 'CLIENT_SUBID=%s\n' "${CLIENT_SUBID:-}"
    printf 'XUI_VERSION=%s\n' "${XUI_VERSION:-}"
    printf 'PANEL_API_BASE=%s\n' "${PANEL_API_BASE:-}"
  } > "$STATE"
  chmod 600 "$STATE"
}

port_free() {
  # port_free <port> — true when nothing listens on the TCP port.
  ! ss -tln 2>/dev/null | grep -q ":$1 "
}

port_owner() {
  # port_owner <port> — prints the process holding the port, if any.
  ss -tlnp 2>/dev/null | grep ":$1 " | head -1 | sed 's/^ *//'
}

port_held_by_xui() {
  # port_held_by_xui <port> — true when the port belongs to the x-ui
  # install itself: either a listener on it is the x-ui process, or
  # the port is one of the existing install's panel/sub ports from the
  # DB and no other process is identifiably holding it. The installer
  # owns that process and will stop/restart it, so the port is ours,
  # not a clash (proven 2026-12-05: v0.2.2 kept :2020 and then
  # rejected it as "already in use" because the running x-ui held it;
  # the sub-port check also ping-ponged 2097<->2098 by treating x-ui's
  # own sub port as taken).
  local port="$1" owner
  if ss -tlnp 2>/dev/null | grep ":$port " | grep -q '"x-ui"'; then return 0; fi
  owner=$(port_owner "$port")
  case "$owner" in
    *'users:(("'*) return 1 ;;  # an identifiable process, not x-ui
  esac
  [ -n "${EXISTING_PANEL_PORT:-}" ] && [ "$port" = "$EXISTING_PANEL_PORT" ] && return 0
  [ -n "${EXISTING_SUB_PORT:-}" ] && [ "$port" = "$EXISTING_SUB_PORT" ] && return 0
  return 1
}

port_held_by_sub_service() {
  # port_held_by_sub_service <port> — true when the port is held by our
  # own subscription rewrite service: the service answers /health with
  # "ok" on its port. On a re-run the service from the previous install
  # still holds its port; that port is ours, not a clash, so the
  # installer keeps it instead of picking a new one (and the ingress
  # would then point at a port the service is not on).
  local port="$1"
  [ "$(curl -s --max-time 2 "http://127.0.0.1:$port/health" 2>/dev/null)" = "ok" ]
}

first_free_port() {
  # first_free_port <start> <end> — prints the first free TCP port in range.
  local p
  for p in $(seq "$1" "$2"); do
    if port_free "$p"; then echo "$p"; return 0; fi
  done
  return 1
}

require_port_free() {
  # require_port_free <port> <what> — stop with the remedy when taken.
  local port="$1" what="$2" owner
  if port_free "$port"; then return 0; fi
  owner=$(port_owner "$port")
  fail "port $port ($what) is already in use: ${owner:-unknown process}"
  fail "free it first, or re-run with a different port — nothing was changed"
  return 1
}

require_port_free_or_xui() {
  # require_port_free_or_xui <port> <what> — like require_port_free,
  # but a port held by the x-ui process itself is ours: the installer
  # owns that process and will stop/restart it. Only fails when
  # something other than x-ui holds the port, naming the owner.
  local port="$1" what="$2" owner
  if port_free "$port" || port_held_by_xui "$port"; then return 0; fi
  owner=$(port_owner "$port")
  fail "port $port ($what) is already in use: ${owner:-unknown process}"
  fail "free it first, or re-run with a different port — nothing was changed"
  return 1
}

ask_with_default() {
  # ask_with_default <var-name> <prompt> <default>
  # Keeps the current value when already set; asks on a TTY (empty answer
  # keeps the default); uses the default when stdin is not a TTY, so a
  # piped / unattended install never hangs on a question.
  local var="$1" prompt="$2" def="$3" cur ans
  eval "cur=\${$var:-}"
  if [ -n "$cur" ]; then return 0; fi
  if [ -t 0 ]; then
    read -r -p "$prompt [$def]: " ans || ans=""
    [ -z "$ans" ] && ans="$def"
    printf -v "$var" '%s' "$ans"
  else
    printf -v "$var" '%s' "$def"
  fi
}

ask_hidden() {
  # ask_hidden <var-name> <prompt> — reads a secret hidden on a TTY.
  # Keeps a preset value (env); on a non-TTY an unset value stays empty.
  local var="$1" prompt="$2" cur ans
  eval "cur=\${$var:-}"
  if [ -n "$cur" ]; then return 0; fi
  if [ -t 0 ]; then
    read -r -s -p "$prompt" ans || ans=""
    echo
    printf -v "$var" '%s' "$ans"
  fi
}

ask_port() {
  # ask_port <var-name> <prompt> <default> — a TCP port number.
  # Keeps a preset value (env/state) after validating digits + range;
  # asks on a TTY (Enter keeps the default) and loops until valid;
  # on a non-TTY uses the preset or the default.
  local var="$1" prompt="$2" def="$3" cur ans
  eval "cur=\${$var:-}"
  if [ -n "$cur" ]; then
    case "$cur" in *[!0-9]*|'') fail "$var must be a port number: $cur"; return 1 ;; esac
    [ "$cur" -ge 1 ] && [ "$cur" -le 65535 ] || { fail "$var out of range: $cur"; return 1; }
    return 0
  fi
  if [ -t 0 ]; then
    while true; do
      read -r -p "$prompt [$def]: " ans || ans=""
      [ -z "$ans" ] && ans="$def"
      case "$ans" in *[!0-9]*|'') warn "not a port number: $ans"; continue ;; esac
      [ "$ans" -ge 1 ] && [ "$ans" -le 65535 ] || { warn "port out of range: $ans"; continue; }
      printf -v "$var" '%s' "$ans"
      return 0
    done
  fi
  printf -v "$var" '%s' "$def"
}

clean_token() {
  # clean_token <token> — strips a pasted "cloudflared tunnel run --token X"
  # command down to the token itself.
  local t="$1"
  t=${t##*--token }
  t=${t%% *}
  printf '%s' "$t"
}

valid_hostname() {
  # valid_hostname <name> — dotted labels of letters/digits/hyphens.
  case "$1" in
    *..*|.*|*.|*" "*|*"/"*|*":"*) return 1 ;;
  esac
  [ "${#1}" -le 253 ] && printf '%s' "$1" | grep -Eq '^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)+$'
}

valid_tunnel_name() {
  # valid_tunnel_name <name> — Cloudflare tunnel names: letters, digits,
  # hyphen and underscore, 1-64 chars.
  printf '%s' "$1" | grep -Eq '^[A-Za-z0-9_-]{1,64}$'
}

db_sub_port() {
  # Prints the subscription port stored in the 3x-ui DB, or nothing.
  [ -f "$XUI_DB" ] || return 0
  XUI_DB="$XUI_DB" python3 - <<'PYEOF' 2>/dev/null
import json, os, sqlite3
try:
    db = sqlite3.connect(os.environ.get("XUI_DB", "/etc/x-ui/x-ui.db"))
    row = db.execute("SELECT value FROM settings WHERE key='subPort'").fetchone()
    if row and row[0] is not None:
        v = row[0]
        try:
            j = json.loads(v)
            if isinstance(j, dict):
                print(j.get("subPort", ""))
            else:
                print(j)
        except Exception:
            print(v)
except Exception:
    pass
PYEOF
}

db_sub_path() {
  # db_sub_path — prints the subscription base path stored in the 3x-ui
  # DB (settings.subPath), without slashes. When the panel never stored
  # one, prints "sub": the panel defaults a missing subPath to "/sub/",
  # so callers must not get an empty path from a healthy panel. Prints
  # nothing only when the DB itself is unreadable. The panel's
  # subscription is fetched at /<subPath>/<subId> on the sub server, so
  # the rewrite service needs this exact value to fetch it from
  # the panel's sub server on localhost. Same value shapes as db_sub_port: a plain string or a
  # JSON string.
  [ -f "$XUI_DB" ] || return 0
  XUI_DB="$XUI_DB" python3 - <<'PYEOF' 2>/dev/null
import json, os, sqlite3
try:
    db = sqlite3.connect(os.environ.get("XUI_DB", "/etc/x-ui/x-ui.db"))
    row = db.execute("SELECT value FROM settings WHERE key='subPath'").fetchone()
    v = ""
    if row and row[0] is not None:
        v = row[0]
        try:
            j = json.loads(v)
            if isinstance(j, dict):
                v = j.get("subPath", "")
            elif isinstance(j, str):
                v = j
        except Exception:
            pass
    print(str(v).strip("/") or "sub")
except Exception:
    pass
PYEOF
}

db_panel_port() {
  # Prints the panel port stored in the 3x-ui DB (webPort), or nothing.
  # Same value shapes as db_sub_port: plain digits or a JSON string/dict.
  [ -f "$XUI_DB" ] || return 0
  XUI_DB="$XUI_DB" python3 - <<'PYEOF' 2>/dev/null
import json, os, sqlite3
try:
    db = sqlite3.connect(os.environ.get("XUI_DB", "/etc/x-ui/x-ui.db"))
    row = db.execute("SELECT value FROM settings WHERE key='webPort'").fetchone()
    if row and row[0] is not None:
        v = row[0]
        try:
            j = json.loads(v)
            if isinstance(j, dict):
                print(j.get("webPort", ""))
            else:
                print(j)
        except Exception:
            print(v)
except Exception:
    pass
PYEOF
}

db_panel_user() {
  # Prints the first panel username from the 3x-ui DB users table, or
  # nothing. A pre-existing install made by hand has no
  # install-result.env, so the username must come from here (the DB is
  # the only place it lives).
  [ -f "$XUI_DB" ] || return 0
  XUI_DB="$XUI_DB" python3 - <<'PYEOF' 2>/dev/null
import os, sqlite3
try:
    db = sqlite3.connect(os.environ.get("XUI_DB", "/etc/x-ui/x-ui.db"))
    row = db.execute("SELECT username FROM users ORDER BY id LIMIT 1").fetchone()
    if row and row[0]:
        print(row[0])
except Exception:
    pass
PYEOF
}

db_panel_base_path() {
  # Prints the panel web base path stored in the 3x-ui DB, or nothing.
  # Same value shapes as db_panel_port: plain "/base/" or a JSON string.
  [ -f "$XUI_DB" ] || return 0
  XUI_DB="$XUI_DB" python3 - <<'PYEOF' 2>/dev/null
import json, os, sqlite3
try:
    db = sqlite3.connect(os.environ.get("XUI_DB", "/etc/x-ui/x-ui.db"))
    row = db.execute("SELECT value FROM settings WHERE key='webBasePath'").fetchone()
    if row and row[0] is not None:
        v = row[0]
        try:
            j = json.loads(v)
            print(j if isinstance(j, str) else v)
        except Exception:
            print(v)
except Exception:
    pass
PYEOF
}

db_inbound_on_port() {
  # db_inbound_on_port <port> — describes the inbound on that port, if
  # any, from the panel DB. Prints one tab-separated line:
  #   "reuse<TAB><id><TAB><client-uuid><TAB><subId>" — a VLESS-XHTTP
  #   inbound with the PROVEN settings (decryption none, mode packet-up),
  #   safe to reuse on a re-run instead of creating a second inbound
  #   on the same port;
  #   "other<TAB><id>" — an inbound is on the port but is not that shape
  #   (e.g. an old ML-KEM / stream-one inbound), so it must not be
  #   reused and a new one cannot bind there either;
  # nothing when no inbound is on the port. Returns 1 when nothing was
  # printed. Only settings/stream_settings are read, so it does not
  # depend on the protocol column.
  local port="$1"
  [ -f "$XUI_DB" ] || return 1
  XUI_DB="$XUI_DB" FILTER3XUI_PORT="$port" python3 - <<'PYEOF' 2>/dev/null
import json, os, sqlite3, sys
try:
    db = sqlite3.connect(os.environ.get("XUI_DB", "/etc/x-ui/x-ui.db"))
    rows = db.execute(
        "SELECT id, settings, stream_settings FROM inbounds WHERE port=?",
        (int(os.environ["FILTER3XUI_PORT"]),)).fetchall()
except Exception:
    raise SystemExit(1)
for row in rows:
    try:
        s = json.loads(row[1] or "{}")
        t = json.loads(row[2] or "{}")
    except Exception:
        print("other\t%s" % row[0])
        raise SystemExit(0)
    clients = s.get("clients") or []
    xhttp = t.get("xhttpSettings") or {}
    if (t.get("network") == "xhttp" and s.get("decryption") == "none"
            and xhttp.get("mode") == "packet-up" and clients):
        c = clients[0]
        print("reuse\t%s\t%s\t%s" % (row[0], c.get("id", ""), c.get("subId", "")))
        raise SystemExit(0)
    print("other\t%s" % row[0])
    raise SystemExit(0)
raise SystemExit(1)
PYEOF
}

db_xhttp_clients() {
  # db_xhttp_clients — prints one tab-separated line per ENABLED client
  # of the XHTTP inbound (by INBOUND_ID from state, else by XHTTP_PORT):
  #   "<uuid><TAB><email><TAB><inbound-path><TAB><mode><TAB><subId>"
  # The path and mode come from the INBOUND's stream_settings, because
  # every client of one inbound shares the same xhttp path (the inbound
  # was created with the main client's UUID as its path). The subId is
  # the per-client subscription secret: the rewrite service serves
  # /<subPath>/<subId>, so `clients` needs it next to the direct link. Only
  # the settings/stream_settings columns are read. Returns 1 when the
  # DB, the inbound, or its client list is missing.
  [ -f "$XUI_DB" ] || return 1
  XUI_DB="$XUI_DB" FILTER3XUI_INBOUND_ID="${INBOUND_ID:-}" FILTER3XUI_PORT="${XHTTP_PORT:-}" python3 - <<'PYEOF' 2>/dev/null
import json, os, sqlite3, sys
try:
    db = sqlite3.connect(os.environ.get("XUI_DB", "/etc/x-ui/x-ui.db"))
    inbound_id = os.environ.get("FILTER3XUI_INBOUND_ID", "")
    port = os.environ.get("FILTER3XUI_PORT", "")
    if inbound_id.isdigit():
        row = db.execute(
            "SELECT settings, stream_settings FROM inbounds WHERE id=?",
            (int(inbound_id),)).fetchone()
    elif port.isdigit():
        row = db.execute(
            "SELECT settings, stream_settings FROM inbounds WHERE port=?",
            (int(port),)).fetchone()
    else:
        row = None
    if not row:
        raise SystemExit(1)
    s = json.loads(row[0] or "{}")
    t = json.loads(row[1] or "{}")
except SystemExit:
    raise
except Exception:
    raise SystemExit(1)
xhttp = t.get("xhttpSettings") or {}
path = xhttp.get("path", "") or ""
mode = xhttp.get("mode", "") or ""
clients = s.get("clients") or []
if not clients:
    raise SystemExit(1)
printed = 0
for c in clients:
    if not c.get("enable", True):
        continue
    uuid = c.get("id", "") or ""
    email = c.get("email", "") or uuid
    subid = c.get("subId", "") or ""
    if not uuid:
        continue
    print("%s\t%s\t%s\t%s\t%s" % (uuid, email, path, mode, subid))
    printed += 1
raise SystemExit(0 if printed else 1)
PYEOF
}

default_xhttp_port() {
  # default_xhttp_port — the XHTTP port to suggest: the port of an
  # existing reusable inbound first (a re-run reuses it instead of
  # opening a second one), otherwise the first free port in 13088-13099.
  local p
  for p in $(seq 13088 13099); do
    if db_inbound_on_port "$p" 2>/dev/null | grep -q '^reuse'; then
      echo "$p"
      return 0
    fi
  done
  first_free_port 13088 13099
}

require_xhttp_port() {
  # require_xhttp_port <port> — the XHTTP port must be free, UNLESS our
  # own VLESS-XHTTP inbound already listens on it: a re-run after a
  # successful install reuses that inbound instead of failing (proven
  # 2026-12-05: the strict check aborted a re-run with the inbound
  # already on 13088). A foreign inbound on the port still stops the
  # install — a second one cannot bind there.
  local port="$1" desc
  if port_free "$port"; then return 0; fi
  desc=$(db_inbound_on_port "$port" 2>/dev/null || true)
  case "$desc" in
    reuse*) info "reusing the existing XHTTP inbound on :$port"; return 0 ;;
    other*) fail "an inbound already exists on :$port with different settings — remove it in the panel or re-run with another XHTTP port"; return 1 ;;
  esac
  require_port_free "$port" "XHTTP inbound"
}

gen_password() {
  # A random 16-char alphanumeric panel password. Shell-safe, so it can
  # go into install-result.env and `x-ui setting -password` as-is, and
  # it is never printed or logged.
  tr -dc 'A-Za-z0-9' </dev/urandom | head -c 16; echo
}

write_panel_result_file() {
  # write_panel_result_file <user> <pass> <port> <base> — writes
  # install-result.env (mode 600) with the credentials the installer
  # itself reads back (panel_detect / panel_creds / panel_base_path).
  # Used when a pre-existing install has no result file at all. Values
  # are single-quoted (the username comes from the DB and may hold
  # shell-special characters); the file is sourced, so this is safe.
  local user="$1" pass="$2" port="$3" base="$4"
  # The DB stores the base path WITH slashes ("/base/"); the upstream
  # installer writes it WITHOUT. Strip them so every reader sees the
  # upstream format (proven 2026-12-05: a slashed value made panel_detect
  # request //base//csrf-token, which Go 301s and curl without -L never
  # follows, so the login failed).
  base=${base#/}; base=${base%/}
  {
    printf 'XUI_USERNAME=%s\n' "'${user//\'/\'\\\'\'}'"
    printf 'XUI_PASSWORD=%s\n' "'${pass//\'/\'\\\'\'}'"
    printf 'XUI_PANEL_PORT=%s\n' "'${port//\'/\'\\\'\'}'"
    printf 'XUI_WEB_BASE_PATH=%s\n' "'${base//\'/\'\\\'\'}'"
  } > "$XUI_RESULT" || return 1
  chmod 600 "$XUI_RESULT"
}

early_panel_scheme() {
  # early_panel_scheme — when a panel is already running (a pre-existing
  # install), detect its scheme NOW so the FIRST ingress PUT already
  # carries the right panel scheme. Sets PANEL_SCHEME when the running
  # panel answers; the post-install re-PUT after wait_panel stays as a
  # fallback (the scheme can change across the reinstall). No-op when
  # no panel is running or the scheme is already known.
  local scheme
  if [ -n "${PANEL_SCHEME:-}" ] || [ -z "${EXISTING_PANEL_PORT:-}" ]; then return 0; fi
  scheme=$(panel_scheme "$PANEL_PORT" 2>/dev/null || echo "")
  if [ -n "$scheme" ]; then
    PANEL_SCHEME="$scheme"
    info "existing panel serves $PANEL_SCHEME — the tunnel ingress will use it"
  fi
  return 0
}

early_sub_scheme() {
  # early_sub_scheme — the same early detection as early_panel_scheme,
  # for the subscription server: when a sub server is already running
  # (a pre-existing install), detect its scheme NOW so the FIRST
  # ingress PUT already carries the right sub scheme. A pre-existing
  # install with a cert configured serves the sub server over HTTPS
  # (proven live 2026-12-05: "Sub server running HTTPS on [::]:2097"),
  # while a fresh install with XUI_SSL_MODE=none is plain HTTP. Sets
  # SUB_SCHEME when the running sub server answers; the post-install
  # re-PUT after wait_panel stays as a fallback. No-op when no sub
  # server is running or the scheme is already known.
  local scheme
  if [ -n "${SUB_SCHEME:-}" ] || [ -z "${EXISTING_SUB_PORT:-}" ]; then return 0; fi
  scheme=$(panel_scheme "$SUB_PORT" 2>/dev/null || echo "")
  if [ -n "$scheme" ]; then
    SUB_SCHEME="$scheme"
    info "existing subscription server serves $SUB_SCHEME — the rewrite service will fetch it that way"
  fi
  return 0
}

# ---------------------------------------------------------------- subscription rewrite service
# v0.4.0 replaced the v0.3.0 Cloudflare Worker with a local service:
# the user wants the subscription on his OWN domain, not a Cloudflare Workers address.
# address. The service (sub_rewrite.py, stdlib-only Python) runs on
# localhost under systemd (filter3xui-sub.service) and is served on
# the subscription hostname through the tunnel on port 443. It fetches
# the panel's subscription from the panel's sub server on localhost
# and rewrites every XHTTP link to the tunnel form on every fetch —
# the same rewrite the Worker did, now on the server itself.
sub_rewrite_template_path() {
  # sub_rewrite_template_path — prints where sub_rewrite.py (the
  # subscription rewrite service) lives: next to install.sh when
  # running from the extracted tarball, else the copy saved in the
  # state dir on a previous install. The installed
  # /usr/local/bin/filter3xui has no sub_rewrite.py next to it, so a
  # re-run from the installed command needs the saved copy.
  if [ -f "$(dirname "$0")/sub_rewrite.py" ]; then
    printf '%s/sub_rewrite.py' "$(dirname "$0")"
  elif [ -f "$D/sub-rewrite-template.py" ]; then
    printf '%s' "$D/sub-rewrite-template.py"
  else
    return 1
  fi
}

sub_url_for() {
  # sub_url_for <subId> — the per-user subscription URL on the user's
  # OWN domain: https://<sub-host>/<subPath>/<subId> (port 443, no
  # Cloudflare Workers address). The panel's displayed sub URL carries the sub port
  # (e.g. x3panel.<zone>:2097/...) which a tunnel cannot route — the
  # ingress routes by hostname, not port — so the sub gets its own
  # second-level hostname (SUB_HOST) and the local rewrite service
  # answers it on 443. Prints nothing when the sub hostname or the
  # sub path is not known yet: the caller then shows only the direct
  # link.
  local subid="$1"
  [ -n "${SUB_HOST:-}" ] && [ -n "${SUB_PATH:-}" ] && [ -n "$subid" ] || return 1
  printf 'https://%s/%s/%s' "$SUB_HOST" "$SUB_PATH" "$subid"
}

deploy_sub_service() {
  # deploy_sub_service — the subscription step of the install: the
  # local rewrite service (sub_rewrite.py) on localhost, served on the
  # user's own domain through the tunnel. Reads the panel's sub path
  # from the panel DB, writes the systemd unit
  # (filter3xui-sub.service) with the tunnel hostname + DB path +
  # sub scheme, and (re)starts it. The service reads subPort/subPath
  # and the inbound's xhttp path live from the panel DB on every
  # fetch, so a client created in the panel works with NO service
  # restart. Returns 0 when the service is up (or was already up);
  # returns 1 with a warning — never aborting the install — when the
  # panel DB, the sub path, or the service is missing. A v0.3.0 state
  # (WORKER_* vars) is ignored: no Worker is deployed and an old
  # Worker, if one was deployed, is left inert (the install summary
  # says it can be deleted from the Cloudflare dashboard).
  local template sub_path
  template=$(sub_rewrite_template_path) || { warn "subscription rewrite template not found — subscriptions need a re-run from the install tarball"; return 1; }
  # Keep the template for re-runs from the installed command.
  if [ "$template" != "$D/sub-rewrite-template.py" ]; then
    cp "$template" "$D/sub-rewrite-template.py" 2>/dev/null || warn "could not save the rewrite template in $D"
  fi
  cp "$template" "$D/sub_rewrite.py" 2>/dev/null || { warn "could not install sub_rewrite.py in $D"; return 1; }
  chmod 644 "$D/sub_rewrite.py" 2>/dev/null || true
  sub_path=$(db_sub_path)
  if [ -z "$sub_path" ]; then
    warn "no subscription path in the panel DB — the rewrite service cannot start (is the panel up?)"
    return 1
  fi
  SUB_PATH="$sub_path"
  # The inbound must exist, or the service has nothing to rewrite.
  if ! db_xhttp_clients >/dev/null 2>&1; then
    warn "no XHTTP inbound in the panel DB — the rewrite service cannot start (create the inbound first)"
    return 1
  fi
  SUB_REWRITE_PORT=${SUB_REWRITE_PORT:-$(first_free_port 13090 13099 || echo "")}
  [ -n "$SUB_REWRITE_PORT" ] || { fail "no free port in 13090-13099 for the rewrite service"; return 1; }
  save_state
  # Write the unit. The service only needs the tunnel hostname, the DB
  # path, the inbound locator, the public sub hostname (for the
  # geoip-ir URL in the sing-box profile) and the sub server's scheme
  # — subPort, subPath and the inbound's xhttp path are read live from
  # the DB on every fetch.
  cat > "$SUB_UNIT" <<EOF
[Unit]
Description=filter3xui subscription rewrite service
After=network-online.target x-ui.service
Wants=network-online.target

[Service]
Type=simple
Environment=F3X_TUNNEL_HOST=$TUNNEL_HOST
Environment=F3X_XUI_DB=$XUI_DB
Environment=F3X_INBOUND_ID=${INBOUND_ID:-}
Environment=F3X_XHTTP_PORT=${XHTTP_PORT:-}
Environment=F3X_SUB_HOST=$SUB_HOST
Environment=F3X_SUB_SCHEME=${SUB_SCHEME:-http}
ExecStart=/usr/bin/python3 $D/sub_rewrite.py $SUB_REWRITE_PORT
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable filter3xui-sub.service 2>/dev/null || true
  systemctl restart filter3xui-sub.service 2>/dev/null || systemctl start filter3xui-sub.service
  # Live check: /health must answer "ok".
  local i
  for i in $(seq 1 10); do
    if [ "$(curl -s --max-time 2 "http://127.0.0.1:$SUB_REWRITE_PORT/health" 2>/dev/null)" = "ok" ]; then
      info "subscription rewrite service is up on 127.0.0.1:$SUB_REWRITE_PORT (https://$SUB_HOST/$SUB_PATH/<subId>)"
      save_state
      return 0
    fi
    sleep 1
  done
  fail "subscription rewrite service did not answer on 127.0.0.1:$SUB_REWRITE_PORT — check: journalctl -u filter3xui-sub.service -n 30"
  return 1
}

effective_panel_port() {
  # effective_panel_port <requested-port> — prints the panel port the
  # panel is actually on: the webPort stored in the 3x-ui DB when it is
  # a valid port number, otherwise the requested port. The upstream
  # installer keeps an existing install's webPort instead of applying
  # the requested one (proven 2026-12-05: asked for :2010, the panel
  # stayed on its old :2020 and the install aborted checking :2010).
  local requested="$1" actual
  actual=$(db_panel_port)
  case "$actual" in
    ''|*[!0-9]*) printf '%s' "$requested" ;;
    *)
      if [ "$actual" -ge 1 ] && [ "$actual" -le 65535 ] 2>/dev/null; then printf '%s' "$actual"; else printf '%s' "$requested"; fi
      ;;
  esac
}

set_db_sub_port() {
  # set_db_sub_port <port> — writes the subscription port into the 3x-ui
  # DB, keeping the stored value's shape (plain digits or JSON string).
  local port="$1"
  [ -f "$XUI_DB" ] || { fail "3x-ui DB not found at $XUI_DB"; return 1; }
  XUI_DB="$XUI_DB" FILTER3XUI_SUB_PORT="$port" python3 - <<'PYEOF'
import json, os, sqlite3
port = os.environ["FILTER3XUI_SUB_PORT"]
db = sqlite3.connect(os.environ.get("XUI_DB", "/etc/x-ui/x-ui.db"))
row = db.execute("SELECT value FROM settings WHERE key='subPort'").fetchone()
if row is None:
    db.execute("INSERT INTO settings(key, value) VALUES('subPort', ?)", (port,))
else:
    v = row[0] or ""
    try:
        j = json.loads(v)
        if isinstance(j, dict):
            j["subPort"] = port
            new = json.dumps(j)
        elif isinstance(j, str) and j.isdigit():
            new = json.dumps(port)
        elif isinstance(j, int):
            new = json.dumps(int(port))
        else:
            new = port
    except Exception:
        new = port
    db.execute("UPDATE settings SET value=? WHERE key='subPort'", (new,))
db.commit()
PYEOF
  [ "$?" -eq 0 ] || { fail "could not write the subscription port to the 3x-ui DB"; return 1; }
}

db_sub_uri() {
  # db_sub_uri — prints the panel's subscription base URI (settings.subURI)
  # from the 3x-ui DB, or nothing. Same value shapes as db_sub_path: a
  # plain string or a JSON string. The panel stores it as a plain string
  # (its saveSetting writes the value verbatim).
  [ -f "$XUI_DB" ] || return 0
  XUI_DB="$XUI_DB" python3 - <<'PYEOF' 2>/dev/null
import json, os, sqlite3
try:
    db = sqlite3.connect(os.environ.get("XUI_DB", "/etc/x-ui/x-ui.db"))
    row = db.execute("SELECT value FROM settings WHERE key='subURI'").fetchone()
    if row and row[0] is not None:
        v = row[0]
        try:
            j = json.loads(v)
            if isinstance(j, str):
                v = j
        except Exception:
            pass
        print(str(v))
except Exception:
    pass
PYEOF
}

sub_uri_base() {
  # sub_uri_base — prints the subscription base URI the panel should
  # show: https://<sub-host>/<subPath>/ (trailing slash), where
  # <subPath> is the panel's live sub path from the DB, or "sub" when
  # the DB has none. The per-user URL is this base + <subId>: the
  # panel's buildSingleURL joins the configured subURI and the subId
  # exactly this way (3x-ui subService.go joinPathWithID). Returns 1
  # when the sub hostname is unknown.
  local path
  [ -n "${SUB_HOST:-}" ] || return 1
  path=$(db_sub_path)
  [ -n "$path" ] || path="sub"
  printf 'https://%s/%s/' "$SUB_HOST" "$path"
}

panel_sub_fixed() {
  # panel_sub_fixed — true when the panel's own subscription URL points
  # at the rewrite service (the DB subURI equals the expected base).
  local expected actual
  expected=$(sub_uri_base 2>/dev/null || echo "")
  [ -n "$expected" ] || return 1
  actual=$(db_sub_uri 2>/dev/null || echo "")
  [ "$actual" = "$expected" ]
}

set_db_sub_uri() {
  # set_db_sub_uri <uri> — write the panel's subscription base URI into
  # the 3x-ui DB (settings.subURI) as a plain string, exactly as the
  # panel's own saveSetting does (upsert). The panel reads subURI from
  # the DB on every subscription-link request (getSetting does a DB
  # query, no cache — 3x-ui setting.go), so the new value takes effect
  # with NO panel restart. x-ui is RUNNING when this is called (step 9
  # runs after start_xui), so the write can hit a database lock: python
  # sqlite3 connects with a busy timeout (F3X_SUBURI_DB_TIMEOUT, default
  # 30s) and the write is retried (F3X_SUBURI_RETRIES, default 3).
  # Verifies by reading the value back; returns 1 when the stored value
  # does not match, so the caller never reports success on a write that
  # did not land.
  local uri="$1" timeout="${F3X_SUBURI_DB_TIMEOUT:-30}" tries="${F3X_SUBURI_RETRIES:-3}" attempt=0 rc=0
  [ -f "$XUI_DB" ] || { fail "3x-ui DB not found at $XUI_DB"; return 1; }
  while [ "$attempt" -lt "$tries" ]; do
    attempt=$((attempt+1))
    XUI_DB="$XUI_DB" FILTER3XUI_SUB_URI="$uri" FILTER3XUI_SUBURI_TIMEOUT="$timeout" python3 - <<'PYEOF'
import os, sqlite3, sys
uri = os.environ["FILTER3XUI_SUB_URI"]
timeout = float(os.environ.get("FILTER3XUI_SUBURI_TIMEOUT", "30"))
try:
    db = sqlite3.connect(os.environ.get("XUI_DB", "/etc/x-ui/x-ui.db"), timeout=timeout)
    db.execute("PRAGMA busy_timeout = %d" % int(timeout * 1000))
    row = db.execute("SELECT value FROM settings WHERE key='subURI'").fetchone()
    if row is None:
        db.execute("INSERT INTO settings(key, value) VALUES('subURI', ?)", (uri,))
    else:
        db.execute("UPDATE settings SET value=? WHERE key='subURI'", (uri,))
    db.commit()
except sqlite3.OperationalError:
    sys.exit(2)
PYEOF
    rc=$?
    if [ "$rc" -eq 0 ]; then
      if [ "$(db_sub_uri)" = "$uri" ]; then return 0; fi
      fail "subURI write did not stick in the 3x-ui DB (read back a different value)"
      return 1
    fi
    if [ "$rc" -ne 2 ]; then
      fail "could not write subURI to the 3x-ui DB (python failed, rc=$rc)"
      return 1
    fi
    [ "$attempt" -lt "$tries" ] && sleep 1
  done
  fail "could not write subURI to the 3x-ui DB after $tries tries (database is locked or unwritable — retry: sudo filter3xui deploy-sub)"
  return 1
}

set_panel_sub_uri() {
  # set_panel_sub_uri — point the panel's own subscription URL at the
  # local rewrite service (v0.4.2), so the sub a user copies FROM THE
  # PANEL works — the sui workflow (copy from the panel, paste in
  # v2rayNG/Hiddify). While subURI is empty the panel shows
  # https://<panel-host>:<subPort>/sub/<subId>, and a Cloudflare Tunnel
  # routes by hostname only on 443, so that :2097 address can never
  # work — the edge never listens on 2097 (proven live 2026-12-06).
  # The panel has a subURI setting (DB key "subURI", default "") and its
  # BuildURLs uses it VERBATIM as the subscription base (configuredURI
  # + subId; 3x-ui subService.go buildSingleURL/joinPathWithID),
  # falling back to the :port address only when it is empty. So set
  # subURI to the rewrite-service base https://<SUB_HOST>/<subPath>/
  # and the panel's own sub URL becomes the working one. The panel reads
  # subURI from the DB on every subscription request (getSetting does a
  # DB query, no cache — 3x-ui setting.go), so no panel restart is
  # needed. subPort stays 2097 and subJsonURI/subClashURI are untouched
  # (base64 /sub/ only; v2rayNG/Hiddify). Idempotent: when subURI
  # already equals the expected value, the write is skipped. On failure
  # it warns LOUDLY (never silently) with the exact fallback; it does
  # not abort the install, because the rewrite service itself still
  # works and `clients` prints the URL.
  local expected actual
  expected=$(sub_uri_base) || {
    warn "could not work out the panel subscription base URL (no sub hostname in state or no sub path in the DB) — the panel's own sub still points at :${SUB_PORT:-2097} and does NOT work; use the URL from: sudo filter3xui clients"
    return 1
  }
  actual=$(db_sub_uri)
  if [ "$actual" = "$expected" ]; then
    info "panel subscription URL already points at the rewrite service (${expected}<subId>)"
    return 0
  fi
  if set_db_sub_uri "$expected"; then
    info "panel subscription URL now points at the rewrite service: ${expected}<subId> — copy it from the panel and paste it in v2rayNG / Hiddify"
    return 0
  fi
  warn "could not set the panel's subscription URL (subURI) to $expected — the panel's own sub still points at :${SUB_PORT:-2097} and does NOT work; use the URL from: sudo filter3xui clients (or retry: sudo filter3xui deploy-sub)"
  return 1
}

detect_existing_xui() {
  # detect_existing_xui — when a 3x-ui is already on this server, print
  # the panel + subscription ports it is actually using, from its DB.
  # The upstream installer keeps an existing install's panel port
  # (webPort) instead of applying the requested one, so the user must
  # see these values before answering the port prompts. Sets
  # EXISTING_PANEL_PORT / EXISTING_SUB_PORT (empty when no install).
  EXISTING_PANEL_PORT=""; EXISTING_SUB_PORT=""
  if [ ! -f "$XUI_DB" ] && ! systemctl is-active --quiet x-ui.service 2>/dev/null; then
    return 0
  fi
  EXISTING_PANEL_PORT=$(db_panel_port)
  EXISTING_SUB_PORT=$(db_sub_port)
  if [ -n "$EXISTING_PANEL_PORT" ] || [ -n "$EXISTING_SUB_PORT" ]; then
    info "existing 3x-ui found: panel on :${EXISTING_PANEL_PORT:-?}, subscription on :${EXISTING_SUB_PORT:-?}"
  fi
  return 0
}

reset_panel_credentials() {
  # reset_panel_credentials — make the 3x-ui DB credentials match
  # install-result.env, creating that file when a pre-existing install
  # never had one. An upstream RE-install regenerates the DB password
  # but does NOT rewrite the file, so after a re-run the file and the
  # DB disagree and every API login fails (proven 2026-12-04). And an
  # install the user made himself has no file at all (proven 2026-12-05:
  # "no /etc/x-ui/install-result.env", Username: ?, Password: ?). In
  # that case the username comes from the DB users table, a fresh
  # password is generated and set with `x-ui setting`, and the file is
  # written (mode 600) so later runs find it — the file is written
  # BEFORE the DB is changed, so a failed `setting` call can be retried
  # by the next run, which re-syncs the DB to the file's password. The
  # password is never printed or logged.
  # Never aborts the install: on failure it warns and lets panel_detect
  # report the login problem instead. Call while x-ui is stopped.
  local user pass
  if [ ! -f "$XUI_RESULT" ]; then
    user=$(db_panel_user)
    [ -n "$user" ] || { warn "no panel user in the 3x-ui DB and no $XUI_RESULT — panel API login may fail (see TROUBLESHOOTING)"; return 0; }
    pass=$(gen_password)
    [ -n "$pass" ] || return 0
    write_panel_result_file "$user" "$pass" "${PANEL_PORT:-2053}" "$(db_panel_base_path)" \
      || { warn "could not write $XUI_RESULT — panel API login may fail (see TROUBLESHOOTING)"; return 0; }
    [ -x "$XUI_BIN" ] || return 0
    if "$XUI_BIN" setting -username "$user" -password "$pass" >/dev/null 2>&1; then
      info "panel credentials created (install-result.env was missing)"
    else
      warn "could not set panel credentials (panel API login may fail — see TROUBLESHOOTING)"
    fi
    return 0
  fi
  # shellcheck disable=SC1090
  . "$XUI_RESULT"
  user=${XUI_USERNAME:-}; pass=${XUI_PASSWORD:-}
  [ -n "$user" ] && [ -n "$pass" ] || return 0
  [ -x "$XUI_BIN" ] || return 0
  if "$XUI_BIN" setting -username "$user" -password "$pass" >/dev/null 2>&1; then
    info "panel credentials synced to install-result.env"
  else
    warn "could not sync panel credentials (panel API login may fail — see TROUBLESHOOTING)"
  fi
  return 0
}

panel_scheme() {
  # panel_scheme <port> — prints "http" or "https": the scheme the panel
  # on 127.0.0.1:<port> actually answers on. A pre-existing install may
  # have SSL configured, so its panel serves HTTPS only (proven live
  # 2026-12-05: "Web server running HTTPS on [::]:2020" while every
  # panel call used plain http:// and got nothing; on a fresh install
  # with XUI_SSL_MODE=none the panel is plain HTTP).
  # Probes plain http first, then https with -k (the panel cert is
  # self-signed). Prints nothing and returns 1 when neither answers.
  local port="$1" code
  code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 2 "http://127.0.0.1:$port/" 2>/dev/null || echo "000")
  case "$code" in [1-9][0-9][0-9]) printf 'http'; return 0 ;; esac
  code=$(curl -sk -o /dev/null -w '%{http_code}' --max-time 2 "https://127.0.0.1:$port/" 2>/dev/null || echo "000")
  case "$code" in [1-9][0-9][0-9]) printf 'https'; return 0 ;; esac
  return 1
}

panel_url() {
  # panel_url <path> — prints the panel base URL with the detected
  # scheme (PANEL_SCHEME, default http). Use for every panel call so
  # an HTTPS-only panel (pre-existing install with SSL) works.
  printf '%s://127.0.0.1:%s%s' "${PANEL_SCHEME:-http}" "$PANEL_PORT" "$1"
}

wait_panel() {
  # wait_panel <port> [tries] — true once the panel answers on
  # 127.0.0.1:<port>, over http or https (see panel_scheme). Sets the
  # global PANEL_SCHEME to the working scheme. Any HTTP status counts;
  # only "no answer" on either scheme fails.
  local port="$1" tries="${2:-10}" i scheme
  for i in $(seq 1 "$tries"); do
    scheme=$(panel_scheme "$port") && { PANEL_SCHEME="$scheme"; return 0; }
    sleep 1
  done
  return 1
}

start_xui() {
  # start_xui — start x-ui LOUDLY and prove the panel answers. The
  # v0.4.0 installer stopped x-ui in step 5 (credential reset / sub-port
  # setup) and its start was silent (2>/dev/null): when the start
  # failed, wait_panel failed, the install returned 1, and step 9
  # (deploy_sub_service) was never reached — leaving x-ui stopped, no
  # XHTTP inbound, and no rewrite service, while only the tunnel stayed
  # up (proven live 2026-12-06; the user started x-ui by hand and it
  # worked, so the panel and DB were fine). This helper never hides a
  # start failure: it prints the systemctl output and the journal tail
  # and returns 1, and it never returns success with x-ui stopped.
  local out rc=1
  out=$(systemctl enable --now x-ui.service 2>&1) && rc=0
  if [ "$rc" -ne 0 ]; then
    [ -n "$out" ] && printf '%s\n' "$out" >&2
    out=$(systemctl restart x-ui.service 2>&1) && rc=0 || { [ -n "$out" ] && printf '%s\n' "$out" >&2; }
  fi
  if [ "$rc" -ne 0 ] || ! systemctl is-active --quiet x-ui.service 2>/dev/null; then
    fail "could not start x-ui.service — the panel is stopped. Last journal lines:"
    journalctl -u x-ui.service --no-pager -n 20 >&2 || true
    fail "start it by hand and check the log: sudo systemctl start x-ui.service ; journalctl -u x-ui.service -n 50"
    return 1
  fi
  wait_panel "${PANEL_PORT:-2053}" || {
    fail "3x-ui panel did not answer on :${PANEL_PORT:-2053} after start — last journal lines:"
    journalctl -u x-ui.service --no-pager -n 20 >&2 || true
    return 1
  }
  return 0
}

verify_services() {
  # verify_services — the installer's final check (v0.4.1): every
  # service the install needs must be up before the install reports
  # success. A re-run that left x-ui stopped (v0.4.0) only showed up in
  # `status` afterwards; this gate catches it at install time. Returns
  # 1 (loud) when the panel or the rewrite service is down.
  local bad=0
  if ! systemctl is-active --quiet x-ui.service 2>/dev/null; then
    fail "final check: x-ui.service is not active — the panel is stopped (start it: sudo systemctl start x-ui.service)"
    bad=1
  elif ! wait_panel "${PANEL_PORT:-2053}" 2>/dev/null; then
    fail "final check: the panel does not answer on :${PANEL_PORT:-2053} (check: journalctl -u x-ui.service -n 30)"
    bad=1
  fi
  if [ -n "${SUB_REWRITE_PORT:-}" ]; then
    if ! systemctl is-active --quiet filter3xui-sub.service 2>/dev/null; then
      fail "final check: filter3xui-sub.service is not active — subscriptions will not work (retry: sudo filter3xui deploy-sub)"
      bad=1
    elif [ "$(curl -s --max-time 5 "http://127.0.0.1:$SUB_REWRITE_PORT/health" 2>/dev/null)" != "ok" ]; then
      fail "final check: the rewrite service does not answer /health on :$SUB_REWRITE_PORT (check: journalctl -u filter3xui-sub.service -n 30)"
      bad=1
    fi
  fi
  [ "$bad" -eq 0 ]
}

require_tunnel_host() {
  # require_tunnel_host — TUNNEL_HOST must end up a valid hostname.
  # Keeps a preset value (env or a previous state.env); otherwise asks on
  # a TTY and loops until the answer is valid, or fails on a non-TTY run.
  # There is deliberately NO example default: this repo is public, so no
  # real domain may appear in it.
  if [ -n "${TUNNEL_HOST:-}" ] && valid_hostname "$TUNNEL_HOST"; then return 0; fi
  TUNNEL_HOST=""
  if [ -t 0 ]; then
    while ! valid_hostname "$TUNNEL_HOST"; do
      read -r -p "Public hostname for the tunnel (e.g. vpn.example.com): " TUNNEL_HOST || TUNNEL_HOST=""
    done
    return 0
  fi
  fail "no valid hostname: set TUNNEL_HOST (e.g. TUNNEL_HOST=vpn.example.com) or run interactively"
  return 1
}

backup_before_change() {
  # Snapshot the 3x-ui DB + state before install/update. Keeps the last 5.
  mkdir -p "$BACKUP_DIR"
  local stamp f
  stamp=$(date +%Y%m%d-%H%M%S)
  f="$BACKUP_DIR/pre-change-$stamp.tar.gz"
  local items=()
  [ -f "$XUI_DB" ] && items+=("$XUI_DB")
  [ -f "$STATE" ] && items+=("$STATE")
  [ -f "$D/tunnel-token.env" ] && items+=("$D/tunnel-token.env")
  if [ "${#items[@]}" -eq 0 ]; then return 0; fi
  tar -czf "$f" "${items[@]}" 2>/dev/null || { warn "pre-change backup failed"; return 1; }
  chmod 600 "$f"
  ls -t "$BACKUP_DIR"/pre-change-*.tar.gz 2>/dev/null | tail -n +6 | xargs -r rm -f
  info "pre-change snapshot: $f"
}

resolve_latest_tag() {
  # Latest stable 3x-ui tag, or the pinned fallback when unreachable.
  local url tag
  url=$(curl -sSLI -o /dev/null -w '%{url_effective}' --retry 3 --retry-delay 2 \
    --connect-timeout 10 --max-time 30 \
    "https://github.com/MHSanaei/3x-ui/releases/latest" 2>/dev/null || true)
  tag=${url##*/}
  if [ -n "$tag" ] && [ "$tag" != "latest" ]; then echo "$tag"; else echo "$XUI_PIN_FALLBACK"; fi
}

installed_xui_version() {
  if [ -x "$XUI_BIN" ]; then
    "$XUI_BIN" version 2>/dev/null | grep -oE 'v[0-9]+\.[0-9]+\.[0-9]+' | head -1
  fi
  return 0
}

gen_uuid() { cat /proc/sys/kernel/random/uuid; }
gen_subid() { tr -dc 'A-Za-z0-9' </dev/urandom | head -c 16; echo; }

# ---------------------------------------------------------------- panel API
# 3x-ui 3.x login is JSON + CSRF, not the old form POST: mint a CSRF token
# (GET /<base>/csrf-token, obj is the token string), then POST /<base>/login
# with a JSON body {username, password, twoFactorCode} and the token in the
# X-CSRF-Token header. A bare form POST is rejected 403 with an empty body
# by the CSRF middleware, before credentials are even checked (proven
# 2026-12-04). Cookie-based unsafe requests (add inbound) also carry the
# token header. API paths still vary by version (web base path prefix, and
# the React UI uses /managepanel/), so panel_detect tries the known shapes.
COOKIE_JAR=""
CSRF_TOKEN=""
PANEL_USER=""; PANEL_PASS=""; PANEL_PORT=""; WEBPATH=""
PANEL_API_BASE=""

parse_csrf_token() {
  # parse_csrf_token <json-body> — prints the token string.
  # (Takes the body as an argument, not stdin: python3 -c reads its program
  # from -c and the JSON from the pipe, so the two never collide.)
  printf '%s' "$1" | python3 -c 'import json,sys
try:
    d = json.load(sys.stdin)
    o = d.get("obj", "")
    if isinstance(o, str):
        print(o)
    elif isinstance(o, dict):
        print(o.get("token", "") or o.get("csrfToken", "") or o.get("csrf_token", ""))
except Exception:
    pass
' 2>/dev/null
}

login_body() {
  # Prints the JSON login body for the current PANEL_USER/PANEL_PASS.
  PANEL_USER="$PANEL_USER" PANEL_PASS="$PANEL_PASS" python3 -c 'import json,os; print(json.dumps({"username":os.environ["PANEL_USER"],"password":os.environ["PANEL_PASS"],"twoFactorCode":""}))'
}

panel_login() {
  # -L (+ --post301 on the POSTs): a redirect must never break the
  # login. Go's ServeMux 301s a double-slash path, and a panel behind a
  # path prefix may redirect too; without -L the token GET returns an
  # empty body, and without --post301 the login POST would be resent as
  # a GET after the redirect.
  local base="$1" code token body csrf_resp
  COOKIE_JAR="$D/.cookie.$$"
  CSRF_TOKEN=""
  rm -f "$COOKIE_JAR"
  csrf_resp=$(curl -skL -c "$COOKIE_JAR" \
    "$(panel_url "/$base/csrf-token")" 2>/dev/null || true)
  token=$(parse_csrf_token "$csrf_resp")
  [ -n "$token" ] || return 1
  CSRF_TOKEN="$token"
  body=$(login_body)
  code=$(curl -skL --post301 -c "$COOKIE_JAR" -b "$COOKIE_JAR" -o "$D/.login.out" -w '%{http_code}' -X POST \
    -H 'Content-Type: application/json' -H "X-CSRF-Token: $CSRF_TOKEN" \
    --data "$body" \
    "$(panel_url "/$base/login")" 2>/dev/null || echo "000")
  [ "$code" = "200" ] && [ -s "$COOKIE_JAR" ] && grep -q '"success"[[:space:]]*:[[:space:]]*true' "$D/.login.out" || return 1
  # The session changes on login: mint a fresh token for later API calls.
  # The pre-login token is not valid for them (proven on a live panel).
  csrf_resp=$(curl -skL -b "$COOKIE_JAR" -c "$COOKIE_JAR" \
    "$(panel_url "/$base/csrf-token")" 2>/dev/null || true)
  token=$(parse_csrf_token "$csrf_resp")
  [ -n "$token" ] && CSRF_TOKEN="$token"
  return 0
}

panel_list_ok() {
  local base="$1" path out
  for path in "panel/api/inbounds/list" "panel/inbound/list"; do
    out=$(curl -skL -b "$COOKIE_JAR" \
      "$(panel_url "/$base/$path")" 2>/dev/null || true)
    if printf '%s' "$out" | grep -q '"success"[[:space:]]*:[[:space:]]*true'; then
      PANEL_API_BASE="$base/${path%/list}"
      return 0
    fi
  done
  return 1
}

panel_detect() {
  # Reads panel creds from install-result.env, logs in, finds a working API.
  # Always logs in fresh: a PANEL_API_BASE saved by an earlier run must
  # never skip the login, or the add call would go out with no session.
  local base
  PANEL_API_BASE=""
  [ -f "$XUI_RESULT" ] || { fail "no $XUI_RESULT — is 3x-ui installed?"; return 1; }
  # shellcheck disable=SC1090
  . "$XUI_RESULT"
  PANEL_USER=$XUI_USERNAME; PANEL_PASS=$XUI_PASSWORD
  # The panel port is the one the install already proved (from state),
  # not blindly the file's: on a re-install the upstream installer keeps
  # the old webPort while the file may hold the requested one.
  PANEL_PORT=${PANEL_PORT:-$XUI_PANEL_PORT}
  # Never use the raw file value: it may hold slashes ("/base/") when
  # v0.2.4 wrote it from the DB, and panel_url "/$base/..." would then
  # double the slash (proven 2026-12-05: the login failed with
  # "tried //PJijnbqzKZJrRqKqmS/"). panel_base_path() strips them, so a
  # file already written with slashes still logs in on the next run.
  WEBPATH=$(panel_base_path)
  # The panel may serve HTTPS only (pre-existing install with SSL):
  # detect the scheme here when wait_panel did not already set it.
  [ -n "${PANEL_SCHEME:-}" ] || PANEL_SCHEME=$(panel_scheme "$PANEL_PORT" || echo "http")
  for base in "$WEBPATH" "managepanel"; do
    [ -n "$base" ] || continue  # an empty base path would double the slash
    if panel_login "$base" && panel_list_ok "$base"; then
      info "panel API found at /$PANEL_API_BASE"
      return 0
    fi
  done
  fail "could not log in to the 3x-ui panel API (tried /$WEBPATH and /managepanel)"
  return 1
}

panel_api_post() {
  # panel_api_post <endpoint-suffix> <json-file> — prints response body.
  # Unsafe requests need the CSRF token header (cookie-based session).
  # -L --post301: a redirect (e.g. Go's 301 for a double-slash path)
  # must keep the POST, or the add call is resent as a GET and fails.
  curl -skL --post301 -b "$COOKIE_JAR" -H 'Content-Type: application/json' \
    -H "X-CSRF-Token: $CSRF_TOKEN" \
    -X POST --data @"$2" \
    "$(panel_url "/$PANEL_API_BASE/$1")" 2>/dev/null
}

build_inbound_payload() {
  # build_inbound_payload <out-file> — 3x-ui add-inbound body.
  # settings / streamSettings / sniffing must be JSON *strings*, not objects.
  # PROVEN settings (phone-tested 2026-12-04, twice: the standalone v7
  # test and the direct restore): plain VLESS (decryption "none", NO
  # ML-KEM), XHTTP mode "packet-up", path "<uuid>-vx", host "", sniffing
  # on. NO Vision flow (Xray rejects flow on XHTTP). mode "auto" is buggy
  # (xray-core #5635), and "stream-one" was never the proven one — the
  # panel-managed ML-KEM/stream-one inbound never connected on the phone.
  local out="$1" settings stream sniffing
  settings=$(python3 -c 'import json,sys; print(json.dumps({"clients":[{"id":sys.argv[1],"flow":"","email":"main","limitIp":0,"totalGB":0,"expiryTime":0,"enable":True,"tgId":"","subId":sys.argv[2]}],"decryption":"none","fallbacks":[]}))' \
    "$VLESS_UUID" "$CLIENT_SUBID")
  stream=$(python3 -c 'import json,sys; print(json.dumps({"network":"xhttp","security":"none","xhttpSettings":{"path":sys.argv[1],"host":"","mode":"packet-up","headers":{},"noSSE":False,"xPaddingBytes":"100-1000","xmux":{"maxConcurrency":8,"maxConnections":0,"cMaxReuseTimes":0,"hMaxRequestTimes":0,"hMaxReusableSecs":0,"hKeepAlivePeriod":0}},"sockopt":{"acceptProxyProtocol":False,"tcpFastOpen":False}}))' \
    "$VLESS_UUID-vx")
  sniffing=$(python3 -c 'import json; print(json.dumps({"enabled":True,"destOverride":["http","tls","quic"],"metadataOnly":False}))')
  python3 - "$out" "$settings" "$stream" "$sniffing" <<'PYEOF'
import json, sys, os
out, settings, stream, sniffing = sys.argv[1:5]
body = {
    "up": 0, "down": 0, "total": 0,
    "remark": "filter3xui-xhttp",
    "enable": True, "expiryTime": 0,
    "listen": "127.0.0.1", "port": int(os.environ.get("XHTTP_PORT", "13088")),
    "protocol": "vless",
    "settings": settings,
    "streamSettings": stream,
    "sniffing": sniffing,
    "allocate": json.dumps({"strategy": "always", "refresh": 5, "concurrency": 3}),
}
with open(out, "w") as f:
    json.dump(body, f)
PYEOF
}

db_inbound_check() {
  # db_inbound_check <inbound-id> — reads the stored inbound back from the
  # panel DB and prints its decryption + mode. Returns 0 only when both
  # match the proven settings (none / packet-up), so a panel that stored
  # something else is visible immediately instead of on the phone.
  local id="$1"
  [ -f "$XUI_DB" ] || { warn "3x-ui DB not found — cannot verify the stored inbound"; return 1; }
  local out dec mode
  out=$(XUI_DB="$XUI_DB" FILTER3XUI_INBOUND_ID="$id" python3 - <<'PYEOF' 2>/dev/null
import json, os, sqlite3
db = sqlite3.connect(os.environ.get("XUI_DB", "/etc/x-ui/x-ui.db"))
row = db.execute("SELECT settings, stream_settings FROM inbounds WHERE id=?", (os.environ["FILTER3XUI_INBOUND_ID"],)).fetchone()
if not row:
    raise SystemExit(1)
s = json.loads(row[0]); t = json.loads(row[1])
print(s.get("decryption", ""))
print(t.get("xhttpSettings", {}).get("mode", ""))
PYEOF
) || { warn "inbound $id not found in the 3x-ui DB"; return 1; }
  dec=$(printf '%s\n' "$out" | sed -n '1p')
  mode=$(printf '%s\n' "$out" | sed -n '2p')
  echo "stored inbound: decryption=$dec, mode=$mode"
  [ "$dec" = "none" ] && [ "$mode" = "packet-up" ]
}

reuse_existing_inbound() {
  # reuse_existing_inbound — true when the panel DB already has our
  # VLESS-XHTTP inbound on $XHTTP_PORT (a re-run after a successful
  # install). Adopts it into state: INBOUND_ID, VLESS_UUID and
  # CLIENT_SUBID come from the stored inbound, so the printed client
  # link matches what the panel actually serves. The caller skips the
  # add call in that case.
  local desc _tag id uuid subid
  desc=$(db_inbound_on_port "$XHTTP_PORT" 2>/dev/null || true)
  case "$desc" in reuse*) ;; *) return 1 ;; esac
  IFS=$'\t' read -r _tag id uuid subid <<< "$desc"
  [ -n "$id" ] && [ -n "$uuid" ] || return 1
  INBOUND_ID="$id"; VLESS_UUID="$uuid"
  [ -n "$subid" ] && CLIENT_SUBID="$subid"
  VLESS_ENC="none"; VLESS_ENKEY="none"; XHTTP_MODE="packet-up"
  save_state
  info "reusing the existing XHTTP inbound (id $id, port $XHTTP_PORT)"
  return 0
}

# ---------------------------------------------------------------- Cloudflare API
# The installer talks to api.cloudflare.com directly (curl + Bearer token).
# No helper binary is needed. The API token is typed at a hidden prompt (or
# passed as CF_API_TOKEN), used once during install, and never stored,
# printed or logged. CF_API_BASE is overridable for tests (local stub).
CF_API_BASE="${CF_API_BASE:-https://api.cloudflare.com/client/v4}"
CF_API_TOKEN="${CF_API_TOKEN:-}"

cf_call() {
  # cf_call <method> <path> [json-data] — prints the response body.
  # Returns 0 only when the response has "success": true; on failure it
  # prints the API error message to stderr. The token is passed to curl
  # through a mode-600 config file, never on the command line.
  local method="$1" path="$2" data="${3:-}" body ok errs cfg
  cfg=$(mktemp) || return 1
  chmod 600 "$cfg"
  printf 'header = "Authorization: Bearer %s"\n' "$CF_API_TOKEN" > "$cfg"
  if [ -n "$data" ]; then
    body=$(curl -sS --max-time 30 -K "$cfg" -H 'Content-Type: application/json' -X "$method" --data "$data" "$CF_API_BASE$path" 2>/dev/null) || { rm -f "$cfg"; fail "Cloudflare API request failed (network): $method $path"; return 1; }
  else
    body=$(curl -sS --max-time 30 -K "$cfg" -X "$method" "$CF_API_BASE$path" 2>/dev/null) || { rm -f "$cfg"; fail "Cloudflare API request failed (network): $method $path"; return 1; }
  fi
  rm -f "$cfg"
  [ -n "$body" ] || { fail "Cloudflare API returned an empty response: $method $path"; return 1; }
  ok=$(printf '%s' "$body" | python3 -c 'import json,sys
try:
    print(1 if json.load(sys.stdin).get("success") else 0)
except Exception:
    print(0)
' 2>/dev/null)
  if [ "$ok" != "1" ]; then
    errs=$(printf '%s' "$body" | python3 -c 'import json,sys
try:
    d = json.load(sys.stdin)
    print("; ".join(str(e.get("message", "")) for e in d.get("errors", []) if e.get("message")))
except Exception:
    pass
' 2>/dev/null)
    fail "Cloudflare API error ($method $path): ${errs:-unknown error}"
    return 1
  fi
  printf '%s' "$body"
}

cf_validate_token() {
  # Validates the API token by listing zones; prints the account name.
  local body acc
  body=$(cf_call GET "/zones?per_page=1") || return 1
  acc=$(printf '%s' "$body" | python3 -c 'import json,sys
try:
    d = json.load(sys.stdin); r = d.get("result", [])
    print(r[0].get("account", {}).get("name", "") if r else "")
except Exception:
    pass
' 2>/dev/null)
  if [ -n "$acc" ]; then info "Cloudflare account: $acc"; else info "Cloudflare API token is valid"; fi
}

cf_find_zone() {
  # cf_find_zone <hostname> — prints "<zone-id>\t<zone-name>\t<account-id>\t<account-name>"
  # for the longest zone name that is a suffix of the hostname. Prints
  # nothing and returns 1 when no zone on this account matches.
  local host="$1" body
  body=$(cf_call GET "/zones?per_page=100") || return 1
  CF_HOST="$host" python3 -c '
import json, os, sys
host = os.environ["CF_HOST"]
try:
    d = json.load(sys.stdin)
except Exception:
    raise SystemExit(1)
best = None
for z in d.get("result", []) or []:
    name = z.get("name", "")
    if not name:
        continue
    if host == name or host.endswith("." + name):
        if best is None or len(name) > len(best[0]):
            acc = z.get("account", {}) or {}
            best = (name, z.get("id", ""), acc.get("id", ""), acc.get("name", ""))
if best is None:
    raise SystemExit(1)
print("%s\t%s\t%s\t%s" % (best[1], best[0], best[2], best[3]))
' <<< "$body" 2>/dev/null
}

build_tunnel_config_json() {
  # build_tunnel_config_json <xhttp-host> <xhttp-port> <panel-host> <panel-port> [panel-scheme] [sub-host] [sub-port] [sub-scheme]
  # Prints the full PUT body for the tunnel config: the hostnames plus
  # the http_status:404 catch-all. The ingress PUT replaces the WHOLE
  # config, so the list must always be complete. The panel scheme is
  # http unless the panel serves HTTPS only (pre-existing install with
  # SSL): then the panel rule uses https:// with noTLSVerify (the panel
  # cert is self-signed, cloudflared must not verify it) — otherwise
  # the panel URL through the tunnel 502s. The sub rule points at the
  # local rewrite service (plain HTTP on the rewrite port), never
  # directly at the panel's sub server; it is only included when a sub
  # hostname is given. The panel's sub server scheme (https on a
  # pre-existing install with a cert — proven live 2026-12-05: "Sub
  # server running HTTPS on [::]:2097") only matters to the rewrite
  # service, which fetches from it on localhost (scheme from state,
  # SUB_SCHEME).
  python3 -c 'import json,sys
xh, xp, ph, pp = sys.argv[1:5]
ps = sys.argv[5] if len(sys.argv) > 5 else "http"
sh = sys.argv[6] if len(sys.argv) > 6 else ""
sp = sys.argv[7] if len(sys.argv) > 7 else ""
ss = sys.argv[8] if len(sys.argv) > 8 else "http"
panel = {"hostname": ph, "service": "%s://127.0.0.1:%s" % (ps, pp)}
if ps == "https":
    panel["originRequest"] = {"noTLSVerify": True}
ingress = [
    {"hostname": xh, "service": "http://127.0.0.1:%s" % xp},
    panel,
]
if sh:
    sub = {"hostname": sh, "service": "%s://127.0.0.1:%s" % (ss, sp)}
    if ss == "https":
        sub["originRequest"] = {"noTLSVerify": True}
    ingress.append(sub)
ingress.append({"service": "http_status:404"})
cfg = {"config": {"ingress": ingress, "warp-routing": {"enabled": False}}}
print(json.dumps(cfg))
' "$1" "$2" "$3" "$4" "${5:-http}" "${6:-}" "${7:-}" "${8:-http}"
}

dns_record_json() {
  # dns_record_json <name> <target> — prints the proxied CNAME record body.
  python3 -c 'import json,sys; print(json.dumps({"type": "CNAME", "name": sys.argv[1], "content": sys.argv[2], "proxied": True, "ttl": 1}))' "$1" "$2"
}

cf_create_tunnel() {
  # cf_create_tunnel <account-id> <name> — prints the new tunnel id.
  local account="$1" name="$2" body
  body=$(cf_call POST "/accounts/$account/cfd_tunnel" "$(python3 -c 'import json,sys; print(json.dumps({"name": sys.argv[1], "config_src": "cloudflare"}))' "$name")") || return 1
  printf '%s' "$body" | python3 -c 'import json,sys; print(json.load(sys.stdin)["result"]["id"])'
}

cf_tunnel_exists() {
  # cf_tunnel_exists <account-id> <tunnel-id> — true when the tunnel exists.
  cf_call GET "/accounts/$1/cfd_tunnel/$2" >/dev/null
}

cf_set_ingress() {
  # cf_set_ingress <account-id> <tunnel-id> <xhttp-host> <xhttp-port> <panel-host> <panel-port> [panel-scheme] [sub-host] [sub-port] [sub-scheme]
  # The sub arguments are optional: without a sub hostname the ingress
  # carries only the xhttp + panel rules (the v0.2.x shape).
  local account="$1" tunnel="$2"
  cf_call PUT "/accounts/$account/cfd_tunnel/$tunnel/configurations" \
    "$(build_tunnel_config_json "$3" "$4" "$5" "$6" "${7:-http}" "${8:-}" "${9:-}" "${10:-http}")" >/dev/null
}

cf_tunnel_token() {
  # cf_tunnel_token <account-id> <tunnel-id> — prints the run token.
  # Callers must never echo it; write it straight to tunnel-token.env.
  local account="$1" tunnel="$2" body
  body=$(cf_call GET "/accounts/$account/cfd_tunnel/$tunnel/token") || return 1
  printf '%s' "$body" | python3 -c 'import json,sys
d = json.load(sys.stdin)
r = d.get("result", "")
print(r if isinstance(r, str) else r.get("token", ""))
' 2>/dev/null
}

cf_ensure_dns() {
  # cf_ensure_dns <zone-id> <name> <tunnel-id> — create or update the
  # proxied CNAME <name> -> <tunnel-id>.cfargotunnel.com. Idempotent:
  # an existing record pointing at this tunnel is left alone.
  local zone="$1" name="$2" tunnel="$3" target="$3.cfargotunnel.com" body existing cur
  body=$(cf_call GET "/zones/$zone/dns_records?type=CNAME&name=$name&per_page=5") || return 1
  existing=$(printf '%s' "$body" | python3 -c 'import json,sys
r = json.load(sys.stdin).get("result", [])
print(r[0].get("id", "") if r else "")
' 2>/dev/null)
  if [ -n "$existing" ]; then
    cur=$(printf '%s' "$body" | python3 -c 'import json,sys
r = json.load(sys.stdin).get("result", [])
print(r[0].get("content", "") if r else "")
' 2>/dev/null)
    if [ "$cur" = "$target" ]; then info "DNS $name already points at this tunnel"; return 0; fi
    cf_call PUT "/zones/$zone/dns_records/$existing" \
      "$(dns_record_json "$name" "$target")" >/dev/null || return 1
    info "DNS $name updated -> $target"
  else
    cf_call POST "/zones/$zone/dns_records" \
      "$(dns_record_json "$name" "$target")" >/dev/null || return 1
    info "DNS $name created -> $target"
  fi
}

save_tunnel_token() {
  # save_tunnel_token <token> — writes tunnel-token.env mode 600.
  # The token is never printed.
  local token="$1"
  mkdir -p "$D"
  printf 'FILTER3XUI_TUNNEL_TOKEN=%s\n' "$token" > "$D/tunnel-token.env"
  chmod 600 "$D/tunnel-token.env"
}

cf_setup_all() {
  # Creates (or reuses, on a re-run) the tunnel, sets the full ingress,
  # fetches the run token and creates the DNS records. Needs CF_API_TOKEN,
  # TUNNEL_HOST, PANEL_HOST, TUNNEL_NAME, XHTTP_PORT, PANEL_PORT. When
  # SUB_HOST is set (and SUB_REWRITE_PORT known), the ingress also
  # carries the subscription rule and the sub DNS record is created:
  # the local rewrite service is served on that hostname. Without
  # a sub hostname the ingress keeps the v0.2.x two-rule shape. Sets
  # TUNNEL_ID. Returns 1 on any failure (the caller falls back to the
  # dashboard path instead of blocking the panel install).
  local zone_info zone_id zone_name account_id account_name
  local panel_zone_id panel_zone_name pinfo
  local sub_zone_id sub_zone_name sinfo
  zone_info=$(cf_find_zone "$TUNNEL_HOST") || { fail "no zone on this Cloudflare account matches $TUNNEL_HOST — the domain must be on the account the API token belongs to"; return 1; }
  IFS=$'\t' read -r zone_id zone_name account_id account_name <<< "$zone_info"
  CF_ACCOUNT_ID="$account_id"
  info "zone: $zone_name (account: ${account_name:-$account_id})"
  case "$PANEL_HOST" in
    "$zone_name"|*".$zone_name") panel_zone_id="$zone_id"; panel_zone_name="$zone_name" ;;
    *)
      pinfo=$(cf_find_zone "$PANEL_HOST") || { fail "no zone on this Cloudflare account matches $PANEL_HOST"; return 1; }
      IFS=$'\t' read -r panel_zone_id panel_zone_name _ _ <<< "$pinfo"
      ;;
  esac
  if [ -n "${SUB_HOST:-}" ]; then
    case "$SUB_HOST" in
      "$zone_name"|*".$zone_name") sub_zone_id="$zone_id"; sub_zone_name="$zone_name" ;;
      *)
        sinfo=$(cf_find_zone "$SUB_HOST") || { fail "no zone on this Cloudflare account matches $SUB_HOST"; return 1; }
        IFS=$'\t' read -r sub_zone_id sub_zone_name _ _ <<< "$sinfo"
        ;;
    esac
  fi
  if [ -n "${TUNNEL_ID:-}" ] && cf_tunnel_exists "$account_id" "$TUNNEL_ID"; then
    info "reusing existing tunnel $TUNNEL_NAME ($TUNNEL_ID)"
  else
    TUNNEL_ID=$(cf_create_tunnel "$account_id" "$TUNNEL_NAME") || { fail "could not create tunnel $TUNNEL_NAME (does a tunnel with this name already exist? pick another name with TUNNEL_NAME)"; return 1; }
    info "tunnel created: $TUNNEL_NAME ($TUNNEL_ID)"
  fi
  cf_set_ingress "$account_id" "$TUNNEL_ID" "$TUNNEL_HOST" "$XHTTP_PORT" "$PANEL_HOST" "$PANEL_PORT" "${PANEL_SCHEME:-http}" "${SUB_HOST:-}" "${SUB_REWRITE_PORT:-}" "http" || return 1
  if [ -n "${SUB_HOST:-}" ]; then
    info "tunnel ingress set: $TUNNEL_HOST -> 127.0.0.1:$XHTTP_PORT, $PANEL_HOST -> ${PANEL_SCHEME:-http}://127.0.0.1:$PANEL_PORT, $SUB_HOST -> http://127.0.0.1:${SUB_REWRITE_PORT:-?}"
  else
    info "tunnel ingress set: $TUNNEL_HOST -> 127.0.0.1:$XHTTP_PORT, $PANEL_HOST -> ${PANEL_SCHEME:-http}://127.0.0.1:$PANEL_PORT"
  fi
  local run_token
  run_token=$(cf_tunnel_token "$account_id" "$TUNNEL_ID") || return 1
  [ -n "$run_token" ] || { fail "Cloudflare returned an empty tunnel run token"; return 1; }
  save_tunnel_token "$run_token"
  unset run_token
  cf_ensure_dns "$zone_id" "$TUNNEL_HOST" "$TUNNEL_ID" || return 1
  cf_ensure_dns "$panel_zone_id" "$PANEL_HOST" "$TUNNEL_ID" || return 1
  if [ -n "${SUB_HOST:-}" ]; then
    cf_ensure_dns "$sub_zone_id" "$SUB_HOST" "$TUNNEL_ID" || return 1
  fi
  return 0
}

# ---------------------------------------------------------------- summary
panel_base_path() {
  # Prints the web base path from install-result.env, without slashes.
  local base=""
  if [ -f "$XUI_RESULT" ]; then
    # shellcheck disable=SC1090
    . "$XUI_RESULT"
    base=${XUI_WEB_BASE_PATH:-}
  fi
  base=${base#/}; base=${base%/}
  printf '%s' "$base"
}

panel_creds() {
  # panel_creds — prints "<username>\t<password>" from install-result.env.
  local u="" p=""
  if [ -f "$XUI_RESULT" ]; then
    # shellcheck disable=SC1090
    . "$XUI_RESULT"
    u=${XUI_USERNAME:-}; p=${XUI_PASSWORD:-}
  fi
  printf '%s\t%s' "$u" "$p"
}

tunnel_is_up() {
  # True when a tunnel token exists and the tunnel service is running.
  [ -f "$D/tunnel-token.env" ] && systemctl is-active --quiet filter3xui-tunnel.service 2>/dev/null
}

print_summary() {
  # The deliverable: panel URL + login, and the client config link.
  # The panel URL goes through the tunnel (https) when the tunnel is up,
  # otherwise it is the direct http address on the server IP.
  load_state
  local base user pass url
  base=$(panel_base_path)
  IFS=$'\t' read -r user pass <<< "$(panel_creds)"
  # ${base:+$base/} appends "base/" only when a base path exists, so an
  # empty base path gives ".../" and never "...//" (proven 2026-12-05:
  # the summary printed https://panel...// with no result file).
  if [ -n "${PANEL_HOST:-}" ] && tunnel_is_up; then
    url="https://$PANEL_HOST/${base:+$base/}"
  else
    url="${PANEL_SCHEME:-http}://<server-ip>:${PANEL_PORT:-2053}/${base:+$base/}"
  fi
  echo
  echo "=================================================="
  echo " filter3xui is ready"
  echo "--------------------------------------------------"
  echo " Panel:    $url"
  echo " Username: ${user:-?}"
  echo " Password: ${pass:-?}"
  echo "--------------------------------------------------"
  if [ -n "${VLESS_UUID:-}" ] && [ -n "${TUNNEL_HOST:-}" ]; then
    echo " Config:"
    echo " $(client_link main)"
  else
    echo " Config:   (not ready — run install first)"
  fi
  local sub_url=""
  if [ -n "${CLIENT_SUBID:-}" ]; then
    sub_url=$(sub_url_for "${CLIENT_SUBID}" 2>/dev/null || echo "")
  fi
  if [ -n "$sub_url" ]; then
    echo " Subscription (main):"
    echo " $sub_url"
  fi
  echo " Clients:  the panel's own LINKS do NOT work behind a tunnel;"
  echo "           run 'sudo filter3xui clients' for one working link per user."
  if panel_sub_fixed; then
    echo " Panel sub:  the panel's own subscription URL now works — it"
    echo "           points at the rewrite service on your own domain, so"
    echo "           copy it from the panel and paste it in v2rayNG / Hiddify."
  else
    echo " Panel sub:  the panel's own subscription URL does NOT work yet;"
    echo "           use the one from 'sudo filter3xui clients' instead."
  fi
  if [ -n "${PANEL_HOST:-}" ] && ! tunnel_is_up; then
    echo " Tunnel:   not connected — run: sudo filter3xui tunnel-setup"
  fi
  echo "=================================================="
}

tunnel_registered() {
  # tunnel_registered — true when the tunnel service is active and its
  # current cloudflared process has registered with Cloudflare. The
  # registration line is logged once, at process start, so a fixed-size
  # journal tail misses it when the service has been connected for a
  # while (proven 2026-12-05: the API showed the tunnel healthy with 4
  # connections, but the last-50-lines grep found no registration line
  # and the install warned "tunnel has not registered yet"). Scope the
  # search to the current process's journal entries (MainPID), so an old
  # registration still counts; fall back to the last 500 lines when the
  # PID cannot be read.
  local pid
  systemctl is-active --quiet filter3xui-tunnel.service 2>/dev/null || return 1
  pid=$(systemctl show -p MainPID --value filter3xui-tunnel.service 2>/dev/null || echo "")
  case "$pid" in ''|0) ;;
    *)
      journalctl -u filter3xui-tunnel.service "_PID=$pid" --no-pager 2>/dev/null | grep -q "Registered tunnel connection" && return 0
      ;;
  esac
  journalctl -u filter3xui-tunnel.service --no-pager -n 500 2>/dev/null | grep -q "Registered tunnel connection"
}

wait_tunnel_registered() {
  # wait_tunnel_registered [tries] — true once tunnel_registered passes;
  # polls every 2s (default 30 tries = 60s). A tunnel already connected
  # from an earlier run passes on the first poll instead of waiting for
  # a fresh registration line that will never come.
  local tries="${1:-30}" i
  for i in $(seq 1 "$tries"); do
    tunnel_registered && return 0
    sleep 2
  done
  return 1
}

start_tunnel_service() {
  # Writes the tunnel systemd unit from ~/filter3xui/tunnel-token.env and
  # starts it; waits until the tunnel registers with Cloudflare.
  [ -f "$D/tunnel-token.env" ] || { fail "no tunnel token — run: sudo filter3xui tunnel-setup"; return 1; }
  [ -x "$CLOUDFLARED_BIN" ] || { fail "cloudflared not found — run: sudo filter3xui install"; return 1; }
  cat > "$TUNNEL_UNIT" <<EOF
[Unit]
Description=filter3xui Cloudflare tunnel ($TUNNEL_NAME)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=$D/tunnel-token.env
ExecStart=/bin/sh -c 'exec $CLOUDFLARED_BIN tunnel --no-autoupdate --protocol quic run --token "\$FILTER3XUI_TUNNEL_TOKEN"'
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable --now filter3xui-tunnel.service || systemctl restart filter3xui-tunnel.service
  if wait_tunnel_registered 30; then
    info "tunnel connected: $TUNNEL_HOST -> 127.0.0.1:${XHTTP_PORT:-13088}"
  else
    warn "tunnel has not registered yet — check: journalctl -u filter3xui-tunnel.service -n 30"
    return 1
  fi
}
# ---------------------------------------------------------------- commands
print_banner() {
  echo "  ___________________________"
  echo " /                           \\"
  echo " |  filter3xui  v$FILTER3XUI_VERSION        |"
  echo " |  3x-ui + XHTTP + CF tunnel |"
  echo " \\___________________________/"
}

cmd_version() {
  print_banner
  echo "filter3xui: $FILTER3XUI_VERSION"
  echo "3x-ui:      ${XUI_VERSION:-$(installed_xui_version || echo unknown)}"
  if [ -x "$CLOUDFLARED_BIN" ]; then
    echo "cloudflared: $($CLOUDFLARED_BIN --version 2>/dev/null | head -1)"
  else
    echo "cloudflared: not installed"
  fi
}

warn_panel_host_depth() {
  # warn_panel_host_depth — warn when the panel hostname is a subdomain
  # of the tunnel hostname (e.g. panel.x3.example.com under
  # x3.example.com). Cloudflare's free Universal SSL wildcard covers
  # only ONE label below the zone apex (*.example.com), so a hostname
  # two labels below the apex has NO valid edge certificate and the
  # panel URL cannot work: the browser fails the TLS handshake with
  # ERR_SSL_VERSION_OR_CIPHER_MISMATCH (proven live 2026-12-06 — the
  # rename to x3panel.example.com fixed it). A warning, not a refusal:
  # a paid Advanced Certificate does cover deeper names. Suggests the
  # sibling name (<first-label>panel.<parent>), which IS covered.
  local host="$1" tunnel="$2" first rest suggest
  case "$host" in
    *."$tunnel")
      first="${tunnel%%.*}"; rest="${tunnel#*.}"
      suggest="${first}panel.${rest}"
      warn "panel hostname $host is a subdomain of the tunnel hostname $tunnel"
      warn "Cloudflare's free Universal SSL wildcard (*.zone) covers only ONE label below the zone — it does NOT cover $host, so the panel URL will fail in the browser with ERR_SSL_VERSION_OR_CIPHER_MISMATCH."
      warn "Use a second-level hostname instead, e.g. $suggest (same parent domain, one label below the zone)."
      ;;
  esac
  return 0
}

sibling_host() {
  # sibling_host <tunnel-host> <word> — prints the sibling hostname
  # <first-label><word>.<parent>, e.g. sibling_host x3.example.com sub
  # -> x3sub.example.com. A sibling is one label below the zone, so
  # the free Universal SSL wildcard covers it — unlike a hostname
  # nested UNDER the tunnel hostname (see warn_panel_host_depth).
  local host="$1" word="$2" first rest
  first="${host%%.*}"; rest="${host#*.}"
  printf '%s%s.%s' "$first" "$word" "$rest"
}

warn_sub_host_depth() {
  # warn_sub_host_depth — the same Universal SSL depth trap as
  # warn_panel_host_depth, for the subscription hostname: a sub
  # hostname nested under the tunnel hostname (e.g. sub.x3.example.com
  # under x3.example.com) has NO valid edge certificate on the free
  # plan, so the subscription URL cannot be fetched through the tunnel
  # and every subscription breaks. Warns and suggests the sibling
  # name (<first-label>sub.<parent>); a warning, not a refusal, because
  # a paid Advanced Certificate covers deeper names.
  local host="$1" tunnel="$2" suggest
  case "$host" in
    *."$tunnel")
      suggest=$(sibling_host "$tunnel" "sub")
      warn "subscription hostname $host is a subdomain of the tunnel hostname $tunnel"
      warn "Cloudflare's free Universal SSL wildcard (*.zone) covers only ONE label below the zone — it does NOT cover $host, so the edge has no valid certificate for it (ERR_SSL_VERSION_OR_CIPHER_MISMATCH) and the subscription URL will fail in the client app: every subscription will fail."
      warn "Use a second-level hostname instead, e.g. $suggest (same parent domain, one label below the zone)."
      ;;
  esac
  return 0
}

cmd_install() {
  need_root || return 1
  load_state
  # v0.3.0 -> v0.4.0 migration: a state with a Worker name/URL means the
  # subscription used to go through a Cloudflare Worker. v0.4.0 serves
  # it locally on the user's own domain instead. Do NOT delete the old
  # Worker from the API (that needs Workers permission); leave it inert
  # and tell the user it can be deleted from the Cloudflare dashboard.
  local migrated_from_worker=0 old_worker_name="${WORKER_NAME:-}"
  if [ -n "${WORKER_URL:-}" ] || [ -n "$old_worker_name" ]; then
    migrated_from_worker=1
    info "migrating from the v0.3.0 Cloudflare Worker subscription (${old_worker_name:-unnamed}) to the local rewrite service on your own domain"
  fi
  WORKER_NAME=""; WORKER_URL=""; WORKER_SUBDOMAIN=""
  command -v curl >/dev/null || { fail "curl is required"; return 1; }
  command -v python3 >/dev/null || { fail "python3 is required"; return 1; }
  mkdir -p "$D" "$BACKUP_DIR"
  chmod 700 "$D"

  # --- 1. Cloudflare API token. Hidden prompt (or CF_API_TOKEN in the
  # environment). The token is used once, to create the tunnel + DNS, and
  # is never stored, printed or logged. Empty means: no API — the
  # dashboard path in step 4 instead.
  if [ -z "${CF_API_TOKEN:-}" ]; then
    echo "Cloudflare API token — the installer uses it once to create the"
    echo "named tunnel and both DNS records for you, then forgets it."
    echo "Open this link - it prefills the permissions, just press"
    echo "Create Token, then copy the token back here:"
    echo "  https://dash.cloudflare.com/profile/api-tokens?permissionGroupKeys=%5B%7B%22key%22%3A%22zone%22%2C%22type%22%3A%22read%22%7D%2C%7B%22key%22%3A%22dns%22%2C%22type%22%3A%22edit%22%7D%2C%7B%22key%22%3A%22argotunnel%22%2C%22type%22%3A%22edit%22%7D%5D&accountId=*&zoneId=all&name=filter3xui"
    echo "Permissions the link prefills (all zones, all accounts):"
    echo "     Zone | Zone Settings | Read"
    echo "     Zone | DNS           | Edit"
    echo "     Account | Cloudflare Tunnel | Edit"
    echo "The token is only for the tunnel + DNS (three permissions)."
    echo "Subscriptions need no Workers permission — the rewrite service"
    echo "runs on this server, not on Cloudflare Workers. A token made"
    echo "with the older link works fine; no new token is needed."
    echo "Leave it empty if you do not have one: the tunnel can be created"
    echo "in the dashboard instead (the installer will ask for its run token)."
    ask_hidden CF_API_TOKEN "Cloudflare API token (hidden, empty to skip): "
  fi
  CF_MODE="none"
  [ -n "${CF_API_TOKEN:-}" ] && CF_MODE="api"

  # --- 2. Names. The XHTTP hostname is required input (no example
  # default — this repo is public). The tunnel name has a generic
  # default; the panel hostname defaults to panel.<xhttp-host>.
  require_tunnel_host || return 1
  ask_with_default TUNNEL_NAME "Tunnel name" "filter3xui"
  while ! valid_tunnel_name "$TUNNEL_NAME"; do
    warn "tunnel name must be letters, digits, - or _: $TUNNEL_NAME"
    TUNNEL_NAME=""
    ask_with_default TUNNEL_NAME "Tunnel name" "filter3xui"
  done
  ask_with_default PANEL_HOST "Panel hostname" "panel.$TUNNEL_HOST"
  while ! valid_hostname "$PANEL_HOST"; do
    warn "not a valid hostname: $PANEL_HOST"
    PANEL_HOST=""
    ask_with_default PANEL_HOST "Panel hostname" "panel.$TUNNEL_HOST"
  done
  warn_panel_host_depth "$PANEL_HOST" "$TUNNEL_HOST"
  # The subscription hostname: the local rewrite service is served on
  # this tunnel hostname (a separate rule — the rewrite service is a
  # separate server on its own port). It must be a second-level
  # hostname like the panel one (see warn_sub_host_depth); the default
  # is the sibling <first-label>sub.<parent>.
  ask_with_default SUB_HOST "Subscription hostname" "$(sibling_host "$TUNNEL_HOST" "sub")"
  while ! valid_hostname "$SUB_HOST"; do
    warn "not a valid hostname: $SUB_HOST"
    SUB_HOST=""
    ask_with_default SUB_HOST "Subscription hostname" "$(sibling_host "$TUNNEL_HOST" "sub")"
  done
  warn_sub_host_depth "$SUB_HOST" "$TUNNEL_HOST"
  info "hostname: $TUNNEL_HOST — panel: $PANEL_HOST — subscription: $SUB_HOST — tunnel: $TUNNEL_NAME"

  # --- 3. Ports: 3x-ui panel 2053, XHTTP first free 13088+. The
  # subscription port must ALSO be free: x-ui exits entirely when its sub
  # server cannot bind, so a clash kills the whole panel (proven
  # 2026-12-04: s-ui holds 2096 on a shared server). Pick the first free
  # port in 2097-2120; on a re-run, keep the port already stored in the
  # 3x-ui DB.
  # A pre-existing 3x-ui keeps its own panel port: the upstream
  # installer applies the requested port only on a fresh install
  # (proven 2026-12-05: a re-run asked for :2010, the panel stayed on
  # its old :2020 and the install aborted checking :2010). Show the
  # existing ports first; the existing panel port becomes the default,
  # and a stale preset from an earlier run never overrides it. A port
  # held by the x-ui process itself is ours, not a clash: the
  # installer stops/restarts that process (proven 2026-12-05: v0.2.2
  # kept :2020 and then rejected it as "already in use" because the
  # running x-ui held it; the sub-port check ping-ponged 2097<->2098
  # the same way). Only a port held by something else stops the install.
  detect_existing_xui
  local panel_default="2053"
  [ -n "$EXISTING_PANEL_PORT" ] && panel_default="$EXISTING_PANEL_PORT"
  if [ -n "${PANEL_PORT:-}" ] && [ -n "$EXISTING_PANEL_PORT" ] && [ "$PANEL_PORT" != "$EXISTING_PANEL_PORT" ]; then
    info "existing 3x-ui panel is on :$EXISTING_PANEL_PORT, not :$PANEL_PORT — keeping the existing port"
    PANEL_PORT="$EXISTING_PANEL_PORT"
  fi
  # The "press Enter" hint only when a prompt really follows: with a
  # preset (or the override above) ask_port does not ask at all, and
  # v0.2.2 printed the hint and then never waited for input.
  if [ -z "${PANEL_PORT:-}" ] && [ -n "$EXISTING_PANEL_PORT" ]; then
    info "the upstream installer keeps an existing install's panel port — press Enter to keep :$EXISTING_PANEL_PORT"
  fi
  local xhttp_default
  ask_port PANEL_PORT "Panel port" "$panel_default" || return 1
  xhttp_default=$(default_xhttp_port || echo "")
  [ -n "$xhttp_default" ] || { fail "no free port in 13088-13099 for the XHTTP inbound"; return 1; }
  ask_port XHTTP_PORT "XHTTP port" "$xhttp_default" || return 1
  require_port_free_or_xui "$PANEL_PORT" "3x-ui panel" || return 1
  SUB_PORT=${SUB_PORT:-$(db_sub_port)}
  if [ -n "$SUB_PORT" ] && { port_free "$SUB_PORT" || port_held_by_xui "$SUB_PORT"; }; then
    info "keeping subscription port $SUB_PORT (already in the 3x-ui DB)"
  else
    [ -n "$SUB_PORT" ] && warn "subscription port $SUB_PORT is taken ($(port_owner "$SUB_PORT")) — picking a free one"
    SUB_PORT=$(first_free_port 2097 2120 || echo "")
    [ -n "$SUB_PORT" ] || { fail "no free port in 2097-2120 for the subscription server"; return 1; }
    info "subscription port: $SUB_PORT"
  fi
  # The rewrite service port (13090-13099): on a re-run, keep the port
  # already stored in state when it is free or held by our own service
  # (it answers /health); otherwise pick the first free one. The
  # ingress (step 4) points the sub hostname at this port, so it must
  # be picked before the Cloudflare setup.
  if [ -n "${SUB_REWRITE_PORT:-}" ] && { port_free "$SUB_REWRITE_PORT" || port_held_by_sub_service "$SUB_REWRITE_PORT"; }; then
    info "keeping rewrite service port $SUB_REWRITE_PORT"
  else
    [ -n "${SUB_REWRITE_PORT:-}" ] && warn "rewrite service port $SUB_REWRITE_PORT is taken — picking a free one"
    SUB_REWRITE_PORT=$(first_free_port 13090 13099 || echo "")
    [ -n "$SUB_REWRITE_PORT" ] || { fail "no free port in 13090-13099 for the rewrite service"; return 1; }
    info "rewrite service port: $SUB_REWRITE_PORT"
  fi
  require_xhttp_port "$XHTTP_PORT" || return 1

  # Detect the panel scheme early when a panel is already running, so
  # the first ingress PUT below already carries the right scheme for
  # the panel rule (proven 2026-12-05: the re-PUT after wait_panel was
  # the only place the scheme was applied, and it failed because the
  # API token had already been unset). The re-PUT stays as a fallback.
  early_panel_scheme
  early_sub_scheme

  # --- 4. Cloudflare: create the tunnel + ingress + DNS by API, or fall
  # back to the dashboard run token, or to panel-only. The panel install
  # below never blocks on the tunnel.
  # NOTE: the API token is NOT unset here. It lives only in this shell
  # variable — never stored, printed or logged — and the install still
  # needs it later: the ingress re-PUTs after the upstream install (the
  # panel port correction and the scheme corrections) call the API too.
  # Unsetting it here broke
  # the scheme re-PUT with "Missing X-Auth-Key, X-Auth-Email or
  # Authorization headers" (proven 2026-12-05). It is unset at the very
  # end of cmd_install, once the install is done.
  if [ "$CF_MODE" = "api" ]; then
    if cf_validate_token && cf_setup_all; then
      info "Cloudflare tunnel + DNS ready"
    else
      warn "Cloudflare API setup failed — continuing with the panel only"
      warn "create the tunnel in the dashboard and run: sudo filter3xui tunnel-setup"
      CF_MODE="none"
    fi
  fi
  if [ "$CF_MODE" = "none" ]; then
    echo
    echo "Dashboard tunnel (no API token):"
    echo "  Zero Trust -> Networks -> Tunnels -> Create -> Cloudflared"
    echo "  Name: $TUNNEL_NAME"
    echo "  Public hostnames:"
    echo "    $TUNNEL_HOST -> http://127.0.0.1:$XHTTP_PORT"
    echo "    $PANEL_HOST -> ${PANEL_SCHEME:-http}://127.0.0.1:$PANEL_PORT"
    [ "${PANEL_SCHEME:-http}" = "https" ] && echo "  (the panel serves HTTPS only: use https and enable No TLS Verify)"
    echo "    $SUB_HOST -> http://127.0.0.1:$SUB_REWRITE_PORT  (the local rewrite service, always plain HTTP)"
    echo "  (DNS is created automatically with the public hostname.)"
    local run_token
    ask_hidden run_token "Tunnel run token from the dashboard (hidden, empty to skip the tunnel for now): "
    run_token=$(clean_token "$run_token")
    if [ -n "$run_token" ]; then
      save_tunnel_token "$run_token"
      CF_MODE="manual"
      info "tunnel run token saved (mode 600)"
    else
      info "no tunnel token — installing the panel only; run 'sudo filter3xui tunnel-setup' later"
    fi
    unset run_token
  fi
  save_state

  # --- 5. Install 3x-ui (non-interactive, pinned version). Re-running keeps
  # the existing DB, but an upstream re-install regenerates the DB password
  # without rewriting install-result.env — reset_panel_credentials below
  # forces the DB back to the file's values. Never touches ~/sui-vpn or sui-panel.
  backup_before_change
  # Self-install the filter3xui command FIRST, before the panel install:
  # if anything below aborts, the user still has `filter3xui status` /
  # `show` to diagnose instead of "command not found" (proven 2026-12-05).
  local src
  src=$(readlink -f "$0")
  if [ "$src" != "/usr/local/bin/filter3xui" ]; then
    cp "$src" /usr/local/bin/filter3xui && chmod 755 /usr/local/bin/filter3xui \
      || warn "could not install the filter3xui command"
  fi
  local tag
  tag=$(resolve_latest_tag)
  info "installing 3x-ui $tag (panel :$PANEL_PORT, XHTTP :$XHTTP_PORT)"
  XUI_NONINTERACTIVE=1 XUI_PANEL_PORT="$PANEL_PORT" XUI_SSL_MODE=none \
    bash <(curl -fsSL https://raw.githubusercontent.com/MHSanaei/3x-ui/master/install.sh) "$tag" \
    || { fail "3x-ui install failed"; return 1; }
  XUI_VERSION="$tag"
  # The upstream installer starts x-ui with its default sub port (2096).
  # Stop it, enforce our free subscription port in the DB, then start and
  # prove the panel answers before doing anything else.
  systemctl stop x-ui.service 2>/dev/null || true
  reset_panel_credentials
  if ! set_db_sub_port "$SUB_PORT"; then
    # Guard (v0.4.1): x-ui was stopped above for the credential reset /
    # port setup. Never leave it stopped: restart it (best effort)
    # before aborting, so a failed install does not take the panel and
    # the inbound down with it (proven live 2026-12-06).
    systemctl start x-ui.service 2>/dev/null || systemctl restart x-ui.service 2>/dev/null || true
    fail "could not write the subscription port to the 3x-ui DB"
    return 1
  fi
  # The panel port is whatever the DB says, not what was requested: the
  # upstream installer keeps an existing install's webPort. Read it back
  # and use it for everything downstream (wait, ingress, summary).
  local requested_panel_port="$PANEL_PORT"
  PANEL_PORT=$(effective_panel_port "$PANEL_PORT")
  if [ "$PANEL_PORT" != "$requested_panel_port" ]; then
    info "panel is on :$PANEL_PORT (existing install kept its port), using that instead of the requested :$requested_panel_port"
    save_state
    if [ "$CF_MODE" = "api" ] && [ -n "${TUNNEL_ID:-}" ] && [ -n "${CF_ACCOUNT_ID:-}" ]; then
      if cf_set_ingress "$CF_ACCOUNT_ID" "$TUNNEL_ID" "$TUNNEL_HOST" "$XHTTP_PORT" "$PANEL_HOST" "$PANEL_PORT" "${PANEL_SCHEME:-http}" "${SUB_HOST:-}" "${SUB_REWRITE_PORT:-}" "http"; then
        info "tunnel ingress updated: $PANEL_HOST -> 127.0.0.1:$PANEL_PORT"
      else
        warn "could not update the tunnel ingress for the panel port — fix it in the dashboard (Zero Trust -> Networks -> Tunnels -> $TUNNEL_NAME)"
      fi
    elif [ "$CF_MODE" = "manual" ]; then
      warn "panel is on :$PANEL_PORT but the dashboard tunnel points at :$requested_panel_port — update the panel public hostname in the dashboard to ${PANEL_SCHEME:-http}://127.0.0.1:$PANEL_PORT"
    fi
  fi
  start_xui || return 1
  save_state
  # The panel may serve HTTPS only (pre-existing install with SSL):
  # the tunnel origin must match, or the panel URL through the tunnel
  # 502s. Re-PUT the ingress with the detected scheme when it is https.
  if [ "${PANEL_SCHEME:-http}" = "https" ]; then
    if [ "$CF_MODE" = "api" ] && [ -n "${TUNNEL_ID:-}" ] && [ -n "${CF_ACCOUNT_ID:-}" ]; then
      if cf_set_ingress "$CF_ACCOUNT_ID" "$TUNNEL_ID" "$TUNNEL_HOST" "$XHTTP_PORT" "$PANEL_HOST" "$PANEL_PORT" "https" "${SUB_HOST:-}" "${SUB_REWRITE_PORT:-}" "http"; then
        info "tunnel ingress updated: $PANEL_HOST -> https://127.0.0.1:$PANEL_PORT (panel serves HTTPS only)"
      else
        warn "could not update the tunnel ingress for the panel scheme — set the panel public hostname to https://127.0.0.1:$PANEL_PORT with No TLS Verify in the dashboard"
      fi
    elif [ "$CF_MODE" = "manual" ]; then
      warn "panel serves HTTPS only — set the panel public hostname to https://127.0.0.1:$PANEL_PORT with No TLS Verify in the dashboard"
    fi
  fi
  # The same scheme check for the subscription server: it restarts with
  # the panel, and a pre-existing install with a cert serves it over
  # HTTPS. Re-detect now (the early detection ran before the reinstall)
  # and save it — the rewrite service fetches from the sub server on
  # localhost with this scheme, so it must be right before the service
  # is deployed (step 9). The tunnel ingress does NOT depend on it
  # any more: the sub rule points at the rewrite service (plain HTTP),
  # so there is no ingress re-PUT here.
  if [ -n "${SUB_HOST:-}" ]; then
    local detected_sub_scheme
    detected_sub_scheme=$(panel_scheme "$SUB_PORT" 2>/dev/null || echo "")
    if [ -n "$detected_sub_scheme" ] && [ "$detected_sub_scheme" != "${SUB_SCHEME:-http}" ]; then
      SUB_SCHEME="$detected_sub_scheme"
      save_state
      info "subscription server serves $SUB_SCHEME — the rewrite service will fetch it that way"
    fi
  fi

  # --- 6. VLESS identity for the XHTTP inbound. Plain VLESS only (see
  # build_inbound_payload): the phone-proven config has no ML-KEM.
  VLESS_UUID=${VLESS_UUID:-$(gen_uuid)}
  CLIENT_SUBID=${CLIENT_SUBID:-$(gen_subid)}
  VLESS_ENC="none"; VLESS_ENKEY="none"
  XHTTP_MODE="packet-up"
  save_state

  # --- 7. Create the XHTTP inbound through the panel API, then read the
  # stored inbound back from the DB and print what the panel kept.
  # On a re-run the inbound is already there: reuse it instead of
  # creating a second one on the same port.
  export XHTTP_PORT
  if reuse_existing_inbound; then
    db_inbound_check "$INBOUND_ID" || warn "the panel stored different settings than requested — see TROUBLESHOOTING"
  else
  local payload="$D/.inbound.json" resp inbound_id
  build_inbound_payload "$payload"
  python3 -m json.tool "$payload" >/dev/null || { fail "inbound payload is not valid JSON"; return 1; }
  if panel_detect; then
    resp=$(panel_api_post "add" "$payload")
    if printf '%s' "$resp" | grep -q '"success"[[:space:]]*:[[:space:]]*true'; then
      inbound_id=$(printf '%s' "$resp" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("obj",{}).get("id",""))' 2>/dev/null)
      INBOUND_ID="$inbound_id"; save_state
      info "XHTTP inbound created (id ${inbound_id:-unknown}, port $XHTTP_PORT)"
      if [ -n "$inbound_id" ]; then
        db_inbound_check "$inbound_id" || warn "the panel stored different settings than requested — see TROUBLESHOOTING"
      fi
    else
      warn "panel API did not create the inbound: ${resp:-no response}"
      warn "create it by hand in the panel (exact values are in README-fa.md, section XHTTP)"
    fi
  else
    warn "panel API unreachable — create the XHTTP inbound by hand (README-fa.md, section XHTTP)"
  fi
  rm -f "$COOKIE_JAR" "$D/.login.out" "$payload"
  fi

  # --- 8. cloudflared (tunnel binary only) + start the tunnel when a run
  # token is available (API path or dashboard path).
  if [ ! -x "$CLOUDFLARED_BIN" ]; then
    info "downloading cloudflared"
    curl -fsSL -o "$CLOUDFLARED_BIN" \
      https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-amd64 \
      && chmod +x "$CLOUDFLARED_BIN" || warn "cloudflared download failed — install it and re-run tunnel-setup"
  fi
  if [ "$CF_MODE" = "api" ] || [ "$CF_MODE" = "manual" ]; then
    start_tunnel_service || warn "tunnel did not come up — run: sudo filter3xui tunnel-setup"
  else
    echo "  Tunnel not set up yet. When the tunnel exists, run:"
    echo "    sudo filter3xui tunnel-setup"
  fi

  # --- 9. The per-user subscription rewrite service: the panel's own
  # subscription has the same three faults as its direct links, so the
  # local service fetches it from the panel on localhost and rewrites
  # it to the tunnel form on every fetch. A failure here never aborts
  # the install: the direct links still work, and `clients` shows only
  # those until the service is up.
  deploy_sub_service || { fail "subscription rewrite service did not come up — direct links still work, but per-user subscriptions will not; retry it alone with: sudo filter3xui deploy-sub (or check: journalctl -u filter3xui-sub.service -n 30)"; return 1; }

  # --- 9b. Point the panel's own subscription at the rewrite service
  # (v0.4.2): the panel's displayed sub URL is
  # https://<panel-host>:<subPort>/sub/<subId> while subURI is empty,
  # and a tunnel cannot route :2097 (the edge listens on 443 only), so
  # the panel's sub can never work that way (proven live 2026-12-06).
  # Setting subURI to the rewrite-service base makes the panel's own
  # sub URL the working one — the sui workflow (copy from the panel,
  # paste in the app). A failure is a loud warning inside
  # set_panel_sub_uri, not an abort: the rewrite service still works
  # and `clients` prints the URL.
  set_panel_sub_uri || true

  # --- 10. The deliverable.
  verify_services || return 1
  print_summary
  if [ "$migrated_from_worker" = "1" ]; then
    echo " Note: the v0.3.0 Cloudflare Worker (${old_worker_name:-unnamed}) is no longer used —"
    echo " subscriptions are now served by the local rewrite service on your own domain."
    echo " The old Worker is inert; delete it from the Cloudflare dashboard if you want."
  fi
  # The API token is only forgotten now that the install is fully done
  # (see step 4): the ingress re-PUTs above still needed it.
  unset CF_API_TOKEN
}

cmd_tunnel_setup() {
  need_root || return 1
  load_state
  require_tunnel_host || return 1
  TUNNEL_NAME=${TUNNEL_NAME:-filter3xui}
  [ -x "$CLOUDFLARED_BIN" ] || { fail "cloudflared not found — run: sudo filter3xui install"; return 1; }
  mkdir -p "$D"; chmod 700 "$D"
  echo "Tunnel run token (from the dashboard: Tunnels -> $TUNNEL_NAME -> Configure)."
  echo "It is typed hidden and stored mode 600; it never leaves this server."
  local token
  read -r -s -p "Tunnel token: " token; echo
  token=$(clean_token "$token")
  if [ "${#token}" -lt 100 ]; then
    fail "token looks too short — paste the long code after the word 'token' in the dashboard command"
    return 1
  fi
  save_tunnel_token "$token"
  unset token
  save_state
  start_tunnel_service
}

client_link_for() {
  # client_link_for <uuid> <name> — the WORKING tunnel VLESS link for one
  # client of the XHTTP inbound. The path is the INBOUND's xhttp path
  # (XHTTP_PATH when set, else <uuid>-vx): every client of one inbound
  # shares the same path — the inbound was created with the main
  # client's UUID as its path, so a per-client <uuid>-vx is wrong for
  # any client but the main one (the panel's own links make exactly
  # that mistake). Mode comes from state (XHTTP_MODE). Plain VLESS
  # carries no encryption param (exactly the phone-proven link);
  # ML-KEM installs (v0.1.x) keep encryption=<enkey>.
  local uuid="$1" name="${2:-main}" mode="${XHTTP_MODE:-stream-one}"
  # NOTE: the path default must be a separate `local` — inside one
  # `local` statement, ${X:-$uuid-vx} expands $uuid BEFORE the sibling
  # assignment takes effect (bash quirk: it would come out "-vx").
  local path="${XHTTP_PATH:-$uuid-vx}"
  if [ "${VLESS_ENC:-none}" = "mlkem" ] && [ -n "${VLESS_ENKEY:-}" ]; then
    printf 'vless://%s@%s:443?encryption=%s&type=xhttp&host=%s&path=%s&security=tls&sni=%s&mode=%s&fp=chrome#%s' \
      "$uuid" "$TUNNEL_HOST" "$VLESS_ENKEY" "$TUNNEL_HOST" "$path" "$TUNNEL_HOST" "$mode" "$name"
  else
    printf 'vless://%s@%s:443?type=xhttp&host=%s&path=%s&security=tls&sni=%s&mode=%s&fp=chrome#%s' \
      "$uuid" "$TUNNEL_HOST" "$TUNNEL_HOST" "$path" "$TUNNEL_HOST" "$mode" "$name"
  fi
}

client_link() {
  # client_link <name> — the main client's link (kept for compatibility).
  client_link_for "${VLESS_UUID:-}" "${1:-main}"
}

cmd_show() {
  load_state
  print_banner
  print_summary
  echo
  echo "Sub port: ${SUB_PORT:-?}  (the installer picks a free one; s-ui already holds 2096 on a shared server)"
  echo "Sub host: ${SUB_HOST:-?}  (the local rewrite service serves each user's subscription on this hostname)"
  echo "Sub svc:  filter3xui-sub.service on 127.0.0.1:${SUB_REWRITE_PORT:-?}  ($(systemctl is-active filter3xui-sub.service 2>/dev/null || echo inactive))"
  echo "XHTTP:    127.0.0.1:${XHTTP_PORT:-?}  (inbound ${INBOUND_ID:-?}, VLESS ${VLESS_ENC:-?}, mode ${XHTTP_MODE:-?})"
  echo "Tunnel:   ${TUNNEL_NAME:-filter3xui}  -> $TUNNEL_HOST"
  echo
  echo "Clients use v2rayNG or Hiddify. XHTTP does NOT work in SFA/sing-box."
}

cmd_clients() {
  # cmd_clients — print the WORKING tunnel link AND the per-user
  # subscription URL for every client of the XHTTP inbound. The panel's
  # own LINKS do NOT work behind a tunnel (proven live 2026-12-06): the
  # panel builds links for a direct connection — its access hostname +
  # the inbound's raw port + the inbound's stream security (none,
  # because TLS ends at the Cloudflare edge, not at Xray). No panel
  # setting fixes that: the port in a generated link is always
  # inbound.Port and the security params always come from the inbound's
  # streamSettings (3x-ui subService.go genVlessLink; frontend
  # inbound-link.ts resolveAddr). A per-inbound Share address strategy
  # = Custom, or the subDomain setting, only changes the HOST — the port
  # stays 13088 and security stays empty. The panel's own SUBSCRIPTION,
  # though, now works (v0.4.2): the installer sets the panel's subURI
  # setting to the rewrite-service base, so the sub URL the panel shows
  # is the same working URL printed here — copy it from the panel, or
  # use the one below. So after creating a user in the panel UI, run
  # this to get that user's working link and subscription URL; paste
  # either into v2rayNG or Hiddify. The subscription URL goes through
  # the local rewrite service (sub_rewrite.py), which fetches the
  # panel's subscription from the panel on localhost and rewrites it to
  # the tunnel form on every fetch. When the service is not running yet,
  # only the direct link is shown (re-run install to start it).
  load_state
  print_banner
  if [ -z "${TUNNEL_HOST:-}" ]; then
    fail "no tunnel hostname in state — run install first"
    return 1
  fi
  local lines
  lines=$(db_xhttp_clients) || {
    warn "no clients in the XHTTP inbound (inbound ${INBOUND_ID:-?} on :${XHTTP_PORT:-?}) — create a user in the panel first, then run this again"
    return 1
  }
  echo "Working tunnel links + per-user subscriptions — one per client of the XHTTP inbound."
  echo "The panel's own LINKS do NOT work behind a tunnel (wrong host,"
  echo "raw port 13088, no TLS). Use these instead."
  if panel_sub_fixed; then
    echo "The panel's own subscription URL now shows the same working URL"
    echo "(it points at the rewrite service on your own domain) — copy it"
    echo "from the panel, or use the one below."
  else
    echo "The panel's own subscription URL does NOT work yet — use the one below."
  fi
  echo
  local uuid email path mode subid sub_url
  while IFS=$'\t' read -r uuid email path mode subid; do
    [ -n "$uuid" ] || continue
    echo "$email:"
    XHTTP_PATH="$path" XHTTP_MODE="${mode:-${XHTTP_MODE:-packet-up}}" client_link_for "$uuid" "$email"
    echo
    sub_url=$(sub_url_for "$subid" 2>/dev/null || echo "")
    if [ -n "$sub_url" ]; then
      echo "  Subscription: $sub_url"
      echo
    fi
  done <<< "$lines"
  if [ -z "${SUB_REWRITE_PORT:-}" ] || ! systemctl is-active --quiet filter3xui-sub.service 2>/dev/null; then
    warn "the subscription rewrite service is not running — run: sudo filter3xui deploy-sub to start it and get per-user subscription URLs (direct links above still work)"
  fi
  return 0
}

cmd_deploy_sub() {
  # cmd_deploy_sub — deploy (or redeploy) just the subscription rewrite
  # service, without re-running the whole install (v0.4.1). Use it when
  # a previous install aborted before step 9, or the service is down:
  # the full install is not needed to retry this one step. Needs the
  # panel DB + inbound to already exist; the template is found next to
  # install.sh on a tarball run, or the copy saved in the state dir on
  # a previous install.
  need_root || return 1
  load_state
  require_tunnel_host || return 1
  [ -n "${SUB_HOST:-}" ] || { fail "no subscription hostname in state — run: sudo filter3xui install"; return 1; }
  [ -f "$XUI_DB" ] || { fail "3x-ui DB not found at $XUI_DB — run: sudo filter3xui install"; return 1; }
  deploy_sub_service || { fail "subscription rewrite service did not come up — check: journalctl -u filter3xui-sub.service -n 30"; return 1; }
  # Point the panel's own subscription at the rewrite service too
  # (v0.4.2) — a failure is a loud warning inside set_panel_sub_uri,
  # not an abort: the service still works and `clients` prints the URL.
  set_panel_sub_uri || true
  return 0
}

cmd_status() {
  load_state
  print_banner
  local fail_count=0
  check() { if [ "$2" = "0" ]; then echo "PASS $1"; else echo "FAIL $1"; fail_count=$((fail_count+1)); fi; }
  systemctl is-active --quiet x-ui.service 2>/dev/null; check "3x-ui panel service" "$?"
  if [ -n "${PANEL_PORT:-}" ]; then
    [ -n "${PANEL_SCHEME:-}" ] || PANEL_SCHEME=$(panel_scheme "$PANEL_PORT" || echo "http")
    curl -sk --max-time 5 -o /dev/null "$(panel_url "/")" 2>/dev/null; check "panel answers on 127.0.0.1:$PANEL_PORT" "$?"
  fi
  if [ -n "${XHTTP_PORT:-}" ]; then
    ss -tln 2>/dev/null | grep -q ":$XHTTP_PORT "; check "XHTTP inbound listening on $XHTTP_PORT" "$?"
  fi
  if [ -n "${SUB_REWRITE_PORT:-}" ]; then
    systemctl is-active --quiet filter3xui-sub.service 2>/dev/null; check "subscription rewrite service" "$?"
    [ "$(curl -s --max-time 5 "http://127.0.0.1:$SUB_REWRITE_PORT/health" 2>/dev/null)" = "ok" ]; check "rewrite service answers /health on $SUB_REWRITE_PORT" "$?"
  fi
  systemctl is-active --quiet filter3xui-tunnel.service 2>/dev/null; check "tunnel service" "$?"
  if systemctl is-active --quiet filter3xui-tunnel.service 2>/dev/null; then
    tunnel_registered
    check "tunnel registered with Cloudflare" "$?"
  fi
  [ "$fail_count" -eq 0 ] && echo "All checks passed." || echo "$fail_count check(s) failed."
  if [ "$fail_count" -ne 0 ]; then
    echo
    echo "What to do (a service was left stopped — v0.4.1):"
    systemctl is-active --quiet x-ui.service 2>/dev/null || echo "  - x-ui is stopped: sudo systemctl start x-ui.service (then check: journalctl -u x-ui.service -n 30)"
    if [ -n "${PANEL_PORT:-}" ]; then
      curl -sk --max-time 5 -o /dev/null "$(panel_url "/")" 2>/dev/null || echo "  - the panel does not answer on :$PANEL_PORT: journalctl -u x-ui.service -n 30"
    fi
    if [ -n "${SUB_REWRITE_PORT:-}" ]; then
      systemctl is-active --quiet filter3xui-sub.service 2>/dev/null || echo "  - the rewrite service is not running: sudo filter3xui deploy-sub"
      [ "$(curl -s --max-time 5 "http://127.0.0.1:$SUB_REWRITE_PORT/health" 2>/dev/null)" = "ok" ] || echo "  - the rewrite service does not answer /health: journalctl -u filter3xui-sub.service -n 30"
    fi
  fi
  return 0
}

cmd_backup() {
  need_root || return 1
  load_state
  mkdir -p "$TARGET_HOME"
  local stamp f
  stamp=$(date +%Y%m%d-%H%M%S)
  f="$TARGET_HOME/filter3xui-backup-$stamp.tar.gz"
  local items=()
  [ -f "$XUI_DB" ] && items+=("$XUI_DB")
  [ -f "$STATE" ] && items+=("$STATE")
  [ -f "$D/tunnel-token.env" ] && items+=("$D/tunnel-token.env")
  [ "${#items[@]}" -eq 0 ] && { fail "nothing to back up"; return 1; }
  tar -czf "$f" "${items[@]}" 2>/dev/null || { fail "backup failed"; return 1; }
  chmod 600 "$f"
  info "backup: $f ($(du -h "$f" | cut -f1))"
  echo "download: scp root@<server-ip>:$f ."
}

cmd_restore() {
  need_root || return 1
  local choice f
  echo "On-server backups:"
  ls -t "$TARGET_HOME"/filter3xui-backup-*.tar.gz "$BACKUP_DIR"/pre-change-*.tar.gz 2>/dev/null | cat -n || { fail "no backups found"; return 1; }
  read -r -p "Restore number (or full path to a backup file): " choice
  case "$choice" in
    ''|*[!0-9]*) f="$choice" ;;
    *) f=$(ls -t "$TARGET_HOME"/filter3xui-backup-*.tar.gz "$BACKUP_DIR"/pre-change-*.tar.gz 2>/dev/null | sed -n "${choice}p") ;;
  esac
  [ -f "$f" ] || { fail "backup not found: $f"; return 1; }
  read -r -p "Restore $f ? This replaces the current 3x-ui DB and state. [y/N] " yn
  case "$yn" in y|Y) ;; *) echo "aborted"; return 0 ;; esac
  backup_before_change
  tar -xzf "$f" -C / 2>/dev/null || { fail "restore failed"; return 1; }
  systemctl restart x-ui.service 2>/dev/null || true
  systemctl restart filter3xui-tunnel.service 2>/dev/null || true
  info "restored from $f"
}

cmd_uninstall() {
  need_root || return 1
  echo "This removes ONLY filter3xui: the 3x-ui panel, its DB, the tunnel"
  echo "service, the subscription rewrite service and ~/filter3xui. It never"
  echo "touches ~/sui-vpn or sui-panel."
  read -r -p "Uninstall filter3xui? [y/N] " yn
  case "$yn" in y|Y) ;; *) echo "aborted"; return 0 ;; esac
  backup_before_change
  systemctl disable --now filter3xui-tunnel.service 2>/dev/null || true
  systemctl disable --now filter3xui-sub.service 2>/dev/null || true
  systemctl disable --now x-ui.service 2>/dev/null || true
  rm -f "$TUNNEL_UNIT" "$SUB_UNIT"
  systemctl daemon-reload
  rm -rf "$XUI_DIR" /etc/x-ui /usr/local/bin/filter3xui
  info "filter3xui removed. Backups in $TARGET_HOME/filter3xui-backup-*.tar.gz were kept."
}

cmd_update_3xui() {
  need_root || return 1
  load_state
  local cur latest cur_maj latest_maj
  cur=$(installed_xui_version || true)
  latest=$(resolve_latest_tag)
  if [ -n "$cur" ] && [ "$cur" = "$latest" ]; then
    info "3x-ui is already the latest version ($cur) — nothing to do"
    return 0
  fi
  cur_maj=$(printf '%s' "$cur" | cut -d. -f1)
  latest_maj=$(printf '%s' "$latest" | cut -d. -f1)
  if [ -n "$cur_maj" ] && [ -n "$latest_maj" ] && [ "$cur_maj" != "$latest_maj" ]; then
    echo "Major version jump: $cur -> $latest. Major jumps can migrate the DB."
    read -r -p "Continue with the update? [y/N] " yn
    case "$yn" in y|Y) ;; *) echo "aborted — current binary untouched"; return 0 ;; esac
  fi
  backup_before_change
  info "updating 3x-ui $cur -> $latest"
  XUI_NONINTERACTIVE=1 bash <(curl -fsSL https://raw.githubusercontent.com/MHSanaei/3x-ui/master/install.sh) "$latest" \
    || { fail "update failed — pre-change snapshot is in $BACKUP_DIR"; return 1; }
  XUI_VERSION="$latest"; save_state
  systemctl restart x-ui.service 2>/dev/null || true
  info "3x-ui updated to $latest"
}

cmd_help() {
  print_banner
  cat <<'EOF'
Usage: filter3xui <command>
  install        Full install: asks for a Cloudflare API token and the
                 hostnames, creates the tunnel + DNS by API, installs
                 3x-ui + the XHTTP inbound, starts the tunnel, and prints
                 the panel login + client link. Without an API token it
                 falls back to a dashboard tunnel token, or panel-only.
  tunnel-setup   Save a dashboard tunnel run token and start the tunnel
  status         Health checks: panel, XHTTP inbound, tunnel
  show           Panel URL + login, ports, tunnel hostname, client link
  clients        Working tunnel links + per-user subscription URLs, one
                 per client of the XHTTP inbound (the panel's own links
                 do not work behind a tunnel; its subscription now
                 points at the rewrite service)
  deploy-sub     Deploy (or redeploy) just the subscription rewrite
                 service, without re-running the whole install
  backup         Back up the 3x-ui DB + state to the server
  restore        Restore a backup (lists on-server backups by number)
  update-3xui    Update 3x-ui (says "already latest" and stops when it is)
  uninstall      Remove ONLY filter3xui (asks first)
  version        Show filter3xui / 3x-ui / cloudflared versions
  menu           This numbered menu
  help           This help
EOF
}

cmd_menu() {
  while true; do
    print_banner
    load_state
    echo "Panel (fixed): http://<server-ip>:${PANEL_PORT:-2053}   Tunnel: $TUNNEL_HOST"
    echo
    echo " 1) install       2) status        3) show"
    echo " 4) tunnel-setup  5) backup        6) restore"
    echo " 7) update-3xui  8) uninstall     9) version"
    echo "10) clients      11) deploy-sub   0) exit"
    echo
    local sel
    read -r -p "Select [0-11]: " sel || return 0
    case "$sel" in
      1) cmd_install ;; 2) cmd_status ;; 3) cmd_show ;;
      4) cmd_tunnel_setup ;; 5) cmd_backup ;; 6) cmd_restore ;;
      7) cmd_update_3xui ;; 8) cmd_uninstall ;; 9) cmd_version ;;
      10) cmd_clients ;;
      11) cmd_deploy_sub ;;
      0|q|quit|exit) return 0 ;;
      *) echo "unknown selection: $sel" ;;
    esac
    echo
    read -r -p "Press Enter to continue..." _dummy || return 0
  done
}

# ---------------------------------------------------------------- dispatch
case "${1:-menu}" in
  install)      cmd_install ;;
  tunnel-setup) cmd_tunnel_setup ;;
  status)       cmd_status ;;
  show)         cmd_show ;;
  clients)      cmd_clients ;;
  deploy-sub)   cmd_deploy_sub ;;
  backup)       cmd_backup ;;
  restore)      cmd_restore ;;
  uninstall)    cmd_uninstall ;;
  update-3xui)  cmd_update_3xui ;;
  version)      cmd_version ;;
  help)         cmd_help ;;
  menu)         cmd_menu ;;
  *) echo "unknown command: $1"; cmd_help; exit 1 ;;
esac
