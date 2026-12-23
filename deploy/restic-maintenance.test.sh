#!/bin/sh
set -eu

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname "$0")" && pwd)
ROOT=$(dirname "$SCRIPT_DIR")
TMP=$(mktemp -d)
cleanup() {
    exit_status=$?
    trap - EXIT HUP INT TERM
    rm -rf "$TMP"
    exit "$exit_status"
}
trap cleanup EXIT HUP INT TERM

cat >"$TMP/restic" <<'EOF'
#!/bin/sh
set -u
echo "$*" >>"$FAKE_CALLS"
command=$1
case "$command" in
    snapshots) exit "${FAKE_SNAPSHOTS_STATUS:-0}" ;;
    init) exit 0 ;;
    unlock)
        if [ "$(cat "$FAKE_STATE")" = stale ]; then echo open >"$FAKE_STATE"; fi
        exit "${FAKE_UNLOCK_STATUS:-0}"
        ;;
esac
case "$(cat "$FAKE_STATE")" in
    stale|active)
        echo "unable to create lock in backend: repository is already locked" >&2
        exit 11
        ;;
    error) exit 3 ;;
esac
exit 0
EOF
chmod +x "$TMP/restic"
printf '#!/bin/sh\nexit 0\n' >"$TMP/flock"
chmod +x "$TMP/flock"

run_phase() {
    DEN_RESTIC_BIN="$TMP/restic" DEN_FLOCK_BIN="$TMP/flock" DEN_RESTIC_LOCAL_LOCK="$TMP/local.lock" \
        FAKE_CALLS="$TMP/calls" FAKE_STATE="$TMP/state" \
        "$ROOT/deploy/restic-maintenance.sh" "$@"
}

reset() {
    : >"$TMP/calls"
    printf '%s\n' "$1" >"$TMP/state"
}

reset stale
run_phase prune >/dev/null 2>&1
[ "$(grep -c '^prune$' "$TMP/calls")" -eq 2 ]
[ "$(grep -c '^unlock$' "$TMP/calls")" -eq 1 ]
[ "$(cat "$TMP/state")" = open ]
echo "ok - stale lock is removed and the phase retries once"

reset active
if run_phase forget --keep-daily 7 >/dev/null 2>&1; then
    echo "active repository lock was incorrectly bypassed" >&2
    exit 1
fi
[ "$(grep -c '^forget --keep-daily 7$' "$TMP/calls")" -eq 2 ]
[ "$(grep -c '^unlock$' "$TMP/calls")" -eq 1 ]
[ "$(cat "$TMP/state")" = active ]
echo "ok - active lock is preserved and still fails after one retry"

reset error
if run_phase prune >/dev/null 2>&1; then
    echo "non-lock error was incorrectly recovered" >&2
    exit 1
fi
if grep -q '^unlock$' "$TMP/calls"; then exit 1; fi
[ "$(grep -c '^prune$' "$TMP/calls")" -eq 1 ]
echo "ok - non-lock failure is preserved without unlock or retry"

reset open
run_phase backup /state >/dev/null 2>&1
printf '%s\n' error >"$TMP/state"
if run_phase forget --keep-weekly 4 >/dev/null 2>&1; then
    echo "forget failure was masked after successful backup" >&2
    exit 1
fi
echo "ok - successful backup does not mask a later forget failure"

reset open
FAKE_SNAPSHOTS_STATUS=10 run_phase backup /state >/dev/null 2>&1
grep -q '^init$' "$TMP/calls"
grep -q '^backup /state$' "$TMP/calls"
echo "ok - only repository-not-found initializes before backup"

reset open
if FAKE_SNAPSHOTS_STATUS=3 run_phase backup /state >/dev/null 2>&1; then
    echo "repository check failure was incorrectly initialized" >&2
    exit 1
fi
if grep -q '^init$' "$TMP/calls"; then exit 1; fi
if grep -q '^backup ' "$TMP/calls"; then exit 1; fi
echo "ok - repository check errors are not converted into init"

if grep -Eq '^[^#]*--remove-all' "$ROOT/deploy/restic-maintenance.sh"; then
    echo "maintenance helper must never remove active locks" >&2
    exit 1
fi
grep -q 'ExecStart=/usr/local/bin/den-restic-maintenance backup' "$ROOT/deploy/provision-podman.sh"
grep -q 'ExecStartPost=/usr/local/bin/den-restic-maintenance forget' "$ROOT/deploy/provision-podman.sh"
grep -q 'ExecStart=/usr/local/bin/den-restic-maintenance prune' "$ROOT/deploy/provision-podman.sh"
echo "ok - every systemd phase uses stale-only maintenance and reports its own failure"
