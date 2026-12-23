#!/usr/bin/env bash
# A linked Git worktree does not inherit ignored files. A physical-TV build without
# Secrets.xcconfig still compiles, but silently loses its server, SIMKL and the device log sink;
# one without Signing.xcconfig signs as the example identity with no team.
set -euo pipefail

repo_root="$(git rev-parse --show-toplevel)"

# Links App/Config/<name> from another checkout of this repository when this one lacks it.
# Prints nothing and returns 1 when no checkout has it.
link_private() {
  local name=$1
  local target="$repo_root/App/Config/$name"
  [[ -r "$target" ]] && return 0
  # A worktree may outlive the checkout its ignored-file link originally pointed at.
  if [[ -L "$target" ]]; then
    unlink "$target"
  fi
  local line candidate
  while IFS= read -r line; do
    [[ "$line" == worktree\ * ]] || continue
    candidate="${line#worktree }/App/Config/$name"
    if [[ "$candidate" != "$target" && -r "$candidate" ]]; then
      ln -s "$candidate" "$target"
      echo "tv build: linked $name from the primary checkout"
      return 0
    fi
  done < <(git worktree list --porcelain)
  return 1
}

if ! link_private Secrets.xcconfig; then
  echo "error: App/Config/Secrets.xcconfig is missing; refusing a physical-TV build without private service configuration" >&2
  echo "copy App/Config/Secrets.example.xcconfig there and fill in the personal keys" >&2
  exit 1
fi

# Den.xcconfig defaults the server to the project's; Secrets.xcconfig overrides it, so an explicitly empty
# DEN_EDGE_API_HOST there builds with no Den server (valid, it contacts nothing, but unusual on a device).
# Say so; never print the file.
if grep -Eq '^[[:space:]]*DEN_EDGE_API_HOST[[:space:]]*=[[:space:]]*$' "$repo_root/App/Config/Secrets.xcconfig"; then
  echo "warning: DEN_EDGE_API_HOST is empty in App/Config/Secrets.xcconfig; this build has no Den server" >&2
  echo "remove the line to use the default server, or set DEN_EDGE_API_HOST and DEN_EDGE_WEB_HOST (see Secrets.example.xcconfig)" >&2
fi

if ! link_private Signing.xcconfig; then
  echo "error: App/Config/Signing.xcconfig is missing; a device build needs your team and bundle identifier" >&2
  echo "copy App/Config/Signing.example.xcconfig there and set DEN_DEVELOPMENT_TEAM and DEN_BUNDLE_IDENTIFIER" >&2
  exit 1
fi
