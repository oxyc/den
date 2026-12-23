#!/usr/bin/env bash
# coverage-gate.sh — enforce coverage thresholds (TESTING §11).
#   DenKit ≥ 90% (enforced here)  ·  den-edge ≥ 90%  ·  app/view ≥ 60% (CI via xccov)
#
# Computes DenKit line coverage from the artifacts left by
#   swift test --enable-code-coverage
# on the Apple-Silicon arch-triple .xctest Mach-O, and exits non-zero below threshold.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

DENKIT_MIN="${DENKIT_MIN:-90}"

fail=0
checked=0

# DenKit gate — from `swift test --enable-code-coverage` artifacts (skipped if absent,
# so the CI uitest job, which has no profdata, can still call this for the app gate).
# The profile and the binary must come from the SAME build configuration. Finding each independently
# and taking `head -1` paired them by directory order: a debug profdata against a release binary makes
# llvm-cov fail, and with its stderr discarded that surfaced only as a JSON parse error on empty input.
# Only the NEWEST profile, never a fallback to an older one. .build keeps every layout SwiftPM has ever
# written: the old .build/<triple>/<config>/DenKitPackageTests.xctest and the current
# .build/out/Products/<Config>/DenKitTests.xctest, each with its own codecov/default.profdata. Walking the
# candidates until one paired with a DenKitPackageTests binary skipped the current run's profile and
# measured a days-old run from the old layout instead — a number from code that no longer existed.
# Measuring nothing is loud (FAIL below); measuring the wrong run passes silently.
PROF=""
TESTBIN=""
if [[ -d .build ]]; then
  PROF_SEEN="$(find .build -name 'default.profdata' -exec ls -t {} + | head -1)"
fi
if [[ -n "${PROF_SEEN:-}" ]]; then
  # <config>/codecov/default.profdata → <config>/<Name>.xctest/Contents/MacOS/<Name>, under either name.
  config_dir="$(dirname "$(dirname "$PROF_SEEN")")"
  binary="$(find "$config_dir" -maxdepth 4 -type f -not -path '*dSYM*' \
    \( -path '*/DenKitPackageTests.xctest/Contents/MacOS/DenKitPackageTests' \
    -o -path '*/DenKitTests.xctest/Contents/MacOS/DenKitTests' \) -exec ls -t {} + | head -1)"
  if [[ -n "$binary" && "$binary" -nt "$PROF_SEEN" ]]; then
    # A binary rebuilt after the profile was written (a plain `swift test` or `swift build`) no longer
    # matches it; llvm-cov would either refuse or count lines the profile never saw.
    echo "coverage-gate: FAIL — $binary is newer than $PROF_SEEN; rerun 'swift test --enable-code-coverage'." >&2
    exit 1
  fi
  if [[ -n "$binary" ]]; then
    PROF="$PROF_SEEN"
    TESTBIN="$binary"
  fi
fi

if [[ -n "$PROF" && -n "$TESTBIN" ]]; then
  checked=1
  # Swift's summary can count one physical line more than once when async/generic coverage regions map back to
  # it (for example it has reported 411 executable lines in a 300-line source file). The policy is LINE coverage,
  # so annotate the checked-in Sources/DenKit tree and count each executable source line once. Scoping to
  # Sources/DenKit keeps SwiftPM's merged DenKitPackageTests bundle (Xcode 26) aligned with the per-target
  # DenKitTests bundle (Xcode 27), which only links DenKit. Vendor is outside Sources.
  COV_TEXT="$(xcrun llvm-cov show -instr-profile "$PROF" "$TESTBIN" "$REPO_ROOT/Sources/DenKit" 2>&1)" || {
    echo "coverage-gate: llvm-cov failed for $TESTBIN" >&2
    echo "$COV_TEXT" | head -3 >&2
    exit 1
  }
  PCT="$(printf '%s' "$COV_TEXT" | /usr/bin/python3 -c '
import re, sys
source = None
executable = set()
covered = set()
for raw in sys.stdin:
    if raw.startswith("/") and raw.rstrip().endswith(":"):
        source = raw.rstrip()[:-1]
        continue
    match = re.match(r"\s*(\d+)\|([^|]*)\|", raw)
    if source is None or match is None:
        continue
    count = match.group(2).strip().replace(",", "")
    if not count:
        continue
    line = (source, int(match.group(1)))
    executable.add(line)
    if not re.fullmatch(r"0+(?:\.0+)?[kMGT]?", count, re.IGNORECASE):
        covered.add(line)
