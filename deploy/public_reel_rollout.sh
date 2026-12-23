#!/usr/bin/env bash
# A crash-safe two-phase publication gate for Reel's (den-hearth's) direct public routes.
set -euo pipefail

LISTENER_ENV="${DEN_PUBLIC_LISTENER_ENV:-/etc/den/env/den-public-listener.env}"
LIVE_FRAGMENT="${DEN_PUBLIC_REEL_FRAGMENT:-/etc/den/public/reel.caddy}"
SOURCE_FRAGMENT="${DEN_PUBLIC_REEL_SOURCE:-/opt/den/deploy/public/reel.caddy}"
PENDING="${DEN_PUBLIC_REEL_PENDING:-/etc/den/public/reel-rollout-pending}"
BACKUP_FRAGMENT="${DEN_PUBLIC_REEL_BACKUP:-${PENDING}.previous}"
PROXY_SERVICE="${DEN_PUBLIC_PROXY_SERVICE:-den-public-proxy.service}"
LISTENER_SERVICE="${DEN_PUBLIC_LISTENER_SERVICE:-den-public-listener.service}"
REEL_SERVICE="${DEN_REEL_SERVICE:-den-hearth.service}"
LAN_PROXY_SERVICE="${DEN_LAN_PROXY_SERVICE:-den-lan-proxy.service}"
LAN_PROXY_ENV="${DEN_LAN_PROXY_ENV:-/etc/den/env/den-lan-proxy.env}"
PUBLIC_HOST_ENV="${DEN_PUBLIC_HOST_ENV:-/etc/den/env/den-public-host.env}"
SYSTEMCTL="${DEN_SYSTEMCTL:-systemctl}"
CURL="${DEN_CURL:-curl}"
RUNTIME="${DEN_RUNTIME:-podman}"
CADDY_IMAGE="${DEN_CADDY_IMAGE:-docker.io/library/caddy@sha256:de23def33b17fb5d1290b0f6c2add1d70780e52341896c00a4c8a2a2fe9d355e}"
CADDYFILE="${DEN_PUBLIC_CADDYFILE:-/etc/den/public/Caddyfile}"
ACCESS_LOG_CONFIG="${DEN_CADDY_ACCESS_LOG_CONFIG:-/etc/den/public/access-log.caddy}"
CERT_DIR="${DEN_PUBLIC_CERT_DIR:-/etc/den/public-cert}"
READY_ATTEMPTS="${DEN_REEL_READY_ATTEMPTS:-20}"
READY_DELAY="${DEN_REEL_READY_DELAY:-1}"
LAN_READY_ATTEMPTS="${DEN_LAN_READY_ATTEMPTS:-20}"
LAN_READY_DELAY="${DEN_LAN_READY_DELAY:-0.1}"
READY_URL="${DEN_REEL_READY_URL:-http://127.0.0.1:8092/_internal/validate/m/s/AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA?s=deliberately-invalid}"
SYNC="${DEN_SYNC:-sync}"
SHA256="${DEN_SHA256:-sha256sum}"
FLOCK="${DEN_FLOCK:-flock}"

sync_path() {
  "$SYNC" -f "$1" 2>/dev/null || "$SYNC"
}

install_fragment() {
  source=$1
  mkdir -p "$(dirname "$LIVE_FRAGMENT")"
  staged="$(mktemp "${LIVE_FRAGMENT}.new.XXXXXX")"
  if [ -n "$source" ]; then
    install -m 0644 "$source" "$staged"
  else
    install -m 0644 /dev/null "$staged"
  fi
  sync_path "$staged"
  mv -f "$staged" "$LIVE_FRAGMENT"
  sync_path "$(dirname "$LIVE_FRAGMENT")"
}

inactive() {
  # `is-active` returns nonzero for both a stopped unit and an operational error (and for transitional states).
  # Only a successful property query naming a terminal state proves that Caddy cannot still become active.
  state=$("$SYSTEMCTL" show --property=ActiveState --value "$1") || return 1
  case "$state" in
    inactive|failed) return 0 ;;
    *) return 1 ;;
  esac
}

active_state() {
  "$SYSTEMCTL" show --property=ActiveState --value "$1"
}

fragment_digest() {
  "$SHA256" "$1" | awk '{print $1}'
}

empty_digest() {
  printf '' | "$SHA256" | awk '{print $1}'
}

marker_value() {
  key=$1
  [ -f "$PENDING" ] || return 1
  sed -n "s/^${key}=//p" "$PENDING" | head -1
}

