//! Context Limit Monitor + Handoff-Terminate & Snooze API.
//!
//! Routes:
//! - `POST /api/session/handoff-terminate` (`{ session, pane, reopen }`)
//! - `POST /api/session/context-snooze` (`{ session, pane, deltaTokens }`)
//!
//! Also monitors live pane token counts (multi-provider via `harnessContract.contextMonitor`)
//! and emits `context_limit` events to BOTH `cc-notifyd` and the web/mobile feed
//! (`app-state` notices + `GET /session-feed`'s `contextAlerts`) whenever
//! `tokens >= popupTokens` (respecting per-pane snooze).
use super::{
    Answer, Entry, Fault, Key, Native, NativeOptions, NativeRoute, Verb,
    background::Stop,
    chat_sources, light, py, reply, sessions,
    usage::pane_models,
};
use crate::{HandlerError, Request};
use comandos_core::{
    harness_contract::{
        DEFAULT_POPUP_TOKENS, DEFAULT_SNOOZE_DELTA_TOKENS, context_monitor_for,
    },
    json::response_dumps,
    text::shlex_quote,
};
use comandos_runtime::{
    agent_procs,
    dialogs,
    pane_exit,
    pane_typing::TmuxResult,
    providers,
    session_configuration::{Env, ObserveCaches, TmuxSync},
};
use http::StatusCode;
use serde_json::{Map, Value, json};
use std::{
    collections::{BTreeSet, HashMap},
    fs,
    io::{Read, Seek, SeekFrom, Write},
    os::unix::fs::{OpenOptionsExt, PermissionsExt},
    path::{Path, PathBuf},
    sync::{Arc, Mutex},
    time::{Duration, Instant},
};
use tokio::runtime::Handle;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ContextGuardRoute {
    HandoffTerminate,
    ContextSnooze,
}

pub const ROUTES: &[Entry] = &[
    Entry {
        verb: Verb::Post,
        key: Key::Path("/api/session/handoff-terminate"),
        route: NativeRoute::ContextGuard(ContextGuardRoute::HandoffTerminate),
    },
    Entry {
        verb: Verb::Post,
        key: Key::Path("/api/session/context-snooze"),
        route: NativeRoute::ContextGuard(ContextGuardRoute::ContextSnooze),
    },
];

/// Minimum interval between on-poll context checks.
const POLL_MIN_INTERVAL: Duration = Duration::from_secs(5);
/// Periodic background check cadence.
const MONITOR_INTERVAL: Duration = Duration::from_secs(10);
/// Tail bytes read from JSONL transcripts to extract the latest turn usage.
const JSONL_TAIL_BYTES: u64 = 128 * 1024;
/// Bounds for `deltaTokens` on snooze.
const MIN_SNOOZE_DELTA: u64 = 1_000;
const MAX_SNOOZE_DELTA: u64 = 1_000_000;

/// Active context-limit alert for a pane (exposed in `GET /session-feed` under `contextAlerts`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ContextLimitAlert {
    pub session: String,
    pub pane: String,
    pub project: String,
    pub harness: String,
    pub model: String,
    pub tokens: u64,
    pub threshold: u64,
    pub event_id: String,
}

impl ContextLimitAlert {
    pub fn to_json(&self) -> Value {
        json!({
            "session": self.session,
            "pane": self.pane,
            "project": self.project,
            "harness": self.harness,
            "model": self.model,
            "tokens": self.tokens,
            "threshold": self.threshold,
            "eventId": self.event_id,
        })
    }

    pub fn title(&self) -> String {
        let k = self.threshold / 1_000;
        format!("Sesión cara (≥{k}k)")
    }

    pub fn body(&self) -> String {
        let tok_k = self.tokens / 1_000;
        let who = if self.project.is_empty() {
            &self.session
        } else {
            &self.project
        };
        let model_part = if self.model.is_empty() {
            String::new()
        } else {
            format!(" ({})", self.model)
        };
        format!(
            "{who} lleva {tok_k}k tokens{model_part}. Reinicia limpia con Handoff para ahorrar cuota."
        )
    }
}

/// Per-pane context-guard state: snooze thresholds, deduplication, and active alerts.
#[derive(Debug, Default)]
pub struct ContextGuardState {
    inner: Mutex<GuardInner>,
}

#[derive(Debug, Default)]
struct GuardInner {
    snoozed_until: HashMap<(String, String), u64>,
    last_tokens: HashMap<(String, String), u64>,
    alerted_threshold: HashMap<(String, String), u64>,
    active_alerts: HashMap<(String, String), ContextLimitAlert>,
    last_poll: Option<Instant>,
}

impl ContextGuardState {
    /// Returns the effective threshold for `(session, pane)`.
    pub fn effective_threshold(&self, session: &str, pane: &str, base: u64) -> u64 {
        let inner = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        let key = (session.to_owned(), pane.to_owned());
        inner
            .snoozed_until
            .get(&key)
            .copied()
            .unwrap_or(base)
            .max(base)
    }

    /// Snoozes alerts for `(session, pane)` by `delta_tokens` above the higher of
    /// its current threshold and its last observed token count.
    pub fn snooze(
        &self,
        session: &str,
        pane: &str,
        base_threshold: u64,
        delta_tokens: u64,
    ) -> u64 {
        let mut inner = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        let key = (session.to_owned(), pane.to_owned());
        let current_threshold = inner
            .snoozed_until
            .get(&key)
            .copied()
            .unwrap_or(base_threshold)
            .max(base_threshold);
        let observed = inner.last_tokens.get(&key).copied().unwrap_or(0);
        let anchor = current_threshold.max(observed);
        let next = anchor.saturating_add(delta_tokens);
        inner.snoozed_until.insert(key.clone(), next);
        inner.active_alerts.remove(&key);
        next
    }

