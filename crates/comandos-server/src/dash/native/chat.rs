//! Chat view of a session: the last turns of its Claude Code, Codex, Oh My Pi, OpenCode
//! or Antigravity conversation (`chat_sources`). Read-only,
//! bounded tail, and cheap to poll: an unchanged transcript answers `unchanged`.
//!
//! `POST /chat/transcript` `{session, pane?, since?, before?, limit?, html?}`:
//! * without `before`, the live window: the latest `limit` messages (80; 1..=200),
//!   or `unchanged` when `since` is still the token;
//! * with `before` (the `id` of a message, or an `oldestCursor`), the page of up
//!   to `limit` messages strictly before it, oldest first, and nothing about the
//!   live state (no `token`, `age`, `ask`, `hubApproval`, `h`).
//!
//! Every message carries `id`; both answers carry `hasMore` and `oldestCursor`
//! (the `before` of the page above, `null` at the start of the conversation).
//! `html:false` leaves `h` out of the live window for clients that draw `t`.
//!
//! A slash command the person ran is a `u` message with `cmd: {n, a}` (its name and
//! arguments) and what it printed a `t` message with `k: "cmdout"`.
//!
//! The live window says what the agent waits on in `ask` (`ask::detect`), also when
//! `unchanged`: the card, `null` when the screen was read and nothing waits, and no
//! key at all when the screen could not be read (the client keeps what it has).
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
    os::unix::fs::MetadataExt,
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
        verb: Verb::Head,
        key: Key::Path("/chat/media"),
        route: NativeRoute::ChatMedia,
    },
    Entry {
        verb: Verb::Post,
        key: Key::Path("/chat/open-file"),
        route: NativeRoute::ChatOpenFile,
    },
    Entry {
        verb: Verb::Post,
        key: Key::Path("/chat/search"),
        route: NativeRoute::ChatSearch,
    },
    Entry {
        verb: Verb::Post,
        key: Key::Path("/chat/upload/presign"),
        route: NativeRoute::ChatUploadPresign,
    },
    Entry {
        verb: Verb::Post,
        key: Key::Path("/chat/upload/complete"),
        route: NativeRoute::ChatUploadComplete,
    },
    Entry {
        verb: Verb::Post,
        key: Key::Path("/chat/upload/direct"),
        route: NativeRoute::ChatUploadDirect,
    },
];
const TAIL: u64 = 1536 * 1024;
/// A screenshot or a pasted image is one record of a megabyte or more, so a few of
/// them fill [`TAIL`] and the chat showed one answer for as long as the agent kept
/// taking them. The window grows (×4) until it holds [`MAX_MESSAGES`], up to this.
const MAX_TAIL: u64 = 24 * 1024 * 1024;
pub(super) const MAX_MESSAGES: usize = 80;
/// The most a client may ask for in one window or page.
const MAX_LIMIT: usize = 200;
/// Far above any message a person sends (a 3-hour dictation is ~130 000
/// characters): the rendered chat shows a dictation whole, never cut.
const MAX_TEXT: usize = 400_000;
/// Inspecting processes is the expensive part; a pane keeps its transcript while its pid does.
const PATH_TTL: Duration = Duration::from_secs(20);

type PathCache = Mutex<HashMap<String, (Instant, String, String, String, String)>>;
fn paths() -> &'static PathCache {
    static CACHE: OnceLock<PathCache> = OnceLock::new();
    CACHE.get_or_init(Default::default)
}
/// Two requests at a time inspect processes and read transcripts (megabytes of
/// them when one is new to a client); the others wait their turn.
fn gate() -> Arc<tokio::sync::Semaphore> {
    static GATE: OnceLock<Arc<tokio::sync::Semaphore>> = OnceLock::new();
    GATE.get_or_init(|| Arc::new(tokio::sync::Semaphore::new(2)))
        .clone()
}
/// How long a request waits for its turn before it is told «busy». A poll that
/// finds nothing new takes milliseconds, so several open chats (a split, the
/// phone and the desktop) all get through; only reads that pile up are refused.
const GATE_WAIT: Duration = Duration::from_millis(1500);

/// The question Claude Code has open at the end of each transcript, kept with the
/// token it was read at: an unchanged transcript costs no read.
/// Path → (token, what waits there), with the paths oldest first.
type PendingCache = Mutex<(HashMap<String, (String, Option<Arc<super::ask::Pending>>)>, VecDeque<String>)>;
const PENDING_CACHE_CAP: usize = 128;
fn pending_cache() -> &'static PendingCache {
    static CACHE: OnceLock<PendingCache> = OnceLock::new();
    CACHE.get_or_init(Default::default)
}

fn pending_at_with(key: &str, token: &str, load: impl FnOnce() -> Option<super::ask::Pending>) -> Option<Arc<super::ask::Pending>> {
    if let Ok(cache) = pending_cache().lock()
        && let Some((at, found)) = cache.0.get(key)
        && at == token
    {
        return found.clone();
    }
    let found = load().map(Arc::new);
    if let Ok(mut cache) = pending_cache().lock() {
        let (map, order) = &mut *cache;
        if map.insert(key.to_owned(), (token.to_owned(), found.clone())).is_none() {
            order.push_back(key.to_owned());
            // The oldest goes, one at a time: the rest keep answering from memory.
            while order.len() > PENDING_CACHE_CAP {
                if let Some(old) = order.pop_front() {
                    map.remove(&old);
                }
            }
        }
    }
    found
}

/// [`super::ask::pending_of_file`] of the transcript at [`path`] while its token is
/// [`token`]. Blocks on the first read of a token.
fn pending_at(path: &str, token: &str) -> Option<Arc<super::ask::Pending>> {
    pending_at_with(path, token, || super::ask::pending_of_file(path))
}

fn agy_pending_at(db: &str, token: &str) -> Option<Arc<super::ask::Pending>> {
    pending_at_with(db, token, || chat_sources::agy_pending(db))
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
/// Known injected XML/harness wrapper prefixes that are plumbing, not human
/// conversation. Do NOT reject arbitrary `<...>` user messages (HTML/JSX/XML).
const NOISE_XML_PREFIXES: &[&str] = &[
    "<system-reminder",
    "<local-command",
    "<command-name",
    "<command-message",
    "<command-args",
    "<environment_context",
    "<turn_aborted",
    "<user_instructions",
    "<permissions",
    "<collaboration_mode",
    "<task-notification",
    "<TASK_NOTIFICATION",
    "<CONTEXT_SUMMARY",
    "<SYSTEM_MESSAGE",
    "<EXTENDED_THINKING",
    "<USER_REQUEST",
    "<antml:",
    "<ide_opened_file",
    "<ide_selection",
    "<fast_mode_info",
    "<available-deferred-tools",
];

/// Injected context, slash-command plumbing and reminders are not conversation.
pub(super) fn noise(text: &str) -> bool {
    let t = text.trim_start();
    t.is_empty()
        || NOISE_XML_PREFIXES.iter().any(|p| t.starts_with(p))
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

/// One conversation line before grouping. `at` is where it sits in its source
/// (`<a>.<b>`: byte offset of the record and index of the part in a JSONL, step
/// and part in Antigravity, time and part row in OpenCode): a source only grows,
/// so the same line has the same `at` in every poll and in every page.
pub(super) struct Line {
    pub role: &'static str,
    pub text: String,
    pub at: String,
    /// `""`, or what sets it apart from the others of its role: [`CMD`] (a slash
    /// command the person ran) or [`CMDOUT`] (what the command printed).
    pub kind: &'static str,
    /// UTC epoch milliseconds when the source recorded this line, if known.
    pub ts: Option<i64>,
}

/// A slash command the person ran (`/model opus`): a `u` line whose text is the
/// command as it was typed.
pub(super) const CMD: &str = "cmd";
/// What a slash command printed: a `t` line of its own, never joined to tool calls.
pub(super) const CMDOUT: &str = "cmdout";
/// The roles [`record_lines`] gives those two (a line's role says how it groups).
const ROLE_CMD: &str = "u/";
const ROLE_CMDOUT: &str = "t/";
/// What a command printed, as much as a card shows.
const MAX_CMDOUT: usize = 2000;

/// The line of a role as [`record_lines`] names it.
fn line_of(role: &'static str, text: String, at: String, ts: Option<i64>) -> Line {
    match role {
        ROLE_CMD => Line { role: "u", text, at, kind: CMD, ts },
        ROLE_CMDOUT => Line { role: "t", text, at, kind: CMDOUT, ts },
        role => Line { role, text, at, kind: "", ts },
    }
}

/// Parses an ISO-8601 string or Unix epoch (seconds/milliseconds) into UTC epoch ms.
pub(super) fn parse_ts_value(v: &Value) -> Option<i64> {
    match v {
        Value::String(s) => {
            let s = s.trim();
            if s.is_empty() {
                return None;
            }
            if let Ok(dt) = chrono::DateTime::parse_from_rfc3339(s) {
                return Some(dt.timestamp_millis());
            }
            if let Ok(n) = s.parse::<i64>() {
                return normalize_epoch_ms(n);
            }
            None
        }
        Value::Number(n) => {
            let raw = n.as_i64().or_else(|| n.as_f64().map(|f| f as i64))?;
            normalize_epoch_ms(raw)
        }
        _ => None,
    }
}

pub(super) fn normalize_epoch_ms(n: i64) -> Option<i64> {
    if n >= 1_000_000_000_000 {
        Some(n)
    } else if n >= 1_000_000_000 {
        Some(n.saturating_mul(1000))
    } else {
        None
    }
}

fn record_ts(record: &Value) -> Option<i64> {
    parse_ts_value(&record["timestamp"])
        .or_else(|| parse_ts_value(&record["attachment"]["timestamp"]))
        .or_else(|| parse_ts_value(&record["ts"]))
        .or_else(|| parse_ts_value(&record["created_at"]))
        .or_else(|| parse_ts_value(&record["payload"]["event"]["timestamp"]))
        .or_else(|| parse_ts_value(&record["payload"]["timestamp"]))
}

fn between<'a>(text: &'a str, tag: &str) -> Option<&'a str> {
    let open = format!("<{tag}>");
    let from = text.find(&open)? + open.len();
    let to = text[from..].find(&format!("</{tag}>"))? + from;
    Some(&text[from..to])
}

/// Claude Code writes a slash command as
/// `<command-name>/x</command-name> <command-message>x</command-message>
/// <command-args>a b</command-args>` (in either order): `/x a b`, as it was typed.
/// `None` when the record is not one, or names something that is not a command.
pub(super) fn slash_command(text: &str) -> Option<String> {
    let t = text.trim_start();
    if !(t.starts_with("<command-name>") || t.starts_with("<command-message>")) {
        return None;
    }
    let name = between(t, "command-name")?.trim();
    let name = if name.starts_with('/') { name.to_owned() } else { format!("/{name}") };
    let word = &name[1..];
    let fits = !word.is_empty()
        && word.chars().count() <= 64
        && word.chars().next().is_some_and(|c| c.is_ascii_alphanumeric())
        && word.chars().all(|c| c.is_ascii_alphanumeric() || matches!(c, '_' | ':' | '.' | '-'));
    if !fits {
        return None;
    }
    let args = between(t, "command-args").map(|a| a.split_whitespace().collect::<Vec<_>>().join(" ")).unwrap_or_default();
    Some(if args.is_empty() { name } else { format!("{name} {args}") })
}

/// `<local-command-stdout>…</local-command-stdout>` (or `stderr`): what the command
/// printed, without the colours of the terminal, at most [`MAX_CMDOUT`] characters.
/// `None` when it is not one or printed nothing.
pub(super) fn command_output(text: &str) -> Option<String> {
    let t = text.trim_start();
    let body = ["local-command-stdout", "local-command-stderr"].iter().find_map(|tag| t.starts_with(&format!("<{tag}>")).then(|| between(t, tag)).flatten())?;
    // `ESC [ … letter`: colours and cursor moves are not text.
    let mut plain = String::with_capacity(body.len());
    let mut chars = body.chars().peekable();
    while let Some(c) = chars.next() {
        if c == '\u{1b}' {
            if chars.peek() == Some(&'[') {
                chars.next();
                for n in chars.by_ref() {
                    if n.is_ascii_alphabetic() {
                        break;
                    }
                }
            }
            continue;
        }
        if c == '\n' || c == '\t' || !c.is_control() {
            plain.push(c);
        }
    }
    let plain = plain.trim();
    if plain.is_empty() || plain == "(no content)" {
        return None;
    }
    Some(match plain.char_indices().nth(MAX_CMDOUT) {
        Some((i, _)) => format!("{}…", &plain[..i]),
        None => plain.to_owned(),
    })
}

