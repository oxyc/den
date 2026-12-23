#!/usr/bin/env bash
# Run the controller's interactive enrollment/pairing CLI against its persistent state. The long-running service is
# stopped for the whole command so pyatv and this process never write its credential store concurrently.
set -euo pipefail

UNIT=den-hearth-controller
QUADLET_DIR=${DEN_QUADLET_DIR:-/etc/containers/systemd}
ENV_DIR=${DEN_ENV_DIR:-/etc/den/env}
STATE_DIR=${DEN_CONTROLLER_STATE_DIR:-/var/lib/den/apple-tv-controller}
RUNTIME_DIR=${DEN_CONTROLLER_RUNTIME_DIR:-/run/den-controller}
RUNTIME=${DEN_RUNTIME:-podman}
SYSTEMCTL=${DEN_SYSTEMCTL:-systemctl}
CONTROLLER_UID=${DEN_CONTROLLER_UID:-65532}
CONTROLLER_GID=${DEN_CONTROLLER_GID:-65532}

if [ "$#" -eq 0 ]; then
  echo "usage: den-hearth-controller-setup {enroll|discover|pair|apps|target} [arguments...]" >&2
  exit 2
fi

pin="$QUADLET_DIR/$UNIT.container.d/10-digest.conf"
image=$(sed -n 's/^Image=//p' "$pin" 2>/dev/null | tail -n 1)
case "$image" in
  *@sha256:*) ;;
  *)
    echo "$UNIT has no verified image pin; run 'den-update $UNIT' first" >&2
    exit 1
    ;;
esac

was_active=0
if "$SYSTEMCTL" is-active --quiet "$UNIT.service"; then was_active=1; fi
"$SYSTEMCTL" stop "$UNIT.service" 2>/dev/null || true
restart() {
  if [ "$was_active" -eq 1 ]; then "$SYSTEMCTL" start "$UNIT.service"; fi
}
trap restart EXIT INT TERM

install -d -o "$CONTROLLER_UID" -g "$CONTROLLER_GID" -m 0700 "$STATE_DIR" "$RUNTIME_DIR"
# An interrupted interactive setup can leave its named container behind. Replace that abandoned shell instead of
# making the next enrollment fail before it can prompt; the service itself has a different container name.
"$RUNTIME" run --rm --replace -it --name den-hearth-controller-setup --network host \
  --user "$CONTROLLER_UID:$CONTROLLER_GID" \
  --env-file "$ENV_DIR/$UNIT.env" \
  -v "$STATE_DIR:/state" -v "$RUNTIME_DIR:/run/den-controller" \
  "$image" "$@"

# Enrollment creates the controller credential. This separate marker makes activation explicit and keeps an empty
# state directory from satisfying the Quadlet condition.
if [ "$1" = enroll ]; then
  touch "$STATE_DIR/enabled"
  chown "$CONTROLLER_UID:$CONTROLLER_GID" "$STATE_DIR/enabled"
  chmod 0600 "$STATE_DIR/enabled"
  was_active=1
  "$SYSTEMCTL" daemon-reload
fi
