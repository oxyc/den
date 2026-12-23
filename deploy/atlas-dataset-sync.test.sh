#!/bin/sh
# Tests for atlas-dataset-sync.sh. POSIX sh — run under dash as well as bash, because the box runs
# /bin/sh and a bashism that only works on a developer's macOS is how an earlier fake passed while
# never actually running.
#
#   sh deploy/atlas-dataset-sync.test.sh
#
# The release is served by a throwaway HTTP server on loopback (DEN_DATASET_BASE) and the container
# runtime is a fake whose exit status the test controls, so nothing here touches the network or a
# real container. It has to be HTTP, not file://: the pre-flight presence check reads curl's
# %{http_code}, which is 000 for a file:// URL, so a file:// release looks half-published and the
# script exits 0 having done nothing — an earlier draft of this suite "passed" that way.
set -eu

SCRIPT="$(cd "$(dirname "$0")" && pwd)/atlas-dataset-sync.sh"
ROOT="$(mktemp -d)"
REL="$ROOT/release"
mkdir -p "$REL"
SERVER_PID=""
trap 'if [ -n "$SERVER_PID" ]; then kill "$SERVER_PID" 2>/dev/null || true; fi; rm -rf "$ROOT"' EXIT

# Serve $REL on loopback. Binds port 0 and reports the port it got, so concurrent runs never collide.
serve() {
  rm -f "$ROOT/port"   # or the wait below returns instantly with the previous run's port
  python3 - "$REL" "$ROOT/port" "$ROOT/requests.log" <<'PY' &
import http.server, socketserver, sys, os, threading
root, portfile, request_log = sys.argv[1], sys.argv[2], sys.argv[3]
os.chdir(root)
class Q(http.server.SimpleHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self):
        with open(request_log, "a", encoding="utf-8") as log:
            log.write(self.path + "\n")
        super().do_GET()
httpd = socketserver.TCPServer(("127.0.0.1", 0), Q)
open(portfile, "w").write(str(httpd.server_address[1]))
httpd.serve_forever()
PY
  SERVER_PID=$!
  i=0
  while [ ! -s "$ROOT/port" ]; do
    i=$((i + 1))
    [ "$i" -lt 100 ] || { echo "test harness: server never came up" >&2; exit 1; }
    sleep 0.05
  done
  PORT="$(cat "$ROOT/port")"
}
stop_serving() {
  [ -n "$SERVER_PID" ] || return 0
  kill "$SERVER_PID" 2>/dev/null || true
  wait "$SERVER_PID" 2>/dev/null || true
  SERVER_PID=""
}
serve

# The harness is worthless if it silently serves nothing (a file:// draft of this suite did exactly
# that), so prove the release is reachable over HTTP before asserting anything about the script.
printf 'probe' > "$REL/.probe"
probe_code="$(curl -sL -m 5 -o /dev/null -w '%{http_code}' "http://127.0.0.1:$PORT/.probe")"
[ "$probe_code" = "200" ] || { echo "test harness: release server returned $probe_code, not 200" >&2; exit 1; }
rm -f "$REL/.probe"

PASS=0
FAIL=0
ok()   { PASS=$((PASS + 1)); echo "ok   - $1"; }
bad()  { FAIL=$((FAIL + 1)); echo "FAIL - $1" >&2; }
check() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1: expected [$3], got [$2]"; fi; }

# A fake container runtime. It appends every invocation to $RESTART_LOG and fails while
# $RUNTIME_BROKEN exists, which is how the owed-restart paths get exercised.
FAKE_RUNTIME="$ROOT/fake-runtime"
cat > "$FAKE_RUNTIME" <<'EOF'
#!/bin/sh
echo "$1:$(cat "$ATLAS_DATA_DIR/labels" 2>/dev/null)" >> "$RUNTIME_LOG"
if [ "$1" = stop ]; then
  [ ! -e "$STOP_BROKEN" ] || { echo "fake: cannot stop" >&2; exit 1; }
  exit 0
fi
echo "$@" >> "$RESTART_LOG"
if [ -e "$RUNTIME_BROKEN" ]; then
  echo "fake: cannot restart (runtime is down)" >&2
  exit 1
fi
exit 0
EOF
chmod +x "$FAKE_RUNTIME"

# macOS has shasum, not sha256sum; the script calls sha256sum. Shim it so the verify path is
# actually exercised here rather than silently skipped.
SHIMS="$ROOT/shims"
mkdir -p "$SHIMS"
MV_BIN="$(command -v mv)"
export MV_BIN
cat > "$SHIMS/mv" <<'EOF'
#!/bin/sh
for arg do dest="$arg"; done
if [ -e "$MOVE_BROKEN" ] && [ "$dest" = "$ATLAS_DATA_DIR/vectors" ]; then
  echo "fake: move failed" >&2
  exit 1
fi
exec "$MV_BIN" "$@"
EOF
chmod +x "$SHIMS/mv"
if ! command -v sha256sum >/dev/null 2>&1; then
  cat > "$SHIMS/sha256sum" <<'EOF'
#!/bin/sh
exec shasum -a 256 "$@"
EOF
  chmod +x "$SHIMS/sha256sum"
