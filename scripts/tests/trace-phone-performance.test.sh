#!/usr/bin/env bash
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
SCRIPT=$ROOT/scripts/trace-phone-performance.sh
TMP=$(mktemp -d)
trap 'status=$?; if [ "${DEN_TRACE_TEST_KEEP_TMP:-0}" = 1 ]; then echo "fixtures kept at $TMP" >&2; else rm -rf "$TMP"; fi; exit "$status"' EXIT
PASS=0
FAIL=0

ok() { PASS=$((PASS + 1)); echo "ok - $1"; }
bad() { FAIL=$((FAIL + 1)); echo "not ok - $1"; }
check() { local name=$1; shift; if "$@"; then ok "$name"; else bad "$name"; fi; }

mkdir -p "$TMP/bin"
cat >"$TMP/bin/xcrun" <<'EOF'
#!/bin/sh
{
	printf 'CALL'
	for argument in "$@"; do printf '\t%s' "$argument"; done
	printf '\n'
} >>"$DEN_TRACE_TEST_CALLS"

[ "$1" = xctrace ] || exit 98
case "$2" in
	list)
		[ "$3" = devices ] || exit 97
		[ "${DEN_TRACE_TEST_LIST_FAIL:-0}" = 0 ] || exit 71
		cat "$DEN_TRACE_TEST_DEVICES"
		;;
	record)
		[ "${DEN_TRACE_TEST_RECORD_FAIL:-0}" = 0 ] || exit 72
		shift 2
		while [ "$#" -gt 0 ]; do
			if [ "$1" = --output ]; then
				mkdir -p "$2"
				break
			fi
			shift
		done
		;;
	export)
		[ "${DEN_TRACE_TEST_EXPORT_FAIL:-0}" = 0 ] || exit 73
		shift 2
		output=
		while [ "$#" -gt 0 ]; do
			case "$1" in
				--output) output=$2; shift 2 ;;
				*) shift ;;
			esac
		done
		: >"$output"
		[ "${DEN_TRACE_TEST_EMPTY_TOC:-0}" = 0 ] || exit 0
		printf '<trace-toc/>\n' >"$output"
		;;
	*) exit 96 ;;
esac
EOF
chmod +x "$TMP/bin/xcrun"

new_case() {
	CASE_DIR=$TMP/case-$1
	mkdir -p "$CASE_DIR"
	export DEN_TRACE_TEST_CALLS=$CASE_DIR/calls
	export DEN_TRACE_TEST_DEVICES=$CASE_DIR/devices
	export DEN_TRACE_TEST_LIST_FAIL=0
	export DEN_TRACE_TEST_RECORD_FAIL=0
	export DEN_TRACE_TEST_EXPORT_FAIL=0
	export DEN_TRACE_TEST_EMPTY_TOC=0
	: >"$DEN_TRACE_TEST_CALLS"
}

run_trace() {
	PATH="$TMP/bin:$PATH" "$SCRIPT" "$@"
}

advertise_online() {
	printf '== Devices ==\n%s (27.2) (%s)\n' "$1" "$2" >"$DEN_TRACE_TEST_DEVICES"
}

new_case mapped-name
cat >"$DEN_TRACE_TEST_DEVICES" <<'EOF'
== Devices ==
Family iPhone (Lab) (27.2) (PHONE-1)

== Devices Offline ==
Spare phone (27.1) (PHONE-2)

== Simulators ==
Test simulator (27.2) (SIM-1)
EOF
DEN_PHONE_UDID=PHONE-1 DEN_PHONE_VALIDATE_LAUNCH=1 \
	run_trace validate "$CASE_DIR/out" >"$CASE_DIR/stdout" 2>"$CASE_DIR/stderr"
check "UDID maps to the advertised name without losing name parentheses" grep -q $'\t--device\tFamily iPhone (Lab)\t' "$DEN_TRACE_TEST_CALLS"
check "validate preserves attach-by-name semantics" grep -q $'\t--attach\tDen$' "$DEN_TRACE_TEST_CALLS"
check "legacy validate-launch environment cannot launch" sh -c "! grep -q $'\\t--launch\\t' '$DEN_TRACE_TEST_CALLS'"
check "validate remains bounded to five seconds" grep -q $'\t--time-limit\t5s\t' "$DEN_TRACE_TEST_CALLS"
check "successful export publishes exact TRACE_VALID" grep -Fx "TRACE_VALID=$CASE_DIR/out/phone-performance-time-profiler.trace" "$CASE_DIR/stdout"
check "successful export publishes exact TRACE_TOC" grep -Fx "TRACE_TOC=$CASE_DIR/out/phone-performance-time-profiler-toc.xml" "$CASE_DIR/stdout"
check "successful export publishes a nonempty TOC" test -s "$CASE_DIR/out/phone-performance-time-profiler-toc.xml"
check "successful export removes the incomplete marker" test ! -e "$CASE_DIR/out/.time-profiler.incomplete"
check "default preset keeps Time Profiler instruments" grep -q $'\t--template\tTime Profiler\t--instrument\tHitches\t--instrument\tCore Animation FPS\t--instrument\tos_signpost\t' "$DEN_TRACE_TEST_CALLS"

