#!/bin/sh
# den-update — pull, PROVE, then pin. Replaces `podman auto-update`.
#
#   den-update              # every managed addon
#   den-update den-embed    # just one
#   den-update --dry-run    # say what would happen, change nothing
#   den-update --probe-hearth   # probe the live den-hearth (:8090 and each service's own port); changes nothing
#   den-update --to den-edge 0.271.206   # deploy that signed release (or a sha256: digest), newer or older
#   den-update --rollback den-edge       # back to the release deployed before the current one
#   den-update --history den-edge        # what this box deployed, newest first
#
# --to and --rollback take the same path as an update: the signature is verified (a digest this box
# verified and deployed before may fall back to that record when cosign cannot be reached), the image is
# proved in a throwaway container, pinned, restarted and proved live. Only the source of the digest
# differs: a registry tag instead of `:latest`, or the local history. The digest that was left is
# remembered as rolled back from, and later updates skip it (and any rebuild of its version) instead of
# redeploying it the next morning; a new release deploys as normal.
#
# WHY NOT podman auto-update: it pulls `:latest` and restarts, and that is the whole of it. A broken
# image reaches the box unattended, `Restart=always` turns a crash into a loop, and there is no
# previous tag to go back to because `:latest` was overwritten in place. No addon image carries a
# HEALTHCHECK, deliberately — a continuous one keeps the box awake, and idle is the point — so nothing
# notices.
#
# WHY NOT A HEALTHCHECK: the same reason. Health is verified HERE, during an update, and nowhere
# else. The daily tick is one registry HEAD per addon; when the digest is unchanged, which is almost
# always, nothing is pulled, nothing is started, nothing is probed, and the box goes back to sleep.
#
# The order matters. The new image is proved in a THROWAWAY container, on its own network, before
# anything touches the running service — so a bad image never sees traffic. Only then is its digest
# pinned in a Quadlet drop-in and the unit restarted, and the live service is proved again. If
# either proof fails the previous digest is restored, which is instant because that image is still
# in local storage.
set -eu

QUADLET_DIR="${DEN_QUADLET_DIR:-/etc/containers/systemd}"
# Quadlet combines drop-ins from all rootful search roots. Tests and one-off operators that redirect
# DEN_QUADLET_DIR expect a self-contained tree, so that override narrows the search unless explicit
# roots are supplied too.
if [ "${DEN_QUADLET_SEARCH_DIRS+x}" = x ]; then
    QUADLET_SEARCH_DIRS="$DEN_QUADLET_SEARCH_DIRS"
    QUADLET_SEARCH_SEPARATOR=space
    # Test seam for the default rootful users filter; redirected trees normally contain no
    # rootless hierarchy.
    QUADLET_EXCLUDE_USERS="${DEN_QUADLET_EXCLUDE_USERS:-0}"
    QUADLET_SEARCH_USER_FILTERS="${DEN_QUADLET_SEARCH_USER_FILTERS:-}"
elif [ -n "${QUADLET_UNIT_DIRS:-}" ]; then
    # Quadlet itself uses this to replace its normal roots (colon-separated when there is more than one).
    QUADLET_SEARCH_DIRS="$QUADLET_UNIT_DIRS"
    QUADLET_SEARCH_SEPARATOR=colon
    QUADLET_EXCLUDE_USERS=0
    QUADLET_SEARCH_USER_FILTERS=""
elif [ "${DEN_QUADLET_DIR+x}" = x ]; then
    QUADLET_SEARCH_DIRS="$QUADLET_DIR"
    QUADLET_SEARCH_SEPARATOR=space
    QUADLET_EXCLUDE_USERS=0
    QUADLET_SEARCH_USER_FILTERS=""
else
    QUADLET_SEARCH_DIRS="/run/containers/systemd $QUADLET_DIR /usr/share/containers/systemd"
    QUADLET_SEARCH_SEPARATOR=space
    QUADLET_EXCLUDE_USERS=0
    # Podman filters the runtime and admin walks, but deliberately passes no users filter to the
    # distro root. Keep that distinction even when a distro descendant resolves through a symlink.
    QUADLET_SEARCH_USER_FILTERS="1 1 0"
fi
ENV_DIR="${DEN_ENV_DIR:-/etc/den/env}"
# A unit with a file here is skipped by the UNATTENDED run and still updates when named explicitly.
# For an addon whose output something else was built against, "newest" is not automatically "right":
# den-embed moved 5.1.1 -> 5.1.2 on the weekly rebuild and returned different int8 vectors for
# identical input (525 of 1024 dims), so live queries scored against a corpus no longer embedded the
# same way — 37% of results were drift (oxyc/den-dataset#21). vectorEpoch was 1 on both sides, so the
# field whose whole job is to say "output changed" did not. Nothing detected it for weeks.
HOLD_DIR="${DEN_HOLD_DIR:-/etc/den/hold}"
RUNTIME="${DEN_RUNTIME:-podman}"
SYSTEMCTL="${DEN_SYSTEMCTL:-systemctl}"
COSIGN="${DEN_COSIGN:-cosign}"
REEL_ROLLOUT="${DEN_PUBLIC_REEL_ROLLOUT:-/usr/local/bin/den-public-reel-rollout}"
REEL_PENDING="${DEN_PUBLIC_REEL_PENDING:-/etc/den/public/reel-rollout-pending}"
PURGE="${DEN_PURGE:-/usr/local/bin/den-cloudflare-purge}"
# Per unit: <unit>.history (one line per proved deployment: time, digest, version, how) and
# <unit>.rejected (digests and versions rolled back from).
STATE_DIR="${DEN_STATE_DIR:-/var/lib/den/den-update}"
# How many earlier digests per unit stay in local storage, so going back to them needs no pull. One
# keeps the largest set (den-embed ~700 MB, den-hearth ~350 MB, ...) within the box's free disk.
KEEP_PREVIOUS="${DEN_KEEP_PREVIOUS:-1}"
DRY_RUN=0

# Every managed addon: unit name, image, the command that proves it is actually serving, the port it
# listens on inside the container, and the host port it is published on — empty for den-embed, which
# is reached on den.network instead (den-edge's and den-hearth's host ports are their systemd sockets', so they are up
# through the restart and the live probe simply waits in the queue). Then the repo whose workflow signs the image,
# when it is not the image's own.
#
# The probe is per-addon ON PURPOSE. A shared `curl /health` would be exactly the trap: den-embed's
# /health is a constant that returns ok while the model is missing and every /embed 500s, so a
# /health gate would wave a completely broken image straight through. Each probe has to exercise the
# thing the addon exists to do, and be cheap enough to run twice per update.
#
# A probe is called with the base URL of whatever is being probed (the throwaway container first,
# then the live service).
#
# den-atlas publishes the API-compatible den-embed image from its own workspace and signs it with
# den-atlas's docker-publish workflow. The unit and network name deliberately remain den-embed.
addons() {
    cat <<'LIST'
den-atlas|ghcr.io/oxyc/den-atlas|probe_atlas|8080|8081
den-embed|ghcr.io/oxyc/den-atlas-embed|probe_embed|8080||oxyc/den-atlas
den-edge|ghcr.io/oxyc/den-edge|probe_edge|8080|8094
den-mcp|ghcr.io/oxyc/den-mcp|probe_mcp|8080|
den-hearth|ghcr.io/oxyc/den-hearth|probe_hearth|8090|8090
den-hearth-controller|ghcr.io/oxyc/den-hearth-controller|probe_controller|||oxyc/den-hearth
LIST
}

# The controller has deliberately no TCP listener. Its command-line health contract is the probe boundary: candidate
# images must run it successfully in a disposable state directory, and the replacement must report a fresh running
# heartbeat from inside the live container. The latter does not require edgeConnected, so an Edge outage cannot roll
# back a sound controller release.
probe_controller() {
    "$RUNTIME" exec den-hearth-controller den-hearth-controller health --require-running >/dev/null
}