/// One message of the chat. `id` is `<source key>:<at of its first line>`: stable
/// between polls and pages, and what a client sends back as `before`.
#[derive(Debug, Clone, PartialEq)]
pub struct Message {
    pub role: &'static str,
    pub text: String,
    pub id: String,
    /// [`Line::kind`] of its first line.
    pub kind: &'static str,
    /// UTC epoch milliseconds when the message was recorded, if known.
    pub ts: Option<i64>,
}

impl Message {
    /// The message on the wire: `{r, t, id}`, `h` with [`html`], optional `ts`
    /// (UTC epoch ms), and what its kind adds: `cmd: {n, a}` or `k: "cmdout"`.
    pub fn to_json(&self, html: bool) -> Value {
        let mut row = match html {
            true => json!({"r": self.role, "h": bubble(self.role, &self.text), "t": self.text, "id": self.id}),
            false => json!({"r": self.role, "t": self.text, "id": self.id}),
        };
        if let Some(ts) = self.ts.filter(|&v| v > 0) {
            row["ts"] = json!(ts);
        }
        match self.kind {
            CMD => {
                let (name, args) = self.text.split_once(' ').unwrap_or((self.text.as_str(), ""));
                row["cmd"] = json!({"n": name, "a": args});
            }
            CMDOUT => row["k"] = Value::String(CMDOUT.to_owned()),
            _ => {}
        }
        row
    }
}

/// A window of the conversation, oldest first. `more`: there is something older;
/// `cursor`: the `before` that reads it.
#[derive(Debug, Default, PartialEq)]
pub struct Page {
    pub messages: Vec<Message>,
    pub more: bool,
    pub cursor: Option<String>,
}

/// A source read from its end towards its start, a bounded chunk at a time.
pub(super) trait Backward {
    /// The next older chunk (oldest line first); `None` at the start of the
    /// conversation or when this request's read budget is spent.
    fn older(&mut self) -> Option<Vec<Line>>;
    /// The start of the conversation was reached.
    fn at_start(&self) -> bool;
    /// Where an older read goes on, as `<a>.<b>`.
    fn resume(&self) -> String;
}

/// A tool line that goes with the ones beside it (what a command printed does not).
fn joins(line: &Line) -> bool {
    line.role == "t" && line.kind.is_empty()
}

/// Lines into messages: consecutive tool lines are one message, named after the first.
pub(super) fn group(key: &str, lines: impl Iterator<Item = Line>) -> Vec<Message> {
    let mut out: Vec<Message> = Vec::new();
    for line in lines {
        if joins(&line)
            && let Some(last) = out.last_mut()
            && last.role == "t"
            && last.kind.is_empty()
        {
            last.text.push('\n');
            last.text.push_str(&line.text);
            if last.ts.is_none() {
                last.ts = line.ts;
            }
            continue;
        }
        out.push(Message { role: line.role, text: line.text, id: format!("{key}:{}", line.at), kind: line.kind, ts: line.ts });
    }
    out
}

/// The newest `limit` messages `reader` holds, reading only as far back as that
/// takes. A group of tool lines is only given whole: its id is its first line,
/// so a window never starts in the middle of one (else the same group would
/// have two ids, one per window that cut it).
pub(super) fn collect(key: &str, limit: usize, reader: &mut dyn Backward) -> Page {
    // Newest chunk first.
    let mut chunks: Vec<Vec<Line>> = Vec::new();
    loop {
        let mut count = 0usize;
        let mut last = "";
        let mut first = "";
        for line in chunks.iter().rev().flatten() {
            // What a command printed is a message of its own, like any other role.
            let role = if joins(line) { "t" } else if line.role == "t" { "t/" } else { line.role };
            if role != "t" || last != "t" {
                count += 1;
            }
            if first.is_empty() {
                first = role;
            }
            last = role;
        }
        // One more than `limit`, or a first message that cannot be a cut group.
        if count > limit || (count == limit && first != "t") {
            break;
        }
        match reader.older() {
            Some(lines) => chunks.push(lines),
            None => break,
        }
    }
    let whole = reader.at_start();
    let mut messages = group(key, chunks.into_iter().rev().flatten());
    let mut more = !whole;
    // Its first lines may be older than what was read. Kept only when it is all
    // there is (megabytes of tool calls and nothing else): better than an empty chat.
    if !whole && messages.len() > 1 && messages[0].role == "t" && messages[0].kind.is_empty() {
        messages.remove(0);
    }
    if messages.len() > limit {
        messages.drain(..messages.len() - limit);
        more = true;
    }
    let cursor = match messages.first() {
        Some(first) => Some(first.id.clone()),
        None if more => Some(format!("{key}:{}", reader.resume())),
        None => None,
    };
    Page { messages, more, cursor }
}

/// `<key>:<a>.<b>`, as ids and cursors are written. Nothing in it is a path:
/// the server finds the source from the pane, never from what a client sends.
pub(super) fn cursor(text: &str) -> Option<(&str, &str, &str)> {
    if text.len() > 120 {
        return None;
    }
    let (key, at) = text.split_once(':')?;
    let (a, b) = at.split_once('.')?;
    let word = |s: &str, max: usize| {
        !s.is_empty() && s.len() <= max && s.bytes().all(|c| c.is_ascii_alphanumeric() || c == b'_' || c == b'-')
    };
    (word(key, 16) && word(b, 80) && a.len() <= 20 && !a.is_empty() && a.bytes().all(|c| c.is_ascii_digit()))
        .then_some((key, a, b))
}

/// The short name of a source in ids: its path and inode (a replaced file is
/// another conversation), FNV-1a so it is the same after a restart.
pub(super) fn source_key(parts: &[&[u8]]) -> String {
    let mut h: u64 = 0xcbf2_9ce4_8422_2325;
    for part in parts {
        for b in part.iter().chain(&[0u8]) {
            h ^= u64::from(*b);
            h = h.wrapping_mul(0x0000_0100_0000_01b3);
        }
    }
    format!("{:012x}", h & 0xffff_ffff_ffff)
}

pub(super) fn file_key(path: &str) -> Option<String> {
    let meta = std::fs::metadata(path).ok()?;
    Some(source_key(&[path.as_bytes(), &meta.ino().to_le_bytes(), &meta.dev().to_le_bytes()]))
}

