#!/usr/bin/env bash
# Stream-host fault conformance for AetherEngine. What it covers and why: README.md next to this file.
#
#   scripts/conformance/run.sh [case ...]   run the fault cases (default: all)
#   scripts/conformance/run.sh mutants      re-grade the last run's logs with each check's forbidden
#                                           outcome injected; every mutant must be caught
#   scripts/conformance/run.sh list         print the cases
#
# Exit: 0 every case passed (or matched its recorded known bug) · 1 a case regressed · 3 infra, or
# a case whose fault never fired (couldn't observe). A 3 is never a verdict on the engine.
#
# Env: CONFORMANCE_DIR (scratch; default $TMPDIR/den-conformance), AETHER_ENGINE_PATH (engine
# checkout; default the one Xcode resolved under .build/dd), CONFORMANCE_PACE (delivery rate as a
# multiple of the fixture's bitrate; default 2).
set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
REPO=$(git -C "$HERE" rev-parse --show-toplevel)
MAIN_CHECKOUT=$(dirname "$(git -C "$REPO" rev-parse --path-format=absolute --git-common-dir)")
RESOLVED="$REPO/App/Den.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
DIR=${CONFORMANCE_DIR:-${TMPDIR:-/tmp}/den-conformance}
DIR=${DIR%/}
PACE=${CONFORMANCE_PACE:-2}
CASES="ok ratelimit first-400 drop-mid-range silence ignore-range expire-403 expire-403-redirect"

infra() { echo "conformance: INFRA: $*" >&2; exit 3; }

# ---------------------------------------------------------------------------------------------
# Cases: the fault the server injects, its parameters, and how long the probe gets.
# ---------------------------------------------------------------------------------------------
case_spec() {
    SERVER_ARGS=()
    case "$1" in
        ok)                  FAULT=ok;             PROBE_ARGS=(--until 20 --seconds 45) ;;
        ratelimit)           FAULT=ratelimit;      SERVER_ARGS=(--count 3 --retry-after 1)
                             PROBE_ARGS=(--until 20 --seconds 60) ;;
        # Two refusals, not one: the tail prefetch is issued first and would absorb a single
        # 400 on its own, leaving the data connection (the request under test) untouched.
        first-400)           FAULT=first-400;      SERVER_ARGS=(--count 2)
                             PROBE_ARGS=(--until 20 --seconds 60) ;;
        drop-mid-range)      FAULT=drop-mid-range; SERVER_ARGS=(--count 3 --at-bytes 4194304)
                             PROBE_ARGS=(--until 30 --seconds 75) ;;
        # Longer than the reader's 20 s stall threshold, so the only way back inside the freeze
        # budget is the engine reconnecting; the silent socket itself would resume too late.
        silence)             FAULT=silence;        SERVER_ARGS=(--at-bytes 4194304 --stall 45)
                             PROBE_ARGS=(--until 30 --seconds 90) ;;
        ignore-range)        FAULT=ignore-range;   PROBE_ARGS=(--until 20 --seconds 40) ;;
        expire-403)          FAULT=expire-403;     SERVER_ARGS=(--after 10)
                             PROBE_ARGS=(--until 58 --seconds 120) ;;
        expire-403-redirect) FAULT=expire-403;     SERVER_ARGS=(--after 10 --redirect)
                             PROBE_ARGS=(--until 40 --seconds 100) ;;
        *) return 1 ;;
    esac
}

# The server-log line that proves the fault actually fired. No marker, no verdict. The refusals
# must land on the data connection (`bytes=0-`), not only on the tail prefetch.
marker() {
    case "$1" in
        ratelimit)           echo 'GET bytes=0-[0-9]* -> 429' ;;
        first-400)           echo 'GET bytes=0-[0-9]* -> 400' ;;
        drop-mid-range)      echo 'dropped after' ;;
        silence)             echo 'silent for' ;;
        ignore-range)        echo 'GET bytes=[0-9]+-[0-9]* -> 200' ;;
        expire-403*)         echo '403 \[expired\]' ;;
        *)                   echo '' ;;
    esac
}

# ---------------------------------------------------------------------------------------------
# Grading. Sets VERDICT (pass | known-bug | fixed | regression | unobserved) and DETAIL from one
# case's two logs.
# ---------------------------------------------------------------------------------------------
field() { sed -n "s/.* $1=\([^ ]*\).*/\1/p" <<<"$2"; }

