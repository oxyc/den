#!/usr/bin/env bash
set -euo pipefail

command -v xcrun >/dev/null 2>&1 || { echo "error: missing prerequisite: xcrun" >&2; exit 1; }
command -v node >/dev/null 2>&1 || { echo "error: missing prerequisite: node" >&2; exit 1; }

family=${1:-iphone}
case "$family" in
  iphone) product_family=iPhone ;;
  ipad) product_family=iPad ;;
  *) echo "usage: $0 [iphone|ipad]" >&2; exit 64 ;;
esac

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
simulator_json=$(xcrun simctl list --json)
if ! selected=$(printf '%s' "$simulator_json" | node "$script_dir/select-ios-simulator.mjs" "$family" 0); then
  echo "error: no available $product_family simulator; install one or set the matching release destination" >&2
  exit 1
fi
printf 'platform=iOS Simulator,id=%s\n' "$selected"
