# agent-ops-harness

The harness I run around Claude Code on my own machine: lifecycle hooks, a federated docs RAG on my own GPU, an orchestration skill, an implementation agent, and the decision records behind them. It is a curated, scrubbed extract of a personal operations workspace. These are the actual scripts, made path-configurable. Nothing here is a demo written for the repo.

> Personal-scale software: one user, one Windows machine, one AMD GPU. Read it as a reference implementation, not a product.

## What's inside

| Path | What it does |
|---|---|
| `hooks/` | Claude Code hooks: session-start state print, per-prompt RAG injection, a read-only guard for archived docs, a Stop hook that reindexes only when docs or memory changed. `settings.example.json` registers them. |
| `rag/` | `index-docs.sh` (incremental, section-chunked, mixed-model guard), `rag-query.sh` (federated, parallel, provenance + freshness labels, `--json`), `lib.sh` (shared config/helpers), `spokes.example.conf`. |
| `gpu-embed/` | `llama-server` (llama.cpp, Vulkan) launcher/stopper for bge-m3 embeddings, plus the `llm` plugin that routes `bge-m3-gpu` to it. |
| `router/` | **Retired 2026-10-20, kept for reference.** `model-router`, a Claude Code mod that picked model + effort for every subagent with deterministic rules, plus its unit tests. Its own log showed it saved nothing, so it no longer runs. |
| `skills/orchestrating-agents/` | When to delegate, to whom, on which model; brief format; token hygiene; verification-by-consequence. |
| `agents/builder.md` | The implementation subagent definition. |
| `docs/adr/` | Sample decision records: the bge-m3 GPU migration, GraphRAG/RLM rejected, model routing (since retired), and the template. |
| `docs/eval.md` | How the numbers below were measured, and their limits. |

## Architecture

```mermaid
flowchart LR
    U([User prompt]) --> H1[UserPromptSubmit<br/>user-prompt-rag.sh]
    H1 -->|--local --json| Q[rag-query.sh]
    Q -->|llm similar, per spoke, parallel| DB1[(local KB<br/>.llm/embeddings.db)]
    Q -.->|federated mode| DB2[(other projects'<br/>embeddings.db, read-only)]
    Q -->|embed query| S[llama-server --embedding<br/>bge-m3 FP16, Vulkan GPU]
    H1 -->|hits above score floor| C[Claude Code session]
    C -->|Edit / Write| G[pre-edit-archive-guard.sh]
    C -->|turn ends| H4[Stop: stop-reindex-docs.sh]
    H4 -->|docs or memory changed| I[index-docs.sh<br/>incremental]
    I -->|llm embed-multi| S
    I --> DB1
```

Docs are Markdown under `<kb>/docs/` plus Claude Code's auto-memory directory for the project. Each `##` section becomes one vector with a `title > heading` breadcrumb. Every knowledge base keeps its own index; federation happens only at query time.

## Results

Measured on the live system. Method and caveats are in [`docs/eval.md`](docs/eval.md).

| What | Before | After |
|---|---|---|
| Retrieval recall@1 (bge-small CPU → bge-m3 GPU + chunker fix) | 0.467 | **0.733** |
| Retrieval MRR | 0.598 | **0.771** |
| Romanian/Russian query recall@1 | 0.20 | **0.60** |
| Buried-content query, rank of target (chunker fix) | 32 | **1** |
| Federated query latency, warm | 12.5 s | **3.0 s** |
| Reindex after a docs edit (full rebuild → incremental) | 67 s | **11.5 s** |

- Federation spans this workspace plus my active project repos; the count changes as projects start and stop. Prompt-time injection searches only the local knowledge base; federated search is a manual `rag-query.sh` call.
- A transcript analysis of 7.7B tokens found 96% were cache re-reads, not generation. That led to the token-hygiene rules in the orchestration skill.

## How to run

