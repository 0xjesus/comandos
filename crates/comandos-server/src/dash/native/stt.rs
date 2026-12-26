//! POST `/stt` `{"audio": base64, "format": "m4a"|"wav", "language"?: "es"|"en"|"auto",
//! "prompt"?}` → `{"text"}`: el dictado del teléfono (chat y Modo auto) transcrito
//! gratis en este equipo con Whisper (whisper.cpp, modelo large-v3-turbo
//! cuantizado). El audio no sale del equipo y no se guarda.
//!
//! El modelo (574 MB) se baja una sola vez de Hugging Face a
//! `~/.local/share/comandos/models/` y se comprueba su SHA-256. Mientras falta,
//! la ruta responde 503 y empieza a bajarlo; el teléfono usa entonces su propio
//! reconocedor. Se transcribe una grabación a la vez para no ahogar el equipo.
use super::{Answer, Entry, Key, Native, NativeRoute, Verb, reply};
use crate::Request;
use base64::Engine as _;
use http::StatusCode;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::{
    path::{Path, PathBuf},
    sync::{
        Arc, OnceLock,
        atomic::{AtomicBool, Ordering},
    },
};

pub const ROUTES: &[Entry] = &[Entry {
    verb: Verb::Post,
    key: Key::Path("/stt"),
    route: NativeRoute::Stt,
}];

pub const MODEL_FILE: &str = "ggml-large-v3-turbo-q5_0.bin";
const MODEL_URL: &str =
    "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-turbo-q5_0.bin";
const MODEL_SHA256: &str = "394221709cd5ad1f40c46e6031ca61bce88931e6e088c188294c6d5a55ffa7e2";
const MODEL_BYTES: u64 = 574_041_195;
/// Diez minutos de audio, el tope de una toma del Modo auto.
/// An hour of dictation (the phone records up to 60 minutes).
const MAX_SECONDS: usize = 3 * 3600 + 100;
const RATE: u32 = 16_000;
/// Palabras que el dictado suele traer y Whisper escribiría mal sin pista.
/// Whisper follows a prompt written as natural sentences in the language spoken far
/// better than a bare list: with the list «commit» came out «Kmed» and «push»
/// «pusha»; with these sentences both are right.
const VOCABULARY: &str = "Hice el commit y el push con git. Revisa el pull request, haz merge o rebase \
     de la branch y el deploy. Claude y Codex corren en tmux; Rust con cargo, Flutter, npm, la API de \
     ComandOS y Tailscale.";

/// Loudest 30 ms of the take, as RMS. Under [QUIET] nobody spoke: Whisper is not
/// asked, since on silence it invents a phrase («Y ya está.»).
fn loudest(samples: &[f32]) -> f32 {
    samples
        .chunks(RATE as usize * 3 / 100)
        .map(|f| (f.iter().map(|x| x * x).sum::<f32>() / f.len() as f32).sqrt())
        .fold(0.0, f32::max)
}
/// About −44 dBFS: quieter than a quiet room through a phone's or laptop's mic.
const QUIET: f32 = 0.006;

fn error(status: StatusCode, message: &str) -> Answer {
    reply(status, &json!({"error": message}))
}

pub fn model_path(home: &Path) -> PathBuf {
    home.join(".local/share/comandos/models").join(MODEL_FILE)
}

/// El idioma que entiende whisper.cpp; `auto` lo detecta.
pub fn language(code: Option<&str>) -> Option<&'static str> {
    match code.unwrap_or("es") {
        "es" => Some("es"),
        "en" => Some("en"),
        "auto" => Some("auto"),
        _ => None,
    }
}

/// Frases que Whisper inventa sobre silencio o ruido (vienen de subtítulos con
/// los que se entrenó). Una transcripción que es solo eso no se dijo.
pub fn hallucination(text: &str) -> bool {
    let t: String = text
        .to_lowercase()
        .chars()
        .filter(|c| c.is_alphanumeric() || c.is_whitespace())
        .collect();
    let t = t.split_whitespace().collect::<Vec<_>>().join(" ");
    const KNOWN: &[&str] = &[
        "subtítulos realizados por la comunidad de amaraorg",
        "subtítulos por la comunidad de amaraorg",
        "gracias por ver el video",
        "gracias por ver",
        "suscríbete",
        "hasta la próxima",
        "hasta la proxima",
        "thank you for watching",
        "thanks for watching",
        "you",
    ];
    t.is_empty() || KNOWN.contains(&t.as_str()) || t.contains("amaraorg")
}

