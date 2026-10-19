# Docs RAG embeddings: bge-small (CPU) → bge-m3 on the local GPU via llama.cpp/Vulkan

**Status:** Accepted
**Date:** 2026-07-27
**Deciders:** Cătălin Friptu + Claude

> All federated knowledge bases move together from `bge-small-en-v1.5` (CPU, sentence-transformers) to `bge-m3-gpu`: bge-m3 FP16 served by a resident `llama-server` (llama.cpp, Vulkan) on the local AMD GPU, reached through a small `llm` plugin. Better recall, far better Romanian/Russian recall, and much lower query latency. The cost is a new always-on local process.

## Context

- The docs RAG (`rag/`) is plain-vector search with the `llm` CLI over per-project SQLite embedding DBs, federated at query time. It is local, needs no API key and costs nothing per query.
- Two weaknesses showed up in daily use:
  - **Latency.** Every `llm similar` call loaded a Python + torch model from cold, so a federated query took seconds even after parallelising the spokes.
  - **Language.** `bge-small-en-v1.5` is English-only. Romanian and Russian queries succeeded only on literal token overlap with the documents.
- No local text generation is allowed on this machine (the GPU is too small for useful LLMs). Embedding inference is a different class of workload, but a resident GPU process is a new dependency and needed an explicit decision.
- An eval on a fixed query set with verified target documents compared the two models before migrating (method and numbers: `docs/eval.md`).

## Decision

1. **Model:** `bge-m3`, FP16 GGUF, served by `llama-server --embedding` with the Vulkan backend. Registered in `llm` as `bge-m3-gpu` by `gpu-embed/llm-plugin/`. No instruction prefix (bge-m3 doesn't use one).
2. **All spokes migrate together.** `rag-query.sh` compares one query embedding against every spoke's vectors, so mixed models or dimensions are meaningless. Every federated KB reindexes to `bge-m3-gpu` in the same change, or none does.
3. **Mixed-dimension guard.** `llm`'s `Collection` silently ignores `--model` on an existing collection and keeps whichever model created it. An unguarded incremental run after a model swap would quietly write new-model vectors next to old ones. `rag/index-docs.sh` now reads the stored `collections.model` and forces a full rebuild (into a sidecar DB, then `mv`) on any mismatch.
4. **Server lifecycle:** `rag-query.sh` and `index-docs.sh` health-probe the server and auto-start it with `gpu-embed/start-server.ps1` on a miss. The launcher is single-instance-guarded and the server idles to sleep and wakes quickly, so auto-start is low-risk. If start fails, the scripts exit 1 with the manual command: no hang, no silent empty result. `stop-server.ps1` also sweeps orphaned server processes.
5. **Score floor re-derived, not carried over.** bge-m3's similarity scores are compressed compared with bge-small's. The auto-injection floor in `hooks/user-prompt-rag.sh` was re-measured on the new index with clearly-relevant, clearly-irrelevant and hard near-miss probe queries, and set to 0.50, the midpoint of the gap between them. Near-misses land inside the gap on both models: the floor filters noise, not plausible-but-wrong content.
6. **Rollback is one step per KB:** each pre-migration `embeddings.db` (and the local chunk manifest) was copied to a `.bge-small.bak` file before reindexing.

## Consequences

**We commit to:**
- All federated spokes stay on the same embedding model at all times. Never migrate one without the others.
- The resident `llama-server` is embedding infrastructure only. It never generates text.
- Re-deriving the score floor from a probe set on any future model or corpus change.

**We rule out (without a follow-up ADR):**
- CPU-hosted bge-m3 or similar multilingual models: they kept the cold-load latency problem.
- Falling back to zero vectors or CPU when the server is down. The plugin raises instead, because a wrong-but-present vector poisons an index silently.

## Alternatives considered

- **Stay on bge-small:** rejected. It is weaker on recall and fails on Romanian/Russian queries.
- **Other multilingual embedders on CPU:** rejected on latency.
- **A hosted embedding API:** rejected. It adds a key, a bill and a network dependency to every reindex, and the local GPU is idle most of the time.
- **ROCm instead of Vulkan:** not needed for an embedding server. Vulkan was already the working llama.cpp backend on this GPU.

## Revisit when

- The server becomes a stability or resource problem (crashes, VRAM pressure from other GPU work).
- A query class keeps missing on bge-m3 (a residual Russian miss looks like a corpus or reranker gap, not a model one).
- A spoke is added that can't run the same model.
