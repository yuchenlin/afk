#!/usr/bin/env bash
# Runs a local Apple Silicon MLX LLM server (`mlx_lm server`) for AFK Stage-2 Polish,
# with prefix KV caching enabled so repeat dictations stay sub-second (~260–600 ms on M4 Pro).
#
#   scripts/local-polish.sh [model]
#     default model: mlx-community/Qwen3-4B-Instruct-2507-4bit (~2.3 GB disk, ~1.5 GB RSS, best accuracy/speed)
#     lightweight:   mlx-community/Qwen3.5-2B-4bit (~1.2 GB disk, pass AFK_POLISH_DISABLE_THINKING=1)
#
# Point AFK → Settings → Cleanup (Polish) → Ollama (local):
#   Server: http://127.0.0.1:8180/v1
#   Model:  mlx-community/Qwen3-4B-Instruct-2507-4bit
set -euo pipefail

MODEL="${1:-${AFK_POLISH_MODEL:-mlx-community/Qwen3-4B-Instruct-2507-4bit}}"
HOST="${AFK_POLISH_HOST:-127.0.0.1}"
PORT="${AFK_POLISH_PORT:-8180}"
# 640 MB holds both Chinese+English and English-only system prompt KV caches simultaneously.
CACHE_BYTES="${AFK_POLISH_CACHE_BYTES:-671088640}"
CACHE_SIZE="${AFK_POLISH_CACHE_SIZE:-4}"

VENV="$HOME/Library/Application Support/AFK/asr-venv"
if [ ! -x "$VENV/bin/python" ]; then
    echo "Creating MLX virtual environment at $VENV…"
    PY="$(command -v python3.13 || command -v python3)"
    if command -v uv >/dev/null 2>&1; then
        uv venv --python "$PY" "$VENV"
    else
        "$PY" -m venv "$VENV"
    fi
fi

if ! "$VENV/bin/python" -c "import mlx_lm" >/dev/null 2>&1; then
    echo "Installing mlx-lm into $VENV…"
    if command -v uv >/dev/null 2>&1; then
        uv pip install --python "$VENV/bin/python" mlx-lm
    else
        "$VENV/bin/pip" install --upgrade pip mlx-lm
    fi
fi

ARGS=(
    -m mlx_lm server
    --model "$MODEL"
    --host "$HOST"
    --port "$PORT"
    --temp 0.0
    --prompt-cache-size "$CACHE_SIZE"
    --prompt-cache-bytes "$CACHE_BYTES"
)

if [ "${AFK_POLISH_DISABLE_THINKING:-0}" = "1" ]; then
    ARGS+=(--chat-template-args '{"enable_thinking":false}')
elif [ -n "${AFK_POLISH_CHAT_TEMPLATE_ARGS:-}" ]; then
    ARGS+=(--chat-template-args "$AFK_POLISH_CHAT_TEMPLATE_ARGS")
fi

echo "Starting AFK local Polish server on http://$HOST:$PORT/v1 (model=$MODEL)…"
exec "$VENV/bin/python" "${ARGS[@]}"
