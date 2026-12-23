#!/usr/bin/env bash
# Provision a host to run the Den stack under Podman (daemonless) + Quadlet: each addon is a systemd
# unit, updated by den-update (health-gated, digest-pinned). Run as root on the Den host, from the copy of
# this directory at /opt/den/deploy (a file copy, not a clone; deploy/README.md "Rebuilding the box"):
#
#   /opt/den/deploy/provision-podman.sh
#
# Idempotent; safe to re-run (re-renders env files, re-lays the units, and restarts only the services whose unit, env or
# mounted files changed, or that are not running: unit-stamp.sh). Assumes
# the published ports are free — if you're switching a host off the Docker stack, stop that first.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
QUADLET_SRC="$SCRIPT_DIR/quadlet"
ENV_SRC="$SCRIPT_DIR/.env"
ATLAS_DATA_DIR="/var/lib/den/atlas-data"
EDGE_DATA_DIR="/var/lib/den/edge-data"
EDGE_PROVIDER_CACHE_DIR="/var/lib/den/edge-provider-cache"
CONTROLLER_STATE_DIR="/var/lib/den/apple-tv-controller"
CONTROLLER_RUNTIME_DIR="/run/den-controller"
# Every addon's writable state, bind-mounted into its container. Owned by 65532: every den addon image
# runs as that non-root uid, and a dir it cannot write turns that addon's cache off.
CACHE_DIRS="/var/lib/den/atlas-cache $EDGE_DATA_DIR \
$EDGE_PROVIDER_CACHE_DIR/tmdb $EDGE_PROVIDER_CACHE_DIR/ratings $EDGE_PROVIDER_CACHE_DIR/warnings \
$EDGE_PROVIDER_CACHE_DIR/skipdb $EDGE_PROVIDER_CACHE_DIR/title-metadata \
/var/lib/den/hearth-cache /var/lib/den/hearth-cache/scout /var/lib/den/hearth-cache/reel /var/lib/den/hearth-cache/subs \
/var/lib/den/hearth-cache/remux"
# den-hearth is Scout, Reel, Subtitles and Remux in one container. The public Reel rollout restarts and waits on it
# (it validates Reel on :8092).
SERVICES="den-embed den-atlas den-hearth den-edge den-mcp den-hearth-controller"
REEL_UNIT=den-hearth
CADDY_IMAGE="docker.io/library/caddy@sha256:de23def33b17fb5d1290b0f6c2add1d70780e52341896c00a4c8a2a2fe9d355e"
REEL_ROLLOUT_PENDING=/etc/den/public/reel-rollout-pending

log() { printf '\n=== %s ===\n' "$*"; }
# restart_if_changed, unit_changed, mark_unit: a re-run restarts only the units whose inputs changed.
# shellcheck source=unit-stamp.sh
. "$SCRIPT_DIR/unit-stamp.sh"

