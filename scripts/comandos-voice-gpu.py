#!/usr/bin/env python3
"""
ComandOS Local GPU Voice Daemon (127.0.0.1:4782 ONLY — never exposed externally).

Architecture (on-demand CUDA worker for zero idle VRAM/RAM):
- Parent gateway (127.0.0.1:4782): lightweight FastAPI process (~35 MiB RAM,
  0 MiB VRAM). Responds immediately to `/health` and spawns an internal CUDA
  worker subprocess (`--worker`, loopback 127.0.0.1:4783) on the first `/stt`
  or `/tts` request.
- Inside the worker, Whisper-large-v3-turbo (STT) and Kokoro-82M (TTS) load
  lazily on their respective first requests and stay hot in GPU memory while
  in active use.
- After `VOICE_GPU_IDLE_SEC` seconds (default 900 s = 15 min) with zero
  in-flight requests, the parent cleanly terminates the worker subprocess so
  Linux reclaims 100% of the ~2.5 GiB host RAM and ~3.0 GiB CUDA VRAM.
"""

from __future__ import annotations

import argparse
import asyncio
import atexit
import base64
import io
import json
import os
import re
import signal
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.request
from pathlib import Path

import soundfile as sf
from fastapi import FastAPI, HTTPException, Request, Response
from pydantic import BaseModel

HOME = Path.home()
MODELS_DIR = HOME / ".local/share/comandos/models"
WHISPER_DIR = MODELS_DIR / "faster-whisper-large-v3-turbo"
KOKORO_DIR = MODELS_DIR / "kokoro-v1.0"
QUIET_RMS = 0.005  # ~ -46 dBFS
AUDIBLE_RETRY_RMS = 0.015  # Clearly audible audio: if VAD dropped all of it, retry without VAD

IDLE_TIMEOUT_SEC = max(15, int(os.environ.get("VOICE_GPU_IDLE_SEC", "900")))
WORKER_PORT = int(os.environ.get("VOICE_GPU_WORKER_PORT", "4783"))
WORKER_BASE = f"http://127.0.0.1:{WORKER_PORT}"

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


class SttRequest(BaseModel):
    audio: str
    format: str = "wav"
    language: str | None = "es"
    prompt: str | None = None


class TtsRequest(BaseModel):
    text: str
    voice: str | None = None
    rate: str | None = "+0%"


# ---------------------------------------------------------------------------
# CUDA Worker implementation (runs ONLY when invoked with `--worker`)
# ---------------------------------------------------------------------------

