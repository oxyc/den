#!/bin/sh
set -eu

app=${1:?usage: app-bundle-identifier.sh <app-bundle>}
identifier="$(plutil -extract CFBundleIdentifier raw "$app/Info.plist")"
if [ -z "$identifier" ]; then
	echo "No CFBundleIdentifier in $app/Info.plist" >&2
	exit 1
fi
echo "$identifier"