# den-edge serves the Cast host itself (den-edge#569), so the den-cast unit retires below, but only once the RUNNING
# den-edge answers that host with the Cast page: an older one would answer that public name as den-edge, outside
# Access. Checked before anything changes, against the env den-edge is running with.
CAST_RETIRING=0
if [ -e /etc/containers/systemd/den-cast.container ]; then
  cast_host=$(sed -n 's#^CAST_ORIGIN=https://##p' /etc/den/env/den-edge.env 2>/dev/null | head -n 1)
  if [ -n "$cast_host" ]; then
    cast_body=$(curl -fsS -m 20 -H "Host: $cast_host" http://127.0.0.1:8094/health 2>/dev/null || true)
    if [[ "$cast_body" != *'<title>Den Cast</title>'* ]]; then
      echo "den-edge does not serve the Cast page on $cast_host yet: release it, run 'den-update den-edge'," >&2
      echo "then provision again. Nothing was changed." >&2
      exit 1
    fi
  fi
  CAST_RETIRING=1
fi
# den-cast holds host :8096 until den-edge takes it over, so it goes just before den-edge's first restart, the
# provider-cache migration below: a den-edge started while den-cast still binds :8096 cannot start at all.
retire_cast() {
  log "retiring den-cast (den-edge serves the Cast host)"
  systemctl stop den-cast.service 2>/dev/null || true
  podman rm -f den-cast >/dev/null 2>&1 || true
  rm -rf /etc/containers/systemd/den-cast.container /etc/containers/systemd/den-cast.container.d \
    /etc/containers/systemd/den-cast.network /etc/den/hold/den-cast
  systemctl daemon-reload
  systemctl reset-failed den-cast.service 2>/dev/null || true
  podman network rm den-cast >/dev/null 2>&1 || true
}

log "podman + netavark + aardvark-dns (name-based DNS on den.network)"
if ! command -v podman >/dev/null; then
  apt-get update -qq
  apt-get install -y -qq podman netavark aardvark-dns
fi
if ! command -v nft >/dev/null; then
  apt-get update -qq
  apt-get install -y -qq nftables
fi

log "journald: in RAM, capped"
# Addon logs serve live debugging; nothing needs them across a restart, and keeping them off disk means no
# writes on an otherwise idle box. Capped, because LOG_REQUESTS is on and a busy evening must not grow it.
install -d /etc/systemd/journald.conf.d
cat > /etc/systemd/journald.conf.d/volatile.conf <<'EOF'
# Written by provision-podman.sh — edit the script, not this file.
[Journal]
Storage=volatile
RuntimeMaxUse=40M
EOF
systemctl restart systemd-journald
install -d /etc/containers/containers.conf.d
cat > /etc/containers/containers.conf.d/den-volatile-events.conf <<'EOF'
# Written by provision-podman.sh. Podman lifecycle events follow the volatile journal too.
[engine]
events_logger="journald"
EOF

log "withdraw public Reel routes before changing backend trust"
install -d -m 0750 /etc/den/public
install -m 0644 "$SCRIPT_DIR/public/access-log.caddy" /etc/den/public/access-log.caddy
install -m 0755 "$SCRIPT_DIR/public_reel_rollout.sh" /usr/local/bin/den-public-reel-rollout
# This drop-in gates the unit generated by the previous provision too. Persist it and its marker before render-env
# can remove/rotate the signing secret; a failure or reboot anywhere after this point cannot start public Caddy.
install -d /etc/systemd/system/den-public-proxy.service.d
cat > /etc/systemd/system/den-public-proxy.service.d/20-reel-rollout.conf <<EOF
[Unit]
ConditionPathExists=!$REEL_ROLLOUT_PENDING
EOF
systemctl daemon-reload
DEN_PUBLIC_REEL_PENDING="$REEL_ROLLOUT_PENDING" /usr/local/bin/den-public-reel-rollout prepare

log "render per-service env files (applies .env defaults + keeps the selective-env boundary)"
DEN_ENV_DIR=/etc/den/env "$SCRIPT_DIR/render-env.sh" "$ENV_SRC"

log "state dirs + atlas dataset sync script (absolute paths, decoupled from the repo checkout)"
# The dataset lives on DISK, not tmpfs. atlas mmaps the store, and mapping a file on tmpfs buys nothing:
# tmpfs pages ARE RAM and are charged to the cgroup, so a 131 MB store would simply be resident, on top of
# the copy in the filesystem. On disk it is page-cache-backed and reclaimable under pressure.
#
# It also dissolves the 2x staging peak: atlas-dataset-sync stages a new generation INSIDE $ATLAS_DATA_DIR
# (the rename has to be atomic, so it cannot stage elsewhere), which on a 1 GB tmpfs meant the live set and
# the incoming set had to fit together. That ceiling is what made the sync fail outright once already.
#
# Idempotent: the mount is only torn down if one is actually there. On the happy path the contents are
# carried across rather than re-fetched; if this is interrupted between the unmount and the copy back,
# the data dir is left empty and a re-run skips this block (nothing is mounted any more), so the sync
# timer re-fetches the generation and leaves ~360 MB orphaned in `$ATLAS_DATA_DIR.disk` to delete by hand.
# Recoverable either way, which is the property that matters.
if findmnt -no FSTYPE "$ATLAS_DATA_DIR" 2>/dev/null | grep -qx tmpfs; then
  log "moving $ATLAS_DATA_DIR off tmpfs onto disk"
  systemctl stop den-atlas.service 2>/dev/null || true
  rm -rf "$ATLAS_DATA_DIR.disk"
  install -d "$ATLAS_DATA_DIR.disk"
  # NOT `|| true`. The umount below destroys the source, so a swallowed copy failure means the partial
  # set is copied back and then LOOKS complete: the reseed at the bottom of this block checks only that
  # `dataset.meta.json` is non-empty, and the sync's content gate exits 0 whenever the release meta
  # byte-matches the local one — so a truncated blob under a matching manifest is never repaired by
  # anything. Better to abort with the tmpfs still mounted and the data still in it.
  cp -a "$ATLAS_DATA_DIR/." "$ATLAS_DATA_DIR.disk/"
  # And prove it arrived before the source goes away. `cp` can exit 0 on a full disk with some
  # filesystems, and this is the last moment the original still exists.
  #
  # BYTES, not a file count. A `cp` that exits 0 having written a SHORT file leaves the count identical,
  # so counting files passed exactly the case this comment names and unmounted over a truncated store.
  # Counting bytes catches both a missing file and a short one; `du -s` is per-directory and needs no
  # per-file loop.
  before="$(du -s --bytes "$ATLAS_DATA_DIR" | cut -f1)"
  after="$(du -s --bytes "$ATLAS_DATA_DIR.disk" | cut -f1)"
  if [ "$before" != "$after" ]; then
    echo "  refusing to unmount: copied $after of $before bytes to $ATLAS_DATA_DIR.disk" >&2
    exit 1
  fi
  umount "$ATLAS_DATA_DIR"
  # fstab first: an unmount without this comes back on the next boot, silently.
  sed -i "\#^tmpfs[[:space:]]\+$ATLAS_DATA_DIR[[:space:]]#d" /etc/fstab
  install -d "$ATLAS_DATA_DIR"
  cp -a "$ATLAS_DATA_DIR.disk/." "$ATLAS_DATA_DIR/"
  rm -rf "$ATLAS_DATA_DIR.disk"
  systemctl daemon-reload
  systemctl start den-atlas.service 2>/dev/null || true
fi
install -d "$ATLAS_DATA_DIR"
for d in $CACHE_DIRS; do install -d "$d" && chown 65532:65532 "$d"; done
# Unlike the cache dirs above, the controller holds a non-recreatable Companion credential here. Both images run as
# uid 65532 and no other container receives the mount.
install -d -o 65532 -g 65532 -m 0700 "$CONTROLLER_STATE_DIR"
# The runtime socket directory is shared with den-hearth, and it lives on /run — tmpfs, so a plain `install -d` here
# survives only until the next reboot. After one, BOTH units bind-mount a path that no longer exists and crash-loop
# on `statfs /run/den-controller: no such file or directory` until their restart limit, taking streams, trailers,
# subtitles and browser playback down until someone recreates the directory by hand. A tmpfiles rule recreates it on
# every boot, before any service starts, which is how /run/den-public below is already handled.
install -d /etc/tmpfiles.d
cat > /etc/tmpfiles.d/den-controller.conf <<EOF
# Written by provision-podman.sh. Holds the mode-0600 controller socket that den-hearth and
# den-hearth-controller share; both bind-mount this directory, so it must exist before either starts.
d $CONTROLLER_RUNTIME_DIR 0700 65532 65532 -
EOF
systemd-tmpfiles --create /etc/tmpfiles.d/den-controller.conf
# Before anything that calls it: the dataset sync and den-update purge Cloudflare once atlas serves new data.
install -m 0755 "$SCRIPT_DIR/den-cloudflare-purge.sh" /usr/local/bin/den-cloudflare-purge
install -m 0755 "$SCRIPT_DIR/atlas-dataset-sync.sh" /usr/local/bin/atlas-dataset-sync
install -m 0755 "$SCRIPT_DIR/den-embed-proof.py" /usr/local/bin/den-embed-proof
if [ ! -s "$ATLAS_DATA_DIR/dataset.meta.json" ]; then
  log "seeding the atlas dataset (first run)"
  ATLAS_DATA_DIR="$ATLAS_DATA_DIR" ATLAS_UNIT=den-atlas \
    /usr/local/bin/atlas-dataset-sync || echo "  warn: initial sync failed — the timer will retry"
fi

log "install Quadlet units + generate systemd services"
install -d /etc/containers/systemd
check_network() {
  network=$1 expected=$2
  if podman network exists "$network"; then
    live_network=$(podman network inspect "$network" --format '{{range .Subnets}}{{.Subnet}} {{.Gateway}}{{end}}')
    if [ "$live_network" != "$expected" ]; then
      echo "$network network is $live_network; expected $expected" >&2
      echo "stop its containers, remove only the $network network, then rerun provisioning" >&2
      exit 1
    fi
  fi
}
check_network den "10.89.0.0/24 10.89.0.1"
# Persist the migration gate before installing the unit that understands it. The currently-running old unit ignores
# this separate marker and keeps serving; after the copy/reload, however, a reboot cannot start on empty child mounts.
log "prepare persistent den-edge provider-cache migration"
EDGE_DATA_DIR="$EDGE_DATA_DIR" EDGE_PROVIDER_CACHE_DIR="$EDGE_PROVIDER_CACHE_DIR" \
  bash "$SCRIPT_DIR/migrate-edge-provider-cache.sh" prepare
install -m 0644 "$QUADLET_SRC"/*.container "$QUADLET_SRC"/*.network /etc/containers/systemd/
# den-edge's and den-hearth's host ports are plain systemd sockets (Quadlet reads no .socket), so a restart of either
# container queues connections instead of refusing them.
install -m 0644 "$QUADLET_SRC"/*.socket /etc/systemd/system/
# The GPU for Remux's transcodes, only where the host passed one into this container. The render
# node's group is read here rather than pinned: it is this container's own gid for `render`, which is not
# the host's and can change with a new base image. den-update's 10-digest.conf sits beside it.
gpu_dropin=/etc/containers/systemd/den-hearth.container.d/20-gpu.conf
if [ -c /dev/dri/renderD128 ]; then
  install -d /etc/containers/systemd/den-hearth.container.d
  cat > "$gpu_dropin" <<EOF
# Written by provision-podman.sh — edit the script, not this file.
[Container]
AddDevice=/dev/dri/renderD128
GroupAdd=$(stat -c %g /dev/dri/renderD128)
EOF
else
  rm -f "$gpu_dropin"
fi
systemctl daemon-reload

# The marker now gates the installed mount-aware unit. Stop -> rename -> verify -> clear -> start is one narrow phase;
# a failure/reboot before verification leaves edge deliberately stopped rather than creating split cache histories.
if [ "$CAST_RETIRING" -eq 1 ]; then retire_cast; fi
log "persistent den-edge provider cache (kept across deploys, excluded from backup)"
EDGE_DATA_DIR="$EDGE_DATA_DIR" EDGE_PROVIDER_CACHE_DIR="$EDGE_PROVIDER_CACHE_DIR" \
  bash "$SCRIPT_DIR/migrate-edge-provider-cache.sh"

log "den-edge's and den-hearth's listening sockets"
# A box still on a unit that published its ports itself holds them until that container stops (podman binds a
# published port as well as forwarding it), so the socket can bind only once it has. The one stop here hands them over;
# once the socket is active every later restart keeps them open and nothing is refused. After den-cast's retirement,
# which frees :8096, and after the provider-cache migration, whose marker keeps den-edge from starting: an active
# socket would keep trying to start it on every connection.
for s in den-edge den-hearth; do
  if ! systemctl is-active --quiet "$s.socket"; then
    systemctl stop "$s.service" 2>/dev/null || true
  fi
  systemctl enable --now "$s.socket"
done

# den-public-proxy is normally stopped, so an aggressive unused-image prune would otherwise delete it. A stopped,
# networkless cache container holds the immutable digest with zero CPU/RAM; first playback never pulls Docker Hub.
if ! podman image exists "$CADDY_IMAGE"; then
  podman pull "$CADDY_IMAGE"
fi
if podman container exists den-public-proxy-image-cache && \
   [ "$(podman inspect --format '{{.ImageName}}' den-public-proxy-image-cache)" != "$CADDY_IMAGE" ]; then
  podman rm den-public-proxy-image-cache >/dev/null
fi
if ! podman container exists den-public-proxy-image-cache; then
  podman create --name den-public-proxy-image-cache --network none --read-only \
    --entrypoint /bin/true "$CADDY_IMAGE" >/dev/null
fi

log "on-demand public signed-media gate (closed, with no proxy process, while idle)"
install -d /etc/tmpfiles.d
cat > /etc/tmpfiles.d/den-public.conf <<'EOF'
# Written by provision-podman.sh. den-edge bind-mounts this even when the optional listener is disabled.
d /run/den-public 0755 root root -
EOF
systemd-tmpfiles --create /etc/tmpfiles.d/den-public.conf
# The socket is owned by uid/gid 65532 so den-edge, which runs as 65532 in its own container, can connect. systemd
# resolves the owner through the user database and refuses the socket when the id has no entry (status=217/USER), so
# create it here (and again after a rebuild) and fail now rather than leave a failed unit.
install -d /etc/sysusers.d
cat > /etc/sysusers.d/den-public.conf <<'EOF'
# Written by provision-podman.sh. Owner of /run/den-public/listener.sock.
u den-public 65532 "den-edge socket owner for the public listener" /nonexistent /usr/sbin/nologin
EOF
systemd-sysusers /etc/sysusers.d/den-public.conf
if ! getent passwd 65532 >/dev/null || ! getent group 65532 >/dev/null; then
  echo "uid/gid 65532 does not exist in this container: the public listener socket cannot start" >&2
  exit 1
fi
install -d -m 0750 /etc/den/public /etc/den/public-cert
install -m 0644 "$SCRIPT_DIR/public/Caddyfile" /etc/den/public/Caddyfile
install -m 0755 "$SCRIPT_DIR/public_listener.py" /usr/local/bin/den-public-listener
# An unsigned Reel accepts caller-constructed media blobs. The rollout helper first withdraws any live Reel
# fragment, then (when enabled) restarts den-hearth and requires the strict 403 bad_signature response introduced with
# its bounded direct-media gate before publishing. Disable happens in reverse: the route is gone before the general
# service restart can make Reel unsigned. Caddy stays stopped and condition-gated while its config is adapted.
REEL_PRESTARTED=0
# The rollout restarts den-hearth only when it has something new to run; an unchanged, running one is validated as it is.
reel_commit=commit
if grep -qx 'REEL_DIRECT_ENABLED=1' /etc/den/env/den-public-listener.env && unit_changed "$REEL_UNIT"; then
  REEL_PRESTARTED=1
  reel_commit=commit-restart
fi
DEN_PUBLIC_REEL_SOURCE="$SCRIPT_DIR/public/reel.caddy" DEN_PUBLIC_REEL_PENDING="$REEL_ROLLOUT_PENDING" \
  DEN_CADDY_IMAGE="$CADDY_IMAGE" /usr/local/bin/den-public-reel-rollout "$reel_commit"
if [ "$REEL_PRESTARTED" -eq 1 ]; then mark_unit "$REEL_UNIT"; fi
install -m 0644 "$SCRIPT_DIR/public/Caddyfile.lan" /etc/den/public/Caddyfile.lan
install -m 0755 "$SCRIPT_DIR/renew-public-cert.sh" /usr/local/bin/den-renew-public-cert
install -m 0755 "$SCRIPT_DIR/public_host_updater.py" /usr/local/bin/den-public-host-update
cat > /etc/systemd/system/den-public-listener.service <<'SVC'
[Unit]
Description=On-demand firewall gate for Den signed media
After=network-online.target
Wants=network-online.target
# It exits on purpose whenever it refuses a request with nothing open (public_listener.py `serve`), and the socket
# starts it again. Under the default start limit, five refused trailer activations in ten seconds left the socket
# failed for good; from 2026-09-27 every trailer on the public name got 503 public_listener_unavailable.
StartLimitIntervalSec=0
[Service]
ExecStart=/usr/bin/python3 /usr/local/bin/den-public-listener serve
EnvironmentFile=/etc/den/env/den-public-listener.env
CapabilityBoundingSet=CAP_NET_ADMIN
AmbientCapabilities=CAP_NET_ADMIN
NoNewPrivileges=yes
ProtectSystem=strict
ReadWritePaths=/run/den-public
ProtectHome=yes
PrivateTmp=yes
MemoryMax=32M
SVC
cat > /etc/systemd/system/den-public-listener.socket <<'SVC'
[Unit]
Description=Socket-activate Den's signed-media firewall gate
[Socket]
ListenStream=/run/den-public/listener.sock
SocketMode=0660
SocketUser=65532
SocketGroup=65532
DirectoryMode=0755
[Install]
WantedBy=sockets.target
SVC
cat > /etc/systemd/system/den-public-cert.service <<'SVC'
[Unit]
Description=Renew Den's wildcard certificate for the public media host (DNS-01, no inbound port)
After=network-online.target
Wants=network-online.target
[Service]
Type=oneshot
ExecStart=/usr/local/bin/den-renew-public-cert
ExecStartPost=/usr/local/bin/den-renew-public-cert check-age
SVC
cat > /etc/systemd/system/den-public-cert.timer <<'TMR'
[Unit]
Description=Check Den's public media certificate daily
[Timer]
OnCalendar=daily
RandomizedDelaySec=2h
Persistent=true
[Install]
WantedBy=timers.target
TMR
cat > /etc/systemd/system/den-public-host.service <<'SVC'
[Unit]
Description=Keep the public media host's A record on the home address
After=network-online.target
Wants=network-online.target
[Service]
Type=oneshot
EnvironmentFile=/etc/den/env/den-public-host.env
EnvironmentFile=/etc/den/cloudflare-dns.env
StateDirectory=den-public-host
ExecStart=/usr/bin/python3 /usr/local/bin/den-public-host-update
SVC
cat > /etc/systemd/system/den-public-host.timer <<'TMR'
[Unit]
Description=Check the home address every few minutes
[Timer]
OnBootSec=2min
OnUnitActiveSec=5min
[Install]
WantedBy=timers.target
TMR
systemctl daemon-reload
if grep -q '^PUBLIC_MEDIA_HOST=.' /etc/den/env/den-public-proxy.env && \
   { grep -q '^METRICS_TOKEN=.' /etc/den/env/den-public-listener.env || \
     grep -qx 'REEL_DIRECT_ENABLED=1' /etc/den/env/den-public-listener.env; } \
   && [ -f /etc/den/cloudflare-dns.env ]; then
  systemctl enable --now den-public-listener.socket den-public-cert.timer den-public-host.timer
else
  systemctl disable --now den-public-listener.socket den-public-listener.service den-public-cert.timer den-public-host.timer 2>/dev/null || true
  systemctl stop den-public-proxy.service 2>/dev/null || true
  nft delete table inet den_public 2>/dev/null || true
  log "public listener disabled (DEN_PUBLIC_HOST, a signed-media purpose and /etc/den/cloudflare-dns.env are required)"
fi

# The home-network listener (a phone on home Wi-Fi has no other way in: the router does not loop the public address
# back) runs only when both its name and the LAN address it binds are configured. Without the pair its unit is skipped
# by ConditionPathExists, so an unconfigured box never binds an address it was not given.
if grep -q '^DEN_LAN=.' /etc/den/env/den-lan-proxy.env && grep -q '^DEN_LAN_HOST=.' /etc/den/env/den-public-host.env; then
  touch /etc/den/lan-proxy.enabled
else
  rm -f /etc/den/lan-proxy.enabled
  systemctl stop den-lan-proxy.service 2>/dev/null || true
  log "home-network listener disabled (DEN_LAN_HOST and DEN_LAN are both required)"
fi

log "start the stack (den-embed first so atlas's /embed is live)"
for s in $SERVICES; do
  if [ "$s" = den-hearth-controller ] && [ ! -f "$CONTROLLER_STATE_DIR/enabled" ]; then
    log "den-hearth-controller awaits enrollment (den-update den-hearth-controller; den-hearth-controller-setup enroll)"
    continue
  fi
  # The public-route rollout already restarted and readiness-checked this exact den-hearth environment. Restarting it
  # again would add downtime after publication and turn a proven backend into an unchecked one.
  if [ "$s" = "$REEL_UNIT" ] && [ "$REEL_PRESTARTED" -eq 1 ]; then continue; fi
  restart_if_changed "$s"
done
if [ -f /etc/den/lan-proxy.enabled ]; then
  restart_if_changed den-lan-proxy
  if [ -f /etc/den/public-cert/fullchain.pem ] && [ -f /etc/den/public-cert/key.pem ]; then
    # Caddy with DEN_LAN unset adapts to no server at all and keeps running, looking healthy while it serves nobody, so
    # prove it is listening on the LAN address rather than trusting the unit state.
    lan_addr=$(sed -n 's/^DEN_LAN=//p' /etc/den/env/den-lan-proxy.env)
    lan_bound=
    for _ in 1 2 3 4 5 6 7 8 9 10; do
      if ss -ltn 2>/dev/null | grep -q "$lan_addr:8449"; then lan_bound=1; break; fi
      sleep 1
    done
    [ -n "$lan_bound" ] || { echo "den-lan-proxy is not listening on $lan_addr:8449" >&2; LAN_FAILED=1; }
  else
    log "den-lan-proxy waits for the public certificate (none installed yet)"
  fi
fi

# One-time cleanup of the units den-hearth replaced (den-scout, den-reel, den-subtitles, den-remux) and of what the
# swap left behind. Idempotent: every step is a no-op on a box that has none of it. Only once den-hearth is running, so
# the box is never left with neither. The order matters: the swap drop-ins go first, because den-hearth's carried
# ConditionPathExists=/etc/den/hearth-swapped, and the marker must outlive it. Cached data under /var/lib/den
# (scout-cache, reel-cache, subtitles-cache, remux-scratch) is left alone: it holds no state anything reads.
old_units="den-scout den-reel den-subtitles den-remux"
leftovers=""
for u in $old_units; do
  for p in "/etc/containers/systemd/$u.container" "/etc/containers/systemd/$u.container.d" "/etc/den/env/$u.env" "/etc/den/hold/$u"; do
    [ -e "$p" ] && leftovers="$leftovers $p"
  done
done
for p in /etc/containers/systemd/den-hearth.container.d/30-swap.conf /etc/containers/systemd/den-lan-proxy.container.d/90-hearth.conf \
         /etc/den/hearth-swapped /etc/den/probed; do
  [ -e "$p" ] && leftovers="$leftovers $p"
done
if [ -n "$leftovers" ]; then
  if systemctl is-active --quiet den-hearth.service; then
    log "retiring the units den-hearth replaced"
    echo "  removing:$leftovers"
    rm -f /etc/containers/systemd/den-hearth.container.d/30-swap.conf /etc/containers/systemd/den-lan-proxy.container.d/90-hearth.conf
    systemctl daemon-reload
    for u in $old_units; do
      systemctl stop "$u.service" 2>/dev/null || true
      podman rm -f "$u" >/dev/null 2>&1 || true
      rm -rf "/etc/containers/systemd/$u.container" "/etc/containers/systemd/$u.container.d" "/etc/den/env/$u.env" "/etc/den/hold/$u"
    done
    rm -rf /etc/den/hearth-swapped /etc/den/probed
    systemctl daemon-reload
    for u in $old_units; do systemctl reset-failed "$u.service" 2>/dev/null || true; done
    systemctl is-active --quiet den-hearth.service || { echo "den-hearth is not active after the cleanup" >&2; exit 1; }
    echo "  done: den-hearth is the only unit serving Scout, Reel, Subtitles and Remux"
  else
    echo "  warn: den-hearth is not active, so the old units' files are left in place:$leftovers" >&2
  fi
fi

log "cosign (den-update refuses an addon image its release workflow did not sign)"
# A pinned static binary with a checked SHA256 (from the release's cosign_checksums.txt), matching the
# cosign that signs in CI. Re-downloaded only when the version changes.
COSIGN_VERSION=v3.0.6
COSIGN_SHA256=c956e5dfcac53d52bcf058360d579472f0c1d2d9b69f55209e256fe7783f4c74
if ! /usr/local/bin/cosign version 2>/dev/null | grep -q "${COSIGN_VERSION#v}"; then
  tmp="$(mktemp)"
  curl -fsSL "https://github.com/sigstore/cosign/releases/download/$COSIGN_VERSION/cosign-linux-amd64" -o "$tmp"
  echo "$COSIGN_SHA256  $tmp" | sha256sum -c -
  install -m 0755 "$tmp" /usr/local/bin/cosign
  rm -f "$tmp"
fi
# Keyless verification fetches and caches the Sigstore trust root here.
install -d -m 0700 /var/lib/den/sigstore

log "health-gated updates via den-update (every addon)"
install -m 0755 "$(dirname "$0")/den-update.sh" /usr/local/bin/den-update
install -m 0755 "$(dirname "$0")/den-hearth-controller-setup.sh" /usr/local/bin/den-hearth-controller-setup

# podman-auto-update is retired. It pulls `:latest` and restarts, full stop: a broken image lands
# unattended, `Restart=always` turns a crash into a loop, and there is nothing to roll back to because
# `:latest` was overwritten in place. Every addon now has a probe and a graceful drain, so every addon
# goes through den-update, and no unit carries `AutoUpdate=registry`. The timer is disabled rather
# than left idle, so a label added back by mistake cannot quietly revive the unverified path.

cat > /etc/systemd/system/den-update.service <<'SVC'
[Unit]
Description=Update den addons: verify the new image serves, then pin its digest
After=network-online.target
Wants=network-online.target
[Service]
Type=oneshot
Environment=TUF_ROOT=/var/lib/den/sigstore
ExecStart=/usr/local/bin/den-update
SVC

# Daily, not hourly: new addon images are rare, and a tick that finds nothing costs one registry
# lookup per addon — no pull, no container, no probe. That is what keeps the box idle; a continuous
# healthcheck would not.
cat > /etc/systemd/system/den-update.timer <<'TMR'
[Unit]
Description=Daily den addon update check
[Timer]
OnCalendar=daily
RandomizedDelaySec=30m
Persistent=true
[Install]
WantedBy=timers.target
TMR
systemctl daemon-reload
systemctl enable --now den-update.timer

systemctl disable --now podman-auto-update.timer 2>/dev/null || true
rm -rf /etc/systemd/system/podman-auto-update.timer.d
systemctl daemon-reload

log "atlas dataset auto-sync timer (restarts den-atlas.service on a real change)"
cat > /etc/systemd/system/atlas-dataset-sync.service <<SVC
[Unit]
Description=Sync den-atlas dataset from the den-dataset data-latest release
After=network-online.target
Wants=network-online.target
[Service]
Type=oneshot
Environment=ATLAS_DATA_DIR=$ATLAS_DATA_DIR ATLAS_UNIT=den-atlas
Environment=TUF_ROOT=/var/lib/den/sigstore
EnvironmentFile=-/etc/den/env/atlas-dataset-sync.env
ExecStart=/usr/local/bin/atlas-dataset-sync
SVC
cat > /etc/systemd/system/atlas-dataset-sync.timer <<'TMR'
[Unit]
Description=Periodic den-atlas dataset sync
[Timer]
OnBootSec=3min
# Daily, not 4h: the sync is content-aware (only restarts atlas on a real change), so intermediate
# polls are no-op wakes. A dataset push lands within a day, or instantly via `den-update`.
OnUnitActiveSec=24h
RandomizedDelaySec=30m
[Install]
WantedBy=timers.target
TMR
systemctl daemon-reload
systemctl enable --now atlas-dataset-sync.timer

log "on-demand dataset refresh (atlas-dataset-sync): fetch a new dataset now"
# The timers above are deliberately lazy. This is the escape hatch for the DATASET specifically —
# `den-update` (installed at the top of this script) covers the addon images.
#
# There used to be a second `cat > /usr/local/bin/den-update` here, writing a shortcut that just kicked
# podman-auto-update and the dataset sync. It ran EIGHTY LINES AFTER the real health-gated den-update.sh
# was installed, so provisioning silently replaced the tool with the thing it was written to supersede:
# no digest pin, no probe, no rollback, and it ignored its arguments. Every box provisioned by this
# script had the shortcut, which is why the first release to go through the gate is when anyone noticed.
cat > /usr/local/bin/den-dataset-refresh <<'EOF'
#!/usr/bin/env bash
# Refresh the atlas dataset now (content-aware; restarts atlas only on a real change). Root on den.
set -euo pipefail
echo "den-dataset-refresh: atlas dataset sync…"
systemctl start atlas-dataset-sync.service
echo "den-dataset-refresh: done"
EOF
chmod 0755 /usr/local/bin/den-dataset-refresh

log "offsite restic backup of the state nothing can recreate (daily; weekly prune)"
# Everything else under /var/lib/den is a cache, scratch or a fetched artifact, and the images re-pull, so
# the list is explicit — a new addon adds nothing unless it keeps state no other copy of exists:
#   .env       the addons' *_CONFIG_KEY sealing keys: losing one makes every install URL sealed to it
#              undecryptable. Holds the restic credentials too, so those must also live off the box.
#   edge-data  den-edge's library log, inboxes and pairing state. Its `generation` file is left out on purpose:
#              a restore comes back without it, den-edge mints a new one, and devices that read past the
#              snapshot see it, read the log from the start and write back what the snapshot lacks
#              (den-spec library-v2 §2). Its `grants` directory is left out too: it holds a copy of
#              the host's addon installs for each guest invite, which must not reach the bucket;
#              after a restore the host reissues its invites.
#   apple-tv-controller  the controller credential, paired Apple TVs and wake-target mappings. It is intentionally
#              absent from the excludes below: losing it requires re-enrolling and re-pairing every Apple TV.
# Its own timer rather than chained off den-update: a failed update must not skip the night's backup.
# Skipped until RESTIC_REPOSITORY is set in .env (den-restic.env, render-env.sh).
STATE_PATHS="$ENV_SRC /var/lib/den/edge-data $CONTROLLER_STATE_DIR"
RESTIC_EXCLUDES=/etc/den/restic-excludes
cat > "$RESTIC_EXCLUDES" <<'EOF'
# Reconstructible provider answers. The first path is outside today's explicit backup roots; keeping it here
# makes a future broader root safe too. The legacy paths cover a box before/partway through cache migration.
/var/lib/den/edge-provider-cache
/var/lib/den/edge-data/tmdb
/var/lib/den/edge-data/ratings
/var/lib/den/edge-data/warnings
/var/lib/den/edge-data/skipdb
/var/lib/den/edge-data/title-metadata
# den-hearth's trailers, subtitle files and playback scratch: all regenerated on demand.
/var/lib/den/hearth-cache
EOF
# No recommends: they are restic's HTML docs (Sphinx theme, jQuery, fonts).
command -v restic >/dev/null || { apt-get update -qq; apt-get install -y -qq --no-install-recommends restic; }
# Without a cache dir restic warns that $HOME is unset and re-fetches the repo index every run.
install -d -m 0700 /var/cache/restic
install -m 0755 "$SCRIPT_DIR/restic-maintenance.sh" /usr/local/bin/den-restic-maintenance
cat > /etc/systemd/system/den-restic.service <<SVC
[Unit]
Description=Back up den's irreplaceable state with restic
After=network-online.target
Wants=network-online.target
[Service]
Type=oneshot
Environment=RESTIC_CACHE_DIR=/var/cache/restic
EnvironmentFile=/etc/den/env/den-restic.env
ExecCondition=/bin/sh -c 'test -n "\$RESTIC_REPOSITORY"'
ExecStart=/usr/local/bin/den-restic-maintenance backup $STATE_PATHS --exclude-file $RESTIC_EXCLUDES --exclude /var/lib/den/edge-data/generation --exclude /var/lib/den/edge-data/grants --tag den
ExecStartPost=/usr/local/bin/den-restic-maintenance forget --keep-daily 7 --keep-weekly 4 --keep-monthly 6
SVC
cat > /etc/systemd/system/den-restic.timer <<'TMR'
[Unit]
Description=Daily den state backup
[Timer]
OnCalendar=daily
RandomizedDelaySec=30m
Persistent=true
[Install]
WantedBy=timers.target
TMR
# The repack is the expensive part; weekly, off the daily path.
cat > /etc/systemd/system/den-restic-prune.service <<'SVC'
[Unit]
Description=Weekly restic prune for den's backup repo
[Service]
Type=oneshot
Environment=RESTIC_CACHE_DIR=/var/cache/restic
EnvironmentFile=/etc/den/env/den-restic.env
ExecCondition=/bin/sh -c 'test -n "$RESTIC_REPOSITORY"'
ExecStart=/usr/local/bin/den-restic-maintenance prune
SVC
cat > /etc/systemd/system/den-restic-prune.timer <<'TMR'
[Unit]
Description=Weekly den backup prune
[Timer]
OnCalendar=Sun *-*-* 05:00:00
Persistent=true
[Install]
WantedBy=timers.target
TMR
systemctl daemon-reload
systemctl enable --now den-restic.timer den-restic-prune.timer

log "change-only host watchdog (failed units, health, error bursts and stale work)"
install -m 0755 "$SCRIPT_DIR/watchdog.py" /usr/local/bin/den-watchdog
cat > /etc/systemd/system/den-watchdog.service <<'SVC'
[Unit]
Description=Observe Den host failures and deliver change-only alerts
After=network-online.target
Wants=network-online.target
[Service]
Type=oneshot
EnvironmentFile=/etc/den/env/den-watchdog.env
StateDirectory=den-watchdog
ExecStart=/usr/bin/python3 /usr/local/bin/den-watchdog
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
MemoryMax=64M
SVC
cat > /etc/systemd/system/den-watchdog.timer <<'TMR'
[Unit]
Description=Observe Den host health every five minutes
[Timer]
OnBootSec=3min
OnUnitActiveSec=5min
RandomizedDelaySec=30s
Persistent=true
[Install]
WantedBy=timers.target
TMR
systemctl daemon-reload
systemctl enable --now den-watchdog.timer

log "device log collector (a personal Den build with DEN_REMOTE_LOG_HOST=<den-ip>:8787 logs here)"
# Plain python3 under systemd, not a container: one stdlib script needs no image, and it blocks in select
# while idle. Its stdout is the log, in a journald namespace of its own — in RAM like the rest, but under a
# separate cap, so a debug build's chatter cannot push the addons' request logs out of their 40 MB.
# Read it: journalctl --namespace=den-device -f
install -m 0755 "$SCRIPT_DIR/log-collector.py" /usr/local/bin/den-log-collector
cat > /etc/systemd/journald@den-device.conf <<'EOF'
# Written by provision-podman.sh — edit the script, not this file.
[Journal]
Storage=volatile
RuntimeMaxUse=20M
EOF
cat > /etc/systemd/system/den-log-collector.service <<'SVC'
[Unit]
Description=Den device log collector (:8787 → journalctl --namespace=den-device)
After=network-online.target
Wants=network-online.target
[Service]
ExecStart=/usr/bin/python3 /usr/local/bin/den-log-collector --port 8787
EnvironmentFile=/etc/den/env/den-log-collector.env
LogNamespace=den-device
DynamicUser=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
NoNewPrivileges=yes
MemoryMax=64M
Restart=on-failure
[Install]
WantedBy=multi-user.target
SVC
systemctl daemon-reload
systemctl enable den-log-collector.service
systemctl restart den-log-collector.service

log "done — Den stack on Podman. Verify:  podman ps  ;  systemctl --failed"
log "  addon images:  den-update [--dry-run] [addon]     dataset: den-dataset-refresh"
log "  go back:       den-update --rollback <addon> | --to <addon> X.Y.Z | --history <addon>"
# Reported last, so a listener that is not up does not leave the rest of the box half-provisioned.
[ -z "${LAN_FAILED:-}" ] || exit 1
