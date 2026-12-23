#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
TMP_ROOT=$(mktemp -d)
trap 'rm -rf "$TMP_ROOT"' EXIT

render() {
  local fixture=$1 output=$2
  DEN_SECRETS=off DEN_ENV_DIR="$output" "$SCRIPT_DIR/render-env.sh" "$fixture"
}

cat >"$TMP_ROOT/bare.env" <<'EOF'
DEN_PROXY=192.0.2.20
EOF
render "$TMP_ROOT/bare.env" "$TMP_ROOT/bare-out"
grep -qx 'TRUSTED_PROXIES=192.0.2.20' "$TMP_ROOT/bare-out/den-edge.env"
grep -qx 'PROFILES_HOSTS=' "$TMP_ROOT/bare-out/den-edge.env"
grep -qx 'PROFILES_PREVIEW_HOSTS=' "$TMP_ROOT/bare-out/den-edge.env"
grep -qx 'PROFILE_RESET_ENABLED=0' "$TMP_ROOT/bare-out/den-edge.env"
grep -qx 'PROFILES_TV=' "$TMP_ROOT/bare-out/den-edge.env"
grep -qx 'TV_WEB_HOSTS=' "$TMP_ROOT/bare-out/den-edge.env"
grep -qx 'TV_API_ORIGIN=' "$TMP_ROOT/bare-out/den-edge.env"
grep -qx 'TV_SERVICE_ORIGIN=' "$TMP_ROOT/bare-out/den-edge.env"
grep -qx 'DEN_PLAYBACK_ENABLED=0' "$TMP_ROOT/bare-out/den-edge.env"
grep -Fq '/den=http://den-hearth:8090' "$TMP_ROOT/bare-out/den-edge.env"
grep -qx 'HEARTH_MANAGED_PLAYBACK=0' "$TMP_ROOT/bare-out/den-hearth.env"
! grep -Rq '^HEARTH_LEGACY_MIGRATION=' "$TMP_ROOT/bare-out"
grep -qx 'REMUX_MAX_SESSIONS=4' "$TMP_ROOT/bare-out/den-hearth.env"
grep -qx 'REMUX_MAX_ACTIVE_REMUXES=4' "$TMP_ROOT/bare-out/den-hearth.env"
grep -qx 'REMUX_PRODUCER_IDLE_SECS=10' "$TMP_ROOT/bare-out/den-hearth.env"
grep -qx 'REMUX_UPLINK_MBPS=30' "$TMP_ROOT/bare-out/den-hearth.env"
grep -qx 'MATURITY_PROVIDERS=kavi,imda' "$TMP_ROOT/bare-out/den-atlas.env"
grep -qx 'KMRB_SERVICE_KEY=' "$TMP_ROOT/bare-out/den-atlas.env"
grep -qx 'MATURITY_DAILY_MAX=4000' "$TMP_ROOT/bare-out/den-atlas.env"
grep -qx 'MATURITY_PACE_MS=250' "$TMP_ROOT/bare-out/den-atlas.env"
# This box keeps JustWatch's New rows on (atlas's own default is off), and den-edge's TMDB ceiling makes room for the
# lists behind atlas's rows.
grep -qx 'JUSTWATCH_NEW_ROWS=1' "$TMP_ROOT/bare-out/den-atlas.env"
grep -qx 'TMDB_DAILY_MAX=8500' "$TMP_ROOT/bare-out/den-edge.env"
# The four units den-hearth replaced have no env file rendered any more.
for gone in den-scout den-reel den-subtitles den-remux; do test ! -e "$TMP_ROOT/bare-out/$gone.env"; done

# Managed playback has two independent, default-off gates. The shared deploy input maps Edge's prefixed setting to
# the runtime name while Hearth keeps its own name, and neither setting leaks to another service's environment.
cat >"$TMP_ROOT/playback-on.env" <<'EOF'
EDGE_DEN_PLAYBACK_ENABLED=1
HEARTH_MANAGED_PLAYBACK=1
HEARTH_LEGACY_MIGRATION=1
EOF
render "$TMP_ROOT/playback-on.env" "$TMP_ROOT/playback-on-out"
grep -qx 'DEN_PLAYBACK_ENABLED=1' "$TMP_ROOT/playback-on-out/den-edge.env"
grep -qx 'HEARTH_MANAGED_PLAYBACK=1' "$TMP_ROOT/playback-on-out/den-hearth.env"
# Retired input is ignored even in an existing deployment's .env.
! grep -Rq '^HEARTH_LEGACY_MIGRATION=' "$TMP_ROOT/playback-on-out"
test "$(grep -RFl 'DEN_PLAYBACK_ENABLED=1' "$TMP_ROOT/playback-on-out" | wc -l | tr -d ' ')" = 1
test "$(grep -RFl 'HEARTH_MANAGED_PLAYBACK=1' "$TMP_ROOT/playback-on-out" | wc -l | tr -d ' ')" = 1