/// Detecta guiones ajenos (cirílico, CJK, árabe, etc.) que nunca deben salir
/// cuando el dictado está fijado en español (`es`) o inglés (`en`).
pub fn has_non_latin_script(text: &str) -> bool {
    text.chars().any(|c| {
        matches!(
            c as u32,
            0x0400..=0x052F
                | 0x0600..=0x06FF
                | 0x3040..=0x30FF
                | 0x4E00..=0x9FFF
                | 0xAC00..=0xD7AF
        )
    })
}

/// Aplica los mismos candados anti-alucinación al fast-path GPU que al CPU fallback.
pub fn sanitize_gpu_response(mut val: Value, lang: &str) -> Value {
    let Some(raw) = val.get("text").and_then(Value::as_str) else {
        return val;
    };
    let clean = raw.split_whitespace().collect::<Vec<_>>().join(" ");
    if clean.is_empty() {
        return val;
    }
    let dur_s = val
        .get("dur_ms")
        .and_then(Value::as_f64)
        .map(|ms| ms / 1000.0)
        .unwrap_or(2.0);
    if hallucination(&clean) || ((lang == "es" || lang == "en") && has_non_latin_script(&clean)) {
        val["text"] = json!("");
        val["rejected"] = json!("hallucination");
        return val;
    }
    if is_repetition_loop(&clean, dur_s) {
        val["text"] = json!("");
        val["rejected"] = json!("loop");
        return val;
    }
    val["text"] = json!(clean);
    val
}

/// Muestras f32 mono a 16 kHz de un `.m4a` (AAC) o `.wav`.
pub fn decode(audio: &[u8], format: &str) -> Result<Vec<f32>, &'static str> {
    use symphonia::core::{
        audio::SampleBuffer, codecs::DecoderOptions, errors::Error, formats::FormatOptions,
        io::MediaSourceStream, meta::MetadataOptions, probe::Hint,
    };
    let source = MediaSourceStream::new(
        Box::new(std::io::Cursor::new(audio.to_vec())),
        Default::default(),
    );
    let mut hint = Hint::new();
    hint.with_extension(format);
    let probed = symphonia::default::get_probe()
        .format(&hint, source, &FormatOptions::default(), &MetadataOptions::default())
        .map_err(|_| "No reconozco ese audio")?;
    let mut reader = probed.format;
    let track = reader.default_track().ok_or("El audio no trae sonido")?;
    let track_id = track.id;
    let rate = track.codec_params.sample_rate.unwrap_or(RATE);
    let mut decoder = symphonia::default::get_codecs()
        .make(&track.codec_params, &DecoderOptions::default())
        .map_err(|_| "No puedo leer ese audio")?;
    let mut mono: Vec<f32> = Vec::new();
    let cap = MAX_SECONDS * rate as usize;
    loop {
        let packet = match reader.next_packet() {
            Ok(p) => p,
            Err(Error::IoError(_)) | Err(Error::ResetRequired) => break,
            Err(_) => return Err("El audio está dañado"),
        };
        if packet.track_id() != track_id {
            continue;
        }
        let decoded = match decoder.decode(&packet) {
            Ok(d) => d,
            Err(Error::DecodeError(_)) => continue,
            Err(_) => return Err("El audio está dañado"),
        };
        let spec = *decoded.spec();
        let channels = spec.channels.count().max(1);
        let mut buffer = SampleBuffer::<f32>::new(decoded.capacity() as u64, spec);
        buffer.copy_interleaved_ref(decoded);
        for frame in buffer.samples().chunks(channels) {
            mono.push(frame.iter().sum::<f32>() / channels as f32);
        }
        if mono.len() > cap {
            return Err("La grabación pasa de tres horas");
        }
    }
    Ok(resample(&mono, rate))
}

/// Lineal: las grabaciones del teléfono ya vienen a 16 kHz.
fn resample(samples: &[f32], from: u32) -> Vec<f32> {
    if from == RATE || samples.is_empty() {
        return samples.to_vec();
    }
    let step = f64::from(from) / f64::from(RATE);
    let n = (samples.len() as f64 / step) as usize;
    (0..n)
        .map(|i| {
            let pos = i as f64 * step;
            let j = pos as usize;
            let frac = (pos - j as f64) as f32;
            let a = samples[j];
            let b = samples.get(j + 1).copied().unwrap_or(a);
            a + (b - a) * frac
        })
        .collect()
}

