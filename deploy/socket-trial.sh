#!/usr/bin/env bash
# Prove socket activation for den-edge or den-hearth on this box before the live unit is switched over, without
# touching it. Run as root inside the `den` container:
#
#   /opt/den/deploy/socket-trial.sh den-edge [image]     # default: the image the live unit is pinned to
#   /opt/den/deploy/socket-trial.sh den-hearth [image]
#
# It creates a throwaway <unit>-trial.socket on loopback spare ports and a throwaway Quadlet container running the same
# image with scratch state, no env file and no published port; checks /health through every trial socket and the
# `inherited socket` log line; restarts the container three times under a curl loop and counts the failed requests;
# then removes everything it made. The live unit, its ports, its data and its env are never touched.
# den-edge gets two sockets (as :8094 and :8096) and den-hearth one, on the port it is told to serve.
# Exit 0 only if every socket was honoured and no request failed.
set -euo pipefail

TARGET=${1:-}
RESTARTS=${TRIAL_RESTARTS:-3}
case "$TARGET" in
  den-edge) PORTS=${TRIAL_PORTS:-"18094 18096"} ;;
  den-hearth) PORTS=${TRIAL_PORTS:-18090} ;;
  *) echo "usage: $0 den-edge|den-hearth [image]" >&2; exit 2 ;;
esac
UNIT=$TARGET-trial
QUADLET=/etc/containers/systemd/$UNIT.container
SOCKET=/etc/systemd/system/$UNIT.socket
PIN=/etc/containers/systemd/$TARGET.container.d/10-digest.conf

image=${2:-}
if [ -z "$image" ] && [ -f "$PIN" ]; then image=$(sed -n 's/^Image=//p' "$PIN" | head -1); fi
[ -n "$image" ] || image=$(sed -n 's/^Image=//p' "/etc/containers/systemd/$TARGET.container" | head -1)
[ -n "$image" ] || { echo "no $TARGET image found; pass one" >&2; exit 2; }
if [ -e "$QUADLET" ] || [ -e "$SOCKET" ]; then echo "a previous trial is still installed; remove $QUADLET and $SOCKET" >&2; exit 2; fi
for p in $PORTS; do
  # Any address, not just loopback: a 0.0.0.0 listener on the port would refuse the trial socket's bind too.
  if ss -Hltn "sport = :$p" 2>/dev/null | grep -q .; then echo ":$p is in use; set TRIAL_PORTS" >&2; exit 2; fi
done

scratch=$(mktemp -d "/var/lib/den/$UNIT.XXXXXX")
chown 65532:65532 "$scratch"
loop_pid=
results=$scratch/results

cleanup() {
  [ -z "$loop_pid" ] || kill "$loop_pid" 2>/dev/null || true
  systemctl stop "$UNIT.service" "$UNIT.socket" 2>/dev/null || true
  rm -f "$QUADLET" "$SOCKET"
  systemctl daemon-reload
  systemctl reset-failed "$UNIT.service" "$UNIT.socket" 2>/dev/null || true
  podman rm -f "$UNIT" >/dev/null 2>&1 || true
  rm -rf "$scratch"
  echo "trial removed"
}
trap cleanup EXIT

echo "trial image: $image"
{
  echo "[Socket]"
  for p in $PORTS; do echo "ListenStream=127.0.0.1:$p"; done
} > "$SOCKET"
case "$TARGET" in
  # Its own data dir; PORT stays the container's 8080, as on the live unit.
  den-edge) unit_env="Environment=DATA_DIR=/data
Volume=$scratch:/data" ;;
  # den-hearth serves an inherited socket as the listener with its port, so PORT is the trial port, and the services'
  # own listeners are off. Their state goes to the scratch dir.
  den-hearth) unit_env="Environment=PORT=$PORTS HEARTH_SCOUT_PORT=0 HEARTH_REEL_PORT=0 HEARTH_SUBS_PORT=0 HEARTH_REMUX_PORT=0
Environment=REEL_CACHE_DIR=/cache/reel SUBS_CACHE_DIR=/cache/subs REMUX_SCRATCH_DIR=/cache/remux SCOUT_CACHE_DIR=/cache/scout
Volume=$scratch:/cache
Tmpfs=/home/nonroot:rw,size=64m,mode=0700,U" ;;
esac
cat > "$QUADLET" <<EOF
[Unit]
Requires=$UNIT.socket
After=$UNIT.socket
[Container]
Image=$image
ContainerName=$UNIT
$unit_env
ReadOnly=true
NoNewPrivileges=true
DropCapability=ALL
PodmanArgs=--memory=512m --stop-timeout=25 --no-healthcheck
[Service]
Restart=no
EOF
if [ "$TARGET" = den-hearth ]; then
  install -d -o 65532 -g 65532 "$scratch/reel" "$scratch/subs" "$scratch/remux" "$scratch/scout"
fi
systemctl daemon-reload
systemctl start "$UNIT.socket"

health() { curl -sS -m 15 -o /dev/null -w '%{http_code}' "http://127.0.0.1:$1/health" 2>/dev/null || true; }
# The unit's journal since this trial began (an earlier trial left lines under the same name), not `podman logs`:
# Quadlet runs the container with --rm, so one that exited has none.
since=$(date '+%Y-%m-%d %H:%M:%S')
trial_journal() { journalctl -u "$UNIT.service" --since "$since" -o cat --no-pager 2>/dev/null || true; }
unit_log() { trial_journal | tail -n 20 | sed 's/^/        /'; }

# The first request starts the container through the socket, as a connection would on the live unit.
for p in $PORTS; do
  code=$(health "$p")
  if [ "$code" != 200 ]; then
    echo "FAIL: /health through the socket on :$p said '${code:-no answer}'"
    echo "      the socket holds :$p but the container is not answering it: LISTEN_FDS was not honoured."
    echo "      unit log:"; unit_log
    exit 1
  fi
  echo "ok: /health through the socket on :$p answered 200"
done
want=$(echo "$PORTS" | wc -w)
got=$(trial_journal | grep -c 'serving on an inherited socket' || true)
if [ "$got" -eq "$want" ]; then
  echo "ok: $TARGET logged 'serving on an inherited socket' $got time(s)"
else
  echo "FAIL: $got of $want 'serving on an inherited socket' lines; the image predates socket activation or LISTEN_PID did not match"
  unit_log
  exit 1
fi

first=${PORTS%% *}
( while :; do printf '%s\n' "$(health "$first")" >> "$results"; sleep 0.05; done ) &
loop_pid=$!
sleep 1
for _ in $(seq "$RESTARTS"); do
  systemctl restart "$UNIT.service"
  sleep 2
done
kill "$loop_pid" 2>/dev/null || true
wait "$loop_pid" 2>/dev/null || true
loop_pid=

total=$(wc -l < "$results" | tr -d ' ')
bad=$(grep -vc '^200$' "$results" || true)
echo "restarted $RESTARTS times under load: $total requests, $bad failed or refused"
if [ "$bad" -ne 0 ]; then echo "FAIL"; exit 1; fi
echo "PASS: socket activation holds connections across restarts on this box"