fi
# A stub `podman`, so the staged-dataset gate can be exercised without a container runtime.
# `inspect` names an image; `run … check` succeeds unless $CHECK_BROKEN exists. Absent this shim the
# script takes its "cannot resolve the image" branch, which the tests below also cover.
CHECK_BROKEN="$ROOT/check-broken"
# `check` exit 2: DEGRADED — the dataset loads and serves but declares no store. A different answer
# from exit 1, and the difference is what lets a stopped box recover.
CHECK_DEGRADED="$ROOT/check-degraded"
PODMAN_LOG="$ROOT/podman.log"
STAGED_MODE="$ROOT/staged-mode"
export CHECK_BROKEN CHECK_DEGRADED PODMAN_LOG STAGED_MODE
cat > "$SHIMS/podman" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$PODMAN_LOG"
case "$1" in
  inspect) echo "ghcr.io/oxyc/den-atlas:test" ;;
  run)
    # The mount source for /staged, and whether a non-owner could traverse it. The probe container runs
    # as uid 65532, so a 0700 staging dir makes every check fail regardless of the dataset.
    for a in "$@"; do
      case "$a" in
        */.stage.*:/staged:ro)
          src="${a%%:*}"
          mode="$(stat -f '%Lp' "$src" 2>/dev/null || stat -c '%a' "$src" 2>/dev/null)"
          case "$mode" in *[1357]) echo ok > "$STAGED_MODE" ;; *) echo "not-traversable:$mode" > "$STAGED_MODE" ;; esac
          ;;
      esac
    done
    if [ -f "$CHECK_BROKEN" ]; then
      echo "check: the dataset declares a store that atlas cannot read: content hash mismatch" >&2
      exit 1
    fi
    if [ -f "$CHECK_DEGRADED" ]; then
      echo "check: the dataset declares no storeFile — it will serve, but More Like This falls back to the pre-pooled scorer" >&2
      exit 2
    fi
    echo "check: ok (0 facts candidate(s), 0 usable; store: 3 rows, 999 bytes)"
    ;;
esac
exit 0
EOF
chmod +x "$SHIMS/podman"
PATH="$SHIMS:$PATH"
export PATH

# Offline cosign: validates the exact trust policy the production script passes, then treats the bundle
# body as an exact-byte digest binding. No certificate, Rekor or TUF request leaves this process.
COSIGN_LOG="$ROOT/cosign.log"
export COSIGN_LOG
cat > "$SHIMS/cosign" <<'EOF'
#!/bin/sh
[ "$1" = verify-blob ] || exit 2
shift
bundle=""; identity=""; issuer=""; meta=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --bundle) bundle="$2"; shift 2 ;;
    --certificate-identity) identity="$2"; shift 2 ;;
    --certificate-oidc-issuer) issuer="$2"; shift 2 ;;
    *) meta="$1"; shift ;;
  esac
done
[ "$identity" = "https://github.com/oxyc/den-dataset/.github/workflows/daily.yml@refs/heads/main" ] || exit 1
[ "$issuer" = "https://token.actions.githubusercontent.com" ] || exit 1
[ -s "$meta" ] || exit 1
printf '%s\n' "$(basename "$bundle")" >> "$COSIGN_LOG"
want="valid:$(sha256sum < "$meta" | cut -d' ' -f1)"
[ "$(cat "$bundle" 2>/dev/null)" = "$want" ] || { echo "certificate identity or manifest digest mismatch" >&2; exit 1; }
echo "Verified OK"
EOF
chmod +x "$SHIMS/cosign"
DEN_COSIGN="$SHIMS/cosign"
export DEN_COSIGN

RESTART_LOG="$ROOT/restarts.log"
RUNTIME_BROKEN="$ROOT/runtime-broken"
RUNTIME_LOG="$ROOT/runtime.log"
STOP_BROKEN="$ROOT/stop-broken"
MOVE_BROKEN="$ROOT/move-broken"
export RESTART_LOG RUNTIME_BROKEN RUNTIME_LOG STOP_BROKEN MOVE_BROKEN

# `den-cloudflare-purge`: logs the tags it was asked to purge, and fails while $PURGE_BROKEN exists.
PURGE_LOG="$ROOT/purge.log"
PURGE_BROKEN="$ROOT/purge-broken"
DEN_PURGE="$ROOT/purge"
printf '#!/bin/sh\necho "$*" >> "$PURGE_LOG"\n[ ! -f "$PURGE_BROKEN" ]\n' > "$DEN_PURGE"
chmod +x "$DEN_PURGE"
export PURGE_LOG PURGE_BROKEN DEN_PURGE

# Publish a release into $REL: `publish <version> <name=content>...`, writing a meta that declares
# each file under "<stem>File" with its real sha256. The server serves $REL live, so replacing the
# contents is enough to publish a new release.
publish() {
  ver="$1"; shift
  find "$REL" -mindepth 1 -delete
  meta="{\"datasetVersion\":\"$ver\""
  for spec in "$@"; do
    name="${spec%%=*}"; body="${spec#*=}"
    printf '%s' "$body" > "$REL/$name"
    stem="$(printf '%s' "$name" | sed 's/[^A-Za-z0-9]//g')"
    sum="$(sha256sum < "$REL/$name" | cut -d' ' -f1)"
    meta="$meta,\"${stem}File\":\"$name\",\"${stem}Sha256\":\"$sum\""
  done
  printf '%s}' "$meta" > "$REL/dataset.meta.json"
  manifest_sha256="$(sha256sum < "$REL/dataset.meta.json" | cut -d' ' -f1)"
  printf 'valid:%s' "$manifest_sha256" > "$REL/dataset.meta.json.bundle"
  cp "$REL/dataset.meta.json.bundle" \
    "$REL/dataset.meta.json.sha256-$manifest_sha256.bundle"
}

manifest_proof() {
  manifest_sha256="$(sha256sum < "$REL/dataset.meta.json" | cut -d' ' -f1)"
  printf '%s/dataset.meta.json.sha256-%s.bundle' "$REL" "$manifest_sha256"
}

remove_keyless_proofs() {
  rm -f "$REL/dataset.meta.json.bundle" "$REL"/dataset.meta.json.sha256-*.bundle
}

