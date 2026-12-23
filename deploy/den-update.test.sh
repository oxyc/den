#!/bin/sh
# Tests for den-update.sh. POSIX sh — run under dash as well as bash, because /bin/sh on the box is
# dash and a bashism that only works on a developer's macOS is how an earlier fake in this repo
# passed while never actually running.
#
#   sh deploy/den-update.test.sh
#
# Everything external is faked: `podman`, `systemctl` and `curl` are scripts on PATH whose behaviour
# the test controls through files. Nothing here pulls an image, starts a container, or touches
# systemd. This script decides whether a broken image reaches the box, so its failure modes are what
# these test — not its happy path.
set -eu

ROOT="$(mktemp -d)"
DEPLOY_DIR="$(cd "$(dirname "$0")" && pwd)"
SCRIPT="$DEPLOY_DIR/den-update.sh"
trap 'rm -rf "$ROOT"' EXIT

PASS=0
FAIL=0
ok()   { PASS=$((PASS + 1)); echo "ok   - $1"; }
bad()  { FAIL=$((FAIL + 1)); echo "FAIL - $1" >&2; }
check() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1: expected [$3], got [$2]"; fi; }

BIN="$ROOT/bin"
mkdir -p "$BIN"
REAL_FIND="$(command -v find)"
PATH="$BIN:$PATH"
export PATH REAL_FIND

# --- the fakes ---------------------------------------------------------------------------------
# `podman`: whether a pull works and whether a probe container starts are read from files so a test
# can flip them mid-run. Every invocation is logged.
cat > "$BIN/podman" <<'EOF'
#!/bin/sh
echo "$*" >> "$PODMAN_LOG"
case "$1" in
  pull)   [ -f "$CTL/pull_fails" ] && exit 1; echo "$3" >> "$CTL/local_images"; exit 0 ;;
  # Local storage: what was pulled, or put there by a test. A version label per digest from $CTL/versions.
  image)
    case "$2" in
      exists) grep -qxF -- "$3" "$CTL/local_images" 2>/dev/null ;;
      inspect)
        case " $* " in
          *" {{.Os}}/{{.Architecture}} "*)
            if [ -f "$CTL/embed_wrong_platform" ]; then echo linux/arm64; else echo linux/amd64; fi ;;
          *) for a in "$@"; do case "$a" in *@sha256:*) awk -v d="${a#*@}" '$1 == d { print $2 }' "$CTL/versions" 2>/dev/null ;; esac; done ;;
        esac
        exit 0 ;;
      *) exit 0 ;;
    esac ;;
  # The containers that keep an earlier image local: `create` adds one, `rm -f` removes it, `ps -a` lists them.
  create)
    for a in "$@"; do case "$a" in den-update-keep-*) echo "$a" >> "$CTL/keep_containers" ;; esac; done
    exit 0 ;;
  container) [ "$2" = exists ] && grep -qxF -- "$3" "$CTL/keep_containers" 2>/dev/null ;;
  ps) cat "$CTL/keep_containers" 2>/dev/null; exit 0 ;;
  run)
    [ -f "$CTL/run_fails" ] && exit 1
    case " $* " in *"ghcr.io/oxyc/den-hearth-controller@"*) [ ! -f "$CTL/image_probe_fails" ] || exit 1 ;; esac
    exit 0 ;;
  exec)
    [ ! -f "$CTL/live_probe_fails" ] || exit 1
    exit 0 ;;
  inspect) echo "10.89.0.9" ;;
  rm)
    for a in "$@"; do case "$a" in den-update-keep-*)
      grep -vxF -- "$a" "$CTL/keep_containers" > "$CTL/keep.tmp" || true; mv "$CTL/keep.tmp" "$CTL/keep_containers" ;; esac; done
    exit 0 ;;
  # den-hearth's startup line names the release of all four services; a test can make them disagree.
  logs)
    other=0.1.0; [ ! -f "$CTL/hearth_split_release" ] || other=0.2.0
    echo "den-hearth 0.1.0 listening on :8090 — /scout (den-scout 0.1.0), /reel (den-reel 0.1.0), /subs (den-subtitles 0.1.0), /remux (den-remux $other); own listeners: scout :8080, reel :8092, subs :8093, remux :8095"
    exit 0 ;;
  *) exit 0 ;;
esac
EOF

cat > "$BIN/systemctl" <<'EOF'
#!/bin/sh
echo "$*" >> "$SYSTEMCTL_LOG"
case "$1" in
  daemon-reload)
    if [ -f "$CTL/override_on_daemon_reload" ]; then
      rm -f "$CTL/override_on_daemon_reload"
      override_root="$DEN_QUADLET_DIR"
      [ ! -f "$CTL/nested_override" ] || override_root="$override_root/site/deeper"
      mkdir -p "$override_root/den-atlas.container.d"
      printf '[Container]\nImage=ghcr.io/oxyc/den-atlas:race\n' > "$override_root/den-atlas.container.d/90-race-image.conf"
    fi
    exit 0 ;;
  restart)
    if [ -f "$CTL/restart_fails_once" ]; then
      rm -f "$CTL/restart_fails_once"
      exit 1
    fi
    if [ -f "$CTL/live_probe_fails_until_rollback" ] && [ "$2" = den-hearth.service ]; then
      count_file="$CTL/reel_restarts"; count=0; [ ! -f "$count_file" ] || count=$(cat "$count_file")
      count=$((count + 1)); echo "$count" > "$count_file"
      if [ "$count" -ge 2 ]; then
        rm -f "$CTL/live_probe_fails_until_rollback"
        [ ! -f "$CTL/hearth_old_routes_on_rollback" ] || : > "$CTL/hearth_old_route_present"
      fi
    elif [ -f "$CTL/hearth_old_routes_on_rollback" ] && [ "$2" = den-hearth.service ]; then
      : > "$CTL/hearth_old_route_present"
    fi
    [ -f "$CTL/restart_fails" ] && exit 1; exit 0 ;;
  *) exit 0 ;;
esac
EOF

# `curl`: stands in for the registry lookup and both probes. Which is running is inferred from the
# URL, and each can be failed independently — that is the difference between "the new image is bad"
# (throwaway probe) and "it broke once it was live" (live probe), which take different recovery paths.
cat > "$BIN/curl" <<'EOF'
#!/bin/sh
url=""; host=""
for a in "$@"; do case "$a" in http://*|https://*) url="$a" ;; "Host: "*) host="${a#Host: }" ;; esac; done
echo "$url" >> "$CURL_LOG"
case "$url" in
  https://ghcr.io/token*)
    [ -f "$CTL/registry_fails" ] && exit 6
    echo '{"token":"t"}'; exit 0 ;;
  https://ghcr.io/v2/*/manifests/latest)
    [ -f "$CTL/registry_fails" ] && exit 6
    # CRLF and a lowercase header name, as GHCR sends them over HTTP/2.
    printf 'HTTP/2 200\r\ndocker-content-digest: %s\r\n\r\n' "$(cat "$CTL/remote_digest")"; exit 0 ;;
  # A release tag: $CTL/tags holds `<tag> <digest>`; any other tag is a 404.
  https://ghcr.io/v2/*/manifests/*)
    [ -f "$CTL/registry_fails" ] && exit 6
    d="$(awk -v t="${url##*/}" '$1 == t { print $2 }' "$CTL/tags" 2>/dev/null)"
    [ -n "$d" ] || exit 22
    printf 'HTTP/2 200\r\ndocker-content-digest: %s\r\n\r\n' "$d"; exit 0 ;;
esac
case "$url" in
  http://127.0.0.1:8081/*)
    if [ -f "$CTL/override_during_live_probe" ]; then
      rm -f "$CTL/override_during_live_probe"
      override_root="$DEN_QUADLET_DIR"
      [ ! -f "$CTL/nested_override" ] || override_root="$override_root/site/deeper"
      mkdir -p "$override_root/den-atlas.container.d"
      printf '[Container]\nImage=ghcr.io/oxyc/den-atlas:race\n' > "$override_root/den-atlas.container.d/90-race-image.conf"
    fi ;;
esac
case "$url" in
  # The throwaway container is on 127.0.0.1 with an ephemeral port; live addons on their published ports.
  http://127.0.0.1:8080/*|http://127.0.0.1:8081/*|http://127.0.0.1:8090/*|http://127.0.0.1:8092/*|http://127.0.0.1:8093/*|http://127.0.0.1:8094/*|http://127.0.0.1:8095/*)
    { [ -f "$CTL/live_probe_fails" ] || [ -f "$CTL/live_probe_fails_until_rollback" ]; } && exit 1
    # One of den-hearth's own ports not answering (the live mapping), by port number.
    for p in 8080 8092 8093 8095; do
        [ ! -f "$CTL/own_port_down_$p" ] || case "$url" in http://127.0.0.1:$p/*) exit 1 ;; esac
    done ;;
  http://10.89.0.9:*) [ -f "$CTL/live_probe_fails" ] && exit 1 ;;
  http://127.0.0.1:*)
    # REACHABILITY, not just a canned answer. `--network none` makes a published port inert, so a probe
    # container started that way is unreachable no matter how healthy the image is. Modelling that here
    # is what turns "we passed the right flags" into "the probe can actually talk to it" — the old fake
    # answered every URL and let a gate that rejected 100% of images pass its own suite.
    grep -qE -- '^run .*--network none.* -p ' "$PODMAN_LOG" && exit 7
    [ -f "$CTL/image_probe_fails" ] && exit 1 ;;
  *)        [ -f "$CTL/live_probe_fails" ] && exit 1 ;;
esac
# den-edge asked by the Cast host's name: the Cast page for every path when the image serves it, and otherwise the
# answers below, den-edge's own.
if [ -n "$host" ] && [ -f "$CTL/edge_serves_cast" ]; then echo '<title>Den Cast</title>'; exit 0; fi
# The headers a live service's manifest carries, as `-D -` asks for them: atlas and reel tag what a shared cache may
# keep, as they do on the box; nothing else does.
case " $* " in
  *" -D - "*)
    case "$url" in
      http://127.0.0.1:8081/manifest.json) printf 'HTTP/1.1 200 OK\r\ncache-tag: atlas\r\n\r\n' ;;
      http://127.0.0.1:8092/manifest.json|http://127.0.0.1:8090/reel/manifest.json) printf 'HTTP/1.1 200 OK\r\nCache-Tag: reel\r\n\r\n' ;;
      *) printf 'HTTP/1.1 200 OK\r\n\r\n' ;;
    esac
    exit 0 ;;