# den-atlas: /health is genuinely computed — it reports whether the dataset loaded, whether the last
# catalog refresh succeeded, and whether a chart came back looking like a schema break. `status` is
# the whole signal, so read it rather than the HTTP code. `degraded` is a real answer (an addon
# serving stale rows is still serving) but not one to deploy ONTO, so only `ok` passes.
#
# den-atlas: /health reports upstream failure streaks, which start at zero in a fresh container. So
# here the pair proves the binary starts, reads its env file, binds, and routes. It cannot prove the
# upstream half, which no probe reaches without a user's credentials; that half is still watched only
# through /health after the fact.
probe_addon() {
    body="$(curl -fsS -m 20 "$1/health" 2>/dev/null)" || return 1
    case "$body" in *'"status":"ok"'*) : ;; *) echo "  /health said: $body" >&2; return 1 ;; esac
    # ...and that it can actually serve the dataset it just said it loaded.
    curl -fsS -m 20 -o /dev/null "$1/manifest.json" || return 1
}

# den-atlas needs MORE than /health, and the reason is the whole point of `store_unusable`.
#
# `store_unusable` exists so this probe can refuse an atlas that cannot read the store. It cannot see it:
# the flag is written only when the index LOADS (`queries.rs`, inside `get()`), and the index loads lazily
# on the first `/index/*` request. A freshly restarted atlas that cannot read the store therefore answers
# `{"status":"ok"}` at /health and passes — which is exactly the condition we built the flag to catch.
# Verified on the box: `GET /health 200 0ms` is served at startup and `index loaded:` only appears when
# the first /index request arrives.
#
# So force the load and read /health AFTER it. `/index/similar/series/1438` is The Wire — a title the
# corpus has ranked since before the store existed, so a 200 here proves the rail answered, and the
# second /health then reports whatever the load discovered.
probe_atlas() {
    probe_addon "$1" || return 1
    curl -fsS -m 60 -o /dev/null "$1/index/similar/series/1438.json" || {
        echo "  /index/similar did not answer — the rail is not serving" >&2; return 1; }
    body="$(curl -fsS -m 20 "$1/health" 2>/dev/null)" || return 1
    case "$body" in
        *'"status":"ok"'*) : ;;
        *) echo "  /health after loading the index said: $body" >&2; return 1 ;;
    esac
}

# den-embed: /health is a CONSTANT — `{"status":"ok"}` whether or not the model can load, because
# idle-unload defers loading to the first request. Verified: with the model directory missing,
# /health is 200 forever while every /embed is a 500. So the probe embeds something and checks the
# vector that comes back, which is the only question that matters.
probe_embed() {
    health="$(curl -fsS -m 20 "$1/health" 2>/dev/null)" || return 1
    for field in '"status":"ok"' '"model":"bge-m3"' '"dims":1024' '"vector_epoch":1' \
        '"runtime":"den-embed/' '"max_tokens":1024'; do
        case "$health" in *"$field"*) : ;; *)
            echo "  /health has the wrong embedding contract: $(head_of "$health")" >&2
            return 1
        esac
    done
    body="$(curl -fsS -m 60 -H 'content-type: application/json' \
        -d '{"text":"den-update readiness probe"}' "$1/embed" 2>/dev/null)" || return 1
    case "$body" in *'"dims":1024'*) : ;; *) echo "  /embed said: $(head_of "$body")" >&2; return 1 ;; esac
}

# The readiness probe above may retry while the model loads. Once it embeds successfully, byte drift is a
# deterministic refusal, not a startup condition: run the dataset canary exactly once per candidate/live gate.
prove_embed_dataset() {
    platform="$($RUNTIME image inspect --format '{{.Os}}/{{.Architecture}}' "$EMBED_PROOF_REF" 2>/dev/null | head -1)"
    proof="$($EMBED_PROOF --meta "$ATLAS_DATA_DIR/dataset.meta.json" --url "$1" \
        --digest "$EMBED_PROOF_DIGEST" --image-platform "$platform")" || {
        echo "  dataset-bound byte proof failed; run atlas-dataset-sync, then retry den-update den-embed" >&2
        return 1
    }
    if printf '%s\n' "$proof" | grep -Eq '^embed-proof-v1:[0-9a-f]{64}$'; then
        EMBED_PROOF_ID="$proof"
    else
        echo "  dataset-bound byte proof returned no proof identity" >&2; return 1
    fi
}

# den-edge: not a Stremio addon, so there is no manifest. /health is a constant; /config is the route
# every TV reads on launch, so a relay that cannot answer it is not serving. The probe container has no
# volume, so nothing it does touches the live state.
#
# den-edge also serves the Cast host, a public name outside Access. Asked there for `/health`, it must answer with
# the Cast page: an image that answered as den-edge would hand its routes to anyone on that name.
probe_edge() {
    body="$(curl -fsS -m 20 "$1/health" 2>/dev/null)" || return 1
    case "$body" in *'"status":"ok"'*) : ;; *) echo "  /health said: $body" >&2; return 1 ;; esac
    body="$(curl -fsS -m 20 "$1/config" 2>/dev/null)" || return 1
    case "$body" in *'"minSupportedVersion"'*) : ;; *) echo "  /config said: $(head_of "$body")" >&2; return 1 ;; esac
    cast_host="$(sed -n 's#^CAST_ORIGIN=https://##p' "$ENV_DIR/den-edge.env" 2>/dev/null | head -n 1)"
    [ -n "$cast_host" ] || return 0
    body="$(curl -fsS -m 20 -H "Host: $cast_host" "$1/health" 2>/dev/null)" || return 1
    case "$body" in *'<title>Den Cast</title>'*) : ;; *)
        echo "  $cast_host was not answered with the Cast page alone: $(head_of "$body")" >&2; return 1 ;; esac
}

# den-mcp: /health is computed — `degraded` without den-edge's public key, when every call would be refused — and
# the resource metadata an assistant reads first must name its /mcp. Both read its real env file, so a mis-rendered
# origin fails here. A tool call needs a token only den-edge can sign, so the probe stops short of one.
probe_mcp() {
    body="$(curl -fsS -m 20 "$1/health" 2>/dev/null)" || return 1
    case "$body" in *'"status":"ok"'*) : ;; *) echo "  /health said: $(head_of "$body")" >&2; return 1 ;; esac
    body="$(curl -fsS -m 20 "$1/.well-known/oauth-protected-resource/mcp" 2>/dev/null)" || return 1
    case "$body" in *'/mcp"'*) : ;; *) echo "  the resource metadata said: $(head_of "$body")" >&2; return 1 ;; esac
}