# A release whose mandatory key is present. `store` is the required stem — it is the whole dataset, and
# the guard's canary. `labels`/`vectors` ride along because the manifest still declares them until the
# publisher stops (#113 §1.2), and they keep the generic "fetch every declared blob" path exercised.
publish_std() { publish "$1" "store=${4:-S1}" "labels=${2:-L1}" "vectors=${3:-V1}"; }

DATA="$ROOT/data"
run() {
  ATLAS_DATA_DIR="$DATA" ATLAS_UNIT="den-atlas" DEN_SYSTEMCTL="$FAKE_RUNTIME" \
    DEN_DATASET_BASE="http://127.0.0.1:$PORT" DEN_CURL_RETRY_DELAY=0 \
    sh "$SCRIPT" "$@" >"$ROOT/out" 2>"$ROOT/err"
}
# Same, but tolerating a non-zero exit; sets $RC.
try() { RC=0; run "$@" || RC=$?; }

reset() {
  rm -rf "$DATA" "$ROOT/restarts.log" "$ROOT/runtime-broken"
  rm -f "$ROOT/data.updating" "$RUNTIME_LOG" "$STOP_BROKEN" "$MOVE_BROKEN"
  rm -f "$ROOT/data.needs-restart" "$PURGE_BROKEN"
  : > "$RESTART_LOG"; : > "$PURGE_LOG"; : > "$COSIGN_LOG"; : > "$ROOT/requests.log"
}

# --- a fresh sync lays the blobs down and restarts -------------------------------------------
reset
publish_std v1
try
check "fresh sync exits 0" "$RC" "0"
check "fresh sync laid labels" "$(cat "$DATA/labels" 2>/dev/null)" "L1"
check "fresh sync laid vectors" "$(cat "$DATA/vectors" 2>/dev/null)" "V1"
check "fresh sync restarted once" "$(grep -c . "$RESTART_LOG")" "1"
check "a new dataset purges atlas's cached answers" "$(cat "$PURGE_LOG")" "atlas"

# --- an unchanged release is a no-op, and must NOT restart -------------------------------------
: > "$RESTART_LOG"; : > "$PURGE_LOG"
try
check "no-op tick exits 0" "$RC" "0"
check "no-op tick does not restart" "$(grep -c . "$RESTART_LOG")" "0"
check "no-op tick purges nothing" "$(grep -c . "$PURGE_LOG" || true)" "0"

# --- a purge Cloudflare refused fails the tick; the dataset stands --------------------------------
reset
publish_std v1
: > "$PURGE_BROKEN"
try
check "a failed purge fails the tick" "$RC" "1"
check "but the dataset is in place" "$(cat "$DATA/labels" 2>/dev/null)" "L1"
check "and it says the purge is owed" "$(grep -c 'purge owed' "$ROOT/err")" "1"
rm -f "$PURGE_BROKEN"

# --- a failed restart is fatal and leaves a marker ---------------------------------------------
# Regression: it used to warn and then unconditionally report success, so the content gate skipped
# the owed restart forever and the process served the new bytes framed by the old meta.
publish_std v2 L2 V2
: > "$RUNTIME_BROKEN"
: > "$RESTART_LOG"
try
check "failed restart is fatal" "$RC" "1"
check "failed restart mentions the runtime's own error" \
  "$(grep -c 'runtime is down' "$ROOT/err")" "1"
MARKER="$ROOT/data.needs-restart"
if [ -f "$MARKER" ]; then ok "failed restart leaves a marker"; else bad "failed restart leaves a marker"; fi

# --- the owed restart is retried on the next tick, even though the meta already matches ---------
: > "$RESTART_LOG"
try
check "a tick with an owed restart still fails while the runtime is down" "$RC" "1"
check "a tick with an owed restart retries it" "$(grep -c . "$RESTART_LOG")" "1"

rm -f "$RUNTIME_BROKEN"
: > "$RESTART_LOG"
try
check "the owed restart completes once the runtime recovers" "$RC" "0"
check "the owed restart actually ran" "$(grep -c . "$RESTART_LOG")" "1"
if [ -f "$MARKER" ]; then bad "a completed restart clears the marker"; else ok "a completed restart clears the marker"; fi

# --- the owed restart does not wait on the network ---------------------------------------------
# It is a purely local recovery. Gating it on GitHub being reachable means the one state where it
# matters most persists through any upstream outage — and `curl -f` exits silently, so the wait
# would be undiagnosable.
reset
publish_std v1
: > "$RUNTIME_BROKEN"
try                       # lay v1 down, fail the restart, leave the marker
rm -f "$RUNTIME_BROKEN"
stop_serving              # the release is now unreachable
: > "$RESTART_LOG"
try
check "an owed restart runs even with the release unreachable" "$(grep -c . "$RESTART_LOG")" "1"
if [ -f "$MARKER" ]; then bad "the owed restart clears the marker with no network"; else ok "the owed restart clears the marker with no network"; fi
serve                     # bring the release back for the remaining cases

# --- a release cannot claim the marker ---------------------------------------------------------
# The marker used to live at $DATA_DIR/.needs-restart, inside the namespace the release names. A
# release declaring `.needs-restart` as a blob passed safe_name, so the success path's `rm -f
# $RESTART_MARKER` deleted the blob it had just laid — den-atlas then failed to load the dataset
# outright and the content gate said "already current" on every tick after. It now lives beside
# $DATA_DIR, where no declared name can reach it.
reset
publish_std v1
: > "$RUNTIME_BROKEN"
try                       # owe a restart
rm -f "$RUNTIME_BROKEN"
publish v2 "store=S2" "labels=L2" "vectors=V2" ".needs-restart=hostile"
: > "$RESTART_LOG"
try
# The marker lives beside $DATA_DIR now, but the pre-move path inside it is still read so an upgrade
# does not strand a box that owes a restart. That read is what a release could exploit, so the name
# is reserved: the release is refused whole rather than laid down and then deleted as a stale marker.
check "a release declaring .needs-restart is refused" "$RC" "1"
if [ -e "$DATA/.needs-restart" ]; then bad "the hostile blob was laid down"; else ok "the hostile blob was laid down"; fi
check "the last-good dataset survives the refusal" "$(cat "$DATA/labels" 2>/dev/null)" "L1"
# The owed restart still runs first — it is local recovery and does not wait on the release being sane.
check "the owed restart ran before the release was refused" "$(grep -c . "$RESTART_LOG")" "1"