new_case offline-udid
cat >"$DEN_TRACE_TEST_DEVICES" <<'EOF'
== Devices ==
Online phone (27.2) (PHONE-2)

== Devices Offline ==
Family iPad (Lab) (27.2) (IPAD-1)
EOF
if DEN_PHONE_UDID=IPAD-1 run_trace validate "$CASE_DIR/out" >"$CASE_DIR/stdout" 2>"$CASE_DIR/stderr"; then
	bad "offline UDID fails closed"
else
	ok "offline UDID fails closed"
fi
check "offline UDID has a clear diagnostic" grep -q 'phone UDID is offline in xctrace.*IPAD-1' "$CASE_DIR/stderr"
check "offline UDID never starts xctrace recording" sh -c "! grep -q $'\\trecord\\t' '$DEN_TRACE_TEST_CALLS'"
check "offline UDID leaves no output artifacts" test ! -e "$CASE_DIR/out"

new_case offline-explicit-name
cat >"$DEN_TRACE_TEST_DEVICES" <<'EOF'
== Devices Offline ==
Family iPad (Lab) (27.2) (IPAD-1)
EOF
if DEN_PHONE_XCTRACE_DEVICE='Family iPad (Lab)' run_trace validate "$CASE_DIR/out" >"$CASE_DIR/stdout" 2>"$CASE_DIR/stderr"; then
	bad "offline explicit name fails closed"
else
	ok "offline explicit name fails closed"
fi
check "offline explicit name has a clear diagnostic" grep -Fq 'xctrace device name is offline in xctrace; unlock and wake the device' "$CASE_DIR/stderr"
check "offline explicit name never starts xctrace recording" sh -c "! grep -q $'\\trecord\\t' '$DEN_TRACE_TEST_CALLS'"
check "offline explicit name leaves no output artifacts" test ! -e "$CASE_DIR/out"

new_case ambiguous-explicit-name
cat >"$DEN_TRACE_TEST_DEVICES" <<'EOF'
== Devices ==
Shared iPad (Lab) (27.2) (IPAD-1)
== Devices Offline ==
Shared iPad (Lab) (27.1) (IPAD-2)
EOF
if DEN_PHONE_XCTRACE_DEVICE='Shared iPad (Lab)' run_trace validate "$CASE_DIR/out" >"$CASE_DIR/stdout" 2>"$CASE_DIR/stderr"; then
	bad "explicit name shared by online and offline devices fails closed"
else
	ok "explicit name shared by online and offline devices fails closed"
fi
check "cross-state explicit-name ambiguity is reported" grep -q 'xctrace device name has an ambiguous xctrace mapping' "$CASE_DIR/stderr"
check "ambiguous explicit name never starts xctrace recording" sh -c "! grep -q $'\\trecord\\t' '$DEN_TRACE_TEST_CALLS'"

new_case explicit-override
advertise_online 'Chosen iPhone' PHONE-1
DEN_PHONE_XCTRACE_DEVICE='Chosen iPhone' DEN_PHONE_PROCESS_NAME='Den Preview' \
	run_trace record 17 "$CASE_DIR/out" >"$CASE_DIR/stdout" 2>"$CASE_DIR/stderr"
check "explicit xctrace selector is verified against the live listing" grep -q $'\tlist\tdevices$' "$DEN_TRACE_TEST_CALLS"
check "explicit selector reaches xctrace unchanged" grep -q $'\t--device\tChosen iPhone\t' "$DEN_TRACE_TEST_CALLS"
check "record keeps the configured attach target" grep -q $'\t--attach\tDen Preview$' "$DEN_TRACE_TEST_CALLS"
check "record keeps its requested bound" grep -q $'\t--time-limit\t17s\t' "$DEN_TRACE_TEST_CALLS"
check "record does not silently launch" sh -c "! grep -q $'\\t--launch\\t' '$DEN_TRACE_TEST_CALLS'"

