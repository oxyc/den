#!/bin/sh
# Renews every Personal Team provisioning profile needed by one free app graph by building the
# scheme once in Xcode. Paid schemes deliberately stay outside this command.
# Usage: scripts/renew-signing.sh <scheme> <platform> [if-needed]   e.g. Den appletvos, DenMobile iphoneos
set -eu

scheme="$1"
platform="$2"
mode="${3:-}"
configuration="${DEN_RENEW_CONFIGURATION:-Release}"
device_id="${DEN_RENEW_DEVICE_ID:-}"
case "$scheme:$platform" in
	Den:appletvos)
		label=tvOS
		profile_platform=tvOS
		extension_suffix=
		;;
	DenMobile:iphoneos)
		label=iOS
		profile_platform=iOS
		extension_suffix=.liveactivity
		;;
	*)
		echo "unsupported Personal Team scheme/platform: $scheme $platform" >&2
		exit 2
		;;
esac

project="${DEN_RENEW_PROJECT:-$(cd "$(dirname "$0")/.." && pwd)/App/Den.xcodeproj}"
xcode_action_script="$(cd "$(dirname "$0")" && pwd)/renew-signing-xcode.applescript"
profiles="${DEN_RENEW_PROFILES_DIR:-$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles}"
mkdir -p "$profiles"
for abandoned in "$profiles"/.den-renew-signing.*; do
	[ -d "$abandoned" ] || continue
	echo "Unfinished signing renewal found at $abandoned; recover its fallbacks before renewing again." >&2
	exit 1
done

# Ask Xcode for the selected target's resolved settings so the team and bundle identifier from
# Signing.xcconfig (and any Secrets.xcconfig override) are authoritative here too. This only resolves settings; osascript
# below remains the command's single build.
source_packages="${DEN_RENEW_SOURCE_PACKAGES:-}"
set -- -project "$project" -target "$scheme" -configuration "$configuration" \
	-sdk "$platform" -showBuildSettings -disableAutomaticPackageResolution -skipPackageUpdates
if [ -n "$source_packages" ] && [ -d "$source_packages" ]; then
	set -- "$@" -clonedSourcePackagesDirPath "$source_packages"
fi
if ! build_settings="$(xcodebuild "$@")"; then
	echo "Could not resolve signing settings for $scheme." >&2
	exit 1
fi
base_bundle="$(printf '%s\n' "$build_settings" | sed -n 's/^[[:space:]]*PRODUCT_BUNDLE_IDENTIFIER = //p' | tail -n 1)"
configured_team="$(printf '%s\n' "$build_settings" | sed -n 's/^[[:space:]]*DEVELOPMENT_TEAM = //p' | tail -n 1)"
if [ -z "$base_bundle" ] || [ -z "$configured_team" ]; then
	echo "Resolved signing settings are missing PRODUCT_BUNDLE_IDENTIFIER or DEVELOPMENT_TEAM for $scheme." >&2
	echo "Set DEN_DEVELOPMENT_TEAM and DEN_BUNDLE_IDENTIFIER in App/Config/Signing.xcconfig (see Signing.example.xcconfig)." >&2
	exit 1
fi
required_bundles=$base_bundle
if [ -n "$extension_suffix" ]; then
	required_bundles="$required_bundles
$base_bundle$extension_suffix"
fi

work="$(mktemp -d "$profiles/.den-renew-signing.XXXXXX")"
transaction_open=0
build_pid=
fallbacks="$work/fallbacks"
: >"$fallbacks"

restore_fallbacks() {
	restored=0
	collision=0
	while IFS='|' read -r saved original; do
		[ -n "$saved" ] || continue
		[ -e "$saved" ] || continue
		destination="$original"
		if [ -e "$destination" ]; then
			collision=$((collision + 1))
			destination="$profiles/renew-signing-fallback-$$-$collision.mobileprovision"
			while [ -e "$destination" ]; do
				collision=$((collision + 1))
				destination="$profiles/renew-signing-fallback-$$-$collision.mobileprovision"
			done
		fi
		if mv "$saved" "$destination"; then
			restored=$((restored + 1))
		else
			echo "Could not restore fallback profile $saved; recovery directory preserved at $work" >&2
			return 1
		fi
	done <"$fallbacks"
	[ "$restored" -eq 0 ] || echo "Restored $restored previous $label profile(s)." >&2
}