# --- an upgrade does not strand a box that already owes a restart ------------------------------
# The marker moved out of $DATA_DIR. A box upgraded WHILE owing a restart has one at the old path
# and none at the new, and since the meta on disk already matches the release the content gate exits
# 0 on every later tick — so the owed restart is never made and the process serves the new bytes
# framed by the old meta, permanently. The pre-move path is still read for exactly this window.
reset
publish_std v1
try                                    # lay v1 down and restart cleanly
: > "$DATA/.needs-restart"             # as the pre-move script would have left it
rm -f "$MARKER"
: > "$RESTART_LOG"
try
check "an owed restart left by the pre-move script is honoured" "$(grep -c . "$RESTART_LOG")" "1"
check "the tick reports the recovery" "$(grep -c 'owed from an earlier tick' "$ROOT/out")" "1"
if [ -e "$DATA/.needs-restart" ]; then bad "the pre-move marker is cleared"; else ok "the pre-move marker is cleared"; fi

# --- a corrupt blob is refused, and the last-good dataset survives ------------------------------
reset
publish_std v1
try
publish_std v2 L2 V2
# Corrupt the body after the meta recorded its sha.
printf 'TAMPERED' > "$REL/labels"
: > "$RESTART_LOG"
try
check "a blob failing its sha256 is fatal" "$RC" "1"
check "the last-good labels survive a bad sha" "$(cat "$DATA/labels" 2>/dev/null)" "L1"
check "nothing is restarted onto a corrupt dataset" "$(grep -c . "$RESTART_LOG")" "0"

# --- a half-published release is kept back, not applied ----------------------------------------
# GitHub replaces release assets non-atomically: the meta bumps before every blob is re-uploaded.
# Applying that lays a partial dataset; the script keeps the last-good one and retries next tick.
reset
publish_std v1
try
publish_std v2 L2 V2
rm -f "$REL/vectors"                   # meta declares it, the asset is not up yet
: > "$RESTART_LOG"
try
check "a half-published release is not an error" "$RC" "0"
check "a half-published release is reported" "$(grep -c 'half-published' "$ROOT/err")" "1"
check "the last-good dataset is kept" "$(cat "$DATA/labels" 2>/dev/null)" "L1"
check "nothing is restarted onto a partial dataset" "$(grep -c . "$RESTART_LOG")" "0"

# --- a blob the new meta no longer declares is removed ------------------------------------------
reset
publish v1 "store=S1" "labels=L1" "vectors=V1" "extra=E1"
try
check "the extra blob landed" "$(cat "$DATA/extra" 2>/dev/null)" "E1"
publish_std v2 L2 V2                   # v2 declares no `extra`
try
check "v2 landed" "$(cat "$DATA/labels" 2>/dev/null)" "L2"
if [ -e "$DATA/extra" ]; then bad "a blob the new meta drops is removed"; else ok "a blob the new meta drops is removed"; fi

# --- a hostile release arriving on a box that already holds a good dataset ----------------------
# The allowlist exists because `"labelsFile": "*"` emptied a populated DATA_DIR. Refusing before the
# directory exists proves nothing; this is the case that actually happened.
reset
publish_std v1
try
check "the good dataset is in place" "$(cat "$DATA/labels" 2>/dev/null)" "L1"
publish_std v2 L2 V2
# Spliced in directly: `publish` derives the meta key from the file name, and a name like `*` has no
# alphanumerics left to build one from, so the entry would be invisible to jfilekeys.
awk '{sub(/}$/, ",\"extraFile\":\"*\"}"); print}' "$REL/dataset.meta.json" > "$REL/m"
mv "$REL/m" "$REL/dataset.meta.json"
try
check "a hostile release is refused on a populated box" "$RC" "1"
check "the good labels survive it" "$(cat "$DATA/labels" 2>/dev/null)" "L1"
check "the good vectors survive it" "$(cat "$DATA/vectors" 2>/dev/null)" "V1"

# --- a trailing slash on ATLAS_DATA_DIR keeps the marker outside the data dir -------------------
# "$DATA_DIR.needs-restart" with ATLAS_DATA_DIR=".../data/" would land back inside as
# "/.needs-restart", putting it right back in the namespace the release can name.
reset
publish_std v1
: > "$RUNTIME_BROKEN"
RC=0
ATLAS_DATA_DIR="$DATA/" ATLAS_UNIT="den-atlas" DEN_SYSTEMCTL="$FAKE_RUNTIME" \
  DEN_DATASET_BASE="http://127.0.0.1:$PORT" sh "$SCRIPT" >"$ROOT/out" 2>"$ROOT/err" || RC=$?
check "trailing-slash run still fails on a broken runtime" "$RC" "1"
if [ -f "$MARKER" ]; then ok "trailing slash puts the marker beside the data dir"; else bad "trailing slash puts the marker beside the data dir"; fi
if [ -f "$DATA/.needs-restart" ]; then bad "trailing slash keeps the marker out of the data dir"; else ok "trailing slash keeps the marker out of the data dir"; fi