    /// Clears all alert and snooze state for `(session, pane)` (e.g. after handoff/restart).
    pub fn clear_pane(&self, session: &str, pane: &str) {
        let mut inner = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        let key = (session.to_owned(), pane.to_owned());
        inner.snoozed_until.remove(&key);
        inner.last_tokens.remove(&key);
        inner.alerted_threshold.remove(&key);
        inner.active_alerts.remove(&key);
    }

    /// Evaluates one pane's token count against its threshold.
    /// Returns `Some(alert)` ONLY when a notification should be newly emitted
    /// (first crossing of the current effective threshold).
    #[allow(clippy::too_many_arguments)]
    pub fn observe_pane(
        &self,
        session: &str,
        pane: &str,
        project: &str,
        harness: &str,
        model: &str,
        tokens: u64,
        base_threshold: u64,
    ) -> Option<ContextLimitAlert> {
        let mut inner = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        let key = (session.to_owned(), pane.to_owned());
        inner.last_tokens.insert(key.clone(), tokens);
        let threshold = inner
            .snoozed_until
            .get(&key)
            .copied()
            .unwrap_or(base_threshold)
            .max(base_threshold);
        if tokens < threshold {
            inner.active_alerts.remove(&key);
            return None;
        }
        let already = inner.alerted_threshold.get(&key).copied();
        let existing_event_id = inner
            .active_alerts
            .get(&key)
            .map(|a| a.event_id.clone())
            .unwrap_or_default();
        let alert = ContextLimitAlert {
            session: session.to_owned(),
            pane: pane.to_owned(),
            project: if project.is_empty() {
                session.to_owned()
            } else {
                project.to_owned()
            },
            harness: harness.to_owned(),
            model: model.to_owned(),
            tokens,
            threshold,
            event_id: existing_event_id,
        };
        if already == Some(threshold) {
            // Keep active alert tokens updated if still visible, without re-emitting.
            if let Some(active) = inner.active_alerts.get_mut(&key) {
                active.tokens = tokens;
            }
            return None;
        }
        inner.alerted_threshold.insert(key.clone(), threshold);
        inner.active_alerts.insert(key, alert.clone());
        Some(alert)
    }

    /// Records the emitted `eventId` onto an active alert.
    pub fn set_event_id(&self, session: &str, pane: &str, event_id: String) {
        let mut inner = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        let key = (session.to_owned(), pane.to_owned());
        if let Some(alert) = inner.active_alerts.get_mut(&key) {
            alert.event_id = event_id;
        }
    }

    /// Removes dead panes so memory stays bounded.
    pub fn prune(&self, live: &BTreeSet<(String, String)>) {
        let mut inner = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        inner.snoozed_until.retain(|k, _| live.contains(k));
        inner.last_tokens.retain(|k, _| live.contains(k));
        inner.alerted_threshold.retain(|k, _| live.contains(k));
        inner.active_alerts.retain(|k, _| live.contains(k));
    }

    /// Active context alerts sorted by `(session, pane)` for `GET /session-feed`.
    pub fn active_alerts_json(&self) -> Vec<Value> {
        let inner = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        let mut alerts: Vec<&ContextLimitAlert> = inner.active_alerts.values().collect();
        alerts.sort_by(|a, b| a.session.cmp(&b.session).then(a.pane.cmp(&b.pane)));
        alerts.into_iter().map(ContextLimitAlert::to_json).collect()
    }

    /// Returns true if enough time passed since the last poll, updating the timestamp.
    pub fn claim_poll(&self, now: Instant) -> bool {
        let mut inner = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        if inner
            .last_poll
            .is_some_and(|prev| now.saturating_duration_since(prev) < POLL_MIN_INTERVAL)
        {
            return false;
        }
        inner.last_poll = Some(now);
        true
    }
}

// ---------------------------------------------------------------------------
// Multi-provider live token extraction
// ---------------------------------------------------------------------------

/// Extracts the latest context window token count from the tail of a JSONL transcript.
/// Supports Claude Code, Codex rollout, Grok, Oh My Pi, Muse Code, and generic usage lines.
pub fn extract_jsonl_context_tokens(tail: &str) -> Option<u64> {
    for line in tail.lines().rev() {
        let trimmed = line.trim();
        if trimmed.is_empty() || !trimmed.starts_with('{') {
            continue;
        }
        let Ok(v) = serde_json::from_str::<Value>(trimmed) else {
            continue;
        };
        // 1. Claude Code JSONL: {"type":"assistant","message":{"usage":{...}}}
        if let Some(usage) = v.get("message").and_then(|m| m.get("usage")).and_then(Value::as_object)
            && let Some(total) = sum_context_usage(usage)
        {
            return Some(total);
        }
        // 2. Codex rollout JSONL: {"type":"event_msg","payload":{"type":"token_count","info":{...}}}
        if v.get("type").and_then(Value::as_str) == Some("event_msg")
            && let Some(payload) = v.get("payload").and_then(Value::as_object)
            && payload.get("type").and_then(Value::as_str) == Some("token_count")
            && let Some(info) = payload.get("info").and_then(Value::as_object)
        {
            for key in ["last_token_usage", "total_token_usage"] {
                if let Some(usage) = info.get(key).and_then(Value::as_object)
                    && let Some(total) = sum_context_usage(usage)
                {
                    return Some(total);
                }
            }
        }
        // 3. Muse Code / runtime session event: {"payload":{"event":{"usage":{...}}}}
        if let Some(usage) = v
            .get("payload")
            .and_then(|p| p.get("event"))
            .and_then(|e| e.get("usage"))
            .and_then(Value::as_object)
            && let Some(total) = sum_context_usage(usage)
        {
            return Some(total);
        }
        // 4. Generic top-level usage object (Grok, OMP, etc.)
        if let Some(usage) = v.get("usage").and_then(Value::as_object)
            && let Some(total) = sum_context_usage(usage)
        {
            return Some(total);
        }
    }
    None
}

