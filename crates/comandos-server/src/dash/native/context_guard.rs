//! Context Limit Monitor + Handoff-Terminate, 1-Prompt Ignore & Re-Trigger API.
//!
//! Routes:
//! - `POST /api/session/handoff-terminate` (`{ session, pane, reopen }`)
//! - `POST /api/session/exit-pane` (`{ session, pane, closeTerminal }`)
//! - `POST /api/session/context-snooze` (`{ session, pane, mode?: "this_prompt" }`)
//! - `POST /api/session/context-prompt` (`{ session, pane }`)
//! - `POST /api/sessions/close-shell-only` (`{ dryRun?: bool }`)
//!
//! Monitors live pane token counts (multi-provider via `harnessContract.contextMonitor`),
//! exposes preventive warnings (`>= 120k`) in `GET /session-feed` (`contextWarnings`),
//! and emits incisive `context_limit` alerts (`>= 200k`) to BOTH `cc-notifyd` and
//! `GET /session-feed` (`contextAlerts`) on EVERY user prompt (with 1-prompt ignore only).
use super::{
    Answer, Entry, Fault, Key, Native, NativeOptions, NativeRoute, Verb,
    background::Stop,
    chat_sources, light, py, reply, sessions,
    usage::pane_models,
};
use crate::{HandlerError, Request};
use comandos_core::{
    harness_contract::{
        DEFAULT_POPUP_TOKENS, DEFAULT_WARN_TOKENS, context_monitor_for,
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
    sync::{Arc, LazyLock, Mutex},
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};
use tokio::runtime::Handle;

mod handoff_job;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ContextGuardRoute {
    HandoffTerminate,
    HandoffStatus,
    ExitPane,
    ContextSnooze,
    ContextPrompt,
    CloseShellOnly,
    CleanupStaleAi,
    HubApprovalRequest,
    HubApprovalStatus,
    HubApprovalDecide,
    SystemHealth,
    RunDoctor,
    SkillCandidateDismiss,
    SkillCandidateRestore,
    SkillCandidateForge,
    AiControl,
}

pub const ROUTES: &[Entry] = &[
    Entry {
        verb: Verb::Post,
        key: Key::Path("/api/session/ai-control"),
        route: NativeRoute::ContextGuard(ContextGuardRoute::AiControl),
    },
    Entry {
        verb: Verb::Post,
        key: Key::Path("/api/session/handoff-terminate"),
        route: NativeRoute::ContextGuard(ContextGuardRoute::HandoffTerminate),
    },
    Entry {
        verb: Verb::Get,
        key: Key::Path("/api/session/handoff-status"),
        route: NativeRoute::ContextGuard(ContextGuardRoute::HandoffStatus),
    },
    Entry {
        verb: Verb::Post,
        key: Key::Path("/api/session/exit-pane"),
        route: NativeRoute::ContextGuard(ContextGuardRoute::ExitPane),
    },
    Entry {
        verb: Verb::Post,
        key: Key::Path("/api/session/context-snooze"),
        route: NativeRoute::ContextGuard(ContextGuardRoute::ContextSnooze),
    },
    Entry {
        verb: Verb::Post,
        key: Key::Path("/api/session/context-prompt"),
        route: NativeRoute::ContextGuard(ContextGuardRoute::ContextPrompt),
    },
    Entry {
        verb: Verb::Post,
        key: Key::Path("/api/sessions/close-shell-only"),
        route: NativeRoute::ContextGuard(ContextGuardRoute::CloseShellOnly),
    },
    Entry {
        verb: Verb::Post,
        key: Key::Path("/api/sessions/cleanup-stale-ai"),
        route: NativeRoute::ContextGuard(ContextGuardRoute::CleanupStaleAi),
    },
    Entry {
        verb: Verb::Post,
        key: Key::Path("/api/hub/approval-request"),
        route: NativeRoute::ContextGuard(ContextGuardRoute::HubApprovalRequest),
    },
    Entry {
        verb: Verb::Get,
        key: Key::Path("/api/hub/approval-status"),
        route: NativeRoute::ContextGuard(ContextGuardRoute::HubApprovalStatus),
    },
    Entry {
        verb: Verb::Post,
        key: Key::Path("/api/hub/approval-decide"),
        route: NativeRoute::ContextGuard(ContextGuardRoute::HubApprovalDecide),
    },
    Entry {
        verb: Verb::Get,
        key: Key::Path("/api/system-health"),
        route: NativeRoute::ContextGuard(ContextGuardRoute::SystemHealth),
    },
    Entry {
        verb: Verb::Post,
        key: Key::Path("/api/system-health/run-doctor"),
        route: NativeRoute::ContextGuard(ContextGuardRoute::RunDoctor),
    },
    Entry {
        verb: Verb::Post,
        key: Key::Path("/api/system-health/skill-candidate/dismiss"),
        route: NativeRoute::ContextGuard(ContextGuardRoute::SkillCandidateDismiss),
    },
    Entry {
        verb: Verb::Post,
        key: Key::Path("/api/system-health/skill-candidate/restore"),
        route: NativeRoute::ContextGuard(ContextGuardRoute::SkillCandidateRestore),
    },
    Entry {
        verb: Verb::Post,
        key: Key::Path("/api/system-health/skill-candidate/forge"),
        route: NativeRoute::ContextGuard(ContextGuardRoute::SkillCandidateForge),
    },
];

/// Claude prompt cache TTL is 5 minutes; sessions >= 150k idle >= 5m pay full cache_write on resume.
const COLD_CACHE_MIN_TOKENS: u64 = 150_000;
const COLD_CACHE_IDLE_SECS: u64 = 300;

fn now_epoch_secs() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

fn file_mtime_secs(path: &Path) -> Option<u64> {
    fs::metadata(path)
        .ok()?
        .modified()
        .ok()?
        .duration_since(UNIX_EPOCH)
        .ok()
        .map(|d| d.as_secs())
}

/// Minimum interval between on-poll context checks.
const POLL_MIN_INTERVAL: Duration = Duration::from_secs(5);
/// Periodic background check cadence.
const MONITOR_INTERVAL: Duration = Duration::from_secs(10);
/// Tail bytes read from JSONL transcripts to extract the latest turn usage.
const JSONL_TAIL_BYTES: u64 = 128 * 1024;
/// Threshold above which severity escalates to `critical`.
pub const CRITICAL_TOKENS: u64 = 420_000;
/// Number of ignored prompts after which severity escalates to `critical`.
pub const CRITICAL_IGNORED_COUNT: u32 = 2;
/// Anti-reflex cooldown in seconds before «Ignorar SOLO este prompt» unlocks.
pub const IGNORE_COOLDOWN_SECS: u32 = 3;

/// Computes the 1-decimal cost multiplier relative to a 100k baseline (min 1.0×).
pub fn compute_cost_multiplier(tokens: u64) -> f64 {
    ((tokens as f64 / 100_000.0).max(1.0) * 10.0).round() / 10.0
}

/// Classifies context severity:
/// - `"warn"` for `warn_threshold..popup_threshold` (120k..199k)
/// - `"critical"` for `>= 250k` or `ignored_count >= 2`
/// - `"high"` for `200k..249k` with `ignored_count < 2`
pub fn compute_severity(tokens: u64, popup_threshold: u64, ignored_count: u32) -> &'static str {
    if tokens < popup_threshold {
        "warn"
    } else if tokens >= CRITICAL_TOKENS || ignored_count >= CRITICAL_IGNORED_COUNT {
        "critical"
    } else {
        "high"
    }
}

/// Active context-limit alert or preventive warning for a pane
/// (exposed in `GET /session-feed` under `contextAlerts` and `contextWarnings`).
#[derive(Debug, Clone, PartialEq)]
pub struct ContextLimitAlert {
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
            "severity": self.severity,
            "promptSeq": self.prompt_seq,
            "ignoredCount": self.ignored_count,
            "costMultiplier": self.cost_multiplier,
            "ignoreCooldownSecs": self.ignore_cooldown_secs,
            "retriggersNextPrompt": self.retriggers_next_prompt,
        })
    }

    pub fn title(&self) -> String {
        let tok_k = self.tokens / 1_000;
        if self.severity == "critical" {
            if self.ignored_count > 0 {
                format!(
                    "COSTO CRÍTICO · {tok_k}k tokens (ignorado {} veces)",
                    self.ignored_count
                )
            } else {
                format!("COSTO CRÍTICO · {tok_k}k tokens")
            }
        } else {
            format!("SESIÓN QUEMANDO CUOTA · {tok_k}k tokens")
        }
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
            "{who}{model_part} reenvía {tok_k}k tokens en cada turno (~{:.1}× más caro). Haz Handoff ahora.",
            self.cost_multiplier
        )
    }
}

/// Per-pane tracked context state for preventive warnings (`>=120k`) and
/// per-prompt incisive re-triggers (`>=200k`).
#[derive(Debug, Clone)]
struct PaneRecord {
    session: String,
    pane: String,
    project: String,
    harness: String,
    model: String,
    tokens: u64,
    warn_threshold: u64,
    popup_threshold: u64,
    last_activity_secs: u64,
    prompt_seq: u64,
    ignored_prompt_seq: u64,
    alerted_prompt_seq: u64,
    ignored_count: u32,
    active_alert: Option<ContextLimitAlert>,
}

impl PaneRecord {
    fn is_cold_cache(&self, now_secs: u64) -> (bool, u64) {
        let idle_secs = now_secs.saturating_sub(self.last_activity_secs);
        let idle_minutes = idle_secs / 60;
        let cold = self.harness == "claude"
            && self.tokens >= COLD_CACHE_MIN_TOKENS
            && self.last_activity_secs > 0
            && idle_secs >= COLD_CACHE_IDLE_SECS;
        (cold, idle_minutes)
    }
    fn build_alert(&self, seq: u64) -> ContextLimitAlert {
        let severity = compute_severity(self.tokens, self.popup_threshold, self.ignored_count);
        let event_id = format!("ctx-{}-{}-p{seq}", self.session, self.pane);
        ContextLimitAlert {
            session: self.session.clone(),
            pane: self.pane.clone(),
            project: if self.project.is_empty() {
                self.session.clone()
            } else {
                self.project.clone()
            },
            harness: self.harness.clone(),
            model: self.model.clone(),
            tokens: self.tokens,
            threshold: self.popup_threshold,
            event_id,
            severity: severity.to_owned(),
            prompt_seq: seq,
            ignored_count: self.ignored_count,
            cost_multiplier: compute_cost_multiplier(self.tokens),
            ignore_cooldown_secs: IGNORE_COOLDOWN_SECS,
            retriggers_next_prompt: true,
        }
    }
}

/// Per-pane context-guard state: 1-prompt ignore tracking, per-prompt re-trigger,
/// active popups (`>= 200k`), and preventive warnings (`>= 120k`).
#[derive(Debug, Default)]
pub struct ContextGuardState {
    inner: Mutex<GuardInner>,
    /// Trabajos de handoff / cierre: como mucho uno por pane.
    pub(crate) handoff_jobs: handoff_job::HandoffJobs,
}

#[derive(Debug, Clone)]
pub(crate) struct AiControlLease {
    pub controller: String,
    pub pane: String,
    pub since: u64,
    pub last_at: u64,
    pub expires_at: u64,
}

#[derive(Debug, Default)]
struct GuardInner {
    panes: HashMap<(String, String), PaneRecord>,
    last_poll: Option<Instant>,
    ai_controls: HashMap<String, AiControlLease>,
}

impl ContextGuardState {
    /// Marks or clears AI-piloted control of [session] (e.g. when another AI
    /// controls this session via `enviar_a_sesion` or `POST /api/session/ai-control`).
    pub fn set_ai_control(
        &self,
        session: &str,
        pane: &str,
        controller: &str,
        active: bool,
        now_secs: u64,
        ttl_secs: u64,
    ) {
        let sess = session.trim();
        if sess.is_empty() {
            return;
        }
        let mut inner = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        if !active {
            inner.ai_controls.remove(sess);
            return;
        }
        let by: String = controller
            .trim()
            .chars()
            .filter(|c| !c.is_control())
            .take(24)
            .collect();
        let by = if by.is_empty() { "IA".to_owned() } else { by };
        let ttl = ttl_secs.clamp(30, 7200);
        let since = inner
            .ai_controls
            .get(sess)
            .filter(|prev| prev.expires_at >= now_secs && prev.controller == by)
            .map(|prev| prev.since)
            .unwrap_or(now_secs);
        inner.ai_controls.insert(
            sess.to_owned(),
            AiControlLease {
                controller: by,
                pane: pane.trim().to_owned(),
                since,
                last_at: now_secs,
                expires_at: now_secs.saturating_add(ttl),
            },
        );
    }

    /// Returns active AI-control JSON metadata for [session], pruning expired leases.
    pub fn active_ai_control_json(&self, session: &str, now_secs: u64) -> Option<Value> {
        let mut inner = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        inner.ai_controls.retain(|_, v| v.expires_at >= now_secs);
        inner.ai_controls.get(session).map(|v| {
            json!({
                "by": v.controller,
                "pane": v.pane,
                "since": v.since,
                "lastAt": v.last_at,
            })
        })
    }
    /// Ignores the active popup for the CURRENT prompt ONLY (`mode: "this_prompt"`).
    /// Increments `ignored_count`, hides the active popup for `current_prompt_seq`,
    /// and leaves the pane visible in `contextWarnings` (red banner until next prompt).
    /// Returns `(prompt_seq, ignored_count)`.
    pub fn ignore_this_prompt(&self, session: &str, pane: &str) -> (u64, u32) {
        let mut inner = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        let key = (session.to_owned(), pane.to_owned());
        let rec = inner.panes.entry(key).or_insert_with(|| PaneRecord {
            session: session.to_owned(),
            pane: pane.to_owned(),
            project: session.to_owned(),
            harness: String::new(),
            model: String::new(),
            tokens: 0,
            warn_threshold: DEFAULT_WARN_TOKENS,
            popup_threshold: DEFAULT_POPUP_TOKENS,
            last_activity_secs: 0,
            prompt_seq: 1,
            ignored_prompt_seq: 0,
            alerted_prompt_seq: 0,
            ignored_count: 0,
            active_alert: None,
        });
        let seq = rec.prompt_seq.max(1);
        rec.prompt_seq = seq;
        rec.ignored_prompt_seq = seq;
        rec.ignored_count = rec.ignored_count.saturating_add(1);
        rec.active_alert = None;
        (seq, rec.ignored_count)
    }

    /// Called whenever the user submits a new prompt to `(session, pane)` (via Web/APK
    /// `/send` or `/session/message`, or terminal hook `POST /api/session/context-prompt`).
    /// Bumps `prompt_seq` and, if the pane is `>= popup_threshold`, immediately emits a
    /// fresh `ContextLimitAlert` with a brand-new `eventId` (`ctx-{session}-{pane}-p{prompt_seq}`).
    ///
    /// If `pane` is not an exact `%N` id (e.g. session-wide `/send`), triggers every
    /// tracked pane in `session` that is currently `>= popup_threshold`.
    pub fn on_user_prompt(&self, session: &str, pane: &str) -> Vec<ContextLimitAlert> {
        let mut inner = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        let exact_pane = pane.starts_with('%');
        let mut emitted = Vec::new();
        for ((s, p), rec) in inner.panes.iter_mut() {
            if s != session {
                continue;
            }
            if exact_pane && p != pane {
                continue;
            }
            let next_seq = rec.prompt_seq.max(rec.ignored_prompt_seq).saturating_add(1);
            rec.prompt_seq = next_seq;
            if rec.tokens >= rec.popup_threshold {
                let alert = rec.build_alert(next_seq);
                rec.alerted_prompt_seq = next_seq;
                rec.active_alert = Some(alert.clone());
                emitted.push(alert);
            }
        }
        emitted
    }

    /// Clears all alert and ignore state for `(session, pane)` (e.g. after handoff/restart).
    pub fn clear_pane(&self, session: &str, pane: &str) {
        let mut inner = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        let key = (session.to_owned(), pane.to_owned());
        inner.panes.remove(&key);
    }

    /// Evaluates one pane's token count against its `warn_threshold` (`120k`) and
    /// `popup_threshold` (`200k`).
    ///
    /// Returns `Some(alert)` whenever a popup should be newly emitted:
    /// - first time crossing `popup_threshold`, OR
    /// - after a 1-prompt ignore when a new turn advances `tokens` (universal 10s fallback
    ///   for CLIs without prompt hooks), OR
    /// - after `on_user_prompt` bumped `prompt_seq > alerted_prompt_seq`.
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
        self.observe_pane_with_warn(
            session,
            pane,
            project,
            harness,
            model,
            tokens,
            DEFAULT_WARN_TOKENS.min(base_threshold),
            base_threshold,
        )
    }

    #[allow(clippy::too_many_arguments)]
    pub fn observe_pane_with_warn(
        &self,
        session: &str,
        pane: &str,
        project: &str,
        harness: &str,
        model: &str,
        tokens: u64,
        warn_threshold: u64,
        popup_threshold: u64,
    ) -> Option<ContextLimitAlert> {
        self.observe_pane_with_activity(
            session,
            pane,
            project,
            harness,
            model,
            tokens,
            warn_threshold,
            popup_threshold,
            now_epoch_secs(),
        )
    }

    #[allow(clippy::too_many_arguments)]
    pub fn observe_pane_with_activity(
        &self,
        session: &str,
        pane: &str,
        project: &str,
        harness: &str,
        model: &str,
        tokens: u64,
        warn_threshold: u64,
        popup_threshold: u64,
        last_activity_secs: u64,
    ) -> Option<ContextLimitAlert> {
        let mut inner = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        let key = (session.to_owned(), pane.to_owned());
        let clean_project = if project.is_empty() {
            session.to_owned()
        } else {
            project.to_owned()
        };
        let rec = inner.panes.entry(key).or_insert_with(|| PaneRecord {
            session: session.to_owned(),
            pane: pane.to_owned(),
            project: clean_project.clone(),
            harness: harness.to_owned(),
            model: model.to_owned(),
            tokens: 0,
            warn_threshold,
            popup_threshold,
            last_activity_secs,
            prompt_seq: 0,
            ignored_prompt_seq: 0,
            alerted_prompt_seq: 0,
            ignored_count: 0,
            active_alert: None,
        });
        let prev_tokens = rec.tokens;
        rec.project = clean_project;
        if !harness.is_empty() {
            rec.harness = harness.to_owned();
        }
        if !model.is_empty() {
            rec.model = model.to_owned();
        }
        rec.warn_threshold = warn_threshold;
        rec.popup_threshold = popup_threshold;
        rec.tokens = tokens;
        if last_activity_secs > 0 {
            rec.last_activity_secs = last_activity_secs;
        }

        if tokens < popup_threshold {
            rec.active_alert = None;
            if tokens < warn_threshold {
                rec.prompt_seq = 0;
                rec.ignored_prompt_seq = 0;
                rec.alerted_prompt_seq = 0;
                rec.ignored_count = 0;
            }
            return None;
        }

        // Pane is >= popup_threshold (200k).
        if rec.prompt_seq == 0 {
            rec.prompt_seq = 1;
        } else if rec.ignored_prompt_seq >= rec.prompt_seq
            && prev_tokens >= popup_threshold
            && tokens != prev_tokens
        {
            // Universal 10s fallback: transcript token signature advanced while >=200k
            // after an ignore -> bump prompt_seq automatically!
            rec.prompt_seq = rec.prompt_seq.saturating_add(1);
        }

        // Still ignored for this prompt? Keep active_alert cleared (banner remains in contextWarnings).
        if rec.prompt_seq <= rec.ignored_prompt_seq {
            rec.active_alert = None;
            return None;
        }

        // Already emitted for this prompt_seq? Refresh tokens/multiplier in place without re-emitting.
        if rec.alerted_prompt_seq == rec.prompt_seq {
            if let Some(active) = rec.active_alert.as_mut() {
                active.tokens = tokens;
                active.cost_multiplier = compute_cost_multiplier(tokens);
                active.severity =
                    compute_severity(tokens, popup_threshold, rec.ignored_count).to_owned();
                active.ignored_count = rec.ignored_count;
            }
            return None;
        }

        let seq = rec.prompt_seq;
        let alert = rec.build_alert(seq);
        rec.alerted_prompt_seq = seq;
        rec.active_alert = Some(alert.clone());
        Some(alert)
    }

    /// Removes dead panes so memory stays bounded.
    pub fn prune(&self, live: &BTreeSet<(String, String)>) {
        let mut inner = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        inner.panes.retain(|k, _| live.contains(k));
    }

    /// Active context popup alerts (`>= 200k`, not ignored for current prompt) sorted by `(session, pane)`.
    pub fn active_alerts_json(&self) -> Vec<Value> {
        let inner = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        let mut alerts: Vec<&ContextLimitAlert> = inner
            .panes
            .values()
            .filter_map(|r| r.active_alert.as_ref())
            .collect();
        alerts.sort_by(|a, b| a.session.cmp(&b.session).then(a.pane.cmp(&b.pane)));
        alerts.into_iter().map(ContextLimitAlert::to_json).collect()
    }

    /// Preventive context warnings (`>= 120k` amber, OR `>= 200k` red even after 1-prompt ignore)
    /// sorted by urgency (highest tokens first, then `(session, pane)`) for `GET /session-feed`.
    pub fn active_warnings_json(&self) -> Vec<Value> {
        let inner = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        let mut warnings: Vec<ContextLimitAlert> = inner
            .panes
            .values()
            .filter(|r| r.tokens >= r.warn_threshold)
            .map(|r| r.build_alert(r.prompt_seq))
            .collect();
        warnings.sort_by(|a, b| {
            b.tokens
                .cmp(&a.tokens)
                .then(a.session.cmp(&b.session))
                .then(a.pane.cmp(&b.pane))
        });
        warnings.into_iter().map(|w| w.to_json()).collect()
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

    /// Snapshot of `(tokens, warn_threshold, popup_threshold)` per `(session, pane)`.
    pub fn tokens_snapshot(&self) -> HashMap<(String, String), (u64, u64, u64)> {
        let inner = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        inner
            .panes
            .iter()
            .map(|(k, r)| (k.clone(), (r.tokens, r.warn_threshold, r.popup_threshold)))
            .collect()
    }

    /// Rich snapshot including passive Claude cold-cache state:
    /// `(tokens, warn_threshold, popup_threshold, cold_cache, idle_minutes)`.
    pub fn health_snapshot(&self, now_secs: u64) -> HashMap<(String, String), (u64, u64, u64, bool, u64)> {
        let inner = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        inner
            .panes
            .iter()
            .map(|(k, r)| {
                let (cold, idle_min) = r.is_cold_cache(now_secs);
                (k.clone(), (r.tokens, r.warn_threshold, r.popup_threshold, cold, idle_min))
            })
            .collect()
    }

    /// Lists stale expensive AI panes (`tokens >= min_tokens` AND `idle >= min_idle_secs`).
    pub fn stale_candidates(&self, min_tokens: u64, min_idle_secs: u64, now_secs: u64) -> Vec<Value> {
        let inner = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        let mut out: Vec<(u64, Value)> = inner
            .panes
            .values()
            .filter(|r| {
                r.tokens >= min_tokens
                    && r.last_activity_secs > 0
                    && now_secs.saturating_sub(r.last_activity_secs) >= min_idle_secs
            })
            .map(|r| {
                let (cold, idle_min) = r.is_cold_cache(now_secs);
                (
                    r.tokens,
                    json!({
                        "session": r.session,
                        "pane": r.pane,
                        "project": r.project,
                        "harness": r.harness,
                        "model": r.model,
                        "tokens": r.tokens,
                        "idleMinutes": idle_min,
                        "coldCache": cold,
                    }),
                )
            })
            .collect();
        out.sort_by(|a, b| b.0.cmp(&a.0));
        out.into_iter().map(|(_, v)| v).collect()
    }
}

