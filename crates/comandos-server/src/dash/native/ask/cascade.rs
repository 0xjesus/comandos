//! What the chat shows when an agent waits, however its menu could be read.
//!
//! [`detect`] is the one place that decides it, in four steps that stop at the
//! first that sees something:
//! 1. the menu on the visible screen ([`super::parse`]);
//! 2. the same reader over the screen and tmux's history above it, when the menu is
//!    taller than the pane and its first rows scrolled off ([`super::read`]);
//! 3. Claude Code's own record of the question it asked and nobody answered yet
//!    (`AskUserQuestion`, `ExitPlanMode`), from the transcript ([`Pending`]);
//! 4. the screen as it is, when the looser reader of the session feed says the pane
//!    waits and nothing above understood it: the clients draw it with a key row.
//!
//! Steps 3 and 4 are why a question is never silent; every time they are needed the
//! screen is kept ([`record_miss`]) so the reader can be taught that menu.
//!
//! Design rationale: see `docs/REFERENCES.md` §9 (graceful-degradation cascade +
//! deduplicated miss corpus capture, original to ComandOS).
use super::{Kind, Level, Menu, Reading, Row, hint_line, marks, option_line, read, to_json};
use crate::dash::native::Native;
use serde_json::Value;
use std::{
    collections::VecDeque,
    io::{Read, Seek, SeekFrom, Write},
    os::unix::fs::{DirBuilderExt, OpenOptionsExt},
    path::{Path, PathBuf},
    sync::Mutex,
    time::{Duration, Instant},
};

/// Panes whose last reading is remembered.
const MEMORY: usize = 64;
/// A menu seen this long ago may still be there when one capture misses it.
const FLICKER_WINDOW: Duration = Duration::from_secs(10);
/// Wait before the second look at a screen caught between two frames.
const FLICKER_PAUSE: Duration = Duration::from_millis(80);
/// All the captures of one [`detect`] take this long at most.
const DETECT_DEADLINE: Duration = Duration::from_millis(2500);
/// How long a card drawn from the transcript can be answered after it was sent.
const TRANSCRIPT_WINDOW: Duration = Duration::from_secs(15);
/// The end of a transcript read to find an unanswered question.
const PENDING_TAIL: u64 = 256 * 1024;
/// Lines and bytes of the screen a `raw` card carries.
const RAW_LINES: usize = 24;
const RAW_BYTES: usize = 4096;
/// The whole question or plan a card carries at most.
const MAX_FULL: usize = 8000;

/// Screens kept of menus the reader missed: files, bytes each, one per pane per
/// [`MISS_EVERY`], and how many hashes are remembered not to keep one twice.
pub(super) const MISS_FILES: usize = 40;
pub(super) const MISS_BYTES: usize = 64 * 1024;
const MISS_EVERY: Duration = Duration::from_secs(60);
const MISS_HASHES: usize = 64;
/// Under the front's home.
const MISS_DIR: &str = ".local/state/comandos/ask-misses";

#[derive(Debug, Clone)]
struct Last {
    sig: String,
    at: Instant,
    /// The card was a menu read off the screen (steps 1 and 2).
    menu: bool,
    /// The options of a card drawn from the transcript that a digit answers, in
    /// order (their labels); empty otherwise.
    labels: Vec<String>,
}

#[derive(Default)]
struct Inner {
    /// Newest last.
    last: VecDeque<(String, Last)>,
    missed: VecDeque<(String, Instant)>,
    hashes: VecDeque<u64>,
}

/// What the cascade remembers between polls, per front (not a static: each test
/// has its own tmux and its own `%0`). All bounded.
#[derive(Default)]
pub struct AskState {
    inner: Mutex<Inner>,
}

impl AskState {
    fn inner(&self) -> std::sync::MutexGuard<'_, Inner> {
        self.inner.lock().unwrap_or_else(|p| p.into_inner())
    }

    /// The last poll of [`pane`] read a menu off its screen, not long ago.
    fn had_menu(&self, pane: &str) -> bool {
        self.inner().last.iter().any(|(p, l)| p == pane && l.menu && l.at.elapsed() < FLICKER_WINDOW)
    }

    fn remember(&self, pane: &str, last: Option<Last>) {
        let mut inner = self.inner();
        inner.last.retain(|(p, _)| p != pane);
        if let Some(last) = last {
            if inner.last.len() >= MEMORY {
                inner.last.pop_front();
            }
            inner.last.push_back((pane.to_owned(), last));
        }
    }

    /// The card with [`sig`] sent for [`pane`] came from the transcript and a digit
    /// answers its first rows: their labels. `/chat/answer` has no menu to compare.
    pub fn transcript_rows(&self, pane: &str, sig: &str) -> Option<Vec<String>> {
        self.inner()
            .last
            .iter()
            .find(|(p, l)| p == pane && l.sig == sig && !l.labels.is_empty() && l.at.elapsed() < TRANSCRIPT_WINDOW)
            .map(|(_, l)| l.labels.clone())
    }

    /// The last poll of [`pane`] gave a card no screen reader read (from the
    /// transcript, or the screen as it is). However long ago: nobody may have
    /// polled since, and what must not be pasted over is still there while its key
    /// line shows (the caller checks). Only answering by digit has a time limit.
    pub fn unread(&self, pane: &str) -> bool {
        self.inner().last.iter().any(|(p, l)| p == pane && !l.menu)
    }

    /// May this missed screen be kept? Once a minute per pane and never the same
    /// screen twice.
    fn admit_miss(&self, pane: &str, hash: u64) -> bool {
        let mut inner = self.inner();
        if inner.hashes.contains(&hash) {
            return false;
        }
        if inner.missed.iter().any(|(p, at)| p == pane && at.elapsed() < MISS_EVERY) {
            return false;
        }
        inner.missed.retain(|(p, _)| p != pane);
        if inner.missed.len() >= MEMORY {
            inner.missed.pop_front();
        }
        inner.missed.push_back((pane.to_owned(), Instant::now()));
        if inner.hashes.len() >= MISS_HASHES {
            inner.hashes.pop_front();
        }
        inner.hashes.push_back(hash);
        true
    }
}

/// One question of an `AskUserQuestion`.
#[derive(Debug, Clone, PartialEq)]
pub struct Question {
    pub text: String,
    pub header: String,
    pub multi: bool,
    /// (label, description).
    pub options: Vec<(String, String)>,
}

