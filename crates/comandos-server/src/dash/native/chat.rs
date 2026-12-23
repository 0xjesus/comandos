//! Chat view of a session: the last turns of its Claude Code, Codex, Oh My Pi, OpenCode
//! or Antigravity conversation (`chat_sources`). Read-only,
//! bounded tail, and cheap to poll: an unchanged transcript answers `unchanged`.
use super::{Answer, Entry, Key, Native, NativeRoute, Verb, chat_sources::{self, Source}, reply};
use crate::Request;
use comandos_runtime::{
    pane_snapshot::{PaneInspector, PaneRef},
    session_configuration,
};
use http::StatusCode;
use comandos_core::chat_markdown::{escape, to_html};
use serde_json::{Value, json};
use std::{
    collections::{HashMap, VecDeque, hash_map::DefaultHasher},
    fs::File,
    hash::{Hash, Hasher},
    io::{Read, Seek, SeekFrom},
    path::{Path, PathBuf},
    process::{Command, Stdio},
    sync::{Arc, Mutex, OnceLock},
    time::{Duration, Instant},
};

pub const ROUTES: &[Entry] = &[
    Entry {
        verb: Verb::Post,
        key: Key::Path("/chat/transcript"),
        route: NativeRoute::Chat,
    },
    Entry {
        verb: Verb::Get,
        key: Key::Path("/chat/media"),
        route: NativeRoute::ChatMedia,
    },
    Entry {
        verb: Verb::Post,
        key: Key::Path("/chat/open-file"),
        route: NativeRoute::ChatOpenFile,
    },
];
const TAIL: u64 = 1536 * 1024;
/// A screenshot or a pasted image is one record of a megabyte or more, so a few of
/// them fill [`TAIL`] and the chat showed one answer for as long as the agent kept
/// taking them. The window grows (×4) until it holds [`MAX_MESSAGES`], up to this.
const MAX_TAIL: u64 = 24 * 1024 * 1024;
pub(super) const MAX_MESSAGES: usize = 80;
/// Far above any message a person sends (a 3-hour dictation is ~130 000
/// characters): the rendered chat shows a dictation whole, never cut.
const MAX_TEXT: usize = 400_000;
/// Inspecting processes is the expensive part; a pane keeps its transcript while its pid does.
const PATH_TTL: Duration = Duration::from_secs(20);

type PathCache = Mutex<HashMap<String, (Instant, String, String, String)>>;
fn paths() -> &'static PathCache {
    static CACHE: OnceLock<PathCache> = OnceLock::new();
    CACHE.get_or_init(Default::default)
}
fn gate() -> Arc<tokio::sync::Semaphore> {
    static GATE: OnceLock<Arc<tokio::sync::Semaphore>> = OnceLock::new();
    GATE.get_or_init(|| Arc::new(tokio::sync::Semaphore::new(2)))
        .clone()
}
fn error(status: StatusCode, message: &str) -> Answer {
    reply(status, &json!({"error":message}))
}

pub(super) fn clip(text: &str) -> String {
    let text = text.trim();
    match text.char_indices().nth(MAX_TEXT) {
        Some((i, _)) => format!("{}…", &text[..i]),
        None => text.to_owned(),
    }
}
/// Injected context, slash-command plumbing and reminders are not conversation.
pub(super) fn noise(text: &str) -> bool {
    let t = text.trim_start();
    t.is_empty()
        || t.starts_with('<')
        // Codex puts the project's AGENTS.md in front of the first prompt.
        || t.starts_with("# AGENTS.md instructions")
        || t.starts_with("Caveat:")
        || t.starts_with("[Request interrupted")
}
/// Codex's `exec` sends code (`tools.exec_command({cmd:"ls -la", …})`): the command
/// in it, or the code's first line.
fn code_command(code: &str) -> String {
    for key in ["cmd:", "\"cmd\":", "command:"] {
        if let Some(at) = code.find(key) {
            let rest = code[at + key.len()..].trim_start();
            if let Some(body) = rest.strip_prefix('"') {
                let mut out = String::new();
                let mut chars = body.chars();
                while let Some(c) = chars.next() {
                    match c {
                        '\\' => {
                            if let Some(n) = chars.next() {
                                out.push(if n == 'n' { ' ' } else { n });
                            }
                        }
                        '"' => return out,
                        c => out.push(c),
                    }
                }
            }
        }
    }
    code.lines().map(str::trim).find(|l| !l.is_empty()).unwrap_or("").to_owned()
}

