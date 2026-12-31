//! GET `/session-feed` y POST `/session-seen` (ficha viva,
//! `design/ficha-viva-spec.md` §1). Rutas nuevas sin paridad con el Python:
//! se apoyan en las tarjetas ya cacheadas de `/state`, leen la pantalla de
//! cada pane con agente (`capture-pane -p`, solo lectura) y la cola del
//! transcript del pane elegido de cada sesión.
pub mod prompt;
pub mod screen;

use super::{
    Answer, Entry, Fault, Key, Native, NativeRoute, Verb, files, py, reply,
    states::tab_models::short_model,
};
use crate::{HandlerError, Request};
use futures_util::{StreamExt, stream};
use http::StatusCode;
use prompt::{Kind, Prompts};
use screen::Screen;
use serde_json::{Map, Value, json};
use std::{
    collections::HashMap,
    path::Path,
    sync::{Arc, Mutex, MutexGuard},
    time::{Duration, Instant},
};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FeedRoute {
    Feed,
    Seen,
}

pub const ROUTES: &[Entry] = &[
    Entry {
        verb: Verb::Get,
        key: Key::Path("/session-feed"),
        route: NativeRoute::Feed(FeedRoute::Feed),
    },
    Entry {
        verb: Verb::Post,
        key: Key::Path("/session-seen"),
        route: NativeRoute::Feed(FeedRoute::Seen),
    },
];

/// `~/.claude/hooks/session-seen.json`: `{sesión: segundos}`.
pub const SEEN_FILE: &str = "session-seen.json";
/// Capturas y transcripts se reutilizan durante este plazo.
const TTL: Duration = Duration::from_millis(1500);
/// `capture-pane` simultáneos contra el servidor de tmux.
const CAPTURES_AT_ONCE: usize = 8;
/// Sesiones que nunca salen en el feed.
const HIDDEN: [&str; 2] = ["hub", "control"];
const MAX_REPLY: usize = 1200;
/// Tope del texto de cada pane en `paneList` (una tarjeta muestra unas líneas).
const MAX_PANE_REPLY: usize = 480;
/// Marcas de «visto» que se guardan (las más recientes).
const MAX_SEEN: usize = 512;

/// Estado de un pane o de una sesión; el orden es la urgencia.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub enum State {
    Idle,
    Work,
    Limit,
    Ask,
}

impl State {
    pub fn name(self) -> &'static str {
        match self {
            State::Idle => "idle",
            State::Work => "work",
            State::Limit => "limit",
            State::Ask => "ask",
        }
    }
}

/// Una sesión del feed sin su parte de «visto» (que cambia sin recalcular).
#[derive(Debug, Clone, PartialEq)]
pub struct Draft {
    pub session: String,
    pub label: String,
    pub state: State,
    pub ts: f64,
    pub pane: String,
    pub panes: usize,
    pub agent: String,
    pub model: String,
    pub effort: String,
    pub prompt: String,
    pub reply: String,
    pub ask: Value,
    /// Cuenta e id de conversación del pane elegido, para leer su prompt.
    pub account: String,
    /// Its account as the tabs show it («signara»); empty: not worth showing.
    pub account_label: String,
    pub sid: String,
    /// Worst guard health across panes of this session (`ok` | `warn` | `danger`).
    pub guard_health: Value,
    /// Every agent pane of the session, in tmux order (the desktop focus shelf).
    pub pane_list: Vec<PaneDraft>,
}

/// One agent pane of a session: what its card in the shelf shows.
#[derive(Debug, Clone, PartialEq)]
pub struct PaneDraft {
    pub pane: String,
    /// Custom per-split-pane display name saved via `POST /tab-rename` (`app-pane-labels.json`).
    pub label: String,
    pub state: State,
    pub ts: f64,
    pub agent: String,
    pub model: String,
    pub effort: String,
    pub account: String,
    /// Its account as the tabs show it («signara»); empty: not worth showing.
    pub account_label: String,
    pub reply: String,
    /// Guard health for this pane (`{ status, sleepActive, tokens, hubActive, label }`).
    pub guard_health: Value,
}

/// Estado del feed en el frente: el último cálculo y su vuelo único.
#[derive(Default)]
pub struct FeedState {
    last: Mutex<Option<(Instant, Arc<Vec<Draft>>)>>,
    flight: tokio::sync::Mutex<()>,
    prompts: Arc<Mutex<Prompts>>,
}

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(|p| p.into_inner())
}

impl FeedState {
    /// Forces the next `/session-feed` read to recompute immediately (e.g.
    /// right after an account or model switch confirms).
    pub fn invalidate(&self) {
        *lock(&self.last) = None;
    }

    fn fresh(&self) -> Option<Arc<Vec<Draft>>> {
        lock(&self.last)
            .as_ref()
            .filter(|(at, _)| at.elapsed() < TTL)
            .map(|(_, drafts)| drafts.clone())
    }

    fn stale(&self) -> Option<Arc<Vec<Draft>>> {
        lock(&self.last).as_ref().map(|(_, drafts)| drafts.clone())
    }
}

fn text<'a>(item: &'a Map<String, Value>, key: &str) -> &'a str {
    item.get(key).and_then(Value::as_str).unwrap_or("")
}

