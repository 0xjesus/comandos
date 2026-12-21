//! «Ficha viva» (design/ficha-viva-spec.md §2–3): the `/session-feed` model and its HTML.
//!
//! Pure and host-testable. The wasm glue (`comandos-web` `session_feed`) polls the route,
//! keeps the state and paints what these functions return: the K5 class of a top-bar tile,
//! the G4 rows of the «Sesiones» feed and the B4 preview card.
//!
//! K5: one accent (`--brand`), more intense = more urgent. `ask`/`limit` = te espera (solid),
//! `work` = ring, unread = dot, quiet = nothing. No traffic light.
use crate::escape::text as esc;
use serde_json::Value;

#[derive(Clone, Debug, Default, PartialEq)]
pub struct Opt {
    pub key: String,
    pub label: String,
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum State {
    Ask,
    Limit,
    Work,
    #[default]
    Idle,
}

impl State {
    pub fn parse(s: &str) -> Self {
        match s {
            "ask" => Self::Ask,
            "limit" => Self::Limit,
            "work" => Self::Work,
            _ => Self::Idle,
        }
    }
    /// Permission, question or failure: ComandOS is calling you.
    pub fn waiting(self) -> bool {
        matches!(self, Self::Ask | Self::Limit)
    }
}

#[derive(Clone, Debug, Default, PartialEq)]
pub struct Entry {
    pub session: String,
    pub label: String,
    pub state: State,
    pub unread: bool,
    pub ts: f64,
    pub seen: f64,
    pub pane: String,
    pub panes: u64,
    pub agent: String,
    pub model: String,
    pub prompt: String,
    pub reply: String,
    pub question: String,
    pub options: Vec<Opt>,
    /// When it started working (`workSince`), 0 when it does not work.
    pub work_since: f64,
    /// Each split's account (`paneList`), in tmux order.
    pub accounts: Vec<PaneAccount>,
    /// Live guard health for this session/pane (0 LLM tokens).
    pub guard_health: GuardHealth,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct GuardHealth {
    pub status: String,
    pub sleep_active: bool,
    pub tokens: u64,
    pub hub_active: bool,
    pub label: String,
}

impl Default for GuardHealth {
    fn default() -> Self {
        Self {
            status: "ok".into(),
            sleep_active: false,
            tokens: 0,
            hub_active: true,
            label: "OK".into(),
        }
    }
}

impl GuardHealth {
    pub fn parse(v: Option<&Value>) -> Self {
        let Some(m) = v.and_then(Value::as_object) else {
            return Self::default();
        };
        let raw_status = m.get("status").and_then(Value::as_str).unwrap_or("ok");
        let status = match raw_status {
            "warn" | "danger" => raw_status.to_owned(),
            _ => "ok".to_owned(),
        };
        let sleep_active = m
            .get("sleepActive")
            .and_then(Value::as_bool)
            .unwrap_or(false);
        let tokens = m.get("tokens").and_then(Value::as_u64).unwrap_or(0);
        let hub_active = m.get("hubActive").and_then(Value::as_bool).unwrap_or(true);
        let raw_label = m.get("label").and_then(Value::as_str).unwrap_or("");
        let label = if !raw_label.is_empty() {
            raw_label.to_owned()
        } else if sleep_active {
            "sleep".to_owned()
        } else if tokens >= 1_000 {
            let k = tokens / 1_000;
            if status == "ok" {
                format!("OK {k}k")
            } else {
                format!("{k}k")
            }
        } else {
            "OK".to_owned()
        };
        Self {
            status,
            sleep_active,
            tokens,
            hub_active,
            label,
        }
    }
}

/// A split's account: its pane, full alias and the short name the tabs show
/// (empty: its tool has a single account).
#[derive(Clone, Debug, Default, PartialEq)]
pub struct PaneAccount {
    pub pane: String,
    pub alias: String,
    pub label: String,
}

impl Entry {
    /// The account a tab shows after its model and its tooltip: the split `pane`'s
    /// when given and known, else every split's, each short name once
    /// («signara · main»). Empty when none names one.
    pub fn tab_account(&self, pane: Option<&str>, english: bool) -> (String, String) {
        let picked: Vec<&PaneAccount> = match pane.and_then(|p| self.accounts.iter().find(|a| a.pane == p)) {
            Some(one) => vec![one],
            None => self.accounts.iter().collect(),
        };
        let mut labels: Vec<&str> = Vec::new();
        let mut aliases: Vec<&str> = Vec::new();
        for a in picked {
            if a.label.is_empty() || labels.contains(&a.label.as_str()) {
                continue;
            }
            labels.push(&a.label);
            aliases.push(&a.alias);
        }
        if labels.is_empty() {
            return Default::default();
        }
        let word = match (aliases.len() > 1, english) {
            (false, false) => "Cuenta",
            (true, false) => "Cuentas",
            (false, true) => "Account",
            (true, true) => "Accounts",
        };
        (labels.join(" · "), format!("{word}: {}", aliases.join(", ")))
    }
}

#[derive(Clone, Debug, Default, PartialEq)]
pub struct ContextAlert {
    pub session: String,
    pub pane: String,
    pub project: String,
    pub harness: String,
    pub model: String,
    pub tokens: u64,
    pub threshold: u64,
    pub event_id: String,
    pub severity: String,
    pub prompt_seq: u64,
    pub ignored_count: u32,
    pub cost_multiplier: f64,
    pub ignore_cooldown_secs: u32,
    pub retriggers_next_prompt: bool,
}

impl ContextAlert {
    /// Unique alert key tracked by `eventId` so every new `promptSeq` re-opens the modal
    /// even if the previous prompt was ignored.
    pub fn key(&self) -> String {
        if !self.event_id.is_empty() {
            self.event_id.clone()
        } else {
            format!("{}|{}|p{}", self.session, self.pane, self.prompt_seq)
        }
    }

    pub fn is_critical(&self) -> bool {
        self.severity == "critical" || self.tokens >= 250_000 || self.ignored_count >= 2
    }

    pub fn is_high_or_critical(&self) -> bool {
        self.is_critical() || self.severity == "high" || self.tokens >= self.threshold
    }

    pub fn saturation_pct(&self) -> u32 {
        (((self.tokens as f64 / 250_000.0).clamp(0.0, 1.0)) * 100.0).round() as u32
    }

    pub fn effective_multiplier(&self) -> f64 {
        if self.cost_multiplier >= 1.0 {
            self.cost_multiplier
        } else {
            ((self.tokens as f64 / 100_000.0).max(1.0) * 10.0).round() / 10.0
        }
    }