# --- a degenerate ATLAS_DATA_DIR is refused, not treated as a directory -------------------------
# The script lays release-named files into $DATA_DIR as root and `rm -f`s old ones on the next tick,
# so "/" or "." is a way to scatter a release across the filesystem root and then delete from it.
# An earlier version happened to abort at `mkdir -p ""`; adding a floor to the trailing-slash strip
# turned that accident into a run that proceeds all the way to laying blobs down.
reset
publish_std v1
# `.` and `..` are caught by the absolute-path rule rather than the degenerate-root one — a root
# systemd unit has no business resolving a data dir against a working directory either way.
for degenerate in "/" "//" "///" "." ".." "relative/path"; do
  RC=0
  ATLAS_DATA_DIR="$degenerate" ATLAS_UNIT="den-atlas" DEN_SYSTEMCTL="$FAKE_RUNTIME" \
    DEN_DATASET_BASE="http://127.0.0.1:$PORT" sh "$SCRIPT" >"$ROOT/out" 2>"$ROOT/err" || RC=$?
  check "ATLAS_DATA_DIR=[$degenerate] is refused" "$RC" "1"
  check "...and says why ([$degenerate])" "$(grep -c 'refusing' "$ROOT/err")" "1"
  check "...naming the value ([$degenerate])" "$(grep -c -- "'$degenerate'" "$ROOT/err")" "1"
done

# A trailing slash on a REAL directory still works — the strip is what keeps the marker outside it.
reset
publish_std v1
RC=0
ATLAS_DATA_DIR="$DATA/" ATLAS_UNIT="den-atlas" DEN_SYSTEMCTL="$FAKE_RUNTIME" \
  DEN_DATASET_BASE="http://127.0.0.1:$PORT" sh "$SCRIPT" >"$ROOT/out" 2>"$ROOT/err" || RC=$?
check "a trailing slash on a real directory still syncs" "$RC" "0"
check "and lays the blobs there" "$(cat "$DATA/labels" 2>/dev/null)" "L1"

# --- hostile blob names are refused ------------------------------------------------------------
reset
for hostile in "../../etc/passwd" "*" "a b" "-rf" "dataset.meta.json" ".stage.release"; do
  publish v9 "store=S" "labels=L" "vectors=V"
  # Splice the hostile name in as a third declared file.
  sed 's/}$/,"extraFile":"HOSTILE"}/' "$REL/dataset.meta.json" > "$REL/m" && mv "$REL/m" "$REL/dataset.meta.json"
  # sed can't carry the raw name safely through the pattern, so patch it with a literal swap.
  awk -v n="$hostile" '{gsub(/HOSTILE/, n); print}' "$REL/dataset.meta.json" > "$REL/m" && mv "$REL/m" "$REL/dataset.meta.json"
  try
  check "a release declaring [$hostile] is refused" "$RC" "1"
  if [ -e "$DATA/labels" ]; then bad "a refused release lays nothing down ($hostile)"; else ok "a refused release lays nothing down ($hostile)"; fi
done

# --- a release that declares no blobs is refused -------------------------------------------------
# It passed the "all blobs present" check vacuously, laid its meta, and the cleanup then deleted
# every previously-laid blob — success reported, dataset gone, gate current forever.
reset
publish_std v1
try
check "the good release landed" "$RC" "0"
find "$REL" -mindepth 1 -delete
printf '%s' '{"datasetVersion":"v2"}' > "$REL/dataset.meta.json"
try
check "an empty release is refused" "$RC" "1"
check "an empty release does not delete the last-good blobs" "$(cat "$DATA/labels" 2>/dev/null)" "L1"

# --- a release declaring blobs but no store is refused --------------------------------------------
# The same failure with one key present instead of none. `storeFile` is the canary because the store IS
# the dataset: a release that ships the old blobs and no store would lay a manifest atlas cannot serve
# from, and the cleanup would take the last-good store with it.
reset
publish_std v1
try
check "the good release landed" "$RC" "0"
publish v2 "labels=L2" "vectors=V2"
try
check "a release with no storeFile is refused" "$RC" "1"
check "it does not delete the last-good store" "$(cat "$DATA/store" 2>/dev/null)" "S1"

echo
# Stop sees the old data; restart sees the complete new data. No replacement runs after a failed stop.
reset
publish_std v1
try
: > "$RUNTIME_LOG"
publish v2 "store=S2" "labels=L2" "vectors=V2" "retired=old-extra"
try
check "refresh stops before replacing data" "$(head -1 "$RUNTIME_LOG")" "stop:L1"
check "refresh restarts after replacing data" "$(tail -1 "$RUNTIME_LOG")" "restart:L2"
: > "$STOP_BROKEN"
publish_std v3 L3 V3
try
check "a failed stop refuses the refresh" "$RC" "1"
check "a failed stop leaves the current bytes" "$(cat "$DATA/labels")" "L2"
rm -f "$STOP_BROKEN"

# A partial move leaves the service stopped and no descriptor for an accidental boot to load.
: > "$MOVE_BROKEN"
: > "$RESTART_LOG"
try
check "a partial move fails" "$RC" "1"
check "a partial move never restarts the service" "$(grep -c . "$RESTART_LOG")" "0"
if [ -f "$DATA.updating" ]; then ok "a partial move records recovery state"; else bad "a partial move records recovery state"; fi
if [ -f "$DATA/dataset.meta.json" ]; then bad "a partial move removes the live descriptor"; else ok "a partial move removes the live descriptor"; fi
rm -f "$MOVE_BROKEN"
try
check "the next tick completes the interrupted update" "$RC" "0"
check "recovery publishes the complete new set" "$(cat "$DATA/vectors")" "V3"
check "recovery restarts only after completion" "$(grep -c . "$RESTART_LOG")" "1"
if [ -e "$DATA/retired" ]; then bad "recovery removes retired blobs from the saved manifest"; else ok "recovery removes retired blobs from the saved manifest"; fi
if [ -f "$DATA.updating" ]; then bad "recovery clears the incomplete marker"; else ok "recovery clears the incomplete marker"; fi