static ENGINE: OnceLock<tokio::sync::Mutex<Option<Arc<whisper_rs::WhisperContext>>>> =
    OnceLock::new();
static DOWNLOADING: AtomicBool = AtomicBool::new(false);

fn engine() -> &'static tokio::sync::Mutex<Option<Arc<whisper_rs::WhisperContext>>> {
    ENGINE.get_or_init(|| tokio::sync::Mutex::new(None))
}

/// Baja el modelo en segundo plano (una vez); `.part` hasta que su SHA-256 cuadra.
fn start_download(path: PathBuf) {
    if DOWNLOADING.swap(true, Ordering::SeqCst) {
        return;
    }
    tokio::spawn(async move {
        let ok = download(&path).await;
        if !ok {
            eprintln!("stt: no se pudo bajar el modelo de Whisper");
        }
        DOWNLOADING.store(false, Ordering::SeqCst);
    });
}

async fn download(path: &Path) -> bool {
    use tokio::io::AsyncWriteExt as _;
    let Some(dir) = path.parent() else { return false };
    if tokio::fs::create_dir_all(dir).await.is_err() {
        return false;
    }
    let part = path.with_extension("bin.part");
    let Ok(client) = reqwest::Client::builder()
        .timeout(std::time::Duration::from_secs(3600))
        .build()
    else {
        return false;
    };
    let Ok(mut response) = client.get(MODEL_URL).send().await else { return false };
    if !response.status().is_success() {
        return false;
    }
    let Ok(mut file) = tokio::fs::File::create(&part).await else { return false };
    let mut hash = Sha256::new();
    let mut size = 0u64;
    while let Ok(Some(chunk)) = response.chunk().await {
        hash.update(&chunk);
        size += chunk.len() as u64;
        if file.write_all(&chunk).await.is_err() {
            return false;
        }
    }
    let _ = file.flush().await;
    drop(file);
    let digest: String = hash.finalize().iter().map(|b| format!("{b:02x}")).collect();
    if size != MODEL_BYTES || digest != MODEL_SHA256 {
        let _ = tokio::fs::remove_file(&part).await;
        return false;
    }
    tokio::fs::rename(&part, path).await.is_ok()
}

/// Hilos para whisper.cpp: medido en un CPU de 28 hilos, 16 es lo más
/// rápido; más le quita CPU a lo demás sin acelerar.
fn threads() -> i32 {
    std::thread::available_parallelism().map_or(4, |n| n.get().clamp(1, 16) as i32)
}

/// Resultado de una transcripción, con metadatos para que el cliente de llamada
/// descarte clips rechazados por bucle o tiempo límite.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SttResult {
    pub text: String,
    pub dur_ms: u64,
    pub rejected: Option<&'static str>,
}

/// Detecta únicamente bucles reales de colapso del decoder (nunca habla
/// natural como «sí, sí, sí» o «hola, hola, hola» dentro de un dictado).
pub fn is_repetition_loop(text: &str, dur_s: f64) -> bool {
    let words: Vec<String> = text
        .to_lowercase()
        .split_whitespace()
        .map(|w| w.chars().filter(|c| c.is_alphanumeric()).collect::<String>())
        .filter(|w| !w.is_empty())
        .collect();
    let total = words.len();
    if total < 6 {
        return false;
    }
    for n in 1..=4 {
        let min_reps = if n == 1 { 6 } else { 4 };
        if total < n * min_reps {
            continue;
        }
        let mut i = 0;
        while i + n * min_reps <= total {
            let gram = &words[i..i + n];
            let mut reps = 1;
            while i + (reps + 1) * n <= total && &words[i + reps * n..i + (reps + 1) * n] == gram {
                reps += 1;
            }
            if reps >= min_reps && reps * n * 2 >= total {
                return true;
            }
            i += 1;
        }
    }
    dur_s < 5.0 && total >= 8 && (total as f64) / dur_s.max(0.5) > 8.5
}

