#!/usr/bin/env bash
# Runs a local Qwen3-ASR (Apple Silicon MLX) speech-to-text server for AFK.
# Excels at Chinese-English code-switching and supports hotword lists >100 terms.
#
#   scripts/local-qwen-asr.sh [model]
#     default model: mlx-community/Qwen3-ASR-1.7B-8bit (~2.3 GB RAM, best Chinese/English accuracy + hotwords)
#     low-RAM 4-bit: mlx-community/Qwen3-ASR-1.7B-4bit (~1.1 GB RAM; slightly more homophone drift with hotwords)
#     lightweight:   mlx-community/Qwen3-ASR-0.6B-8bit (~0.7 GB RAM, fastest)
#
# Point AFK → Settings → Speech-to-text → Custom (OpenAI-compatible):
#   Server: http://127.0.0.1:8179/v1
#   Model:  mlx-community/Qwen3-ASR-1.7B-8bit
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
export AFK_QWEN_ASR_MODEL="${1:-${AFK_QWEN_ASR_MODEL:-mlx-community/Qwen3-ASR-1.7B-8bit}}"
export AFK_QWEN_ASR_PORT="${AFK_QWEN_ASR_PORT:-8179}"

VENV="$HOME/Library/Application Support/AFK/asr-venv"
if [ ! -x "$VENV/bin/python" ]; then
    echo "Creating MLX virtual environment at $VENV…"
    PY="$(command -v python3.13 || command -v python3)"
    if command -v uv >/dev/null 2>&1; then
        uv venv --python "$PY" "$VENV"
        uv pip install --python "$VENV/bin/python" mlx-audio fastapi uvicorn python-multipart
    else
        "$PY" -m venv "$VENV"
        "$VENV/bin/pip" install --upgrade pip mlx-audio fastapi uvicorn python-multipart
    fi
fi

exec "$VENV/bin/python" "$ROOT/scripts/local-qwen-asr.py"