    pub fn effective_cooldown_secs(&self) -> u32 {
        if self.ignore_cooldown_secs > 0 {
            self.ignore_cooldown_secs
        } else {
            3
        }
    }
}

#[derive(Clone, Debug, Default, PartialEq)]
pub struct Feed {
    pub now: f64,
    pub sessions: Vec<Entry>,
    pub context_alerts: Vec<ContextAlert>,
    pub context_warnings: Vec<ContextAlert>,
}

fn s(v: &Value, k: &str) -> String {
    v.get(k).and_then(Value::as_str).unwrap_or_default().into()
}
fn n(v: &Value, k: &str) -> f64 {
    v.get(k).and_then(Value::as_f64).unwrap_or(0.0)
}

/// Collapses runs of whitespace (newlines included) into one space.
pub fn one_line(text: &str) -> String {
    text.split_whitespace().collect::<Vec<_>>().join(" ")
}

/// The JSON of `GET /session-feed`. `None` when it is not the feed (an error page, a 404
/// body): the caller then shows nothing new.
pub fn parse(v: &Value) -> Option<Feed> {
    let list = v.get("sessions")?.as_array()?;
    let sessions = list
        .iter()
        .filter_map(|x| {
            let session = s(x, "session");
            if session.is_empty() {
                return None;
            }
            let ask = x.get("ask").filter(|a| a.is_object());
            let options = ask
                .and_then(|a| a.get("options"))
                .and_then(Value::as_array)
                .into_iter()
                .flatten()
                .filter_map(|o| {
                    let key = s(o, "key");
                    let digit = key.len() == 1 && key.bytes().all(|b| (b'1'..=b'9').contains(&b));
                    digit.then(|| Opt {
                        key,
                        label: one_line(&s(o, "label")),
                    })
                })
                .collect();
            let label = s(x, "label");
            Some(Entry {
                label: if label.trim().is_empty() {
                    session.clone()
                } else {
                    label
                },
                session,
                state: State::parse(&s(x, "state")),
                unread: x.get("unread").and_then(Value::as_bool).unwrap_or(false),
                ts: n(x, "ts"),
                seen: n(x, "seen"),
                pane: s(x, "pane"),
                panes: x.get("panes").and_then(Value::as_u64).unwrap_or(0),
                agent: s(x, "agent"),
                model: s(x, "model"),
                prompt: one_line(&s(x, "prompt")),
                reply: s(x, "reply").trim().into(),
                question: ask.map(|a| one_line(&s(a, "question"))).unwrap_or_default(),
                options,
                work_since: n(x, "workSince"),
                accounts: x
                    .get("paneList")
                    .and_then(Value::as_array)
                    .into_iter()
                    .flatten()
                    .map(|p| PaneAccount {
                        pane: s(p, "pane"),
                        alias: s(p, "account"),
                        label: s(p, "accountLabel"),
                    })
                    .collect(),
                guard_health: GuardHealth::parse(x.get("guardHealth")),
            })
        })
        .collect();
    let parse_ctx_list = |field: &str| -> Vec<ContextAlert> {
        v.get(field)
            .and_then(Value::as_array)
            .into_iter()
            .flatten()
            .filter_map(|a| {
                let session = s(a, "session");
                let pane = s(a, "pane");
                if session.is_empty() || pane.is_empty() {
                    return None;
                }
                let project = s(a, "project");
                let tokens = a.get("tokens").and_then(Value::as_u64).unwrap_or(0);
                let threshold = a.get("threshold").and_then(Value::as_u64).unwrap_or(200_000);
                let ignored_count = a
                    .get("ignoredCount")
                    .and_then(Value::as_u64)
                    .map(|n| n.min(u64::from(u32::MAX)) as u32)
                    .unwrap_or(0);
                let severity = {
                    let raw = s(a, "severity");
                    if !raw.is_empty() {
                        raw
                    } else if tokens < threshold {
                        "warn".into()
                    } else if tokens >= 250_000 || ignored_count >= 2 {
                        "critical".into()
                    } else {
                        "high".into()
                    }
                };
                let cost_multiplier = a
                    .get("costMultiplier")
                    .and_then(Value::as_f64)
                    .filter(|f| f.is_finite() && *f >= 1.0)
                    .unwrap_or_else(|| {
                        ((tokens as f64 / 100_000.0).max(1.0) * 10.0).round() / 10.0
                    });
                let ignore_cooldown_secs = a
                    .get("ignoreCooldownSecs")
                    .and_then(Value::as_u64)
                    .map(|n| n.clamp(1, 30) as u32)
                    .unwrap_or(3);
                let retriggers_next_prompt = a
                    .get("retriggersNextPrompt")
                    .and_then(Value::as_bool)
                    .unwrap_or(true);
                Some(ContextAlert {
                    project: if project.trim().is_empty() {
                        session.clone()
                    } else {
                        project
                    },
                    session,
                    pane,
                    harness: s(a, "harness"),
                    model: s(a, "model"),
                    tokens,
                    threshold,
                    event_id: s(a, "eventId"),
                    severity,
                    prompt_seq: a.get("promptSeq").and_then(Value::as_u64).unwrap_or(1),
                    ignored_count,
                    cost_multiplier,
                    ignore_cooldown_secs,
                    retriggers_next_prompt,
                })
            })
            .collect()
    };
    let context_alerts = parse_ctx_list("contextAlerts");
    let context_warnings = parse_ctx_list("contextWarnings");
    Some(Feed {
        now: n(v, "now"),
        sessions,
        context_alerts,
        context_warnings,
    })
}

/// The K5 mark of a tile or row.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Mark {
    /// Solid violet tile, violet verb and bar.
    Waiting,
    /// Faint violet ring with a gap, spinning.
    Working,
    /// 7 px violet dot; name in white 600.
    Unread,
    None,
}

pub fn mark(e: &Entry) -> Mark {
    if e.state.waiting() {
        Mark::Waiting
    } else if e.state == State::Work {
        Mark::Working
    } else if e.unread {
        Mark::Unread
    } else {
        Mark::None
    }
}

/// Class added to a top-bar tile (`#tabbar .apptab`) and to a feed row.
pub fn mark_class(m: Mark) -> &'static str {
    match m {
        Mark::Waiting => "fs-ask",
        Mark::Working => "fs-work",
        Mark::Unread => "fs-un",
        Mark::None => "",
    }
}

/// All the classes the feed may put on a tile; the glue clears them before applying one.
pub const TILE_CLASSES: [&str; 3] = ["fs-ask", "fs-work", "fs-un"];

pub fn verb(e: &Entry, en: bool) -> &'static str {
    match (e.state, en) {
        (State::Ask, false) => "pide permiso",
        (State::Ask, true) => "asks for permission",
        (State::Limit, false) => "llegó al límite de uso",
        (State::Limit, true) => "hit the usage limit",
        (State::Work, false) => "está trabajando",
        (State::Work, true) => "is working",
        (State::Idle, _) if e.reply.is_empty() => {
            if en {
                "no activity"
            } else {
                "sin actividad"
            }
        }
        (State::Idle, false) => "respondió",
        (State::Idle, true) => "replied",
    }
}

/// «cuánto lleva» trabajando: `<1 min`, `7 min`, `1 h 05`. Empty when unknown.
pub fn worked(now: f64, since: f64) -> String {
    if since <= 0.0 || now <= 0.0 {
        return String::new();
    }
    let minutes = ((now - since).max(0.0) / 60.0).floor() as u64;
    match minutes {
        0 => "<1 min".into(),
        1..=59 => format!("{minutes} min"),
        m => format!("{} h {:02}", m / 60, m % 60),
    }
}

/// «hace cuánto»: `ahora`, `14 min`, `3 h`, `2 d`. Empty when the time is unknown.
pub fn ago(now: f64, ts: f64, en: bool) -> String {
    if ts <= 0.0 || now <= 0.0 {
        return String::new();
    }
    let minutes = ((now - ts).max(0.0) / 60.0).floor();
    if minutes < 1.0 {
        return if en { "now" } else { "ahora" }.into();
    }
    if minutes < 60.0 {
        return format!("{minutes} min");
    }
    let hours = (minutes / 60.0).round();
    if hours < 24.0 {
        return format!("{hours} h");
    }
    format!("{} d", (hours / 24.0).round())
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Group {
    Now,
    LastHour,
    Today,
    Before,
}

/// `day_start`: local midnight in epoch seconds (the browser knows the timezone).
pub fn group(now: f64, ts: f64, day_start: f64) -> Group {
    let age = now - ts;
    if ts <= 0.0 {
        Group::Before
    } else if age < 300.0 {
        Group::Now
    } else if age < 3600.0 {
        Group::LastHour
    } else if ts >= day_start {
        Group::Today
    } else {
        Group::Before
    }
}

pub fn group_label(g: Group, en: bool) -> &'static str {
    match (g, en) {
        (Group::Now, false) => "Ahora",
        (Group::Now, true) => "Now",
        (Group::LastHour, false) => "Última hora",
        (Group::LastHour, true) => "Last hour",
        (Group::Today, false) => "Hoy",
        (Group::Today, true) => "Today",
        (Group::Before, false) => "Antes",
        (Group::Before, true) => "Earlier",
    }
}

/// Avatar letters: first letter of the first two words, else the first two characters.
pub fn initials(label: &str) -> String {
    let words: Vec<&str> = label
        .split(|c: char| !c.is_alphanumeric())
        .filter(|w| !w.is_empty())
        .collect();
    let out: String = match words.as_slice() {
        [] => String::new(),
        [one] => one.chars().take(2).collect(),
        [a, b, ..] => a.chars().take(1).chain(b.chars().take(1)).collect(),
    };
    out.to_uppercase()
}

/// Small corner glyph of the agent: ✻ Claude, ◎ Codex.
pub fn glyph(agent: &str) -> Option<(&'static str, &'static str)> {
    match agent {
        "claude" => Some(("✻", "claude")),
        "codex" => Some(("◎", "codex")),
        _ => None,
    }
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum Chip {
    #[default]
    All,
    Unread,
    Perm,
    Work,
}

impl Chip {
    pub fn parse(s: &str) -> Self {
        match s {
            "un" => Self::Unread,
            "perm" => Self::Perm,
            "work" => Self::Work,
            _ => Self::All,
        }
    }
    pub fn key(self) -> &'static str {
        match self {
            Self::All => "all",
            Self::Unread => "un",
            Self::Perm => "perm",
            Self::Work => "work",
        }
    }
    pub fn matches(self, e: &Entry) -> bool {
        match self {
            Self::All => true,
            Self::Unread => e.unread,
            Self::Perm => e.state == State::Ask,
            Self::Work => e.state == State::Work,
        }
    }
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Counts {
    pub all: usize,
    pub unread: usize,
    pub perm: usize,
    pub work: usize,
    /// `ask` + `limit`: the violet badge of the «Sesiones» tab.
    pub waiting: usize,
}

pub fn counts(list: &[Entry]) -> Counts {
    let count = |chip: Chip| list.iter().filter(|e| chip.matches(e)).count();
    Counts {
        all: list.len(),
        unread: count(Chip::Unread),
        perm: count(Chip::Perm),
        work: count(Chip::Work),
        waiting: list.iter().filter(|e| e.state.waiting()).count(),
    }
}

/// «TE ESPERA» (oldest first, outside the scroll) and the rest grouped by time, most
/// recent first. Both respect the chip.
pub fn layout(list: &[Entry], chip: Chip, now: f64, day_start: f64) -> Layout<'_> {
    let mut pinned: Vec<&Entry> = list
        .iter()
        .filter(|e| chip.matches(e) && e.state.waiting())
        .collect();
    pinned.sort_by(|a, b| a.ts.total_cmp(&b.ts));
    let mut rest: Vec<&Entry> = list
        .iter()
        .filter(|e| chip.matches(e) && !e.state.waiting())
        .collect();
    rest.sort_by(|a, b| b.ts.total_cmp(&a.ts));
    let mut groups: Vec<(Group, Vec<&Entry>)> = Vec::new();
    for e in rest {
        let g = group(now, e.ts, day_start);
        match groups.last_mut() {
            Some((last, rows)) if *last == g => rows.push(e),
            _ => groups.push((g, vec![e])),
        }
    }
    Layout { pinned, groups }
}

