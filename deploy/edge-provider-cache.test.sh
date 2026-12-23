#!/bin/sh
set -eu

ROOT=$(CDPATH= cd -- "$(dirname "$0")" && pwd)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
PASS=0
FAIL=0

ok() { PASS=$((PASS + 1)); printf 'ok - %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf 'not ok - %s\n' "$1"; }
check() { name=$1; shift; if "$@"; then ok "$name"; else bad "$name"; fi; }

DATA="$TMP/edge-data"
CACHE="$TMP/edge-provider-cache"
SYSTEMCTL_LOG="$TMP/systemctl.log"
SYSTEMCTL_STATE="$TMP/systemctl.state"
FAKE_SYSTEMCTL="$TMP/systemctl"
mkdir -p "$DATA/tmdb" "$DATA/ratings" "$DATA/warnings" "$DATA/skipdb" "$DATA/title-metadata"
printf authoritative > "$DATA/library-log"
printf tmdb > "$DATA/tmdb/detail.json"
printf omdb > "$DATA/ratings/tt1.json"
printf warning > "$DATA/warnings/tt1.json"
printf skip > "$DATA/skipdb/release.json"
printf title > "$DATA/title-metadata/movie-1-tmdb.json"
printf active > "$SYSTEMCTL_STATE"
cat > "$FAKE_SYSTEMCTL" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$SYSTEMCTL_LOG"
case "$1" in
  show)
    printf '%s\n' "${SYSTEMCTL_LOAD_STATE:-loaded}"
    ;;
  is-active)
    quiet=
    shift
    if [ "${1:-}" = --quiet ]; then quiet=1; shift; fi
    state=$(cat "$SYSTEMCTL_STATE")
    [ -n "$quiet" ] || printf '%s\n' "$state"
    [ "$state" = active ]
    ;;
  stop)
    [ "${SYSTEMCTL_FAIL_STOP:-0}" != 1 ] || exit 1
    [ "${SYSTEMCTL_STAY_ACTIVE:-0}" = 1 ] || printf inactive > "$SYSTEMCTL_STATE"
    ;;
  daemon-reload) ;;
  start)
    if [ -n "${SYSTEMCTL_CONDITION_PATH:-}" ] && [ -e "$SYSTEMCTL_CONDITION_PATH" ]; then
      printf inactive > "$SYSTEMCTL_STATE"
    else
      printf active > "$SYSTEMCTL_STATE"
    fi
    ;;
  *) exit 2 ;;
esac
EOF
chmod +x "$FAKE_SYSTEMCTL"

run_migration() {
  SYSTEMCTL_LOG="$SYSTEMCTL_LOG" SYSTEMCTL_STATE="$SYSTEMCTL_STATE" \
  SYSTEMCTL_CONDITION_PATH="$CACHE/.migration-incomplete" \
  EDGE_DATA_DIR="$DATA" EDGE_PROVIDER_CACHE_DIR="$CACHE" \
  EDGE_CACHE_OWNER="$(id -u):$(id -g)" DEN_SYSTEMCTL="$FAKE_SYSTEMCTL" \
    bash "$ROOT/migrate-edge-provider-cache.sh" prepare
  SYSTEMCTL_LOG="$SYSTEMCTL_LOG" SYSTEMCTL_STATE="$SYSTEMCTL_STATE" \
  SYSTEMCTL_CONDITION_PATH="$CACHE/.migration-incomplete" \
  EDGE_DATA_DIR="$DATA" EDGE_PROVIDER_CACHE_DIR="$CACHE" \
  EDGE_CACHE_OWNER="$(id -u):$(id -g)" DEN_SYSTEMCTL="$FAKE_SYSTEMCTL" \
    bash "$ROOT/migrate-edge-provider-cache.sh"
}

