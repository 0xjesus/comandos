# Research: Per-Session Phone-Call "Modo Auto v2" ($0 Cost, Android 15/16) & Legacy Removal

- **Date:** 2026-12-25
- **Decision unlocked:** Architecture for the new per-session phone-call voice mode (`Modo Auto v2`) in ComandOS mobile + exact deletion plan for legacy `Modo Auto` (saving ~40 MB APK size from Vosk removal).
- **Level:** Architectural Decision (multi-model cross-review: Gemini research + live spikes + Claude Fable 5.2 adversarial synthesis).
- **Constraints:**
  - **$0 variable cost:** existing `cc-dash` local CPU `whisper-rs` (`ggml-large-v3-turbo-q5_0.bin`), free `edge-tts` (`es-MX-DaliaNeural`) with on-device `flutter_tts` fallback, and native Android/Flutter APIs.
  - **Per-session/pane:** launched directly from an `Auto` button inside any AI session/pane on mobile.
  - **Phone-call experience:** works over car Bluetooth (HFP/SCO), earbuds, and phone earpiece/speaker, surviving screen-off and backgrounding (Maps/Waze in front) on Android 15/16 (target test device: Samsung `SM S711B`, API 36).
  - **Zero premature sends during thinking pauses:** silence never sends; explicit trigger after pause + deterministic tactile fallback.
  - **Complete legacy removal:** delete old `mobile/lib/features/car/`, Vosk/JNA, legacy `CarService`/`CarListener`, and `auto.rs` (server + CLI).
- **Expiry / Revisit trigger:** Android 17 audio/FGS policy changes, `record_android` v2.x breaking changes, Microsoft deprecating Edge read-aloud endpoint, or car soak testing revealing head-unit incompatibilities requiring Jetpack Core-Telecom (`CallsManager`).

---

## Verdict & Confidence

- **Recommendation:**
  1. **Rolling Draft + Pause-then-`enviar` (Isolated Utterance Only) + Deterministic Send Button:** Cut speech chunks at **1.1 s** of silence (not 1.8 s) and append transcripts to a local draft buffer. Silence **never** sends. Only an **isolated utterance** matching `enviar` (canonical) / `envía` / `envíalo` / `mándalo` / `enviar mensaje` commits the draft — and only if no new speech starts before `/stt` resolves (free undo window!). `enviar` as the tail of a normal sentence is **never** a command (`enviar mensaje` may match both isolated and stripped suffix).
  2. **Whisper-only (`/stt`) after hardening short clips (< 3 s):** Do **not** add Android `SpeechRecognizer` (fights Bluetooth SCO, auto-stops with OEM beeps, inconsistent offline es-MX packs) and do **not** ship an on-device KWS model (re-bloats the APK we are slimming by ~40 MB). Fix the empirically discovered 1 s Whisper loop bug in `crates/comandos-server/src/dash/native/stt.rs` first (Phase 0).
  3. **Unified Communication Mode (`MODE_IN_COMMUNICATION`) + Single Continuous PCM Stream:** Own `AudioManager.mode`, `setCommunicationDevice(AudioDeviceInfo)`, audio focus, and `PARTIAL_WAKE_LOCK` in a clean `VoiceCallService.kt` (`foregroundServiceType="microphone|mediaPlayback"`). Keep **one continuous PCM16 16 kHz stream** (`record.startStream` with `AndroidRecordConfig(manageBluetooth: false, audioSource: AndroidAudioSource.voiceCommunication)`) and do half-duplex by **gating frames in software** during TTS + 350 ms tail (200 ms on speaker). Zero recorder start/stop SCO flapping.
  4. **Sentence-Chunked TTS (`edge-tts` + Two-`AudioPlayer` Ping-Pong + `flutter_tts.synthesizeToFile` Fallback):** Sanitize markdown/code/diffs into spoken Spanish (`speakable(md)`), cap first chunk at <= 120 chars, prefetch 2 chunks ahead (`edge-tts` TTFA ~1.9–2.2 s vs 8.8 s unchunked), and route offline fallback through the exact same `AudioPlayer`s so Bluetooth SCO routing never breaks. Coordinate via a process-wide `SpeechOwner` so `SessionView`'s `ChatAutoReader` never double-reads.
  5. **Complete Legacy Deletion in 5 Safe Commits:** Relocate 3 clean shared files (`on_device.dart`, `edge_voice.dart`, `option_parser.dart` — verified zero transitive `car/` imports), strip old UI entrypoints, delete `features/car/` & `test/car/`, replace native `CarService`/`CarListener`/Vosk (~40 MB savings), and remove `auto.rs` from server & CLI.
