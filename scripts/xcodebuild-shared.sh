#!/bin/bash
# xcodebuild-shared.sh <derived-data tree> <xcodebuild args…> — run xcodebuild on a derived-data tree that other
# worktrees share (see DERIVED_DATA in the Makefile), one build at a time.
#
# Two xcodebuilds on one tree fight over its build database and both fail, so each takes the tree's lock first.
# A build that finds the tree busy says so and waits; it never fails for it.
set -euo pipefail

tree="$1"
shift
lock="$tree.lock"
mkdir -p "$(dirname "$tree")"

if ! /usr/bin/lockf -k -s -t 0 "$lock" /usr/bin/true; then
  echo "xcodebuild-shared: waiting for $tree — another worktree's build is using it" >&2
fi

# With -quiet, xcodebuild prints "error: the following command failed with exit code 0 but produced no further output"
# as the header of every SwiftCompile task that only emitted warnings (one per module, ~26 on a cold build). The task
# succeeded — the line says so itself — and it is not caused by the compilation cache (it appears with the cache off).
# Only that exact line is dropped; real errors, their locations and the exit status pass through unchanged.
/usr/bin/lockf -k "$lock" xcodebuild -derivedDataPath "$tree" "$@" 2>&1 |
  sed -u '/^error: the following command failed with exit code 0 but produced no further output$/d'