esac
case "$url" in
  # Hearth owns the sole installer at /den. The old per-service installers stay removed from the combined listener.
  */scout/manifest.json|*/scout/configure|*/reel/manifest.json|*/reel/configure|*/subs/manifest.json|*/subs/configure)
    case " $* " in
      *" -w %{http_code} "*)
        if [ -f "$CTL/hearth_old_route_present" ]; then
          echo "$url" >> "$CTL/hearth_retired_route_hits"
          echo 200
        else
          echo 404
        fi
        exit 0 ;;
    esac ;;
  */den/migrate)
    case " $* " in
      *" -w %{http_code} "*)
        if [ -f "$CTL/hearth_old_route_present" ]; then echo 200; else echo 404; fi
        exit 0 ;;
    esac ;;
  # den-atlas reports `store_unusable` only AFTER the index loads, and the index loads lazily on the
  # first /index request. $CTL/atlas_store_unusable models a store atlas cannot read: /health is ok
  # until something forces the load, and degraded afterwards — which is the whole reason the atlas
  # probe asks twice with an /index call between.
  */index/similar/*)
    [ -f "$CTL/atlas_store_unusable" ] && : > "$CTL/atlas_index_loaded"
    echo '{"ids":[1,2,3],"total":3}' ;;
  # den-hearth's sole install manifest. A test can independently break its identity or omit its release.
  */den/manifest.json)
    id=com.den.hearth; version=0.1.0
    [ ! -f "$CTL/hearth_manifest_wrong_id" ] || id=com.den.something-else
    [ ! -f "$CTL/hearth_manifest_no_version" ] || version=
    printf '{"id":"%s","version":"%s"}\n' "$id" "$version" ;;
  # Other addons' root manifests.
  */manifest.json)
    echo '{"id":"com.den.other","version":"0.1.0"}' ;;
  */health)
    if [ -f "$CTL/hearth_degraded" ]; then
      echo '{"services":{"reel":{"status":"ok"},"remux":{"reason":"ffmpeg_unavailable","status":"degraded"},"subs":{"status":"ok"}},"status":"degraded"}'
    elif [ -f "$CTL/embed_contract_wrong" ]; then
      echo '{"status":"ok","model":"bge-m3","dims":1024,"vector_epoch":0,"runtime":"den-embed/old","max_tokens":512}'
    elif [ -f "$CTL/atlas_index_loaded" ]; then
      echo '{"status":"degraded","reason":"store_unusable","detail":"no usable store"}'
    else
      echo '{"status":"ok","model":"bge-m3","dims":1024,"vector_epoch":1,"runtime":"den-embed/0.96.11","max_tokens":1024}'
    fi ;;
  */embed)  echo '{"vector":[1,2,3],"dims":1024,"model":"bge-m3"}' ;;
  */.well-known/oauth-protected-resource/mcp) echo '{"resource":"https://den.example/mcp"}' ;;
  */config) echo '{"minSupportedVersion":"0.1.0"}' ;;
  # den-remux's probe reads the status code (`-w %{http_code}`): a wrong key must be refused.
  */remux/login) if [ -f "$CTL/hearth_login_accepts_wrong_key" ]; then echo 200; else echo 401; fi ;;
  *)        echo 'ok' ;;
esac
EOF
# `cosign`: every image is signed unless a test says otherwise.
cat > "$BIN/cosign" <<'EOF'
#!/bin/sh
echo "$*" >> "$COSIGN_LOG"
[ -f "$CTL/unsigned" ] && { echo "Error: no matching signatures" >&2; exit 1; }
# Sigstore or the registry not answering: every check fails, signed or not.
[ -f "$CTL/cosign_unreachable" ] && { echo "Error: dial tcp: i/o timeout" >&2; exit 1; }
for a in "$@"; do
  case "$a" in *@sha256:*) ! grep -qxF -- "${a#*@}" "$CTL/unsigned_digests" 2>/dev/null || { echo "Error: no matching signatures" >&2; exit 1; } ;; esac
done
exit 0
EOF
cat > "$BIN/reel-rollout" <<'EOF'
#!/bin/sh
echo "$1" >> "$ROLLOUT_LOG"
[ ! -f "$CTL/rollout_${1}_fails" ] || exit 1
case "$1" in prepare) : > "$DEN_PUBLIC_REEL_PENDING" ;; commit) rm -f "$DEN_PUBLIC_REEL_PENDING" ;; esac
EOF
# `den-cloudflare-purge`: logs the tags it was asked for, one line per call ("" for a retry-only call).
cat > "$BIN/purge" <<'EOF'
#!/bin/sh
echo "$*" >> "$PURGE_LOG"
[ ! -f "$CTL/purge_fails" ] || exit 1
EOF
cat > "$BIN/now" <<'EOF'
#!/bin/sh
cat "$FAKE_CLOCK"
EOF
cat > "$BIN/sleep" <<'EOF'
#!/bin/sh
now=$(cat "$FAKE_CLOCK")
awk -v now="$now" -v step="$1" 'BEGIN { print int(now + step + 0.999999) }' > "$FAKE_CLOCK"
EOF
cat > "$BIN/find" <<'EOF'
#!/bin/sh
echo "$*" >> "$FIND_LOG"
exec "$REAL_FIND" "$@"
EOF
cat > "$BIN/embed-proof" <<'EOF'
#!/bin/sh
echo "$*" >> "$EMBED_PROOF_LOG"
[ ! -f "$CTL/embed_proof_fails" ] || { echo "byte drift" >&2; exit 1; }
case " $* " in *" --image-platform linux/amd64 "*) : ;; *) echo "wrong platform" >&2; exit 1 ;; esac
if [ -f "$CTL/embed_proof_empty" ]; then
  echo invalid
else
  echo "embed-proof-v1:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"
fi
EOF
chmod +x "$BIN/podman" "$BIN/systemctl" "$BIN/curl" "$BIN/cosign" "$BIN/reel-rollout" "$BIN/purge" "$BIN/now" "$BIN/sleep"
chmod +x "$BIN/find" "$BIN/embed-proof"

CTL="$ROOT/ctl"
export CTL PODMAN_LOG="$ROOT/podman.log" SYSTEMCTL_LOG="$ROOT/systemctl.log" CURL_LOG="$ROOT/curl.log" \
    COSIGN_LOG="$ROOT/cosign.log" ROLLOUT_LOG="$ROOT/rollout.log" PURGE_LOG="$ROOT/purge.log" \
    FAKE_CLOCK="$ROOT/clock" FIND_LOG="$ROOT/find.log" EMBED_PROOF_LOG="$ROOT/embed-proof.log"

QUADLET="$ROOT/quadlet"
RUNTIME_QUADLET="$ROOT/runtime-quadlet"
DIGEST_A="sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
DIGEST_B="sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"

reset() {
    rm -rf "$CTL" "$QUADLET" "$RUNTIME_QUADLET" "$PODMAN_LOG" "$SYSTEMCTL_LOG" "$CURL_LOG" "$COSIGN_LOG" "$ROLLOUT_LOG" "$PURGE_LOG" "$FIND_LOG" "$EMBED_PROOF_LOG" "$ROOT/env" "$ROOT/reel-pending" "$ROOT/hold" "$ROOT/controller-state" "$ROOT/state" "$ROOT/atlas-data"
    mkdir -p "$CTL" "$QUADLET" "$ROOT/env" "$ROOT/controller-state"
    SEARCH_DIRS="$QUADLET"
    : > "$PODMAN_LOG"; : > "$SYSTEMCTL_LOG"; : > "$CURL_LOG"; : > "$COSIGN_LOG"; : > "$ROLLOUT_LOG"; : > "$PURGE_LOG"; : > "$FIND_LOG"; : > "$EMBED_PROOF_LOG"
    echo 0 > "$FAKE_CLOCK"
    echo "$DIGEST_B" > "$CTL/remote_digest"
    # The MCP connector configured, as render-env.sh marks it; the tests that turn it off remove this.
    : > "$ROOT/env/den-mcp.enabled"
    : > "$ROOT/controller-state/enabled"
}

# Pretend a previous den-update pinned $1.
pin_existing() {
    mkdir -p "$QUADLET/$1.container.d"
    printf '[Container]\nImage=ghcr.io/oxyc/%s@%s\n' "$1" "$2" > "$QUADLET/$1.container.d/10-digest.conf"
}

# Every unit den-update manages, and a previous run having pinned all of them to $1.
UNITS="den-atlas den-embed den-edge den-mcp den-hearth den-hearth-controller"
pin_all() { for u in $UNITS; do pin_existing "$u" "$1"; done; }

run_update() {
    RC=0
    # Short probe deadlines: the failure cases are the point of this suite, and at the production
    # 120s/2s a single failing probe would take two minutes to give up.
    DEN_QUADLET_DIR="$QUADLET" DEN_ENV_DIR="$ROOT/env" DEN_RUNTIME=podman DEN_SYSTEMCTL=systemctl \
        DEN_QUADLET_SEARCH_DIRS="$SEARCH_DIRS" \
        DEN_QUADLET_EXCLUDE_USERS="${TEST_QUADLET_EXCLUDE_USERS:-0}" \
        DEN_QUADLET_SEARCH_USER_FILTERS="${TEST_QUADLET_SEARCH_USER_FILTERS:-}" \
        DEN_QUADLET_USERS_DIR="${TEST_QUADLET_USERS_DIR:-/etc/containers/systemd/users}" \
        DEN_PUBLIC_REEL_ROLLOUT="$BIN/reel-rollout" DEN_PUBLIC_REEL_PENDING="$ROOT/reel-pending" \
        DEN_PROBE_TIMEOUT=1 DEN_PROBE_INTERVAL=1 DEN_HOLD_DIR="$ROOT/hold" DEN_PURGE="$BIN/purge" \
        DEN_NOW="$BIN/now" DEN_SLEEP="$BIN/sleep" \
        DEN_EMBED_PROOF="$BIN/embed-proof" DEN_ATLAS_DATA_DIR="$ROOT/atlas-data" \
        DEN_CONTROLLER_STATE_DIR="$ROOT/controller-state" DEN_STATE_DIR="$ROOT/state" \
        DEN_HEARTH_LEGACY="$LEGACY_MODE" \
        sh "$SCRIPT" "$@" > "$ROOT/out" 2> "$ROOT/err" || RC=$?
}

