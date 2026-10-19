#!/usr/bin/env bash
# PreToolUse guard (Edit|Write|MultiEdit) — the archive directory
# ($HARNESS_ARCHIVE_DIR, default docs/archive) is read-only history.
# Prose rules get skipped by models under pressure; exit 2 doesn't.
#
# Exit 0 = allow; exit 2 = block the tool call and show stderr to the model.

# shellcheck source=../rag/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/../rag/lib.sh"
ARCHIVE="$(echo "${HARNESS_ARCHIVE_DIR:-docs/archive}" | tr '\\' '/' | tr '[:upper:]' '[:lower:]' | sed 's:/*$::')"

INPUT="$(cat 2>/dev/null || true)"

FILE="$(echo "$INPUT" | "$HARNESS_PYTHON" -c "
import sys, json
try:
    d = json.loads(sys.stdin.read() or '{}')
    print(d.get('tool_input', {}).get('file_path', ''))
except Exception:
    print('')
" 2>/dev/null)"

[ -z "$FILE" ] && exit 0

NORM="$(echo "$FILE" | tr '\\' '/' | tr '[:upper:]' '[:lower:]')"
case "$NORM" in
  */"$ARCHIVE"/*|"$ARCHIVE"/*)
    echo "BLOCKED: $ARCHIVE/ is read-only history. If something there is wrong or superseded, write a NEW doc (or an ADR) that says so — never rewrite the historical record." >&2
    exit 2
    ;;
esac

exit 0
