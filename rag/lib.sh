#!/usr/bin/env bash
# Shared config + helpers for the RAG scripts and hooks. Source it; don't run it.
#
# Resolution order for every setting: harness.env (if present) > environment >
# built-in default. See harness.env.example at the repo root.

HARNESS_HOME="${HARNESS_HOME:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
if [ -f "$HARNESS_HOME/harness.env" ]; then
  set -a
  # shellcheck disable=SC1091
  . "$HARNESS_HOME/harness.env"
  set +a
fi

HARNESS_KB_ROOT="${HARNESS_KB_ROOT:-${CLAUDE_PROJECT_DIR:-$PWD}}"
HARNESS_KB_NAME="${HARNESS_KB_NAME:-hub}"
HARNESS_MEMORY_DIR="${HARNESS_MEMORY_DIR:-}"
HARNESS_SPOKES_FILE="${HARNESS_SPOKES_FILE:-$HARNESS_HOME/rag/spokes.conf}"
HARNESS_EMBED_MODEL="${HARNESS_EMBED_MODEL:-bge-m3-gpu}"
HARNESS_EMBED_HOST="${HARNESS_EMBED_HOST:-localhost}"
HARNESS_EMBED_PORT="${HARNESS_EMBED_PORT:-8981}"
HARNESS_GPU_EMBED_DIR="${HARNESS_GPU_EMBED_DIR:-$HARNESS_HOME/gpu-embed}"
HARNESS_PYTHON="${HARNESS_PYTHON:-python}"
export HARNESS_HOME HARNESS_KB_ROOT HARNESS_KB_NAME HARNESS_MEMORY_DIR \
  HARNESS_SPOKES_FILE HARNESS_EMBED_MODEL HARNESS_EMBED_HOST HARNESS_EMBED_PORT \
  HARNESS_GPU_EMBED_DIR HARNESS_PYTHON
export PYTHONIOENCODING=utf-8

# `llm` is often installed with `pip install --user`; its Scripts dir isn't
# always on PATH in a fresh Git Bash shell. Self-heal common locations.
harness_heal_llm_path() {
  command -v llm >/dev/null 2>&1 && return 0
  local candidate
  for candidate in \
    "${APPDATA:+$(cygpath -u "$APPDATA" 2>/dev/null || echo "$APPDATA")}"/Python/Python3*/Scripts \
    "$HOME"/AppData/Roaming/Python/Python3*/Scripts \
    "$HOME/.local/bin"; do
    if [[ -x "$candidate/llm.exe" || -x "$candidate/llm" ]]; then
      export PATH="$candidate:$PATH"
      return 0
    fi
  done
  return 1
}

# Health-probe the embedding server and auto-start it on a miss
# (single-instance-safe; start-server.ps1 refuses to spawn a second one).
# A cold or sleeping server must fail loudly, never look like "no results".
harness_ensure_embed_server() {
  local caller="$1"
  local health="http://$HARNESS_EMBED_HOST:$HARNESS_EMBED_PORT/health"
  if curl -s -m 2 -o /dev/null "$health" 2>/dev/null; then
    return 0
  fi
  local script="$HARNESS_GPU_EMBED_DIR/start-server.ps1"
  local winscript
  winscript="$(cygpath -w "$script" 2>/dev/null || echo "$script")"
  echo "$caller: $HARNESS_EMBED_MODEL embedding server not responding — starting it..." >&2
  local windir
  windir="$(cygpath -w "$HARNESS_GPU_EMBED_DIR" 2>/dev/null || echo "$HARNESS_GPU_EMBED_DIR")"
  if ! HARNESS_GPU_EMBED_DIR="$windir" powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$winscript" 1>&2; then
    echo "FATAL: $HARNESS_EMBED_MODEL embedding server failed to start. Start manually: powershell -NoProfile -ExecutionPolicy Bypass -File \"$winscript\"  (then check server-err.log next to it)" >&2
    return 1
  fi
}