/// What Claude Code asked and nobody answered yet, as its transcript says it.
#[derive(Debug, Clone, PartialEq)]
pub enum Pending {
    Questions(Vec<Question>),
    /// `ExitPlanMode`: the plan waiting for approval.
    Plan(String),
}

fn text_of(value: &Value) -> String {
    value.as_str().unwrap_or("").trim().to_owned()
}

fn pending_of(name: &str, input: &Value) -> Option<Pending> {
    match name {
        "AskUserQuestion" => {
            let questions: Vec<Question> = input["questions"]
                .as_array()
                .into_iter()
                .flatten()
                .map(|q| Question {
                    text: text_of(&q["question"]),
                    header: text_of(&q["header"]),
                    multi: q["multiSelect"] == true,
                    options: q["options"]
                        .as_array()
                        .into_iter()
                        .flatten()
                        .map(|o| (text_of(&o["label"]), text_of(&o["description"])))
                        .filter(|(label, _)| !label.is_empty())
                        .collect(),
                })
                .filter(|q| !q.options.is_empty())
                .collect();
            (!questions.is_empty()).then_some(Pending::Questions(questions))
        }
        "ExitPlanMode" => Some(Pending::Plan(text_of(&input["plan"]))),
        _ => None,
    }
}

/// The question still open at the end of these transcript records (whole JSONL
/// rows; one that is not a record says nothing). A question closes with its
/// `tool_result` or with whatever the person wrote after it; other tool calls of
/// the same turn do not close it.
pub fn pending_in(records: &[u8]) -> Option<Pending> {
    // Most tails have neither tool: nothing to parse.
    let has = |word: &[u8]| records.windows(word.len()).any(|w| w == word);
    if !has(b"AskUserQuestion") && !has(b"ExitPlanMode") {
        return None;
    }
    let mut open: Option<(String, Pending)> = None;
    for row in records.split(|b| *b == b'\n') {
        if row.len() < 2 {
            continue;
        }
        let Ok(record) = serde_json::from_slice::<Value>(row) else {
            continue;
        };
        if record["isSidechain"] == true || record["isMeta"] == true {
            continue;
        }
        let content = &record["message"]["content"];
        match record["type"].as_str() {
            Some("assistant") => {
                for part in content.as_array().into_iter().flatten() {
                    if part["type"] == "tool_use"
                        && let Some(pending) = pending_of(part["name"].as_str().unwrap_or(""), &part["input"])
                    {
                        open = Some((text_of(&part["id"]), pending));
                    }
                }
            }
            Some("user") => {
                let Some((id, _)) = &open else { continue };
                let closes = match content {
                    Value::String(_) => true,
                    Value::Array(parts) => parts.iter().any(|p| match p["type"].as_str() {
                        Some("tool_result") => p["tool_use_id"].as_str() == Some(id.as_str()),
                        Some("text") => true,
                        _ => false,
                    }),
                    _ => false,
                };
                if closes {
                    open = None;
                }
            }
            _ => {}
        }
    }
    open.map(|(_, pending)| pending)
}

/// [`pending_in`] for the end of a transcript file (at most [`PENDING_TAIL`] of it:
/// an open question is among its last records).
pub fn pending_of_file(path: &str) -> Option<Pending> {
    let mut file = std::fs::File::open(path).ok()?;
    let len = file.metadata().ok()?.len();
    let from = len.saturating_sub(PENDING_TAIL);
    file.seek(SeekFrom::Start(from)).ok()?;
    let mut tail = Vec::new();
    file.take(PENDING_TAIL).read_to_end(&mut tail).ok()?;
    // Cut in the middle of a record: it starts after the first newline.
    let start = if from == 0 { 0 } else { tail.iter().position(|b| *b == b'\n').map_or(tail.len(), |i| i + 1) };
    pending_in(&tail[start..])
}

fn squash(text: &str) -> String {
    text.split_whitespace().collect::<Vec<_>>().join(" ")
}

fn clip(text: &str, max: usize) -> String {
    match text.char_indices().nth(max) {
        Some((i, _)) => format!("{}…", &text[..i]),
        None => text.to_owned(),
    }
}

impl Pending {
    /// Is it on this pane now? A transcript may end in a question nobody will
    /// answer (a session that died and was reopened): the card is drawn only while
    /// the screen shows a menu's key line and something of the question itself
    /// (one of its options), or the rows that approve a plan.
    fn on_screen(&self, visible: &str, deep: Option<&str>) -> bool {
        match self {
            Pending::Questions(questions) => {
                let text = squash(deep.unwrap_or(visible));
                marks(visible).keys
                    && (questions
                        .iter()
                        .flat_map(|q| &q.options)
                        .map(|(label, _)| squash(label))
                        .any(|label| {
                            let prefix: String = label.chars().take(24).collect();
                            prefix.chars().count() >= 3 && text.contains(prefix.trim_end())
                        })
                        || questions.iter().any(|q| {
                            let prefix: String = squash(&q.text).chars().take(24).collect();
                            prefix.chars().count() >= 8 && text.contains(prefix.trim_end())
                        }))
            }
            Pending::Plan(_) => {
                visible.lines().any(hint_line) && visible.lines().any(|l| option_line(l).is_some_and(|(cursor, _, _)| cursor))
            }
        }
    }

    /// The whole text of the question [`menu`] asks (the screen keeps its last line).
    fn full_for(&self, menu: &Menu) -> Option<String> {
        if menu.opened {
            return None;
        }
        match self {
            Pending::Questions(questions) => {
                let first = menu.rows.iter().find(|r| r.kind == Kind::Option).map(|r| squash(&r.label))?;
                let asked = squash(&menu.question);
                questions
                    .iter()
                    .find(|q| {
                        q.options.first().is_some_and(|(label, _)| squash(label) == first)
                            || (asked.chars().count() >= 8 && squash(&q.text).contains(&asked))
                    })
                    .map(|q| clip(&q.text, MAX_FULL))
            }
            Pending::Plan(plan) => (!plan.is_empty() && menu.tabs.is_empty() && !menu.multi()).then(|| clip(plan, MAX_FULL)),
        }
    }

