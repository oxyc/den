#!/usr/bin/env bash
# check-secrets.sh — secret-hygiene guard (M0-01 / extends in M0-03, CC-17).
#
# Fails if (a) a real secrets file is tracked by git, or (b) any API-key /
# Authorization pattern leaks into the shared fixtures (recorded payloads must be
# scrubbed — OMDb keys live in the URL; TESTING §5/§10).
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"
fail=0

# (a) No real secrets tracked — only *.example.* may be committed.
tracked_secrets="$(git ls-files | grep -iE '(^|/)Secrets\.xcconfig$|\.dev\.vars$' || true)"
if [[ -n "$tracked_secrets" ]]; then
  echo "error: secret file(s) tracked by git:" >&2
  echo "$tracked_secrets" | sed 's/^/  /' >&2
  fail=1
fi

# (b) No leaked keys in fixtures. Scan the real files (follow the symlink).
FIX_DIR="Tests/DenKitTests/Fixtures"
if [[ -d "$FIX_DIR" ]]; then
  leaks="$(grep -rInE 'api_?key=|apikey"|Authorization|Bearer [A-Za-z0-9._-]{8,}|"token"' "$FIX_DIR" \
    --include='*.json' 2>/dev/null || true)"
  if [[ -n "$leaks" ]]; then
    echo "error: possible secret leak in fixtures:" >&2
    echo "$leaks" | sed 's/^/  /' >&2
    fail=1
  fi
fi

if [[ "$fail" -eq 0 ]]; then
  echo "secret-hygiene: clean"
fi
exit "$fail"
