#!/bin/sh
# Keep the mounted den-atlas dataset in sync with the published den-dataset `data-latest` release.
# The atlas image is server-only (blobs are gitignored + shipped as a GitHub Release), so this polls
# the release, stops atlas before replacing the mounted data, then starts it again (it reads the
# dataset at boot). Runs inside the den box (podman + the mount live there) via a systemd timer.
# Idempotent: a no-op when already current.
#
# HARDENED (2026-07): the trigger is now "the release meta differs from what's on disk in ANY way" —
# not just a bumped datasetVersion. New artifacts (the poster metadata sidecar, then the premise
# index) were both ADDED under an UNCHANGED datasetVersion, and the old version-only gate skipped
# them, stranding the host. It also fetches EVERY "<name>File" the meta declares (labels, gz,
# vectors, metadata, premise, and anything future), verifying each against its "<name>Sha256". So a
# new dataset artifact goes live on the next tick with no edit here — that recurring "host didn't
# pick up the new files" bug can't recur. (Contract: the producer MAY add files without bumping
# datasetVersion; this copes either way.)
#
# Config via env:
#   ATLAS_DATA_DIR   dir bind-mounted into atlas at /app/data   (default /var/lib/den/atlas-data)
#   ATLAS_UNIT       systemd unit to restart after a refresh     (default den-atlas)
#   DEN_DATASET_REPO source release repo                         (default oxyc/den-dataset)
#   DEN_SYSTEMCTL    systemctl used to restart it                (default systemctl)
#   DEN_DATASET_BASE where blobs are downloaded from              (default the repo's data-latest release)
#   DEN_COSIGN       cosign used for the keyless workflow proof (default /usr/local/bin/cosign)
#   DATASET_SIGNING_KEY the producer's legacy Ed25519 public key, base64 of the 32 raw bytes, with an
#                    `ed25519:` prefix. During the keyless migration a valid signature from either the
#                    pinned workflow or this key is accepted. An unsigned release is always refused.
#   DEN_OPENSSL      openssl used to verify it; needs OpenSSL 3 (default openssl)
set -eu

REPO="${DEN_DATASET_REPO:-oxyc/den-dataset}"
# Overridable so the test suite can point curl at a release it serves itself. It has to be HTTP:
# the pre-flight presence check reads curl's %{http_code}, which is 000 for a file:// URL, so a
# file:// release reads as half-published and the script exits 0 having done nothing.
BASE="${DEN_DATASET_BASE:-https://github.com/$REPO/releases/download/data-latest}"
DATA_DIR="${ATLAS_DATA_DIR:-/var/lib/den/atlas-data}"
# Refused BEFORE anything is derived from it, so the message names what was actually set. This
# script lays release-named files into $DATA_DIR as root and, on the next tick, `rm -f`s the ones the
# old meta named — so "/" or "." is not a data directory, it is a way to scatter a GitHub release
# across the filesystem root or the working directory and then delete from it. An earlier version
# happened to die at `mkdir -p ""` for the "/" case only; that was an accident, not a guard.
case "$DATA_DIR" in
  "" | /* ) : ;;
  *) echo "atlas-sync: ATLAS_DATA_DIR must be an absolute path, not '$DATA_DIR' — refusing" >&2; exit 1 ;;
esac
case "$(printf '%s' "$DATA_DIR" | tr -s /)" in
  "" | / )
    echo "atlas-sync: ATLAS_DATA_DIR is '$DATA_DIR', which is not a data directory — refusing" >&2
    exit 1
    ;;
esac
# Trailing slashes go, so the sibling marker path below lands beside the dir rather than back inside
# it: with ATLAS_DATA_DIR=".../atlas-data/" it would otherwise be ".../atlas-data/.needs-restart".
# The refusals above mean the loop can no longer strip its way down to "" or "/".
while : ; do
  case "$DATA_DIR" in
    */) DATA_DIR="${DATA_DIR%/}" ;;
    *) break ;;
  esac
