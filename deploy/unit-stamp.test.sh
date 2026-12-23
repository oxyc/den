#!/usr/bin/env bash
# unit-stamp.sh: a provisioning re-run restarts only the units whose inputs changed. Runs anywhere (temp dirs and a fake
# systemctl): bash deploy/unit-stamp.test.sh
set -euo pipefail
ROOT=$(cd "$(dirname "$0")" && pwd)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
PASS=0 FAIL=0
ok() { PASS=$((PASS + 1)); echo "ok - $1"; }
bad() { FAIL=$((FAIL + 1)); echo "not ok - $1"; }
check() { local name=$1; shift; if "$@"; then ok "$name"; else bad "$name"; fi; }

Q=$TMP/quadlet S=$TMP/systemd E=$TMP/env CALLS=$TMP/calls ACTIVE=$TMP/active
mkdir -p "$Q/den-edge.container.d" "$S" "$E" "$ACTIVE"
cat > "$TMP/systemctl" <<EOF
#!/bin/sh
# is-active --quiet <unit>: active when a file of its name is in $ACTIVE. Anything else is recorded.
if [ "\$1" = is-active ]; then [ -e "$ACTIVE/\$3" ]; exit; fi
echo "\$*" >> "$CALLS"
[ "\$1" = restart ] && touch "$ACTIVE/\$2"
exit 0
EOF
chmod +x "$TMP/systemctl"
export DEN_STAMP_DIR=$TMP/stamps DEN_QUADLET_DIR=$Q DEN_SYSTEMD_DIR=$S DEN_SYSTEMCTL=$TMP/systemctl
# shellcheck source=unit-stamp.sh
. "$ROOT/unit-stamp.sh"

cat > "$Q/den-edge.container" <<EOF
[Container]
EnvironmentFile=$E/den-edge.env
Volume=$E/Caddyfile:/etc/caddy/Caddyfile:ro
Volume=$TMP:/data
EOF
echo 'PORT=8080' > "$E/den-edge.env"
echo ':8449 {}' > "$E/Caddyfile"
printf '[Socket]\nListenStream=0.0.0.0:8094\n' > "$S/den-edge.socket"
printf '[Container]\nImage=x@sha256:aa\n' > "$Q/den-edge.container.d/10-digest.conf"

restarts() { grep -c "^restart den-edge.service$" "$CALLS" 2>/dev/null || true; }
run() { restart_if_changed den-edge >/dev/null; }

run
check "a unit that is not running is started" test "$(restarts)" -eq 1
run
check "an unchanged, running unit is not restarted" test "$(restarts)" -eq 1

echo 'PORT=8081' > "$E/den-edge.env"; run
check "a changed env file restarts it" test "$(restarts)" -eq 2
run
check "...once" test "$(restarts)" -eq 2

echo ':8449 { respond 200 }' > "$E/Caddyfile"; run
check "a changed mounted file restarts it" test "$(restarts)" -eq 3

echo 'PidsLimit=64' >> "$Q/den-edge.container"; run
check "a changed Quadlet file restarts it" test "$(restarts)" -eq 4

printf '[Container]\nAddDevice=/dev/dri/renderD128\n' > "$Q/den-edge.container.d/20-gpu.conf"; run
check "a new drop-in restarts it" test "$(restarts)" -eq 5

printf '[Socket]\nListenStream=0.0.0.0:8094\nListenStream=0.0.0.0:8096\n' > "$S/den-edge.socket"; run
check "a changed socket restarts it" test "$(restarts)" -eq 6

printf '[Container]\nImage=x@sha256:bb\n' > "$Q/den-edge.container.d/10-digest.conf"
cp "$Q/den-edge.container.d/10-digest.conf" "$Q/den-edge.container.d/10-digest.conf.prev"; run
check "den-update's pin is not provisioning's to act on" test "$(restarts)" -eq 6

touch "$TMP/data-file-in-a-mounted-directory"; run
check "the contents of a mounted directory are not inputs" test "$(restarts)" -eq 6

rm "$ACTIVE/den-edge.service"; run
check "a stopped unit is started even when unchanged" test "$(restarts)" -eq 7

# The Reel rollout asks before it restarts den-hearth; unit_changed must answer without restarting anything.
before=$(wc -l < "$CALLS")
if unit_changed den-edge; then bad "unit_changed says unchanged for a running, unchanged unit"; else ok "unit_changed says unchanged for a running, unchanged unit"; fi
check "unit_changed restarts nothing" test "$(wc -l < "$CALLS")" -eq "$before"

# Controller credentials and its UDS change at runtime; directory contents must not look like provisioned inputs.
mkdir -p "$Q/den-hearth-controller.container.d" "$TMP/controller-state" "$TMP/controller-run"
cat > "$Q/den-hearth-controller.container" <<EOF
[Container]
EnvironmentFile=$E/den-hearth-controller.env
Volume=$TMP/controller-state:/state
Volume=$TMP/controller-run:/run/den-controller
EOF
echo 'DEN_EDGE_URL=http://127.0.0.1:8094' > "$E/den-hearth-controller.env"
touch "$ACTIVE/den-hearth-controller.service"
restart_if_changed den-hearth-controller >/dev/null
controller_restarts() { grep -c '^restart den-hearth-controller.service$' "$CALLS" 2>/dev/null || true; }
check "the new controller unit receives a provision stamp" test "$(controller_restarts)" -eq 1
echo credential > "$TMP/controller-state/controller.json"
touch "$TMP/controller-run/controller.sock"
restart_if_changed den-hearth-controller >/dev/null
check "controller state and socket contents do not restart it" test "$(controller_restarts)" -eq 1
echo 'DEN_EDGE_URL=http://127.0.0.1:18094' > "$E/den-hearth-controller.env"
restart_if_changed den-hearth-controller >/dev/null
check "a controller env change does restart it" test "$(controller_restarts)" -eq 2

# Provisioning re-renders every env file on every run, so a stamp holds only if the same .env renders the same bytes.
DEN_SECRETS=off DEN_ENV_DIR="$TMP/render-a" bash "$ROOT/render-env.sh" "$ROOT/.env.example" >/dev/null 2>&1
DEN_SECRETS=off DEN_ENV_DIR="$TMP/render-b" bash "$ROOT/render-env.sh" "$ROOT/.env.example" >/dev/null 2>&1
check "the same .env renders byte-identical env files" sh -c \
  "test -s '$TMP/render-a/den-edge.env' && test -s '$TMP/render-a/den-hearth.env' && diff -r '$TMP/render-a' '$TMP/render-b'"

# Provisioning restarts through these, not unconditionally.
P=$ROOT/provision-podman.sh
check "the stack restarts only changed units" grep -q 'restart_if_changed "\$s"' "$P"
check "den-lan-proxy too" grep -q 'restart_if_changed den-lan-proxy' "$P"
check "nothing in provisioning restarts the stack unconditionally" sh -c "! grep -qE 'systemctl restart \"\\\$s\\.service\"|systemctl restart den-lan-proxy' '$P'"
check "the Reel rollout restarts den-hearth only when it changed" grep -q 'unit_changed "\$REEL_UNIT"' "$P"

printf '%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