print(round(100 * len(covered) / len(executable), 2) if executable else "NA")')"
  if [[ "$PCT" == "NA" ]]; then
    echo "coverage-gate: FAIL — llvm-cov found no executable source lines" >&2
    exit 1
  fi
  echo "coverage-gate: DenKit line coverage = ${PCT}% (min ${DENKIT_MIN}%)"
  if awk -v p="$PCT" -v m="$DENKIT_MIN" 'BEGIN { exit !(p+0 >= m+0) }'; then
    echo "coverage-gate: DenKit PASS"
  else
    echo "coverage-gate: FAIL — DenKit below ${DENKIT_MIN}%" >&2
    fail=1
  fi
elif [[ -n "${PROF_SEEN:-}" ]]; then
  # A profile exists but nothing pairs with it. Silence here is what hid the skip, so this is loud.
  checked=1
  echo "coverage-gate: FAIL — found $PROF_SEEN but no DenKitTests or DenKitPackageTests binary beside it." >&2
  echo "coverage-gate: run 'swift test --enable-code-coverage', or 'rm -rf .build' if it is stale." >&2
  fail=1
else
  echo "coverage-gate: no DenKit profdata — run 'swift test --enable-code-coverage' (skipping DenKit gate)"
fi

# App/view coverage ≥60% from the newest tvOS-sim test result (TESTING §11).
# Skipped (not failed) when no xcresult exists — the UI track produces it.
APP_MIN="${APP_MIN:-60}"
# `make test-ui` writes its own bundle; the newest one by name is only a fallback, since another test run
# (an -only-testing run, another agent's) can finish after it and hold a fraction of the coverage.
# APP_COVERAGE=0 (make verify, whose UI smoke set is built without coverage) skips the app gate, and says so,
# rather than measuring whatever full run happens to be lying around.
if [[ "${APP_COVERAGE:-1}" == 0 ]]; then
  echo "coverage-gate: app/view gate skipped — the UI smoke run measures no coverage; 'make verify-full' gates it"
  XCRESULT=""
elif [[ -d .build/results/verify.xcresult ]]; then
  XCRESULT=".build/results/verify.xcresult"
else
  # Not the derived data's Logs/Test: that tree is shared by every worktree (Makefile DERIVED_DATA), so its newest
  # result can be another worktree's.
  XCRESULT="$(find . -maxdepth 1 -name '*.xcresult' | sort | tail -1)"
fi
if [[ -n "$XCRESULT" ]]; then
  checked=1
  APP_PCT="$(xcrun xccov view --report --json "$XCRESULT" 2>/dev/null | /usr/bin/python3 -c '
import json, sys
report = json.load(sys.stdin)
for t in report.get("targets", []):
    if t.get("name", "").startswith("Den.app"):
        # No executable lines means xccov found none of the source files of the target, not that nothing ran.
        print(round(t["lineCoverage"] * 100, 2) if t.get("executableLines") else "EMPTY"); break
else:
    print("NA")')"
  if [[ "$APP_PCT" == "EMPTY" ]]; then
    echo "coverage-gate: FAIL — $XCRESULT lists Den.app with no source lines, so nothing was measured." >&2
    echo "coverage-gate: a coverage run must compile the app with real paths (Makefile, DEN_PREFIX_MAPPING_Den)." >&2
    fail=1
  elif [[ "$APP_PCT" == "NA" || -z "$APP_PCT" ]]; then
    echo "coverage-gate: app/view coverage unavailable in xcresult (skipping)"
  else
    echo "coverage-gate: app/view line coverage = ${APP_PCT}% (min ${APP_MIN}%)"
    if awk -v p="$APP_PCT" -v m="$APP_MIN" 'BEGIN { exit !(p+0 >= m+0) }'; then
      echo "coverage-gate: app/view PASS"
    else
      echo "coverage-gate: FAIL — app/view below ${APP_MIN}%" >&2
      fail=1
    fi
  fi
elif [[ "${APP_COVERAGE:-1}" != 0 ]]; then
  echo "coverage-gate: no tvOS xcresult yet — run 'make test-ui' for the app/view gate"
fi

if [[ "$checked" -eq 0 ]]; then
  echo "coverage-gate: nothing to check (no DenKit profdata, no xcresult)" >&2
  exit 2
fi
exit "$fail"