# den-hearth: Scout, Reel, Subtitles and Remux in one process (oxyc/den-hearth; scripts/probe-image.sh there asks the
# same question in CI). Its /health carries all four side by side and is `degraded` when any says anything but ok,
# and a remux with a broken ffmpeg or scratch directory is one of those. /den is the sole installable addon: its
# manifest must identify Hearth and name a release. The retired per-service manifest/configure routes must stay 404;
# otherwise clients can accidentally create an install the combined addon no longer supports. Remux's login route
# must still refuse a wrong key. JSON keys come out sorted, so the top-level status is not at a fixed place; hence
# "no degraded", not "ends in ok".
#
# Each service's old port remains an operational compatibility boundary for the rest of the box, but is no longer an
# addon installation boundary, so only /health is required there. $HEARTH_LEGACY_PORTS is "<service>=<port> ..." on
# 127.0.0.1. Unset it is the live mapping (8080, 8092, 8093, 8095). probe_image sets it to the probe container's
# ephemeral ports, or to empty (skip) when DEN_HEARTH_LEGACY=off turned those listeners off.
HEARTH_LEGACY_LIVE="scout=8080 reel=8092 subs=8093 remux=8095"
HEARTH_MIN_ROLLBACK_VERSION="1.7.66"
HEARTH_MIN_ROLLBACK_DIGEST="sha256:a8de08db0a3b92afe011d974205953feacb965b39c79d097d4daf093adc2164d"
probe_hearth_base() {
    body="$(curl -fsS -m 20 "$1/health" 2>/dev/null)" || return 1
    case "$body" in
        *'"status":"degraded"'*|*'"status":"unavailable"'*) echo "  /health said: $body" >&2; return 1 ;;
        *'"status":"ok"'*) : ;;
        *) echo "  /health said: $(head_of "$body")" >&2; return 1 ;;
    esac
    manifest="$(curl -fsS -m 20 "$1/den/manifest.json" 2>/dev/null)" || return 1
    case "$manifest" in *'"id":"com.den.hearth"'*) : ;; *)
        echo "  /den/manifest.json said: $(head_of "$manifest")" >&2; return 1 ;; esac
    version="$(printf '%s' "$manifest" | sed -n 's/.*"version":"\([^"]*\)".*/\1/p')"
    [ -n "$version" ] || { echo "  /den/manifest.json said: $(head_of "$manifest")" >&2; return 1; }
    code="$(curl -s -o /dev/null -w '%{http_code}' -m 20 -H 'content-type: application/json' \
        -d '{"key":"den-update-probe"}' "$1/remux/login")"
    [ "$code" = 401 ] || { echo "  /remux/login said $code" >&2; return 1; }
    probe_hearth_own_ports
}

# Every candidate and restored image must preserve the completed standalone/configuration-exchange retirement.
probe_hearth() {
    probe_hearth_base "$1" || return 1
    for route in scout/manifest.json scout/configure reel/manifest.json reel/configure \
        subs/manifest.json subs/configure; do
        code="$(curl -sS -o /dev/null -w '%{http_code}' -m 20 "$1/$route")"
        [ "$code" = 404 ] || { echo "  retired /$route said $code, expected 404" >&2; return 1; }
    done
    for method in GET POST OPTIONS; do
        code="$(curl -sS -o /dev/null -w '%{http_code}' -m 20 -X "$method" "$1/den/migrate")"
        [ "$code" = 404 ] || {
            echo "  retired $method /den/migrate said $code, expected 404" >&2; return 1;
        }
    done
}

# Each service on its old transport port. These are health boundaries, not standalone addon roots.
probe_hearth_own_ports() {
    for entry in ${HEARTH_LEGACY_PORTS-$HEARTH_LEGACY_LIVE}; do
        svc="${entry%%=*}"; own="http://127.0.0.1:${entry#*=}"
        body="$(curl -fsS -m 20 "$own/health" 2>/dev/null)" || { echo "  $svc: $own/health did not answer" >&2; return 1; }
        case "$body" in *'"status":"ok"'*) : ;; *) echo "  $svc: $own/health said: $(head_of "$body")" >&2; return 1 ;; esac
    done
}

# The startup line of a den-hearth container names the release of all four services; they must be one release.
# Read from the probe container's log, so it is checked on the image alone (the live service is probed over HTTP).
hearth_startup_line_ok() {
    line="$("$RUNTIME" logs "$1" 2>&1 | grep -m1 ' listening on ' || true)"
    versions=""
    for svc in den-scout den-reel den-subtitles den-remux; do
        v="$(printf '%s' "$line" | sed -n "s/.*$svc \\([0-9][0-9]*\\.[0-9][0-9]*\\.[0-9][0-9]*\\).*/\\1/p")"
        [ -n "$v" ] || { echo "  the startup line does not name a release for $svc: $(head_of "$line")" >&2; return 1; }
        versions="$versions $v"
    done
    # shellcheck disable=SC2086 # one line per deliberately space-separated version
    [ "$(printf '%s\n' $versions | sort -u | wc -l)" -eq 1 ] || {
        echo "  the startup line names different releases:$versions" >&2; return 1; }
}

head_of() { printf '%.120s' "$1"; }

# The unit that serves Reel on :8092. Its public direct-media routes are withdrawn while it changes and published
# again only after the validator on :8092 answers.
serves_reel() { [ "$1" = den-hearth ]; }

# The Cloudflare cache tags a service puts on what a shared cache may keep, read from its own public
# manifest: a new release of it is purged by those (`den-cloudflare-purge`). Asked of the service rather
# than listed here, so one that starts tagging its answers is purged from its first release with no edit
# to this file, and one that stops is no longer purged. A service without a manifest, or whose answers
# carry no tag — den-edge, whose proxies cache other people's data that none of its releases change —
# names none and is not purged.
cache_tags() {
    [ -n "$1" ] || return 0
    curl -fsS -m 20 -o /dev/null -D - "$1/manifest.json" 2>/dev/null \
        | tr -d '\r' | sed -n 's/^[Cc][Aa][Cc][Hh][Ee]-[Tt][Aa][Gg]: *//p' | tr ',' ' '
}

log() { echo "den-update: $*"; }
die() { echo "den-update: $*" >&2; exit 1; }

# The only images den-update deploys: ones signed by the addon's OWN docker-publish workflow, run from
# main (the weekly patch rebuild) or from a vX.Y.Z tag (a release). Keyless: the proof is a Fulcio
# certificate for that workflow identity, logged in Rekor, not a key that could be copied off a laptop.
# Pushing to GHCR takes only a leaked token; this signature takes a workflow run in the repo itself.
#
# Checked before the pull, so long before the probe, which starts the image with the unit's REAL env
# file. Only a CHANGED digest is checked, so images published before signing keep running until the
# next (signed) release or rebuild replaces them.
verify_signature() {
    image="$1"; digest="$2"; repo="${3:-${image#ghcr.io/}}"
    "$COSIGN" verify \
        --certificate-identity-regexp "^https://github\\.com/$repo/\\.github/workflows/docker-publish\\.yml@refs/(heads/main|tags/v[0-9]+\\.[0-9]+\\.[0-9]+)\$" \
        --certificate-oidc-issuer https://token.actions.githubusercontent.com \
        "$image@$digest" >/dev/null
}

# The digest `:latest` currently points at IN THE REGISTRY, without pulling it. This is the whole
# cost of a no-op tick: an anonymous pull token and one HEAD per addon.
#
# Asked of the registry directly, not via `podman manifest inspect`: that only reads image INDEXES,
# and on a single-manifest image (den-atlas published those, provenance off, until 0.9.1) it fails with "Treating
# single images as manifest lists is not implemented" — which left den-atlas unmanaged for as long as
# it was the lookup. Docker-Content-Digest is the digest of whatever `:latest` points at, index or
# single manifest, and `podman pull image@digest` accepts either. The token endpoint is GHCR's; every
# addon image lives there, and the packages are public.
MANIFEST_TYPES="application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json"

# The second argument names another tag: a release `X.Y.Z` for --to.
remote_digest() {
    registry="${1%%/*}"; repo="${1#*/}"
    token="$(curl -fsS -m 20 "https://$registry/token?scope=repository:$repo:pull" 2>/dev/null \
        | sed -n 's/.*"token":"\([^"]*\)".*/\1/p')"
    curl -fsSI -m 20 -H "Authorization: Bearer $token" -H "Accept: $MANIFEST_TYPES" \
        "https://$registry/v2/$repo/manifests/${2:-latest}" 2>/dev/null \
        | tr -d '\r' | sed -n 's/^[Dd]ocker-[Cc]ontent-[Dd]igest: *\(sha256:[0-9a-f]*\)$/\1/p'
}

semver_at_least() {
    awk -v have="${1#v}" -v minimum="${2#v}" 'BEGIN {
        sub(/[-+].*$/, "", have); sub(/[-+].*$/, "", minimum)
        if (split(have, h, ".") != 3 || split(minimum, m, ".") != 3) exit 1
        for (i = 1; i <= 3; i++) {
            if (h[i] !~ /^[0-9]+$/ || m[i] !~ /^[0-9]+$/) exit 1
            if ((h[i] + 0) > (m[i] + 0)) exit 0
            if ((h[i] + 0) < (m[i] + 0)) exit 1
        }
        exit 0
    }'
}

# v1.7.66 is the first published Hearth that both preserves the completed configuration-exchange retirement and
# accepts current combined /den installs throughout its own Remux path. Its digest is fixed because accepting a
# rebuild at the boundary would turn a version label into trust authority. Later releases still have to pass the
# complete behavioral probe; their version is only the lower-bound refusal, never proof.
hearth_move_is_supported() {
    candidate_version="$1"; candidate_digest="$2"
    semver_at_least "$candidate_version" "$HEARTH_MIN_ROLLBACK_VERSION" || return 1
    normalized="${candidate_version#v}"; normalized="${normalized%%[-+]*}"
    if [ "$normalized" = "$HEARTH_MIN_ROLLBACK_VERSION" ]; then
        [ "$candidate_digest" = "$HEARTH_MIN_ROLLBACK_DIGEST" ] || return 1
    fi
}