done
UNIT="${ATLAS_UNIT:-den-atlas}"
# Through systemd, as den-update does, never `podman restart`: atlas is a Quadlet unit, so restarting
# the container behind systemd's back had podman stop it while systemd reacted to the exit too, and the
# second SIGTERM cut atlas's drain short.
SYSTEMCTL="${DEN_SYSTEMCTL:-systemctl}"
# Every atlas answer is built from the dataset, and Cloudflare keeps them for up to a month: once atlas
# serves a new one, the cached answers under the `atlas` tag are purged. A purge that fails is owed and
# retried by the next run of this or den-update.
PURGE="${DEN_PURGE:-/usr/local/bin/den-cloudflare-purge}"
COSIGN="${DEN_COSIGN:-/usr/local/bin/cosign}"
LEGACY_KEYLESS_BUNDLE=dataset.meta.json.bundle
KEYLESS_IDENTITY=https://github.com/oxyc/den-dataset/.github/workflows/daily.yml@refs/heads/main
KEYLESS_ISSUER=https://token.actions.githubusercontent.com
CURL_RETRY_DELAY="${DEN_CURL_RETRY_DELAY:-2}"

# Script state, so it lives BESIDE the data dir rather than in it. Everything inside $DATA_DIR is
# named by the release, and a name we keep there has to be reserved in safe_name or a release can
# claim it — which is how the first version of this marker (`$DATA_DIR/.needs-restart`) became a
# blob the success path then deleted, wedging the sync exactly as the marker exists to prevent.
# A sibling path is outside the namespace the release can name, so no reservation is needed. The
# trailing-slash strip above matters: with ATLAS_DATA_DIR=".../atlas-data/" this would land back
# inside as "/.needs-restart".
RESTART_MARKER="$DATA_DIR.needs-restart"
UPDATE_MARKER="$DATA_DIR.updating"
# The marker's previous home, INSIDE the data dir. A box upgraded to this script while it owed a
# restart has one here and none beside the dir — and since the meta on disk already matches the
# release, the content gate exits 0 on every later tick and the owed restart is never made. Moving
# the marker would otherwise strand exactly the boxes it exists to rescue. Both are honoured, and
# both are cleared, so the stale one does not linger in the served directory either.
LEGACY_RESTART_MARKER="$DATA_DIR/.needs-restart"

# Minimal JSON string-field read (no jq/python dep on the host).
jval() { grep -o "\"$1\"[[:space:]]*:[[:space:]]*\"[^\"]*\"" | head -1 | sed 's/.*"\([^"]*\)"$/\1/'; }
# Every key that names a data file (ends in "File"): labelsFile, labelsGzFile, premiseVectorsFile, ...
jfilekeys() { grep -oE "\"[A-Za-z0-9]+File\"" | tr -d '"' | sort -u; }

# ONE handler covering both scratch dirs. `trap` REPLACES the handler for a signal rather than
# appending, so a second `trap ... EXIT` later silently disarmed this one and left $TMP — holding the
# full downloaded blob set — behind on every run: measured 5 leaked copies over 5 failing ticks, on a
# box where /tmp is tmpfs. $STATE is empty until it is assigned, and `rm -rf ""` is a no-op.
STATE=""
# Inside the destination filesystem, including when DATA_DIR itself is a mount: mv must be an
# atomic rename rather than copying over an inode a response still holds. safe_name reserves the
# scratch prefix so no release can name this directory as one of its blobs.
mkdir -p "$DATA_DIR"
TMP="$(mktemp -d "$DATA_DIR/.stage.XXXXXX")"; trap 'rm -rf "$TMP" ${STATE:+"$STATE"}' EXIT
# `mktemp -d` makes it 0700, and the staged-dataset gate below mounts it into a container that runs as
# uid 65532 — which then cannot TRAVERSE it, failing the check with "Permission denied" on a dataset that
# is perfectly good. 0755 matches $DATA_DIR itself, which the live container already reads this way. The
# gate failed closed and kept the running generation, which is the right answer to the wrong question:
# every sync would have been refused for a reason that has nothing to do with the data.
chmod 0755 "$TMP"

