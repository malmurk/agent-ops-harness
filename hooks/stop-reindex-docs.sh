#!/usr/bin/env bash
# Stop hook — re-indexes the RAG embeddings when docs/ OR the auto-memory dir
# actually changed since the last successful index.
#
# Skip logic: hash (docs/ git state + HEAD + memory-file listing) and compare
# to the stamp written after the last successful index. This fixes two v1 bugs:
#   - "docs/ is git-dirty" re-ran the indexer after EVERY turn while any doc
#     edit sat uncommitted (a normal multi-day state).
#   - memory-only edits (outside the repo) never triggered a reindex at all.
#
# Exit codes: 0 on skip/success; 2 + stderr on indexer failure so the model
# SEES the breakage instead of silently querying a rotting index. The
# stop_hook_active guard prevents infinite block loops.

# shellcheck source=../rag/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/../rag/lib.sh"
STAMP=".llm/.last-index-state"

INPUT="$(cat 2>/dev/null || true)"

# Honor stop_hook_active to prevent infinite block loops.
if echo "$INPUT" | grep -q '"stop_hook_active":[[:space:]]*true'; then
  exit 0
fi

cd "$HARNESS_KB_ROOT" 2>/dev/null || exit 0

state_hash() {
  {
    git status --porcelain -- docs/ 2>/dev/null
    git rev-parse HEAD 2>/dev/null
    [ -n "$HARNESS_MEMORY_DIR" ] && ls -l "$HARNESS_MEMORY_DIR"/*.md 2>/dev/null
  } | git hash-object --stdin 2>/dev/null
}

CURRENT="$(state_hash)"
if [ -n "$CURRENT" ] && [ -f "$STAMP" ] && [ "$CURRENT" = "$(cat "$STAMP" 2>/dev/null)" ]; then
  exit 0
fi

harness_heal_llm_path

if "$HARNESS_HOME/rag/index-docs.sh" >/dev/null 2>&1; then
  mkdir -p .llm
  state_hash > "$STAMP" 2>/dev/null
  exit 0
fi

echo "stop-reindex-docs: rag/index-docs.sh FAILED — the RAG index is stale. Run it manually and fix the error before relying on rag-query results." >&2
exit 2