grade() {
    local name=$1 plog=$2 slog=$3 r status outcome kind code maxcur freeze mark
    r=$(grep '^PROBE result' "$plog" | tail -1)
    if [ -z "$r" ]; then
        status=$(sed -n 's/^PROBE exit status=//p' "$plog" | tail -1)
        if [ "${status:-0}" -ge 128 ]; then
            VERDICT=regression; DETAIL="the probe died on signal $((status - 128)) before reporting: an engine crash"
        else
            VERDICT=unobserved; DETAIL="the probe printed no result line (exit ${status:-unknown})"
        fi
        return
    fi
    outcome=$(field outcome "$r"); kind=$(field kind "$r"); code=$(field code "$r")
    if [ "$outcome" = engineInitFailed ]; then
        VERDICT=unobserved; DETAIL="AetherEngine() could not initialise on this host: $r"; return
    fi
    maxcur=$(field maxCur "$r"); freeze=$(field maxFreeze "$r")
    if [ "$outcome" = error ]; then
        DETAIL="error kind=$kind code=$code at t=$(field errorAt "$r")s (playhead reached ${maxcur}s)"
    elif [ "$outcome" = hung ]; then
        DETAIL="hung: load() never returned, no .error and no errorInfo, within the probe budget"
    else
        DETAIL="$outcome, playhead reached ${maxcur}s, longest freeze ${freeze}s"
    fi
    mark=$(marker "$name")
    if [ -n "$mark" ] && ! grep -Eq -- "$mark" "$slog"; then
        VERDICT=unobserved; DETAIL="the '$FAULT' fault never fired; $DETAIL"; return
    fi
    VERDICT=regression
    case "$name" in
        ok|first-400)
            [ "$outcome" = played ] && VERDICT=pass ;;
        ignore-range)
            # Known bug in AetherEngine 6.57.1: the from-0 200 gives the reader a size, so the source
            # is treated as seekable, every later ranged read is rejected, and load() never returns.
            # Graded against that recorded behaviour, so a change in either direction is seen.
            case "$outcome" in
                hung)   VERDICT=known-bug ;;
                played) VERDICT=fixed
                        DETAIL="$DETAIL; the known bug is gone, promote this case's expectation to 'plays'" ;;
            esac ;;
        ratelimit)
            # Recovering is right; giving up as rate-limited is acceptable; anything else,
            # sourceRefused above all (a host would hand off to a second player), is not.
            { [ "$outcome" = played ] || [ "$kind" = sourceRateLimited ]; } && VERDICT=pass ;;
        drop-mid-range)
            [ "$outcome" = played ] && [ "$freeze" -le 10 ] && VERDICT=pass ;;
        silence)
            [ "$outcome" = played ] && [ "$freeze" -le 25 ] && VERDICT=pass ;;
        expire-403)
            # Expected: the link is dead for good, so the engine says so typed, as sourceRefused
            # with the 403, and a host knows to re-resolve. Known bug in AetherEngine 6.57.1: a
            # mid-session refusal reaches the revive arm as a bare -1 and surfaces as
            # vodSourceFailed/-1 after the reader's reconnect ladder (~85 s); only rate-limit
            # refusals keep their classification. Graded against that recorded behaviour.
            if [ "$outcome" = played ]; then
                VERDICT=unobserved; DETAIL="played through without needing the expired link; $DETAIL"
            elif [ "$kind" = sourceRefused ] && [ "$code" = 403 ]; then
                VERDICT=fixed
                DETAIL="$DETAIL; the known bug is gone, promote this case's expectation to sourceRefused/403"
            elif [ "$kind" = vodSourceFailed ]; then
                VERDICT=known-bug
            fi ;;
        expire-403-redirect)
            # The resolver keeps minting working links: re-resolving must bring playback back.
            [ "$outcome" = played ] && VERDICT=pass ;;
    esac
}

# The outcome each check forbids, injected into its own recorded result line.
mutant() {
    case "$1" in
        ok|ignore-range)     echo 's/outcome=[^ ]+/outcome=stalled/' ;;
        ratelimit)           echo 's/outcome=[^ ]+ kind=[^ ]+ code=[^ ]+/outcome=error kind=sourceRefused code=429/' ;;
        first-400)           echo 's/outcome=[^ ]+ kind=[^ ]+ code=[^ ]+/outcome=error kind=sourceRefused code=400/' ;;
        drop-mid-range|silence) echo 's/maxFreeze=[-0-9]+/maxFreeze=60/' ;;
        expire-403)          echo 's/outcome=[^ ]+ kind=[^ ]+ code=[^ ]+/outcome=stalled kind=none code=none/' ;;
        expire-403-redirect) echo 's/outcome=[^ ]+ kind=[^ ]+ code=[^ ]+/outcome=error kind=sourceRefused code=403/' ;;
    esac
}