run_migration
check "all five provider caches moved out of authoritative state" sh -c \
  "test ! -e '$DATA/tmdb' && test ! -e '$DATA/ratings' && test ! -e '$DATA/warnings' && \
   test ! -e '$DATA/skipdb' && test ! -e '$DATA/title-metadata' && \
   test -f '$CACHE/tmdb/detail.json' && test -f '$CACHE/ratings/tt1.json' && \
   test -f '$CACHE/warnings/tt1.json' && test -f '$CACHE/skipdb/release.json' && \
   test -f '$CACHE/title-metadata/movie-1-tmdb.json'"
check "authoritative edge data is untouched" sh -c "test \"\$(cat '$DATA/library-log')\" = authoritative"
check "the live unit is proven stopped and immediately restarted with the new mounts" sh -c \
  "test \"\$(cat '$SYSTEMCTL_STATE')\" = active && \
   test \"\$(tr '\n' '|' < '$SYSTEMCTL_LOG')\" = \
   'show -p LoadState --value den-edge.service|is-active den-edge.service|show -p LoadState --value den-edge.service|is-active den-edge.service|stop den-edge.service|is-active den-edge.service|daemon-reload|start den-edge.service|is-active --quiet den-edge.service|'"

run_migration
check "rerunning is a no-op that preserves cached bytes" sh -c \
  "test \"\$(wc -l < '$SYSTEMCTL_LOG')\" -eq 9 && test \"\$(cat '$CACHE/tmdb/detail.json')\" = tmdb"

COLLISION_DATA="$TMP/collision-data"
COLLISION_CACHE="$TMP/collision-cache"
COLLISION_LOG="$TMP/collision-systemctl.log"
mkdir -p "$COLLISION_DATA/tmdb" "$COLLISION_CACHE/tmdb"
printf old > "$COLLISION_DATA/tmdb/value"
printf new > "$COLLISION_CACHE/tmdb/value"
if SYSTEMCTL_LOG="$COLLISION_LOG" EDGE_DATA_DIR="$COLLISION_DATA" \
  SYSTEMCTL_STATE="$SYSTEMCTL_STATE" EDGE_PROVIDER_CACHE_DIR="$COLLISION_CACHE" \
  EDGE_CACHE_OWNER="$(id -u):$(id -g)" \
  DEN_SYSTEMCTL="$FAKE_SYSTEMCTL" bash "$ROOT/migrate-edge-provider-cache.sh" 2>/dev/null; then
  bad "two populated cache histories are refused"
elif [ "$(cat "$COLLISION_DATA/tmdb/value")" = old ] && \
     [ "$(cat "$COLLISION_CACHE/tmdb/value")" = new ] && [ ! -e "$COLLISION_LOG" ]; then
  ok "two populated cache histories are refused before stop or mutation"
else
  bad "two populated cache histories are refused before stop or mutation"
fi

EMPTY_DATA="$TMP/empty-old-data"
WARM_CACHE="$TMP/warm-new-cache"
EMPTY_LOG="$TMP/empty-old-systemctl.log"
EMPTY_STATE="$TMP/empty-old-systemctl.state"
mkdir -p "$EMPTY_DATA/tmdb" "$WARM_CACHE/tmdb"
printf warm > "$WARM_CACHE/tmdb/value"
printf active > "$EMPTY_STATE"
SYSTEMCTL_LOG="$EMPTY_LOG" SYSTEMCTL_STATE="$EMPTY_STATE" EDGE_DATA_DIR="$EMPTY_DATA" \
  EDGE_PROVIDER_CACHE_DIR="$WARM_CACHE" \
  EDGE_CACHE_OWNER="$(id -u):$(id -g)" DEN_SYSTEMCTL="$FAKE_SYSTEMCTL" \
  bash "$ROOT/migrate-edge-provider-cache.sh" prepare
SYSTEMCTL_LOG="$EMPTY_LOG" SYSTEMCTL_STATE="$EMPTY_STATE" EDGE_DATA_DIR="$EMPTY_DATA" \
  EDGE_PROVIDER_CACHE_DIR="$WARM_CACHE" \
  EDGE_CACHE_OWNER="$(id -u):$(id -g)" DEN_SYSTEMCTL="$FAKE_SYSTEMCTL" \
  bash "$ROOT/migrate-edge-provider-cache.sh"