fn sum_context_usage(usage: &Map<String, Value>) -> Option<u64> {
    let get = |k: &str| usage.get(k).and_then(Value::as_u64).unwrap_or(0);
    let input = get("input_tokens").max(get("prompt_tokens"));
    let cache_create = get("cache_creation_input_tokens");
    let cache_read = get("cache_read_input_tokens").max(get("cached_input_tokens"));
    let sum = input.saturating_add(cache_create).saturating_add(cache_read);
    if sum > 0 {
        Some(sum)
    } else {
        let total = get("total_tokens");
        (total > 0).then_some(total)
    }
}

fn read_tail_string(path: &Path, max_bytes: u64) -> Option<String> {
    let mut file = fs::File::open(path).ok()?;
    let len = file.metadata().ok()?.len();
    if len == 0 {
        return None;
    }
    let start = len.saturating_sub(max_bytes);
    file.seek(SeekFrom::Start(start)).ok()?;
    let mut buf = Vec::with_capacity((len - start) as usize);
    file.read_to_end(&mut buf).ok()?;
    Some(String::from_utf8_lossy(&buf).into_owned())
}

/// Reads the live context token count for a pane from its transcript / session store.
pub fn read_pane_context_tokens(
    home: &Path,
    proc_root: &Path,
    harness: &str,
    source: &str,
    card: &Map<String, Value>,
) -> Option<u64> {
    // Direct transcriptPath on card (or resolved by source)
    if let Some(tp) = card
        .get("transcriptPath")
        .and_then(Value::as_str)
        .filter(|p| !p.is_empty())
    {
        let path = Path::new(tp);
        if path.is_file() && tp.ends_with(".jsonl") {
            let tail = read_tail_string(path, JSONL_TAIL_BYTES)?;
            return extract_jsonl_context_tokens(&tail);
        }
    }
    let sid = card
        .get("agentSessionId")
        .and_then(Value::as_str)
        .unwrap_or("");
    let cwd = card.get("cwd").and_then(Value::as_str).unwrap_or("");
    let account = card.get("account").and_then(Value::as_str).unwrap_or("");

    match source {
        "claude_jsonl" => {
            if sid.is_empty() {
                return None;
            }
            let path = find_claude_transcript(home, cwd, account, sid)?;
            let tail = read_tail_string(&path, JSONL_TAIL_BYTES)?;
            extract_jsonl_context_tokens(&tail)
        }
        "codex_rollout" => {
            let path = find_codex_rollout(home, sid)?;
            let tail = read_tail_string(&path, JSONL_TAIL_BYTES)?;
            extract_jsonl_context_tokens(&tail)
        }
        "omp_jsonl" | "muse_jsonl" => {
            if let Some(chat_sources::Source::File(path)) =
                chat_sources::locate(home, proc_root, card)
            {
                let tail = read_tail_string(Path::new(&path), JSONL_TAIL_BYTES)?;
                return extract_jsonl_context_tokens(&tail);
            }
            None
        }
        "opencode_sqlite" => {
            if let Some(chat_sources::Source::OpenCode { db, session }) =
                chat_sources::locate(home, proc_root, card)
            {
                return read_opencode_tokens(Path::new(&db), &session);
            }
            None
        }
        _ => {
            let _ = harness;
            None
        }
    }
}

fn find_claude_transcript(home: &Path, cwd: &str, account: &str, sid: &str) -> Option<PathBuf> {
    if sid.contains(['/', '\\']) || sid.contains("..") {
        return None;
    }
    let filename = format!("{sid}.jsonl");
    let mut bases = Vec::new();
    if !account.is_empty() && account != "main" {
        bases.push(home.join(".claude-accounts").join(account).join("projects"));
    }
    bases.push(home.join(".claude/projects"));
    if !cwd.is_empty() {
        let slug = cwd.replace(['/', '.'], "-");
        for base in &bases {
            let candidate = base.join(&slug).join(&filename);
            if candidate.is_file() {
                return Some(candidate);
            }
        }
    }
    for base in bases {
        let Ok(dirs) = fs::read_dir(base) else {
            continue;
        };
        for entry in dirs.flatten() {
            let candidate = entry.path().join(&filename);
            if candidate.is_file() {
                return Some(candidate);
            }
        }
    }
    None
}

fn find_codex_rollout(home: &Path, sid: &str) -> Option<PathBuf> {
    if sid.is_empty() || sid.contains(['/', '\\']) || sid.contains("..") {
        return None;
    }
    let root = home.join(".codex/sessions");
    if !root.is_dir() {
        return None;
    }
    // Walk up to 4 levels deep (YYYY/MM/DD/rollout-...-<sid>.jsonl)
    fn walk(dir: &Path, sid: &str, depth: usize) -> Option<PathBuf> {
        if depth == 0 {
            return None;
        }
        let entries = fs::read_dir(dir).ok()?;
        for entry in entries.flatten() {
            let path = entry.path();
            if path.is_dir() {
                if let Some(found) = walk(&path, sid, depth - 1) {
                    return Some(found);
                }
            } else if let Some(name) = path.file_name().and_then(|n| n.to_str())
                && name.ends_with(".jsonl")
                && name.contains(sid)
            {
                return Some(path);
            }
        }
        None
    }
    walk(&root, sid, 4)
}

fn read_opencode_tokens(db: &Path, session: &str) -> Option<u64> {
    let conn = rusqlite::Connection::open_with_flags(
        db,
        rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY | rusqlite::OpenFlags::SQLITE_OPEN_NO_MUTEX,
    )
    .ok()?;
    let data: String = conn
        .query_row(
            "SELECT data FROM message WHERE session_id = ?1 ORDER BY time_created DESC LIMIT 1",
            rusqlite::params![session],
            |r| r.get(0),
        )
        .ok()?;
    let v: Value = serde_json::from_str(&data).ok()?;
    let tokens = v.get("tokens").and_then(Value::as_object)?;
    let input = tokens.get("input").and_then(Value::as_u64).unwrap_or(0);
    let cache_read = tokens
        .get("cache")
        .and_then(|c| c.get("read"))
        .and_then(Value::as_u64)
        .unwrap_or(0);
    let cache_write = tokens
        .get("cache")
        .and_then(|c| c.get("write"))
        .and_then(Value::as_u64)
        .unwrap_or(0);
    let total = input.saturating_add(cache_read).saturating_add(cache_write);
    (total > 0).then_some(total)
}

