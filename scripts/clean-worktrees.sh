#!/usr/bin/env bash
# clean-worktrees.sh — remove git worktrees whose work has landed on the default branch.
#
# A worktree is removed only when ALL of these hold:
#   - it is not the main checkout, not the one this runs from, not locked, not detached;
#   - its branch is not main/master and does not sit exactly on origin's default branch (a branch with no commits
#     of its own is most likely one somebody just created and is about to work in);
#   - its branch is merged: the tip is an ancestor of origin's default branch, or a merged PR's head is exactly
#     that tip (squash merges leave no ancestry);
#   - `git status` shows nothing: no modified, staged or untracked file, in it or its submodules.
# Everything skipped is printed with the reason. DRY_RUN=1 prints what would be removed and removes nothing.
set -euo pipefail

DRY_RUN="${DRY_RUN:-0}"
here="$(git rev-parse --show-toplevel)"

default_branch=""
if ref="$(git symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null)"; then
  default_branch="${ref#origin/}"
else
  for candidate in main master; do
    if git show-ref --verify --quiet "refs/remotes/origin/$candidate"; then
      default_branch="$candidate"
      break
    fi
  done
fi
default_branch="${default_branch:-main}"

git fetch --quiet origin "$default_branch"
base_rev="$(git rev-parse "origin/$default_branch")"
have_gh=0
if command -v gh >/dev/null 2>&1; then have_gh=1; fi

removed=0
skipped=0
skip() { echo "skip    $1 — $2"; skipped=$((skipped + 1)); }

consider() {
  local path="$1" branch="$2" head="$3" locked="$4" prunable="$5" first="$6"
  if [[ "$first" == 1 ]]; then skip "$path" "main checkout"; return; fi
  if [[ "$path" == "$here" ]]; then skip "$path" "the worktree this runs from"; return; fi
  if [[ -n "$locked" ]]; then skip "$path" "locked: $locked"; return; fi
  if [[ -n "$prunable" ]]; then skip "$path" "directory is gone (git worktree prune clears it)"; return; fi
  if [[ -z "$branch" ]]; then skip "$path" "detached HEAD"; return; fi
  if [[ "$branch" == master || "$branch" == main ]]; then skip "$path" "on $branch"; return; fi
  if [[ "$head" == "$base_rev" ]]; then skip "$path" "$branch has no commits of its own yet"; return; fi

  local merged=""
  if git merge-base --is-ancestor "$head" "$base_rev" 2>/dev/null; then
    merged="in origin/$default_branch"
  elif [[ "$have_gh" == 1 ]]; then
    local pr
    pr="$(gh pr list --state merged --head "$branch" --json number,headRefOid \
      --jq ".[] | select(.headRefOid == \"$head\") | .number" 2>/dev/null | head -1 || true)"
    if [[ -n "$pr" ]]; then merged="PR #$pr merged"; fi
  fi
  if [[ -z "$merged" ]]; then skip "$path" "$branch is not merged"; return; fi

  local status
  if ! status="$(git -C "$path" status --porcelain --ignore-submodules=none 2>&1)"; then
    skip "$path" "git status failed: ${status%%$'\n'*}"; return
  fi
  if [[ -n "$status" ]]; then skip "$path" "$branch has uncommitted changes"; return; fi

  if [[ "$DRY_RUN" == 1 ]]; then
    echo "would remove $path ($branch, $merged)"
    removed=$((removed + 1))
    return
  fi
  # A worktree with an initialised submodule (spec) needs --force even when clean; it was checked clean above.
  local out
  if out="$(git worktree remove "$path" 2>&1)" \
    || { [[ "$out" == *submodule* ]] && out="$(git worktree remove --force "$path" 2>&1)"; }; then
    echo "removed $path ($branch, $merged)"
    removed=$((removed + 1))
  else
    skip "$path" "git worktree remove failed: ${out%%$'\n'*}"
  fi
}

path="" branch="" head="" locked="" prunable="" first=1
flush() {
  if [[ -n "$path" ]]; then consider "$path" "$branch" "$head" "$locked" "$prunable" "$first"; first=0; fi
  path="" branch="" head="" locked="" prunable=""
}
while IFS= read -r line; do
  case "$line" in
    "worktree "*) flush; path="${line#worktree }" ;;
    "HEAD "*) head="${line#HEAD }" ;;
    "branch refs/heads/"*) branch="${line#branch refs/heads/}" ;;
    locked) locked="no reason given" ;;
    "locked "*) locked="${line#locked }" ;;
    prunable*) prunable=1 ;;
  esac
done < <(git worktree list --porcelain)
flush

verb="removed"; [[ "$DRY_RUN" == 1 ]] && verb="would remove"
echo "clean-worktrees: $verb $removed, skipped $skipped"