# ---------------------------------------------------------------------------------------------
# Setup: toolchain, engine checkout, fixture, probe build.
# ---------------------------------------------------------------------------------------------
preflight() {
    command -v python3 >/dev/null || infra "python3 not found"
    command -v swift >/dev/null || infra "swift not found (select Xcode 26.6: sudo xcode-select -s /Applications/Xcode.app)"
    { command -v ffmpeg && command -v ffprobe; } >/dev/null \
        || infra "ffmpeg/ffprobe not found; the fixture is generated with them (brew install ffmpeg)"
    ENGINE=${AETHER_ENGINE_PATH:-}
    if [ -z "$ENGINE" ]; then
        for root in "$REPO" "$MAIN_CHECKOUT"; do
            if [ -f "$root/.build/dd/SourcePackages/checkouts/AetherEngine/Package.swift" ]; then
                ENGINE="$root/.build/dd/SourcePackages/checkouts/AetherEngine"; break
            fi
        done
    fi
    [ -n "$ENGINE" ] && [ -f "$ENGINE/Package.swift" ] \
        || infra "no AetherEngine checkout; resolve the app's packages first (make test-ui) or set AETHER_ENGINE_PATH"
    local pinned actual
    pinned=$(python3 -c 'import json, sys
pin = [p for p in json.load(open(sys.argv[1]))["pins"] if p["identity"] == "aetherengine"][0]["state"]
print(pin.get("version", "?"), pin["revision"])' "$RESOLVED" 2>/dev/null || echo "? ?")
    actual=$(git -C "$ENGINE" rev-parse HEAD 2>/dev/null || echo unknown)
    echo "engine:  $ENGINE"
    echo "         app pins AetherEngine $pinned; checkout is at $actual"
    case "$pinned" in
        *"$actual"*) ;;
        *) echo "         WARNING: the checkout is not the pinned revision, so this run grades $actual" ;;
    esac
    mkdir -p "$DIR/logs"
}

fixture() {
    FIXTURE="$DIR/fixture.mkv"
    if [ ! -s "$FIXTURE" ]; then
        echo "fixture: generating 60 s H.264 720p24 + AAC Matroska ..."
        ffmpeg -hide_banner -loglevel error -y \
            -f lavfi -i testsrc2=size=1280x720:rate=24 -f lavfi -i sine=frequency=440:sample_rate=48000 \
            -t 60 -c:v libx264 -preset veryfast -b:v 3M -g 48 -pix_fmt yuv420p -c:a aac -b:a 128k \
            "$DIR/fixture.tmp.mkv" || infra "ffmpeg could not generate the fixture"
        mv "$DIR/fixture.tmp.mkv" "$FIXTURE"
    fi
    local size duration
    # Python, not stat: BSD and GNU (nix) stat disagree on the flag.
    size=$(python3 -c 'import os, sys; print(os.path.getsize(sys.argv[1]))' "$FIXTURE")
    duration=$(ffprobe -v error -show_entries format=duration -of csv=p=0 "$FIXTURE")
    # Paced, not unpaced: from loopback the engine would otherwise have the whole file in well
    # under a second, and no fault after the first second could ever meet a reader that needs it.
    RATE=$(python3 -c "print(int($size / $duration * $PACE))")
    echo "fixture: $FIXTURE ($size B, ${duration}s), served at ${PACE}x its bitrate = $RATE B/s"
}

build_probe() {
    PROBE="$DIR/probe-build/debug/conformance-probe"
    echo "build:   conformance-probe against that checkout (first build ~5 min) ..."
    if ! AETHER_ENGINE_PATH="$ENGINE" swift build --package-path "$HERE/probe" \
            --scratch-path "$DIR/probe-build" -c debug >"$DIR/logs/build.log" 2>&1; then
        tail -30 "$DIR/logs/build.log" >&2
        infra "conformance-probe did not build (full log: $DIR/logs/build.log)"
    fi
}

