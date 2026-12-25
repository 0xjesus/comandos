#!/usr/bin/env python3
"""
ComandOS Local GPU Voice Daemon (127.0.0.1:4782 ONLY — never exposed externally).

Runs 100% pure ONNX models on the local NVIDIA RTX GPU (CUDA 13 / ONNX Runtime):
- STT: nvidia/parakeet-tdt-0.6b-v3 (25 languages incl. Spanish & English, ~22-75 ms)
- TTS: Kokoro-82M v1.0 ONNX (Spanish & English, ~145 ms for 3.5 s audio)
"""

from __future__ import annotations

import base64
import io
import os
import re
import subprocess
import tempfile
import threading
import time
from pathlib import Path

import numpy as np
import soundfile as sf
from fastapi import FastAPI, HTTPException, Response
from pydantic import BaseModel

HOME = Path.home()
MODELS_DIR = HOME / ".local/share/comandos/models"
PARAKEET_DIR = MODELS_DIR / "parakeet-tdt-0.6b-v3"
KOKORO_DIR = MODELS_DIR / "kokoro-v1.0"
QUIET_RMS = 0.004

app = FastAPI(title="comandos-voice-gpu", docs_url=None, redoc_url=None, openapi_url=None)

_stt_lock = threading.Lock()
_tts_lock = threading.Lock()
_stt_model = None
_tts_model = None


def _load_models() -> None:
    global _stt_model, _tts_model
    import onnx_asr
    from kokoro_onnx import Kokoro

    t0 = time.monotonic()
    _stt_model = onnx_asr.load_model(
        "nemo-parakeet-tdt-0.6b-v3",
        path=str(PARAKEET_DIR),
        providers=["CUDAExecutionProvider", "CPUExecutionProvider"],
    )
    print(f"[voice-gpu] Parakeet-TDT-0.6B-v3 ready in {(time.monotonic() - t0) * 1000:.0f} ms", flush=True)

    os.environ["ONNX_PROVIDER"] = "CUDAExecutionProvider"
    t1 = time.monotonic()
    _tts_model = Kokoro(
        str(KOKORO_DIR / "kokoro-v1.0.onnx"),
        str(KOKORO_DIR / "voices-v1.0.bin"),
    )
    # Warm up both models once so first real call has zero JIT overhead.
    _stt_model.recognize(np.zeros(16000, dtype=np.float32), sample_rate=16000)
    _tts_model.create("Listo.", voice="ef_dora", speed=1.05, lang="es")
    print(f"[voice-gpu] Kokoro-82M v1.0 ready in {(time.monotonic() - t1) * 1000:.0f} ms", flush=True)


@app.on_event("startup")
def on_startup() -> None:
    _load_models()


class SttRequest(BaseModel):
    audio: str
    format: str = "wav"
    language: str | None = "es"


class TtsRequest(BaseModel):
    text: str
    voice: str | None = None
    rate: str | None = "+0%"


def _decode_audio_16k(raw: bytes, fmt: str) -> np.ndarray:
    if fmt == "wav":
        data, sr = sf.read(io.BytesIO(raw), dtype="float32", always_2d=False)
        if data.ndim > 1:
            data = data.mean(axis=1)
        if sr != 16000 and len(data) > 0:
            x_old = np.linspace(0.0, 1.0, len(data), endpoint=False)
            n_new = max(1, int(round(len(data) * 16000 / sr)))
            x_new = np.linspace(0.0, 1.0, n_new, endpoint=False)
            data = np.interp(x_new, x_old, data).astype(np.float32)
        return data.astype(np.float32)

    with tempfile.NamedTemporaryFile(suffix=f".{fmt}", delete=False) as inp:
        inp.write(raw)
        in_path = inp.name
    out_path = in_path + ".wav"
    try:
        subprocess.run(
            ["ffmpeg", "-y", "-i", in_path, "-ar", "16000", "-ac", "1", "-f", "wav", out_path],
            check=True,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            timeout=10,
        )
        data, _ = sf.read(out_path, dtype="float32", always_2d=False)
        if data.ndim > 1:
            data = data.mean(axis=1)
        return data.astype(np.float32)
    finally:
        for p in (in_path, out_path):
            try:
                os.unlink(p)
            except OSError:
                pass


