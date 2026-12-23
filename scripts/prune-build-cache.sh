#!/usr/bin/env bash
# prune-build-cache.sh — delete the shared derived data and package checkouts of pin sets no worktree uses.
#
# ~/.cache/den/{DerivedData,SourcePackages}/<pins> hold one entry per Package.resolved (see the Makefile). A pin
# bump leaves the old entry behind, ~1–2 GB per build kind. An entry is kept while any worktree of this repository
# (the main checkout included) is on its pins; every other one is deleted. DRY_RUN=1 prints what would go.
set -euo pipefail

DRY_RUN="${DRY_RUN:-0}"
cache="$HOME/.cache/den"
pins_file="App/Den.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"

keep=" "
while IFS= read -r line; do
  case "$line" in
    "worktree "*)
      path="${line#worktree }"
      if [[ -f "$path/$pins_file" ]]; then
        hash="$(shasum -a 256 "$path/$pins_file" | cut -c1-12)"
        [[ "$keep" == *" $hash "* ]] || keep+="$hash "
      fi
      ;;
  esac
done < <(git worktree list --porcelain)
echo "prune-build-cache: pin sets in use:$keep"

removed=0
for root in "$cache/DerivedData" "$cache/SourcePackages"; do
  [[ -d "$root" ]] || continue
  for entry in "$root"/*; do
    name="$(basename "$entry")"
    # Only <12 hex>, <12 hex>.resolved and <12 hex>.lock are ours; anything else is left alone.
    hash="${name%%.*}"
    [[ "$hash" =~ ^[0-9a-f]{12}$ ]] || continue
    [[ "$keep" == *" $hash "* ]] && continue
    if [[ "$DRY_RUN" == 1 ]]; then
      echo "would remove $entry"
    else
      rm -rf "$entry"
      echo "removed $entry"
    fi
    removed=$((removed + 1))
  done
done

verb="removed"; [[ "$DRY_RUN" == 1 ]] && verb="would remove"
echo "prune-build-cache: $verb $removed"