# A restart owed from an earlier tick comes first — before the network. It is a purely local
# recovery, and gating it on GitHub being reachable means the one state where it matters most (the
# process serving new bytes under the old meta) persists through any upstream outage. `curl -f`
# below exits silently on failure, so that wait would also be undiagnosable.
if [ -f "$UPDATE_MARKER" ]; then
  # A previous attempt stopped partway through replacement. Never restart a mixed generation;
  # keep it stopped and retry a fully verified refresh, including after a host reboot.
  if ! "$SYSTEMCTL" stop "$UNIT.service"; then
    echo "atlas-sync: cannot stop $UNIT to recover an incomplete dataset update" >&2
    exit 1
  fi
elif [ -f "$RESTART_MARKER" ] || [ -f "$LEGACY_RESTART_MARKER" ]; then
  if err="$("$SYSTEMCTL" restart "$UNIT.service" 2>&1)"; then
    rm -f "$RESTART_MARKER" "$LEGACY_RESTART_MARKER"
    echo "atlas-sync: completed a restart owed from an earlier tick"
    "$PURGE" atlas || echo "atlas-sync: Cloudflare still serves the previous dataset's answers (purge owed)" >&2
  else
    echo "atlas-sync: still cannot restart $UNIT after the dataset refresh: $err" >&2
    exit 1
  fi
fi

curl -fsSL "$BASE/dataset.meta.json" -o "$TMP/dataset.meta.json"
# A declared blob name is a FILE NAME, and every one of them comes from a GitHub release we do not
# control. They are used as `-o "$TMP/$f"`, `mv "$DATA_DIR/$f"` and `rm -f "$DATA_DIR/$of"` — so
# "../../../root/.ssh/authorized_keys" is an arbitrary file WRITE, and a name read back from the old
# meta is an arbitrary DELETE. This runs as root under a systemd timer. den-atlas closed the read
# side of exactly this; the writers are the same adversary and were untouched.
# An ALLOWLIST, not a denylist. Rejecting traversal is not enough: a name is re-split and
# glob-expanded anywhere it is used unquoted, so `*` or a name with a space passes a
# "no slashes, not dot-dot" check and then expands against the cwd. `"labelsFile": "*"` emptied
# DATA_DIR and left the sync failing identically on every subsequent tick.
safe_name() {
  case "$1" in
    # dataset.meta.json is OUR working copy inside $TMP. fetched.list and old.meta.json were moved to
    # $STATE for this reason; this one was left behind. A release declaring it overwrites the meta
    # mid-run and wedges the sync the same way.
    #
    # .needs-restart is the marker's PRE-MOVE location. The marker itself now lives beside $DATA_DIR
    # and needs no reservation, but this path is still read for the migration below — so a release
    # declaring it would be treated as an owed restart and deleted. Reserving it closes that for the
    # migration window; the reservation can go when the legacy read does.
    "" | . | .. | dataset.meta.json | .needs-restart | .stage.*) return 1 ;;
    *[!A-Za-z0-9._-]*) return 1 ;;
    -*) return 1 ;;
    *) return 0 ;;
  esac
}

CUR_VER="$( ([ -s "$DATA_DIR/dataset.meta.json" ] && jval datasetVersion < "$DATA_DIR/dataset.meta.json") || echo none )"