/// Reasoning effort for a pane: explicit `effort` / `reasoning_effort` from
/// `/state`, or, for Antigravity (`agy`) where `/state` leaves `effort` empty
/// and encodes it in the model id (`gemini-4-neon-xhigh`), the trailing level.
fn resolve_effort(item: &Map<String, Value>) -> String {
    let explicit = text(item, "effort").trim();
    if !explicit.is_empty() {
        return explicit.to_owned();
    }
    let fallback = text(item, "reasoning_effort").trim();
    if !fallback.is_empty() {
        return fallback.to_owned();
    }
    if text(item, "agent") == "agy" {
        let model = text(item, "model").trim().to_ascii_lowercase();
        for lvl in ["xhigh", "high", "medium", "low", "minimal"] {
            if let Some(prefix) = model.strip_suffix(&format!("-{lvl}"))
                && !prefix.is_empty()
            {
                return lvl.to_owned();
            }
        }
    }
    String::new()
}

/// Un pane vivo con agente de una sesión visible, con id de pane válido.
fn agent_pane(item: &Map<String, Value>) -> bool {
    item.get("alive") == Some(&Value::Bool(true))
        && !text(item, "agent").is_empty()
        && py::is_session(text(item, "session"))
        && !HIDDEN.contains(&text(item, "session"))
        && py::is_pane(text(item, "pane")) == Some(true)
}

/// Los panes cuya pantalla hay que leer.
pub fn agent_panes(items: &[Value]) -> Vec<String> {
    items
        .iter()
        .filter_map(Value::as_object)
        .filter(|item| agent_pane(item))
        .map(|item| text(item, "pane").to_owned())
        .collect()
}

/// El nombre de la pestaña sin el ` ⫽NN` que `/state` añade a los splits.
fn label(item: &Map<String, Value>) -> String {
    let session = text(item, "session");
    let project = item
        .get("project")
        .and_then(Value::as_str)
        .filter(|p| !p.is_empty())
        .unwrap_or(session);
    let pane = text(item, "pane");
    if item.get("split") == Some(&Value::Bool(true))
        && let Some(base) = project.strip_suffix(&format!(" ⫽{}", pane.trim_start_matches('%')))
    {
        return base.to_owned();
    }
    project.to_owned()
}

/// Texto del agente sin markdown pesado: `**`, `` ` ``, `#` de títulos y
/// tablas como texto; espacios colapsados y a lo sumo `max` caracteres.
pub fn plain(text: &str, max: usize) -> String {
    let mut lines: Vec<String> = Vec::new();
    for line in text.lines() {
        let t = line.trim();
        if t.starts_with('|') {
            if t.chars().all(|c| matches!(c, '|' | '-' | ':' | ' ')) {
                continue;
            }
            let cells: Vec<&str> = t
                .trim_matches('|')
                .split('|')
                .map(str::trim)
                .filter(|c| !c.is_empty())
                .collect();
            lines.push(cells.join(" · "));
            continue;
        }
        let heading = t.trim_start_matches('#');
        if heading.len() < t.len() && (heading.is_empty() || heading.starts_with(' ')) {
            lines.push(heading.trim().to_owned());
        } else {
            lines.push(t.to_owned());
        }
    }
    let joined = lines.join("\n").replace("**", "").replace('`', "");
    screen::clip(&prompt::collapse(&joined), max)
}

/// Lo último que dijo el agente de un pane (el detalle, si lo hay).
fn said_of<'a>(item: &'a Map<String, Value>) -> &'a str {
    let detail = text(item, "detail");
    if detail.trim().is_empty() {
        text(item, "last")
    } else {
        detail
    }
}

/// El estado de un pane: menú en pantalla > límite > trabajando (hook o
/// pantalla) > quieto.
fn pane_state(item: &Map<String, Value>, screen: Option<&Screen>) -> (State, Value) {
    if let Some(ask) = screen.and_then(|s| s.ask.clone()) {
        return (State::Ask, ask);
    }
    if screen.is_some_and(|s| s.limit) {
        return (State::Limit, Value::Null);
    }
    if text(item, "status") == "working" || screen.is_some_and(|s| s.work) {
        return (State::Work, Value::Null);
    }
    (State::Idle, Value::Null)
}

/// Un pane con agente ya leído: su tarjeta, estado, menú y `ts`.
type PaneRead<'a> = (&'a Map<String, Value>, State, Value, f64);