pub(super) fn tool_line(name: &str, input: &Value) -> String {
    let input = match input {
        Value::String(s) => serde_json::from_str(s).unwrap_or_else(|_| serde_json::json!({ "command": code_command(s) })),
        v => v.clone(),
    };
    // Claude/Codex/OpenCode/Oh My Pi use these keys; Antigravity capitalises its own.
    let pick = ["command", "file_path", "path", "pattern", "query", "url", "description", "cmd", "filePath", "CommandLine", "AbsolutePath", "Path", "SearchPath", "Query", "Url"]
        .iter()
        .find_map(|k| match &input[*k] {
            Value::String(s) => Some(s.clone()),
            Value::Array(a) => Some(
                a.iter()
                    .filter_map(Value::as_str)
                    .collect::<Vec<_>>()
                    .join(" "),
            ),
            _ => None,
        })
        .unwrap_or_default();
    let pick: String = pick.lines().next().unwrap_or("").chars().take(160).collect();
    if pick.is_empty() { name.to_owned() } else { format!("{name} · {pick}") }
}

/// Turns transcript records (Claude Code or Codex rollout) into `(role, text)` pairs.
pub fn parse(records: &str) -> Vec<(&'static str, String)> {
    let mut out: Vec<(&'static str, String)> = Vec::new();
    let mut push = |role: &'static str, text: String| {
        if role == "t"
            && let Some(last) = out.last_mut()
            && last.0 == "t"
        {
            last.1.push('\n');
            last.1.push_str(&text);
            return;
        }
        out.push((role, text));
    };
    for row in records.lines() {
        let Ok(record) = serde_json::from_str::<Value>(row) else {
            continue;
        };
        // Compaction summaries are context for the model, not something the person said.
        if record["isSidechain"] == true || record["isMeta"] == true || record["isCompactSummary"] == true {
            continue;
        }
        if record["type"] == "response_item" {
            let p = &record["payload"];
            match p["type"].as_str() {
                Some("message") => {
                    let role = match p["role"].as_str() {
                        Some("user") => "u",
                        Some("assistant") => "a",
                        _ => continue,
                    };
                    let text: String = p["content"]
                        .as_array()
                        .into_iter()
                        .flatten()
                        .filter_map(|c| c["text"].as_str())
                        .collect::<Vec<_>>()
                        .join("\n");
                    if !noise(&text) {
                        push(role, clip(&text));
                    }
                }
                Some("function_call" | "custom_tool_call" | "local_shell_call") => {
                    let name = p["name"].as_str().unwrap_or("tool");
                    let args = if p["arguments"].is_null() { &p["input"] } else { &p["arguments"] };
                    push("t", tool_line(name, args));
                }
                _ => {}
            }
            continue;
        }
        // Muse Code: `{"payload_type":"runtime.session","payload":{"event":{"kind":…}}}`;
        // `started` with a `prompt` is what the person sent, the committed message
        // the reply.
        if record["payload_type"] == "runtime.session" {
            let ev = &record["payload"]["event"];
            match ev["kind"].as_str() {
                Some("started") => {
                    if let Some(text) = ev["prompt"].as_str().filter(|t| !noise(t)) {
                        push("u", clip(text));
                    }
                }
                Some("assistant_message_committed") => {
                    if let Some(text) = ev["text"].as_str().filter(|t| !noise(t)) {
                        push("a", clip(text));
                    }
                }
                _ => {}
            }
            continue;
        }
        // Oh My Pi: `{"type":"message","message":{"role":…,"content":[…]}}`.
        if record["type"] == "message" {
            let m = &record["message"];
            let role = match m["role"].as_str() {
                Some("user") => "u",
                Some("assistant") => "a",
                _ => continue,
            };
            match &m["content"] {
                Value::String(text) if !noise(text) => push(role, clip(text)),
                Value::Array(parts) => {
                    for part in parts {
                        match part["type"].as_str() {
                            Some("text") => {
                                if let Some(text) = part["text"].as_str().filter(|t| !noise(t)) {
                                    push(role, clip(text));
                                }
                            }
                            Some("toolCall") => push(
                                "t",
                                tool_line(part["name"].as_str().unwrap_or("tool"), &part["arguments"]),
                            ),
                            _ => {}
                        }
                    }
                }
                _ => {}
            }
            continue;
        }
        let role = match record["type"].as_str() {
            Some("user") => "u",
            Some("assistant") => "a",
            _ => continue,
        };
        match &record["message"]["content"] {
            Value::String(text) if !noise(text) => push(role, clip(text)),
            Value::Array(parts) => {
                for part in parts {
                    match part["type"].as_str() {
                        Some("text") => {
                            if let Some(text) = part["text"].as_str().filter(|t| !noise(t)) {
                                push(role, clip(text));
                            }
                        }
                        Some("tool_use") => push(
                            "t",
                            tool_line(part["name"].as_str().unwrap_or("tool"), &part["input"]),
                        ),
                        _ => {}
                    }
                }
            }
            _ => {}
        }
    }
    let skip = out.len().saturating_sub(MAX_MESSAGES);
    out.into_iter().skip(skip).collect()
}