# The digest the unit is PINNED to, from its drop-in — not the digest of whatever is running. Those
# differ while a unit is stopped or mid-restart, and the pin is what the next boot will use.
pinned_digest() {
    f="$QUADLET_DIR/$1.container.d/10-digest.conf"
    [ -f "$f" ] || return 0
    sed -n 's/^Image=.*@\(sha256:[0-9a-f]*\)$/\1/p' "$f" | head -1
}

# Podman 5.4.2 resolves symlinks and recursively adds every directory below each root, in bytewise
# depth-first order. It neither adds nor traverses a resolved path ending in .d, deduplicates resolved
# directories, and omits /etc/containers/systemd/users from the default rootful walk. Inventory once
# for the initial multi-unit pass; mutation/proof boundaries refresh it so a newly created nested
# directory cannot hide an unproved image from a later daemon-reload.
quadlet_source_path() {
    candidate="$1"
    resolved="$(realpath -- "$candidate" 2>/dev/null)" || {
        # Quadlet retains a path it cannot resolve (it simply finds no drop-ins there).
        grep -Fqx -- "$candidate" "$QUADLET_VISITED" && return 0
        printf '%s\n' "$candidate" >> "$QUADLET_VISITED"
        printf '%s\n' "$candidate" >> "$QUADLET_SOURCE_PATHS"
        return 0
    }

    if grep -Fqx -- "$resolved" "$QUADLET_VISITED"; then return 0; fi
    case "$resolved" in *.d) return 0 ;; esac
    if [ "$QUADLET_EXCLUDE_USERS" -eq 1 ]; then
        # Podman 5.4.2 uses strings.HasPrefix here, without a path-component boundary.
        case "$resolved" in "$QUADLET_USERS_DIR"*) return 0 ;; esac
    fi
    [ -d "$resolved" ] || return 0

    printf '%s\n' "$resolved" >> "$QUADLET_VISITED"
    printf '%s\n' "$resolved" >> "$QUADLET_SOURCE_PATHS"
    find "$resolved" -mindepth 1 -maxdepth 1 -print 2>/dev/null | LC_ALL=C sort |
        while IFS= read -r child; do quadlet_source_path "$child"; done
}

refresh_quadlet_source_paths() {
    : > "$QUADLET_SOURCE_PATHS"
    : > "$QUADLET_VISITED"
    users_dir="${DEN_QUADLET_USERS_DIR:-/etc/containers/systemd/users}"
    QUADLET_USERS_DIR="$(realpath -- "$users_dir" 2>/dev/null || printf '%s' "$users_dir")"
    if [ "$QUADLET_SEARCH_SEPARATOR" = colon ]; then
        printf '%s' "$QUADLET_SEARCH_DIRS" | tr ':' '\n' |
        while IFS= read -r root || [ -n "$root" ]; do
            # Quadlet stops consuming QUADLET_UNIT_DIRS at its first non-absolute entry.
            case "$root" in /*) quadlet_source_path "$root" ;; *) break ;; esac
        done
    else
        if [ -n "$QUADLET_SEARCH_USER_FILTERS" ]; then
            set -- $QUADLET_SEARCH_USER_FILTERS
            for root in $QUADLET_SEARCH_DIRS; do
                QUADLET_EXCLUDE_USERS="${1:-0}"
                [ "$#" -eq 0 ] || shift
                quadlet_source_path "$root"
            done
        else
            for root in $QUADLET_SEARCH_DIRS; do quadlet_source_path "$root"; done
        fi
    fi
}

# Quadlet merges only *.conf drop-ins, in bytewise filename order. It searches the exact unit's
# directory first, then dash-truncated and top-level type directories; duplicate basenames in an
# earlier source path (or more-specific directory within that path) hide the others. An Image= in an effective file
# after our 10-digest.conf therefore wins even though this script can still read and report its own pin.
# Refuse that split-brain state: "already pinned" and "updated and serving" would otherwise both be
# claims about a file Quadlet is not using. Backup/disabled files do not end in .conf and are ignored,
# just as Quadlet ignores them. Limit Image= to [Container]; an unrelated systemd setting containing
# that word is not a Quadlet image override.
effective_image_override() {
    unit="$1"; managed="$QUADLET_DIR/$unit.container.d/10-digest.conf"
    managed="$(realpath -- "$managed" 2>/dev/null || printf '%s' "$managed")"
    dropin_paths="$unit.container.d"; prefix="$unit"; seen=""; managed_found=0
    while [ "${prefix#*-}" != "$prefix" ]; do
        prefix="${prefix%-*}"
        dropin_paths="$dropin_paths $prefix-.container.d"
    done
    dropin_paths="$dropin_paths container.d"

    # Quadlet checks every specificity within one source path before moving to the next source path.
    # Remember every basename as soon as it is found: the first effective file with that name hides
    # every later one even when it contains no Image=.
    while IFS= read -r root; do
        for dropin_path in $dropin_paths; do
            d="$root/$dropin_path"
            for f in "$d"/*.conf; do
                [ -e "$f" ] || continue
                name="${f##*/}"
                if printf '%s' "$seen" | grep -Fqx -- "$name"; then continue; fi
                seen="$seen$name
"
                if [ "$name" = 10-digest.conf ]; then
                    # The winning file with den-update's basename must be den-update's file. In
                    # particular, /run/.../10-digest.conf (even a /dev/null symlink) shadows /etc.
                    [ "$f" = "$managed" ] || { printf '%s\n' "$f"; return 0; }
                    managed_found=1
                    continue
                fi
                last="$(printf '%s\n%s\n' 10-digest.conf "$name" | LC_ALL=C sort | tail -n 1)"
                [ "$last" = "$name" ] || continue
                if awk '
                    /^[[:space:]]*\[/ {
                        section = $0
                        gsub(/^[[:space:]]*|[[:space:]]*$/, "", section)
                        in_container = (section == "[Container]")
                        next
                    }
                    in_container && /^[[:space:]]*Image[[:space:]]*=/ { found = 1; exit }
                    END { exit(found ? 0 : 1) }
                ' "$f"; then
                    printf '%s\n' "$f"
                    return 0
                fi
            done
        done
    done < "$QUADLET_SOURCE_PATHS"
    # QUADLET_UNIT_DIRS replaces every default root. A managed pin outside that effective source
    # set is ignored by Quadlet and must not produce an unchanged or successfully deployed claim.
    if [ -f "$managed" ] && [ "$managed_found" -eq 0 ]; then
        printf '%s\n' "$managed"
        return 0
    fi
    return 1
}

write_pin() {
    unit="$1"; image="$2"; digest="$3"
    d="$QUADLET_DIR/$unit.container.d"
    mkdir -p "$d"
    # The previous pin is kept for rollback. Absent on the first run, which is correct: rolling back
    # to "no drop-in" means falling through to the unit's own `Image=…:latest`.
    if [ -f "$d/10-digest.conf" ]; then
        cp "$d/10-digest.conf" "$d/10-digest.conf.prev"
    else
        rm -f "$d/10-digest.conf.prev"
    fi
    cat > "$d/10-digest.conf" <<EOF
# Written by den-update. Do not edit: the next update overwrites it.
#
# Pinned by DIGEST, not by tag. \`:latest\` is overwritten in place, so a tag is not something you
# can roll back to; a digest is. The previous one is in 10-digest.conf.prev.
[Container]
Image=$image@$digest
EOF
}

rollback_pin() {
    d="$QUADLET_DIR/$1.container.d"
    if [ -f "$d/10-digest.conf.prev" ]; then
        mv "$d/10-digest.conf.prev" "$d/10-digest.conf"
    else
        rm -f "$d/10-digest.conf"
    fi
}