run_update_unit_dirs() {
    RC=0
    DEN_QUADLET_DIR="$QUADLET" QUADLET_UNIT_DIRS="$1" DEN_ENV_DIR="$ROOT/env" \
        DEN_RUNTIME=podman DEN_SYSTEMCTL=systemctl \
        DEN_PUBLIC_REEL_ROLLOUT="$BIN/reel-rollout" DEN_PUBLIC_REEL_PENDING="$ROOT/reel-pending" \
        DEN_PROBE_TIMEOUT=1 DEN_PROBE_INTERVAL=1 DEN_HOLD_DIR="$ROOT/hold" DEN_PURGE="$BIN/purge" \
        DEN_NOW="$BIN/now" DEN_SLEEP="$BIN/sleep" \
        DEN_EMBED_PROOF="$BIN/embed-proof" DEN_ATLAS_DATA_DIR="$ROOT/atlas-data" \
        DEN_CONTROLLER_STATE_DIR="$ROOT/controller-state" DEN_STATE_DIR="$ROOT/state" \
        DEN_HEARTH_LEGACY="$LEGACY_MODE" \
        sh "$SCRIPT" "$2" > "$ROOT/out" 2> "$ROOT/err" || RC=$?
}
LEGACY_MODE=on

hold() { mkdir -p "$ROOT/hold"; echo "$2" > "$ROOT/hold/$1"; }

pinned_now() { sed -n 's/^Image=.*@\(sha256:[0-9a-f]*\)$/\1/p' "$QUADLET/$1.container.d/10-digest.conf" 2>/dev/null; }
# `grep -c` prints 0 AND exits 1 when nothing matches, so `|| echo 0` produced "0\n0" and every
# zero-expecting assertion failed on a script that was behaving correctly.
count() { c="$(grep -c "$1" "$2" 2>/dev/null || true)"; echo "${c:-0}"; }
countE() { c="$(grep -cE "$1" "$2" 2>/dev/null || true)"; echo "${c:-0}"; }

check "the den-embed unit uses Atlas's compatibility image" \
    "$(count '^Image=ghcr.io/oxyc/den-atlas-embed:latest$' "$DEPLOY_DIR/quadlet/den-embed.container")" "1"

# --- the idle path: this is the one that runs ~364 days a year -----------------------------------
reset
pin_all "$DIGEST_B"
run_update
check "unchanged digest exits 0" "$RC" "0"
check "unchanged digest pulls nothing" "$(count '^pull' "$PODMAN_LOG")" "0"
check "unchanged digest starts no container" "$(count '^run' "$PODMAN_LOG")" "0"
check "unchanged digest probes nothing" "$(count '^http://' "$CURL_LOG")" "0"
check "unchanged digest restarts nothing" "$(count restart "$SYSTEMCTL_LOG")" "0"
check "unchanged digest verifies nothing" "$(count verify "$COSIGN_LOG")" "0"
# One registry lookup per addon and nothing else — the whole cost of a no-op tick.
check "unchanged digest costs one lookup each" "$(count '/manifests/latest$' "$CURL_LOG")" "6"
# All six units share one source inventory. The only traversable directory in this fixture is the
# root itself; its managed *.container.d children are intentionally excluded from recursive walking.
check "unchanged multi-unit inventory walks the source tree once, not once per addon" \
    "$(count ' -mindepth 1 -maxdepth 1 -print$' "$FIND_LOG")" "1"
# `podman manifest inspect` cannot read a single-manifest image, which is what den-atlas publishes.
check "the lookup does not go through podman manifest" "$(count '^manifest' "$PODMAN_LOG")" "0"

# --- a later active Quadlet Image drop-in makes den-update's pin ineffective ----------------------
# Quadlet merges *.conf drop-ins alphabetically. Reading 10-digest.conf alone used to let both the
# quiet path and the deploy path report success while 90-local-image.conf selected another image.
reset
pin_all "$DIGEST_A"
printf '[Container]\nImage=ghcr.io/oxyc/den-atlas:local\n' \
    > "$QUADLET/den-atlas.container.d/90-local-image.conf"
run_update den-atlas
check "a later active Image override fails the run" "$RC" "1"
check "an overridden unit keeps its managed pin" "$(pinned_now den-atlas)" "$DIGEST_A"
check "an overridden unit is refused before registry or image work" \
    "$(($(count '/manifests/latest$' "$CURL_LOG") + $(count '^pull\|^run\|^image prune' "$PODMAN_LOG")))" "0"
check "an overridden unit is not restarted" "$(count restart "$SYSTEMCTL_LOG")" "0"
check "the refusal names the active override" "$(count '90-local-image.conf shadows or overrides' "$ROOT/err")" "1"

reset
pin_all "$DIGEST_B"
printf '[Container]\nImage = ghcr.io/oxyc/den-atlas:local\n' \
    > "$QUADLET/den-atlas.container.d/90-local-image.conf"
run_update den-atlas
check "an override also fails the normally-successful unchanged-digest path" "$RC" "1"
check "the overridden quiet path does not claim the managed pin is current" \
    "$(count 'already pinned' "$ROOT/out")" "0"

# Quadlet 5.4.2 recursively adds source directories. A nested exact-unit override must be caught on
# the normally quiet path, before the registry lookup that used to produce a false success.
reset
pin_all "$DIGEST_B"
mkdir -p "$QUADLET/site/deeper/den-atlas.container.d"
printf '[Container]\nImage=ghcr.io/oxyc/den-atlas:nested\n' \
    > "$QUADLET/site/deeper/den-atlas.container.d/90-local-image.conf"
run_update den-atlas
check "a nested exact-unit Image override fails the quiet path" "$RC" "1"
check "the nested refusal happens before registry, image or restart work" \
    "$(($(count '/manifests/' "$CURL_LOG") + $(count '^pull\|^run\|^image prune' "$PODMAN_LOG") + $(count restart "$SYSTEMCTL_LOG")))" "0"
check "the nested quiet path cannot report false success" "$(count 'already pinned\|updated and serving' "$ROOT/out")" "0"

# Recursive source paths retain Quadlet's source-first precedence and basename shadowing. An earlier
# source's generic file hides a later source's more-specific duplicate even if the winner has no Image.
reset
pin_all "$DIGEST_A"
mkdir -p "$RUNTIME_QUADLET/container.d" "$QUADLET/site/den-atlas.container.d"
printf '[Container]\nEnvironment=WINNER=runtime\n' > "$RUNTIME_QUADLET/container.d/90-duplicate.conf"
printf '[Container]\nImage=ghcr.io/oxyc/den-atlas:hidden\n' > "$QUADLET/site/den-atlas.container.d/90-duplicate.conf"
SEARCH_DIRS="$RUNTIME_QUADLET $QUADLET"
run_update den-atlas
check "an earlier source's generic duplicate shadows a later nested exact override" "$RC" "0"
check "the duplicate winner still permits the managed pin" "$(pinned_now den-atlas)" "$DIGEST_B"

# Parent source paths precede their descendants, symlinked directories are resolved and deduplicated,
# and resolved *.d trees are not traversed. Absent/malformed Image settings are not active overrides.
reset
pin_all "$DIGEST_A"
mkdir -p "$QUADLET/site/den-atlas.container.d" "$QUADLET/ignored.d/site/den-atlas.container.d" "$ROOT/outside/den-atlas.container.d"
printf '[Container]\nEnvironment=PARENT=1\n' > "$QUADLET/den-atlas.container.d/90-duplicate.conf"
printf '[Container]\nImage=ghcr.io/oxyc/den-atlas:hidden\n' > "$QUADLET/site/den-atlas.container.d/90-duplicate.conf"
printf '[Container]\nImage\n' > "$QUADLET/site/den-atlas.container.d/91-malformed.conf"
printf '[Container]\nImage=ghcr.io/oxyc/den-atlas:ignored\n' > "$QUADLET/ignored.d/site/den-atlas.container.d/92-ignored.conf"
printf '[Container]\nEnvironment=OUTSIDE=1\n' > "$ROOT/outside/den-atlas.container.d/93-linked.conf"
ln -s "$ROOT/outside" "$QUADLET/site-link"
ln -s "$ROOT/outside" "$QUADLET/z-duplicate-link"
run_update den-atlas
check "parent duplicates, malformed settings, skipped .d trees and harmless symlinks stay harmless" "$RC" "0"

reset
pin_all "$DIGEST_A"
mkdir -p "$ROOT/outside/den-atlas.container.d"
printf '[Container]\nImage=ghcr.io/oxyc/den-atlas:linked\n' > "$ROOT/outside/den-atlas.container.d/90-linked.conf"
ln -s "$ROOT/outside" "$QUADLET/site-link"
run_update den-atlas
check "an Image override reached through a nested symlink is refused" "$RC" "1"

reset
pin_all "$DIGEST_A"
CUSTOM_QUADLET="$ROOT/custom root"
mkdir -p "$CUSTOM_QUADLET/site/den-atlas.container.d"
printf '[Container]\nImage=ghcr.io/oxyc/den-atlas:custom-root\n' \
    > "$CUSTOM_QUADLET/site/den-atlas.container.d/90-local-image.conf"
run_update_unit_dirs "$CUSTOM_QUADLET:$QUADLET" den-atlas
check "colon-separated QUADLET_UNIT_DIRS preserves spaced custom-root precedence" "$RC" "1"

# QUADLET_UNIT_DIRS replaces the defaults rather than extending them. If it omits QUADLET_DIR,
# Quadlet cannot read den-update's managed pin, so even an apparently unchanged digest must refuse.
reset
pin_all "$DIGEST_B"
CUSTOM_QUADLET="$ROOT/custom-only"
mkdir -p "$CUSTOM_QUADLET"
run_update_unit_dirs "$CUSTOM_QUADLET" den-atlas
check "a custom-only source set refuses a managed pin outside Quadlet's paths" "$RC" "1"
check "the absent managed source cannot report an unchanged pin" \
    "$(count 'already pinned\|updated and serving' "$ROOT/out")" "0"
check "the absent managed source is refused before registry or image work" \
    "$(($(count '/manifests/' "$CURL_LOG") + $(count '^pull\|^run\|^image prune' "$PODMAN_LOG")))" "0"

# Podman 5.4.2 applies strings.HasPrefix to the resolved users path, without a component boundary.
reset
pin_all "$DIGEST_A"
mkdir -p "$QUADLET/users-extra/den-atlas.container.d"
printf '[Container]\nImage=ghcr.io/oxyc/den-atlas:rootless\n' \
    > "$QUADLET/users-extra/den-atlas.container.d/90-local-image.conf"
TEST_QUADLET_EXCLUDE_USERS=1 TEST_QUADLET_USERS_DIR="$QUADLET/users" run_update den-atlas
check "the rootful walk matches Podman 5.4.2's users-prefix exclusion" "$RC" "0"
check "the users-prefix file does not displace the managed pin" "$(pinned_now den-atlas)" "$DIGEST_B"

# The distro root is the exception: Podman passes no users filter there. A distro descendant that
# resolves into the otherwise excluded users prefix must therefore remain an effective source path.
reset
pin_all "$DIGEST_A"
mkdir -p "$QUADLET/users-extra/den-atlas.container.d" "$ROOT/distro"
printf '[Container]\nImage=ghcr.io/oxyc/den-atlas:distro\n' \
    > "$QUADLET/users-extra/den-atlas.container.d/90-local-image.conf"