# SIGNATURE, BEFORE ANY BLOB IS FETCHED.
#
# The sha256 checks below catch a corrupt download, not a substituted release: whoever can replace the
# blobs can replace the checksums in the meta beside them. A signature over the meta — which names every
# blob's checksum — must come from the pinned workflow identity or, during migration, the pinned legacy
# Ed25519 key. Missing, malformed and wrong-identity proofs refuse the release while the current dataset
# keeps serving.
#
# The signed bytes are `den.dataset.v2`, the same bytes den-dataset's signer, scripts/sign-dataset.swift and
# DatasetSignature.signingPayload (Sources/DenKit/Backfill/DatasetSignature.swift) produce: the domain tag,
# `datasetVersion=` and `taxonomyVersion=`, then one `<key>=<value>` line for EVERY key of the meta ending in
# `Sha256`, sorted by key in byte order, joined by "\n" with no trailing newline. All of them must stay
# byte-identical.
#
# Every checksum, not a fixed list. v1 named six blob fields, and when the store became the whole dataset
# `storeSha256` was not among them — a swapped store with its checksum rewritten verified. A new artifact is
# now covered the day the producer declares it.
#
# A string or integer field of the meta, or empty when absent.
jfield() {
  v="$(jval "$1" < "$2")"
  if [ -z "$v" ]; then
    v="$(grep -oE "\"$1\"[[:space:]]*:[[:space:]]*-?[0-9]+" "$2" | head -1 | sed -E 's/.*:[[:space:]]*//' || true)"
  fi
  printf '%s' "$v"
}
# The meta's TOP-LEVEL `<key>Sha256` fields as `key=value` lines sorted by key in byte order — exactly what
# den-dataset's pipeline/sign_manifest.py signs. A nested `…Sha256` (plotVectorTransform.directionSha256)
# is not in the payload: matching it too made a correctly signed release fail to verify. A non-string value
# is refused, as the signer refuses to sign one.
sha_lines() {
  python3 -c '
import json, sys
meta = json.load(open(sys.argv[1], encoding="utf-8"))
for key in sorted((k for k in meta if k.endswith("Sha256")), key=lambda k: k.encode("utf-8")):
    if not isinstance(meta[key], str):
        sys.exit(f"{key} is not a string")
    print(f"{key}={meta[key]}")
' "$1"
}
verify_ed25519_signature() {
  meta="$1"
  key="${DATASET_SIGNING_KEY#ed25519:}"
  sig="$(jval signature < "$meta")"
  case "$sig" in
    ed25519:?*) sig="${sig#ed25519:}" ;;
    *) echo "atlas-sync: release $NEW_VER carries no ed25519 signature, and a signing key is pinned — refusing, keeping ${CUR_VER}" >&2; return 1 ;;
  esac
  dv="$(jfield datasetVersion "$meta")"; tv="$(jfield taxonomyVersion "$meta")"
  [ -n "$dv" ] && [ -n "$tv" ] || { echo "atlas-sync: release $NEW_VER lacks datasetVersion or taxonomyVersion, so it cannot be verified — refusing" >&2; return 1; }
  sums="$(sha_lines "$meta")"
  {
    printf 'den.dataset.v2\ndatasetVersion=%s\ntaxonomyVersion=%s' "$dv" "$tv"
    if [ -n "$sums" ]; then printf '\n%s' "$sums"; fi
  } > "$TMP/.sig.payload"
  # The pinned key is 32 raw bytes; openssl wants it wrapped as a SubjectPublicKeyInfo, which for Ed25519
  # is a fixed 12-byte DER prefix (30 2a 30 05 06 03 2b 65 70 03 21 00) before the key.
  if ! printf '%s' "$key" | base64 -d > "$TMP/.sig.raw" 2>/dev/null || [ "$(wc -c < "$TMP/.sig.raw" | tr -d ' ')" != 32 ]; then
    echo "atlas-sync: DATASET_SIGNING_KEY is not base64 of a 32-byte Ed25519 key — refusing every release until it is fixed" >&2
    return 1
  fi
  { printf '\060\052\060\005\006\003\053\145\160\003\041\000'; cat "$TMP/.sig.raw"; } > "$TMP/.sig.key"
  if ! printf '%s' "$sig" | base64 -d > "$TMP/.sig.bin" 2>/dev/null || [ "$(wc -c < "$TMP/.sig.bin" | tr -d ' ')" != 64 ]; then
    echo "atlas-sync: release $NEW_VER has a malformed signature — refusing, keeping ${CUR_VER}" >&2
    return 1
  fi
  if out="$("${DEN_OPENSSL:-openssl}" pkeyutl -verify -pubin -inkey "$TMP/.sig.key" -keyform DER -rawin \
      -in "$TMP/.sig.payload" -sigfile "$TMP/.sig.bin" 2>&1)"; then
    rm -f "$TMP/.sig.payload" "$TMP/.sig.raw" "$TMP/.sig.key" "$TMP/.sig.bin"
    echo "atlas-sync: release $NEW_VER is signed by the pinned key"
    return 0
  fi
  echo "atlas-sync: release $NEW_VER's signature does not verify against the pinned key — refusing, keeping ${CUR_VER}" >&2
  printf '%s\n' "$out" | sed 's/^/atlas-sync:   /' >&2
  return 1
}
verify_keyless_signature() {
  meta="$1"
  manifest_sha256="$(sha256sum < "$meta" | cut -d' ' -f1)"
  if [ "${#manifest_sha256}" -ne 64 ]; then
    echo "atlas-sync: could not derive the manifest's SHA-256 address — refusing" >&2
    return 1
  fi
  case "$manifest_sha256" in
    *[!0-9a-f]*)
      echo "atlas-sync: the manifest SHA-256 address is not lowercase hexadecimal — refusing" >&2
      return 1
      ;;
  esac

  keyless_bundle="dataset.meta.json.sha256-$manifest_sha256.bundle"
  bundle="$TMP/$keyless_bundle"
  code="$(curl -sSL -m 60 -o "$bundle" -w '%{http_code}' "$BASE/$keyless_bundle" 2>/dev/null || true)"
  case "$code" in
    200) : ;;
    404)
      # Migration only: old publishers expose a mutable fixed-name bundle. It is safe to try only when
      # the immutable asset is absent. A present immutable proof is authoritative even when invalid;
      # falling through to the fixed name would let a stale valid proof mask its failure.
      rm -f "$bundle"
      keyless_bundle="$LEGACY_KEYLESS_BUNDLE"
      bundle="$TMP/$keyless_bundle"
      code="$(curl -sSL -m 60 -o "$bundle" -w '%{http_code}' "$BASE/$keyless_bundle" 2>/dev/null || true)"
      if [ "$code" != 200 ]; then
        rm -f "$bundle"
        echo "atlas-sync: manifest $manifest_sha256 carries no keyless signature bundle" >&2
        return 1
      fi
      echo "atlas-sync: immutable proof is absent; trying migration bundle $LEGACY_KEYLESS_BUNDLE"
      ;;
    *)
      rm -f "$bundle"
      echo "atlas-sync: cannot fetch immutable proof $keyless_bundle (HTTP ${code:-000}) — refusing" >&2
      return 1
      ;;
  esac
  if out="$("$COSIGN" verify-blob \
      --bundle "$bundle" \
      --certificate-identity "$KEYLESS_IDENTITY" \
      --certificate-oidc-issuer "$KEYLESS_ISSUER" \
      "$meta" 2>&1)"; then
    echo "atlas-sync: manifest $manifest_sha256 verified workflow identity $KEYLESS_IDENTITY via $keyless_bundle"
    return 0
  fi
  echo "atlas-sync: manifest $manifest_sha256 was not signed by $KEYLESS_IDENTITY — refusing $keyless_bundle" >&2
  printf '%s\n' "$out" | sed 's/^/atlas-sync:   /' >&2
  return 1
}

