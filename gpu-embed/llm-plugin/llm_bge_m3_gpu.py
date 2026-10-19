"""llm embedding plugin: routes to a local bge-m3 GPU embedding server.

The server is `llama-server --embedding` (llama.cpp, Vulkan backend) serving a
bge-m3 FP16 GGUF on a local GPU. See ../start-server.ps1 for the launcher and
../../docs/adr/ for why bge-m3 replaced bge-small.

Model id: "bge-m3-gpu" (no instruction prefix needed for bge-m3).
Configuration: HARNESS_EMBED_HOST (default localhost), HARNESS_EMBED_PORT
(default 8981).
"""
import json
import os
import socket
import urllib.error
import urllib.request

import llm

SERVER_HOST = os.environ.get("HARNESS_EMBED_HOST") or "localhost"
if SERVER_HOST == "localhost":
    # urllib tries ::1 first and, on Windows, a refused IPv6 connect costs seconds
    # per request; llama-server listens on IPv4 loopback only.
    SERVER_HOST = socket.gethostbyname("localhost")
SERVER_PORT = int(os.environ.get("HARNESS_EMBED_PORT") or "8981")
SERVER_URL = f"http://{SERVER_HOST}:{SERVER_PORT}/v1/embeddings"
LLAMA_MODEL_NAME = "bge-m3"  # the --alias llama-server was started with; cosmetic in the request body
START_CMD = "powershell -NoProfile -ExecutionPolicy Bypass -File <HARNESS_HOME>\\gpu-embed\\start-server.ps1"


class BgeM3GpuModel(llm.EmbeddingModel):
    model_id = "bge-m3-gpu"
    # Sent as one HTTP request per embed_batch call; embed_multi() chunks
    # a larger stream into calls of this size so a big `embed-multi` run
    # doesn't blow past llama-server's configured context/batch window.
    batch_size = 64

    def embed_batch(self, items):
        texts = list(items)
        payload = json.dumps({"model": LLAMA_MODEL_NAME, "input": texts}).encode("utf-8")
        req = urllib.request.Request(
            SERVER_URL, data=payload, headers={"Content-Type": "application/json"}
        )
        try:
            with urllib.request.urlopen(req, timeout=120) as resp:
                body = json.loads(resp.read())
        except OSError as e:
            # Covers connection-refused, timeout, DNS, and HTTPError (all OSError
            # subclasses) — i.e. every "server isn't there" case. Never fall back
            # to zeros or CPU: a wrong-but-present vector would poison an index
            # silently, so this must be loud instead.
            raise RuntimeError(
                f"bge-m3-gpu embedding server unreachable at {SERVER_URL}: {e}. "
                f"Start it with: {START_CMD}"
            ) from e
        except json.JSONDecodeError as e:
            raise RuntimeError(
                f"bge-m3-gpu embedding server at {SERVER_URL} returned a non-JSON "
                f"response ({e}). Check server-err.log next to start-server.ps1."
            ) from e

        if "data" not in body:
            raise RuntimeError(
                f"bge-m3-gpu embedding server at {SERVER_URL} returned an unexpected "
                f"response (no 'data' field): {body}"
            )

        ordered = sorted(body["data"], key=lambda d: d["index"])
        if len(ordered) != len(texts):
            raise RuntimeError(
                f"bge-m3-gpu embedding server returned {len(ordered)} vectors for "
                f"{len(texts)} input texts — refusing to return misaligned results."
            )
        return [d["embedding"] for d in ordered]


@llm.hookimpl
def register_embedding_models(register):
    register(BgeM3GpuModel())
