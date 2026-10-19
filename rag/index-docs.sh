#!/usr/bin/env bash
# Usage: rag/index-docs.sh [--full]
#
# Incrementally update the knowledge-base RAG from docs/ + Claude Code
# auto-memory, chunked by ## section. --full forces a from-scratch rebuild
# (periodic escape hatch; also runs automatically if the manifest or DB is
# missing, or if the DB was built with a different embedding model).
#
# Why chunked: one vector per ## section (with a "title > heading"
# breadcrumb) gives finer-grained, more precise hits than one vector per
# whole file, even on a long-window model like bge-m3. Splitting whole-file
# blobs into sections moved one buried-content query from rank 32 to rank 1
# (docs/eval.md).
#
# Why incremental-with-delete-pass, not always-rebuild: a typical Stop-hook
# run touches a few files, so a full rebuild pays for hundreds of untouched
# chunks every time (measured: 67 s -> 11.5 s, docs/eval.md). The manifest
# (.llm/chunk-manifest.json) tracks each file's content hash + the chunk IDs
# it produced last run, so renamed/deleted files' stale chunk IDs can be
# deleted explicitly — `llm embed-multi` upserts but never deletes, so
# without this pass stale IDs would linger in results.
#
# Why JSONL instead of `--files DIR GLOB`: Click on Windows globs argv before
# parsing, breaking --files' nargs=2 contract. JSONL has no globs to mangle.
set -e
# shellcheck source=lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
cd "$HARNESS_KB_ROOT"
mkdir -p .llm

MANIFEST=".llm/chunk-manifest.json"
DB=".llm/embeddings.db"
MODEL="$HARNESS_EMBED_MODEL"
FULL=0
[[ "${1:-}" == "--full" ]] && FULL=1
[ -f "$MANIFEST" ] || FULL=1
[ -f "$DB" ] || FULL=1

# Mixed-dimension guard: `llm embed-multi` on an EXISTING collection ignores
# --model entirely (llm's Collection class reads the model stored on the
# collection row, see site-packages/llm/embeddings.py Collection.__init__) —
# so a plain incremental run after switching MODEL would silently re-embed
# new/changed chunks with the OLD model into the same DB as old-model
# vectors, corrupting cosine-similarity comparisons with no visible error.
# Detect a stored-model mismatch up front and force a full rebuild (which
# goes through the sidecar-db path below, so the result is a clean
# single-model DB, never a mix).
if [ -f "$DB" ] && [ "$FULL" != 1 ]; then
  STORED_MODEL="$("$HARNESS_PYTHON" -c "