/// Una entrada por sesión con agentes, en orden de `ts` (más reciente
/// primero). El pane elegido es el más urgente y, a igualdad, el más reciente.
pub fn assemble(items: &[Value], screens: &HashMap<String, Screen>) -> Vec<Draft> {
    let mut sessions: Vec<(String, Vec<PaneRead<'_>>)> = Vec::new();
    let mut shell_panes_by_session: HashMap<String, Vec<&Map<String, Value>>> = HashMap::new();
    for item in items.iter().filter_map(Value::as_object) {
        if !agent_pane(item) {
            let alive = item.get("alive").and_then(Value::as_bool).unwrap_or(false);
            let session = text(item, "session");
            let pane = text(item, "pane");
            if alive && !session.is_empty() && !pane.is_empty() {
                shell_panes_by_session
                    .entry(session.to_owned())
                    .or_default()
                    .push(item);
            }
            continue;
        }
        let (state, ask) = pane_state(item, screens.get(text(item, "pane")));
        let ts = item.get("ts").and_then(Value::as_f64).unwrap_or(0.0);
        let session = text(item, "session");
        let index = match sessions.iter().position(|(s, _)| s == session) {
            Some(index) => index,
            None => {
                sessions.push((session.to_owned(), Vec::new()));
                sessions.len() - 1
            }
        };
        sessions[index].1.push((item, state, ask, ts));
    }
    let mut drafts: Vec<Draft> = sessions
        .into_iter()
        .filter_map(|(session, panes)| {
            let mut pane_list: Vec<PaneDraft> = panes
                .iter()
                .map(|(item, state, _, ts)| PaneDraft {
                    pane: text(item, "pane").to_owned(),
                    label: String::new(),
                    state: *state,
                    ts: *ts,
                    agent: text(item, "agent").to_owned(),
                    model: short_model(text(item, "model")),
                    effort: resolve_effort(item),
                    account: text(item, "account").to_owned(),
                    account_label: String::new(),
                    reply: plain(said_of(item), MAX_PANE_REPLY),
                    guard_health: item
                        .get("guardHealth")
                        .cloned()
                        .unwrap_or_else(super::context_guard::default_guard_health_json),
                })
                .collect();
            // Keep live sibling shell panes in `pane_list` for sessions that have >=1
            // agent pane so `/exit` in a split does not hide the sub-tabs bar or mask
            // the exited pane under another split's agent/header.
            if let Some(shells) = shell_panes_by_session.remove(&session) {
                for sh in shells {
                    let pid = text(sh, "pane");
                    if !pane_list.iter().any(|p| p.pane == pid) {
                        pane_list.push(PaneDraft {
                            pane: pid.to_owned(),
                            label: String::new(),
                            state: State::Idle,
                            ts: sh.get("ts").and_then(Value::as_f64).unwrap_or(0.0),
                            agent: String::new(),
                            model: String::new(),
                            effort: String::new(),
                            account: String::new(),
                            account_label: String::new(),
                            reply: String::new(),
                            guard_health: super::context_guard::default_guard_health_json(),
                        });
                    }
                }
            }
            let count = pane_list.len();
            let guard_health = pane_list
                .iter()
                .max_by_key(|p| {
                    (
                        super::context_guard::guard_health_rank(&p.guard_health),
                        p.guard_health
                            .get("tokens")
                            .and_then(Value::as_u64)
                            .unwrap_or(0),
                    )
                })
                .map(|p| p.guard_health.clone())
                .unwrap_or_else(super::context_guard::default_guard_health_json);
            let (item, state, ask, ts) = panes.into_iter().max_by(|a, b| {
                a.1.cmp(&b.1)
                    .then(a.3.partial_cmp(&b.3).unwrap_or(std::cmp::Ordering::Equal))
            })?;
            let said = said_of(item);
            Some(Draft {
                label: label(item),
                session,
                state,
                ts,
                pane: text(item, "pane").to_owned(),
                panes: count,
                agent: text(item, "agent").to_owned(),
                model: short_model(text(item, "model")),
                effort: resolve_effort(item),
                prompt: String::new(),
                reply: plain(said, MAX_REPLY),
                ask,
                account: text(item, "account").to_owned(),
                account_label: String::new(),
                sid: text(item, "agentSessionId").to_owned(),
                guard_health,
                pane_list,
            })
        })
        .collect();
    drafts.sort_by(|a, b| b.ts.partial_cmp(&a.ts).unwrap_or(std::cmp::Ordering::Equal));
    drafts
}

/// `ask` y `limit` siempre cuentan como no leídos; si no, hay respuesta nueva
/// del agente después de la última vez que se abrió la sesión.
pub fn unread(draft: &Draft, seen: f64) -> bool {
    matches!(draft.state, State::Ask | State::Limit)
        || (draft.state != State::Work && draft.ts > seen && !draft.reply.is_empty())
}

/// Cuándo empezó a trabajar cada sesión y cada pane («cuánto lleva»), recordado
/// entre una lectura y otra. La primera vez que se ve trabajando se toma su último
/// evento (`ts`); al dejar de trabajar se olvida.
fn work_tracker() -> &'static std::sync::Mutex<HashMap<String, f64>> {
    static WORK: std::sync::OnceLock<std::sync::Mutex<HashMap<String, f64>>> = std::sync::OnceLock::new();
    WORK.get_or_init(Default::default)
}

fn work_since(map: &mut HashMap<String, f64>, key: String, working: bool, ts: f64, now: f64) -> Value {
    if !working {
        map.remove(&key);
        return Value::Null;
    }
    let since = *map.entry(key).or_insert_with(|| if ts > 0.0 { ts.min(now) } else { now });
    json!(since)
}

/// El cuerpo de GET `/session-feed`.
pub fn feed_json(now: f64, drafts: &[Draft], seen: &HashMap<String, f64>) -> Value {
    let mut work = work_tracker().lock().unwrap_or_else(|e| e.into_inner());
    let sessions: Vec<Value> = drafts
        .iter()
        .map(|d| {
            let seen_at = seen.get(&d.session).copied().unwrap_or(0.0);
            let since = work_since(&mut work, d.session.clone(), d.state == State::Work, d.ts, now);
            let panes: Vec<Value> = d.pane_list.iter().map(|p| json!({
                "pane": p.pane,
                "label": p.label,
                "state": p.state.name(),
                "ts": p.ts,
                "workSince": work_since(&mut work, format!("{}|{}", d.session, p.pane), p.state == State::Work, p.ts, now),
                "agent": p.agent,
                "model": p.model,
                "effort": p.effort,
                "account": p.account,
                "accountLabel": p.account_label,
                "reply": p.reply,
                "guardHealth": p.guard_health,
            })).collect();
            json!({
                "session": d.session,
                "label": d.label,
                "state": d.state.name(),
                "unread": unread(d, seen_at),
                "ts": d.ts,
                "seen": seen_at,
                "pane": d.pane,
                "panes": d.panes,
                "agent": d.agent,
                "model": d.model,
                "effort": d.effort,
                "prompt": d.prompt,
                "reply": d.reply,
                "ask": d.ask,
                "workSince": since,
                "account": d.account,
                "accountLabel": d.account_label,
                "guardHealth": d.guard_health,
                "paneList": panes,
            })
        })
        .collect();
    json!({"now": now, "sessions": sessions})
}