# Keyless is the normal producer path. It verifies the raw downloaded bytes before this script parses
# a field, compares the manifest with live state, or fetches a declared blob. The pinned Ed25519 key
# remains a migration fallback; that legacy verifier necessarily parses the signed payload it validates.
if verify_keyless_signature "$TMP/dataset.meta.json"; then
  :
else
  if [ -n "${DATASET_SIGNING_KEY:-}" ]; then
    NEW_VER="$(jval datasetVersion < "$TMP/dataset.meta.json")"
    [ -n "$NEW_VER" ] || { echo "atlas-sync: no datasetVersion in release meta" >&2; exit 1; }
    verify_ed25519_signature "$TMP/dataset.meta.json" || {
      echo "atlas-sync: release $NEW_VER has no signature from the pinned workflow or legacy key — keeping ${CUR_VER}" >&2
      exit 1
    }
  else
    echo "atlas-sync: downloaded manifest has no signature from the pinned workflow or legacy key — keeping ${CUR_VER}" >&2
    exit 1
  fi
fi

NEW_VER="$(jval datasetVersion < "$TMP/dataset.meta.json")"
[ -n "$NEW_VER" ] || { echo "atlas-sync: no datasetVersion in verified release meta" >&2; exit 1; }

# Content-aware gate: identical meta => already current. It deliberately follows authentication: a
# substituted byte-for-byte replay must still prove the pinned publisher identity on every download.
if [ ! -f "$UPDATE_MARKER" ] && [ -s "$DATA_DIR/dataset.meta.json" ] && cmp -s "$TMP/dataset.meta.json" "$DATA_DIR/dataset.meta.json"; then
  exit 0
