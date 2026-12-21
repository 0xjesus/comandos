//! «Ficha viva» (design/ficha-viva-spec.md): `GET /session-feed` → K5 tile state,
//! the hover preview text, the digits a preview may answer and when to mark seen.
//! Pure logic; GTK lives in `ui::feed_preview` and `ui::app_feed`.
use serde_json::Value;
use std::collections::BTreeMap;

/// Every class the K5 tile can carry; removed before the current ones are added.
pub const K5_CLASSES: [&str; 4] = ["k5-ask", "k5-unread", "k5-work", "k5-quiet"];
/// Linked hover with the web feed row.
pub const HIGHLIGHT_CLASS: &str = "k5-hl";
/// The marker slot is always reserved, so a state change never moves the text.
pub const MARKER_SIZE: i32 = 9;
/// Hover preview geometry and timing (B4).
pub const PREVIEW_WIDTH: i32 = 320;
pub const PREVIEW_GAP: i32 = 6;
pub const PREVIEW_DELAY_MS: u64 = 350;
pub const PREVIEW_GRACE_MS: u64 = 150;
/// Same pause as `comandos_notifyd::actions::CHOOSE_DELAY` between digit and Enter.
pub const CHOOSE_ENTER_MS: u64 = 250;
/// One full turn of the working ring.
pub const RING_TURN_SECS: f64 = 1.1;
/// Consecutive failed polls after which the tiles go back to today's look.
pub const FEED_FAILURES_TO_CLEAR: u32 = 3;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FeedState {
    Ask,
    Limit,
    Work,
    Idle,
}
impl FeedState {
    pub fn parse(raw: &str) -> Self {
        match raw {
            "ask" => Self::Ask,
            "limit" => Self::Limit,
            "work" => Self::Work,
            _ => Self::Idle,
        }
    }
    /// «Te espera»: a numbered menu or a usage-limit text on screen.
    pub fn waits(self) -> bool {
        matches!(self, Self::Ask | Self::Limit)
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AskOption {
    pub key: String,
    pub label: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Ask {
    pub question: String,
    pub options: Vec<AskOption>,
}

#[derive(Debug, Clone, PartialEq)]
pub struct FeedEntry {
    pub session: String,
    pub label: String,
    pub state: FeedState,
    pub unread: bool,
    pub ts: f64,
    pub seen: f64,
    pub pane: String,
    pub panes: u64,
    pub agent: String,
    pub model: String,
    pub prompt: String,
    pub reply: String,
    pub ask: Option<Ask>,
    /// Every agent pane of the session (`paneList`), for the focus shelf.
    pub pane_list: Vec<PaneFeed>,
    /// Since when it works (epoch seconds, 0 when it does not): «cuánto lleva».
    pub work_since: f64,
}

#[derive(Debug, Clone, PartialEq)]
pub struct PaneFeed {
    pub pane: String,
    pub state: FeedState,
    pub ts: f64,
    pub agent: String,
    pub model: String,
    pub account: String,
    /// The account as the tabs name it («signara»); empty: not worth showing.
    pub account_label: String,
    pub reply: String,
    /// Live `guardHealth` from `/session-feed` (when present).
    pub guard_health: Option<Value>,
}

#[derive(Debug, Clone, PartialEq)]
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
    pub sleep_active: bool,
}

fn parse_context_alerts(value: Option<&Value>) -> Vec<ContextAlert> {
    value
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter_map(|item| {
            let session = text(item, "session");
            let pane = text(item, "pane");
            if session.is_empty() || !valid_pane(&pane) {
                return None;
            }
            Some(ContextAlert {
                session,
                pane,
                project: text(item, "project"),
                harness: text(item, "harness"),
                model: text(item, "model"),
                tokens: item.get("tokens").and_then(Value::as_u64).unwrap_or(0),
                threshold: item.get("threshold").and_then(Value::as_u64).unwrap_or(350_000),
                event_id: text(item, "eventId"),
                severity: text(item, "severity"),
                prompt_seq: item.get("promptSeq").and_then(Value::as_u64).unwrap_or(0),
                ignored_count: item.get("ignoredCount").and_then(Value::as_u64).unwrap_or(0) as u32,
                cost_multiplier: item
                    .get("costMultiplier")
                    .and_then(Value::as_f64)
                    .unwrap_or(1.0),
                sleep_active: item
                    .get("sleepActive")
                    .and_then(Value::as_bool)
                    .unwrap_or(false),
            })
        })
        .collect()
}

fn parse_panes(value: Option<&Value>) -> Vec<PaneFeed> {
    value
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .take(32)
        .filter_map(|p| {
            let pane = text(p, "pane");
            valid_pane(&pane).then(|| PaneFeed {
                state: FeedState::parse(p.get("state").and_then(Value::as_str).unwrap_or("")),
                ts: number(p, "ts"),
                agent: text(p, "agent"),
                model: text(p, "model"),
                account: text(p, "account"),
                account_label: text(p, "accountLabel"),
                reply: text(p, "reply"),
                guard_health: p.get("guardHealth").cloned().filter(Value::is_object),
                pane,
            })
        })
        .collect()
}

#[derive(Debug, Clone, PartialEq, Default)]
pub struct Feed {
    pub now: f64,
    pub sessions: BTreeMap<String, FeedEntry>,
    pub context_alerts: Vec<ContextAlert>,
    pub context_warnings: Vec<ContextAlert>,
}

/// Visual mode of the 3E foldable pane guard.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum GuardMode {
    FoldedBar,
    ExpandedVeil,
}

/// Severity of the 3E pane guard.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum GuardSeverity {
    Warn,
    Danger,
}