// ---------------------------------------------------------------------------
// Per-pane Guard Health (0 LLM tokens: /proc sleep scan + observed tokens)
// ---------------------------------------------------------------------------

/// Live guard health for a single terminal pane.
/// Exposed as `guardHealth` in `GET /state`, `app-tab-models.json`, and `GET /session-feed`.
/// Labels are strictly emoji-free; colors and vector check icons are rendered by each client.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct GuardHealth {
    pub status: String,
    pub sleep_active: bool,
    pub tokens: u64,
    pub hub_active: bool,
    pub cold_cache: bool,
    pub idle_minutes: u64,
    pub label: String,
}

impl GuardHealth {
    pub fn compute(tokens: u64, sleep_active: bool, hub_active: bool) -> Self {
        Self::compute_with_thresholds(
            tokens,
            DEFAULT_WARN_TOKENS,
            DEFAULT_POPUP_TOKENS,
            sleep_active,
            hub_active,
        )
    }

    pub fn compute_with_thresholds(
        tokens: u64,
        warn_threshold: u64,
        popup_threshold: u64,
        sleep_active: bool,
        hub_active: bool,
    ) -> Self {
        Self::compute_with_cache(
            tokens,
            warn_threshold,
            popup_threshold,
            sleep_active,
            hub_active,
            false,
            0,
        )
    }

    pub fn compute_with_cache(
        tokens: u64,
        warn_threshold: u64,
        popup_threshold: u64,
        sleep_active: bool,
        hub_active: bool,
        cold_cache: bool,
        idle_minutes: u64,
    ) -> Self {
        let status = if sleep_active || tokens >= popup_threshold {
            "danger"
        } else if tokens >= warn_threshold || cold_cache {
            "warn"
        } else {
            "ok"
        };
        let label = if sleep_active {
            "sleep".to_owned()
        } else if tokens >= 1_000 {
            let k = tokens / 1_000;
            if cold_cache {
                format!("{k}k · frío {idle_minutes}m")
            } else if status == "ok" {
                format!("OK {k}k")
            } else {
                format!("{k}k")
            }
        } else {
            "OK".to_owned()
        };
        Self {
            status: status.to_owned(),
            sleep_active,
            tokens,
            hub_active,
            cold_cache,
            idle_minutes,
            label,
        }
    }

    pub fn to_json(&self) -> Value {
        json!({
            "status": self.status,
            "sleepActive": self.sleep_active,
            "tokens": self.tokens,
            "hubActive": self.hub_active,
            "coldCache": self.cold_cache,
            "idleMinutes": self.idle_minutes,
            "label": self.label,
        })
    }
}

pub fn default_guard_health_json() -> Value {
    GuardHealth::compute(0, false, true).to_json()
}

pub fn guard_health_rank(v: &Value) -> u8 {
    match v.get("status").and_then(Value::as_str).unwrap_or("ok") {
        "danger" => 2,
        "warn" => 1,
        _ => 0,
    }
}

/// Parses `(comm, ppid)` from Linux `/proc/<pid>/stat`.
fn parse_proc_stat(stat: &str) -> Option<(String, i64)> {
    let open = stat.find('(')?;
    let close = stat.rfind(')')?;
    if close <= open {
        return None;
    }
    let comm = stat[open + 1..close].to_owned();
    let after = stat[close + 1..].trim_start();
    let mut fields = after.split_whitespace();
    let _state = fields.next()?;
    let ppid = fields.next()?.parse::<i64>().ok()?;
    Some((comm, ppid))
}

/// Scans `proc_root` once and returns which `pane_pid`s have a literal `sleep` child/descendant
/// (ignoring any ancestor belonging to `cc-extensions` or `comandos`).
pub fn detect_sleep_panes(
    proc_root: &Path,
    pane_pids: &HashMap<(String, String), i64>,
) -> HashMap<(String, String), bool> {
    let mut out: HashMap<(String, String), bool> =
        pane_pids.keys().map(|k| (k.clone(), false)).collect();
    if pane_pids.is_empty() {
        return out;
    }
    let mut by_pid: HashMap<i64, Vec<(String, String)>> = HashMap::new();
    for (k, &pid) in pane_pids {
        if pid > 0 {
            by_pid.entry(pid).or_default().push(k.clone());
        }
    }
    if by_pid.is_empty() {
        return out;
    }
    let Ok(entries) = fs::read_dir(proc_root) else {
        return out;
    };
    let mut ppids: HashMap<i64, i64> = HashMap::new();
    let mut comms: HashMap<i64, String> = HashMap::new();
    let mut sleepers: Vec<i64> = Vec::new();
    for entry in entries.flatten() {
        let Some(name) = entry.file_name().to_str().map(str::to_owned) else {
            continue;
        };
        let Ok(pid) = name.parse::<i64>() else {
            continue;
        };
        if pid <= 0 {
            continue;
        }
        let Ok(stat) = fs::read_to_string(entry.path().join("stat")) else {
            continue;
        };
        let Some((comm, ppid)) = parse_proc_stat(&stat) else {
            continue;
        };
        if comm == "sleep" {
            sleepers.push(pid);
        }
        ppids.insert(pid, ppid);
        comms.insert(pid, comm);
    }
    for sleeper in sleepers {
        let mut cur = ppids.get(&sleeper).copied().unwrap_or(0);
        for _ in 0..16 {
            if cur <= 1 {
                break;
            }
            if let Some(c) = comms.get(&cur)
                && (c.contains("cc-extensions") || c.contains("comandos"))
            {
                break;
            }
            if let Some(keys) = by_pid.get(&cur) {
                for k in keys {
                    out.insert(k.clone(), true);
                }
                break;
            }
            let next = ppids.get(&cur).copied().unwrap_or(0);
            if next <= 1 || next == cur {
                break;
            }
            cur = next;
        }
    }
    out
}

/// Convenience single-pane check for whether `pane_pid` has a literal `sleep` descendant.
pub fn pane_has_sleep_descendant(proc_root: &Path, pane_pid: i64) -> bool {
    let mut map = HashMap::new();
    map.insert(("s".to_owned(), "%0".to_owned()), pane_pid);
    detect_sleep_panes(proc_root, &map)
        .get(&("s".to_owned(), "%0".to_owned()))
        .copied()
        .unwrap_or(false)
}

/// Whether the `/proc` `sleep`-process detector is enabled.
/// Off by default so benign shell `sleep` commands never trigger Handoff veils
/// or burn `/proc` scan CPU on every poll; opt-in via `COMANDOS_SLEEP_GUARD=1`.
pub fn sleep_guard_enabled() -> bool {
    std::env::var("COMANDOS_SLEEP_GUARD")
        .ok()
        .is_some_and(|v| matches!(v.trim().to_ascii_lowercase().as_str(), "1" | "true" | "yes"))
}

/// Annotates live `/state` items AND `app-tab-models.json` panes with `guardHealth`.
pub fn annotate_guard_health(
    items: &mut [Value],
    models: &mut Value,
    proc_root: &Path,
    pane_pids: &HashMap<(String, String), i64>,
    tokens_map: &HashMap<(String, String), (u64, u64, u64)>,
) {
    let sleep_map = if sleep_guard_enabled() {
        detect_sleep_panes(proc_root, pane_pids)
    } else {
        HashMap::new()
    };
    let mut by_pane: HashMap<(String, String), Value> = HashMap::new();
    for item in items.iter_mut() {
        let Some(obj) = item.as_object_mut() else {
            continue;
        };
        if obj.get("alive") != Some(&Value::Bool(true)) {
            continue;
        }
        let session = obj
            .get("session")
            .and_then(Value::as_str)
            .unwrap_or("")
            .to_owned();
        let pane = obj
            .get("pane")
            .and_then(Value::as_str)
            .unwrap_or("")
            .to_owned();
        if session.is_empty() || pane.is_empty() {
            continue;
        }
        let key = (session, pane);
        let sleep_active = sleep_map.get(&key).copied().unwrap_or(false);
        let (tokens, warn_t, popup_t) = tokens_map
            .get(&key)
            .copied()
            .unwrap_or_else(|| {
                let direct = obj
                    .get("contextTokens")
                    .and_then(Value::as_u64)
                    .unwrap_or(0);
                (direct, DEFAULT_WARN_TOKENS, DEFAULT_POPUP_TOKENS)
            });
        let health =
            GuardHealth::compute_with_thresholds(tokens, warn_t, popup_t, sleep_active, true)
                .to_json();
        obj.insert("guardHealth".into(), health.clone());
        by_pane.insert(key, health);
    }
    if let Some(sessions) = models.as_object_mut() {
        for (sess, doc) in sessions.iter_mut() {
            let Some(panes) = doc.get_mut("panes").and_then(Value::as_array_mut) else {
                continue;
            };
            for pane_val in panes.iter_mut() {
                let Some(pobj) = pane_val.as_object_mut() else {
                    continue;
                };
                let pane_id = pobj
                    .get("pane")
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .to_owned();
                let health = by_pane
                    .get(&(sess.clone(), pane_id))
                    .cloned()
                    .unwrap_or_else(default_guard_health_json);
                pobj.insert("guardHealth".into(), health);
            }
        }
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
        // 5. Antigravity CLI transcript line: top-level input_tokens + cache_read_tokens
        if let Some(obj) = v.as_object()
            && (obj.contains_key("input_tokens") || obj.contains_key("cache_read_tokens"))
            && let Some(total) = sum_context_usage(obj)
        {
            return Some(total);
        }
    }
    None
}

fn sum_context_usage(usage: &Map<String, Value>) -> Option<u64> {
    let get = |k: &str| usage.get(k).and_then(Value::as_u64).unwrap_or(0);
    let input = get("input_tokens")
        .max(get("prompt_tokens"))
        .max(get("inputTokens"));
    let cache_create = get("cache_creation_input_tokens").max(get("cacheCreationTokens"));
    let cache_read = get("cache_read_input_tokens")
        .max(get("cached_input_tokens"))
        .max(get("cache_read_tokens"))
        .max(get("cachedReadTokens"));
    let sum = input.saturating_add(cache_create).saturating_add(cache_read);
    if sum > 0 {
        Some(sum)
    } else {
        let total = get("total_tokens").max(get("totalTokens"));
        (total > 0).then_some(total)
    }
}

const JSONL_TOKEN_CACHE_CAP: usize = 512;
const PATH_LOCATE_CACHE_CAP: usize = 256;
const PATH_LOCATE_TTL: Duration = Duration::from_secs(15);

#[derive(Clone, Copy, PartialEq, Eq)]
struct FileStamp {
    len: u64,
    mtime_ns: u128,
}

fn file_stamp(path: &Path) -> Option<FileStamp> {
    let meta = fs::metadata(path).ok()?;
    let mtime_ns = meta
        .modified()
        .ok()
        .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
        .map_or(0, |d| d.as_nanos());
    Some(FileStamp {
        len: meta.len(),
        mtime_ns,
    })
}

static JSONL_TOKEN_CACHE: LazyLock<Mutex<HashMap<PathBuf, (FileStamp, Option<u64>)>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));

static PATH_LOCATE_CACHE: LazyLock<
    Mutex<HashMap<(String, String, String, String), (Instant, Option<PathBuf>)>>,
> = LazyLock::new(|| Mutex::new(HashMap::new()));

static PROVIDERS_JSON_CACHE: LazyLock<Mutex<Option<(PathBuf, FileStamp, Value)>>> =
    LazyLock::new(|| Mutex::new(None));

/// Progressive tail scan (128 KiB -> 512 KiB -> 2 MiB) so large tool results at the
/// tail of a transcript never hide the latest assistant usage record.
/// Cached by `(path, len, mtime_ns)` so unchanged transcripts cost 0 reads and 0 JSON parses.
fn read_jsonl_tokens_progressive(path: &Path) -> Option<u64> {
    let stamp = file_stamp(path)?;
    if stamp.len == 0 {
        return None;
    }
    if let Ok(guard) = JSONL_TOKEN_CACHE.lock()
        && let Some((cached_stamp, cached_val)) = guard.get(path)
        && *cached_stamp == stamp
    {
        return *cached_val;
    }
    let mut found = None;
    for cap in [JSONL_TAIL_BYTES, 512 * 1024, 2 * 1024 * 1024] {
        let Some(tail) = read_tail_string(path, cap) else {
            break;
        };
        if let Some(tokens) = extract_jsonl_context_tokens(&tail) {
            found = Some(tokens);
            break;
        }
        if stamp.len <= cap {
            break;
        }
    }
    if let Ok(mut guard) = JSONL_TOKEN_CACHE.lock() {
        if guard.len() >= JSONL_TOKEN_CACHE_CAP && !guard.contains_key(path) {
            guard.clear();
        }
        guard.insert(path.to_path_buf(), (stamp, found));
    }
    found
}

