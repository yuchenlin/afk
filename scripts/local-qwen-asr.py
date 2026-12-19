#!/usr/bin/env python3
"""Local OpenAI-compatible Qwen3-ASR server (Apple Silicon MLX) for AFK.

Serves `POST /v1/audio/transcriptions` and `GET /v1/models` on 127.0.0.1 so AFK's
Custom (OpenAI-compatible) speech provider works out of the box with hotword support
and no 100-keyterm cloud limit.

Guardrails inspired by SGLang-Omni Voxt 2.2 (eval-verified on Qwen3-ASR-1.7B):
- Main language hint (`AFK_QWEN_ASR_LANGUAGE`, default "Chinese"): keeps pure English
  at ~0% error while preventing English-opening mixed utterances from locking into
  English and mistranslating subsequent Chinese.
- MLX buffer cache cap (512 MB): prevents long dictations from ballooning RAM to 8-10 GB.
- 60 s quiet-window chunking: splits long recordings at the quietest 100 ms window
  in each chunk's final quarter, bounding encoder activations and improving accuracy.
- Duration-scaled max_tokens budget: prevents silence/noise decoding loops.
- Dictionary echo trimming (`trim_echo_tail`): strips trailing hotword lists if the
  model echoes its system prompt after the final sentence.
"""

from __future__ import annotations

import logging
import math
import os
import struct
import tempfile
import threading
import time
import unicodedata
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
DEFAULT_LANGUAGE = os.environ.get("AFK_QWEN_ASR_LANGUAGE", "Chinese").strip()
CACHE_LIMIT_MB = int(os.environ.get("AFK_QWEN_ASR_CACHE_MB", "512"))
WIRED_LIMIT_MB = int(os.environ.get("AFK_QWEN_ASR_WIRED_MB", "3072"))
CHUNK_SECONDS = float(os.environ.get("AFK_QWEN_ASR_CHUNK_SECONDS", "60"))

LIST_MARKS = set(",，、;；/ \t\n\u3000")
SENTENCE_ENDS = set("。.!！?？\n…")
SEP_MARKS = LIST_MARKS | SENTENCE_ENDS

app = FastAPI(title="AFK Local Qwen3-ASR")
_lock = threading.Lock()
_model = None
_last_active_at = 0.0


def parse_hotwords(prompt: Optional[str]) -> Optional[list[str]]:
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


def resolve_language(requested: Optional[str]) -> Optional[str]:
    lang = (requested if requested is not None else DEFAULT_LANGUAGE).strip()
    if not lang or lang.lower() in ("auto", "none"):
        return None
    mapping = {
        "zh": "Chinese",
        "zh-cn": "Chinese",
        "zh-hans": "Chinese",
        "zh-tw": "Chinese",
        "en": "English",
        "en-us": "English",
        "ja": "Japanese",
        "ko": "Korean",
    }
    return mapping.get(lang.lower(), lang)


def token_budget(duration_seconds: float) -> int:
    # 28 tokens/s generously covers dense mixed Chinese-English; EOS stops early.
    budget = int(math.ceil(max(duration_seconds, 0.0) * 28.0)) + 32
    return max(64, min(4096, budget))


def _fold_key(s: str) -> str:
    return "".join(ch.lower() for ch in s if not ch.isspace())


def _is_cjk_or_fullwidth(ch: str) -> bool:
    cp = ord(ch)
    return (
        (0x3000 <= cp <= 0x303F)
        or (0x3040 <= cp <= 0x30FF)
        or (0x3400 <= cp <= 0x4DBF)
        or (0x4E00 <= cp <= 0x9FFF)
        or (0xF900 <= cp <= 0xFAFF)
        or (0xAC00 <= cp <= 0xD7AF)
        or (0xFF00 <= cp <= 0xFFEF)
    )


def join_transcripts(parts: list[str]) -> str:
    out = ""
    for part in parts:
        piece = part.strip()
        if not piece:
            continue
        if out:
            last = out[-1]
            first = piece[0]
            if not _is_cjk_or_fullwidth(last) and not _is_cjk_or_fullwidth(first) and not last.isspace():
                out += " "
        out += piece
    return out