prev_pin_digest() {
    sed -n 's/^Image=.*@\(sha256:[0-9a-f]*\)$/\1/p' "$QUADLET_DIR/$1.container.d/10-digest.conf.prev" 2>/dev/null | head -1
}

# --- what this box deployed ---------------------------------------------------------------------------
# A history line is written only once a deployment was verified AND proved live, so it is also the
# record that its digest passed the signature check here: `<time> <digest> <version> <update|to|rollback>`.
# den-embed adds `<embed-proof-v1:…>`, binding the digest to its mounted dataset/canary/native CPU proof.

# The release docker-publish stamps on every image; "-" for one that carries none.
image_version() {
    v="$("$RUNTIME" image inspect --format '{{index .Labels "org.opencontainers.image.version"}}' "$1" 2>/dev/null | head -n 1)"
    case "$v" in ""|"<no value>") echo - ;; *) echo "$v" ;; esac
}

record_deploy() {
    mkdir -p "$STATE_DIR"
    if [ -n "${5:-}" ]; then
        printf '%s %s %s %s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$2" "$3" "$4" "$5"
    else
        printf '%s %s %s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$2" "$3" "$4"
    fi >> "$STATE_DIR/$1.history"
}

# Digests from the history, newest first, each once.
history_digests() {
    [ -f "$STATE_DIR/$1.history" ] || return 0
    awk '{ l[NR] = $2 } END { for (i = NR; i > 0; i--) if (!seen[l[i]]++) print l[i] }' "$STATE_DIR/$1.history"
}

# The newest history line for a digest; empty when this box never deployed it.
history_entry() {
    [ -f "$STATE_DIR/$1.history" ] || return 0
    awk -v d="$2" '$2 == d { line = $0 } END { if (line != "") print line }' "$STATE_DIR/$1.history"
}

# Rolled back from: `<digest> <version>` per line. A version matches too, so the weekly rebuild of a
# release that was rolled back from (a new digest, the same code) is skipped as well.
is_rejected() {
    [ -f "$STATE_DIR/$1.rejected" ] || return 1
    awk -v d="$2" -v v="${3:--}" '$1 == d || (v != "-" && $2 == v) { found = 1 } END { exit(found ? 0 : 1) }' \
        "$STATE_DIR/$1.rejected"
}

reject() {
    mkdir -p "$STATE_DIR"
    is_rejected "$1" "$2" || printf '%s %s\n' "$2" "$3" >> "$STATE_DIR/$1.rejected"
}

unreject() {
    rf="$STATE_DIR/$1.rejected"
    [ -f "$rf" ] || return 0
    awk -v d="$2" -v v="${3:--}" '!($1 == d || (v != "-" && $2 == v))' "$rf" > "$rf.tmp"
    mv "$rf.tmp" "$rf"
}

# After a proved deployment. A deliberate move (--to, --rollback) remembers the digest it left, so the
# unattended run does not put it straight back, and forgets any earlier rejection of where it went.
remember_deploy() {
    record_deploy "$unit" "$remote" "$version" "$mode" "${EMBED_PROOF_ID:-}"
    [ "$mode" != update ] || return 0
    unreject "$unit" "$remote" "$version"
    [ -n "$current" ] || return 0
    left="$(history_entry "$unit" "$current" | awk '{ print $3 }')"
    [ -n "$left" ] && [ "$left" != - ] || left="$(image_version "$image@$current")"
    reject "$unit" "$current" "$left"
}

# The newest digest this unit ran before its current one and was not rolled back from. Without any
# history (a box that predates it), the previous managed pin, which then has to pass the signature check
# now: there is no record of it to fall back on.
rollback_target() {
    now_pin="$(pinned_digest "$1")"
    for dg in $(history_digests "$1") $(prev_pin_digest "$1"); do
        [ "$dg" != "$now_pin" ] || continue
        is_rejected "$1" "$dg" && continue
        echo "$dg"
        return 0
    done
}

show_history() {
    now_pin="$(pinned_digest "$1")"
    echo "$1: deployments on this box, newest first (* = pinned now)"
    if [ -s "$STATE_DIR/$1.history" ]; then
        awk -v c="$now_pin" '{ l[NR] = $0 } END { for (i = NR; i > 0; i--) { split(l[i], f, " ")
            printf "%s %s  %-12s %-8s %s", (f[2] == c ? "*" : " "), f[1], f[3], f[4], f[2]
            if (f[5] != "") printf "  proof=%s", f[5]
            printf "\n" } }' \
            "$STATE_DIR/$1.history"
    else
        echo "  (nothing recorded yet)"
        [ -z "$now_pin" ] || echo "* pinned now: $now_pin"
    fi
    if [ -s "$STATE_DIR/$1.rejected" ]; then
        echo "rolled back from (updates skip these; --to deploys one anyway):"
        sed 's/^/  /' "$STATE_DIR/$1.rejected"
    fi
}

# Probe a URL until it answers or the deadline passes. A cold den-embed loads a 555 MB model on its
# first request, so the timeout is generous; the loop exits as soon as it succeeds, so a warm addon
# costs one call.
PROBE_TIMEOUT="${DEN_PROBE_TIMEOUT:-120}"
PROBE_INTERVAL="${DEN_PROBE_INTERVAL:-2}"
SLEEP="${DEN_SLEEP:-sleep}"
EMBED_PROOF="${DEN_EMBED_PROOF:-/usr/local/bin/den-embed-proof}"
ATLAS_DATA_DIR="${DEN_ATLAS_DATA_DIR:-/var/lib/den/atlas-data}"

wait_probe() {
    probe="$1"; base="$2"; deadline=$(( $(now_s) + PROBE_TIMEOUT ))
    while :; do
        if "$probe" "$base" 2>/dev/null; then return 0; fi
        if [ "$(now_s)" -ge "$deadline" ]; then
            # One last attempt with stderr VISIBLE. Every attempt above discards it, which is right
            # while retrying — a service still starting fails noisily and that is not news — but it
            # also threw away the only explanation on the attempt that decides the outcome. A probe
            # that refuses an image and cannot say why is a rollback nobody can diagnose.
            "$probe" "$base" || true
            return 1
        fi
        "$SLEEP" "$PROBE_INTERVAL"
    done
}

now_s() {
    if [ -n "${DEN_NOW:-}" ]; then "$DEN_NOW"; else date +%s; fi
}

