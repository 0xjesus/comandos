//! Handoff job of a pane (`POST /api/session/handoff-terminate` with `async: true`,
//! `GET /api/session/handoff-status` and `handoffJobs` of `/session-feed`): the model, the
//! merge rules and the HTML of the progress strip.
//!
//! Pure and host-testable. The wasm glue (`comandos-web` `session_feed`) owns the POST, the
//! single status timer and the DOM; the remote/web view and the Flutter client read the same
//! job, so every surface of a pane shows the same step and the same buttons.
//!
//! Rules that must not drift between clients:
//! - `handoffJobs` absent (old server) is an empty list; a 200 without `job` is a final,
//!   synchronous result.
//! - «Forzar» exists only for `code == "busy_children"`. Any other refusal is shown as the
//!   server wrote it.
//! - Per job the highest `seq` wins; a different job on the same pane wins when it started later.
use crate::escape::text as esc;
use serde_json::Value;

/// Most steps a strip draws (the contract sends up to 7).
const MAX_PHASES: usize = 12;
/// Most surviving processes a strip lists.
const MAX_SURVIVORS: usize = 8;
/// Consecutive feeds that may omit a job before it is dropped here (a feed requested
/// before the job existed can still be on its way).
const FEED_MISSES: u8 = 2;

fn s(v: &Value, k: &str) -> String {
    v.get(k)
        .and_then(Value::as_str)
        .unwrap_or_default()
        .trim()
        .to_owned()
}
fn strings(v: &Value, k: &str, max: usize) -> Vec<String> {
    v.get(k)
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter_map(Value::as_str)
        .map(str::trim)
        .filter(|x| !x.is_empty())
        .take(max)
        .map(str::to_owned)
        .collect()
}

/// Why a job stopped: the server's own words (`message`) and the step that failed.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct JobError {
    pub code: String,
    pub message: String,
    pub phase: String,
}

#[derive(Clone, Debug, Default, PartialEq)]
pub struct HandoffJob {
    /// Empty for the local placeholder shown while the POST is on its way.
    pub id: String,
    /// `handoff` or `exit`.
    pub kind: String,
    pub session: String,
    pub pane: String,
    pub phase: String,
    /// The exact steps to draw for this job, in order.
    pub phases: Vec<String>,
    /// 1-based index of `phase` in `phases`; on error, the step that failed. 0: unknown.
    pub step: u32,
    pub seq: u64,
    pub started_at_ms: f64,
    pub detail: String,
    /// Processes kept alive on purpose (dev servers the agent started).
    pub survivors: Vec<String>,
    pub delivery: String,
    pub error: Option<JobError>,
    /// On error: subset of `retry`, `force_close`, `dismiss`.
    pub actions: Vec<String>,
}

impl HandoffJob {
    /// One `job` of the contract. `None` when it is not a job (null, another shape).
    pub fn parse(v: &Value) -> Option<Self> {
        if !v.is_object() {
            return None;
        }
        let (id, session, pane, phase) = (s(v, "id"), s(v, "session"), s(v, "pane"), s(v, "phase"));
        if id.is_empty() || session.is_empty() || pane.is_empty() || phase.is_empty() {
            return None;
        }
        let phases = strings(v, "phases", MAX_PHASES);
        let mut error = match v.get("error") {
            Some(e) if e.is_object() => Some(JobError {
                code: s(e, "code"),
                message: s(e, "message"),
                phase: s(e, "phase"),
            }),
            Some(Value::String(m)) if !m.trim().is_empty() => Some(JobError {
                message: m.trim().to_owned(),
                ..JobError::default()
            }),
            _ => None,
        };
        if phase == "error" && error.is_none() {
            error = Some(JobError::default());
        }
        let at = |name: &str| phases.iter().position(|p| p == name).map(|i| i as u32 + 1);
        let step = match v.get("step").and_then(Value::as_u64) {
            Some(n) if n >= 1 && n <= phases.len() as u64 => n as u32,
            _ => at(&phase)
                .or_else(|| error.as_ref().and_then(|e| at(&e.phase)))
                .unwrap_or(0),
        };
        let kind = s(v, "kind");
        Some(Self {
            id,
            kind: if kind.is_empty() {
                "handoff".into()
            } else {
                kind
            },
            session,
            pane,
            phase,
            phases,
            step,
            seq: v.get("seq").and_then(Value::as_u64).unwrap_or(0),
            started_at_ms: v
                .get("startedAtMs")
                .and_then(Value::as_f64)
                .filter(|f| f.is_finite())
                .unwrap_or(0.0),
            detail: s(v, "detail"),
            survivors: strings(v, "survivors", MAX_SURVIVORS),
            delivery: s(v, "delivery"),
            error,
            actions: strings(v, "actions", 4),
        })
    }

    /// What a pane shows from the click until the server answers with its job.
    pub fn local(session: &str, pane: &str, kind: &str) -> Self {
        Self {
            kind: kind.to_owned(),
            session: session.to_owned(),
            pane: pane.to_owned(),
            phase: "preparing".into(),
            ..Self::default()
        }
    }

