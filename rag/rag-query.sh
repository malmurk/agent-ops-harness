#!/usr/bin/env bash
# Usage: rag/rag-query.sh [--json] [--verbose] [--local] "<your question>"
#
# Federated semantic search across several project "brains": the local
# knowledge base (docs/ + Claude Code auto-memory) plus any read-only spokes
# listed in $HARNESS_SPOKES_FILE (other projects' own embedding DBs).
# Storage and indexing stay per-project — this script only READS their DBs;
# each project's own Stop hook keeps its index fresh. --local = local KB only
# (the UserPromptSubmit hook uses it so ambient injection stays scoped).
#
# Human output is best-first with provenance + index-freshness labels.
# --json emits raw JSONL with added "source" and "path" fields; "path" is the
# resolved, openable on-disk path — the single source of truth that other
# consumers (like hooks/user-prompt-rag.sh) read instead of re-deriving it.

# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
cd "$HARNESS_KB_ROOT" || { echo "rag-query: KB root not found: $HARNESS_KB_ROOT" >&2; exit 1; }
harness_heal_llm_path

JSON=0
LOCAL=0
STDERR="/dev/null"
while [[ "${1:-}" == --* ]]; do
  case "$1" in
    --json) JSON=1 ;;
    --verbose) STDERR="/dev/stderr" ;;
    --local) LOCAL=1 ;;
  esac
  shift
done

# Spokes: "name|db path|docs root|memory dir". The local KB is first and
# mandatory. All collections are 'project-docs' on the SAME embedding model —
# the query is embedded per spoke and scores are only comparable if every DB
# uses one model (a mixed-dimension spoke silently returns garbage).
SPOKES=("$HARNESS_KB_NAME|.llm/embeddings.db|docs/|$HARNESS_MEMORY_DIR")
if [[ "$LOCAL" != 1 && -f "$HARNESS_SPOKES_FILE" ]]; then
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%%#*}"
    [[ -z "${line// /}" ]] && continue
    SPOKES+=("$line")
  done < "$HARNESS_SPOKES_FILE"
fi

# Fail loudly, never silently: an empty result from a missing index reads as
# "nothing documented" to the model, which is exactly wrong.
if [ ! -f .llm/embeddings.db ]; then
  echo "RAG index missing (.llm/embeddings.db under $HARNESS_KB_ROOT) — run rag/index-docs.sh, then retry." >&2
  exit 1
fi

harness_ensure_embed_server rag-query || exit 1

# Each `llm similar` call pays its own process start; run all spokes' calls
# concurrently (bg jobs -> per-spoke temp file) instead of sequentially. The
# merge below stays a single sequential pass in SPOKES order, reading
# finished temp files, so output/warnings/exit behaviour are identical to a
# sequential run regardless of which job finishes first.
RAG_TMPDIR="$(mktemp -d)" || { echo "rag-query: mktemp -d failed" >&2; exit 1; }
trap 'rm -rf "$RAG_TMPDIR"' EXIT INT TERM

field() { echo "$1" | cut -d'|' -f"$2"; }