import sqlite3
try:
    con = sqlite3.connect('$DB')
    row = con.execute(\"SELECT model FROM collections WHERE name='project-docs'\").fetchone()
    print(row[0] if row else '')
except Exception:
    print('')
" 2>/dev/null)"
  if [ -n "$STORED_MODEL" ] && [ "$STORED_MODEL" != "$MODEL" ]; then
    echo "index-docs: DB model mismatch (stored='$STORED_MODEL', configured='$MODEL') — forcing full rebuild to prevent a mixed-dimension DB." >&2
    FULL=1
  fi
fi

# Embedding server: health-probe and auto-start so a cold/sleeping server
# can't silently produce empty or missing embeddings instead of a loud failure.
harness_ensure_embed_server index-docs || exit 1

# Concurrency guard: two sessions' Stop hooks must not interleave a rebuild,
# and an incremental run writes the live DB directly (no sidecar swap), so
# there must only ever be one writer.
if ! mkdir .llm/.index.lock 2>/dev/null; then
  echo "index-docs: another index run is in progress — skipping." >&2
  exit 0
fi
trap 'rmdir .llm/.index.lock 2>/dev/null' EXIT

harness_heal_llm_path || true

FULL="$FULL" "$HARNESS_PYTHON" - <<'PY'
import json, hashlib, os, pathlib, re, sys

MAX_CHUNK = 1600   # chars per chunk, breadcrumb included
_mem = os.environ.get('HARNESS_MEMORY_DIR', '').strip()
MEMORY_DIR = pathlib.Path(_mem) if _mem else None
FULL = os.environ.get('FULL') == '1'

def slug(s):
    s = re.sub(r'[^a-z0-9]+', '-', s.lower()).strip('-')
    return s[:48] or 'section'

def _pack(parts, sep, limit):
    """Greedily join parts (each already <= limit) into <= limit pieces."""
    pieces, cur = [], ''
    for part in parts:
        if cur and len(cur) + len(sep) + len(part) > limit:
            pieces.append(cur)
            cur = part
        else:
            cur = cur + sep + part if cur else part
    if cur:
        pieces.append(cur)
    return pieces

def split_size(body, limit=MAX_CHUNK):
    """Split an over-long section into <= limit pieces. Cascades blank-line
    paragraphs -> single lines -> hard character cuts, so a bullet list (or any
    other paragraph joined by single newlines, which used to sail through
    unsplit — bug found 2026-07-27) can never exceed limit either. `limit`
    defaults to MAX_CHUNK but callers that prepend a breadcrumb pass a smaller
    budget so breadcrumb + piece still fits under MAX_CHUNK overall."""
    if len(body) <= limit:
        return [body]
    sized_paras = []
    for para in body.split('\n\n'):
        if len(para) <= limit:
            sized_paras.append(para)
            continue
        sized_lines = []
        for line in para.split('\n'):
            if len(line) <= limit:
                sized_lines.append(line)
            else:
                sized_lines.extend(line[i:i + limit] for i in range(0, len(line), limit))
        sized_paras.extend(_pack(sized_lines, '\n', limit))
    return _pack(sized_paras, '\n\n', limit)

def chunks(rel_id, text):
    """Yield (id, content) per ## section, breadcrumbed with the doc title."""
    title_m = re.search(r'(?m)^#\s+(.+)$', text)
    title = title_m.group(1).strip() if title_m else pathlib.Path(rel_id).stem
    sections = re.split(r'(?m)^(?=## )', text)
    if len(sections) == 1:
        for i, piece in enumerate(split_size(text)):
            suffix = '' if i == 0 and len(text) <= MAX_CHUNK else f'#part-{i+1}'
            yield rel_id + suffix, piece
        return
    for sec in sections:
        head_m = re.match(r'## +(.+)', sec)
        heading = head_m.group(1).strip() if head_m else '(intro)'
        base = f'{rel_id}#{slug(heading)}'
        prefix = f'{title} > {heading}\n'
        # Breadcrumb eats into the budget so prefix+piece still fits MAX_CHUNK.
        budget = max(MAX_CHUNK - len(prefix), 200)
        for i, piece in enumerate(split_size(sec, budget)):
            cid = base if i == 0 else f'{base}~{i+1}'
            yield cid, prefix + piece

# Gather current files: rel_id -> full text.
current = {}
for p in sorted(pathlib.Path('docs').rglob('*.md')):
    current[p.relative_to('docs').as_posix()] = p.read_text(encoding='utf-8')
if MEMORY_DIR is None:
    pass  # HARNESS_MEMORY_DIR unset: docs/ only, by configuration
elif MEMORY_DIR.is_dir():
    for p in sorted(MEMORY_DIR.glob('*.md')):
        current[f'memory/{p.name}'] = p.read_text(encoding='utf-8')
else:
    print(f'WARNING: memory dir not found at {MEMORY_DIR} — auto-memory NOT indexed', file=sys.stderr)

manifest = {}
if not FULL:
    # Bash already forces FULL=1 when the manifest file is missing, so it
    # exists here. A malformed manifest is a bug worth seeing, not silently
    # recovering from — let json.loads raise; set -e fails the script loudly
    # and the Stop hook surfaces it (exit 2) instead of quietly going stale.
    manifest = json.loads(pathlib.Path('.llm/chunk-manifest.json').read_text(encoding='utf-8'))

new_manifest = {}
to_embed = {}          # rel_id -> text, needs (re)embedding
stale_ids = []          # chunk ids to delete from the live DB (incremental only)

for rel_id, text in current.items():
    h = hashlib.md5(text.encode('utf-8')).hexdigest()
    old = manifest.get(rel_id)
    if FULL or old is None or old['hash'] != h:
        new_ids = [cid for cid, _ in chunks(rel_id, text)]
        new_manifest[rel_id] = {'hash': h, 'chunks': new_ids}
        to_embed[rel_id] = text
        if old is not None:
            stale_ids.extend(cid for cid in old['chunks'] if cid not in new_ids)
    else:
        new_manifest[rel_id] = old

for rel_id in (set(manifest) - set(current)):  # deleted/renamed-away files
    stale_ids.extend(manifest[rel_id]['chunks'])

out = pathlib.Path('.llm/docs.jsonl')
n = 0
with out.open('w', encoding='utf-8') as f:
    for rel_id, text in to_embed.items():
        for cid, content in chunks(rel_id, text):
            f.write(json.dumps({'id': cid, 'content': content}) + '\n')
            n += 1

pathlib.Path('.llm/stale-ids.txt').write_text('\n'.join(stale_ids), encoding='utf-8')
pathlib.Path('.llm/chunk-manifest.json.new').write_text(json.dumps(new_manifest), encoding='utf-8')
mode = 'full' if FULL else 'incremental'
print(f'{mode}: {n} chunks to embed ({len(to_embed)} files), {len(stale_ids)} stale ids to delete')
PY

if [[ "$FULL" == 1 ]]; then
  # Build into a sidecar DB then mv over the live one, so queries during the
  # embed keep hitting the previous index instead of nothing, and a crash
  # mid-embed can't leave a half-written live DB.
  rm -f "$DB.new"
  llm embed-multi project-docs .llm/docs.jsonl --format nl --database "$DB.new" --store --model "$MODEL"
  mv -f "$DB.new" "$DB"
else
  # Live-DB update, serialized by the lockdir above. Embed first (so
  # replacement content lands before anything is removed), delete stale ids
  # last — if either step dies, the manifest below never gets swapped in, so
  # the next run recomputes the identical diff and retries (self-healing,
  # never silently stale).
  if [ -s .llm/docs.jsonl ]; then
    llm embed-multi project-docs .llm/docs.jsonl --format nl --database "$DB" --store --model "$MODEL"
  fi
  if [ -s .llm/stale-ids.txt ]; then
    "$HARNESS_PYTHON" - <<'PY2'
import pathlib, sqlite3
ids = [l for l in pathlib.Path('.llm/stale-ids.txt').read_text(encoding='utf-8').splitlines() if l]
con = sqlite3.connect('.llm/embeddings.db')
row = con.execute("SELECT id FROM collections WHERE name='project-docs'").fetchone()
if row and ids:
    con.executemany("DELETE FROM embeddings WHERE collection_id=? AND id=?", [(row[0], i) for i in ids])
    con.commit()
con.close()
PY2
  fi
fi

mv -f .llm/chunk-manifest.json.new "$MANIFEST"
rm -f .llm/stale-ids.txt
echo "Indexed $(date) [$([ "$FULL" == 1 ] && echo full || echo incremental)]"