fn locate_transcript_cached(
    source: &str,
    sid: &str,
    cwd: &str,
    account: &str,
    finder: impl FnOnce() -> Option<PathBuf>,
) -> Option<PathBuf> {
    let key = (
        source.to_owned(),
        sid.to_owned(),
        cwd.to_owned(),
        account.to_owned(),
    );
    let now = Instant::now();
    if let Ok(guard) = PATH_LOCATE_CACHE.lock()
        && let Some((at, cached)) = guard.get(&key)
        && now.duration_since(*at) < PATH_LOCATE_TTL
    {
        match cached {
            Some(p) if p.is_file() => return Some(p.clone()),
            None => return None,
            Some(_) => {}
        }
    }
    let found = finder();
    if let Ok(mut guard) = PATH_LOCATE_CACHE.lock() {
        if guard.len() >= PATH_LOCATE_CACHE_CAP && !guard.contains_key(&key) {
            guard.clear();
        }
        guard.insert(key, (now, found.clone()));
    }
    found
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

/// Reads Gemini CLI session JSON (`~/.gemini/tmp/*/chats/session-*.json`) and returns
/// the latest turn's `tokens.input` (or `tokens.total`) plus file mtime.
fn read_gemini_session_tokens(home: &Path, sid: &str, direct_path: Option<&Path>) -> Option<(u64, u64)> {
    let parse_file = |path: &Path| -> Option<(u64, u64)> {
        let meta = fs::metadata(path).ok()?;
        if meta.len() > 16 * 1024 * 1024 {
            return None;
        }
        let mtime = file_mtime_secs(path).unwrap_or_else(now_epoch_secs);
        let raw = fs::read_to_string(path).ok()?;
        if path.extension().and_then(|e| e.to_str()) == Some("jsonl") {
            return extract_jsonl_context_tokens(&raw).map(|t| (t, mtime));
        }
        let doc: Value = serde_json::from_str(&raw).ok()?;
        let msgs = doc.get("messages")?.as_array()?;
        for msg in msgs.iter().rev() {
            if let Some(toks) = msg.get("tokens").and_then(Value::as_object) {
                let input = toks.get("input").and_then(Value::as_u64).unwrap_or(0);
                if input > 0 {
                    return Some((input, mtime));
                }
                let total = toks.get("total").and_then(Value::as_u64).unwrap_or(0);
                if total > 0 {
                    return Some((total, mtime));
                }
            }
        }
        None
    };

    if let Some(p) = direct_path
        && p.is_file()
    {
        return parse_file(p);
    }
    let tmp_root = home.join(".gemini/tmp");
    let entries = fs::read_dir(&tmp_root).ok()?;
    let mut best: Option<(u64, PathBuf)> = None;
    for proj in entries.flatten() {
        let chats = proj.path().join("chats");
        let Ok(files) = fs::read_dir(&chats) else {
            continue;
        };
        for f in files.flatten() {
            let p = f.path();
            let Some(name) = p.file_name().and_then(|n| n.to_str()) else {
                continue;
            };
            if !name.starts_with("session-") || !name.ends_with(".json") {
                continue;
            }
            if !sid.is_empty() && !name.contains(sid) {
                continue;
            }
            let mtime = file_mtime_secs(&p).unwrap_or(0);
            if best.as_ref().is_none_or(|(b, _)| mtime > *b) {
                best = Some((mtime, p));
            }
        }
    }
    best.and_then(|(_, p)| parse_file(&p))
}

/// Reads live context token count AND last-activity epoch seconds (`mtime`) for a pane.
pub fn read_pane_context_tokens_and_mtime(
    home: &Path,
    proc_root: &Path,
    harness: &str,
    source: &str,
    card: &Map<String, Value>,
) -> Option<(u64, u64)> {
    if let Some(tp) = card
        .get("transcriptPath")
        .and_then(Value::as_str)
        .filter(|p| !p.is_empty())
    {
        let path = Path::new(tp);
        if path.is_file() {
            if tp.ends_with(".jsonl") {
                let t = read_jsonl_tokens_progressive(path)?;
                return Some((t, file_mtime_secs(path).unwrap_or_else(now_epoch_secs)));
            }
            if source == "gemini_jsonl" && tp.ends_with(".json") {
                return read_gemini_session_tokens(home, "", Some(path));
            }
        }
    }
    let sid = card
        .get("agentSessionId")
        .and_then(Value::as_str)
        .unwrap_or("");
    let cwd = card.get("cwd").and_then(Value::as_str).unwrap_or("");
    let account = card
        .get("harnessAccount")
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
        .or_else(|| card.get("account").and_then(Value::as_str))
        .unwrap_or("");

    match source {
        "claude_jsonl" => {
            if sid.is_empty() {
                return None;
            }
            let path = locate_transcript_cached("claude_jsonl", sid, cwd, account, || {
                find_claude_transcript(home, cwd, account, sid)
            })?;
            let t = read_jsonl_tokens_progressive(&path)?;
            Some((t, file_mtime_secs(&path).unwrap_or_else(now_epoch_secs)))
        }
        "codex_rollout" => {
            let path = locate_transcript_cached("codex_rollout", sid, cwd, account, || {
                find_codex_rollout(home, sid)
            })?;
            let t = read_jsonl_tokens_progressive(&path)?;
            Some((t, file_mtime_secs(&path).unwrap_or_else(now_epoch_secs)))
        }
        "agy_sqlite" => {
            if sid.is_empty() || sid.contains(['/', '\\']) || sid.contains("..") {
                return None;
            }
            let transcript = home
                .join(".gemini/antigravity-cli/brain")
                .join(sid)
                .join(".system_generated/logs/transcript.jsonl");
            if transcript.is_file() {
                let t = read_jsonl_tokens_progressive(&transcript)?;
                return Some((t, file_mtime_secs(&transcript).unwrap_or_else(now_epoch_secs)));
            }
            None
        }
        "gemini_jsonl" => read_gemini_session_tokens(home, sid, None),
        "grok_jsonl" => read_grok_tokens(home, sid).map(|t| (t, now_epoch_secs())),
        "omp_jsonl" | "muse_jsonl" => {
            if let Some(chat_sources::Source::File(path)) =
                chat_sources::locate(home, proc_root, card)
            {
                let p = Path::new(&path);
                let t = read_jsonl_tokens_progressive(p)?;
                return Some((t, file_mtime_secs(p).unwrap_or_else(now_epoch_secs)));
            }
            None
        }
        "opencode_sqlite" => {
            if let Some(chat_sources::Source::OpenCode { db, session }) =
                chat_sources::locate(home, proc_root, card)
            {
                let p = Path::new(&db);
                let t = read_opencode_tokens(p, &session)?;
                return Some((t, file_mtime_secs(p).unwrap_or_else(now_epoch_secs)));
            }
            None
        }
        _ => {
            let _ = harness;
            None
        }
    }
}

/// Reads the live context token count for a pane from its transcript / session store.
pub fn read_pane_context_tokens(
    home: &Path,
    proc_root: &Path,
    harness: &str,
    source: &str,
    card: &Map<String, Value>,
) -> Option<u64> {
    read_pane_context_tokens_and_mtime(home, proc_root, harness, source, card).map(|(t, _)| t)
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
    // Also scan any remaining ~/.claude-accounts/*/projects when card.account is empty/stale.
    if let Ok(entries) = fs::read_dir(home.join(".claude-accounts")) {
        for entry in entries.flatten() {
            let p = entry.path().join("projects");
            if p.is_dir() && !bases.contains(&p) {
                bases.push(p);
            }
        }
    }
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

fn read_grok_tokens(home: &Path, sid: &str) -> Option<u64> {
    if sid.is_empty() || sid.contains(['/', '\\']) || sid.contains("..") {
        return None;
    }
    let root = home.join(".grok/sessions");
    let entries = fs::read_dir(&root).ok()?;
    for ws in entries.flatten() {
        let session_dir = ws.path().join(sid);
        if !session_dir.is_dir() {
            continue;
        }
        let usage_file = session_dir.join("usage.json");
        if usage_file.is_file()
            && let Ok(raw) = fs::read_to_string(&usage_file)
            && let Ok(v) = serde_json::from_str::<Value>(&raw)
        {
            if let Some(arr) = v.as_array() {
                for item in arr.iter().rev() {
                    if let Some(obj) = item.as_object()
                        && let Some(total) = sum_context_usage(obj)
                    {
                        return Some(total);
                    }
                }
            } else if let Some(obj) = v.as_object() {
                if let Some(turns) = obj.get("turns").and_then(Value::as_array) {
                    for item in turns.iter().rev() {
                        if let Some(tobj) = item.as_object()
                            && let Some(total) = sum_context_usage(tobj)
                        {
                            return Some(total);
                        }
                    }
                }
                if let Some(total) = sum_context_usage(obj) {
                    return Some(total);
                }
            }
        }
        for name in ["chat_history.jsonl", "updates.jsonl"] {
            let candidate = session_dir.join(name);
            if candidate.is_file()
                && let Some(total) = read_jsonl_tokens_progressive(&candidate)
            {
                return Some(total);
            }
        }
    }
    None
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
/// (`POST /notify` with `kind: "context_limit"` and full severity/progress/cooldown metadata).
pub async fn emit_context_limit_alert(native: &Native, alert: &ContextLimitAlert) {
    let title = alert.title();
    let body = alert.body();
    let _ = pane_models::notice_emit_for_pane(
        native,
        "context_limit",
        &title,
        &body,
        Some(&alert.project),
        Some(&alert.session),
        Some(&alert.pane),
        Some(&alert.event_id),
    )
    .await;

    let payload = json!({
        "title": title,
        "body": body,
        "session": alert.session,
        "kind": "context_limit",
        "project": alert.project,
        "options": "",
        "full": body,
        "pane": alert.pane,
        "eventId": alert.event_id,
        "severity": alert.severity,
        "tokens": alert.tokens,
        "threshold": alert.threshold,
        "promptSeq": alert.prompt_seq,
        "ignoredCount": alert.ignored_count,
        "costMultiplier": alert.cost_multiplier,
        "ignoreCooldownSecs": alert.ignore_cooldown_secs,
        "retriggersNextPrompt": alert.retriggers_next_prompt,
    });
    if let Ok(serialized) = response_dumps(&payload) {
        native.options().notifyd.post(serialized).await;
    }
}

/// Whether intrusive blocking `context_limit` modals / `cc-notifyd` "Ignorar" popups
/// are enabled. Off by default (passive chips/bars remain active); opt-in via
/// `COMANDOS_CONTEXT_POPUPS=1`.
pub fn blocking_popups_enabled() -> bool {
    std::env::var("COMANDOS_CONTEXT_POPUPS")
        .ok()
        .is_some_and(|v| matches!(v.trim().to_ascii_lowercase().as_str(), "1" | "true" | "yes"))
}

/// Dismisses any floating `waiting` popup in `cc-notifyd` for `(session, pane)`.
pub async fn dismiss_waiting_popup(native: &Native, session: &str, pane: &str) {
    if session.is_empty() && pane.is_empty() {
        return;
    }
    let payload = json!({
        "session": session,
        "pane": pane,
        "kind": "waiting",
    });
    if let Ok(serialized) = response_dumps(&payload) {
        native.options().notifyd.dismiss(serialized).await;
    }
}

/// Handles a newly submitted user prompt for `(session, pane)` (from Web/APK `/send`,
/// `/session/message`, or terminal hook `POST /api/session/context-prompt`).
/// Dismisses any open `waiting` popup for that pane and re-emits a fresh `context_limit`
/// alert immediately if blocking popups are enabled and `>= 200k`.
pub async fn on_user_prompt_event(
    native: &Native,
    session: &str,
    pane: &str,
) -> Vec<ContextLimitAlert> {
    dismiss_waiting_popup(native, session, pane).await;
    let alerts = native.context_guard.on_user_prompt(session, pane);
    if blocking_popups_enabled() {
        for alert in &alerts {
            emit_context_limit_alert(native, alert).await;
        }
    }
    alerts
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
        // Sin alerta a media operación ni sobre la tarjeta de la sesión que
        // un handoff acaba de cerrar (la caché tarda en ver la nueva).
        if native
            .context_guard
            .handoff_jobs
            .suppresses_alert(session, pane, item)
        {
            continue;
        }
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
            contract.warn_tokens,
            contract.popup_tokens,
            item.clone(),
        ));
    }
    native.context_guard.prune(&live);
    // Los trabajos terminados se podan contra los panes que EXISTEN en tmux
    // (no contra `live`, que solo trae panes con agente: un trabajo en error
    // tras cerrar el agente debe seguir visible con su «Reintentar»). Solo se
    // consulta a tmux cuando hay algún trabajo terminado.
    let jobs = &native.context_guard.handoff_jobs;
    if jobs.has_terminal() {
        if let Ok(out) = opts
            .tmux
            .run(&["list-panes", "-a", "-F", "#{session_name}\t#{pane_id}"])
            .await
            && out.ok
        {
            let panes: BTreeSet<(String, String)> = out
                .stdout
                .lines()
                .filter_map(|line| line.split_once('\t'))
                .map(|(s, p)| (s.to_owned(), p.trim().to_owned()))
                .collect();
            jobs.prune(&panes);
        }
    } else {
        jobs.sweep_stale();
    }

    let measured: Vec<(String, String, String, String, String, u64, u64, u64, u64)> =
        tokio::task::spawn_blocking(move || {
            let mut out = Vec::new();
            for (
                session,
                pane,
                project,
                harness,
                model,
                source,
                warn_tokens,
                popup_tokens,
                card,
            ) in candidates
            {
                // Allow a direct numeric `contextTokens` field on card if already computed.
                let reading = card
                    .get("contextTokens")
                    .and_then(Value::as_u64)
                    .map(|t| (t, now_epoch_secs()))
                    .or_else(|| {
                        read_pane_context_tokens_and_mtime(&home, &proc_root, &harness, &source, &card)
                    });
                if let Some((tokens, mtime_secs)) = reading {
                    out.push((
                        session,
                        pane,
                        project,
                        harness,
                        model,
                        tokens,
                        warn_tokens,
                        popup_tokens,
                        mtime_secs,
                    ));
                }
            }
            out
        })
        .await
        .unwrap_or_default();

    for (session, pane, project, harness, model, tokens, warn_tokens, popup_tokens, mtime_secs) in
        measured
    {
        if let Some(alert) = native.context_guard.observe_pane_with_activity(
            &session,
            &pane,
            &project,
            &harness,
            &model,
            tokens,
            warn_tokens,
            popup_tokens,
            mtime_secs,
        ) && blocking_popups_enabled()
        {
            emit_context_limit_alert(native, &alert).await;
        }
    }
}

fn load_providers_json(opts: &NativeOptions) -> Value {
    let Some(repo) = &opts.repo_root else {
        return Value::Null;
    };
    let path = repo.join("config/providers.json");
    let Some(stamp) = file_stamp(&path) else {
        return Value::Null;
    };
    if let Ok(guard) = PROVIDERS_JSON_CACHE.lock()
        && let Some((cached_path, cached_stamp, cached_val)) = guard.as_ref()
        && *cached_path == path
        && *cached_stamp == stamp
    {
        return cached_val.clone();
    }
    let val = fs::read_to_string(&path)
        .ok()
        .and_then(|s| serde_json::from_str(&s).ok())
        .unwrap_or(Value::Null);
    if let Ok(mut guard) = PROVIDERS_JSON_CACHE.lock() {
        *guard = Some((path, stamp, val.clone()));
    }
    val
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
        ContextGuardRoute::HandoffTerminate => {
            handoff_job::handoff_terminate(native, request).await
        }
        ContextGuardRoute::HandoffStatus => handoff_job::handoff_status(native, request).await,
        ContextGuardRoute::ExitPane => exit_pane(native, request).await,
        ContextGuardRoute::ContextSnooze => context_snooze(native, request).await,
        ContextGuardRoute::ContextPrompt => context_prompt(native, request).await,
        ContextGuardRoute::CloseShellOnly => close_shell_only(native, request).await,
        ContextGuardRoute::CleanupStaleAi => cleanup_stale_ai(native, request).await,
        ContextGuardRoute::HubApprovalRequest => hub_approval_request(native, request).await,
        ContextGuardRoute::HubApprovalStatus => hub_approval_status(request).await,
        ContextGuardRoute::HubApprovalDecide => hub_approval_decide(native, request).await,
        ContextGuardRoute::SystemHealth => super::system_health::get_health().await,
        ContextGuardRoute::RunDoctor => super::system_health::run_doctor().await,
        ContextGuardRoute::SkillCandidateDismiss => {
            super::system_health::dismiss_skill_candidate(request).await
        }
        ContextGuardRoute::SkillCandidateRestore => {
            super::system_health::restore_skill_candidate(request).await
        }
        ContextGuardRoute::SkillCandidateForge => {
            super::system_health::forge_skill_candidate(request).await
        }
        ContextGuardRoute::AiControl => ai_control(native, request).await,
    }
}

async fn ai_control(native: &Arc<Native>, request: &Request) -> Answer {
    let data: Map<String, Value> = serde_json::from_slice(&request.body).unwrap_or_default();
    let session = data
        .get("session")
        .and_then(Value::as_str)
        .unwrap_or("")
        .trim();
    if session.is_empty() || session.len() > 120 {
        return reply(
            StatusCode::BAD_REQUEST,
            &json!({"ok": false, "error": "session invalida"}),
        );
    }
    let pane = data.get("pane").and_then(Value::as_str).unwrap_or("").trim();
    let controller = data
        .get("controller")
        .and_then(Value::as_str)
        .unwrap_or("IA");
    let active = data.get("active").and_then(Value::as_bool).unwrap_or(true);
    let ttl_secs = data.get("ttlSecs").and_then(Value::as_u64).unwrap_or(1800);
    let now = (native.options().clock_seconds)().max(0.0) as u64;
    native
        .context_guard
        .set_ai_control(session, pane, controller, active, now, ttl_secs);
    let current = native.context_guard.active_ai_control_json(session, now);
    reply(
        StatusCode::OK,
        &json!({
            "ok": true,
            "session": session,
            "active": current.is_some(),
            "aiControl": current,
        }),
    )
}

pub(super) fn sleep_guard_enabled_pub() -> bool {
    sleep_guard_enabled()
}

static HUB_APPROVAL_HISTORY: LazyLock<Mutex<Vec<Value>>> = LazyLock::new(|| Mutex::new(Vec::new()));

fn push_hub_history(entry: Value) {
    let mut ring = HUB_APPROVAL_HISTORY.lock().unwrap_or_else(|e| e.into_inner());
    ring.insert(0, entry);
    ring.truncate(30);
}

pub(super) fn hub_approvals_snapshot() -> Value {
    let now = now_epoch_secs();
    let pending: Vec<Value> = {
        let mut map = HUB_APPROVALS.lock().unwrap_or_else(|e| e.into_inner());
        prune_expired_approvals(&mut map, now);
        map.values()
            .map(|v| {
                json!({
                    "id": v.id,
                    "server": v.server,
                    "tool": v.tool,
                    "status": v.status,
                    "expiresAtSecs": v.expires_at_secs,
                })
            })
            .collect()
    };
    let history = HUB_APPROVAL_HISTORY
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .clone();
    json!({ "pending": pending, "history": history })
}

#[derive(Debug, Clone)]
struct PendingHubApproval {
    id: String,
    server: String,
    tool: String,
    preview: String,
    session: String,
    pane: String,
    notice_event_id: Option<String>,
    status: String, // "pending" | "approved" | "denied"
    expires_at_secs: u64,
}

static HUB_APPROVALS: LazyLock<Mutex<HashMap<String, PendingHubApproval>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));

fn hub_action_label(server: &str, tool: &str) -> &'static str {
    let s = server.to_ascii_lowercase();
    let t = tool.to_ascii_lowercase();
    let is_send = matches!(
        s.as_str(),
        "whatsapp" | "telegram" | "messenger" | "gmail" | "mail" | "resend" | "mandrill"
    ) || t.contains("send")
        || t.contains("reply")
        || t.contains("post")
        || t.contains("publish")
        || t.contains("tweet");
    if is_send {
        "Enviar ahora"
    } else if t.contains("delete")
        || t.contains("remove")
        || t.contains("destroy")
        || t.contains("cancel")
        || t.contains("kill")
    {
        "Confirmar acción"
    } else {
        "Aprobar 1 vez"
    }
}

/// Returns the active pending MCP hub approval (if any) matching a chat's `(session, pane)`.
/// Priority:
/// 1. Exact `pane` match.
/// 2. Same `session` match when the request did not include a pane.
/// 3. Unattributed request (`pane == ""` and default `"comandos-hub"` session), so approvals
///    triggered by an MCP client without `TMUX_PANE` can still be confirmed inline.
pub(super) fn pending_hub_approval_for_pane(session: &str, pane: &str) -> Option<Value> {
    let now = now_epoch_secs();
    let mut map = HUB_APPROVALS.lock().unwrap_or_else(|e| e.into_inner());
    prune_expired_approvals(&mut map, now);
    let active: Vec<&PendingHubApproval> = map
        .values()
        .filter(|v| v.status == "pending" && now < v.expires_at_secs)
        .collect();
    let pick = if !pane.is_empty() {
        active.iter().find(|v| v.pane == pane).copied()
    } else {
        None
    }
    .or_else(|| {
        if !session.is_empty() {
            active
                .iter()
                .find(|v| v.pane.is_empty() && v.session == session)
                .copied()
        } else {
            None
        }
    })
    .or_else(|| {
        active
            .iter()
            .find(|v| v.pane.is_empty() && (v.session.is_empty() || v.session == "comandos-hub"))
            .copied()
    })?;
    let remaining = pick.expires_at_secs.saturating_sub(now);
    Some(json!({
        "id": pick.id,
        "server": pick.server,
        "tool": pick.tool,
        "preview": pick.preview,
        "actionLabel": hub_action_label(&pick.server, &pick.tool),
        "expiresAtSecs": pick.expires_at_secs,
        "remainingSecs": remaining,
    }))
}

fn prune_expired_approvals(map: &mut HashMap<String, PendingHubApproval>, now: u64) {
    // Keep decided items for 120s so the polling hub reads the decision; drop stale entries.
    map.retain(|_, v| v.expires_at_secs.saturating_add(120) > now);
}

/// `POST /api/hub/approval-request` (`{ server, tool, preview, session?, pane?, ttlSecs? }`):
/// Registers a pending 1-use MCP hub approval and pops an interactive 1-click notice in `cc-notifyd`
/// plus inline card in chat (`POST /chat/transcript` -> `hubApproval`).
async fn hub_approval_request(native: &Arc<Native>, request: &Request) -> Answer {
    let data = light::data(request)?;
    let server = data
        .get("server")
        .and_then(Value::as_str)
        .map(str::trim)
        .unwrap_or("");
    let tool = data
        .get("tool")
        .and_then(Value::as_str)
        .map(str::trim)
        .unwrap_or("");
    if server.is_empty() || tool.is_empty() {
        return reply(
            StatusCode::BAD_REQUEST,
            &json!({"ok": false, "error": "server y tool requeridos"}),
        );
    }
    let preview = data
        .get("preview")
        .and_then(Value::as_str)
        .map(str::trim)
        .unwrap_or("")
        .chars()
        .take(12_000)
        .collect::<String>();
    let pane = data
        .get("pane")
        .and_then(Value::as_str)
        .filter(|p| py::is_pane(p) == Some(true))
        .unwrap_or("")
        .to_owned();
    let mut session = data
        .get("session")
        .and_then(Value::as_str)
        .filter(|s| py::is_session(s))
        .unwrap_or("")
        .to_owned();
    if (session.is_empty() || session == "comandos-hub")
        && !pane.is_empty()
        && let Ok(out) = native
            .options()
            .tmux
            .run(&["display-message", "-p", "-t", &pane, "#{session_name}"])
            .await
        && out.ok
    {
        let resolved = out.stdout.trim();
        if py::is_session(resolved) {
            session = resolved.to_owned();
        }
    }
    if session.is_empty() {
        session = "comandos-hub".to_owned();
    }
    let ttl_secs = data
        .get("ttlSecs")
        .and_then(Value::as_u64)
        .unwrap_or(90)
        .clamp(10, 300);

    let now = now_epoch_secs();
    let mut rand = [0u8; 4];
    let _ = getrandom::fill(&mut rand);
    let hex: String = rand.iter().map(|b| format!("{b:02x}")).collect();
    let id = format!("ha-{now}-{hex}");
    let title = format!("Autorizar {server}/{tool}");
    let body = if preview.is_empty() {
        format!("Un agente solicita ejecutar {server}/{tool} (1 uso).")
    } else {
        preview.clone()
    };

    {
        let mut map = HUB_APPROVALS.lock().unwrap_or_else(|e| e.into_inner());
        prune_expired_approvals(&mut map, now);
        map.insert(
            id.clone(),
            PendingHubApproval {
                id: id.clone(),
                server: server.to_owned(),
                tool: tool.to_owned(),
                preview: body.clone(),
                session: session.clone(),
                pane: pane.clone(),
                notice_event_id: None,
                status: "pending".into(),
                expires_at_secs: now.saturating_add(ttl_secs),
            },
        );
    }

    // Record in app-state (for Mobile / Web notices) + push actionable popup to cc-notifyd.
    let project_label = format!("MCP · {server}");
    let notice_event_id = pane_models::notice_emit_for_pane(
        native,
        "hub_approval",
        &title,
        &body,
        Some(&project_label),
        (!session.is_empty()).then_some(session.as_str()),
        (!pane.is_empty()).then_some(pane.as_str()),
        Some(&id),
    )
    .await;
    if let Some(eid) = notice_event_id {
        let mut map = HUB_APPROVALS.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(entry) = map.get_mut(&id) {
            entry.notice_event_id = Some(eid);
        }
    }
    let payload = json!({
        "title": title,
        "body": body,
        "session": session,
        "kind": "hub_approval",
        "project": project_label,
        "options": "",
        "full": body,
        "pane": pane,
        "eventId": id,
    });
    if let Ok(serialized) = response_dumps(&payload) {
        native.options().notifyd.post(serialized).await;
    }

    reply(
        StatusCode::OK,
        &json!({
            "ok": true,
            "id": id,
            "status": "pending",
            "expiresInSecs": ttl_secs,
        }),
    )
}