// ---------------------------------------------------------------------------
// Alert emission + periodic/on-poll monitor
// ---------------------------------------------------------------------------

/// Emits a `context_limit` alert to BOTH `app-state` (`GET /notices`) and `cc-notifyd`
/// (`POST /notify` with `kind: "context_limit"`).
pub async fn emit_context_limit_alert(native: &Native, alert: &ContextLimitAlert) {
    let title = alert.title();
    let body = alert.body();
    let source_event_id = format!(
        "context_limit:{}:{}:{}",
        alert.session, alert.pane, alert.threshold
    );
    if let Some(event_id) = pane_models::notice_emit_for_pane(
        native,
        "context_limit",
        &title,
        &body,
        Some(&alert.project),
        Some(&alert.session),
        Some(&alert.pane),
        Some(&source_event_id),
    )
    .await
    {
        native
            .context_guard
            .set_event_id(&alert.session, &alert.pane, event_id);
    }

    let payload = json!({
        "title": title,
        "body": body,
        "session": alert.session,
        "kind": "context_limit",
        "project": alert.project,
        "options": "",
        "full": body,
        "pane": alert.pane,
    });
    if let Ok(serialized) = response_dumps(&payload) {
        native.options().notifyd.post(serialized).await;
    }
}

/// Evaluates a batch of live pane cards (from `/state`) and emits `context_limit`
/// alerts for any pane that crosses its `popupTokens` threshold.
pub async fn evaluate_cards(native: &Native, items: &[Value], registry: &Value) {
    let opts = native.options();
    let home = opts.home.clone();
    let proc_root = opts.proc_root.clone();
    let mut live = BTreeSet::new();
    let mut candidates = Vec::new();
    for item in items.iter().filter_map(Value::as_object) {
        if item.get("alive") != Some(&Value::Bool(true)) {
            continue;
        }
        let session = item
            .get("session")
            .and_then(Value::as_str)
            .unwrap_or("");
        let pane = item.get("pane").and_then(Value::as_str).unwrap_or("");
        let harness = item.get("agent").and_then(Value::as_str).unwrap_or("");
        if session.is_empty() || pane.is_empty() || harness.is_empty() {
            continue;
        }
        live.insert((session.to_owned(), pane.to_owned()));
        let contract = context_monitor_for(registry, harness).unwrap_or_default();
        if !contract.popup_required {
            continue;
        }
        candidates.push((
            session.to_owned(),
            pane.to_owned(),
            item.get("project")
                .and_then(Value::as_str)
                .unwrap_or(session)
                .to_owned(),
            harness.to_owned(),
            item.get("model")
                .and_then(Value::as_str)
                .unwrap_or("")
                .to_owned(),
            contract.source,
            contract.popup_tokens,
            item.clone(),
        ));
    }
    native.context_guard.prune(&live);

    let measured: Vec<(String, String, String, String, String, u64, u64)> =
        tokio::task::spawn_blocking(move || {
            let mut out = Vec::new();
            for (session, pane, project, harness, model, source, popup_tokens, card) in candidates {
                // Allow a direct numeric `contextTokens` field on card if already computed.
                let tokens = card
                    .get("contextTokens")
                    .and_then(Value::as_u64)
                    .or_else(|| {
                        read_pane_context_tokens(&home, &proc_root, &harness, &source, &card)
                    });
                if let Some(tokens) = tokens {
                    out.push((session, pane, project, harness, model, tokens, popup_tokens));
                }
            }
            out
        })
        .await
        .unwrap_or_default();

    for (session, pane, project, harness, model, tokens, popup_tokens) in measured {
        if let Some(alert) = native.context_guard.observe_pane(
            &session,
            &pane,
            &project,
            &harness,
            &model,
            tokens,
            popup_tokens,
        ) {
            emit_context_limit_alert(native, &alert).await;
        }
    }
}

fn load_providers_json(opts: &NativeOptions) -> Value {
    let Some(repo) = &opts.repo_root else {
        return Value::Null;
    };
    fs::read_to_string(repo.join("config/providers.json"))
        .ok()
        .and_then(|s| serde_json::from_str(&s).ok())
        .unwrap_or(Value::Null)
}

/// Runs one context check pass (throttled to `POLL_MIN_INTERVAL`).
pub async fn poll_if_due(native: &Native) {
    if !native.context_guard.claim_poll(Instant::now()) {
        return;
    }
    let Ok(states) = native.states_cached().await else {
        return;
    };
    let opts = native.options().clone();
    let registry = tokio::task::spawn_blocking(move || load_providers_json(&opts))
        .await
        .unwrap_or(Value::Null);
    evaluate_cards(native, &states.items, &registry).await;
}

/// Spawns the periodic context-limit monitor loop owned by `background::Owner`.
pub fn start_monitor(native: &Arc<Native>, stop: Arc<Stop>) -> bool {
    let weak = Arc::downgrade(native);
    native
        .tasks()
        .spawn(async move {
            loop {
                tokio::select! {
                    () = stop.wait() => break,
                    () = tokio::time::sleep(MONITOR_INTERVAL) => {}
                }
                let Some(native) = weak.upgrade() else {
                    break;
                };
                if !native.enabled() || stop.is_set() {
                    break;
                }
                poll_if_due(&native).await;
            }
        })
        .is_ok()
}