# Prove an image WITHOUT touching the running service: its own container name, its own network, a
# port bound only on loopback. Same env file, secrets and volumes as the real unit, mounted read-only —
# a probe must not be able to write to the data the live service is serving.
probe_image() {
    unit="$1"; ref="$2"; probe="$3"; cport="$4"
    name="den-update-probe-$$"
    if [ "$unit" = den-hearth-controller ]; then
        # No live state and therefore no Companion credential reaches an unadmitted image. `health` exercises the
        # installed Python package, entrypoint and state schema without starting discovery or an Edge poller.
        "$RUNTIME" run --rm --name "$name" --network none \
            -e DEN_CONTROLLER_STATE=/tmp/den-controller-probe "$ref" health >/dev/null 2>&1 || {
            log "  controller health command failed in $ref"
            return 1
        }
        return 0
    fi
    port="$(free_port)"
    vols=""
    case "$unit" in
        # The cache too, and CACHE_DIR (the unit sets it with Environment=, not in the env file): atlas
        # reads its TMDB vote and credit seed from there, and the probe's own bridge cannot reach den-edge's
        # TMDB proxy. Without it every atlas that ranks on TMDB votes reports `votes_unusable` here while
        # the live unit, which has both, is fine — so each such release was refused as "does not serve".
        den-atlas) vols="-v /var/lib/den/atlas-data:/app/data:ro -v /var/lib/den/atlas-cache:/cache:ro -e CACHE_DIR=/cache" ;;
    esac
    envfile=""
    [ -f "$ENV_DIR/$unit.env" ] && envfile="--env-file $ENV_DIR/$unit.env"
    # The unit's secrets, which render-env.sh keeps out of the env file: the probe starts with the same ones.
    secrets="$(sed -n 's/^Secret=\(.*\)$/--secret \1/p' "$QUADLET_DIR/$unit.container.d/40-secrets.conf" 2>/dev/null | tr '\n' ' ')"
    # den-hearth also answers on each service's own port (8080, 8092, 8093, 8095). The probe container has its own
    # network namespace, so those are free INSIDE it, and each is published to an ephemeral loopback port: it never
    # binds a host port, so it cannot collide with the live unit.
    # DEN_HEARTH_LEGACY=off is the other way: the probe container is started with those listeners disabled
    # (HEARTH_*_PORT=0) and only :8090 is probed.
    legacy_ports=""; legacy_pubs=""; legacy_off=""
    if [ "$unit" = den-hearth ]; then
        if [ "${DEN_HEARTH_LEGACY:-on}" = off ]; then
            legacy_off="-e HEARTH_SCOUT_PORT=0 -e HEARTH_REEL_PORT=0 -e HEARTH_SUBS_PORT=0 -e HEARTH_REMUX_PORT=0"
        else
            n=1
            for entry in $HEARTH_LEGACY_LIVE; do
                hp="$(free_port "$n")"; n=$((n + 1))
                legacy_ports="${legacy_ports:+$legacy_ports }${entry%%=*}=$hp"
                legacy_pubs="$legacy_pubs -p 127.0.0.1:$hp:${entry#*=}"
            done
        fi
    fi
    # NOT `--network none`. That and `-p` contradict each other: with no network there is nothing to
    # publish, so the port mapping is inert and `curl http://127.0.0.1:$port` can never reach the
    # container — `wait_probe` then times out and EVERY image is rejected as "does not serve", good ones
    # included. This gate let nothing through from the day it was written; v3.1.0 was simply the first
    # release to go through it.
    #
    # A fresh default bridge is the isolation that was actually wanted: the probe still cannot see
    # den.network or the live services, but the published loopback port works.
    # shellcheck disable=SC2086
    "$RUNTIME" run -d --rm --name "$name" $envfile $secrets $vols $legacy_off $legacy_pubs \
        -p "127.0.0.1:$port:$cport" "$ref" >/dev/null 2>&1 || {
        log "  could not start a probe container from $ref"
        return 1
    }
    rc=0
    HEARTH_LEGACY_PORTS="$legacy_ports"
    wait_probe "$probe" "http://127.0.0.1:$port" 120 || rc=1
    if [ "$rc" -eq 0 ] && [ "$unit" = den-embed ]; then
        prove_embed_dataset "http://127.0.0.1:$port" || rc=1
    fi
    unset HEARTH_LEGACY_PORTS
    if [ "$rc" -eq 0 ] && [ "$unit" = den-hearth ]; then hearth_startup_line_ok "$name" || rc=1; fi
    if [ "$rc" -ne 0 ]; then
        log "  probe container logs:"
        "$RUNTIME" logs --tail 20 "$name" 2>&1 | sed 's/^/    /' >&2 || true
    fi
    # -v too: den-reel, den-subtitles and den-scout declare VOLUME /cache, so every probe created an
    # anonymous volume that `rm -f` left behind, one more per update.
    "$RUNTIME" rm -fv "$name" >/dev/null 2>&1 || true
    return "$rc"
}

free_port() {
    # A port nothing is listening on. Racy in principle; the window is microseconds and the probe
    # fails loudly rather than silently if it loses. The argument offsets the fallback, for a probe that needs several.
    python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1]);s.close()' 2>/dev/null \
        || echo $((18080 + ${1:-0}))
}

# Where to reach the LIVE service. A published port if the unit has one; otherwise the container's
# own address on den.network, which the host can reach directly over the bridge.
#
# Not via a throwaway curl container: none of these images ships curl, so that would mean pulling a
# third-party one on every update — a dependency the deploy path does not need and a failure mode
# ("could not pull the prober") that looks like a failed deploy.
live_base() {
    unit="$1"; cport="$2"; published="$3"
    if [ -n "$published" ]; then
        echo "http://127.0.0.1:$published"
        return
    fi
    ip="$("$RUNTIME" inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$unit" 2>/dev/null)"
    [ -n "$ip" ] && echo "http://$ip:$cport"
}

# Probe the live service after the restart. The container needs a moment to get an address, so this
# is retried alongside the probe itself rather than resolved once.
probe_live() {
    unit="$1"; probe="$2"; cport="$3"; published="$4"; deadline=$(( $(now_s) + PROBE_TIMEOUT ))
    while :; do
        if [ "$unit" = den-hearth-controller ]; then
            if "$probe" 2>/dev/null; then return 0; fi
            [ "$(now_s)" -lt "$deadline" ] || return 1
            "$SLEEP" "$PROBE_INTERVAL"
            continue
        fi
        base="$(live_base "$unit" "$cport" "$published")"
        if [ -n "$base" ] && "$probe" "$base" 2>/dev/null; then
            if [ "$unit" = den-embed ]; then prove_embed_dataset "$base"; else return 0; fi
            return $?
        fi
        [ "$(now_s)" -lt "$deadline" ] || return 1
        "$SLEEP" "$PROBE_INTERVAL"
    done
}

probe_rollback_live() {
    unit="$1"; probe="$2"; cport="$3"; published="$4"
    probe_live "$unit" "$probe" "$cport" "$published"
}

update_one() {
    unit="$1"; image="$2"; probe="$3"; cport="$4"; published="$5"; signer_repo="${6:-${image#ghcr.io/}}"

    if override="$(effective_image_override "$unit")"; then
        log "$unit: REFUSING update — $override shadows or overrides den-update's managed 10-digest.conf; remove or disable it first" >&2
        return 1
    fi

    remote="$(remote_digest "$image")"
    # A failure, not a skip. Reported as a skip with exit 0, a lookup that could never succeed kept
    # den-atlas off this path for weeks behind a unit that said "Finished" every night. A failed
    # oneshot shows in `systemctl --failed`; a registry blip clears itself on the next tick.
    [ -n "$remote" ] || { log "$unit: could not resolve $image:latest from the registry"; return 1; }

    current="$(pinned_digest "$unit")"
    if [ "$remote" = "$current" ]; then
        # A crash/transient validator failure after the backend replacement leaves the route safely gated. Retry
        # that commit even though there is no new image, otherwise the ordinary quiet path could strand it forever.
        if serves_reel "$unit" && [ -f "$REEL_PENDING" ]; then
            "$REEL_ROLLOUT" commit || return 1
        fi
        # SAY WHAT THIS DOES AND DOES NOT MEAN. `:latest` moves only when docker-publish pushes an image,
        # so a tag whose CI failed leaves the registry untouched and this line looks exactly like a quiet
        # "nothing to deploy". Three tagged releases were read that way before anyone checked the run —
        # each time the tag existed, the build had failed on formatting, and no image was ever produced.
        # From here the two are indistinguishable: a release that did not happen and a release that broke
        # leave the registry in the same state, so the only honest thing is to name the ambiguity.
        log "$unit: :latest is still ${remote#sha256:}, which this unit is already pinned to — nothing new was published (if you just tagged a release, check that its build succeeded)"
        return 0
    fi

    if is_rejected "$unit" "$remote"; then
        log "$unit: :latest is ${remote#sha256:}, which this unit was rolled back from — skipping it; the next release deploys as normal (\`den-update --to $unit <version>\` deploys it anyway)"
        return 0
    fi

    if [ "$DRY_RUN" -eq 1 ]; then
        log "$unit: would update ${current:-unpinned} -> ${remote#sha256:}"
        return 0
    fi

    mode=update
    deploy_digest
}