TMPFILES=()
i=0
for spoke in "${SPOKES[@]}"; do
  db="$(field "$spoke" 2)"
  if [ -f "$db" ]; then
    name="$(field "$spoke" 1)"
    tmpfile="$RAG_TMPDIR/$i.jsonl"
    TMPFILES[i]="$tmpfile"
    (llm similar project-docs -d "$db" -c "$*" -n 8 2>"$STDERR" | SPOKE="$name" "$HARNESS_PYTHON" -c "
import sys, json, os
for line in sys.stdin:
    line = line.strip()
    if not line:
        continue
    try:
        d = json.loads(line)
    except Exception:
        continue
    d['source'] = os.environ['SPOKE']
    print(json.dumps(d))
" > "$tmpfile") &
  else
    TMPFILES[i]=""
  fi
  i=$((i+1))
done
wait

RAW=""
FRESHNESS=""
i=0
for spoke in "${SPOKES[@]}"; do
  name="$(field "$spoke" 1)"
  db="$(field "$spoke" 2)"
  tmpfile="${TMPFILES[i]}"
  i=$((i+1))
  if [ -z "$tmpfile" ]; then
    echo "WARNING: spoke '$name' index missing ($db) — that project's docs/memory were NOT searched." >&2
    continue
  fi
  hits="$(cat "$tmpfile")"
  if [ -z "$hits" ]; then
    if [ "$name" = "$HARNESS_KB_NAME" ]; then
      echo "RAG query returned nothing from the local index (corrupt or mid-rebuild?) — run rag/index-docs.sh and retry." >&2
      exit 1
    fi
    echo "WARNING: spoke '$name' returned nothing (index corrupt or mid-rebuild?) — NOT searched." >&2
    continue
  fi
  RAW+="$hits"$'\n'
  FRESHNESS+="$name (indexed $(date -r "$db" '+%Y-%m-%d')) · "
done

# Resolve each hit's chunk ID to an openable on-disk path ONCE, here. Chunk
# IDs are "memory/<file>#section" for auto-memory and "<path under docs>#..."
# for docs; each spoke declares its own docs root and memory dir.
SPOKE_MAP="$(printf '%s\n' "${SPOKES[@]}")"
RAW="$(printf '%s' "$RAW" | SPOKE_MAP="$SPOKE_MAP" "$HARNESS_PYTHON" -c "
import sys, json, os

spokes = {}
for row in os.environ.get('SPOKE_MAP', '').splitlines():
    parts = (row.split('|') + ['', '', '', ''])[:4]
    name, _db, docs, mem = (p.strip() for p in parts)
    if name:
        spokes[name] = (docs, mem)

def join(base, rest):
    if not base:
        return rest
    base = base.replace('\\\\', '/')
    return base + ('' if base.endswith('/') else '/') + rest

def resolve(src, cid):
    docs, mem = spokes.get(src, ('', ''))
    if cid.startswith('memory/') and mem:
        return join(mem, cid[len('memory/'):])
    return join(docs, cid)

for line in sys.stdin:
    line = line.strip()
    if not line:
        continue
    try:
        d = json.loads(line)
    except Exception:
        continue
    d['path'] = resolve(d.get('source', ''), d.get('id', '?'))
    print(json.dumps(d))
")"

if [[ "$JSON" == 1 ]]; then
  printf '%s\n' "$RAW"
  exit 0
fi

echo "$RAW" | FRESHNESS="${FRESHNESS% · }" LOCAL_NAME="$HARNESS_KB_NAME" "$HARNESS_PYTHON" -c "
import sys, json, os

# Archive docs are history; similarity can't know recency, so down-rank them
# in display order to keep current docs from being buried by their ancestors.
ARCHIVE_PENALTY = 0.12
local = os.environ.get('LOCAL_NAME', '')
rows = []
for raw in sys.stdin:
    raw = raw.strip()
    if not raw:
        continue
    try:
        d = json.loads(raw)
    except Exception:
        continue
    rows.append((float(d.get('score', 0)), d.get('source', local), d.get('id', '?'), d.get('content') or '', d.get('path', '')))

rows.sort(key=lambda r: r[0] - (ARCHIVE_PENALTY if r[2].startswith('archive/') else 0), reverse=True)

fresh = os.environ.get('FRESHNESS', '')
if fresh:
    print(f'Sources: {fresh}')
    print()

for score, src, cid, content, path in rows[:10]:
    tag = '  [HISTORICAL — archived, not current state]' if cid.startswith('archive/') else ''
    srctag = '' if src == local else f' [{src}]'
    snippet = content.replace('\n', ' ')[:220]
    print(f'{score:.2f}{srctag}  {path}{tag}')
    print(f'      {snippet}')
    print()
"