/// Per-pane (`session|pane`) fold/re-expand tracking for 3E.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct PaneGuardState {
    pub folded: bool,
    pub last_prompt_seq: u64,
    pub last_event_id: String,
    pub last_sleep: bool,
}

/// Resolved presentation model for the 3E pane guard on a single pane.
#[derive(Debug, Clone, PartialEq)]
pub struct PaneGuardView {
    pub mode: GuardMode,
    pub severity: GuardSeverity,
    pub is_sleep: bool,
    pub tokens: u64,
    pub threshold: u64,
    pub cost_multiplier: f64,
    pub ignored_count: u32,
    pub project: String,
    pub model: String,
    pub badge_text: String,
    pub summary_line: String,
}

/// Resolves 3E Guardia de Pane state for one pane:
/// - Active `contextAlert` (`>=200k`) or `sleep_active`: starts expanded (`ExpandedVeil`),
///   can be folded to a 28px bar (`FoldedBar`), and automatically re-expands if a new
///   prompt fires (`prompt_seq` increases or `event_id` changes) or `sleep_active` turns on.
/// - Active `contextWarning` (`>=120k`, `<200k`): always renders in non-blocking `FoldedBar`.
/// - Otherwise returns `None` and resets fold state.
pub fn resolve_pane_guard(
    alert: Option<&ContextAlert>,
    warning: Option<&ContextAlert>,
    sleep_active: bool,
    fallback_tokens: u64,
    fallback_title: &str,
    state: &mut PaneGuardState,
    english: bool,
) -> Option<PaneGuardView> {
    if alert.is_some() || sleep_active {
        let is_sleep = sleep_active || alert.is_some_and(|a| a.sleep_active);
        let prompt_seq = alert.map_or(0, |a| a.prompt_seq);
        let event_id = alert.map_or("", |a| a.event_id.as_str());
        let new_prompt = (prompt_seq > 0 && prompt_seq > state.last_prompt_seq)
            || (!event_id.is_empty() && event_id != state.last_event_id);
        let newly_sleeping = is_sleep && !state.last_sleep;
        if new_prompt || newly_sleeping {
            state.folded = false;
        }
        if prompt_seq > state.last_prompt_seq {
            state.last_prompt_seq = prompt_seq;
        }
        if !event_id.is_empty() {
            state.last_event_id = event_id.to_owned();
        }
        state.last_sleep = is_sleep;

        let tokens = alert.map_or(fallback_tokens, |a| a.tokens.max(fallback_tokens));
        let threshold = alert.map_or(350_000, |a| if a.threshold > 0 { a.threshold } else { 350_000 });
        let mult = alert
            .map(|a| a.cost_multiplier)
            .filter(|m| *m > 0.0)
            .unwrap_or_else(|| ((tokens as f64 / 100_000.0).max(1.0) * 10.0).round() / 10.0);
        let tok_k = tokens / 1_000;
        let thr_k = threshold / 1_000;
        let project = alert
            .map(|a| a.project.as_str())
            .filter(|s| !s.is_empty())
            .unwrap_or(fallback_title)
            .to_owned();
        let model = alert.map_or_else(String::new, |a| a.model.clone());
        let badge_text = if is_sleep {
            if english { "ACTIVE SLEEP" } else { "SLEEP ACTIVO" }.to_owned()
        } else if english {
            format!("LIMIT >={thr_k}K")
        } else {
            format!("LIMITE >={thr_k}K")
        };
        let summary_line = if is_sleep {
            if english {
                "Active sleep process detected in this terminal".to_owned()
            } else {
                "Proceso sleep activo detectado en esta terminal".to_owned()
            }
        } else if english {
            format!("Critical context ({tok_k}k / {thr_k}k tokens · ~{mult:.1}x)")
        } else {
            format!("Contexto crítico ({tok_k}k / {thr_k}k tokens · ~{mult:.1}x)")
        };
        return Some(PaneGuardView {
            mode: if state.folded {
                GuardMode::FoldedBar
            } else {
                GuardMode::ExpandedVeil
            },
            severity: GuardSeverity::Danger,
            is_sleep,
            tokens,
            threshold,
            cost_multiplier: mult,
            ignored_count: alert.map_or(0, |a| a.ignored_count),
            project,
            model,
            badge_text,
            summary_line,
        });
    }

    state.folded = false;
    state.last_sleep = false;

    if let Some(warn) = warning {
        let tokens = warn.tokens.max(fallback_tokens);
        let threshold = if warn.threshold > 0 { warn.threshold } else { 350_000 };
        let tok_k = tokens / 1_000;
        let thr_k = threshold / 1_000;
        let project = if warn.project.is_empty() {
            fallback_title.to_owned()
        } else {
            warn.project.clone()
        };
        let badge_text = if english {
            format!("HIGH {tok_k}K")
        } else {
            format!("ALTO {tok_k}K")
        };
        let summary_line = if english {
            format!("Preventive notice ({tok_k}k / {thr_k}k · plan Handoff)")
        } else {
            format!("Aviso preventivo ({tok_k}k / {thr_k}k · prepara Handoff)")
        };
        return Some(PaneGuardView {
            mode: GuardMode::FoldedBar,
            severity: GuardSeverity::Warn,
            is_sleep: false,
            tokens,
            threshold,
            cost_multiplier: warn.cost_multiplier,
            ignored_count: warn.ignored_count,
            project,
            model: warn.model.clone(),
            badge_text,
            summary_line,
        });
    }

    None
}