    /// Returns the index of the question matching [menu] (or `Some(questions.len())`
    /// when on the final Submit/review tab).
    fn active_tab_for(&self, menu: &Menu, visible: &str) -> Option<usize> {
        let Pending::Questions(questions) = self else {
            return None;
        };
        if questions.len() <= 1 {
            return None;
        }
        if menu.rows.iter().any(|r| r.label.eq_ignore_ascii_case("submit answers")) {
            return Some(questions.len());
        }
        if let Some(first) = menu.rows.iter().find(|r| r.kind == Kind::Option).map(|r| squash(&r.label)) {
            if let Some(idx) = questions
                .iter()
                .position(|q| q.options.first().is_some_and(|(label, _)| squash(label) == first))
            {
                return Some(idx);
            }
        }
        let asked = squash(&menu.question);
        if asked.chars().count() >= 8
            && let Some(idx) = questions.iter().position(|q| squash(&q.text).contains(&asked))
        {
            return Some(idx);
        }
        Self::active_question_index(questions, visible)
    }

    /// Synthesizes `(label, done)` tabs from `Pending::Questions` when the screen
    /// reader recognized the menu rows but missed the terminal's tab bar format.
    fn fallback_tabs(&self, active_idx: usize) -> Vec<Value> {
        let Pending::Questions(questions) = self else {
            return Vec::new();
        };
        if questions.len() <= 1 {
            return Vec::new();
        }
        questions
            .iter()
            .enumerate()
            .map(|(i, q)| {
                let label = if q.header.is_empty() {
                    format!("{}/{}", i + 1, questions.len())
                } else {
                    q.header.clone()
                };
                serde_json::json!({"label": label, "done": i < active_idx})
            })
            .collect()
    }

    /// Detects which question of a multi-question `Pending` is currently active
    /// on screen (e.g. AGY's `Question 2/3:` header or matching question text).
    fn active_question_index(questions: &[Question], visible: &str) -> Option<usize> {
        if questions.len() <= 1 {
            return Some(0);
        }
        // Check explicit `Question K/N:` marker (AGY CLI).
        for line in visible.lines() {
            let trimmed = line.trim();
            if let Some(rest) = trimmed.strip_prefix("Question ")
                && let Some((left, right)) = rest.split_once('/')
                && let Ok(k) = left.trim().parse::<usize>()
                && let Some(total_str) = right.split(|c: char| !c.is_ascii_digit()).next()
                && let Ok(total) = total_str.parse::<usize>()
                && total == questions.len()
                && k >= 1
                && k <= questions.len()
            {
                return Some(k - 1);
            }
        }
        // Fallback: match the active question text directly.
        let flat = squash(visible);
        questions.iter().position(|q| {
            let prefix: String = squash(&q.text).chars().take(28).collect();
            prefix.chars().count() >= 10 && flat.contains(prefix.trim_end())
        })
    }

    /// The card of a question the screen reader could not read, and how many of its
    /// rows a digit answers (0: it is only shown).
    fn card(&self, visible: &str) -> (Value, Vec<String>) {
        match self {
            Pending::Questions(questions) => {
                let detected_idx = Self::active_question_index(questions, visible);
                let active_idx = detected_idx.unwrap_or(0);
                let active = &questions[active_idx];
                let mut rows: Vec<Row> = active
                    .options
                    .iter()
                    .enumerate()
                    .map(|(n, (label, description))| Row {
                        key: (n + 1).to_string(),
                        label: label.clone(),
                        desc: Some(description.clone()).filter(|d| !d.is_empty()).into_iter().collect(),
                        cursor: false,
                        checked: active.multi.then_some(false),
                        kind: Kind::Option,
                    })
                    .collect();
                rows.push(Row { key: (rows.len() + 1).to_string(), label: "Other".into(), desc: Vec::new(), cursor: false, checked: None, kind: Kind::Free });
                let several = questions.len() > 1;
                // When the active question in a multi-question menu is clearly
                // identified on screen (e.g. AGY `Question 1/2:`), its single-select
                // options are directly clickable via digit selection!
                let answerable = !active.multi && (!several || detected_idx.is_some());
                let labels: Vec<String> = if answerable { active.options.iter().take(9).map(|(label, _)| label.clone()).collect() } else { Vec::new() };
                let menu = Menu {
                    question: active.text.clone(),
                    detail: Vec::new(),
                    tabs: if several || !active.header.is_empty() {
                        questions
                            .iter()
                            .enumerate()
                            .map(|(i, q)| {
                                let label = if q.header.is_empty() {
                                    format!("{}/{}", i + 1, questions.len())
                                } else {
                                    q.header.clone()
                                };
                                (label, i < active_idx)
                            })
                            .collect()
                    } else {
                        Vec::new()
                    },
                    rows,
                    across: false,
                    opened: false,
                    panel: Vec::new(),
                    listed: false,
                };
                let mut card = to_json(&menu);
                let full = questions.iter().map(|q| q.text.as_str()).collect::<Vec<_>>().join("\n\n");
                card["answerable"] = Value::Bool(answerable);
                card["questionFull"] = Value::String(clip(&full, MAX_FULL));
                if several {
                    card["activeTab"] = Value::from(active_idx);
                }
                (card, labels)
            }
            Pending::Plan(plan) => {
                let question = "Plan listo: espera tu aprobación".to_owned();
                let panel = bounded(plan.lines().map(str::trim_end).filter(|l| !l.trim().is_empty()), RAW_LINES, RAW_BYTES, false);
                let menu = Menu { question, detail: Vec::new(), tabs: Vec::new(), rows: Vec::new(), across: false, opened: false, panel, listed: false };
                let mut card = to_json(&menu);
                card["answerable"] = Value::Bool(false);
                card["questionFull"] = Value::String(clip(plan, MAX_FULL));
                (card, Vec::new())
            }
        }
    }
}

/// At most [`lines`] lines and [`bytes`] bytes of them: the first ones, or the last
/// ones (in their order) with [`tail`].
fn bounded<'a>(all: impl Iterator<Item = &'a str>, lines: usize, bytes: usize, tail: bool) -> Vec<String> {
    let all: Vec<&str> = all.collect();
    let mut kept: Vec<String> = Vec::new();
    let mut size = 0usize;
    let mut take = |line: &str| -> bool {
        if kept.len() >= lines || size + line.len() + 1 > bytes {
            return false;
        }
        size += line.len() + 1;
        kept.push(line.to_owned());
        true
    };
    if tail {
        for line in all.iter().rev() {
            if !take(line) {
                break;
            }
        }
        kept.reverse();
    } else {
        for line in &all {
            if !take(line) {
                break;
            }
        }
    }
    kept
}