    pub fn key(&self) -> String {
        format!("{}|{}", self.session, self.pane)
    }
    pub fn is_local(&self) -> bool {
        self.id.is_empty()
    }
    pub fn is_error(&self) -> bool {
        self.phase == "error"
    }
    pub fn is_done(&self) -> bool {
        self.phase == "done"
    }
    /// `done` and `error` are the only terminal phases.
    pub fn is_active(&self) -> bool {
        !self.is_done() && !self.is_error()
    }
    /// The server offered this action for the job in error.
    pub fn allows(&self, action: &str) -> bool {
        self.is_error() && self.actions.iter().any(|a| a == action)
    }
    fn title(&self, en: bool) -> &'static str {
        match (self.kind == "exit", en) {
            (true, true) => "End session",
            (true, false) => "Terminar sesión",
            _ => "Handoff",
        }
    }
}

/// The text of a phase (contract table). `None` for a phase this client does not know.
pub fn phase_label(phase: &str, en: bool) -> Option<&'static str> {
    let (es, english) = match phase {
        "preparing" => ("Preparando", "Preparing"),
        "saving" => ("Guardando handoff", "Saving handoff"),
        "closing" => ("Cerrando sesión anterior", "Closing previous session"),
        "cleaning" => ("Limpiando procesos", "Cleaning up processes"),
        "starting" => ("Iniciando sesión 0k", "Starting 0k session"),
        "sending" => ("Enviando handoff", "Sending handoff"),
        "done" => ("Listo", "Done"),
        "error" => ("Error", "Error"),
        _ => return None,
    };
    Some(if en { english } else { es })
}

fn label_or_raw(phase: &str, en: bool) -> String {
    phase_label(phase, en)
        .map(str::to_owned)
        .unwrap_or_else(|| phase.to_owned())
}

/// One line for the job: «Handoff · paso 3 de 7 · Cerrando sesión anterior».
pub fn progress_text(job: &HandoffJob, en: bool) -> String {
    let title = job.title(en);
    let steps = job.phases.len();
    if job.is_error() {
        let failed = job
            .error
            .as_ref()
            .map(|e| e.phase.as_str())
            .filter(|p| !p.is_empty() && *p != "error")
            .map(|p| label_or_raw(p, en));
        let at = if job.step > 0 && steps > 0 {
            if en {
                format!(" at step {} of {steps}", job.step)
            } else {
                format!(" en el paso {} de {steps}", job.step)
            }
        } else {
            String::new()
        };
        return match failed {
            Some(f) => format!("{title} · Error{at} ({f})"),
            None => format!("{title} · Error{at}"),
        };
    }
    if job.is_done() && job.delivery == "unconfirmed" {
        return if en {
            format!("{title} · Done, delivery unconfirmed")
        } else {
            format!("{title} · Listo, entrega sin confirmar")
        };
    }
    let label = label_or_raw(&job.phase, en);
    if job.is_active() && job.step > 0 && steps > 0 {
        if en {
            format!("{title} · step {} of {steps} · {label}", job.step)
        } else {
            format!("{title} · paso {} de {steps} · {label}", job.step)
        }
    } else {
        format!("{title} · {label}")
    }
}

/// The cause of a job in error, as the server wrote it.
pub fn error_message(job: &HandoffJob, en: bool) -> String {
    job.error
        .as_ref()
        .map(|e| e.message.as_str())
        .filter(|m| !m.is_empty())
        .map(str::to_owned)
        .unwrap_or_else(|| {
            if en {
                "The server gave no cause.".into()
            } else {
                "El servidor no indicó la causa.".into()
            }
        })
}

/// The line the chat popover shows for the pane's job, and whether it is an error.
pub fn status_line(job: &HandoffJob, en: bool) -> (String, bool) {
    if job.is_error() {
        (
            format!("{}: {}", progress_text(job, en), error_message(job, en)),
            true,
        )
    } else {
        (progress_text(job, en), false)
    }
}

fn survivors_line(job: &HandoffJob, en: bool) -> String {
    if job.survivors.is_empty() {
        return String::new();
    }
    let list = job.survivors.join(", ");
    if en {
        format!("Still running: {list}")
    } else {
        format!("Siguen vivos: {list}")
    }
}

fn steps_html(job: &HandoffJob) -> String {
    if job.phases.is_empty() {
        return String::new();
    }
    let mut out = String::from("<span class=\"cc-hj-steps\" aria-hidden=\"true\">");
    for i in 1..=job.phases.len() as u32 {
        let class = if job.is_done() || (job.step > 0 && i < job.step) {
            "ok"
        } else if i == job.step && job.is_error() {
            "bad"
        } else if i == job.step {
            "on"
        } else {
            ""
        };
        out.push_str("<i class=\"");
        out.push_str(class);
        out.push_str("\"></i>");
    }
    out.push_str("</span>");
    out
}