fi

# Pre-flight: a release is only safe to apply once EVERY declared blob actually exists. GitHub release
# assets get replaced in a non-atomic window (meta bumped, blobs not all re-uploaded yet), which we've
# hit for real — the meta declared 6 files but only 1 was up, the rest 404. Verify all are present
# BEFORE touching anything; if the release is half-published, keep the last-good dataset and retry next
# tick — never fail loudly and never lay a partial dataset.
# A release that declares NOTHING passed the "all blobs present" check vacuously, laid down its meta,
# and the cleanup then deleted every previously-laid blob — success reported, dataset gone, and the
# content gate says "already current" forever after. The producer's first key is datasetVersion, so a
# truncated upload is exactly this shape.
#
# The canary is `storeFile` because the store is the whole dataset now. It used to be `labelsFile`
# and `vectorsFile`; those are being deleted (#113 §1.2), and a guard naming artifacts that no longer
# exist would refuse every release rather than catch a truncated one. Named BEFORE the publisher drops
# them, so the box never meets a manifest this check cannot accept.
for required in storeFile; do
  v="$(jval "$required" < "$TMP/dataset.meta.json")"
  [ -n "$v" ] || { echo "atlas-sync: release $NEW_VER declares no $required — refusing" >&2; exit 1; }
done

MISSING=""
for key in $(jfilekeys < "$TMP/dataset.meta.json"); do
  f="$(jval "$key" < "$TMP/dataset.meta.json")"; [ -n "$f" ] || continue
  safe_name "$f" || { echo "atlas-sync: release $NEW_VER declares an unsafe blob name ($key=$f) — refusing" >&2; exit 1; }
  code="$(curl -sL -m 20 -o /dev/null -w '%{http_code}' -r 0-0 "$BASE/$f" 2>/dev/null || echo 000)"
  case "$code" in 200 | 206) : ;; *) MISSING="$MISSING $f($code)" ;; esac
done
if [ -n "$MISSING" ]; then
  echo "atlas-sync: release $NEW_VER is half-published — missing/unready:$MISSING — keeping ${CUR_VER}, will retry next tick" >&2
  exit 0
fi

echo "atlas-sync: dataset meta changed (${CUR_VER} -> ${NEW_VER}), all blobs present, refreshing"