/// The screen as a card: its last lines with text, the common indent off.
fn raw_card(visible: &str) -> Value {
    let lines: Vec<&str> = visible.lines().map(str::trim_end).filter(|l| !l.trim().is_empty()).collect();
    let cut = lines.iter().map(|l| l.chars().take_while(|c| *c == ' ').count()).min().unwrap_or(0);
    let unindented: Vec<String> = lines.iter().map(|l| l.chars().skip(cut).collect()).collect();
    let panel = bounded(unindented.iter().map(String::as_str), RAW_LINES, RAW_BYTES, true);
    let menu = Menu {
        question: "La IA espera una respuesta".into(),
        detail: Vec::new(),
        tabs: Vec::new(),
        rows: Vec::new(),
        across: false,
        opened: false,
        panel,
        listed: false,
    };
    let mut card = to_json(&menu);
    card["answerable"] = Value::Bool(false);
    card["questionFull"] = Value::String(String::new());
    card
}

/// What one reading of a pane becomes.
pub(super) struct Outcome {
    /// The card; `None` when nothing waits.
    pub card: Option<Value>,
    /// Something waits and the screen reader did not read it (steps 3 and 4).
    pub miss: bool,
    last: Option<Last>,
}

/// Steps 1 to 4 over one [`Reading`]. Pure: what [`detect`] decides, without tmux.
pub(super) fn outcome(reading: &Reading, agent: &str, pending: Option<&Pending>) -> Outcome {
    let finish = |mut card: Value, source: &str, miss: bool, menu: bool, labels: Vec<String>| {
        card["source"] = Value::String(source.to_owned());
        card["engine"] = Value::String(agent.to_owned());
        let sig = card["sig"].as_str().unwrap_or("").to_owned();
        Outcome { card: Some(card), miss, last: Some(Last { sig, at: Instant::now(), menu, labels }) }
    };
    if let Some(menu) = &reading.menu {
        // When the screen reader only matched an empty `opened` panel (e.g. AGY's
        // scrolled `ask_question` with `↓ 2 more`), prefer a structured `pending`
        // question from the transcript so the user gets real clickable options
        // instead of the raw 19-key fallback calculator!
        if menu.opened && menu.rows.is_empty()
            && let Some(pending) = pending.filter(|p| p.on_screen(&reading.visible, reading.deep.as_deref()))
        {
            let (card, labels) = pending.card(&reading.visible);
            return finish(card, "transcript", false, false, labels);
        }
        let mut card = to_json(menu);
        card["answerable"] = Value::Bool(true);
        card["questionFull"] = Value::String(pending.and_then(|p| p.full_for(menu)).unwrap_or_default());
        let review_tab = menu.rows.iter().any(|r| r.label.eq_ignore_ascii_case("submit answers"));
        let active_tab = pending
            .and_then(|p| p.active_tab_for(menu, &reading.visible))
            .or_else(|| {
                if review_tab && !menu.tabs.is_empty() {
                    Some(menu.tabs.len())
                } else {
                    None
                }
            });
        if menu.tabs.is_empty()
            && let Some(p) = pending
            && let Some(idx) = active_tab
        {
            let fallback = p.fallback_tabs(idx);
            if !fallback.is_empty() {
                card["tabs"] = Value::Array(fallback);
            }
        }
        if let Some(idx) = active_tab {
            card["activeTab"] = Value::from(idx);
        }
        return finish(card, reading.level.name(), false, true, Vec::new());
    }
    if let Some(pending) = pending.filter(|p| p.on_screen(&reading.visible, reading.deep.as_deref())) {
        let (card, labels) = pending.card(&reading.visible);
        return finish(card, "transcript", true, false, labels);
    }
    // The pane waits and nobody read it: the looser reader of the session feed says
    // so («te pregunta»), or a numbered menu is open that no reader understood.
    if waits_unread(&reading.visible) {
        return finish(raw_card(&reading.visible), "raw", true, false, Vec::new());
    }
    Outcome { card: None, miss: false, last: None }
}

/// The screen shows a dialog OPEN that no reader read: numbered rows with a cursor
/// and a menu's key line; what the looser reader of the session feed takes for a
/// question, with a key line too; or a confirmation (it asks and says how to
/// answer). A numbered list with a cursor and no key line is not a question: it
/// is what a message of the person looks like once sent (`❯ 1. arregla X`).
pub fn waits_unread(visible: &str) -> bool {
    use crate::dash::native::feed::screen;
    let marks = marks(visible);
    marks.open() || screen::dialog(visible) || (marks.keys && screen::read(visible).ask.is_some())
}

fn fnv(text: &str) -> u64 {
    let mut h: u64 = 0xcbf2_9ce4_8422_2325;
    for b in text.bytes() {
        h ^= u64::from(b);
        h = h.wrapping_mul(0x0100_0000_01b3);
    }
    h
}

/// `ask` of `/chat/transcript` for [`pane`]: `None` when its screen could not be
/// read (the client keeps the card it had), `Some(Null)` when nothing waits there,
/// else the card with `source`, `answerable`, `questionFull` and `engine`.
pub async fn detect(native: &Native, pane: &str, agent: &str, pending: Option<&Pending>) -> Option<Value> {
    let tmux = &native.options().tmux;
    // Each capture may take as long as tmux's own limit, and up to four are chained
    // here: past [`DETECT_DEADLINE`] nothing is known (the client keeps its card).
    let looked = tokio::time::timeout(DETECT_DEADLINE, async {
        let mut reading = read(tmux, pane).await?;
        // A capture between two frames of a redraw shows half a menu: before the card
        // goes away, one more look.
        if reading.menu.is_none() && native.asks.had_menu(pane) {
            tokio::time::sleep(FLICKER_PAUSE).await;
            if let Some(again) = read(tmux, pane).await {
                reading = again;
            }
        }
        Some(reading)
    })
    .await;
    let reading = looked.ok()??;
    let found = outcome(&reading, agent, pending);
    if found.miss {
        let screen = reading.deep.as_deref().unwrap_or(&reading.visible);
        let hash = fnv(screen);
        if native.asks.admit_miss(pane, hash) {
            let dir = native.options().home.join(MISS_DIR);
            let stamp = (native.options().clock)();
            let (agent, screen, visible) = (agent.to_owned(), screen.to_owned(), reading.visible.clone());
            // Its own blocking task: the poll does not wait for the disk.
            drop(tokio::task::spawn_blocking(move || {
                let _ = record_miss(&dir, &agent, &visible, &screen, hash, stamp);
            }));
        }
    }
    native.asks.remember(pane, found.last);
    Some(found.card.unwrap_or(Value::Null))
}