/// The progress strip of a pane's job: steps, phase text, `detail`, survivors and, on
/// error, the literal cause with `Reintentar`, `Forzar cierre` (only when the server
/// offers it) and `Cerrar aviso`. `busy`: an action of this strip is on its way.
pub fn strip_html(job: &HandoffJob, busy: bool, en: bool) -> String {
    let unconfirmed = job.is_done() && job.delivery == "unconfirmed";
    let state = if job.is_error() {
        "err"
    } else if unconfirmed {
        // Not a clean success: the new session is up, the handoff may not have reached it.
        "done warn"
    } else if job.is_done() {
        "done"
    } else {
        "run"
    };
    let off = if busy { " disabled" } else { "" };
    let target = format!(
        "data-session=\"{}\" data-pane=\"{}\" data-job=\"{}\"",
        esc(&job.session),
        esc(&job.pane),
        esc(&job.id)
    );
    let button = |action: &str, class: &str, es: &str, english: &str| {
        format!(
            "<button type=\"button\" class=\"cc-pg-btn{class}\" data-hj-action=\"{action}\" {target}{off}>{}</button>",
            if en { english } else { es }
        )
    };
    let mut acts = String::new();
    if job.is_error() {
        if job.allows("retry") {
            acts.push_str(&button("retry", " pri", "Reintentar", "Retry"));
        }
        if job.allows("force_close") {
            acts.push_str(&button(
                "force_close",
                " dng",
                "Forzar cierre",
                "Force close",
            ));
        }
        acts.push_str(&button("dismiss", "", "Cerrar aviso", "Dismiss"));
    } else if job.is_done() {
        acts.push_str(&button("hide", "", "Cerrar aviso", "Dismiss"));
    }
    let acts = if acts.is_empty() {
        String::new()
    } else {
        format!("<div class=\"cc-pg-acts\">{acts}</div>")
    };
    let mut notes = String::new();
    for note in [job.detail.clone(), survivors_line(job, en)] {
        if !note.is_empty() {
            notes.push_str("<div class=\"cc-hj-note\">");
            notes.push_str(&esc(&note));
            notes.push_str("</div>");
        }
    }
    if unconfirmed {
        notes.push_str("<div class=\"cc-hj-note warn\" role=\"alert\">");
        notes.push_str(if en {
            "The new session started, but the handoff delivery could not be confirmed."
        } else {
            "La sesión nueva arrancó, pero no se pudo confirmar la entrega del handoff."
        });
        notes.push_str("</div>");
    }
    let cause = if job.is_error() {
        format!(
            "<div class=\"cc-pg-status err\" role=\"alert\">{}</div>",
            esc(&error_message(job, en))
        )
    } else {
        String::new()
    };
    format!(
        "<div class=\"cc-pg-strip cc-hj {state}\" role=\"status\" data-hj-key=\"{}\">\
           <div class=\"cc-pg-strip-row\">\
             {}\
             <span class=\"cc-pg-txt\" title=\"{text}\">{text}</span>\
             {acts}\
           </div>\
           {notes}\
           {cause}\
         </div>",
        esc(&job.key()),
        steps_html(job),
        text = esc(&progress_text(job, en)),
    )
}

/// The agent has tasks running (`409 busy_children`): the only refusal that can be forced.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct ForceOffer {
    pub session: String,
    pub pane: String,
    /// The server's own words.
    pub message: String,
    pub children: Vec<String>,
}

impl ForceOffer {
    pub fn key(&self) -> String {
        format!("{}|{}", self.session, self.pane)
    }
    /// The refusal and the tasks it names, in one text.
    pub fn text(&self, en: bool) -> String {
        let message = if !self.message.is_empty() {
            self.message.clone()
        } else if en {
            "The agent has tasks running.".into()
        } else {
            "El agente tiene tareas en curso.".into()
        };
        // The server usually names the tasks in its message already.
        let missing: Vec<&str> = self
            .children
            .iter()
            .map(String::as_str)
            .filter(|c| !message.contains(c))
            .collect();
        if missing.is_empty() {
            message
        } else if en {
            format!("{message} Running: {}", missing.join(", "))
        } else {
            format!("{message} En curso: {}", missing.join(", "))
        }
    }
}

/// The strip that offers «Forzar handoff» after a `busy_children` refusal.
pub fn force_offer_html(offer: &ForceOffer, busy: bool, en: bool) -> String {
    let off = if busy { " disabled" } else { "" };
    let target = format!(
        "data-session=\"{}\" data-pane=\"{}\"",
        esc(&offer.session),
        esc(&offer.pane)
    );
    let (force, cancel, title) = if en {
        ("Force handoff", "Cancel", "Handoff · tasks running")
    } else {
        (
            "Forzar handoff",
            "Cancelar",
            "Handoff · hay tareas en curso",
        )
    };
    format!(
        "<div class=\"cc-pg-strip cc-hj err\" role=\"status\" data-hj-key=\"{}\">\
           <div class=\"cc-pg-strip-row\">\
             <span class=\"cc-pg-txt\" title=\"{title}\">{title}</span>\
             <div class=\"cc-pg-acts\">\
               <button type=\"button\" class=\"cc-pg-btn dng\" data-hj-action=\"force\" {target}{off}>{force}</button>\
               <button type=\"button\" class=\"cc-pg-btn\" data-hj-action=\"cancel-force\" {target}{off}>{cancel}</button>\
             </div>\
           </div>\
           <div class=\"cc-pg-status err\" role=\"alert\">{}</div>\
         </div>",
        esc(&offer.key()),
        esc(&offer.text(en)),
    )
}

/// A literal message for a pane that has no alert strip to carry it (a refusal, a result).
pub fn notice_html(message: &str, is_err: bool) -> String {
    if message.is_empty() {
        return String::new();
    }
    format!(
        "<div class=\"cc-pg-strip cc-hj {}\"><div class=\"cc-pg-status{}\" role=\"status\">{}</div></div>",
        if is_err { "err" } else { "done" },
        if is_err { " err" } else { "" },
        esc(message)
    )
}

/// `handoffJobs` of the feed. Absent, null or another shape (old server): empty.
pub fn parse_list(v: Option<&Value>) -> Vec<HandoffJob> {
    v.and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter_map(HandoffJob::parse)
        .collect()
}

/// Whether `incoming` replaces `current` on the same pane.
pub fn supersedes(current: &HandoffJob, incoming: &HandoffJob) -> bool {
    if current.is_local() {
        return !incoming.is_local();
    }
    if incoming.is_local() {
        return false;
    }
    if incoming.id == current.id {
        incoming.seq > current.seq
    } else {
        incoming.started_at_ms >= current.started_at_ms
    }
}

