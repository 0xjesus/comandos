//! Feed de respuestas y permisos (`~/.claude/hooks/replies.jsonl`) para el Modo auto
//! y «Leer lo nuevo» del teléfono, que lo lee con `GET /replies` del tablero.
//!
//! Lo escriben los hooks en el momento del evento, sin leer transcripts (el
//! `.jsonl` de Claude Code puede ir atrás del último turno):
//! - `done`: un `Stop`, con su `last_assistant_message` (o el `--full` de los
//!   adaptadores de Codex, Gemini, etc.).
//! - `ask`: un `PermissionRequest` o, en versiones sin él, un `Notification` de
//!   permiso. Cada pane tiene a lo más una pregunta abierta.
//! - `ask_cleared`: la pregunta abierta ya no está (`PostToolUse`, otro prompt, el
//!   `Stop` del turno o el fin de la sesión). Lleva el `turn` de su `ask`.
//!
//! Cada línea es un evento con `seq` creciente. Un candado (`replies.jsonl.lock`,
//! `flock(2)` como el de `events.jsonl`) cubre el archivo y el estado de cada pane
//! (`replies-state/`): la generación de prompts y la pregunta abierta. Un mismo
//! `Stop` entregado dos veces da el mismo `turn` y no se repite. El archivo guarda
//! las últimas [`KEEP`] líneas cuando pasa de [`MAX_LINES`].
use serde_json::{Map, Value, json};
use sha2::{Digest, Sha256};
use std::fs::{self, File, OpenOptions};
use std::io::Write;
use std::os::unix::fs::OpenOptionsExt;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

/// Bajo `~/.claude/hooks`.
pub const FILE: &str = "replies.jsonl";
/// Estado de cada pane (generación de prompts y pregunta abierta).
pub const STATE_DIR: &str = "replies-state";
/// Eventos que quedan tras recortar (y los que el tablero guarda en memoria).
pub const KEEP: usize = 500;
const MAX_LINES: usize = 1000;
/// Tope del texto de un `done` (una respuesta larga se ofrece completa aparte).
pub const MAX_TEXT: usize = 16_000;
/// Tope del texto de un `ask`.
pub const MAX_ASK: usize = 600;

/// Dónde ocurrió: los mismos `session` (tmux `#S`) y `pane` (`%N`) que `/state`.
pub struct Place<'a> {
    pub session: &'a str,
    pub pane: &'a str,
    pub agent: &'a str,
    /// `session_id` del agente: separa conversaciones del mismo pane.
    pub conversation: &'a str,
}

pub enum Signal<'a> {
    /// `UserPromptSubmit`: empieza otro turno y cierra la pregunta abierta.
    Prompt,
    /// `Stop`. `id` es el id de turno o de prompt del agente si lo da.
    Done { text: &'a str, id: &'a str },
    /// Un permiso a la vista. `material` identifica la petición (herramienta y
    /// entrada); `fallback` (el `Notification`) no sustituye una ya abierta.
    Ask {
        text: &'a str,
        material: &'a str,
        fallback: bool,
    },
    /// La pregunta abierta, si la hay, ya no está.
    Cleared,
}

/// Texto de un `PermissionRequest` para leerlo en voz alta: la pregunta y sus
/// opciones de `AskUserQuestion`, el plan de `ExitPlanMode` o `Herramienta · qué`.
pub fn ask_summary(tool: &str, input: &Value) -> String {
    let text = match tool {
        "AskUserQuestion" => {
            let first = &input["questions"][0];
            let mut out = first["question"].as_str().unwrap_or("").trim().to_owned();
            let options: Vec<String> = first["options"]
                .as_array()
                .map(|options| {
                    options
                        .iter()
                        .filter_map(|o| o["label"].as_str().or_else(|| o.as_str()))
                        .enumerate()
                        .map(|(i, label)| format!("{}. {}", i + 1, label.trim()))
                        .collect()
                })
                .unwrap_or_default();
            if !options.is_empty() {
                out = format!("{out} {}", options.join(", "));
            }
            out
        }
        "ExitPlanMode" => {
            let plan = input["plan"].as_str().unwrap_or("").trim();
            format!("Plan listo para aprobar. {plan}")
        }
        _ => {
            let pick = [
                "command",
                "file_path",
                "path",
                "url",
                "pattern",
                "query",
                "description",
                "prompt",
            ]
            .iter()
            .find_map(|k| input[*k].as_str())
            .unwrap_or("");
            let pick = pick.lines().next().unwrap_or("").trim();
            if pick.is_empty() {
                tool.to_owned()
            } else {
                format!("{tool} · {pick}")
            }
        }
    };
    clip(text.trim(), MAX_ASK)
}