check "an empty legacy directory cannot mask a warm provider cache" sh -c \
  "test ! -e '$EMPTY_DATA/tmdb' && test \"\$(cat '$WARM_CACHE/tmdb/value')\" = warm"

assert_stop_refusal_is_non_mutating() {
  mode=$1
  data="$TMP/$mode-data"
  cache="$TMP/$mode-cache"
  log="$TMP/$mode-systemctl.log"
  state="$TMP/$mode-systemctl.state"
  mkdir -p "$data/tmdb"
  printf original > "$data/tmdb/value"
  printf active > "$state"
  SYSTEMCTL_LOG="$log" SYSTEMCTL_STATE="$state" EDGE_DATA_DIR="$data" \
    EDGE_PROVIDER_CACHE_DIR="$cache" EDGE_CACHE_OWNER="$(id -u):$(id -g)" \
    DEN_SYSTEMCTL="$FAKE_SYSTEMCTL" bash "$ROOT/migrate-edge-provider-cache.sh" prepare >/dev/null
  failed=0
  if [ "$mode" = failed-stop ]; then
    SYSTEMCTL_FAIL_STOP=1 SYSTEMCTL_LOG="$log" SYSTEMCTL_STATE="$state" \
      EDGE_DATA_DIR="$data" EDGE_PROVIDER_CACHE_DIR="$cache" \
      EDGE_CACHE_OWNER="$(id -u):$(id -g)" DEN_SYSTEMCTL="$FAKE_SYSTEMCTL" \
      bash "$ROOT/migrate-edge-provider-cache.sh" >/dev/null 2>&1 || failed=1
  else
    SYSTEMCTL_STAY_ACTIVE=1 SYSTEMCTL_LOG="$log" SYSTEMCTL_STATE="$state" \
      EDGE_DATA_DIR="$data" EDGE_PROVIDER_CACHE_DIR="$cache" \
      EDGE_CACHE_OWNER="$(id -u):$(id -g)" DEN_SYSTEMCTL="$FAKE_SYSTEMCTL" \
      bash "$ROOT/migrate-edge-provider-cache.sh" >/dev/null 2>&1 || failed=1
  fi
  [ "$failed" -eq 1 ] && [ "$(cat "$data/tmdb/value")" = original ] && \
    [ -f "$cache/.migration-incomplete" ] && [ ! -e "$cache/tmdb" ]
}
check "a failed service stop moves no cache and leaves the durable gate" \
  assert_stop_refusal_is_non_mutating failed-stop
check "a service still active after stop moves no cache and leaves the durable gate" \
  assert_stop_refusal_is_non_mutating still-active

INACTIVE_DATA="$TMP/inactive-data"
INACTIVE_CACHE="$TMP/inactive-cache"
INACTIVE_LOG="$TMP/inactive-systemctl.log"
INACTIVE_STATE="$TMP/inactive-systemctl.state"
mkdir -p "$INACTIVE_DATA/tmdb"
printf warm > "$INACTIVE_DATA/tmdb/value"
printf inactive > "$INACTIVE_STATE"
SYSTEMCTL_LOG="$INACTIVE_LOG" SYSTEMCTL_STATE="$INACTIVE_STATE" EDGE_DATA_DIR="$INACTIVE_DATA" \
  EDGE_PROVIDER_CACHE_DIR="$INACTIVE_CACHE" EDGE_CACHE_OWNER="$(id -u):$(id -g)" \
  DEN_SYSTEMCTL="$FAKE_SYSTEMCTL" bash "$ROOT/migrate-edge-provider-cache.sh" prepare
