#!/usr/bin/env bash
set -euo pipefail

# One-way mirror of branches and tags from Forgejo (origin) to GitHub.
# Explicit refspecs avoid `git push --mirror`, which would try to push
# Forgejo's `refs/pull/*` and could delete GitHub-exclusive refs.

ORIGIN_URL="${MIRROR_ORIGIN_URL:-https://devbox.tail5b0feb.ts.net:8451/aguxez/agent-terminal.git}"
GITHUB_URL="${MIRROR_GITHUB_URL:-git@github.com:aguxez/agent-terminal.git}"
MIRROR_ROOT="${MIRROR_ROOT:-$HOME/.local/share/agent-terminal-mirror}"
MIRROR_DIR="${MIRROR_DIR:-$MIRROR_ROOT/repo.git}"
LOCK_FILE="${MIRROR_LOCK_FILE:-$MIRROR_ROOT/sync.lock}"

mkdir -p "$MIRROR_ROOT"
exec 9>"$LOCK_FILE"
if ! flock -n 9; then
  echo "mirror-github: another sync is already running" >&2
  exit 0
fi

if [ ! -d "$MIRROR_DIR" ]; then
  git init --bare "$MIRROR_DIR"
fi

if git -C "$MIRROR_DIR" remote get-url origin >/dev/null 2>&1; then
  git -C "$MIRROR_DIR" remote set-url origin "$ORIGIN_URL"
else
  git -C "$MIRROR_DIR" remote add origin "$ORIGIN_URL"
fi

if git -C "$MIRROR_DIR" remote get-url github >/dev/null 2>&1; then
  git -C "$MIRROR_DIR" remote set-url github "$GITHUB_URL"
else
  git -C "$MIRROR_DIR" remote add github "$GITHUB_URL"
fi

git -C "$MIRROR_DIR" fetch --prune origin \
  '+refs/heads/*:refs/heads/*' \
  '+refs/tags/*:refs/tags/*'

if git -C "$MIRROR_DIR" show-ref --verify --quiet refs/heads/main; then
  git -C "$MIRROR_DIR" symbolic-ref HEAD refs/heads/main
fi

git -C "$MIRROR_DIR" push --prune github \
  '+refs/heads/*:refs/heads/*' \
  '+refs/tags/*:refs/tags/*'