fn text(value: &Value, key: &str) -> String {
    value
        .get(key)
        .and_then(Value::as_str)
        .unwrap_or_default()
        .to_string()
}
fn number(value: &Value, key: &str) -> f64 {
    value.get(key).and_then(Value::as_f64).unwrap_or(0.)
}

fn parse_ask(value: &Value) -> Option<Ask> {
    let object = value.as_object()?;
    let options = object
        .get("options")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter_map(|option| {
            let key = option.get("key").and_then(Value::as_str)?;
            // Only single digits 1–9 are answerable (server `/key` allow-list).
            (key.len() == 1 && key.bytes().all(|b| (b'1'..=b'9').contains(&b))).then(|| AskOption {
                key: key.to_string(),
                label: text(option, "label"),
            })
        })
        .collect::<Vec<_>>();
    Some(Ask {
        question: object
            .get("question")
            .and_then(Value::as_str)
            .unwrap_or_default()
            .to_string(),
        options,
    })
}

/// The account a tab shows after its model: the short names of its splits'
/// accounts in order, each once («signara · main»), and its tooltip with the full
/// aliases. Empty when no split names one (a tool with a single account).
pub fn tab_account(entry: &FeedEntry, english: bool) -> (String, String) {
    let mut labels: Vec<&str> = Vec::new();
    let mut aliases: Vec<&str> = Vec::new();
    for pane in &entry.pane_list {
        if pane.account_label.is_empty() || labels.contains(&pane.account_label.as_str()) {
            continue;
        }
        labels.push(&pane.account_label);
        aliases.push(&pane.account);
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

/// `None` when the document is not a feed (404 body, `null`, an old server…).
pub fn parse_feed(value: &Value) -> Option<Feed> {
    let sessions = value.get("sessions")?.as_array()?;
    let mut out = Feed {
        now: number(value, "now"),
        sessions: BTreeMap::new(),
        context_alerts: parse_context_alerts(value.get("contextAlerts")),
        context_warnings: parse_context_alerts(value.get("contextWarnings")),
    };
    for item in sessions {
        let session = text(item, "session");
        if session.is_empty() || !comandos_desktop::validation::valid_session(&session) {
            continue;
        }
        let state = FeedState::parse(item.get("state").and_then(Value::as_str).unwrap_or(""));
        let entry = FeedEntry {
            label: text(item, "label"),
            state,
            unread: item.get("unread").and_then(Value::as_bool).unwrap_or(false),
            ts: number(item, "ts"),
            seen: number(item, "seen"),
            pane: text(item, "pane"),
            panes: item.get("panes").and_then(Value::as_u64).unwrap_or(1),
            agent: text(item, "agent"),
            model: text(item, "model"),
            prompt: text(item, "prompt"),
            reply: text(item, "reply"),
            ask: item.get("ask").and_then(parse_ask),
            pane_list: parse_panes(item.get("paneList")),
            work_since: number(item, "workSince"),
            session: session.clone(),
        };
        out.sessions.insert(session, entry);
    }
    Some(out)
}

/// What the 9 px slot at the end of a tile draws.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Marker {
    None,
    /// Te espera: dark dot on the solid violet tile.
    Ask,
    /// Sin leer: 7 px violet dot.
    Dot,
    /// Trabajando: 9 px violet ring at 60 % with a gap at the top, rotating.
    Ring,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct TileLook {
    pub class: Option<&'static str>,
    pub marker: Marker,
}
impl TileLook {
    /// Without a feed the tile looks exactly like today.
    pub const TODAY: Self = Self {
        class: None,
        marker: Marker::None,
    };
}

/// K5: one violet, more intense = more urgent. `current_seen` is true when the
/// session is the open tab of a focused window: its «unread» is being read now.
/// How long a working session has been at it: «<1 min», «12 min», «1 h 05»
/// (the same words as the web row and the phone).
pub fn worked(now: f64, since: f64) -> String {
    if since <= 0. || now <= 0. {
        return String::new();
    }
    let minutes = ((now - since).max(0.) / 60.).floor() as u64;
    match minutes {
        0 => "<1 min".into(),
        m if m < 60 => format!("{m} min"),
        m => format!("{} h {:02}", m / 60, m % 60),
    }
}

pub fn tile_look(feed: Option<&Feed>, session: &str, current_seen: bool) -> TileLook {
    let Some(feed) = feed else {
        return TileLook::TODAY;
    };
    let quiet = TileLook {
        class: Some("k5-quiet"),
        marker: Marker::None,
    };
    let Some(entry) = feed.sessions.get(session) else {
        return quiet;
    };
    match entry.state {
        FeedState::Ask | FeedState::Limit => TileLook {
            class: Some("k5-ask"),
            marker: Marker::Ask,
        },
        FeedState::Work => TileLook {
            class: Some("k5-work"),
            marker: Marker::Ring,
        },
        FeedState::Idle if entry.unread && !current_seen => TileLook {
            class: Some("k5-unread"),
            marker: Marker::Dot,
        },
        FeedState::Idle => quiet,
    }
}

/// Header verb of the preview (and of the web feed row).
pub fn verb(entry: &FeedEntry, english: bool) -> &'static str {
    match (entry.state, english) {
        (FeedState::Ask, false) => "pide permiso",
        (FeedState::Ask, true) => "asks permission",
        (FeedState::Limit, false) => "llegó al límite de uso",
        (FeedState::Limit, true) => "hit the usage limit",
        (FeedState::Work, false) => "está trabajando",
        (FeedState::Work, true) => "is working",
        (FeedState::Idle, false) if !entry.reply.is_empty() => "respondió",
        (FeedState::Idle, true) if !entry.reply.is_empty() => "replied",
        (FeedState::Idle, false) => "sin actividad",
        (FeedState::Idle, true) => "no activity",
    }
}

/// «hace cuánto»: `ahora`, `N min`, `N h`, `N d`; empty when the time is unknown.
pub fn time_ago(now: f64, ts: f64, english: bool) -> String {
    if ts <= 0. || !now.is_finite() || !ts.is_finite() {
        return String::new();
    }
    let seconds = (now - ts).max(0.);
    if seconds < 60. {
        if english { "now" } else { "ahora" }.into()
    } else if seconds < 3600. {
        format!("{} min", (seconds / 60.).floor() as u64)
    } else if seconds < 86400. {
        format!("{} h", (seconds / 3600.).round() as u64)
    } else {
        format!("{} d", (seconds / 86400.).round() as u64)
    }
}

/// Initials of the avatar: first letters of the first two words.
pub fn initials(name: &str) -> String {
    let words = name
        .split(|c: char| !c.is_alphanumeric())
        .filter(|w| !w.is_empty())
        .collect::<Vec<_>>();
    let out: String = match words.as_slice() {
        [] => String::new(),
        [one] => one.chars().take(2).collect(),
        [first, second, ..] => first
            .chars()
            .take(1)
            .chain(second.chars().take(1))
            .collect(),
    };
    out.to_uppercase()
}

/// Small corner glyph of the avatar: ✻ Claude, ◎ Codex, nothing otherwise.
pub fn agent_glyph(agent: &str) -> &'static str {
    match agent {
        "claude" => "✻",
        "codex" => "◎",
        _ => "",
    }
}

