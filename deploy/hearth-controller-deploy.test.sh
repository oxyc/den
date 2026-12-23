#!/usr/bin/env bash
set -euo pipefail
ROOT=$(cd "$(dirname "$0")" && pwd)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
PASS=0 FAIL=0
ok() { PASS=$((PASS + 1)); echo "ok - $1"; }
bad() { FAIL=$((FAIL + 1)); echo "not ok - $1" >&2; }
check() { local name=$1; shift; if "$@"; then ok "$name"; else bad "$name"; fi; }

Q=$ROOT/quadlet/den-hearth-controller.container
check "controller uses host networking" grep -qx 'Network=host' "$Q"
check "controller publishes no TCP port" sh -c "! grep -q '^PublishPort=' '$Q'"
check "controller state is private" grep -qx 'Volume=/var/lib/den/apple-tv-controller:/state' "$Q"
check "controller and Hearth share the UDS runtime" sh -c \
  "grep -qx 'Volume=/run/den-controller:/run/den-controller' '$Q' && grep -qx 'Volume=/run/den-controller:/run/den-controller' '$ROOT/quadlet/den-hearth.container'"
check "Hearth does not receive controller credentials" sh -c \
  "! grep -q 'apple-tv-controller' '$ROOT/quadlet/den-hearth.container'"
check "fresh controller is enrollment-gated" grep -qx 'ConditionPathExists=/var/lib/den/apple-tv-controller/enabled' "$Q"

DEN_SECRETS=off DEN_ENV_DIR="$TMP/env" bash "$ROOT/render-env.sh" "$ROOT/.env.example" >/dev/null 2>&1
check "controller env defaults to host-local Edge" grep -qx 'DEN_EDGE_URL=http://127.0.0.1:8094' "$TMP/env/den-hearth-controller.env"
printf 'HEARTH_CONTROLLER_EDGE_URL=https://edge.example\n' > "$TMP/custom.env"
DEN_SECRETS=off DEN_ENV_DIR="$TMP/custom-out" bash "$ROOT/render-env.sh" "$TMP/custom.env" >/dev/null 2>&1
check "controller Edge URL is configurable" grep -qx 'DEN_EDGE_URL=https://edge.example' "$TMP/custom-out/den-hearth-controller.env"

P=$ROOT/provision-podman.sh
check "controller state is an explicit backup root" grep -q 'STATE_PATHS=.*CONTROLLER_STATE_DIR' "$P"
check "controller state is not in the restic excludes" sh -c \
  "! sed -n '/cat > \"\$RESTIC_EXCLUDES\"/,/^EOF$/p' '$P' | grep -q '/var/lib/den/apple-tv-controller'"
check "setup wrapper is installed" grep -q 'den-hearth-controller-setup.sh.*den-hearth-controller-setup' "$P"
# The runtime dir is on tmpfs. Without a tmpfiles rule it is gone after a reboot and both hearth units
# crash-loop on `statfs /run/den-controller: no such file or directory`.
check "controller runtime dir is recreated at boot" sh -c \
  "sed -n '/cat > \\/etc\\/tmpfiles.d\\/den-controller.conf/,/^EOF\$/p' '$P' | grep -q '^d \$CONTROLLER_RUNTIME_DIR 0700 65532 65532 -\$'"
check "controller runtime tmpfiles rule is applied at provision time" \
  grep -qx 'systemd-tmpfiles --create /etc/tmpfiles.d/den-controller.conf' "$P"

mkdir -p "$TMP/quadlet/den-hearth-controller.container.d" "$TMP/setup-env" "$TMP/bin"
printf '[Container]\nImage=ghcr.io/oxyc/den-hearth-controller@sha256:%064d\n' 0 > "$TMP/quadlet/den-hearth-controller.container.d/10-digest.conf"
printf 'DEN_EDGE_URL=http://127.0.0.1:8094\n' > "$TMP/setup-env/den-hearth-controller.env"
cat > "$TMP/bin/systemctl" <<'EOF'
#!/bin/sh
echo "$*" >> "$CALLS"
[ "$1" != is-active ] || [ ! -e "$ACTIVE" ]
EOF
cat > "$TMP/bin/podman" <<'EOF'
#!/bin/sh
echo "$*" >> "$PODMAN_CALLS"
exit 0
EOF
chmod +x "$TMP/bin/systemctl" "$TMP/bin/podman"
export CALLS="$TMP/systemctl.calls" PODMAN_CALLS="$TMP/podman.calls" ACTIVE="$TMP/active"
uid=$(id -u) gid=$(id -g)
DEN_QUADLET_DIR="$TMP/quadlet" DEN_ENV_DIR="$TMP/setup-env" DEN_CONTROLLER_STATE_DIR="$TMP/state" \
  DEN_CONTROLLER_RUNTIME_DIR="$TMP/run" DEN_RUNTIME="$TMP/bin/podman" DEN_SYSTEMCTL="$TMP/bin/systemctl" \
  DEN_CONTROLLER_UID="$uid" DEN_CONTROLLER_GID="$gid" bash "$ROOT/den-hearth-controller-setup.sh" enroll >/dev/null
check "enroll stops the service before the CLI" grep -qx 'stop den-hearth-controller.service' "$CALLS"
check "enroll activates the condition marker" test -f "$TMP/state/enabled"
check "enroll starts the controller afterward" grep -qx 'start den-hearth-controller.service' "$CALLS"
check "setup uses the verified digest and host network" grep -q -- '--network host.*ghcr.io/oxyc/den-hearth-controller@sha256:.* enroll' "$PODMAN_CALLS"
check "setup replaces an abandoned interactive container" grep -q -- '--rm --replace -it --name den-hearth-controller-setup' "$PODMAN_CALLS"
check "setup mounts state and only the runtime socket directory" grep -q -- "-v $TMP/state:/state -v $TMP/run:/run/den-controller" "$PODMAN_CALLS"

echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
