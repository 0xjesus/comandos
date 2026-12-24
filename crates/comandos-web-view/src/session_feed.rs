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

    /// Compact label for the 2B unified right-side chip (`42k`, `148k`, `218k`, `sleep`, `OK`).
    pub fn short_label(&self) -> String {
        if self.sleep_active {
            "sleep".to_owned()
        } else if self.tokens >= 1_000 {
            format!("{}k", self.tokens / 1_000)
        } else {
            "OK".to_owned()
        }
    }

    /// Effective visual severity (`ok`, `warn`, `danger`).
    pub fn severity(&self) -> &'static str {
        if self.sleep_active || self.status == "danger" || self.tokens >= 350_000 {
            "danger"
        } else if self.status == "warn" || self.tokens >= 220_000 {
            "warn"
        } else {
            "ok"
        }
    }

    /// Context saturation percentage relative to 350k heavy-dev threshold.
    pub fn pct_of_200k(&self) -> u32 {
        (((self.tokens as f64 / 350_000.0).clamp(0.0, 1.0)) * 100.0).round() as u32
    }

    /// Vector shield SVG icon for the guard status (zero emojis).
    pub fn shield_svg(&self) -> &'static str {
        match self.severity() {
            "danger" => "<svg width=\"12\" height=\"12\" viewBox=\"0 0 24 24\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"2.3\" stroke-linecap=\"round\" stroke-linejoin=\"round\" aria-hidden=\"true\"><path d=\"M12 3 4 6v6c0 5 3.4 8.7 8 10 4.6-1.3 8-5 8-10V6l-8-3Z\"/><path d=\"m9.5 9.5 5 5M14.5 9.5l-5 5\"/></svg>",
            "warn" => "<svg width=\"12\" height=\"12\" viewBox=\"0 0 24 24\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"2.3\" stroke-linecap=\"round\" stroke-linejoin=\"round\" aria-hidden=\"true\"><path d=\"M12 3 4 6v6c0 5 3.4 8.7 8 10 4.6-1.3 8-5 8-10V6l-8-3Z\"/><path d=\"M12 9v4M12 16h.01\"/></svg>",
            _ => "<svg width=\"12\" height=\"12\" viewBox=\"0 0 24 24\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"2.3\" stroke-linecap=\"round\" stroke-linejoin=\"round\" aria-hidden=\"true\"><path d=\"M12 3 4 6v6c0 5 3.4 8.7 8 10 4.6-1.3 8-5 8-10V6l-8-3Z\"/><path d=\"m9 12 2 2 4-4\"/></svg>",
        }
    }

    /// Zero-emoji descriptive tooltip for the guard health.
    pub fn tooltip(&self, en: bool) -> String {
        let tok_k = self.tokens / 1_000;
        if self.sleep_active {
            if en {
                "Guard alert · sleep process detected".to_owned()
            } else {
                "Alerta Guard · proceso sleep detectado".to_owned()
            }
        } else if self.severity() == "danger" {
            if en {
                format!("Guard alert · heavy context ({tok_k}k / 350k tok)")
            } else {
                format!("Alerta Guard · contexto pesado ({tok_k}k / 350k tok)")
            }
        } else if self.severity() == "warn" {
            if en {
                format!("Guard active · high context ({tok_k}k / 350k tok)")
            } else {
                format!("Guard activo · contexto alto ({tok_k}k / 350k tok)")
            }
        } else if self.tokens >= 1_000 {
            if en {
                format!("Guard active · no sleep · {tok_k}k tok")
            } else {
                format!("Guard activo · sin sleep · {tok_k}k tok")
            }
        } else if en {
            "Guard active · no sleep".to_owned()
        } else {
            "Guard activo · sin sleep".to_owned()
        }
    }
}

/// A split's account: its pane, full alias, short name the tabs show
/// (empty: its tool has a single account), and optional per-pane guard health.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct PaneAccount {
    pub pane: String,
    pub alias: String,
    pub label: String,
    pub guard_health: Option<GuardHealth>,
}