# Fetch every declared file + sha-verify each (a file may legitimately carry no sha, e.g. the gz — skip).
# --retry rides out a transient blip so one dropped connection doesn't abort the whole refresh.
# State files live OUTSIDE $TMP, because $TMP is where the release's own blobs land and a blob name
# is attacker-chosen. `fetched.list` and `old.meta.json` both pass the name allowlist: a release
# declaring one of them overwrote our state mid-run — the move loop then renamed the file it was
# reading from, the cleanup's grep failed open, and every previously-laid blob was deleted while the
# script reported success. Two namespaces, no collisions.
STATE="$(mktemp -d)"
OLD_META="$STATE/old.meta.json"
if [ -s "$UPDATE_MARKER" ]; then
  cp "$UPDATE_MARKER" "$OLD_META"
elif [ -s "$DATA_DIR/dataset.meta.json" ]; then
  cp "$DATA_DIR/dataset.meta.json" "$OLD_META"
fi

FETCHED=""
for key in $(jfilekeys < "$TMP/dataset.meta.json"); do
  f="$(jval "$key" < "$TMP/dataset.meta.json")"
  [ -n "$f" ] || continue
  safe_name "$f" || { echo "atlas-sync: unsafe blob name ($key=$f) — refusing" >&2; exit 1; }
  curl -fsSL --retry 3 --retry-delay "$CURL_RETRY_DELAY" -m 300 "$BASE/$f" -o "$TMP/$f"
  want="$(jval "${key%File}Sha256" < "$TMP/dataset.meta.json" || true)"
  if [ -n "$want" ]; then
    echo "$want  $TMP/$f" | sha256sum -c - >/dev/null
  fi
  FETCHED="$FETCHED$f\n"   # newline-delimited: never re-split or glob-expanded
done

# PROVE THE STAGED SET BEFORE STOPPING ANYTHING.
#
# Checksums above say the bytes arrived as published; they say nothing about whether atlas can USE them.
# That gap is exactly how a 27 MB facts file with one malformed entity went out and turned `/recommend`,
# people search and `imdbId` off for nineteen minutes while `/health` stayed green — and the store makes
# it sharper, because an unreadable store degrades More Like This while every request keeps answering.
#
# `den-atlas check` loads the staged directory with atlas's own deserialiser: it verifies the store's
# content hash over every byte, reads every section serving needs, and refuses a store whose
# datasetVersion disagrees with the manifest that named it. Run against $TMP, BEFORE the unit stops, so a
# bad generation costs nothing — the old one is still serving and is never touched.
#
# Run in the atlas image itself rather than a host binary: the image is the thing that will read it, and
# its version is the one that matters.
#
# Exit 2 is DEGRADED, and is not the same answer as exit 1. `check` returns it for a dataset that loads
# and serves but declares no store, so More Like This ranks with the pre-pooled scorer. Refusing that is
# right for a routine update — the running generation is better — and WRONG when this tick is recovering
# an interrupted swap, because the block at the top has already stopped the unit and DATA_DIR holds a
# mixed generation. There is then nothing to fall back to, so a refusal is a permanent outage that
# repeats on every tick, traded against a ranking downgrade. Take it and say so.
if IMAGE="$(podman inspect --format '{{.ImageName}}' "$UNIT" 2>/dev/null)" && [ -n "$IMAGE" ]; then
  out="$(podman run --rm --network=none -v "$TMP:/staged:ro" "$IMAGE" check /staged 2>&1)" && rc=0 || rc=$?
  if [ "$rc" = 2 ] && [ -f "$UPDATE_MARKER" ]; then
    echo "atlas-sync: staged dataset is DEGRADED, taking it anyway to recover an interrupted update" >&2
    printf '%s\n' "$out" | sed 's/^/atlas-sync:   /' >&2
  elif [ "$rc" != 0 ]; then
    if [ -f "$UPDATE_MARKER" ]; then
      echo "atlas-sync: the staged dataset does not load and $UNIT is STOPPED mid-update — it stays down until a good release lands" >&2
    else
      echo "atlas-sync: the staged dataset does not load; keeping the current one" >&2
    fi
    printf '%s\n' "$out" | sed 's/^/atlas-sync:   /' >&2
    exit 1
  else
    printf '%s\n' "$out" | sed 's/^/atlas-sync: /'
  fi