fn clip(text: &str, max: usize) -> String {
    match text.char_indices().nth(max) {
        Some((i, _)) => format!("{}…", &text[..i]),
        None => text.to_owned(),
    }
}

/// Id estable: los mismos datos dan el mismo id en cualquier entrega.
fn digest(prefix: &str, parts: &[&str]) -> String {
    let mut hash = Sha256::new();
    for part in parts {
        hash.update(part.as_bytes());
        hash.update([0]);
    }
    let hex: String = hash.finalize()[..8]
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect();
    format!("{prefix}-{hex}")
}

/// Nombre del archivo de estado de un pane.
fn state_name(place: &Place) -> String {
    let clean = |s: &str| -> String {
        s.chars()
            .map(|c| {
                if c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '-') {
                    c
                } else {
                    '-'
                }
            })
            .take(80)
            .collect()
    };
    format!(
        "{}--{}.json",
        clean(place.session),
        clean(place.pane.strip_prefix('%').unwrap_or(place.pane))
    )
}

fn state_path(hooks: &Path, place: &Place) -> PathBuf {
    hooks.join(STATE_DIR).join(state_name(place))
}

fn read_state(path: &Path) -> Map<String, Value> {
    fs::read(path)
        .ok()
        .and_then(|b| serde_json::from_slice::<Value>(&b).ok())
        .and_then(|v| v.as_object().cloned())
        .unwrap_or_default()
}

/// El candado del feed; si no llega en 3 s se escribe igual (como `events.jsonl`).
fn lock(hooks: &Path) -> Option<File> {
    let mut path = hooks.join(FILE).into_os_string();
    path.push(".lock");
    let file = OpenOptions::new()
        .append(true)
        .create(true)
        .mode(0o600)
        .open(path)
        .ok()?;
    let deadline = Instant::now() + Duration::from_secs(3);
    while file.try_lock().is_err() && Instant::now() < deadline {
        std::thread::sleep(Duration::from_millis(5));
    }
    Some(file)
}

/// Los eventos del archivo, en orden; una línea rota (o a medio escribir) se salta.
pub fn read(path: &Path) -> Vec<Value> {
    let Ok(bytes) = fs::read(path) else {
        return Vec::new();
    };
    parse(&bytes)
}

pub fn parse(bytes: &[u8]) -> Vec<Value> {
    bytes
        .split(|&b| b == b'\n')
        .filter_map(|line| serde_json::from_slice::<Value>(line).ok())
        .filter(|v| v["seq"].as_u64().is_some())
        .collect()
}

/// Escribe `bytes` en `path` por archivo temporal y `rename` (nunca a medias).
fn replace(path: &Path, bytes: &[u8]) -> std::io::Result<()> {
    let mut tmp = path.as_os_str().to_owned();
    tmp.push(format!(".{}.tmp", std::process::id()));
    let tmp = PathBuf::from(tmp);
    let result = (|| {
        let mut file = OpenOptions::new()
            .write(true)
            .create(true)
            .truncate(true)
            .mode(0o600)
            .open(&tmp)?;
        file.write_all(bytes)?;
        fs::rename(&tmp, path)
    })();
    if result.is_err() {
        let _ = fs::remove_file(&tmp);
    }
    result
}