ln -s "$QUADLET/users-extra" "$ROOT/distro/site-link"
SEARCH_DIRS="$QUADLET $ROOT/distro"
TEST_QUADLET_SEARCH_USER_FILTERS="1 0" TEST_QUADLET_USERS_DIR="$QUADLET/users" run_update den-atlas
check "a symlinked distro descendant beneath the users prefix remains selected" "$RC" "1"
check "the distro-source refusal happens before registry or image work" \
    "$(($(count '/manifests/' "$CURL_LOG") + $(count '^pull\|^run\|^image prune' "$PODMAN_LOG")))" "0"
check "the distro-source refusal leaves the managed pin unchanged" "$(pinned_now den-atlas)" "$DIGEST_A"

# Dash-truncated and type-wide paths are also searched below nested source directories.
reset
pin_all "$DIGEST_A"
mkdir -p "$QUADLET/site/den-hearth-.container.d"
printf '[Container]\nImage=ghcr.io/oxyc/den-hearth-controller:nested\n' \
    > "$QUADLET/site/den-hearth-.container.d/90-local-image.conf"
run_update den-hearth-controller
check "a nested dash-truncated Image override is refused" "$RC" "1"

reset
pin_all "$DIGEST_A"
mkdir -p "$QUADLET/site/container.d"
printf '[Container]\nImage=ghcr.io/oxyc/everything:nested\n' > "$QUADLET/site/container.d/90-local-image.conf"
run_update --to den-atlas 1.2.3
check "--to refuses a nested type-wide override before resolving its tag" "$RC" "1"
check "the refused --to writes no history/rejection and does no image or purge work" \
    "$(($(find "$ROOT/state" -type f 2>/dev/null | wc -l | tr -d ' ') + $(count '^pull\|^run\|^image prune' "$PODMAN_LOG") + $(count '.' "$PURGE_LOG")))" "0"

run_update --rollback den-atlas
check "--rollback also refuses the nested type-wide override before selecting history" "$RC" "1"

# Type-wide and dash-truncated directories participate too, not only the exact unit directory.
reset
pin_all "$DIGEST_A"
mkdir -p "$QUADLET/container.d"
printf '[Container]\nImage=ghcr.io/oxyc/everything:local\n' > "$QUADLET/container.d/90-local-image.conf"
run_update den-atlas
check "a later type-wide Image override is also refused" "$RC" "1"
check "the type-wide refusal leaves the unit alone" "$(pinned_now den-atlas)" "$DIGEST_A"

# A same-named drop-in in /run wins before the managed /etc-style tree. It is unsafe even when it
# points at an image itself, and even when it is the conventional /dev/null disabling symlink: in
# both cases Quadlet is not reading the 10-digest.conf den-update reads and writes.
reset
pin_all "$DIGEST_A"
mkdir -p "$RUNTIME_QUADLET/den-atlas.container.d"
printf '[Container]\nImage=ghcr.io/oxyc/den-atlas:runtime-local\n' \
    > "$RUNTIME_QUADLET/den-atlas.container.d/10-digest.conf"
SEARCH_DIRS="$RUNTIME_QUADLET $QUADLET"
run_update den-atlas
check "a higher-root same-name managed-pin replacement is refused" "$RC" "1"
check "the higher-root replacement causes no image work" "$(count '^pull\|^run' "$PODMAN_LOG")" "0"

reset
pin_all "$DIGEST_A"
mkdir -p "$RUNTIME_QUADLET/den-atlas.container.d"
ln -s /dev/null "$RUNTIME_QUADLET/den-atlas.container.d/10-digest.conf"
SEARCH_DIRS="$RUNTIME_QUADLET $QUADLET"
run_update den-atlas
check "a higher-root /dev/null managed-pin shadow is refused" "$RC" "1"
check "the /dev/null shadow leaves the managed pin unchanged" "$(pinned_now den-atlas)" "$DIGEST_A"

# Quadlet ignores non-.conf files, and a /dev/null .conf contains no Image setting. A lower-numbered
# active override is harmless too: 10-digest.conf is merged after it and remains effective.
reset
pin_all "$DIGEST_A"
dropins="$QUADLET/den-atlas.container.d"
for suffix in disabled bak prev '~'; do
    printf '[Container]\nImage=ghcr.io/oxyc/den-atlas:local\n' > "$dropins/90-local-image.conf.$suffix"
done
ln -s /dev/null "$dropins/91-disabled-image.conf"
printf '[Container]\nImage=ghcr.io/oxyc/den-atlas:old-local\n' > "$dropins/05-local-image.conf"
printf '[Service]\nEnvironment=Image=not-a-quadlet-image\n' > "$dropins/92-service-setting.conf"
run_update den-atlas
check "disabled, backup and lower-precedence overrides are harmless" "$RC" "0"
check "harmless override-shaped files do not prevent the managed pin" "$(pinned_now den-atlas)" "$DIGEST_B"

# Recheck after the slow image proof and around daemon-reload/live proof. These fakes create an
# override from inside those external calls, modelling an operator racing the update.
reset
pin_all "$DIGEST_A"
: > "$CTL/override_on_daemon_reload"
: > "$CTL/nested_override"
run_update den-atlas
check "a newly nested override appearing during daemon-reload fails the run" "$RC" "1"
check "the nested daemon-reload race restores the previous managed pin" "$(pinned_now den-atlas)" "$DIGEST_A"
check "the nested daemon-reload race never restarts through the override" "$(count restart "$SYSTEMCTL_LOG")" "0"

reset
pin_all "$DIGEST_A"
: > "$CTL/override_during_live_probe"
: > "$CTL/nested_override"
run_update den-atlas
check "a newly nested override appearing during live proof fails the run" "$RC" "1"
check "the nested live-proof race restores the previous managed pin on disk" "$(pinned_now den-atlas)" "$DIGEST_A"
check "the nested live-proof race does not restart through the override" "$(count restart "$SYSTEMCTL_LOG")" "1"
check "the nested live-proof race neither prunes nor reports success" \
    "$(($(count '^image prune' "$PODMAN_LOG") + $(count 'updated and serving' "$ROOT/out")))" "0"

# --- a good update --------------------------------------------------------------------------------
reset
pin_all "$DIGEST_A"
run_update
check "a good update exits 0" "$RC" "0"
check "a good update pins the new digest" "$(pinned_now den-atlas)" "$DIGEST_B"
check "...for every addon" "$(pinned_now den-embed)" "$DIGEST_B"
check "a good update restarts every unit" "$(count restart "$SYSTEMCTL_LOG")" "6"
check "a good update verifies the exact digest it deploys" \
    "$(count "ghcr.io/oxyc/den-atlas-embed@$DIGEST_B\$" "$COSIGN_LOG")" "1"
# Superseded images are dropped once the new one serves: at ~700 MB a release, keeping them filled the
# 10 GB box within a few releases.
check "a good update prunes unused images" "$(count '^image prune --all --force' "$PODMAN_LOG")" "6"
check "a good update keeps the previous pin for rollback" \
    "$(sed -n 's/^Image=.*@\(sha256:[0-9a-f]*\)$/\1/p' "$QUADLET/den-atlas.container.d/10-digest.conf.prev")" "$DIGEST_A"

# --- the case the whole script exists for: the new image does not serve ---------------------------
reset
pin_all "$DIGEST_A"
: > "$CTL/image_probe_fails"
run_update
check "a broken image fails the run" "$RC" "1"
check "a broken image is NOT pinned" "$(pinned_now den-atlas)" "$DIGEST_A"
check "a broken image does not restart the service" "$(count restart "$SYSTEMCTL_LOG")" "0"
# Nothing is pruned on a failed update: the image to fall back on has to stay local.
check "a broken image prunes nothing" "$(count '^image prune' "$PODMAN_LOG")" "0"
if grep -qi "not deploying" "$ROOT/err" "$ROOT/out" 2>/dev/null; then ok "and says so"; else bad "and says so"; fi

# --- an unsigned image is refused before it is pulled, let alone started with the real env file --------
reset
pin_all "$DIGEST_A"
: > "$CTL/unsigned"
run_update
check "an unsigned image fails the run" "$RC" "1"
check "an unsigned image is NOT pinned" "$(pinned_now den-atlas)" "$DIGEST_A"
check "an unsigned image is not pulled" "$(count '^pull' "$PODMAN_LOG")" "0"
check "an unsigned image never starts a probe" "$(count '^run' "$PODMAN_LOG")" "0"
check "an unsigned image restarts nothing" "$(count restart "$SYSTEMCTL_LOG")" "0"
check "the embed image is trusted only from den-atlas's workflow" \
    "$(countE 'oxyc/den-atlas/.*docker-publish.*ghcr.io/oxyc/den-atlas-embed@' "$COSIGN_LOG")" "1"
if grep -q "REFUSING" "$ROOT/err" 2>/dev/null; then ok "and says so on stderr"; else bad "and says so on stderr"; fi

# --- it proved fine in isolation but died once live: roll back ------------------------------------
reset
pin_all "$DIGEST_A"
: > "$CTL/live_probe_fails"
run_update
check "a live-probe failure fails the run" "$RC" "1"
check "a live-probe failure rolls the pin back" "$(pinned_now den-atlas)" "$DIGEST_A"
# Restart to deploy, then restart again to roll back.
check "a live-probe failure restarts back onto the old digest" "$(count 'restart den-atlas' "$SYSTEMCTL_LOG")" "2"

# --- restart itself fails -------------------------------------------------------------------------
reset
pin_all "$DIGEST_A"
: > "$CTL/restart_fails"
run_update
check "a failed restart fails the run" "$RC" "1"
check "a failed restart rolls the pin back" "$(pinned_now den-atlas)" "$DIGEST_A"

# --- first ever run: there is no previous pin to roll back TO -------------------------------------
reset
: > "$CTL/live_probe_fails"
run_update
check "a first-run failure fails the run" "$RC" "1"
if [ -f "$QUADLET/den-atlas.container.d/10-digest.conf" ]; then
    bad "a first-run failure removes the drop-in entirely"
else
    ok "a first-run failure removes the drop-in entirely"
fi

# --- dry run --------------------------------------------------------------------------------------
reset
pin_all "$DIGEST_A"
run_update --dry-run
check "dry-run exits 0" "$RC" "0"
check "dry-run pulls nothing" "$(count '^pull' "$PODMAN_LOG")" "0"
check "dry-run changes no pin" "$(pinned_now den-atlas)" "$DIGEST_A"
check "dry-run restarts nothing" "$(count restart "$SYSTEMCTL_LOG")" "0"