/// The last `tail` bytes from the first whole record on, and whether that reached the start.
fn read_tail(path: &str, tail: u64) -> Option<(String, bool)> {
    let mut file = File::open(path).ok()?;
    let len = file.metadata().ok()?.len();
    let start = len.saturating_sub(tail);
    file.seek(SeekFrom::Start(start)).ok()?;
    let mut bytes = Vec::new();
    file.take(tail).read_to_end(&mut bytes).ok()?;
    let slice = if start > 0 {
        // One record longer than the whole window: nothing whole in it yet.
        match bytes.iter().position(|b| *b == b'\n') {
            Some(i) => &bytes[i + 1..],
            None => &[][..],
        }
    } else {
        &bytes
    };
    Some((String::from_utf8_lossy(slice).into_owned(), start == 0))
}

/// The latest messages of a transcript: a full window when the file has one.
fn recent(path: &str) -> Vec<(&'static str, String)> {
    let mut tail = TAIL;
    loop {
        let Some((records, whole)) = read_tail(path, tail) else {
            return Vec::new();
        };
        let messages = parse(&records);
        if messages.len() >= MAX_MESSAGES || whole || tail >= MAX_TAIL {
            return messages;
        }
        tail = (tail * 4).min(MAX_TAIL);
    }
}

const BUBBLE_CACHE_CAP: usize = 512;
const MAX_MEDIA_BYTES: u64 = 25 * 1024 * 1024;

struct BubbleCache {
    map: HashMap<(u64, u8, usize), String>,
    order: VecDeque<(u64, u8, usize)>,
}

fn bubble_cache() -> &'static Mutex<BubbleCache> {
    static CACHE: OnceLock<Mutex<BubbleCache>> = OnceLock::new();
    CACHE.get_or_init(|| {
        Mutex::new(BubbleCache {
            map: HashMap::with_capacity(BUBBLE_CACHE_CAP),
            order: VecDeque::with_capacity(BUBBLE_CACHE_CAP),
        })
    })
}

fn bubble_cache_key(role: &str, text: &str) -> (u64, u8, usize) {
    let mut h = DefaultHasher::new();
    role.hash(&mut h);
    text.hash(&mut h);
    let r = role.as_bytes().first().copied().unwrap_or(0);
    (h.finish(), r, text.len())
}

/// One message as the phone draws it. Agent answers and prompts carry their markdown as
/// HTML in `.cv-body` and big buttons below (labels come from the CSS, so copying the
/// bubble's text never picks them up); tool calls are slim lines.
/// Cached in a bounded LRU so unchanged messages cost 0 µs per poll.
pub fn bubble(role: &str, text: &str) -> String {
    let key = bubble_cache_key(role, text);
    if let Ok(guard) = bubble_cache().lock()
        && let Some(hit) = guard.map.get(&key)
    {
        return hit.clone();
    }
    const COPY: &str = "<button type=\"button\" class=\"cv-act\" data-cv-act=\"copy\" aria-label=\"Copiar\"></button>";
    let rendered = match role {
        "a" => format!(
            "<div class=\"cv-ai\"><div class=\"cv-body\">{}</div><div class=\"cv-acts\" contenteditable=\"false\">{COPY}<button type=\"button\" class=\"cv-act\" data-cv-act=\"read\" aria-label=\"Leer en voz alta\"></button><button type=\"button\" class=\"cv-act\" data-cv-act=\"edit\" aria-label=\"Editar para copiar\"></button><button type=\"button\" class=\"cv-act\" data-cv-act=\"done\" aria-label=\"Listo\"></button><button type=\"button\" class=\"cv-act\" data-cv-act=\"undo\" aria-label=\"Deshacer cambios\"></button></div></div>",
            to_html(text)
        ),
        "u" => format!("<div class=\"cv-me\"><div class=\"cv-body\">{}</div><div class=\"cv-acts\">{COPY}</div></div>", to_html(text)),
        _ => {
            let lines: String = text.lines().map(|l| format!("<span>{}</span>", escape(l))).collect();
            format!("<div class=\"cv-tool\">{lines}</div>")
        }
    };
    if let Ok(mut guard) = bubble_cache().lock() {
        if guard.map.len() >= BUBBLE_CACHE_CAP
            && let Some(oldest) = guard.order.pop_front()
        {
            guard.map.remove(&oldest);
        }
        if !guard.map.contains_key(&key) {
            guard.order.push_back(key);
        }
        guard.map.insert(key, rendered.clone());
    }
    rendered
}