# --- the staged-dataset gate -------------------------------------------------------------------
# Checksums prove the bytes arrived as published; they say nothing about whether atlas can USE them.
# That gap let a facts file with one malformed entity go out and turn three features off for nineteen
# minutes behind a green /health. The gate runs atlas's own loader over the STAGED copy, before the
# unit stops, so a bad generation costs nothing.
rm -f "$CHECK_BROKEN"; : > "$PODMAN_LOG"
publish_std v-gate-ok "L-GATE" "V-GATE"
run
check "a staged set that loads is accepted" "$(cat "$DATA/labels")" "L-GATE"
# The staging dir must be TRAVERSABLE by the probe container, which runs as uid 65532. `mktemp -d` makes
# it 0700, so the first real run of this gate refused a perfectly good dataset with "Permission denied"
# reading /staged/dataset.meta.json — failing closed, which is right, for a reason that had nothing to do
# with the data. The podman shim records the mode of whatever it was asked to mount.
check "the staging dir is traversable by the probe container" "$(cat "$STAGED_MODE" 2>/dev/null)" "ok"
check "the gate ran against the staged copy, not the live one" \
  "$(grep -c 'check /staged' "$PODMAN_LOG")" "1"

# A staged set atlas cannot load must be refused, with the CURRENT one left serving and untouched.
stops_before="$(grep -c 'stop' "$RUNTIME_LOG" 2>/dev/null || echo 0)"
: > "$CHECK_BROKEN"
publish_std v-gate-bad "L-BAD" "V-BAD"
try
check "a staged set that does not load is refused" "$([ "$RC" != 0 ] && echo refused)" "refused"
check "and says why" "$(grep -c 'does not load' "$ROOT/err")" "1"
check "the live dataset is untouched" "$(cat "$DATA/labels")" "L-GATE"
check "the service was never stopped for it" \
  "$(grep -c 'stop' "$RUNTIME_LOG" 2>/dev/null || echo 0)" "$stops_before"
rm -f "$CHECK_BROKEN"

# --- DEGRADED (exit 2) is not the same answer as BROKEN (exit 1) -------------------------------
# A dataset with no store SERVES; it just ranks More Like This with the pre-pooled scorer. For a
# routine update that is still a refusal — the running generation is better. The distinction earns
# its keep in the recovery path below.
: > "$CHECK_DEGRADED"
publish_std v-gate-degraded "L-DEG" "V-DEG"
try
check "a degraded staged set is refused on a routine tick" "$([ "$RC" != 0 ] && echo refused)" "refused"
check "and the live dataset is untouched" "$(cat "$DATA/labels")" "L-GATE"
rm -f "$CHECK_DEGRADED"

# The case this exists for. A tick interrupted mid-swap leaves DATA_DIR holding a mixed generation
# and the unit STOPPED, so there is nothing to fall back to. Refusing a degraded release there is a
# permanent outage that repeats on every tick — traded against a ranking downgrade. Take it.
rm -f "$CHECK_BROKEN"; : > "$RESTART_LOG"
publish_std v-recover-1 "L-R1" "V-R1"
run
: > "$MOVE_BROKEN"
publish_std v-recover-2 "L-R2" "V-R2"
try
check "a partial move again leaves the marker" "$([ -f "$DATA.updating" ] && echo marked)" "marked"
rm -f "$MOVE_BROKEN"
: > "$CHECK_DEGRADED"
: > "$RESTART_LOG"
try
check "a degraded set IS taken when recovering a stopped unit" "$RC" "0"
check "recovery from a degraded release restarts the service" "$(grep -c . "$RESTART_LOG")" "1"
check "and says it took a degraded dataset" "$(grep -c 'DEGRADED, taking it anyway' "$ROOT/err")" "1"
check "the incomplete marker is cleared" "$([ -f "$DATA.updating" ] || echo cleared)" "cleared"
rm -f "$CHECK_DEGRADED"

# A BROKEN release during the same recovery is still refused — but it must SAY the unit is down,
# not "keeping the current one", which is false when the current one is a mixed generation.
publish_std v-recover-3 "L-R3" "V-R3"
run
: > "$MOVE_BROKEN"
publish_std v-recover-4 "L-R4" "V-R4"
try
rm -f "$MOVE_BROKEN"
: > "$CHECK_BROKEN"
try
check "a broken set is still refused while recovering" "$([ "$RC" != 0 ] && echo refused)" "refused"
check "and warns that the unit is stopped, not that the old one is serving" \
  "$(grep -c 'STOPPED mid-update' "$ROOT/err")" "1"
rm -f "$CHECK_BROKEN"