impl Entry {
    /// Per-pane guard health when the feed reported it for `pane`, else the session's.
    pub fn pane_guard_health(&self, pane: Option<&str>) -> &GuardHealth {
        pane.and_then(|p| {
            self.accounts
                .iter()
                .find(|a| a.pane == p)
                .and_then(|a| a.guard_health.as_ref())
        })
        .unwrap_or(&self.guard_health)
    }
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
    /// Handoff/exit jobs by pane, running or just finished. An old server does not send
    /// the field: empty.
    pub handoff_jobs: Vec<crate::handoff_job::HandoffJob>,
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
                        guard_health: p.get("guardHealth").map(|gh| GuardHealth::parse(Some(gh))),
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
                let threshold = a.get("threshold").and_then(Value::as_u64).unwrap_or(350_000);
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
        handoff_jobs: crate::handoff_job::parse_list(v.get("handoffJobs")),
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

/// Renders the compact vector SVG guard health pill for sidebar feed rows (zero emojis).
pub fn guard_pill_html(g: &GuardHealth, en: bool) -> String {
    let (cls, color, bg, border) = match g.severity() {
        "danger" => (
            "guard-danger",
            "#FF5C6C",
            "rgba(255,92,108,.16)",
            "rgba(255,92,108,.55)",
        ),
        "warn" => (
            "guard-warn",
            "#FFAE1A",
            "rgba(255,174,26,.14)",
            "rgba(255,174,26,.50)",
        ),
        _ => (
            "guard-ok",
            "#3fb950",
            "rgba(63,185,80,.14)",
            "rgba(63,185,80,.48)",
        ),
    };
    let svg = g.shield_svg();
    let tip = g.tooltip(en);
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

const USER_SVG_2B: &str = "<svg width=\"11\" height=\"11\" viewBox=\"0 0 24 24\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"2\" stroke-linecap=\"round\" stroke-linejoin=\"round\" aria-hidden=\"true\"><circle cx=\"12\" cy=\"8\" r=\"4\"/><path d=\"M4 21a8 8 0 0 1 16 0\"/></svg>";

/// Entrega 2 (2B · Fusionado en el Chip Derecho): merges `guardHealth` (shield SVG + 42k/sleep)
/// directly into the right-side account/MCP chip with a thin vertical divider and status-tinted border.
pub fn unified_guard_chip_html(
    g: &GuardHealth,
    account: &str,
    mcp_summary: &str,
    pane: &str,
    harness: &str,
    open: bool,
    en: bool,
) -> String {
    let st = g.severity();
    let short = g.short_label();
    let tip = g.tooltip(en);
    let open_cls = if open { " open" } else { "" };
    let acct_part = if account.is_empty() {
        String::new()
    } else {
        format!("{USER_SVG_2B}<em>{}</em>", esc(account))
    };
    let mcp_part = if mcp_summary.is_empty() {
        String::new()
    } else if account.is_empty() {
        format!("<small>{}</small>", esc(mcp_summary))
    } else {
        format!("<small>· {}</small>", esc(mcp_summary))
    };
    format!(
        "<button type=\"button\" class=\"cv-chip-2b st-{st}{open_cls}\" data-cv-guard-pop=\"1\" \
         data-pane=\"{}\" data-harness=\"{}\" aria-expanded=\"{open}\" title=\"{}\">\
         <span class=\"cv-ub-seg {st}\">{}<span>{}</span></span>{acct_part}{mcp_part}</button>",
        esc(pane),
        esc(harness),
        esc(&tip),
        g.shield_svg(),
        esc(&short),
    )
}

/// What the pane's handoff job asks of the 2B popover.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct PopoverJob {
    /// A job is running on the pane (or its POST is out): Handoff, Terminar and Cerrar
    /// are disabled.
    pub locked: bool,
    /// The server refused with `busy_children`: Handoff becomes «Forzar handoff».
    pub force: bool,
    /// The pane's job in error (its id; empty: none): the popover offers the same actions
    /// as the pane strip, which it may cover on a phone.
    pub error_job: String,
    pub retry: bool,
    pub force_close: bool,
}

/// Entrega 2 (2B Popover): detail panel opened by clicking the unified right-side chip.
/// Shows Guard status (`sleep`, tokens `Xk/200k`, hook/hub) + emoji-free Terminar sesión (`/exit`)
/// and Terminar sesión y cerrar terminal (2-click inline micro-confirm) + inline status feedback.
#[allow(clippy::too_many_arguments)]
pub fn guard_popover_html(
    g: &GuardHealth,
    session: &str,
    pane: &str,
    harness: &str,
    account: &str,
    mcp_detail: &str,
    armed_close: bool,
    status_msg: Option<(&str, bool)>,
    job: PopoverJob,
    en: bool,
) -> String {
    let st = g.severity();
    let off = if job.locked { " disabled" } else { "" };
    let k = g.tokens / 1_000;
    let pct = g.pct_of_200k();
    let sleep_val = if g.sleep_active {
        if en { "Detected" } else { "Detectado" }
    } else if en {
        "None"
    } else {
        "Ninguno"
    };
    let sleep_cls = if g.sleep_active { "danger" } else { "ok" };
    let hook_val = if en { "Active" } else { "Activo" };
    let hub_val = if !mcp_detail.is_empty() {
        mcp_detail
    } else if g.hub_active {
        if en { "Active" } else { "Activo" }
    } else if en {
        "Inactive"
    } else {
        "Inactivo"
    };
    let hub_cls = if g.hub_active { "ok" } else { "warn" };
    let k_sleep = if en { "Sleep processes" } else { "Procesos sleep" };
    let k_ctx = if en { "Context" } else { "Contexto" };
    let k_hook = "Hook context-guard";
    let k_hub = "Hub MCP / Skills";
    let acct_row = if account.is_empty() {
        String::new()
    } else {
        let lbl = if en { "Account" } else { "Cuenta" };
        format!(
            "<div class=\"cv-pop-row\"><span class=\"k\">{lbl}</span><span class=\"v\">{}</span></div>",
            esc(account)
        )
    };
    let ext_btn = if !harness.is_empty() && !pane.is_empty() {
        let lbl = if en { "Open MCPs & Skills" } else { "Ver MCPs y Skills" };
        format!(
            "<button type=\"button\" class=\"cv-pbtn\" data-cv-ext=\"{}\" data-cv-h=\"{}\"><span>{lbl}</span><span class=\"cv-pbtn-sub\">Panel</span></button>",
            esc(pane),
            esc(harness),
        )
    } else {
        String::new()
    };
    let handoff_btn = if !harness.is_empty() && !pane.is_empty() {
        let lbl = if en { "Handoff & open clean session" } else { "Handoff y abrir sesión limpia" };
        let sub = if st != "ok" {
            if en { "recommended" } else { "recomendado" }
        } else {
            "0k"
        };
        let cls = if st != "ok" { "cv-pbtn pri" } else { "cv-pbtn" };
        if job.force && !job.locked {
            let lbl = if en { "Force handoff" } else { "Forzar handoff" };
            let sub = if en { "tasks running" } else { "hay tareas en curso" };
            format!(
                "<button type=\"button\" class=\"cv-pbtn dng\" data-gp-action=\"force\" data-session=\"{}\" data-pane=\"{}\"><span>{lbl}</span><span class=\"cv-pbtn-sub\">{sub}</span></button>",
                esc(session),
                esc(pane),
            )
        } else {
            format!(
                "<button type=\"button\" class=\"{cls}\" data-gp-action=\"reopen\" data-session=\"{}\" data-pane=\"{}\"{off}><span>{lbl}</span><span class=\"cv-pbtn-sub\">{sub}</span></button>",
                esc(session),
                esc(pane),
            )
        }
    } else {
        String::new()
    };
    let exit_lbl = if en { "End session" } else { "Terminar sesión" };
    let close_row = if armed_close {
        let confirm = if en { "Close terminal? Confirm" } else { "¿Cerrar terminal? Confirmar" };
        let cancel = if en { "Cancel" } else { "Cancelar" };
        format!(
            "<div class=\"cv-pop-confirm\">\
             <button type=\"button\" class=\"cv-pbtn arm\" data-gp-action=\"confirm-close\" data-session=\"{}\" data-pane=\"{}\"{off}>{confirm}</button>\
             <button type=\"button\" class=\"cv-pbtn\" data-gp-action=\"cancel-close\">{cancel}</button>\
             </div>",
            esc(session),
            esc(pane),
        )
    } else {
        let lbl = if en {
            "End session & close terminal"
        } else {
            "Terminar sesión y cerrar terminal"
        };
        let hint = if en { "2 clicks" } else { "2 clics" };
        format!(
            "<button type=\"button\" class=\"cv-pbtn dng\" data-gp-action=\"arm-close\" data-session=\"{}\" data-pane=\"{}\"{off}><span>{lbl}</span><span class=\"cv-pbtn-sub\">{hint}</span></button>",
            esc(session),
            esc(pane),
        )
    };
    let status_html = match status_msg {
        Some((msg, is_err)) if !msg.is_empty() => format!(
            "<div class=\"cv-pop-status{}\" role=\"status\">{}</div>",
            if is_err { " err" } else { "" },
            esc(msg)
        ),
        _ => String::new(),
    };
    // The job in error: Reintentar / Forzar cierre (only when offered) / Cerrar aviso.
    let status_html = if job.error_job.is_empty() {
        status_html
    } else {
        let act = |action: &str, cls: &str, es: &str, english: &str| {
            format!(
                "<button type=\"button\" class=\"cv-pbtn{cls}\" data-gp-action=\"{action}\" data-session=\"{}\" data-pane=\"{}\" data-job=\"{}\"{off}><span>{}</span></button>",
                esc(session),
                esc(pane),
                esc(&job.error_job),
                if en { english } else { es },
            )
        };
        let mut acts = String::new();
        if job.retry {
            acts.push_str(&act("job-retry", " pri", "Reintentar", "Retry"));
        }
        if job.force_close {
            acts.push_str(&act("job-force_close", " dng", "Forzar cierre", "Force close"));
        }
        acts.push_str(&act("job-dismiss", "", "Cerrar aviso", "Dismiss"));
        format!("{status_html}<div class=\"cv-pop-acts\">{acts}</div>")
    };
    format!(
        "<div class=\"cv-guard-pop\" role=\"dialog\" aria-label=\"Guard\" data-cv-guard-dialog=\"1\">\
         <div class=\"cv-pop-head\"><span>Guard</span><span class=\"cv-pop-badge {st}\">{}<span>{}</span></span></div>\
         <div class=\"cv-pop-rows\">\
           <div class=\"cv-pop-row\"><span class=\"k\">{k_sleep}</span><span class=\"v {sleep_cls}\">{sleep_val}</span></div>\
           <div class=\"cv-pop-row\"><span class=\"k\">{k_ctx}</span><span class=\"v {st}\">{k}k / 350k ({pct}%)</span></div>\
           <div class=\"cv-pop-row\"><span class=\"k\">{k_hook}</span><span class=\"v ok\">{hook_val}</span></div>\
           <div class=\"cv-pop-row\"><span class=\"k\">{k_hub}</span><span class=\"v {hub_cls}\">{}</span></div>\
           {acct_row}\
         </div>\
         <div class=\"cv-pop-sep\"></div>\
         <div class=\"cv-pop-acts\">\
           {handoff_btn}\
           {ext_btn}\
           <button type=\"button\" class=\"cv-pbtn\" data-gp-action=\"exit\" data-session=\"{}\" data-pane=\"{}\"{off}><span>{exit_lbl}</span><span class=\"cv-pbtn-sub\">/exit</span></button>\
           {close_row}\
         </div>\
         {status_html}\
         </div>",
        g.shield_svg(),
        esc(&g.short_label()),
        esc(&hub_val),
        esc(session),
        esc(pane),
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

/// Active pane-scoped guard alert for Entrega 3 (3E · Guardia de Pane Plegable).
#[derive(Clone, Debug, Default, PartialEq)]
pub struct PaneGuardAlert {
    pub session: String,
    pub pane: String,
    pub project: String,
    pub model: String,
    pub tokens: u64,
    pub threshold: u64,
    pub event_id: String,
    pub prompt_seq: u64,
    pub ignored_count: u32,
    pub cost_multiplier: f64,
    pub sleep_active: bool,
    /// `true` for `>=200k` or `sleep` (starts expanded as pane veil, foldable to 28px strip).
    /// `false` for `>=120k` warn (starts folded as 28px top strip).
    pub is_danger: bool,
}

impl PaneGuardAlert {
    /// Stable per-prompt key so folding lasts only until the next prompt if still `>=200k`.
    pub fn key(&self) -> String {
        if !self.event_id.is_empty() {
            self.event_id.clone()
        } else if self.sleep_active {
            format!("sleep|{}|{}|p{}", self.session, self.pane, self.prompt_seq)
        } else {
            format!("{}|{}|p{}", self.session, self.pane, self.prompt_seq)
        }
    }

    pub fn from_context_alert(a: &ContextAlert, _sleep_active: bool) -> Self {
        let is_danger = a.is_high_or_critical();
        Self {
            session: a.session.clone(),
            pane: a.pane.clone(),
            project: a.project.clone(),
            model: a.model.clone(),
            tokens: a.tokens,
            threshold: a.threshold.max(350_000),
            event_id: a.event_id.clone(),
            prompt_seq: a.prompt_seq,
            ignored_count: a.ignored_count,
            cost_multiplier: a.effective_multiplier(),
            sleep_active: false,
            is_danger,
        }
    }

    pub fn from_guard_health(e: &Entry, pane: &str, g: &GuardHealth) -> Option<Self> {
        let sev = g.severity();
        if sev == "ok" {
            return None;
        }
        let mult = ((g.tokens as f64 / 100_000.0).max(1.0) * 10.0).round() / 10.0;
        Some(Self {
            session: e.session.clone(),
            pane: if pane.is_empty() {
                e.pane.clone()
            } else {
                pane.to_owned()
            },
            project: e.label.clone(),
            model: e.model.clone(),
            tokens: g.tokens,
            threshold: 350_000,
            event_id: String::new(),
            prompt_seq: 0,
            ignored_count: 0,
            cost_multiplier: mult,
            sleep_active: false,
            is_danger: false,
        })
    }

    pub fn saturation_pct(&self) -> u32 {
        let denom = self.threshold.max(350_000) as f64;
        (((self.tokens as f64 / denom).clamp(0.0, 1.0)) * 100.0).round() as u32
    }

    pub fn shield_svg(&self) -> &'static str {
        let g = GuardHealth {
            status: if self.is_danger { "danger" } else { "warn" }.into(),
            sleep_active: self.sleep_active,
            tokens: self.tokens,
            hub_active: true,
            label: String::new(),
        };
        g.shield_svg()
    }
}

/// Resolves the highest-priority `PaneGuardAlert` for the currently active session/pane.
pub fn active_pane_guard(
    feed: &Feed,
    session: &str,
    pane: Option<&str>,
) -> Option<PaneGuardAlert> {
    if session.is_empty() {
        return None;
    }
    let entry = feed.sessions.iter().find(|e| e.session == session);
    let sleep_active = entry
        .map(|e| e.pane_guard_health(pane).sleep_active)
        .unwrap_or(false);
    let matches_target = |a: &ContextAlert| {
        a.session == session && pane.is_none_or(|p| p.is_empty() || a.pane == p)
    };
    if let Some(a) = feed
        .context_alerts
        .iter()
        .find(|a| matches_target(a))
        .or_else(|| feed.context_alerts.iter().find(|a| a.session == session))
    {
        return Some(PaneGuardAlert::from_context_alert(a, sleep_active));
    }
    if let Some(e) = entry {
        let gh = e.pane_guard_health(pane);
        if !gh.sleep_active && gh.severity() == "danger" {
            return PaneGuardAlert::from_guard_health(e, pane.unwrap_or(&e.pane), gh);
        }
    }
    if let Some(w) = feed
        .context_warnings
        .iter()
        .find(|a| matches_target(a))
        .or_else(|| feed.context_warnings.iter().find(|a| a.session == session))
    {
        return Some(PaneGuardAlert::from_context_alert(w, false));
    }
    entry.and_then(|e| {
        let gh = e.pane_guard_health(pane);
        if gh.sleep_active && gh.tokens < 220_000 {
            return None;
        }
        PaneGuardAlert::from_guard_health(e, pane.unwrap_or(&e.pane), gh)
    })
}

/// Entrega 3 (3E · Guardia de Pane Plegable):
/// - Scoped ONLY to the affected pane/chat container (`#term-area`), NEVER full-screen.
/// - `>=120k` starts folded as a slim 28px top strip.
/// - `>=200k` or `sleep` renders a translucent pane veil with «Ver terminal (plegar arriba)»
///   that folds into the 28px top strip (and re-expands on the next prompt if still `>=200k`).
/// - Every action button shows immediate inline status feedback (zero emojis).
pub fn pane_guard_html(
    alert: &PaneGuardAlert,
    folded: bool,
    armed_close: bool,
    status_msg: Option<(&str, bool)>,
    en: bool,
) -> String {
    let sev = if alert.is_danger { "danger" } else { "warn" };
    let tok_k = alert.tokens / 1_000;
    let mult = alert.cost_multiplier.max(1.0);
    let key_esc = esc(&alert.key());
    let sess_esc = esc(&alert.session);
    let pane_esc = esc(&alert.pane);
    let svg = alert.shield_svg();
    let status_html = match status_msg {
        Some((msg, is_err)) if !msg.is_empty() => format!(
            "<div class=\"cc-pg-status{}\" role=\"status\">{}</div>",
            if is_err { " err" } else { "" },
            esc(msg)
        ),
        _ => String::new(),
    };

    if folded || !alert.is_danger {
        let summary = if alert.sleep_active {
            if en {
                format!("{} · active sleep process", esc(&alert.project))
            } else {
                format!("{} · proceso sleep activo", esc(&alert.project))
            }
        } else if alert.is_danger {
            if en {
                format!(
                    "{} · {tok_k}k / 350k (~{mult:.1}×) · re-expands on next prompt",
                    esc(&alert.project)
                )
            } else {
                format!(
                    "{} · {tok_k}k / 350k (~{mult:.1}×) · volverá en el siguiente prompt",
                    esc(&alert.project)
                )
            }
        } else if en {
            format!(
                "{} · {tok_k}k / 350k (~{mult:.1}×) · prepare Handoff",
                esc(&alert.project)
            )
        } else {
            format!(
                "{} · {tok_k}k / 350k (~{mult:.1}×) · prepara Handoff",
                esc(&alert.project)
            )
        };
        let expand_btn = if alert.is_danger {
            let lbl = if en { "Expand" } else { "Expandir" };
            format!(
                "<button type=\"button\" class=\"cc-pg-btn\" data-pg-action=\"unfold\">{lbl}</button>"
            )
        } else {
            String::new()
        };
        let btn_handoff = if en { "Handoff" } else { "Handoff" };
        let btn_exit = if en { "End session" } else { "Terminar sesión" };
        let close_btns = if armed_close {
            let ok_lbl = if en { "Confirm close" } else { "Confirmar cierre" };
            let no_lbl = if en { "Cancel" } else { "No" };
            format!(
                "<button type=\"button\" class=\"cc-pg-btn arm\" data-pg-action=\"confirm-close\" data-session=\"{sess_esc}\" data-pane=\"{pane_esc}\">{ok_lbl}</button>\
                 <button type=\"button\" class=\"cc-pg-btn\" data-pg-action=\"cancel-close\">{no_lbl}</button>"
            )
        } else {
            let lbl = if en { "Close terminal" } else { "Cerrar terminal" };
            format!(
                "<button type=\"button\" class=\"cc-pg-btn dng\" data-pg-action=\"arm-close\" data-session=\"{sess_esc}\" data-pane=\"{pane_esc}\">{lbl}</button>"
            )
        };
        return format!(
            "<div class=\"cc-pg-strip {sev}\" role=\"status\" data-pg-key=\"{key_esc}\" data-pg-folded=\"1\">\
               <div class=\"cc-pg-strip-row\">\
                 <span class=\"cc-pg-ic {sev}\">{svg}</span>\
                 <span class=\"cc-pg-txt\">{summary}</span>\
                 <div class=\"cc-pg-acts\">\
                   {expand_btn}\
                   <button type=\"button\" class=\"cc-pg-btn pri\" data-pg-action=\"reopen\" data-session=\"{sess_esc}\" data-pane=\"{pane_esc}\" title=\"{}\">{btn_handoff}</button>\
                   <button type=\"button\" class=\"cc-pg-btn\" data-pg-action=\"exit\" data-session=\"{sess_esc}\" data-pane=\"{pane_esc}\">{btn_exit}</button>\
                   {close_btns}\
                 </div>\
               </div>\
               {status_html}\
             </div>",
            if en {
                "Handoff and open clean session"
            } else {
                "Handoff y abrir sesión limpia"
            }
        );
    }

    let badge_lbl = if alert.sleep_active {
        if en { "ACTIVE SLEEP" } else { "SLEEP ACTIVO" }
    } else if en {
        "LIMIT >=200K"
    } else {
        "LÍMITE >=200K"
    };
    let fold_lbl = if en {
        "View terminal (fold top)"
    } else {
        "Ver terminal (plegar arriba)"
    };
    let model_part = if alert.model.is_empty() {
        String::new()
    } else {
        format!(" · {}", esc(&alert.model))
    };
    let desc = if alert.sleep_active {
        if en {
            "Active sleep process detected in this pane. Only this pane is guarded; other sessions remain free.".to_owned()
        } else {
            "Proceso sleep activo detectado en este pane. Solo protege este pane; las demás sesiones siguen libres.".to_owned()
        }
    } else if en {
        format!(
            "Context reached {tok_k}k / 350k tokens (~{mult:.1}× cost per turn). Only this pane is guarded; other sessions remain free."
        )
    } else {
        format!(
            "El contexto llegó a {tok_k}k / 350k tokens (~{mult:.1}× por turno). Solo protege este pane; las demás sesiones siguen libres."
        )
    };
    let sat_pct = alert.saturation_pct();
    let btn_reopen = if en {
        "Handoff & open clean session"
    } else {
        "Handoff y abrir sesión limpia"
    };
    let btn_exit = if en {
        "End session (/exit)"
    } else {
        "Terminar sesión (/exit)"
    };
    let close_btn = if armed_close {
        let confirm = if en { "Close terminal? Confirm" } else { "¿Cerrar terminal? Confirmar" };
        let cancel = if en { "Cancel" } else { "Cancelar" };
        format!(
            "<button type=\"button\" class=\"cc-pg-btn arm\" data-pg-action=\"confirm-close\" data-session=\"{sess_esc}\" data-pane=\"{pane_esc}\">{confirm}</button>\
             <button type=\"button\" class=\"cc-pg-btn\" data-pg-action=\"cancel-close\">{cancel}</button>"
        )
    } else {
        let lbl = if en {
            "End & close terminal"
        } else {
            "Terminar y cerrar terminal"
        };
        format!(
            "<button type=\"button\" class=\"cc-pg-btn dng\" data-pg-action=\"arm-close\" data-session=\"{sess_esc}\" data-pane=\"{pane_esc}\">{lbl}</button>"
        )
    };
    format!(
        "<div class=\"cc-pg-veil\" role=\"region\" aria-label=\"{badge_lbl}\" data-pg-key=\"{key_esc}\" data-pg-folded=\"0\">\
           <div class=\"cc-pg-card {sev}\">\
             <div class=\"cc-pg-card-hd\">\
               <span class=\"cc-pg-badge {sev}\">{svg}<span>{badge_lbl}</span></span>\
               <button type=\"button\" class=\"cc-pg-btn\" data-pg-action=\"fold\">{fold_lbl}</button>\
             </div>\
             <div class=\"cc-pg-title\"><b>{}</b><span>{model_part}</span></div>\
             <div class=\"cc-pg-meter\">\
               <div class=\"cc-pg-track\"><div class=\"cc-pg-fill {sev}\" style=\"width:{sat_pct}%\"></div></div>\
               <div class=\"cc-pg-cap\"><span>{} {}</span><span>{tok_k}k / 350k · ~{mult:.1}×</span></div>\
             </div>\
             <p class=\"cc-pg-desc\">{desc}</p>\
             <div class=\"cc-pg-card-acts\">\
               <button type=\"button\" class=\"cc-pg-btn pri full\" data-pg-action=\"reopen\" data-session=\"{sess_esc}\" data-pane=\"{pane_esc}\">{btn_reopen}</button>\
               <div class=\"cc-pg-row-acts\">\
                 <button type=\"button\" class=\"cc-pg-btn\" data-pg-action=\"exit\" data-session=\"{sess_esc}\" data-pane=\"{pane_esc}\">{btn_exit}</button>\
                 {close_btn}\
               </div>\
             </div>\
             {status_html}\
           </div>\
         </div>",
        esc(&alert.project),
        sess_esc,
        pane_esc,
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
        // `handoffJobs`: an old server does not send it (empty); a new one lists jobs by pane.
        assert!(f.handoff_jobs.is_empty());
        let with_jobs = parse(&json!({"sessions":[], "handoffJobs":[
            {"id":"j1","kind":"handoff","session":"s","pane":"%4","phase":"saving",
             "phases":["preparing","saving","closing","cleaning","done"],"step":2,"seq":3},
            {"id":"broken"}
        ]}))
        .unwrap();
        assert_eq!(with_jobs.handoff_jobs.len(), 1);
        assert_eq!(with_jobs.handoff_jobs[0].key(), "s|%4");
        assert!(parse(&json!({"sessions":[], "handoffJobs":null})).unwrap().handoff_jobs.is_empty());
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
    fn pane_guard_3e_and_unified_chip_2b_render_cleanly_without_emojis() {
        let f = parse(&json!({
            "now": 10.0,
            "sessions": [
                {
                    "session": "demo",
                    "label": "Demo",
                    "state": "work",
                    "pane": "%9",
                    "model": "claude-opus-5-5",
                    "guardHealth": {"status": "danger", "sleepActive": false, "tokens": 212000, "hubActive": true, "label": "212k"}
                },
                {
                    "session": "warm",
                    "label": "WarmApp",
                    "state": "idle",
                    "pane": "%3",
                    "guardHealth": {"status": "warn", "sleepActive": false, "tokens": 145000, "hubActive": true, "label": "145k"}
                }
            ],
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

        // 3E danger (>=200k): starts expanded as pane veil with fold button
        let danger = active_pane_guard(&f, "demo", Some("%9")).unwrap();
        assert!(danger.is_danger);
        assert_eq!(danger.key(), "ctx-demo-%9-p2");
        let veil = pane_guard_html(&danger, false, false, Some(("Ejecutando...", false)), false);
        assert!(veil.contains("cc-pg-veil"));
        assert!(veil.contains("Ver terminal (plegar arriba)"));
        assert!(veil.contains("data-pg-action=\"fold\""));
        assert!(veil.contains("Handoff y abrir sesión limpia"));
        assert!(veil.contains("Terminar sesión (/exit)"));
        assert!(veil.contains("Terminar y cerrar terminal"));
        assert!(veil.contains("Ejecutando..."));

        // 3E folded danger: 28px top strip with Expandir button
        let folded_danger = pane_guard_html(&danger, true, true, Some(("Error HTTP 500", true)), false);
        assert!(folded_danger.contains("cc-pg-strip danger"));
        assert!(folded_danger.contains("Expandir"));
        assert!(folded_danger.contains("Confirmar cierre"));
        assert!(folded_danger.contains("Error HTTP 500"));

        // 3E warn (>=120k): always renders slim top strip (even when folded=false)
        let warn = active_pane_guard(&f, "warm", Some("%3")).unwrap();
        assert!(!warn.is_danger);
        let strip = pane_guard_html(&warn, false, false, None, false);
        assert!(strip.contains("cc-pg-strip warn"));
        assert!(strip.contains("WarmApp"));
        assert!(strip.contains("145k / 350k"));
        assert!(!strip.contains("cc-pg-veil"));

        // 2B unified right-side chip & popover
        let g = &f.sessions[0].guard_health;
        let chip = unified_guard_chip_html(g, "main", "41/57 MCP · 76 sk", "%9", "claude", false, false);
        assert!(chip.contains("cv-chip-2b st-danger"));
        assert!(chip.contains("cv-ub-seg danger"));
        assert!(chip.contains("<span>212k</span>"));
        assert!(chip.contains("<em>main</em>"));
        assert!(chip.contains("41/57 MCP"));

        let pop = guard_popover_html(g, "demo", "%9", "claude", "main", "41/57 · 76 skills", false, Some(("Ejecutando...", false)), PopoverJob::default(), false);
        assert!(!pop.contains(" disabled"), "no job: every button works");
        assert!(pop.contains("data-gp-action=\"reopen\""));
        // A job on the pane: Handoff, Terminar and Cerrar are disabled and show its step.
        let locked = guard_popover_html(g, "demo", "%9", "claude", "main", "", true, Some(("Handoff · paso 3 de 7 · Cerrando sesión anterior", false)), PopoverJob { locked: true, ..PopoverJob::default() }, false);
        assert_eq!(locked.matches(" disabled>").count(), 3, "handoff, exit and confirm-close");
        assert!(locked.contains("Handoff · paso 3 de 7 · Cerrando sesión anterior"));
        let locked_idle = guard_popover_html(g, "demo", "%9", "claude", "main", "", false, None, PopoverJob { locked: true, force: true, ..PopoverJob::default() }, false);
        assert_eq!(locked_idle.matches(" disabled>").count(), 3, "handoff, exit and arm-close");
        assert!(!locked_idle.contains("data-gp-action=\"force\""), "never forced while a job runs");
        // `busy_children`: Handoff becomes «Forzar handoff».
        let force = guard_popover_html(g, "demo", "%9", "claude", "main", "", false, Some(("El agente tiene tareas activas: cargo", true)), PopoverJob { force: true, ..PopoverJob::default() }, false);
        assert!(force.contains("data-gp-action=\"force\"") && force.contains("Forzar handoff"));
        // A job in error: the popover carries the strip's actions (only the offered ones).
        let failed = guard_popover_html(g, "demo", "%9", "claude", "main", "", false, Some(("Handoff · Error: no cerró", true)), PopoverJob { error_job: "j-1".into(), retry: true, ..PopoverJob::default() }, false);
        assert!(failed.contains("data-gp-action=\"job-retry\"") && failed.contains("data-job=\"j-1\""));
        assert!(failed.contains("data-gp-action=\"job-dismiss\"") && failed.contains(">Cerrar aviso<"));
        assert!(!failed.contains("job-force_close"), "only when the server offers it");
        assert!(!pop.contains("job-dismiss"));
        assert!(!force.contains("data-gp-action=\"reopen\""));
        assert!(pop.contains("cv-guard-pop"));
        assert!(pop.contains("212k / 350k (61%)"));
        assert!(pop.contains("Terminar sesión"));
        assert!(pop.contains("Terminar sesión y cerrar terminal"));
        assert!(pop.contains("Ejecutando..."));

        // Strictly zero emojis in all rendered outputs
        for piece in [&veil, &folded_danger, &strip, &chip, &pop] {
            for emoji in ["⚡", "⚠", "🔴", "✅", "🛡", "🟢", "🟡", "🔥"] {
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