/// The choice an agent is waiting on, read from its screen (`ask.rs`): what every
/// chat view draws as a card. `None` when nothing waits.
pub fn ask(screen: &str) -> Option<Value> {
    super::ask::parse(screen).map(|m| super::ask::to_json(&m))
}

/// Claude Code can carry a conversation on in a background job (a fork, or one
/// sent to the background): the pane's process keeps its first session id, the
/// screen shows the job, and the first transcript ends with a `continued-in`
/// record. Follow it to the job's transcript (`<config>/jobs/*/state.json`, the
/// one that moved last) so the chat shows what the pane shows.
fn continued(mut path: String) -> String {
    for _ in 0..4 {
        match next_transcript(&path) {
            Some(next) if next != path => path = next,
            _ => break,
        }
    }
    path
}

fn next_transcript(path: &str) -> Option<String> {
    let mut file = File::open(path).ok()?;
    let len = file.metadata().ok()?.len();
    file.seek(SeekFrom::Start(len.saturating_sub(8192))).ok()?;
    let mut tail = Vec::new();
    file.read_to_end(&mut tail).ok()?;
    let last = String::from_utf8_lossy(&tail);
    let last: Value = serde_json::from_str(last.lines().rev().find(|l| !l.trim().is_empty())?).ok()?;
    if last["type"] != "continued-in" {
        return None;
    }
    let sid = last["sessionId"].as_str()?;
    let into = last["continuedInSessionId"].as_str().unwrap_or("");
    let project = std::path::Path::new(path).parent()?;
    let config = project.parent()?.parent()?;
    let mut best: Option<(std::time::SystemTime, String)> = None;
    for job in std::fs::read_dir(config.join("jobs")).ok()?.flatten() {
        let Ok(text) = std::fs::read_to_string(job.path().join("state.json")) else {
            continue;
        };
        let Ok(state) = serde_json::from_str::<Value>(&text) else {
            continue;
        };
        let job_sid = state["sessionId"].as_str().unwrap_or("");
        let related = state["forkParentSessionId"].as_str() == Some(sid) || (!into.is_empty() && job_sid == into);
        if !related || job_sid.is_empty() || job_sid.contains('/') {
            continue;
        }
        let candidate = project.join(format!("{job_sid}.jsonl"));
        let Ok(modified) = std::fs::metadata(&candidate).and_then(|m| m.modified()) else {
            continue;
        };
        if best.as_ref().is_none_or(|(at, _)| modified > *at) {
            best = Some((modified, candidate.to_string_lossy().into_owned()));
        }
    }
    best.map(|(_, p)| p)
}

/// The token of a live agent's chat before its transcript exists.
const FRESH: &str = "fresh";