# Every phase names the intended fragment generation before it changes the file or live listener. The public unit's
# ConditionPathExists gate understands old empty markers too; a new helper treats those as a pending withdrawal and
# rewrites them before continuing.
write_pending() {
  desired=$1
  digest=$2
  previous=${3:-$(marker_value previous 2>/dev/null || true)}
  lan_was_active=${4:-$(marker_value lan_was_active 2>/dev/null || true)}
  proved=${5:-0}
  [ -n "$previous" ] || previous=unknown
  [ -n "$lan_was_active" ] || lan_was_active=unknown
  mkdir -p "$(dirname "$PENDING")"
  staged="$(mktemp "${PENDING}.new.XXXXXX")"
  printf 'version=1\ndesired=%s\ndigest=%s\nprevious=%s\nlan_was_active=%s\nproved=%s\n' \
    "$desired" "$digest" "$previous" "$lan_was_active" "$proved" > "$staged"
  chmod 0644 "$staged"
  sync_path "$staged"
  mv -f "$staged" "$PENDING"
  sync_path "$(dirname "$PENDING")"
}

lan_probe_base() {
  host=$(sed -n 's/^DEN_LAN_HOST=//p' "$PUBLIC_HOST_ENV" 2>/dev/null | head -1)
  address=$(sed -n 's/^DEN_LAN=//p' "$LAN_PROXY_ENV" 2>/dev/null | head -1)
  [ -n "$host" ] && [ -n "$address" ] || return 1
  printf '%s\t%s\n' "$host" "$address"
}

# Prove both halves of the shared LAN listener after a generation switch: Remux's catch-all remains healthy, and the
# Reel matcher is either the signed backend's exact refusal contract or absent. Tests replace this with a deterministic
# production-path probe; deployed hosts use the real TLS listener and its configured name/address.
prove_lan_generation() {
  desired=$1
  digest=$2
  if [ -n "${DEN_LAN_PROVE:-}" ]; then
    "$DEN_LAN_PROVE" "$desired" "$digest"
    return
  fi
  pair=$(lan_probe_base) || { echo "cannot determine the configured LAN listener origin" >&2; return 1; }
  host=${pair%%$'\t'*}
  address=${pair#*$'\t'}
  base="https://${host}:8449"
  body=$(mktemp)
  status=
  # systemd considers the container started before Caddy has bound its TLS listener. A single immediate curl races
  # that hand-off and can fail a healthy generation closed. Retry only this readiness boundary, for at most two
  # seconds by default; the route-contract proof below still runs exactly once after health is live.
  for _ in $(seq 1 "$LAN_READY_ATTEMPTS"); do
    status=$("$CURL" -sS -m 4 --resolve "${host}:8449:${address}" -o "$body" -w '%{http_code}' \
      "$base/remux/health" 2>/dev/null || true)
    if [ "$status" = 200 ] && grep -q '"status":"ok"' "$body"; then break; fi
    sleep "$LAN_READY_DELAY"
  done
  if [ "$status" != 200 ] || ! grep -q '"status":"ok"' "$body"; then
    echo "$LAN_PROXY_SERVICE did not preserve the Remux health route" >&2
    rm -f "$body"
    return 1
  fi
  status=$("$CURL" -sS -m 4 --resolve "${host}:8449:${address}" -o "$body" -w '%{http_code}' \
    "$base/reel/m/s/AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA?s=deliberately-invalid" 2>/dev/null || true)
  valid=1
  if [ "$desired" = published ]; then
    if [ "$status" = 403 ] && python3 -c \
        'import json,sys; value=json.load(open(sys.argv[1])); expected={"error":"bad_signature","detail":"This URL is not one this server serves."}; raise SystemExit(0 if value == expected else 1)' \
        "$body"; then
      valid=0
    fi
  else
    [ "$status" = 404 ] && valid=0
  fi
  rm -f "$body"
  [ "$valid" -eq 0 ] || {
    echo "$LAN_PROXY_SERVICE did not load the intended $desired Reel generation ($digest)" >&2
    return 1
  }
}

# A stopped/failed unit cannot retain an old inode and is therefore a proved fail-closed outcome. A running unit must
# restart onto the replacement inode and answer the live route probes. Transitional or unreadable state is never
# guessed safe.
refresh_lan() {
  desired=$1
  digest=$2
  state=$(active_state "$LAN_PROXY_SERVICE") || return 1
  case "$state" in
    inactive|failed) return 0 ;;
    active)
      "$SYSTEMCTL" restart "$LAN_PROXY_SERVICE" || return 1
      prove_lan_generation "$desired" "$digest"
      ;;
    *) echo "$LAN_PROXY_SERVICE is in transitional state $state" >&2; return 1 ;;
  esac
}