/// Keeps [`screen`] (a menu the reader missed) in [`dir`] as
/// `<ms>-<agent>-<width>x<height>-<hash>.txt`, mode 0600 in a 0700 folder: at most
/// [`MISS_BYTES`] of it (its end, where the menu is), at most [`MISS_FILES`] files
/// (the oldest go), never the same screen twice. Each one is a fixture to teach
/// the reader with. `Ok(false)`: it was already there.
pub(super) fn record_miss(dir: &Path, agent: &str, visible: &str, screen: &str, hash: u64, stamp_ms: i64) -> std::io::Result<bool> {
    std::fs::DirBuilder::new().recursive(true).mode(0o700).create(dir)?;
    let mark = format!("-{hash:016x}.txt");
    let mut files: Vec<PathBuf> = std::fs::read_dir(dir)?
        .flatten()
        .map(|e| e.path())
        .filter(|p| p.extension().is_some_and(|x| x == "txt"))
        .collect();
    if files.iter().any(|p| p.file_name().and_then(|n| n.to_str()).is_some_and(|n| n.ends_with(&mark))) {
        return Ok(false);
    }
    let agent: String = agent.chars().filter(char::is_ascii_alphanumeric).take(16).collect();
    let agent = if agent.is_empty() { "terminal".to_owned() } else { agent };
    let width = visible.lines().map(|l| l.chars().count()).max().unwrap_or(0);
    let height = visible.lines().count();
    let from = screen.len().saturating_sub(MISS_BYTES);
    let from = (from..=screen.len()).find(|&i| screen.is_char_boundary(i)).unwrap_or(screen.len());
    let path = dir.join(format!("{:013}-{agent}-{width}x{height}{mark}", stamp_ms.max(0)));
    // Written whole or not at all: a full disk must not leave an empty file whose
    // name says «this screen is kept».
    let draft = dir.join(format!(".{hash:016x}.part"));
    let _ = std::fs::remove_file(&draft);
    let written = std::fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(&draft)
        .and_then(|mut file| file.write_all(&screen.as_bytes()[from..]).and_then(|()| file.sync_all()))
        .and_then(|()| std::fs::rename(&draft, &path));
    if let Err(error) = written {
        let _ = std::fs::remove_file(&draft);
        return Err(error);
    }
    files.push(path);
    // The name starts with the time, zero-padded: the oldest sort first.
    files.sort();
    let extra = files.len().saturating_sub(MISS_FILES);
    for old in files.into_iter().take(extra) {
        let _ = std::fs::remove_file(old);
    }
    Ok(true)
}

/// The `ask` a client would get from this screen alone (steps 1 and 4 as [`detect`]
/// does them, no transcript): for the tools that read a capture from a file.
pub fn card_of_screen(screen: &str, agent: &str) -> Value {
    let reading = Reading { menu: super::parse(screen), level: Level::Screen, visible: screen.to_owned(), deep: None };
    outcome(&reading, agent, None).card.unwrap_or(Value::Null)
}

#[cfg(test)]
mod tests {
    use super::*;
    use super::super::signature;
    use serde_json::json;

    fn reading(visible: &str, deep: Option<&str>) -> Reading {
        let menu = super::super::parse(visible).or_else(|| deep.and_then(super::super::parse));
        let level = if super::super::parse(visible).is_none() && menu.is_some() { Level::Scrollback } else { Level::Screen };
        Reading { menu, level, visible: visible.to_owned(), deep: deep.map(str::to_owned) }
    }

    fn ask_record(id: &str, questions: Value) -> String {
        json!({"type":"assistant","message":{"role":"assistant","content":[
            {"type":"tool_use","id":id,"name":"AskUserQuestion","input":{"questions":questions}}]}})
        .to_string()
    }

    fn one_question() -> Value {
        json!([{"question":"¿Qué base de datos usamos para el servicio nuevo, pensando en que debe aguantar picos?",
                "header":"Base","multiSelect":false,
                "options":[{"label":"Postgres","description":"La de siempre"},{"label":"SQLite","description":"Un archivo"}]}])
    }

    #[test]
    fn a_question_is_pending_until_its_result_or_a_new_prompt() {
        let ask = ask_record("toolu_1", one_question());
        let other_tool = r#"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"toolu_2","name":"Bash","input":{"command":"ls"}}]}}"#;
        let other_result = r#"{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"toolu_2","content":"a"}]}}"#;
        let result = r#"{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"toolu_1","content":"Your questions have been answered"}]}}"#;
        let prompt = r#"{"type":"user","message":{"content":"mejor otra cosa"}}"#;
        let side = r#"{"type":"user","isSidechain":true,"message":{"content":"hola"}}"#;
        let pending = pending_in(ask.as_bytes()).unwrap();
        let Pending::Questions(questions) = &pending else { panic!("{pending:?}") };
        assert_eq!(questions[0].header, "Base");
        assert_eq!(questions[0].options[1], ("SQLite".to_owned(), "Un archivo".to_owned()));
        // A parallel tool call of the same turn, its result, a subagent and other
        // record kinds do not close it; a cut row says nothing.
        let still = format!("{ask}\n{other_tool}\n{other_result}\n{side}\n{{\"type\":\"attachment\"}}\n{{\"type\":\"user\",\"mess");
        assert!(pending_in(still.as_bytes()).is_some());
        assert!(pending_in(format!("{ask}\n{result}\n").as_bytes()).is_none());
        assert!(pending_in(format!("{ask}\n{prompt}\n").as_bytes()).is_none());
        // Options without a label are not options; a question without options is none.
        let empty = ask_record("t", json!([{"question":"¿?","options":[{"label":""}]}]));
        assert!(pending_in(empty.as_bytes()).is_none());
        let plan = r#"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"p1","name":"ExitPlanMode","input":{"plan":"1. Leer\n2. Escribir"}}]}}"#;
        assert_eq!(pending_in(plan.as_bytes()), Some(Pending::Plan("1. Leer\n2. Escribir".into())));
    }