pub struct Layout<'a> {
    pub pinned: Vec<&'a Entry>,
    pub groups: Vec<(Group, Vec<&'a Entry>)>,
}

/// Digits the preview card answers with keys 1–9 (only over a visible menu).
pub fn digits(e: &Entry) -> Vec<&str> {
    if e.state != State::Ask {
        return Vec::new();
    }
    e.options.iter().map(|o| o.key.as_str()).collect()
}

/// Whether opening the session would move its «seen» mark (avoids redundant posts).
pub fn needs_seen(e: &Entry) -> bool {
    e.unread || e.ts > e.seen
}

/// The local effect of `POST /session-seen` until the next poll confirms it.
pub fn mark_seen(e: &mut Entry, now: f64) {
    e.seen = e.seen.max(now).max(e.ts);
    if !e.state.waiting() {
        e.unread = false;
    }
}

fn avatar(e: &Entry) -> String {
    // The tool's logo on the avatar's corner (Claude, Codex, OpenCode, Oh My Pi…).
    let svg = crate::command_sidebar::logo(&e.agent);
    let ag = if svg.is_empty() {
        glyph(&e.agent).map(|(g, cls)| format!("<i class=\"fs-ag {cls}\">{g}</i>")).unwrap_or_default()
    } else {
        format!("<i class=\"fs-ag plogo\" data-a=\"{}\">{svg}</i>", esc(&e.agent))
    };
    format!(
        "<span class=\"fs-av\" aria-hidden=\"true\">{}{ag}</span>",
        esc(&initials(&e.label))
    )
}

fn you(e: &Entry, en: bool) -> String {
    if e.prompt.is_empty() {
        return String::new();
    }
    format!(
        "<div class=\"fs-you\"><span class=\"fs-yl\">{}</span> <span>{}</span></div>",
        if en { "You:" } else { "Tú:" },
        esc(&e.prompt)
    )
}

/// The quoted block: the menu's question while it waits on one, else the agent's reply.
fn quote_text(e: &Entry) -> &str {
    if e.state == State::Ask && !e.question.is_empty() {
        &e.question
    } else {
        &e.reply
    }
}

/// Renders the compact vector SVG guard health pill (green check / amber / red, zero emojis).
pub fn guard_pill_html(g: &GuardHealth, en: bool) -> String {
    let tok_k = g.tokens / 1_000;
    let (cls, color, bg, border, svg) = match g.status.as_str() {
        "danger" => (
            "guard-danger",
            "#FF5C6C",
            "rgba(255,92,108,.16)",
            "rgba(255,92,108,.55)",
            "<svg viewBox=\"0 0 16 16\" width=\"10\" height=\"10\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"2\" stroke-linecap=\"round\" stroke-linejoin=\"round\" aria-hidden=\"true\"><circle cx=\"8\" cy=\"8\" r=\"6\"/><line x1=\"8\" y1=\"5\" x2=\"8\" y2=\"8.5\"/><line x1=\"8\" y1=\"11\" x2=\"8.01\" y2=\"11\"/></svg>",
        ),
        "warn" => (
            "guard-warn",
            "#FFAE1A",
            "rgba(255,174,26,.14)",
            "rgba(255,174,26,.50)",
            "<svg viewBox=\"0 0 16 16\" width=\"10\" height=\"10\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"2\" stroke-linecap=\"round\" stroke-linejoin=\"round\" aria-hidden=\"true\"><path d=\"M8 2.2 14 13H2L8 2.2z\"/><line x1=\"8\" y1=\"6.2\" x2=\"8\" y2=\"9.2\"/><line x1=\"8\" y1=\"11.2\" x2=\"8.01\" y2=\"11.2\"/></svg>",
        ),
        _ => (
            "guard-ok",
            "#3fb950",
            "rgba(63,185,80,.14)",
            "rgba(63,185,80,.48)",
            "<svg viewBox=\"0 0 16 16\" width=\"10\" height=\"10\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"2.2\" stroke-linecap=\"round\" stroke-linejoin=\"round\" aria-hidden=\"true\"><polyline points=\"3.2 8.4 6.4 11.4 12.8 4.6\"/></svg>",
        ),
    };
    let tip = if g.sleep_active {
        if en {
            "Guard alert · sleep process detected".to_owned()
        } else {
            "Alerta Guard · proceso sleep detectado".to_owned()
        }
    } else if g.status == "danger" {
        if en {
            format!("Guard alert · critical context ({tok_k}k tok)")
        } else {
            format!("Alerta Guard · contexto crítico ({tok_k}k tok)")
        }
    } else if g.status == "warn" {
        if en {
            format!("Guard active · high context ({tok_k}k tok)")
        } else {
            format!("Guard activo · contexto alto ({tok_k}k tok)")
        }
    } else if g.tokens >= 1_000 {
        if en {
            format!("Guard active · no sleep · {tok_k}k tok")
        } else {
            format!("Guard activo · sin sleep · {tok_k}k tok")
        }
    } else if en {
        "Guard active · no sleep".to_owned()
    } else {
        "Guard activo · sin sleep".to_owned()
    };
    format!(
        "<span class=\"cc-guard-pill {cls}\" title=\"{}\" \
         style=\"display:inline-flex;align-items:center;gap:3px;padding:1px 5px;border-radius:999px;\
         background:{bg};border:1px solid {border};color:{color};font-family:var(--mono,monospace);\
         font-size:10px;font-weight:700;line-height:1.1;vertical-align:middle;margin-left:5px;\
         white-space:nowrap\">{svg}<span>{}</span></span>",
        esc(&tip),
        esc(&g.label),
    )
}

fn head(e: &Entry, now: f64, en: bool) -> String {
    // Working: the ring and how long it has been working («F»), in the project colour.
    let worked = if e.state == State::Work { worked(now, e.work_since) } else { String::new() };
    let time = if worked.is_empty() {
        format!("<span class=\"fs-tm\">{}<i class=\"fs-mk\" aria-hidden=\"true\"></i></span>", esc(&ago(now, e.ts, en)))
    } else {
        format!("<span class=\"fs-tm fs-tm-work\"><i class=\"fs-mk\" aria-hidden=\"true\"></i><span class=\"fs-el\">{}</span></span>", esc(&worked))
    };
    let guard = guard_pill_html(&e.guard_health, en);
    format!(
        "<div class=\"fs-l1\"><span class=\"fs-t\"><b>{}</b> <span class=\"fs-v\">{}</span>{guard}</span>{time}</div>",
        esc(&e.label),
        verb(e, en),
    )
}

fn row_classes(e: &Entry, extra: &[(&str, bool)]) -> String {
    let mut c = vec!["fs-row"];
    let m = mark_class(mark(e));
    if !m.is_empty() {
        c.push(m);
    }
    if e.unread {
        c.push("un");
    }
    for (name, on) in extra {
        if *on {
            c.push(name);
        }
    }
    c.join(" ")
}

/// One G4 row of the feed (no buttons): avatar, name + verb + age + K5 mark, «Tú: …»
/// in one line, and the quoted question or reply (3 lines).
pub fn row_html(e: &Entry, now: f64, en: bool, hl: bool, active: bool) -> String {
    let q = quote_text(e);
    let quote = if q.is_empty() {
        String::new()
    } else {
        format!("<div class=\"fs-q\">{}</div>", esc(q))
    };
    format!(
        "<div class=\"{}\" data-session=\"{}\" role=\"button\" tabindex=\"0\">{}<div class=\"fs-bd\">{}{}{quote}</div></div>",
        row_classes(e, &[("hl", hl), ("on", active)]),
        esc(&e.session),
        avatar(e),
        head(e, now, en),
        you(e, en),
    )
}

/// A row with its project's icon as the avatar (no tool badge: the project is what
/// tells sessions apart) and, if Ajustes asks, its project's tint.
pub fn row_with_look(e: &Entry, now: f64, en: bool, hl: bool, active: bool, looks: &Looks) -> String {
    let Some(look) = looks.by_session.get(&e.session) else {
        return row_html(e, now, en, hl, active);
    };
    let q = quote_text(e);
    let quote = if q.is_empty() {
        String::new()
    } else {
        format!("<div class=\"fs-q\">{}</div>", esc(q))
    };
    format!(
        "<div class=\"{}\" data-session=\"{}\" role=\"button\" tabindex=\"0\"{}><span class=\"fs-av proj\" aria-hidden=\"true\">{}</span><div class=\"fs-bd\">{}{}{quote}</div></div>",
        row_classes(e, &[("hl", hl), ("on", active)]),
        esc(&e.session),
        row_tint(looks, &e.session),
        project_icon(look, 32),
        head(e, now, en),
        you(e, en),
    )
}