/// `GET /api/hub/approval-status?id=<approvalId>`: polled by `cc-extensions hub`.
async fn hub_approval_status(request: &Request) -> Answer {
    let query = request
        .target
        .split_once('?')
        .map(|(_, q)| q)
        .unwrap_or("");
    let id = query
        .split('&')
        .find_map(|pair| {
            let (k, v) = pair.split_once('=')?;
            (k == "id").then_some(v.trim())
        })
        .unwrap_or("");
    if id.is_empty() {
        return reply(
            StatusCode::BAD_REQUEST,
            &json!({"ok": false, "error": "id requerido"}),
        );
    }
    let now = now_epoch_secs();
    let status = {
        let mut map = HUB_APPROVALS.lock().unwrap_or_else(|e| e.into_inner());
        prune_expired_approvals(&mut map, now);
        match map.get(id) {
            Some(entry) if entry.status == "pending" && now >= entry.expires_at_secs => "expired",
            Some(entry) => match entry.status.as_str() {
                "approved" => "approved",
                "denied" => "denied",
                _ => "pending",
            },
            None => "expired",
        }
    };
    reply(
        StatusCode::OK,
        &json!({"ok": true, "id": id, "status": status}),
    )
}

/// `POST /api/hub/approval-decide` (`{ id, decision: "approve" | "deny" }`):
/// Invoked by 1-click user action in `cc-notifyd`, Web, or Mobile.
async fn hub_approval_decide(native: &Native, request: &Request) -> Answer {
    let data = light::data(request)?;
    let id = data
        .get("id")
        .and_then(Value::as_str)
        .map(str::trim)
        .unwrap_or("");
    let decision = data
        .get("decision")
        .and_then(Value::as_str)
        .map(str::trim)
        .unwrap_or("");
    if id.is_empty() || !matches!(decision, "approve" | "deny") {
        return reply(
            StatusCode::BAD_REQUEST,
            &json!({"ok": false, "error": "id y decision ('approve'|'deny') requeridos"}),
        );
    }
    let now = now_epoch_secs();
    enum Outcome {
        NotFound {
            id: String,
        },
        AlreadyDecided {
            id: String,
            session: String,
            pane: String,
            notice_event_id: Option<String>,
            status: String,
        },
        Expired {
            id: String,
            server: String,
            tool: String,
            session: String,
            pane: String,
            notice_event_id: Option<String>,
        },
        Decided {
            id: String,
            server: String,
            tool: String,
            session: String,
            pane: String,
            notice_event_id: Option<String>,
            status: String,
        },
    }
    let outcome = {
        let mut map = HUB_APPROVALS.lock().unwrap_or_else(|e| e.into_inner());
        prune_expired_approvals(&mut map, now);
        match map.get_mut(id) {
            None => Outcome::NotFound { id: id.to_owned() },
            Some(entry) if entry.status != "pending" => Outcome::AlreadyDecided {
                id: entry.id.clone(),
                session: entry.session.clone(),
                pane: entry.pane.clone(),
                notice_event_id: entry.notice_event_id.clone(),
                status: entry.status.clone(),
            },
            Some(entry) if now >= entry.expires_at_secs => {
                entry.status = "denied".into();
                Outcome::Expired {
                    id: entry.id.clone(),
                    server: entry.server.clone(),
                    tool: entry.tool.clone(),
                    session: entry.session.clone(),
                    pane: entry.pane.clone(),
                    notice_event_id: entry.notice_event_id.clone(),
                }
            }
            Some(entry) => {
                entry.status = if decision == "approve" {
                    "approved".into()
                } else {
                    "denied".into()
                };
                push_hub_history(json!({
                    "id": entry.id,
                    "server": entry.server,
                    "tool": entry.tool,
                    "status": entry.status,
                    "decidedAtSecs": now,
                }));
                Outcome::Decided {
                    id: entry.id.clone(),
                    server: entry.server.clone(),
                    tool: entry.tool.clone(),
                    session: entry.session.clone(),
                    pane: entry.pane.clone(),
                    notice_event_id: entry.notice_event_id.clone(),
                    status: entry.status.clone(),
                }
            }
        }
    };
    let dismiss_popup = |event_id: &str, session: &str, pane: &str| {
        let payload = json!({
            "eventId": event_id,
            "session": session,
            "pane": pane,
            "kind": "hub_approval",
        });
        response_dumps(&payload).ok()
    };
    let mark_notice_read = |notice_event_id: Option<String>| async move {
        let Some(eid) = notice_event_id.filter(|s| !s.is_empty()) else {
            return;
        };
        let now_ms = (native.options().clock)();
        let _ = native
            .with_state(move |b| -> Result<(), String> {
                let _ = comandos_store::notifications::mark_read(
                    &b.conn,
                    &[Value::String(eid)],
                    now_ms,
                )
                .map_err(|e| e.to_string())?;
                Ok(())
            })
            .await;
    };
    match outcome {
        Outcome::NotFound { id } => {
            if let Some(body) = dismiss_popup(&id, "", "") {
                native.options().notifyd.dismiss(body).await;
            }
            reply(
                StatusCode::NOT_FOUND,
                &json!({"ok": false, "error": "solicitud no encontrada o expirada"}),
            )
        }
        Outcome::AlreadyDecided {
            id,
            session,
            pane,
            notice_event_id,
            status,
        } => {
            if let Some(body) = dismiss_popup(&id, &session, &pane) {
                native.options().notifyd.dismiss(body).await;
            }
            mark_notice_read(notice_event_id).await;
            reply(StatusCode::OK, &json!({"ok": true, "id": id, "status": status}))
        }
        Outcome::Expired {
            id,
            server,
            tool,
            session,
            pane,
            notice_event_id,
        } => {
            if let Some(body) = dismiss_popup(&id, &session, &pane) {
                native.options().notifyd.dismiss(body).await;
            }
            mark_notice_read(notice_event_id).await;
            if !session.is_empty() || !pane.is_empty() {
                let project_label = format!("MCP · {server}");
                let _ = pane_models::notice_emit_for_pane(
                    native,
                    "prompt_accepted",
                    &format!("MCP expired: {server}/{tool}"),
                    "",
                    Some(&project_label),
                    (!session.is_empty()).then_some(session.as_str()),
                    (!pane.is_empty()).then_some(pane.as_str()),
                    Some(&format!("{id}:expired")),
                )
                .await;
            }
            reply(
                StatusCode::GONE,
                &json!({"ok": false, "id": id, "status": "expired"}),
            )
        }
        Outcome::Decided {
            id,
            server,
            tool,
            session,
            pane,
            notice_event_id,
            status,
        } => {
            // Immediately close any floating popup in cc-notifyd, mark the original
            // hub_approval notice read, and emit `prompt_accepted` so mobile/web
            // pending approval notices and badges clear immediately too.
            if let Some(body) = dismiss_popup(&id, &session, &pane) {
                native.options().notifyd.dismiss(body).await;
            }
            mark_notice_read(notice_event_id).await;
            if !session.is_empty() || !pane.is_empty() {
                let project_label = format!("MCP · {server}");
                let _ = pane_models::notice_emit_for_pane(
                    native,
                    "prompt_accepted",
                    &format!("MCP {status}: {server}/{tool}"),
                    "",
                    Some(&project_label),
                    (!session.is_empty()).then_some(session.as_str()),
                    (!pane.is_empty()).then_some(pane.as_str()),
                    Some(&format!("{id}:resolved")),
                )
                .await;
            }
            reply(
                StatusCode::OK,
                &json!({
                    "ok": true,
                    "id": id,
                    "server": server,
                    "tool": tool,
                    "status": status,
                }),
            )
        }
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
    let (prompt_seq, ignored_count) = native.context_guard.ignore_this_prompt(&session, &pane);
    reply(
        StatusCode::OK,
        &json!({
            "ok": true,
            "session": session,
            "pane": pane,
            "mode": "this_prompt",
            "promptSeq": prompt_seq,
            "ignoredCount": ignored_count,
            "retriggersNextPrompt": true,
        }),
    )
}

async fn context_prompt(native: &Native, request: &Request) -> Answer {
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
    let emitted = on_user_prompt_event(native, &session, &pane).await;
    let first_id = emitted.first().map(|a| a.event_id.as_str()).unwrap_or("");
    reply(
        StatusCode::OK,
        &json!({
            "ok": true,
            "session": session,
            "pane": pane,
            "retriggered": !emitted.is_empty(),
            "eventId": first_id,
        }),
    )
}

/// Builds a fresh 0k launch command for `harness` that passes the handoff file path.
/// Note: `agy` rejects positional prompt arguments and requires `-i` / `--prompt-interactive`.
pub fn fresh_reopen_command(harness: &str, fresh_cmd: &str, handoff_path: &Path) -> String {
    let prompt = format!(
        "Read the handoff at {} and continue the task from there (clean 0k session). Do NOT read the full transcript; call query_previous_session if you need a specific detail.",
        handoff_path.display()
    );
    let quoted_prompt = shlex_quote(&prompt);
    let trimmed = fresh_cmd.trim();
    match harness {
        "claude" | "codex" | "grok" | "omp" | "muse" | "acp" => {
            format!("{trimmed} {quoted_prompt}")
        }
        "agy" => format!("{trimmed} --prompt-interactive {quoted_prompt}"),
        "gemini" => format!("{trimmed} -i {quoted_prompt}"),
        "opencode" => format!("{trimmed} --prompt {quoted_prompt}"),
        _ => trimmed.to_owned(),
    }
}

const HANDOFF_MAX_BYTES: usize = 6000;
const HANDOFF_MAX_FILES: usize = 100;
const HANDOFF_TTL_SECS: u64 = 30 * 24 * 3600;

/// Safe environment variable names preserved across handoff reopen (accounts/config only).
const PRESERVED_ENV_VARS: [&str; 6] = [
    "CLAUDE_CONFIG_DIR",
    "CODEX_HOME",
    "GROK_HOME",
    "ANTHROPIC_BASE_URL",
    "OPENCODE_CONFIG_DIR",
    "GEMINI_CONFIG_DIR",
];

/// Reads whitelisted safe environment variables from `/proc/<pid>/environ` (or macOS `ps eww`).
fn read_preserved_env(proc_root: &Path, pid: i64) -> Vec<(String, String)> {
    if pid <= 0 {
        return Vec::new();
    }
    let env = agent_procs::read_environ(proc_root, pid);
    let mut out = Vec::new();
    for var in PRESERVED_ENV_VARS {
        if let Some(val_bytes) = env.get(var.as_bytes())
            && let Ok(val) = std::str::from_utf8(val_bytes)
            && !val.is_empty()
        {
            out.push((var.to_owned(), val.to_owned()));
        }
    }
    out
}

/// Extracts safe model/effort/permission CLI flags from `/proc/<pid>/cmdline`.
fn extract_preserved_flags(cmdline: &[String]) -> Vec<String> {
    let mut out = Vec::new();
    let mut i = 1usize; // skip argv[0]
    while i < cmdline.len() {
        let arg = &cmdline[i];
        if matches!(
            arg.as_str(),
            "--dangerously-skip-permissions" | "--auto-mode" | "--full-auto" | "--yolo"
        ) {
            out.push(arg.clone());
            i += 1;
            continue;
        }
        if matches!(arg.as_str(), "--model" | "--effort" | "--permission-mode" | "--mode") {
            if let Some(val) = cmdline.get(i + 1)
                && !val.is_empty()
                && !val.starts_with('-')
            {
                out.push(arg.clone());
                out.push(val.clone());
                i += 2;
                continue;
            }
        }
        if ["--model=", "--effort=", "--permission-mode=", "--mode="]
            .iter()
            .any(|p| arg.starts_with(p))
        {
            out.push(arg.clone());
        }
        i += 1;
    }
    out
}

/// Flags propios de cada motor además de los comunes. Codex nombra distinto
/// el modelo y los permisos (`codex --help`: `-m`, `-p/--profile`, `-s/--sandbox`,
/// `-a/--ask-for-approval`, `-c/--config`): sin ellos la sesión nueva saldría con
/// otro modelo o con otros permisos. Los cortos solo valen para Codex (`claude -p`
/// es «imprimir» y `-c` «continuar»).
fn extract_preserved_flags_for(harness: &str, cmdline: &[String]) -> Vec<String> {
    let mut out = extract_preserved_flags(cmdline);
    if harness != "codex" {
        return out;
    }
    const VALUE: [&str; 9] = [
        "-m", "-p", "--profile", "-s", "--sandbox", "-a", "--ask-for-approval", "-c", "--config",
    ];
    const LONG_EQ: [&str; 4] = ["--profile=", "--sandbox=", "--ask-for-approval=", "--config="];
    const SWITCH: [&str; 3] = [
        "--dangerously-bypass-approvals-and-sandbox",
        "--search",
        "--oss",
    ];
    let mut i = 1usize;
    while i < cmdline.len() {
        let arg = cmdline[i].as_str();
        if SWITCH.contains(&arg) {
            out.push(arg.to_owned());
        } else if VALUE.contains(&arg) {
            if let Some(value) = cmdline.get(i + 1).filter(|v| !v.is_empty() && !v.starts_with('-')) {
                out.push(arg.to_owned());
                out.push(value.clone());
                i += 2;
                continue;
            }
        } else if LONG_EQ.iter().any(|p| arg.starts_with(p)) {
            out.push(arg.to_owned());
        }
        i += 1;
    }
    out
}

/// Flags con valor separado que entiende todo motor (`--model opus`).
const VALUED_FLAGS: [&str; 4] = ["--model", "--effort", "--permission-mode", "--mode"];
/// Los de Codex (`codex --help`). Solo valen para Codex: `claude -p` es
/// «imprimir» y `claude -c` «continuar».
const CODEX_VALUED_FLAGS: [&str; 9] = [
    "-m", "-p", "--profile", "-s", "--sandbox", "-a", "--ask-for-approval", "-c", "--config",
];

/// Las formas (corta y larga) de un flag de Codex, para no repetir en el
/// relanzado lo que el comando base ya trae.
fn codex_flag_forms(key: &str) -> &'static [&'static str] {
    match key {
        "-m" | "--model" => &["-m", "--model"],
        "-p" | "--profile" => &["-p", "--profile"],
        "-s" | "--sandbox" => &["-s", "--sandbox"],
        "-a" | "--ask-for-approval" => &["-a", "--ask-for-approval"],
        _ => &[],
    }
}

/// Combines preserved account env vars + safe flags + `fresh_reopen_command`.
///
/// Los flags con valor viajan como PARES (flag + valor): nunca se emite uno
/// sin el otro. `-c`/`--config` de Codex son repetibles y no se deduplican.
pub fn build_reopen_command_with_identity(
    harness: &str,
    fresh_cmd: &str,
    handoff_path: &Path,
    env_vars: &[(String, String)],
    flags: &[String],
) -> String {
    let codex = harness == "codex";
    let mut base = fresh_cmd.trim().to_owned();
    let has_flag = |cmd: &str, key: &str| {
        let eq = format!("{key}=");
        cmd.split_whitespace()
            .map(|t| t.trim_matches('\''))
            .any(|t| t == key || t.starts_with(&eq))
    };
    // Ya está en el comando (con cualquiera de sus formas en Codex).
    let present = |cmd: &str, key: &str| {
        if codex && matches!(key, "-c" | "--config") {
            return false;
        }
        let forms: &[&str] = if codex { codex_flag_forms(key) } else { &[] };
        has_flag(cmd, key) || forms.iter().any(|form| has_flag(cmd, form))
    };
    let valued =
        |flag: &str| VALUED_FLAGS.contains(&flag) || (codex && CODEX_VALUED_FLAGS.contains(&flag));
    let mut i = 0usize;
    while i < flags.len() {
        let flag = &flags[i];
        if valued(flag) {
            if let Some(val) = flags.get(i + 1)
                && !val.is_empty()
                && !val.starts_with('-')
            {
                if !present(&base, flag) {
                    base.push(' ');
                    base.push_str(&shlex_quote(flag));
                    base.push(' ');
                    base.push_str(&shlex_quote(val));
                }
                i += 2;
                continue;
            }
            // Never emit a dangling valued flag (e.g. `--effort` without value), which would
            // swallow the following `--prompt-interactive` as its argument.
            i += 1;
            continue;
        }
        let key = flag.split_once('=').map(|(k, _)| k).unwrap_or(flag.as_str());
        if !present(&base, key) {
            base.push(' ');
            base.push_str(&shlex_quote(flag));
        }
        i += 1;
    }
    let cmd = fresh_reopen_command(harness, &base, handoff_path);
    if env_vars.is_empty() {
        return cmd;
    }
    let mut prefix = String::new();
    for (k, v) in env_vars {
        prefix.push_str(k);
        prefix.push('=');
        prefix.push_str(&shlex_quote(v));
        prefix.push(' ');
    }
    format!("{prefix}{cmd}")
}

/// Detects active long-running worker/build descendant processes under `agent_pid`
/// so handoff warns (`409 busy`) instead of blindly killing an in-flight build/upload.
fn find_active_busy_children(proc_root: &Path, agent_pid: i64) -> Vec<String> {
    if agent_pid <= 0 {
        return Vec::new();
    }
    const BUSY_BINS: [&str; 21] = [
        "cargo", "rustc", "gradle", "gradlew", "flutter", "dart", "npm", "pnpm", "yarn", "bun",
        "pytest", "playwright", "rclone", "docker", "make", "cmake", "gcc", "g++", "clang",
        "ffmpeg", "blender",
    ];
    const BUSY_GIT_SUBCMDS: [&str; 14] = [
        "push",
        "pull",
        "fetch",
        "clone",
        "rebase",
        "merge",
        "commit",
        "checkout",
        "switch",
        "worktree",
        "cherry-pick",
        "bisect",
        "gc",
        "fsck",
    ];
    let mut busy = Vec::new();
    #[cfg(target_os = "macos")]
    if proc_root == Path::new("/proc") {
        use comandos_runtime::procs::ProcSource;
        let snap = comandos_runtime::procs::system().snapshot();
        let ppids: std::collections::HashMap<i64, i64> = snap
            .iter()
            .map(|p| (i64::from(p.pid), i64::from(p.ppid)))
            .collect();
        for p in &snap {
            let pid = i64::from(p.pid);
            if pid <= 0 || pid == agent_pid {
                continue;
            }
            let mut cur = pid;
            let mut is_descendant = false;
            for _ in 0..6 {
                let ppid = ppids.get(&cur).copied().unwrap_or(0);
                if ppid == agent_pid {
                    is_descendant = true;
                    break;
                }
                if ppid <= 1 || ppid == cur {
                    break;
                }
                cur = ppid;
            }
            if !is_descendant {
                continue;
            }
            let prog = p
                .argv
                .first()
                .and_then(|s| Path::new(s).file_name())
                .and_then(|n| n.to_str())
                .unwrap_or("");
            let is_busy_git = prog == "git"
                && p.argv
                    .iter()
                    .skip(1)
                    .find(|arg| !arg.starts_with('-'))
                    .is_some_and(|sub| BUSY_GIT_SUBCMDS.contains(&sub.as_str()));
            if BUSY_BINS.contains(&prog) || is_busy_git {
                let label = p.argv.iter().take(3).cloned().collect::<Vec<_>>().join(" ");
                busy.push(label);
                if busy.len() >= 5 {
                    break;
                }
            }
        }
        return busy;
    }
    let Ok(entries) = fs::read_dir(proc_root) else {
        return busy;
    };
    for entry in entries.flatten() {
        let Some(pid) = entry.file_name().to_str().and_then(|s| s.parse::<i64>().ok()) else {
            continue;
        };
        if pid <= 0 || pid == agent_pid {
            continue;
        }
        // Check if pid is a descendant of agent_pid (up to 6 hops)
        let mut cur = pid;
        let mut is_descendant = false;
        for _ in 0..6 {
            let ppid = agent_procs::parent_pid(proc_root, cur);
            if ppid == agent_pid {
                is_descendant = true;
                break;
            }
            if ppid <= 1 || ppid == cur {
                break;
            }
            cur = ppid;
        }
        if !is_descendant {
            continue;
        }
        let cmdline = agent_procs::proc_cmdline(proc_root, pid);
        let prog = cmdline
            .first()
            .and_then(|s| Path::new(s).file_name())
            .and_then(|n| n.to_str())
            .unwrap_or("");
        let is_busy_git = prog == "git"
            && cmdline
                .iter()
                .skip(1)
                .find(|arg| !arg.starts_with('-'))
                .is_some_and(|sub| BUSY_GIT_SUBCMDS.contains(&sub.as_str()));
        if BUSY_BINS.contains(&prog) || is_busy_git {
            let label = cmdline.iter().take(3).cloned().collect::<Vec<_>>().join(" ");
            busy.push(label);
            if busy.len() >= 5 {
                break;
            }
        }
    }
    busy
}