#[derive(Clone, Debug)]
struct Slot {
    job: HandoffJob,
    misses: u8,
}

/// The jobs this page knows, one per pane (`session|pane`). A handful at most.
#[derive(Clone, Debug, Default)]
pub struct Jobs {
    slots: Vec<Slot>,
}

impl Jobs {
    pub fn is_empty(&self) -> bool {
        self.slots.is_empty()
    }
    pub fn get(&self, session: &str, pane: &str) -> Option<&HandoffJob> {
        self.slots
            .iter()
            .map(|s| &s.job)
            .find(|j| j.session == session && j.pane == pane)
    }
    /// The job a pane shows. Without a pane (a session whose splits are not known here):
    /// the session's job, an unfinished one first.
    pub fn for_pane(&self, session: &str, pane: Option<&str>) -> Option<&HandoffJob> {
        match pane.filter(|p| !p.is_empty()) {
            Some(p) => self.get(session, p),
            None => {
                let mut of_session = self
                    .slots
                    .iter()
                    .map(|s| &s.job)
                    .filter(|j| j.session == session);
                let first = of_session.next()?;
                if first.is_active() {
                    return Some(first);
                }
                of_session.find(|j| j.is_active()).or(Some(first))
            }
        }
    }
    /// Merges one job (a POST answer, a status poll). `true` when the list changed.
    pub fn upsert(&mut self, job: HandoffJob) -> bool {
        match self
            .slots
            .iter_mut()
            .find(|s| s.job.session == job.session && s.job.pane == job.pane)
        {
            Some(slot) => {
                slot.misses = 0;
                if supersedes(&slot.job, &job) && slot.job != job {
                    slot.job = job;
                    true
                } else {
                    false
                }
            }
            None => {
                self.slots.push(Slot { job, misses: 0 });
                true
            }
        }
    }
    /// The server no longer has a job for the pane (`job: null`, dismissed).
    pub fn remove(&mut self, session: &str, pane: &str) -> bool {
        let before = self.slots.len();
        self.slots
            .retain(|s| !(s.job.session == session && s.job.pane == pane));
        self.slots.len() != before
    }
    /// The POST ended without a server job: drops the placeholder, never a real job.
    pub fn remove_local(&mut self, session: &str, pane: &str) -> bool {
        let before = self.slots.len();
        self.slots
            .retain(|s| !(s.job.is_local() && s.job.session == session && s.job.pane == pane));
        self.slots.len() != before
    }
    /// A feed arrived: merges its jobs and drops the ones it stopped listing (expired,
    /// dismissed elsewhere, pane gone). Placeholders stay: their POST is still out.
    pub fn merge_feed(&mut self, feed: &[HandoffJob]) -> bool {
        let mut changed = false;
        for slot in &mut self.slots {
            if slot.job.is_local() {
                continue;
            }
            let listed = feed
                .iter()
                .any(|j| j.session == slot.job.session && j.pane == slot.job.pane);
            slot.misses = if listed {
                0
            } else {
                slot.misses.saturating_add(1)
            };
        }
        let before = self.slots.len();
        self.slots.retain(|s| s.misses < FEED_MISSES);
        changed |= self.slots.len() != before;
        for job in feed {
            changed |= self.upsert(job.clone());
        }
        changed
    }
    /// Panes of `session` with a server job still running: the only ones worth polling.
    pub fn active_panes(&self, session: &str) -> Vec<String> {
        self.slots
            .iter()
            .map(|s| &s.job)
            .filter(|j| j.session == session && !j.is_local() && j.is_active())
            .map(|j| j.pane.clone())
            .collect()
    }
}

/// What the server answered to a handoff POST (start, `retry`, `force_close`, `dismiss`).
#[derive(Clone, Debug, PartialEq)]
pub enum Reply {
    /// A job to follow (202, `attached`, `alreadyDone`, or a synchronous result with `job`).
    Job(Box<HandoffJob>),
    /// Final and nothing to follow: an old server (200 without `job`) or a dismissed job.
    Final,
    /// `busy_children`: the only refusal that offers «Forzar».
    Busy {
        message: String,
        children: Vec<String>,
    },
    /// Any other refusal: the server's own words, never «Forzar».
    Refused { code: String, message: String },
}

/// The refusal text of a body (`error`, else `detail`/`message`); empty when it has none.
pub fn refusal_text(body: &Value) -> String {
    ["error", "detail", "message"]
        .iter()
        .map(|k| s(body, k))
        .find(|m| !m.is_empty())
        .unwrap_or_default()
}

/// Whether a refusal may be retried with `force: true`: only `busy_children`.
pub fn offers_force(body: &Value) -> bool {
    body.get("ok").and_then(Value::as_bool) != Some(true) && s(body, "code") == "busy_children"
}

/// Reads the answer of `POST /api/session/handoff-terminate`.
pub fn classify_reply(status: u16, body: &Value) -> Reply {
    let ok = (200..300).contains(&status) && body.get("ok").and_then(Value::as_bool) == Some(true);
    let job = body.get("job").and_then(HandoffJob::parse);
    if ok {
        return match job {
            Some(job) => Reply::Job(Box::new(job)),
            None => Reply::Final,
        };
    }
    if offers_force(body) {
        return Reply::Busy {
            message: refusal_text(body),
            children: strings(body, "activeChildren", MAX_SURVIVORS),
        };
    }
    // A synchronous failure that left its job in error: the strip shows it with its actions.
    if let Some(job) = job.filter(HandoffJob::is_error) {
        return Reply::Job(Box::new(job));
    }
    Reply::Refused {
        code: s(body, "code"),
        message: refusal_text(body),
    }
}