    #[test]
    fn the_end_of_a_long_transcript_is_enough() {
        let dir = std::env::temp_dir().join(format!("cmd-ask-pending-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("t.jsonl");
        let filler = format!("{{\"type\":\"user\",\"message\":{{\"content\":\"{}\"}}}}\n", "x".repeat(4000));
        let mut text = filler.repeat(100);
        text.push_str(&ask_record("toolu_9", one_question()));
        text.push('\n');
        assert!(text.len() as u64 > PENDING_TAIL);
        std::fs::write(&path, &text).unwrap();
        assert!(pending_of_file(path.to_str().unwrap()).is_some());
        assert!(pending_of_file(dir.join("nadie.jsonl").to_str().unwrap()).is_none());
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// Claude Code 2.1.3xx, a question taller than a 12-row pane: rows 1 and 2
    /// scrolled into the history.
    const TALL_TOP: &str = "\
 Ask · Base

 ¿Qué base de datos usamos para el servicio nuevo, pensando en que debe aguantar picos?

 ❯ 1. Postgres
      La de siempre
";
    const TALL_SCREEN: &str = "\
   2. SQLite
      Un archivo
   3. Type something else

 Enter to select · ↑/↓ to navigate · Esc to cancel
";

    #[test]
    fn a_menu_cut_at_the_top_is_read_with_the_history_and_keeps_its_signature() {
        assert!(super::super::parse(TALL_SCREEN).is_none(), "the screen alone starts at row 2");
        assert!(marks(TALL_SCREEN).cut_above());
        let deep = format!("{TALL_TOP}{TALL_SCREEN}");
        let pending = pending_in(ask_record("t", one_question()).as_bytes()).unwrap();
        let found = outcome(&reading(TALL_SCREEN, Some(&deep)), "claude", Some(&pending));
        let card = found.card.unwrap();
        assert_eq!(card["source"], "scrollback");
        assert_eq!(card["answerable"], true);
        assert_eq!(card["engine"], "claude");
        assert_eq!(card["options"].as_array().unwrap().len(), 3);
        assert_eq!(card["options"][0]["label"], "Postgres");
        assert!(card["questionFull"].as_str().unwrap().starts_with("¿Qué base de datos"));
        assert!(!found.miss);
        // The same text read by `/chat/answer` gives the same signature.
        assert_eq!(card["sig"], signature(&super::super::parse(&deep).unwrap()));
    }

    #[test]
    fn an_answered_menu_left_in_the_history_does_not_come_back() {
        let old = format!("{TALL_TOP}{TALL_SCREEN}\n● User answered Claude's questions:\n  ⎿  Postgres\n\n● Sigo con eso.\n● Listo.\n\n❯ \n");
        assert!(super::super::parse(&old).is_none());
        let pending = pending_in(ask_record("t", one_question()).as_bytes());
        // Its key line is in the history, not among the last lines of the screen.
        let visible = "● Sigo con eso.\n● Listo.\n\n❯ \n";
        let found = outcome(&reading(visible, Some(&old)), "claude", pending.as_ref());
        assert!(found.card.is_none());
        assert!(!found.miss);
    }

    #[test]
    fn rows_doubled_by_a_redraw_fall_to_the_transcript() {
        // 1,2,1,2,3: not in order, the screen reader gives up.
        let doubled = format!(" ❯ 1. Postgres\n      La de siempre\n   2. SQLite\n ❯ 1. Postgres\n      La de siempre\n{TALL_SCREEN}");
        assert!(super::super::parse(&doubled).is_none());
        let pending = pending_in(ask_record("t", one_question()).as_bytes()).unwrap();
        let found = outcome(&reading(TALL_SCREEN, Some(&doubled)), "claude", Some(&pending));
        let card = found.card.unwrap();
        assert_eq!(card["source"], "transcript");
        assert_eq!(card["answerable"], true);
        assert!(found.miss, "the screen is kept as a fixture");
        let options = card["options"].as_array().unwrap();
        assert_eq!(options.len(), 3);
        assert_eq!(options[0]["key"], "1");
        assert_eq!(options[0]["desc"][0], "La de siempre");
        assert_eq!(options[2]["kind"], "free");
        assert_eq!(card["tabs"][0]["label"], "Base");
        assert_eq!(found.last.unwrap().labels, ["Postgres", "SQLite"]);
    }

    #[test]
    fn several_questions_or_a_multiple_choice_are_shown_but_not_answered_by_digit() {
        let two = json!([
            {"question":"¿Frutas?","header":"Frutas","multiSelect":true,"options":[{"label":"Manzana"},{"label":"Pera"}]},
            {"question":"¿Color?","header":"Color","multiSelect":false,"options":[{"label":"Rojo"},{"label":"Azul"}]}]);
        let pending = pending_in(ask_record("t", two).as_bytes()).unwrap();
        let screen = "   2. Pera\n   3. Type something else\n\n Enter to select · ↑/↓ to navigate · Esc to cancel\n";
        let found = outcome(&reading(screen, None), "claude", Some(&pending));
        let card = found.card.unwrap();
        assert_eq!(card["source"], "transcript");
        assert_eq!(card["answerable"], false);
        assert_eq!(card["multi"], true);
        assert_eq!(card["tabs"].as_array().unwrap().len(), 2);
        assert_eq!(card["questionFull"], "¿Frutas?\n\n¿Color?");
        assert!(found.last.unwrap().labels.is_empty());
    }

    #[test]
    fn a_question_of_a_session_that_died_is_not_drawn() {
        let pending = pending_in(ask_record("t", one_question()).as_bytes()).unwrap();
        // The reopened session shows its prompt: no key line, none of the options.
        let found = outcome(&reading("● AskUserQuestion\n\n❯ \n  ? for shortcuts\n", None), "claude", Some(&pending));
        assert!(found.card.is_none());
        // Working (`esc to interrupt` is a key line) but none of its options on screen.
        let found = outcome(&reading("● Bash(ls)\n\n✻ Pensando… (esc to interrupt)\n", None), "claude", Some(&pending));
        assert!(found.card.is_none());
    }

    #[test]
    fn a_plan_waiting_is_shown_whole() {
        let pending = Pending::Plan("# Plan\n\n1. Leer\n2. Escribir".into());
        // A layout the reader does not know (rows from 2): the plan from the transcript.
        let screen = " ❯ 2. Yes, and manually approve edits\n   3. No, keep planning\n\n ctrl+g to edit in editor\n";
        let found = outcome(&reading(screen, None), "claude", Some(&pending));
        let card = found.card.unwrap();
        assert_eq!(card["source"], "transcript");
        assert_eq!(card["answerable"], false);
        assert_eq!(card["options"].as_array().unwrap().len(), 0);
        assert_eq!(card["panel"], json!(["# Plan", "1. Leer", "2. Escribir"]));
        assert_eq!(card["questionFull"], "# Plan\n\n1. Leer\n2. Escribir");
        // Read by the screen reader, the plan enriches the card.
        let known = "Would you like to proceed?\n\n ❯ 1. Yes\n   2. No, keep planning\n";
        let card = outcome(&reading(known, None), "claude", Some(&pending)).card.unwrap();
        assert_eq!(card["source"], "screen");
        assert_eq!(card["questionFull"], "# Plan\n\n1. Leer\n2. Escribir");
    }

    #[test]
    fn a_waiting_screen_nobody_reads_is_a_bounded_raw_card() {
        // A boxed menu whose rows start at 3 (its top scrolled inside the box): rows,
        // a cursor and its key line, and no reader understands it.
        let mut screen = String::new();
        for n in 0..40 {
            screen.push_str(&format!("    línea de contexto {n} {}\n", "x".repeat(200)));
        }
        screen.push_str("    │ Do you want to proceed?   │\n    │ ❯ 3. Yes                  │\n    │   4. No                   │\n    ╰───────────────────────────╯\n      Esc to cancel\n");
        assert!(super::super::parse(&screen).is_none());
        let found = outcome(&reading(&screen, None), "agy", None);
        let card = found.card.unwrap();
        assert_eq!(card["source"], "raw");
        assert_eq!(card["answerable"], false);
        assert_eq!(card["engine"], "agy");
        assert_eq!(card["question"], "La IA espera una respuesta");
        assert_eq!(card["options"].as_array().unwrap().len(), 0);
        assert_eq!(card["sig"].as_str().unwrap().len(), 16);
        let panel: Vec<&str> = card["panel"].as_array().unwrap().iter().filter_map(Value::as_str).collect();
        assert!(!panel.is_empty() && panel.len() <= RAW_LINES);
        assert!(panel.iter().map(|l| l.len() + 1).sum::<usize>() <= RAW_BYTES);
        assert_eq!(panel.last(), Some(&"  Esc to cancel"), "its end, the common indent off");
        assert!(panel.contains(&"│ ❯ 3. Yes                  │"));
        assert!(found.miss);
        assert!(found.last.unwrap().labels.is_empty());
        // A confirmation without rows: the reader of the session feed says it waits.
        let dialog = outcome(&reading("● Bash(rm -rf x)\n\n  Allow this command? (y)\n", None), "codex", None);
        assert_eq!(dialog.card.unwrap()["source"], "raw");
        // Plain output, a numbered list in it, a list quoted with `>`: nothing waits.
        for quiet in ["● Listo.\n\n  1. uno\n  2. dos\n\n❯ \n", "● Mira:\n> 3. tres\n> 4. cuatro\n\n● Sigo.\n● Más.\n● Fin.\n"] {
            let found = outcome(&reading(quiet, None), "claude", None);
            assert!(found.card.is_none() && !found.miss, "{quiet}");
        }
        assert_eq!(card_of_screen("● Listo.\n", "claude"), Value::Null);
    }

    #[test]
    fn a_sent_message_that_looks_like_a_list_is_not_a_question() {
        use crate::dash::native::feed::screen;
        // What Claude Code shows of a two-line message once sent, with the agent idle.
        for echo in [
            "● Listo.\n\n❯ 1. arregla X\n  2. prueba Y\n",
            "❯ 1. arregla X\n  2. prueba Y\n\n● Hecho, las dos.\n\n────────\n❯ \n────────\n  ? for shortcuts\n",
            "  texto\n\n❯ 1. arregla X\n  2. prueba Y\n  3. y despliega\n\n✻ Pensando… (3s · esc to interrupt)\n",
        ] {
            let lax = screen::read(echo).ask.is_some();
            let menu = super::super::parse(echo).is_some();
            eprintln!("lax={lax} menu={menu} for {echo:?}");
            assert!(!waits_unread(echo), "{echo}");
            if !menu {
                assert_eq!(card_of_screen(echo, "claude"), Value::Null, "{echo}");
            }
        }
        // Open dialogs no reader reads still wait: rows + cursor + key line, a
        // confirmation that asks and says how to answer, the feed's with a key line.
        assert!(waits_unread("│ ❯ 3. Sí │\n│   4. No │\n╰────╯\nEsc to cancel\n"));
        assert!(waits_unread("Allow this command?\n\n  (y) yes   (n) no\n"));
        assert!(!waits_unread("Pasos:\n1. Compilar\n2. Probar\n\nEsc to cancel\n"), "a key line alone is not a dialog");
    }

    #[test]
    fn missed_screens_are_private_bounded_and_never_twice() {
        let dir = std::env::temp_dir().join(format!("cmd-ask-misses-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let big = format!("{}\n ❯ 3. Sí\n", "ñ".repeat(MISS_BYTES));
        assert!(record_miss(&dir, "agy", " ❯ 3. Sí\n", &big, 7, 1000).unwrap());
        assert!(!record_miss(&dir, "agy", " ❯ 3. Sí\n", &big, 7, 2000).unwrap(), "the same screen");
        let first = std::fs::read_dir(&dir).unwrap().flatten().next().unwrap().path();
        let name = first.file_name().unwrap().to_str().unwrap().to_owned();
        assert_eq!(name, "0000000001000-agy-8x1-0000000000000007.txt");
        let kept = std::fs::read(&first).unwrap();
        assert!(kept.len() <= MISS_BYTES);
        assert!(String::from_utf8(kept).unwrap().ends_with(" ❯ 3. Sí\n"), "cut on a character, its end kept");
        use std::os::unix::fs::PermissionsExt;
        assert_eq!(std::fs::metadata(&first).unwrap().permissions().mode() & 0o777, 0o600);
        assert_eq!(std::fs::metadata(&dir).unwrap().permissions().mode() & 0o777, 0o700);
        for n in 0..(MISS_FILES as u64 + 5) {
            assert!(record_miss(&dir, "../x y", "a\n", "a\n", 100 + n, 3000 + n as i64).unwrap());
        }
        let mut names: Vec<String> = std::fs::read_dir(&dir).unwrap().flatten().map(|e| e.file_name().to_string_lossy().into_owned()).collect();
        names.sort();
        assert_eq!(names.len(), MISS_FILES);
        assert!(!names.contains(&name), "the oldest went");
        assert!(names[0].contains("-xy-1x1-"), "only letters and digits of the agent: {}", names[0]);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn the_memory_is_bounded_and_admits_a_miss_once_a_minute_per_pane() {
        let state = AskState::default();
        let last = |sig: &str, menu: bool, digits: usize| Some(Last { sig: sig.into(), at: Instant::now(), menu, labels: vec!["x".to_owned(); digits] });
        for n in 0..MEMORY + 10 {
            state.remember(&format!("%{n}"), last("s", true, 0));
        }
        assert_eq!(state.inner().last.len(), MEMORY);
        assert!(!state.had_menu("%0"), "the oldest went");
        assert!(state.had_menu("%70"));
        state.remember("%70", None);
        assert!(!state.had_menu("%70"));
        state.remember("%5", last("abc", false, 2));
        assert!(!state.had_menu("%5"), "a transcript card is not a menu on screen");
        assert_eq!(state.transcript_rows("%5", "abc").map(|l| l.len()), Some(2));
        assert!(state.unread("%5") && !state.unread("%6") && !state.unread("%0"));
        assert_eq!(state.transcript_rows("%5", "otra"), None);
        assert_eq!(state.transcript_rows("%6", "abc"), None);
        assert!(state.admit_miss("%1", 1));
        assert!(!state.admit_miss("%1", 2), "one a minute per pane");
        assert!(!state.admit_miss("%2", 1), "never the same screen");
        assert!(state.admit_miss("%2", 3));
        for n in 0..200u64 {
            state.admit_miss(&format!("%{}", n + 10), n + 10);
        }
        assert!(state.inner().missed.len() <= MEMORY && state.inner().hashes.len() <= MISS_HASHES);
    }

    #[test]
    fn agy_scrolled_ask_question_overrides_empty_opened_panel() {
        let pending = Pending::Questions(vec![
            super::Question {
                text: "¿Qué tono y enfoque principal quieres para la charla técnica del Meetup #21?".into(),
                header: String::new(),
                multi: false,
                options: vec![
                    ("(Recommended) Builder pragmático y directo: casos reales en producción".into(), String::new()),
                    ("Arquitectónico y profundo: tradeoffs de sistemas multi-agente".into(), String::new()),
                    ("Demo en vivo primero, teoría al final".into(), String::new()),
                ],
            },
            super::Question {
                text: "¿Cuánto tiempo durará tu intervención?".into(),
                header: String::new(),
                multi: false,
                options: vec![
                    ("(Recommended) 25 minutos + 10 de Q&A".into(), String::new()),
                    ("45 minutos estilo workshop".into(), String::new()),
                ],
            },
        ]);

        // AGY scrolled menu: only option 1 fits, options 2-3 hidden behind "↓ 2 more".
        let q1_screen = concat!(
            "  Ask User\n",
            "  Question 1/2: ¿Qué tono y enfoque principal quieres para la charla\n",
            "  técnica del Meetup #21?\n",
            "\n",
            "  > 1. (Recommended) Builder pragmático y directo: casos reales en\n",
            "       producción\n",
            "    ↓ 2 more\n",
            "\n",
            "  ↑/↓ Navigate · Enter Select · Esc Cancel\n",
        );
        let found1 = outcome(&reading(q1_screen, None), "agy", Some(&pending));
        let card1 = found1.card.expect("structured AGY Q1 card");
        assert_eq!(card1["source"], "transcript");
        assert_eq!(card1["answerable"], true);
        assert_eq!(card1["question"], "¿Qué tono y enfoque principal quieres para la charla técnica del Meetup #21?");
        assert_eq!(card1["options"].as_array().unwrap().len(), 4);
        assert_eq!(card1["options"][1]["label"], "Arquitectónico y profundo: tradeoffs de sistemas multi-agente");
        assert_eq!(card1["options"][3]["kind"], "free");
        let tabs1 = card1["tabs"].as_array().unwrap();
        assert_eq!(tabs1.len(), 2);
        assert_eq!(tabs1[0]["label"], "1/2");
        assert_eq!(tabs1[0]["done"], false);
        assert_eq!(tabs1[1]["label"], "2/2");
        assert_eq!(tabs1[1]["done"], false);
        assert_eq!(found1.last.unwrap().labels.len(), 3);

        // Moving to Question 2/2 switches active tab and marks Q1 done.
        let q2_screen = concat!(
            "  Ask User\n",
            "  Question 2/2: ¿Cuánto tiempo durará tu intervención?\n",
            "\n",
            "  > 1. (Recommended) 25 minutos + 10 de Q&A\n",
            "    ↓ 1 more\n",
            "\n",
            "  ↑/↓ Navigate · Enter Select · Esc Cancel\n",
        );
        let found2 = outcome(&reading(q2_screen, None), "agy", Some(&pending));
        let card2 = found2.card.expect("structured AGY Q2 card");
        assert_eq!(card2["source"], "transcript");
        assert_eq!(card2["answerable"], true);
        assert_eq!(card2["question"], "¿Cuánto tiempo durará tu intervención?");
        assert_eq!(card2["options"].as_array().unwrap().len(), 3);
        let tabs2 = card2["tabs"].as_array().unwrap();
        assert_eq!(tabs2[0]["done"], true);
        assert_eq!(tabs2[1]["done"], false);
    }
}
