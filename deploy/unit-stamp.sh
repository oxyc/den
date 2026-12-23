# Sourced by provision-podman.sh (bash). Restart a unit only when what provisioning hands it changed, so a re-run that
# changes nothing restarts nothing: every restart is a refusal window for the services behind it, and provisioning used
# to restart the whole stack every time.
#
# What a unit is handed: its Quadlet file and drop-ins, its socket, and what those name — the env files it reads and
# the files (not directories) it mounts. Not 10-digest.conf: the image is den-update's, which restarts the unit itself
# when it pins a new one. A stamp of all that is kept per unit after each restart; a unit restarts when its stamp
# differs, or when it is not running.
STAMP_DIR=${DEN_STAMP_DIR:-/var/lib/den/provisioned}
STAMP_QUADLET_DIR=${DEN_QUADLET_DIR:-/etc/containers/systemd}
STAMP_SYSTEMD_DIR=${DEN_SYSTEMD_DIR:-/etc/systemd/system}
STAMP_SYSTEMCTL=${DEN_SYSTEMCTL:-systemctl}

stamp_sha() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum | cut -d' ' -f1; else shasum -a 256 | cut -d' ' -f1; fi
}

# The fingerprint of everything provisioning hands unit $1.
unit_inputs_hash() {
  local unit=$1 f src
  local quadlet="$STAMP_QUADLET_DIR/$unit.container"
  local files=("$quadlet")
  for f in "$quadlet.d"/*.conf; do
    [ -e "$f" ] && [ "${f##*/}" != 10-digest.conf ] && files+=("$f")
  done
  [ -e "$STAMP_SYSTEMD_DIR/$unit.socket" ] && files+=("$STAMP_SYSTEMD_DIR/$unit.socket")
  local named=()
  while IFS= read -r src; do
    [ -f "$src" ] && named+=("$src")
  done < <(sed -n -e 's/^EnvironmentFile=-\{0,1\}//p' -e 's/^Volume=\([^:]*\):.*/\1/p' "${files[@]}" 2>/dev/null)
  for f in "${files[@]}" "${named[@]}"; do
    printf '%s ' "$f"
    if [ -f "$f" ]; then stamp_sha < "$f"; else echo missing; fi
  done | stamp_sha
}

# True when unit $1 needs a restart to run what provisioning has laid down.
unit_changed() {
  ! "$STAMP_SYSTEMCTL" is-active --quiet "$1.service" ||
    [ "$(cat "$STAMP_DIR/$1" 2>/dev/null)" != "$(unit_inputs_hash "$1")" ]
}

# Record that unit $1 is running what provisioning has laid down.
mark_unit() {
  install -d "$STAMP_DIR"
  unit_inputs_hash "$1" > "$STAMP_DIR/$1"
}

restart_if_changed() {
  if unit_changed "$1"; then
    "$STAMP_SYSTEMCTL" restart "$1.service"
    mark_unit "$1"
  else
    echo "  $1: unchanged and running, not restarted"
  fi
}