# --to and --rollback: the digest comes from a release tag or the history instead of `:latest`; from here
# on it is the same deployment.
move_one() {
    unit="$1"; image="$2"; probe="$3"; cport="$4"; published="$5"; signer_repo="${6:-${image#ghcr.io/}}"
    mode="$7"; target="$8"

    if [ "$unit" = den-mcp ] && [ ! -f "$ENV_DIR/den-mcp.enabled" ]; then
        log "$unit: off on this box (the MCP connector is not configured)"; return 1
    fi
    if override="$(effective_image_override "$unit")"; then
        log "$unit: REFUSING — $override shadows or overrides den-update's managed 10-digest.conf; remove or disable it first" >&2
        return 1
    fi
    current="$(pinned_digest "$unit")"

    if [ "$mode" = rollback ]; then
        remote="$(rollback_target "$unit")"
        [ -n "$remote" ] || { log "$unit: nothing earlier to roll back to (see den-update --history $unit; --to deploys any release)" >&2; return 1; }
    elif printf '%s' "$target" | grep -Eqx 'sha256:[0-9a-f]{64}'; then
        remote="$target"
    elif printf '%s' "$target" | grep -Eqx 'v?[0-9]+\.[0-9]+\.[0-9]+'; then
        remote="$(remote_digest "$image" "${target#v}")"
        [ -n "$remote" ] || { log "$unit: $image has no release ${target#v} in the registry (or the registry did not answer)" >&2; return 1; }
    else
        log "$unit: '$target' is neither a release (X.Y.Z) nor a sha256: digest" >&2
        return 1
    fi

    if [ "$remote" = "$current" ]; then
        log "$unit: already pinned to ${remote#sha256:} — nothing to do"
        return 0
    fi
    if [ "$DRY_RUN" -eq 1 ]; then
        log "$unit: would move ${current:-unpinned} -> ${remote#sha256:}"
        return 0
    fi
    deploy_digest
}

# Deploys $remote to $unit (both set by the caller, with $image, $probe, $cport, $published, $signer_repo,
# $current and $mode).
deploy_digest() {
    EMBED_PROOF_ID=""
    log "$unit: ${current:-unpinned} -> ${remote#sha256:}"

    # SIGNED, before anything is pulled or started. A refusal changes nothing (the pin, the running
    # container and local storage stay as they were) and fails the run, so it shows in
    # `systemctl --failed` and is tried again on the next tick.
    #
    # A deliberate move back to a digest this box already verified and deployed may rest on that record
    # when cosign cannot be reached (an outage is exactly when a rollback is wanted). Nothing else may: an
    # update, or any digest without a history line, is refused unless the check passes now.
    if verify_signature "$image" "$remote" "$signer_repo"; then
        log "$unit: signature verified"
    elif [ "$mode" != update ] && recorded="$(history_entry "$unit" "$remote")" && [ -n "$recorded" ]; then
        log "$unit: could not check the signature now; ${remote#sha256:} passed it on this box and was deployed at ${recorded%% *}"
    else
        log "$unit: REFUSING ${remote#sha256:} — not signed by github.com/$signer_repo's docker-publish workflow; staying on ${current:-the tag in the unit file}" >&2
        return 1
    fi
    if [ "$mode" != update ] && "$RUNTIME" image exists "$image@$remote" 2>/dev/null; then
        log "$unit: image already in local storage"
    else
        "$RUNTIME" pull -q "$image@$remote" >/dev/null || { log "$unit: pull failed"; return 1; }
    fi
    version="$(image_version "$image@$remote")"
    if [ "$unit" = den-embed ]; then
        EMBED_PROOF_DIGEST="$remote"
        EMBED_PROOF_REF="$image@$remote"
    fi

    if [ "$mode" != update ] && [ "$unit" = den-hearth ] \
       && ! hearth_move_is_supported "$version" "$remote"; then
        log "$unit: REFUSING $mode to ${version:-an unversioned image} (${remote#sha256:}) — the oldest supported rollback is $HEARTH_MIN_ROLLBACK_VERSION@$HEARTH_MIN_ROLLBACK_DIGEST; choose that digest or a newer release and retry" >&2
        return 1
    fi

    if [ "$mode" = update ] && is_rejected "$unit" "$remote" "$version"; then
        log "$unit: :latest is a rebuild of $version, which this unit was rolled back from — skipping it; the next release deploys as normal"
        reject "$unit" "$remote" "$version"
        prune_images "$unit" "$image"
        return 0
    fi

    # PROVE IT FIRST. Nothing above this line has touched the running service.
    if ! probe_image "$unit" "$image@$remote" "$probe" "$cport"; then
        log "$unit: the new image does not serve — NOT deploying it, nothing changed"
        return 1
    fi
    log "$unit: new image proved"

    refresh_quadlet_source_paths

    # A new controller is intentionally off until its interactive enrollment succeeds. Still verify, pull, prove and
    # pin it now: the setup wrapper refuses an unpinned :latest, so first enrollment never executes unsigned code.
    if [ "$unit" = den-hearth-controller ] && [ ! -f /var/lib/den/apple-tv-controller/enabled ] && \
       [ ! -f "${DEN_CONTROLLER_STATE_DIR:-/var/lib/den/apple-tv-controller}/enabled" ]; then
        if override="$(effective_image_override "$unit")"; then
            log "$unit: REFUSING pin — ${override##*/} became effective during image proof; nothing changed" >&2
            return 1
        fi
        write_pin "$unit" "$image" "$remote"
        "$SYSTEMCTL" daemon-reload
        refresh_quadlet_source_paths
        if override="$(effective_image_override "$unit")"; then
            rollback_pin "$unit"
            log "$unit: REFUSING success — ${override##*/} became effective during daemon-reload; restored the previous managed pin without starting it" >&2
            return 1
        fi
        log "$unit: verified and pinned; run den-hearth-controller-setup enroll to enable it"
        remember_deploy
        prune_images "$unit" "$image"
        return 0
    fi

    # The candidate proof can be slow. Recheck at the mutation boundary so a local override added
    # while it ran cannot turn the ensuing restart into a deployment of some other image.
    if override="$(effective_image_override "$unit")"; then
        log "$unit: REFUSING deploy — ${override##*/} became effective during image proof; nothing changed" >&2
        return 1
    fi

    reel_prepared=0
    if serves_reel "$unit" && grep -qx 'REEL_DIRECT_ENABLED=1' "$ENV_DIR/den-public-listener.env" 2>/dev/null; then
        # Withdraw and persist the systemd gate before changing the live backend. Any failure below leaves the
        # public route closed; success and rollback both have to prove the live validator before republishing.
        "$REEL_ROLLOUT" prepare || return 1
        reel_prepared=1
    fi

    write_pin "$unit" "$image" "$remote"
    "$SYSTEMCTL" daemon-reload
    refresh_quadlet_source_paths
    if override="$(effective_image_override "$unit")"; then
        rollback_pin "$unit"
        refresh_quadlet_source_paths
        log "$unit: REFUSING restart — ${override##*/} became effective during daemon-reload; restored the previous managed pin without restarting" >&2
        return 1
    fi
    "$SYSTEMCTL" restart "$unit.service" || {
        log "$unit: restart failed — rolling back"
        rollback_pin "$unit"
        refresh_quadlet_source_paths
        if override="$(effective_image_override "$unit")"; then
            log "$unit: ${override##*/} became effective during restart; restored the previous managed pin on disk but will not reload or restart through the override" >&2
            return 1
        fi
        "$SYSTEMCTL" daemon-reload
        refresh_quadlet_source_paths
        if override="$(effective_image_override "$unit")"; then
            log "$unit: ${override##*/} became effective during rollback reload; will not restart through the override" >&2
            return 1
        fi
        if [ "$unit" = den-embed ]; then EMBED_PROOF_DIGEST="$current"; EMBED_PROOF_REF="$image@$current"; fi
        if "$SYSTEMCTL" restart "$unit.service" && probe_rollback_live "$unit" "$probe" "$cport" "$published"; then
            [ "$reel_prepared" -eq 0 ] || "$REEL_ROLLOUT" commit || true
        fi
        return 1
    }

    if ! probe_live "$unit" "$probe" "$cport" "$published"; then
        log "$unit: live service did not come up — rolling back to ${current:-the tag in the unit file}"
        rollback_pin "$unit"
        refresh_quadlet_source_paths
        if override="$(effective_image_override "$unit")"; then
            log "$unit: ${override##*/} became effective during the failed live probe; restored the previous managed pin on disk but will not reload or restart through the override" >&2
            return 1
        fi
        "$SYSTEMCTL" daemon-reload
        refresh_quadlet_source_paths
        if override="$(effective_image_override "$unit")"; then
            log "$unit: ${override##*/} became effective during rollback reload; will not restart through the override" >&2
            return 1
        fi
        if [ "$unit" = den-embed ]; then EMBED_PROOF_DIGEST="$current"; EMBED_PROOF_REF="$image@$current"; fi
        if "$SYSTEMCTL" restart "$unit.service" && probe_rollback_live "$unit" "$probe" "$cport" "$published"; then
            [ "$reel_prepared" -eq 0 ] || "$REEL_ROLLOUT" commit || true
        fi
        return 1
    fi

    # An override created while the replacement restarted/probed must not turn a proved image into a
    # false successful pin. Do not daemon-reload or restart now: either would activate that unproved
    # override. Restore only the managed file; the currently running replacement has just been proved.
    refresh_quadlet_source_paths
    if override="$(effective_image_override "$unit")"; then
        rollback_pin "$unit"
        log "$unit: REFUSING success — ${override##*/} became effective during live proof; restored the previous managed pin on disk and left the proved replacement running (remove the override, then reconcile the unit)" >&2
        return 1
    fi

    if [ "$reel_prepared" -eq 1 ] && ! "$REEL_ROLLOUT" commit; then
        log "$unit: signed direct-media contract failed after update; public Reel route remains withdrawn"
        return 1
    fi

    log "$unit: updated and serving (${version})"
    remember_deploy
    prune_images "$unit" "$image"

    # After the live service is proved, so Cloudflare's next request reaches the new release. A purge
    # that fails is owed and retried on the next run; the deploy itself stands. Hearth no longer exposes
    # Reel's standalone manifest, but its cache tag remains part of the deployment contract. Other units
    # keep discovering their tags from their own manifest. `$tags` is split on purpose below.
    if [ "$unit" = den-hearth ]; then
        tags=reel
    else
        tags="$(cache_tags "$(live_base "$unit" "$cport" "$published")")"
    fi
    # shellcheck disable=SC2086
    if [ -n "$tags" ] && ! "$PURGE" $tags; then
        log "$unit: deployed, but Cloudflare still serves the old answers (purge owed: $tags)"
        return 1
    fi
}

# Drop every image no container uses, once the new one is proved and serving. A release of den-embed or
# den-hearth is several hundred MB against a box with a few GB free, so keeping each superseded image
# filled the disk after a handful of releases — and a full disk is what then fails the next pull.
#
# Except the last $KEEP_PREVIOUS digests the unit ran before its current one (not ones it was rolled back
# from): each is held by a created, never-started, networkless container, as provision-podman.sh holds the
# public proxy's Caddy image, so `--rollback` onto it needs no pull. An older digest is pulled again.
prune_images() {
    keep_unit="$1"; keep_image="$2"; keep_now="$(pinned_digest "$keep_unit")"; keep=""; n=0
    for dg in $(history_digests "$keep_unit") $(prev_pin_digest "$keep_unit"); do
        [ "$n" -lt "$KEEP_PREVIOUS" ] || break
        [ "$dg" != "$keep_now" ] || continue
        case " $keep " in *" $dg "*) continue ;; esac
        ! is_rejected "$keep_unit" "$dg" || continue
        keep="$keep $dg"; n=$((n + 1))
    done
    for name in $("$RUNTIME" ps -a --filter "label=den-update.keep=$keep_unit" --format '{{.Names}}' 2>/dev/null); do
        case "$keep" in *"${name##*-}"*) continue ;; esac
        "$RUNTIME" rm -f "$name" >/dev/null 2>&1 || true
    done
    for dg in $keep; do
        name="den-update-keep-$keep_unit-$(printf '%.12s' "${dg#sha256:}")"
        ! "$RUNTIME" container exists "$name" 2>/dev/null || continue
        "$RUNTIME" image exists "$keep_image@$dg" 2>/dev/null || continue
        "$RUNTIME" create --name "$name" --label "den-update.keep=$keep_unit" --network none \
            "$keep_image@$dg" >/dev/null 2>&1 || log "  could not keep ${dg#sha256:} in local storage"
    done
    "$RUNTIME" image prune --all --force >/dev/null 2>&1 || log "  could not prune unused images"
}

