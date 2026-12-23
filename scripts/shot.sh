#!/usr/bin/env bash
# shot.sh — capture a tvOS-simulator screenshot an agent (or human) can open.
#
# Usage: scripts/shot.sh <name> [folder] [device]
#   scripts/shot.sh home issue-78
#   scripts/shot.sh hello scratch DenTV
#
# Writes build/screenshots/<folder>/<name>.png (defaults folder=scratch; build/ is gitignored).
# Boots the device first (idempotent) so this never silently hangs.
set -euo pipefail

NAME="${1:?usage: shot.sh <name> [folder] [device]}"
FOLDER="${2:-scratch}"
DEVICE="${3:-DenTV}"

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT_DIR="$REPO_ROOT/build/screenshots/$FOLDER"
mkdir -p "$OUT_DIR"

# Verify the device exists; give an actionable message if not.
if ! xcrun simctl list devices | grep -q "$DEVICE ("; then
  echo "error: simulator '$DEVICE' not found." >&2
  echo "  create it:  xcrun simctl create \"$DEVICE\" \\" >&2
  echo "    com.apple.CoreSimulator.SimDeviceType.Apple-TV-4K-3rd-generation-4K \\" >&2
  echo "    com.apple.CoreSimulator.SimRuntime.tvOS-26-5" >&2
  echo "  (install the runtime first: xcodebuild -downloadPlatform tvOS)" >&2
  exit 1
fi

# Boot (idempotent) and wait — never a silent hang.
xcrun simctl boot "$DEVICE" 2>/dev/null || true
xcrun simctl bootstatus "$DEVICE" -b >/dev/null

OUT="$OUT_DIR/$NAME.png"
xcrun simctl io "$DEVICE" screenshot "$OUT"
echo "wrote $OUT"