def _create_worker_app() -> FastAPI:
    import numpy as np

    wapp = FastAPI(title="comandos-voice-gpu-worker", docs_url=None, redoc_url=None, openapi_url=None)
    stt_lock = threading.Lock()
    tts_lock = threading.Lock()
    state: dict = {"stt": None, "tts": None}

    def ensure_stt():
        if state["stt"] is not None:
            return state["stt"]
        from faster_whisper import WhisperModel

        t0 = time.monotonic()
        model = WhisperModel(
            str(WHISPER_DIR),
            device="cuda",
            compute_type="int8_float16",
            local_files_only=True,
        )
        list(
            model.transcribe(
                np.zeros(16000, dtype=np.float32),
                language="es",
                beam_size=1,
                temperature=0.0,
                vad_filter=True,
                condition_on_previous_text=False,
            )[0]
        )
        state["stt"] = model
        print(
            f"[voice-gpu] Whisper large-v3-turbo (CUDA int8_float16 + Silero VAD) loaded in {(time.monotonic() - t0) * 1000:.0f} ms",
            flush=True,
        )
        return model

    def ensure_tts():
        if state["tts"] is not None:
            return state["tts"]
        from kokoro_onnx import Kokoro

        os.environ["ONNX_PROVIDER"] = "CUDAExecutionProvider"
        t1 = time.monotonic()
        model = Kokoro(
            str(KOKORO_DIR / "kokoro-v1.0.onnx"),
            str(KOKORO_DIR / "voices-v1.0.bin"),
        )
        state["tts"] = model
        print(
            f"[voice-gpu] Kokoro-82M v1.0 loaded in {(time.monotonic() - t1) * 1000:.0f} ms",
            flush=True,
        )
        return model

    def normalize_lang(code: str | None) -> str:
        return "en" if (code or "").strip().lower() == "en" else "es"

    def decode_audio_16k(raw: bytes, fmt: str):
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

    def loudest_rms(samples) -> float:
        if len(samples) == 0:
            return 0.0
        frame = 480  # 30 ms @ 16 kHz
        if len(samples) < frame:
            return float(np.sqrt(np.mean(samples * samples)))
        n = (len(samples) // frame) * frame
        blocks = samples[:n].reshape(-1, frame)
        return float(np.max(np.sqrt(np.mean(blocks * blocks, axis=1))))

    def is_hallucination(text: str) -> bool:
        norm = re.sub(r"[^\w\s]", "", text.lower())
        norm = " ".join(norm.split())
        if not norm:
            return True
        if norm in _HALLUCINATIONS or "amaraorg" in norm:
            return True
        if _NON_LATIN_RE.search(text):
            return True
        return False

    def is_repetition_loop(text: str, dur_s: float) -> bool:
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

        return dur_s < 5.0 and total >= 8 and (total / max(dur_s, 0.5)) > 8.5

    def run_whisper(model, samples, lang: str, prompt: str, *, use_vad: bool) -> str:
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
            "without_timestamps": False,
        }
        if use_vad:
            kwargs["vad_parameters"] = {
                "threshold": 0.35,
                "min_speech_duration_ms": 150,
                "min_silence_duration_ms": 450,
                "speech_pad_ms": 250,
            }
        segments, _info = model.transcribe(samples, **kwargs)
        kept: list[str] = []
        for seg in segments:
            if getattr(seg, "no_speech_prob", 0.0) > 0.78:
                continue
            if getattr(seg, "avg_logprob", 0.0) < -1.5:
                continue
            piece = " ".join(str(seg.text or "").split()).strip()
            if piece and not is_hallucination(piece):
                kept.append(piece)
        return " ".join(kept).strip()

    en_hints = re.compile(
        r"\b(the|and|that|this|with|from|have|your|please|thanks|would|should|could)\b",
        re.IGNORECASE,
    )
    es_hints = re.compile(
        r"[áéíóúñ¿¡]|\b(el|la|los|las|que|para|por|con|una|uno|esto|esta|listo|terminé|archivo|revisa|sesión|permiso|enviar|repetir|hola|sí|no|ya|está|todo)\b",
        re.IGNORECASE,
    )

    def detect_tts_lang(text: str, requested_voice: str | None) -> tuple[str, str]:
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

        es_n = len(es_hints.findall(text))
        en_n = len(en_hints.findall(text))
        male = "jorge" in v.lower() or "alonso" in v.lower() or "alex" in v.lower()
        if es_n == 0 and en_n >= 3:
            return ("am_michael" if male else "af_heart"), "en-us"
        return ("em_alex" if male else "ef_dora"), "es"

    def parse_rate(rate: str | None) -> float:
        if not rate:
            return 1.05
        m = re.match(r"^([+-])(\d{1,2})%$", rate.strip())
        if not m:
            return 1.05
        sign = 1.0 if m.group(1) == "+" else -1.0
        pct = int(m.group(2)) / 100.0
        return float(max(0.6, min(1.8, 1.05 * (1.0 + sign * pct))))

    @wapp.get("/health")
    def worker_health() -> dict:
        return {
            "ok": True,
            "stt_loaded": state["stt"] is not None,
            "tts_loaded": state["tts"] is not None,
        }

    @wapp.post("/stt")
    def stt(req: SttRequest) -> dict:
        try:
            raw = base64.b64decode(req.audio)
        except Exception:
            raise HTTPException(status_code=400, detail="Invalid base64 audio")
        if not raw:
            return {"text": "", "dur_ms": 0, "ms": 0, "engine": "whisper-turbo-gpu"}

        lang = normalize_lang(req.language)
        engine_tag = f"whisper-turbo-gpu-{lang}"
        fmt = req.format if req.format in ("wav", "m4a") else "wav"
        try:
            samples = decode_audio_16k(raw, fmt)
        except Exception as e:
            print(f"[voice-gpu] stt decode error fmt={fmt} bytes={len(raw)}: {e}", flush=True)
            raise HTTPException(status_code=422, detail=f"Audio decode failed: {e}")

        dur_s = len(samples) / 16000.0
        dur_ms = int(dur_s * 1000)
        peak_rms = loudest_rms(samples)
        if peak_rms < QUIET_RMS:
            print(f"[voice-gpu] stt quiet fmt={fmt} dur={dur_ms}ms rms={peak_rms:.4f}", flush=True)
            return {"text": "", "dur_ms": dur_ms, "ms": 1, "engine": engine_tag}

        base_prompt = PROMPTS[lang]
        extra = (req.prompt or "").strip()
        prompt = f"{base_prompt} {extra}" if extra and len(extra) <= 400 else base_prompt

        t0 = time.monotonic()
        with stt_lock:
            model = ensure_stt()
            clean = run_whisper(model, samples, lang, prompt, use_vad=True)
            if not clean and (dur_s >= 3.0 or peak_rms >= AUDIBLE_RETRY_RMS):
                clean = run_whisper(model, samples, lang, prompt, use_vad=False)

        elapsed_ms = int((time.monotonic() - t0) * 1000)
        if not clean:
            print(
                f"[voice-gpu] stt empty fmt={fmt} lang={lang} dur={dur_ms}ms rms={peak_rms:.4f} ms={elapsed_ms}",
                flush=True,
            )
            return {"text": "", "dur_ms": dur_ms, "ms": elapsed_ms, "engine": engine_tag}
        if is_hallucination(clean):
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
        if is_repetition_loop(clean, dur_s):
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

    @wapp.post("/tts")
    def tts(req: TtsRequest) -> Response:
        text = " ".join(req.text.split()).strip()
        if not text or len(text) > 3000:
            raise HTTPException(status_code=400, detail="Empty or overly long text")

        voice, lang = detect_tts_lang(text, req.voice)
        speed = parse_rate(req.rate)
        t0 = time.monotonic()
        with tts_lock:
            model = ensure_tts()
            samples, sr = model.create(text, voice=voice, speed=speed, lang=lang)
        buf = io.BytesIO()
        sf.write(buf, samples, sr, format="WAV", subtype="PCM_16")
        elapsed_ms = int((time.monotonic() - t0) * 1000)
        return Response(
            content=buf.getvalue(),
            media_type="audio/wav",
            headers={"X-Voice-Engine": f"kokoro-gpu:{voice}:{elapsed_ms}ms"},
        )

    return wapp


