#!/usr/bin/env bash
set -euo pipefail

version=0.63.2
archive_sha256=c59a405c85f95b92ced677a500804e081596a4cae4a6a485af76065557d6ed29
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
repo_root=$(dirname "$script_dir")
cache_root=${DEN_SWIFTLINT_CACHE:-$repo_root/.build/tools/swiftlint}
install_dir=$cache_root/$version
binary=$install_dir/swiftlint

if [[ ! -x "$binary" ]]; then
  for tool in curl shasum unzip; do
    command -v "$tool" >/dev/null 2>&1 || {
      echo "error: missing prerequisite for pinned SwiftLint: $tool" >&2
      exit 1
    }
  done

  download_dir=$(mktemp -d "${TMPDIR:-/tmp}/den-swiftlint.XXXXXX")
  cleanup() { rm -rf -- "$download_dir"; }
  trap cleanup EXIT
  archive=$download_dir/portable_swiftlint.zip
  curl --fail --location --retry 3 --silent --show-error \
    "https://github.com/realm/SwiftLint/releases/download/$version/portable_swiftlint.zip" \
    --output "$archive"
  printf '%s  %s\n' "$archive_sha256" "$archive" | shasum -a 256 --check --status
  unzip -q "$archive" swiftlint -d "$download_dir"
  mkdir -p "$install_dir"
  install -m 0755 "$download_dir/swiftlint" "$binary"
fi

actual_version=$($binary version)
if [[ "$actual_version" != "$version" ]]; then
  echo "error: expected SwiftLint $version, found $actual_version at $binary" >&2
  exit 1
fi

exec "$binary" lint --strict --quiet \
  --config "$repo_root/.swiftlint.yml" \
  --baseline "$repo_root/.swiftlint-baseline.json" \
  --working-directory "$repo_root" "$@"