/// The quoted block: the menu question when the agent asks, else its reply.
pub fn quote(entry: &FeedEntry) -> &str {
    match (&entry.ask, entry.state) {
        (Some(ask), FeedState::Ask) if !ask.question.is_empty() => &ask.question,
        _ => &entry.reply,
    }
}

/// Options shown under the question (only while the agent asks).
pub fn menu(entry: &FeedEntry) -> &[AskOption] {
    match (&entry.ask, entry.state) {
        (Some(ask), FeedState::Ask) => &ask.options,
        _ => &[],
    }
}

/// The keys of the footer hint «1 2 3 responder»; empty without a menu.
pub fn answer_keys(entry: &FeedEntry) -> Vec<&str> {
    menu(entry).iter().map(|o| o.key.as_str()).collect()
}

/// A typed digit answers the preview's session only when that digit is one of
/// the menu options on screen. Every other key passes through untouched.
pub fn answer_digit(entry: Option<&FeedEntry>, digit: char) -> Option<String> {
    let entry = entry?;
    if entry.state != FeedState::Ask {
        return None;
    }
    let digit = digit.to_string();
    menu(entry).iter().any(|o| o.key == digit).then_some(digit)
}

/// The two `POST /key` bodies of an answer: the digit, then Enter 250 ms later.
pub fn answer_payloads(entry: &FeedEntry, digit: &str) -> [Value; 2] {
    let body = |key: &str| {
        let mut map = serde_json::Map::new();
        map.insert("session".into(), Value::String(entry.session.clone()));
        map.insert("key".into(), Value::String(key.into()));
        if valid_pane(&entry.pane) {
            map.insert("pane".into(), Value::String(entry.pane.clone()));
        }
        Value::Object(map)
    };
    [body(digit), body("Enter")]
}

