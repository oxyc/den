#!/usr/bin/env bash
# sims-prune.sh — delete every simulator except DenTV and the names in KEEP_SIMS (space- or comma-separated).
# A dry run unless CONFIRM=1. A booted simulator is never deleted, kept or not: it is somebody's test run (agents
# run UI tests on booted clones of DenTV), so it is listed as skipped instead.
set -euo pipefail

keep=" DenTV $(tr ',' ' ' <<< "${KEEP_SIMS:-}") "
confirm="${CONFIRM:-0}"

deleted=0
kept=0
skipped=0
while IFS=$'\t' read -r udid name state runtime; do
  if [[ "$keep" == *" $name "* ]]; then
    echo "keep    $name ($runtime)"
    kept=$((kept + 1))
  elif [[ "$state" == Booted ]]; then
    echo "skip    $name ($runtime) — booted, so in use"
    skipped=$((skipped + 1))
  elif [[ "$confirm" == 1 ]]; then
    xcrun simctl delete "$udid"
    echo "deleted $name ($runtime)"
    deleted=$((deleted + 1))
  else
    echo "would delete $name ($runtime)"
    deleted=$((deleted + 1))
  fi
done < <(xcrun simctl list devices --json | /usr/bin/python3 -I -c '
import json, sys
for runtime, devices in json.load(sys.stdin)["devices"].items():
    short = runtime.rsplit(".", 1)[-1]
    for d in devices:
        print(d["udid"], d["name"], d["state"], short, sep="\t")')

if [[ "$confirm" == 1 ]]; then
  echo "sims-prune: deleted $deleted, kept $kept, skipped $skipped"
else
  echo "sims-prune: would delete $deleted, keep $kept, skip $skipped — dry run; CONFIRM=1 deletes"
fi
