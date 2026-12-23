#!/bin/bash
# Canonical local iOS gate. It deliberately chooses an installed iPhone by UUID instead of
# naming a model: Xcode runtime inventories differ between developer machines and releases.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

if ! command -v xcodebuild >/dev/null 2>&1 || ! command -v xcrun >/dev/null 2>&1 || ! command -v node >/dev/null 2>&1; then
  echo "test-ios: Xcode command-line tools and Node.js are required" >&2
  exit 2
fi

# Vector-backed tests need the repository's protocol specification. Make the one-command local
# gate work in a fresh clone or worktree.
if [[ ! -f spec/vectors/inbox-v1.json ]]; then
  echo "test-ios: initializing the den-spec submodule"
  git submodule update --init --recursive spec
fi

destination="${IOS_DESTINATION:-}"
if [[ -z "$destination" ]]; then
  # Prefer an already booted phone, otherwise use the first available phone on a runtime that
  # satisfies DenKit's iOS 18 package floor. CoreSimulator's device type says whether a custom-named
  # simulator is an iPhone; its display name is deliberately irrelevant.
  device_id="$(xcrun simctl list --json | node scripts/select-ios-simulator.mjs)" || true
  if [[ -z "$device_id" ]]; then
    echo "test-ios: no available iPhone simulator with iOS 18 or newer; install a compatible runtime in Xcode Settings > Components" >&2
    exit 2
  fi
  destination="platform=iOS Simulator,id=$device_id"
fi

derived_data="${IOS_DERIVED_DATA_PATH:-$ROOT/.build/dd-ios}"
result_bundle="$derived_data/verify.xcresult"
rm -rf "$result_bundle"

echo "test-ios: destination $destination"
# The product scheme has no test action. Xcode's root-package aggregate owns the generated test plan
# for DenKitTests and DenLibraryClientTests, including their vendored DenCore contract coverage.
xcodebuild test -scheme DenKit-Package \
  -destination "$destination" \
  -derivedDataPath "$derived_data" \
  -parallel-testing-enabled NO \
  -resultBundlePath "$result_bundle"

echo "✅ make test-ios: DenKit and DenCore contracts passed on iOS"