/// The B4 preview card. `touch`: the phone's long-press card, whose menu options are
/// 44 px rows to tap (a phone has no 1 2 3 keys); otherwise numbered lines and a key footer.
pub fn card_html(e: &Entry, now: f64, en: bool, touch: bool) -> String {
    let menu = e.state == State::Ask && !e.options.is_empty();
    let q = quote_text(e);
    let quote = if q.is_empty() {
        String::new()
    } else {
        format!("<div class=\"fs-q\">{}</div>", esc(q))
    };
    let options = if !menu {
        String::new()
    } else if touch {
        let rows: String = e
            .options
            .iter()
            .map(|o| {
                format!(
                    "<button type=\"button\" data-flat class=\"fs-opt\" data-key=\"{}\"><kbd>{}</kbd><span>{}</span></button>",
                    esc(&o.key),
                    esc(&o.key),
                    esc(&o.label)
                )
            })
            .collect();
        format!("<div class=\"fs-opts\" role=\"group\">{rows}</div>")
    } else {
        let rows: String = e
            .options
            .iter()
            .map(|o| {
                format!(
                    "<div class=\"fs-ol\"><kbd>{}</kbd><span>{}</span></div>",
                    esc(&o.key),
                    esc(&o.label)
                )
            })
            .collect();
        format!("<div class=\"fs-opts\">{rows}</div>")
    };
    let foot = if touch {
        String::new()
    } else {
        let keys = if menu {
            let kbd: String = e
                .options
                .iter()
                .map(|o| format!("<kbd>{}</kbd>", esc(&o.key)))
                .collect();
            format!(
                "<span>{kbd}{}</span>",
                if en { "answer" } else { "responder" }
            )
        } else {
            String::new()
        };
        format!(
            "<div class=\"fs-ft\"><span><kbd>{}</kbd>{}</span>{keys}</div>",
            if en { "click" } else { "clic" },
            if en { "open" } else { "abrir" }
        )
    };
    format!(
        "<div class=\"{}\" data-session=\"{}\">{}<div class=\"fs-bd\">{}{}{quote}{options}</div></div>{foot}",
        row_classes(e, &[]),
        esc(&e.session),
        avatar(e),
        head(e, now, en),
        you(e, en),
    )
}

pub fn chips_html(c: &Counts, chip: Chip, en: bool) -> String {
    let items = [
        (Chip::All, if en { "All" } else { "Todas" }, c.all),
        (
            Chip::Unread,
            if en { "Unread" } else { "Sin leer" },
            c.unread,
        ),
        (
            Chip::Perm,
            if en { "Permissions" } else { "Permisos" },
            c.perm,
        ),
        (
            Chip::Work,
            if en { "Working" } else { "Trabajando" },
            c.work,
        ),
    ];
    let chips: String = items
        .iter()
        .map(|(k, label, count)| {
            let on = *k == chip;
            format!(
                "<button type=\"button\" data-flat class=\"fs-chip{}\" data-chip=\"{}\" aria-pressed=\"{on}\">{label}<i>{count}</i></button>",
                if on { " on" } else { "" },
                k.key()
            )
        })
        .collect();
    format!(
        "<div class=\"fs-chips\" role=\"toolbar\" aria-label=\"{}\">{chips}</div>",
        if en { "Filters" } else { "Filtros" }
    )
}

/// How a project shows itself (`GET /project-icons`): its icon (a `data:` URL once
/// loaded), or its two letters on its color; `tint` colors its row when Ajustes asks.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Look {
    pub src: Option<String>,
    pub letters: String,
    pub mono: String,
    pub tint: String,
    /// The icon fills its square («H · como Android»): edge to edge. A bare logo
    /// goes smaller on a square of its colour.
    pub full: bool,
    /// A bare logo in dark ink: it goes on a light square.
    pub dark: bool,
}

/// Every session's [`Look`] and whether rows and tabs are tinted.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Looks {
    pub tint: bool,
    pub by_session: std::collections::HashMap<String, Look>,
}

fn color_ok(c: &str) -> bool {
    c.len() == 7 && c.starts_with('#') && c[1..].bytes().all(|b| b.is_ascii_hexdigit())
}

/// `;--pc:#…`: the project's colour, for the halo of a working session («Halo que respira»).
fn halo_color(look: &Look) -> String {
    let c = if color_ok(&look.tint) { &look.tint } else { &look.mono };
    if color_ok(c) { format!(";--pc:{c}") } else { String::new() }
}

/// The project's icon (or its letters) as a square of `px`: tabs (20) and rows (32).
/// «H · como Android»: a rounded square every icon fills to the edge; a bare
/// (transparent) logo sits at 78 % on a square of its colour.
pub fn project_icon(look: &Look, px: u32) -> String {
    let radius = (px as f32 * 0.3).round() as u32;
    match look.src.as_deref().filter(|s| s.starts_with("data:image/")) {
        Some(src) => format!(
            "<span class=\"proj-ic{}\" style=\"width:{px}px;height:{px}px;border-radius:{radius}px{}\"><img src=\"{}\" alt=\"\" draggable=\"false\"></span>",
            if look.full { " full" } else if look.dark { " bare dark" } else { " bare" },
            halo_color(look),
            esc(src)
        ),
        None => format!(
            "<span class=\"proj-ic mono\" style=\"width:{px}px;height:{px}px;border-radius:{radius}px{};background:{};font-size:{}px\">{}</span>",
            halo_color(look),
            if color_ok(&look.mono) { look.mono.as_str() } else { "#3a4256" },
            (px as f32 * 0.4).round() as u32,
            esc(&look.letters)
        ),
    }
}

/// The row's tint when Ajustes asks for it: the project's color (`--ptint`), which the
/// CSS fades to the right only on the open row and working ones («Calma total»).
pub fn row_tint(looks: &Looks, session: &str) -> String {
    let Some(l) = looks.by_session.get(session) else { return String::new() };
    // `--pc` colours the working ring and its time; `--ptint` the row when Ajustes asks.
    let pc = if color_ok(&l.tint) { &l.tint } else { &l.mono };
    let mut style = String::new();
    if color_ok(pc) {
        style.push_str(&format!("--pc:{pc}"));
    }
    if looks.tint && color_ok(&l.tint) {
        style.push_str(&format!(";--ptint:{}", l.tint));
    }
    if style.is_empty() { style } else { format!(" style=\"{}\"", style.trim_start_matches(';')) }
}

/// What the feed paints: chips, the pinned «TE ESPERA · N» and the grouped scroll.
pub struct View<'a> {
    pub chip: Chip,
    pub day_start: f64,
    pub en: bool,
    /// Session highlighted by the linked hover (row ↔ tile).
    pub hl: &'a str,
    /// Session open right now (its row gets `.on`).
    pub active: &'a str,
    /// Each project's icon and the tint setting; `None` until they load.
    pub looks: Option<&'a Looks>,
}

pub fn feed_html(feed: &Feed, v: &View) -> String {
    let c = counts(&feed.sessions);
    let lay = layout(&feed.sessions, v.chip, feed.now, v.day_start);
    let row = |e: &&Entry| match v.looks {
        Some(looks) => row_with_look(e, feed.now, v.en, e.session == v.hl, e.session == v.active, looks),
        None => row_html(e, feed.now, v.en, e.session == v.hl, e.session == v.active),
    };
    let pinned = if lay.pinned.is_empty() {
        String::new()
    } else {
        format!(
            "<div class=\"fs-pin\"><div class=\"fs-gh\">{} · {}</div>{}</div>",
            if v.en { "Waiting for you" } else { "Te espera" },
            lay.pinned.len(),
            lay.pinned.iter().map(row).collect::<String>()
        )
    };
    let mut scroll = String::new();
    for (g, rows) in &lay.groups {
        scroll.push_str(&format!(
            "<div class=\"fs-gh\">{}</div>",
            group_label(*g, v.en)
        ));
        scroll.push_str(&rows.iter().map(row).collect::<String>());
    }
    if lay.pinned.is_empty() && lay.groups.is_empty() {
        scroll = format!(
            "<p class=\"fs-empty\">{}</p>",
            if v.en {
                "Nothing here."
            } else {
                "Nada por aquí."
            }
        );
    }
    format!(
        "{}{pinned}<div class=\"fs-scroll\">{scroll}</div>",
        chips_html(&c, v.chip, v.en)
    )
}