/// Las marcas guardadas; un archivo ausente o roto es «nunca visto».
pub fn read_seen(path: &Path) -> HashMap<String, f64> {
    std::fs::read(path)
        .ok()
        .and_then(|bytes| serde_json::from_slice::<Value>(&bytes).ok())
        .and_then(|value| match value {
            Value::Object(map) => Some(map),
            _ => None,
        })
        .map(|map| {
            map.into_iter()
                .filter_map(|(session, at)| at.as_f64().map(|at| (session, at)))
                .collect()
        })
        .unwrap_or_default()
}

/// `seen[session] = now`, conservando las `MAX_SEEN` más recientes. Con el
/// candado de `<archivo>.lock` ya tomado; escritura atómica.
pub fn mark_seen(path: &Path, session: &str, now: f64) -> std::io::Result<()> {
    let mut marks: Vec<(String, f64)> = read_seen(path).into_iter().collect();
    marks.retain(|(s, _)| s != session);
    marks.push((session.to_owned(), now));
    marks.sort_by(|a, b| b.1.partial_cmp(&a.1).unwrap_or(std::cmp::Ordering::Equal));
    marks.truncate(MAX_SEEN);
    marks.sort_by(|a, b| a.0.cmp(&b.0));
    let map: Map<String, Value> = marks
        .into_iter()
        .map(|(s, at)| (s, Value::from(at)))
        .collect();
    files::write_json_atomic(path, &Value::Object(map))
}

pub async fn answer(native: &Arc<Native>, route: FeedRoute, request: &Request) -> Answer {
    match route {
        FeedRoute::Feed => feed(native).await,
        FeedRoute::Seen => seen(native, request).await,
    }
}

/// Lee las pantallas de los panes (solo lectura): todas en un lote de tmux
/// y, las que el lote no trajo, una a una de a `CAPTURES_AT_ONCE`.
async fn screens(native: &Native, panes: Vec<String>) -> HashMap<String, Screen> {
    let tmux = native.options().tmux.clone();
    let commands: Vec<Vec<String>> = panes
        .iter()
        .map(|pane| {
            ["capture-pane", "-p", "-t", pane, "-S", "-14"]
                .map(str::to_owned)
                .to_vec()
        })
        .collect();
    let batch = tmux.run_many(&commands).await.unwrap_or_default();
    let mut found = HashMap::new();
    let mut missing = Vec::new();
    for (i, pane) in panes.into_iter().enumerate() {
        match batch.get(i).and_then(Option::as_ref) {
            Some(out) => {
                found.insert(pane, screen::read(&out.stdout));
            }
            None => missing.push(pane),
        }
    }
    let rest: Vec<(String, Screen)> = stream::iter(missing)
        .map(|pane| {
            let tmux = tmux.clone();
            async move {
                let out = tmux
                    .run(&["capture-pane", "-p", "-t", &pane, "-S", "-14"])
                    .await;
                match out {
                    Ok(out) if out.ok => Some((pane, screen::read(&out.stdout))),
                    _ => None,
                }
            }
        })
        .buffer_unordered(CAPTURES_AT_ONCE)
        .filter_map(|found| async move { found })
        .collect()
        .await;
    found.extend(rest);
    found
}

/// El feed sin «visto», recalculado como mucho cada `TTL`.
async fn drafts(native: &Native) -> Result<Arc<Vec<Draft>>, Fault> {
    let feed = &native.feed;
    if let Some(hit) = feed.fresh() {
        return Ok(hit);
    }
    let _flight = feed.flight.lock().await;
    if let Some(hit) = feed.fresh() {
        return Ok(hit);
    }
    let states = match native.states_cached().await {
        Ok(states) => states,
        // Sin tarjetas nuevas, el último feed vale más que un error.
        Err(fault) => return feed.stale().ok_or(fault),
    };
    let items = states.items.clone();
    let screens = screens(native, agent_panes(&items)).await;
    let mut drafts = assemble(&items, &screens);
    let prompts = feed.prompts.clone();
    let home = native.options().home.clone();
    let codex_home = native.options().codex_home.clone();
    let opts = native.options().clone();
    let registry = native.registry.clone();
    let drafts = tokio::task::spawn_blocking(move || {
        let labels = account_labels(&opts, &registry);
        let pane_labels = super::tabs::tab_registry::read_pane_labels(&opts.hooks);
        for draft in &mut drafts {
            draft.account_label = label_for(&labels, &draft.agent, &draft.account);
            for pane in &mut draft.pane_list {
                pane.account_label = label_for(&labels, &pane.agent, &pane.account);
                if let Some(custom) = pane_labels.get(&format!("{}|{}", draft.session, pane.pane)) {
                    pane.label = custom.clone();
                }
            }
        }
        let mut prompts = lock(&prompts);
        for draft in &mut drafts {
            let Some(kind) = Kind::of(&draft.agent) else {
                continue;
            };
            if draft.sid.is_empty() {
                continue;
            }
            if let Some(root) =
                prompt::account_root(&home, codex_home.as_deref(), kind, &draft.account)
            {
                draft.prompt = screen::clip(
                    &prompts.prompt(&home, kind, &root, &draft.sid),
                    prompt::MAX_PROMPT,
                );
            }
        }
        drafts
    })
    .await
    .map_err(|_| Fault::Error(HandlerError::Failure))?;
    let drafts = Arc::new(drafts);
    *lock(&feed.last) = Some((Instant::now(), drafts.clone()));
    Ok(drafts)
}