/// What one transcript record says, a line per part (`part` is its index in the record).
fn record_lines(record: &Value, emit: &mut dyn FnMut(u32, &'static str, String)) {
    // What the person ran with a slash and what it printed: said as such, where
    // the rest of Claude Code's `<tags>` stay out ([`noise`]).
    fn say(emit: &mut dyn FnMut(u32, &'static str, String), role: &'static str, part: u32, text: &str) {
        if role == "u"
            && let Some(command) = slash_command(text)
        {
            emit(part, ROLE_CMD, command);
        } else if role == "u"
            && let Some(printed) = command_output(text)
        {
            emit(part, ROLE_CMDOUT, printed);
        } else if !noise(text) {
            emit(part, role, clip(text));
        }
    }
    // Compaction summaries are context for the model, not something the person said.
    if record["isSidechain"] == true || record["isMeta"] == true || record["isCompactSummary"] == true {
        return;
    }
    // Claude Code writes human messages sent while the agent is mid-turn as
    // `type: "attachment"` (`attachment.type == "queued_command"`, `humanTurn: true`
    // or `origin.kind == "human"`), never as `type: "user"`. Surface those human
    // prompts in exact transcript order while still ignoring task-notifications
    // and subagent peer hand-backs.
    if record["type"] == "attachment" {
        let att = &record["attachment"];
        if att["type"] == "queued_command"
            && (att["humanTurn"] == true || att["origin"]["kind"] == "human")
        {
            match &att["prompt"] {
                Value::String(text) => say(emit, "u", 0, text),
                Value::Array(parts) => {
                    let joined: String = parts
                        .iter()
                        .filter_map(|p| (p["type"] == "text").then(|| p["text"].as_str()).flatten())
                        .filter(|s| !noise(s))
                        .collect::<Vec<_>>()
                        .join("\n\n");
                    if !noise(&joined) {
                        say(emit, "u", 0, &joined);
                    }
                }
                _ => {}
            }
        }
        return;
    }
    if record["type"] == "response_item" {
        let p = &record["payload"];
        match p["type"].as_str() {
            Some("message") => {
                let role = match p["role"].as_str() {
                    Some("user") => "u",
                    Some("assistant") => "a",
                    _ => return,
                };
                let text: String = match &p["content"] {
                    Value::String(s) => s.clone(),
                    Value::Array(arr) => arr
                        .iter()
                        .filter_map(|c| c["text"].as_str())
                        .filter(|s| !noise(s))
                        .collect::<Vec<_>>()
                        .join("\n"),
                    _ => String::new(),
                };
                if !noise(&text) {
                    emit(0, role, clip(&text));
                }
            }
            Some("function_call" | "custom_tool_call" | "local_shell_call") => {
                let name = p["name"].as_str().unwrap_or("tool");
                let args = if p["arguments"].is_null() { &p["input"] } else { &p["arguments"] };
                emit(0, "t", tool_line(name, args));
            }
            _ => {}
        }
        return;
    }
    // Muse Code: `{"payload_type":"runtime.session","payload":{"event":{"kind":…}}}`;
    // `started` with a `prompt` is what the person sent, the committed message
    // the reply.
    if record["payload_type"] == "runtime.session" {
        let ev = &record["payload"]["event"];
        match ev["kind"].as_str() {
            Some("started") => {
                if let Some(text) = ev["prompt"].as_str().filter(|t| !noise(t)) {
                    emit(0, "u", clip(text));
                }
            }
            Some("assistant_message_committed") => {
                if let Some(text) = ev["text"].as_str().filter(|t| !noise(t)) {
                    emit(0, "a", clip(text));
                }
            }
            _ => {}
        }
        return;
    }
    // Oh My Pi: `{"type":"message","message":{"role":…,"content":[…]}}`; Claude
    // Code: `{"type":"user"|"assistant","message":{"content":…}}`.
    let (role, tool_part, tool_input) = if record["type"] == "message" {
        (record["message"]["role"].as_str(), "toolCall", "arguments")
    } else {
        (record["type"].as_str(), "tool_use", "input")
    };
    let role = match role {
        Some("user") => "u",
        Some("assistant") => "a",
        _ => return,
    };
    match &record["message"]["content"] {
        Value::String(text) => say(emit, role, 0, text),
        Value::Array(parts) if role == "u" => {
            // Join multi-block human prompts into one `u` message (matching what
            // the user actually sent and keeping Outbox deduplication intact),
            // while still emitting slash commands / outputs on their own parts.
            let mut first_part: Option<u32> = None;
            let mut plain: Vec<&str> = Vec::new();
            for (i, part) in parts.iter().enumerate() {
                if part["type"].as_str() != Some("text") {
                    continue;
                }
                let Some(text) = part["text"].as_str() else { continue };
                if let Some(command) = slash_command(text) {
                    emit(i as u32, ROLE_CMD, command);
                } else if let Some(printed) = command_output(text) {
                    emit(i as u32, ROLE_CMDOUT, printed);
                } else if !noise(text) {
                    first_part.get_or_insert(i as u32);
                    plain.push(text.trim());
                }
            }
            if let Some(p0) = first_part {
                let joined = plain.join("\n\n");
                if !noise(&joined) {
                    emit(p0, "u", clip(&joined));
                }
            }
        }
        Value::Array(parts) => {
            for (i, part) in parts.iter().enumerate() {
                match part["type"].as_str() {
                    Some("text") => {
                        if let Some(text) = part["text"].as_str() {
                            say(emit, role, i as u32, text);
                        }
                    }
                    Some(kind) if kind == tool_part => emit(
                        i as u32,
                        "t",
                        tool_line(part["name"].as_str().unwrap_or("tool"), &part[tool_input]),
                    ),
                    _ => {}
                }
            }
        }
        _ => {}
    }
}

/// The lines of whole JSONL records. `base` is the file offset of `records[0]`;
/// a line at or after `stop` (offset, part) is left out. A row that is not a
/// record (one still being written, the cut head of a huge one) says nothing.
fn file_lines(records: &[u8], base: u64, stop: Option<(u64, u32)>) -> Vec<Line> {
    let mut out = Vec::new();
    let mut offset = base;
    for row in records.split(|b| *b == b'\n') {
        let at = offset;
        offset += row.len() as u64 + 1;
        if row.len() < 2 {
            continue;
        }
        let Ok(record) = serde_json::from_slice::<Value>(row) else {
            continue;
        };
        let ts = record_ts(&record);
        record_lines(&record, &mut |part, role, text| {
            if stop.is_none_or(|stop| (at, part) < stop) {
                out.push(line_of(role, text, format!("{at}.{part}"), ts));
            }
        });
    }
    out
}

/// Turns transcript records (Claude Code, Codex rollout, Oh My Pi, Muse Code)
/// into `(role, text)` pairs: the last [`MAX_MESSAGES`] of them.
pub fn parse(records: &str) -> Vec<(&'static str, String)> {
    let all = group("", file_lines(records.as_bytes(), 0, None).into_iter());
    let skip = all.len().saturating_sub(MAX_MESSAGES);
    all.into_iter().skip(skip).map(|m| (m.role, m.text)).collect()
}

/// A JSONL transcript read backwards by byte windows that end on a record
/// boundary: a record is never cut and every byte is read once (a window that
/// holds no whole record is read again, larger). The cost of a page does not
/// depend on the size of the file, only on what the page holds; one request
/// never reads more than [`MAX_TAIL`].
struct FileBack {
    file: File,
    /// Everything from here on was read (or is after the cursor). A record starts here.
    end: u64,
    window: u64,
    spent: u64,
    stop: Option<(u64, u32)>,
}

impl FileBack {
    fn tail(path: &str) -> Option<FileBack> {
        let file = File::open(path).ok()?;
        let end = file.metadata().ok()?.len();
        Some(FileBack { file, end, window: TAIL, spent: 0, stop: None })
    }

    /// What is strictly before the line `offset.part`. `None` when the file has no such place.
    fn before(path: &str, offset: u64, part: u32) -> Option<FileBack> {
        let mut file = File::open(path).ok()?;
        let len = file.metadata().ok()?.len();
        if offset > len {
            return None;
        }
        let mut spent = 0;
        // The earlier parts of the cursor's own record are before it: read it whole.
        let end = if part == 0 {
            offset
        } else {
            file.seek(SeekFrom::Start(offset)).ok()?;
            let mut end = offset;
            let mut buffer = vec![0u8; 64 * 1024];
            loop {
                let n = file.read(&mut buffer).ok()?;
                spent += n as u64;
                match buffer[..n].iter().position(|b| *b == b'\n') {
                    Some(i) => break end + i as u64 + 1,
                    None if n == 0 || spent >= MAX_TAIL => break end + n as u64,
                    None => end += n as u64,
                }
            }
        };
        Some(FileBack { file, end, window: TAIL, spent, stop: Some((offset, part)) })
    }
}

impl Backward for FileBack {
    fn older(&mut self) -> Option<Vec<Line>> {
        loop {
            if self.end == 0 || self.spent >= MAX_TAIL {
                return None;
            }
            let start = self.end.saturating_sub(self.window.min(MAX_TAIL - self.spent));
            // One byte more: a newline right before `start` says a record starts there.
            let from = start.saturating_sub(1);
            let mut bytes = vec![0u8; (self.end - from) as usize];
            if self.file.seek(SeekFrom::Start(from)).is_err() || self.file.read_exact(&mut bytes).is_err() {
                // Truncated under us: nothing more to say about it.
                self.end = 0;
                return None;
            }
            self.spent += bytes.len() as u64;
            let first = match start {
                0 => 0,
                _ => bytes.iter().position(|b| *b == b'\n').map_or(bytes.len(), |i| i + 1),
            };
            if first >= bytes.len() {
                // One record longer than the whole window: read it again, larger; past
                // the budget it is left behind (the chat never drew a record that big).
                if self.spent >= MAX_TAIL {
                    self.end = start;
                    return None;
                }
                self.window = self.window.saturating_mul(4);
                continue;
            }
            let base = from + first as u64;
            let lines = file_lines(&bytes[first..], base, self.stop);
            self.end = base;
            self.window = self.window.saturating_mul(4);
            return Some(lines);
        }
    }

    fn at_start(&self) -> bool {
        self.end == 0
    }

    fn resume(&self) -> String {
        format!("{}.0", self.end)
    }
}

/// How much of the start of a transcript says where it came from.
const HEAD_SCAN: u64 = 256 * 1024;
/// How many earlier transcripts one request follows.
const CHAIN_MAX: usize = 8;
const CHAIN_CACHE_CAP: usize = 128;

type ChainCache = Mutex<HashMap<String, (u64, Option<String>)>>;
fn chain_cache() -> &'static ChainCache {
    static CACHE: OnceLock<ChainCache> = OnceLock::new();
    CACHE.get_or_init(Default::default)
}

fn safe_name(name: &str) -> bool {
    !name.is_empty()
        && name.len() <= 120
        && !name.starts_with('.')
        && name.bytes().all(|c| c.is_ascii_alphanumeric() || matches!(c, b'-' | b'_' | b'.'))
}

/// The transcript this one continues, when the transcript itself says so in
/// its first [`HEAD_SCAN`] bytes:
/// * Claude Code's `derived-from` record after `/clear` names the session it
///   cleared; its transcript is the file of that name in the same folder;
/// * a session reopened by a handoff starts with «Lee el handoff en
///   `<hooks>/session-handoffs/<id>.md`…» (`context_guard::fresh_reopen_command`),
///   and `<id>.meta.json` beside it names the transcript that was closed.
///
/// Nothing is guessed from names or dates: without one of these two links the
/// conversation starts here. The head of a file never changes, so the answer
/// is kept (bounded) while the scanned length is the same.
fn previous(home: &Path, path: &str) -> Option<String> {
    let mut file = File::open(path).ok()?;
    let scanned = file.metadata().ok()?.len().min(HEAD_SCAN);
    if let Ok(cache) = chain_cache().lock()
        && let Some((at, found)) = cache.get(path)
        && *at == scanned
    {
        return found.clone().filter(|p| Path::new(p).is_file());
    }
    let mut head = Vec::new();
    (&mut file).take(HEAD_SCAN).read_to_end(&mut head).ok()?;
    let found = previous_in(home, Path::new(path), &head);
    if let Ok(mut cache) = chain_cache().lock() {
        if cache.len() >= CHAIN_CACHE_CAP {
            cache.clear();
        }
        cache.insert(path.to_owned(), (scanned, found.clone()));
    }
    found
}

fn previous_in(home: &Path, path: &Path, head: &[u8]) -> Option<String> {
    let stem = path.file_stem()?.to_str()?;
    let folder = path.parent()?;
    let mut first_prompt = true;
    // The last row may be cut by the scan: it is not a record and says nothing.
    for row in head.split(|b| *b == b'\n') {
        let Ok(record) = serde_json::from_slice::<Value>(row) else {
            continue;
        };
        if record["type"] == "derived-from" && record["sessionId"] == stem {
            // The list is in the order things happened: the last `/clear` is the one before this file.
            for from in record["sessions"].as_array().into_iter().flatten().rev() {
                let Some(id) = from["id"].as_str() else { continue };
                if from["via"] != "clear" || from["type"] != "claude_code_session" || id == stem || !safe_name(id) {
                    continue;
                }
                let before = folder.join(format!("{id}.jsonl"));
                if plain_file(&before) {
                    return before.to_str().map(str::to_owned);
                }
            }
            continue;
        }
        // Only the prompt the session opened with: the same words typed later are a request, not a link.
        if first_prompt {
            let mut prompt = None;
            record_lines(&record, &mut |_, role, text| {
                if role == "u" && prompt.is_none() {
                    prompt = Some(text);
                }
            });
            if let Some(prompt) = prompt {
                first_prompt = false;
                if let Some(before) = handoff_source(home, &prompt).filter(|p| Path::new(p) != path) {
                    return Some(before);
                }
            }
        }
    }
    None
}

/// The transcript a handoff closed, from the prompt that reopened the session.
fn handoff_source(home: &Path, prompt: &str) -> Option<String> {
    let rest = prompt
        .strip_prefix("Read the handoff at ")
        .or_else(|| prompt.strip_prefix("Lee el handoff en "))?;
    let note = Path::new(&rest[..rest.find(".md")? + 3]);
    let folder = home.join(".claude/hooks/session-handoffs");
    let id = note.file_stem()?.to_str()?;
    if note.parent()? != folder || !safe_name(id) {
        return None;
    }
    let meta = folder.join(format!("{id}.meta.json"));
    if std::fs::metadata(&meta).ok()?.len() > 64 * 1024 {
        return None;
    }
    let meta: Value = serde_json::from_slice(&std::fs::read(&meta).ok()?).ok()?;
    // Only what `record_lines` reads; the other agents keep their chat elsewhere.
    if !matches!(meta["harness"].as_str(), Some("claude" | "codex" | "omp" | "muse")) {
        return None;
    }
    let before = meta["transcriptPath"].as_str()?;
    (before.ends_with(".jsonl") && Path::new(before).is_absolute() && plain_file(Path::new(before)))
        .then(|| before.to_owned())
}

/// A regular file that is not a symlink: the earlier transcript of a chain is
/// named by data on disk, and a link there must not lead the reader elsewhere.
fn plain_file(path: &Path) -> bool {
    std::fs::symlink_metadata(path).is_ok_and(|meta| meta.file_type().is_file())
}

/// The live window of a transcript: its latest `limit` messages.
fn file_window(home: &Path, path: &str, limit: usize) -> Page {
    let (Some(key), Some(mut back)) = (file_key(path), FileBack::tail(path)) else {
        return Page::default();
    };
    let mut page = collect(&key, limit, &mut back);
    if !page.more && previous(home, path).is_some() {
        page.more = true;
        page.cursor.get_or_insert_with(|| format!("{key}:0.0"));
    }
    page
}

/// Up to `limit` messages strictly before `before`, in the transcript of the
/// pane or in one it continues (the cursor says which by its key). At the start
/// of a file the page ends there; the next one goes on in the transcript before
/// it. `None`: the cursor is not of this conversation.
fn file_before(home: &Path, path: &str, before: &str, limit: usize) -> Option<Page> {
    let (key, offset, part) = cursor(before)?;
    let (offset, part) = (offset.parse::<u64>().ok()?, part.parse::<u32>().ok()?);
    let mut path = path.to_owned();
    let mut hops = 0;
    while file_key(&path).as_deref() != Some(key) {
        hops += 1;
        if hops > CHAIN_MAX {
            return None;
        }
        path = previous(home, &path)?;
    }
    let mut back = FileBack::before(&path, offset, part)?;
    loop {
        let mut page = collect(&file_key(&path)?, limit, &mut back);
        if page.more {
            return Some(page);
        }
        let Some(earlier) = previous(home, &path) else {
            return Some(page);
        };
        hops += 1;
        if !page.messages.is_empty() || hops > CHAIN_MAX {
            page.more = hops <= CHAIN_MAX;
            return Some(page);
        }
        // This file gave nothing more: the page is the end of the one before it.
        let Some(tail) = FileBack::tail(&earlier) else {
            return Some(page);
        };
        back = tail;
        path = earlier;
    }
}

const BUBBLE_CACHE_CAP: usize = 512;
const MAX_MEDIA_BYTES: u64 = 25 * 1024 * 1024;
const MAX_STREAM_MEDIA_BYTES: u64 = 512 * 1024 * 1024;
const MEDIA_STREAM_THRESHOLD: u64 = 1024 * 1024;
const MEDIA_STREAM_CHUNK: usize = 64 * 1024;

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
    let tail_str = String::from_utf8_lossy(&tail);
    let last = tail_str
        .lines()
        .rev()
        .filter(|l| !l.trim().is_empty())
        .take(8)
        .filter_map(|l| serde_json::from_str::<Value>(l).ok())
        .find(|v| v["type"] == "continued-in")?;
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
    // A page of what is above a message: read-only, and nothing of the live state.
    let before = match body.get("before") {
        None | Some(Value::Null) => None,
        Some(Value::String(text)) if text.is_empty() => None,
        Some(Value::String(text)) if cursor(text).is_some() => Some(text.clone()),
        Some(_) => return error(StatusCode::BAD_REQUEST, "Invalid cursor"),
    };
    let limit = match body.get("limit") {
        None | Some(Value::Null) => MAX_MESSAGES,
        Some(n) => n.as_u64().map_or(MAX_MESSAGES, |n| n.clamp(1, MAX_LIMIT as u64) as usize),
    };
    let html = before.is_none() && body.get("html") != Some(&Value::Bool(false));
    let paging = before.is_some();
    // The pane the phone chose among a split; empty or gone falls back to the old order.
    let wanted = body.get("pane").and_then(Value::as_str).unwrap_or("").to_owned();
    let Ok(Ok(permit)) = tokio::time::timeout(GATE_WAIT, gate().acquire_owned()).await else {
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
    type Pending = Option<Arc<super::ask::Pending>>;
    let (result, pending) = tokio::task::spawn_blocking(move || -> (Value, Pending) {
        let now = Instant::now();
        let mut found = None;
        // Expired cache entry for the same live (pane, pid, command): if a
        // re-inspection transiently misses the transcript (e.g. subagent churn),
        // keep reading the still-valid source instead of flashing an empty chat.
        let mut stale_cached: Option<(String, String, String, String, String)> = None;
        // A live agent that has no transcript yet (a new session nobody wrote to).
        let mut fresh: Option<(String, String)> = None;
        {
            let cache = paths().lock().unwrap_or_else(|e| e.into_inner());
            for (_, pane, pid, command) in &panes {
                if let Some((at, cpid, ccmd, path, agent)) = cache.get(pane)
                    && cpid == pid
                    && ccmd == command
                {
                    if at.elapsed() < PATH_TTL {
                        found = Some((pane.clone(), path.clone(), agent.clone()));
                        break;
                    }
                    stale_cached.get_or_insert_with(|| {
                        (pane.clone(), pid.clone(), command.clone(), path.clone(), agent.clone())
                    });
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
                paths().lock().unwrap_or_else(|e| e.into_inner()).insert(
                    pane.clone(),
                    (now, pid.clone(), command.clone(), path.clone(), agent.to_owned()),
                );
                found = Some((pane.clone(), path, agent.to_owned()));
                break;
            }
        }
        if found.is_none()
            && fresh.is_none()
            && let Some((pane, pid, command, path, agent)) = stale_cached
            && Source::from_key(&path).stamp().is_some()
        {
            // Keep reading the old file briefly across transient re-inspection
            // blips, but retry re-resolution after 3s (never lock for another 20s).
            let short_at = now.checked_sub(PATH_TTL - Duration::from_secs(3)).unwrap_or(now);
            paths().lock().unwrap_or_else(|e| e.into_inner()).insert(
                pane.clone(),
                (short_at, pid, command, path.clone(), agent.clone()),
            );
            found = Some((pane, path, agent));
        }
        if before.is_some() && found.is_none() {
            // Nothing to page: no agent here, or one that has not written yet.
            return (json!({"ok":true,"messages":[],"hasMore":false,"oldestCursor":null}), None);
        }
        if found.is_none()
            && let Some((pane, agent)) = fresh
        {
            // An empty chat to write in, not «a terminal without an agent». No age:
            // nothing is working yet.
            if since == FRESH {
                return (json!({"ok":true,"unchanged":true,"token":FRESH,"pane":pane,"age":null,"engine":agent}), None);
            }
            return (json!({"ok":true,"agent":agent,"engine":agent,"pane":pane,"token":FRESH,"age":null,"messages":[],"hasMore":false,"oldestCursor":null}), None);
        }
        let Some((pane, path, agent)) = found else {
            let pane = (panes.len() == 1).then(|| panes[0].1.clone());
            return (json!({"ok":true,"agent":null,"pane":pane,"messages":[]}), None);
        };
        let source = Source::from_key(&path);
        let rows = |page: Page| -> (Vec<Value>, bool, Option<String>) {
            let messages = page.messages.iter().map(|m| m.to_json(html)).collect();
            (messages, page.more, page.cursor)
        };
        if let Some(before) = &before {
            let page = match &source {
                Source::File(path) => file_before(&home, path, before, limit),
                Source::OpenCode { db, session } => chat_sources::opencode_page(db, session, Some(before), limit),
                Source::Agy(db) => chat_sources::agy_page(db, Some(before), limit),
            };
            let Some(page) = page else {
                return (json!({"ok":false,"invalidCursor":true}), None);
            };
            let (messages, more, oldest) = rows(page);
            return (json!({"ok":true,"agent":agent,"pane":pane,"messages":messages,"hasMore":more,"oldestCursor":oldest}), None);
        }
        // Seconds since the conversation last moved; clients show «working» while it is fresh.
        let Some((token, age)) = source.stamp() else {
            return (json!({"ok":true,"agent":null,"messages":[]}), None);
        };
        // Claude Code says in its transcript what it asked and nobody answered yet:
        // the card when its menu cannot be read off the screen (`ask::detect`).
        let pending = match &source {
            Source::File(path) if agent == "claude" => pending_at(path, &token),
            Source::Agy(db) if agent == "agy" => agy_pending_at(db, &token),
            _ => None,
        };
        if token == since {
            return (json!({"ok":true,"unchanged":true,"token":token,"pane":pane,"age":age,"engine":agent}), pending);
        }
        let page = match &source {
            Source::File(path) => Some(file_window(&home, path, limit)),
            Source::OpenCode { db, session } => chat_sources::opencode_page(db, session, None, limit),
            Source::Agy(db) => chat_sources::agy_page(db, None, limit),
        };
        let Some(page) = page else {
            return (json!({"ok":false,"transientBusy":true}), None);
        };
        let (messages, more, oldest) = rows(page);
        (json!({"ok":true,"agent":agent,"engine":agent,"pane":pane,"token":token,"age":age,"messages":messages,"hasMore":more,"oldestCursor":oldest}), pending)
    })
    .await
    .map_err(|_| super::Fault::Error(crate::HandlerError::Failure))?;
    // The turn was for the processes and the files: reading the screen is light.
    drop(permit);
    let mut result = result;
    if result["transientBusy"] == true {
        return error(StatusCode::TOO_MANY_REQUESTS, "Transcript busy");
    }
    if paging {
        return match result["invalidCursor"] == true {
            true => error(StatusCode::BAD_REQUEST, "Invalid cursor"),
            false => reply(StatusCode::OK, &result),
        };
    }
    // What the agent waits on (`ask::detect`, read-only). `ask` is left out when the
    // screen could not be read: nothing is known, and the client keeps the card it
    // has; `null` says the screen was read and nothing waits.
    let engine = result.as_object_mut().and_then(|o| o.remove("engine")).and_then(|e| e.as_str().map(str::to_owned)).unwrap_or_default();
    if let Some(pane) = result["pane"].as_str().filter(|p| p.starts_with('%')).map(str::to_owned)
        && let Some(card) = super::ask::detect(native, &pane, &engine, pending.as_deref()).await
    {
        result["ask"] = card;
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

/// Returns `(mime_type, is_streamable_av)` for allowed chat media files.
fn media_mime(path: &Path) -> Option<(&'static str, bool)> {
    let ext = path.extension()?.to_str()?.to_ascii_lowercase();
    match ext.as_str() {
        "png" => Some(("image/png", false)),
        "jpg" | "jpeg" => Some(("image/jpeg", false)),
        "gif" => Some(("image/gif", false)),
        "webp" => Some(("image/webp", false)),
        "avif" => Some(("image/avif", false)),
        "svg" => Some(("image/svg+xml", false)),
        "bmp" => Some(("image/bmp", false)),
        "pdf" => Some(("application/pdf", false)),
        "mp3" => Some(("audio/mpeg", true)),
        "wav" => Some(("audio/wav", true)),
        "ogg" => Some(("audio/ogg", true)),
        "opus" => Some(("audio/opus", true)),
        "m4a" => Some(("audio/mp4", true)),
        "aac" => Some(("audio/aac", true)),
        "flac" => Some(("audio/flac", true)),
        "mp4" | "m4v" => Some(("video/mp4", true)),
        "webm" => Some(("video/webm", true)),
        "mov" => Some(("video/quicktime", true)),
        "ogv" => Some(("video/ogg", true)),
        _ => None,
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum ByteRange {
    None,
    Satisfiable { start: u64, end: u64 },
    Unsatisfiable,
}

/// Parses a single HTTP `Range: bytes=...` header (RFC 9110 §14.1.2).
/// Multi-range specs return `ByteRange::None` so the server falls back to full 200 OK.
fn parse_byte_range(header: &str, total: u64) -> ByteRange {
    let trimmed = header.trim();
    let Some(spec) = trimmed
        .strip_prefix("bytes=")
        .or_else(|| trimmed.strip_prefix("BYTES="))
    else {
        return ByteRange::None;
    };
    let spec = spec.trim();
    if spec.is_empty() || spec.contains(',') {
        return ByteRange::None;
    }
    if total == 0 {
        return ByteRange::Unsatisfiable;
    }
    let Some((raw_start, raw_end)) = spec.split_once('-') else {
        return ByteRange::None;
    };
    let raw_start = raw_start.trim();
    let raw_end = raw_end.trim();
    if raw_start.is_empty() {
        let Ok(suffix) = raw_end.parse::<u64>() else {
            return ByteRange::None;
        };
        if suffix == 0 {
            return ByteRange::Unsatisfiable;
        }
        let start = total.saturating_sub(suffix);
        return ByteRange::Satisfiable {
            start,
            end: total - 1,
        };
    }
    let Ok(start) = raw_start.parse::<u64>() else {
        return ByteRange::None;
    };
    if start >= total {
        return ByteRange::Unsatisfiable;
    }
    if raw_end.is_empty() {
        return ByteRange::Satisfiable {
            start,
            end: total - 1,
        };
    }
    let Ok(end_req) = raw_end.parse::<u64>() else {
        return ByteRange::None;
    };
    if end_req < start {
        return ByteRange::Unsatisfiable;
    }
    ByteRange::Satisfiable {
        start,
        end: end_req.min(total - 1),
    }
}

fn attach_media_headers(
    headers: &mut http::HeaderMap,
    mime: &'static str,
    content_range: Option<String>,
) {
    headers.insert(
        http::header::ACCEPT_RANGES,
        http::HeaderValue::from_static("bytes"),
    );
    headers.insert(
        http::header::X_CONTENT_TYPE_OPTIONS,
        http::HeaderValue::from_static("nosniff"),
    );
    if mime == "image/svg+xml" {
        headers.insert(
            http::header::CONTENT_SECURITY_POLICY,
            http::HeaderValue::from_static("sandbox"),
        );
    }
    if let Some(cr) = content_range
        && let Ok(val) = http::HeaderValue::from_str(&cr)
    {
        headers.insert(http::header::CONTENT_RANGE, val);
    }
}

/// Verifies that a canonicalized local path stays within `$HOME` or the system
/// temporary directory and never exposes sensitive credential locations.
fn is_allowed_local_path(canon: &Path) -> bool {
    let home = std::env::var_os("HOME")
        .map(PathBuf::from)
        .and_then(|p| std::fs::canonicalize(p).ok());
    let tmp = std::fs::canonicalize(std::env::temp_dir()).ok();

    let in_home = home.as_ref().is_some_and(|h| canon.starts_with(h));
    let in_tmp = tmp.as_ref().is_some_and(|t| canon.starts_with(t));
    if !in_home && !in_tmp {
        return false;
    }

    if let Some(ref h) = home {
        const DENIED_REL: &[&str] = &[
            ".ssh",
            ".gnupg",
            ".aws",
            ".kube",
            ".netrc",
            ".config/gh",
            ".config/gcloud",
            ".claude/hooks/dash-token",
            ".claude/hooks/dash-tokens.json",
            ".claude/hooks/cc-notify.conf",
            ".claude/.credentials.json",
        ];
        for rel in DENIED_REL {
            let denied = h.join(rel);
            if canon == denied || canon.starts_with(&denied) {
                return false;
            }
        }
    }
    true
}

/// `GET` / `HEAD /chat/media?path=/abs/path/file.ext`: authenticated local image,
/// audio, video, or PDF preview/streaming for chat with RFC 9110 `Range` (`206`).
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
    let Some((mime, is_streamable)) = media_mime(&path) else {
        return error(StatusCode::UNSUPPORTED_MEDIA_TYPE, "tipo de archivo no permitido");
    };
    let Ok(canon) = std::fs::canonicalize(&path) else {
        return error(StatusCode::NOT_FOUND, "archivo no encontrado");
    };
    if !is_allowed_local_path(&canon) {
        return error(StatusCode::FORBIDDEN, "ruta fuera de los directorios permitidos");
    }
    let Ok(meta) = std::fs::metadata(&canon) else {
        return error(StatusCode::NOT_FOUND, "archivo no encontrado");
    };
    if !meta.is_file() {
        return error(StatusCode::BAD_REQUEST, "archivo inválido");
    }
    let total = meta.len();
    let max_bytes = if is_streamable {
        MAX_STREAM_MEDIA_BYTES
    } else {
        MAX_MEDIA_BYTES
    };
    if total > max_bytes {
        return error(StatusCode::PAYLOAD_TOO_LARGE, "archivo demasiado grande");
    }

    let range_hdr = request
        .headers
        .iter()
        .find(|(k, _)| k.eq_ignore_ascii_case("range"))
        .map(|(_, v)| v.as_str());
    let (status, start, content_len, content_range) = match range_hdr.map(|h| parse_byte_range(h, total)) {
        Some(ByteRange::Unsatisfiable) => {
            let mut r = crate::Reply::bytes(
                StatusCode::RANGE_NOT_SATISFIABLE,
                "text/plain; charset=utf-8",
                Vec::new(),
            );
            attach_media_headers(&mut r.headers, "text/plain", Some(format!("bytes */{total}")));
            return Ok(r);
        }
        Some(ByteRange::Satisfiable { start, end }) => (
            StatusCode::PARTIAL_CONTENT,
            start,
            end - start + 1,
            Some(format!("bytes {start}-{end}/{total}")),
        ),
        Some(ByteRange::None) | None => (StatusCode::OK, 0, total, None),
    };

    if request.method == http::Method::HEAD || content_len == 0 {
        let mut r = crate::Reply::bytes(status, mime, Vec::new());
        attach_media_headers(&mut r.headers, mime, content_range);
        return Ok(r);
    }

    if content_len <= MEDIA_STREAM_THRESHOLD {
        use tokio::io::{AsyncReadExt, AsyncSeekExt};
        let Ok(mut file) = tokio::fs::File::open(&canon).await else {
            return error(StatusCode::INTERNAL_SERVER_ERROR, "no se pudo leer el archivo");
        };
        if start > 0 && file.seek(SeekFrom::Start(start)).await.is_err() {
            return error(StatusCode::INTERNAL_SERVER_ERROR, "no se pudo leer el archivo");
        }
        let mut buf = Vec::with_capacity(content_len as usize);
        if file.take(content_len).read_to_end(&mut buf).await.is_err() {
            return error(StatusCode::INTERNAL_SERVER_ERROR, "no se pudo leer el archivo");
        }
        let mut r = crate::Reply::bytes(status, mime, buf);
        attach_media_headers(&mut r.headers, mime, content_range);
        return Ok(r);
    }

    use tokio::io::{AsyncReadExt, AsyncSeekExt};
    let Ok(mut file) = tokio::fs::File::open(&canon).await else {
        return error(StatusCode::INTERNAL_SERVER_ERROR, "no se pudo leer el archivo");
    };
    if start > 0 && file.seek(SeekFrom::Start(start)).await.is_err() {
        return error(StatusCode::INTERNAL_SERVER_ERROR, "no se pudo leer el archivo");
    }
    let (tx, rx) = tokio::sync::mpsc::channel(4);
    tokio::spawn(async move {
        let mut remaining = content_len;
        let mut buf = vec![0u8; MEDIA_STREAM_CHUNK];
        while remaining > 0 {
            let want = (remaining as usize).min(buf.len());
            match file.read(&mut buf[..want]).await {
                Ok(0) => {
                    let _ = tx
                        .send(Err(std::io::Error::new(
                            std::io::ErrorKind::UnexpectedEof,
                            "media truncated",
                        )))
                        .await;
                    break;
                }
                Ok(n) => {
                    remaining -= n as u64;
                    let chunk = bytes::Bytes::copy_from_slice(&buf[..n]);
                    if tx.send(Ok(chunk)).await.is_err() {
                        break;
                    }
                }
                Err(e) => {
                    let _ = tx.send(Err(e)).await;
                    break;
                }
            }
        }
    });
    let mut headers = http::HeaderMap::new();
    headers.insert(
        http::header::CONTENT_TYPE,
        http::HeaderValue::from_static(mime),
    );
    attach_media_headers(&mut headers, mime, content_range);
    Ok(crate::Reply {
        status,
        headers,
        body: crate::ReplyBody::SizedStream {
            length: content_len,
            receiver: rx,
        },
        cache: crate::ReplyCache::NoStore,
    })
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
    if !is_allowed_local_path(&canon) {
        return error(StatusCode::FORBIDDEN, "ruta fuera de los directorios permitidos");
    }
    let spawned = Command::new("xdg-open")
        .arg(&canon)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn();
    match spawned {
        Ok(mut child) => {
            // Sin `wait` quedaría un zombie por cada archivo abierto hasta
            // reiniciar el tablero.
            let _ = std::thread::Builder::new()
                .name("comandos-xdg-open".into())
                .spawn(move || {
                    let _ = child.wait();
                });
            reply(
                StatusCode::OK,
                &json!({"ok": true, "opened": canon.display().to_string()}),
            )
        }
        Err(e) => reply(
            StatusCode::OK,
            &json!({"ok": false, "error": e.to_string()}),
        ),
    }
}

/// Bounded full-text search across all live sessions' transcripts (`POST /chat/search`).
const SEARCH_FILE_TAIL: u64 = 4 * 1024 * 1024;
const SEARCH_AGY_STEPS: usize = 300;
const SEARCH_AGY_BYTES: usize = 12 * 1024 * 1024;
const SEARCH_OPENCODE_ROWS: usize = 300;
const SEARCH_BUDGET: Duration = Duration::from_millis(1500);
const SEARCH_SNIPPET_CHARS: usize = 120;

fn search_gate() -> &'static tokio::sync::Semaphore {
    static GATE: OnceLock<tokio::sync::Semaphore> = OnceLock::new();
    GATE.get_or_init(|| tokio::sync::Semaphore::new(2))
}

/// Lowercase + Spanish/Latin diacritic folding (1 char -> 1 char for clean index mapping).
pub(super) fn fold_search(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    for c in text.chars() {
        let f = match c {
            'Á' | 'À' | 'Â' | 'Ä' | 'Ã' | 'á' | 'à' | 'â' | 'ä' | 'ã' => 'a',
            'É' | 'È' | 'Ê' | 'Ë' | 'é' | 'è' | 'ê' | 'ë' => 'e',
            'Í' | 'Ì' | 'Î' | 'Ï' | 'í' | 'ì' | 'î' | 'ï' => 'i',
            'Ó' | 'Ò' | 'Ô' | 'Ö' | 'Õ' | 'ó' | 'ò' | 'ô' | 'ö' | 'õ' => 'o',
            'Ú' | 'Ù' | 'Û' | 'Ü' | 'ú' | 'ù' | 'û' | 'ü' => 'u',
            'Ñ' | 'ñ' => 'n',
            'Ç' | 'ç' => 'c',
            c if c.is_ascii_uppercase() => c.to_ascii_lowercase(),
            c => c.to_lowercase().next().unwrap_or(c),
        };
        out.push(f);
    }
    out
}

/// Extracts a compact single-line snippet (~120 chars) centered around the first
/// matching term in `text` (accent- and case-insensitive).
pub(super) fn extract_snippet(text: &str, terms: &[String]) -> Option<String> {
    if terms.is_empty() {
        return None;
    }
    // Collapse whitespace/newlines first so snippet indices are clean and readable.
    let clean: String = text.split_whitespace().collect::<Vec<_>>().join(" ");
    if clean.is_empty() {
        return None;
    }
    let folded = fold_search(&clean);
    let mut match_byte: Option<usize> = None;
    for t in terms {
        if let Some(pos) = folded.find(t.as_str()) {
            match_byte = Some(match_byte.map_or(pos, |cur| cur.min(pos)));
        }
    }
    let pos_byte = match_byte?;
    // Map byte offset in `folded` -> char index -> char slice of `clean`.
    let match_char = folded[..pos_byte].chars().count();
    let chars: Vec<char> = clean.chars().collect();
    let total = chars.len();
    let half = SEARCH_SNIPPET_CHARS / 2;
    let start = match_char.saturating_sub(half);
    let end = (start + SEARCH_SNIPPET_CHARS).min(total);
    let start = end.saturating_sub(SEARCH_SNIPPET_CHARS);
    let body: String = chars[start..end].iter().collect();
    let mut out = String::with_capacity(body.len() + 6);
    if start > 0 {
        out.push('…');
    }
    out.push_str(body.trim());
    if end < total {
        out.push('…');
    }
    Some(out)
}

#[derive(Debug, Clone)]
struct SearchHit {
    session: String,
    pane: String,
    role: &'static str,
    snippet: String,
    count: usize,
    ts: Option<i64>,
}

/// Scans decoded messages (newest-first) for `terms`. Prefers messages containing
/// ALL terms; falls back to sessions where every term appears somewhere across
/// the conversation so multi-word queries work across turns too.
struct SearchAcc<'a> {
    terms: &'a [String],
    seen_terms: Vec<bool>,
    best_all: Option<(&'static str, String, Option<i64>)>,
    best_any: Option<(&'static str, String, Option<i64>)>,
    count_all: usize,
    count_any: usize,
}

impl<'a> SearchAcc<'a> {
    fn new(terms: &'a [String]) -> Self {
        Self {
            terms,
            seen_terms: vec![false; terms.len()],
            best_all: None,
            best_any: None,
            count_all: 0,
            count_any: 0,
        }
    }

    fn feed(&mut self, role: &'static str, text: &str, ts: Option<i64>) {
        if text.is_empty() {
            return;
        }
        let folded = fold_search(text);
        let mut hit_any = false;
        let mut hit_all = true;
        for (i, t) in self.terms.iter().enumerate() {
            if folded.contains(t.as_str()) {
                hit_any = true;
                self.seen_terms[i] = true;
            } else {
                hit_all = false;
            }
        }
        if hit_all {
            self.count_all += 1;
            if self.best_all.is_none()
                && let Some(snip) = extract_snippet(text, self.terms)
            {
                self.best_all = Some((role, snip, ts));
            }
        } else if hit_any {
            self.count_any += 1;
            if self.best_any.is_none()
                && let Some(snip) = extract_snippet(text, self.terms)
            {
                self.best_any = Some((role, snip, ts));
            }
        }
    }

    fn finish(self) -> Option<(&'static str, String, usize, Option<i64>)> {
        if let Some((role, snip, ts)) = self.best_all {
            return Some((role, snip, self.count_all, ts));
        }
        if self.seen_terms.iter().all(|&b| b)
            && let Some((role, snip, ts)) = self.best_any
        {
            return Some((role, snip, self.count_any.max(1), ts));
        }
        None
    }
}

fn search_jsonl_file(path: &str, terms: &[String]) -> Option<(&'static str, String, usize, Option<i64>)> {
    let mut file = File::open(path).ok()?;
    let len = file.metadata().ok()?.len();
    let from = len.saturating_sub(SEARCH_FILE_TAIL);
    file.seek(SeekFrom::Start(from)).ok()?;
    let mut bytes = Vec::new();
    file.take(SEARCH_FILE_TAIL).read_to_end(&mut bytes).ok()?;
    let start = if from == 0 {
        0
    } else {
        bytes.iter().position(|b| *b == b'\n').map_or(bytes.len(), |i| i + 1)
    };
    let slice = &bytes[start..];
    // Fast pre-check on raw folded tail before parsing JSON records: skips
    // non-matching transcripts in <1 ms.
    let raw_folded = fold_search(&String::from_utf8_lossy(slice));
    if !terms.iter().all(|t| raw_folded.contains(t.as_str())) {
        return None;
    }
    let lines = file_lines(slice, from + start as u64, None);
    let mut acc = SearchAcc::new(terms);
    for line in lines.iter().rev() {
        acc.feed(line.role, &line.text, line.ts);
    }
    acc.finish()
}

/// `POST /chat/search` `{q, limit?}`: searches full conversation text across all
/// live sessions (Claude, Codex, Oh My Pi, Muse, OpenCode, Antigravity).
pub async fn search_answer(native: &Arc<Native>, request: &Request) -> Answer {
    let Some(body) = request.data.as_ref().and_then(Value::as_object) else {
        return error(StatusCode::BAD_REQUEST, "Expected search request");
    };
    let raw_q = body.get("q").and_then(Value::as_str).unwrap_or("").trim();
    if raw_q.len() > 160 || raw_q.chars().any(char::is_control) {
        return error(StatusCode::BAD_REQUEST, "Invalid query");
    }
    let folded_q = fold_search(raw_q);
    let terms: Vec<String> = folded_q
        .split_whitespace()
        .filter(|t| !t.is_empty())
        .take(6)
        .map(str::to_owned)
        .collect();
    if terms.is_empty() || folded_q.chars().count() < 2 {
        return reply(StatusCode::OK, &json!({"ok": true, "q": raw_q, "matches": []}));
    }
    let limit = body
        .get("limit")
        .and_then(Value::as_u64)
        .map_or(40usize, |n| n.clamp(1, 100) as usize);

    let Ok(Ok(_permit)) = tokio::time::timeout(GATE_WAIT, search_gate().acquire()).await else {
        return error(StatusCode::TOO_MANY_REQUESTS, "Search busy");
    };

    let rows = match native
        .options()
        .tmux
        .run(&["list-panes", "-a", "-F", "#{session_name}\t#{pane_id}\t#{pane_pid}\t#{pane_current_command}"])
        .await
    {
        Ok(v) if v.ok => v.stdout,
        _ => return reply(StatusCode::OK, &json!({"ok": true, "q": raw_q, "matches": []})),
    };
    let mut panes: Vec<(String, String, String, String)> = rows
        .lines()
        .filter_map(|row| {
            let c: Vec<_> = row.splitn(4, '\t').collect();
            (c.len() == 4).then(|| (c[0].into(), c[1].into(), c[2].into(), c[3].into()))
        })
        .collect();
    let proc_root = native.options().proc_root.clone();
    let home = native.options().home.clone();
    let q_owned = raw_q.to_owned();

    let matches = tokio::task::spawn_blocking(move || -> Vec<Value> {
        let started = Instant::now();
        for p in &mut panes {
            if let Ok(pid) = p.2.parse() {
                p.3 = comandos_runtime::agent_procs::foreground_command(&proc_root, pid, &p.3);
            }
        }
        let inspector = PaneInspector::new(&home, &proc_root).ok();
        let mut by_session: HashMap<String, SearchHit> = HashMap::new();
        let now = Instant::now();

        for (sess, pane, pid, command) in panes {
            if started.elapsed() >= SEARCH_BUDGET {
                break;
            }
            // Resolve source from cache first; inspect only on cache miss.
            let mut source_key_opt: Option<String> = {
                let cache = paths().lock().unwrap_or_else(|e| e.into_inner());
                cache.get(&pane).and_then(|(at, cpid, ccmd, path, _)| {
                    (cpid == &pid && ccmd == &command && at.elapsed() < PATH_TTL * 4).then(|| path.clone())
                })
            };
            if source_key_opt.is_none()
                && let Some(insp) = &inspector
                && let Ok(pid_n) = pid.parse()
                && let Ok(snapshot) = insp.inspect(&PaneRef { id: &pane, pid: pid_n, command: &command })
            {
                let agent = snapshot.get("agent").and_then(Value::as_str).unwrap_or("");
                if matches!(agent, "claude" | "codex" | "omp" | "muse" | "opencode" | "agy") {
                    let path = if matches!(agent, "claude" | "codex") {
                        let p = session_configuration::snapshot_transcript_at(&home, &snapshot)
                            .unwrap_or_default();
                        if p.is_empty() { p } else { continued(p) }
                    } else {
                        chat_sources::locate(&home, &proc_root, &snapshot)
                            .map(|s| s.key())
                            .unwrap_or_default()
                    };
                    if !path.is_empty() {
                        paths().lock().unwrap_or_else(|e| e.into_inner()).insert(
                            pane.clone(),
                            (now, pid.clone(), command.clone(), path.clone(), agent.to_owned()),
                        );
                        source_key_opt = Some(path);
                    }
                }
            }
            let Some(src_key) = source_key_opt else { continue };
            let hit = match Source::from_key(&src_key) {
                Source::File(path) => search_jsonl_file(&path, &terms),
                Source::Agy(db) => {
                    let mut acc = SearchAcc::new(&terms);
                    chat_sources::agy_scan_recent(&db, SEARCH_AGY_STEPS, SEARCH_AGY_BYTES, &mut |r, t, ts| {
                        acc.feed(r, t, ts);
                        started.elapsed() < SEARCH_BUDGET
                    });
                    acc.finish()
                }
                Source::OpenCode { db, session: oc_sess } => {
                    let mut acc = SearchAcc::new(&terms);
                    chat_sources::opencode_scan_recent(&db, &oc_sess, SEARCH_OPENCODE_ROWS, &mut |r, t, ts| {
                        acc.feed(r, t, ts);
                        started.elapsed() < SEARCH_BUDGET
                    });
                    acc.finish()
                }
            };
            if let Some((role, snippet, count, ts)) = hit {
                by_session
                    .entry(sess.clone())
                    .and_modify(|existing| {
                        existing.count += count;
                        if ts.unwrap_or(0) > existing.ts.unwrap_or(0) {
                            existing.pane = pane.clone();
                            existing.role = role;
                            existing.snippet = snippet.clone();
                            existing.ts = ts;
                        }
                    })
                    .or_insert(SearchHit { session: sess, pane, role, snippet, count, ts });
            }
        }

        let mut list: Vec<SearchHit> = by_session.into_values().collect();
        list.sort_by(|a, b| b.ts.unwrap_or(0).cmp(&a.ts.unwrap_or(0)).then_with(|| b.count.cmp(&a.count)));
        list.truncate(limit);
        list.into_iter()
            .map(|h| {
                let mut obj = json!({
                    "session": h.session,
                    "pane": h.pane,
                    "role": h.role,
                    "snippet": h.snippet,
                    "count": h.count,
                });
                if let Some(ts) = h.ts {
                    obj["ts"] = json!(ts);
                }
                obj
            })
            .collect()
    })
    .await
    .unwrap_or_default();

    reply(StatusCode::OK, &json!({"ok": true, "q": q_owned, "matches": matches}))
}

#[cfg(test)]
mod tests {
    use super::{
        ByteRange, Request, StatusCode, bubble, media_answer, media_mime, parse, parse_byte_range,
    };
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
    fn a_slash_command_and_what_it_printed_are_said_as_such() {
        use super::{command_output, file_lines, group, slash_command};
        // As Claude Code writes them (both orders of the tags, with and without arguments).
        assert_eq!(slash_command("<command-name>/effort</command-name>\n <command-message>effort</command-message>\n <command-args></command-args>").as_deref(), Some("/effort"));
        assert_eq!(slash_command("<command-message>model</command-message>\n<command-name>/model</command-name>\n<command-args>opus\n  1m </command-args>").as_deref(), Some("/model opus 1m"));
        assert_eq!(slash_command("<command-name>fd:lint</command-name>").as_deref(), Some("/fd:lint"));
        for not in ["", "hola <command-name>/x</command-name>", "<command-name>/x", "<command-name></command-name>", "<command-name>/a b</command-name>", "<command-name>/../x</command-name>", "<system-reminder>x</system-reminder>"] {
            assert_eq!(slash_command(not), None, "{not}");
        }
        assert_eq!(command_output("<local-command-stdout>\u{1b}[2mSet effort to\u{1b}[22m high\u{7}\n</local-command-stdout>").as_deref(), Some("Set effort to high"));
        assert_eq!(command_output("<local-command-stderr>no existe</local-command-stderr>").as_deref(), Some("no existe"));
        for nothing in ["<local-command-stdout></local-command-stdout>", "<local-command-stdout> \n </local-command-stdout>", "<local-command-stdout>(no content)</local-command-stdout>", "<local-command-stdout>sin cierre", "salida suelta"] {
            assert_eq!(command_output(nothing), None, "{nothing}");
        }
        let long = command_output(&format!("<local-command-stdout>{}</local-command-stdout>", "ñ".repeat(super::MAX_CMDOUT * 3))).unwrap();
        assert!(long.chars().count() <= super::MAX_CMDOUT + 1, "{}", long.chars().count());
        let rows = [
            r#"{"type":"user","message":{"content":"<command-name>/effort</command-name>\n <command-message>effort</command-message>\n <command-args>high</command-args>"}}"#,
            r#"{"type":"user","message":{"content":"<local-command-stdout>Set effort level to high</local-command-stdout>"}}"#,
            r#"{"type":"user","message":{"content":"<local-command-caveat>Caveat: no respondas</local-command-caveat>"}}"#,
            r#"{"type":"user","message":{"content":[{"type":"text","text":"<command-name>/compact</command-name>"}]}}"#,
            r#"{"type":"assistant","message":{"content":[{"type":"tool_use","name":"Bash","input":{"command":"ls"}}]}}"#,
            r#"{"type":"assistant","message":{"content":[{"type":"tool_use","name":"Read","input":{"file_path":"/a.rs"}}]}}"#,
            r#"{"type":"user","message":{"content":"<local-command-stdout>Compactado</local-command-stdout>"}}"#,
            r#"{"type":"assistant","message":{"content":[{"type":"tool_use","name":"Bash","input":{"command":"pwd"}}]}}"#,
            // The assistant quoting the tags is text, not a command.
            r#"{"type":"assistant","message":{"content":[{"type":"text","text":"<command-name>/x</command-name>"}]}}"#,
        ]
        .join("\n");
        let got = group("k", file_lines(rows.as_bytes(), 0, None).into_iter());
        let seen: Vec<(&str, &str, &str)> = got.iter().map(|m| (m.role, m.kind, m.text.as_str())).collect();
        assert_eq!(
            seen,
            [
                ("u", "cmd", "/effort high"),
                ("t", "cmdout", "Set effort level to high"),
                ("u", "cmd", "/compact"),
                // What a command printed is its own message: the tool lines around it do not swallow it.
                ("t", "", "Bash · ls\nRead · /a.rs"),
                ("t", "cmdout", "Compactado"),
                ("t", "", "Bash · pwd"),
            ]
        );
        let ids: std::collections::HashSet<&str> = got.iter().map(|m| m.id.as_str()).collect();
        assert_eq!(ids.len(), got.len(), "each has its own id");
        let wire = got[0].to_json(false);
        assert_eq!(wire, serde_json::json!({"r": "u", "t": "/effort high", "id": got[0].id, "cmd": {"n": "/effort", "a": "high"}}));
        assert_eq!(got[2].to_json(false)["cmd"], serde_json::json!({"n": "/compact", "a": ""}));
        let out = got[1].to_json(true);
        assert_eq!((out["k"].as_str(), out["r"].as_str(), out.get("cmd")), (Some("cmdout"), Some("t"), None));
        assert!(out["h"].is_string());
        let plain = got[3].to_json(false);
        assert_eq!((plain.get("k"), plain.get("cmd")), (None, None), "a plain message is as before");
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
        let got = super::file_window(&dir, path.to_str().unwrap(), super::MAX_MESSAGES);
        std::fs::remove_dir_all(&dir).unwrap();
        assert!(!got.more, "the whole file is in the window");
        let got = got.messages;
        let texts: Vec<&str> = got.iter().map(|m| m.text.as_str()).collect();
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
    // ---- Paging ---------------------------------------------------------

    use super::{Backward, Line, Message, Page, collect, cursor, file_before, file_key, file_window, group};
    use std::path::{Path, PathBuf};

    fn scratch(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("comandos-chat-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    /// `turns` turns: a prompt, an answer with a tool call in the same record,
    /// two more tool calls (one group with the first) and their results.
    fn conversation(from: usize, turns: usize) -> String {
        let mut rows = String::new();
        for n in from..from + turns {
            rows += &format!("{{\"type\":\"user\",\"message\":{{\"content\":\"pregunta {n} ñ\"}}}}\n");
            rows += &format!("{{\"type\":\"assistant\",\"message\":{{\"content\":[{{\"type\":\"text\",\"text\":\"respuesta {n} — é\"}},{{\"type\":\"tool_use\",\"name\":\"Bash\",\"input\":{{\"command\":\"paso {n}.1\"}}}}]}}}}\n");
            rows += "{\"type\":\"user\",\"message\":{\"content\":[{\"type\":\"tool_result\",\"content\":\"ok\"}]}}\n";
            rows += &format!("{{\"type\":\"assistant\",\"message\":{{\"content\":[{{\"type\":\"tool_use\",\"name\":\"Read\",\"input\":{{\"file_path\":\"/a{n}.rs\"}}}}]}}}}\n");
        }
        rows
    }

    /// The whole conversation as the chat names it, read in one go.
    fn whole(path: &str) -> Vec<Message> {
        let bytes = std::fs::read(path).unwrap();
        group(&file_key(path).unwrap(), super::file_lines(&bytes, 0, None).into_iter())
    }

    /// The live window and every page above it, joined oldest first.
    fn all_pages(home: &Path, path: &str, limit: usize) -> Vec<Message> {
        let window = file_window(home, path, limit);
        assert!(window.messages.len() <= limit);
        let mut pages = vec![window.messages];
        let (mut more, mut at) = (window.more, window.cursor);
        let mut guard = 0;
        while more {
            guard += 1;
            assert!(guard < 10_000, "paging never ends");
            let before = at.clone().expect("a cursor while there is more");
            let page = file_before(home, path, &before, limit).expect("a cursor the server gave");
            assert!(page.messages.len() <= limit);
            assert!(page.more || page.cursor != Some(before.clone()) || page.messages.is_empty());
            (more, at) = (page.more, page.cursor);
            pages.push(page.messages);
        }
        pages.into_iter().rev().flatten().collect()
    }

    #[test]
    fn pages_join_into_the_whole_conversation_without_holes_or_repeats() {
        let dir = scratch("pages");
        let path = dir.join("t.jsonl");
        std::fs::write(&path, conversation(0, 120)).unwrap();
        let path = path.to_str().unwrap();
        let all = whole(path);
        assert_eq!(all.len(), 360, "a prompt, an answer and one tool group per turn");
        assert_eq!(all[2].text, "Bash · paso 0.1\nRead · /a0.rs");
        for limit in [1, 7, 80, 200] {
            assert_eq!(all_pages(&dir, path, limit), all, "limit {limit}");
        }
        // The window is the end of it, and says there is more above.
        let window = file_window(&dir, path, 80);
        assert_eq!(window.messages[..], all[280..]);
        assert!(window.more);
        assert_eq!(window.cursor.as_deref(), Some(all[280].id.as_str()));
        // The first page of all says nothing is above it.
        let first = file_before(&dir, path, &all[5].id, 80).unwrap();
        assert_eq!(first.messages[..], all[..5]);
        assert!(!first.more);
        let none = file_before(&dir, path, &all[0].id, 80).unwrap();
        assert_eq!(none, Page { messages: vec![], more: false, cursor: None });
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn a_message_keeps_its_id_while_the_conversation_grows() {
        let dir = scratch("ids");
        let file = dir.join("t.jsonl");
        std::fs::write(&file, conversation(0, 40)).unwrap();
        let path = file.to_str().unwrap();
        let before = file_window(&dir, path, 80);
        // The agent goes on: the last tool group grows and 10 turns follow.
        let mut rows = std::fs::read_to_string(path).unwrap();
        rows += "{\"type\":\"assistant\",\"message\":{\"content\":[{\"type\":\"tool_use\",\"name\":\"Bash\",\"input\":{\"command\":\"otro\"}}]}}\n";
        rows += &conversation(40, 10);
        std::fs::write(&file, rows).unwrap();
        let after = file_window(&dir, path, 80);
        let id_of = |page: &Page, text: &str| page.messages.iter().find(|m| m.text == text).map(|m| m.id.clone());
        for text in ["pregunta 39 ñ", "respuesta 39 — é"] {
            assert!(id_of(&before, text).is_some());
            assert_eq!(id_of(&before, text), id_of(&after, text), "{text}");
        }
        // The group that grew is the same message with more lines.
        let grown = after.messages.iter().find(|m| m.text == "Bash · paso 39.1\nRead · /a39.rs\nBash · otro").unwrap();
        assert_eq!(Some(grown.id.clone()), id_of(&before, "Bash · paso 39.1\nRead · /a39.rs"));
        // What left the window comes back in the page above it, under the ids it had.
        let page = file_before(&dir, path, after.cursor.as_deref().unwrap(), 200).unwrap();
        let old: Vec<&Message> = before.messages.iter().filter(|m| !after.messages.iter().any(|n| n.id == m.id)).collect();
        assert!(!old.is_empty());
        for m in old {
            assert!(page.messages.contains(m), "{m:?}");
        }
        assert_eq!(all_pages(&dir, path, 80), whole(path));
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn a_record_longer_than_the_read_window_is_crossed() {
        let dir = scratch("big");
        let path = dir.join("t.jsonl");
        // Two megabytes in one record (a screenshot), more than a whole first
        // window, in the middle of a group of tool calls.
        let shot = "A".repeat(2 * 1024 * 1024);
        let head = conversation(0, 3)
            + &format!("{{\"type\":\"user\",\"message\":{{\"content\":[{{\"type\":\"tool_result\",\"content\":[{{\"type\":\"image\",\"data\":\"{shot}\"}}]}}]}}}}\n");
        let after_shot = head.len();
        let rows = head
            + "{\"type\":\"assistant\",\"message\":{\"content\":[{\"type\":\"tool_use\",\"name\":\"Bash\",\"input\":{\"command\":\"tras captura\"}}]}}\n"
            + &conversation(3, 3);
        std::fs::write(&path, rows).unwrap();
        let path = path.to_str().unwrap();
        let all = whole(path);
        assert_eq!(all.len(), 18);
        assert_eq!(all[8].text, "Bash · paso 2.1\nRead · /a2.rs\nBash · tras captura", "one group around the screenshot");
        assert_eq!(all_pages(&dir, path, 4), all);
        // A page above the prompt that follows reads past the big record to give the group whole.
        let page = file_before(&dir, path, &all[9].id, 4).unwrap();
        assert_eq!(page.messages[..], all[5..9]);
        assert!(page.more);
        // A window that ends right after the big record holds no whole record: it is read again, larger.
        let key = file_key(path).unwrap();
        let page = file_before(&dir, path, &format!("{key}:{after_shot}.0"), 2).unwrap();
        assert_eq!(page.messages[0], all[7]);
        assert_eq!(page.messages[1].id, all[8].id);
        assert_eq!(page.messages[1].text, "Bash · paso 2.1\nRead · /a2.rs");
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn a_cursor_that_is_not_of_this_conversation_is_refused() {
        let dir = scratch("cursor");
        let path = dir.join("t.jsonl");
        std::fs::write(&path, conversation(0, 3)).unwrap();
        let path = path.to_str().unwrap();
        let key = file_key(path).unwrap();
        for bad in ["", "x", "../../etc/passwd", "/tmp/a.jsonl:0.0", &format!("{key}:abc.0"), &format!("{key}:1"), &format!("{key}:0.0 ")] {
            assert!(cursor(bad).is_none(), "{bad}");
            assert!(file_before(&dir, path, bad, 80).is_none(), "{bad}");
        }
        // Well written, and of another file or past the end of this one.
        assert!(file_before(&dir, path, "0123456789ab:0.0", 80).is_none());
        assert!(file_before(&dir, path, &format!("{key}:999999999.0"), 80).is_none());
        // A place that is no record start reads what is whole before it.
        let page = file_before(&dir, path, &format!("{key}:20.0"), 80).unwrap();
        assert!(page.messages.is_empty() && !page.more);
        std::fs::remove_dir_all(&dir).unwrap();
    }

    struct Fake {
        chunks: Vec<Vec<(&'static str, u32)>>,
        start: bool,
    }
    impl Backward for Fake {
        fn older(&mut self) -> Option<Vec<Line>> {
            let chunk = self.chunks.pop()?;
            Some(chunk.into_iter().map(|(role, at)| Line { role, text: format!("{role}{at}"), at: format!("{at}.0"), kind: "", ts: None }).collect())
        }
        fn at_start(&self) -> bool {
            self.start && self.chunks.is_empty()
        }
        fn resume(&self) -> String {
            "7.0".into()
        }
    }

    #[test]
    fn a_tool_group_cut_by_the_read_budget_is_not_given_in_part() {
        // The budget ran out inside a group of tool lines: its first lines were not read.
        let mut cut = Fake { chunks: vec![vec![("t", 10), ("t", 11), ("a", 12), ("t", 13)]], start: false };
        let page = collect("k", 80, &mut cut);
        assert_eq!(page.messages.iter().map(|m| m.id.as_str()).collect::<Vec<_>>(), ["k:12.0", "k:13.0"]);
        assert!(page.more);
        assert_eq!(page.cursor.as_deref(), Some("k:12.0"));
        // The same lines with the start of the conversation read: the group is whole.
        let mut whole = Fake { chunks: vec![vec![("t", 10), ("t", 11), ("a", 12), ("t", 13)]], start: true };
        let page = collect("k", 80, &mut whole);
        assert_eq!(page.messages[0], Message { role: "t", text: "t10\nt11".into(), id: "k:10.0".into(), kind: "", ts: None });
        assert!(!page.more);
        // Enough messages read: nothing older is asked for, and the cut is on a whole message.
        let mut enough = Fake { chunks: vec![vec![("u", 1)], vec![("t", 2), ("a", 3), ("t", 4), ("t", 5), ("u", 6)]], start: true };
        let page = collect("k", 3, &mut enough);
        assert_eq!(page.messages.iter().map(|m| m.id.as_str()).collect::<Vec<_>>(), ["k:3.0", "k:4.0", "k:6.0"]);
        assert!(page.more);
        assert_eq!(enough.chunks.len(), 1, "the older chunk was never read");
        // Nothing but noise in a spent budget: an empty page that still moves the cursor.
        let mut noise = Fake { chunks: vec![vec![]], start: false };
        let page = collect("k", 80, &mut noise);
        assert_eq!(page, Page { messages: vec![], more: true, cursor: Some("k:7.0".into()) });
    }

    #[test]
    fn a_cleared_or_handed_off_session_goes_on_in_the_transcript_before_it() {
        let home = scratch("chain");
        let project = home.join(".claude/projects/-p");
        let notes = home.join(".claude/hooks/session-handoffs");
        std::fs::create_dir_all(&project).unwrap();
        std::fs::create_dir_all(&notes).unwrap();
        // first → (handoff) → second → (/clear) → third, the live one.
        let first = project.join("first.jsonl");
        std::fs::write(&first, conversation(0, 4)).unwrap();
        let note = notes.join("term-r1-p3-1700000000000-aabbccdd.md");
        std::fs::write(&note, "# handoff").unwrap();
        std::fs::write(
            note.with_extension("meta.json"),
            serde_json::json!({"version":1,"harness":"claude","session":"term-r1","pane":"%3","transcriptPath":first}).to_string(),
        )
        .unwrap();
        let second = project.join("second.jsonl");
        let opened = format!("Lee el handoff en {} y continúa la tarea desde ahí (sesión limpia 0k).", note.display());
        std::fs::write(
            &second,
            serde_json::json!({"type":"user","message":{"content":opened}}).to_string() + "\n" + &conversation(4, 2),
        )
        .unwrap();
        let third = project.join("third.jsonl");
        std::fs::write(
            &third,
            "{\"type\":\"mode\"}\n{\"type\":\"derived-from\",\"v\":1,\"sessionId\":\"third\",\"sessions\":[{\"type\":\"claude_code_session\",\"id\":\"second\",\"via\":\"clear\"},{\"type\":\"claude_code_session\",\"id\":\"third\",\"via\":\"compact\"}]}\n".to_owned()
                + &conversation(6, 2),
        )
        .unwrap();
        let (first, second, third) = (first.to_str().unwrap(), second.to_str().unwrap(), third.to_str().unwrap());
        assert_eq!(super::previous(&home, third).as_deref(), Some(second));
        assert_eq!(super::previous(&home, second).as_deref(), Some(first));
        assert_eq!(super::previous(&home, first), None);

        // The whole live file fits the window, and there is more: the files before it.
        let window = file_window(&home, third, 80);
        assert_eq!(window.messages, whole(third));
        assert!(window.more);
        let joined = all_pages(&home, third, 5);
        let expected: Vec<Message> = [first, second, third].iter().flat_map(|p| whole(p)).collect();
        assert_eq!(joined, expected);
        // A cursor of an earlier file is found from the live one; a page never mixes files.
        let page = file_before(&home, third, &whole(second)[2].id, 80).unwrap();
        assert_eq!(page.messages[..], whole(second)[..2]);
        assert!(page.more, "the first transcript is still above");

        // The same words later in a session, or a note outside the handoff folder, link nothing.
        let typed = project.join("typed.jsonl");
        std::fs::write(
            &typed,
            conversation(0, 1) + &serde_json::json!({"type":"user","message":{"content":opened}}).to_string() + "\n",
        )
        .unwrap();
        assert_eq!(super::previous(&home, typed.to_str().unwrap()), None);
        let stray = home.join("x.md");
        std::fs::write(stray.with_extension("meta.json"), serde_json::json!({"harness":"claude","transcriptPath":first}).to_string()).unwrap();
        let forged = project.join("forged.jsonl");
        std::fs::write(
            &forged,
            serde_json::json!({"type":"user","message":{"content":format!("Lee el handoff en {} y continúa", stray.display())}}).to_string() + "\n",
        )
        .unwrap();
        assert_eq!(super::previous(&home, forged.to_str().unwrap()), None);
        assert!(!file_window(&home, forged.to_str().unwrap(), 80).more);
        std::fs::remove_dir_all(&home).unwrap();
    }
    #[test]
    fn media_mime_supports_images_audio_video_and_pdf() {
        assert_eq!(media_mime(Path::new("/tmp/a.mp3")), Some(("audio/mpeg", true)));
        assert_eq!(media_mime(Path::new("/tmp/a.WAV")), Some(("audio/wav", true)));
        assert_eq!(media_mime(Path::new("/tmp/a.m4a")), Some(("audio/mp4", true)));
        assert_eq!(media_mime(Path::new("/tmp/a.ogg")), Some(("audio/ogg", true)));
        assert_eq!(media_mime(Path::new("/tmp/a.opus")), Some(("audio/opus", true)));
        assert_eq!(media_mime(Path::new("/tmp/a.mp4")), Some(("video/mp4", true)));
        assert_eq!(media_mime(Path::new("/tmp/a.webm")), Some(("video/webm", true)));
        assert_eq!(media_mime(Path::new("/tmp/a.mov")), Some(("video/quicktime", true)));
        assert_eq!(media_mime(Path::new("/tmp/a.png")), Some(("image/png", false)));
        assert_eq!(media_mime(Path::new("/tmp/a.pdf")), Some(("application/pdf", false)));
        assert_eq!(media_mime(Path::new("/tmp/a.rs")), None);
    }

    #[test]
    fn parse_byte_range_covers_rfc_cases() {
        assert_eq!(parse_byte_range("bytes=0-9", 100), ByteRange::Satisfiable { start: 0, end: 9 });
        assert_eq!(parse_byte_range("bytes=50-", 100), ByteRange::Satisfiable { start: 50, end: 99 });
        assert_eq!(parse_byte_range("bytes=50-500", 100), ByteRange::Satisfiable { start: 50, end: 99 });
        assert_eq!(parse_byte_range("bytes=-10", 100), ByteRange::Satisfiable { start: 90, end: 99 });
        assert_eq!(parse_byte_range("bytes=-500", 100), ByteRange::Satisfiable { start: 0, end: 99 });
        assert_eq!(parse_byte_range("bytes=100-", 100), ByteRange::Unsatisfiable);
        assert_eq!(parse_byte_range("bytes=20-10", 100), ByteRange::Unsatisfiable);
        assert_eq!(parse_byte_range("bytes=-0", 100), ByteRange::Unsatisfiable);
        assert_eq!(parse_byte_range("bytes=0-0", 0), ByteRange::Unsatisfiable);
        assert_eq!(parse_byte_range("bytes=0-5, 10-15", 100), ByteRange::None);
        assert_eq!(parse_byte_range("items=0-5", 100), ByteRange::None);
    }

    #[tokio::test]
    async fn media_answer_serves_206_range_and_head_and_svg_sandbox() {
        let dir = std::env::temp_dir().join(format!("cc-media-test-{}", std::process::id()));
        let _ = std::fs::create_dir_all(&dir);
        let mp4 = dir.join("clip.mp4");
        std::fs::write(&mp4, b"0123456789abcdef").unwrap();
        let svg = dir.join("icon.svg");
        std::fs::write(&svg, b"<svg/>").unwrap();

        let mk_req = |method: http::Method, path: &Path, range: Option<&str>| {
            let mut headers = Vec::new();
            if let Some(r) = range {
                headers.push(("range".to_owned(), r.to_owned()));
            }
            Request {
                method,
                target: format!("/chat/media?path={}", path.display()),
                peer: std::net::SocketAddr::from(([127, 0, 0, 1], 0)),
                headers,
                data: None,
                body: bytes::Bytes::new(),
                internal_producer: false,
            }
        };

        // 206 Partial Content
        let r206 = media_answer(&mk_req(http::Method::GET, &mp4, Some("bytes=4-9"))).await.ok().unwrap();
        assert_eq!(r206.status, StatusCode::PARTIAL_CONTENT);
        assert_eq!(r206.headers.get(http::header::CONTENT_TYPE).unwrap(), "video/mp4");
        assert_eq!(r206.headers.get(http::header::ACCEPT_RANGES).unwrap(), "bytes");
        assert_eq!(r206.headers.get(http::header::CONTENT_RANGE).unwrap(), "bytes 4-9/16");
        match r206.body {
            crate::ReplyBody::Bytes(b) => assert_eq!(&b[..], b"456789"),
            _ => panic!("expected bytes for small range"),
        }

        // 416 Range Not Satisfiable
        let r416 = media_answer(&mk_req(http::Method::GET, &mp4, Some("bytes=99-"))).await.ok().unwrap();
        assert_eq!(r416.status, StatusCode::RANGE_NOT_SATISFIABLE);
        assert_eq!(r416.headers.get(http::header::CONTENT_RANGE).unwrap(), "bytes */16");

        // HEAD
        let rhead = media_answer(&mk_req(http::Method::HEAD, &mp4, None)).await.ok().unwrap();
        assert_eq!(rhead.status, StatusCode::OK);
        assert_eq!(rhead.headers.get(http::header::ACCEPT_RANGES).unwrap(), "bytes");

        // SVG gets sandbox CSP
        let rsvg = media_answer(&mk_req(http::Method::GET, &svg, None)).await.ok().unwrap();
        assert_eq!(rsvg.status, StatusCode::OK);
        assert_eq!(rsvg.headers.get(http::header::CONTENT_SECURITY_POLICY).unwrap(), "sandbox");

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn queued_human_attachment_is_included_in_order_and_task_notifications_ignored() {
        let rows = [
            r#"{"type":"user","timestamp":"2026-12-30T19:22:40Z","message":{"content":"haz los cambios"}}"#,
            r#"{"type":"assistant","timestamp":"2026-12-30T19:22:42Z","message":{"content":[{"type":"text","text":"Voy a editarlo."}]}}"#,
            r#"{"type":"attachment","timestamp":"2026-12-30T19:22:45Z","attachment":{"type":"queued_command","prompt":"<task-notification>done</task-notification>","commandMode":"task-notification","origin":{"kind":"task-notification"}}}"#,
            r#"{"type":"attachment","timestamp":"2026-12-30T19:22:48Z","attachment":{"type":"queued_command","prompt":"<agent-message>subagent report</agent-message>","commandMode":"prompt","origin":{"kind":"peer"}}}"#,
            r#"{"type":"attachment","timestamp":"2026-12-30T19:22:50Z","attachment":{"type":"queued_command","prompt":"sin limite de lugares GOO","commandMode":"prompt","origin":{"kind":"human"},"humanTurn":true}}"#,
            r#"{"type":"assistant","timestamp":"2026-12-30T19:22:58Z","message":{"content":[{"type":"text","text":"Entendido: sin límite de lugares."}]}}"#,
            r#"{"type":"user","timestamp":"2026-12-30T19:23:05Z","message":{"content":[{"type":"text","text":"Primera parte"},{"type":"text","text":"Segunda parte"}]}}"#,
        ]
        .join("\n");
        let parsed = parse(&rows);
        assert_eq!(
            parsed,
            vec![
                ("u", "haz los cambios".into()),
                ("a", "Voy a editarlo.".into()),
                ("u", "sin limite de lugares GOO".into()),
                ("a", "Entendido: sin límite de lugares.".into()),
                ("u", "Primera parte\n\nSegunda parte".into()),
            ]
        );
    }

    #[test]
    fn noise_keeps_html_and_codex_filters_environment_context_per_part() {
        assert!(!super::noise("<div>hola</div>"));
        assert!(!super::noise("<Button onClick={fn} />"));
        assert!(super::noise("<system-reminder>x</system-reminder>"));
        assert!(super::noise("<environment_context>cwd=/tmp</environment_context>"));
        let rows = [
            r#"{"type":"response_item","payload":{"type":"message","role":"user","content":[{"text":"<environment_context>cwd=/repo</environment_context>"},{"text":"arregla el bug"}]}}"#,
            r#"{"type":"response_item","payload":{"type":"message","role":"user","content":[{"text":"<div>mira este tag</div>"}]}}"#,
            r#"{"type":"response_item","payload":{"type":"message","role":"assistant","content":[{"text":"Listo."}]}}"#,
        ]
        .join("\n");
        assert_eq!(
            parse(&rows),
            vec![
                ("u", "arregla el bug".into()),
                ("u", "<div>mira este tag</div>".into()),
                ("a", "Listo.".into()),
            ]
        );
    }

    #[test]
    fn jsonl_timestamps_propagate_to_message_json() {
        let rows = [
            r#"{"type":"user","timestamp":"2026-12-30T05:49:17.879Z","message":{"content":"hola"}}"#,
            r#"{"type":"assistant","timestamp":"2026-12-30T05:49:25.000Z","message":{"content":[{"type":"text","text":"listo"}]}}"#,
        ]
        .join("\n");
        let msgs = group("k", super::file_lines(rows.as_bytes(), 0, None).into_iter());
        assert_eq!(msgs.len(), 2);
        assert_eq!(msgs[0].ts, Some(1798609757879));
        assert_eq!(msgs[1].ts, Some(1798609765000));
        assert_eq!(msgs[0].to_json(false)["ts"], serde_json::json!(1798609757879i64));
        assert_eq!(msgs[1].to_json(true)["ts"], serde_json::json!(1798609765000i64));
    }

    #[test]
    fn search_matches_accents_and_extracts_centered_snippet() {
        assert_eq!(super::fold_search("Cotización de Menú Ñandú"), "cotizacion de menu nandu");
        let terms = vec!["cotizacion".to_owned()];
        let snip = super::extract_snippet(
            "Las pruebas quedan en pausa hasta saber por qué falla la cotización en SAVA.",
            &terms,
        )
        .expect("snippet");
        assert!(snip.contains("cotización"));

        let dir = std::env::temp_dir().join(format!("comandos-chat-search-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let file = dir.join("conv.jsonl");
        let rows = [
            r#"{"type":"user","timestamp":"2026-12-30T05:00:00Z","message":{"content":"revisa SAVA por favor"}}"#,
            r#"{"type":"assistant","timestamp":"2026-12-30T05:01:00Z","message":{"content":[{"type":"text","text":"Falla la cotización al generar la orden."}]}}"#,
            r#"{"type":"user","timestamp":"2026-12-30T05:02:00Z","message":{"content":"ok gracias"}}"#,
        ]
        .join("\n");
        std::fs::write(&file, rows).unwrap();

        // Single-word accent-insensitive match finds the assistant reply with ts.
        let hit = super::search_jsonl_file(file.to_str().unwrap(), &terms).expect("hit");
        assert_eq!(hit.0, "a");
        assert!(hit.1.contains("cotización"));
        assert_eq!(hit.2, 1);
        assert!(hit.3.is_some());

        // Multi-word across turns ("sava" in turn 1 + "cotizacion" in turn 2) also matches.
        let multi = vec!["sava".to_owned(), "cotizacion".to_owned()];
        let hit2 = super::search_jsonl_file(file.to_str().unwrap(), &multi).expect("cross-turn hit");
        assert!(hit2.1.contains("cotización") || hit2.1.contains("SAVA"));

        let _ = std::fs::remove_dir_all(&dir);
    }

    /// Read-only timing on a real transcript, nothing of its text printed:
    /// `COMANDOS_REAL_TRANSCRIPT=<file.jsonl> cargo test -- --ignored real_transcript_pages --nocapture`.
    #[test]
    #[ignore]
    fn real_transcript_pages() {
        let Ok(path) = std::env::var("COMANDOS_REAL_TRANSCRIPT") else { return };
        let home = PathBuf::from(std::env::var("HOME").unwrap_or_default());
        let size = std::fs::metadata(&path).map(|m| m.len()).unwrap_or(0);
        let at = std::time::Instant::now();
        let window = file_window(&home, &path, 80);
        println!("{size} bytes · window: {} messages, more {}, {} ms", window.messages.len(), window.more, at.elapsed().as_millis());
        let (mut more, mut cursor, mut seen) = (window.more, window.cursor, window.messages.len());
        let mut ids: std::collections::HashSet<String> = window.messages.into_iter().map(|m| m.id).collect();
        for n in 1..=6 {
            if !more {
                break;
            }
            let at = std::time::Instant::now();
            let page = file_before(&home, &path, cursor.as_deref().unwrap(), 80).expect("its own cursor");
            println!("page {n}: {} messages, more {}, {} ms", page.messages.len(), page.more, at.elapsed().as_millis());
            seen += page.messages.len();
            (more, cursor) = (page.more, page.cursor);
            ids.extend(page.messages.into_iter().map(|m| m.id));
        }
        assert_eq!(ids.len(), seen, "no message twice");
    }

    #[test]
    fn allowed_local_path_blocks_system_and_credential_paths() {
        assert!(!super::is_allowed_local_path(Path::new("/etc/passwd")));
        assert!(!super::is_allowed_local_path(Path::new("/proc/self/environ")));
        if let Some(home) = std::env::var_os("HOME").map(PathBuf::from)
            && let Ok(canon_home) = std::fs::canonicalize(&home)
        {
            assert!(!super::is_allowed_local_path(&canon_home.join(".ssh/id_ed25519")));
            assert!(!super::is_allowed_local_path(&canon_home.join(".claude/hooks/dash-token")));
            assert!(!super::is_allowed_local_path(&canon_home.join(".claude/hooks/dash-tokens.json")));
            assert!(super::is_allowed_local_path(&canon_home.join("codebase/demo.png")));
        }
        if let Ok(canon_tmp) = std::fs::canonicalize(std::env::temp_dir()) {
            assert!(super::is_allowed_local_path(&canon_tmp.join("comandos-test.png")));
        }
    }
}