/// `%<digits>` like the notifier's pane check.
pub fn valid_pane(pane: &str) -> bool {
    pane.strip_prefix('%')
        .is_some_and(|n| !n.is_empty() && n.len() <= 9 && n.bytes().all(|b| b.is_ascii_digit()))
}

/// On a feed poll: mark the open tab seen while the window has the focus and
/// there is something newer than the last mark (the server's `unread` rule).
pub fn seen_on_poll(feed: &Feed, current: Option<&str>, focused: bool) -> Option<String> {
    let current = current?;
    if !focused {
        return None;
    }
    let entry = feed.sessions.get(current)?;
    (entry.unread || entry.ts > entry.seen).then(|| current.to_string())
}

/// On a tab switch: the newly opened tab is seen when the window has the focus.
pub fn seen_on_switch(
    previous: Option<&str>,
    current: Option<&str>,
    focused: bool,
) -> Option<String> {
    let current = current?;
    (focused && previous != Some(current) && comandos_desktop::validation::valid_session(current))
        .then(|| current.to_string())
}

/// Where the preview opens: under the tile, aligned to its left edge, or to its
/// right edge when it would overflow the window. Never over the tile itself.
pub fn preview_position(
    tile: (i32, i32, i32, i32),
    bounds: (i32, i32),
    width: i32,
    gap: i32,
) -> (i32, i32) {
    let (x, y, w, h) = tile;
    let (left, right) = bounds;
    let mut px = x;
    if px + width > right {
        px = x + w - width;
    }
    if px < left {
        px = left;
    }
    (px, y + h + gap)
}

