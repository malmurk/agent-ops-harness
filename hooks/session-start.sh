#!/usr/bin/env bash
# SessionStart hook — prints high-signal current state at session boot.
# Output goes into Claude's context as a system reminder, so keep it tight.
#
# Static reminders live in docs/reminders.md of the project (single source of
# truth — edit THAT file, not this script, when reminders go stale).

set -u

# Anchor to project root. Prefer Claude Code's $CLAUDE_PROJECT_DIR; fall back
# to the current directory.
PROJECT_DIR="${CLAUDE_PROJECT_DIR:-$PWD}"

# Drain stdin so the runtime doesn't choke on an unread payload — but BOUND it.
# A bare `cat` waits for EOF; if the runtime doesn't close our stdin (seen on
# Windows), it blocks until the hook is killed at its timeout, every session.
# `timeout` returns 124 on expiry, so `|| true` keeps the hook from aborting.
timeout 2 cat >/dev/null 2>&1 || true

echo "=== Session start: $(date '+%Y-%m-%d %H:%M %Z') ==="

if [ -d "$PROJECT_DIR/.git" ]; then
  cd "$PROJECT_DIR" || exit 0
  BRANCH="$(git branch --show-current 2>/dev/null)"
  TRACKING="$(git status -sb 2>/dev/null | head -1)"
  LAST_COMMIT="$(git log -1 --pretty=format:'%h %s' 2>/dev/null)"
  REMOTE="$(git config --get remote.origin.url 2>/dev/null)"

  [ -n "$REMOTE" ] && echo "Repo:    $REMOTE"
  echo "Branch:  $BRANCH"
  echo "Track:   $TRACKING"
  echo "HEAD:    $LAST_COMMIT"

  DIRTY="$(git status --porcelain 2>/dev/null)"
  if [ -n "$DIRTY" ]; then
    echo ""
    echo "Working tree has uncommitted changes:"
    echo "$DIRTY" | head -10
    DIRTY_COUNT="$(echo "$DIRTY" | wc -l | tr -d ' ')"
    if [ "$DIRTY_COUNT" -gt 10 ]; then
      echo "... ($DIRTY_COUNT files total)"
    fi
  else
    echo "Working tree: clean"
  fi
fi

if [ -f "$PROJECT_DIR/docs/reminders.md" ]; then
  echo ""
  cat "$PROJECT_DIR/docs/reminders.md"
fi