# den-edge's extra page-policy origins come from the tailnet origin, the public media zone and EDGE_CSP_MEDIA_ORIGINS,
# each only when set, without repeats.
grep -qx 'CSP_MEDIA_ORIGINS=' "$TMP_ROOT/bare-out/den-edge.env"

cat >"$TMP_ROOT/csp-tailnet.env" <<'EOF'
DEN_TAILNET=https://box.tail0000.ts.net:8443
EOF
render "$TMP_ROOT/csp-tailnet.env" "$TMP_ROOT/csp-tailnet-out"
grep -qx 'CSP_MEDIA_ORIGINS=https://box.tail0000.ts.net:8443' "$TMP_ROOT/csp-tailnet-out/den-edge.env"

cat >"$TMP_ROOT/csp-zone.env" <<'EOF'
DEN_PUBLIC_HOST=abc123.media.example
METRICS_TOKEN=metrics
EOF
render "$TMP_ROOT/csp-zone.env" "$TMP_ROOT/csp-zone-out"
grep -qx 'CSP_MEDIA_ORIGINS=https://\*.media.example:8449' "$TMP_ROOT/csp-zone-out/den-edge.env"

cat >"$TMP_ROOT/csp-all.env" <<'EOF'
DEN_TAILNET=https://box.tail0000.ts.net:8443
DEN_PUBLIC_HOST=abc123.media.example
METRICS_TOKEN=metrics
EDGE_CSP_MEDIA_ORIGINS="https://*.cdn.example https://box.tail0000.ts.net:8443 https://*.media.example:8449"
EOF
render "$TMP_ROOT/csp-all.env" "$TMP_ROOT/csp-all-out"
grep -qx 'CSP_MEDIA_ORIGINS=https://box.tail0000.ts.net:8443 https://\*.media.example:8449 https://\*.cdn.example' "$TMP_ROOT/csp-all-out/den-edge.env"

cat >"$TMP_ROOT/split.env" <<'EOF'
DEN_PROXY=192.0.2.20
EDGE_TRUSTED_PROXIES=192.0.2.20,cf:192.0.2.21
REMUX_MAX_SESSIONS=12
REMUX_MAX_ACTIVE_REMUXES=3
REMUX_PRODUCER_IDLE_SECS=15
SEGMENTS_KEY=shared-segments-secret
EDGE_CAST_APP_ID=5718B443
ATLAS_MATURITY_PROVIDERS=
ATLAS_KMRB_SERVICE_KEY=kmrb-only-secret
ATLAS_MATURITY_DAILY_MAX=1200
ATLAS_MATURITY_PACE_MS=500
ATLAS_JUSTWATCH_NEW_ROWS=
EOF
render "$TMP_ROOT/split.env" "$TMP_ROOT/split-out"
grep -qx 'SEGMENTS_KEY=shared-segments-secret' "$TMP_ROOT/split-out/den-edge.env"
grep -qx 'REMUX_SEGMENTS_KEY=shared-segments-secret' "$TMP_ROOT/split-out/den-hearth.env"
# Segment reads need den-edge's read credential unless .env reopens them.
grep -qx 'REMUX_SEGMENTS_READ_REQUIRE_AUTH=1' "$TMP_ROOT/split-out/den-hearth.env"
grep -qx 'SEGMENTS_KEY=' "$TMP_ROOT/bare-out/den-edge.env"
# Den's own Cast receiver only when named; unset is Google's Default Media Receiver.
grep -qx 'CAST_APP_ID=5718B443' "$TMP_ROOT/split-out/den-edge.env"
grep -qx 'CAST_APP_ID=' "$TMP_ROOT/bare-out/den-edge.env"
grep -qx 'TRUSTED_PROXIES=192.0.2.20,cf:192.0.2.21' "$TMP_ROOT/split-out/den-edge.env"
grep -qx 'REMUX_MAX_SESSIONS=12' "$TMP_ROOT/split-out/den-hearth.env"
grep -qx 'REMUX_MAX_ACTIVE_REMUXES=3' "$TMP_ROOT/split-out/den-hearth.env"
grep -qx 'REMUX_PRODUCER_IDLE_SECS=15' "$TMP_ROOT/split-out/den-hearth.env"
grep -qx 'MATURITY_PROVIDERS=' "$TMP_ROOT/split-out/den-atlas.env"
grep -qx 'KMRB_SERVICE_KEY=kmrb-only-secret' "$TMP_ROOT/split-out/den-atlas.env"
! grep -R -q 'kmrb-only-secret' "$TMP_ROOT/split-out/den-edge.env" "$TMP_ROOT/split-out/den-hearth.env"
grep -qx 'MATURITY_DAILY_MAX=1200' "$TMP_ROOT/split-out/den-atlas.env"
grep -qx 'MATURITY_PACE_MS=500' "$TMP_ROOT/split-out/den-atlas.env"
# An empty input turns JustWatch off, and only atlas is told about it.
grep -qx 'JUSTWATCH_NEW_ROWS=' "$TMP_ROOT/split-out/den-atlas.env"
! grep -R -q 'JUSTWATCH_NEW_ROWS' "$TMP_ROOT/bare-out/den-edge.env" "$TMP_ROOT/bare-out/den-hearth.env"