# --- one addon by name ------------------------------------------------------------------------------
reset
pin_all "$DIGEST_A"
run_update den-embed
check "naming one addon updates it" "$(pinned_now den-embed)" "$DIGEST_B"
check "naming one addon leaves the others alone" "$(pinned_now den-atlas)" "$DIGEST_A"
check "an embed move proves the exact candidate digest before and after restart" \
    "$(count "$DIGEST_B --image-platform linux/amd64$" "$EMBED_PROOF_LOG")" "2"
check "the embed deployment history records its dataset-bound proof identity" \
    "$(count ' update embed-proof-v1:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc$' "$ROOT/state/den-embed.history")" "1"

reset
pin_all "$DIGEST_A"
: > "$CTL/embed_proof_fails"
run_update den-embed
check "same-identity embed byte drift refuses the candidate" "$RC" "1"
check "a candidate without a dataset-bound proof leaves the pin unchanged" "$(pinned_now den-embed)" "$DIGEST_A"
check "a candidate without a dataset-bound proof never restarts" "$(count restart "$SYSTEMCTL_LOG")" "0"
check "the refusal gives the dataset sync recovery command" "$(count 'run atlas-dataset-sync' "$ROOT/err")" "1"

reset
pin_all "$DIGEST_A"
: > "$CTL/embed_proof_empty"
run_update den-embed
check "an interrupted proof with no identity is refused" "$(pinned_now den-embed)" "$DIGEST_A"

reset
pin_all "$DIGEST_A"
: > "$CTL/embed_wrong_platform"
run_update den-embed
check "a non-native candidate platform is refused" "$(pinned_now den-embed)" "$DIGEST_A"

reset
pin_all "$DIGEST_A"
: > "$CTL/embed_contract_wrong"
run_update den-embed
check "an embed image with the wrong vector contract is refused" "$RC" "1"
check "a wrong-contract embed image is not pinned" "$(pinned_now den-embed)" "$DIGEST_A"
if grep -q 'wrong embedding contract' "$ROOT/err"; then
    ok "and the refusal names the embedding contract"
else
    bad "and the refusal names the embedding contract"
fi

# --- a hold keeps the UNATTENDED run off an addon, and only that run ----------------------------------
# den-embed moved on the weekly rebuild and started returning different vectors for identical input, so
# live queries scored against a corpus embedded by the previous build (den-dataset#21). The hold removes
# the path that did it — the timer's argument-less run — without locking the addon.
reset
pin_all "$DIGEST_A"
hold den-embed "pinned to the shipped corpus; re-embed before moving it"
run_update
check "a held addon is not updated unattended" "$(pinned_now den-embed)" "$DIGEST_A"
check "a hold does not fail the run" "$RC" "0"
check "a hold leaves every other addon updating" "$(pinned_now den-atlas)" "$DIGEST_B"
check "the hold reason is logged" \
    "$(grep -c 're-embed before moving it' "$ROOT/out" "$ROOT/err" 2>/dev/null | awk -F: '{s+=$2} END {print (s>0)?1:0}')" "1"

reset
pin_all "$DIGEST_A"
hold den-embed "pinned to the shipped corpus"
run_update den-embed
check "naming a held addon updates it anyway" "$(pinned_now den-embed)" "$DIGEST_B"

# --- an unresolvable digest fails the run, and changes nothing ----------------------------------------
# It used to exit 0 on the theory that a registry blip is not the box's fault. That same path is what
# a lookup that can NEVER succeed takes, and it kept den-atlas un-updated for weeks behind a unit that
# reported success nightly. A blip fails one tick and clears on the next.
reset
pin_all "$DIGEST_A"
: > "$CTL/registry_fails"
run_update
check "an unreachable registry fails the run" "$RC" "1"
check "an unreachable registry changes nothing" "$(pinned_now den-atlas)" "$DIGEST_A"
check "an unreachable registry restarts nothing" "$(count restart "$SYSTEMCTL_LOG")" "0"

# --- a failing pull ----------------------------------------------------------------------------------
reset
pin_all "$DIGEST_A"
: > "$CTL/pull_fails"
run_update
check "a failed pull fails the run" "$RC" "1"
check "a failed pull changes no pin" "$(pinned_now den-atlas)" "$DIGEST_A"
check "a failed pull starts no probe" "$(count '^run' "$PODMAN_LOG")" "0"

# --- the probe must not be able to write to live data ------------------------------------------------
reset
pin_all "$DIGEST_A"
run_update
if grep -q 'atlas-data:/app/data:ro' "$PODMAN_LOG"; then
    ok "the probe mounts the dataset read-only"
else
    bad "the probe mounts the dataset read-only"
fi
# atlas's TMDB vote/credit seed lives in its cache; without it every TMDB-ranking atlas probes as
# `votes_unusable` and is refused while the live unit is fine.
if grep -q 'atlas-cache:/cache:ro' "$PODMAN_LOG" && grep -q 'CACHE_DIR=/cache' "$PODMAN_LOG"; then
    ok "the probe mounts atlas's cache read-only, where the unit keeps it"
else
    bad "the probe mounts atlas's cache read-only, where the unit keeps it"
fi
# NOT `--network none`: it makes the `-p` publish inert, so the probe could never reach the container and
# every image was rejected as broken. The assertion used to be the opposite of this, which is exactly how
# a gate that passed nothing kept a green suite — it checked the flag, not that the probe worked.
if grep -E '^run .*-p ' "$PODMAN_LOG" | grep -q -- '--network none'; then
    bad "an HTTP probe must not use --network none (it makes -p inert; nothing can reach the container)"
else
    ok "HTTP probes do not use --network none"
fi
# Each probe container publishes the port ITS addon listens on. It was 8080 for everything, which is
# right for atlas and embed and leaves a hearth probe knocking on a port nothing binds.
if grep -qE '^run .*-p 127\.0\.0\.1:[0-9]+:8080 ghcr\.io/oxyc/den-atlas@' "$PODMAN_LOG" \
    && grep -qE '^run .*-p 127\.0\.0\.1:[0-9]+:8090 ghcr\.io/oxyc/den-hearth@' "$PODMAN_LOG"; then
    ok "each probe publishes its own addon's port"
else
    bad "each probe publishes its own addon's port"
fi
if grep -qE '^run .*--network den' "$PODMAN_LOG"; then
    bad "the probe must not join den.network — it has to be isolated from the live services"
else
    ok "the probe stays off den.network"
fi

# --- the atlas probe sees a store it cannot read -------------------------------------------------
# `store_unusable` was added so THIS gate could refuse an atlas that cannot read the store, and for a
# while it could not: the flag is written when the index loads, the index loads lazily on the first
# /index request, and the probe only ever asked /health — which a freshly started atlas answers `ok`.
reset
pin_all "$DIGEST_A"
: > "$CTL/atlas_store_unusable"
run_update den-atlas
check "an atlas whose store will not read is refused" "$([ "$RC" != 0 ] && echo refused)" "refused"
check "and it is refused for the store, not for /health" \
  "$(count 'store_unusable' "$ROOT/err")" "1"
check "the probe forced the index to load first" \
  "$(count '/index/similar/' "$CURL_LOG")" "1"
check "the bad image is not pinned" "$(pinned_now den-atlas)" "$DIGEST_A"
rm -f "$CTL/atlas_store_unusable" "$CTL/atlas_index_loaded"

# The same probe must PASS a healthy atlas, or it is a gate that rejects everything.
reset
pin_all "$DIGEST_A"
run_update den-atlas
check "a healthy atlas still passes" "$RC" "0"
check "and its new digest is pinned" "$(pinned_now den-atlas)" "$DIGEST_B"

# --- an addon that is off on this box is left alone ------------------------------------------------
# den-mcp without the MCP connector configured has no origin and would not start, so probing a new image of it
# could only fail — and fail every night. With render-env.sh's marker absent it is skipped, even when named.
reset
pin_all "$DIGEST_A"
rm -f "$ROOT/env/den-mcp.enabled"
run_update
check "an addon that is off does not fail the run" "$RC" "0"
check "an addon that is off is not pulled or pinned" "$(pinned_now den-mcp)" "$DIGEST_A"
check "an addon that is off is not restarted" "$(count 'restart den-mcp' "$SYSTEMCTL_LOG")" "0"
check "every other addon still updates" "$(pinned_now den-atlas)" "$DIGEST_B"
check "and it says why" "$(count 'MCP connector is not configured' "$ROOT/out")" "1"
reset
pin_all "$DIGEST_A"
rm -f "$ROOT/env/den-mcp.enabled"
run_update den-mcp
check "naming it while it is off changes nothing either" "$(pinned_now den-mcp)" "$DIGEST_A"
check "and does not fail" "$RC" "0"

# --- den-edge answers the Cast host with the Cast page alone ---------------------------------------
# den-edge replaced den-cast (den-edge#569). The Cast host is public and outside Access, so an image that answers it
# as den-edge must never be pinned.
reset
pin_all "$DIGEST_A"
printf 'CAST_ORIGIN=https://cast.example\n' > "$ROOT/env/den-edge.env"
run_update den-edge
check "an image answering the Cast host as den-edge fails the run" "$RC" "1"
check "and is NOT pinned" "$(pinned_now den-edge)" "$DIGEST_A"
check "and is not restarted into" "$(count 'restart den-edge' "$SYSTEMCTL_LOG")" "0"
reset
pin_all "$DIGEST_A"
printf 'CAST_ORIGIN=https://cast.example\n' > "$ROOT/env/den-edge.env"
: > "$CTL/edge_serves_cast"
run_update den-edge
check "an image serving the Cast page there updates" "$(pinned_now den-edge)" "$DIGEST_B"
check "and nothing else moves" "$(pinned_now den-atlas)" "$DIGEST_A"
reset
pin_all "$DIGEST_A"
run_update den-edge
check "without a Cast origin den-edge updates as before" "$(pinned_now den-edge)" "$DIGEST_B"

# --- a signed Reel update is a prepare/commit transaction -----------------------------------------
reset
pin_all "$DIGEST_A"
printf 'REEL_DIRECT_ENABLED=1\n' > "$ROOT/env/den-public-listener.env"
run_update den-hearth
check "a signed Reel update succeeds" "$RC" "0"
check "a signed Reel update withdraws before backend replacement" "$(sed -n '1p' "$ROLLOUT_LOG")" "prepare"
check "a signed Reel update validates and republishes afterward" "$(sed -n '2p' "$ROLLOUT_LOG")" "commit"

