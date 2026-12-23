#!/bin/sh
# Run one Den restic maintenance phase with a single, stale-only lock recovery attempt.
# Plain `restic unlock` removes only locks restic proves stale. Never add --remove-all here.
set -u

RESTIC_BIN=${DEN_RESTIC_BIN:-/usr/bin/restic}
FLOCK_BIN=${DEN_FLOCK_BIN:-/usr/bin/flock}
LOCAL_LOCK=${DEN_RESTIC_LOCAL_LOCK:-/run/den-restic-maintenance.lock}
LOG_FILE=$(mktemp "${TMPDIR:-/tmp}/den-restic.XXXXXX") || exit 1
trap 'rm -f "$LOG_FILE"' EXIT HUP INT TERM

# Daily retention and weekly prune share one repository. Serialize the local jobs before asking
# restic to reason about repository locks created by this or another host.
exec 9>"$LOCAL_LOCK" || exit 1
"$FLOCK_BIN" 9 || exit 1

run_once() {
    "$RESTIC_BIN" "$@" >"$LOG_FILE" 2>&1
    status=$?
    cat "$LOG_FILE"
    return "$status"
}

run_with_stale_lock_recovery() {
    run_once "$@"
    status=$?
    if [ "$status" -eq 0 ]; then
        return 0
    fi
    if [ "$status" -ne 11 ]; then
        return "$status"
    fi

    echo "den-restic: repository lock blocked '$1'; requesting stale-only unlock" >&2
    # restic's default unlock deliberately preserves active locks. A successful unlock does not
    # prove one was removed, so retry the original command exactly once and preserve its result.
    if ! "$RESTIC_BIN" unlock; then
        echo "den-restic: stale-only unlock failed; '$1' remains blocked" >&2
        return 11
    fi
    echo "den-restic: stale-only unlock completed; retrying '$1' once" >&2
    run_once "$@"
}

phase=${1:-}
if [ -z "$phase" ]; then
    echo "usage: den-restic-maintenance backup|forget|prune [restic arguments...]" >&2
    exit 2
fi
shift

case "$phase" in
    backup)
        # Exit 10 is restic's repository-not-found result. Do not turn authentication, network,
        # corruption, or lock failures into an attempted init of a configured repository.
        if run_once snapshots --no-lock; then
            :
        else
            status=$?
            if [ "$status" -eq 10 ]; then
                run_once init || exit $?
            else
                exit "$status"
            fi
        fi
        run_with_stale_lock_recovery backup "$@"
        ;;
    forget)
        run_with_stale_lock_recovery forget "$@"
        ;;
    prune)
        run_with_stale_lock_recovery prune "$@"
        ;;
    *)
        echo "den-restic: unsupported phase '$phase'" >&2
        exit 2
        ;;
esac
