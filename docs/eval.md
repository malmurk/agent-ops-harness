# Evaluation write-up

What was measured on the live harness, how, and what it does and doesn't show. Every result number here comes from the verified results the owner keeps for this harness. Nothing is extrapolated. (0.50 is a configuration value, not a result.)

## 1. Retrieval quality: bge-small (CPU) → bge-m3 (GPU) + section chunking

**Setup.** A fixed query set written against the real knowledge base, each query with a verified target document, including a Romanian/Russian subset. The same set was run before and after the change, on the live index (the scratch-index scores were cross-checked against the live system). The "after" numbers include both the model swap and a chunker fix that landed the same day.

**Metrics.** recall@1 (target is the top hit), MRR (mean reciprocal rank of the target).

| Metric | bge-small-en-v1.5 (before) | bge-m3-gpu + chunker fix (after) |
|---|---|---|
| recall@1 | 0.467 | **0.733** |
| MRR | 0.598 | **0.771** |
| recall@1, RO/RU queries | 0.20 | **0.60** |

**Chunker bug.** A splitter only broke over-long sections on blank lines, so a bullet list (lines joined by single newlines) sailed through as one oversized chunk, and one indexer had no chunking at all and stored whole-file blobs. After the fix (paragraph → line → hard-cut cascade, one vector per `##` section with a breadcrumb; `rag/index-docs.sh`), a buried-content query's target moved from **rank 32 to rank 1**.

**Caveats.**
- The query set is small and hand-built by the same person who wrote the corpus. Treat the deltas as directional, not as a benchmark.
- The score floor for auto-injection (0.50) favours recall. At that floor some injected chunks are off-topic: embedding similarity alone does not separate plausible-but-wrong documents, so the calling model is told to judge relevance.
- One Russian query still misses on both models. That looks like a corpus or reranker gap.

## 2. Latency

| Path | Before | After |
|---|---|---|
| Federated query, all spokes (warm) | 12.5 s | **3.0 s** |
| Reindex after a docs edit | 67 s (full rebuild) | **11.5 s** (incremental) |

- "Before" for the query is the already-parallelized CPU version: each spoke paid a cold Python + torch model load. "After" is a resident GPU server; residency, not raw GPU speed, removes most of the cost.
- The reindex speedup comes from the incremental indexer: a content-hash manifest, re-embedding only changed files, and an explicit stale-ID delete pass.
- Single machine, one consumer AMD GPU (Vulkan backend), Windows + Git Bash. Not measured anywhere else.

## 3. Token spend and the zero-token router

**Analysis.** All local Claude Code transcripts in the analysis window, **7.7B tokens**, were broken down by cost component. **96% of tokens were cache re-reads of context**, not generation. That reframed the problem: the window is drained by long-lived contexts, idle-cache rewrites and subagent overhead, not by thinking. It drove the token-hygiene rules in `skills/orchestrating-agents/SKILL.md` and the cache TTL settings.

**Router.** Per-subagent model/effort routing is done by deterministic regexes in a Claude Code mod (`router/`), so the routing itself costs zero tokens. **183 routing decisions** have been logged (agent type, level, model, effort, reason, what changed).

**What this does not show.** The decision count is usage, not accuracy: no labelled set of "correct" routes exists, and no before/after spend comparison is claimed here. The unit tests (`router/tests/route.test.ts`) pin the rules' behaviour, not their real-world quality.

## Reproducing

- Retrieval: build an index with `rag/index-docs.sh --full`, then run your own query set through `rag/rag-query.sh --json` and score the rank of each target `id`. The original query set references private documents and is not published.
- Latency: `time rag/rag-query.sh "<query>"` with the server warm (`gpu-embed/start-server.ps1` already run), and `time rag/index-docs.sh` after touching one doc.
- Router: `claude plugin test router` (pure tests, no network).