Prerequisites: Windows with Git Bash, Python 3 with [`llm`](https://llm.datasette.io/) (`pip install --user llm`), `curl`, PowerShell, a GPU with a Vulkan driver, and Claude Code.

```bash
git clone <this repo> agent-ops-harness && cd agent-ops-harness
cp harness.env.example harness.env      # set HARNESS_KB_ROOT, HARNESS_MEMORY_DIR, ...
cp rag/spokes.example.conf rag/spokes.conf   # optional: other projects to federate

# 1. Embedding server (bring your own llama.cpp Vulkan build + bge-m3 GGUF; see gpu-embed/README.md)
llm install -e gpu-embed/llm-plugin
powershell -NoProfile -ExecutionPolicy Bypass -File gpu-embed/start-server.ps1

# 2. Index and query
rag/index-docs.sh --full
rag/rag-query.sh "why did we pick bge-m3"
rag/rag-query.sh --local --json "model routing rules"

# 3. Hooks: merge hooks/settings.example.json into <kb>/.claude/settings.json,
#    replacing <HARNESS_HOME> with this repo's absolute path.
```

Skills and agents install by copying: `skills/orchestrating-agents/` to `~/.claude/skills/`, and `agents/builder.md` to `~/.claude/agents/`.

### Configuration

Paths are never hard-coded. Every script reads `harness.env` (gitignored) and environment variables, with defaults:

| Variable | Default | Meaning |
|---|---|---|
| `HARNESS_KB_ROOT` | `$CLAUDE_PROJECT_DIR`, else cwd | workspace whose `docs/` is indexed |
| `HARNESS_MEMORY_DIR` | unset (docs only) | Claude Code auto-memory dir to index as `memory/` |
| `HARNESS_SPOKES_FILE` | `rag/spokes.conf` | extra read-only knowledge bases |
| `HARNESS_EMBED_MODEL` | `bge-m3-gpu` | `llm` embedding model id |
| `HARNESS_EMBED_HOST` / `_PORT` | `localhost` / `8981` | embedding server |
| `HARNESS_GPU_EMBED_DIR` | `gpu-embed/` | launcher, binary and model location |
| `HARNESS_ARCHIVE_DIR` | `docs/archive` | path the edit guard blocks |
| `HARNESS_RAG_KEYWORDS_EXTRA` | empty | extra trigger words for prompt injection |

## Design choices worth stealing

- **Fail loudly, never empty.** A missing or empty index is an error, not "no results". An empty result reads to the model as "nothing documented".
- **One source of truth for paths.** `rag-query.sh --json` resolves every chunk to an openable path; consumers read that field instead of re-deriving it.
- **Guard the silent corruption.** `llm` ignores `--model` on an existing collection, so the indexer checks the stored model and forces a clean rebuild on mismatch.
- **Hooks that block are hooks that work.** The archive guard exits 2. A prose rule is skipped under pressure; an exit code isn't.
- **Thresholds are derived values.** The RAG score floor was re-measured on the new model instead of carried over.
- **Retire what doesn't pay.** The model router was removed once its own log showed no savings; the code stays in `router/` as a record, not as a recommendation.

## Honest limits

- **Personal scale.** One user, a small Markdown corpus, one machine. No multi-user story, no service, no auth.
- **Windows + Git Bash only, as tested.** The bash is POSIX-ish but calls `powershell.exe`, `cygpath` and Windows-style Python paths. Linux/macOS would need a different server launcher.
- **AMD + Vulkan.** The embedding server was tuned for a consumer AMD GPU through llama.cpp's Vulkan backend. Other GPUs should work with the matching llama.cpp build, but haven't been tested.
- **Small eval.** The retrieval query set is small and hand-built by the corpus author. See `docs/eval.md`.
- **`router/` and parts of `docs/eval.md` and the model-routing ADR describe the retired router** as it was in October 2026; they are history, not current state.
- **Partial extract.** Other workspace pieces (a cache keep-alive mod, project-specific reviewer agents, scheduled checks) are referenced in the ADRs but not included.

## License

MIT, see [LICENSE](LICENSE).