/// `{"feedHover": "<session>" | ""}` from the web feed. `Some("")` clears.
pub fn feed_hover_message(raw: &str) -> Option<String> {
    let value: Value = serde_json::from_str(raw).ok()?;
    let hover = value.as_object()?.get("feedHover")?;
    match hover {
        Value::Null => Some(String::new()),
        Value::String(s) if s.is_empty() => Some(String::new()),
        Value::String(s) if comandos_desktop::validation::valid_session(s) => Some(s.clone()),
        _ => None,
    }
}

/// The quiet call into the web feed; the argument is serialized, never interpolated.
pub fn hover_script(session: &str) -> String {
    let arg = serde_json::to_string(session).unwrap_or_else(|_| "\"\"".into());
    format!(
        "try{{window.ComandosFeed&&typeof window.ComandosFeed.hover==='function'&&window.ComandosFeed.hover({arg})}}catch(e){{}}void 0;"
    )
}

/// Ring arc in radians for `seconds` since start (static when animations are off).
pub fn ring_angle(seconds: f64, animate: bool) -> f64 {
    if !animate {
        return 0.;
    }
    (seconds / RING_TURN_SECS).fract() * std::f64::consts::TAU
}

/// Collapse whitespace so one-line labels never break.
pub fn one_line(text: &str) -> String {
    text.split_whitespace().collect::<Vec<_>>().join(" ")
}

