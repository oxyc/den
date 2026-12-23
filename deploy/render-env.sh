#!/usr/bin/env bash
# Render one env file per Den service for the Quadlet units, into /etc/den/env/.
#
# deploy/.env is ONE file shared by every service, so its keys carry a service prefix (SCOUT_CONFIG_KEY,
# REEL_CONFIG_KEY, …). Inside its container an addon reads unprefixed names — the container is the
# namespace — and this script maps one onto the other. It also enforces the per-service key boundary: the
# internet-facing den-reel gets ONLY its own keys, never the whole .env. Each file lists exactly the keys
# that service reads.
#
# LOG_REQUESTS defaults ON here (the images default it off): one line per request, config segments and
# query strings redacted, into a journal that lives in RAM under a fixed cap (provision-podman.sh). A line
# is only written when a request arrives, so an idle box stays idle.
#
# LOG_IDENTITY is one switch for every service, DEN_LOG_IDENTITY in .env (default on): with it on, decision
# lines name what was played (title, release, chosen tracks, subtitle file) so a problem can be reproduced;
# `DEN_LOG_IDENTITY=0` drops those fields and keeps outcome, reason, timing and request ids.
#
# The containers' secrets do not stay in their env files: they become podman secrets (the end of this script).
#
# Usage: render-env.sh [path/to/.env]   (DEN_ENV_DIR overrides the output dir; default /etc/den/env)
# Re-run it whenever .env changes, then `systemctl restart <service>` (or just re-run provision-podman.sh).
set -euo pipefail

ENV_SRC="${1:-$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)/.env}"
OUT_DIR="${DEN_ENV_DIR:-/etc/den/env}"

# Load .env if present so the ${VAR:-default} expansions below see real values. Absent .env => all
# defaults (the addons boot fine with no server-side keys — they're BYOK).
if [ -f "$ENV_SRC" ]; then set -a; . "$ENV_SRC"; set +a; fi

install -d -m 0750 "$OUT_DIR"
write() { local f="$OUT_DIR/$1.env"; cat >"$f"; chmod 0640 "$f"; }

# --- The deployment's addresses (den-spec routes-v1) --------------------------------------------
# Four facts in .env. Every address the services and clients use is derived from them below, and any derived
# value can still be set on its own in .env (its prefixed name wins).
#   DEN_LAN      the box's LAN address                             192.0.2.10
#   DEN_PROXY    the host running Tailscale Serve                   192.0.2.20 (X-Forwarded-For counts)
#   DEN_TAILNET  tailscale serve's origin (den-edge at its root)    https://box.tail0000.ts.net:8443
#   DEN_PUBLIC   the domain of the public d-* names                 example.com
# Each is optional: without DEN_PUBLIC nothing is public, without DEN_TAILNET nothing is on the tailnet.
PORT_EDGE=8094 PORT_SCOUT=8080 PORT_ATLAS=8081 PORT_SUBS=8093 PORT_REEL=8092 PORT_REMUX=8095 PORT_HEARTH=8090
EDGE_CONTAINER_IP=10.89.0.10
lan() { if [ -n "${DEN_LAN:-}" ]; then echo "http://$DEN_LAN:$1${2:-}"; fi; }
tailnet() { if [ -n "${DEN_TAILNET:-}" ]; then echo "$DEN_TAILNET$1"; fi; }
public() { if [ -n "${DEN_PUBLIC:-}" ]; then echo "https://$1.$DEN_PUBLIC${2:-}"; fi; }
# Marks a public name as sitting behind Cloudflare Access. A browser CANNOT use one: a cross-origin fetch
# sends no Access cookie, so Cloudflare 302s it to a login on another origin and the redirect fails CORS —
# being signed in does not help. reel.ts and remux.ts therefore skip an `access` entry outright, and the web
# falls back to TMDB. Only name a service this way when no browser needs it.
behind_access() { local url; url=$(public "$@"); if [ -n "$url" ]; then echo "access:$url"; fi; }
csv() { local out="" x; for x in "$@"; do if [ -n "$x" ]; then out="${out:+$out,}$x"; fi; done; echo "$out"; }
pair() { if [ -n "$1" ] && [ -n "$2" ]; then echo "$1=$2"; fi; }
first() { local x; for x in "$@"; do if [ -n "$x" ]; then echo "$x"; return; fi; done; }

# A source cannot safely be both an ordinary proxy and a Cloudflare proxy: a request through the
# ordinary path could forge CF-Connecting-IP. cloudflared needs its own network identity first.
validate_edge_proxy_split() {
  local raw normalized entry address
  local -a entries
  raw=${1:-}
  [ -z "$raw" ] && return 0
  normalized=$(printf '%s' "$raw" | tr -d '[:space:]')
  IFS=',' read -r -a entries <<<"$normalized"
  for entry in "${entries[@]}"; do
    case "$entry" in
      cf:*)
        address=${entry#cf:}
        case ",$normalized," in
          *",$address,"*)
            echo "EDGE_TRUSTED_PROXIES: $address cannot be both bare and cf:; give cloudflared a distinct source IP" >&2
            return 1
            ;;
        esac
        ;;
    esac
  done
}

EDGE_TRUSTED_PROXIES_EFFECTIVE=${EDGE_TRUSTED_PROXIES:-${DEN_PROXY:-}}
validate_edge_proxy_split "$EDGE_TRUSTED_PROXIES_EFFECTIVE"

# A key whose name says it is a secret (sealed into a podman secret below), and the public halves that are not.
SECRET_NAME='(_KEY|_KEYS_PREV|_SECRET|_SECRETS_PREV|_TOKEN|_PASSWORD)$'
PUBLIC_NAME='_PUBLIC_KEYS?$'

# A secret left at an example value is guessable by anyone who has read an example: refuse it before anything is
# rendered, so the previous render stays in place. The check names the key, never its value.
PLACEHOLDERS=' changeme change-me change_me replaceme replace-me placeholder secret password token xxx '
refuse_placeholders() {
  local name value bad=""
  [ -f "$ENV_SRC" ] || return 0
  while IFS= read -r name; do
    [[ $name =~ $SECRET_NAME && ! $name =~ $PUBLIC_NAME ]] || continue
    value=$(printf '%s' "${!name:-}" | tr '[:upper:]' '[:lower:]')
    [ -n "$value" ] && [[ $PLACEHOLDERS == *" $value "* ]] && bad+=" $name"
  done < <(sed -n 's/^\(export \)\{0,1\}\([A-Z][A-Z0-9_]*\)=.*/\2/p' "$ENV_SRC" | sort -u)
  if [ -n "$bad" ]; then
    echo "render-env: refusing placeholder secret value in:$bad (generate one: openssl rand -hex 32)" >&2
    return 1
  fi
}
refuse_placeholders

if [ -z "${DEN_LAN:-}" ]; then echo "note: DEN_LAN is unset, so nothing is reached on the LAN" >&2; fi