// ---------------------------------------------------------------------------
// HTTP Route Handlers
// ---------------------------------------------------------------------------

pub async fn answer(native: &Arc<Native>, route: ContextGuardRoute, request: &Request) -> Answer {
    match route {
        ContextGuardRoute::HandoffTerminate => handoff_terminate(native, request).await,
        ContextGuardRoute::ContextSnooze => context_snooze(native, request).await,
    }
}

async fn context_snooze(native: &Native, request: &Request) -> Answer {
    let data = light::data(request)?;
    let session = data
        .get("session")
        .and_then(Value::as_str)
        .unwrap_or("")
        .to_owned();
    let pane = data
        .get("pane")
        .and_then(Value::as_str)
        .unwrap_or("")
        .to_owned();
    if !py::is_session(&session) || py::is_pane(&pane) != Some(true) {
        return reply(
            StatusCode::BAD_REQUEST,
            &json!({"ok": false, "error": "sesión y pane exactos requeridos"}),
        );
    }
    let delta = data
        .get("deltaTokens")
        .and_then(Value::as_u64)
        .unwrap_or(DEFAULT_SNOOZE_DELTA_TOKENS)
        .clamp(MIN_SNOOZE_DELTA, MAX_SNOOZE_DELTA);
    let next = native
        .context_guard
        .snooze(&session, &pane, DEFAULT_POPUP_TOKENS, delta);
    reply(
        StatusCode::OK,
        &json!({
            "ok": true,
            "session": session,
            "pane": pane,
            "nextThreshold": next,
        }),
    )
}

/// Builds a fresh 0k launch command for `harness` that passes the handoff file path.
pub fn fresh_reopen_command(harness: &str, fresh_cmd: &str, handoff_path: &Path) -> String {
    let prompt = format!(
        "Lee el handoff en {} y continúa la tarea desde ahí (sesión limpia 0k).",
        handoff_path.display()
    );
    let quoted_prompt = shlex_quote(&prompt);
    let trimmed = fresh_cmd.trim();
    match harness {
        "claude" | "codex" | "grok" | "agy" | "omp" | "muse" => {
            format!("{trimmed} {quoted_prompt}")
        }
        "opencode" => format!("{trimmed} --prompt {quoted_prompt}"),
        _ => trimmed.to_owned(),
    }
}

/// Writes `content` to `<hooks>/session-handoffs/<id>.md` with mode `0600` (`0700` dir).
pub fn write_handoff_file(
    hooks: &Path,
    session: &str,
    pane: &str,
    now_ms: i64,
    content: &str,
) -> std::io::Result<PathBuf> {
    let dir = hooks.join("session-handoffs");
    fs::create_dir_all(&dir)?;
    let _ = fs::set_permissions(&dir, fs::Permissions::from_mode(0o700));
    let mut rand = [0u8; 4];
    let _ = getrandom::fill(&mut rand);
    let hex: String = rand.iter().map(|b| format!("{b:02x}")).collect();
    let pane_digits = pane.trim_start_matches('%');
    let safe_sess: String = session
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '-') {
                c
            } else {
                '-'
            }
        })
        .take(40)
        .collect();
    let filename = format!("{safe_sess}-p{pane_digits}-{now_ms}-{hex}.md");
    let path = dir.join(filename);
    let mut file = fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(&path)?;
    file.write_all(content.as_bytes())?;
    file.sync_all()?;
    fs::set_permissions(&path, fs::Permissions::from_mode(0o600))?;
    Ok(path)
}

/// Builds a lightweight `pane_exit` `Env` suitable for `capture_handoff`, `exit_current`,
/// `restore_shell_tty`, and `send_configuration_command`.
fn build_lightweight_env(opts: &NativeOptions, handle: Handle) -> Env {
    let tmux_client = opts.tmux.clone();
    let tmux_fn: TmuxSync = Arc::new(move |args: &[&str]| {
        let out = tmux_client
            .run_blocking(&handle, args)
            .map_err(|e| e.python_message().unwrap_or_else(|| "tmux no respondió".into()))?;
        Ok(TmuxResult {
            returncode: i32::from(!out.ok),
            stdout: out.stdout,
            stderr: out.stderr,
        })
    });
    let clock = opts.clock_seconds.clone();
    let repo_root = opts
        .repo_root
        .clone()
        .unwrap_or_else(|| opts.cwd.clone());
    Env {
        tmux: tmux_fn,
        home: opts.home.clone(),
        hooks: opts.hooks.clone(),
        proc_root: opts.proc_root.clone(),
        registry: load_providers_json(opts),
        matrix: Vec::new(),
        repo_root: repo_root.clone(),
        cwd: opts.cwd.clone(),
        search_path: opts.search_path.clone(),
        proxy_port: 18765,
        environ: HashMap::new(),
        journal: opts.journal_db.clone(),
        owner: i64::from(std::process::id()),
        sleep: std::thread::sleep,
        clock: Arc::new(move || clock()),
        working: Arc::new(|_, _| Ok(false)),
        trust_ledger: Arc::new(|_| {}),
        caches: Arc::new(Mutex::new(ObserveCaches::default())),
        dialogs: Arc::new(dialogs::DialogCache::new(&repo_root)),
    }
}

