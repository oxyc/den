#!/usr/bin/env bash
# no-stubs.sh — anti-stub gate (audit-remediation 2026-06-26).
#
# The previous pass shipped hollow features that passed CI because tests checked
# *presence*, not function. This gate fails `make verify` if banned stub markers
# remain in SHIPPED (non-test) app / DenKit / worker paths. Tests prove function;
# this guards against the markers ever coming back.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [ -n "${DEN_NO_STUBS_TEST_ROOT:-}" ]; then
  [ "${DEN_NO_STUBS_TESTING:-0}" = 1 ] || {
    echo "❌ no-stubs: fixture root requires DEN_NO_STUBS_TESTING=1" >&2
    exit 2
  }
  REPO_ROOT="$DEN_NO_STUBS_TEST_ROOT"
fi
cd "$REPO_ROOT"
fail=0
report() { echo "❌ no-stubs: $1" >&2; echo "$2" | sed 's/^/    /' >&2; fail=1; }

SWIFT_PATHS="App/Den Sources/DenKit"
TS_PATHS="den-trailers/src"

# 1. Explicit stub markers in shipped code.
m="$(grep -rnE '//[[:space:]]*(TODO|FIXME|STUB|stub|HACK)\b' $SWIFT_PATHS $TS_PATHS \
      --include='*.swift' --include='*.ts' 2>/dev/null || true)"
[ -n "$m" ] && report "TODO/FIXME/STUB/HACK marker in shipped code" "$m"

# 2. unimplemented()/preconditionFailure() anywhere; fatalError() except the
#    synthesised `init?(coder:)` guard (a required-but-unreachable initialiser).
m="$(grep -rnE '\b(unimplemented|preconditionFailure)\(' $SWIFT_PATHS --include='*.swift' 2>/dev/null || true)"
[ -n "$m" ] && report "unimplemented()/preconditionFailure() in shipped code" "$m"
m="$(grep -rnE '\bfatalError\(' $SWIFT_PATHS --include='*.swift' 2>/dev/null | grep -vE 'init\?\(coder' || true)"
[ -n "$m" ] && report "fatalError() outside the init?(coder:) guard" "$m"

# 3. Known hollow fakes flagged by the 2026-06-26 audit (in CODE; wrangler config is OPS-01 +
#    check-secrets, and Mock* test doubles are legitimately gated to --uitesting).
m="$(grep -rnE 'ABC234|trailers\.example' \
      $SWIFT_PATHS $TS_PATHS --include='*.swift' --include='*.ts' 2>/dev/null | grep -viE 'Mock|Fake' || true)"
[ -n "$m" ] && report "known audit fake value still present" "$m"

# 4. Empty SwiftUI Button/action closures (a control that does nothing).
m="$(grep -rnE 'Button(\([^)]*\))?[[:space:]]*\{[[:space:]]*\}[[:space:]]*$' App/Den --include='*.swift' \
      2>/dev/null | grep -vE 'Button\("(Cancel|Done)",[[:space:]]*role:[[:space:]]*\.cancel\)[[:space:]]*\{[[:space:]]*\}[[:space:]]*$' \
      || true)"
[ -n "$m" ] && report "empty Button action {}" "$m"

if [ "$fail" -eq 0 ]; then
  echo "✅ no-stubs: clean"
else
  echo "❌ no-stubs: shipped stubs remain (see above) — implement them, don't fake them." >&2
  exit 1
fi