/// Each tool's accounts by their short name, for the tabs: `{tool: {alias:
/// label}}`, read from the accounts on disk at most once a minute. A tool with a
/// single signed-in account is absent (nothing to tell apart).
type AccountLabels = HashMap<String, HashMap<String, String>>;

fn account_labels(
    opts: &super::NativeOptions,
    registry: &Mutex<comandos_runtime::providers::RegistryCache>,
) -> Arc<AccountLabels> {
    static CACHE: Mutex<Option<(Instant, Arc<AccountLabels>)>> = Mutex::new(None);
    if let Some((at, labels)) = lock(&CACHE).as_ref()
        && at.elapsed() < Duration::from_secs(60)
    {
        return labels.clone();
    }
    let mut out = AccountLabels::new();
    if let Ok(registry) = super::states::gather::load_registry(opts, registry) {
        let paths = comandos_runtime::accounts::Paths::new(&opts.home, &opts.cwd);
        if let Ok(Value::Object(tools)) = comandos_runtime::accounts::public_accounts(&registry, &paths) {
            for (tool, accounts) in tools {
                let aliases: Vec<String> = accounts
                    .as_array()
                    .into_iter()
                    .flatten()
                    .filter(|a| a["selectable"] == true)
                    .filter_map(|a| a["alias"].as_str().map(str::to_owned))
                    .collect();
                let labels = short_labels(&aliases);
                if !labels.is_empty() {
                    out.insert(tool, labels);
                }
            }
        }
    }
    let out = Arc::new(out);
    *lock(&CACHE) = Some((Instant::now(), out.clone()));
    out
}

/// Short names that still tell the accounts apart: the words every account
/// other than `main` shares are dropped («jesus-signara» and «relotto-jesus»
/// read «signara» and «relotto»). A name left empty or equal to another keeps
/// its full alias. Fewer than two accounts: nothing (one account needs no name).
pub fn short_labels(aliases: &[String]) -> HashMap<String, String> {
    let mut out = HashMap::new();
    if aliases.len() < 2 {
        return out;
    }
    let words = |alias: &str| -> Vec<String> {
        alias
            .split(['-', '_', '.'])
            .filter(|w| !w.is_empty())
            .map(str::to_owned)
            .collect()
    };
    let named: Vec<&String> = aliases.iter().filter(|a| a.as_str() != "main").collect();
    let shared: Vec<String> = match named.split_first() {
        Some((first, rest)) if !rest.is_empty() => words(first)
            .into_iter()
            .filter(|w| rest.iter().all(|a| words(a).contains(w)))
            .collect(),
        _ => Vec::new(),
    };
    for alias in aliases {
        let short: Vec<String> = words(alias).into_iter().filter(|w| !shared.contains(w)).collect();
        let label = if short.is_empty() { alias.clone() } else { short.join("-") };
        out.insert(alias.clone(), label);
    }
    let mut seen: HashMap<String, usize> = HashMap::new();
    for label in out.values() {
        *seen.entry(label.clone()).or_default() += 1;
    }
    for (alias, label) in out.iter_mut() {
        if seen[label.as_str()] > 1 {
            *label = alias.clone();
        }
    }
    out
}

/// The name a pane's account goes by in the tabs; empty when its tool has a
/// single account or the account is unknown.
fn label_for(labels: &AccountLabels, agent: &str, account: &str) -> String {
    let Some(tool) = labels.get(agent) else {
        return String::new();
    };
    if account.is_empty() || account == "unknown" {
        return String::new();
    }
    tool.get(account).cloned().unwrap_or_else(|| account.to_owned())
}