pub async fn answer(native: &Arc<Native>, request: &Request) -> Answer {
    let Some(body) = request.data.as_ref().and_then(Value::as_object) else {
        return error(StatusCode::BAD_REQUEST, "Expected chat request");
    };
    let session = body.get("session").and_then(Value::as_str).unwrap_or("");
    if session.is_empty() || session.len() > 200 || session.chars().any(char::is_control) {
        return error(StatusCode::BAD_REQUEST, "Invalid session");
    }
    let since = body.get("since").and_then(Value::as_str).unwrap_or("").to_owned();
    // The pane the phone chose among a split; empty or gone falls back to the old order.
    let wanted = body.get("pane").and_then(Value::as_str).unwrap_or("").to_owned();
    let Ok(_permit) = gate().try_acquire_owned() else {
        return error(StatusCode::TOO_MANY_REQUESTS, "Chat busy");
    };
    // Every pane is listed so tmux's fuzzy target matching cannot pick another session.
    let rows = match native
        .options()
        .tmux
        .run(&["list-panes", "-a", "-F", "#{session_name}\t#{pane_id}\t#{window_active}\t#{pane_active}\t#{pane_pid}\t#{pane_current_command}"])
        .await
    {
        Ok(v) if v.ok => v.stdout,
        _ => return error(StatusCode::BAD_REQUEST, "Unable to list panes"),
    };
    let mut panes: Vec<(bool, String, String, String)> = rows
        .lines()
        .filter_map(|row| {
            let c: Vec<_> = row.splitn(6, '\t').collect();
            (c.len() == 6 && c[0] == session)
                .then(|| (c[2] == "1" && c[3] == "1", c[1].into(), c[4].into(), c[5].into()))
        })
        .collect();
    if panes.is_empty() {
        return error(StatusCode::NOT_FOUND, "Session not found");
    }
    panes.sort_by_key(|p| !p.0);
    let proc_root = native.options().proc_root.clone();
    // Restored panes run `sh -lc "claude …"`: name what really runs there.
    for pane in &mut panes {
        if let Ok(pid) = pane.2.parse() {
            pane.3 = comandos_runtime::agent_procs::foreground_command(&proc_root, pid, &pane.3);
        }
    }
    if panes.iter().any(|p| p.1 == wanted) {
        panes.retain(|p| p.1 == wanted);
    }
    let home = native.options().home.clone();
    let result = tokio::task::spawn_blocking(move || -> Value {
        let now = Instant::now();
        let mut found = None;
        // A live agent that has no transcript yet (a new session nobody wrote to).
        let mut fresh: Option<(String, String)> = None;
        {
            let cache = paths().lock().unwrap_or_else(|e| e.into_inner());
            for (_, pane, pid, _) in &panes {
                if let Some((at, cpid, path, agent)) = cache.get(pane)
                    && cpid == pid
                    && at.elapsed() < PATH_TTL
                {
                    found = Some((pane.clone(), path.clone(), agent.clone()));
                    break;
                }
            }
        }
        if found.is_none()
            && let Ok(inspector) = PaneInspector::new(&home, &proc_root)
        {
            for (_, pane, pid, command) in &panes {
                let Ok(pid_n) = pid.parse() else { continue };
                let Ok(snapshot) = inspector.inspect(&PaneRef { id: pane, pid: pid_n, command })
                else {
                    continue;
                };
                let agent = snapshot.get("agent").and_then(Value::as_str).unwrap_or("");
                if !matches!(agent, "claude" | "codex" | "omp" | "muse" | "opencode" | "agy") {
                    continue;
                }
                let path = if matches!(agent, "claude" | "codex") {
                    let path = session_configuration::snapshot_transcript_at(&home, &snapshot)
                        .unwrap_or_default();
                    if path.is_empty() { path } else { continued(path) }
                } else {
                    chat_sources::locate(&home, &proc_root, &snapshot)
                        .map(|s| s.key())
                        .unwrap_or_default()
                };
                if path.is_empty() {
                    fresh.get_or_insert_with(|| (pane.clone(), agent.to_owned()));
                    continue;
                }
                paths()
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .insert(pane.clone(), (now, pid.clone(), path.clone(), agent.to_owned()));
                found = Some((pane.clone(), path, agent.to_owned()));
                break;
            }
        }
        if found.is_none()
            && let Some((pane, agent)) = fresh
        {
            // An empty chat to write in, not «a terminal without an agent». No age:
            // nothing is working yet.
            if since == FRESH {
                return json!({"ok":true,"unchanged":true,"token":FRESH,"pane":pane,"age":null});
            }
            return json!({"ok":true,"agent":agent,"pane":pane,"token":FRESH,"age":null,"messages":[]});
        }
        let Some((pane, path, agent)) = found else {
            let pane = (panes.len() == 1).then(|| panes[0].1.clone());
            return json!({"ok":true,"agent":null,"pane":pane,"messages":[]});
        };
        let source = Source::from_key(&path);
        // Seconds since the conversation last moved; clients show «working» while it is fresh.
        let Some((token, age)) = source.stamp() else {
            return json!({"ok":true,"agent":null,"messages":[]});
        };
        if token == since {
            return json!({"ok":true,"unchanged":true,"token":token,"pane":pane,"age":age});
        }
        let turns = match &source {
            Source::File(path) => recent(path),
            Source::OpenCode { db, session } => chat_sources::opencode_messages(db, session),
            Source::Agy(db) => chat_sources::agy_messages(db),
        };
        let messages: Vec<Value> = turns
            .into_iter()
            .map(|(r, t)| json!({"r":r,"h":bubble(r, &t),"t":t}))
            .collect();
        json!({"ok":true,"agent":agent,"pane":pane,"token":token,"age":age,"messages":messages})
    })
    .await
    .map_err(|_| super::Fault::Error(crate::HandlerError::Failure))?;
    let mut result = result;
    // What the agent waits on, from its visible screen (read-only, no time formats).
    if let Some(pane) = result["pane"].as_str().filter(|p| p.starts_with('%')).map(str::to_owned)
        && let Ok(screen) = native.options().tmux.run(&["capture-pane", "-p", "-t", &pane]).await
        && screen.ok
    {
        result["ask"] = ask(&screen.stdout).unwrap_or(Value::Null);
    }
    let resolved_pane = result["pane"].as_str().unwrap_or(wanted.as_str());
    result["hubApproval"] =
        super::context_guard::pending_hub_approval_for_pane(session, resolved_pane)
            .unwrap_or(Value::Null);
    reply(StatusCode::OK, &result)
}