/// `POST /api/session/exit-pane`: done only with a 2xx whose body says `ok: true`
/// (502 `agent_stuck` and 409 `handoff_in_progress` carry `ok: false`). `Err` is the
/// server's own text, empty when it gave none.
pub fn exit_result(status: u16, body: &Value) -> Result<(), String> {
    if (200..300).contains(&status) && body.get("ok").and_then(Value::as_bool) == Some(true) {
        Ok(())
    } else {
        Err(refusal_text(body))
    }
}

#[cfg(test)]
#[allow(clippy::unwrap_used, clippy::indexing_slicing)]
mod tests {
    use super::*;
    use serde_json::json;

    fn job(phase: &str, step: u64, seq: u64) -> Value {
        json!({
            "id": "term-r54-p127-1798060618609", "kind": "handoff", "session": "term-r54",
            "pane": "%127", "phase": phase,
            "phases": ["preparing","saving","closing","cleaning","starting","sending","done"],
            "step": step, "steps": 7, "seq": seq, "startedAtMs": 1_798_060_618_609_u64,
            "phaseAtMs": 1_798_060_620_100_u64, "harness": "agy", "reopen": true, "force": false,
            "handoffId": "", "handoffPath": "", "detail": "esperando a que agy salga",
            "survivors": ["pnpm dev (12345)"], "delivery": null, "closed": false,
            "reopened": false, "error": null, "actions": []
        })
    }
    fn failed() -> Value {
        let mut v = job("error", 4, 20);
        v["error"] = json!({"code":"agent_stuck","message":"El agente <agy> no cerró tras SIGKILL","phase":"cleaning"});
        v["actions"] = json!(["retry", "force_close", "dismiss"]);
        v
    }

    #[test]
    fn parses_the_contract_job_and_rejects_other_shapes() {
        let j = HandoffJob::parse(&job("closing", 3, 12)).unwrap();
        assert_eq!(j.key(), "term-r54|%127");
        assert_eq!((j.step, j.phases.len(), j.seq), (3, 7, 12));
        assert_eq!(j.detail, "esperando a que agy salga");
        assert_eq!(j.survivors, ["pnpm dev (12345)"]);
        assert!(j.is_active() && !j.is_local() && j.error.is_none());
        assert_eq!(j.delivery, "", "null delivery");
        for bad in [
            json!(null),
            json!("job"),
            json!({}),
            json!({"id":"x","session":"s","pane":"%1"}),
            json!({"id":"","session":"s","pane":"%1","phase":"saving"}),
            json!({"id":"x","session":"s","pane":"","phase":"saving"}),
        ] {
            assert!(HandoffJob::parse(&bad).is_none(), "{bad}");
        }
    }

    #[test]
    fn step_falls_back_to_the_position_of_the_phase() {
        let mut v = job("cleaning", 0, 1);
        assert_eq!(HandoffJob::parse(&v).unwrap().step, 4);
        v["step"] = json!(99);
        assert_eq!(HandoffJob::parse(&v).unwrap().step, 4, "out of range");
        // On error without `step`, the failed phase gives it.
        let mut e = failed();
        e.as_object_mut().unwrap().remove("step");
        assert_eq!(HandoffJob::parse(&e).unwrap().step, 4);
        // A short job (exit, or without reopening) keeps its own list.
        let short = json!({"id":"e1","kind":"exit","session":"s","pane":"%2","phase":"closing",
            "phases":["preparing","closing","cleaning","done"]});
        let j = HandoffJob::parse(&short).unwrap();
        assert_eq!((j.step, j.phases.len()), (2, 4));
        assert_eq!(
            progress_text(&j, false),
            "Terminar sesión · paso 2 de 4 · Cerrando sesión anterior"
        );
    }

    #[test]
    fn phase_texts_follow_the_contract_table() {
        for (phase, es) in [
            ("preparing", "Preparando"),
            ("saving", "Guardando handoff"),
            ("closing", "Cerrando sesión anterior"),
            ("cleaning", "Limpiando procesos"),
            ("starting", "Iniciando sesión 0k"),
            ("sending", "Enviando handoff"),
            ("done", "Listo"),
            ("error", "Error"),
        ] {
            assert_eq!(phase_label(phase, false), Some(es), "{phase}");
            assert!(phase_label(phase, true).is_some(), "{phase}");
        }
        assert_eq!(phase_label("warming", false), None);
        // An unknown phase from a newer server is shown as it came and counts as running.
        let j = HandoffJob::parse(&job("warming", 0, 1)).unwrap();
        assert!(j.is_active());
        assert_eq!(progress_text(&j, false), "Handoff · warming");
    }

    #[test]
    fn handoff_jobs_absent_or_malformed_is_an_empty_list() {
        assert!(parse_list(None).is_empty(), "old server");
        assert!(parse_list(Some(&json!(null))).is_empty());
        assert!(parse_list(Some(&json!({"a":1}))).is_empty());
        let list = parse_list(Some(
            &json!([job("saving", 2, 3), null, {"id":"x"}, failed()]),
        ));
        assert_eq!(list.len(), 2, "entries that are not jobs are dropped");
        assert!(list[1].is_error());
    }