# --- the release's signature ------------------------------------------------------
# Checksums in the meta only prove a download arrived as published; whoever can swap the release swaps
# them too. With the producer's key pinned, a release must carry a signature over the meta that the key
# verifies — before a single blob is fetched. Needs OpenSSL 3 (macOS ships LibreSSL, which can't do
# Ed25519 here): point DEN_OPENSSL at one, e.g. `nix build nixpkgs#openssl.bin --print-out-paths`.
OSSL="${DEN_OPENSSL:-openssl}"
SKIPPED=0
if "$OSSL" genpkey -algorithm ed25519 -out "$ROOT/sign.pem" >/dev/null 2>&1; then
  export DEN_OPENSSL="$OSSL"
  PUBKEY="$("$OSSL" pkey -in "$ROOT/sign.pem" -pubout -outform DER | tail -c 32 | base64 | tr -d '\n')"
  # Sign a published release as den-dataset would: the den.dataset.v2 payload, built here by parsing the
  # meta as JSON rather than with the script's grep, so a drift in either is caught rather than mirrored.
  sign_release() {
    awk '{sub(/}$/, ",\"taxonomyVersion\":\"t1\"}"); print}' "$REL/dataset.meta.json" > "$REL/m"
    mv "$REL/m" "$REL/dataset.meta.json"
    python3 - "$REL/dataset.meta.json" > "$ROOT/payload" <<'PY'
import json, sys
meta = json.load(open(sys.argv[1]))
lines = ["den.dataset.v2", "datasetVersion=" + meta["datasetVersion"], "taxonomyVersion=" + meta["taxonomyVersion"]]
lines += [k + "=" + meta[k] for k in sorted((k for k in meta if k.endswith("Sha256")), key=str.encode)]
sys.stdout.write("\n".join(lines))
PY
    "$OSSL" pkeyutl -sign -inkey "$ROOT/sign.pem" -rawin -in "$ROOT/payload" -out "$ROOT/sig"
    SIG="$(base64 < "$ROOT/sig" | tr -d '\n')"
    awk -v s="$SIG" '{sub(/}$/, ",\"signature\":\"ed25519:" s "\"}"); print}' \
      "$REL/dataset.meta.json" > "$REL/m"
    mv "$REL/m" "$REL/dataset.meta.json"
    remove_keyless_proofs
  }
  # Replace a published file's body and rewrite its `<stem>Sha256` in the meta to match, as someone who can
  # swap release assets but not sign would: every checksum check still passes, only the signature can tell.
  swap_blob() {
    old="$(sha256sum < "$REL/$1" | cut -d' ' -f1)"
    printf '%s' "$2" > "$REL/$1"
    sed "s/$old/$(sha256sum < "$REL/$1" | cut -d' ' -f1)/" "$REL/dataset.meta.json" > "$REL/m"
    mv "$REL/m" "$REL/dataset.meta.json"
  }

  export DATASET_SIGNING_KEY="ed25519:$PUBKEY"
  reset
  publish_std v-signed "L-S" "V-S" "S-S"
  sign_release
  try
  check "a release signed by the pinned key is accepted" "$RC" "0"
  check "and laid down" "$(cat "$DATA/labels" 2>/dev/null)" "L-S"
  check "and says it verified" "$(grep -c 'signed by the pinned key' "$ROOT/out")" "1"

  # One checksum changed after signing: the blobs and their shas agree, only the signature can tell.
  publish_std v-signed-2 "L-S2" "V-S" "S-S"
  sign_release
  swap_blob labels "L-EVIL"
  : > "$RUNTIME_LOG"
  try
  check "a meta edited after signing is refused" "$RC" "1"
  check "and says the signature failed" "$(grep -c 'does not verify' "$ROOT/err")" "1"
  check "the last-good dataset keeps serving" "$(cat "$DATA/labels" 2>/dev/null)" "L-S"
  check "nothing was stopped for it" "$(grep -c 'stop' "$RUNTIME_LOG" 2>/dev/null || true)" "0"

  # The store swapped after signing, with storeSha256 rewritten to match. v1 signed six named blob fields
  # and not this one, so this release verified under it — while the store is the whole dataset.
  publish_std v-signed-3 "L-S" "V-S" "S-S3"
  sign_release
  swap_blob store "S-EVIL"
  : > "$RUNTIME_LOG"
  try
  check "a store swapped after signing is refused" "$RC" "1"
  check "and says the signature failed" "$(grep -c 'does not verify' "$ROOT/err")" "1"
  check "the last-good store keeps serving" "$(cat "$DATA/store" 2>/dev/null)" "S-S"
  check "nothing was stopped for it" "$(grep -c 'stop' "$RUNTIME_LOG" 2>/dev/null || true)" "0"

  # A checksum no version of this script names: covered because it ends in Sha256, not because it is listed.
  publish v-signed-foo "store=S-F" "labels=L-F" "vectors=V-F" "foo=F1"
  sign_release
  try
  check "a signed release with a new fooSha256 is accepted" "$RC" "0"
  check "and lays the new file down" "$(cat "$DATA/foo" 2>/dev/null)" "F1"
  publish v-signed-foo-2 "store=S-F" "labels=L-F" "vectors=V-F" "foo=F2"
  sign_release
  swap_blob foo "F-EVIL"
  try
  check "a new fooSha256 changed after signing is refused" "$RC" "1"
  check "the last-good foo keeps serving" "$(cat "$DATA/foo" 2>/dev/null)" "F1"
  # And one added after signing: a new line in the payload, so it cannot ride along unsigned.
  publish_std v-signed-bar "L-F" "V-F" "S-F"
  sign_release
  printf 'B1' > "$REL/bar"
  awk -v s="$(sha256sum < "$REL/bar" | cut -d' ' -f1)" \
    '{sub(/}$/, ",\"barFile\":\"bar\",\"barSha256\":\"" s "\"}"); print}' "$REL/dataset.meta.json" > "$REL/m"
  mv "$REL/m" "$REL/dataset.meta.json"
  try
  check "a Sha256 key added after signing is refused" "$RC" "1"
  if [ -e "$DATA/bar" ]; then bad "the unsigned file is not laid down"; else ok "the unsigned file is not laid down"; fi

  # taxonomyVersion is part of the payload; a meta without it cannot be verified.
  publish_std v-signed-notax "L-T" "V-T" "S-T"
  sign_release
  sed 's/,"taxonomyVersion":"t1"//' "$REL/dataset.meta.json" > "$REL/m"
  mv "$REL/m" "$REL/dataset.meta.json"
  try
  check "a signed release without taxonomyVersion is refused" "$RC" "1"
  check "and says why" "$(grep -c 'lacks datasetVersion or taxonomyVersion' "$ROOT/err")" "1"

  publish_std v-unsigned "L-U" "V-U"
  remove_keyless_proofs
  try
  check "an unsigned release is refused once a key is pinned" "$RC" "1"
  check "and says why" "$(grep -c 'carries no ed25519 signature' "$ROOT/err")" "1"
  check "the last-good dataset keeps serving" "$(cat "$DATA/labels" 2>/dev/null)" "L-F"

  # A `…Sha256` inside a nested object is not a top-level checksum and not in the signed payload (den-dataset
  # #129's plotVectorTransform.directionSha256). Matching it anyway refused a correctly signed release.
  publish_std v-signed-nested "L-NS" "V-NS" "S-NS"
  awk '{sub(/}$/, ",\"plotVectorTransform\":{\"directionSha256\":\"abc\"}}"); print}' \
    "$REL/dataset.meta.json" > "$REL/m"
  mv "$REL/m" "$REL/dataset.meta.json"
  sign_release
  try
  check "a signed release with a nested Sha256 key is accepted" "$RC" "0"
  check "and laid down" "$(cat "$DATA/labels" 2>/dev/null)" "L-NS"

  export DATASET_SIGNING_KEY="ed25519:bm90LWEta2V5"
  publish_std v-badkey "L-K" "V-K"
  sign_release
  try
  check "a pinned key that isn't 32 bytes refuses the release" "$RC" "1"
  check "and names the key as the problem" "$(grep -c 'DATASET_SIGNING_KEY is not' "$ROOT/err")" "1"

  unset DATASET_SIGNING_KEY
  publish_std v-nokey "L-N" "V-N"
  remove_keyless_proofs
  try
  check "with no key pinned, an unsigned release is refused" "$RC" "1"
  check "and the last-good dataset remains" "$(cat "$DATA/labels" 2>/dev/null)" "L-NS"