# ---------------------------------------------------------------------------
# Lightweight Parent Gateway (127.0.0.1:4782, ~35 MiB RAM, 0 MiB VRAM idle)
# ---------------------------------------------------------------------------

class _WorkerSupervisor:
    def __init__(self, script_path: str, idle_sec: int) -> None:
        self.script_path = script_path
        self.idle_sec = idle_sec
        self._lock = threading.Lock()
        self._proc: subprocess.Popen | None = None
        self._active = 0
        self._last_used = 0.0
        self._stop = threading.Event()
        self._watchdog = threading.Thread(target=self._watch_loop, daemon=True, name="voice-gpu-idle")
        self._watchdog.start()

    def is_running(self) -> bool:
        with self._lock:
            return self._proc is not None and self._proc.poll() is None

    def _probe_worker(self) -> bool:
        try:
            with urllib.request.urlopen(f"{WORKER_BASE}/health", timeout=0.5) as resp:
                return resp.status == 200
        except Exception:
            return False

    def ensure_started(self) -> None:
        with self._lock:
            self._last_used = time.monotonic()
            if self._proc is not None and self._proc.poll() is None and self._probe_worker():
                return
            self._stop_locked(reason="respawn")
            t0 = time.monotonic()
            self._proc = subprocess.Popen(
                [sys.executable, self.script_path, "--worker", "--port", str(WORKER_PORT)],
                env=os.environ.copy(),
            )
            deadline = time.monotonic() + 20.0
            while time.monotonic() < deadline:
                if self._proc.poll() is not None:
                    rc = self._proc.returncode
                    self._proc = None
                    raise RuntimeError(f"CUDA worker exited early (rc={rc})")
                if self._probe_worker():
                    print(
                        f"[voice-gpu] CUDA worker pid={self._proc.pid} ready in {(time.monotonic() - t0) * 1000:.0f} ms",
                        flush=True,
                    )
                    return
                time.sleep(0.05)
            self._stop_locked(reason="startup-timeout")
            raise RuntimeError("CUDA worker did not become ready within 20 s")

    def begin_request(self) -> None:
        with self._lock:
            self._active += 1
            self._last_used = time.monotonic()
        try:
            self.ensure_started()
        except Exception:
            with self._lock:
                self._active = max(0, self._active - 1)
            raise

    def end_request(self) -> None:
        with self._lock:
            self._active = max(0, self._active - 1)
            self._last_used = time.monotonic()

    def _stop_locked(self, reason: str) -> None:
        proc = self._proc
        self._proc = None
        if proc is None or proc.poll() is not None:
            return
        pid = proc.pid
        try:
            proc.terminate()
            proc.wait(timeout=5.0)
        except Exception:
            try:
                proc.kill()
                proc.wait(timeout=2.0)
            except Exception:
                pass
        print(f"[voice-gpu] unloaded CUDA worker pid={pid} ({reason}) — RAM+VRAM freed", flush=True)

    def shutdown(self) -> None:
        self._stop.set()
        with self._lock:
            self._stop_locked(reason="shutdown")

    def _watch_loop(self) -> None:
        check_every = min(15.0, max(1.0, self.idle_sec / 3.0))
        while not self._stop.wait(check_every):
            with self._lock:
                if self._proc is None or self._proc.poll() is not None:
                    self._proc = None
                    continue
                if self._active > 0:
                    continue
                idle_for = time.monotonic() - self._last_used
                if idle_for >= self.idle_sec:
                    self._stop_locked(reason=f"idle {int(idle_for)}s >= {self.idle_sec}s")