    #[test]
    fn force_is_offered_only_for_busy_children() {
        let busy = json!({"ok":false,"error":"El agente tiene tareas activas: cargo build",
            "code":"busy_children","busy":true,"activeChildren":["cargo build (4242)"]});
        assert!(offers_force(&busy));
        assert_eq!(
            classify_reply(409, &busy),
            Reply::Busy {
                message: "El agente tiene tareas activas: cargo build".into(),
                children: vec!["cargo build (4242)".into()],
            }
        );
        // Every other 409 of the contract is a literal refusal, never «Forzar».
        for code in [
            "pane_moved",
            "no_agent",
            "agent_not_foreground",
            "operation_in_progress",
            "unknown_harness",
            "job_not_found",
            "handoff_in_progress",
            "tmux_unavailable",
            "",
        ] {
            let body = json!({"ok":false,"error":format!("rechazo: {code}."),"code":code});
            assert!(!offers_force(&body), "{code}");
            assert_eq!(
                classify_reply(409, &body),
                Reply::Refused {
                    code: code.into(),
                    message: format!("rechazo: {code}.")
                },
                "{code}"
            );
        }
        // The old «busy: true» flag without the code is not enough.
        assert!(!offers_force(&json!({"ok":false,"busy":true,"error":"x"})));
        // A 409 without a body (proxy, old server) is not forced either.
        assert_eq!(
            classify_reply(409, &json!({})),
            Reply::Refused {
                code: String::new(),
                message: String::new()
            }
        );
        assert!(!offers_force(&json!({"ok":true,"code":"busy_children"})));
    }

    #[test]
    fn replies_with_a_job_are_followed_and_the_old_shape_is_final() {
        let accepted = json!({"ok":true,"job":job("preparing", 1, 1),"attached":false});
        assert!(matches!(classify_reply(202, &accepted), Reply::Job(j) if j.phase == "preparing"));
        let attached = json!({"ok":true,"job":job("closing", 3, 9),"attached":true});
        assert!(matches!(classify_reply(202, &attached), Reply::Job(j) if j.seq == 9));
        let already = json!({"ok":true,"alreadyDone":true,"job":job("done", 7, 30),
            "handoffId":"h","handoffPath":"/x.md","closed":true,"reopened":true});
        assert!(matches!(classify_reply(200, &already), Reply::Job(j) if j.is_done()));
        // Old server: 200 without `job` is the final, synchronous result.
        let old =
            json!({"ok":true,"handoffId":"h","handoffPath":"/x.md","closed":true,"reopened":true});
        assert_eq!(classify_reply(200, &old), Reply::Final);
        // Dismissed: `job: null`.
        assert_eq!(
            classify_reply(200, &json!({"ok":true,"job":null})),
            Reply::Final
        );
        // A synchronous failure that left a job in error is followed, with its actions.
        let sync_fail = json!({"ok":false,"error":"no cerró","code":"agent_stuck","job":failed()});
        assert!(matches!(classify_reply(502, &sync_fail), Reply::Job(j) if j.allows("retry")));
        // `ok` must be true in the body: a 200 that says otherwise is a refusal.
        assert_eq!(
            classify_reply(
                200,
                &json!({"ok":false,"error":"falló","code":"write_failed"})
            ),
            Reply::Refused {
                code: "write_failed".into(),
                message: "falló".into()
            }
        );
        assert!(matches!(
            classify_reply(200, &json!({})),
            Reply::Refused { .. }
        ));
        assert!(
            matches!(classify_reply(0, &json!({})), Reply::Refused { .. }),
            "network"
        );
    }

    #[test]
    fn exit_pane_needs_ok_true_in_the_body() {
        assert_eq!(exit_result(200, &json!({"ok":true,"exited":true})), Ok(()));
        assert_eq!(
            exit_result(
                502,
                &json!({"ok":false,"exited":false,"code":"agent_stuck","error":"El agente no cerró"})
            ),
            Err("El agente no cerró".into())
        );
        assert_eq!(
            exit_result(
                409,
                &json!({"ok":false,"code":"handoff_in_progress","error":"Hay un handoff en curso"})
            ),
            Err("Hay un handoff en curso".into())
        );
        // The status alone is not enough (the old client only looked at it).
        assert_eq!(
            exit_result(200, &json!({"ok":false,"error":"no salió"})),
            Err("no salió".into())
        );
        assert_eq!(exit_result(200, &json!({})), Err(String::new()));
        assert_eq!(exit_result(500, &json!({"ok":true})), Err(String::new()));
    }