for invalid_duration in 4 601 noninteger; do
	new_case "duration-$invalid_duration"
	cat >"$DEN_TRACE_TEST_DEVICES" <<'EOF'
== Devices ==
Test phone (27.2) (PHONE-1)
EOF
	if DEN_PHONE_UDID=PHONE-1 run_trace record "$invalid_duration" "$CASE_DIR/out" >"$CASE_DIR/stdout" 2>"$CASE_DIR/stderr"; then
		bad "duration $invalid_duration fails closed"
	else
		ok "duration $invalid_duration fails closed"
	fi
	check "duration $invalid_duration fails before device listing" test ! -s "$DEN_TRACE_TEST_CALLS"
	check "duration $invalid_duration leaves no output artifacts" test ! -e "$CASE_DIR/out"
done

for valid_duration in 5 600; do
	new_case "duration-$valid_duration"
	advertise_online 'Chosen iPhone' PHONE-1
	DEN_PHONE_XCTRACE_DEVICE='Chosen iPhone' \
		run_trace record "$valid_duration" "$CASE_DIR/out" >"$CASE_DIR/stdout" 2>"$CASE_DIR/stderr"
	check "duration $valid_duration is accepted" grep -q $'\t--time-limit\t'"${valid_duration}"$'s\t' "$DEN_TRACE_TEST_CALLS"
	check "duration $valid_duration publishes a valid trace" grep -Fx "TRACE_VALID=$CASE_DIR/out/phone-performance-time-profiler.trace" "$CASE_DIR/stdout"
done

new_case activity-monitor
advertise_online 'Chosen iPhone' PHONE-1
DEN_PHONE_XCTRACE_DEVICE='Chosen iPhone' \
	run_trace validate "$CASE_DIR/out" activity-monitor >"$CASE_DIR/stdout" 2>"$CASE_DIR/stderr"
check "Activity Monitor is a fixed whitelisted template" grep -q $'\t--template\tActivity Monitor\t--device\t' "$DEN_TRACE_TEST_CALLS"
check "Activity Monitor validation remains attach-only" grep -q $'\t--attach\tDen$' "$DEN_TRACE_TEST_CALLS"
check "Activity Monitor uses preset-qualified paths" test -s "$CASE_DIR/out/phone-performance-activity-monitor-toc.xml"
check "Activity Monitor removes only its incomplete marker" test ! -e "$CASE_DIR/out/.activity-monitor.incomplete"
check "Activity Monitor publishes exact TRACE_VALID" grep -Fx "TRACE_VALID=$CASE_DIR/out/phone-performance-activity-monitor.trace" "$CASE_DIR/stdout"
check "Activity Monitor publishes exact TRACE_TOC" grep -Fx "TRACE_TOC=$CASE_DIR/out/phone-performance-activity-monitor-toc.xml" "$CASE_DIR/stdout"

new_case power-profiler
advertise_online 'Chosen iPhone' PHONE-1
DEN_PHONE_XCTRACE_DEVICE='Chosen iPhone' \
	run_trace record 23 "$CASE_DIR/out" power-profiler >"$CASE_DIR/stdout" 2>"$CASE_DIR/stderr"
check "Power Profiler is a fixed whitelisted template" grep -q $'\t--template\tPower Profiler\t--device\t' "$DEN_TRACE_TEST_CALLS"
check "Power Profiler recording remains attach-only" grep -q $'\t--attach\tDen$' "$DEN_TRACE_TEST_CALLS"
check "Power Profiler uses preset-qualified paths" test -s "$CASE_DIR/out/phone-performance-power-profiler-toc.xml"
check "Power Profiler keeps its requested bound" grep -q $'\t--time-limit\t23s\t' "$DEN_TRACE_TEST_CALLS"
check "Power Profiler publishes exact TRACE_VALID" grep -Fx "TRACE_VALID=$CASE_DIR/out/phone-performance-power-profiler.trace" "$CASE_DIR/stdout"
check "Power Profiler publishes exact TRACE_TOC" grep -Fx "TRACE_TOC=$CASE_DIR/out/phone-performance-power-profiler-toc.xml" "$CASE_DIR/stdout"

new_case preset-coexistence
advertise_online 'Chosen iPhone' PHONE-1
DEN_PHONE_XCTRACE_DEVICE='Chosen iPhone' \
	run_trace record 11 "$CASE_DIR/out" activity-monitor >"$CASE_DIR/activity-stdout" 2>"$CASE_DIR/activity-stderr"