async fn feed(native: &Native) -> Answer {
    let drafts = match drafts(native).await {
        Ok(drafts) => drafts,
        // No hay heredado que responda esta ruta: declinar sería un 404.
        Err(Fault::Decline) => {
            return reply(
                StatusCode::SERVICE_UNAVAILABLE,
                &json!({"error": "Estado de sesiones no disponible"}),
            );
        }
        Err(fault) => return Err(fault),
    };
    let path = native.options().hooks.join(SEEN_FILE);
    let seen = tokio::task::spawn_blocking(move || read_seen(&path))
        .await
        .unwrap_or_default();
    let now = (native.options().clock_seconds)();
    super::context_guard::poll_if_due(native).await;
    let now_u64 = now.max(0.0) as u64;
    let health_map = native.context_guard.health_snapshot(now_u64);
    let tab_meta = super::tabs::tab_registry::read_metadata_domain(native.options(), None).unwrap_or_default();
    let mut body = feed_json(now, &drafts, &seen);
    if let Some(sessions) = body.get_mut("sessions").and_then(Value::as_array_mut) {
        for sess_val in sessions.iter_mut() {
            let Some(sobj) = sess_val.as_object_mut() else {
                continue;
            };
            let sname = sobj
                .get("session")
                .and_then(Value::as_str)
                .unwrap_or("")
                .to_owned();
            if let Some(ai_ctrl) = native.context_guard.active_ai_control_json(&sname, now_u64) {
                sobj.insert("aiControl".into(), ai_ctrl);
            }
            if let Some(launcher) = tab_meta
                .get(&sname)
                .and_then(|m| m.get("launchedBy"))
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty() && !matches!(s.to_ascii_lowercase().as_str(), "user" | "human"))
            {
                sobj.insert("launchedBy".into(), json!(launcher));
                sobj.insert("launchedByAi".into(), json!(true));
            }
            if health_map.is_empty() {
                continue;
            }
            let mut worst: Option<Value> = None;
            if let Some(panes) = sobj.get_mut("paneList").and_then(Value::as_array_mut) {
                for pval in panes.iter_mut() {
                    let Some(pobj) = pval.as_object_mut() else {
                        continue;
                    };
                    let pid = pobj
                        .get("pane")
                        .and_then(Value::as_str)
                        .unwrap_or("")
                        .to_owned();
                    let sleep_active = pobj
                        .get("guardHealth")
                        .and_then(|g| g.get("sleepActive"))
                        .and_then(Value::as_bool)
                        .unwrap_or(false);
                    if let Some(&(tokens, warn_t, popup_t, cold_cache, idle_min)) =
                        health_map.get(&(sname.clone(), pid))
                    {
                        let updated = super::context_guard::GuardHealth::compute_with_cache(
                            tokens,
                            warn_t,
                            popup_t,
                            sleep_active,
                            true,
                            cold_cache,
                            idle_min,
                        )
                        .to_json();
                        pobj.insert("guardHealth".into(), updated);
                    }
                    if let Some(gh) = pobj.get("guardHealth") {
                        let take = match &worst {
                            None => true,
                            Some(cur) => {
                                (
                                    super::context_guard::guard_health_rank(gh),
                                    gh.get("tokens").and_then(Value::as_u64).unwrap_or(0),
                                ) > (
                                    super::context_guard::guard_health_rank(cur),
                                    cur.get("tokens").and_then(Value::as_u64).unwrap_or(0),
                                )
                            }
                        };
                        if take {
                            worst = Some(gh.clone());
                        }
                    }
                }
            }
            if let Some(gh) = worst {
                sobj.insert("guardHealth".into(), gh);
            }
        }
    }
    let (context_alerts, context_warnings) = if super::context_guard::blocking_popups_enabled() {
        (
            native.context_guard.active_alerts_json(),
            native.context_guard.active_warnings_json(),
        )
    } else {
        // Blocking modals disabled: active_warnings_json() already includes >=warn and >=popup panes without duplicates.
        (Vec::new(), native.context_guard.active_warnings_json())
    };
    if let Some(obj) = body.as_object_mut() {
        obj.insert("contextAlerts".into(), Value::Array(context_alerts));
        obj.insert("contextWarnings".into(), Value::Array(context_warnings));
        // Trabajos de handoff activos o recién terminados (normalmente vacío).
        native
            .context_guard
            .handoff_jobs
            .ensure_loaded(&native.options().hooks);
        obj.insert(
            "handoffJobs".into(),
            Value::Array(native.context_guard.handoff_jobs.list_json()),
        );
    }
    reply(StatusCode::OK, &body)
}

