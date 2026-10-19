# gpu-embed — local bge-m3 embedding server

A resident `llama-server` (llama.cpp, Vulkan backend) serves bge-m3 embeddings on the local GPU. The `llm` CLI reaches it through a small plugin, so the RAG scripts keep using `llm embed-multi` / `llm similar` unchanged. Built and tested on an AMD Radeon RX 9070 under Windows.

## What's here

| File | Role |
|---|---|
| `start-server.ps1` | Starts the server if `/health` doesn't answer. Single-instance guard (PID file plus health probe), idle-sleep so it frees GPU compute while nothing is querying. |
| `stop-server.ps1` | Stops it and sweeps orphaned `llama-server.exe` processes still holding the model. |
| `llm-plugin/` | `llm` plugin registering the embedding model `bge-m3-gpu`. One HTTP request per batch, and a hard error (never zeros or a CPU fallback) when the server is missing. |

## What's not here (bring your own)

No binaries and no model weights ship in this repo.

1. A llama.cpp **Windows Vulkan** release build. Unpack it so that `gpu-embed/llama-vulkan/llama-server.exe` exists, or point `HARNESS_LLAMA_SERVER` at it.
2. **bge-m3** as an FP16 GGUF at `gpu-embed/models/bge-m3-FP16.gguf`, or point `HARNESS_EMBED_GGUF` at it.
3. The plugin: `llm install -e gpu-embed/llm-plugin` (editable install into the same Python that runs `llm`).

Check it with `llm embed -m bge-m3-gpu -c "hello"` after starting the server.

## Notes

- bge-m3 needs no instruction prefix (unlike the bge v1.5 family).
- The scripts in `rag/` health-probe the server and start it on a miss. If it can't start, they exit 1 with the manual command. They never return an empty result.
- The server only produces embeddings. No text generation runs locally.