else
  # Not a silent skip: if the check cannot run, say so, because its absence is what the check is for.
  echo "atlas-sync: WARNING cannot resolve the $UNIT image — staged dataset NOT verified" >&2
fi

mkdir -p "$DATA_DIR"
# Downloads and checksums are complete. Stop serving before the first replacement, and persist
# the incomplete-update state before any mutation. A failed stop leaves the old data untouched.
if err="$("$SYSTEMCTL" stop "$UNIT.service" 2>&1)"; then
  # Preserve the old manifest for cleanup after recovery, even while the live descriptor is absent.
  if [ ! -f "$UPDATE_MARKER" ]; then
    if [ -s "$OLD_META" ]; then cp "$OLD_META" "$UPDATE_MARKER"; else : > "$UPDATE_MARKER"; fi
  fi
else
  echo "atlas-sync: cannot stop $UNIT; keeping the current dataset: $err" >&2
  exit 1
fi
# An interruption followed by a host reboot must not let a newly started process load mixed
# bytes under the old descriptor. No live descriptor exists until the complete set is published.
rm -f "$DATA_DIR/dataset.meta.json"
# Lay the new set down BEFORE removing the old one. The delete used to run first, so anything that
# failed mid-swap left DATA_DIR empty with no way back — and because the new meta had already been
# moved in, the content gate then declared "already current" and the sync reported success forever
# while the server 503'd. Newline-delimited, so a name is never re-split or glob-expanded.
# Redirected, NOT piped: a pipe puts the loop in a subshell where `set -e` cannot abort the script,
# so a failed move completed silently and the meta below was laid down anyway — after which the
# content gate reported "already current" on every later tick while the server 503'd.
printf '%b' "$FETCHED" > "$STATE/fetched.list"
while IFS= read -r f; do
  [ -n "$f" ] || continue
  mv -f "$TMP/$f" "$DATA_DIR/$f"
done < "$STATE/fetched.list"
mv -f "$TMP/dataset.meta.json" "$DATA_DIR/dataset.meta.json"

# Now remove exactly the previously-laid set that the NEW meta no longer declares, so renamed or
# removed artifacts across a taxonomy/model change don't linger.
if [ -s "$OLD_META" ]; then
  for k in $(jfilekeys < "$OLD_META"); do
    of="$(jval "$k" < "$OLD_META")"
    # The OLD meta was written by a previous run, but it too came off the network.
    [ -n "$of" ] && safe_name "$of" || continue
    grep -qxF "$of" "$STATE/fetched.list" || rm -f "$DATA_DIR/$of"
  done
fi
# The complete generation is now on disk. Record the restart owed before clearing the incomplete
# marker, so an interruption cannot make the content-equality gate strand a stopped service.
: > "$RESTART_MARKER"
rm -f "$UPDATE_MARKER"
# Resume service with the completed generation. The marker survives a failed restart so the next
# tick retries locally even when the release is unreachable or unchanged.
if err="$("$SYSTEMCTL" restart "$UNIT.service" 2>&1)"; then
  # Both, for the same reason the block at the top reads both: nothing can create the legacy path
  # after the migration tick, but a clear that covers only one of two paths is a trap for whoever
  # later moves where the marker is written.
  rm -f "$RESTART_MARKER" "$LEGACY_RESTART_MARKER"
  echo "atlas-sync: refreshed to $NEW_VER ($(grep -c . "$STATE/fetched.list") files) and restarted $UNIT"
  if ! "$PURGE" atlas; then
    echo "atlas-sync: Cloudflare still serves the previous dataset's answers (purge owed)" >&2
    exit 1
  fi
else
  # Leave a marker so the NEXT tick retries the restart even though the meta already matches.
  : > "$RESTART_MARKER"
  echo "atlas-sync: laid down $NEW_VER but could not restart $UNIT — it remains stopped; will retry: $err" >&2
  exit 1
fi