/// Renders the incisive per-prompt `context_limit` modal for Web UI and Desktop WebView.
/// NO `×` close button, NO Escape dismiss, NO backdrop dismiss, 3s anti-reflex cooldown on ignore.
pub fn context_limit_modal_html(alert: &ContextAlert, en: bool) -> String {
    let tokens_k = alert.tokens / 1_000;
    let critical = alert.is_critical();
    let mult = alert.effective_multiplier();
    let sat_pct = alert.saturation_pct();
    let cooldown = alert.effective_cooldown_secs();
    let accent = if critical {
        "#FF5C6C"
    } else {
        "var(--waiting,#FFAE1A)"
    };
    let shadow = if critical {
        "0 18px 56px rgba(255,92,108,.30)"
    } else {
        "0 16px 48px rgba(0,0,0,.65)"
    };
    let title = match (critical, en) {
        (true, true) => format!("CRITICAL COST · {tokens_k}k tokens"),
        (true, false) => format!("COSTO CRÍTICO · {tokens_k}k tokens"),
        (false, true) => format!("BURNING QUOTA · {tokens_k}k tokens"),
        (false, false) => format!("SESIÓN QUEMANDO CUOTA · {tokens_k}k tokens"),
    };
    let ignored_badge = if alert.ignored_count > 0 {
        let label = if en {
            format!("Ignored {}×", alert.ignored_count)
        } else {
            format!(
                "Ignorado {} {}",
                alert.ignored_count,
                if alert.ignored_count == 1 {
                    "vez"
                } else {
                    "veces"
                }
            )
        };
        format!(
            "<span class=\"cc-ctx-ignored\" style=\"background:rgba(255,92,108,.2);color:#FF808C;\
             border:1px solid #FF5C6C;border-radius:999px;padding:2px 9px;font-size:11px;\
             font-weight:700;white-space:nowrap\">{label}</span>"
        )
    } else {
        String::new()
    };
    let model_part = if alert.model.is_empty() {
        String::new()
    } else {
        format!(" ({})", esc(&alert.model))
    };
    let body = if en {
        format!(
            "{}{} resends {}k tokens on every turn (~{:.1}× more expensive). Do a Handoff now.",
            esc(&alert.project),
            model_part,
            tokens_k,
            mult,
        )
    } else {
        format!(
            "{}{} reenvía {}k tokens en cada turno (~{:.1}× más caro). Haz Handoff ahora.",
            esc(&alert.project),
            model_part,
            tokens_k,
            mult,
        )
    };
    let btn_reopen = if en {
        "Restart clean with Handoff (0k)"
    } else {
        "Reiniciar limpia con Handoff (0k)"
    };
    let btn_terminate = if en {
        "Terminate only with Handoff"
    } else {
        "Solo terminar con Handoff"
    };
    let btn_exit_close = if en {
        "End session & close terminal"
    } else {
        "Terminar sesión y cerrar terminal"
    };
    let btn_ignore_initial = if en {
        format!("Ignore ONLY this prompt ({cooldown}s)")
    } else {
        format!("Ignorar SOLO este prompt ({cooldown}s)")
    };
    let ignore_sub = if en {
        "Will reappear on your next prompt"
    } else {
        "Volverá a salir en el siguiente prompt"
    };
    let bar_caption = format!("{tokens_k}k / 250k tokens · ~{mult:.1}×");
    let severity_cls = if critical { "critical" } else { "high" };
    format!(
        "<div class=\"cc-ctx-card {severity_cls}\" role=\"alertdialog\" aria-modal=\"true\" \
          aria-label=\"{title}\" data-event-id=\"{}\" \
          style=\"background:var(--panel2,#161C29);border:3px solid {accent};border-radius:14px;\
          box-shadow:{shadow};max-width:460px;width:calc(100vw - 32px);padding:20px 22px;\
          color:var(--text,#EAF0FB);font-family:var(--sans,sans-serif)\">\
          <div style=\"display:flex;align-items:center;justify-content:space-between;gap:10px;margin-bottom:10px\">\
            <strong style=\"color:{accent};font-size:14px;letter-spacing:.2px\">{title}</strong>\
            {ignored_badge}\
          </div>\
          <div style=\"margin-bottom:12px\">\
            <div style=\"height:8px;background:var(--bg,#0A0D13);border-radius:999px;overflow:hidden;border:1px solid var(--line,#222A3A)\">\
              <div class=\"cc-ctx-bar\" style=\"width:{sat_pct}%;height:100%;background:{accent};border-radius:999px\"></div>\
            </div>\
            <div style=\"display:flex;justify-content:space-between;margin-top:4px;font-size:11px;color:var(--dim,#9AA6BF);font-family:var(--mono,monospace)\">\
              <span>{} {}</span><span>{bar_caption}</span>\
            </div>\
          </div>\
          <p style=\"margin:0 0 16px;font-size:13px;line-height:1.5;color:var(--text,#EAF0FB)\">{body}</p>\
          <div style=\"display:flex;flex-direction:column;gap:8px\">\
            <button type=\"button\" data-ctx-action=\"reopen\" \
             style=\"background:var(--brand,#8B7CFF);color:var(--bg,#0A0D13);border:1px solid var(--brand,#8B7CFF);\
             border-radius:9px;padding:10px 14px;font-weight:800;font-size:12.5px;cursor:pointer\">{btn_reopen}</button>\
            <button type=\"button\" data-ctx-action=\"terminate\" \
             style=\"background:transparent;color:var(--text,#EAF0FB);border:1px solid var(--line2,#2E3852);\
             border-radius:9px;padding:8px 14px;font-weight:700;font-size:12.5px;cursor:pointer\">{btn_terminate}</button>\
            <button type=\"button\" data-ctx-action=\"exit-close\" \
             style=\"background:transparent;color:#FF808C;border:1px solid #FF5C6C;\
             border-radius:9px;padding:8px 14px;font-weight:700;font-size:12.5px;cursor:pointer\">{btn_exit_close}</button>\
            <button type=\"button\" data-ctx-action=\"snooze\" disabled \
             style=\"background:transparent;color:var(--dim,#9AA6BF);border:1px dashed var(--line2,#2E3852);\
             border-radius:9px;padding:7px 14px;font-weight:600;font-size:12px;cursor:not-allowed;opacity:.55\">{btn_ignore_initial}</button>\
            <div class=\"cc-ctx-sub\" style=\"text-align:center;font-size:11px;color:var(--dim,#9AA6BF)\">{ignore_sub}</div>\
          </div>\
        </div>",
        esc(&alert.event_id),
        esc(&alert.session),
        esc(&alert.pane),
    )
}

/// Renders the persistent preventive top banner for `contextWarnings` (`≥120k` amber / `≥200k` red)
/// with 3 emoji-free action buttons: «Handoff ya», «Terminar sesión», and
/// «Terminar sesión y cerrar terminal» (2-click inline micro-confirm).
pub fn context_warning_banner_html(warnings: &[ContextAlert], en: bool) -> String {
    let Some(top) = warnings.first() else {
        return String::new();
    };
    let urgent = top.is_high_or_critical();
    let tok_k = top.tokens / 1_000;
    let mult = top.effective_multiplier();
    let extra = if warnings.len() > 1 {
        if en {
            format!(" (+{} more)", warnings.len() - 1)
        } else {
            format!(" (+{} más)", warnings.len() - 1)
        }
    } else {
        String::new()
    };
    let (bg, border, fg) = if urgent {
        ("rgba(48,14,20,.96)", "#FF5C6C", "#FFD6DB")
    } else {
        ("rgba(44,32,10,.96)", "#FFAE1A", "#FFE8B8")
    };
    let dot = format!(
        "<span aria-hidden=\"true\" style=\"display:inline-block;width:8px;height:8px;\
         border-radius:999px;background:{border};margin-right:6px;flex-shrink:0\"></span>"
    );
    let text = match (urgent, en) {
        (true, true) => format!(
            "{} · {tok_k}k tok (~{mult:.1}×){extra} · popup will return on next prompt",
            esc(&top.project)
        ),
        (true, false) => format!(
            "{} · {tok_k}k tok (~{mult:.1}×){extra} · volverá en tu próximo prompt",
            esc(&top.project)
        ),
        (false, true) => format!(
            "{} · {tok_k}k tok (~{mult:.1}×){extra} · plan Handoff before 200k",
            esc(&top.project)
        ),
        (false, false) => format!(
            "{} · {tok_k}k tok (~{mult:.1}×){extra} · haz Handoff antes de 200k",
            esc(&top.project)
        ),
    };
    let btn_handoff = if en { "Handoff now" } else { "Handoff ya" };
    let btn_exit = if en { "End session" } else { "Terminar sesión" };
    let btn_exit_close = if en {
        "End session & close terminal"
    } else {
        "Terminar sesión y cerrar terminal"
    };
    let cls = if urgent { "urgent" } else { "warn" };
    let sess_esc = esc(&top.session);
    let pane_esc = esc(&top.pane);
    format!(
        "<div class=\"cc-ctx-banner {cls}\" role=\"status\" \
          style=\"display:flex;flex-wrap:wrap;align-items:center;justify-content:space-between;gap:8px 12px;\
          background:{bg};border:1.5px solid {border};border-radius:10px;padding:7px 12px;\
          color:{fg};font-family:var(--mono,monospace);font-size:12px;font-weight:700;\
          box-shadow:0 8px 24px rgba(0,0,0,.45);max-width:960px;width:calc(100vw - 24px)\">\
          <span style=\"display:inline-flex;align-items:center;min-width:0;overflow:hidden;text-overflow:ellipsis;white-space:nowrap\">{dot}{text}</span>\
          <div style=\"display:flex;flex-wrap:wrap;align-items:center;gap:6px\">\
            <button type=\"button\" data-ctx-banner-handoff data-session=\"{sess_esc}\" data-pane=\"{pane_esc}\" \
             style=\"background:{border};color:#0A0D13;border:none;border-radius:7px;\
             padding:5px 11px;font-weight:800;font-size:11.5px;cursor:pointer;white-space:nowrap\">{btn_handoff}</button>\
            <button type=\"button\" data-ctx-banner-exit data-session=\"{sess_esc}\" data-pane=\"{pane_esc}\" \
             style=\"background:transparent;color:{fg};border:1px solid {border};border-radius:7px;\
             padding:4px 10px;font-weight:700;font-size:11.5px;cursor:pointer;white-space:nowrap\">{btn_exit}</button>\
            <button type=\"button\" data-ctx-banner-exit-close data-session=\"{sess_esc}\" data-pane=\"{pane_esc}\" \
             style=\"background:transparent;color:#FF808C;border:1px solid #FF5C6C;border-radius:7px;\
             padding:4px 10px;font-weight:700;font-size:11.5px;cursor:pointer;white-space:nowrap\">{btn_exit_close}</button>\
          </div>\
        </div>",
    )
}