def trim_echo_tail(text: str, terms: Optional[list[str]]) -> str:
    """Trim trailing sentences made solely of echoed dictionary terms.

    Matches only when >=2 dictionary terms appear as standalone trailing sentence(s)
    (after a sentence terminator or as the entire text) in the dictionary's order.
    Never strips a term embedded in a real sentence such as '我们用 AFK。'.
    """
    if not text or not terms:
        return text

    keys = [_fold_key(t) for t in terms]
    keys = [k for k in keys if k]
    if not keys:
        return text

    def skip_back(pos: int, chars: set[str]) -> int:
        while pos > 0 and text[pos - 1] in chars:
            pos -= 1
        return pos

    def match_back(pos: int, key: str) -> Optional[int]:
        """Walk backwards from pos matching key ignoring spaces and case."""
        ki = len(key) - 1
        ti = pos - 1
        while ki >= 0:
            while ti >= 0 and text[ti].isspace():
                ti -= 1
            if ti < 0 or text[ti].lower() != key[ki]:
                return None
            ti -= 1
            ki -= 1
        start = ti + 1
        # Enforce word boundary for ASCII keys so suffixes don't false-match.
        if start > 0 and key[0].isascii() and key[0].isalnum():
            prev = text[start - 1]
            if prev.isascii() and prev.isalnum():
                return None
        return start

    pos = skip_back(len(text), SEP_MARKS)
    matched_indices: list[int] = []
    valid_cut = -1
    valid_count = 0

    while pos > 0:
        best_idx = -1
        best_start = pos
        best_len = -1
        for i, k in enumerate(keys):
            start = match_back(pos, k)
            if start is not None and len(k) > best_len:
                best_idx = i
                best_start = start
                best_len = len(k)
        if best_idx < 0:
            break
        matched_indices.append(best_idx)
        before = skip_back(best_start, {" ", "\t", "\u3000"})
        if before == 0 or text[before - 1] in SENTENCE_ENDS:
            valid_cut = before
            valid_count = len(matched_indices)
        next_pos = skip_back(best_start, SEP_MARKS)
        if next_pos == best_start:
            break
        pos = next_pos

    if valid_count < 2 or valid_cut < 0:
        return text

    # Confirm the matched terms appear in the dictionary's forward order
    # (matched_indices is collected from right to left, so indices should descend).
    used = matched_indices[:valid_count]
    in_order = all(used[i] < used[i - 1] for i in range(1, len(used)))
    if not in_order:
        return text
    return text[:valid_cut].strip()