- **Confidence:** **High** (core audio/STT/TTS bottlenecks validated via live spikes on actual server hardware and direct pub-cache / source-code inspection).
- **Reversal conditions:**
  - If Phase 0 corpus (50 real Samsung mic + car SCO clips of `"enviar"`) fails `< 1.5 s` p95 or `>= 98%` exact accuracy after `stt.rs` hardening → promote **`"enviar mensaje"`** to canonical trigger.
  - If car head-unit soak testing shows SCO negotiation failures or media-route theft on real vehicles → upgrade `VoiceCallService.kt` to Android Jetpack **Core-Telecom (`CallsManager`)**.
  - If Microsoft breaks `edge-tts` → swap server `/tts` backend to local **Piper / Kokoro ONNX** (keeps the exact same `POST /tts` HTTP contract and mobile pipeline untouched).

---

## Claim Verification Table

| # | Claim | Primary source (URL / File) | Date / Version | Independent confirmation | Refutation attempt | Status |
|---|---|---|---|---|---|---|
| 1 | `ConcatenatingAudioSource` is deprecated in `just_audio` 0.10.x in favor of `setAudioSources` Playlist API | pub.dev `just_audio` changelog / `mobile/pubspec.yaml` (`just_audio: ^0.10.6`) | 2025–2026 / `0.10.6` | Verified via pub.dev search + `mobile/pubspec.yaml:22` | Replaced with 2-`AudioPlayer` ping-pong (avoids Playlist API altogether) | **Verified** |
| 2 | `AudioManager.startBluetoothSco()`, `stopBluetoothSco()`, `setBluetoothScoOn()`, `setSpeakerphoneOn()` are deprecated on API 31–36; replace with `MODE_IN_COMMUNICATION` + `setCommunicationDevice(AudioDeviceInfo)` + `AudioDeviceCallback` | developer.android.com `AudioManager` / Telecom routing docs | API 31–36 (2025–2026) | Confirmed by Android docs + Fable 5.2 review | Checked Core-Telecom alternative: deferred unless car soak fails | **Verified** |
| 3 | Android 15/16 throws `SecurityException` if `FOREGROUND_SERVICE_MICROPHONE` starts from background or without runtime `RECORD_AUDIO` granted | developer.android.com Foreground service types & background restrictions | Android 14–16 (2025–2026) | Confirmed in `CarService.kt:117-126` & Android docs | Must start `VoiceCallService` only inside `Auto` tap handler while Activity is visible | **Verified** |
| 4 | `record_android` defaults `manageBluetooth = true` and manipulates Bluetooth SCO on start/stop | `~/.pub-cache/hosted/pub.dev/record_android-1.5.2/.../RecordConfig.kt:25` & `RecorderWrapper.kt:155` | `record_android 1.5.2` (verified locally) | Direct source inspection confirmed `val manageBluetooth: Boolean = true` | Must explicitly pass `manageBluetooth: false` in Dart `AndroidRecordConfig` | **Verified** |
| 5 | `AndroidManifest.xml` lacks `WAKE_LOCK` permission needed for CPU partial wake lock with screen off | `mobile/android/app/src/main/AndroidManifest.xml` (grep `WAKE_LOCK` -> none) | 2026-12-25 (`HEAD 4fc3d61f`) | Direct repo grep confirmed missing (`wakelock_plus` only holds screen wake lock) | Add `<uses-permission android:name="android.permission.WAKE_LOCK" />` | **Verified** |
| 6 | Sentence-chunking `edge-tts` cuts Time-to-First-Audio (TTFA) by ~4.6x | Spike 1 (local `/home/someguy/.local/bin/edge-tts`, `es-MX-DaliaNeural`) | 2026-12-25 | Measured 1,903 ms (1 sentence) vs 8,807 ms (12 sentences) | Note: `edge-tts` uses Microsoft's online endpoint (unofficial, $0), so offline `flutter_tts` fallback is mandatory | **Verified** |
| 7 | Current `POST /stt` enters a 10.8 s repetition loop on 1 s `"enviar"` and misrecognizes 1 s `"send"` as `"Scene."` | Spike 2 (live `cc-dash` `127.0.0.1:4777/stt`) + `crates/comandos-server/src/dash/native/stt.rs:286-335` | 2026-12-25 (`ggml-large-v3-turbo-q5_0.bin`) | Exact code cause found: small `audio_ctx` (192 frames) + `no_timestamps(true)` + no `max_tokens` + temperature fallback | Phase 0 fixes `stt.rs` padding, `audio_ctx` floor, `max_tokens`, `temperature_inc=0` (<3 s), and loop guard | **Verified** |
| 8 | `on_device.dart`, `edge_voice.dart`, and `option_parser.dart` have zero transitive imports into `car/` or Vosk | Direct `grep "^import "` on all 3 files | 2026-12-25 (`HEAD 4fc3d61f`) | Confirmed clean imports (`edge_voice.dart` only imports `on_device.dart`) | Safe pure file move in Phase 1 Commit 1 | **Verified** |
| 9 | Bluetooth HFP/SCO head units treat `MODE_IN_COMMUNICATION` as a phone call and generally do NOT send AVRCP play/pause keys | Fable 5.2 architectural review + Android Bluetooth HFP/AVRCP profile behavior | 2026-12-25 | Consistent with car head-unit call UX (hang-up arrives, media transport keys suppressed) | Requires physical car soak verification in Phase 5 (`UNCONFIRMED` on Jesús's specific car until tested) | **Partially Verified (Car Soak Needed)** |

---

## Executable Spikes

### Spike 1: `edge-tts` TTFA — 1 Sentence vs 12-Sentence Paragraph
- **Env:** Linux, `/home/someguy/.local/bin/edge-tts`, voice `es-MX-DaliaNeural`, rate `+0%` (exact binary & defaults of `crates/comandos-server/src/dash/native/tts.rs`).
- **Observed output:**
```text
edge-tts 1-sentence (69 chars): 1903 ms, rc=0, bytes=30960, err=
edge-tts 12-sentences (~840 chars): 8807 ms, rc=0, bytes=364320, err=
```
- **Takeaway:** Synthesizing a whole reply blocks speech for ~8.8 s. Splitting into sentences (first chunk <= 120 chars) + 2-ahead prefetch delivers **~1.9–2.2 s TTFA** (4.6x faster).

### Spike 2: Live `cc-dash` `POST /stt` (`whisper-rs`, `ggml-large-v3-turbo-q5_0.bin`) on Short Trigger Clips & Silence/Noise
- **Env:** Live `cc-dash` on `127.0.0.1:4777/stt` (`HEAD 4fc3d61f`, `language="es"`, 16 kHz mono WAV).
- **Observed output:**
```text
STT 4s speech+enviar (146766B): 1793 ms -> {"text": "Revisa el archivo de configuración y dime que falta, enviar."}
STT 1s 'enviar' (59982B): 10840 ms -> {"text": "enviar enviar enviar enviar enviar enviar enviar enviar enviarring"}
STT 1s 'send' (59982B): 2276 ms -> {"text": "Scene. Scene. Scene. Scene. Scene. Scene. Scene. Scene. Scene. Scene. Scene. Scene. Scene. Scene. Scene."}
STT 3s zero silence (96044B): 2 ms -> {"text": ""}
STT 3s pink noise (car road) (96078B): 1 ms -> {"text": ""}
```
- **Takeaway (CRITICAL):**
  1. `QUIET = 0.006` RMS gate rejects pure silence and low ambient noise in **1–2 ms** with zero Whisper invocations.
  2. **Showstopper caught before coding:** isolated 1 s `"enviar"` triggers a **10.84 s** runaway repetition loop (`audio_ctx` too tight at 192 frames + no `max_tokens` + temperature fallback ladder in `stt.rs:286-335`), and isolated 1 s English `"send"` in `lang=es` becomes `"Scene. Scene. ..."`.
  3. **Resolution:** Harden `stt.rs` in Phase 0 (pad short audio to `max(dur + 1.0s, 2.5s)`, `audio_ctx >= 512`, `temperature_inc = 0` + `single_segment` + `max_tokens = 16 + 10*dur_s` for clips `< 3s`, wall-clock abort, n-gram repetition detector) and make **`enviar`** (Spanish, isolated after pause) canonical with **`enviar mensaje`** as fallback/suffix-capable alias — never rely on bare English `"send"` in `lang=es`.

---

## Core Architecture Summary (Modo Auto v2)

### 1. State Machine & Commit Predicate (Pure Dart, Fake-Clock Testable)

```text
IDLE ──tap Auto (activity visible, RECORD_AUDIO granted)──▶ CONNECTING
CONNECTING ──AudioDevice confirmed + 400 ms──▶ LISTENING      (4 s timeout → speaker)
LISTENING: speech → cut at 1.1 s silence → WAV to /stt(seq) → classify
    content → draft += text (soft low tick earcon at cut)
    command → enviar: COMMITTING | borrar: pop last chunk | cancelar: clear draft
              leer borrador: speak draft | repetir: replay last reply
COMMITTING ──2xx /session/message──▶ LISTENING (clear draft, rising chime)
           ──fail──▶ outbox retry (draft preserved, single clientMessageId)
LISTENING ──reply done ∧ user silent ≥ 1.1 s──▶ SPEAKING
SPEAKING ──queue end / interrupt──▶ 350 ms echo tail ──▶ LISTENING (soft high blip)
any ──ReplyKind.ask──▶ ASK_PENDING ──aprobar/rechazar/askCleared──▶ previous
any ──audio focus loss / route lost──▶ HELD ──regain──▶ CONNECTING
any ──colgar / pane dead (409) / HELD > 60 s──▶ ENDED
```

**Strict Commit Predicate (Zero Accidental Sends):**
```text
commit ⇔ norm(chunk) ∈ {enviar, envía, envíalo, mándalo, enviar mensaje}  (whole isolated chunk)
       ∧ 0.25 s ≤ speech_dur ≤ 2.0 s
       ∧ chunk overlaps no TTS playback window
       ∧ no new speech onset occurred while waiting for /stt(seq)   (free undo window!)
       ∧ all earlier seq chunks resolved (no out-of-order holes)
       ∧ draft.isNotEmpty ∧ no ask pending ∧ state == LISTENING
```
*(Exception: `"enviar mensaje"` also allowed as a stripped suffix at the end of a chunk.)*

### 2. Native Android Layer (`VoiceCallService.kt`)
- Single owner of `AudioManager.MODE_IN_COMMUNICATION`, `setCommunicationDevice()` (priority: BLE headset → Bluetooth SCO → wired → speaker; fallback on BT disconnect → earpiece, never blasting speaker), `AudioFocus`, `OnModeChangedListener` (detects cellular call without `READ_PHONE_STATE`), and `PowerManager.PARTIAL_WAKE_LOCK`.
- Foreground service started strictly inside the visible `Auto` tap handler (`FOREGROUND_SERVICE_TYPE_MICROPHONE | FOREGROUND_SERVICE_TYPE_MEDIA_PLAYBACK`, `START_NOT_STICKY`), persistent `CATEGORY_CALL` notification with **Interrumpir / Enviar / Colgar** actions.
- Continuous PCM16 16 kHz capture via `record.startStream` with `AndroidRecordConfig(manageBluetooth: false, audioSource: AndroidAudioSource.voiceCommunication)` and 400 ms pre-roll ring buffer.

### 3. Chunked TTS, `speakable(md)` & `SpeechOwner`
- `speakable(md)` strips ANSI, summarizes multi-line code blocks (`"Bloque de código en Rust, 34 líneas"`), diffs (`"Diff de 18 líneas"`), stack traces, tables, hashes/UUIDs, reduces paths to basename + line, caps first chunk `<= 120` chars, rest `150–300` chars, and summarizes replies `> 1,200` speakable chars (`repetir completo` reads all).
- 2-concurrent `/tts` prefetch (`6 s` timeout chunk 1, `10 s` subsequent) feeding **two ping-pong `AudioPlayer`s** (`USAGE_VOICE_COMMUNICATION`, `handleInterruptions: false`). Fallback via `flutter_tts.synthesizeToFile` through the same players.
- Process-wide `SpeechOwner` mutes `SessionView`'s `ChatAutoReader` during a call and hands back the `ReplyFeed` sequence watermark on hang-up (zero double-reading).
- `ReplyKind.ask` announces `"Permiso: {tool} quiere {resumen}. Di aprobar o rechazar."` (blocks `/session/message` while pending; forbids bare `"sí"`; `aprobar` only accepted after prompt is spoken).

### 4. Phased Implementation Plan

| Phase | Scope | Verification Gate (Physical Samsung API 36) |
|---|---|---|
| **Phase 0** | Harden `crates/comandos-server/src/dash/native/stt.rs` (short-clip padding, `audio_ctx` floor, `max_tokens`, `temperature_inc=0`, wall-clock abort, repetition detector, `dur_ms`/`rejected` fields) + server pane-alive check (`409` if foreground process is shell). | 50 short `"enviar"` clips (phone mic + SCO): **0 loops, >= 98% exact, p95 < 1.5 s**. |
| **Phase 1** | **Full Legacy Deletion** (5 commits): move `on_device.dart`, `edge_voice.dart`, `option_parser.dart`; remove old `tab-car`/Settings/dock entrypoints; delete `features/car/` & `test/car/`; replace native `CarService`/`CarListener`/Vosk; delete `auto.rs` (server + CLI). | Tests green, `unzip -l app-release.apk \| grep -iE 'vosk\|jna'` empty (~40 MB smaller), chat dictation & Android Auto notification replies intact. |
| **Phase 2** | `VoiceCallService.kt`, `WAKE_LOCK`, `MODE_IN_COMMUNICATION` + `setCommunicationDevice`, continuous PCM stream (`manageBluetooth: false`), `HELD` on cellular call / BT loss. | Echo test on speaker, earbuds, car BT; 30-min screen-off survival; incoming cellular call pauses & recovers cleanly. |
| **Phase 3** | Pure-Dart draft-accumulator state machine + fake-clock tests, idempotent outbox commit, earcons, per-session `Auto` button in `_Head` + Call Screen UI (live draft, big **Enviar / Interrumpir / Colgar** buttons). | Thinking pauses of 2/5/15/60 s → **0 sends**; Tailscale drop → **0 duplicates**; `"lo voy a enviar"` + pause → **0 sends**. |
| **Phase 4** | `speakable(md)` golden tests (30 real replies), 2-player ping-pong chunked TTS + `flutter_tts` file fallback, `SpeechOwner` + `ReplyFeed`/`ReplyWatcher` + `ReplyKind.ask` flow. | TTFA p50 **< 2.5 s**; zero double-read with `SessionView`; speaker max-volume self-echo test gives 0 commands. |
| **Phase 5** | Real car 30-min soak + optional pause-and-verify voice barge-in behind a feature flag. | Red-team invariants #4–#6 verified while driving. |

---

## Unverified Gaps & Risks (To Validate on Physical Hardware)

1. **Android 16 continuous-capture audio-mode retention:** Confirm on Samsung `SM S711B` (API 36) that holding continuous PCM capture keeps `MODE_IN_COMMUNICATION` active across 30 min with screen off and Google Maps in foreground.
2. **Real car head-unit AVRCP vs HFP behavior:** Verify on Jesús's vehicle whether steering-wheel buttons send hang-up only or also play/pause while SCO is active, and verify SCO wake delay (`400 ms` margin).
3. **`cc-dash` `clientMessageId` dedupe persistence:** Confirm whether `message.rs` receipt store survives a `cc-dash` restart during an outbox retry window.
4. **Derived invariants to copy into `docs/GUARDS.md`:**
   - Never call `record` in call mode without `AndroidRecordConfig(manageBluetooth: false)`.
   - Never add trigger commands (`enviar`, `aprobar`) to Whisper's `VOCABULARY` prompt.
   - Never allow bare `"sí"` to approve a `ReplyKind.ask` or bare suffix `"enviar"` to send a message.
   - Never send dictated call text to a pane whose foreground process is not an AI agent (`409`).


---

## Addendum (2026-12-24 21:40): Real Truck Postmortem, 2026 Local GPU Voice Stack & `Core-Telecom`

### 1. Real Truck Test Postmortem (2 Bugs Found & Resolved)

1. **Bug: Stuck on `"Escuchando…"` in truck (zero draft text appearing)**
   - **Evidence (`journalctl --user -u cc-dash.service` at 21:32:15, 21:32:23, 21:32:31, 21:32:38):** 4 real audio chunks arrived from the truck, every single one logged `whisper_backend_init_gpu: no GPU found` (running on CPU under load average 31) and hit the 5–8 s server abort timeout (`rejected: "timeout"`), returning empty text silently.
   - **Fix:** Offload `/stt` and `/tts` to a loopback-only (`127.0.0.1:4782`) local GPU daemon (`comandos-voice-gpu.service`) on the laptop's idle **NVIDIA RTX 2000 Ada (8 GB VRAM, CUDA 13.0)**, tune car VAD (`speechMarginDb = 9.0`, `minSpeechDb = -56.0`, capped initial floor `-32 dBFS`), surface live STT latency telemetry & errors in `CallScreen`, and raise CPU-fallback abort timeout to 15–35 s.

2. **Bug: Truck infotainment screen showed `"10000000000"` instead of `"ComandOS"`**
   - **Root cause:** Raw `AudioManager.MODE_IN_COMMUNICATION` + Bluetooth SCO without registering a Telecom call causes Android's HFP stack to emit a dummy fallback phone number (`10000000000`) to car head units.
   - **Fix:** Integrated Google Jetpack **`androidx.core:core-telecom:1.1.0`** (`CallsManager` + `CallAttributesCompat(displayName = "ComandOS · <Sesión>", address = Uri.parse("sip:comandos@comandos.app"), direction = DIRECTION_OUTGOING, callType = CALL_TYPE_AUDIO_CALL)`) + `MANAGE_OWN_CALLS` in `VoiceCallService.kt`, with automatic `AudioManager` fallback on unsupported OEMs.

### 2. Hardware Audit Across All 3 Local Machines

| Machine | CPU | RAM | GPU | Verdict |
|---|---|---|---|---|
| **`zion` (laptop, runs `cc-dash`)** | Intel Core i7-14700HX (28 threads) | 93 GB (55 GB free) | **NVIDIA RTX 2000 Ada (8,188 MiB VRAM, CUDA 13.0, 0% idle)** | **Winner (0 ms network hop, 200–590x faster)** |
| `mac-nueva` (`nodo-02`) | Intel Core i7-8700B (2018) | 32 GB | None | Not suitable for low-latency GPU voice |
| `macmini` (`0xbase`) | Intel Core i7-3720QM (2012) | 15 GB | None | Not suitable |

### 3. Jensen's Link & 2026 Security-Audited Local EN/ES STT + TTS Benchmarks

- **Jensen's WhatsApp link (`https://huggingface.co/spaces/rjwittams/earshot`):** Browser-side WebGPU transcription demo (Cohere Transcribe 2 Nano) — great for in-browser transcription, not a native Android Bluetooth HFP / server backend.
- **Security / supply-chain policy:** Isolated `uv` venv (`~/.local/share/comandos/voice-venv`), official PyPI wheels only (`onnx-asr==0.13.0`, `onnxruntime-gpu==1.32.0`, `kokoro-onnx==0.6.1`, NVIDIA CUDA 13 wheels), **100% pure `.onnx` graph weights (zero Python `pickle` deserialization!)**, daemon strictly bound to **`127.0.0.1:4782`** (`casa-aislada` compliant).
- **Measured Live Round-Trip on RTX 2000 Ada (both models resident simultaneously: `4,255 MiB / 8,188 MiB VRAM`, `48°C`, `0%` idle GPU):**
  - **STT (`nvidia/parakeet-tdt-0.6b-v3`, Apache-2.0, 25 languages incl. EN+ES):**
    - `"Enviar"` → **`22–82 ms`** (exact, 0 loops)
    - `"Repeat."` → **`22–81 ms`** (exact)
    - `"Repetir"` / `"Borrar."` / `"Cancelar."` / `"aprobar."` / `"Rechazar."` → **`22–23 ms`** (100% exact)
    - 4 s Spanish sentence → **`76 ms`** (exact)
    - English sentence → **`72 ms`** (exact)
  - **TTS (`Kokoro-82M v1.0 ONNX`, Apache-2.0, bilingual EN+ES auto-detection `ef_dora`/`em_alex`/`af_heart`/`am_michael`):**
    - Spanish 3.4 s audio → **`145–161 ms`** (`RTF = 0.043`, 23x real-time)
    - English 4.0 s audio → **`170–215 ms`** (`RTF = 0.043`)