#[cfg(test)]
#[allow(clippy::unwrap_used, clippy::indexing_slicing)]
mod tests {
    use super::*;

    #[test]
    fn a_tab_names_the_account_of_its_split_or_of_every_split() {
        let feed = parse(&serde_json::json!({"now": 1, "sessions": [{"session": "s", "paneList": [
            {"pane": "%1", "account": "jesus-signara", "accountLabel": "signara"},
            {"pane": "%2", "account": "main", "accountLabel": "main"},
            {"pane": "%3", "account": "jesus-signara", "accountLabel": "signara"},
            {"pane": "%4", "account": "main", "accountLabel": ""}
        ]}]}))
        .unwrap();
        let e = &feed.sessions[0];
        assert_eq!(e.tab_account(None, false), ("signara · main".into(), "Cuentas: jesus-signara, main".into()));
        assert_eq!(e.tab_account(Some("%2"), true), ("main".into(), "Account: main".into()));
        assert_eq!(e.tab_account(Some("%4"), false), (String::new(), String::new()));
        // A split the feed does not list yet: every split's.
        assert_eq!(e.tab_account(Some("%9"), false).0, "signara · main");
    }

    #[test]
    fn a_working_row_says_how_long_it_has_been_working() {
        assert_eq!(worked(1000.0, 990.0), "<1 min");
        assert_eq!(worked(1000.0, 1000.0 - 7.0 * 60.0), "7 min");
        assert_eq!(worked(10_000.0, 10_000.0 - 3900.0), "1 h 05");
        assert_eq!(worked(1000.0, 0.0), "");
        let e = Entry { session: "s".into(), label: "Relotto".into(), state: State::Work, ts: 990.0, work_since: 1000.0 - 120.0, ..Default::default() };
        let h = head(&e, 1000.0, false);
        assert!(h.contains("<span class=\"fs-tm fs-tm-work\"><i class=\"fs-mk\" aria-hidden=\"true\"></i><span class=\"fs-el\">2 min</span></span>"), "{h}");
        let idle = Entry { state: State::Idle, ..e };
        assert!(!head(&idle, 1000.0, false).contains("fs-el"));
    }

    #[test]
    fn rows_show_the_project_icon_or_its_letters_and_tint_only_when_asked() {
        let e = Entry { session: "s1".into(), label: "Relotto".into(), agent: "claude".into(), ..Default::default() };
        let mut looks = Looks::default();
        looks.by_session.insert("s1".into(), Look { src: Some("data:image/png;base64,AAA".into()), letters: "RE".into(), mono: "#8d3835".into(), tint: "#39752e".into(), full: true, dark: false });
        let row = row_with_look(&e, 0.0, false, false, false, &looks);
        assert!(row.contains("<img src=\"data:image/png;base64,AAA\""), "{row}");
        assert!(!row.contains("fs-ag") && !row.contains("--ptint") && row.contains("style=\"--pc:#39752e\""), "no tool badge, no tint: {row}");
        looks.tint = true;
        assert!(row_with_look(&e, 0.0, false, false, false, &looks).contains("style=\"--pc:#39752e;--ptint:#39752e\""));
        looks.by_session.get_mut("s1").unwrap().src = None;
        let fallback = row_with_look(&e, 0.0, false, false, false, &looks);
        assert!(fallback.contains("proj-ic mono") && fallback.contains("background:#8d3835") && fallback.contains(">RE</span>"), "{fallback}");
        // «H · como Android»: an icon with its own background fills the square; a bare
        // logo goes on a square of its colour.
        let mut logo = Look { src: Some("data:image/svg+xml;base64,AA".into()), letters: "ME".into(), mono: "#556677".into(), tint: "#c9d400".into(), full: true, dark: false };
        assert!(project_icon(&logo, 20).contains("class=\"proj-ic full\"") && project_icon(&logo, 20).contains("border-radius:6px"));
        logo.full = false;
        assert!(project_icon(&logo, 32).contains("class=\"proj-ic bare\"") && project_icon(&logo, 32).contains("--pc:#c9d400"));
        logo.dark = true;
        assert!(project_icon(&logo, 32).contains("class=\"proj-ic bare dark\""));
        assert!(project_icon(&Look { src: Some("javascript:x".into()), letters: "X".into(), mono: "red;x".into(), tint: String::new(), full: false, dark: false }, 20).contains("background:#3a4256"), "only data images and real colors");
    }
    use scraper::{Html, Selector};
    use serde_json::json;

    fn sample() -> Value {
        json!({"now": 10_000.0, "sessions": [
            {"session":"term-r26549","label":"FerLongoria","state":"ask","unread":true,"ts":9_160.0,
             "seen":0.0,"pane":"%51","panes":1,"agent":"claude","model":"opus-5","prompt":"pushea\n todo",
             "reply":"¿Los subo?","ask":{"question":"Bash(git push origin main) · Do you want to proceed?",
             "options":[{"key":"1","label":"Yes"},{"key":"2","label":"Yes, and don't ask again"},
             {"key":"3","label":"No <esc>"}]}},
            {"session":"sava","label":"SAVA","state":"limit","unread":true,"ts":9_880.0,"agent":"claude",
             "reply":"Llegó al límite de uso.","ask":null},
            {"session":"deep","label":"DeepSearch","state":"work","unread":false,"ts":9_990.0,"agent":"codex",
             "reply":"Bash(curl -sI https://x)"},
            {"session":"lola","label":"Lola - Prospectos","state":"idle","unread":true,"ts":9_640.0,
             "seen":9_000.0,"agent":"claude","prompt":"haz páginas","reply":"One correction"},
            {"session":"old","label":"Relotto","state":"idle","unread":false,"ts":2_000.0,"seen":2_100.0,
             "agent":"gemini","reply":""},
            {"label":"no session"}
        ]})
    }

    #[test]
    fn parses_the_route_and_rejects_other_bodies() {
        let f = parse(&sample()).unwrap();
        assert_eq!(f.now, 10_000.0);
        assert_eq!(f.sessions.len(), 5, "entries without a session are dropped");
        let fer = &f.sessions[0];
        assert_eq!(fer.state, State::Ask);
        assert_eq!(fer.prompt, "pushea todo", "prompt in one line");
        assert_eq!(fer.options.len(), 3);
        assert_eq!(digits(fer), ["1", "2", "3"]);
        assert_eq!(f.sessions[1].question, "");
        assert!(digits(&f.sessions[1]).is_empty(), "limit has no menu");
        assert!(parse(&json!({"error":"not found"})).is_none());
        assert!(parse(&json!("<html>")).is_none());
        let blank = parse(&json!({"sessions":[{"session":"s","label":"  "}]})).unwrap();
        assert_eq!(blank.sessions[0].label, "s");
    }

    #[test]
    fn option_keys_are_single_digits_only() {
        let f = parse(
            &json!({"sessions":[{"session":"s","state":"ask","ask":{"question":"q",
            "options":[{"key":"0","label":"x"},{"key":"10","label":"y"},{"key":"9","label":"z"},
            {"key":"a","label":"w"}]}}]}),
        )
        .unwrap();
        assert_eq!(digits(&f.sessions[0]), ["9"]);
    }