    #[test]
    fn the_highest_seq_wins_and_a_later_job_replaces_an_older_one() {
        let mut jobs = Jobs::default();
        assert!(jobs.upsert(HandoffJob::local("term-r54", "%127", "handoff")));
        assert!(jobs.get("term-r54", "%127").unwrap().is_local());
        assert!(
            jobs.active_panes("term-r54").is_empty(),
            "a placeholder is not polled"
        );
        // The server's job replaces the placeholder; a placeholder never replaces a job.
        assert!(jobs.upsert(HandoffJob::parse(&job("saving", 2, 5)).unwrap()));
        assert!(!jobs.upsert(HandoffJob::local("term-r54", "%127", "handoff")));
        assert_eq!(jobs.active_panes("term-r54"), ["%127"]);
        assert!(jobs.active_panes("other").is_empty());
        // A late answer with a lower or equal `seq` changes nothing.
        assert!(!jobs.upsert(HandoffJob::parse(&job("preparing", 1, 4)).unwrap()));
        assert!(!jobs.upsert(HandoffJob::parse(&job("saving", 2, 5)).unwrap()));
        assert_eq!(jobs.get("term-r54", "%127").unwrap().phase, "saving");
        assert!(jobs.upsert(HandoffJob::parse(&job("done", 7, 30)).unwrap()));
        assert!(
            jobs.active_panes("term-r54").is_empty(),
            "terminal: nothing to poll"
        );
        // Another job on the same pane: the one that started later wins.
        let mut newer = job("preparing", 1, 1);
        newer["id"] = json!("term-r54-p127-1798060700000");
        newer["startedAtMs"] = json!(1_798_060_700_000_u64);
        assert!(jobs.upsert(HandoffJob::parse(&newer).unwrap()));
        assert!(
            !jobs.upsert(HandoffJob::parse(&job("done", 7, 99)).unwrap()),
            "older job"
        );
        assert_eq!(jobs.get("term-r54", "%127").unwrap().phase, "preparing");
        // `remove_local` never drops a real job.
        assert!(!jobs.remove_local("term-r54", "%127"));
        assert!(jobs.remove("term-r54", "%127"));
        assert!(jobs.is_empty());
    }

    #[test]
    fn a_feed_merges_its_jobs_and_drops_the_ones_it_stopped_listing() {
        let mut jobs = Jobs::default();
        let running = HandoffJob::parse(&job("closing", 3, 9)).unwrap();
        assert!(jobs.merge_feed(std::slice::from_ref(&running)));
        assert!(
            !jobs.merge_feed(std::slice::from_ref(&running)),
            "same feed: no repaint"
        );
        // The status poll went ahead of the feed: an older feed does not roll it back.
        assert!(jobs.upsert(HandoffJob::parse(&job("cleaning", 4, 11)).unwrap()));
        assert!(!jobs.merge_feed(std::slice::from_ref(&running)));
        assert_eq!(jobs.get("term-r54", "%127").unwrap().phase, "cleaning");
        // One feed without it may be a late one; the second drops it.
        assert!(!jobs.merge_feed(&[]));
        assert!(jobs.get("term-r54", "%127").is_some());
        assert!(jobs.merge_feed(&[]));
        assert!(jobs.is_empty());
        // A placeholder survives feeds: its POST is still out.
        jobs.upsert(HandoffJob::local("s", "%1", "exit"));
        for _ in 0..4 {
            assert!(!jobs.merge_feed(&[]));
        }
        assert!(jobs.get("s", "%1").is_some());
        assert!(jobs.remove_local("s", "%1"));
    }

    #[test]
    fn a_pane_only_sees_its_own_job() {
        let mut jobs = Jobs::default();
        let mut done = job("done", 7, 30);
        done["pane"] = json!("%1");
        jobs.upsert(HandoffJob::parse(&done).unwrap());
        jobs.upsert(HandoffJob::parse(&job("closing", 3, 9)).unwrap());
        assert_eq!(
            jobs.for_pane("term-r54", Some("%127")).unwrap().phase,
            "closing"
        );
        assert_eq!(jobs.for_pane("term-r54", Some("%1")).unwrap().phase, "done");
        assert!(
            jobs.for_pane("term-r54", Some("%9")).is_none(),
            "another split shows nothing"
        );
        assert!(jobs.for_pane("other", None).is_none());
        // Splits unknown here: the session's job, the unfinished one first.
        assert_eq!(jobs.for_pane("term-r54", None).unwrap().phase, "closing");
        assert_eq!(
            jobs.for_pane("term-r54", Some("")).unwrap().phase,
            "closing"
        );
    }

    #[test]
    fn the_strip_draws_steps_text_detail_and_survivors() {
        let j = HandoffJob::parse(&job("closing", 3, 12)).unwrap();
        let html = strip_html(&j, false, false);
        assert!(html.contains("cc-pg-strip cc-hj run"));
        assert!(html.contains("data-hj-key=\"term-r54|%127\""));
        assert_eq!(html.matches("<i class=").count(), 7, "one mark per phase");
        assert_eq!(html.matches("<i class=\"ok\">").count(), 2);
        assert_eq!(html.matches("<i class=\"on\">").count(), 1);
        assert!(html.contains("Handoff · paso 3 de 7 · Cerrando sesión anterior"));
        assert!(html.contains("esperando a que agy salga"));
        assert!(html.contains("Siguen vivos: pnpm dev (12345)"));
        assert!(!html.contains("<button"), "nothing to press while it runs");
        assert!(
            strip_html(&j, false, true)
                .contains("Handoff · step 3 of 7 · Closing previous session")
        );
        // The placeholder has no steps yet.
        let local = strip_html(&HandoffJob::local("s", "%1", "handoff"), false, false);
        assert!(local.contains("Handoff · Preparando") && !local.contains("cc-hj-steps"));
        // Done: every step filled, a local «Cerrar aviso».
        let d = HandoffJob::parse(&job("done", 7, 30)).unwrap();
        let done = strip_html(&d, false, false);
        assert!(done.contains("cc-hj done") && done.contains("Handoff · Listo"));
        assert_eq!(done.matches("<i class=\"ok\">").count(), 7);
        assert!(done.contains("data-hj-action=\"hide\"") && done.contains(">Cerrar aviso</button>"));
        assert!(!done.contains("warn"));
        assert!(html.contains("title=\"Handoff · paso 3 de 7 · Cerrando sesión anterior\""), "whole text on hover");
        // Delivery not confirmed: «Listo» is not shown as a clean success.
        let mut u = job("done", 7, 31);
        u["delivery"] = json!("unconfirmed");
        let unconfirmed = strip_html(&HandoffJob::parse(&u).unwrap(), false, false);
        assert!(unconfirmed.contains("cc-hj done warn"));
        assert!(unconfirmed.contains("Handoff · Listo, entrega sin confirmar"));
        assert!(unconfirmed.contains("cc-hj-note warn"));
        // 503 `tmux_unavailable` on exit-pane: literal, never done.
        assert_eq!(
            exit_result(503, &json!({"ok":false,"code":"tmux_unavailable","error":"tmux no responde"})),
            Err("tmux no responde".into())
        );
    }