fn transcribe(
    ctx: &whisper_rs::WhisperContext,
    samples: &[f32],
    language: &str,
    prompt: &str,
) -> Result<SttResult, &'static str> {
    let dur_ms = (samples.len() as u64 * 1000) / u64::from(RATE);
    // One window at a time: fed a long take whole, whisper.cpp skipped more than
    // half of a 5-minute dictation. Each piece is under 30 s and is read whole.
    let mut text = Vec::new();
    let mut rejected: Option<&'static str> = None;
    for piece in pieces(samples) {
        let res = transcribe_with(ctx, &samples[piece], language, prompt, threads(), true)?;
        if let Some(reason) = res.rejected {
            rejected = Some(reason);
        }
        if !res.text.is_empty() {
            text.push(res.text);
        }
    }
    let joined = text.join(" ");
    Ok(SttResult {
        rejected: if joined.is_empty() { rejected } else { None },
        text: joined,
        dur_ms,
    })
}

/// Cuts [samples] into pieces of at most [PIECE_MAX] seconds, each ending at
/// the quietest 30 ms between [PIECE_MIN] and [PIECE_MAX] (a pause, not a word).
pub fn pieces(samples: &[f32]) -> Vec<std::ops::Range<usize>> {
    let rate = RATE as usize;
    let (min, max, frame) = (PIECE_MIN * rate, PIECE_MAX * rate, rate * 3 / 100);
    let mut out = Vec::new();
    let mut start = 0;
    while samples.len() - start > max {
        let mut cut = start + max;
        let mut quietest = f32::MAX;
        let mut at = start + min;
        while at + frame <= start + max {
            let f = &samples[at..at + frame];
            let rms = (f.iter().map(|x| x * x).sum::<f32>() / frame as f32).sqrt();
            if rms < quietest {
                quietest = rms;
                cut = at + frame / 2;
            }
            at += frame;
        }
        out.push(start..cut);
        start = cut;
    }
    if start < samples.len() {
        out.push(start..samples.len());
    }
    out
}
const PIECE_MIN: usize = 18;
const PIECE_MAX: usize = 28;

/// Encoder frames for [samples] (50 per second), with margin; 1500 = the full 30 s
/// window. Piso de 768 frames: por debajo, `large-v3-turbo` aún entra en bucles
/// con palabras cortas como «repetir» (medido con 512 frames).
pub fn audio_ctx(samples: usize) -> i32 {
    let frames = samples / 320 + 128;
    frames.div_ceil(64).saturating_mul(64).clamp(768, 1500) as i32
}

fn transcribe_with(
    ctx: &whisper_rs::WhisperContext,
    samples: &[f32],
    language: &str,
    prompt: &str,
    n_threads: i32,
    short_ctx: bool,
) -> Result<SttResult, &'static str> {
    use whisper_rs::{FullParams, SamplingStrategy};
    let dur_s = samples.len() as f64 / f64::from(RATE);
    let dur_ms = (samples.len() as u64 * 1000) / u64::from(RATE);
    if loudest(samples) < QUIET {
        return Ok(SttResult { text: String::new(), dur_ms, rejected: None });
    }
    // Clips cortos (< 3 s): rellenar con silencio final hasta max(dur + 1 s, 2.5 s)
    // para que el decoder cierre con EOT limpio en lugar de repetir la última palabra.
    let is_short = samples.len() < 3 * RATE as usize;
    let mut padded;
    let audio = if is_short {
        let target = (samples.len() + RATE as usize).max((RATE as usize * 5) / 2);
        padded = samples.to_vec();
        padded.resize(target, 0.0);
        &padded[..]
    } else {
        samples
    };
    let mut state = ctx.create_state().map_err(|_| "Whisper no arrancó")?;
    let mut params = FullParams::new(SamplingStrategy::Greedy { best_of: 1 });
    params.set_language(Some(language));
    params.set_n_threads(n_threads);
    if short_ctx && audio.len() < 30 * RATE as usize {
        params.set_audio_ctx(audio_ctx(audio.len()));
    }
    params.set_translate(false);
    params.set_no_context(true);
    params.set_no_timestamps(true);
    params.set_suppress_blank(true);
    params.set_suppress_nst(true);
    params.set_print_special(false);
    params.set_print_progress(false);
    params.set_print_realtime(false);
    params.set_print_timestamps(false);
    params.set_initial_prompt(prompt);
    if is_short {
        // Sin escalera de fallback de temperatura en clips cortos: evita tormentas de 10 s.
        params.set_temperature(0.0);
        params.set_temperature_inc(0.0);
        params.set_single_segment(true);
        params.set_max_tokens((16.0 + 10.0 * dur_s).ceil() as i32);
    }
    let budget = if dur_s < 5.0 {
        std::time::Duration::from_secs_f64((15.0 + dur_s).clamp(15.0, 22.0))
    } else {
        std::time::Duration::from_secs_f64((15.0 + dur_s * 1.5).min(35.0))
    };
    let started = std::time::Instant::now();
    params.set_abort_callback_safe(move || started.elapsed() >= budget);
    if state.full(params, audio).is_err() {
        if started.elapsed() >= budget {
            return Ok(SttResult {
                text: String::new(),
                dur_ms,
                rejected: Some("timeout"),
            });
        }
        return Err("Whisper falló");
    }
    let mut text = String::new();
    // A ghost line («Subtítulos realizados por la comunidad de Amara.org») in a
    // pause drops that line only: it never takes the rest of the take with it.
    for segment in state.as_iter() {
        if let Ok(s) = segment.to_str_lossy()
            && !hallucination(&s)
        {
            text.push(' ');
            text.push_str(&s);
        }
    }
    let clean = text.split_whitespace().collect::<Vec<_>>().join(" ");
    if is_repetition_loop(&clean, dur_s) {
        return Ok(SttResult {
            text: String::new(),
            dur_ms,
            rejected: Some("loop"),
        });
    }
    Ok(SttResult { text: clean, dur_ms, rejected: None })
}