reset
pin_all "$DIGEST_A"
printf 'REEL_DIRECT_ENABLED=1\n' > "$ROOT/env/den-public-listener.env"
: > "$CTL/live_probe_fails_until_rollback"
: > "$CTL/hearth_old_routes_on_rollback"
run_update den-hearth
check "a failed signed Reel replacement still fails the run" "$([ "$RC" != 0 ] && echo refused)" "refused"
check "a failed signed Reel replacement restores the old pin" "$(pinned_now den-hearth)" "$DIGEST_A"
check "rollback refuses a previous Hearth that restores retired standalone routes" \
    "$(count '/scout/manifest.json$' "$CTL/hearth_retired_route_hits")" "2"
check "rollback does not weaken the candidate's strict route proof" \
    "$(countE '^http://127\.0\.0\.1:[0-9]+/reel/manifest\.json$' "$CURL_LOG")" "1"
check "an unproved rollback leaves the old Reel route withdrawn" "$(count '^commit$' "$ROLLOUT_LOG")" "0"
check "the durable Reel gate remains pending after an unproved rollback" "$([ -f "$ROOT/reel-pending" ] && echo pending)" "pending"

# The other rollback branch (the replacement could not restart at all) applies the same strict proof and keeps
# Reel withdrawn when the restored previous image violates the retired-route contract.
reset
pin_all "$DIGEST_A"
printf 'REEL_DIRECT_ENABLED=1\n' > "$ROOT/env/den-public-listener.env"
: > "$CTL/restart_fails_once"
: > "$CTL/hearth_old_routes_on_rollback"
run_update den-hearth
check "a failed Hearth restart restores the old pin" "$(pinned_now den-hearth)" "$DIGEST_A"
check "the restart-failure rollback refuses the retired standalone routes" \
    "$(count '/scout/manifest.json$' "$CTL/hearth_retired_route_hits")" "2"
check "the restart-failure rollback does not republish Reel" "$(count '^commit$' "$ROLLOUT_LOG")" "0"

reset
pin_all "$DIGEST_A"
printf 'REEL_DIRECT_ENABLED=1\n' > "$ROOT/env/den-public-listener.env"
: > "$CTL/rollout_commit_fails"
run_update den-hearth
check "a validator/publication failure fails the Reel update" "$([ "$RC" != 0 ] && echo refused)" "refused"
check "a validator/publication failure still prepared the durable gate" "$(sed -n '1p' "$ROLLOUT_LOG")" "prepare"
check "a validator/publication failure never retries an unproved publish" "$(count '^commit$' "$ROLLOUT_LOG")" "1"
rm -f "$CTL/rollout_commit_fails"
: > "$ROLLOUT_LOG"; : > "$SYSTEMCTL_LOG"
run_update den-hearth
check "an unchanged digest retries a pending safe publication" "$RC" "0"
check "pending publication recovery validates once" "$(count '^commit$' "$ROLLOUT_LOG")" "1"
check "pending publication recovery does not restart the backend" "$(count restart "$SYSTEMCTL_LOG")" "0"

# --- Cloudflare: a release that changes what atlas says purges its cached answers ----------------
reset
pin_all "$DIGEST_A"
run_update den-atlas
check "an atlas deploy purges the atlas tag" "$(count '^atlas$' "$PURGE_LOG")" "1"
check "after it is serving, not before" "$(count restart "$SYSTEMCTL_LOG")" "1"
reset
pin_all "$DIGEST_A"
run_update den-hearth
check "a Hearth deploy purges its contractual reel tag" "$(count '^reel$' "$PURGE_LOG")" "1"
check "and does not discover it through the retired Reel manifest" \
    "$(countE '^http://127\.0\.0\.1:[0-9]+/reel/manifest\.json$' "$CURL_LOG")" "2"

# A service's tags are its own to name: den-update asks the live service, so one that has no tag is not purged.
reset
pin_all "$DIGEST_A"
run_update den-embed
check "a service that names no tag is not purged" "$(count '[a-z]' "$PURGE_LOG")" "0"

# den-edge's proxies cache other people's data, which its release does not change.
reset
pin_all "$DIGEST_A"
run_update den-edge
check "a den-edge deploy purges nothing" "$(count '[a-z]' "$PURGE_LOG")" "0"
check "but still retries what is owed" "$(count '^$' "$PURGE_LOG")" "1"

# A deploy that could not purge stands, but the run fails so it shows, and the next run retries.
reset
pin_all "$DIGEST_A"
: > "$CTL/purge_fails"
run_update den-atlas
check "a failed purge fails the run" "$([ "$RC" != 0 ] && echo failed)" "failed"
check "but keeps the deploy" "$(pinned_now den-atlas)" "$DIGEST_B"
check "and says the purge is owed" "$(count 'purge owed: atlas' "$ROOT/out")" "1"

# The quiet daily tick retries an owed purge too; a dry run touches nothing.
reset
pin_all "$DIGEST_B"
run_update
check "a no-op tick retries owed purges" "$(count '^$' "$PURGE_LOG")" "1"
reset
pin_all "$DIGEST_A"
run_update --dry-run
check "a dry run purges nothing" "$(count '' "$PURGE_LOG")" "0"

# --- den-hearth: Scout, Reel, Subtitles and Remux, an ordinary unit --------------------------------------------
# The unattended run updates it like any other, and it takes no hold.
reset
pin_all "$DIGEST_A"
run_update
check "the unattended run updates den-hearth" "$(pinned_now den-hearth)" "$DIGEST_B"

# Live: it restarts, is probed on :8090 AND each own port, and Reel's tag is purged.
reset
pin_all "$DIGEST_A"
: > "$ROOT/env/den-hearth.env"
run_update den-hearth
check "den-hearth updates" "$RC" "0"
check "...pinning the new digest" "$(pinned_now den-hearth)" "$DIGEST_B"
check "...and restarts only it" "$(count restart "$SYSTEMCTL_LOG")" "1"
check "...verifying its own repo's workflow" "$(count 'oxyc/den-hearth/.*docker-publish' "$COSIGN_LOG")" "1"
check "...probing every old transport port only for health" \
    "$(countE '^http://127\.0\.0\.1:(8080|8092|8093|8095)/health$' "$CURL_LOG")" "4"
check "...and never requiring a legacy root manifest" \
    "$(countE '^http://127\.0\.0\.1:(8080|8092|8093|8095)/manifest.json$' "$CURL_LOG")" "0"
check "...probing the sole combined manifest" "$(count '/den/manifest.json$' "$CURL_LOG")" "2"
check "...and proving all retired combined-listener install routes absent" \
    "$(countE '^http://127\.0\.0\.1:[0-9]+/(scout|reel|subs)/(manifest\.json|configure)$' "$CURL_LOG")" "12"
check "...making no obsolete post-deploy /reel manifest request" \
    "$(countE '^http://127\.0\.0\.1:[0-9]+/reel/manifest\.json$' "$CURL_LOG")" "2"
check "its contractual Reel cache tag is purged exactly once" "$(count '^reel$' "$PURGE_LOG")" "1"
if grep -qE '^run .*-p 127\.0\.0\.1:[0-9]+:8090 ghcr\.io/oxyc/den-hearth@' "$PODMAN_LOG"; then
    ok "the probe publishes hearth's port"
else
    bad "the probe publishes hearth's port"
fi
if grep -q -- "--env-file $ROOT/env/den-hearth.env" "$PODMAN_LOG"; then
    ok "the probe starts with hearth's own env file"
else
    bad "the probe starts with hearth's own env file"
fi
if grep -q -- "--secret" "$PODMAN_LOG"; then
    bad "a unit without a secrets drop-in starts its probe with no secrets"
else
    ok "a unit without a secrets drop-in starts its probe with no secrets"
fi

# The secrets render-env.sh keeps out of the env file reach the probe as they reach the unit.
reset
pin_all "$DIGEST_A"
printf '%s\n' '[Container]' 'Secret=den-hearth_SCOUT_CONFIG_KEY,type=env,target=SCOUT_CONFIG_KEY' \
    'Secret=den-hearth_REEL_PLAY_SECRET,type=env,target=REEL_PLAY_SECRET' > "$QUADLET/den-hearth.container.d/40-secrets.conf"
run_update den-hearth
check "den-hearth updates with secrets" "$RC" "0"
if grep -qE -- "^run .*--secret den-hearth_SCOUT_CONFIG_KEY,type=env,target=SCOUT_CONFIG_KEY --secret den-hearth_REEL_PLAY_SECRET,type=env,target=REEL_PLAY_SECRET .*ghcr\.io/oxyc/den-hearth@" "$PODMAN_LOG"; then
    ok "the probe starts with the unit's secrets"
else
    bad "the probe starts with the unit's secrets"
fi
# The probe container is on its own network: its four own-port listeners are published on ephemeral LOOPBACK ports, never
# on host 8080/8092/8093/8095, which the live unit holds.
for inner in 8080 8092 8093 8095; do
    if grep -qE "^run .*-p 127\\.0\\.0\\.1:[0-9]+:$inner " "$PODMAN_LOG"; then
        ok "the probe reaches hearth's :$inner listener through a loopback port"
    else
        bad "the probe reaches hearth's :$inner listener through a loopback port"
    fi
done
if grep -E '^run ' "$PODMAN_LOG" | grep -qE -- '(^| )-p (0\.0\.0\.0:)?(8080|8092|8093|8095|8090):'; then
    bad "the probe binds no host port of the live unit"
else
    ok "the probe binds no host port of the live unit"
fi

# The own-port listeners can be turned off for the probe (DEN_HEARTH_LEGACY=off): HEARTH_*_PORT=0 inside the container,
# nothing published for them, only :8090 probed.
reset
pin_all "$DIGEST_A"
LEGACY_MODE=off
run_update den-hearth
LEGACY_MODE=on
check "with the own-port listeners off the image proof skips them (their answers are not read)" "$(count 'new image proved' "$ROOT/out")" "1"
check "...starting the container with them disabled" "$(count 'HEARTH_SCOUT_PORT=0 -e HEARTH_REEL_PORT=0 -e HEARTH_SUBS_PORT=0 -e HEARTH_REMUX_PORT=0' "$PODMAN_LOG")" "1"
check "...and publishing none of them" "$(countE ' -p 127\.0\.0\.1:[0-9]+:(8080|8092|8093|8095) ' "$PODMAN_LOG")" "0"

# The combined addon must identify itself and name its release.
reset
pin_all "$DIGEST_A"
: > "$CTL/hearth_manifest_wrong_id"
run_update den-hearth
check "an image whose sole manifest does not identify Hearth is refused" "$([ "$RC" != 0 ] && echo refused)" "refused"
check "...and not pinned" "$(pinned_now den-hearth)" "$DIGEST_A"
check "...naming the combined manifest" "$(count '/den/manifest.json said:' "$ROOT/err")" "1"