def _create_gateway_app(supervisor: _WorkerSupervisor) -> FastAPI:
    gapp = FastAPI(title="comandos-voice-gpu", docs_url=None, redoc_url=None, openapi_url=None)

    def _forward(path: str, body: bytes, timeout_s: float) -> Response:
        supervisor.begin_request()
        try:
            req = urllib.request.Request(
                f"{WORKER_BASE}{path}",
                data=body,
                headers={"Content-Type": "application/json"},
                method="POST",
            )
            try:
                with urllib.request.urlopen(req, timeout=timeout_s) as resp:
                    headers = {}
                    eng = resp.headers.get("X-Voice-Engine")
                    if eng:
                        headers["X-Voice-Engine"] = eng
                    return Response(
                        content=resp.read(),
                        status_code=resp.status,
                        media_type=resp.headers.get("Content-Type", "application/json"),
                        headers=headers,
                    )
            except urllib.error.HTTPError as err:
                payload = err.read()
                return Response(
                    content=payload,
                    status_code=err.code,
                    media_type=err.headers.get("Content-Type", "application/json"),
                )
        except RuntimeError as e:
            raise HTTPException(status_code=503, detail=str(e))
        except Exception as e:
            raise HTTPException(status_code=502, detail=f"Voice worker error: {e}")
        finally:
            supervisor.end_request()

    @gapp.get("/health")
    def health() -> dict:
        models_ok = WHISPER_DIR.is_dir() and (KOKORO_DIR / "kokoro-v1.0.onnx").is_file()
        return {
            "ok": models_ok,
            "mode": "on-demand",
            "loaded": supervisor.is_running(),
            "idle_timeout_sec": supervisor.idle_sec,
            "stt": "whisper-large-v3-turbo-cuda-silero",
            "stt_languages": ["es", "en"],
            "stt_default_language": "es",
            "tts": "kokoro-82m-v1.0-cuda",
        }

    @gapp.post("/stt")
    async def stt(request: Request) -> Response:
        body = await request.body()
        return await asyncio.to_thread(_forward, "/stt", body, 28.0)

    @gapp.post("/tts")
    async def tts(request: Request) -> Response:
        body = await request.body()
        return await asyncio.to_thread(_forward, "/tts", body, 15.0)

    return gapp


if __name__ == "__main__":
    import uvicorn

    parser = argparse.ArgumentParser()
    parser.add_argument("--worker", action="store_true")
    parser.add_argument("--port", type=int, default=4782)
    args = parser.parse_args()

    if args.worker:
        worker_app = _create_worker_app()
        uvicorn.run(worker_app, host="127.0.0.1", port=args.port, log_level="warning")
    else:
        sup = _WorkerSupervisor(os.path.abspath(__file__), IDLE_TIMEOUT_SEC)
        atexit.register(sup.shutdown)

        def _handle_sig(_signum, _frame):
            sup.shutdown()
            sys.exit(0)

        signal.signal(signal.SIGTERM, _handle_sig)
        signal.signal(signal.SIGINT, _handle_sig)
        print(
            f"[voice-gpu] on-demand gateway ready on 127.0.0.1:{args.port} (idle unload: {IDLE_TIMEOUT_SEC}s, 0 MiB VRAM idle)",
            flush=True,
        )
        gateway_app = _create_gateway_app(sup)
        uvicorn.run(gateway_app, host="127.0.0.1", port=args.port, log_level="warning")