/// Inspects `/proc/<pid>/fd` to find a live AGY conversation UUID (`presence/<sid>.lock` or `conversations/<sid>.db`)
/// or live Claude `.jsonl` path — crucial for fresh and 2nd-generation handoff sessions without `--resume`/`--conversation`.
fn discover_sid_from_proc_fds(proc_root: &Path, pid: i64, harness: &str) -> (String, String) {
    if pid <= 0 {
        return (String::new(), String::new());
    }
    let match_target = |s: &str| -> Option<(String, String)> {
        if harness == "agy" {
            for (marker, suffix) in [
                ("/.gemini/antigravity-cli/presence/", ".lock"),
                ("/.gemini/antigravity-cli/conversations/", ".db"),
            ] {
                if let Some(rest) = s.split(marker).nth(1)
                    && let Some(id) = rest.strip_suffix(suffix)
                    && !id.is_empty()
                    && !id.contains(['/', '\\'])
                {
                    return Some((id.to_owned(), String::new()));
                }
            }
        } else if harness == "claude"
            && (s.contains("/.claude/projects/") || s.contains("/.claude-accounts/"))
            && s.ends_with(".jsonl")
            && Path::new(s).is_file()
        {
            let sid = Path::new(s)
                .file_stem()
                .and_then(|f| f.to_str())
                .unwrap_or("")
                .to_owned();
            return Some((sid, s.to_owned()));
        }
        None
    };
    #[cfg(target_os = "macos")]
    if proc_root == Path::new("/proc") {
        use comandos_runtime::procs::ProcSource;
        if let Ok(p) = i32::try_from(pid) {
            for target in comandos_runtime::procs::system().open_files(p) {
                if let Some(s) = target.to_str()
                    && let Some(hit) = match_target(s)
                {
                    return hit;
                }
            }
        }
        return (String::new(), String::new());
    }
    let fd_dir = proc_root.join(pid.to_string()).join("fd");
    let Ok(entries) = fs::read_dir(&fd_dir) else {
        return (String::new(), String::new());
    };
    for entry in entries.flatten() {
        let Ok(target) = fs::read_link(entry.path()) else {
            continue;
        };
        let Some(s) = target.to_str() else {
            continue;
        };
        if let Some(hit) = match_target(s) {
            return hit;
        }
    }
    (String::new(), String::new())
}

/// Extracts deduplicated modified file paths + clean recent turns from any provider JSONL transcript.
fn extract_anchored_digest(transcript_path: &Path) -> (Option<String>, Vec<String>, Vec<String>) {
    let Some(raw) = read_tail_string(transcript_path, 256 * 1024) else {
        return (None, Vec::new(), Vec::new());
    };
    let mut first_goal: Option<String> = None;
    let mut touched_files: Vec<String> = Vec::new();
    let mut turns: Vec<String> = Vec::new();

    let mut push_file = |p: &str| {
        let p = p.trim();
        if !p.is_empty() && !touched_files.iter().any(|x| x == p) && touched_files.len() < 15 {
            touched_files.push(p.to_owned());
        }
    };

    for line in raw.lines() {
        let Ok(v) = serde_json::from_str::<Value>(line) else {
            continue;
        };
        match v.get("type").and_then(Value::as_str) {
            Some("USER_INPUT") => {
                let raw_c = v.get("content").and_then(Value::as_str).unwrap_or("");
                let cleaned = raw_c
                    .split("<USER_REQUEST>")
                    .nth(1)
                    .and_then(|s| s.split("</USER_REQUEST>").next())
                    .unwrap_or(raw_c)
                    .trim();
                if !cleaned.is_empty() {
                    let short: String = cleaned.chars().take(240).collect();
                    let flat = short.replace('\n', " ");
                    if first_goal.is_none() {
                        first_goal = Some(flat.clone());
                    }
                    turns.push(format!("- **Usuario:** {flat}"));
                }
            }
            Some("PLANNER_RESPONSE") => {
                if let Some(calls) = v.get("tool_calls").and_then(Value::as_array) {
                    for c in calls {
                        let name = c.get("name").and_then(Value::as_str).unwrap_or("");
                        if matches!(name, "edit_file" | "write_file" | "Edit" | "Write")
                            && let Some(p) = c
                                .get("args")
                                .and_then(|a| a.get("Path").or_else(|| a.get("path")).or_else(|| a.get("file_path")))
                                .and_then(Value::as_str)
                        {
                            push_file(p.trim_matches('"'));
                        }
                    }
                }
                let txt = v
                    .get("response")
                    .or_else(|| v.get("text"))
                    .or_else(|| v.get("content"))
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .trim();
                if !txt.is_empty() {
                    let short: String = txt.chars().take(260).collect();
                    turns.push(format!("- **Agente:** {}", short.replace('\n', " ")));
                }
            }
            Some("user") => {
                let content = v.get("message").and_then(|m| m.get("content"));
                if let Some(Value::String(s)) = content {
                    let t = s.trim();
                    if !t.is_empty() {
                        let short: String = t.chars().take(240).collect();
                        let flat = short.replace('\n', " ");
                        if first_goal.is_none() {
                            first_goal = Some(flat.clone());
                        }
                        turns.push(format!("- **Usuario:** {flat}"));
                    }
                }
            }
            Some("assistant") => {
                if let Some(Value::Array(blocks)) = v.get("message").and_then(|m| m.get("content")) {
                    for blk in blocks {
                        match blk.get("type").and_then(Value::as_str) {
                            Some("tool_use") => {
                                let name = blk.get("name").and_then(Value::as_str).unwrap_or("");
                                if matches!(name, "Edit" | "Write" | "MultiEdit" | "edit_file" | "write_file")
                                    && let Some(p) = blk
                                        .get("input")
                                        .and_then(|i| i.get("file_path").or_else(|| i.get("path")))
                                        .and_then(Value::as_str)
                                {
                                    push_file(p);
                                }
                            }
                            Some("text") => {
                                if let Some(t) = blk.get("text").and_then(Value::as_str).map(str::trim)
                                    && !t.is_empty()
                                {
                                    let short: String = t.chars().take(260).collect();
                                    turns.push(format!("- **Agente:** {}", short.replace('\n', " ")));
                                }
                            }
                            _ => {}
                        }
                    }
                }
            }
            Some("response_item") => {
                if let Some(payload) = v.get("payload")
                    && payload.get("type").and_then(Value::as_str) == Some("message")
                {
                    let role = payload.get("role").and_then(Value::as_str).unwrap_or("assistant");
                    if let Some(items) = payload.get("content").and_then(Value::as_array) {
                        let txt: String = items
                            .iter()
                            .filter_map(|i| i.get("text").and_then(Value::as_str))
                            .collect::<Vec<_>>()
                            .join(" ");
                        let t = txt.trim();
                        if !t.is_empty() {
                            let short: String = t.chars().take(240).collect();
                            let flat = short.replace('\n', " ");
                            if role == "user" && first_goal.is_none() {
                                first_goal = Some(flat.clone());
                            }
                            let lbl = if role == "user" { "Usuario" } else { "Agente" };
                            turns.push(format!("- **{lbl}:** {flat}"));
                        }
                    }
                }
            }
            _ => {}
        }
    }
    let recent_start = turns.len().saturating_sub(8);
    (first_goal, touched_files, turns[recent_start..].to_vec())
}

/// Builds a compact, deterministic, anchored Handoff v2 document strictly capped at
/// `<= 6,000` bytes (`HANDOFF_MAX_BYTES`) with zero LLM inference so the fresh session
/// starts at 0k instead of bloating back to 200k reconstructing history.
///
/// Prior art & design references (see `docs/REFERENCES.md`):
/// - Structured anchored sections (intent, touched files, state): Factory,
///   *Evaluating Context Compression for AI Agents* (2025), and Anthropic,
///   *Effective Context Engineering for AI Agents* (2025).
/// - On-demand transcript pull (`query_previous_session`): Packer et al.,
///   *MemGPT: Towards LLMs as Operating Systems* (arXiv:2310.08560, 2023).
fn build_anchored_handoff_v2(
    handoff_id: &str,
    harness: &str,
    cwd: &str,
    goal: Option<&str>,
    git_block: &str,
    terminal_tail: &str,
    transcript_path: Option<&Path>,
    sid: &str,
) -> String {
    let (inferred_goal, touched_files, recent_turns) = transcript_path
        .map(extract_anchored_digest)
        .unwrap_or((None, Vec::new(), Vec::new()));

    let active_goal = goal
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_owned)
        .or(inferred_goal)
        .unwrap_or_else(|| "Continuar la tarea activa de la sesión anterior.".to_owned());

    let mut doc = format!(
        "# Handoff de ComandOS (v2) — {harness} (sesión limpia 0k)\n\n\
         - **Directorio:** `{cwd}`\n\
         - **Handoff ID:** `{handoff_id}`\n"
    );
    if !sid.is_empty() {
        doc.push_str(&format!("- **Sesión origen:** `{sid}`\n"));
    }
    doc.push_str(&format!("\n## 1. Objetivo activo\n{active_goal}\n"));

    if !touched_files.is_empty() {
        doc.push_str("\n## 2. Archivos tocados en la sesión\n");
        for f in &touched_files {
            doc.push_str(&format!("- `{f}`\n"));
        }
    }

    if !git_block.trim().is_empty() {
        doc.push_str("\n## 3. Estado git\n```\n");
        doc.push_str(git_block.trim());
        doc.push_str("\n```\n");
    }

    if !recent_turns.is_empty() {
        doc.push_str("\n## 4. Últimos turnos clave\n");
        for t in &recent_turns {
            doc.push_str(t);
            doc.push('\n');
        }
    }

    if !terminal_tail.trim().is_empty() {
        doc.push_str("\n## 5. Última salida visible\n```\n");
        doc.push_str(terminal_tail.trim());
        doc.push_str("\n```\n");
    }

    let footer = format!(
        "\n## 6. Regla anti-200k (cómo consultar detalles previos)\n\
         - **NO leas el transcript `.jsonl` completo en tu hilo principal.**\n\
         - Si necesitas una decisión exacta, error o comando previo de la sesión anterior, llama al hub MCP:\n\
           `call_tool(server=\"comandos\", tool=\"query_previous_session\", arguments={{\"handoff_id\":\"{handoff_id}\",\"question\":\"...\"}})`\n\
         - Cuando termines de leer este archivo, puedes borrarlo.\n"
    );

    if doc.len() + footer.len() > HANDOFF_MAX_BYTES {
        let budget = HANDOFF_MAX_BYTES.saturating_sub(footer.len() + 48);
        let mut cut = budget.min(doc.len());
        while cut > 0 && !doc.is_char_boundary(cut) {
            cut -= 1;
        }
        doc.truncate(cut);
        doc.push_str("\n… (recortado al presupuesto de 6 KB)\n");
    }
    doc.push_str(&footer);
    doc
}

/// Rotates old handoff `.md` / `.meta.json` files (retaining newest `HANDOFF_MAX_FILES` within `HANDOFF_TTL_SECS`).
fn prune_old_handoffs(dir: &Path) {
    let Ok(entries) = fs::read_dir(dir) else {
        return;
    };
    let cutoff = SystemTime::now()
        .checked_sub(Duration::from_secs(HANDOFF_TTL_SECS))
        .unwrap_or(UNIX_EPOCH);
    let mut mds: Vec<(SystemTime, PathBuf)> = Vec::new();
    for entry in entries.flatten() {
        let path = entry.path();
        if path.extension().and_then(|e| e.to_str()) == Some("md")
            && let Ok(meta) = entry.metadata()
        {
            let mtime = meta.modified().unwrap_or(UNIX_EPOCH);
            mds.push((mtime, path));
        }
    }
    mds.sort_by(|a, b| b.0.cmp(&a.0));
    for (idx, (mtime, path)) in mds.into_iter().enumerate() {
        if idx >= HANDOFF_MAX_FILES || mtime < cutoff {
            let _ = fs::remove_file(&path);
            let meta_sidecar = path.with_extension("meta.json");
            let _ = fs::remove_file(&meta_sidecar);
        }
    }
    // Sidecars sin `.md` (los `precompact-*` del hook y los de handoffs que el
    // agente ya borró): misma caducidad y mismo tope, para que no crezcan sin fin.
    let Ok(entries) = fs::read_dir(dir) else {
        return;
    };
    let mut orphans: Vec<(SystemTime, PathBuf)> = Vec::new();
    for entry in entries.flatten() {
        let path = entry.path();
        let Some(name) = path.file_name().and_then(|n| n.to_str()) else {
            continue;
        };
        let Some(stem) = name.strip_suffix(".meta.json") else {
            continue;
        };
        if dir.join(format!("{stem}.md")).exists() {
            continue;
        }
        if let Ok(meta) = entry.metadata() {
            orphans.push((meta.modified().unwrap_or(UNIX_EPOCH), path));
        }
    }
    orphans.sort_by(|a, b| b.0.cmp(&a.0));
    for (idx, (mtime, path)) in orphans.into_iter().enumerate() {
        if idx >= HANDOFF_MAX_FILES || mtime < cutoff {
            let _ = fs::remove_file(&path);
        }
    }
}

fn write_handoff_meta(
    handoff_md_path: &Path,
    handoff_id: &str,
    harness: &str,
    session: &str,
    pane: &str,
    cwd: &str,
    sid: &str,
    transcript_path: &str,
    now_ms: i64,
) {
    let meta_path = handoff_md_path.with_extension("meta.json");
    let meta = json!({
        "version": 1,
        "handoffId": handoff_id,
        "harness": harness,
        "session": session,
        "pane": pane,
        "cwd": cwd,
        "sid": sid,
        "transcriptPath": transcript_path,
        "createdAtMs": now_ms,
    });
    if let Ok(mut file) = fs::OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(true)
        .mode(0o600)
        .open(&meta_path)
    {
        let _ = file.write_all(meta.to_string().as_bytes());
        let _ = fs::set_permissions(&meta_path, fs::Permissions::from_mode(0o600));
    }
}

/// Extracts an AGY conversation UUID from `/proc/<pid>/cmdline` (`--conversation`, `-r`, `--resume`).
fn extract_agy_conversation_id(cmdline: &[String]) -> Option<String> {
    let valid = |s: &str| {
        !s.is_empty()
            && !s.contains(['/', '\\'])
            && !s.contains("..")
            && s.chars().all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_')
    };
    for (i, arg) in cmdline.iter().enumerate() {
        for prefix in ["--conversation=", "--resume=", "-r="] {
            if let Some(val) = arg.strip_prefix(prefix)
                && valid(val)
            {
                return Some(val.to_owned());
            }
        }
        if matches!(arg.as_str(), "--conversation" | "--resume" | "-r")
            && let Some(next) = cmdline.get(i + 1)
            && valid(next)
        {
            return Some(next.clone());
        }
    }
    None
}

/// Reads recent user/assistant turns from an AGY `transcript.jsonl` to enrich handoff files.
fn summarize_agy_transcript(home: &Path, sid: &str) -> Option<String> {
    if sid.is_empty() || sid.contains(['/', '\\']) || sid.contains("..") {
        return None;
    }
    let path = home
        .join(".gemini/antigravity-cli/brain")
        .join(sid)
        .join(".system_generated/logs/transcript.jsonl");
    let raw = read_tail_string(&path, 256 * 1024)?;
    let mut turns: Vec<String> = Vec::new();
    for line in raw.lines() {
        let Ok(v) = serde_json::from_str::<Value>(line) else {
            continue;
        };
        match v.get("type").and_then(Value::as_str) {
            Some("USER_INPUT") => {
                let raw_c = v.get("content").and_then(Value::as_str).unwrap_or("");
                let cleaned = raw_c
                    .split("<USER_REQUEST>")
                    .nth(1)
                    .and_then(|s| s.split("</USER_REQUEST>").next())
                    .unwrap_or(raw_c)
                    .trim();
                if !cleaned.is_empty() {
                    let short: String = cleaned.chars().take(280).collect();
                    turns.push(format!("- **Usuario:** {}", short.replace('\n', " ")));
                }
            }
            Some("PLANNER_RESPONSE") => {
                let txt = v
                    .get("response")
                    .or_else(|| v.get("text"))
                    .or_else(|| v.get("content"))
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .trim();
                if !txt.is_empty() {
                    let short: String = txt.chars().take(320).collect();
                    turns.push(format!("- **Agente:** {}", short.replace('\n', " ")));
                }
            }
            _ => {}
        }
    }
    let mut out = format!(
        "\n\n## Contexto de conversación AGY\n- Conversación origen: `{sid}`\n- Transcript completo: `{}`\n- Reanudar si hace falta: `agy --conversation={sid}`\n",
        path.display()
    );
    if !turns.is_empty() {
        out.push_str("\n### Últimos turnos registrados\n");
        let start = turns.len().saturating_sub(8);
        for t in &turns[start..] {
            out.push_str(t);
            out.push('\n');
        }
    }
    Some(out)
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
    prune_old_handoffs(&dir);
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

/// The first known agent process that is `pane_pid` or descends from it. Only used where
/// `/proc` cannot be walked in one pass (macOS) and by the batch cleanups; the handoff job
/// picks the shallowest foreground agent from a `proc_tree` snapshot instead.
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
    // Sin agente reconocido no se devuelve nada: nunca se señala ni se
    // teclea a un proceso ajeno (vim, ssh, una compilación).
    None
}

/// Todo lo que cuelga de los panes de `target` (`=sesión`), raíces incluidas:
/// la foto que hay que tomar antes de un `kill-session`.
pub(crate) async fn session_tree(
    opts: &NativeOptions,
    target: &str,
) -> Vec<comandos_runtime::proc_tree::ProcRef> {
    let Ok(out) = opts
        .tmux
        .run(&["list-panes", "-s", "-t", target, "-F", "#{pane_pid}"])
        .await
    else {
        return Vec::new();
    };
    if !out.ok {
        return Vec::new();
    }
    let roots: Vec<i64> = out
        .stdout
        .lines()
        .filter_map(|line| line.trim().parse::<i64>().ok())
        .filter(|pid| *pid > 1)
        .collect();
    if roots.is_empty() {
        return Vec::new();
    }
    let proc_root = opts.proc_root.clone();
    tokio::task::spawn_blocking(move || {
        let table = comandos_runtime::proc_tree::ProcTable::read(&proc_root);
        roots
            .into_iter()
            .flat_map(|root| table.subtree(root))
            .collect()
    })
    .await
    .unwrap_or_default()
}

/// Protected internal sessions that `POST /api/session/exit-pane` must never kill.
const PROTECTED_EXIT_SESSIONS: [&str; 2] = ["hub", "control"];

/// `POST /api/session/exit-pane` (`{ session, pane, closeTerminal: bool }`):
/// 1. Validates session and pane, blocking internal protected sessions (`hub`, `control`).
/// 2. Finds the live agent PID in `pane`, sends `/exit` + `Enter` via tmux `send-keys`,
///    waits up to 3s for PID exit, and falls back to verified `SIGTERM` on that exact PID.
/// 3. Clears context alerts/warnings for `(session, pane)`.
/// 4. If `closeTerminal == false`: restores tty (`stty sane`) and keeps the pane open.
/// 5. If `closeTerminal == true`:
///    - If `> 1` panes in `=<session>`: runs `tmux kill-pane -t <pane>` (`closedPane: true, closedTab: false`).
///    - If `<= 1` pane in `=<session>`: closes the tab (`tab_registry::close_app_tab`) AND runs
///      `tmux kill-pane -t <pane>` (`closedPane: true, closedTab: true`).
async fn exit_pane(native: &Arc<Native>, request: &Request) -> Answer {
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
    let close_terminal = data
        .get("closeTerminal")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    if !py::is_session(&session) || py::is_pane(&pane) != Some(true) {
        return reply(
            StatusCode::BAD_REQUEST,
            &json!({"ok": false, "error": "sesión y pane exactos requeridos", "code": "bad_request"}),
        );
    }
    if PROTECTED_EXIT_SESSIONS.contains(&session.as_str()) {
        return reply(
            StatusCode::BAD_REQUEST,
            &json!({"ok": false, "error": "sesión interna protegida", "code": "protected_session"}),
        );
    }

    // El cierre corre como trabajo `exit`: comparte candado con el handoff,
    // usa la salida propia de cada motor, verifica con SIGKILL y limpia el
    // árbol del agente. Si no cerró, la respuesta lo dice (`ok: false`).
    let job = match handoff_job::run_exit(native, &session, &pane, !close_terminal).await {
        handoff_job::ExitOutcome::Done(job) => job,
        handoff_job::ExitOutcome::Reply(answer) => return answer,
    };
    let exited = job.closed;
    native.context_guard.clear_pane(&session, &pane);

    if !close_terminal {
        return reply(
            StatusCode::OK,
            &json!({
                "ok": true,
                "exited": exited,
                "closedPane": false,
                "closedTab": false,
                "job": job.to_json(),
            }),
        );
    }

    // Con `closeTerminal` el corredor ya cerró el pane (foto → `kill-pane` →
    // limpieza del árbol) y, si era el último, la pestaña. El pane ya no
    // existe: su trabajo tampoco.
    native
        .context_guard
        .handoff_jobs
        .dismiss(&session, &pane, None);

    reply(
        StatusCode::OK,
        &json!({
            "ok": true,
            "exited": exited,
            "closedPane": job.closed_pane,
            "closedTab": job.closed_tab,
            "leftoverProcesses": job.leftover,
            "job": job.to_json(),
        }),
    )
}

