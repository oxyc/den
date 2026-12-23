#!/usr/bin/env bash
# Move den-edge's reconstructible provider caches out of its backed-up authoritative state directory.
#
# `prepare` writes a durable marker before provisioning installs the child-mount-aware Quadlet. That unit has a
# matching ConditionPathExists=! guard, so a reboot or failed migration cannot start with an unmoved legacy cache
# hidden behind an empty child mount. The default `migrate` phase clears the marker only after all five moves verify.
set -euo pipefail

EDGE_DATA_DIR=${EDGE_DATA_DIR:-/var/lib/den/edge-data}
EDGE_PROVIDER_CACHE_DIR=${EDGE_PROVIDER_CACHE_DIR:-/var/lib/den/edge-provider-cache}
EDGE_UNIT=${EDGE_UNIT:-den-edge}
DEN_SYSTEMCTL=${DEN_SYSTEMCTL:-systemctl}
DEN_STAT=${DEN_STAT:-stat}
EDGE_CACHE_OWNER=${EDGE_CACHE_OWNER:-65532:65532}
CACHE_NAMES="tmdb ratings warnings skipdb title-metadata"
MARKER="$EDGE_PROVIDER_CACHE_DIR/.migration-incomplete"
COMMAND=${1:-migrate}

case "$COMMAND" in prepare|migrate) ;; *) echo "usage: $0 [prepare|migrate]" >&2; exit 2 ;; esac
case "$EDGE_DATA_DIR" in /*) ;; *) echo "edge provider cache migration requires absolute directories" >&2; exit 1 ;; esac
case "$EDGE_PROVIDER_CACHE_DIR" in
  /*) ;;
  *) echo "edge provider cache migration requires absolute directories" >&2; exit 1 ;;
esac
if [ "$EDGE_DATA_DIR" = / ] || [ "$EDGE_PROVIDER_CACHE_DIR" = / ] || \
   [ "$EDGE_DATA_DIR" = "$EDGE_PROVIDER_CACHE_DIR" ]; then
  echo "edge provider cache migration has unsafe directory arguments" >&2
  exit 1
fi
case "$EDGE_PROVIDER_CACHE_DIR/" in "$EDGE_DATA_DIR/"*) echo "provider cache cannot live inside edge-data" >&2; exit 1 ;; esac
case "$EDGE_DATA_DIR/" in "$EDGE_PROVIDER_CACHE_DIR/"*) echo "edge-data cannot live inside provider cache" >&2; exit 1 ;; esac

populated() { [ -d "$1" ] && [ -n "$(find "$1" -mindepth 1 -print -quit)" ]; }
test_event() {
  [ -z "${EDGE_MIGRATION_TEST_EVENT_LOG:-}" ] || printf '%s\n' "$1" >> "$EDGE_MIGRATION_TEST_EVENT_LOG"
}

# Check every destination before stopping the service or moving anything. Both sides populated means the host has
# two possible histories; choosing automatically could replace newer answers. Each source must also share a device
# with the destination parent: cross-filesystem `mv` is copy+delete, not the atomic rename this recovery relies on.
legacy=
target_anchor=$EDGE_PROVIDER_CACHE_DIR
while [ ! -e "$target_anchor" ]; do
  parent=$(dirname "$target_anchor")
  [ "$parent" != "$target_anchor" ] || { echo "no existing provider-cache parent" >&2; exit 1; }
  target_anchor=$parent
done
target_device=$("$DEN_STAT" -c %d "$target_anchor")
for name in $CACHE_NAMES; do
  source_dir="$EDGE_DATA_DIR/$name"
  target_dir="$EDGE_PROVIDER_CACHE_DIR/$name"
  [ -e "$source_dir" ] || continue
  if [ ! -d "$source_dir" ]; then
    echo "refusing to migrate non-directory $source_dir" >&2
    exit 1
  fi
  if [ "$("$DEN_STAT" -c %d "$source_dir")" != "$target_device" ]; then
    echo "refusing non-atomic cross-filesystem provider cache move: $source_dir" >&2
    exit 1
  fi
  if [ -e "$target_dir" ]; then
    if [ ! -d "$target_dir" ]; then
      echo "refusing non-directory provider cache $target_dir" >&2
      exit 1
    fi
    if populated "$source_dir" && populated "$target_dir"; then
      echo "refusing to merge populated provider caches: $source_dir and $target_dir" >&2
      exit 1
    fi
  fi
  legacy=1
done

unit_status() {
  if ! load_state=$("$DEN_SYSTEMCTL" show -p LoadState --value "$EDGE_UNIT.service" 2>/dev/null); then
    echo "cannot determine whether $EDGE_UNIT.service is loaded; provider caches were not moved" >&2
    return 1
  fi
  if [ "$load_state" = not-found ]; then
    printf absent
    return
  fi
  state=$("$DEN_SYSTEMCTL" is-active "$EDGE_UNIT.service" 2>/dev/null || true)
  case "$state" in
    active|activating|reloading|deactivating|inactive|failed) printf '%s' "$state" ;;
    *) echo "cannot prove $EDGE_UNIT.service state ($state); provider caches were not moved" >&2; return 1 ;;
  esac
}

if [ "$COMMAND" = prepare ]; then
  # An existing marker is a resumable transaction. Never overwrite its remembered restart intent.
  if [ -e "$MARKER" ]; then
    [ -f "$MARKER" ] || { echo "provider cache migration marker is not a file: $MARKER" >&2; exit 1; }
    case "$(cat "$MARKER")" in restart|inactive) exit 0 ;; esac
    echo "provider cache migration marker is invalid: $MARKER" >&2
    exit 1
  fi
  [ -n "$legacy" ] || exit 0
  state=$(unit_status)
  case "$state" in active|activating|reloading|deactivating) intent=restart ;; *) intent=inactive ;; esac
  install -d "$EDGE_PROVIDER_CACHE_DIR"
  temporary="$MARKER.tmp.$$"
  trap 'rm -f "$temporary"' EXIT
  printf '%s\n' "$intent" > "$temporary"
  mv "$temporary" "$MARKER"
  # The marker must reach the filesystem before the first rename; after a sudden reboot it is the unit's gate.
  sync -f "$EDGE_PROVIDER_CACHE_DIR"
  trap - EXIT
  exit 0
fi

if [ ! -e "$MARKER" ]; then
  if [ -n "$legacy" ]; then
    echo "provider cache migration was not prepared; refusing to expose empty child mounts" >&2
    exit 1
  fi
  # Fresh installs and completed reruns still need every bind source with the right owner.
  install -d "$EDGE_PROVIDER_CACHE_DIR"
  for name in $CACHE_NAMES; do
    install -d "$EDGE_PROVIDER_CACHE_DIR/$name"
    chown "$EDGE_CACHE_OWNER" "$EDGE_PROVIDER_CACHE_DIR/$name"
  done
  exit 0
fi
[ -f "$MARKER" ] || { echo "provider cache migration marker is not a file: $MARKER" >&2; exit 1; }
intent=$(cat "$MARKER")
case "$intent" in restart|inactive) ;; *) echo "provider cache migration marker is invalid: $MARKER" >&2; exit 1 ;; esac

state=$(unit_status)
if [ "$state" != absent ]; then
  # Stop loaded units even when they report inactive, and prove the result. Swallowing a stop error can split an
  # open redb/JSON history between the renamed inode and a newly-created legacy path.
  if ! "$DEN_SYSTEMCTL" stop "$EDGE_UNIT.service"; then
    echo "failed to stop $EDGE_UNIT.service; provider caches were not moved" >&2
    exit 1
  fi
  stopped_state=$("$DEN_SYSTEMCTL" is-active "$EDGE_UNIT.service" 2>/dev/null || true)
  case "$stopped_state" in
    inactive|failed) ;;
    *) echo "$EDGE_UNIT.service is still $stopped_state; provider caches were not moved" >&2; exit 1 ;;
  esac
fi

recover_service() {
  status=$?
  trap - EXIT
  # While MARKER exists, the new unit's ConditionPathExists guard must keep edge stopped. Reload the installed
  # Quadlet so the guard also applies after a reboot, but never attempt a start over a partial migration.
  "$DEN_SYSTEMCTL" daemon-reload || status=1
  exit "$status"
}
trap recover_service EXIT

install -d "$EDGE_PROVIDER_CACHE_DIR"
completed=0
for name in $CACHE_NAMES; do
  source_dir="$EDGE_DATA_DIR/$name"
  target_dir="$EDGE_PROVIDER_CACHE_DIR/$name"
  if [ -d "$source_dir" ]; then
    if populated "$target_dir"; then
      # Preflight proved the legacy side empty. Removing the empty mountpoint is part of completing this cache.
      rmdir "$source_dir"
    else
      [ ! -d "$target_dir" ] || rmdir "$target_dir"
      mv "$source_dir" "$target_dir"
    fi
    completed=$((completed + 1))
    if [ "${EDGE_MIGRATION_TEST_FAIL_AFTER_MOVES:-}" = "$completed" ]; then
      echo "injected provider cache migration failure after $completed move(s)" >&2
      exit 99
    fi
  else
    install -d "$target_dir"
  fi
  chown "$EDGE_CACHE_OWNER" "$target_dir"
done

# This is the commit check: no legacy path can be hidden, and every child bind source is ready. The marker remains
# through the check and daemon reload, so neither an explicit start nor a reboot can race ahead of it.
for name in $CACHE_NAMES; do
  [ ! -e "$EDGE_DATA_DIR/$name" ] || { echo "legacy provider cache remains: $EDGE_DATA_DIR/$name" >&2; exit 1; }
  [ -d "$EDGE_PROVIDER_CACHE_DIR/$name" ] || { echo "provider cache missing: $EDGE_PROVIDER_CACHE_DIR/$name" >&2; exit 1; }
done
"$DEN_SYSTEMCTL" daemon-reload
# Make every rename and ownership change durable while the marker still prevents systemd from starting the unit.
# Only then may marker removal become durable. If either flush fails, the EXIT trap deliberately leaves edge stopped.
sync -f "$EDGE_PROVIDER_CACHE_DIR"
test_event filesystem-flushed-with-marker
rm "$MARKER"
test_event marker-removed
sync -f "$EDGE_PROVIDER_CACHE_DIR"
test_event marker-removal-flushed
trap - EXIT

if [ "$intent" = restart ]; then
  "$DEN_SYSTEMCTL" start "$EDGE_UNIT.service"
  "$DEN_SYSTEMCTL" is-active --quiet "$EDGE_UNIT.service"
fi