pub async fn answer(native: &Arc<Native>, request: &Request) -> Answer {
    let Some(body) = request.data.as_ref().and_then(Value::as_object) else {
        return error(StatusCode::BAD_REQUEST, "Se esperaba {audio, format}");
    };
    let format = match body.get("format").and_then(Value::as_str) {
        Some("m4a") => "m4a",
        Some("wav") => "wav",
        _ => return error(StatusCode::BAD_REQUEST, "Formato de audio no válido (m4a o wav)"),
    };
    let Some(lang) = language(body.get("language").and_then(Value::as_str)) else {
        return error(StatusCode::BAD_REQUEST, "Idioma no válido (es, en o auto)");
    };
    let Some(audio_b64) = body
        .get("audio")
        .and_then(Value::as_str)
        .filter(|a| !a.is_empty())
    else {
        return error(StatusCode::BAD_REQUEST, "Falta el audio");
    };
    // Fast path: local GPU daemon (`comandos-voice-gpu`, 127.0.0.1:4782,
    // Whisper large-v3-turbo CUDA int8_float16 + Silero VAD, estrictamente
    // bloqueado a `es` por defecto o `en` si se eligió inglés en Ajustes).
    // Falls back seamlessly to built-in CPU Whisper if the GPU daemon is down.
    let gpu_lang = if lang == "en" { "en" } else { "es" };
    let extra_prompt = body
        .get("prompt")
        .and_then(Value::as_str)
        .filter(|p| !p.trim().is_empty() && p.chars().count() <= 400);
    let mut gpu_payload = json!({
        "audio": audio_b64,
        "format": format,
        "language": gpu_lang,
    });
    if let Some(p) = extra_prompt {
        gpu_payload["prompt"] = json!(p);
    }
    if let Ok(client) = reqwest::Client::builder()
        .timeout(std::time::Duration::from_secs(30))
        .build()
        && let Ok(resp) = client
            .post("http://127.0.0.1:4782/stt")
            .json(&gpu_payload)
            .send()
            .await
        && resp.status().is_success()
        && let Ok(val) = resp.json::<Value>().await
        && val.get("text").and_then(Value::as_str).is_some()
    {
        return reply(StatusCode::OK, &sanitize_gpu_response(val, gpu_lang));
    }

    let Some(audio) = base64::engine::general_purpose::STANDARD
        .decode(audio_b64)
        .ok()
        .filter(|a| !a.is_empty())
    else {
        return error(StatusCode::BAD_REQUEST, "Falta el audio");
    };
    let prompt = body
        .get("prompt")
        .and_then(Value::as_str)
        .filter(|p| !p.trim().is_empty() && p.chars().count() <= 400)
        .map_or_else(|| VOCABULARY.to_owned(), |p| format!("{VOCABULARY} {p}"));
    let path = model_path(&native.options().home);
    if !path.is_file() {
        start_download(path);
        return error(
            StatusCode::SERVICE_UNAVAILABLE,
            "Whisper se está preparando en tu equipo (baja el modelo una sola vez).",
        );
    }
    // Una a la vez: la siguiente espera a que termine la anterior.
    let mut slot = engine().lock().await;
    let ctx = match slot.as_ref() {
        Some(ctx) => ctx.clone(),
        None => {
            let load = path.clone();
            let loaded = tokio::task::spawn_blocking(move || {
                whisper_rs::WhisperContext::new_with_params(
                    &load,
                    whisper_rs::WhisperContextParameters::default(),
                )
            })
            .await;
            match loaded {
                Ok(Ok(ctx)) => {
                    let ctx = Arc::new(ctx);
                    *slot = Some(ctx.clone());
                    ctx
                }
                _ => return error(StatusCode::SERVICE_UNAVAILABLE, "No pude cargar Whisper"),
            }
        }
    };
    let done = tokio::task::spawn_blocking(move || {
        let samples = decode(&audio, format)?;
        transcribe(&ctx, &samples, lang, &prompt)
    })
    .await;
    drop(slot);
    match done {
        Ok(Ok(res)) => {
            let mut body = json!({"text": res.text, "dur_ms": res.dur_ms});
            if let Some(reason) = res.rejected {
                body["rejected"] = json!(reason);
            }
            reply(StatusCode::OK, &body)
        }
        Ok(Err(why)) => error(StatusCode::UNPROCESSABLE_ENTITY, why),
        Err(_) => error(StatusCode::SERVICE_UNAVAILABLE, "Whisper falló"),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// `STT_BENCH=<wav> cargo test … stt::tests::bench -- --ignored --nocapture`
    #[test]
    #[ignore]
    fn bench() {
        let file = std::env::var("STT_BENCH").expect("STT_BENCH");
        let wav = std::fs::read(&file).expect("wav");
        let samples = decode(&wav, if file.ends_with(".m4a") { "m4a" } else { "wav" }).expect("decode");
        let home = PathBuf::from(std::env::var("HOME").expect("HOME"));
        let ctx = whisper_rs::WhisperContext::new_with_params(
            &model_path(&home),
            whisper_rs::WhisperContextParameters::default(),
        )
        .expect("model");
        let prompts = std::env::var("STT_PROMPTS").map(|p| p.split('|').map(str::to_owned).collect::<Vec<_>>()).unwrap_or_else(|_| vec![VOCABULARY.to_owned()]);
        for prompt in &prompts {
            let t = std::time::Instant::now();
            let res = transcribe_with(&ctx, &samples, "es", prompt, 16, true).expect("stt");
            eprintln!(
                "{:>6} ms  {}  (rej={:?}) ← {}",
                t.elapsed().as_millis(),
                res.text,
                res.rejected,
                &prompt[..prompt.len().min(50)]
            );
        }
    }

    #[test]
    fn a_silent_take_is_not_a_phrase() {
        assert!(loudest(&[0.0; 16_000]) < QUIET);
        // Room hiss at −50 dBFS: quiet.
        let hiss: Vec<f32> = (0..16_000).map(|i| if i % 2 == 0 { 0.003 } else { -0.003 }).collect();
        assert!(loudest(&hiss) < QUIET);
        // One word in four seconds of silence: heard.
        let mut word = vec![0.0f32; 64_000];
        for (i, x) in word[30_000..33_000].iter_mut().enumerate() {
            *x = 0.1 * (i as f32 / 5.0).sin();
        }
        assert!(loudest(&word) > QUIET);
    }

    #[test]
    fn the_encoder_window_follows_the_audio() {
        assert_eq!(audio_ctx(6 * 16_000), 768); // piso seguro de 768 para evitar bucles en clips cortos
        assert_eq!(audio_ctx(0), 768);
        assert_eq!(audio_ctx(16 * 16_000), 960);
        assert_eq!(audio_ctx(29 * 16_000), 1500);
        assert_eq!(audio_ctx(60 * 16_000), 1500);
    }

    #[test]
    fn repetition_loops_are_rejected_without_blocking_normal_speech() {
        assert!(is_repetition_loop("enviar enviar enviar enviar enviar enviar", 1.0));
        assert!(is_repetition_loop("Scene. Scene. Scene. Scene. Scene. Scene.", 1.0));
        assert!(is_repetition_loop("no sé no sé no sé no sé", 1.5));
        assert!(is_repetition_loop("uno dos tres cuatro cinco seis siete ocho nueve diez", 1.0));
        assert!(!is_repetition_loop("Sí, sí, sí, necesito que arregles esto ahorita por favor.", 4.0));
        assert!(!is_repetition_loop("Hola, hola, hola, a ver si ya me escuchas bien.", 3.5));
        assert!(!is_repetition_loop("enviar", 1.0));
        assert!(!is_repetition_loop("repeat", 1.0));
        assert!(!is_repetition_loop("Revisa el archivo de configuración y dime qué falta.", 4.0));
    }

    #[test]
    fn only_known_languages_reach_whisper() {
        assert_eq!(language(None), Some("es"));
        assert_eq!(language(Some("en")), Some("en"));
        assert_eq!(language(Some("auto")), Some("auto"));
        assert_eq!(language(Some("xx; rm")), None);
    }

    #[test]
    fn a_long_take_is_cut_at_pauses_into_whole_windows() {
        let rate = RATE as usize;
        assert_eq!(pieces(&vec![0.1; 20 * rate]), vec![0..20 * rate]);
        // Five minutes of speech with a pause every 22 s.
        let mut take = vec![0.1f32; 300 * rate];
        for pause in (22..300).step_by(22) {
            take[pause * rate..pause * rate + rate / 2].fill(0.0);
        }
        let cuts = pieces(&take);
        assert_eq!(cuts.first().unwrap().start, 0);
        assert_eq!(cuts.last().unwrap().end, take.len());
        for w in cuts.windows(2) {
            assert_eq!(w[0].end, w[1].start, "no gap, no overlap");
        }
        for c in &cuts {
            assert!(c.len() <= PIECE_MAX * rate, "{c:?}");
            if c.end != take.len() {
                assert_eq!(take[c.end], 0.0, "cut in the pause: {c:?}");
            }
        }
    }

    #[test]
    fn whispers_subtitle_ghosts_are_not_words() {
        for ghost in [
            "",
            "  ",
            "Subtítulos realizados por la comunidad de Amara.org",
            "¡Gracias por ver el video!",
            "Thank you for watching.",
            "you",
            " ...",
        ] {
            assert!(hallucination(ghost), "{ghost}");
        }
        for said in ["Revisa el commit de ayer", "Gracias por ver eso tan rápido, súbelo"] {
            assert!(!hallucination(said), "{said}");
        }
    }

    #[test]
    fn gpu_fast_path_rejects_cyrillic_and_hallucinations() {
        let cyr = sanitize_gpu_response(
            json!({"text": "Okay, está perfecto. Oh Цент. Эмбер.", "dur_ms": 3000}),
            "es",
        );
        assert_eq!(cyr["text"], "");
        assert_eq!(cyr["rejected"], "hallucination");

        let ghost = sanitize_gpu_response(
            json!({"text": "Gracias por ver el video", "dur_ms": 1800}),
            "es",
        );
        assert_eq!(ghost["text"], "");
        assert_eq!(ghost["rejected"], "hallucination");

        let ok = sanitize_gpu_response(
            json!({"text": "  Revisa el commit en main.  ", "dur_ms": 2500}),
            "es",
        );
        assert_eq!(ok["text"], "Revisa el commit en main.");
        assert!(ok.get("rejected").is_none());
    }

    #[test]
    fn a_wav_decodes_to_16k_mono() {
        // Medio segundo estéreo a 32 kHz: queda mono a 16 kHz.
        let mut wav = Vec::new();
        let frames = 16_000u32;
        let data = frames * 2 * 2;
        wav.extend_from_slice(b"RIFF");
        wav.extend_from_slice(&(36 + data).to_le_bytes());
        wav.extend_from_slice(b"WAVEfmt ");
        wav.extend_from_slice(&16u32.to_le_bytes());
        wav.extend_from_slice(&1u16.to_le_bytes());
        wav.extend_from_slice(&2u16.to_le_bytes());
        wav.extend_from_slice(&32_000u32.to_le_bytes());
        wav.extend_from_slice(&(32_000u32 * 4).to_le_bytes());
        wav.extend_from_slice(&4u16.to_le_bytes());
        wav.extend_from_slice(&16u16.to_le_bytes());
        wav.extend_from_slice(b"data");
        wav.extend_from_slice(&data.to_le_bytes());
        for _ in 0..frames {
            wav.extend_from_slice(&8192i16.to_le_bytes());
            wav.extend_from_slice(&8192i16.to_le_bytes());
        }
        let samples = decode(&wav, "wav").expect("wav");
        assert_eq!(samples.len(), 8_000);
        assert!((samples[100] - 0.25).abs() < 0.01);
        assert!(decode(b"no es audio", "m4a").is_err());
    }
}