/// `PostToolUse`: barato cuando no hay pregunta abierta (lee un archivo pequeño).
pub fn clear_if_open(hooks: &Path, place: &Place, now_ms: i64) -> Vec<Value> {
    if read_state(&state_path(hooks, place))
        .get("ask")
        .is_none_or(Value::is_null)
    {
        return Vec::new();
    }
    record(hooks, place, Signal::Cleared, now_ms)
}

/// Aplica una señal del hook y devuelve los eventos que añadió al feed.
pub fn record(hooks: &Path, place: &Place, signal: Signal, now_ms: i64) -> Vec<Value> {
    if fs::create_dir_all(hooks.join(STATE_DIR)).is_err() {
        return Vec::new();
    }
    let _lock = lock(hooks);
    let journal = hooks.join(FILE);
    let existing = read(&journal);
    let mut seq = existing
        .last()
        .and_then(|e| e["seq"].as_u64())
        .unwrap_or(0);
    let state_file = state_path(hooks, place);
    let mut state = read_state(&state_file);
    let before = state.clone();
    let generation = state.get("gen").and_then(Value::as_u64).unwrap_or(0);
    let pane = if place.pane.is_empty() {
        Value::Null
    } else {
        Value::from(place.pane)
    };
    let mut out: Vec<Value> = Vec::new();
    let mut emit = |agent: &str, kind: &str, turn: &str, text: &str| {
        seq += 1;
        out.push(json!({
            "seq": seq, "session": place.session, "pane": pane, "agent": agent,
            "kind": kind, "turn": turn, "text": text, "at_ms": now_ms,
        }));
    };
    let clear = |state: &mut Map<String, Value>, emit: &mut dyn FnMut(&str, &str, &str, &str)| {
        if let Some(open) = state.get("ask").filter(|v| !v.is_null()).cloned() {
            state.insert("ask".into(), Value::Null);
            let agent = open["agent"].as_str().unwrap_or(place.agent);
            emit(agent, "ask_cleared", open["turn"].as_str().unwrap_or(""), "");
        }
    };
    match signal {
        Signal::Prompt => {
            clear(&mut state, &mut emit);
            state.insert("gen".into(), (generation + 1).into());
        }
        Signal::Cleared => clear(&mut state, &mut emit),
        Signal::Done { text, id } => {
            clear(&mut state, &mut emit);
            let generation = format!("g{generation}");
            let id = if id.is_empty() { generation.as_str() } else { id };
            let turn = digest(
                "d",
                &[place.agent, place.session, place.pane, place.conversation, id, text],
            );
            let seen = existing.iter().any(|e| {
                e["kind"] == "done"
                    && e["turn"] == turn.as_str()
                    && e["session"] == place.session
                    && e["pane"] == pane
            });
            if !seen {
                emit(place.agent, "done", &turn, &clip(text.trim(), MAX_TEXT));
            }
        }
        Signal::Ask {
            text,
            material,
            fallback,
        } => {
            let open = state.get("ask").filter(|v| !v.is_null()).cloned();
            let repeated = open
                .as_ref()
                .is_some_and(|open| fallback || open["material"] == material);
            if !repeated {
                clear(&mut state, &mut emit);
                let asks = state.get("asks").and_then(Value::as_u64).unwrap_or(0) + 1;
                let turn = digest(
                    "a",
                    &[
                        place.agent,
                        place.session,
                        place.pane,
                        place.conversation,
                        &generation.to_string(),
                        &asks.to_string(),
                        material,
                    ],
                );
                emit(place.agent, "ask", &turn, &clip(text.trim(), MAX_ASK));
                state.insert("asks".into(), asks.into());
                state.insert(
                    "ask".into(),
                    json!({"turn": turn, "material": material, "agent": place.agent}),
                );
            }
        }
    }
    if !out.is_empty() {
        let mut lines = String::new();
        for event in &out {
            lines.push_str(&event.to_string());
            lines.push('\n');
        }
        if existing.len() + out.len() > MAX_LINES {
            let mut all: Vec<&Value> = existing.iter().chain(out.iter()).collect();
            let drop = all.len().saturating_sub(KEEP);
            all.drain(..drop);
            let text: String = all.iter().map(|e| format!("{e}\n")).collect();
            let _ = replace(&journal, text.as_bytes());
        } else if let Ok(mut file) = OpenOptions::new()
            .append(true)
            .create(true)
            .mode(0o600)
            .open(&journal)
        {
            let _ = file.write_all(lines.as_bytes());
        }
    }
    if state != before {
        let _ = replace(&state_file, Value::Object(state).to_string().as_bytes());
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    struct Home(PathBuf);
    impl Home {
        fn new(tag: &str) -> Self {
            let dir = std::env::temp_dir().join(format!("replies-{tag}-{}", std::process::id()));
            let _ = fs::remove_dir_all(&dir);
            fs::create_dir_all(&dir).unwrap();
            Home(dir)
        }
    }
    impl Drop for Home {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    fn place<'a>(session: &'a str, pane: &'a str) -> Place<'a> {
        Place {
            session,
            pane,
            agent: "claude",
            conversation: "conv-1",
        }
    }

    fn kinds(events: &[Value]) -> Vec<&str> {
        events.iter().map(|e| e["kind"].as_str().unwrap()).collect()
    }

    #[test]
    fn the_same_stop_delivered_twice_is_one_done() {
        let home = Home::new("dedupe");
        let at = place("relotto", "%3");
        let done = || Signal::Done {
            text: "Listo, ya quedó.",
            id: "",
        };
        let first = record(&home.0, &at, done(), 10);
        assert_eq!(kinds(&first), ["done"]);
        assert!(record(&home.0, &at, done(), 11).is_empty());
        // Another turn (a new prompt) with the same words is another reply.
        record(&home.0, &at, Signal::Prompt, 12);
        let again = record(&home.0, &at, done(), 13);
        assert_eq!(kinds(&again), ["done"]);
        assert_ne!(again[0]["turn"], first[0]["turn"]);
        // An agent's own turn id decides on its own.
        let a = record(&home.0, &at, Signal::Done { text: "x", id: "t-9" }, 14);
        let b = record(&home.0, &at, Signal::Done { text: "x", id: "t-9" }, 15);
        assert_eq!((a.len(), b.len()), (1, 0));
        assert_eq!(read(&home.0.join(FILE)).len(), 3);
    }

    #[test]
    fn events_carry_session_pane_and_ascending_seq() {
        let home = Home::new("order");
        record(&home.0, &place("relotto", "%3"), Signal::Done { text: "uno", id: "" }, 1);
        record(&home.0, &place("threads", "%12"), Signal::Done { text: "dos", id: "" }, 2);
        record(&home.0, &place("solo", ""), Signal::Done { text: "tres", id: "" }, 3);
        let all = read(&home.0.join(FILE));
        let seqs: Vec<u64> = all.iter().map(|e| e["seq"].as_u64().unwrap()).collect();
        assert_eq!(seqs, [1, 2, 3]);
        assert_eq!(all[1]["session"], "threads");
        assert_eq!(all[1]["pane"], "%12");
        assert_eq!(all[1]["agent"], "claude");
        assert_eq!(all[1]["text"], "dos");
        assert_eq!(all[1]["at_ms"], 2);
        assert_eq!(all[2]["pane"], Value::Null);
    }

    #[test]
    fn an_ask_is_cleared_once_by_the_tool_the_prompt_or_the_stop() {
        let home = Home::new("ask");
        let at = place("relotto", "%3");
        let ask = |material| Signal::Ask {
            text: "Bash · git push",
            material,
            fallback: false,
        };
        let opened = record(&home.0, &at, ask("Bash{git push}"), 1);
        assert_eq!(kinds(&opened), ["ask"]);
        // The same request again, or the Notification behind it, adds nothing.
        assert!(record(&home.0, &at, ask("Bash{git push}"), 2).is_empty());
        let note = Signal::Ask {
            text: "Claude needs your permission to use Bash",
            material: "n",
            fallback: true,
        };
        assert!(record(&home.0, &at, note, 3).is_empty());
        // Another pane's tool does not touch it.
        assert!(clear_if_open(&home.0, &place("relotto", "%4"), 4).is_empty());
        let cleared = clear_if_open(&home.0, &at, 5);
        assert_eq!(kinds(&cleared), ["ask_cleared"]);
        assert_eq!(cleared[0]["turn"], opened[0]["turn"]);
        assert!(clear_if_open(&home.0, &at, 6).is_empty());
        // The same command asked again later in the turn is a new question.
        let again = record(&home.0, &at, ask("Bash{git push}"), 7);
        assert_eq!(kinds(&again), ["ask"]);
        assert_ne!(again[0]["turn"], opened[0]["turn"]);
        // A different request while one is open replaces it.
        let other = record(&home.0, &at, ask("Write{a.txt}"), 8);
        assert_eq!(kinds(&other), ["ask_cleared", "ask"]);
        assert_eq!(other[0]["turn"], again[0]["turn"]);
        // The Stop closes the question before the reply.
        let stop = record(&home.0, &at, Signal::Done { text: "No lo hice.", id: "" }, 9);
        assert_eq!(kinds(&stop), ["ask_cleared", "done"]);
        // The Notification alone opens one when no PermissionRequest came.
        let note = Signal::Ask {
            text: "Claude needs your permission to use Bash",
            material: "n",
            fallback: true,
        };
        assert_eq!(kinds(&record(&home.0, &at, note, 10)), ["ask"]);
        assert_eq!(kinds(&record(&home.0, &at, Signal::Prompt, 11)), ["ask_cleared"]);
        let seqs: Vec<u64> = read(&home.0.join(FILE))
            .iter()
            .map(|e| e["seq"].as_u64().unwrap())
            .collect();
        assert_eq!(seqs, (1..=seqs.len() as u64).collect::<Vec<_>>());
    }

    #[test]
    fn the_file_keeps_the_last_events_and_seq_keeps_growing() {
        let home = Home::new("trim");
        let at = place("relotto", "%3");
        // A full file (written directly: a thousand hook runs would be slow here).
        let full: String = (1..=MAX_LINES)
            .map(|seq| format!("{}\n", json!({"seq": seq, "session": "relotto", "pane": "%3",
                "agent": "claude", "kind": "done", "turn": format!("d-{seq}"), "text": "r", "at_ms": 0})))
            .collect();
        fs::write(home.0.join(FILE), full).unwrap();
        record(&home.0, &at, Signal::Done { text: "r", id: "otra" }, 0);
        let all = read(&home.0.join(FILE));
        assert_eq!(all.len(), KEEP);
        assert_eq!(all.last().unwrap()["seq"], (MAX_LINES + 1) as u64);
        let next = record(&home.0, &at, Signal::Done { text: "r", id: "más" }, 0);
        assert_eq!(next[0]["seq"], (MAX_LINES + 2) as u64);
    }

    #[test]
    fn permission_requests_read_as_short_questions() {
        assert_eq!(
            ask_summary("Bash", &json!({"command": "git push origin main\necho", "description": "Push"})),
            "Bash · git push origin main"
        );
        assert_eq!(
            ask_summary(
                "AskUserQuestion",
                &json!({"questions": [{"question": "Cuál rama?", "options": [{"label": "main"}, {"label": "dev"}]}]})
            ),
            "Cuál rama? 1. main, 2. dev"
        );
        assert_eq!(ask_summary("mcp__x__y", &json!({})), "mcp__x__y");
    }
}