# The profiles canary is default-off and belongs only to den-edge. Enabling its render input must preserve
# the exact comma-separated value, leak neither it nor another service's secret across env boundaries, and
# leave every unrelated service file plus every other den-edge setting byte-for-byte unchanged.
cat >"$TMP_ROOT/profiles-off.env" <<'EOF'
DEN_PROXY=192.0.2.20
SCOUT_CONFIG_KEY=scout-only-secret
EOF
cat >"$TMP_ROOT/profiles-on.env" <<'EOF'
DEN_PROXY=192.0.2.20
SCOUT_CONFIG_KEY=scout-only-secret
EDGE_PROFILES_HOSTS=profiles-canary.example,profiles-preview.example
EDGE_PROFILES_PREVIEW_HOSTS=ui-preview.example
EOF
cat >"$TMP_ROOT/profile-reset-on.env" <<'EOF'
DEN_PROXY=192.0.2.20
SCOUT_CONFIG_KEY=scout-only-secret
EDGE_PROFILE_RESET_ENABLED=1
EDGE_PROFILES_TV=1
EOF
render "$TMP_ROOT/profiles-off.env" "$TMP_ROOT/profiles-off-out"
render "$TMP_ROOT/profiles-on.env" "$TMP_ROOT/profiles-on-out"
render "$TMP_ROOT/profile-reset-on.env" "$TMP_ROOT/profile-reset-on-out"
grep -qx 'PROFILES_HOSTS=' "$TMP_ROOT/profiles-off-out/den-edge.env"
grep -qx 'PROFILES_PREVIEW_HOSTS=' "$TMP_ROOT/profiles-off-out/den-edge.env"
grep -qx 'PROFILE_RESET_ENABLED=0' "$TMP_ROOT/profiles-off-out/den-edge.env"
grep -qx 'PROFILES_TV=' "$TMP_ROOT/profiles-off-out/den-edge.env"
grep -qx 'PROFILES_HOSTS=profiles-canary.example,profiles-preview.example' \
  "$TMP_ROOT/profiles-on-out/den-edge.env"
grep -qx 'PROFILES_PREVIEW_HOSTS=ui-preview.example' "$TMP_ROOT/profiles-on-out/den-edge.env"
grep -qx 'PROFILE_RESET_ENABLED=0' "$TMP_ROOT/profiles-on-out/den-edge.env"
grep -qx 'PROFILES_HOSTS=' "$TMP_ROOT/profile-reset-on-out/den-edge.env"
grep -qx 'PROFILES_PREVIEW_HOSTS=' "$TMP_ROOT/profile-reset-on-out/den-edge.env"
grep -qx 'PROFILE_RESET_ENABLED=1' "$TMP_ROOT/profile-reset-on-out/den-edge.env"
grep -qx 'PROFILES_TV=1' "$TMP_ROOT/profile-reset-on-out/den-edge.env"
test "$(grep -RFl 'profiles-canary.example,profiles-preview.example' "$TMP_ROOT/profiles-on-out" | wc -l | tr -d ' ')" = 1
test "$(grep -RFl 'ui-preview.example' "$TMP_ROOT/profiles-on-out" | wc -l | tr -d ' ')" = 1
grep -Fq 'SCOUT_CONFIG_KEY=scout-only-secret' "$TMP_ROOT/profiles-on-out/den-hearth.env"
if grep -Fq 'scout-only-secret' "$TMP_ROOT/profiles-on-out/den-edge.env"; then
  echo "scout secret leaked into den-edge.env" >&2
  exit 1
fi
for rendered in "$TMP_ROOT/profiles-off-out"/*; do
  name=${rendered##*/}
  [ "$name" = den-edge.env ] && continue
  cmp "$rendered" "$TMP_ROOT/profiles-on-out/$name"
  cmp "$rendered" "$TMP_ROOT/profile-reset-on-out/$name"
done
sed -e '/^PROFILES_HOSTS=/d' -e '/^PROFILES_PREVIEW_HOSTS=/d' \
  -e '/^PROFILE_RESET_ENABLED=/d' -e '/^PROFILES_TV=/d' \
  "$TMP_ROOT/profiles-off-out/den-edge.env" >"$TMP_ROOT/profiles-off-edge"
sed -e '/^PROFILES_HOSTS=/d' -e '/^PROFILES_PREVIEW_HOSTS=/d' \
  -e '/^PROFILE_RESET_ENABLED=/d' -e '/^PROFILES_TV=/d' \
  "$TMP_ROOT/profiles-on-out/den-edge.env" >"$TMP_ROOT/profiles-on-edge"
cmp "$TMP_ROOT/profiles-off-edge" "$TMP_ROOT/profiles-on-edge"
sed -e '/^PROFILES_HOSTS=/d' -e '/^PROFILES_PREVIEW_HOSTS=/d' \
  -e '/^PROFILE_RESET_ENABLED=/d' -e '/^PROFILES_TV=/d' \
  "$TMP_ROOT/profile-reset-on-out/den-edge.env" >"$TMP_ROOT/profile-reset-on-edge"