LAN_EDGE=$(lan $PORT_EDGE) LAN_SCOUT=$(lan $PORT_SCOUT) LAN_ATLAS=$(lan $PORT_ATLAS)
LAN_SUBS=$(lan $PORT_SUBS) LAN_REEL=$(lan $PORT_REEL)
# den-edge reaches Remux by name over den.network (den-remux is a network alias of den-hearth). Through the LAN address and its published port the packet
# is masqueraded to the bridge gateway, so den-remux would see 10.89.0.1 instead of den-edge: no session would be
# marked public and X-Forwarded-For would not be trusted.
REMUX_RELAY=http://den-remux:$PORT_REMUX
PUB_API=$(public d-api) PUB_SCOUT=$(public d-scout) PUB_PLAY=$(public d-play)
# The web app reaches atlas through den-edge's own relay on the page's origin, not a public name.
PUB_WEB_ATLAS=${DEN_PUBLIC:+https://d.$DEN_PUBLIC/atlas}
PUB_DEN=${DEN_PUBLIC:+https://d.$DEN_PUBLIC/den}
PUB_SUBS=$(public d-subs) PUB_ATLAS=$(public d-atlas)

# Every address for each service, in order: LAN, tailnet, public (den-edge's GET /routes). reel and remux have no
# public name, and never will: they serve video, which does not go through the Cloudflare tunnel. Listing d-reel and d-remux anyway named addresses that did not resolve.
ROUTES_DEFAULT="edge=$LAN_EDGE $(tailnet '') $PUB_API"
ROUTES_DEFAULT+=";scout=$LAN_SCOUT $(tailnet /scout) $(behind_access d-scout)"
ROUTES_DEFAULT+=";play=$LAN_SCOUT $(tailnet /scout) $PUB_PLAY"
ROUTES_DEFAULT+=";subs=$LAN_SUBS $(tailnet /subs) $(behind_access d-subs)"
ROUTES_DEFAULT+=";atlas=$LAN_ATLAS $(tailnet /atlas) $(behind_access d-atlas)"
ROUTES_DEFAULT+=";reel=$LAN_REEL $(tailnet /reel)"
ROUTES_DEFAULT+=";remux=$(lan $PORT_REMUX /remux) $(tailnet /remux)"
# The configured Hearth install is addressed at the web origin (`https://d.…/den/<config>`), so that
# canonical prefix must be in the full table too. Without it a TV can select the healthy LAN winner but
# cannot place the installed URL on the `den` service, and silently sends the manifest to the public relay.
ROUTES_DEFAULT+=";den=$(lan $PORT_HEARTH /den) $(tailnet /den) $PUB_DEN"

# What GET /routes says on the web app's PUBLIC name, d.<domain> (den-edge serves this instead of ROUTES there): the
# public names only — den-edge's API, play tickets, and the Access names of scout, subs and atlas. No LAN address and
# no tailnet name; anyone can read this, and the home network's shape is not part of serving them a page.
#
# The Access names are here although a browser skips them (it holds no token): they are the names the library's
# installs use, so they are what identifies an install as Den's scout, subs or atlas. Without them, since d-scout.<domain>
# is not a household host, the web app's guess-from-the-install-URL fallback refuses to try it, and a paired browser
# on d.<domain> finds no scout at all.
#
# The web app no longer needs the LAN entries to recognise the library's own installs as Den's addons: den-edge
# 0.85.0 reads the config segment off the install URL and confirms it by manifest id, for household hosts only.
# den-remux is still found through the table, so until the library stores its tailnet origin a Tailscale viewer on
# d.<domain> has no browser playback.
#
# NOT d-api.<domain>, and not the LAN or tailnet names: those keep the full table. A TV's own den-edge origin is the
# compiled LAN address, and a TV away from home reaches den-edge only because the table's LAN edge entry lets those
# requests be rewritten to d-api. A public-only table fetched from d-api overwrites that entry, so the TV would lose
# library sync, pairing and its inbox (and LAN subtitle installs) until it got home. Freeing d-api needs the TV to use
# a public name as its request origin, keeping the LAN address only to fetch the table.
#
# Empty without a public domain, so no public table is published with nothing in it. EDGE_ROUTES_PUBLIC set empty in
# .env turns it off and serves the full table everywhere (hence no colon in its expansion below).
# atlas is advertised here as the RELAY PATH on the page's own origin, not as d-atlas.
#
# The web's More Like This, search and browse rows all read atlas FROM THE BROWSER, and a browser cannot use
# an Access-gated name: the cross-origin fetch sends no CF_Authorization cookie, Cloudflare 302s it to a
# login on another origin, and the redirect fails CORS. So the rows silently degraded to TMDB's
# recommendations.
#
# Not by opening d-atlas: a public atlas would have no edge rate limiting (a free Cloudflare plan allows few
# rate-limit rules), and it answers brute-force vector scans from a home connection — the cost of being
# hammered would land on the household. Relayed, it sits behind den-edge's per-address visitor budget
# instead, which is where the authority actually is.
#
# `relay.rs` was built for exactly this ("the browser needs no Cloudflare Access service token ... no CORS
# preflight past Access") and ADDON_RELAY already carries /atlas; only this table was out of step. The TVs
# keep using d-atlas with their service token, and no Cloudflare object changes.
#
# d-atlas still follows the relay path, as an Access entry, for the same reason scout's and subs' do: it is the name
# the library's atlas install uses. Without it the web app couldn't tell that install is Den's atlas — Settings listed
# it as an unnamed plugin and Sharing called atlas "not installed". The web asks atlas on its own origin whichever
# entry matched, so nothing is fetched from d-atlas.
ROUTES_PUBLIC_DEFAULT=${DEN_PUBLIC:+"edge=$PUB_API;scout=$(behind_access d-scout);play=$PUB_PLAY;subs=$(behind_access d-subs);atlas=$PUB_WEB_ATLAS $(behind_access d-atlas);den=$PUB_DEN"}

# What the services' own settings derive to.
D_SCOUT_ALIASES=$(csv "$(pair "$PUB_SCOUT" "$LAN_SCOUT")" "$(pair "$PUB_PLAY" "$LAN_SCOUT")" "$(pair "$PUB_SUBS" "$LAN_SUBS")")
D_WEB_PAGE=${DEN_PUBLIC:+https://d.$DEN_PUBLIC}

# The MCP connector: den-edge is its OAuth authorization server, den-mcp the server an assistant (Claude,
# ChatGPT) calls, relayed through den-edge. It all lives on the web app's name, which has no Cloudflare Access app: the
# assistant's own servers call /mcp, /oauth/register, /oauth/token and the /.well-known documents there, and the person
# approving is sent to the consent page on the same origin, where their browser holds the library or invite that is
# allowed to say yes. Off until EDGE_OAUTH_SIGNING_KEY is set: the issuer is rendered only with a key, so an
# unconfigured den-edge says nothing about it.
MCP_ORIGIN=${MCP_PUBLIC_ORIGIN:-$D_WEB_PAGE}
OAUTH_ISSUER_DEFAULT=
# The resource den-edge issues tokens for is den-mcp's own origin, from the same value den-mcp's PUBLIC_ORIGIN is
# rendered from, so a token's audience is always the one den-mcp checks, whatever EDGE_OAUTH_ISSUER says.
OAUTH_RESOURCE_RENDERED=
if [ -n "${EDGE_OAUTH_SIGNING_KEY:-}" ]; then
  OAUTH_ISSUER_DEFAULT=$MCP_ORIGIN
  OAUTH_RESOURCE_RENDERED=$MCP_ORIGIN
fi
MCP_RELAY=http://den-mcp:8080

# The settings of the four media services, each as bare names. den-hearth (Scout, Reel, Subtitles and Remux in one
# process) renders them under a service prefix (hearth_env below).
reel_env() {
cat <<EOF
CONFIG_KEY=${REEL_CONFIG_KEY:-}
CONFIG_KEYS_PREV=${REEL_CONFIG_KEYS_PREV:-}
TMDB_KEY=${TMDB_KEY:-}
KINOCHECK_KEY=${KINOCHECK_KEY:-}
# A tmdb: stream or subtitles request on the Den addon is mapped to its IMDb id through den-edge's shared TMDB cache
# (by name on den.network), so the answer is the record the TV and Den Web share; any failure asks TMDB. No key is
# sent there. REEL_EDGE_URL= (empty) turns it off.
EDGE_URL=${REEL_EDGE_URL-http://den-edge:8080}
CACHE_MAX_BYTES=${REEL_CACHE_MAX_BYTES:-3221225472}
PLAY_SECRET=${REEL_PLAY_SECRET:-}
PLAY_SECRETS_PREV=${REEL_PLAY_SECRETS_PREV:-}
PLAY_SIGNING_GRACE_UNTIL=${REEL_PLAY_SIGNING_GRACE_UNTIL:-}
# Trailers for a request that names no install (Den Web's anonymous visitors). off needs REEL_PLAY_SECRET.
ANONYMOUS=${REEL_ANONYMOUS:-on}
REVOKED_INSTALLS=${REEL_REVOKED_INSTALLS:-}
CONFIG_EPOCH=${REEL_CONFIG_EPOCH:-0}
REQUIRE_INSTALL_ID=${REEL_REQUIRE_INSTALL_ID:-0}
PUBLIC_BASE_URL=${REEL_PUBLIC_BASE_URL:-$LAN_REEL}
METRICS_TOKEN=${REEL_METRICS_TOKEN:-${METRICS_TOKEN:-}}
LOG_REQUESTS=${LOG_REQUESTS:-1}
LOG_IDENTITY=${DEN_LOG_IDENTITY:-1}
EOF
}

subtitles_env() {
cat <<EOF
PORT=8093
CONFIG_KEY=${SUBS_CONFIG_KEY:-}
CONFIG_KEYS_PREV=${SUBS_CONFIG_KEYS_PREV:-}
REVOKED_INSTALLS=${SUBS_REVOKED_INSTALLS:-}
CONFIG_EPOCH=${SUBS_CONFIG_EPOCH:-0}
REQUIRE_INSTALL_ID=${SUBS_REQUIRE_INSTALL_ID:-0}
PUBLIC_BASE_URL=${SUBS_PUBLIC_BASE_URL:-$(first "$PUB_SUBS" "$LAN_SUBS")}
SCOUT_ORIGINS=${SUBS_SCOUT_ORIGINS:-$(csv "$LAN_SCOUT" "$PUB_PLAY")}
SCOUT_ALIASES=${SUBS_SCOUT_ALIASES:-$(pair "$PUB_PLAY" "$LAN_SCOUT")}
METRICS_TOKEN=${SUBS_METRICS_TOKEN:-${METRICS_TOKEN:-}}
LOG_REQUESTS=${LOG_REQUESTS:-1}
LOG_IDENTITY=${DEN_LOG_IDENTITY:-1}
EOF
}

# den-remux takes the scout install URL the web app names and sends REMUX_SCOUT_KEY with it (the same value
# scout gets as REMUX_KEY above; a scope=availability URL needs it). SCOUT_ORIGINS is the only origin it
# will send that key to; SUBTITLE_ORIGINS, den-subtitles', the only one it takes subtitles from. ORIGIN_ALIASES
# fetches the public names at the LAN. Logical sessions outlive their bounded ffmpeg producers; MAX_TRANSCODES caps
# active GPU work because the GPU is shared with the cameras.
remux_env() {
cat <<EOF
PORT=8095
# Keep legacy Scout installs valid and admit the same sealed config behind Hearth's fixed /den mount, both directly
# on the LAN and through the household web origin. Remux still validates the exact path shape before using either.
# A guest's install arrives already translated by den-edge to its relay target for /den (ADDON_RELAY below), so
# Hearth's den.network name is admitted too; without it every guest Remux request is refused as bad_scout.
SCOUT_ORIGINS=${REMUX_SCOUT_ORIGINS:-$(csv "$LAN_SCOUT" "$PUB_SCOUT" "$(lan $PORT_HEARTH)" "$D_WEB_PAGE" "http://den-hearth:$PORT_HEARTH")}
SUBTITLE_ORIGINS=${REMUX_SUBTITLE_ORIGINS:-$(csv "$LAN_SUBS" "$PUB_SUBS")}
# A Hearth install arrives as the address the player knows. Resolve it over den.network instead of looping through
# the public household gate (or the host's published LAN port); the fixed /den/<config> path is preserved.
ORIGIN_ALIASES=${REMUX_ORIGIN_ALIASES:-$(csv "$D_SCOUT_ALIASES" "$(pair "$(lan $PORT_HEARTH)" "http://den-hearth:$PORT_HEARTH")" "$(pair "$D_WEB_PAGE" "http://den-hearth:$PORT_HEARTH")")}
MAX_TRANSCODES=${REMUX_MAX_TRANSCODES:-1}
MAX_ACTIVE_REMUXES=${REMUX_MAX_ACTIVE_REMUXES:-4}
PRODUCER_IDLE_SECS=${REMUX_PRODUCER_IDLE_SECS:-10}
REMUX_SCOUT_KEY=${REMUX_SCOUT_KEY:-}
SCOUT_INSTALL_URL=${REMUX_SCOUT_INSTALL_URL:-}
BROWSER_KEY_HASHES=${REMUX_BROWSER_KEY_HASHES:-}
REMUX_URL_KEY=${REMUX_URL_KEY:-}
MAX_SESSIONS=${REMUX_MAX_SESSIONS:-4}
MAX_SESSIONS_PER_INSTALL=${REMUX_MAX_SESSIONS_PER_INSTALL:-2}
# The home upload (Mbit/s): remote sessions share it, so den-remux budgets each one against what the others use.
UPLINK_MBPS=${REMUX_UPLINK_MBPS:-30}
# Guest grants: den-edge names the grant a session belongs to, vouching with this secret. Sessions
# are counted per grant, so a guest never evicts the host's, and end when den-edge says the grant did.
EDGE_SECRET=${GRANT_EDGE_SECRET:-}
GUEST_MAX_SESSIONS=${REMUX_GUEST_MAX_SESSIONS:-2}
# Where a guest's session reports how long it played when it ends, for the plays and hours on the owner's guest list
# (never a title). Only with a grant secret, which the report carries; den-edge is reached by name on den.network.
EDGE_REPORT_URL=${REMUX_EDGE_REPORT_URL:-${GRANT_EDGE_SECRET:+http://den-edge:8080}}
# Detected intro and credits: the secret den-edge presents to ask for /segments and to start a scan
# (den-edge's SEGMENTS_KEY above). Empty leaves detection off.
SEGMENTS_KEY=${SEGMENTS_KEY:-}
# Which episodes have detected segments says what this household watches, so Remux answers a read only for den-edge's
# derived read credential (oxyc/den-hearth#245; den-edge sends it since 0.271.257). `REMUX_SEGMENTS_READ_REQUIRE_AUTH=0`
# reopens reads, e.g. after rolling den-edge back past 0.271.257.
SEGMENTS_READ_REQUIRE_AUTH=${REMUX_SEGMENTS_READ_REQUIRE_AUTH:-1}
TRUSTED_PROXIES=${REMUX_TRUSTED_PROXIES:-$(csv "${DEN_PROXY:-}" "$EDGE_CONTAINER_IP")}
PUBLIC_SESSION_PROXY=${REMUX_PUBLIC_SESSION_PROXY:-$EDGE_CONTAINER_IP}
WEB_ORIGINS=${REMUX_WEB_ORIGINS:-$D_WEB_PAGE}
SESSION_IDLE_SECS=${REMUX_SESSION_IDLE_SECS:-600}
SCRATCH_MAX_BYTES=${REMUX_SCRATCH_MAX_BYTES:-1073741824}
METRICS_TOKEN=${REMUX_METRICS_TOKEN:-${METRICS_TOKEN:-}}
LOG_REQUESTS=${LOG_REQUESTS:-1}
LOG_IDENTITY=${DEN_LOG_IDENTITY:-1}
EOF
}

# Scout knows no indexer of its own: each one it is told about (SCOUT_INDEXERS, SCOUT_DEFAULT_INDEXERS) is asked at
# its SCOUT_<NAME>_URL from .env. A name with none is never asked, and Scout's startup line lists it as unconfigured=.
scout_indexer_urls() {
  local IFS=$', \t\n' name upper var seen=" " names
  read -ra names <<<"$*"
  for name in "${names[@]}"; do
    name=$(printf '%s' "$name" | tr '[:upper:]' '[:lower:]')
    [[ $name =~ ^[a-z0-9_]+$ ]] || continue
    case $seen in *" $name "*) continue ;; esac
    seen+="$name "
    upper=$(printf '%s' "$name" | tr '[:lower:]' '[:upper:]')
    var="SCOUT_${upper}_URL"
    echo "${upper}_URL=${!var:-}"
  done
}

# Optional fallback indexers for legacy links made before links named their own sources. Empty by default so no
# third-party indexers are shipped or assumed.
SCOUT_DEFAULT_INDEXERS=${SCOUT_DEFAULT_INDEXERS-}

# Scout's settings, the same way (under SCOUT_ in den-hearth.env).
scout_env() {
cat <<EOF
PORT=8080
SCRAPE_TIMEOUT_SECS=${SCOUT_SCRAPE_TIMEOUT_SECS:-8}
LIST_TTL_SECS=${SCOUT_LIST_TTL_SECS:-300}
INDEXERS=${SCOUT_INDEXERS:-}
DEFAULT_INDEXERS=$SCOUT_DEFAULT_INDEXERS
DEFAULT_SOURCES=${SCOUT_DEFAULT_SOURCES:-}
$(scout_indexer_urls "${SCOUT_INDEXERS:-}" "$SCOUT_DEFAULT_INDEXERS")
CONFIG_KEY=${SCOUT_CONFIG_KEY:-}
CONFIG_KEYS_PREV=${SCOUT_CONFIG_KEYS_PREV:-}
REVOKED_INSTALLS=${SCOUT_REVOKED_INSTALLS:-}
CONFIG_EPOCH=${SCOUT_CONFIG_EPOCH:-0}
REQUIRE_INSTALL_ID=${SCOUT_REQUIRE_INSTALL_ID:-0}
PLAY_TICKET_TTL_SECS=${SCOUT_PLAY_TICKET_TTL_SECS:-86400}
LEGACY_PLAY_UNTIL=${SCOUT_LEGACY_PLAY_UNTIL:-}
PUBLIC_BASE_URL=${SCOUT_PUBLIC_BASE_URL:-$(first "$PUB_PLAY" "$LAN_SCOUT")}
REMUX_KEY=${REMUX_SCOUT_KEY:-}
METRICS_TOKEN=${SCOUT_METRICS_TOKEN:-${METRICS_TOKEN:-}}
LOG_REQUESTS=${LOG_REQUESTS:-1}
LOG_IDENTITY=${DEN_LOG_IDENTITY:-1}
EOF
}

# den-hearth (deploy/README.md "den-hearth") runs Scout, Reel, Subtitles and Remux in one process. Each service reads
# the variables prefixed SCOUT_, REEL_, SUBS_ or REMUX_, which win over the bare name for that service alone, so no
# bare name can reach a service it was not written for. Differences from the bare lines above:
#   PORT          dropped: hearth listens on its own port, and a service's PORT is not hearth's. Each service's
#                 own port is a HEARTH_<SERVICE>_PORT below.
#   REMUX_*       a Remux variable already named REMUX_<x> (REMUX_SCOUT_KEY, REMUX_URL_KEY) keeps its name: that is
#                 the name Remux reads, and hearth leaves it set (it adds the stripped name as well, which nothing reads).
#   PUBLIC_BASE_URL  kept, prefixed: on its own port each service builds absolute URLs from its PUBLIC_BASE_URL as-is,
#                 which keeps every installed link and relay valid. HEARTH_PUBLIC_BASE_URL is then only the origin of
#                 the prefixed paths on PORT.
hearth_env() {
  local prefix=$1
  sed -E -e '/^PORT=/d' -e "/^$prefix/!s/^([A-Z][A-Z0-9_]*=)/$prefix\\1/"
}
{
  echo "PORT=$PORT_HEARTH"
  # Combined-addon links return through den-edge, which owns its public authorization and guest path rewriting.
  # Without a public web origin, keep the direct LAN listener as the self-hosted fallback.
  echo "HEARTH_PUBLIC_BASE_URL=${HEARTH_PUBLIC_BASE_URL:-$(first "$D_WEB_PAGE" "$(lan $PORT_HEARTH)")}"
  # Hearth's combined listener owns the global admission metrics. Give it an explicit override, then the same
  # operator-wide fallback as the four embedded services; never leave those counters dark when METRICS_TOKEN is set.
  echo "HEARTH_METRICS_TOKEN=${HEARTH_METRICS_TOKEN:-${METRICS_TOKEN:-}}"
  # Each service on its own port, as it has always been reached: nothing outside the box addresses :8090.
  echo "HEARTH_SCOUT_PORT=$PORT_SCOUT"
  echo "HEARTH_REEL_PORT=$PORT_REEL"
  echo "HEARTH_SUBS_PORT=$PORT_SUBS"
  echo "HEARTH_REMUX_PORT=$PORT_REMUX"
  # hearth's own default (2) applies unless .env names one.
  if [ -n "${HEARTH_WORKER_THREADS:-}" ]; then echo "HEARTH_WORKER_THREADS=$HEARTH_WORKER_THREADS"; fi
  # Hearth remains the backend authority: when enabled it chooses direct managed HLS or the existing Remux path.
  # Edge has its own independent gate, so either switch can stop new managed playback during rollback.
  echo "HEARTH_MANAGED_PLAYBACK=${HEARTH_MANAGED_PLAYBACK:-0}"
  echo "SCOUT_CACHE_DIR=/cache/scout"
  scout_env | hearth_env SCOUT_
  reel_env | hearth_env REEL_
  subtitles_env | hearth_env SUBS_
  remux_env | hearth_env REMUX_
} | write den-hearth

# Optional Apple TV wake controller. Its credential is created by den-hearth-controller-setup and lives only in the
# backed-up /state bind; the env file contains no credential. Host networking lets Companion discovery and wake work.
write den-hearth-controller <<EOF
DEN_EDGE_URL=${HEARTH_CONTROLLER_EDGE_URL:-http://127.0.0.1:$PORT_EDGE}
DEN_CONTROLLER_STATE=/state
DEN_CONTROLLER_SOCKET=/run/den-controller/controller.sock
EOF

write den-atlas <<EOF
PORT=8080
EMBED_URL=${ATLAS_EMBED_URL:-http://den-embed:8080}
INDEX_QUERIES=${ATLAS_INDEX_QUERIES:-}
TITLE_SEARCH=${ATLAS_TITLE_SEARCH:-}
RECOMMEND_FIXTURES=${ATLAS_RECOMMEND_FIXTURES:-}
MOTN_KEY=${ATLAS_MOTN_KEY:-}
PLAYGROUND=${ATLAS_PLAYGROUND:-}
# TMDB's vote counts, scores and credits, asked through den-edge's proxy (one key, one cache). Atlas paces
# itself to its own daily ceiling, which den-edge's TMDB_DAILY_MAX below makes room for.
TMDB_PROXY=${ATLAS_TMDB_PROXY:-http://den-edge:8080/tmdb}
TMDB_DAILY_MAX=${ATLAS_TMDB_DAILY_MAX:-1500}
# "New on <service>" follows Movie of the Night's additions with JustWatch's new titles. Atlas asks JustWatch for
# nothing else, and its own default is off; this box keeps it on. Set the input empty to turn it off.
JUSTWATCH_NEW_ROWS=${ATLAS_JUSTWATCH_NEW_ROWS-1}
# Official classifications stay in atlas's private persistent cache. KAVI searches Finnish series; IMDA
# bulk-loads Singapore's openly licensed movie and episode-range records. KMRB remains available when an
# operator supplies its data.go.kr key and adds it to this list. Set the provider input empty to disable all.
MATURITY_PROVIDERS=${ATLAS_MATURITY_PROVIDERS-kavi,imda}
KMRB_SERVICE_KEY=${ATLAS_KMRB_SERVICE_KEY:-}
MATURITY_DAILY_MAX=${ATLAS_MATURITY_DAILY_MAX:-4000}
MATURITY_PACE_MS=${ATLAS_MATURITY_PACE_MS:-250}
METRICS_TOKEN=${ATLAS_METRICS_TOKEN:-${METRICS_TOKEN:-}}
LOG_REQUESTS=${LOG_REQUESTS:-1}
LOG_IDENTITY=${DEN_LOG_IDENTITY:-1}
EOF

# The public media capability exists only as a pair. Without either prerequisite, do not hand den-edge a dead
# socket path or public base: restarting the ordinary addon stack must not reactivate a deliberately disabled gate.
PUBLIC_MEDIA_BASE_DEFAULT=
PUBLIC_MEDIA_SOCKET_DEFAULT=
if [ -n "${DEN_PUBLIC_HOST:-}" ] && [ -n "${REMUX_METRICS_TOKEN:-${METRICS_TOKEN:-}}" ]; then
  PUBLIC_MEDIA_BASE_DEFAULT=https://$DEN_PUBLIC_HOST
  PUBLIC_MEDIA_SOCKET_DEFAULT=/run/den-public/listener.sock
fi

# The same den-remux on the home network over https, handed out with the public base: on home Wi-Fi the router does not
# loop a request for the public address back in, so a phone there can only play from this one. Needs both the name and
# the LAN address; without either, nothing is handed out and no listener is bound (provisioning checks the same pair).
LAN_MEDIA_BASE_DEFAULT=
if [ -n "${DEN_LAN_HOST:-}" ] && [ -n "${DEN_LAN:-}" ]; then
  LAN_MEDIA_BASE_DEFAULT=https://$DEN_LAN_HOST:8449
fi

# Extra origins den-edge's page policy lets media load from and connect to: the tailnet origin, the public media zone's
# https listener (the zone is DEN_PUBLIC_ZONE, else DEN_PUBLIC_HOST without its first label), and EDGE_CSP_MEDIA_ORIGINS
# for anything else (a CDN). Space-separated, first occurrence kept; empty when none is set.
CSP_MEDIA_ORIGINS_DEFAULT=
csp_origin() {
  case " $CSP_MEDIA_ORIGINS_DEFAULT " in
    *" $1 "*) ;;
    *) CSP_MEDIA_ORIGINS_DEFAULT="${CSP_MEDIA_ORIGINS_DEFAULT:+$CSP_MEDIA_ORIGINS_DEFAULT }$1" ;;
  esac
}
if [ -n "${DEN_TAILNET:-}" ]; then csp_origin "$DEN_TAILNET"; fi
if [ -n "$PUBLIC_MEDIA_BASE_DEFAULT" ]; then
  CSP_MEDIA_ZONE=${DEN_PUBLIC_ZONE:-${DEN_PUBLIC_HOST#*.}}
  if [ -n "$CSP_MEDIA_ZONE" ]; then csp_origin "https://*.$CSP_MEDIA_ZONE:8449"; fi
fi
for csp_extra in ${EDGE_CSP_MEDIA_ORIGINS:-}; do csp_origin "$csp_extra"; done

# den-edge's public names: d.<domain> serves the web app (behind Access), d-api.<domain> the device API
# (Access bypassed). ROUTES is every address for each service, served as GET /routes (den-spec routes-v1).
# ADDON_RELAY is what den-edge relays to the LAN for the web app, which keeps the Access token out of the browser.
# Its /subtitles entry is also how a guest's play reaches den-subtitles: den-edge swaps the grant's virtual
# subtitles install for the host's real one through this table, and without the entry every guest play that
# names subtitles is refused with a 400.
write den-edge <<EOF
PORT=8080
# Authoritative state and provider caches share this container namespace. Quadlet overlays the provider
# subdirectories from a separate persistent host tree, so den-edge needs no storage-format/path fork.
DATA_DIR=/data
WEB_ORIGINS=${EDGE_WEB_ORIGINS:-$(csv "${DEN_TAILNET:-}" "${DEN_PUBLIC:+https://den-tv.$DEN_PUBLIC}")}
TRUSTED_PROXIES=$EDGE_TRUSTED_PROXIES_EFFECTIVE
WEB_HOSTS=${EDGE_WEB_HOSTS:-${DEN_PUBLIC:+d.$DEN_PUBLIC}}
API_HOSTS=${EDGE_API_HOSTS:-${DEN_PUBLIC:+d-api.$DEN_PUBLIC}}
TV_WEB_HOSTS=${EDGE_TV_WEB_HOSTS:-${DEN_PUBLIC:+den-tv.$DEN_PUBLIC}}
TV_API_ORIGIN=${EDGE_TV_API_ORIGIN:-${DEN_PUBLIC:+https://d-api.$DEN_PUBLIC}}
TV_SERVICE_ORIGIN=${EDGE_TV_SERVICE_ORIGIN:-${DEN_PUBLIC:+https://d.$DEN_PUBLIC}}
# Real directory-backed profiles remain a separate, explicit rollout after the preview.
PROFILES_HOSTS=${EDGE_PROFILES_HOSTS:-}
# Synthetic Owner/Kids/Visitor UI only: no directory, migration, profile library, filtering or wire bump.
PROFILES_PREVIEW_HOSTS=${EDGE_PROFILES_PREVIEW_HOSTS:-}
# Emergency kill for the compound profile-key reset's exclusive-operation routes. This enables no profile UI and
# starts no reset by itself.
PROFILE_RESET_ENABLED=${EDGE_PROFILE_RESET_ENABLED:-0}
# The Apple TV's profiles gate in /config: empty leaves it out (the TV reads "unavailable"), 1 enables, and 0 is the
# rollback the TV honours.
PROFILES_TV=${EDGE_PROFILES_TV:-}
ROUTES=${EDGE_ROUTES:-$ROUTES_DEFAULT}
ROUTES_PUBLIC=${EDGE_ROUTES_PUBLIC-$ROUTES_PUBLIC_DEFAULT}
ADDON_RELAY=${EDGE_ADDON_RELAY:-$(csv "$(pair /scout "$LAN_SCOUT")" "$(pair /atlas "$LAN_ATLAS")" "$(pair /reel "$LAN_REEL")" "$(pair /subtitles "$LAN_SUBS")" "$(pair /remux "$REMUX_RELAY")" "$(pair /den "http://den-hearth:$PORT_HEARTH")" "$(pair /mcp "$MCP_RELAY")")}
NEW_LIBRARIES=${EDGE_NEW_LIBRARIES:-members}
# The combined Den addon and Hearth-owned playback coordinator. The relay is always present so the
# addon can be installed and probed; 0 conceals playback and guest-owned install routes until both sides are ready.
DEN_PLAYBACK_ENABLED=${EDGE_DEN_PLAYBACK_ENABLED:-0}
CSP_MEDIA_ORIGINS=$CSP_MEDIA_ORIGINS_DEFAULT
PUBLIC_MEDIA_BASE=${EDGE_PUBLIC_MEDIA_BASE:-$PUBLIC_MEDIA_BASE_DEFAULT}
LAN_MEDIA_BASE=${EDGE_LAN_MEDIA_BASE:-$LAN_MEDIA_BASE_DEFAULT}
PUBLIC_MEDIA_SOCKET=${EDGE_PUBLIC_MEDIA_SOCKET:-$PUBLIC_MEDIA_SOCKET_DEFAULT}
CAST_ORIGIN=${EDGE_CAST_ORIGIN:-${DEN_PUBLIC:+https://cast.$DEN_PUBLIC}}
# The Cast receiver the Cast page launches: Den's own (receiver.html on CAST_ORIGIN, app 5718B443) when set, Google's
# Default Media Receiver when empty (the default, and the off switch).
CAST_APP_ID=${EDGE_CAST_APP_ID:-}
# What den-edge sends den-remux to play and end a guest's sessions (the same value den-remux takes as EDGE_SECRET
# below). Empty turns guest playback off: den-edge refuses a guest's remux calls rather than attribute them to the host.
REMUX_EDGE_SECRET=${GRANT_EDGE_SECRET:-}
# A personal build's diagnosis log from away from home (den-edge POST /device-log on the device API name): handed to
# den-log-collector with the collector's own token. Empty token turns the route off.
DEVICE_LOG_UPSTREAM=${EDGE_DEVICE_LOG_UPSTREAM:-${DEVICE_LOG_TOKEN:+$(lan 8787)/log}}
DEVICE_LOG_TOKEN=${DEVICE_LOG_TOKEN:-}
# Detected intro and credits: den-edge asks den-remux for /segments when SkipDB has none, and starts a scan
# for a title it has not seen. The same value den-remux takes below. Empty turns the fallback off.
SEGMENTS_KEY=${SEGMENTS_KEY:-}
# The key den-edge lends to a device that brings none of its own, under /tmdb: a visitor on the public name, and a
# household that never set one. The same household key the addons use unless it is given its own. Answers are
# cached on disk and keyed by the question alone, so one copy serves every device that asks it.
# TMDB_DAILY_MAX is the ceiling on questions that actually reach TMDB in a day — a cache hit is never charged —
# and it is the kill switch if this route is ever found and mined. Empty for no ceiling. The default is the
# 5,000 devices and guests use plus atlas's own 1,500 (its TMDB_DAILY_MAX above) and up to 2,000 for the lists
# behind atlas's catalog rows, which it spends through here.
TMDB_KEY=${EDGE_TMDB_KEY:-${TMDB_KEY:-}}
TMDB_DAILY_MAX=${EDGE_TMDB_DAILY_MAX:-8500}
# The same kind of kill switch for trailer video streamed to GUESTS through the relay: bytes a day, checked when a
# trailer starts, so reaching it never cuts one that is playing — later guests get YouTube's embed instead. Paired
# devices are not counted. 10 GiB is roughly 70–100 trailers at 1080p. Set it empty for no ceiling, which is why the
# expansion below has no colon: an empty value must not fall back to the default.
MEDIA_DAILY_MAX_BYTES=${EDGE_MEDIA_DAILY_MAX_BYTES-10737418240}
# doesthedogdie's content warnings, under /warnings: each title is looked up once and kept for every browser. This
# key is spent only when a library member opens a title nobody has yet; a visitor sees what is already kept. Empty
# leaves lookups to members who set their own key.
DOESTHEDOGDIE_KEY=${EDGE_DOESTHEDOGDIE_KEY:-}
# OMDb's ratings, under /ratings, kept for every device the same way. A free OMDb key gets 1,000 questions a day, so
# OMDB_DAILY_MAX stops the household key a little short of that. Set it empty for no ceiling of ours, which is why the
# expansion below has no colon.
OMDB_KEY=${EDGE_OMDB_KEY:-}
OMDB_DAILY_MAX=${EDGE_OMDB_DAILY_MAX-900}
# SIMKL's public client id, served as part of GET /config so the web app can offer its sign-in. SIMKL's PIN
# flow runs in the browser and needs only this; the secret never leaves the TV. Empty hides the sign-in.
SIMKL_CLIENT_ID=${EDGE_SIMKL_CLIENT_ID:-}
# The MCP connector's authorization server (above). The signing key is a secret; its public half is printed on
# den-edge's startup line, as "oauth=on(issuer ... key ...)", and is what MCP_TOKEN_PUBLIC_KEYS holds.
OAUTH_ISSUER=${EDGE_OAUTH_ISSUER:-$OAUTH_ISSUER_DEFAULT}
OAUTH_SIGNING_KEY=${EDGE_OAUTH_SIGNING_KEY:-}
OAUTH_RESOURCE=$OAUTH_RESOURCE_RENDERED
# Empty: the consent page is on the issuer's own origin.
OAUTH_CONSENT_ORIGIN=${EDGE_OAUTH_CONSENT_ORIGIN:-}
# den-mcp's public X-Wing key: a write connection's tokens carry the grant key sealed to it. Empty: the
# consent page never offers "Allow changes to my library".
MCP_WRITE_PUBLIC_KEY=${MCP_WRITE_PUBLIC_KEY:-}
METRICS_TOKEN=${EDGE_METRICS_TOKEN:-${METRICS_TOKEN:-}}
LOG_REQUESTS=${LOG_REQUESTS:-1}
LOG_IDENTITY=${DEN_LOG_IDENTITY:-1}
EOF

# den-mcp takes den-edge's tokens, checked with its public key alone, and asks den-atlas by name on den.network. Its
# links to titles point at the web app. Without MCP_TOKEN_PUBLIC_KEYS it refuses every call and says so in /health.
write den-mcp <<EOF
PORT=8080
ATLAS_URL=${MCP_ATLAS_URL:-http://den-atlas:8080}
PUBLIC_ORIGIN=$MCP_ORIGIN
WEB_ORIGIN=${MCP_WEB_ORIGIN:-$D_WEB_PAGE}
TOKEN_ISSUER=${EDGE_OAUTH_ISSUER:-$MCP_ORIGIN}
TOKEN_PUBLIC_KEYS=${MCP_TOKEN_PUBLIC_KEYS:-}
RATE_PER_MINUTE=${MCP_RATE_PER_MINUTE:-120}
RATE_BURST=${MCP_RATE_BURST:-30}
METRICS_TOKEN=${MCP_METRICS_TOKEN:-${METRICS_TOKEN:-}}
# Library writes: den-mcp's X-Wing secret opens the grant key in a write token; requests are sealed and
# queued at den-edge by name on den.network. Empty: no write tools.
MCP_WRITE_KEY=${MCP_WRITE_KEY:-}
EDGE_URL=${MCP_EDGE_URL:-http://den-edge:8080}
LOG_REQUESTS=${LOG_REQUESTS:-1}
LOG_IDENTITY=${DEN_LOG_IDENTITY:-1}
EOF
# den-mcp runs only with the connector on: a public origin to serve and den-edge's key to check tokens with. Off, its
# unit is skipped (ConditionPathExists on this file) and den-update leaves it alone, so an unconfigured box neither
# crash-loops den-mcp (it will not start without an origin) nor fails its nightly update on a degraded probe.
if [ -n "$MCP_ORIGIN" ] && [ -n "${MCP_TOKEN_PUBLIC_KEYS:-}" ]; then
  : > "$OUT_DIR/den-mcp.enabled"
else
  rm -f "$OUT_DIR/den-mcp.enabled"
fi

# Host services rather than containers. The firewall helper reads the metrics token but no addon keys; the proxy and
# the DNS updater are told only the public host. The Cloudflare token is in /etc/den/cloudflare-dns.env, by hand.
write den-public-listener <<EOF
METRICS_TOKEN=${REMUX_METRICS_TOKEN:-${METRICS_TOKEN:-}}
REEL_DIRECT_ENABLED=$([ -n "${REEL_PLAY_SECRET:-}" ] && printf 1 || printf 0)
DEN_LAN=${DEN_LAN:-}
DEN_LAN_CIDR=${DEN_LAN_CIDR:-}
EOF

# Caddy no longer reads this: the site is `:443` with an explicit certificate. It stays as provisioning's sentinel
# that the public listener is configured.
write den-public-proxy <<EOF
PUBLIC_MEDIA_HOST=${DEN_PUBLIC_HOST:-}
EOF

write den-public-host <<EOF
DEN_PUBLIC_HOST=${DEN_PUBLIC_HOST:-}
DEN_PUBLIC_ZONE=${DEN_PUBLIC_ZONE:-}
PUBLIC_IP_PROBES=${PUBLIC_IP_PROBES:-}
DEN_LAN_HOST=${DEN_LAN_HOST:-}
DEN_LAN=${DEN_LAN:-}
EOF

# The address the home-network listener binds (Caddyfile.lan): the LAN address alone, never all interfaces.
write den-lan-proxy <<EOF
DEN_LAN=${DEN_LAN:-}
EOF

write den-embed <<EOF
PORT=8080
IDLE_UNLOAD_SECS=${EMBED_IDLE_UNLOAD_SECS:-600}
METRICS_TOKEN=${EMBED_METRICS_TOKEN:-${METRICS_TOKEN:-}}
LOG_REQUESTS=${LOG_REQUESTS:-1}
LOG_IDENTITY=${DEN_LOG_IDENTITY:-1}
# den-embed defaults to 512 and clamps at 1024. At 512 a corpus document loses half its total plot prose
# (64% of titles truncate), which is why den-dataset/docs/OPERATE.md says to set this permanently. It makes
# no difference to a query or to a short document, so raising it changes nothing already embedded.
MAX_TOKENS=${EMBED_MAX_TOKENS:-1024}
EOF

# Not a container: atlas-dataset-sync.service reads this. The public key den-dataset signs its releases with;
# empty = releases are not verified. Only the public half ever lives on the box.
write atlas-dataset-sync <<EOF
DATASET_SIGNING_KEY=${DATASET_SIGNING_KEY:-}
EOF

# Not a container: den-restic.service reads this (provision-podman.sh). Empty repository = no backup.
write den-restic <<EOF
RESTIC_REPOSITORY=${RESTIC_REPOSITORY:-}
RESTIC_PASSWORD=${RESTIC_PASSWORD:-}
AWS_ACCESS_KEY_ID=${RESTIC_AWS_ACCESS_KEY_ID:-}
AWS_SECRET_ACCESS_KEY=${RESTIC_AWS_SECRET_ACCESS_KEY:-}
EOF

# Host-only, change-only monitoring. The metrics tokens never reach a client; ntfy is optional and an empty URL
# keeps journald as the only delivery channel.
write den-watchdog <<EOF
DEN_WATCHDOG_HEARTH_METRICS_TOKEN=${HEARTH_METRICS_TOKEN:-${METRICS_TOKEN:-}}
DEN_WATCHDOG_ATLAS_METRICS_TOKEN=${ATLAS_METRICS_TOKEN:-${METRICS_TOKEN:-}}
DEN_WATCHDOG_NTFY_URL=${DEN_WATCHDOG_NTFY_URL:-}
DEN_WATCHDOG_NTFY_TOKEN=${DEN_WATCHDOG_NTFY_TOKEN:-}
DEN_WATCHDOG_ERROR_BURST=${DEN_WATCHDOG_ERROR_BURST:-5}
DEN_WATCHDOG_METRIC_BURST=${DEN_WATCHDOG_METRIC_BURST:-5}
EOF

# Not a container: den-log-collector.service reads this. Empty = the collector takes any LAN POST.
write den-log-collector <<EOF
LOG_TOKEN=${DEVICE_LOG_TOKEN:-}
EOF

# --- The containers' secrets, out of their env files ----------------------------------------------------------------
# A container's env file becomes its Config.Env, which `podman inspect` prints whole: a key in it is printed by anything
# that inspects the container. So each non-empty key whose name says it is a secret moves into a podman secret,
# <unit>_<NAME>, and a Quadlet drop-in hands it back to the container as the same environment variable. The service
# reads exactly what it did; inspect shows the secret's name only. Public halves (*_PUBLIC_KEY, *_PUBLIC_KEYS) stay in
# the file. den-update gives its probe container the same secrets (probe_image). The host services' env files are not
# containers and are left as they are. DEN_SECRETS=off keeps every key in the env file (the tests). SECRET_NAME and
# PUBLIC_NAME are defined at the top, beside the placeholder check.
QUADLET_DIR=${DEN_QUADLET_DIR:-/etc/containers/systemd}
PODMAN=${DEN_PODMAN:-podman}
SYSTEMCTL=${DEN_SYSTEMCTL:-systemctl}
# The drop-in is world-readable (0644, like every Quadlet file), so its digest of the values is keyed: a reader without
# this root-only random key cannot test a guessed value against it. The key is made once and kept; losing it only
# changes every digest, so each sealed unit restarts once on the next provision.
DIGEST_KEY=${DEN_SECRET_DIGEST_KEY:-/var/lib/den/secrets-digest.key}
secrets_changed=0
sha256() { if command -v sha256sum >/dev/null 2>&1; then sha256sum | cut -d' ' -f1; else shasum -a 256 | cut -d' ' -f1; fi; }
ensure_digest_key() {
  [ -s "$DIGEST_KEY" ] && return 0
  mkdir -p "${DIGEST_KEY%/*}"
  (umask 077; head -c 32 /dev/urandom >"$DIGEST_KEY.tmp")
  mv "$DIGEST_KEY.tmp" "$DIGEST_KEY"
}
seal_secrets() {
  local unit=$1 f="$OUT_DIR/$1.env" dropin="$QUADLET_DIR/$1.container.d/40-secrets.conf"
  local line name value sealed=" " values="" existing kept lines dropin_new
  [ -f "$f" ] || return 0
  kept=$(mktemp) lines=$(mktemp) dropin_new=$(mktemp)
  while IFS= read -r line || [ -n "$line" ]; do
    name=${line%%=*} value=${line#*=}
    if [[ $line == [A-Z]*=* && $name =~ $SECRET_NAME && ! $name =~ $PUBLIC_NAME && -n $value ]]; then
      printf '%s' "$value" | "$PODMAN" secret create --replace "${unit}_$name" - >/dev/null
      echo "Secret=${unit}_$name,type=env,target=$name" >>"$lines"
      sealed+="${unit}_$name "
      values+="$name=$value"$'\n'
    else
      printf '%s\n' "$line"
    fi
  done <"$f" >"$kept"
  cat "$kept" >"$f"
  # Provisioning restarts a unit when a file it is handed changes (unit-stamp.sh), and a secret's value is in none of
  # them now: this keyed digest of the values puts a changed one in the drop-in, so the unit still restarts onto it.
  {
    echo "# Written by render-env.sh from .env. Do not edit: the next render overwrites it."
    echo "# Values: $({ cat "$DIGEST_KEY"; printf '%s' "$values"; } | sha256)"
    echo "[Container]"
    cat "$lines"
  } >"$dropin_new"
  rm -f "$kept" "$lines"
  # A key emptied or dropped from .env takes its secret with it.
  for existing in $("$PODMAN" secret ls --format '{{.Name}}'); do
    case $existing in
      "${unit}"_*) [[ $sealed == *" $existing "* ]] || "$PODMAN" secret rm "$existing" >/dev/null ;;
    esac
  done
  install -d "${dropin%/*}"
  if cmp -s "$dropin_new" "$dropin"; then
    rm -f "$dropin_new"
  else
    mv "$dropin_new" "$dropin"
    chmod 0644 "$dropin"
    secrets_changed=1
  fi
}
if [ "${DEN_SECRETS:-on}" != off ]; then
  ensure_digest_key
  for unit in den-edge den-hearth den-hearth-controller den-atlas den-mcp den-embed; do seal_secrets "$unit"; done
  # Quadlet reads a drop-in only when it regenerates the unit: without this a restart would start the container from
  # the env file alone, its secrets already gone from it.
  if [ "$secrets_changed" = 1 ]; then "$SYSTEMCTL" daemon-reload; fi
fi

echo "rendered per-service env files -> $OUT_DIR/"