DEN_PHONE_XCTRACE_DEVICE='Chosen iPhone' \
	run_trace record 11 "$CASE_DIR/out" power-profiler >"$CASE_DIR/power-stdout" 2>"$CASE_DIR/power-stderr"
check "different presets coexist in one output directory" sh -c "test -e '$CASE_DIR/out/phone-performance-activity-monitor.trace' && test -s '$CASE_DIR/out/phone-performance-activity-monitor-toc.xml' && test -e '$CASE_DIR/out/phone-performance-power-profiler.trace' && test -s '$CASE_DIR/out/phone-performance-power-profiler-toc.xml'"
check "coexisting Activity Monitor publishes exact paths" sh -c "grep -Fx 'TRACE_VALID=$CASE_DIR/out/phone-performance-activity-monitor.trace' '$CASE_DIR/activity-stdout' && grep -Fx 'TRACE_TOC=$CASE_DIR/out/phone-performance-activity-monitor-toc.xml' '$CASE_DIR/activity-stdout'"
check "coexisting Power Profiler publishes exact paths" sh -c "grep -Fx 'TRACE_VALID=$CASE_DIR/out/phone-performance-power-profiler.trace' '$CASE_DIR/power-stdout' && grep -Fx 'TRACE_TOC=$CASE_DIR/out/phone-performance-power-profiler-toc.xml' '$CASE_DIR/power-stdout'"
if DEN_PHONE_XCTRACE_DEVICE='Chosen iPhone' run_trace record 11 "$CASE_DIR/out" activity-monitor >"$CASE_DIR/retry-stdout" 2>"$CASE_DIR/retry-stderr"; then
	bad "same preset refuses to overwrite"
else
	ok "same preset refuses to overwrite"
fi
check "same-preset overwrite refusal starts no third recording" awk -F '\t' '$3 == "record" { count += 1 } END { exit count != 2 }' "$DEN_TRACE_TEST_CALLS"
check "same-preset overwrite refusal publishes no TRACE_VALID" sh -c "! grep -q '^TRACE_VALID=' '$CASE_DIR/retry-stdout'"

new_case rejected-preset
: >"$DEN_TRACE_TEST_DEVICES"
if DEN_PHONE_XCTRACE_DEVICE='Chosen iPhone' run_trace validate "$CASE_DIR/out" arbitrary-template >"$CASE_DIR/stdout" 2>"$CASE_DIR/stderr"; then
	bad "unknown preset fails closed"
else
	ok "unknown preset fails closed"
fi
check "unknown preset does not list devices" sh -c "! grep -q $'\\tlist\\tdevices$' '$DEN_TRACE_TEST_CALLS'"
check "unknown preset does not begin recording" sh -c "! grep -q $'\\trecord\\t' '$DEN_TRACE_TEST_CALLS'"
check "unknown preset leaves no output artifacts" test ! -e "$CASE_DIR/out"

new_case missing
cat >"$DEN_TRACE_TEST_DEVICES" <<'EOF'
== Devices ==
Another phone (27.2) (PHONE-2)
EOF
if DEN_PHONE_UDID=MISSING run_trace validate "$CASE_DIR/out" >"$CASE_DIR/stdout" 2>"$CASE_DIR/stderr"; then
	bad "missing UDID fails closed"
else
	ok "missing UDID fails closed"
fi
check "missing UDID does not begin a recording" sh -c "! grep -q $'\\trecord\\t' '$DEN_TRACE_TEST_CALLS'"
check "missing UDID leaves no preset incomplete marker" test ! -e "$CASE_DIR/out/.time-profiler.incomplete"
check "missing UDID leaves no output directory" test ! -e "$CASE_DIR/out"

new_case simulator-only
cat >"$DEN_TRACE_TEST_DEVICES" <<'EOF'
== Devices ==
Physical phone (27.2) (PHONE-1)
== Simulators ==
Simulator phone (27.2) (SIM-1)
EOF
if DEN_PHONE_UDID=SIM-1 run_trace validate "$CASE_DIR/out" >"$CASE_DIR/stdout" 2>"$CASE_DIR/stderr"; then
	bad "simulator-only UDID fails closed"
else
	ok "simulator-only UDID fails closed"
fi
check "simulator-only UDID does not begin a recording" sh -c "! grep -q $'\\trecord\\t' '$DEN_TRACE_TEST_CALLS'"