    #[test]
    fn an_error_shows_the_literal_cause_and_only_the_offered_actions() {
        let j = HandoffJob::parse(&failed()).unwrap();
        let html = strip_html(&j, false, false);
        assert!(html.contains("cc-hj err"));
        assert!(html.contains("Handoff · Error en el paso 4 de 7 (Limpiando procesos)"));
        assert!(
            html.contains("El agente &lt;agy&gt; no cerró tras SIGKILL"),
            "literal and escaped"
        );
        assert_eq!(html.matches("<i class=\"bad\">").count(), 1);
        assert_eq!(html.matches("<i class=\"ok\">").count(), 3);
        for (action, label) in [
            ("retry", "Reintentar"),
            ("force_close", "Forzar cierre"),
            ("dismiss", "Cerrar aviso"),
        ] {
            assert!(
                html.contains(&format!("data-hj-action=\"{action}\"")),
                "{action}"
            );
            assert!(html.contains(&format!(">{label}</button>")), "{label}");
        }
        assert!(html.contains("data-job=\"term-r54-p127-1798060618609\""));
        assert!(html.contains("data-session=\"term-r54\" data-pane=\"%127\""));
        // «Forzar cierre» only when the server offers it.
        let mut v = failed();
        v["actions"] = json!(["retry", "dismiss"]);
        let no_force = strip_html(&HandoffJob::parse(&v).unwrap(), false, false);
        assert!(!no_force.contains("force_close") && no_force.contains("Reintentar"));
        // No actions offered: the notice can still be closed.
        v["actions"] = json!([]);
        let bare = strip_html(&HandoffJob::parse(&v).unwrap(), false, false);
        assert!(!bare.contains("Reintentar") && bare.contains("Cerrar aviso"));
        // An action on its way disables every button of the strip.
        let busy = strip_html(&j, true, false);
        assert_eq!(
            busy.matches(" disabled>").count(),
            busy.matches("<button").count()
        );
        // The popover line carries the same cause.
        let (line, is_err) = status_line(&j, false);
        assert!(is_err && line.ends_with("El agente <agy> no cerró tras SIGKILL"));
        assert_eq!(
            status_line(&HandoffJob::parse(&job("saving", 2, 3)).unwrap(), false),
            ("Handoff · paso 2 de 7 · Guardando handoff".into(), false)
        );
    }

    #[test]
    fn the_force_offer_strip_is_literal_escaped_and_emoji_free() {
        let offer = ForceOffer {
            session: "term-r54".into(),
            pane: "%127".into(),
            message: "El agente tiene tareas activas: cargo build".into(),
            children: vec!["cargo build".into(), "npm <run> dev".into()],
        };
        assert_eq!(
            offer.text(false),
            "El agente tiene tareas activas: cargo build En curso: npm <run> dev",
            "a task the message already names is not repeated"
        );
        let notice = notice_html("El pane ya no es de esa sesión <x>", true);
        assert!(notice.contains("cc-hj err") && notice.contains("cc-pg-status err"));
        assert!(notice.contains("El pane ya no es de esa sesión &lt;x&gt;"));
        assert!(notice_html("", true).is_empty());
        let html = force_offer_html(&offer, false, false);
        assert!(
            html.contains("data-hj-action=\"force\"") && html.contains(">Forzar handoff</button>")
        );
        assert!(html.contains("data-hj-action=\"cancel-force\""));
        assert!(html.contains("npm &lt;run&gt; dev"));
        let all = [
            html,
            strip_html(&HandoffJob::parse(&failed()).unwrap(), false, false),
            strip_html(
                &HandoffJob::parse(&job("done", 7, 30)).unwrap(),
                false,
                true,
            ),
        ];
        for piece in &all {
            for emoji in ["⚡", "⚠", "🔴", "✅", "🛡", "🟢", "🟡", "🔥", "✓", "✕"]
            {
                assert!(!piece.contains(emoji), "unexpected {emoji} in {piece}");
            }
            assert!(
                !piece.contains('#'),
                "no loose colours in the markup: {piece}"
            );
        }
    }

    /// The strip's rules use theme tokens only (no loose hex colours) and exist in the page.
    #[test]
    fn the_strip_css_uses_theme_tokens_only() {
        let css = include_str!("index_page.css");
        let rules: Vec<&str> = css.lines().filter(|l| l.contains(".cc-hj")).collect();
        assert!(rules.len() >= 6, "the strip rules are in the page CSS");
        for rule in rules {
            let body = rule.rsplit_once('{').map(|(_, b)| b).unwrap_or_default();
            assert!(
                !body.contains('#') && !body.contains("rgb(") && !body.contains("rgba("),
                "loose colour in: {rule}"
            );
        }
        for class in ["cc-hj-steps", "cc-hj-note"] {
            assert!(css.contains(class), "{class}");
        }
    }
}