restore_lan() {
  source=$1
  desired=$2
  [ -r "$source" ] || return 1
  validate_caddy "$source" || return 1
  install_fragment "$source"
  digest=$(fragment_digest "$LIVE_FRAGMENT")
  write_pending "$desired" "$digest"
  state=$(active_state "$LAN_PROXY_SERVICE") || return 1
  case "$state" in
    active) refresh_lan "$desired" "$digest" ;;
    inactive|failed)
      if [ "$(marker_value lan_was_active 2>/dev/null || true)" = 1 ]; then
        "$SYSTEMCTL" restart "$LAN_PROXY_SERVICE" && prove_lan_generation "$desired" "$digest"
      else
        return 0
      fi
      ;;
    *) return 1 ;;
  esac || return 1
  write_pending "$desired" "$digest" "" "" 1
}

validate_empty_caddy() {
  empty=$(mktemp "${LIVE_FRAGMENT}.empty.XXXXXX")
  if validate_caddy "$empty"; then
    rm -f "$empty"
    return 0
  fi
  rm -f "$empty"
  return 1
}

restore_withdrawn_lan() {
  empty=$(mktemp "${LIVE_FRAGMENT}.empty.XXXXXX")
  if restore_lan "$empty" withdrawn; then
    rm -f "$empty"
    return 0
  fi
  rm -f "$empty"
  return 1
}

stop_and_prove() {
  service=$1
  "$SYSTEMCTL" stop "$service" 2>/dev/null || {
    inactive "$service" && return 0
    return 1
  }
  inactive "$service"
}

# Persist the systemd condition before touching either the route or backend environment. A reboot at any following
# instruction still cannot start the proxy. Stopping the listener discards its in-process grant model rather than
# leaving it convinced that an externally stopped proxy is alive.
prepare() {
  if [ ! -f "$PENDING" ]; then
    mkdir -p "$(dirname "$PENDING")"
    if [ -f "$LIVE_FRAGMENT" ]; then
      install -m 0644 "$LIVE_FRAGMENT" "$BACKUP_FRAGMENT"
    else
      install -m 0644 /dev/null "$BACKUP_FRAGMENT"
    fi
    sync_path "$BACKUP_FRAGMENT"
    previous=withdrawn
    [ ! -s "$BACKUP_FRAGMENT" ] || previous=published
    state=$(active_state "$LAN_PROXY_SERVICE") || state=unknown
    lan_was_active=0
    [ "$state" != active ] || lan_was_active=1
    write_pending withdrawn "$(empty_digest)" "$previous" "$lan_was_active"
  elif [ ! -f "$BACKUP_FRAGMENT" ]; then
    # An empty marker from an older helper has already lost the pre-transaction generation. Preserve only the current
    # on-disk fragment and continue fail closed; never invent that the live process loaded it.
    install -m 0644 "${LIVE_FRAGMENT:-/dev/null}" "$BACKUP_FRAGMENT" 2>/dev/null \
      || install -m 0644 /dev/null "$BACKUP_FRAGMENT"
    sync_path "$BACKUP_FRAGMENT"
  fi
  stop_and_prove "$LISTENER_SERVICE"
  stop_and_prove "$PROXY_SERVICE"
  validate_empty_caddy
  write_pending withdrawn "$(empty_digest)"
  install_fragment ""
  digest=$(fragment_digest "$LIVE_FRAGMENT")
  write_pending withdrawn "$digest"
  if ! refresh_lan withdrawn "$digest"; then
    previous=$(marker_value previous 2>/dev/null || true)
    [ "$previous" = published ] || previous=withdrawn
    restore_lan "$BACKUP_FRAGMENT" "$previous" \
      || stop_and_prove "$LAN_PROXY_SERVICE" \
      || echo "$LAN_PROXY_SERVICE could not restore its previous generation or stop fail closed" >&2
    return 1
  fi
  write_pending withdrawn "$digest" "" "" 1
}

validator_ready() {
  body="$(mktemp)"
  status="$("$CURL" -sS -m 2 -o "$body" -w '%{http_code}' "$READY_URL" 2>/dev/null || true)"
  valid=1
  if [ "$status" = 403 ]; then
    python3 -c 'import json,sys; value=json.load(open(sys.argv[1])); expected={"error":"bad_signature","detail":"This URL is not one this server serves."}; raise SystemExit(0 if value == expected else 1)' "$body" \
      || valid=0
  else
    valid=0
  fi
  rm -f "$body"
  [ "$valid" -eq 1 ]
}

wait_validator() {
  for _ in $(seq 1 "$READY_ATTEMPTS"); do
    validator_ready && return 0
    sleep "$READY_DELAY"
  done
  return 1
}

validate_caddy() {
  candidate=$1
  if [ -n "${DEN_CADDY_VALIDATE:-}" ]; then
    "$DEN_CADDY_VALIDATE" "$candidate"
    return
  fi
  # Adapt the complete imported configuration without needing live certificates or opening a socket.
  "$RUNTIME" run --rm --network none \
    -v "$CADDYFILE:/etc/caddy/Caddyfile:ro" \
    -v "$ACCESS_LOG_CONFIG:/etc/caddy/access-log.caddy:ro" \
    -v "$candidate:/etc/caddy/reel.caddy:ro" \
    -v "$CERT_DIR:/cert:ro" \
    "$CADDY_IMAGE" caddy adapt --config /etc/caddy/Caddyfile >/dev/null
}