SYSTEMCTL_LOG="$INACTIVE_LOG" SYSTEMCTL_STATE="$INACTIVE_STATE" EDGE_DATA_DIR="$INACTIVE_DATA" \
  EDGE_PROVIDER_CACHE_DIR="$INACTIVE_CACHE" EDGE_CACHE_OWNER="$(id -u):$(id -g)" \
  DEN_SYSTEMCTL="$FAKE_SYSTEMCTL" bash "$ROOT/migrate-edge-provider-cache.sh"
check "an existing inactive unit is stopped/proven but intentionally remains inactive" sh -c \
  "test \"\$(cat '$INACTIVE_STATE')\" = inactive && test -f '$INACTIVE_CACHE/tmdb/value' && \
   test \"\$(tr '\n' '|' < '$INACTIVE_LOG')\" = \
   'show -p LoadState --value den-edge.service|is-active den-edge.service|show -p LoadState --value den-edge.service|is-active den-edge.service|stop den-edge.service|is-active den-edge.service|daemon-reload|'"

ABSENT_DATA="$TMP/absent-data"
ABSENT_CACHE="$TMP/absent-cache"
ABSENT_LOG="$TMP/absent-systemctl.log"
ABSENT_STATE="$TMP/absent-systemctl.state"
mkdir -p "$ABSENT_DATA/tmdb"
printf warm > "$ABSENT_DATA/tmdb/value"
printf inactive > "$ABSENT_STATE"
SYSTEMCTL_LOAD_STATE=not-found SYSTEMCTL_LOG="$ABSENT_LOG" SYSTEMCTL_STATE="$ABSENT_STATE" \
  EDGE_DATA_DIR="$ABSENT_DATA" EDGE_PROVIDER_CACHE_DIR="$ABSENT_CACHE" \
  EDGE_CACHE_OWNER="$(id -u):$(id -g)" DEN_SYSTEMCTL="$FAKE_SYSTEMCTL" \
  bash "$ROOT/migrate-edge-provider-cache.sh" prepare
SYSTEMCTL_LOAD_STATE=not-found SYSTEMCTL_LOG="$ABSENT_LOG" SYSTEMCTL_STATE="$ABSENT_STATE" \
  EDGE_DATA_DIR="$ABSENT_DATA" EDGE_PROVIDER_CACHE_DIR="$ABSENT_CACHE" \
  EDGE_CACHE_OWNER="$(id -u):$(id -g)" DEN_SYSTEMCTL="$FAKE_SYSTEMCTL" \
  bash "$ROOT/migrate-edge-provider-cache.sh"
check "a genuinely absent unit needs no stop and moves safely" sh -c \
  "test -f '$ABSENT_CACHE/tmdb/value' && \
   test \"\$(tr '\n' '|' < '$ABSENT_LOG')\" = \
   'show -p LoadState --value den-edge.service|show -p LoadState --value den-edge.service|daemon-reload|'"

POST_DATA="$TMP/post-failure-data"
POST_CACHE="$TMP/post-failure-cache"
POST_LOG="$TMP/post-failure-systemctl.log"
POST_STATE="$TMP/post-failure-systemctl.state"
mkdir -p "$POST_DATA/tmdb"
printf warm > "$POST_DATA/tmdb/value"
printf active > "$POST_STATE"
SYSTEMCTL_LOG="$POST_LOG" SYSTEMCTL_STATE="$POST_STATE" EDGE_DATA_DIR="$POST_DATA" \
  EDGE_PROVIDER_CACHE_DIR="$POST_CACHE" EDGE_CACHE_OWNER="$(id -u):$(id -g)" \
  DEN_SYSTEMCTL="$FAKE_SYSTEMCTL" bash "$ROOT/migrate-edge-provider-cache.sh" prepare
if (SYSTEMCTL_LOG="$POST_LOG" SYSTEMCTL_STATE="$POST_STATE" EDGE_DATA_DIR="$POST_DATA" \
  EDGE_PROVIDER_CACHE_DIR="$POST_CACHE" EDGE_CACHE_OWNER="$(id -u):$(id -g)" \
  DEN_SYSTEMCTL="$FAKE_SYSTEMCTL" bash "$ROOT/migrate-edge-provider-cache.sh" && false); then
  bad "a later provisioning failure finds the mount-aware edge already restarted"