run_case() {
    local name=$1 pf="$DIR/logs/$1.port" spid
    rm -f "$pf"
    python3 "$HERE/range-server.py" --file "$FIXTURE" --portfile "$pf" --fault "$FAULT" --rate "$RATE" \
        ${SERVER_ARGS[@]+"${SERVER_ARGS[@]}"} 2>"$DIR/logs/$name.server.log" &
    spid=$!
    for _ in $(seq 50); do [ -s "$pf" ] && break; sleep 0.1; done
    if [ ! -s "$pf" ]; then
        kill "$spid" 2>/dev/null
        infra "range-server did not start for $name (see $DIR/logs/$name.server.log)"
    fi
    "$PROBE" "${PROBE_ARGS[@]}" "http://127.0.0.1:$(cat "$pf")/fixture.mkv" >"$DIR/logs/$name.probe.log" 2>&1
    # Recorded so a probe that dies on a signal (an engine crash) grades as a regression.
    echo "PROBE exit status=$?" >>"$DIR/logs/$name.probe.log"
    kill "$spid" 2>/dev/null
    wait "$spid" 2>/dev/null
}

# ---------------------------------------------------------------------------------------------
# Modes
# ---------------------------------------------------------------------------------------------
run_mutants() {
    local name mut killed=0 survived=0 tmp="$DIR/logs/mutant"
    for name in $CASES; do
        [ -s "$DIR/logs/$name.probe.log" ] || infra "no recorded log for $name; run the cases first"
        case_spec "$name"
        mut=$(mutant "$name")
        sed -E "/^PROBE result/ $mut" "$DIR/logs/$name.probe.log" >"$tmp.probe.log"
        grade "$name" "$tmp.probe.log" "$DIR/logs/$name.server.log"
        if [ "$VERDICT" = regression ]; then killed=$((killed + 1)); echo "killed    $name: $mut"
        else survived=$((survived + 1)); echo "SURVIVED  $name: $mut -> $VERDICT ($DETAIL)"; fi
        [ -n "$(marker "$name")" ] || continue
        grep -Ev -- "$(marker "$name")" "$DIR/logs/$name.server.log" >"$tmp.server.log"
        grade "$name" "$DIR/logs/$name.probe.log" "$tmp.server.log"
        if [ "$VERDICT" = unobserved ]; then killed=$((killed + 1)); echo "killed    $name: fault marker removed"
        else survived=$((survived + 1)); echo "SURVIVED  $name: fault marker removed -> $VERDICT"; fi
    done
    # An engine crash: no result line, and the probe killed by SIGSEGV.
    { grep -v '^PROBE result' "$DIR/logs/ok.probe.log"; echo "PROBE exit status=139"; } >"$tmp.probe.log"
    grade ok "$tmp.probe.log" "$DIR/logs/ok.server.log"
    if [ "$VERDICT" = regression ]; then killed=$((killed + 1)); echo "killed    probe crash (exit 139)"
    else survived=$((survived + 1)); echo "SURVIVED  probe crash (exit 139) -> $VERDICT"; fi
    rm -f "$tmp.probe.log" "$tmp.server.log"
    echo "mutants: $killed killed, $survived survived"
    [ "$survived" -eq 0 ]
}

case "${1:-all}" in
    list) for name in $CASES; do echo "$name"; done; exit 0 ;;
    mutants) run_mutants; exit $? ;;
    all) set -- $CASES ;;
esac
for name in "$@"; do case_spec "$name" || infra "unknown case '$name' (see: run.sh list)"; done

trap 'kill $(jobs -p) 2>/dev/null' EXIT
preflight
fixture
build_probe

regressed=0; unobserved=0
summary="$DIR/last-run.txt"
printf '%-20s %-11s %s\n' CASE VERDICT OBSERVED >"$summary"
for name in "$@"; do
    case_spec "$name"
    echo "case:    $name ..."
    run_case "$name"
    grade "$name" "$DIR/logs/$name.probe.log" "$DIR/logs/$name.server.log"
    printf '%-20s %-11s %s\n' "$name" "$VERDICT" "$DETAIL" | tee -a "$summary"
    case "$VERDICT" in
        regression) regressed=1 ;;
        unobserved) unobserved=1 ;;
    esac
done
echo
cat "$summary"
echo "logs:    $DIR/logs/<case>.probe.log and <case>.server.log"
[ "$regressed" -eq 1 ] && exit 1
[ "$unobserved" -eq 1 ] && exit 3
exit 0
