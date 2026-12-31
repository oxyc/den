#!/usr/bin/env bash
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
SCRIPT=$ROOT/scripts/renew-signing.sh
TMP=$(mktemp -d)
trap 'status=$?; if [ "${DEN_RENEW_TEST_KEEP_TMP:-0}" = 1 ]; then echo "fixtures kept at $TMP" >&2; else rm -rf "$TMP"; fi; exit "$status"' EXIT
PASS=0
FAIL=0

ok() { PASS=$((PASS + 1)); echo "ok - $1"; }
bad() { FAIL=$((FAIL + 1)); echo "not ok - $1"; }
check() { local name=$1; shift; if "$@"; then ok "$name"; else bad "$name"; fi; }

mkdir -p "$TMP/bin" "$TMP/fixtures"

cat >"$TMP/bin/security" <<'EOF'
#!/bin/sh
input=
output=
while [ "$#" -gt 0 ]; do
	case "$1" in
		-i) input=$2; shift 2 ;;
		-o) output=$2; shift 2 ;;
		*) shift ;;
	esac
done
echo "$input" >>"$DEN_RENEW_TEST_SECURITY_CALLS"
cp "$input" "$output"
EOF

cat >"$TMP/bin/mv" <<'EOF'
#!/bin/sh
case "$1" in
	"$DEN_RENEW_PROFILES_DIR"/.den-renew-signing.*/aside/*)
		if [ -e "$DEN_RENEW_TEST_ACTION_STARTED" ] && [ ! -e "$DEN_RENEW_TEST_ACTION_STOPPED" ]; then
			echo restored-before-action-stopped >"$DEN_RENEW_TEST_RESTORE_RACE"
		fi
		;;
esac
if [ "${DEN_RENEW_TEST_FAIL_MOVE:-0}" -gt 0 ]; then
	case "$1" in
		"$DEN_RENEW_PROFILES_DIR"/*)
			count=0
			[ ! -e "$DEN_RENEW_TEST_MOVE_CALLS" ] || count=$(cat "$DEN_RENEW_TEST_MOVE_CALLS")
			count=$((count + 1))
			echo "$count" >"$DEN_RENEW_TEST_MOVE_CALLS"
			[ "$count" -ne "$DEN_RENEW_TEST_FAIL_MOVE" ] || exit 41
			;;
	esac
fi
exec /bin/mv "$@"
EOF

cat >"$TMP/bin/renew-test-action" <<'EOF'
#!/bin/sh
echo started >"$DEN_RENEW_TEST_ACTION_STARTED"
count=0
while [ "$count" -lt 100 ]; do
	if [ -e "$DEN_RENEW_TEST_ACTION_CANCEL" ]; then
		echo stopped >"$DEN_RENEW_TEST_ACTION_STOPPED"
		exit 0
	fi
	count=$((count + 1))
	sleep 0.02
done
# This models the Xcode-owned action outliving a killed polling osascript and writing profiles late.
cp "$DEN_RENEW_TEST_FIXTURES/base-new.mobileprovision" "$DEN_RENEW_PROFILES_DIR/late-base.mobileprovision"
cp "$DEN_RENEW_TEST_FIXTURES/extension-new.mobileprovision" "$DEN_RENEW_PROFILES_DIR/late-extension.mobileprovision"
echo completed >"$DEN_RENEW_TEST_ACTION_STOPPED"
EOF

cat >"$TMP/bin/xcodebuild" <<'EOF'
#!/bin/sh
case " $* " in *' -resolvePackageDependencies '*) echo resolve >>"$DEN_RENEW_TEST_RESOLVE_CALLS"; exit 0 ;; esac
echo settings >>"$DEN_RENEW_TEST_SETTINGS_CALLS"
cat <<SETTINGS
    DEVELOPMENT_TEAM = $DEN_RENEW_TEST_TEAM
    PRODUCT_BUNDLE_IDENTIFIER = $DEN_RENEW_TEST_BUNDLE
SETTINGS
EOF

cat >"$TMP/bin/osascript" <<'EOF'
#!/bin/sh
if [ "$1" = -e ]; then
	case "$2" in
		*'to quit'*)
			echo quit >>"$DEN_RENEW_TEST_QUIT_CALLS"
			if [ "${DEN_RENEW_TEST_QUIT_RACE:-0}" = 1 ]; then
				rm -f "$DEN_RENEW_TEST_XCODE_RUNNING_FILE"
				echo "Xcode got an error: Application isn't running. (-600)" >&2
				exit 1
			fi
			if [ ! -e "$DEN_RENEW_TEST_XCODE_RUNNING_FILE" ]; then
				echo "Xcode got an error: Application isn't running. (-600)" >&2
				exit 1
			fi
			rm -f "$DEN_RENEW_TEST_XCODE_RUNNING_FILE"
			exit 0
			;;
	esac
fi
script=$(cat)
if printf '%s\n' "$script" | grep -q 'stop doc'; then
	echo stop >>"$DEN_RENEW_TEST_STOP_CALLS"
	: >"$DEN_RENEW_TEST_ACTION_CANCEL"
	for _ in $(seq 1 200); do
		[ -e "$DEN_RENEW_TEST_ACTION_STOPPED" ] && exit 0
		sleep 0.01
	done
	exit 42
fi
echo build >>"$DEN_RENEW_TEST_BUILD_CALLS"
printf '%s\n' "$@" >"$DEN_RENEW_TEST_OSASCRIPT_ARGS"
case "$DEN_RENEW_TEST_MODE" in
	build-fail) exit 17 ;;
	missing-device) exit 18 ;;
	no-output) exit 0 ;;
	wait-signal)
		echo $$ >"$DEN_RENEW_TEST_OSASCRIPT_PID"
		renew-test-action &
		action_pid=$!
		wait "$action_pid"
		exit 17
		;;
	self-interrupt)
		renew-test-action &
		action_pid=$!
		for _ in $(seq 1 100); do [ -e "$DEN_RENEW_TEST_ACTION_STARTED" ] && break; sleep 0.01; done
		kill -INT "$PPID"
		wait "$action_pid"
		exit 17
		;;
	tv-success)
		cp "$DEN_RENEW_TEST_FIXTURES/tv-new.mobileprovision" "$DEN_RENEW_PROFILES_DIR/tv-new.mobileprovision"
		;;
	base-only)
		cp "$DEN_RENEW_TEST_FIXTURES/base-new.mobileprovision" "$DEN_RENEW_PROFILES_DIR/base-new.mobileprovision"
		;;
	invalid-team)
		cp "$DEN_RENEW_TEST_FIXTURES/base-new.mobileprovision" "$DEN_RENEW_PROFILES_DIR/base.mobileprovision"
		cp "$DEN_RENEW_TEST_FIXTURES/extension-invalid-team.mobileprovision" "$DEN_RENEW_PROFILES_DIR/extension.mobileprovision"
		;;
	override)
		cp "$DEN_RENEW_TEST_FIXTURES/override-base-new.mobileprovision" "$DEN_RENEW_PROFILES_DIR/override-base-new.mobileprovision"
		cp "$DEN_RENEW_TEST_FIXTURES/override-extension-new.mobileprovision" "$DEN_RENEW_PROFILES_DIR/override-extension-new.mobileprovision"
		;;
	success)
		cp "$DEN_RENEW_TEST_FIXTURES/base-new.mobileprovision" "$DEN_RENEW_PROFILES_DIR/base-new.mobileprovision"
		cp "$DEN_RENEW_TEST_FIXTURES/extension-new.mobileprovision" "$DEN_RENEW_PROFILES_DIR/extension-new.mobileprovision"
		;;
	*) exit 99 ;;
esac
EOF
# Reflect whether the case marked Xcode.app as running (removed when the quit stub runs).
cat >"$TMP/bin/pgrep" <<'EOF'
#!/bin/sh
[ -n "${DEN_RENEW_TEST_XCODE_RUNNING_FILE:-}" ] && [ -e "$DEN_RENEW_TEST_XCODE_RUNNING_FILE" ]
EOF
chmod +x "$TMP/bin/security" "$TMP/bin/mv" "$TMP/bin/renew-test-action" "$TMP/bin/xcodebuild" "$TMP/bin/osascript" "$TMP/bin/pgrep"

profile() {
	local path=$1 name=$2 bundle=$3 platform=$4 expiry=$5 team=${6:-TEAM123} device=${7:-TARGET1}
	cat >"$path" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>Name</key><string>$name</string>
<key>ExpirationDate</key><date>$expiry</date>
<key>TeamIdentifier</key><array><string>$team</string></array>
<key>Platform</key><array><string>$platform</string></array>
<key>ProvisionedDevices</key><array><string>$device</string></array>
<key>Entitlements</key><dict><key>application-identifier</key><string>$team.$bundle</string></dict>
</dict></plist>
EOF
}

profile "$TMP/fixtures/base-old.mobileprovision" "iOS Team Provisioning Profile: com.example.den" com.example.den iOS 2099-01-01T00:00:00Z
profile "$TMP/fixtures/extension-old.mobileprovision" "iOS Team Provisioning Profile: com.example.den.liveactivity" com.example.den.liveactivity iOS 2099-02-01T00:00:00Z
profile "$TMP/fixtures/extension-stale.mobileprovision" "iOS Team Provisioning Profile: com.example.den.liveactivity" com.example.den.liveactivity iOS 2020-01-01T00:00:00Z
profile "$TMP/fixtures/base-new.mobileprovision" "iOS Team Provisioning Profile: com.example.den" com.example.den iOS 2099-12-31T00:00:00Z
profile "$TMP/fixtures/extension-new.mobileprovision" "iOS Team Provisioning Profile: com.example.den.liveactivity" com.example.den.liveactivity iOS 2099-06-01T00:00:00Z
profile "$TMP/fixtures/extension-invalid-team.mobileprovision" "iOS Team Provisioning Profile: com.example.den.liveactivity" com.example.den.liveactivity iOS 2099-06-01T00:00:00Z WRONGTEAM
profile "$TMP/fixtures/base-other-team.mobileprovision" "iOS Team Provisioning Profile: com.example.den" com.example.den iOS 2099-04-01T00:00:00Z OTHERTEAM
profile "$TMP/fixtures/base-other-device.mobileprovision" "iOS Team Provisioning Profile: com.example.den" com.example.den iOS 2099-04-01T00:00:00Z TEAM123 TARGET2
profile "$TMP/fixtures/extension-other-device.mobileprovision" "iOS Team Provisioning Profile: com.example.den.liveactivity" com.example.den.liveactivity iOS 2099-04-01T00:00:00Z TEAM123 TARGET2
profile "$TMP/fixtures/tv-old.mobileprovision" "tvOS Team Provisioning Profile: com.example.den" com.example.den tvOS 2099-03-01T00:00:00Z
profile "$TMP/fixtures/tv-new.mobileprovision" "tvOS Team Provisioning Profile: com.example.den" com.example.den tvOS 2099-09-01T00:00:00Z
profile "$TMP/fixtures/override-base-old.mobileprovision" "iOS Team Provisioning Profile: dev.example.den" dev.example.den iOS 2099-01-01T00:00:00Z OVERRIDE1
profile "$TMP/fixtures/override-extension-old.mobileprovision" "iOS Team Provisioning Profile: dev.example.den.liveactivity" dev.example.den.liveactivity iOS 2099-02-01T00:00:00Z OVERRIDE1
profile "$TMP/fixtures/override-base-new.mobileprovision" "iOS Team Provisioning Profile: dev.example.den" dev.example.den iOS 2099-11-01T00:00:00Z OVERRIDE1
profile "$TMP/fixtures/override-extension-new.mobileprovision" "iOS Team Provisioning Profile: dev.example.den.liveactivity" dev.example.den.liveactivity iOS 2099-10-01T00:00:00Z OVERRIDE1
cat >"$TMP/fixtures/malformed.mobileprovision" <<'EOF'
<plist><dict><key>Name</key><string>truncated
EOF

new_case() {
	local name=$1
	CASE_DIR=$TMP/case-$name
	PROFILES=$CASE_DIR/profiles
	mkdir -p "$PROFILES"
	export DEN_RENEW_PROFILES_DIR=$PROFILES
	export DEN_RENEW_PROJECT=$CASE_DIR/Den.xcodeproj
	export DEN_RENEW_TEST_FIXTURES=$TMP/fixtures
	export DEN_RENEW_TEST_BUILD_CALLS=$CASE_DIR/build-calls
	export DEN_RENEW_TEST_QUIT_CALLS=$CASE_DIR/quit-calls
	export DEN_RENEW_TEST_SECURITY_CALLS=$CASE_DIR/security-calls
	export DEN_RENEW_TEST_SETTINGS_CALLS=$CASE_DIR/settings-calls
	export DEN_RENEW_TEST_RESOLVE_CALLS=$CASE_DIR/resolve-calls
	export DEN_RENEW_TEST_MOVE_CALLS=$CASE_DIR/move-calls
	export DEN_RENEW_TEST_OSASCRIPT_PID=$CASE_DIR/osascript-pid
	export DEN_RENEW_TEST_OSASCRIPT_ARGS=$CASE_DIR/osascript-args
	export DEN_RENEW_TEST_STOP_CALLS=$CASE_DIR/stop-calls
	export DEN_RENEW_TEST_ACTION_STARTED=$CASE_DIR/action-started
	export DEN_RENEW_TEST_ACTION_CANCEL=$CASE_DIR/action-cancel
	export DEN_RENEW_TEST_ACTION_STOPPED=$CASE_DIR/action-stopped
	export DEN_RENEW_TEST_RESTORE_RACE=$CASE_DIR/restore-race
	export DEN_RENEW_TEST_XCODE_RUNNING_FILE=$CASE_DIR/xcode-running
	export DEN_RENEW_TEST_QUIT_RACE=0
	export DEN_RENEW_TEST_MODE=success
	export DEN_RENEW_TEST_FAIL_MOVE=0
	export DEN_RENEW_TEST_BUNDLE=com.example.den
	export DEN_RENEW_TEST_TEAM=TEAM123
	export DEN_RENEW_DEVICE_ID=
	: >"$DEN_RENEW_TEST_BUILD_CALLS"
	: >"$DEN_RENEW_TEST_QUIT_CALLS"
	: >"$DEN_RENEW_TEST_SECURITY_CALLS"
	: >"$DEN_RENEW_TEST_SETTINGS_CALLS"
	: >"$DEN_RENEW_TEST_RESOLVE_CALLS"
	: >"$DEN_RENEW_TEST_STOP_CALLS"
	: >"$DEN_RENEW_TEST_OSASCRIPT_ARGS"
}

run_renew() {
	PATH="$TMP/bin:$PATH" "$SCRIPT" "$@"
}

new_case fresh-graph
cp "$TMP/fixtures/base-old.mobileprovision" "$PROFILES/base.mobileprovision"
cp "$TMP/fixtures/extension-old.mobileprovision" "$PROFILES/extension.mobileprovision"
run_renew DenMobile iphoneos if-needed >"$CASE_DIR/out" 2>"$CASE_DIR/err"
check "fresh multi-profile graph skips renewal" test ! -s "$DEN_RENEW_TEST_BUILD_CALLS"
check "fresh graph resolves no packages" test ! -s "$DEN_RENEW_TEST_RESOLVE_CALLS"
check "if-needed scans each installed graph profile once" test "$(wc -l <"$DEN_RENEW_TEST_SECURITY_CALLS" | tr -d ' ')" -eq 2

new_case malformed-profile
cp "$TMP/fixtures/base-old.mobileprovision" "$PROFILES/base.mobileprovision"
cp "$TMP/fixtures/extension-old.mobileprovision" "$PROFILES/extension.mobileprovision"
cp "$TMP/fixtures/malformed.mobileprovision" "$PROFILES/malformed.mobileprovision"
run_renew DenMobile iphoneos if-needed >"$CASE_DIR/out" 2>"$CASE_DIR/err"
check "malformed installed profile is ignored without forcing renewal" test ! -s "$DEN_RENEW_TEST_BUILD_CALLS"
check "malformed installed profile remains untouched" test -e "$PROFILES/malformed.mobileprovision"
check "malformed fixture is decoded only once in the bounded snapshot" test "$(wc -l <"$DEN_RENEW_TEST_SECURITY_CALLS" | tr -d ' ')" -eq 3

new_case stale-extension
: >"$DEN_RENEW_TEST_XCODE_RUNNING_FILE"
cp "$TMP/fixtures/base-old.mobileprovision" "$PROFILES/base.mobileprovision"
cp "$TMP/fixtures/extension-stale.mobileprovision" "$PROFILES/extension.mobileprovision"
run_renew DenMobile iphoneos if-needed >"$CASE_DIR/out" 2>"$CASE_DIR/err"
check "stale extension renews the complete graph" test "$(wc -l <"$DEN_RENEW_TEST_BUILD_CALLS" | tr -d ' ')" -eq 1
check "renewal quits a running Xcode before building" test "$(wc -l <"$DEN_RENEW_TEST_QUIT_CALLS" | tr -d ' ')" -eq 1
check "graph reports its earliest renewed expiry" grep -q 'app graph expires 2099-06-01T00:00:00Z' "$CASE_DIR/out"

new_case xcode-not-running
cp "$TMP/fixtures/base-old.mobileprovision" "$PROFILES/base.mobileprovision"
cp "$TMP/fixtures/extension-old.mobileprovision" "$PROFILES/extension.mobileprovision"
run_renew DenMobile iphoneos >"$CASE_DIR/out" 2>"$CASE_DIR/err"
check "renewal skips AppleScript quit when Xcode binary is not running" test ! -s "$DEN_RENEW_TEST_QUIT_CALLS"
check "renewal still builds when Xcode was not running" test "$(wc -l <"$DEN_RENEW_TEST_BUILD_CALLS" | tr -d ' ')" -eq 1

new_case xcode-quit-race
: >"$DEN_RENEW_TEST_XCODE_RUNNING_FILE"
export DEN_RENEW_TEST_QUIT_RACE=1
cp "$TMP/fixtures/base-old.mobileprovision" "$PROFILES/base.mobileprovision"
cp "$TMP/fixtures/extension-old.mobileprovision" "$PROFILES/extension.mobileprovision"
run_renew DenMobile iphoneos >"$CASE_DIR/out" 2>"$CASE_DIR/err"
check "renewal tolerates Xcode exiting with -600 during quit" test "$(wc -l <"$DEN_RENEW_TEST_BUILD_CALLS" | tr -d ' ')" -eq 1

new_case success
cp "$TMP/fixtures/base-old.mobileprovision" "$PROFILES/base.mobileprovision"
cp "$TMP/fixtures/extension-old.mobileprovision" "$PROFILES/extension.mobileprovision"
run_renew DenMobile iphoneos >"$CASE_DIR/out" 2>"$CASE_DIR/err"
check "successful phone renewal builds exactly once" test "$(wc -l <"$DEN_RENEW_TEST_BUILD_CALLS" | tr -d ' ')" -eq 1
check "successful phone renewal performs one pre- and one post-scan" test "$(wc -l <"$DEN_RENEW_TEST_SECURITY_CALLS" | tr -d ' ')" -eq 4
check "successful phone renewal resolves build settings exactly once" test "$(wc -l <"$DEN_RENEW_TEST_SETTINGS_CALLS" | tr -d ' ')" -eq 1
check "renewal resolves packages before Xcode builds" test "$(wc -l <"$DEN_RENEW_TEST_RESOLVE_CALLS" | tr -d ' ')" -eq 1
check "successful transaction discards old base fallback" test ! -e "$PROFILES/base.mobileprovision"
check "successful transaction discards old extension fallback" test ! -e "$PROFILES/extension.mobileprovision"

new_case requested-device
export DEN_RENEW_DEVICE_ID=TARGET1
cp "$TMP/fixtures/base-old.mobileprovision" "$PROFILES/base.mobileprovision"
cp "$TMP/fixtures/extension-old.mobileprovision" "$PROFILES/extension.mobileprovision"
run_renew DenMobile iphoneos >"$CASE_DIR/out" 2>"$CASE_DIR/err"
check "requested device is passed to the Xcode destination selector" grep -qx 'TARGET1' "$DEN_RENEW_TEST_OSASCRIPT_ARGS"

new_case wrong-device
export DEN_RENEW_DEVICE_ID=TARGET1
cp "$TMP/fixtures/base-other-device.mobileprovision" "$PROFILES/base.mobileprovision"
cp "$TMP/fixtures/extension-other-device.mobileprovision" "$PROFILES/extension.mobileprovision"
run_renew DenMobile iphoneos if-needed >"$CASE_DIR/out" 2>"$CASE_DIR/err"
check "valid profiles for another device do not skip renewal" test "$(wc -l <"$DEN_RENEW_TEST_BUILD_CALLS" | tr -d ' ')" -eq 1

new_case missing-requested-device
export DEN_RENEW_DEVICE_ID=MISSING
export DEN_RENEW_TEST_MODE=missing-device
cp "$TMP/fixtures/base-old.mobileprovision" "$PROFILES/base.mobileprovision"
cp "$TMP/fixtures/extension-old.mobileprovision" "$PROFILES/extension.mobileprovision"
base_hash=$(shasum "$PROFILES/base.mobileprovision")
extension_hash=$(shasum "$PROFILES/extension.mobileprovision")
if run_renew DenMobile iphoneos >"$CASE_DIR/out" 2>"$CASE_DIR/err"; then bad "missing requested device fails renewal"; else ok "missing requested device fails renewal"; fi
check "missing-device failure restores base fallback" test "$(shasum "$PROFILES/base.mobileprovision")" = "$base_hash"
check "missing-device failure restores extension fallback" test "$(shasum "$PROFILES/extension.mobileprovision")" = "$extension_hash"
check "production destination selector passes ordered scenario self-tests" sh -c "/usr/bin/osascript '$ROOT/scripts/renew-signing-xcode.applescript' --self-test | grep -q 'destination selector self-test passed'"

new_case unrelated-team
cp "$TMP/fixtures/base-old.mobileprovision" "$PROFILES/base.mobileprovision"
cp "$TMP/fixtures/extension-old.mobileprovision" "$PROFILES/extension.mobileprovision"
cp "$TMP/fixtures/base-other-team.mobileprovision" "$PROFILES/other-team.mobileprovision"
run_renew DenMobile iphoneos >"$CASE_DIR/out" 2>"$CASE_DIR/err"
check "renewal leaves another team's same-name profile untouched" test -e "$PROFILES/other-team.mobileprovision"

new_case tv-success
export DEN_RENEW_TEST_MODE=tv-success
cp "$TMP/fixtures/tv-old.mobileprovision" "$PROFILES/tv.mobileprovision"
run_renew Den appletvos >"$CASE_DIR/out" 2>"$CASE_DIR/err"
check "tvOS remains a base-only graph" grep -q 'tvOS Personal Team app graph expires 2099-09-01T00:00:00Z' "$CASE_DIR/out"
check "tvOS renewal builds once" test "$(wc -l <"$DEN_RENEW_TEST_BUILD_CALLS" | tr -d ' ')" -eq 1

new_case override
export DEN_RENEW_TEST_MODE=override
export DEN_RENEW_TEST_BUNDLE=dev.example.den
export DEN_RENEW_TEST_TEAM=OVERRIDE1
cp "$TMP/fixtures/override-base-old.mobileprovision" "$PROFILES/base.mobileprovision"
cp "$TMP/fixtures/override-extension-old.mobileprovision" "$PROFILES/extension.mobileprovision"
run_renew DenMobile iphoneos >"$CASE_DIR/out" 2>"$CASE_DIR/err"
check "resolved bundle override renews base and extension identities" grep -q 'app graph expires 2099-10-01T00:00:00Z' "$CASE_DIR/out"
check "bundle override still builds exactly once" test "$(wc -l <"$DEN_RENEW_TEST_BUILD_CALLS" | tr -d ' ')" -eq 1

new_case unsigned
export DEN_RENEW_TEST_TEAM=
if run_renew Den appletvos >"$CASE_DIR/out" 2>"$CASE_DIR/err"; then bad "a build with no team fails renewal"; else ok "a build with no team fails renewal"; fi
check "no team points at Signing.xcconfig" grep -q 'App/Config/Signing.xcconfig' "$CASE_DIR/err"
check "no team never builds" test ! -s "$DEN_RENEW_TEST_BUILD_CALLS"

new_case build-failure
export DEN_RENEW_TEST_MODE=build-fail
cp "$TMP/fixtures/base-old.mobileprovision" "$PROFILES/base.mobileprovision"
cp "$TMP/fixtures/extension-old.mobileprovision" "$PROFILES/extension.mobileprovision"
base_hash=$(shasum "$PROFILES/base.mobileprovision")
extension_hash=$(shasum "$PROFILES/extension.mobileprovision")
if run_renew DenMobile iphoneos >"$CASE_DIR/out" 2>"$CASE_DIR/err"; then bad "build failure fails renewal"; else ok "build failure fails renewal"; fi
check "build failure restores base fallback" test "$(shasum "$PROFILES/base.mobileprovision")" = "$base_hash"
check "build failure restores extension fallback" test "$(shasum "$PROFILES/extension.mobileprovision")" = "$extension_hash"

new_case no-output
export DEN_RENEW_TEST_MODE=no-output
cp "$TMP/fixtures/base-old.mobileprovision" "$PROFILES/base.mobileprovision"
cp "$TMP/fixtures/extension-old.mobileprovision" "$PROFILES/extension.mobileprovision"
if run_renew DenMobile iphoneos >"$CASE_DIR/out" 2>"$CASE_DIR/err"; then bad "no-output build fails verification"; else ok "no-output build fails verification"; fi
check "no-output failure restores both fallbacks" test "$(find "$PROFILES" -type f | wc -l | tr -d ' ')" -eq 2

new_case missing-extension
export DEN_RENEW_TEST_MODE=base-only
cp "$TMP/fixtures/base-old.mobileprovision" "$PROFILES/base.mobileprovision"
cp "$TMP/fixtures/extension-old.mobileprovision" "$PROFILES/extension.mobileprovision"
if run_renew DenMobile iphoneos >"$CASE_DIR/out" 2>"$CASE_DIR/err"; then bad "missing extension fails graph verification"; else ok "missing extension fails graph verification"; fi
check "partial output keeps new base and restores both fallbacks" test "$(find "$PROFILES" -type f | wc -l | tr -d ' ')" -eq 3

new_case invalid-output
export DEN_RENEW_TEST_MODE=invalid-team
cp "$TMP/fixtures/base-old.mobileprovision" "$PROFILES/base.mobileprovision"
cp "$TMP/fixtures/extension-old.mobileprovision" "$PROFILES/extension.mobileprovision"
if run_renew DenMobile iphoneos >"$CASE_DIR/out" 2>"$CASE_DIR/err"; then bad "wrong-team output fails verification"; else ok "wrong-team output fails verification"; fi
check "filename collisions preserve new output and restore fallbacks separately" test "$(find "$PROFILES" -name '*.mobileprovision' | wc -l | tr -d ' ')" -eq 4
check "colliding fallback names are discoverable" test "$(find "$PROFILES" -name 'renew-signing-fallback-*.mobileprovision' | wc -l | tr -d ' ')" -eq 2

new_case early-exit
export DEN_RENEW_TEST_FAIL_MOVE=2
cp "$TMP/fixtures/base-old.mobileprovision" "$PROFILES/base.mobileprovision"
cp "$TMP/fixtures/extension-old.mobileprovision" "$PROFILES/extension.mobileprovision"
if run_renew DenMobile iphoneos >"$CASE_DIR/out" 2>"$CASE_DIR/err"; then bad "early shell exit fails renewal"; else ok "early shell exit fails renewal"; fi
check "EXIT cleanup restores fallback moved before an early error" test -e "$PROFILES/base.mobileprovision"
check "early error leaves not-yet-moved fallback in place" test -e "$PROFILES/extension.mobileprovision"
check "early shell exit never reaches Xcode" test ! -s "$DEN_RENEW_TEST_BUILD_CALLS"

new_case term
export DEN_RENEW_TEST_MODE=wait-signal
cp "$TMP/fixtures/base-old.mobileprovision" "$PROFILES/base.mobileprovision"
cp "$TMP/fixtures/extension-old.mobileprovision" "$PROFILES/extension.mobileprovision"
PATH="$TMP/bin:$PATH" "$SCRIPT" DenMobile iphoneos >"$CASE_DIR/out" 2>"$CASE_DIR/err" &
renew_pid=$!
for _ in $(seq 1 100); do [ -s "$DEN_RENEW_TEST_OSASCRIPT_PID" ] && break; sleep 0.02; done
kill -TERM "$renew_pid" 2>/dev/null || true
if wait "$renew_pid"; then bad "TERM interrupts renewal"; else ok "TERM interrupts renewal"; fi
check "TERM stops the real Xcode scheme action exactly once" test "$(wc -l <"$DEN_RENEW_TEST_STOP_CALLS" | tr -d ' ')" -eq 1
check "TERM waits for scheme-action cancellation before restoration" test -e "$DEN_RENEW_TEST_ACTION_STOPPED"
check "TERM never restores while the asynchronous action is live" test ! -e "$DEN_RENEW_TEST_RESTORE_RACE"
check "TERM restores both fallbacks" test "$(find "$PROFILES" -type f | wc -l | tr -d ' ')" -eq 2

new_case interrupt
export DEN_RENEW_TEST_MODE=self-interrupt
cp "$TMP/fixtures/base-old.mobileprovision" "$PROFILES/base.mobileprovision"
cp "$TMP/fixtures/extension-old.mobileprovision" "$PROFILES/extension.mobileprovision"
if run_renew DenMobile iphoneos >"$CASE_DIR/out" 2>"$CASE_DIR/err"; then bad "INT interrupts renewal"; else ok "INT interrupts renewal"; fi
check "INT stops the real Xcode scheme action exactly once" test "$(wc -l <"$DEN_RENEW_TEST_STOP_CALLS" | tr -d ' ')" -eq 1
check "INT waits for scheme-action cancellation before restoration" test -e "$DEN_RENEW_TEST_ACTION_STOPPED"
check "INT never restores while the asynchronous action is live" test ! -e "$DEN_RENEW_TEST_RESTORE_RACE"
check "INT restores both fallbacks" test "$(find "$PROFILES" -type f | wc -l | tr -d ' ')" -eq 2

new_case paid-excluded
if run_renew DenMobilePaid iphoneos >"$CASE_DIR/out" 2>"$CASE_DIR/err"; then bad "paid iOS scheme is rejected"; else ok "paid iOS scheme is rejected"; fi
if run_renew DenPaid appletvos >>"$CASE_DIR/out" 2>>"$CASE_DIR/err"; then bad "paid tvOS scheme is rejected"; else ok "paid tvOS scheme is rejected"; fi
check "paid rejection never builds" test ! -s "$DEN_RENEW_TEST_BUILD_CALLS"

new_case abandoned
mkdir -p "$PROFILES/.den-renew-signing.abandoned/aside"
cp "$TMP/fixtures/base-old.mobileprovision" "$PROFILES/.den-renew-signing.abandoned/aside/1.mobileprovision"
if run_renew DenMobile iphoneos >"$CASE_DIR/out" 2>"$CASE_DIR/err"; then bad "abandoned transaction blocks a new renewal"; else ok "abandoned transaction blocks a new renewal"; fi
check "host-crash fallback location is reported" grep -q '.den-renew-signing.abandoned' "$CASE_DIR/err"
check "abandoned fallback is preserved for recovery" test -e "$PROFILES/.den-renew-signing.abandoned/aside/1.mobileprovision"
check "abandoned transaction is detected before settings/build work" test ! -s "$DEN_RENEW_TEST_SETTINGS_CALLS"

mkdir -p "$TMP/override.app"
cat >"$TMP/override.app/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>CFBundleIdentifier</key><string>dev.example.den</string></dict></plist>
EOF
check "launch helper reads the installed app's overridden identity" test "$("$ROOT/scripts/app-bundle-identifier.sh" "$TMP/override.app")" = dev.example.den
check "device launch recipes do not hard-code the default identity" sh -c "! grep -q 'device process launch.*com\\.example\\.den' '$ROOT/Makefile'"
check "the Makefile carries no device identifier" sh -c "! grep -Eq '^(TV|PHONE|IPAD)_DEVICE[[:space:]]*\\??=[[:space:]]*[0-9A-F]{8}-' '$ROOT/Makefile'"
check "the project carries no signing team" sh -c "! grep -Eq 'DEVELOPMENT_TEAM = [A-Z0-9]{10};' '$ROOT/App/Den.xcodeproj/project.pbxproj'"
check "documented TV setup contains no literal TV_TEAM value" sh -c \
	"! grep -Eo 'TV_TEAM[[:space:]]*=[[:space:]]*[A-Z0-9]{10}' '$ROOT/README.md' | grep -Ev 'TV_TEAM[[:space:]]*=[[:space:]]*X{10}$'"

printf '%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