elif [ "$(cat "$POST_STATE")" = active ] && [ "$(cat "$POST_CACHE/tmdb/value")" = warm ]; then
  ok "a later provisioning failure finds the mount-aware edge already restarted"
else
  bad "a later provisioning failure finds the mount-aware edge already restarted"
fi

PARTIAL_DATA="$TMP/partial-data"
PARTIAL_CACHE="$TMP/partial-cache"
PARTIAL_LOG="$TMP/partial-systemctl.log"
PARTIAL_STATE="$TMP/partial-systemctl.state"
PARTIAL_EVENTS="$TMP/partial-events.log"
mkdir -p "$PARTIAL_DATA/tmdb" "$PARTIAL_DATA/ratings" "$PARTIAL_CACHE/tmdb" "$PARTIAL_CACHE/ratings"
printf one > "$PARTIAL_DATA/tmdb/value"
printf two > "$PARTIAL_DATA/ratings/value"
printf active > "$PARTIAL_STATE"
SYSTEMCTL_LOG="$PARTIAL_LOG" SYSTEMCTL_STATE="$PARTIAL_STATE" EDGE_DATA_DIR="$PARTIAL_DATA" \
  EDGE_PROVIDER_CACHE_DIR="$PARTIAL_CACHE" EDGE_CACHE_OWNER="$(id -u):$(id -g)" \
  DEN_SYSTEMCTL="$FAKE_SYSTEMCTL" bash "$ROOT/migrate-edge-provider-cache.sh" prepare
partial_failed=0
EDGE_MIGRATION_TEST_FAIL_AFTER_MOVES=1 SYSTEMCTL_LOG="$PARTIAL_LOG" \
  SYSTEMCTL_STATE="$PARTIAL_STATE" SYSTEMCTL_CONDITION_PATH="$PARTIAL_CACHE/.migration-incomplete" \
  EDGE_DATA_DIR="$PARTIAL_DATA" EDGE_PROVIDER_CACHE_DIR="$PARTIAL_CACHE" \
  EDGE_CACHE_OWNER="$(id -u):$(id -g)" DEN_SYSTEMCTL="$FAKE_SYSTEMCTL" \
  bash "$ROOT/migrate-edge-provider-cache.sh" >/dev/null 2>&1 || partial_failed=1
check "an injected failure after move one leaves a durable partial transaction" sh -c \
  "test '$partial_failed' -eq 1 && test -f '$PARTIAL_CACHE/.migration-incomplete' && \
   test -f '$PARTIAL_CACHE/tmdb/value' && test -f '$PARTIAL_DATA/ratings/value' && \
   test \"\$(cat '$PARTIAL_STATE')\" = inactive"
SYSTEMCTL_LOG="$PARTIAL_LOG" SYSTEMCTL_STATE="$PARTIAL_STATE" \
  SYSTEMCTL_CONDITION_PATH="$PARTIAL_CACHE/.migration-incomplete" "$FAKE_SYSTEMCTL" start den-edge.service
check "the systemd condition blocks a reboot/start over the partial move" sh -c \
  "test \"\$(cat '$PARTIAL_STATE')\" = inactive && test -f '$PARTIAL_CACHE/.migration-incomplete'"
SYSTEMCTL_LOG="$PARTIAL_LOG" SYSTEMCTL_STATE="$PARTIAL_STATE" EDGE_DATA_DIR="$PARTIAL_DATA" \
  EDGE_PROVIDER_CACHE_DIR="$PARTIAL_CACHE" EDGE_CACHE_OWNER="$(id -u):$(id -g)" \
  DEN_SYSTEMCTL="$FAKE_SYSTEMCTL" bash "$ROOT/migrate-edge-provider-cache.sh" prepare
