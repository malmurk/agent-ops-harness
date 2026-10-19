#!/usr/bin/env bash
# UserPromptSubmit — auto-injects top RAG hits (local KB only: docs/ +
# auto-memory) for any substantive prompt. The gate is deliberately broad:
# question-shaped prompts and workspace-domain terms both trigger; the score
# threshold does the real filtering (no hits >= threshold -> nothing
# injected). Skips procedural prompts (commits, confirmations, reruns) and
# very short prompts.
#
# Local-only, not federated: a federated variant was tried and reverted the
# same day. It found real cross-project true positives, but added latency to
# every prompt, and on prompts that named no project the local KB's own weak
# hits were displaced by topically-plausible but wrong-project content. Run
# rag/rag-query.sh (no --local) directly for federated search when needed.
#
# Design:
#   - Plain text to stdout becomes additional context per Claude Code hooks docs.
#   - Visible in transcript so the user can see what's being injected.
#   - Always exits 0; failures here must never block the user's prompt.

# shellcheck source=../rag/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/../rag/lib.sh"
cd "$HARNESS_KB_ROOT" 2>/dev/null || exit 0

INPUT="$(cat 2>/dev/null || true)"

PROMPT="$(echo "$INPUT" | "$HARNESS_PYTHON" -c "
import sys, json
try:
    d = json.loads(sys.stdin.read() or '{}')
    print(d.get('prompt', ''))
except Exception:
    print('')
" 2>/dev/null)"

if [ "${#PROMPT}" -lt 15 ]; then
  exit 0
fi

# Harness-generated prompts (agent completions, peer messages, stall-watch and
# cache keepalives) are not user questions.
case "$PROMPT" in
  *"-notification>"*|*"cross-session-message"*|*"SYSTEM NOTIFICATION"*|"[stall-watch]"*|*"[keepalive]"*|"[Cross-session"*|"<system-reminder"*)
    exit 0 ;;
esac

LOWER="$(echo "$PROMPT" | tr '[:upper:]' '[:lower:]')"

# Procedural skips: pure git ops, confirmations, retries.
case "$LOWER" in
  yes|no|ok|okay|fine|sure|"go ahead"|"sounds good"|"looks good")
    exit 0 ;;
  commit|push|"git commit"*|"git push"*|"stage "*|"git status"*|"git diff"*|"git log"*)
    exit 0 ;;
  rerun|"run it"|"run that"|"try again"|retry|"do it again")
    exit 0 ;;
esac

# Two trigger families:
#  1. question/decision shapes — most prompts that benefit from retrieval
#  2. workspace domains — add your own via HARNESS_RAG_KEYWORDS_EXTRA
KEYWORDS='why|how|what|when|where|who|which|status|state|current|history|happened'
KEYWORDS="$KEYWORDS"'|architecture|module|pattern|structure|design|decision|decided|adr|tradeoff|trade-off'
KEYWORDS="$KEYWORDS"'|runbook|setup|install|configure|deploy|remove|teardown'
KEYWORDS="$KEYWORDS"'|vendor|sdk|api|endpoint|webhook|anti-pattern'
KEYWORDS="$KEYWORDS"'|model|llm|agent|gateway|gpu|driver|crash'
# this harness itself
KEYWORDS="$KEYWORDS"'|rag|memory|memories|hook|hooks|index|embedding|claude\.md|skill|skills'
[ -n "${HARNESS_RAG_KEYWORDS_EXTRA:-}" ] && KEYWORDS="$KEYWORDS|$HARNESS_RAG_KEYWORDS_EXTRA"
KEYWORDS="\\b($KEYWORDS)\\b"

if ! echo "$LOWER" | grep -qE "$KEYWORDS"; then
  exit 0
fi

# rag-query.sh exits non-zero and writes nothing to stdout when the local
# index itself is missing/empty; that stderr is discarded here and the
# empty-output check below exits clean.
RAG_RAW="$("$HARNESS_HOME/rag/rag-query.sh" --local --json "$PROMPT" 2>/dev/null)"

if [ -z "$RAG_RAW" ]; then
  exit 0
fi

# Show up to 4 chunks >= MIN_SCORE, max 2 per parent doc, archive labeled and
# down-ranked in display order (similarity can't know recency).
FORMATTED="$(echo "$RAG_RAW" | "$HARNESS_PYTHON" -c "
import sys, json
from collections import Counter

# Score floor for bge-m3-gpu. A DERIVED value, not a constant: it was set at
# the midpoint of the gap between clearly-irrelevant probe queries' top
# scores and clearly-relevant queries' weakest top hits, on this corpus and
# model. bge-m3's scores are compressed compared with bge-small's, so the old
# floor did not carry over. Hard near-misses (plausible but wrong documents)
# land inside the gap: similarity alone can't separate them — that's the
# calling model's job, not the threshold's. Re-run the probe on any
# embedding-model or corpus change; don't carry the number forward blind.
MIN_SCORE = 0.50
ARCHIVE_PENALTY = 0.12

# Path resolution (chunk ID -> openable on-disk path) is computed ONCE, in
# rag/rag-query.sh, and shipped as the 'path' field on each --json record.
rows = []
for raw in sys.stdin:
    raw = raw.strip()
    if not raw:
        continue
    try:
        d = json.loads(raw)
    except Exception:
        continue
    score = float(d.get('score', 0))
    if score < MIN_SCORE:
        continue
    rows.append((score, d.get('id', '?'), d.get('content') or '', d.get('path', '')))

rows.sort(key=lambda r: r[0] - (ARCHIVE_PENALTY if r[1].startswith('archive/') else 0), reverse=True)

per_doc = Counter()
lines = []
for score, cid, content, where in rows:
    parent = cid.split('#')[0]
    per_doc[parent] += 1
    if per_doc[parent] > 2:
        continue
    tag = '  [HISTORICAL — archived]' if cid.startswith('archive/') else ''
    snippet = content.replace('\n', ' ')[:220]
    lines.append(f'  - {where}  (score {score:.2f}){tag}')
    lines.append(f'    {snippet}')
    lines.append('')
    if len(lines) >= 12:
        break

print('\n'.join(lines))
" 2>/dev/null)"

if [ -z "$FORMATTED" ]; then
  exit 0
fi

cat <<EOF

[RAG hook] Workspace-knowledge matches for this prompt — open the relevant files before answering; treat HISTORICAL hits as past state, never current. If none apply, say so explicitly and continue from code:

$FORMATTED
EOF

exit 0