main() {
    want=""; mode=""; target=""
    while [ $# -gt 0 ]; do
        case "$1" in
            --dry-run) DRY_RUN=1 ;;
            # Probe the LIVE den-hearth (:8090, then each service's own port) and exit. Changes nothing.
            --probe-hearth)
                wait_probe probe_hearth "http://127.0.0.1:8090" && exit 0
                exit 1 ;;
            --rollback|--history)
                [ $# -ge 2 ] || die "usage: den-update $1 <unit>"
                mode="${1#--}"; want="$2"; shift ;;
            --to)
                [ $# -ge 3 ] || die "usage: den-update --to <unit> <X.Y.Z|sha256:digest>"
                mode=to; want="$2"; target="$3"; shift 2 ;;
            -*) die "unknown option: $1" ;;
            *) want="$want $1" ;;
        esac
        shift
    done

    if [ -n "$mode" ]; then
        line="$(addons | awk -F'|' -v u="$want" '$1 == u')"
        [ -n "$line" ] || die "unknown unit: $want (one of: $(addons | cut -d'|' -f1 | tr '\n' ' '))"
        IFS='|' read -r unit image probe cport published signer_repo <<EOF
$line
EOF
        if [ "$mode" = history ]; then show_history "$unit"; exit 0; fi
        refresh_quadlet_source_paths
        if ! move_one "$unit" "$image" "$probe" "$cport" "$published" "$signer_repo" "$mode" "$target"; then
            still="$(pinned_digest "$unit")"
            die "$unit did not move; it is still on ${still:-the tag in the unit file}"
        fi
        # As after every run, retry a purge an earlier one owes.
        [ "$DRY_RUN" -eq 1 ] || "$PURGE" || die "cloudflare-purge still owed"
        exit 0
    fi

    failed=""
    refresh_quadlet_source_paths
    addons | while IFS='|' read -r unit image probe cport published signer_repo; do
        [ -n "$unit" ] || continue
        case "$want" in
            "") : ;;
            *) case "$want " in *" $unit "*) : ;; *) continue ;; esac ;;
        esac
        # An addon that is off on this box has nothing to update, and a probe of it could only fail: den-mcp
        # without the connector configured has no origin to start with. render-env.sh marks it on.
        if [ "$unit" = den-mcp ] && [ ! -f "$ENV_DIR/den-mcp.enabled" ]; then
            log "$unit: off on this box (the MCP connector is not configured) — skipped"
            continue
        fi
        # Held only when nothing was named: the timer passes no arguments, a person re-embedding
        # passes `den-update den-embed` and means it. A hold is therefore not a lock — it removes the
        # unattended path, which is the one that moved the embedder without anyone deciding to.
        if [ -z "$want" ] && [ -f "$HOLD_DIR/$unit" ]; then
            log "$unit: held — $(cat "$HOLD_DIR/$unit" 2>/dev/null || echo 'no reason recorded')"
            log "  skipping the unattended run; \`den-update $unit\` still updates it"
            continue
        fi
        update_one "$unit" "$image" "$probe" "$cport" "$published" "$signer_repo" || echo "$unit" >> "$FAILED_LIST"
    done

    # A purge an earlier run owes, retried on every run — including the quiet daily tick with nothing to deploy.
    if [ "$DRY_RUN" -eq 0 ] && ! "$PURGE"; then
        echo "cloudflare-purge" >> "$FAILED_LIST"
    fi

    if [ -s "$FAILED_LIST" ]; then
        failed="$(tr '\n' ' ' < "$FAILED_LIST")"
        die "these did not update: $failed"
    fi
}

# The subshell created by the `addons | while` pipe cannot set a variable the parent sees, so
# failures are collected in a file. Getting this wrong would report success while an addon was left
# rolled back — the exact silence this script exists to remove.
FAILED_LIST="$(mktemp)"
QUADLET_SOURCE_PATHS="$(mktemp)"
QUADLET_VISITED="$(mktemp)"
trap 'rm -f "$FAILED_LIST" "$QUADLET_SOURCE_PATHS" "$QUADLET_VISITED"' EXIT

main "$@"