cmp "$TMP_ROOT/profiles-off-edge" "$TMP_ROOT/profile-reset-on-edge"

cat >"$TMP_ROOT/ambiguous.env" <<'EOF'
EDGE_TRUSTED_PROXIES=192.0.2.20,cf:192.0.2.20
EOF
if render "$TMP_ROOT/ambiguous.env" "$TMP_ROOT/ambiguous-out" \
  >"$TMP_ROOT/ambiguous.stdout" 2>"$TMP_ROOT/ambiguous.stderr"; then
  echo "expected ambiguous proxy authority to fail" >&2
  exit 1
fi
grep -q 'cannot be both bare and cf:' "$TMP_ROOT/ambiguous.stderr"
test ! -e "$TMP_ROOT/ambiguous-out/den-edge.env"

# den-hearth runs Scout, Reel, Subtitles and Remux in one process and reads their settings under
# SCOUT_/REEL_/SUBS_/REMUX_.
cat >"$TMP_ROOT/hearth.env" <<'EOF'
DEN_LAN=192.0.2.10
DEN_PROXY=192.0.2.20
DEN_PUBLIC=example.test
SCOUT_CONFIG_KEY=scout-only-secret
SCOUT_CONFIG_KEYS_PREV=scout-prev-key
SCOUT_REVOKED_INSTALLS=aa,bb
SCOUT_CONFIG_EPOCH=3
REEL_CONFIG_KEY=reel-key
TMDB_KEY=tmdb-key
SUBS_CONFIG_KEY=subs-key
REMUX_SCOUT_KEY=remux-scout-key
REMUX_URL_KEY=remux-url-key
REMUX_MAX_SESSIONS=7
GRANT_EDGE_SECRET=grant-secret
METRICS_TOKEN=shared-metrics
EOF
render "$TMP_ROOT/hearth.env" "$TMP_ROOT/hearth-out"
H="$TMP_ROOT/hearth-out/den-hearth.env"
test -s "$H"
# The public listener is told the box address, which it widens to the home LAN it admits ahead of the grants.
grep -qx 'DEN_LAN=192.0.2.10' "$TMP_ROOT/hearth-out/den-public-listener.env"
grep -qx 'DEN_LAN_CIDR=' "$TMP_ROOT/hearth-out/den-public-listener.env"
grep -q '^ROUTES=.*;den=http://192\.0\.2\.10:8090/den .*https://d\.example\.test/den$' \
  "$TMP_ROOT/hearth-out/den-edge.env"