new_case ambiguous-id
cat >"$DEN_TRACE_TEST_DEVICES" <<'EOF'
== Devices ==
First phone (27.2) (PHONE-1)
== Devices Offline ==
Second phone (27.2) (PHONE-1)
EOF
if DEN_PHONE_UDID=PHONE-1 run_trace validate "$CASE_DIR/out" >"$CASE_DIR/stdout" 2>"$CASE_DIR/stderr"; then
	bad "duplicate UDID mapping fails closed"
else
	ok "duplicate UDID mapping fails closed"
fi
check "duplicate mapping reports ambiguity" grep -q 'ambiguous xctrace mapping' "$CASE_DIR/stderr"

new_case ambiguous-name
cat >"$DEN_TRACE_TEST_DEVICES" <<'EOF'
== Devices ==
Shared phone (27.2) (PHONE-1)
Shared phone (27.2) (PHONE-2)
EOF
if DEN_PHONE_UDID=PHONE-1 run_trace validate "$CASE_DIR/out" >"$CASE_DIR/stdout" 2>"$CASE_DIR/stderr"; then
	bad "non-unique advertised name fails closed"
else
	ok "non-unique advertised name fails closed"
fi
check "non-unique name requests unique physical device names" grep -q 'ensure physical device names are unique' "$CASE_DIR/stderr"

new_case failed-export
cat >"$DEN_TRACE_TEST_DEVICES" <<'EOF'
== Devices ==
Test phone (27.2) (PHONE-1)
EOF
export DEN_TRACE_TEST_EXPORT_FAIL=1
if DEN_PHONE_UDID=PHONE-1 run_trace validate "$CASE_DIR/out" >"$CASE_DIR/stdout" 2>"$CASE_DIR/stderr"; then
	bad "failed TOC export rejects the trace"
else
	ok "failed TOC export rejects the trace"
fi
check "failed export preserves the incomplete marker" test -s "$CASE_DIR/out/.time-profiler.incomplete"
check "failed export never prints TRACE_VALID" sh -c "! grep -q '^TRACE_VALID=' '$CASE_DIR/stdout'"
check "recording finalizes before export is attempted" awk -F '\t' '$3 == "record" { record=NR } $3 == "export" { export_call=NR } END { exit !(record && export_call > record) }' "$DEN_TRACE_TEST_CALLS"

new_case empty-export
cat >"$DEN_TRACE_TEST_DEVICES" <<'EOF'
== Devices ==
Test phone (27.2) (PHONE-1)
EOF
export DEN_TRACE_TEST_EMPTY_TOC=1
if DEN_PHONE_UDID=PHONE-1 run_trace validate "$CASE_DIR/out" >"$CASE_DIR/stdout" 2>"$CASE_DIR/stderr"; then
	bad "empty TOC rejects the trace"
else
	ok "empty TOC rejects the trace"
fi
check "empty TOC preserves the incomplete marker" test -s "$CASE_DIR/out/.time-profiler.incomplete"
check "empty TOC never prints TRACE_VALID" sh -c "! grep -q '^TRACE_VALID=' '$CASE_DIR/stdout'"

new_case launch-is-explicit
advertise_online 'Chosen iPhone' PHONE-1
DEN_PHONE_XCTRACE_DEVICE='Chosen iPhone' DEN_PHONE_BUNDLE_ID='example.den' \
	run_trace record-launch 9 "$CASE_DIR/out" power-profiler >"$CASE_DIR/stdout" 2>"$CASE_DIR/stderr"
check "record-launch is the only mode that launches" grep -q $'\t--launch\t--\texample.den$' "$DEN_TRACE_TEST_CALLS"
check "record-launch never also attaches" sh -c "! grep -q $'\\t--attach\\t' '$DEN_TRACE_TEST_CALLS'"
check "record-launch accepts a nondefault fourth-argument preset" grep -q $'\t--template\tPower Profiler\t--device\t' "$DEN_TRACE_TEST_CALLS"
check "nondefault record-launch publishes exact TRACE_VALID" grep -Fx "TRACE_VALID=$CASE_DIR/out/phone-performance-power-profiler.trace" "$CASE_DIR/stdout"
check "nondefault record-launch publishes exact TRACE_TOC" grep -Fx "TRACE_TOC=$CASE_DIR/out/phone-performance-power-profiler-toc.xml" "$CASE_DIR/stdout"

echo "1..$((PASS + FAIL))"
echo "# pass $PASS"
echo "# fail $FAIL"
test "$FAIL" -eq 0