/// Resultado de cerrar un pane con su árbol.
pub(super) struct PaneClosed {
    pub pane: bool,
    pub tab: bool,
    /// Procesos de la foto que siguen vivos tras la limpieza.
    pub leftover: usize,
}

/// Cierra un pane cuyo agente ya salió: foto de lo que cuelga de él →
/// (la pestaña, si es su último pane) → `kill-pane` → limpieza del árbol.
/// La usan `exit-pane` con `closeTerminal` y el corredor del trabajo `exit`
/// al terminar bien, también tras «Reintentar» / «Forzar cierre».
/// `Err` solo si tmux no respondió.
pub(super) async fn close_pane_and_tree(
    native: &Arc<Native>,
    session: &str,
    pane: &str,
) -> Result<PaneClosed, ()> {
    let opts = native.options().clone();
    let target_sess = format!("={session}");
    let list_out = opts
        .tmux
        .run(&["list-panes", "-t", &target_sess, "-F", "#{pane_id}\t#{pane_pid}"])
        .await
        .map_err(|_| ())?;
    let rows: Vec<(&str, i64)> = list_out
        .stdout
        .lines()
        .filter_map(|line| {
            let (id, pid) = line.trim().split_once('\t')?;
            id.starts_with('%').then(|| (id, pid.parse().unwrap_or(0)))
        })
        .collect();
    let sole_pane = rows.len() <= 1;
    let pane_pid = rows
        .iter()
        .find(|(id, _)| *id == pane)
        .map(|(_, pid)| *pid)
        .unwrap_or(0);

    // Foto de lo que cuelga del pane ANTES de matarlo: `kill-pane` solo
    // manda SIGHUP y lo que lo ignore quedaría huérfano.
    let opts_tree = opts.clone();
    let tree = tokio::task::spawn_blocking(move || handoff_job::pane_tree(&opts_tree, pane_pid))
        .await
        .unwrap_or_default();

    let closed_tab = if sole_pane {
        matches!(
            super::tabs::tab_registry::close_app_tab(native, session, false).await,
            Ok(None)
        )
    } else {
        false
    };

    let kill_out = opts
        .tmux
        .run(&["kill-pane", "-t", pane])
        .await
        .map_err(|_| ())?;
    let closed_pane = kill_out.ok;

    let mut leftover = 0;
    if closed_pane && !tree.is_empty() {
        let opts_reap = opts.clone();
        leftover =
            tokio::task::spawn_blocking(move || handoff_job::reap_pane_tree(&opts_reap, &tree))
                .await
                .unwrap_or(0);
    }
    Ok(PaneClosed {
        pane: closed_pane,
        tab: closed_tab,
        leftover,
    })
}

/// Protected sessions that `POST /api/sessions/close-shell-only` must never close.
const PROTECTED_SHELL_CLEANUP_SESSIONS: [&str; 3] = ["local", "hub", "control"];

fn is_shell_command(cmd: &str) -> bool {
    matches!(
        cmd.trim(),
        "zsh" | "bash" | "sh" | "fish" | "dash" | "ksh" | "tcsh" | "csh" | "nu"
    )
}

/// `POST /api/sessions/close-shell-only` (`{ dryRun?: bool }`):
/// Finds every non-protected tmux session whose panes are ALL plain shells with NO running
/// AI agent process in their `/proc` tree.
/// - `dryRun: true`: returns the list and count without closing anything.
/// - `dryRun: false` (default): removes each tab from `app-tabs.json` and kills the tmux session.
async fn close_shell_only(native: &Arc<Native>, request: &Request) -> Answer {
    let dry_run = light::data(request)
        .ok()
        .and_then(|d| d.get("dryRun"))
        .and_then(Value::as_bool)
        .unwrap_or(false);

    let opts = native.options().clone();
    let list_out = opts
        .tmux
        .run(&[
            "list-panes",
            "-a",
            "-F",
            "#{session_name}\t#{pane_id}\t#{pane_pid}\t#{pane_current_command}",
        ])
        .await
        .map_err(|_| Fault::Error(HandlerError::Failure))?;
    if !list_out.ok {
        return reply(
            StatusCode::OK,
            &json!({
                "ok": true,
                "dryRun": dry_run,
                "count": 0,
                "sessions": [],
                "closedCount": 0,
                "closed": [],
            }),
        );
    }

    let raw_stdout = list_out.stdout.clone();
    let opts_scan = opts.clone();
    let handle = Handle::current();
    let guard_scan = native.context_guard.clone();
    guard_scan.handoff_jobs.ensure_loaded(&opts.hooks);
    let candidates = tokio::task::spawn_blocking(move || -> Vec<(String, Vec<String>)> {
        let env = build_lightweight_env(&opts_scan, handle);
        let table = comandos_runtime::proc_tree::ProcTable::read(&opts_scan.proc_root);
        let mut by_session: std::collections::BTreeMap<String, Vec<(String, i64, String)>> =
            std::collections::BTreeMap::new();
        for line in raw_stdout.lines() {
            let parts: Vec<&str> = line.split('\t').collect();
            if parts.len() < 4 {
                continue;
            }
            let sess = parts[0].trim();
            let pane = parts[1].trim();
            let pid: i64 = parts[2].trim().parse().unwrap_or(0);
            let cmd = parts[3].trim();
            if sess.is_empty() || !pane.starts_with('%') {
                continue;
            }
            by_session
                .entry(sess.to_owned())
                .or_default()
                .push((pane.to_owned(), pid, cmd.to_owned()));
        }
        let mut shell_only = Vec::new();
        for (sess, panes) in by_session {
            if PROTECTED_SHELL_CLEANUP_SESSIONS.contains(&sess.as_str()) || panes.is_empty() {
                continue;
            }
            // Un handoff o un «Terminar» en curso en cualquiera de sus panes:
            // la sesión no está vacía, está a media operación.
            if guard_scan.handoff_jobs.active_in_session(&sess) {
                continue;
            }
            let all_plain_shells = panes.iter().all(|(_, pid, cmd)| {
                if !is_shell_command(cmd) {
                    return false;
                }
                if *pid > 0 {
                    // Check BOTH registered AI agents and any live non-shell child process.
                    if locate_pane_process(&opts_scan.proc_root, *pid, &env.registry).is_some() {
                        return false;
                    }
                    // Cualquier descendiente vivo del shell es trabajo del
                    // usuario aunque el prompt esté al frente: un `vim`
                    // suspendido, `pnpm dev &`, un `nohup`. Cerrar la sesión
                    // los mataría con la limpieza del árbol.
                    if table
                        .subtree(*pid)
                        .iter()
                        .skip(1)
                        .any(|proc_ref| !proc_ref.zombie())
                    {
                        return false;
                    }
                    let fg = agent_procs::foreground_command(&opts_scan.proc_root, *pid, cmd);
                    if !is_shell_command(&fg) {
                        return false;
                    }
                }
                true
            });
            if all_plain_shells {
                let pane_ids = panes.into_iter().map(|(p, _, _)| p).collect();
                shell_only.push((sess, pane_ids));
            }
        }
        shell_only
    })
    .await
    .map_err(|_| Fault::Error(HandlerError::Failure))?;

    let session_names: Vec<String> = candidates.iter().map(|(s, _)| s.clone()).collect();
    if dry_run {
        return reply(
            StatusCode::OK,
            &json!({
                "ok": true,
                "dryRun": true,
                "count": session_names.len(),
                "sessions": session_names,
            }),
        );
    }

    let mut closed = Vec::new();
    let mut failed = Vec::new();
    for (sess, panes) in candidates {
        // Entre el escaneo y el cierre pudo empezar un handoff en la sesión.
        if native.context_guard.handoff_jobs.active_in_session(&sess) {
            continue;
        }
        let _ = super::tabs::tab_registry::close_app_tab(native, &sess, false).await;
        let target = format!("={sess}");
        let doomed = session_tree(&opts, &target).await;
        let killed = opts
            .tmux
            .run(&["kill-session", "-t", &target])
            .await
            .map(|o| o.ok)
            .unwrap_or(false);
        if killed {
            comandos_runtime::proc_tree::reap_after_close(&opts.proc_root, doomed);
        }
        for pane in &panes {
            native.context_guard.clear_pane(&sess, pane);
        }
        if killed {
            closed.push(sess);
        } else {
            failed.push(sess);
        }
    }

    reply(
        StatusCode::OK,
        &json!({
            "ok": true,
            "dryRun": false,
            "closedCount": closed.len(),
            "closed": closed,
            "failed": failed,
        }),
    )
}