grep -q '^ROUTES_PUBLIC=.*;den=https://d\.example\.test/den$' "$TMP_ROOT/hearth-out/den-edge.env"
grep -qx 'WEB_ORIGINS=https://den-tv.example.test' "$TMP_ROOT/hearth-out/den-edge.env"
grep -qx 'TV_WEB_HOSTS=den-tv.example.test' "$TMP_ROOT/hearth-out/den-edge.env"
grep -qx 'TV_API_ORIGIN=https://d-api.example.test' "$TMP_ROOT/hearth-out/den-edge.env"
grep -qx 'TV_SERVICE_ORIGIN=https://d.example.test' "$TMP_ROOT/hearth-out/den-edge.env"
# Each setting arrives under its service's prefix; a Remux name that already starts REMUX_ keeps it.
grep -qx 'REEL_CONFIG_KEY=reel-key' "$H"
grep -qx 'REEL_TMDB_KEY=tmdb-key' "$H"
# tmdb: ids are looked up through den-edge's shared TMDB cache, by name on den.network.
grep -qx 'REEL_EDGE_URL=http://den-edge:8080' "$H"
# Reel serves trailers to requests that name no install unless REEL_ANONYMOUS turns it off.
grep -qx 'REEL_ANONYMOUS=on' "$H"
grep -qx 'SUBS_CONFIG_KEY=subs-key' "$H"
grep -qx 'REMUX_EDGE_SECRET=grant-secret' "$H"
grep -qx 'REMUX_MAX_SESSIONS=7' "$H"
grep -qx 'REMUX_SCOUT_KEY=remux-scout-key' "$H"
grep -qx 'REMUX_URL_KEY=remux-url-key' "$H"
grep -qx 'REEL_METRICS_TOKEN=shared-metrics' "$H"
grep -qx 'SUBS_METRICS_TOKEN=shared-metrics' "$H"
grep -qx 'REMUX_METRICS_TOKEN=shared-metrics' "$H"
grep -qx 'HEARTH_METRICS_TOKEN=shared-metrics' "$H"
! grep -q '^REMUX_REMUX_' "$H"
# Scout's settings arrive under SCOUT_, the keys unchanged: they decide whether installed links and play tickets stay
# valid. The Go-only GOMEMLIMIT is gone.
grep -qx 'SCOUT_CONFIG_KEY=scout-only-secret' "$H"
grep -qx 'SCOUT_CONFIG_KEYS_PREV=scout-prev-key' "$H"
grep -qx 'SCOUT_REVOKED_INSTALLS=aa,bb' "$H"
grep -qx 'SCOUT_CONFIG_EPOCH=3' "$H"
grep -qx 'SCOUT_REMUX_KEY=remux-scout-key' "$H"
grep -qx 'SCOUT_METRICS_TOKEN=shared-metrics' "$H"
if grep -q 'GOMEMLIMIT' "$H"; then echo "GOMEMLIMIT reached den-hearth.env" >&2; exit 1; fi
grep -qx 'SCOUT_CACHE_DIR=/cache/scout' "$H"
# Scout knows no indexer itself and ships no default indexers; only SCOUT_PUBLIC_BASE_URL is emitted unless named.
grep -qx 'SCOUT_INDEXERS=' "$H"
grep -qx 'SCOUT_DEFAULT_INDEXERS=' "$H"
grep -qx 'SCOUT_DEFAULT_SOURCES=' "$H"
test "$(grep -c '^SCOUT_[A-Z0-9_]*_URL=' "$H")" = 1 # only SCOUT_PUBLIC_BASE_URL
# Each service builds its absolute URLs from its own public base URL (installed links stay valid).
grep -qx 'REEL_PUBLIC_BASE_URL=http://192.0.2.10:8092' "$H"
grep -qx 'SUBS_PUBLIC_BASE_URL=https://d-subs.example.test' "$H"
grep -qx 'SCOUT_PUBLIC_BASE_URL=https://d-play.example.test' "$H"
# hearth takes over the four ports; :8090 is only the prefixed listener, with its own origin.
grep -qx 'HEARTH_SCOUT_PORT=8080' "$H"
grep -qx 'HEARTH_REEL_PORT=8092' "$H"
grep -qx 'HEARTH_SUBS_PORT=8093' "$H"
grep -qx 'HEARTH_REMUX_PORT=8095' "$H"
test "$(grep -c '^PORT=' "$H")" = 1
grep -qx 'PORT=8090' "$H"
grep -qx 'HEARTH_PUBLIC_BASE_URL=https://d.example.test' "$H"
grep -qx 'REMUX_SCOUT_ORIGINS=http://192.0.2.10:8080,https://d-scout.example.test,http://192.0.2.10:8090,https://d.example.test,http://den-hearth:8090' "$H"
grep -qx 'REMUX_ORIGIN_ALIASES=https://d-scout.example.test=http://192.0.2.10:8080,https://d-play.example.test=http://192.0.2.10:8080,https://d-subs.example.test=http://192.0.2.10:8093,http://192.0.2.10:8090=http://den-hearth:8090,https://d.example.test=http://den-hearth:8090' "$H"
# No bare name reaches a service it was not written for: every name is prefixed or hearth's own (PORT, HEARTH_*).
if sed -n 's/^\([A-Z][A-Z0-9_]*\)=.*/\1/p' "$H" | grep -vE '^(PORT|HEARTH_|SCOUT_|REEL_|SUBS_|REMUX_)'; then
  echo "a bare name in den-hearth.env" >&2; exit 1
fi
# Nothing of another service leaks in.
if grep -Fq 'scout-only-secret' <(grep -v '^SCOUT_' "$H"); then echo "scout secret leaked past SCOUT_" >&2; exit 1; fi
for gone in den-scout den-reel den-subtitles den-remux; do test ! -e "$TMP_ROOT/hearth-out/$gone.env"; done

# Hearth's own metrics token may differ from both the generic fallback and the embedded services' tokens.
cat >>"$TMP_ROOT/hearth.env" <<'EOF'
HEARTH_METRICS_TOKEN=hearth-only-metrics
REEL_EDGE_URL=
REEL_ANONYMOUS=off
EOF
render "$TMP_ROOT/hearth.env" "$TMP_ROOT/hearth-override-out"
H_OVERRIDE="$TMP_ROOT/hearth-override-out/den-hearth.env"
grep -qx 'HEARTH_METRICS_TOKEN=hearth-only-metrics' "$H_OVERRIDE"
# An empty REEL_EDGE_URL turns the den-edge lookup off rather than taking the default.
grep -qx 'REEL_EDGE_URL=' "$H_OVERRIDE"
grep -qx 'REEL_ANONYMOUS=off' "$H_OVERRIDE"
grep -qx 'SCOUT_METRICS_TOKEN=shared-metrics' "$H_OVERRIDE"
grep -qx 'REEL_METRICS_TOKEN=shared-metrics' "$H_OVERRIDE"
grep -qx 'SUBS_METRICS_TOKEN=shared-metrics' "$H_OVERRIDE"
grep -qx 'REMUX_METRICS_TOKEN=shared-metrics' "$H_OVERRIDE"

