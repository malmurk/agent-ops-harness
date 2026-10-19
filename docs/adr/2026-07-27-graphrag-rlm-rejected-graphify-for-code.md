# GraphRAG and RLM rejected for docs; Graphify kept as a manual code CLI; RAG query parallelized

**Status:** Accepted
**Date:** 2026-07-27
**Deciders:** Cătălin Friptu + Claude

> Docs RAG stays plain-vector, federated, local, zero cost per query: no GraphRAG, no RLM harness (Claude Code's subagents already are one). Graphify adopted as an occasional manual CLI for codebase blast-radius questions only, not installed into the harness. `rag-query.sh` parallelized across spokes.

## Context

Two questions came up together: does "Graphify" beat the existing docs RAG, and should every RAG switch to it? And could RLMs (Recursive Language Models) be built here with a cheap model as the reasoning layer? Researched with parallel subagents (web research plus hands-on benchmarking).

## Decision

**1. Do not replace the docs RAG with Graphify or any GraphRAG.**
Graphify (PyPI `graphifyy`, CLI `graphify`) is a codebase knowledge-graph CLI: a tree-sitter AST pass writes `graphify-out/graph.json`, with no DB service. That is a category mismatch with document retrieval. The GraphRAG family (Microsoft GraphRAG, LightRAG, nano-graphrag, RAGFlow, Neo4j GraphRAG) meters indexing through an LLM at a large multiple of plain-embedding cost, repeated on every reindex. The Stop hook reindexes on every docs change, so that turns a free operation into a recurring bill. RAGFlow also needs Docker plus several database services, and Neo4j GraphRAG needs a running Neo4j. The paper "UnWeaving the knots of GraphRAG" (arXiv 2603.29875) finds standard vector RAG often matches or beats GraphRAG at far lower complexity. An independent Graphify review recommends skipping it for small, well-documented services, which describes this workspace. The current RAG was measured healthy, and a multi-hop test surfaced both source docs in the top results: retrieval works, and synthesis is correctly left to the calling LLM. The real gap is aggregation ("how many ADRs in July"), which no graph index fixes either. That is a shell command.

**2. Do not build an RLM harness: Claude Code's subagents already are one.**
An RLM (arXiv 2512.24601) holds context as a variable in a Python REPL and recursively calls cheap sub-models over slices. The gains on long-context benchmarks are real. But Claude Code's Agent tool is already a depth-1 RLM (root session, cheap subagents over context slices, root aggregates), and subagent spend draws from the existing subscription quota. The reference implementations call provider APIs directly with raw API keys, which bypasses the subscription for per-token billing: a downgrade, not an upgrade. Depth above 1 is harmful: an independent reproduction (arXiv 2603.02615) found large latency growth, exponential cost and accuracy below a plain LLM on simple retrieval. RLM fits a large *unindexed* blob (a huge log, a raw transcript). This corpus already has an index.

**3. Adopt Graphify for code only, as a manual CLI; do not wire it into the harness.**
Measured hands-on, offline (`graphify extract . --code-only`, no API key, no LLM calls) on a TypeScript app and a Python app; both runs respected `.gitignore`. It wins over ripgrep on transitive blast-radius queries: `graphify affected <node>` returns the whole caller chain in one command where ripgrep needs a chained grep per hop. It loses on "who calls X": it creates no nodes for calls inside anonymous callbacks, so everything inside `it(() => ...)` is an invisible edge. Footgun: `graphify explain "<name>"` fuzzy-matched the wrong node with no collision warning, so use exact node IDs. Where it does emit edges, sampled callers matched the source exactly, and it declined to fabricate an edge for a runtime-constructed `new Worker(new URL(...))`. Verdict: marginal. Keep it as an occasional manual command. Deliberately **not installed**: `graphify claude install` writes a section into the project's CLAUDE.md and rewrites a PreToolUse hook into `.claude/settings.json` that intercepts Bash|Grep|Read|Glob. A third-party tool rewriting the harness config and the safety-critical settings file violates this workspace's rules.

**4. Parallelize the federated RAG query.**
The perceived slowness was sequential model loads, one per spoke, not retrieval work. `rag/rag-query.sh` now runs each spoke's `llm similar` as a background job into a per-spoke temp file, then `wait`s. The merge reads the files in fixed spoke order, so warnings, exit codes and ordering stay deterministic regardless of completion order. `mktemp -d` plus `trap ... EXIT INT TERM` keeps cleanup safe against concurrent runs (Stop hook and a manual query overlapping). Verified identical stdout across plain, `--json`, `--verbose` and `--local`, plus identical exit codes. Both failure paths were tested live: a spoke DB missing gives a stderr WARNING, exit 0 and results from the remaining spokes; the local DB missing gives exit 1 with the run-the-indexer message. The parallel federated query took 12.5 s, the baseline later cut to 3.0 s warm by the GPU embedding migration (`2026-07-27-bge-m3-gpu-embeddings.md`).

## Consequences

**We commit to:**
- Docs RAG stays plain-vector and federated. Only the query path got faster; the architecture is unchanged.
- Graphify stays a manual, un-wired CLI for occasional blast-radius questions. Never `graphify claude install`.
- RLM stays unimplemented. Claude Code's native Agent tool is the depth-1 RLM in use.

**We rule out (without a follow-up ADR):**
- Any GraphRAG variant for docs retrieval.
- Installing any RLM harness that authenticates with raw provider API keys instead of the subscription.
- Trusting `graphify` call-graph output for "who calls X" without a ripgrep cross-check.
- Trusting a `graphify explain "<name>"` fuzzy match without checking for node-ID collisions first.

## Alternatives considered

- **GraphRAG variants for docs:** rejected. LLM-metered indexing repeats on every reindex, and several need a running DB service the workspace doesn't have.
- **Graphify as the docs RAG:** rejected. It's a codebase AST tool, not a document indexer: a category mismatch, not a quality gap.
- **An RLM harness as a cheap-reasoning layer:** rejected. It bypasses the subscription (direct API billing), and depth above 1 measured harmful in an independent reproduction.
- **`graphify claude install` (auto-wired hook + CLAUDE.md edit):** rejected. It rewrites `.claude/settings.json` PreToolUse hooks and intercepts Bash|Grep|Read|Glob unconditionally.

## Revisit when

- A task involves one giant unstructured, unindexed blob with no existing index. That is RLM's actual fit.
- Graphify fixes the anonymous-callback blind spot. Then re-benchmark "who calls X" against ripgrep.
- The docs corpus grows enough that federated query time regresses, or per-edit LLM indexing becomes affordable at this scale. Then reopen GraphRAG.