reset
pin_all "$DIGEST_A"
: > "$CTL/hearth_manifest_no_version"
run_update den-hearth
check "an image whose sole manifest has no release is refused" "$([ "$RC" != 0 ] && echo refused)" "refused"
check "...and not pinned" "$(pinned_now den-hearth)" "$DIGEST_A"

# An old standalone installer reappearing is a contract regression even when its body looks valid.
reset
pin_all "$DIGEST_A"
: > "$CTL/hearth_old_route_present"
run_update den-hearth
check "an image that restores a retired per-service installer is refused" "$([ "$RC" != 0 ] && echo refused)" "refused"
check "...and not pinned" "$(pinned_now den-hearth)" "$DIGEST_A"

reset
pin_all "$DIGEST_A"
: > "$CTL/hearth_login_accepts_wrong_key"
run_update den-hearth
check "an image whose Remux login accepts a wrong key is refused" "$([ "$RC" != 0 ] && echo refused)" "refused"
check "...and not pinned" "$(pinned_now den-hearth)" "$DIGEST_A"

# One of hearth's own ports not answering after the restart rolls the update back.
reset
pin_all "$DIGEST_A"
: > "$CTL/own_port_down_8093"
run_update den-hearth
check "a den-hearth whose Subtitles port is down is rolled back" "$(pinned_now den-hearth)" "$DIGEST_A"
check "...and the run fails" "$([ "$RC" != 0 ] && echo failed)" "failed"

# It serves Reel's public direct-media routes, so a den-hearth update goes through the withdraw/republish gate.
reset
pin_all "$DIGEST_A"
printf 'REEL_DIRECT_ENABLED=1\n' > "$ROOT/env/den-public-listener.env"
run_update den-hearth
check "a den-hearth update withdraws Reel's public route first" "$(sed -n '1p' "$ROLLOUT_LOG")" "prepare"
check "...and republishes it after" "$(sed -n '2p' "$ROLLOUT_LOG")" "commit"

# The live probe on its own.
reset
RC=0
DEN_QUADLET_DIR="$QUADLET" DEN_ENV_DIR="$ROOT/env" DEN_PROBE_TIMEOUT=1 DEN_PROBE_INTERVAL=1 DEN_NOW="$BIN/now" DEN_SLEEP="$BIN/sleep" sh "$SCRIPT" --probe-hearth >/dev/null 2>&1 || RC=$?
check "--probe-hearth passes on a healthy hearth" "$RC" "0"
: > "$CTL/own_port_down_8095"
RC=0
DEN_QUADLET_DIR="$QUADLET" DEN_ENV_DIR="$ROOT/env" DEN_PROBE_TIMEOUT=1 DEN_PROBE_INTERVAL=1 DEN_NOW="$BIN/now" DEN_SLEEP="$BIN/sleep" sh "$SCRIPT" --probe-hearth >/dev/null 2>&1 || RC=$?
check "...and fails when a service's own port is down" "$([ "$RC" != 0 ] && echo failed)" "failed"

# One service failing inside hearth makes /health degraded; that image must not go live.
reset
pin_all "$DIGEST_A"
: > "$CTL/hearth_degraded"
run_update den-hearth
check "a degraded den-hearth is refused" "$([ "$RC" != 0 ] && echo refused)" "refused"
check "...and not pinned" "$(pinned_now den-hearth)" "$DIGEST_A"
check "...nor restarted" "$(count restart "$SYSTEMCTL_LOG")" "0"
check "...naming the service that failed" "$(count 'ffmpeg_unavailable' "$ROOT/err")" "1"

reset
pin_all "$DIGEST_A"
: > "$CTL/hearth_split_release"
run_update den-hearth
check "a startup line naming different releases is refused" "$([ "$RC" != 0 ] && echo refused)" "refused"
check "...and not pinned" "$(pinned_now den-hearth)" "$DIGEST_A"

# --- the controller has no TCP API: prove its CLI contract and the Hearth workflow signature ----------------------
reset
pin_all "$DIGEST_A"
run_update den-hearth-controller
check "the controller update succeeds" "$RC" "0"
check "a named controller update does not also select Hearth" \
    "$(count '/manifests/latest$' "$CURL_LOG")" "1"
check "the controller image is signed by Hearth's workflow" \
    "$(countE 'oxyc/den-hearth/.*docker-publish.*ghcr.io/oxyc/den-hearth-controller@' "$COSIGN_LOG")" "1"
check "the controller candidate runs its health CLI without network" \
    "$(countE '^run .*--network none .*ghcr.io/oxyc/den-hearth-controller@.* health$' "$PODMAN_LOG")" "1"
check "the controller candidate receives no live state" "$(count 'apple-tv-controller:/state' "$PODMAN_LOG")" "0"
check "the live controller requires a running heartbeat" \
    "$(count '^exec den-hearth-controller den-hearth-controller health --require-running$' "$PODMAN_LOG")" "1"

reset
pin_all "$DIGEST_A"
rm -f "$ROOT/controller-state/enabled"
run_update den-hearth-controller
check "a controller awaiting enrollment is still verified and pinned" "$(pinned_now den-hearth-controller)" "$DIGEST_B"
check "an unenrolled controller is not started" "$(count 'restart den-hearth-controller' "$SYSTEMCTL_LOG")" "0"
check "the unenrolled update tells the operator how to continue" "$(count 'den-hearth-controller-setup enroll' "$ROOT/out")" "1"

# --- going back: --history, --rollback, --to ---------------------------------------------------------
DIGEST_C="sha256:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"
DIGEST_D="sha256:dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd"
history_lines() { count '' "$ROOT/state/$1.history"; }
clear_logs() { : > "$PODMAN_LOG"; : > "$SYSTEMCTL_LOG"; : > "$CURL_LOG"; : > "$COSIGN_LOG"; : > "$PURGE_LOG"; }

# An old history proof is evidence, not a waiver: rollback reruns the exact byte proof against the dataset
# mounted now, even while the signature service is offline.
reset
pin_all "$DIGEST_A"
printf '%s 1.0.0\n%s 1.1.0\n%s 1.2.0\n' "$DIGEST_A" "$DIGEST_B" "$DIGEST_C" > "$CTL/versions"
echo "$DIGEST_B" > "$CTL/remote_digest"; run_update den-embed
echo "$DIGEST_C" > "$CTL/remote_digest"; run_update den-embed
clear_logs; : > "$EMBED_PROOF_LOG"; : > "$CTL/cosign_unreachable"; : > "$CTL/embed_proof_fails"
run_update --rollback den-embed
check "offline rollback refuses a proof stale for the current corpus" "$RC" "1"
check "a stale rollback proof leaves the current embed pin unchanged" "$(pinned_now den-embed)" "$DIGEST_C"
check "a stale rollback proof does not restart the service" "$(count restart "$SYSTEMCTL_LOG")" "0"
rm -f "$CTL/embed_proof_fails"
clear_logs; : > "$EMBED_PROOF_LOG"
run_update --rollback den-embed
check "offline rollback succeeds after the candidate proves the current corpus" "$RC" "0"
check "the compatible offline rollback pins the prior digest" "$(pinned_now den-embed)" "$DIGEST_B"
check "offline rollback reruns candidate and live byte proofs" \
    "$(count "$DIGEST_B --image-platform linux/amd64$" "$EMBED_PROOF_LOG")" "2"

# den-edge deployed A (1.0.0) and then B (1.1.0) through ordinary updates.
two_releases() {
    reset
    printf '%s 1.0.0\n%s 1.1.0\n%s 1.2.0\n%s 1.1.0\n' "$DIGEST_A" "$DIGEST_B" "$DIGEST_C" "$DIGEST_D" > "$CTL/versions"
    echo "$DIGEST_A" > "$CTL/remote_digest"; run_update den-edge
    echo "$DIGEST_B" > "$CTL/remote_digest"; run_update den-edge
    clear_logs
}

two_releases
check "every proved update is recorded" "$(history_lines den-edge)" "2"
check "...with its version" "$(count " $DIGEST_B 1.1.0 update\$" "$ROOT/state/den-edge.history")" "1"
check "the previous image is kept in local storage" "$(count 'den-update-keep-den-edge-aaaaaaaaaaaa' "$CTL/keep_containers")" "1"
run_update --history den-edge
check "--history exits 0" "$RC" "0"
check "--history marks the pinned release" "$(countE "^\\* .* 1\\.1\\.0 +update +$DIGEST_B\$" "$ROOT/out")" "1"
check "--history lists the earlier one" "$(countE "^  .* 1\\.0\\.0 +update +$DIGEST_A\$" "$ROOT/out")" "1"
check "--history changes nothing" "$(($(count '' "$PODMAN_LOG") + $(count '' "$SYSTEMCTL_LOG")))" "0"

run_update --rollback den-edge
check "--rollback exits 0" "$RC" "0"
check "--rollback pins the previous release" "$(pinned_now den-edge)" "$DIGEST_A"
check "--rollback re-verifies its signature" "$(count "ghcr.io/oxyc/den-edge@$DIGEST_A\$" "$COSIGN_LOG")" "1"
check "--rollback needs no pull when the image was kept" "$(count '^pull' "$PODMAN_LOG")" "0"
check "--rollback proves the image before restarting" "$(count '^run .*ghcr.io/oxyc/den-edge@' "$PODMAN_LOG")" "1"
check "--rollback restarts only the unit" "$(count restart "$SYSTEMCTL_LOG")" "1"
check "--rollback retries an owed purge" "$(count '^$' "$PURGE_LOG")" "1"
check "--rollback is recorded" "$(count " $DIGEST_A 1.0.0 rollback\$" "$ROOT/state/den-edge.history")" "1"
check "--rollback remembers what it left" "$(count "^$DIGEST_B 1.1.0\$" "$ROOT/state/den-edge.rejected")" "1"

# The unattended run must not put the release back the next morning, nor its weekly rebuild.
clear_logs
run_update
check "the release rolled back from is not redeployed" "$(pinned_now den-edge)" "$DIGEST_A"
check "...and is not even pulled" "$(count 'den-edge@' "$PODMAN_LOG")" "0"
check "...which is not a failure" "$RC" "0"
check "...and says why" "$(count 'den-edge: .*rolled back from' "$ROOT/out")" "1"
echo "$DIGEST_D" > "$CTL/remote_digest"; clear_logs
run_update den-edge
check "a rebuild of the version rolled back from is not deployed" "$(pinned_now den-edge)" "$DIGEST_A"
check "...nor restarted into" "$(count restart "$SYSTEMCTL_LOG")" "0"
check "...and is remembered, so the next run does not pull it" "$(count "^$DIGEST_D 1.1.0\$" "$ROOT/state/den-edge.rejected")" "1"
echo "$DIGEST_C" > "$CTL/remote_digest"; clear_logs
run_update den-edge
check "the next release deploys as normal" "$(pinned_now den-edge)" "$DIGEST_C"