fn percent_decode(s: &str) -> String {
    let bytes = s.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' && i + 2 < bytes.len() {
            if let Ok(hex) = std::str::from_utf8(&bytes[i + 1..i + 3])
                && let Ok(val) = u8::from_str_radix(hex, 16)
            {
                out.push(val);
                i += 3;
                continue;
            }
        } else if bytes[i] == b'+' {
            out.push(b' ');
            i += 1;
            continue;
        }
        out.push(bytes[i]);
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

fn expand_home(raw: &str) -> PathBuf {
    if let Some(rest) = raw.strip_prefix("~/")
        && let Some(home) = std::env::var_os("HOME")
    {
        return PathBuf::from(home).join(rest);
    }
    PathBuf::from(raw)
}

fn media_mime(path: &Path) -> Option<&'static str> {
    let ext = path.extension()?.to_str()?.to_ascii_lowercase();
    match ext.as_str() {
        "png" => Some("image/png"),
        "jpg" | "jpeg" => Some("image/jpeg"),
        "gif" => Some("image/gif"),
        "webp" => Some("image/webp"),
        "avif" => Some("image/avif"),
        "svg" => Some("image/svg+xml"),
        "bmp" => Some("image/bmp"),
        "pdf" => Some("application/pdf"),
        _ => None,
    }
}

/// `GET /chat/media?path=/abs/path/image.png`: authenticated local image/PDF preview for chat.
pub async fn media_answer(request: &Request) -> Answer {
    let raw = request
        .target
        .split_once('?')
        .and_then(|(_, q)| {
            q.split('&').find_map(|pair| {
                let (k, v) = pair.split_once('=')?;
                (k == "path").then(|| percent_decode(v))
            })
        })
        .unwrap_or_default();
    if raw.is_empty() || raw.contains('\0') {
        return error(StatusCode::BAD_REQUEST, "path requerido");
    }
    let path = expand_home(&raw);
    if !path.is_absolute() {
        return error(StatusCode::BAD_REQUEST, "ruta absoluta requerida");
    }
    let Some(mime) = media_mime(&path) else {
        return error(StatusCode::UNSUPPORTED_MEDIA_TYPE, "tipo de archivo no permitido");
    };
    let Ok(canon) = std::fs::canonicalize(&path) else {
        return error(StatusCode::NOT_FOUND, "archivo no encontrado");
    };
    let Ok(meta) = std::fs::metadata(&canon) else {
        return error(StatusCode::NOT_FOUND, "archivo no encontrado");
    };
    if !meta.is_file() || meta.len() > MAX_MEDIA_BYTES {
        return error(StatusCode::BAD_REQUEST, "archivo inválido o demasiado grande");
    }
    let Ok(bytes) = tokio::fs::read(&canon).await else {
        return error(StatusCode::INTERNAL_SERVER_ERROR, "no se pudo leer el archivo");
    };
    let mut r = crate::Reply::bytes(StatusCode::OK, mime, bytes);
    r.headers.insert(
        http::header::X_CONTENT_TYPE_OPTIONS,
        http::HeaderValue::from_static("nosniff"),
    );
    r.headers.insert(
        http::header::CACHE_CONTROL,
        http::HeaderValue::from_static("private, max-age=300"),
    );
    Ok(r)
}

/// `POST /chat/open-file`: opens a referenced local file on the desktop with `xdg-open`.
pub async fn open_file_answer(request: &Request) -> Answer {
    let data = super::light::data(request)?;
    let raw = data
        .get("path")
        .and_then(Value::as_str)
        .map(str::trim)
        .unwrap_or("");
    if raw.is_empty() || raw.contains('\0') {
        return error(StatusCode::BAD_REQUEST, "path requerido");
    }
    let mut candidate = expand_home(raw);
    if !candidate.is_absolute()
        && let Ok(cwd) = std::env::current_dir()
    {
        candidate = cwd.join(&candidate);
    }
    let Ok(canon) = std::fs::canonicalize(&candidate) else {
        return reply(StatusCode::OK, &json!({"ok": false, "error": "archivo no encontrado"}));
    };
    let spawned = Command::new("xdg-open")
        .arg(&canon)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn();
    match spawned {
        Ok(_) => reply(
            StatusCode::OK,
            &json!({"ok": true, "opened": canon.display().to_string()}),
        ),
        Err(e) => reply(
            StatusCode::OK,
            &json!({"ok": false, "error": e.to_string()}),
        ),
    }
}