    #[test]
    fn k5_marks_follow_urgency() {
        let f = parse(&sample()).unwrap();
        let marks: Vec<_> = f.sessions.iter().map(mark).collect();
        assert_eq!(
            marks,
            [
                Mark::Waiting,
                Mark::Waiting,
                Mark::Working,
                Mark::Unread,
                Mark::None
            ]
        );
        assert_eq!(mark_class(Mark::Waiting), "fs-ask");
        assert_eq!(mark_class(Mark::None), "");
        for m in [Mark::Waiting, Mark::Working, Mark::Unread] {
            assert!(TILE_CLASSES.contains(&mark_class(m)));
        }
    }

    #[test]
    fn verbs_in_both_languages() {
        let f = parse(&sample()).unwrap();
        let es: Vec<_> = f.sessions.iter().map(|e| verb(e, false)).collect();
        assert_eq!(
            es,
            [
                "pide permiso",
                "llegó al límite de uso",
                "está trabajando",
                "respondió",
                "sin actividad"
            ]
        );
        assert_eq!(verb(&f.sessions[3], true), "replied");
    }

    #[test]
    fn age_and_groups() {
        assert_eq!(ago(1000.0, 990.0, false), "ahora");
        assert_eq!(ago(1000.0, 990.0, true), "now");
        assert_eq!(ago(10_000.0, 9_160.0, false), "14 min");
        assert_eq!(ago(100_000.0, 100_000.0 - 3.0 * 3600.0, false), "3 h");
        assert_eq!(
            ago(10_000_000.0, 10_000_000.0 - 49.0 * 3600.0, false),
            "2 d"
        );
        assert_eq!(ago(10_000.0, 0.0, false), "");
        assert_eq!(ago(10_000.0, 10_050.0, false), "ahora", "clock skew");
        let day = 5_000.0;
        assert_eq!(group(10_000.0, 9_800.0, day), Group::Now);
        assert_eq!(group(10_000.0, 9_000.0, day), Group::LastHour);
        assert_eq!(group(10_000.0, 6_000.0, day), Group::Today);
        assert_eq!(group(10_000.0, 4_000.0, day), Group::Before);
        assert_eq!(group(10_000.0, 0.0, day), Group::Before);
        assert_eq!(group_label(Group::LastHour, false), "Última hora");
    }

    #[test]
    fn initials_and_glyphs() {
        assert_eq!(initials("FerLongoria"), "FE");
        assert_eq!(initials("Lola - Prospectos"), "LP");
        assert_eq!(initials("0xAI Website"), "0W");
        assert_eq!(initials("FerLongoria 2"), "F2");
        assert_eq!(initials("é"), "É");
        assert_eq!(initials("  "), "");
        assert_eq!(glyph("claude"), Some(("✻", "claude")));
        assert_eq!(glyph("codex"), Some(("◎", "codex")));
        assert_eq!(glyph("grok"), None);
    }

    #[test]
    fn chip_counts_and_filters() {
        let f = parse(&sample()).unwrap();
        let c = counts(&f.sessions);
        assert_eq!(
            c,
            Counts {
                all: 5,
                unread: 3,
                perm: 1,
                work: 1,
                waiting: 2
            }
        );
        assert_eq!(Chip::parse("perm"), Chip::Perm);
        assert_eq!(Chip::parse("x"), Chip::All);
        assert_eq!(Chip::Work.key(), "work");
    }

    #[test]
    fn pinned_oldest_first_rest_newest_first_grouped() {
        let f = parse(&sample()).unwrap();
        let lay = layout(&f.sessions, Chip::All, f.now, 5_000.0);
        let pinned: Vec<_> = lay.pinned.iter().map(|e| e.session.as_str()).collect();
        assert_eq!(pinned, ["term-r26549", "sava"], "the longest waiting first");
        let groups: Vec<_> = lay
            .groups
            .iter()
            .map(|(g, rows)| {
                (
                    *g,
                    rows.iter().map(|e| e.session.as_str()).collect::<Vec<_>>(),
                )
            })
            .collect();
        assert_eq!(
            groups,
            [
                (Group::Now, vec!["deep"]),
                (Group::LastHour, vec!["lola"]),
                (Group::Before, vec!["old"])
            ]
        );
        let only_work = layout(&f.sessions, Chip::Work, f.now, 5_000.0);
        assert!(only_work.pinned.is_empty());
        assert_eq!(only_work.groups.len(), 1);
    }

    #[test]
    fn seen_bookkeeping() {
        let f = parse(&sample()).unwrap();
        let mut lola = f.sessions[3].clone();
        assert!(needs_seen(&lola));
        mark_seen(&mut lola, 10_000.0);
        assert!(!lola.unread);
        assert!(!needs_seen(&lola));
        let mut fer = f.sessions[0].clone();
        mark_seen(&mut fer, 10_000.0);
        assert!(fer.unread, "a waiting session stays marked until answered");
        assert!(!needs_seen(&f.sessions[4]));
    }

    fn sel(s: &str) -> Selector {
        Selector::parse(s).unwrap()
    }

    #[test]
    fn feed_html_structure() {
        let f = parse(&sample()).unwrap();
        let v = View {
            chip: Chip::All,
            day_start: 5_000.0,
            en: false,
            hl: "lola",
            active: "deep",
            looks: None,
        };
        let doc = Html::parse_fragment(&feed_html(&f, &v));
        let chips: Vec<String> = doc
            .select(&sel(".fs-chip"))
            .map(|c| c.text().collect())
            .collect();
        assert_eq!(chips, ["Todas5", "Sin leer3", "Permisos1", "Trabajando1"]);
        assert_eq!(doc.select(&sel(".fs-chip.on")).count(), 1);
        let pin = doc.select(&sel(".fs-pin")).next().unwrap();
        let gh: String = pin.select(&sel(".fs-gh")).next().unwrap().text().collect();
        assert_eq!(gh, "Te espera · 2");
        assert_eq!(pin.select(&sel(".fs-row.fs-ask")).count(), 2);
        let heads: Vec<String> = doc
            .select(&sel(".fs-scroll .fs-gh"))
            .map(|c| c.text().collect())
            .collect();
        assert_eq!(heads, ["Ahora", "Última hora", "Antes"]);
        assert_eq!(
            doc.select(&sel(".fs-row[data-session=lola].hl.fs-un"))
                .count(),
            1
        );
        assert_eq!(
            doc.select(&sel(".fs-row[data-session=deep].on.fs-work"))
                .count(),
            1
        );
        // The quoted block shows the menu question while it waits on it, never buttons.
        let fer = doc
            .select(&sel(".fs-row[data-session=term-r26549]"))
            .next()
            .unwrap();
        let q: String = fer.select(&sel(".fs-q")).next().unwrap().text().collect();
        assert!(q.starts_with("Bash(git push origin main)"));
        assert_eq!(fer.select(&sel("button")).count(), 0);
        let you: String = fer.select(&sel(".fs-you")).next().unwrap().text().collect();
        assert_eq!(you, "Tú: pushea todo");
        assert_eq!(
            fer.select(&sel(".fs-av"))
                .next()
                .unwrap()
                .text()
                .collect::<String>(),
            "FE"
        );
        // The tool's logo on the avatar's corner, not a letter.
        assert_eq!(fer.select(&sel(".fs-av .fs-ag.plogo[data-a=claude] svg")).count(), 1);
        // No reply and idle: no quoted block.
        let old = doc
            .select(&sel(".fs-row[data-session=old]"))
            .next()
            .unwrap();
        assert_eq!(old.select(&sel(".fs-q")).count(), 0);
        assert_eq!(old.select(&sel(".fs-you")).count(), 0);
    }

    #[test]
    fn feed_html_escapes_foreign_text() {
        let f = parse(
            &json!({"now":1.0,"sessions":[{"session":"a\"b","label":"<img>","state":"idle",
            "ts":1.0,"reply":"<script>x</script>","prompt":"&"}]}),
        )
        .unwrap();
        let html = feed_html(
            &f,
            &View {
                chip: Chip::All,
                day_start: 0.0,
                en: true,
                hl: "",
                active: "",
                looks: None,
            },
        );
        assert!(!html.contains("<img>"));
        assert!(!html.contains("<script>"));
        assert!(html.contains("data-session=\"a&quot;b\""));
        assert!(html.contains("You:"));
    }

    #[test]
    fn empty_filter_says_so() {
        let f = parse(&json!({"now":1.0,"sessions":[]})).unwrap();
        let v = View {
            chip: Chip::Perm,
            day_start: 0.0,
            en: false,
            hl: "",
            active: "",
            looks: None,
        };
        let doc = Html::parse_fragment(&feed_html(&f, &v));
        assert_eq!(doc.select(&sel(".fs-empty")).count(), 1);
        assert_eq!(doc.select(&sel(".fs-pin")).count(), 0);
    }