SYSTEMCTL_LOG="$PARTIAL_LOG" SYSTEMCTL_STATE="$PARTIAL_STATE" \
  SYSTEMCTL_CONDITION_PATH="$PARTIAL_CACHE/.migration-incomplete" EDGE_DATA_DIR="$PARTIAL_DATA" \
  EDGE_PROVIDER_CACHE_DIR="$PARTIAL_CACHE" EDGE_CACHE_OWNER="$(id -u):$(id -g)" \
  EDGE_MIGRATION_TEST_EVENT_LOG="$PARTIAL_EVENTS" \
  DEN_SYSTEMCTL="$FAKE_SYSTEMCTL" bash "$ROOT/migrate-edge-provider-cache.sh"
check "rerunning completes every cache before clearing the gate and restarting" sh -c \
  "test ! -e '$PARTIAL_CACHE/.migration-incomplete' && test ! -e '$PARTIAL_DATA/tmdb' && \
   test ! -e '$PARTIAL_DATA/ratings' && test -f '$PARTIAL_CACHE/tmdb/value' && \
   test -f '$PARTIAL_CACHE/ratings/value' && test \"\$(cat '$PARTIAL_STATE')\" = active"
check "cache moves flush before marker removal, which is flushed separately" sh -c \
  "test \"\$(tr '\n' '|' < '$PARTIAL_EVENTS')\" = \
   'filesystem-flushed-with-marker|marker-removed|marker-removal-flushed|'"

CROSS_DATA="$TMP/cross-data"
CROSS_CACHE="$TMP/cross-cache"
CROSS_LOG="$TMP/cross-systemctl.log"
CROSS_STAT="$TMP/cross-stat"
mkdir -p "$CROSS_DATA/tmdb" "$CROSS_CACHE"
printf warm > "$CROSS_DATA/tmdb/value"
cat > "$CROSS_STAT" <<EOF
#!/bin/sh
case "\${3:-}" in '$CROSS_DATA/'*) echo 1 ;; *) echo 2 ;; esac
EOF
chmod +x "$CROSS_STAT"
if SYSTEMCTL_LOG="$CROSS_LOG" SYSTEMCTL_STATE="$SYSTEMCTL_STATE" EDGE_DATA_DIR="$CROSS_DATA" \
  EDGE_PROVIDER_CACHE_DIR="$CROSS_CACHE" EDGE_CACHE_OWNER="$(id -u):$(id -g)" \
  DEN_STAT="$CROSS_STAT" DEN_SYSTEMCTL="$FAKE_SYSTEMCTL" \
  bash "$ROOT/migrate-edge-provider-cache.sh" prepare >/dev/null 2>&1; then
  bad "a cross-filesystem move is refused before marker or stop"
elif [ -f "$CROSS_DATA/tmdb/value" ] && [ ! -e "$CROSS_CACHE/.migration-incomplete" ] && \
     [ ! -e "$CROSS_LOG" ]; then
  ok "a cross-filesystem move is refused before marker or stop"
else
  bad "a cross-filesystem move is refused before marker or stop"
fi

for name in tmdb ratings warnings skipdb title-metadata; do
  if grep -qF "Volume=/var/lib/den/edge-provider-cache/$name:/data/$name" \
    "$ROOT/quadlet/den-edge.container"; then
    ok "quadlet overlays $name from provider cache"
  else
    bad "quadlet overlays $name from provider cache"
  fi
done

ENV_OUT="$TMP/env"
DEN_SECRETS=off DEN_ENV_DIR="$ENV_OUT" bash "$ROOT/render-env.sh" /dev/null
check "den-edge keeps one /data namespace" grep -qx 'DATA_DIR=/data' "$ENV_OUT/den-edge.env"
check "restic uses the provider-cache exclusion file" grep -q -- '--exclude-file \$RESTIC_EXCLUDES' \
  "$ROOT/provision-podman.sh"