/// `POST /api/sessions/cleanup-stale-ai` (`{ minTokens?: 220000, minIdleMinutes?: 60, dryRun?: true }`):
/// Finds idle expensive AI panes (excluding protected `local`/`hub`/`control` and busy workers).
/// When `dryRun: false`, saves an Anchored Handoff v2 (`0600` + `.meta.json`) and cleanly exits each pane.
async fn cleanup_stale_ai(native: &Arc<Native>, request: &Request) -> Answer {
    let data = light::data(request)?;
    let min_tokens = data
        .get("minTokens")
        .and_then(Value::as_u64)
        .unwrap_or(220_000);
    let min_idle_minutes = data
        .get("minIdleMinutes")
        .and_then(Value::as_u64)
        .unwrap_or(60);
    let dry_run = data
        .get("dryRun")
        .and_then(Value::as_bool)
        .unwrap_or(true);
    let now_secs = now_epoch_secs();

    let raw_candidates =
        native
            .context_guard
            .stale_candidates(min_tokens, min_idle_minutes.saturating_mul(60), now_secs);
    let candidates: Vec<Value> = raw_candidates
        .into_iter()
        .filter(|c| {
            let sess = c.get("session").and_then(Value::as_str).unwrap_or("");
            !sess.is_empty() && !matches!(sess, "local" | "hub" | "control")
        })
        .collect();

    if dry_run {
        return reply(
            StatusCode::OK,
            &json!({
                "ok": true,
                "dryRun": true,
                "minTokens": min_tokens,
                "minIdleMinutes": min_idle_minutes,
                "count": candidates.len(),
                "candidates": candidates,
            }),
        );
    }

    let mut closed = Vec::new();
    let mut handoff_ids = Vec::new();
    let mut skipped = Vec::new();
    let opts = native.options().clone();
    let handle = Handle::current();

    for cand in candidates {
        let session = cand
            .get("session")
            .and_then(Value::as_str)
            .unwrap_or("")
            .to_owned();
        let pane = cand
            .get("pane")
            .and_then(Value::as_str)
            .unwrap_or("")
            .to_owned();
        if !py::is_session(&session) || py::is_pane(&pane) != Some(true) {
            skipped.push(json!({"session": session, "pane": pane, "reason": "destino inválido"}));
            continue;
        }
        // Un handoff o un «Terminar» ya está tecleando en ese pane.
        if native.context_guard.handoff_jobs.active_in_pane(&pane) {
            skipped.push(json!({"session": session, "pane": pane, "reason": "handoff en curso"}));
            continue;
        }
        let info_out = opts
            .tmux
            .run(&[
                "display-message",
                "-p",
                "-t",
                &pane,
                "#{session_name}\t#{pane_id}\t#{pane_current_path}\t#{pane_pid}",
            ])
            .await;
        let Ok(info_out) = info_out else {
            skipped.push(json!({"session": session, "pane": pane, "reason": "tmux sin respuesta"}));
            continue;
        };
        let parts: Vec<&str> = info_out.stdout.trim().split('\t').collect();
        if !info_out.ok || parts.len() < 4 || parts[0] != session || parts[1] != pane {
            skipped.push(json!({"session": session, "pane": pane, "reason": "pane movido o cerrado"}));
            continue;
        }
        let cwd = parts[2].to_owned();
        let pane_pid: i64 = parts[3].parse().unwrap_or(0);
        let now_ms = (opts.clock)();
        let opts_c = opts.clone();
        let handle_c = handle.clone();
        let sess_c = session.clone();
        let pane_c = pane.clone();

        let step = tokio::task::spawn_blocking(move || -> Result<(String, bool), String> {
            let env = build_lightweight_env(&opts_c, handle_c);
            let Some((agent_pid, harness, started)) =
                (pane_pid > 0).then(|| locate_pane_process(&opts_c.proc_root, pane_pid, &env.registry)).flatten()
            else {
                return Err("sin proceso IA activo".into());
            };
            let busy = find_active_busy_children(&opts_c.proc_root, agent_pid);
            if !busy.is_empty() {
                return Err(format!("tareas activas: {}", busy.join(", ")));
            }
            let raw_capture =
                pane_exit::capture_handoff(&env, &pane_c, &harness, &harness, &cwd, "", "")
                    .map_err(|_| "no se pudo capturar handoff".to_owned())?;
            let stub_path = write_handoff_file(&opts_c.hooks, &sess_c, &pane_c, now_ms, "")
                .map_err(|e| format!("error guardando handoff: {e}"))?;
            let hid = stub_path
                .file_stem()
                .and_then(|s| s.to_str())
                .unwrap_or("handoff")
                .to_owned();
            let doc = build_anchored_handoff_v2(&hid, &harness, &cwd, None, "", &raw_capture, None, "");
            fs::write(&stub_path, doc.as_bytes()).map_err(|e| e.to_string())?;
            let _ = fs::set_permissions(&stub_path, fs::Permissions::from_mode(0o600));
            write_handoff_meta(&stub_path, &hid, &harness, &sess_c, &pane_c, &cwd, "", "", now_ms);
            let exited = pane_exit::exit_current(&env, &pane_c, agent_pid, &harness, Some(&started))
                .unwrap_or(false);
            Ok((hid, exited))
        })
        .await;

        match step {
            Ok(Ok((hid, true))) => {
                native.context_guard.clear_pane(&session, &pane);
                handoff_ids.push(hid);
                closed.push(json!({"session": session, "pane": pane}));
            }
            Ok(Ok((hid, false))) => {
                handoff_ids.push(hid);
                skipped.push(json!({"session": session, "pane": pane, "reason": "handoff guardado pero el agente no cerró"}));
            }
            Ok(Err(reason)) => {
                skipped.push(json!({"session": session, "pane": pane, "reason": reason}));
            }
            Err(_) => {
                skipped.push(json!({"session": session, "pane": pane, "reason": "error interno"}));
            }
        }
    }

    reply(
        StatusCode::OK,
        &json!({
            "ok": true,
            "dryRun": false,
            "closedCount": closed.len(),
            "closed": closed,
            "handoffIds": handoff_ids,
            "skipped": skipped,
        }),
    )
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

    pub(super) fn test_post(target: &str, data: Value) -> Request {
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

    /// Cierra el tmux privado de una prueba aunque un `assert!` falle a medias
    /// (`kill-server` SIEMPRE con su `-S`; sin el socket da «no server running»).
    struct TmuxGuard(PathBuf);
    impl Drop for TmuxGuard {
        fn drop(&mut self) {
            let _ = std::process::Command::new("tmux")
                .arg("-f")
                .arg("/dev/null")
                .arg("-S")
                .arg(crate::dash::native::tmux::private_socket(&self.0))
                .arg("kill-server")
                .stdin(std::process::Stdio::null())
                .stdout(std::process::Stdio::null())
                .stderr(std::process::Stdio::null())
                .status();
        }
    }

    pub(super) fn temp_dir(tag: &str) -> PathBuf {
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

        // Antigravity CLI transcript line (top-level input_tokens + cache_read_tokens)
        let agy_tail = r#"{"step_index":42,"input_tokens":2125,"cache_read_tokens":148000,"output_tokens":900}"#;
        assert_eq!(extract_jsonl_context_tokens(agy_tail), Some(150_125));

        assert_eq!(extract_jsonl_context_tokens("not json\n"), None);
    }

    #[test]
    fn read_pane_context_tokens_progressive_tail_agy_and_grok() {
        let tmp = temp_dir("ctx-tokens-multi");
        // 1. Claude JSONL where a >150 KiB tool_result follows the last assistant usage line.
        let claude_dir = tmp.join(".claude-accounts/jesus-signara/projects/-proj");
        fs::create_dir_all(&claude_dir).unwrap();
        let claude_file = claude_dir.join("sid-large.jsonl");
        let pad = "x".repeat(170 * 1024);
        let content = format!(
            "{{\"type\":\"assistant\",\"message\":{{\"usage\":{{\"input_tokens\":3000,\"cache_read_input_tokens\":214000}}}}}}\n{{\"type\":\"user\",\"message\":{{\"content\":\"{pad}\"}}}}\n"
        );
        fs::write(&claude_file, content).unwrap();
        let mut card = Map::new();
        card.insert("agentSessionId".into(), Value::String("sid-large".into()));
        card.insert("cwd".into(), Value::String("/proj".into()));
        card.insert("account".into(), Value::String("main".into())); // stale account -> fallback finds jesus-signara
        assert_eq!(
            read_pane_context_tokens(&tmp, &tmp, "claude", "claude_jsonl", &card),
            Some(217_000)
        );

        // 2. AGY transcript.jsonl
        let agy_logs = tmp.join(".gemini/antigravity-cli/brain/agy-sid-1/.system_generated/logs");
        fs::create_dir_all(&agy_logs).unwrap();
        fs::write(
            agy_logs.join("transcript.jsonl"),
            "{\"step_index\":1,\"input_tokens\":4000,\"cache_read_tokens\":88000}\n",
        )
        .unwrap();
        let mut agy_card = Map::new();
        agy_card.insert("agentSessionId".into(), Value::String("agy-sid-1".into()));
        assert_eq!(
            read_pane_context_tokens(&tmp, &tmp, "agy", "agy_sqlite", &agy_card),
            Some(92_000)
        );

        // 3. Grok usage.json (skips trailing 0-token stub turn, reads latest non-zero turn)
        let grok_dir = tmp.join(".grok/sessions/ws1/grok-sid-1");
        fs::create_dir_all(&grok_dir).unwrap();
        fs::write(
            grok_dir.join("usage.json"),
            r#"[{"turnNumber":1,"inputTokens":12000,"cachedReadTokens":54000},{"turnNumber":2,"inputTokens":0,"cachedReadTokens":0}]"#,
        )
        .unwrap();
        let mut grok_card = Map::new();
        grok_card.insert("agentSessionId".into(), Value::String("grok-sid-1".into()));
        assert_eq!(
            read_pane_context_tokens(&tmp, &tmp, "grok", "grok_jsonl", &grok_card),
            Some(66_000)
        );

        let _ = fs::remove_dir_all(&tmp);
    }

    #[test]
    fn context_guard_state_per_prompt_ignore_retrigger_and_preventive_warnings() {
        let state = ContextGuardState::default();
        // Below 220k (e.g. 199k) -> no alert, no warning
        assert!(
            state
                .observe_pane("proj", "%1", "Proj", "claude", "opus", 199_999, 350_000)
                .is_none()
        );
        assert!(state.active_alerts_json().is_empty());
        assert!(state.active_warnings_json().is_empty());

        // 220k..349k -> preventive amber warning only, no popup
        assert!(
            state
                .observe_pane("proj", "%1", "Proj", "claude", "opus", 245_000, 350_000)
                .is_none()
        );
        assert!(state.active_alerts_json().is_empty());
        let warns = state.active_warnings_json();
        assert_eq!(warns.len(), 1);
        assert_eq!(warns[0]["severity"], "warn");
        assert_eq!(warns[0]["costMultiplier"], 2.5);

        // Crossing 350k -> emits p1 (high)
        let first = state
            .observe_pane("proj", "%1", "Proj", "claude", "opus", 360_000, 350_000)
            .expect("should alert on crossing 350k");
        assert_eq!(first.tokens, 360_000);
        assert_eq!(first.threshold, 350_000);
        assert_eq!(first.prompt_seq, 1);
        assert_eq!(first.ignored_count, 0);
        assert_eq!(first.severity, "high");
        assert_eq!(first.cost_multiplier, 3.6);
        assert_eq!(first.ignore_cooldown_secs, 3);
        assert!(first.retriggers_next_prompt);
        assert_eq!(first.event_id, "ctx-proj-%1-p1");
        assert!(first.title().contains("SESIÓN QUEMANDO CUOTA"));
        assert!(first.body().contains("~3.6× más caro"));
        assert_eq!(state.active_alerts_json().len(), 1);

        // Same prompt while popup is open -> deduped (updates tokens in place)
        assert!(
            state
                .observe_pane("proj", "%1", "Proj", "claude", "opus", 362_000, 350_000)
                .is_none()
        );

        // 1-prompt ignore -> hides active popup for p1, keeps warning in contextWarnings!
        let (seq, ignored) = state.ignore_this_prompt("proj", "%1");
        assert_eq!((seq, ignored), (1, 1));
        assert!(state.active_alerts_json().is_empty());
        let warns_after_ignore = state.active_warnings_json();
        assert_eq!(warns_after_ignore.len(), 1);
        assert_eq!(warns_after_ignore[0]["severity"], "high");
        assert_eq!(warns_after_ignore[0]["ignoredCount"], 1);

        // Next user prompt -> IMMEDIATELY re-triggers p2 with fresh eventId and ignoredCount=1!
        let retriggered = state.on_user_prompt("proj", "%1");
        assert_eq!(retriggered.len(), 1);
        let p2 = &retriggered[0];
        assert_eq!(p2.prompt_seq, 2);
        assert_eq!(p2.ignored_count, 1);
        assert_eq!(p2.severity, "high");
        assert_eq!(p2.event_id, "ctx-proj-%1-p2");
        assert_eq!(state.active_alerts_json().len(), 1);

        // 2nd ignore -> ignoredCount = 2 -> escalates warning & next prompt to critical!
        let (seq2, ignored2) = state.ignore_this_prompt("proj", "%1");
        assert_eq!((seq2, ignored2), (2, 2));
        assert!(state.active_alerts_json().is_empty());
        assert_eq!(state.active_warnings_json()[0]["severity"], "critical");

        // Universal 10s fallback: token change while >=350k after ignore bumps prompt_seq to p3!
        let p3 = state
            .observe_pane("proj", "%1", "Proj", "claude", "opus", 370_000, 350_000)
            .expect("should re-trigger automatically when transcript advances after ignore");
        assert_eq!(p3.prompt_seq, 3);
        assert_eq!(p3.ignored_count, 2);
        assert_eq!(p3.severity, "critical");
        assert_eq!(p3.event_id, "ctx-proj-%1-p3");
        assert!(p3.title().contains("COSTO CRÍTICO"));
        assert!(p3.title().contains("ignorado 2 veces"));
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

        // Create a synthetic Claude JSONL over 350k tokens
        let transcript = dir.join("sess-1.jsonl");
        fs::write(
            &transcript,
            "{\"type\":\"assistant\",\"message\":{\"usage\":{\"input_tokens\":10000,\"cache_read_input_tokens\":350000}}}\n",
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

        // 0. By default (blocking popups muted), evaluate_cards records the alert state
        //    without firing intrusive cc-notifyd "Ignorar" popups.
        assert_eq!(spy.take().len(), 0);

        // 1. Direct/opt-in emit_context_limit_alert delivers rich metadata to cc-notifyd + app-state
        let alert = ContextLimitAlert {
            session: "demo-app".into(),
            pane: "%42".into(),
            project: "DemoApp".into(),
            harness: "claude".into(),
            model: "claude-opus-5-5".into(),
            tokens: 360_000,
            threshold: 350_000,
            cost_multiplier: compute_cost_multiplier(360_000),
            severity: "high".into(),
            prompt_seq: 1,
            ignored_count: 0,
            ignore_cooldown_secs: IGNORE_COOLDOWN_SECS,
            retriggers_next_prompt: true,
            event_id: "ctx-demo-app-%42-p1".into(),
        };
        emit_context_limit_alert(&native, &alert).await;
        let posts = spy.take();
        assert_eq!(posts.len(), 1);
        assert_eq!(posts[0]["kind"], "context_limit");
        assert_eq!(posts[0]["session"], "demo-app");
        assert_eq!(posts[0]["pane"], "%42");
        assert_eq!(posts[0]["eventId"], "ctx-demo-app-%42-p1");
        assert_eq!(posts[0]["severity"], "high");
        assert_eq!(posts[0]["tokens"], 360_000);

        // 2. active_alerts populated for web/mobile feed
        let active = native.context_guard.active_alerts_json();
        assert_eq!(active.len(), 1);
        assert_eq!(active[0]["tokens"], 360_000);
        assert_eq!(active[0]["threshold"], 350_000);
        assert_eq!(active[0]["eventId"], "ctx-demo-app-%42-p1");
        assert_eq!(active[0]["severity"], "high");
        assert_eq!(active[0]["promptSeq"], 1);
        assert_eq!(active[0]["ignoreCooldownSecs"], 3);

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

        // 4. Ignore 1 prompt via POST /api/session/context-snooze clears active alert but keeps contextWarnings
        let snooze_req = test_post(
            "/api/session/context-snooze",
            json!({"session": "demo-app", "pane": "%42", "mode": "this_prompt"}),
        );
        let snooze_reply = match answer(&native, ContextGuardRoute::ContextSnooze, &snooze_req).await
        {
            Ok(r) => r,
            Err(_) => panic!("snooze failed"),
        };
        assert_eq!(snooze_reply.status, StatusCode::OK);
        assert!(native.context_guard.active_alerts_json().is_empty());
        assert_eq!(native.context_guard.active_warnings_json().len(), 1);

        // 5. Next prompt via POST /api/session/context-prompt IMMEDIATELY re-emits p2 to notifyd + feed!
        let prompt_req = test_post(
            "/api/session/context-prompt",
            json!({"session": "demo-app", "pane": "%42"}),
        );
        let prompt_reply = match answer(&native, ContextGuardRoute::ContextPrompt, &prompt_req).await
        {
            Ok(r) => r,
            Err(_) => panic!("context-prompt failed"),
        };
        assert_eq!(prompt_reply.status, StatusCode::OK);
        // State advances to p2, while cc-notifyd stays muted when blocking popups are off.
        let posts2 = spy.take();
        assert_eq!(posts2.len(), 1);
        let active2 = native.context_guard.active_alerts_json();
        assert_eq!(active2.len(), 1);
        assert_eq!(active2[0]["eventId"], "ctx-demo-app-%42-p2");
        assert_eq!(active2[0]["ignoredCount"], 1);

        native.shutdown().await;
        let _ = fs::remove_dir_all(&dir);
    }

    // El flujo completo de `handoff-terminate` con tmux privado y un agente falso se
    // prueba en `handoff_job::tests`.

    #[test]
    fn guard_health_classifies_tokens_sleep_and_has_zero_emojis() {
        let ok = GuardHealth::compute(42_000, false, true);
        assert_eq!(ok.status, "ok");
        assert_eq!(ok.label, "OK 42k");
        assert!(!ok.sleep_active);

        let zero = GuardHealth::compute(0, false, true);
        assert_eq!(zero.status, "ok");
        assert_eq!(zero.label, "OK");

        let warn = GuardHealth::compute(245_000, false, true);
        assert_eq!(warn.status, "warn");
        assert_eq!(warn.label, "245k");

        let over = GuardHealth::compute(360_000, false, true);
        assert_eq!(over.status, "danger");
        assert_eq!(over.label, "360k");

        let sleep = GuardHealth::compute(20_000, true, true);
        assert_eq!(sleep.status, "danger");
        assert!(sleep.sleep_active);
        assert_eq!(sleep.label, "sleep");

        // Synthetic /proc scan for literal `sleep` child vs ignored `cc-extensions`.
        let proc_dir = temp_dir("proc-sleep");
        fs::create_dir_all(proc_dir.join("100")).unwrap();
        fs::write(proc_dir.join("100/stat"), "100 (zsh) S 1 100 100 0 0 0\n").unwrap();
        fs::create_dir_all(proc_dir.join("200")).unwrap();
        fs::write(proc_dir.join("200/stat"), "200 (sleep) S 100 200 100 0 0 0\n").unwrap();
        fs::create_dir_all(proc_dir.join("300")).unwrap();
        fs::write(proc_dir.join("300/stat"), "300 (zsh) S 1 300 300 0 0 0\n").unwrap();
        fs::create_dir_all(proc_dir.join("301")).unwrap();
        fs::write(proc_dir.join("301/stat"), "301 (cc-extensions) S 300 301 300 0 0 0\n").unwrap();
        fs::create_dir_all(proc_dir.join("302")).unwrap();
        fs::write(proc_dir.join("302/stat"), "302 (sleep) S 301 302 300 0 0 0\n").unwrap();

        assert!(pane_has_sleep_descendant(&proc_dir, 100));
        assert!(!pane_has_sleep_descendant(&proc_dir, 300));
        let _ = fs::remove_dir_all(&proc_dir);

        // Alert titles must be strictly emoji-free.
        let state = ContextGuardState::default();
        let high = state
            .observe_pane("proj", "%1", "Proj", "claude", "opus", 210_000, 200_000)
            .unwrap();
        for forbidden in ["⚠", "🔴", "⚡", "✅"] {
            assert!(!high.title().contains(forbidden), "title had emoji: {}", high.title());
        }
        let _ = state.ignore_this_prompt("proj", "%1");
        let _ = state.on_user_prompt("proj", "%1");
        let _ = state.ignore_this_prompt("proj", "%1");
        let crit = state.on_user_prompt("proj", "%1").pop().unwrap();
        for forbidden in ["⚠", "🔴", "⚡", "✅"] {
            assert!(!crit.title().contains(forbidden), "title had emoji: {}", crit.title());
        }
    }

    #[tokio::test]
    async fn exit_pane_rejects_protected_sessions() {
        let dir = temp_dir("exit-prot");
        let hooks = dir.join(".claude/hooks");
        fs::create_dir_all(&hooks).unwrap();
        let native = Arc::new(Native::new(NativeOptions::for_home(
            &dir,
            hooks.join("app-state.sqlite3"),
        )));
        for protected in ["hub", "control"] {
            let req = test_post(
                "/api/session/exit-pane",
                json!({"session": protected, "pane": "%1", "closeTerminal": true}),
            );
            let Ok(res) = answer(&native, ContextGuardRoute::ExitPane, &req).await else {
                panic!("exit-pane failed");
            };
            assert_eq!(res.status, StatusCode::BAD_REQUEST);
        }
        native.shutdown().await;
        let _ = fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn exit_pane_e2e_keep_pane_close_split_and_close_sole_tab() {
        let dir = temp_dir("exit-e2e");
        let hooks = dir.join(".claude/hooks");
        fs::create_dir_all(&hooks).unwrap();
        let tmux_dir = dir.join("tmux-sock");
        fs::create_dir_all(&tmux_dir).unwrap();
        let tmux = Tmux::private(&tmux_dir);
        let _tmux_guard = TmuxGuard(tmux_dir.clone());

        // Create isolated session with generous size so split-window always fits.
        let started = tmux
            .run(&[
                "new-session",
                "-d",
                "-x",
                "160",
                "-y",
                "40",
                "-s",
                "exit-demo",
                "-c",
                dir.to_str().unwrap(),
                "bash",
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
        let split_out = tmux
            .run(&[
                "split-window",
                "-h",
                "-t",
                "=exit-demo:",
                "-c",
                dir.to_str().unwrap(),
                "sleep 60; exec bash",
            ])
            .await
            .unwrap();
        if !split_out.ok {
            let _ = tmux.run(&["kill-server"]).await;
            let _ = fs::remove_dir_all(&dir);
            panic!("split-window failed: stderr={:?}", split_out.stderr);
        }
        tokio::time::sleep(Duration::from_millis(250)).await;

        let panes_out = tmux
            .run(&["list-panes", "-t", "=exit-demo", "-F", "#{pane_id}"])
            .await
            .unwrap();
        let panes: Vec<String> = panes_out
            .stdout
            .lines()
            .map(str::trim)
            .filter(|l| l.starts_with('%'))
            .map(str::to_owned)
            .collect();
        assert_eq!(panes.len(), 2, "expected 2 split panes: {panes:?}");
        let pane_a = panes[0].clone();
        let pane_b = panes[1].clone();

        // Register tab in app-tabs.json (`{session: label}` object format) so Case C verifies tab removal.
        fs::write(
            hooks.join("app-tabs.json"),
            json!({"exit-demo": "ExitDemo"}).to_string(),
        )
        .unwrap();

        let state_db = hooks.join("app-state.sqlite3");
        let mut opts = NativeOptions::for_home(&dir, state_db);
        opts.tmux = tmux.clone();
        opts.repo_root = Some(PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../.."));
        let native = Arc::new(Native::new(opts));

        // Seed a context alert on pane_b to verify exit-pane clears it.
        let _ = native
            .context_guard
            .observe_pane("exit-demo", &pane_b, "ExitDemo", "claude", "opus", 215_000, 200_000);
        assert_eq!(native.context_guard.active_alerts_json().len(), 1);

        // Case A: closeTerminal=false -> terminates agent/child, keeps pane open, clears alert.
        let req_a = test_post(
            "/api/session/exit-pane",
            json!({"session": "exit-demo", "pane": pane_b, "closeTerminal": false}),
        );
        let Ok(rep_a) = answer(&native, ContextGuardRoute::ExitPane, &req_a).await else {
            panic!("exit-pane A failed");
        };
        assert_eq!(rep_a.status, StatusCode::OK);
        let crate::ReplyBody::Bytes(bytes_a) = rep_a.body else { panic!("expected bytes"); };
        let body_a: Value = serde_json::from_slice(&bytes_a).unwrap();
        assert_eq!(body_a["ok"], true);
        assert_eq!(body_a["exited"], true);
        assert_eq!(body_a["closedPane"], false);
        assert_eq!(body_a["closedTab"], false);
        assert!(native.context_guard.active_alerts_json().is_empty());

        let after_a = tmux
            .run(&["list-panes", "-t", "=exit-demo", "-F", "#{pane_id}"])
            .await
            .unwrap();
        assert_eq!(after_a.stdout.lines().filter(|l| l.starts_with('%')).count(), 2);

        // Case B: closeTerminal=true on 2-pane split -> kills ONLY pane_b, keeps pane_a + tab.
        let req_b = test_post(
            "/api/session/exit-pane",
            json!({"session": "exit-demo", "pane": pane_b, "closeTerminal": true}),
        );
        let Ok(rep_b) = answer(&native, ContextGuardRoute::ExitPane, &req_b).await else {
            panic!("exit-pane B failed");
        };
        assert_eq!(rep_b.status, StatusCode::OK);
        let crate::ReplyBody::Bytes(bytes_b) = rep_b.body else { panic!("expected bytes"); };
        let body_b: Value = serde_json::from_slice(&bytes_b).unwrap();
        assert_eq!(body_b["ok"], true);
        assert_eq!(body_b["closedPane"], true);
        assert_eq!(body_b["closedTab"], false);

        let after_b = tmux
            .run(&["list-panes", "-t", "=exit-demo", "-F", "#{pane_id}"])
            .await
            .unwrap();
        let remaining: Vec<&str> = after_b
            .stdout
            .lines()
            .map(str::trim)
            .filter(|l| l.starts_with('%'))
            .collect();
        assert_eq!(remaining, vec![pane_a.as_str()]);

        // Case C: closeTerminal=true on sole remaining pane -> closes pane AND tab!
        let req_c = test_post(
            "/api/session/exit-pane",
            json!({"session": "exit-demo", "pane": pane_a, "closeTerminal": true}),
        );
        let Ok(rep_c) = answer(&native, ContextGuardRoute::ExitPane, &req_c).await else {
            panic!("exit-pane C failed");
        };
        assert_eq!(rep_c.status, StatusCode::OK);
        let crate::ReplyBody::Bytes(bytes_c) = rep_c.body else { panic!("expected bytes"); };
        let body_c: Value = serde_json::from_slice(&bytes_c).unwrap();
        assert_eq!(body_c["ok"], true);
        assert_eq!(body_c["closedPane"], true);
        assert_eq!(body_c["closedTab"], true);

        let tabs_after: Value =
            serde_json::from_str(&fs::read_to_string(hooks.join("app-tabs.json")).unwrap())
                .unwrap();
        assert!(
            !tabs_after
                .as_object()
                .unwrap()
                .contains_key("exit-demo"),
            "tab must be removed from app-tabs.json: {tabs_after}"
        );

        // Clean up private tmux server BEFORE deleting tempdir (per CLAUDE.md!)
        native.shutdown().await;
        let _ = tmux.run(&["kill-server"]).await;
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn fresh_reopen_command_uses_prompt_interactive_for_agy() {
        let path = Path::new("/tmp/handoff-test.md");
        let agy_cmd = fresh_reopen_command("agy", "agy", path);
        assert!(
            agy_cmd.starts_with("agy --prompt-interactive "),
            "agy must use --prompt-interactive, got: {agy_cmd}"
        );
        assert!(agy_cmd.contains("/tmp/handoff-test.md"));

        let claude_cmd = fresh_reopen_command("claude", "claude", path);
        assert!(claude_cmd.starts_with("claude "));
        assert!(!claude_cmd.contains("--prompt-interactive"));

        let oc_cmd = fresh_reopen_command("opencode", "opencode", path);
        assert!(oc_cmd.starts_with("opencode --prompt "));

        let gem_cmd = fresh_reopen_command("gemini", "gemini", path);
        assert!(gem_cmd.starts_with("gemini -i "));
        assert!(gem_cmd.contains("/tmp/handoff-test.md"));

        let acp_cmd = fresh_reopen_command("acp", "acp", path);
        assert!(acp_cmd.contains("/tmp/handoff-test.md"));
    }

    #[test]
    fn reopen_identity_preserves_account_env_and_safe_flags() {
        let cmdline = vec![
            "claude".into(),
            "--model".into(),
            "claude-opus-5-5".into(),
            "--effort".into(),
            "high".into(),
            "--dangerously-skip-permissions".into(),
            "--resume".into(),
            "old-sid-must-not-carry".into(),
        ];
        let flags = extract_preserved_flags(&cmdline);
        assert!(flags.contains(&"--model".to_owned()));
        assert!(flags.contains(&"claude-opus-5-5".to_owned()));
        assert!(flags.contains(&"--effort".to_owned()));
        assert!(flags.contains(&"high".to_owned()));
        assert!(flags.contains(&"--dangerously-skip-permissions".to_owned()));
        assert!(!flags.iter().any(|f| f.contains("old-sid") || f == "--resume"));

        let env_vars = vec![(
            "CLAUDE_CONFIG_DIR".to_owned(),
            "/home/u/.claude-accounts/alt".to_owned(),
        )];
        let launched = build_reopen_command_with_identity(
            "claude",
            "claude",
            Path::new("/tmp/h.md"),
            &env_vars,
            &flags,
        );
        assert!(launched.starts_with("CLAUDE_CONFIG_DIR="));
        assert!(launched.contains("--model"));
        assert!(launched.contains("claude-opus-5-5"));
        assert!(launched.contains("--dangerously-skip-permissions"));
        assert!(launched.contains("/tmp/h.md"));
    }

    #[test]
    fn reopen_identity_does_not_drop_effort_value_when_model_name_contains_it() {
        // Regression: `agy --model gemini-4-neon-high --effort high` used to drop `high`
        // because `"gemini-4-neon-high".contains("high")`, leaving `--effort --prompt-interactive`
        // so Go's flag parser consumed `--prompt-interactive` as `--effort`'s value and rejected
        // the handoff prompt as an unexpected positional argument.
        let cmdline = vec![
            "/home/someguy/.local/bin/agy".into(),
            "--model".into(),
            "gemini-4-neon-high".into(),
            "--effort".into(),
            "high".into(),
        ];
        let flags = extract_preserved_flags(&cmdline);
        let launched = build_reopen_command_with_identity(
            "agy",
            "agy",
            Path::new("/tmp/handoff.md"),
            &[],
            &flags,
        );
        assert!(
            launched.contains("--model gemini-4-neon-high --effort high --prompt-interactive "),
            "expected preserved --effort value before --prompt-interactive, got: {launched}"
        );
        assert!(
            !launched.contains("--effort --prompt-interactive"),
            "must never emit dangling --effort before --prompt-interactive: {launched}"
        );

        // Also defend against malformed dangling valued flags and preserve --mode.
        let malformed = vec![
            "--mode".into(),
            "auto".into(),
            "--effort".into(), // dangling with no value
        ];
        let safe = build_reopen_command_with_identity(
            "agy",
            "agy",
            Path::new("/tmp/handoff.md"),
            &[],
            &malformed,
        );
        assert!(safe.contains("--mode auto --prompt-interactive "), "got: {safe}");
        assert!(!safe.contains("--effort --prompt-interactive"), "got: {safe}");
    }

    #[test]
    fn anchored_handoff_v2_extracts_files_turns_and_enforces_6kb_cap() {
        let tmp = std::env::temp_dir().join(format!("comandos-hv2-{}", std::process::id()));
        let _ = fs::remove_dir_all(&tmp);
        fs::create_dir_all(&tmp).unwrap();
        let tp = tmp.join("t.jsonl");
        let lines = format!(
            "{}\n{}\n{}\n",
            json!({"type":"user","message":{"content":"Arregla el bug de billing en stripe.rs"}}),
            json!({"type":"assistant","message":{"content":[{"type":"tool_use","name":"Edit","input":{"file_path":"src/stripe.rs"}},{"type":"text","text":"Corregido el webhook y agregados tests"}]}}),
            json!({"type":"assistant","message":{"content":[{"type":"text","text":"Relleno ".repeat(1200)}]}})
        );
        fs::write(&tp, lines).unwrap();
        let doc = build_anchored_handoff_v2(
            "demo-p1-1234",
            "claude",
            "/repo/demo",
            Some("Terminar deploy de stripe.rs"),
            "M src/stripe.rs",
            "cargo test ok",
            Some(&tp),
            "sid-123",
        );
        assert!(doc.len() <= HANDOFF_MAX_BYTES + 80, "len={}", doc.len());
        assert!(doc.contains("## 1. Objetivo activo\nTerminar deploy de stripe.rs"));
        assert!(doc.contains("`src/stripe.rs`"));
        assert!(doc.contains("query_previous_session"));
        assert!(doc.contains("demo-p1-1234"));
        assert!(!doc.contains("Revisa archivos y git si necesitas"));
        let _ = fs::remove_dir_all(&tmp);
    }

    #[tokio::test]
    async fn handoff_terminate_blocks_protected_sessions() {
        let dir = std::env::temp_dir().join(format!("comandos-hprot-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        let hooks = dir.join(".claude/hooks");
        fs::create_dir_all(&hooks).unwrap();
        let opts = NativeOptions::for_home(&dir, hooks.join("app-state.sqlite3"));
        let native = Arc::new(Native::new(opts));
        for prot in ["hub", "control"] {
            let req = test_post(
                "/api/session/handoff-terminate",
                json!({"session": prot, "pane": "%1", "reopen": true}),
            );
            let Ok(rep) = answer(&native, ContextGuardRoute::HandoffTerminate, &req).await else {
                panic!("expected reply for {prot}");
            };
            assert_eq!(rep.status, StatusCode::FORBIDDEN);
        }
        native.shutdown().await;
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn agy_conversation_id_and_transcript_summary_work() {
        let cmdline = vec![
            "agy".to_owned(),
            "--conversation=f3115a2a-85fd-4033-b3b7-afaafd89e161".to_owned(),
        ];
        assert_eq!(
            extract_agy_conversation_id(&cmdline).as_deref(),
            Some("f3115a2a-85fd-4033-b3b7-afaafd89e161")
        );
        let cmdline2 = vec!["agy".to_owned(), "-r".to_owned(), "abc-123".to_owned()];
        assert_eq!(
            extract_agy_conversation_id(&cmdline2).as_deref(),
            Some("abc-123")
        );

        let tmp = std::env::temp_dir().join(format!("comandos-agy-summary-{}", std::process::id()));
        let _ = fs::remove_dir_all(&tmp);
        let logs = tmp.join(".gemini/antigravity-cli/brain/abc-123/.system_generated/logs");
        fs::create_dir_all(&logs).unwrap();
        fs::write(
            logs.join("transcript.jsonl"),
            "{\"type\":\"USER_INPUT\",\"content\":\"<USER_REQUEST>\\narregla el handoff\\n</USER_REQUEST>\"}\n{\"type\":\"PLANNER_RESPONSE\",\"content\":\"Listo, ya quedo\"}\n",
        )
        .unwrap();
        let summary = summarize_agy_transcript(&tmp, "abc-123").unwrap();
        assert!(summary.contains("agy --conversation=abc-123"));
        assert!(summary.contains("arregla el handoff"));
        assert!(summary.contains("Listo, ya quedo"));

        // Verify capture_handoff invariant: non-empty sid requires non-empty transcript_path.
        let agy_tp = logs.join("transcript.jsonl");
        assert!(agy_tp.is_file());
        let _ = fs::remove_dir_all(&tmp);
    }

    #[tokio::test]
    async fn close_shell_only_closes_only_plain_shell_tabs_and_preserves_protected_and_busy() {
        let dir = std::env::temp_dir().join(format!(
            "comandos-close-shell-only-{}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&dir);
        let hooks = dir.join(".claude/hooks");
        fs::create_dir_all(&hooks).unwrap();
        let tmux = Tmux::private(&dir);
        let _tmux_guard = TmuxGuard(dir.clone());

        // 1. Protected `local` session (shell only, must NEVER be closed)
        let _ = tmux
            .run(&["new-session", "-d", "-s", "local", "-c", "/tmp", "sh"])
            .await
            .unwrap();
        // 2. Shell-only tab `term-empty` (must be closed)
        let _ = tmux
            .run(&["new-session", "-d", "-s", "term-empty", "-c", "/tmp", "sh"])
            .await
            .unwrap();
        // 3. Busy tab `term-busy` running a non-shell foreground command (`sleep 60`)
        let _ = tmux
            .run(&[
                "new-session",
                "-d",
                "-s",
                "term-busy",
                "-c",
                "/tmp",
                "sleep 60",
            ])
            .await
            .unwrap();
        // 4. Shell al frente con un trabajo en segundo plano (`sleep 60 &`):
        //    parece vacío, pero cerrar la sesión mataría ese trabajo.
        let _ = tmux
            .run(&["new-session", "-d", "-s", "term-bg", "-c", "/tmp", "sh"])
            .await
            .unwrap();
        let _ = tmux
            .run(&["send-keys", "-t", "=term-bg:", "sleep 60 &", "Enter"])
            .await
            .unwrap();
        // 5. Shell vacío con un handoff en curso en su pane.
        let _ = tmux
            .run(&["new-session", "-d", "-s", "term-job", "-c", "/tmp", "sh"])
            .await
            .unwrap();
        let mut background = Vec::new();
        for _ in 0..100 {
            let root = tmux
                .run(&["list-panes", "-t", "=term-bg", "-F", "#{pane_pid}"])
                .await
                .unwrap()
                .stdout
                .trim()
                .parse::<i64>()
                .unwrap_or(0);
            background = comandos_runtime::proc_tree::ProcTable::read(Path::new("/proc"))
                .subtree(root)
                .into_iter()
                .filter(|p| p.comm == "sleep")
                .collect();
            if !background.is_empty() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(30)).await;
        }
        assert_eq!(background.len(), 1, "the background job must be running");
        tokio::time::sleep(Duration::from_millis(120)).await;

        fs::write(
            hooks.join("app-tabs.json"),
            r#"{"local":"local","term-empty":"Empty","term-busy":"Busy","term-bg":"Bg","term-job":"Job"}"#,
        )
        .unwrap();

        let state_db = hooks.join("app-state.sqlite3");
        let mut opts = NativeOptions::for_home(&dir, state_db);
        opts.tmux = tmux.clone();
        opts.repo_root = Some(PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../.."));
        let native = Arc::new(Native::new(opts));
        let job_pane = tmux
            .run(&["list-panes", "-t", "=term-job", "-F", "#{pane_id}"])
            .await
            .unwrap()
            .stdout
            .trim()
            .to_owned();
        let _job = native.context_guard.handoff_jobs.claim(
            handoff_job::JobState::handoff("term-job", &job_pane, true, false, None),
        );
        assert!(native.context_guard.handoff_jobs.active_in_session("term-job"));

        // Dry run must report ONLY `term-empty`
        let dry_req = test_post("/api/sessions/close-shell-only", json!({"dryRun": true}));
        let Ok(dry_rep) = answer(&native, ContextGuardRoute::CloseShellOnly, &dry_req).await else {
            panic!("dryRun close-shell-only failed");
        };
        let crate::ReplyBody::Bytes(dry_bytes) = dry_rep.body else {
            panic!("expected bytes");
        };
        let dry_body: Value = serde_json::from_slice(&dry_bytes).unwrap();
        assert_eq!(dry_body["ok"], true);
        assert_eq!(dry_body["count"], 1);
        assert_eq!(dry_body["sessions"], json!(["term-empty"]));

        // Real run closes ONLY `term-empty`, preserving `local` and `term-busy`
        let run_req = test_post("/api/sessions/close-shell-only", json!({"dryRun": false}));
        let Ok(run_rep) = answer(&native, ContextGuardRoute::CloseShellOnly, &run_req).await else {
            panic!("close-shell-only failed");
        };
        let crate::ReplyBody::Bytes(run_bytes) = run_rep.body else {
            panic!("expected bytes");
        };
        let run_body: Value = serde_json::from_slice(&run_bytes).unwrap();
        assert_eq!(run_body["ok"], true);
        assert_eq!(run_body["closedCount"], 1);
        assert_eq!(run_body["closed"], json!(["term-empty"]));

        let left = tmux.run(&["list-sessions", "-F", "#{session_name}"]).await.unwrap();
        let names: Vec<&str> = left.stdout.lines().map(str::trim).collect();
        assert!(names.contains(&"local"), "local must stay alive: {names:?}");
        assert!(names.contains(&"term-busy"), "term-busy must stay alive: {names:?}");
        assert!(!names.contains(&"term-empty"), "term-empty must be closed: {names:?}");
        assert!(
            names.contains(&"term-bg"),
            "a shell with a background job is not empty: {names:?}"
        );
        assert!(
            comandos_runtime::proc_tree::alive(Path::new("/proc"), &background[0]),
            "the background job must survive"
        );
        assert!(
            names.contains(&"term-job"),
            "a session with a handoff in progress must stay: {names:?}"
        );

        native.shutdown().await;
        let _ = tmux.run(&["kill-server"]).await;
        // El `sleep 60 &` de la prueba no debe quedar suelto.
        let _ = comandos_runtime::proc_tree::reap(
            Path::new("/proc"),
            &background,
            Duration::from_millis(300),
        );
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn gemini_session_json_extracts_input_tokens() {
        let tmp = std::env::temp_dir().join(format!("comandos-gemini-tok-{}", std::process::id()));
        let _ = fs::remove_dir_all(&tmp);
        let chats = tmp.join(".gemini/tmp/projhash/chats");
        fs::create_dir_all(&chats).unwrap();
        let file = chats.join("session-2026-12-21T10-00-abcd1234.json");
        fs::write(
            &file,
            json!({
                "sessionId": "abcd1234",
                "messages": [
                    {"type": "user", "content": "hola"},
                    {"type": "gemini", "tokens": {"input": 172500, "output": 210, "cached": 140000, "total": 172710}}
                ]
            })
            .to_string(),
        )
        .unwrap();
        let mut card = Map::new();
        card.insert("agentSessionId".into(), json!("abcd1234"));
        let res = read_pane_context_tokens_and_mtime(&tmp, Path::new("/proc"), "gemini", "gemini_jsonl", &card);
        assert_eq!(res.map(|(t, _)| t), Some(172_500));
        let _ = fs::remove_dir_all(&tmp);
    }

    #[test]
    fn guard_health_marks_claude_cold_cache_after_5_min() {
        let state = ContextGuardState::default();
        let now = 1_800_000_000u64;
        let _ = state.observe_pane_with_activity(
            "app", "%1", "App", "claude", "opus", 165_000, 220_000, 350_000, now - 720,
        );
        let _ = state.observe_pane_with_activity(
            "app", "%2", "App", "agy", "neon", 165_000, 220_000, 350_000, now - 720,
        );
        let snap = state.health_snapshot(now);
        let (t1, _, _, cold1, idle1) = snap[&("app".into(), "%1".into())];
        assert_eq!(t1, 165_000);
        assert!(cold1);
        assert_eq!(idle1, 12);
        let (_, _, _, cold2, _) = snap[&("app".into(), "%2".into())];
        assert!(!cold2);

        let gh = GuardHealth::compute_with_cache(165_000, 220_000, 350_000, false, true, true, 12);
        assert_eq!(gh.label, "165k · frío 12m");
        assert_eq!(gh.to_json()["coldCache"], true);
        assert_eq!(gh.to_json()["idleMinutes"], 12);
    }

    #[tokio::test]
    async fn cleanup_stale_ai_dry_run_filters_by_tokens_idle_and_protects_local() {
        let dir = std::env::temp_dir().join(format!("comandos-stale-ai-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        let hooks = dir.join(".claude/hooks");
        fs::create_dir_all(&hooks).unwrap();
        let opts = NativeOptions::for_home(&dir, hooks.join("app-state.sqlite3"));
        let native = Arc::new(Native::new(opts));
        let now = now_epoch_secs();
        let _ = native.context_guard.observe_pane_with_activity(
            "local", "%1", "local", "claude", "opus", 260_000, 120_000, 175_000, now - 7200,
        );
        let _ = native.context_guard.observe_pane_with_activity(
            "demo-old", "%2", "DemoOld", "claude", "opus", 240_000, 120_000, 175_000, now - 5400,
        );
        let _ = native.context_guard.observe_pane_with_activity(
            "demo-fresh", "%3", "DemoFresh", "claude", "opus", 240_000, 120_000, 175_000, now - 300,
        );

        let req = test_post(
            "/api/sessions/cleanup-stale-ai",
            json!({"minTokens": 200000, "minIdleMinutes": 60, "dryRun": true}),
        );
        let Ok(rep) = answer(&native, ContextGuardRoute::CleanupStaleAi, &req).await else {
            panic!("cleanup-stale-ai failed");
        };
        assert_eq!(rep.status, StatusCode::OK);
        let crate::ReplyBody::Bytes(bytes) = rep.body else {
            panic!("expected bytes");
        };
        let body: Value = serde_json::from_slice(&bytes).unwrap();
        assert_eq!(body["ok"], true);
        assert_eq!(body["dryRun"], true);
        assert_eq!(body["count"], 1);
        assert_eq!(body["candidates"][0]["session"], "demo-old");
        assert_eq!(body["candidates"][0]["coldCache"], true);

        native.shutdown().await;
        let _ = fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn hub_approval_request_status_and_decide_flow() {
        let dir = std::env::temp_dir().join(format!("comandos-hub-appr-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        let hooks = dir.join(".claude/hooks");
        fs::create_dir_all(&hooks).unwrap();
        let spy = Arc::new(SpyNotify::new());
        let mut opts = NativeOptions::for_home(&dir, hooks.join("app-state.sqlite3"));
        opts.notifyd = spy.clone();
        let native = Arc::new(Native::new(opts));

        // 1. Request approval -> emits hub_approval to notifyd
        let req = test_post(
            "/api/hub/approval-request",
            json!({
                "server": "whatsapp",
                "tool": "send_message",
                "preview": "Para: +15550100123 · Mensaje de prueba",
                "ttlSecs": 60
            }),
        );
        let Ok(rep) = answer(&native, ContextGuardRoute::HubApprovalRequest, &req).await else {
            panic!("approval-request failed");
        };
        assert_eq!(rep.status, StatusCode::OK);
        let crate::ReplyBody::Bytes(b) = rep.body else { panic!() };
        let body: Value = serde_json::from_slice(&b).unwrap();
        let id = body["id"].as_str().unwrap().to_owned();
        assert_eq!(body["status"], "pending");
        let posts = spy.take();
        assert_eq!(posts.len(), 1);
        assert_eq!(posts[0]["kind"], "hub_approval");
        assert_eq!(posts[0]["eventId"], id);

        // Verify hub_approval normalizes cleanly in comandos-core (fixes kind desconocido)
        let norm = comandos_core::event::normalize(
            &json!({"kind": "hub_approval", "source": "dash"}),
            1_700_000_000_000,
            "ev-hub-1",
        );
        assert!(norm.is_ok(), "hub_approval must be a valid event kind: {norm:?}");
        let cls = comandos_core::notifications::classify(&json!({"kind": "hub_approval"}));
        assert_eq!(cls["category"], "attention");
        assert_eq!(cls["cue"], "permission");
        assert_eq!(cls["needsHuman"], true);

        // Verify inline chat lookup sees pending approval before decide
        let inline = pending_hub_approval_for_pane("demo", "%99").expect("unattributed pending approval");
        assert_eq!(inline["id"], id);
        assert_eq!(inline["actionLabel"], "Enviar ahora");

        // 2. Poll status -> pending
        let get_req = Request {
            method: Method::GET,
            target: format!("/api/hub/approval-status?id={id}"),
            peer: SocketAddr::from((Ipv4Addr::LOCALHOST, 0)),
            headers: Vec::new(),
            body: Bytes::new(),
            data: None,
            internal_producer: false,
        };
        let Ok(st_rep) = answer(&native, ContextGuardRoute::HubApprovalStatus, &get_req).await else {
            panic!("status failed");
        };
        let crate::ReplyBody::Bytes(sb) = st_rep.body else { panic!() };
        assert_eq!(serde_json::from_slice::<Value>(&sb).unwrap()["status"], "pending");

        // 3. User clicks Approve -> status becomes approved and inline lookup clears
        let dec_req = test_post("/api/hub/approval-decide", json!({"id": id, "decision": "approve"}));
        let Ok(dec_rep) = answer(&native, ContextGuardRoute::HubApprovalDecide, &dec_req).await else {
            panic!("decide failed");
        };
        assert_eq!(dec_rep.status, StatusCode::OK);
        assert!(pending_hub_approval_for_pane("demo", "%99").is_none());
        let Ok(st_rep2) = answer(&native, ContextGuardRoute::HubApprovalStatus, &get_req).await else {
            panic!("status 2 failed");
        };
        let crate::ReplyBody::Bytes(sb2) = st_rep2.body else { panic!() };
        assert_eq!(serde_json::from_slice::<Value>(&sb2).unwrap()["status"], "approved");

        native.shutdown().await;
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn sleep_guard_is_disabled_by_default_in_annotate_guard_health() {
        assert!(
            !sleep_guard_enabled(),
            "sleep guard must be off by default so benign sleep commands never open handoff modals"
        );
        let dir = temp_dir("sleep-off");
        let p100 = dir.join("100");
        let p200 = dir.join("200");
        fs::create_dir_all(&p100).unwrap();
        fs::create_dir_all(&p200).unwrap();
        fs::write(p100.join("stat"), "100 (bash) S 1 100 100 0 -1 0\n").unwrap();
        fs::write(p200.join("stat"), "200 (sleep) S 100 100 100 0 -1 0\n").unwrap();

        let mut items = vec![json!({
            "alive": true,
            "session": "demo",
            "pane": "%1",
            "contextTokens": 42000
        })];
        let mut models = json!({"demo": {"panes": [{"pane": "%1"}]}});
        let mut pane_pids = HashMap::new();
        pane_pids.insert(("demo".into(), "%1".into()), 100);
        let tokens_map = HashMap::new();

        annotate_guard_health(&mut items, &mut models, &dir, &pane_pids, &tokens_map);
        assert_eq!(items[0]["guardHealth"]["sleepActive"], false);
        assert_eq!(items[0]["guardHealth"]["status"], "ok");
        assert_eq!(models["demo"]["panes"][0]["guardHealth"]["sleepActive"], false);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn jsonl_token_cache_hits_on_unchanged_file_and_invalidates_on_append() {
        let dir = temp_dir("jsonl-cache");
        let p = dir.join("transcript.jsonl");
        let line1 = "{\"message\":{\"usage\":{\"input_tokens\":12000,\"cache_read_input_tokens\":3000}}}\n";
        fs::write(&p, line1).unwrap();
        assert_eq!(read_jsonl_tokens_progressive(&p), Some(15000));
        // Second call hits cache with identical result
        assert_eq!(read_jsonl_tokens_progressive(&p), Some(15000));
        // Appending a new turn changes len (and mtime) -> cache invalidates immediately
        let line2 = "{\"message\":{\"usage\":{\"input_tokens\":40000,\"cache_read_input_tokens\":5000}}}\n";
        let mut f = fs::OpenOptions::new().append(true).open(&p).unwrap();
        f.write_all(line2.as_bytes()).unwrap();
        f.flush().unwrap();
        assert_eq!(read_jsonl_tokens_progressive(&p), Some(45000));
        let _ = fs::remove_dir_all(&dir);
    }
}