/// Finds a direct or descendant live child process of `pane_pid` (preferring a known agent).
fn locate_pane_process(
    proc_root: &Path,
    pane_pid: i64,
    registry: &Value,
) -> Option<(i64, String, String)> {
    let agents = providers::agent_set(None, registry);
    let aliases = providers::process_aliases(&agents, registry);
    let procs = agent_procs::agent_procs_for_agents(proc_root, &aliases, &agents)
        .unwrap_or_default();
    for info in procs {
        let mut cur = info.pid;
        for _ in 0..8 {
            if cur == pane_pid {
                let started = agent_procs::process_start(proc_root, info.pid);
                return Some((info.pid, info.agent, started));
            }
            let ppid = agent_procs::parent_pid(proc_root, cur);
            if ppid <= 1 || ppid == cur {
                break;
            }
            cur = ppid;
        }
    }
    // Fallback: any direct child of pane_pid (useful in tests with stub processes)
    if let Ok(entries) = fs::read_dir(proc_root) {
        for entry in entries.flatten() {
            let Some(name) = entry.file_name().to_str().map(str::to_owned) else {
                continue;
            };
            let Ok(pid) = name.parse::<i64>() else {
                continue;
            };
            if pid <= 0 || pid == pane_pid {
                continue;
            }
            if agent_procs::parent_pid(proc_root, pid) == pane_pid {
                let started = agent_procs::process_start(proc_root, pid);
                let cmdline = agent_procs::proc_cmdline(proc_root, pid);
                let prog = cmdline
                    .first()
                    .and_then(|s| Path::new(s).file_name())
                    .and_then(|n| n.to_str())
                    .unwrap_or("agent")
                    .to_owned();
                return Some((pid, prog, started));
            }
        }
    }
    None
}