check "restic exclusion names the new and legacy paths" sh -c \
  "grep -qF '/var/lib/den/edge-provider-cache' '$ROOT/provision-podman.sh' && \
   grep -qF '/var/lib/den/edge-data/title-metadata' '$ROOT/provision-podman.sh'"
check "the durable marker precedes the mount-aware unit and moves follow its generation" sh -c \
  "prepare=\$(grep -n 'migrate-edge-provider-cache.sh.*prepare' '$ROOT/provision-podman.sh' | cut -d: -f1); \
   unit=\$(grep -n 'install -m 0644 .*QUADLET_SRC.*/etc/containers/systemd/' '$ROOT/provision-podman.sh' | cut -d: -f1); \
   reload=\$(grep -n '^systemctl daemon-reload$' '$ROOT/provision-podman.sh' | cut -d: -f1 | awk -v unit=\"\$unit\" '\$1 > unit { print; exit }'); \
   migrate=\$(grep -n 'bash .*migrate-edge-provider-cache.sh' '$ROOT/provision-podman.sh' | tail -1 | cut -d: -f1); \
   test \"\$prepare\" -lt \"\$unit\" && test \"\$unit\" -lt \"\$reload\" && \
   test \"\$reload\" -lt \"\$migrate\""
# The sockets take the ports over from the old published-port units after den-cast frees :8096 (a socket that cannot
# bind it fails, and den-edge with it), and after the migration, whose marker keeps den-edge from starting: an active
# socket would keep trying to start it on every connection.
check "the sockets take the ports over after the cast retirement and the migration" sh -c \
  "p='$ROOT/provision-podman.sh'; \
   cast=\$(grep -n 'then retire_cast; fi' \"\$p\" | cut -d: -f1); \
   migrate=\$(grep -n 'bash .*migrate-edge-provider-cache.sh\"\$' \"\$p\" | cut -d: -f1); \
   sockets=\$(grep -n 'systemctl enable --now \"\$s.socket\"' \"\$p\" | cut -d: -f1); \
   test -n \"\$cast\" && test -n \"\$migrate\" && test -n \"\$sockets\" && \
   test \"\$cast\" -lt \"\$sockets\" && test \"\$migrate\" -lt \"\$sockets\""
check "every socket unit is installed where systemd reads it" sh -c \
  "grep -qF 'install -m 0644 \"\$QUADLET_SRC\"/*.socket /etc/systemd/system/' '$ROOT/provision-podman.sh' && \
   test -f '$ROOT/quadlet/den-edge.socket' && test -f '$ROOT/quadlet/den-hearth.socket'"
for unit in den-edge den-hearth; do
  check "$unit publishes no port (its socket owns them) and requires its socket" sh -c \
    "! grep -q '^PublishPort=' '$ROOT/quadlet/$unit.container' && \
     grep -qx 'Requires=$unit.socket' '$ROOT/quadlet/$unit.container' && \
     grep -qx 'After=$unit.socket' '$ROOT/quadlet/$unit.container'"
done
check "den-edge's socket holds :8094 and :8096" sh -c \
  "grep -qx 'ListenStream=0.0.0.0:8094' '$ROOT/quadlet/den-edge.socket' && \
   grep -qx 'ListenStream=0.0.0.0:8096' '$ROOT/quadlet/den-edge.socket'"
check "den-hearth's socket holds every port den-update probes it on" sh -c \
  "for p in 8080 8090 8092 8093 8095; do grep -qx \"ListenStream=0.0.0.0:\$p\" '$ROOT/quadlet/den-hearth.socket' || exit 1; done"
check "den-lan-proxy is not restarted with den-hearth" sh -c \
  "! grep -q '^PartOf=' '$ROOT/quadlet/den-lan-proxy.container'"
check "the Quadlet gates a partial migration at boot" grep -qF \
  'ConditionPathExists=!/var/lib/den/edge-provider-cache/.migration-incomplete' \
  "$ROOT/quadlet/den-edge.container"

printf '%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
