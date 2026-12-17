#!/usr/bin/env python3
"""Local OpenAI-compatible Qwen3-ASR server (Apple Silicon MLX) for AFK.

Serves `POST /v1/audio/transcriptions` and `GET /v1/models` on 127.0.0.1 so AFK's
Custom (OpenAI-compatible) speech provider works out of the box with hotword support
and no 100-keyterm cloud limit.
"""

from __future__ import annotations

import logging
import os
import tempfile
import threading
import time
import wave
from typing import Optional

import mlx.core as mx
import uvicorn
from fastapi import FastAPI, File, Form, HTTPException, UploadFile
from mlx_audio.stt import load_model

logging.basicConfig(
    level=logging.INFO,
    format="%(asctime)s [qwen-asr] %(levelname)s %(message)s",
)
log = logging.getLogger("qwen-asr")

MODEL_ID = os.environ.get("AFK_QWEN_ASR_MODEL", "mlx-community/Qwen3-ASR-1.7B-8bit")
HOST = os.environ.get("AFK_QWEN_ASR_HOST", "127.0.0.1")
PORT = int(os.environ.get("AFK_QWEN_ASR_PORT", "8179"))

app = FastAPI(title="AFK Local Qwen3-ASR")
_lock = threading.Lock()
_model = None


def _parse_hotwords(prompt: Optional[str]) -> Optional[list[str]]:
    if not prompt:
        return None
    seen: set[str] = set()
    words: list[str] = []
    for raw in prompt.replace("\n", ",").split(","):
        term = raw.strip()
        if not term:
            continue
        low = term.lower()
        if low not in seen:
            seen.add(low)
            words.append(term)
    return words or None


def _load_and_warmup() -> None:
    global _model
    t0 = time.time()
    log.info("Loading %s ...", MODEL_ID)
    _model = load_model(MODEL_ID)
    log.info("Model loaded in %.2fs; warming up Metal kernels...", time.time() - t0)
    with tempfile.NamedTemporaryFile(suffix=".wav", delete=False) as tmp:
        wav_path = tmp.name
    try:
        with wave.open(wav_path, "wb") as wf:
            wf.setnchannels(1)
            wf.setsampwidth(2)
            wf.setframerate(16000)
            wf.writeframes(b"\x00\x00" * 8000)
        with _lock:
            _ = _model.generate(wav_path, temperature=0.0)
            mx.clear_cache()
        log.info("Ready on http://%s:%d/v1 (total startup %.2fs)", HOST, PORT, time.time() - t0)
    finally:
        try:
            os.unlink(wav_path)
        except OSError:
            pass


@app.get("/health")
def health():
    return {"status": "ok", "model": MODEL_ID, "ready": _model is not None}


@app.get("/v1/models")
def list_models():
    return {
        "object": "list",
        "data": [{"id": MODEL_ID, "object": "model", "owned_by": "local-mlx"}],
    }


@app.post("/v1/audio/transcriptions")
async def transcribe(
    file: UploadFile = File(...),
    model: Optional[str] = Form(None),
    prompt: Optional[str] = Form(None),
    language: Optional[str] = Form(None),
    response_format: Optional[str] = Form("json"),
):
    if _model is None:
        raise HTTPException(status_code=503, detail="ASR model is still loading")

    audio_bytes = await file.read()
    if not audio_bytes:
        return {"text": ""}

    suffix = os.path.splitext(file.filename or "audio.wav")[1] or ".wav"
    with tempfile.NamedTemporaryFile(suffix=suffix, delete=False) as tmp:
        tmp.write(audio_bytes)
        tmp_path = tmp.name

    hotwords = _parse_hotwords(prompt)
    t0 = time.time()
    try:
        kwargs: dict = {"temperature": 0.0}
        if hotwords:
            kwargs["hotwords"] = hotwords
        if language and language.lower() != "auto":
            kwargs["language"] = language
        with _lock:
            res = _model.generate(tmp_path, **kwargs)
            mx.clear_cache()
        text = (res.text if hasattr(res, "text") else str(res)).strip()
        ms = (time.time() - t0) * 1000
        log.info(
            "transcribed %d bytes (%d hotwords) -> %d chars in %.0f ms",
            len(audio_bytes),
            len(hotwords or []),
            len(text),
            ms,
        )
        return {"text": text}
    except Exception as exc:
        log.exception("transcription failed")
        raise HTTPException(status_code=500, detail=str(exc)) from exc
    finally:
        try:
            os.unlink(tmp_path)
        except OSError:
            pass


if __name__ == "__main__":
    _load_and_warmup()
    uvicorn.run(app, host=HOST, port=PORT, log_level="warning")