async fn handoff_terminate(native: &Arc<Native>, request: &Request) -> Answer {
    let data = light::data(request)?;
    let session = data
        .get("session")
        .and_then(Value::as_str)
        .unwrap_or("")
        .to_owned();
    let pane = data
        .get("pane")
        .and_then(Value::as_str)
        .unwrap_or("")
        .to_owned();
    let reopen = data
        .get("reopen")
        .and_then(Value::as_bool)
        .unwrap_or(true);
    if !py::is_session(&session) || py::is_pane(&pane) != Some(true) {
        return reply(
            StatusCode::BAD_REQUEST,
            &json!({"ok": false, "error": "sesión y pane exactos requeridos"}),
        );
    }

    // Verify pane belongs to session and fetch cwd + pane_pid.
    let opts = native.options().clone();
    let info_out = opts
        .tmux
        .run(&[
            "display-message",
            "-p",
            "-t",
            &pane,
            "#{session_name}\t#{pane_id}\t#{pane_current_path}\t#{pane_pid}",
        ])
        .await
        .map_err(|_| Fault::Error(HandlerError::Failure))?;
    if !info_out.ok {
        return reply(
            StatusCode::NOT_FOUND,
            &json!({"ok": false, "error": "pane no encontrado en tmux"}),
        );
    }
    let parts: Vec<&str> = info_out.stdout.trim().split('\t').collect();
    if parts.len() < 4 || parts[0] != session || parts[1] != pane {
        return reply(
            StatusCode::CONFLICT,
            &json!({"ok": false, "error": "el pane ya no pertenece a esa sesión"}),
        );
    }
    let cwd = parts[2].to_owned();
    let pane_pid: i64 = parts[3].parse().unwrap_or(0);
    let now_ms = (opts.clock)();
    let handle = Handle::current();
    let session_c = session.clone();
    let pane_c = pane.clone();

    let result = tokio::task::spawn_blocking(move || -> Result<(PathBuf, bool, bool), String> {
        let env = build_lightweight_env(&opts, handle);
        let found = if pane_pid > 0 {
            locate_pane_process(&opts.proc_root, pane_pid, &env.registry)
        } else {
            None
        };
        let (agent_pid, harness, started) = match found {
            Some((pid, h, st)) => (pid, h, st),
            None => (0, "claude".to_owned(), String::new()),
        };

        // Optional transcript path lookup for richer handoff (only if valid on disk).
        let (sid, transcript_path) = if harness == "claude" && agent_pid > 0 {
            let cmdline = agent_procs::proc_cmdline(&opts.proc_root, agent_pid);
            let resume_sid = cmdline
                .windows(2)
                .find_map(|w| matches!(w[0].as_str(), "--resume" | "-r").then(|| w[1].clone()));
            if let Some(s) = resume_sid
                && let Some(tp) = find_claude_transcript(&opts.home, &cwd, "", &s)
                && let Some(tp_str) = tp.to_str()
            {
                (s, tp_str.to_owned())
            } else {
                (String::new(), String::new())
            }
        } else {
            (String::new(), String::new())
        };

        // 1. Capture handoff via pane_exit::capture_handoff and save with 0600 permissions.
        let handoff_text = pane_exit::capture_handoff(
            &env,
            &pane_c,
            &harness,
            &harness,
            &cwd,
            &sid,
            &transcript_path,
        )
        .map_err(|_| "no se pudo capturar el handoff del pane".to_owned())?;
        let handoff_path =
            write_handoff_file(&opts.hooks, &session_c, &pane_c, now_ms, &handoff_text)
                .map_err(|e| format!("no se pudo guardar el archivo de handoff: {e}"))?;

        // 2. Cleanly terminate the agent process (SIGTERM verified on exact PID + start time).
        let closed = if agent_pid > 0 {
            let graceful = matches!(
                harness.as_str(),
                "claude" | "acp" | "codex" | "grok" | "opencode" | "agy" | "omp" | "muse" | "gemini"
            );
            if graceful {
                pane_exit::exit_current(&env, &pane_c, agent_pid, &harness, Some(&started))
                    .unwrap_or(false)
            } else {
                // Non-interactive / unknown child process: direct verified SIGTERM.
                pane_exit::stop_owned_startup(&env, agent_pid, &started).unwrap_or(false)
            }
        } else {
            true
        };

        // 3. Optionally reopen fresh 0k session with handoff loaded.
        let mut reopened = false;
        if reopen && closed {
            let _ = pane_exit::restore_shell_tty(&env, &pane_c);
            let target_harness = if matches!(
                harness.as_str(),
                "claude" | "codex" | "grok" | "opencode" | "agy" | "omp" | "muse" | "gemini"
            ) {
                harness.as_str()
            } else {
                "claude"
            };
            let fresh_base = sessions::agent_fresh(&opts, target_harness)
                .unwrap_or_else(|_| target_harness.to_owned());
            let launch_cmd = fresh_reopen_command(target_harness, &fresh_base, &handoff_path);
            if pane_exit::send_configuration_command(&env, &pane_c, &launch_cmd).is_ok() {
                reopened = true;
            }
        }
        Ok((handoff_path, closed, reopened))
    })
    .await
    .map_err(|_| Fault::Error(HandlerError::Failure))?;

    match result {
        Ok((handoff_path, closed, reopened)) => {
            native.context_guard.clear_pane(&session, &pane);
            reply(
                StatusCode::OK,
                &json!({
                    "ok": true,
                    "handoffPath": handoff_path.display().to_string(),
                    "closed": closed,
                    "reopened": reopened,
                }),
            )
        }
        Err(message) => reply(
            StatusCode::INTERNAL_SERVER_ERROR,
            &json!({"ok": false, "error": message}),
        ),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::dash::native::{
        Native, NativeOptions,
        tmux::Tmux,
        usage::pane_models::{NotifyFuture, NotifyPost},
    };
    use bytes::Bytes;
    use http::Method;
    use std::net::{Ipv4Addr, SocketAddr};
    use std::sync::atomic::{AtomicUsize, Ordering};

    fn test_post(target: &str, data: Value) -> Request {
        Request {
            method: Method::POST,
            target: target.into(),
            peer: SocketAddr::from((Ipv4Addr::LOCALHOST, 0)),
            headers: Vec::new(),
            body: Bytes::new(),
            data: Some(data),
            internal_producer: false,
        }
    }

    struct SpyNotify {
        posts: Mutex<Vec<Value>>,
    }

    impl SpyNotify {
        fn new() -> Self {
            Self {
                posts: Mutex::new(Vec::new()),
            }
        }
        fn take(&self) -> Vec<Value> {
            self.posts.lock().unwrap().clone()
        }
    }

    impl NotifyPost for SpyNotify {
        fn post(&self, body: String) -> NotifyFuture {
            if let Ok(v) = serde_json::from_str(&body) {
                self.posts.lock().unwrap().push(v);
            }
            Box::pin(async {})
        }
    }

    fn temp_dir(tag: &str) -> PathBuf {
        static SEQ: AtomicUsize = AtomicUsize::new(0);
        let n = SEQ.fetch_add(1, Ordering::Relaxed);
        let dir = std::env::temp_dir().join(format!(
            "cmd-ctx-guard-{tag}-{}-{n}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn extract_jsonl_context_tokens_supports_claude_codex_and_generic() {
        // Claude JSONL: input + cache_creation + cache_read
        let claude_tail = concat!(
            "{\"type\":\"user\",\"message\":{\"content\":\"hi\"}}\n",
            "{\"type\":\"assistant\",\"message\":{\"usage\":{\"input_tokens\":5000,\"cache_creation_input_tokens\":20000,\"cache_read_input_tokens\":185000,\"output_tokens\":800}}}\n"
        );
        assert_eq!(extract_jsonl_context_tokens(claude_tail), Some(210_000));

        // Codex rollout JSONL
        let codex_tail = r#"{"type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":140000,"cached_input_tokens":75000}}}}"#;
        assert_eq!(extract_jsonl_context_tokens(codex_tail), Some(215_000));

        // Muse / generic usage
        let generic_tail = r#"{"payload":{"event":{"kind":"model_completed","usage":{"input_tokens":205000}}}}"#;
        assert_eq!(extract_jsonl_context_tokens(generic_tail), Some(205_000));

        assert_eq!(extract_jsonl_context_tokens("not json\n"), None);
    }

    #[test]
    fn context_guard_state_alert_snooze_and_retrigger() {
        let state = ContextGuardState::default();
        // Below 200k -> no alert
        assert!(
            state
                .observe_pane("proj", "%1", "Proj", "claude", "opus", 199_999, 200_000)
                .is_none()
        );
        // Crossing 200k -> emits once
        let first = state
            .observe_pane("proj", "%1", "Proj", "claude", "opus", 205_000, 200_000)
            .expect("should alert on crossing 200k");
        assert_eq!(first.tokens, 205_000);
        assert_eq!(first.threshold, 200_000);
        assert_eq!(state.active_alerts_json().len(), 1);

        // Same threshold again -> deduped (no repeat emit)
        assert!(
            state
                .observe_pane("proj", "%1", "Proj", "claude", "opus", 210_000, 200_000)
                .is_none()
        );

        // Snooze +50k -> next threshold is max(200k, 210k) + 50k = 260k, active alert cleared
        let next = state.snooze("proj", "%1", 200_000, 50_000);
        assert_eq!(next, 260_000);
        assert!(state.active_alerts_json().is_empty());

        // Below 260k -> still quiet
        assert!(
            state
                .observe_pane("proj", "%1", "Proj", "claude", "opus", 259_000, 200_000)
                .is_none()
        );
        // Crossing 260k -> emits again
        let second = state
            .observe_pane("proj", "%1", "Proj", "claude", "opus", 262_000, 200_000)
            .expect("should alert after snoozed threshold");
        assert_eq!(second.threshold, 260_000);
    }

    #[tokio::test]
    async fn emit_context_limit_notifies_notifyd_app_state_and_feed() {
        let dir = temp_dir("emit");
        let hooks = dir.join(".claude/hooks");
        fs::create_dir_all(&hooks).unwrap();
        let state_db = hooks.join("app-state.sqlite3");
        let spy = Arc::new(SpyNotify::new());
        let mut opts = NativeOptions::for_home(&dir, state_db.clone());
        opts.notifyd = spy.clone();
        opts.repo_root = Some(PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../.."));
        let native = Arc::new(Native::new(opts));

        // Create a synthetic Claude JSONL over 200k tokens
        let transcript = dir.join("sess-1.jsonl");
        fs::write(
            &transcript,
            "{\"type\":\"assistant\",\"message\":{\"usage\":{\"input_tokens\":10000,\"cache_read_input_tokens\":205000}}}\n",
        )
        .unwrap();

        let registry: Value = serde_json::from_str(
            &fs::read_to_string(
                PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../config/providers.json"),
            )
            .unwrap(),
        )
        .unwrap();
        let cards = vec![json!({
            "alive": true,
            "session": "demo-app",
            "pane": "%42",
            "project": "DemoApp",
            "agent": "claude",
            "model": "claude-opus-5-5",
            "transcriptPath": transcript.display().to_string(),
        })];

        evaluate_cards(&native, &cards, &registry).await;

        // 1. cc-notifyd received kind="context_limit"
        let posts = spy.take();
        assert_eq!(posts.len(), 1);
        assert_eq!(posts[0]["kind"], "context_limit");
        assert_eq!(posts[0]["session"], "demo-app");
        assert_eq!(posts[0]["pane"], "%42");

        // 2. active_alerts populated for web/mobile feed
        let active = native.context_guard.active_alerts_json();
        assert_eq!(active.len(), 1);
        assert_eq!(active[0]["tokens"], 215_000);
        assert_eq!(active[0]["threshold"], 200_000);
        assert!(!active[0]["eventId"].as_str().unwrap_or("").is_empty());

        // 3. app-state received the context_limit event
        let count: i64 = match native
            .with_state(|b| {
                b.conn
                    .query_row(
                        "SELECT COUNT(*) FROM events WHERE kind = 'context_limit'",
                        [],
                        |r| r.get(0),
                    )
                    .unwrap_or(0)
            })
            .await
        {
            Ok(n) => n,
            Err(_) => panic!("with_state failed"),
        };
        assert_eq!(count, 1);

        // 4. Snooze via POST /api/session/context-snooze clears active alert
        let snooze_req = test_post(
            "/api/session/context-snooze",
            json!({"session": "demo-app", "pane": "%42", "deltaTokens": 50000}),
        );
        let snooze_reply = match answer(&native, ContextGuardRoute::ContextSnooze, &snooze_req).await
        {
            Ok(r) => r,
            Err(_) => panic!("snooze failed"),
        };
        assert_eq!(snooze_reply.status, StatusCode::OK);
        assert!(native.context_guard.active_alerts_json().is_empty());

        native.shutdown().await;
        let _ = fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn handoff_terminate_endpoint_with_private_tmux_saves_0600_kills_and_reopens() {
        let dir = temp_dir("tmux");
        let hooks = dir.join(".claude/hooks");
        fs::create_dir_all(&hooks).unwrap();
        // Configure a harmless fresh command so reopen never invokes a real LLM!
        fs::write(
            hooks.join("cc-notify.conf"),
            "AGENT_FRESH_CLAUDE=\"echo REOPENED_OK\"\n",
        )
        .unwrap();
        let tmux_dir = dir.join("tmux-sock");
        fs::create_dir_all(&tmux_dir).unwrap();
        let tmux = Tmux::private(&tmux_dir);

        // Start an isolated private tmux session running a harmless shell + sleep 60 child.
        let started = tmux
            .run(&[
                "new-session",
                "-d",
                "-s",
                "test-ctx",
                "-c",
                dir.to_str().unwrap(),
                "echo WORKING_CONTEXT_LINE; sleep 60; exec bash",
            ])
            .await;
        let Ok(out) = started else {
            let _ = fs::remove_dir_all(&dir);
            return;
        };
        if !out.ok {
            let _ = tmux.run(&["kill-server"]).await;
            let _ = fs::remove_dir_all(&dir);
            return;
        }
        // Let the child `sleep 60` spawn.
        tokio::time::sleep(Duration::from_millis(300)).await;
        let pane_out = tmux
            .run(&["list-panes", "-t", "=test-ctx", "-F", "#{pane_id}"])
            .await
            .unwrap();
        let pane_id = pane_out
            .stdout
            .lines()
            .next()
            .unwrap_or("")
            .trim()
            .to_owned();
        assert!(pane_id.starts_with('%'), "pane_id={pane_id:?} stderr={:?}", pane_out.stderr);

        let state_db = hooks.join("app-state.sqlite3");
        let mut opts = NativeOptions::for_home(&dir, state_db);
        opts.tmux = tmux.clone();
        opts.repo_root = Some(PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../.."));
        let native = Arc::new(Native::new(opts));

        let req = test_post(
            "/api/session/handoff-terminate",
            json!({
                "session": "test-ctx",
                "pane": pane_id,
                "reopen": true
            }),
        );
        let reply = match answer(&native, ContextGuardRoute::HandoffTerminate, &req).await {
            Ok(r) => r,
            Err(_) => panic!("handoff-terminate failed"),
        };
        assert_eq!(reply.status, StatusCode::OK);
        let body_bytes = match reply.body {
            crate::ReplyBody::Bytes(b) => b,
            _ => panic!("expected bytes body"),
        };
        let body: Value = serde_json::from_slice(&body_bytes).unwrap();
        assert_eq!(body["ok"], true);
        assert_eq!(body["closed"], true);
        assert_eq!(body["reopened"], true);

        let handoff_path = PathBuf::from(body["handoffPath"].as_str().unwrap());
        assert!(handoff_path.is_file(), "handoff file must exist");
        let mode = fs::metadata(&handoff_path).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode, 0o600, "handoff file must have 0600 permissions");
        let content = fs::read_to_string(&handoff_path).unwrap();
        assert!(content.contains("# Handoff de ComandOS"));
        assert!(content.contains("WORKING_CONTEXT_LINE"));

        // Clean up private tmux server BEFORE deleting tempdir (per CLAUDE.md!)
        native.shutdown().await;
        let _ = tmux.run(&["kill-server"]).await;
        let _ = fs::remove_dir_all(&dir);
    }
}