clear_pending() {
  # The fragment and proved LAN generation must reach stable storage before marker deletion can permit a public
  # boot/start. The backup goes first: a crash can leave an unused backup, but never remove the gate first.
  sync_path "$LIVE_FRAGMENT"
  rm -f "$BACKUP_FRAGMENT"
  rm -f "$PENDING"
  sync_path "$(dirname "$PENDING")"
}

# Commit against an already-running den-hearth (den-update) or restart it first (provisioning). Caddy remains condition-
# gated and stopped throughout; only a validated backend and complete configuration can precede marker removal.
commit() {
  restart_backend=$1
  [ -f "$PENDING" ] || { echo "public Reel rollout has no durable prepare marker" >&2; return 1; }
  enabled=0
  grep -qx 'REEL_DIRECT_ENABLED=1' "$LISTENER_ENV" && enabled=1
  if [ "$enabled" -eq 0 ]; then
    validate_caddy "$LIVE_FRAGMENT"
    inactive "$PROXY_SERVICE"
    digest=$(fragment_digest "$LIVE_FRAGMENT")
    if [ -s "$LIVE_FRAGMENT" ] || [ "$(marker_value desired 2>/dev/null || true)" != withdrawn ] \
        || [ "$(marker_value digest 2>/dev/null || true)" != "$digest" ] \
        || [ "$(marker_value proved 2>/dev/null || true)" != 1 ]; then
      install_fragment ""
      digest=$(fragment_digest "$LIVE_FRAGMENT")
      write_pending withdrawn "$digest"
    fi
    if [ "$(marker_value proved 2>/dev/null || true)" != 1 ] && ! refresh_lan withdrawn "$digest"; then
      # The backend has not been restarted or had its signing secret removed yet. Restore the pre-transaction signed
      # generation when possible so Remux stays available; the durable gate remains for a retry either way.
      previous=$(marker_value previous 2>/dev/null || true)
      [ "$previous" = published ] || previous=withdrawn
      restore_lan "$BACKUP_FRAGMENT" "$previous" \
        || stop_and_prove "$LAN_PROXY_SERVICE" \
        || echo "$LAN_PROXY_SERVICE could not restore its previous generation or stop fail closed" >&2
      return 1
    fi
    if [ "$(marker_value proved 2>/dev/null || true)" != 1 ]; then
      write_pending withdrawn "$digest" "" "" 1
    fi
    clear_pending
    return 0
  fi
  if [ "$restart_backend" -eq 1 ]; then
    "$SYSTEMCTL" restart "$REEL_SERVICE"
  fi
  if ! wait_validator; then
    echo "Reel (den-hearth) did not prove the signed bounded direct-media validator contract; public routes remain disabled" >&2
    return 1
  fi
  validate_caddy "$SOURCE_FRAGMENT"
  inactive "$PROXY_SERVICE"
  source_digest=$(fragment_digest "$SOURCE_FRAGMENT")
  write_pending published "$source_digest"
  install_fragment "$SOURCE_FRAGMENT"
  if ! inactive "$PROXY_SERVICE"; then
    # A concurrent/unfinished start must never be left with a publishable fragment while the durable marker stays.
    install_fragment ""
    digest=$(fragment_digest "$LIVE_FRAGMENT")
    write_pending withdrawn "$digest"
    refresh_lan withdrawn "$digest" || stop_and_prove "$LAN_PROXY_SERVICE" || true
    return 1
  fi
  digest=$(fragment_digest "$LIVE_FRAGMENT")
  write_pending published "$digest"
  if ! refresh_lan published "$digest"; then
    # Keep the transaction recoverable and Remux usable on the known-valid empty fragment. The backend remains
    # signed, so a failed rollback may stop only the TLS listener; it never leaves a stale unsigned Reel route live.
    restore_withdrawn_lan \
      || stop_and_prove "$LAN_PROXY_SERVICE" \
      || echo "$LAN_PROXY_SERVICE could not restore the withdrawn generation or stop fail closed" >&2
    return 1
  fi
  write_pending published "$digest" "" "" 1
  clear_pending
}

mkdir -p "$(dirname "$PENDING")"
exec 9>"${PENDING}.lock"
"$FLOCK" 9

case "${1:-apply}" in
  prepare) prepare ;;
  commit) commit 0 ;;
  commit-restart) commit 1 ;;
  apply) prepare; commit 1 ;;
  *) echo "usage: $0 [prepare|commit|commit-restart|apply]" >&2; exit 2 ;;
esac