# The operator names the indexers and their addresses: every named one, listed or default, gets its address once
# (any case, comma or space separated); a malformed name is dropped; default sources pass through.
cat >"$TMP_ROOT/scout-indexers.env" <<'EOF'
SCOUT_INDEXERS="Alpha, beta bad-name"
SCOUT_DEFAULT_INDEXERS=beta,gamma
SCOUT_ALPHA_URL=https://alpha.example.test/CONFIG
SCOUT_BETA_URL=https://beta.example.test
SCOUT_DEFAULT_SOURCES=https://addon.example.test/a,https://addon.example.test/b
SCOUT_DELTA_URL=https://not-named.example.test
EOF
render "$TMP_ROOT/scout-indexers.env" "$TMP_ROOT/scout-indexers-out"
SI="$TMP_ROOT/scout-indexers-out/den-hearth.env"
grep -qx 'SCOUT_INDEXERS=Alpha, beta bad-name' "$SI"
grep -qx 'SCOUT_DEFAULT_INDEXERS=beta,gamma' "$SI"
grep -qx 'SCOUT_ALPHA_URL=https://alpha.example.test/CONFIG' "$SI"
grep -qx 'SCOUT_BETA_URL=https://beta.example.test' "$SI"
grep -qx 'SCOUT_GAMMA_URL=' "$SI"
grep -qx 'SCOUT_DEFAULT_SOURCES=https://addon.example.test/a,https://addon.example.test/b' "$SI"
test "$(grep -c '^SCOUT_BETA_URL=' "$SI")" = 1
! grep -q 'BAD' "$SI"
! grep -q 'not-named' "$SI"

# Unset or empty SCOUT_DEFAULT_INDEXERS emits no unnamed indexer URLs.
cat >"$TMP_ROOT/scout-no-defaults.env" <<'EOF'
SCOUT_DEFAULT_INDEXERS=
SCOUT_DELTA_URL=https://delta.example.test/CONFIG
EOF
render "$TMP_ROOT/scout-no-defaults.env" "$TMP_ROOT/scout-no-defaults-out"
grep -qx 'SCOUT_DEFAULT_INDEXERS=' "$TMP_ROOT/scout-no-defaults-out/den-hearth.env"
! grep -q '^SCOUT_DELTA_URL=' "$TMP_ROOT/scout-no-defaults-out/den-hearth.env"

# Secrets: each non-empty secret-named key of a container's env file becomes a podman secret, handed back by a Quadlet
# drop-in under the same name. Public halves, empty keys and ordinary settings stay in the file; a key dropped from
# .env takes its secret with it; and an unchanged render neither rewrites a drop-in nor reloads systemd.
FAKE="$TMP_ROOT/fake"
mkdir -p "$FAKE/store"
cat >"$FAKE/podman" <<'EOF'
#!/usr/bin/env bash
store="$(dirname "$0")/store"
case "$1 $2" in
  "secret create") cat >"$store/${@: -2:1}" ;;
  "secret ls") ls "$store" ;;
  "secret rm") rm -f "$store/$3" ;;
  *) echo "unexpected podman $*" >&2; exit 1 ;;