async fn seen(native: &Native, request: &Request) -> Answer {
    let session = request
        .data
        .as_ref()
        .and_then(|data| data.get("session"))
        .and_then(Value::as_str)
        .unwrap_or("")
        .to_owned();
    if !py::is_session(&session) {
        return reply(
            StatusCode::BAD_REQUEST,
            &json!({"error": "Sesión inválida"}),
        );
    }
    let path = native.options().hooks.join(SEEN_FILE);
    let Ok(guard) = files::FileLock::acquire_timeout(&path, files::LOCK_WAIT).await else {
        return reply(
            StatusCode::SERVICE_UNAVAILABLE,
            &json!({"error": "Marcas de sesión ocupadas"}),
        );
    };
    let now = (native.options().clock_seconds)();
    let written = tokio::task::spawn_blocking(move || {
        let _guard = guard;
        mark_seen(&path, &session, now)
    })
    .await;
    match written {
        Ok(Ok(())) => reply(StatusCode::OK, &json!({"ok": true})),
        _ => reply(
            StatusCode::INTERNAL_SERVER_ERROR,
            &json!({"error": "No se pudo guardar la marca"}),
        ),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn card(session: &str, pane: &str, status: &str, ts: f64) -> Value {
        json!({
            "project": "Proyecto ⫽".to_owned() + pane.trim_start_matches('%'),
            "session": session,
            "pane": pane,
            "agent": "claude",
            "status": status,
            "detail": "",
            "last": format!("**Listo** en `{pane}`"),
            "ts": ts,
            "alive": true,
            "split": true,
            "model": "claude-opus-5-5",
            "account": "main",
            "agentSessionId": format!("sid{}", pane.trim_start_matches('%')),
        })
    }

    fn ask_screen() -> Screen {
        screen::read("Do you want to proceed?\n❯ 1. Yes\n  2. No\n")
    }

    #[test]
    fn session_takes_its_most_urgent_pane() {
        let items = vec![
            card("term-a", "%1", "idle", 300.0),
            card("term-a", "%2", "idle", 100.0),
            card("term-a", "%3", "working", 200.0),
            card("term-b", "%4", "working", 50.0),
            card("term-b", "%5", "done", 60.0),
            card("term-c", "%6", "done", 10.0),
            card("term-c", "%7", "waiting", 20.0),
        ];
        let mut screens = HashMap::new();
        screens.insert("%2".to_owned(), ask_screen());
        screens.insert(
            "%6".to_owned(),
            screen::read("You've hit your usage limit. Try again at 3pm"),
        );
        let drafts = assemble(&items, &screens);
        let by: HashMap<&str, &Draft> = drafts.iter().map(|d| (d.session.as_str(), d)).collect();
        // Pregunta > trabajando > más reciente.
        assert_eq!(by["term-a"].pane, "%2");
        assert_eq!(by["term-a"].state, State::Ask);
        assert_eq!(by["term-a"].panes, 3);
        assert_eq!(by["term-a"].ask["options"][1]["label"], "No");
        assert_eq!(by["term-a"].label, "Proyecto");
        assert_eq!(by["term-a"].model, "opus-5.5", "Opus 5.5 keeps its .5");
        assert_eq!(by["term-a"].reply, "Listo en %2");
        assert_eq!(by["term-a"].sid, "sid2");
        // Trabajando gana a un `done` más reciente.
        assert_eq!(
            (by["term-b"].pane.as_str(), by["term-b"].state),
            ("%4", State::Work)
        );
        // El límite en pantalla gana a un `waiting` del hook sin menú.
        assert_eq!(
            (by["term-c"].pane.as_str(), by["term-c"].state),
            ("%6", State::Limit)
        );
        assert_eq!(by["term-c"].ask, Value::Null);
        // Orden de `ts`, más reciente primero.
        let order: Vec<&str> = drafts.iter().map(|d| d.session.as_str()).collect();
        assert_eq!(order, ["term-a", "term-b", "term-c"]);
    }

    #[test]
    fn hidden_dead_and_agentless_panes_are_left_out() {
        let mut dead = card("term-x", "%9", "idle", 1.0);
        dead["alive"] = json!(false);
        let mut shell = card("term-y", "%10", "idle", 1.0);
        shell["agent"] = Value::Null;
        let mut local = card("local", "%11", "idle", 1.0);
        local["project"] = json!("⌂ local");
        local["split"] = json!(false);
        let items = vec![
            card("hub", "%8", "idle", 1.0),
            card("control", "%12", "idle", 1.0),
            dead,
            shell,
            local,
        ];
        let drafts = assemble(&items, &HashMap::new());
        assert_eq!(drafts.len(), 1);
        assert_eq!(
            (drafts[0].session.as_str(), drafts[0].label.as_str()),
            ("local", "⌂ local")
        );
        assert_eq!(agent_panes(&items), vec!["%11".to_owned()]);
    }

    #[test]
    fn reply_prefers_detail_and_drops_heavy_markdown() {
        let mut item = card("term-a", "%1", "waiting", 5.0);
        item["detail"] =
            json!("## Resumen\n\n| a | b |\n|---|---|\n| 1 | 2 |\n\n**Ojo**: usa `cargo`\u{1f}fin");
        let drafts = assemble(&[item], &HashMap::new());
        assert_eq!(drafts[0].reply, "Resumen a · b 1 · 2 Ojo: usa cargo fin");
        assert_eq!(
            plain(&"x".repeat(2000), MAX_REPLY).chars().count(),
            MAX_REPLY
        );
        assert_eq!(plain("#hashtag no es título", 50), "#hashtag no es título");
    }

    #[test]
    fn unread_and_seen() {
        let mut items = vec![card("term-a", "%1", "idle", 100.0)];
        let drafts = assemble(&items, &HashMap::new());
        let d = &drafts[0];
        assert!(unread(d, 0.0));
        assert!(unread(d, 99.0));
        assert!(!unread(d, 100.0), "visto justo en la respuesta");
        assert!(!unread(d, 150.0));
        // Trabajando nunca es «sin leer»; sin respuesta tampoco.
        items[0]["status"] = json!("working");
        assert!(!unread(&assemble(&items, &HashMap::new())[0], 0.0));
        items[0]["status"] = json!("idle");
        items[0]["last"] = json!("");
        assert!(!unread(&assemble(&items, &HashMap::new())[0], 0.0));
        // Te espera: siempre cuenta.
        let mut screens = HashMap::new();
        screens.insert("%1".to_owned(), ask_screen());
        assert!(unread(&assemble(&items, &screens)[0], 1e12));
        let body = feed_json(
            7.5,
            &assemble(&items, &screens),
            &HashMap::from([("term-a".to_owned(), 3.0)]),
        );
        let entry = &body["sessions"][0];
        assert_eq!(body["now"], json!(7.5));
        assert_eq!(entry["seen"], json!(3.0));
        assert_eq!(entry["state"], "ask");
        assert_eq!(entry["unread"], true);
        let keys: Vec<&str> = entry
            .as_object()
            .unwrap()
            .keys()
            .map(String::as_str)
            .collect();
        assert_eq!(
            keys,
            [
                "session", "label", "state", "unread", "ts", "seen", "pane", "panes", "agent",
                "model", "effort", "prompt", "reply", "ask", "workSince", "account",
                "accountLabel", "guardHealth", "paneList"
            ]
        );
        assert_eq!(entry["guardHealth"]["status"], "ok");
        assert_eq!(entry["guardHealth"]["label"], "OK");
        let panes = entry["paneList"].as_array().unwrap();
        assert_eq!(panes.len(), 1);
        assert_eq!(panes[0]["pane"], "%1");
        assert_eq!(panes[0]["state"], "ask");
        assert_eq!(panes[0]["guardHealth"]["status"], "ok");
    }

    #[test]
    fn accounts_go_by_the_words_that_tell_them_apart() {
        let names = |list: &[&str]| short_labels(&list.iter().map(|s| s.to_string()).collect::<Vec<_>>());
        let l = names(&["main", "jesus-signara", "relotto-jesus"]);
        assert_eq!(l["main"], "main");
        assert_eq!(l["jesus-signara"], "signara");
        assert_eq!(l["relotto-jesus"], "relotto");
        // One account: nothing to tell apart.
        assert!(names(&["main"]).is_empty());
        // Two names that would read the same keep their full alias.
        let l = names(&["main", "jesus-relotto", "relotto-jesus"]);
        assert_eq!(l["jesus-relotto"], "jesus-relotto");
        assert_eq!(l["relotto-jesus"], "relotto-jesus");
        // A single named account keeps its whole name.
        assert_eq!(names(&["main", "work"])["work"], "work");
        let mut tools = AccountLabels::new();
        tools.insert("claude".into(), names(&["main", "jesus-signara", "relotto-jesus"]));
        assert_eq!(label_for(&tools, "claude", "jesus-signara"), "signara");
        assert_eq!(label_for(&tools, "claude", "otra"), "otra");
        assert_eq!(label_for(&tools, "claude", "unknown"), "");
        assert_eq!(label_for(&tools, "codex", "main"), "");
    }

    #[test]
    fn work_since_is_kept_while_it_works_and_forgotten_after() {
        let mut map = HashMap::new();
        // First seen working: its last event; later polls keep that start.
        assert_eq!(work_since(&mut map, "s".into(), true, 100.0, 130.0), json!(100.0));
        assert_eq!(work_since(&mut map, "s".into(), true, 125.0, 160.0), json!(100.0));
        // It stops: forgotten; working again starts a new count.
        assert_eq!(work_since(&mut map, "s".into(), false, 170.0, 170.0), Value::Null);
        assert_eq!(work_since(&mut map, "s".into(), true, 0.0, 200.0), json!(200.0));
    }

    #[test]
    fn seen_marks_are_stored_atomically_and_bounded() {
        let dir = std::env::temp_dir().join(format!("cmd-feed-seen-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join(SEEN_FILE);
        assert!(read_seen(&path).is_empty());
        mark_seen(&path, "term-a", 10.0).unwrap();
        mark_seen(&path, "term-b", 20.5).unwrap();
        mark_seen(&path, "term-a", 30.0).unwrap();
        let seen = read_seen(&path);
        assert_eq!(seen.get("term-a"), Some(&30.0));
        assert_eq!(seen.get("term-b"), Some(&20.5));
        for n in 0..MAX_SEEN + 5 {
            mark_seen(&path, &format!("s{n}"), 100.0 + n as f64).unwrap();
        }
        let seen = read_seen(&path);
        assert_eq!(seen.len(), MAX_SEEN);
        assert!(!seen.contains_key("term-a"), "las más viejas salen primero");
        std::fs::write(&path, b"{roto").unwrap();
        assert!(read_seen(&path).is_empty());
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn assemble_keeps_live_sibling_shell_pane_after_exit_in_split() {
        let items = vec![
            json!({"session": "term-split", "pane": "%1", "alive": true, "agent": "claude", "model": "claude-fable-5-2", "ts": 100.0}),
            json!({"session": "term-split", "pane": "%2", "alive": true, "agent": "", "ts": 101.0}),
            json!({"session": "term-shell-only", "pane": "%3", "alive": true, "agent": "", "ts": 102.0}),
        ];
        let drafts = assemble(&items, &HashMap::new());
        assert_eq!(drafts.len(), 1, "pure shell session must stay excluded");
        assert_eq!(drafts[0].session, "term-split");
        assert_eq!(drafts[0].pane, "%1", "primary pane remains the agent pane");
        assert_eq!(drafts[0].panes, 2);
        assert_eq!(drafts[0].pane_list.len(), 2);
        assert_eq!(drafts[0].pane_list[0].pane, "%1");
        assert_eq!(drafts[0].pane_list[1].pane, "%2");
        assert_eq!(drafts[0].pane_list[1].agent, "");
    }

    #[test]
    fn effort_propagates_to_feed_and_infers_agy_suffix() {
        let items = vec![
            json!({
                "session": "term-claude",
                "pane": "%1",
                "alive": true,
                "agent": "claude",
                "model": "claude-opus-5-6",
                "effort": "xhigh",
                "ts": 100.0
            }),
            json!({
                "session": "term-agy",
                "pane": "%2",
                "alive": true,
                "agent": "agy",
                "model": "gemini-4-neon-high",
                "effort": "",
                "ts": 99.0
            }),
            json!({
                "session": "term-qwen",
                "pane": "%3",
                "alive": true,
                "agent": "opencode",
                "model": "qwen-max",
                "effort": "",
                "ts": 98.0
            }),
        ];
        let body = feed_json(120.0, &assemble(&items, &HashMap::new()), &HashMap::new());
        let sessions = body["sessions"].as_array().unwrap();
        assert_eq!(sessions[0]["effort"], "xhigh");
        assert_eq!(sessions[0]["paneList"][0]["effort"], "xhigh");
        assert_eq!(sessions[1]["effort"], "high");
        assert_eq!(sessions[1]["paneList"][0]["effort"], "high");
        assert_eq!(sessions[2]["effort"], "");
        assert_eq!(sessions[2]["paneList"][0]["effort"], "");
    }
}