def split_wav_quietest(wav_path: str, max_seconds: float = CHUNK_SECONDS) -> list[tuple[str, float]]:
    """Split a mono PCM16 WAV longer than max_seconds at quietest 100 ms pauses.

    Returns list of (temp_wav_path, duration_seconds). Caller deletes any paths != wav_path.
    """
    try:
        with wave.open(wav_path, "rb") as wf:
            ch = wf.getnchannels()
            sw = wf.getsampwidth()
            rate = wf.getframerate()
            nframes = wf.getnframes()
            dur = nframes / float(rate) if rate > 0 else 0.0
            if ch != 1 or sw != 2 or rate <= 0 or dur <= max_seconds:
                return [(wav_path, dur)]
            pcm = wf.readframes(nframes)
    except wave.Error:
        return [(wav_path, 0.0)]

    max_samples = int(max_seconds * rate)
    win = max(1, rate // 10)  # 100 ms window
    step = max(1, win // 4)
    total_samples = len(pcm) // 2
    samples = struct.unpack(f"<{total_samples}h", pcm)

    chunks: list[tuple[str, float]] = []
    start = 0
    while total_samples - start > max_samples:
        lo = start + (max_samples * 3) // 4
        hi = start + max_samples
        best_cut = hi
        best_energy = float("inf")
        # Prefix sum of squared samples in [lo, hi] for O(N) quietest window lookup.
        prefix = [0.0] * (hi - lo + 1)
        acc = 0.0
        for i in range(lo, hi):
            v = float(samples[i])
            acc += v * v
            prefix[i - lo + 1] = acc
        for pos in range(lo, hi - win + 1, step):
            energy = prefix[pos - lo + win] - prefix[pos - lo]
            if energy < best_energy:
                best_energy = energy
                best_cut = pos + win // 2
        piece = pcm[start * 2 : best_cut * 2]
        chunks.append(_write_temp_wav(piece, rate))
        start = best_cut

    if start < total_samples:
        piece = pcm[start * 2 :]
        chunks.append(_write_temp_wav(piece, rate))
    return chunks


def _write_temp_wav(pcm: bytes, rate: int) -> tuple[str, float]:
    fd, path = tempfile.mkstemp(suffix=".wav")
    os.close(fd)
    with wave.open(path, "wb") as wf:
        wf.setnchannels(1)
        wf.setsampwidth(2)
        wf.setframerate(rate)
        wf.writeframes(pcm)
    return path, (len(pcm) // 2) / float(rate)


def _load_and_warmup() -> None:
    global _model, _last_active_at
    if WIRED_LIMIT_MB > 0 and hasattr(mx, "set_wired_limit"):
        try:
            info = mx.device_info() if hasattr(mx, "device_info") else mx.metal.device_info()
            max_rec = int(info.get("max_recommended_working_set_size", 0) or 0)
            target = WIRED_LIMIT_MB * 1024 * 1024
            if max_rec > 0:
                target = min(target, max_rec)
            mx.set_wired_limit(target)
            log.info("Set MLX wired memory limit to %d MB", target // (1024 * 1024))
        except Exception as exc:
            log.warning("Could not set MLX wired limit: %s", exc)
    if CACHE_LIMIT_MB > 0:
        try:
            mx.set_cache_limit(CACHE_LIMIT_MB * 1024 * 1024)
            log.info("Set MLX cache limit to %d MB", CACHE_LIMIT_MB)
        except Exception as exc:
            log.warning("Could not set MLX cache limit: %s", exc)
    t0 = time.time()
    log.info("Loading %s (default language=%s) ...", MODEL_ID, DEFAULT_LANGUAGE or "auto")
    _model = load_model(MODEL_ID)
    log.info("Model loaded in %.2fs; warming up Metal kernels...", time.time() - t0)
    wav_path, _ = _write_temp_wav(b"\x00\x00" * 8000, 16000)
    try:
        with _lock:
            kwargs: dict = {"temperature": 0.0, "max_tokens": 64}
            lang = resolve_language(None)
            if lang:
                kwargs["language"] = lang
            _ = _model.generate(wav_path, **kwargs)
            _last_active_at = time.time()
            mx.clear_cache()
        log.info("Ready on http://%s:%d/v1 (total startup %.2fs)", HOST, PORT, time.time() - t0)
    finally:
        try:
            os.unlink(wav_path)
        except OSError:
            pass


@app.get("/health")
def health():
    return {
        "status": "ok",
        "model": MODEL_ID,
        "language": resolve_language(None) or "auto",
        "cache_limit_mb": CACHE_LIMIT_MB,
        "wired_limit_mb": WIRED_LIMIT_MB,
        "chunk_seconds": CHUNK_SECONDS,
        "ready": _model is not None,
    }


@app.get("/v1/models")
def list_models():
    return {
        "object": "list",
        "data": [{"id": MODEL_ID, "object": "model", "owned_by": "local-mlx"}],
    }


@app.post("/v1/warmup")
def warmup():
    """Touch model weights into RAM/Metal while the user is speaking so key-up is fast.

    Skips immediately if the model was active within the last 15 s or is currently busy,
    so a warmup call never delays a real transcription request.
    """
    global _last_active_at
    if _model is None:
        return {"status": "loading"}
    if time.time() - _last_active_at < 15.0:
        return {"status": "already_warm"}
    if not _lock.acquire(blocking=False):
        return {"status": "busy"}
    t0 = time.time()
    wav_path, _ = _write_temp_wav(b"\x00\x00" * 1600, 16000)  # 0.1 s silence
    try:
        kwargs: dict = {"temperature": 0.0, "max_tokens": 1}
        lang = resolve_language(None)
        if lang:
            kwargs["language"] = lang
        _ = _model.generate(wav_path, **kwargs)
        _last_active_at = time.time()
        ms = (time.time() - t0) * 1000
        log.info("warmed weights in %.0f ms", ms)
        return {"status": "warmed", "ms": round(ms)}
    finally:
        _lock.release()
        try:
            os.unlink(wav_path)
        except OSError:
            pass


@app.post("/v1/audio/transcriptions")
async def transcribe(
    file: UploadFile = File(...),
    model: Optional[str] = Form(None),
    prompt: Optional[str] = Form(None),
    language: Optional[str] = Form(None),
    response_format: Optional[str] = Form("json"),
):
    global _last_active_at
    if _model is None:
        raise HTTPException(status_code=503, detail="ASR model is still loading")

    audio_bytes = await file.read()
    if not audio_bytes:
        return {"text": ""}

    suffix = os.path.splitext(file.filename or "audio.wav")[1] or ".wav"
    with tempfile.NamedTemporaryFile(suffix=suffix, delete=False) as tmp:
        tmp.write(audio_bytes)
        tmp_path = tmp.name

    hotwords = parse_hotwords(prompt)
    resolved_lang = resolve_language(language)
    chunks: list[tuple[str, float]] = []
    t0 = time.time()
    try:
        chunks = split_wav_quietest(tmp_path, max_seconds=CHUNK_SECONDS)
        texts: list[str] = []
        with _lock:
            for chunk_path, chunk_dur in chunks:
                kwargs: dict = {
                    "temperature": 0.0,
                    "max_tokens": token_budget(chunk_dur if chunk_dur > 0 else 30.0),
                }
                if hotwords:
                    kwargs["hotwords"] = hotwords
                if resolved_lang:
                    kwargs["language"] = resolved_lang
                res = _model.generate(chunk_path, **kwargs)
                raw = (res.text if hasattr(res, "text") else str(res)).strip()
                cleaned = trim_echo_tail(raw, hotwords)
                if cleaned != raw:
                    log.info("trimmed dictionary echo: %d -> %d chars", len(raw), len(cleaned))
                if cleaned:
                    texts.append(cleaned)
            _last_active_at = time.time()
            mx.clear_cache()

        text = join_transcripts(texts)
        ms = (time.time() - t0) * 1000
        log.info(
            "transcribed %d bytes (%d chunk(s), lang=%s, %d hotwords) -> %d chars in %.0f ms",
            len(audio_bytes),
            len(chunks),
            resolved_lang or "auto",
            len(hotwords or []),
            len(text),
            ms,
        )
        return {"text": text}
    except Exception as exc:
        log.exception("transcription failed")
        raise HTTPException(status_code=500, detail=str(exc)) from exc
    finally:
        for chunk_path, _ in chunks:
            if chunk_path != tmp_path:
                try:
                    os.unlink(chunk_path)
                except OSError:
                    pass
        try:
            os.unlink(tmp_path)
        except OSError:
            pass


if __name__ == "__main__":
    _load_and_warmup()
    uvicorn.run(app, host=HOST, port=PORT, log_level="warning")
