#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
DEV_ROOT="$REPO_ROOT/.nvim-dev"

mkdir -p "$DEV_ROOT/xdg/config" "$DEV_ROOT/xdg/data" "$DEV_ROOT/xdg/state" "$DEV_ROOT/xdg/cache"

if [[ ! -x "$REPO_ROOT/bin/review-mcp" ]]; then
  echo "Building $REPO_ROOT/bin/review-mcp..."
  (cd "$REPO_ROOT" && CGO_ENABLED=0 go build -o "$REPO_ROOT/bin/review-mcp" ./cmd/review-mcp)
fi

export XDG_CONFIG_HOME="$DEV_ROOT/xdg/config"
export XDG_DATA_HOME="$DEV_ROOT/xdg/data"
export XDG_STATE_HOME="$DEV_ROOT/xdg/state"
export XDG_CACHE_HOME="$DEV_ROOT/xdg/cache"

ARGS=()
for arg in "$@"; do
  if [[ "$arg" == "--codediff" ]]; then
    ARGS+=("+CodeDiff")
  else
    ARGS+=("$arg")
  fi
done

exec nvim -u "$REPO_ROOT/dev/init.lua" "${ARGS[@]}"