# Back again with --rollback from C: B was rolled back from, so the target is A.
clear_logs
run_update --rollback den-edge
check "--rollback skips a release that was rolled back from" "$(pinned_now den-edge)" "$DIGEST_A"

# --to a release by its version, here one that was rolled back from: deliberate, so it clears that.
printf '1.1.0 %s\n' "$DIGEST_B" > "$CTL/tags"; clear_logs
run_update --to den-edge v1.1.0
check "--to a version deploys its digest" "$(pinned_now den-edge)" "$DIGEST_B"
check "--to resolves the release tag in the registry" "$(count '/manifests/1.1.0$' "$CURL_LOG")" "1"
check "--to verifies the signature like an update" \
    "$(countE 'oxyc/den-edge/\\\.github/workflows/docker-publish.*ghcr.io/oxyc/den-edge@sha256:b+$' "$COSIGN_LOG")" "1"
check "--to clears the rejection of where it went" "$(count '1.1.0' "$ROOT/state/den-edge.rejected")" "0"
check "--to is recorded" "$(count " $DIGEST_B 1.1.0 to\$" "$ROOT/state/den-edge.history")" "1"

# --to a release this box never ran: pulled, proved and deployed like any update.
reset
pin_all "$DIGEST_A"
printf '0.9.0 %s\n' "$DIGEST_C" > "$CTL/tags"
run_update --to den-edge 0.9.0
check "--to a never-deployed release succeeds" "$RC" "0"
check "...pinning it" "$(pinned_now den-edge)" "$DIGEST_C"
check "...pulling it by digest" "$(count "^pull -q ghcr.io/oxyc/den-edge@$DIGEST_C\$" "$PODMAN_LOG")" "1"
check "...and leaving every other unit alone" "$(count restart "$SYSTEMCTL_LOG")" "1"

# --to a den-atlas release purges atlas's cached answers, as an update does.
reset
pin_all "$DIGEST_A"
printf '0.9.0 %s\n' "$DIGEST_C" > "$CTL/tags"
run_update --to den-atlas 0.9.0
check "--to den-atlas purges the atlas tag" "$(count '^atlas$' "$PURGE_LOG")" "1"

# A hand-picked Hearth must be at or above the oldest safe release and pass the same strict proof as an update.
reset
pin_all "$DIGEST_A"
printf '1.7.65 %s\n' "$DIGEST_C" > "$CTL/tags"
printf '%s 1.7.65\n' "$DIGEST_C" > "$CTL/versions"
: > "$CTL/hearth_old_route_present"
run_update --to den-hearth 1.7.65
check "a Hearth older than the safe boundary is refused" "$(pinned_now den-hearth)" "$DIGEST_A"
check "...before it is probed or restarted" "$(($(count '^run ' "$PODMAN_LOG") + $(count restart "$SYSTEMCTL_LOG")))" "0"
check "...with an actionable safe-boundary message" "$(count 'oldest supported rollback is 1.7.66@sha256:a8de08db' "$ROOT/err")" "1"

reset
pin_all "$DIGEST_A"
printf '1.7.67 %s\n' "$DIGEST_C" > "$CTL/tags"
printf '%s 1.7.67\n' "$DIGEST_C" > "$CTL/versions"
: > "$CTL/hearth_old_route_present"
run_update --to den-hearth 1.7.67
check "a newer Hearth still fails when a retired standalone route returns" "$(pinned_now den-hearth)" "$DIGEST_A"
check "...without restarting the service" "$(count restart "$SYSTEMCTL_LOG")" "0"

reset
pin_all "$DIGEST_A"
printf '1.7.66 %s\n' "$DIGEST_C" > "$CTL/tags"
printf '%s 1.7.66\n' "$DIGEST_C" > "$CTL/versions"
run_update --to den-hearth 1.7.66
check "a rebuilt image at the exact safe-boundary version is refused" "$(pinned_now den-hearth)" "$DIGEST_A"
check "...because only the recorded boundary digest is accepted" "$(count 'oldest supported rollback is 1.7.66@sha256:a8de08db' "$ROOT/err")" "1"

HEARTH_MIN_DIGEST="sha256:a8de08db0a3b92afe011d974205953feacb965b39c79d097d4daf093adc2164d"
reset
pin_all "$DIGEST_A"
printf '1.7.66 %s\n' "$HEARTH_MIN_DIGEST" > "$CTL/tags"
printf '%s 1.7.66\n' "$HEARTH_MIN_DIGEST" > "$CTL/versions"
run_update --to den-hearth 1.7.66
check "the recorded safe-boundary digest passes when its strict contract holds" "$(pinned_now den-hearth)" "$HEARTH_MIN_DIGEST"
check "the candidate and live proofs cover every /den/migrate method" "$(count '/den/migrate$' "$CURL_LOG")" "6"

# --- refusals: nothing unsigned, unknown or invalid is deployed --------------------------------------
reset
pin_all "$DIGEST_A"
run_update --to den-edge 9.9.9
check "--to an unpublished version fails" "$([ "$RC" != 0 ] && echo refused)" "refused"
check "...changing nothing" "$(($(count '' "$PODMAN_LOG") + $(count '' "$SYSTEMCTL_LOG") + $(count '' "$COSIGN_LOG")))" "0"

reset
pin_all "$DIGEST_A"
echo "$DIGEST_C" > "$CTL/unsigned_digests"
run_update --to den-edge "$DIGEST_C"
check "--to an unknown, unsigned digest is refused" "$([ "$RC" != 0 ] && echo refused)" "refused"
check "...before it is pulled or started" "$(count '^pull\|^run' "$PODMAN_LOG")" "0"
check "...and nothing restarts" "$(count restart "$SYSTEMCTL_LOG")" "0"
check "...and the pin stays" "$(pinned_now den-edge)" "$DIGEST_A"

reset
pin_all "$DIGEST_A"
printf '0.9.0 %s\n' "$DIGEST_C" > "$CTL/tags"
echo "$DIGEST_C" > "$CTL/unsigned_digests"
run_update --to den-edge 0.9.0
check "--to an unsigned release is refused" "$(pinned_now den-edge)" "$DIGEST_A"

# Cosign unreachable: a digest never verified here has no record to fall back on.
reset
pin_all "$DIGEST_A"
printf '0.9.0 %s\n' "$DIGEST_C" > "$CTL/tags"
: > "$CTL/cosign_unreachable"
run_update --to den-edge 0.9.0
check "with cosign unreachable a never-verified release is refused" "$(pinned_now den-edge)" "$DIGEST_A"
check "...and not pulled" "$(count '^pull' "$PODMAN_LOG")" "0"

# ...while a rollback to a digest this box verified and deployed rests on that record.
two_releases
: > "$CTL/cosign_unreachable"
run_update --rollback den-edge
check "with cosign unreachable a recorded digest still rolls back" "$(pinned_now den-edge)" "$DIGEST_A"
check "...saying it relied on the record" "$(count 'passed it on this box' "$ROOT/out")" "1"

# A box from before the history: --rollback falls back to the previous managed pin, verified now only.
reset
pin_all "$DIGEST_A"
run_update den-edge
check "an update on a box without history records only what it deployed" "$(history_lines den-edge)" "1"
clear_logs
: > "$CTL/cosign_unreachable"
run_update --rollback den-edge
check "the previous pin without a record needs a live signature check" "$(pinned_now den-edge)" "$DIGEST_B"
rm -f "$CTL/cosign_unreachable"
run_update --rollback den-edge
check "...and rolls back once it passes" "$(pinned_now den-edge)" "$DIGEST_A"
check "...pulling the image back, which was not kept" "$(count "^pull -q ghcr.io/oxyc/den-edge@$DIGEST_A\$" "$PODMAN_LOG")" "1"

reset
pin_existing den-edge "$DIGEST_A"
run_update --rollback den-edge
check "--rollback with nothing earlier fails" "$([ "$RC" != 0 ] && echo refused)" "refused"
check "...and says where to look" "$(count 'nothing earlier to roll back to' "$ROOT/err")" "1"

for bad_args in "--to den-edge latest" "--to den-edge 1.2" "--to den-edge 1.2.3;reboot" "--to den-edge sha256:abc" \
    "--to den-nope 1.2.3" "--rollback" "--rollback den-nope" "--history" "--to den-edge"; do
    reset
    pin_all "$DIGEST_A"
    # shellcheck disable=SC2086 # split on purpose: each case is a list of arguments
    run_update $bad_args
    check "refuses: $bad_args" "$([ "$RC" != 0 ] && echo refused)" "refused"
    check "...touching nothing: $bad_args" \
        "$(($(count '' "$PODMAN_LOG") + $(count '' "$SYSTEMCTL_LOG") + $(count '' "$COSIGN_LOG") + $(count manifests "$CURL_LOG")))" "0"
done

# --- a rollback whose image does not serve changes nothing; one that dies live is undone -------------
two_releases
: > "$CTL/image_probe_fails"
run_update --rollback den-edge
check "a rollback onto an image that does not serve fails" "$([ "$RC" != 0 ] && echo refused)" "refused"
check "...staying on the current release" "$(pinned_now den-edge)" "$DIGEST_B"
check "...without restarting it" "$(count restart "$SYSTEMCTL_LOG")" "0"
check "...or treating the current release as rolled back from" "$(count '' "$ROOT/state/den-edge.rejected")" "0"
check "...or recording a deployment" "$(history_lines den-edge)" "2"

two_releases
: > "$CTL/live_probe_fails"
run_update --rollback den-edge
check "a rollback that fails live is undone" "$(pinned_now den-edge)" "$DIGEST_B"
check "...restarting back onto the current release" "$(count 'restart den-edge' "$SYSTEMCTL_LOG")" "2"

# --- only the last KEEP_PREVIOUS earlier images stay local ------------------------------------------
two_releases
echo "$DIGEST_C" > "$CTL/remote_digest"
run_update den-edge
check "the kept image follows the previous release" "$(count 'den-update-keep-den-edge-bbbbbbbbbbbb' "$CTL/keep_containers")" "1"
check "...held by a container that is created, never started, with no network" \
    "$(countE '^create .*--network none ghcr\.io/oxyc/den-edge@sha256:b+$' "$PODMAN_LOG")" "1"
check "...and the one before it is released for pruning" "$(count 'den-update-keep-den-edge-aaaaaaaaaaaa' "$CTL/keep_containers")" "0"

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