    #[test]
    fn preview_card_desktop_and_phone() {
        let f = parse(&sample()).unwrap();
        let fer = &f.sessions[0];
        let desk = Html::parse_fragment(&card_html(fer, f.now, false, false));
        let lines: Vec<String> = desk
            .select(&sel(".fs-ol"))
            .map(|c| c.text().collect())
            .collect();
        assert_eq!(lines[0], "1Yes");
        assert_eq!(lines[2], "3No <esc>");
        let foot: String = desk.select(&sel(".fs-ft")).next().unwrap().text().collect();
        assert_eq!(foot, "clicabrir123responder");
        assert_eq!(desk.select(&sel("button")).count(), 0);
        let phone = Html::parse_fragment(&card_html(fer, f.now, false, true));
        let keys: Vec<&str> = phone
            .select(&sel("button.fs-opt"))
            .filter_map(|b| b.value().attr("data-key"))
            .collect();
        assert_eq!(keys, ["1", "2", "3"]);
        assert_eq!(phone.select(&sel(".fs-ft")).count(), 0);
        // A reply card has no menu nor answer keys.
        let lola = Html::parse_fragment(&card_html(&f.sessions[3], f.now, false, false));
        assert_eq!(lola.select(&sel(".fs-opts")).count(), 0);
        let foot: String = lola.select(&sel(".fs-ft")).next().unwrap().text().collect();
        assert_eq!(foot, "clicabrir");
        let q: String = lola.select(&sel(".fs-q")).next().unwrap().text().collect();
        assert_eq!(q, "One correction");
    }

    #[test]
    fn context_limit_alert_parses_event_id_cooldown_and_warnings_banner() {
        let f = parse(&json!({
            "now": 10.0,
            "sessions": [],
            "contextAlerts": [{
                "session": "demo",
                "pane": "%9",
                "project": "Demo",
                "harness": "claude",
                "model": "claude-opus-5-5",
                "tokens": 212000,
                "threshold": 200000,
                "eventId": "ctx-demo-%9-p2",
                "severity": "high",
                "promptSeq": 2,
                "ignoredCount": 1,
                "costMultiplier": 2.1,
                "ignoreCooldownSecs": 3,
                "retriggersNextPrompt": true
            }],
            "contextWarnings": [{
                "session": "warm",
                "pane": "%3",
                "project": "WarmApp",
                "harness": "codex",
                "model": "gpt-5",
                "tokens": 145000,
                "threshold": 200000,
                "eventId": "ctx-warm-%3-p0",
                "severity": "warn",
                "costMultiplier": 1.5
            }]
        }))
        .unwrap();
        assert_eq!(f.context_alerts.len(), 1);
        let a = &f.context_alerts[0];
        assert_eq!(a.key(), "ctx-demo-%9-p2");
        assert_eq!(a.prompt_seq, 2);
        assert_eq!(a.ignored_count, 1);
        assert!(!a.is_critical());
        let html = context_limit_modal_html(a, false);
        assert!(html.contains("SESIÓN QUEMANDO CUOTA"));
        assert!(html.contains("Ignorado 1 vez"));
        assert!(html.contains("~2.1×"));
        assert!(html.contains("Reiniciar limpia con Handoff (0k)"));
        assert!(html.contains("Solo terminar con Handoff"));
        assert!(html.contains("Terminar sesión y cerrar terminal"));
        assert!(html.contains("data-ctx-action=\"exit-close\""));
        assert!(html.contains("Ignorar SOLO este prompt (3s)"));
        assert!(html.contains("Volverá a salir en el siguiente prompt"));
        assert!(html.contains("data-ctx-action=\"snooze\" disabled"));
        assert!(!html.contains("data-ctx-action=\"dismiss\""), "modal must NOT have a close × button");

        // Preventive amber warning banner (>= 120k) with 3 emoji-free buttons
        assert_eq!(f.context_warnings.len(), 1);
        let banner = context_warning_banner_html(&f.context_warnings, false);
        assert!(banner.contains("cc-ctx-banner warn"));
        assert!(banner.contains("WarmApp"));
        assert!(banner.contains("145k tok"));
        assert!(banner.contains("Handoff ya"));
        assert!(banner.contains("Terminar sesión"));
        assert!(banner.contains("Terminar sesión y cerrar terminal"));
        assert!(banner.contains("data-ctx-banner-handoff"));
        assert!(banner.contains("data-ctx-banner-exit"));
        assert!(banner.contains("data-ctx-banner-exit-close"));

        // Red urgent banner (>= 200k)
        let red_banner = context_warning_banner_html(&f.context_alerts, false);
        assert!(red_banner.contains("cc-ctx-banner urgent"));
        assert!(red_banner.contains("volverá en tu próximo prompt"));

        // Strictly zero emojis in modal, banners, and guard pills
        for piece in [&html, &banner, &red_banner] {
            for emoji in ["⚡", "⚠", "🔴", "✅"] {
                assert!(!piece.contains(emoji), "unexpected emoji {emoji} in {piece}");
            }
        }
    }

    #[test]
    fn guard_health_parses_and_renders_green_svg_check_on_every_card() {
        let f = parse(&json!({
            "now": 100.0,
            "sessions": [
                {
                    "session": "s-ok",
                    "label": "Healthy",
                    "state": "idle",
                    "ts": 90.0,
                    "guardHealth": {"status": "ok", "sleepActive": false, "tokens": 42000, "hubActive": true, "label": "OK 42k"}
                },
                {
                    "session": "s-sleep",
                    "label": "Sleepy",
                    "state": "work",
                    "ts": 95.0,
                    "guardHealth": {"status": "danger", "sleepActive": true, "tokens": 12000, "hubActive": true, "label": "sleep"}
                }
            ]
        }))
        .unwrap();
        assert_eq!(f.sessions[0].guard_health.status, "ok");
        assert_eq!(f.sessions[0].guard_health.label, "OK 42k");
        let card_ok = card_html(&f.sessions[0], f.now, false, false);
        assert!(card_ok.contains("cc-guard-pill guard-ok"), "{card_ok}");
        assert!(card_ok.contains("#3fb950"), "{card_ok}");
        assert!(card_ok.contains("<svg"), "{card_ok}");
        assert!(card_ok.contains("OK 42k"), "{card_ok}");

        assert_eq!(f.sessions[1].guard_health.status, "danger");
        assert!(f.sessions[1].guard_health.sleep_active);
        let card_bad = card_html(&f.sessions[1], f.now, false, false);
        assert!(card_bad.contains("cc-guard-pill guard-danger"), "{card_bad}");
        assert!(card_bad.contains("sleep"), "{card_bad}");
        for emoji in ["⚡", "⚠", "🔴", "✅"] {
            assert!(!card_ok.contains(emoji));
            assert!(!card_bad.contains(emoji));
        }
    }

    /// Static page to eyeball the real CSS (no browser needed to produce it):
    /// `FS_FIXTURE_OUT=/abs/feed.html cargo test -p comandos-web-view session_feed::tests::fixture -- --ignored`
    #[test]
    #[ignore]
    fn fixture() {
        let Ok(out) = std::env::var("FS_FIXTURE_OUT") else {
            return;
        };
        let f = parse(&sample()).unwrap();
        let page_css = include_str!("index_page.css");
        let feed_css = include_str!("../../../dash/workspace.css");
        let tile = |e: &Entry, on: bool, hl: bool| {
            format!(
                "<div class=\"apptab {}{}{}\"><span class=\"dot\" hidden></span><span class=\"lbl\">{}</span><span class=\"mdl\">opus-5</span><span class=\"ws-count\" hidden></span><i class=\"fs-mk\"></i><span class=\"x\">×</span></div>",
                mark_class(mark(e)),
                if on { " on" } else { "" },
                if hl { " fs-hl" } else { "" },
                esc(&e.label)
            )
        };
        let tiles: String = f
            .sessions
            .iter()
            .enumerate()
            .map(|(i, e)| tile(e, i == 0, i == 3))
            .collect();
        let v = View {
            chip: Chip::All,
            day_start: 5_000.0,
            en: false,
            hl: "lola",
            active: "",
            looks: None,
        };
        let page = format!(
            "<!doctype html><html data-feed=\"1\"><head><meta charset=\"utf-8\"><style>{page_css}</style><style>{feed_css}</style><style>body{{display:block;overflow:auto}}.fx{{display:flex;gap:16px;padding:16px;align-items:flex-start}}.fx>div{{position:relative}}.fs-peek{{position:static;width:320px}}</style></head><body class=\"app tabs-rows\"><div id=\"app-navigation\"><div id=\"tabbar\">{tiles}</div></div><div class=\"fx\"><div id=\"command-sidebar\" style=\"width:300px;height:640px;display:flex;flex-direction:column\"><div class=\"cs-tools\"><button type=\"button\" data-flat class=\"tb\"><span class=\"lb\">Archivos</span></button><button type=\"button\" data-flat class=\"tb on\"><span class=\"lb\">Sesiones</span><b class=\"fs-n\">2</b></button></div><div class=\"cs-empty-terms\" style=\"flex:1\"><div class=\"cs-feed\">{}</div></div></div><div class=\"fs-peek\">{}</div><div class=\"fs-peek\">{}</div><div class=\"fs-peek touch\">{}</div></div></body></html>",
            feed_html(&f, &v),
            card_html(&f.sessions[0], f.now, false, false),
            card_html(&f.sessions[3], f.now, false, false),
            card_html(&f.sessions[0], f.now, false, true),
        );
        std::fs::write(out, page).unwrap();
    }
}