else
  SKIPPED=1
  echo "SKIP - signature cases: $OSSL can't make Ed25519 keys; set DEN_OPENSSL to an OpenSSL 3" >&2
fi

# --- keyless workflow identity, entirely offline -----------------------------------------------
unset DATASET_SIGNING_KEY 2>/dev/null || true
reset
publish_std v-keyless "L-KL" "V-KL" "S-KL"
try
check "a release signed by the pinned workflow is accepted" "$RC" "0"
check "the verified workflow identity is logged" \
  "$(grep -c 'verified workflow identity https://github.com/oxyc/den-dataset/.github/workflows/daily.yml@refs/heads/main' "$ROOT/out")" "1"
manifest_sha256="$(sha256sum < "$REL/dataset.meta.json" | cut -d' ' -f1)"
check "the verifier uses the manifest-digest-addressed proof" \
  "$(tail -1 "$COSIGN_LOG")" "dataset.meta.json.sha256-$manifest_sha256.bundle"

# Migration: a publisher that predates immutable proof assets still verifies through the fixed name,
# but only when the digest-addressed object is genuinely absent.
publish_std v-keyless-migration "L-M" "V-M" "S-M"
rm -f "$(manifest_proof)"
try
check "an absent immutable proof falls back to the fixed migration bundle" "$RC" "0"
check "the migration fallback is explicit" \
  "$(grep -c 'immutable proof is absent; trying migration bundle dataset.meta.json.bundle' "$ROOT/out")" "1"
check "the fixed migration proof is the one verified" "$(tail -1 "$COSIGN_LOG")" "dataset.meta.json.bundle"

publish_std v-wrong-identity "L-W" "V-W" "S-W"
: > "$ROOT/requests.log"
printf 'wrong-identity' > "$(manifest_proof)"
try
check "a present but invalid immutable proof is refused" "$RC" "1"
check "an invalid immutable proof does not fall back to the valid fixed bundle" \
  "$(grep -c 'trying migration bundle' "$ROOT/out" || true)" "0"
check "the invalid-proof release does not replace the dataset" "$(cat "$DATA/labels" 2>/dev/null)" "L-M"
check "no declared blob is fetched before workflow verification" \
  "$(grep -Ec '^/(store|labels|vectors)$' "$ROOT/requests.log" || true)" "0"

# Even an unparsable manifest is treated as opaque bytes until its immutable proof has authenticated.
find "$REL" -mindepth 1 -delete
printf 'not-json-and-no-dataset-version' > "$REL/dataset.meta.json"
manifest_sha256="$(sha256sum < "$REL/dataset.meta.json" | cut -d' ' -f1)"
printf 'invalid' > "$REL/dataset.meta.json.sha256-$manifest_sha256.bundle"
printf 'valid:%s' "$manifest_sha256" > "$REL/dataset.meta.json.bundle"
try
check "an unauthenticated malformed manifest is refused by proof verification" "$RC" "1"
check "it is not parsed before workflow verification" "$(grep -c 'no datasetVersion' "$ROOT/err" || true)" "0"
check "its valid fixed-name proof cannot mask the invalid immutable proof" \
  "$(grep -c 'trying migration bundle' "$ROOT/out" || true)" "0"

publish_std v-keyless-unsigned "L-U" "V-U" "S-U"
remove_keyless_proofs
try
check "a release without a keyless bundle or legacy signature is refused" "$RC" "1"
check "the unsigned release does not replace the dataset" "$(cat "$DATA/labels" 2>/dev/null)" "L-M"

if [ "$SKIPPED" = 1 ]; then
  echo "$PASS passed, $FAIL failed, signature cases SKIPPED (no OpenSSL 3)"
else
  echo "$PASS passed, $FAIL failed"
fi
[ "$FAIL" -eq 0 ]