#[cfg(test)]
mod guard_3e_tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn parses_context_alerts_and_warnings_from_session_feed() {
        let raw = json!({
            "now": 1794250700.0,
            "sessions": [
                {
                    "session": "demo", "label": "Demo", "state": "work",
                    "unread": false, "ts": 1.0, "seen": 0.0, "pane": "%7",
                    "paneList": [
                        {"pane": "%7", "state": "work", "ts": 1.0, "agent": "claude",
                         "guardHealth": {"status": "danger", "sleepActive": false, "tokens": 218000}}
                    ]
                }
            ],
            "contextAlerts": [
                {
                    "session": "demo", "pane": "%7", "project": "Demo", "harness": "claude",
                    "model": "opus-5.5", "tokens": 218000, "threshold": 200000,
                    "eventId": "ctx-demo-%7-p1", "severity": "high", "promptSeq": 1,
                    "ignoredCount": 0, "costMultiplier": 2.2
                }
            ],
            "contextWarnings": [
                {
                    "session": "other", "pane": "%9", "project": "Other", "harness": "claude",
                    "model": "sonnet", "tokens": 148000, "threshold": 200000,
                    "eventId": "warn-other-%9", "severity": "warn", "promptSeq": 0,
                    "ignoredCount": 0, "costMultiplier": 1.5
                }
            ]
        });
        let feed = parse_feed(&raw).unwrap();
        assert_eq!(feed.context_alerts.len(), 1);
        assert_eq!(feed.context_alerts[0].tokens, 218_000);
        assert_eq!(feed.context_alerts[0].prompt_seq, 1);
        assert_eq!(feed.context_warnings.len(), 1);
        assert_eq!(feed.context_warnings[0].tokens, 148_000);
        assert!(feed.sessions["demo"].pane_list[0].guard_health.is_some());
    }

    #[test]
    fn resolve_pane_guard_folds_reexpands_on_new_prompt_and_keeps_120k_folded() {
        let mut st = PaneGuardState::default();
        let warn = ContextAlert {
            session: "demo".into(),
            pane: "%7".into(),
            project: "Demo".into(),
            harness: "claude".into(),
            model: "opus-5.5".into(),
            tokens: 148_000,
            threshold: 200_000,
            event_id: "w1".into(),
            severity: "warn".into(),
            prompt_seq: 0,
            ignored_count: 0,
            cost_multiplier: 1.5,
            sleep_active: false,
        };
        // >=120k warning always renders directly as folded 28px bar.
        let v = resolve_pane_guard(None, Some(&warn), false, 0, "Demo", &mut st, false).unwrap();
        assert_eq!(v.mode, GuardMode::FoldedBar);
        assert_eq!(v.severity, GuardSeverity::Warn);

        // >=200k alert starts expanded as pane veil.
        let mut alert = warn.clone();
        alert.tokens = 218_000;
        alert.severity = "high".into();
        alert.event_id = "ctx-1".into();
        alert.prompt_seq = 1;
        let v = resolve_pane_guard(Some(&alert), None, false, 0, "Demo", &mut st, false).unwrap();
        assert_eq!(v.mode, GuardMode::ExpandedVeil);
        assert_eq!(v.severity, GuardSeverity::Danger);

        // User folds it to top bar; stays folded while prompt_seq unchanged.
        st.folded = true;
        let v = resolve_pane_guard(Some(&alert), None, false, 0, "Demo", &mut st, false).unwrap();
        assert_eq!(v.mode, GuardMode::FoldedBar);

        // New prompt fires while still >=200k -> automatically re-expands!
        alert.prompt_seq = 2;
        alert.event_id = "ctx-2".into();
        let v = resolve_pane_guard(Some(&alert), None, false, 0, "Demo", &mut st, false).unwrap();
        assert_eq!(v.mode, GuardMode::ExpandedVeil);
        assert!(!st.folded);

        // Sleep active without context alert also triggers expanded veil.
        let mut st2 = PaneGuardState::default();
        let v = resolve_pane_guard(None, None, true, 42_000, "Shell", &mut st2, false).unwrap();
        assert_eq!(v.mode, GuardMode::ExpandedVeil);
        assert!(v.is_sleep);
        assert_eq!(v.badge_text, "SLEEP ACTIVO");

        // Alert clears -> returns None and resets fold state.
        st.folded = true;
        assert!(resolve_pane_guard(None, None, false, 42_000, "Demo", &mut st, false).is_none());
        assert!(!st.folded);
    }
}