def _loudest_rms(samples: np.ndarray) -> float:
    if len(samples) == 0:
        return 0.0
    frame = 480  # 30 ms @ 16 kHz
    if len(samples) < frame:
        return float(np.sqrt(np.mean(samples * samples)))
    n = (len(samples) // frame) * frame
    blocks = samples[:n].reshape(-1, frame)
    return float(np.max(np.sqrt(np.mean(blocks * blocks, axis=1))))


_EN_HINTS = re.compile(
    r"\b(the|and|that|this|with|from|have|your|check|server|failed|error|build|ready|done|please|thanks|repeat)\b",
    re.IGNORECASE,
)
_ES_HINTS = re.compile(
    r"[áéíóúñ¿¡]|\b(el|la|los|las|que|para|por|con|una|uno|esto|esta|listo|terminé|archivo|revisa|sesión|permiso|enviar|repetir|hola)\b",
    re.IGNORECASE,
)


def _detect_tts_lang(text: str, requested_voice: str | None) -> tuple[str, str]:
    v = (requested_voice or "").strip()
    if v.startswith("kokoro:"):
        v = v.split(":", 1)[1]
    if v in ("af_heart", "am_michael", "af_bella", "am_fenrir"):
        return v, "en-us"
    if v in ("ef_dora", "em_alex", "em_santa"):
        return v, "es"

    # Auto-detect language for natural bilingual EN/ES playback.
    es_hits = len(_ES_HINTS.findall(text))
    en_hits = len(_EN_HINTS.findall(text))
    male = "jorge" in v.lower() or "alonso" in v.lower() or "alex" in v.lower()
    if en_hits > es_hits * 2 and en_hits >= 2:
        return ("am_michael" if male else "af_heart"), "en-us"
    return ("em_alex" if male else "ef_dora"), "es"


def _parse_rate(rate: str | None) -> float:
    if not rate:
        return 1.05
    m = re.match(r"^([+-])(\d{1,2})%$", rate.strip())
    if not m:
        return 1.05
    sign = 1.0 if m.group(1) == "+" else -1.0
    pct = int(m.group(2)) / 100.0
    return float(max(0.6, min(1.8, 1.05 * (1.0 + sign * pct))))


@app.get("/health")
def health() -> dict:
    return {
        "ok": _stt_model is not None and _tts_model is not None,
        "stt": "parakeet-tdt-0.6b-v3-cuda",
        "tts": "kokoro-82m-v1.0-cuda",
    }


@app.post("/stt")
def stt(req: SttRequest) -> dict:
    if _stt_model is None:
        raise HTTPException(status_code=503, detail="STT model not loaded")
    try:
        raw = base64.b64decode(req.audio)
    except Exception:
        raise HTTPException(status_code=400, detail="Invalid base64 audio")
    if not raw:
        return {"text": "", "dur_ms": 0, "ms": 0, "engine": "parakeet-gpu"}

    fmt = req.format if req.format in ("wav", "m4a") else "wav"
    try:
        samples = _decode_audio_16k(raw, fmt)
    except Exception as e:
        raise HTTPException(status_code=422, detail=f"Audio decode failed: {e}")

    dur_ms = int(len(samples) * 1000 / 16000)
    if _loudest_rms(samples) < QUIET_RMS:
        return {"text": "", "dur_ms": dur_ms, "ms": 1, "engine": "parakeet-gpu"}

    t0 = time.monotonic()
    with _stt_lock:
        text = _stt_model.recognize(samples, sample_rate=16000)
    elapsed_ms = int((time.monotonic() - t0) * 1000)
    clean = " ".join(str(text or "").split())
    return {"text": clean, "dur_ms": dur_ms, "ms": elapsed_ms, "engine": "parakeet-gpu"}


@app.post("/tts")
def tts(req: TtsRequest) -> Response:
    if _tts_model is None:
        raise HTTPException(status_code=503, detail="TTS model not loaded")
    text = " ".join(req.text.split()).strip()
    if not text or len(text) > 3000:
        raise HTTPException(status_code=400, detail="Empty or overly long text")

    voice, lang = _detect_tts_lang(text, req.voice)
    speed = _parse_rate(req.rate)
    t0 = time.monotonic()
    with _tts_lock:
        samples, sr = _tts_model.create(text, voice=voice, speed=speed, lang=lang)
    buf = io.BytesIO()
    sf.write(buf, samples, sr, format="WAV", subtype="PCM_16")
    elapsed_ms = int((time.monotonic() - t0) * 1000)
    return Response(
        content=buf.getvalue(),
        media_type="audio/wav",
        headers={"X-Voice-Engine": f"kokoro-gpu:{voice}:{elapsed_ms}ms"},
    )


if __name__ == "__main__":
    import uvicorn

    # Strictly loopback only (casa-aislada invariant).
    uvicorn.run(app, host="127.0.0.1", port=4782, log_level="warning")