cleanup() {
	status=$?
	trap - EXIT HUP INT TERM
	if [ "$transaction_open" -eq 1 ]; then
		if ! restore_fallbacks; then
			exit "$status"
		fi
	fi
	rm -rf "$work"
	exit "$status"
}
trap cleanup EXIT

stop_xcode_action() {
	osascript - "$project" <<'APPLESCRIPT'
on posixOf(f)
	return POSIX path of f
end posixOf

on run argv
	set projectPath to item 1 of argv
	with timeout of 1800 seconds
	tell application "Xcode"
		set doc to missing value
		repeat with d in workspace documents
			try
				if my posixOf(file of d) starts with projectPath then set doc to d
			end try
		end repeat
		if doc is missing value then error "Could not find the Xcode document for " & projectPath
		set outcome to last scheme action result of doc
		if outcome is missing value then error "Could not find the active Xcode scheme action for " & projectPath
		if (completed of outcome) is false then stop doc
		-- Xcode's stop command is asynchronous. Do not let the shell restore profiles until the
		-- scheme action itself acknowledges cancellation (or otherwise reaches completion).
		repeat 1800 times
			if completed of outcome then return
			delay 1
		end repeat
		error "Xcode did not finish stopping the scheme action for " & projectPath
	end tell
	end timeout
end run
APPLESCRIPT
}

on_signal() {
	code=$1
	trap '' HUP INT TERM
	if [ -n "$build_pid" ]; then
		# The build command is asynchronous inside Xcode: killing its polling osascript would leave
		# the scheme action running against profiles that cleanup is about to restore. Stop the
		# document's real action, wait for Xcode to acknowledge completion, then reap the poller.
		if ! stop_xcode_action; then
			echo "Could not stop Xcode's scheme action; waiting for it to finish before restoring profiles." >&2
		fi
		wait "$build_pid" 2>/dev/null || true
	fi
	exit "$code"
}
trap 'on_signal 129' HUP
trap 'on_signal 130' INT
trap 'on_signal 143' TERM

required_bundle_for_name() {
	profile_name=$1
	for bundle in $required_bundles; do
		if [ "$profile_name" = "$label Team Provisioning Profile: $bundle" ]; then
			echo "$bundle"
			return 0
		fi
	done
	return 1
}

extract() {
	plutil -extract "$1" raw "$2" 2>/dev/null
}

