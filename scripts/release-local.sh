#!/usr/bin/env bash
# Local, non-publishing release gate for Den's four source repositories.
#
# Prerequisites: clean checkouts of den-spec, den-core, den, and den-edge as siblings; Xcode with the configured
# iOS/tvOS simulators; SwiftLint; Rust/Cargo; Node/npm; and den-edge web dependencies installed with `npm ci`.
# This script never fetches, commits, tags, pushes, publishes, deploys, or regenerates/vends bindings. Refresh each
# checkout's remote refs explicitly before running it; the preflight proves HEAD contains those cached refs.
set -euo pipefail

mode=full
case "${1:-}" in
  "") ;;
  --preflight) mode=preflight ;;
  *) echo "usage: $0 [--preflight]" >&2; exit 64 ;;
esac

den_root=$(cd "$(dirname "$0")/.." && pwd)
# Derive sibling defaults from the primary checkout even when this script runs in a linked worktree.
primary_den_root=$(git -C "$den_root" worktree list --porcelain 2>/dev/null | sed -n 's/^worktree //p' | head -1)
projects_root=$(dirname "${DEN_RELEASE_DEN_ROOT:-${primary_den_root:-$den_root}}")
spec_root=${DEN_RELEASE_SPEC_ROOT:-$projects_root/den-spec}
core_root=${DEN_RELEASE_CORE_ROOT:-$projects_root/den-core}
edge_root=${DEN_RELEASE_EDGE_ROOT:-$projects_root/den-edge}
den_root=${DEN_RELEASE_DEN_ROOT:-$den_root}

die() { echo "error: $*" >&2; exit 1; }
step() { echo; echo "==> $*"; }
need() { command -v "$1" >/dev/null 2>&1 || die "missing prerequisite: $1"; }

for tool in git jq node; do need "$tool"; done
if [ "$mode" = full ]; then
  for tool in cargo curl npm shasum swift unzip xcodebuild xcrun; do need "$tool"; done
fi

for pair in "den-spec:$spec_root" "den-core:$core_root" "den:$den_root" "den-edge:$edge_root"; do
  name=${pair%%:*}; path=${pair#*:}
  [ -d "$path/.git" ] || [ -f "$path/.git" ] || die "$name is not a git checkout: $path"
  dirty=$(git -C "$path" status --porcelain=v1 --untracked-files=all)
  [ -z "$dirty" ] || { echo "$dirty" >&2; die "$name is not clean: $path"; }
  printf '%-10s %s %s\n' "$name" "$(git -C "$path" rev-parse HEAD)" \
    "$(git -C "$path" branch --show-current)"
done

step "Checking cached upstream ancestry"
echo "note: this does not fetch; refresh each checkout's remote refs explicitly before release"
for pair in "den-spec:$spec_root" "den-core:$core_root" "den:$den_root" "den-edge:$edge_root"; do
  name=${pair%%:*}; path=${pair#*:}
  upstream=$(git -C "$path" symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null || true)
  if [ -z "$upstream" ]; then
    for candidate in origin/main origin/master; do
      if git -C "$path" show-ref --verify --quiet "refs/remotes/$candidate"; then
        upstream=$candidate
        break
      fi
    done
  fi
  [ -n "$upstream" ] || die "$name has no cached origin default-branch ref; fetch it explicitly first"
  git -C "$path" merge-base --is-ancestor "$upstream" HEAD \
    || die "$name HEAD does not contain cached $upstream; update or merge it before release"
  printf '%-10s contains %s at %s\n' "$name" "$upstream" "$(git -C "$path" rev-parse --short "$upstream")"
done

step "Checking repository pins and generated bindings"
edge_spec=$(git -C "$edge_root/spec" rev-parse HEAD)
source_spec=$(git -C "$spec_root" rev-parse HEAD)
[ "$edge_spec" = "$source_spec" ] || die "den-edge/spec ($edge_spec) does not pin den-spec HEAD ($source_spec)"

native_manifest=$den_root/Vendor/DenCore/SOURCE.json
web_manifest=$edge_root/web/src/vendor/den-core/SOURCE.json
[ -f "$native_manifest" ] || die "missing native DenCore SOURCE.json"
[ -f "$web_manifest" ] || die "missing web DenCore SOURCE.json"
native_digest=$(jq -er .sourceDigest "$native_manifest")
web_digest=$(jq -er .sourceDigest "$web_manifest")
[ "$native_digest" = "$web_digest" ] || die "native/web DenCore source digests differ"

verify_manifest_section() {
  manifest=$1; section=$2; package_root=$3
  node - "$manifest" "$section" "$package_root" <<'JS'
const fs = require('node:fs');
const crypto = require('node:crypto');
const [manifestPath, section, root] = process.argv.slice(2);
const manifest = JSON.parse(fs.readFileSync(manifestPath, 'utf8'));
const entries = manifest[section];
if (!entries || Object.keys(entries).length === 0) throw new Error(`empty ${section} in ${manifestPath}`);
for (const [relative, expected] of Object.entries(entries)) {
  const file = `${root}/${relative}`;
  if (!fs.existsSync(file)) throw new Error(`missing pinned ${section} file: ${file}`);
  const actual = crypto.createHash('sha256').update(fs.readFileSync(file)).digest('hex');
  if (actual !== expected) throw new Error(`${section} hash mismatch: ${file}`);
}
JS
}
verify_manifest_section "$native_manifest" sources "$core_root"
verify_manifest_section "$web_manifest" sources "$core_root"
verify_manifest_section "$native_manifest" artifacts "$den_root/Vendor/DenCore"
verify_manifest_section "$web_manifest" artifacts "$edge_root/web/src/vendor/den-core"

for vector in merge-v2.json preferences-v1.json; do
  [ -f "$core_root/crates/den-sync/tests/fixtures/$vector" ] || continue
  cmp -s "$spec_root/vectors/$vector" "$core_root/crates/den-sync/tests/fixtures/$vector" \
    || die "den-core fixture differs from den-spec: $vector"
done
[ "$mode" = full ] || { echo "preflight passed (no tests or builds were run)"; exit 0; }

step "den-core"
(cd "$core_root" && cargo test --locked --workspace)

step "den (Swift/package/static, canonical tvOS UI/coverage, and Debug builds)"
(cd "$den_root" && make verify)

step "den (Release-configuration builds)"
(cd "$den_root" && make check-app-release check-app-paid-release check-device-release \
  check-ios-app-release check-ios-device-release)

step "DenMobile unit and deterministic UI smoke tests"
(cd "$den_root" && make check-ios-tests)

step "DenMobile deterministic iPad UI smoke tests"
(cd "$den_root" && make check-ios-ui-tests-ipad)

step "den-edge service"
(cd "$edge_root" && cargo test --locked)

step "den-edge web"
(cd "$edge_root/web" && npm ci && npm test && npm run lint && npm run build && npm run test:e2e)

step "Final cleanliness check"
for pair in "den-spec:$spec_root" "den-core:$core_root" "den:$den_root" "den-edge:$edge_root"; do
  name=${pair%%:*}; path=${pair#*:}
  dirty=$(git -C "$path" status --porcelain=v1 --untracked-files=all)
  [ -z "$dirty" ] || { echo "$dirty" >&2; die "$name changed during verification"; }
done

echo
echo "Local release gate passed. Nothing was published or deployed."