#[cfg(test)]
mod tests {
    use super::{bubble, parse};
    #[test]
    fn only_an_answer_can_be_read_aloud() {
        assert!(bubble("a", "Hola").contains("data-cv-act=\"read\" aria-label=\"Leer en voz alta\""));
        assert!(!bubble("u", "Hola").contains("data-cv-act=\"read\""));
        assert!(!bubble("t", "Bash ls").contains("data-cv-act=\"read\""));
    }
    #[test]
    fn a_conversation_continued_in_a_background_job_is_followed() {
        let root = std::env::temp_dir().join(format!("comandos-chat-fork-{}", std::process::id()));
        let project = root.join("projects/-p");
        std::fs::create_dir_all(&project).unwrap();
        for job in ["aaaa", "bbbb"] {
            std::fs::create_dir_all(root.join("jobs").join(job)).unwrap();
        }
        let first = project.join("s1.jsonl");
        std::fs::write(&first, "{\"type\":\"user\",\"message\":{\"content\":\"hola\"}}\n{\"type\":\"continued-in\",\"sessionId\":\"s1\",\"continuedInSessionId\":\"s2\"}\n").unwrap();
        // The parked job (only a title) and the fork that kept going.
        std::fs::write(project.join("s2.jsonl"), "{\"type\":\"ai-title\"}\n").unwrap();
        std::thread::sleep(std::time::Duration::from_millis(20));
        std::fs::write(project.join("s3.jsonl"), "{\"type\":\"user\",\"message\":{\"content\":\"sigue\"}}\n").unwrap();
        std::fs::write(root.join("jobs/aaaa/state.json"), r#"{"sessionId":"s2"}"#).unwrap();
        std::fs::write(root.join("jobs/bbbb/state.json"), r#"{"sessionId":"s3","forkParentSessionId":"s1"}"#).unwrap();
        let got = super::continued(first.to_string_lossy().into_owned());
        let plain = super::continued(project.join("s3.jsonl").to_string_lossy().into_owned());
        std::fs::remove_dir_all(&root).unwrap();
        assert!(got.ends_with("/s3.jsonl"), "{got}");
        assert!(plain.ends_with("/s3.jsonl"), "{plain}");
    }
    #[test]
    fn bubbles_carry_markdown_and_their_buttons() {
        let a = bubble("a", "**hola** <b>x</b>");
        assert!(a.starts_with("<div class=\"cv-ai\"><div class=\"cv-body\"><p><strong>hola</strong> &lt;b&gt;x&lt;/b&gt;</p></div><div class=\"cv-acts\""), "{a}");
        for act in ["copy", "edit", "done", "undo"] {
            assert!(a.contains(&format!("data-cv-act=\"{act}\"")), "{act}: {a}");
        }
        assert_eq!(
            bubble("u", "hola"),
            "<div class=\"cv-me\"><div class=\"cv-body\"><p>hola</p></div><div class=\"cv-acts\"><button type=\"button\" class=\"cv-act\" data-cv-act=\"copy\" aria-label=\"Copiar\"></button></div></div>"
        );
        assert_eq!(bubble("t", "Bash · ls <x>\nRead · a.rs"), "<div class=\"cv-tool\"><span>Bash · ls &lt;x&gt;</span><span>Read · a.rs</span></div>");
    }
    #[test]
    fn codex_exec_shows_the_command_inside_its_code() {
        let input = serde_json::Value::String("const r = await tools.exec_command({cmd:\"find . -maxdepth 1 -type f | wc -l\",workdir:\"/tmp/x\"}); text(r.output)\n".into());
        assert_eq!(super::tool_line("exec", &input), "exec · find . -maxdepth 1 -type f | wc -l");
        assert_eq!(super::tool_line("exec", &serde_json::Value::String("print(1)".into())), "exec · print(1)");
    }
    #[test]
    fn muse_code_prompt_and_reply_without_task_starts() {
        let rows = [
            r#"{"payload_type":"runtime.session.route_facts","payload":{"kind":"route_facts","record":{"cwd":"/p","pid":7}}}"#,
            r#"{"payload_type":"runtime.session","payload":{"event":{"kind":"started","prompt":"hola muse"}}}"#,
            r#"{"payload_type":"runtime.session","payload":{"event":{"kind":"started","task_id":"t1"}}}"#,
            r#"{"payload_type":"runtime.session","payload":{"event":{"kind":"model_completed","usage":{"input_tokens":3}}}}"#,
            r#"{"payload_type":"runtime.session","payload":{"event":{"kind":"assistant_message_committed","text":"¡Hola! ¿En qué te ayudo?"}}}"#,
        ]
        .join("\n");
        assert_eq!(
            parse(&rows),
            vec![("u", "hola muse".to_owned()), ("a", "¡Hola! ¿En qué te ayudo?".to_owned())]
        );
    }
    #[test]
    fn oh_my_pi_turns_tools_and_noise() {
        let rows = [
            r#"{"type":"session","id":"s","cwd":"/p"}"#,
            r#"{"type":"message","message":{"role":"developer","content":[{"type":"text","text":"<system-reminder>x</system-reminder>"}]}}"#,
            r#"{"type":"message","message":{"role":"user","content":[{"type":"text","text":"haz el mapa"}]}}"#,
            r#"{"type":"message","message":{"role":"assistant","content":[{"type":"thinking","thinking":"hmm"},{"type":"toolCall","name":"bash","arguments":{"command":"ls","i":"Inspecting"}}]}}"#,
            r#"{"type":"message","message":{"role":"toolResult","content":[{"type":"text","text":"a\nb"}]}}"#,
            r#"{"type":"custom_message","customType":"mid-run-todo-nudge","content":"<system-reminder>todo</system-reminder>"}"#,
            r#"{"type":"message","message":{"role":"assistant","content":[{"type":"text","text":"Listo."}]}}"#,
        ]
        .join("\n");
        assert_eq!(
            parse(&rows),
            vec![("u", "haz el mapa".into()), ("t", "bash · ls".into()), ("a", "Listo.".into())]
        );
    }
    #[test]
    fn claude_turns_tools_and_noise() {
        let rows = [
            r#"{"type":"user","message":{"role":"user","content":"revisa las reglas"}}"#,
            r#"{"type":"user","isMeta":true,"message":{"content":"<command-name>/x</command-name>"}}"#,
            r#"{"type":"assistant","message":{"content":[{"type":"text","text":"Voy."},{"type":"tool_use","name":"Bash","input":{"command":"ls -la\nmás"}}]}}"#,
            r#"{"type":"assistant","message":{"content":[{"type":"tool_use","name":"Read","input":{"file_path":"/a.rs"}}]}}"#,
            r#"{"type":"user","message":{"content":[{"type":"tool_result","content":"ok"}]}}"#,
            r#"{"type":"assistant","isSidechain":true,"message":{"content":[{"type":"text","text":"sub"}]}}"#,
            r#"{"type":"user","isCompactSummary":true,"message":{"content":"This session is being continued"}}"#,
            r#"{"type":"assistant","message":{"content":[{"type":"text","text":"Listo."}]}}"#,
        ]
        .join("\n");
        let got = parse(&rows);
        assert_eq!(
            got,
            vec![
                ("u", "revisa las reglas".into()),
                ("a", "Voy.".into()),
                ("t", "Bash · ls -la\nRead · /a.rs".into()),
                ("a", "Listo.".into()),
            ]
        );
    }
    #[test]
    fn screenshots_do_not_shrink_the_window_to_one_answer() {
        // Five turns, then the agent takes screenshots: each tool result is ~1 MB.
        let mut rows: Vec<String> = Vec::new();
        for n in 0..5 {
            rows.push(format!(r#"{{"type":"user","message":{{"content":"pregunta {n}"}}}}"#));
            rows.push(format!(r#"{{"type":"assistant","message":{{"content":[{{"type":"text","text":"respuesta {n}"}}]}}}}"#));
        }
        let shot = "A".repeat(1024 * 1024);
        for n in 0..4 {
            rows.push(r#"{"type":"assistant","message":{"content":[{"type":"tool_use","name":"Screenshot","input":{}}]}}"#.into());
            rows.push(format!(r#"{{"type":"user","message":{{"content":[{{"type":"tool_result","content":[{{"type":"image","data":"{shot}"}}]}}]}}}}"#));
            rows.push(format!(r#"{{"type":"assistant","message":{{"content":[{{"type":"text","text":"captura {n}"}}]}}}}"#));
        }
        let dir = std::env::temp_dir().join(format!("comandos-chat-tail-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("t.jsonl");
        std::fs::write(&path, rows.join("\n") + "\n").unwrap();
        let got = super::recent(path.to_str().unwrap());
        std::fs::remove_dir_all(&dir).unwrap();
        let texts: Vec<&str> = got.iter().map(|(_, t)| t.as_str()).collect();
        assert_eq!(texts.first(), Some(&"pregunta 0"), "{texts:?}");
        assert_eq!(texts.last(), Some(&"captura 3"), "{texts:?}");
        assert_eq!(got.len(), 18, "{texts:?}");
    }
    #[test]
    fn codex_rollout_messages_and_calls() {
        let rows = [
            r#"{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"<environment_context>x</environment_context>"}]}}"#,
            r#"{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"hola"}]}}"#,
            r#"{"type":"response_item","payload":{"type":"function_call","name":"shell","arguments":"{\"command\":[\"bash\",\"-lc\",\"cargo test\"]}"}}"#,
            r#"{"type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"Hecho"}]}}"#,
        ]
        .join("\n");
        assert_eq!(
            parse(&rows),
            vec![
                ("u", "hola".into()),
                ("t", "shell · bash -lc cargo test".into()),
                ("a", "Hecho".into()),
            ]
        );
    }
}