# Decode each installed profile exactly once per snapshot. The named output includes every profile
# belonging to the allowlisted graph; the valid output additionally verifies platform, team/application
# identity, and a future expiry.
scan_profiles() {
	valid_output=$1
	named_output=$2
	: >"$valid_output"
	: >"$named_output"
	for file in "$profiles"/*.mobileprovision; do
		[ -e "$file" ] || continue
		if ! security cms -D -i "$file" -o "$work/profile.plist" 2>/dev/null; then
			continue
		fi
		name="$(extract Name "$work/profile.plist")" || continue
		bundle="$(required_bundle_for_name "$name")" || continue
		expiry="$(extract ExpirationDate "$work/profile.plist")" || continue
		team="$(extract TeamIdentifier.0 "$work/profile.plist")" || continue
		application_id="$(extract Entitlements.application-identifier "$work/profile.plist")" || continue
		actual_platform="$(extract Platform.0 "$work/profile.plist")" || continue
		[ -n "$team" ] || continue
		[ "$team" = "$configured_team" ] || continue
		[ "$application_id" = "$team.$bundle" ] || continue
		[ "$actual_platform" = "$profile_platform" ] || continue
		if [ -n "$device_id" ]; then
			/usr/libexec/PlistBuddy -c 'Print :ProvisionedDevices' "$work/profile.plist" 2>/dev/null |
				awk -v device="$device_id" '{$1=$1} $0 == device { found=1 } END { exit !found }' || continue
		fi
		printf '%s\n' "$file" >>"$named_output"
		[ "$expiry" \> "$(/bin/date -u +%Y-%m-%dT%H:%M:%SZ)" ] || continue
		printf '%s|%s|%s|%s\n' "$bundle" "$expiry" "$team" "$file" >>"$valid_output"
	done
}

# Print the earliest expiry after selecting the newest valid profile for every required identity.
graph_expiry() {
	valid_input=$1
	earliest=
	graph_team=
	for bundle in $required_bundles; do
		selected="$(awk -F '|' -v bundle="$bundle" '$1 == bundle { print $2 "|" $3 }' "$valid_input" | sort | tail -n 1)"
		[ -n "$selected" ] || return 1
		newest=${selected%%|*}
		team=${selected#*|}
		if [ -z "$graph_team" ]; then
			graph_team=$team
		elif [ "$team" != "$graph_team" ]; then
			return 1
		fi
		if [ -z "$earliest" ] || [ "$newest" \< "$earliest" ]; then
			earliest=$newest
		fi
	done
	echo "$earliest"
}

before_valid="$work/before-valid"
before_named="$work/before-named"
scan_profiles "$before_valid" "$before_named"

if [ "$mode" = if-needed ]; then
	before_expiry="$(graph_expiry "$before_valid")" || before_expiry=
	if [ -n "$before_expiry" ] && [ "$before_expiry" \> "$(/bin/date -u -v+1d +%Y-%m-%dT%H:%M:%SZ)" ]; then
		exit 0
	fi
	echo "$label Personal Team app graph is missing a profile or expires within a day; renewing it through Xcode."
elif [ -n "$mode" ]; then
	echo "unknown renewal mode $mode" >&2
	exit 2
fi

# Xcode's AppleScript build starts as soon as the window loads, before Xcode has fetched the Swift
# packages; on a fresh checkout it then fails with "Missing package product". xcodebuild with no
# -derivedDataPath resolves into the same default DerivedData folder Xcode.app reads.
xcodebuild -resolvePackageDependencies -project "$project" -scheme "$scheme" >/dev/null

# A running Xcode keeps the profile list it read at launch: with the old profiles moved aside it
# still signs against their paths ("Build input file cannot be found: …mobileprovision"). Quit it so
# the build below starts from a fresh scan. Gate on the Xcode binary itself rather than AppleScript's
# `application "Xcode" is running`, which can report true when a helper like DTServiceHub is alive
# without Xcode.app and then fail `quit` with -600.
if pgrep -x Xcode >/dev/null; then
	osascript -e 'tell application "Xcode" to quit' || ! pgrep -x Xcode >/dev/null
fi
waited=0
while pgrep -x Xcode >/dev/null; do
	waited=$((waited + 1))
	if [ "$waited" -gt 60 ]; then
		echo "Xcode did not quit within 60 s (an unsaved document?); quit it and run this again." >&2
		exit 1
	fi
	sleep 1
done

mkdir "$work/aside"
transaction_open=1
index=0
while IFS= read -r file; do
	[ -n "$file" ] || continue
	index=$((index + 1))
	saved="$work/aside/$index.mobileprovision"
	printf '%s|%s\n' "$saved" "$file" >>"$fallbacks"
	mv "$file" "$saved"
done <"$before_named"

osascript "$xcode_action_script" "$project" "$scheme" "$platform" "$device_id" &
build_pid=$!
if wait "$build_pid"; then
	build_status=0
else
	build_status=$?
fi
build_pid=
if [ "$build_status" -ne 0 ]; then
	echo "Build failed; previous profile fallbacks will be restored." >&2
	exit 1
fi

after_valid="$work/after-valid"
after_named="$work/after-named"
scan_profiles "$after_valid" "$after_named"
renewed_expiry="$(graph_expiry "$after_valid")" || renewed_expiry=
if [ -z "$renewed_expiry" ]; then
	echo "Xcode built but did not make a valid profile for every $label app-graph identity; previous fallbacks will be restored." >&2
	exit 1
fi

transaction_open=0
echo "$label Personal Team app graph expires $renewed_expiry"
