#!/usr/bin/env python3
"""
ComandOS Local GPU Voice Daemon (127.0.0.1:4782 ONLY — never exposed externally).

Runs on the local NVIDIA RTX GPU:
- STT: Whisper large-v3-turbo (faster-whisper / CTranslate2 int8_float16 CUDA)
  with Silero VAD and strict per-request language lock ("es" default, "en" when
  selected in Ajustes). Handles both short voice commands and multi-minute
  dictations without dropping words at 30 s boundaries or discarding natural
  Spanish speech.
- TTS: Kokoro-82M v1.0 ONNX CUDA (Spanish & English).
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
WHISPER_DIR = MODELS_DIR / "faster-whisper-large-v3-turbo"
KOKORO_DIR = MODELS_DIR / "kokoro-v1.0"
QUIET_RMS = 0.005  # ~ -46 dBFS
AUDIBLE_RETRY_RMS = 0.015  # Clearly audible audio: if VAD dropped all of it, retry without VAD

PROMPTS = {
    "es": (
        "Dictado técnico en español sobre git, commit, push, branch, pull request, "
        "deploy, servidor, archivo, sesión, ComandOS, Flutter y Rust."
    ),
    "en": (
        "Technical dictation in English about git, commit, push, branch, pull request, "
        "deploy, server, file, session, ComandOS, Flutter, and Rust."
    ),
}

# Known Whisper subtitle hallucinations emitted ONLY when the entire clip matches.
_HALLUCINATIONS = {
    "subtítulos realizados por la comunidad de amaraorg",
    "subtitulos realizados por la comunidad de amaraorg",
    "subtítulos por la comunidad de amaraorg",
    "subtitulos por la comunidad de amaraorg",
    "gracias por ver el video",
    "gracias por ver el vídeo",
    "gracias por ver",
    "muchas gracias por ver el video",
    "suscríbete",
    "suscribete",
    "suscríbete al canal",
    "suscribete al canal",
    "hasta la próxima",
    "hasta la proxima",
    "thank you for watching",
    "thanks for watching",
    "subscribe",
    "you",
    "mbc",
}

# Reject any non-Latin scripts (Cyrillic, CJK, Arabic, etc.) on es/en output.
_NON_LATIN_RE = re.compile(r"[\u0400-\u052F\u0600-\u06FF\u3040-\u30FF\u4E00-\u9FFF\uAC00-\uD7AF]")

app = FastAPI(title="comandos-voice-gpu", docs_url=None, redoc_url=None, openapi_url=None)

_stt_lock = threading.Lock()
_tts_lock = threading.Lock()
_stt_model = None
_tts_model = None


def _load_models() -> None:
    global _stt_model, _tts_model
    from faster_whisper import WhisperModel
    from kokoro_onnx import Kokoro

    t0 = time.monotonic()
    _stt_model = WhisperModel(
        str(WHISPER_DIR),
        device="cuda",
        compute_type="int8_float16",
        local_files_only=True,
    )
    list(
        _stt_model.transcribe(
            np.zeros(16000, dtype=np.float32),
            language="es",
            beam_size=1,
            temperature=0.0,
            vad_filter=True,
            condition_on_previous_text=False,
        )[0]
    )
    print(
        f"[voice-gpu] Whisper large-v3-turbo (CUDA int8_float16 + Silero VAD) ready in {(time.monotonic() - t0) * 1000:.0f} ms",
        flush=True,
    )

    os.environ["ONNX_PROVIDER"] = "CUDAExecutionProvider"
    t1 = time.monotonic()
    _tts_model = Kokoro(
        str(KOKORO_DIR / "kokoro-v1.0.onnx"),
        str(KOKORO_DIR / "voices-v1.0.bin"),
    )
    _tts_model.create("Listo.", voice="ef_dora", speed=1.05, lang="es")
    print(
        f"[voice-gpu] Kokoro-82M v1.0 ready in {(time.monotonic() - t1) * 1000:.0f} ms",
        flush=True,
    )


@app.on_event("startup")
def on_startup() -> None:
    _load_models()


class SttRequest(BaseModel):
    audio: str
    format: str = "wav"
    language: str | None = "es"
    prompt: str | None = None


class TtsRequest(BaseModel):
    text: str
    voice: str | None = None
    rate: str | None = "+0%"


def _normalize_lang(code: str | None) -> str:
    # Strict Spanish by default; only explicit "en" switches to English.
    return "en" if (code or "").strip().lower() == "en" else "es"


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
            timeout=25,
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


def _is_hallucination(text: str) -> bool:
    norm = re.sub(r"[^\w\s]", "", text.lower())
    norm = " ".join(norm.split())
    if not norm:
        return True
    if norm in _HALLUCINATIONS or "amaraorg" in norm:
        return True
    if _NON_LATIN_RE.search(text):
        return True
    return False


def _is_repetition_loop(text: str, dur_s: float) -> bool:
    """Detect only genuine Whisper decoder collapse loops, NEVER normal speech.

    Natural Spanish routinely says "sí, sí, sí" or "hola, hola, hola" inside a
    dictation. A true decoder collapse repeats the same token >= 6 times in a
    row (or a 2-4 word phrase >= 4 times in a row) AND dominates >= 50% of the
    entire output.
    """
    words = [re.sub(r"[^\w]", "", w.lower()) for w in text.split()]
    words = [w for w in words if w]
    total = len(words)
    if total < 6:
        return False

    for n in range(1, 5):
        min_reps = 6 if n == 1 else 4
        if total < n * min_reps:
            continue
        i = 0
        while i <= total - n * min_reps:
            gram = words[i : i + n]
            reps = 1
            while i + (reps + 1) * n <= total and words[i + reps * n : i + (reps + 1) * n] == gram:
                reps += 1
            if reps >= min_reps and (reps * n) >= total * 0.5:
                return True
            i += 1

    # Implausible word burst only on short clips (< 5 s), never long dictations.
    return dur_s < 5.0 and total >= 8 and (total / max(dur_s, 0.5)) > 8.5


def _run_whisper(samples: np.ndarray, lang: str, prompt: str, *, use_vad: bool) -> str:
    kwargs: dict = {
        "language": lang,
        "task": "transcribe",
        "beam_size": 1,
        "temperature": 0.0,
        "vad_filter": use_vad,
        "condition_on_previous_text": False,
        "no_speech_threshold": 0.65,
        "log_prob_threshold": -1.4,
        "compression_ratio_threshold": 2.6,
        "initial_prompt": prompt,
        # Keep timestamps enabled so Whisper seeks accurately across 30 s
        # windows on multi-minute dictations without dropping sentences.
        "without_timestamps": False,
    }
    if use_vad:
        kwargs["vad_parameters"] = {
            "threshold": 0.35,
            "min_speech_duration_ms": 150,
            "min_silence_duration_ms": 450,
            "speech_pad_ms": 250,
        }
    segments, _info = _stt_model.transcribe(samples, **kwargs)
    kept: list[str] = []
    for seg in segments:
        if getattr(seg, "no_speech_prob", 0.0) > 0.78:
            continue
        if getattr(seg, "avg_logprob", 0.0) < -1.5:
            continue
        piece = " ".join(str(seg.text or "").split()).strip()
        if piece and not _is_hallucination(piece):
            kept.append(piece)
    return " ".join(kept).strip()


_EN_HINTS = re.compile(
    r"\b(the|and|that|this|with|from|have|your|please|thanks|would|should|could)\b",
    re.IGNORECASE,
)
_ES_HINTS = re.compile(
    r"[áéíóúñ¿¡]|\b(el|la|los|las|que|para|por|con|una|uno|esto|esta|listo|terminé|archivo|revisa|sesión|permiso|enviar|repetir|hola|sí|no|ya|está|todo)\b",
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
    if v.lower().startswith("en-"):
        male = any(k in v.lower() for k in ("guy", "andrew", "brian", "christopher", "eric", "michael"))
        return ("am_michael" if male else "af_heart"), "en-us"
    if v.lower().startswith("es-"):
        male = "jorge" in v.lower() or "alonso" in v.lower() or "alex" in v.lower()
        return ("em_alex" if male else "ef_dora"), "es"

    es_hits = len(_ES_HINTS.findall(text))
    en_hits = len(_EN_HINTS.findall(text))
    male = "jorge" in v.lower() or "alonso" in v.lower() or "alex" in v.lower()
    if es_hits == 0 and en_hits >= 3:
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
        "stt": "whisper-large-v3-turbo-cuda-silero",
        "stt_languages": ["es", "en"],
        "stt_default_language": "es",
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
        return {"text": "", "dur_ms": 0, "ms": 0, "engine": "whisper-turbo-gpu"}

    lang = _normalize_lang(req.language)
    engine_tag = f"whisper-turbo-gpu-{lang}"
    fmt = req.format if req.format in ("wav", "m4a") else "wav"
    try:
        samples = _decode_audio_16k(raw, fmt)
    except Exception as e:
        print(f"[voice-gpu] stt decode error fmt={fmt} bytes={len(raw)}: {e}", flush=True)
        raise HTTPException(status_code=422, detail=f"Audio decode failed: {e}")

    dur_s = len(samples) / 16000.0
    dur_ms = int(dur_s * 1000)
    peak_rms = _loudest_rms(samples)
    if peak_rms < QUIET_RMS:
        print(f"[voice-gpu] stt quiet fmt={fmt} dur={dur_ms}ms rms={peak_rms:.4f}", flush=True)
        return {"text": "", "dur_ms": dur_ms, "ms": 1, "engine": engine_tag}

    base_prompt = PROMPTS[lang]
    extra = (req.prompt or "").strip()
    prompt = f"{base_prompt} {extra}" if extra and len(extra) <= 400 else base_prompt

    t0 = time.monotonic()
    with _stt_lock:
        clean = _run_whisper(samples, lang, prompt, use_vad=True)
        # Safety net for long/noisy Bluetooth dictations: if Silero VAD stripped
        # everything on clearly audible audio (>= 3 s or strong RMS), retry once
        # without VAD so a real dictation is never lost as "No se oyó nada".
        if not clean and (dur_s >= 3.0 or peak_rms >= AUDIBLE_RETRY_RMS):
            clean = _run_whisper(samples, lang, prompt, use_vad=False)

    elapsed_ms = int((time.monotonic() - t0) * 1000)
    if not clean:
        print(
            f"[voice-gpu] stt empty fmt={fmt} lang={lang} dur={dur_ms}ms rms={peak_rms:.4f} ms={elapsed_ms}",
            flush=True,
        )
        return {"text": "", "dur_ms": dur_ms, "ms": elapsed_ms, "engine": engine_tag}
    if _is_hallucination(clean):
        print(
            f"[voice-gpu] stt rejected=hallucination fmt={fmt} dur={dur_ms}ms ms={elapsed_ms} text={clean[:60]!r}",
            flush=True,
        )
        return {
            "text": "",
            "dur_ms": dur_ms,
            "ms": elapsed_ms,
            "rejected": "hallucination",
            "engine": engine_tag,
        }
    if _is_repetition_loop(clean, dur_s):
        print(
            f"[voice-gpu] stt rejected=loop fmt={fmt} dur={dur_ms}ms ms={elapsed_ms} text={clean[:60]!r}",
            flush=True,
        )
        return {
            "text": "",
            "dur_ms": dur_ms,
            "ms": elapsed_ms,
            "rejected": "loop",
            "engine": engine_tag,
        }
    print(
        f"[voice-gpu] stt ok fmt={fmt} lang={lang} dur={dur_ms}ms rms={peak_rms:.4f} ms={elapsed_ms} chars={len(clean)}",
        flush=True,
    )
    return {"text": clean, "dur_ms": dur_ms, "ms": elapsed_ms, "engine": engine_tag}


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