esac
EOF
cat >"$FAKE/systemctl" <<'EOF'
#!/usr/bin/env bash
echo "$*" >>"$(dirname "$0")/systemctl.log"
EOF
chmod +x "$FAKE/podman" "$FAKE/systemctl"
DIGEST_KEY="$TMP_ROOT/state/secrets-digest.key"
seal() {
  DEN_PODMAN="$FAKE/podman" DEN_SYSTEMCTL="$FAKE/systemctl" DEN_QUADLET_DIR="$TMP_ROOT/quadlet" \
    DEN_SECRET_DIGEST_KEY="$DIGEST_KEY" DEN_ENV_DIR="$TMP_ROOT/sealed-out" "$SCRIPT_DIR/render-env.sh" "$1" >/dev/null
}
SEALED_UNITS="den-edge den-hearth den-atlas den-mcp den-embed"
sha() { if command -v sha256sum >/dev/null 2>&1; then sha256sum | cut -d' ' -f1; else shasum -a 256 | cut -d' ' -f1; fi; }
# Provisioning's stamp of each sealed unit (unit-stamp.sh), one "<unit> <hash>" line each: what decides its restart.
stamps() {
  local unit
  for unit in $SEALED_UNITS; do
    printf '%s %s\n' "$unit" "$(DEN_QUADLET_DIR="$TMP_ROOT/quadlet" DEN_SYSTEMD_DIR="$TMP_ROOT/no-systemd" \
      bash -c '. "$1"; unit_inputs_hash "$2"' _ "$SCRIPT_DIR/unit-stamp.sh" "$unit")"
  done
}
# The drop-in's digest must be keyed: it is the keyed hash of the unit's NAME=value set, and not the plain hash of it,
# which anyone who can read the 0644 drop-in could test a guessed value against.
check_digests() {
  local unit dropin values target secret digest
  for unit in $SEALED_UNITS; do
    dropin="$TMP_ROOT/quadlet/$unit.container.d/40-secrets.conf"
    values=""
    while IFS= read -r target; do
      secret=${target%%,*}
      target=${target##*target=}
      values+="$target=$(cat "$FAKE/store/$secret")"$'\n'
    done < <(sed -n 's/^Secret=//p' "$dropin")
    digest=$(sed -n 's/^# Values: //p' "$dropin")
    test "$digest" = "$({ cat "$DIGEST_KEY"; printf '%s' "$values"; } | sha)"
    if [ "$digest" = "$(printf '%s' "$values" | sha)" ]; then echo "$unit: unkeyed digest in its drop-in" >&2; exit 1; fi
  done
}
cat >"$TMP_ROOT/sealed.env" <<'EOF'
EDGE_OAUTH_SIGNING_KEY=signing-secret
GRANT_EDGE_SECRET=grant-secret
METRICS_TOKEN=metrics-secret
MCP_TOKEN_PUBLIC_KEYS=public-half
MCP_WRITE_PUBLIC_KEY=public-write-half
SCOUT_CONFIG_KEY=scout-secret
EDGE_SIMKL_CLIENT_ID=public-client
EOF
seal "$TMP_ROOT/sealed.env"
E="$TMP_ROOT/sealed-out/den-edge.env"
for value in signing-secret grant-secret metrics-secret scout-secret; do
  for unit in den-edge den-hearth den-atlas den-mcp den-embed; do
    if grep -Fq "$value" "$TMP_ROOT/sealed-out/$unit.env"; then echo "$value left in $unit.env" >&2; exit 1; fi
  done
done
# A host service is not a container: its env file keeps the keys it reads.
grep -qx 'METRICS_TOKEN=metrics-secret' "$TMP_ROOT/sealed-out/den-public-listener.env"
test "$(cat "$FAKE/store/den-edge_OAUTH_SIGNING_KEY")" = signing-secret
test "$(cat "$FAKE/store/den-edge_REMUX_EDGE_SECRET")" = grant-secret
test "$(cat "$FAKE/store/den-hearth_SCOUT_CONFIG_KEY")" = scout-secret
test "$(cat "$FAKE/store/den-atlas_METRICS_TOKEN")" = metrics-secret
grep -qx 'Secret=den-edge_OAUTH_SIGNING_KEY,type=env,target=OAUTH_SIGNING_KEY' \
  "$TMP_ROOT/quadlet/den-edge.container.d/40-secrets.conf"
grep -qx 'Secret=den-hearth_SCOUT_CONFIG_KEY,type=env,target=SCOUT_CONFIG_KEY' \
  "$TMP_ROOT/quadlet/den-hearth.container.d/40-secrets.conf"
grep -qx 'MCP_WRITE_PUBLIC_KEY=public-write-half' "$E"
grep -qx 'SIMKL_CLIENT_ID=public-client' "$E"
grep -qx 'TOKEN_PUBLIC_KEYS=public-half' "$TMP_ROOT/sealed-out/den-mcp.env"
grep -qx 'TMDB_KEY=' "$E"
test ! -e "$FAKE/store/den-edge_TMDB_KEY"
grep -qx 'DATA_DIR=/data' "$E"
test "$(wc -l <"$FAKE/systemctl.log" | tr -d ' ')" = 1
# The digest key is made on the first sealing render, readable by its owner alone.
test -s "$DIGEST_KEY"
test -n "$(find "$DIGEST_KEY" -perm 0600 -print)"
# den-embed has one secret (the shared metrics token), den-edge and den-hearth several: every drop-in's digest is keyed.
test "$(grep -c '^Secret=' "$TMP_ROOT/quadlet/den-embed.container.d/40-secrets.conf")" = 1
test "$(grep -c '^Secret=' "$TMP_ROOT/quadlet/den-edge.container.d/40-secrets.conf")" -gt 1
check_digests
stamps >"$TMP_ROOT/stamps-1"
cp "$DIGEST_KEY" "$TMP_ROOT/digest-key-1"
seal "$TMP_ROOT/sealed.env"
test "$(wc -l <"$FAKE/systemctl.log" | tr -d ' ')" = 1
# An unchanged render keeps the key and changes no unit's stamp: nothing restarts.
cmp "$TMP_ROOT/digest-key-1" "$DIGEST_KEY"
stamps | cmp - "$TMP_ROOT/stamps-1"
# A rotated value is in no file the unit is handed but the drop-in, through its digest: the drop-in changes (and with it
# provisioning's stamp of that unit alone), the value itself never appears in it.
cp "$TMP_ROOT/quadlet/den-edge.container.d/40-secrets.conf" "$TMP_ROOT/edge-dropin-before"
sed 's/^EDGE_OAUTH_SIGNING_KEY=.*/EDGE_OAUTH_SIGNING_KEY=rotated-secret/' "$TMP_ROOT/sealed.env" >"$TMP_ROOT/sealed-rotated.env"
seal "$TMP_ROOT/sealed-rotated.env"
test "$(cat "$FAKE/store/den-edge_OAUTH_SIGNING_KEY")" = rotated-secret
if cmp -s "$TMP_ROOT/edge-dropin-before" "$TMP_ROOT/quadlet/den-edge.container.d/40-secrets.conf"; then
  echo "a rotated value left the drop-in unchanged" >&2; exit 1
fi
if grep -RFq rotated-secret "$TMP_ROOT/quadlet"; then echo "a secret value reached a drop-in" >&2; exit 1; fi
check_digests
stamps >"$TMP_ROOT/stamps-2"
test "$(diff "$TMP_ROOT/stamps-1" "$TMP_ROOT/stamps-2" | grep -c '^>')" = 1
grep -q '^den-edge ' <(diff "$TMP_ROOT/stamps-1" "$TMP_ROOT/stamps-2" | sed -n 's/^> //p')
# The one-secret unit restarts on its own rotation too.
cp "$TMP_ROOT/sealed-rotated.env" "$TMP_ROOT/sealed-embed-rotated.env"
echo 'EMBED_METRICS_TOKEN=embed-rotated' >>"$TMP_ROOT/sealed-embed-rotated.env"
seal "$TMP_ROOT/sealed-embed-rotated.env"
test "$(cat "$FAKE/store/den-embed_METRICS_TOKEN")" = embed-rotated
check_digests
stamps >"$TMP_ROOT/stamps-3"
test "$(diff "$TMP_ROOT/stamps-2" "$TMP_ROOT/stamps-3" | grep -c '^>')" = 1
grep -q '^den-embed ' <(diff "$TMP_ROOT/stamps-2" "$TMP_ROOT/stamps-3" | sed -n 's/^> //p')
test "$(wc -l <"$FAKE/systemctl.log" | tr -d ' ')" = 3
seal "$TMP_ROOT/sealed.env"
test "$(wc -l <"$FAKE/systemctl.log" | tr -d ' ')" = 4
# Back to the first values, back to the first stamps.
stamps | cmp - "$TMP_ROOT/stamps-1"
grep -v '^GRANT_EDGE_SECRET=' "$TMP_ROOT/sealed.env" >"$TMP_ROOT/sealed-less.env"
seal "$TMP_ROOT/sealed-less.env"
test ! -e "$FAKE/store/den-edge_REMUX_EDGE_SECRET"
test -e "$FAKE/store/den-edge_OAUTH_SIGNING_KEY"
if grep -q 'REMUX_EDGE_SECRET' "$TMP_ROOT/quadlet/den-edge.container.d/40-secrets.conf"; then
  echo "a dropped key kept its drop-in line" >&2; exit 1
fi
test "$(wc -l <"$FAKE/systemctl.log" | tr -d ' ')" = 5
check_digests
# Every secret of a unit dropped: its drop-in keeps no Secret= line and its podman secrets go.
grep -vE '^(EDGE_OAUTH_SIGNING_KEY|GRANT_EDGE_SECRET|METRICS_TOKEN)=' "$TMP_ROOT/sealed.env" >"$TMP_ROOT/sealed-none.env"
seal "$TMP_ROOT/sealed-none.env"
for unit in den-edge den-embed; do
  if grep -q '^Secret=' "$TMP_ROOT/quadlet/$unit.container.d/40-secrets.conf"; then
    echo "$unit kept a Secret= line with none in .env" >&2; exit 1
  fi
done
test ! -e "$FAKE/store/den-edge_OAUTH_SIGNING_KEY"
test ! -e "$FAKE/store/den-embed_METRICS_TOKEN"
check_digests

# A secret left at an example value is refused before anything is rendered, and the refusal names the key, not the
# value. Any letter case counts; a public half or an ordinary setting with the same word does not.
cat >"$TMP_ROOT/placeholder.env" <<'EOF'
METRICS_TOKEN=changeme
EDGE_OAUTH_SIGNING_KEY=ChangeMe
EDGE_SIMKL_CLIENT_ID=changeme
MCP_TOKEN_PUBLIC_KEYS=changeme
EOF
if render "$TMP_ROOT/placeholder.env" "$TMP_ROOT/placeholder-out" \
  >"$TMP_ROOT/placeholder.stdout" 2>"$TMP_ROOT/placeholder.stderr"; then
  echo "expected a placeholder secret to be refused" >&2; exit 1
fi
grep -q 'refusing placeholder secret value in: EDGE_OAUTH_SIGNING_KEY METRICS_TOKEN (' "$TMP_ROOT/placeholder.stderr"
if grep -qi changeme "$TMP_ROOT/placeholder.stderr"; then echo "the refusal printed the value" >&2; exit 1; fi
test ! -e "$TMP_ROOT/placeholder-out/den-edge.env"
grep -vE '_(TOKEN|KEY)=' "$TMP_ROOT/placeholder.env" >"$TMP_ROOT/placeholder-public.env"
render "$TMP_ROOT/placeholder-public.env" "$TMP_ROOT/placeholder-public-out" >/dev/null

echo "render-env proxy split, profiles canary, den-hearth and secrets tests passed"
