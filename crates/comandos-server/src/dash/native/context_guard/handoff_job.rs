//! Trabajo de handoff: máquina de estados observable y dueña de su candado.
//!
//! `POST /api/session/handoff-terminate` y `POST /api/session/exit-pane` ya no
//! ejecutan el cierre dentro del future de la petición. Crean (o se adjuntan
//! a) un **trabajo** por `(sesión, pane)` que corre desligado en una tarea
//! propia: si el cliente corta, el trabajo sigue con su candado y cualquier
//! otro cliente ve su estado por `GET /api/session/handoff-status` y por
//! `handoffJobs` de `/session-feed`.
//!
//! Fases: `preparing → saving → closing → cleaning → starting → sending →
//! done`, o `error` con código estable, mensaje literal y acciones
//! (`retry`, `force_close`, `dismiss`).
//!
//! Reglas que no se negocian:
//! - Sin agente reconocido en el pane no se señala ni se teclea nada.
//! - El agente se elige por menor profundidad bajo el pane y debe estar en el
//!   grupo de primer plano de la tty.
//! - El relanzado solo se teclea con un shell al frente; si el pane murió
//!   (su raíz era el agente) se usa `respawn-pane`.
//! - «Reabierto» exige un proceso de agente nuevo bajo el pane.
//!
//! Design references (see `docs/REFERENCES.md` §4):
//! - Durable multi-step saga / observable state transitions: Garcia-Molina &
//!   Salem, *Sagas* (ACM SIGMOD 1987, DOI `10.1145/38713.38742`).
//! - Crash-safe atomic state persistence: POSIX `rename(2)` + `fsync(2)` via
//!   `comandos_store::files::write_atomic`.
use super::*;
use comandos_runtime::{
    proc_tree::{self, Class, Member, Policy, ProcTable},
    session_configuration as sc,
    session_operations::{OperationStore, open_journal},
};
use std::sync::{
    OnceLock,
    atomic::{AtomicBool, Ordering},
};
use tokio::sync::watch;

/// Un trabajo `done` sigue visible este tiempo y luego caduca.
const DONE_TTL: Duration = Duration::from_secs(60);
/// Un clic dentro de esta ventana tras `done` devuelve el trabajo terminado.
const ALREADY_DONE_WINDOW: Duration = Duration::from_secs(15);
/// Tiempo en que se ignora la tarjeta vieja del pane tras un handoff.
const STALE_IDENTITY_TTL: Duration = Duration::from_secs(120);
/// Espera a que el pane quede listo tras cerrar el agente.
const PANE_READY_LIMIT: Duration = Duration::from_secs(6);
/// Lo mismo cuando el relanzado ya se tecleó en un intento anterior: el
/// agente viejo cerró hace rato y solo se mira qué hay en el pane.
const PANE_RECHECK_LIMIT: Duration = Duration::from_millis(900);
/// Espera a que aparezca el agente nuevo.
const START_LIMIT: Duration = if cfg!(test) {
    Duration::from_secs(4)
} else {
    Duration::from_secs(15)
};
/// Reintentos de una consulta a tmux que falla o vence, y su pausa.
const TMUX_TRIES: usize = 3;
const TMUX_RETRY_PAUSE: Duration = Duration::from_millis(400);
/// Al cargar de disco el `seq` salta esto: los `update` intermedios no se
/// guardan y el cliente ya pudo ver uno mayor que el del archivo.
const RESTART_SEQ_JUMP: u64 = 100_000;
/// Estados del diario de cambio de cuenta/modelo en los que la operación
/// está tecleando o esperando en el pane (los aparcados no cuentan).
const CONFIG_RUNNING_STATES: [&str; 6] = [
    "validating",
    "snapshot",
    "waiting",
    "applying",
    "verifying",
    "recovering",
];
/// Una fila del diario sin tocar más tiempo que esto ya no bloquea.
const CONFIG_RECENT_SECS: f64 = 180.0;
/// Tope de procesos de la foto que se guardan en el archivo del trabajo.
const MEMBERS_SAVED_MAX: usize = 400;

const TMUX_UNAVAILABLE: &str = "tmux no respondió; reintenta";
const CONFIG_BUSY: &str =
    "Hay un cambio de cuenta o modelo en curso en este panel; espera a que termine.";
/// Espera a poder leer la entrega en el `argv` del agente nuevo.
const DELIVERY_LIMIT: Duration = Duration::from_secs(5);
/// La espera de una petición síncrona (por debajo del plazo del handler).
const SYNC_WAIT: Duration = Duration::from_secs(110);
/// La espera de una petición `async` a que pase la validación previa.
const ASYNC_WAIT: Duration = Duration::from_secs(8);

const KNOWN_HARNESSES: [&str; 9] = [
    "claude", "codex", "grok", "opencode", "agy", "omp", "muse", "gemini", "acp",
];
const SHELLS: [&str; 7] = ["zsh", "bash", "sh", "fish", "dash", "ksh", "tcsh"];

fn now_ms() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| i64::try_from(d.as_millis()).unwrap_or(i64::MAX))
        .unwrap_or(0)
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Phase {
    Preparing,
    Saving,
    Closing,
    Cleaning,
    Starting,
    Sending,
    Done,
    Error,
}

impl Phase {
    pub(crate) fn key(self) -> &'static str {
        match self {
            Phase::Preparing => "preparing",
            Phase::Saving => "saving",
            Phase::Closing => "closing",
            Phase::Cleaning => "cleaning",
            Phase::Starting => "starting",
            Phase::Sending => "sending",
            Phase::Done => "done",
            Phase::Error => "error",
        }
    }

    fn parse(key: &str) -> Option<Self> {
        Some(match key {
            "preparing" => Phase::Preparing,
            "saving" => Phase::Saving,
            "closing" => Phase::Closing,
            "cleaning" => Phase::Cleaning,
            "starting" => Phase::Starting,
            "sending" => Phase::Sending,
            "done" => Phase::Done,
            "error" => Phase::Error,
            _ => return None,
        })
    }

    fn terminal(self) -> bool {
        matches!(self, Phase::Done | Phase::Error)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Kind {
    Handoff,
    Exit,
}

impl Kind {
    fn key(self) -> &'static str {
        match self {
            Kind::Handoff => "handoff",
            Kind::Exit => "exit",
        }
    }
}

#[derive(Debug, Clone)]
pub(crate) struct JobError {
    pub code: String,
    pub message: String,
    pub phase: Phase,
}

/// Lo que ve el cliente (y lo que se guarda en disco).
#[derive(Debug, Clone)]
pub(crate) struct JobState {
    pub id: String,
    pub kind: Kind,
    pub session: String,
    pub pane: String,
    pub phase: Phase,
    pub phases: Vec<Phase>,
    pub seq: u64,
    pub started_at_ms: i64,
    pub phase_at_ms: i64,
    /// Cuándo llegó a una fase terminal (no viaja).
    pub finished: Option<Instant>,
    pub harness: String,
    pub reopen: bool,
    pub force: bool,
    /// `exit`: conservar la terminal (`closeTerminal == false`).
    pub keep_terminal: bool,
    /// Reintento con «Forzar cierre»: limpia todo el árbol.
    pub force_close: bool,
    pub goal: Option<String>,
    pub handoff_id: String,
    pub handoff_path: String,
    pub detail: String,
    pub survivors: Vec<String>,
    pub delivery: Option<String>,
    pub closed: bool,
    pub reopened: bool,
    pub error: Option<JobError>,
    pub actions: Vec<String>,
    pub active_children: Vec<String>,
    /// Rechazo de la validación previa: status HTTP. El trabajo no se conserva.
    pub rejected: Option<u16>,
    /// Al reintentar: la fase en que falló y las acciones que ofrecía (no viajan).
    pub resumed_from: Option<Phase>,
    pub retry_actions: Vec<String>,
    /// `exit` con «cerrar terminal»: resultado del cierre del pane (no viaja
    /// en `job`; va en la respuesta de `exit-pane`).
    pub closed_pane: bool,
    pub closed_tab: bool,
    pub leftover: usize,
}

impl JobState {
    fn new(kind: Kind, session: &str, pane: &str) -> Self {
        let started = now_ms();
        JobState {
            id: format!(
                "{}-p{}-{started}",
                sanitize(session),
                pane.trim_start_matches('%')
            ),
            kind,
            session: session.to_owned(),
            pane: pane.to_owned(),
            phase: Phase::Preparing,
            phases: Vec::new(),
            seq: 1,
            started_at_ms: started,
            phase_at_ms: started,
            finished: None,
            harness: String::new(),
            reopen: false,
            force: false,
            keep_terminal: false,
            force_close: false,
            goal: None,
            handoff_id: String::new(),
            handoff_path: String::new(),
            detail: String::new(),
            survivors: Vec::new(),
            delivery: None,
            closed: false,
            reopened: false,
            error: None,
            actions: Vec::new(),
            active_children: Vec::new(),
            rejected: None,
            resumed_from: None,
            retry_actions: Vec::new(),
            closed_pane: false,
            closed_tab: false,
            leftover: 0,
        }
    }

    pub(crate) fn handoff(
        session: &str,
        pane: &str,
        reopen: bool,
        force: bool,
        goal: Option<String>,
    ) -> Self {
        let mut state = JobState::new(Kind::Handoff, session, pane);
        state.reopen = reopen;
        state.force = force;
        state.goal = goal;
        state.phases = if reopen {
            vec![
                Phase::Preparing,
                Phase::Saving,
                Phase::Closing,
                Phase::Cleaning,
                Phase::Starting,
                Phase::Sending,
                Phase::Done,
            ]
        } else {
            vec![
                Phase::Preparing,
                Phase::Saving,
                Phase::Closing,
                Phase::Cleaning,
                Phase::Done,
            ]
        };
        state
    }

    pub(crate) fn exit(session: &str, pane: &str, keep_terminal: bool) -> Self {
        let mut state = JobState::new(Kind::Exit, session, pane);
        state.keep_terminal = keep_terminal;
        state.phases = vec![
            Phase::Preparing,
            Phase::Closing,
            Phase::Cleaning,
            Phase::Done,
        ];
        state
    }

    pub(crate) fn terminal(&self) -> bool {
        self.phase.terminal()
    }

    pub(crate) fn to_json(&self) -> Value {
        let at = self.error.as_ref().map(|e| e.phase).unwrap_or(self.phase);
        let step = self
            .phases
            .iter()
            .position(|p| *p == at)
            .map(|i| i + 1)
            .unwrap_or(1);
        json!({
            "id": self.id,
            "kind": self.kind.key(),
            "session": self.session,
            "pane": self.pane,
            "phase": self.phase.key(),
            "phases": self.phases.iter().map(|p| p.key()).collect::<Vec<_>>(),
            "step": step,
            "steps": self.phases.len(),
            "seq": self.seq,
            "startedAtMs": self.started_at_ms,
            "phaseAtMs": self.phase_at_ms,
            "harness": self.harness,
            "reopen": self.reopen,
            "force": self.force,
            "handoffId": self.handoff_id,
            "handoffPath": self.handoff_path,
            "detail": self.detail,
            "survivors": self.survivors,
            "delivery": self.delivery,
            "closed": self.closed,
            "reopened": self.reopened,
            "error": self.error.as_ref().map(|e| json!({
                "code": e.code,
                "message": e.message,
                "phase": e.phase.key(),
            })),
            "actions": self.actions,
        })
    }
}

/// Lo que hace falta para retomar un trabajo sin volver a leer al agente
/// viejo (que ya puede estar muerto): identidad, comando de relanzado y foto.
#[derive(Debug, Clone, Default)]
struct Resume {
    agent_pid: i64,
    agent_start: String,
    agent_foreground: bool,
    pane_pid: i64,
    /// Inicio de la raíz del pane: con `pane_pid` dice si sigue siendo el
    /// mismo pane (reinicio de máquina, PID reciclado, `respawn-pane` ajeno).
    pane_start: String,
    cwd: String,
    launch_cmd: String,
    /// El relanzado ya se tecleó (o se lanzó con `respawn-pane`): un
    /// reintento no lo vuelve a teclear si el pane sigue ocupado.
    launch_sent: bool,
    members: Vec<Member>,
    old_sid: String,
    old_transcript: String,
    remain_set: bool,
}

#[derive(Debug)]
pub(crate) struct JobCell {
    tx: watch::Sender<JobState>,
    resume: Mutex<Resume>,
    /// Ya se contestó un 202 con este trabajo en marcha: un rechazo de la
    /// validación previa ya no puede borrarlo en silencio.
    answered: AtomicBool,
}

fn new_cell(state: JobState, resume: Resume) -> Arc<JobCell> {
    let (tx, _rx) = watch::channel(state);
    Arc::new(JobCell {
        tx,
        resume: Mutex::new(resume),
        answered: AtomicBool::new(false),
    })
}

fn class_key(class: Class) -> &'static str {
    match class {
        Class::Agent => "agent",
        Class::Infra => "infra",
        Class::Other => "other",
    }
}

fn member_json(member: &Member) -> Value {
    let p = &member.proc_ref;
    json!({
        "pid": p.pid,
        "ppid": p.ppid,
        "pgid": p.pgid,
        "sid": p.sid,
        "start": p.start,
        "comm": p.comm,
        "depth": p.depth,
        "class": class_key(member.class),
        "agent": member.agent,
        "label": member.label,
    })
}

fn member_from(value: &Value) -> Option<Member> {
    let num = |key: &str| value.get(key).and_then(Value::as_i64);
    let text = |key: &str| value.get(key).and_then(Value::as_str).unwrap_or("").to_owned();
    let pid = num("pid").filter(|pid| *pid > 1)?;
    let start = text("start");
    if start.is_empty() {
        // Sin inicio no se puede revalidar antes de señalar: no sirve.
        return None;
    }
    Some(Member {
        proc_ref: proc_tree::ProcRef {
            pid,
            ppid: num("ppid").unwrap_or(0),
            pgid: num("pgid").unwrap_or(0),
            sid: num("sid").unwrap_or(0),
            tpgid: -1,
            state: 'S',
            start,
            comm: text("comm"),
            depth: num("depth").and_then(|d| usize::try_from(d).ok()).unwrap_or(1),
        },
        class: match text("class").as_str() {
            "agent" => Class::Agent,
            "infra" => Class::Infra,
            _ => Class::Other,
        },
        agent: text("agent"),
        label: text("label"),
    })
}

/// Foto nueva ∪ foto guardada (por pid + inicio), padres antes que hijos.
/// Lo que ya quedó huérfano solo existe en la guardada.
fn merge_members(fresh: Vec<Member>, saved: &[Member]) -> Vec<Member> {
    let mut out = fresh;
    for old in saved {
        let known = out
            .iter()
            .any(|m| m.proc_ref.pid == old.proc_ref.pid && m.proc_ref.start == old.proc_ref.start);
        if !known {
            out.push(old.clone());
        }
    }
    out.sort_by_key(|m| m.proc_ref.depth);
    out
}

impl JobCell {
    pub(crate) fn state(&self) -> JobState {
        self.tx.borrow().clone()
    }

    fn resume(&self) -> Resume {
        self.resume.lock().unwrap_or_else(|e| e.into_inner()).clone()
    }
}

#[derive(Debug, Clone)]
struct StaleIdentity {
    sid: String,
    transcript: String,
    until: Instant,
}

pub(crate) enum Claim {
    New(Arc<JobCell>),
    Active(Arc<JobCell>),
    RecentDone(JobState),
    Failed(Arc<JobCell>),
}

type PaneKey = (String, String);

/// Registro de trabajos: como mucho uno por pane.
#[derive(Debug, Default)]
pub(crate) struct HandoffJobs {
    cells: Mutex<HashMap<PaneKey, Arc<JobCell>>>,
    stale: Mutex<HashMap<PaneKey, StaleIdentity>>,
    dir: Mutex<Option<PathBuf>>,
    /// La carga de disco ocurre una sola vez; quien llegue a la vez espera.
    loaded: OnceLock<()>,
    /// Serializa escribir y borrar archivos de trabajo.
    io: Mutex<()>,
}

fn sanitize(text: &str) -> String {
    text.chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '-') {
                c
            } else {
                '_'
            }
        })
        .collect()
}

fn job_file(dir: &Path, session: &str, pane: &str) -> PathBuf {
    dir.join(format!(
        "{}-p{}.json",
        sanitize(session),
        sanitize(pane.trim_start_matches('%'))
    ))
}

fn write_atomic(path: &Path, bytes: &[u8]) -> std::io::Result<()> {
    let tmp = path.with_extension(format!("tmp-{}", std::process::id()));
    let result = (|| {
        let mut file = fs::OpenOptions::new()
            .write(true)
            .create(true)
            .truncate(true)
            .mode(0o600)
            .open(&tmp)?;
        file.write_all(bytes)?;
        file.sync_all()?;
        fs::rename(&tmp, path)
    })();
    if result.is_err() {
        let _ = fs::remove_file(&tmp);
    }
    result
}

impl HandoffJobs {
    fn cells(&self) -> std::sync::MutexGuard<'_, HashMap<PaneKey, Arc<JobCell>>> {
        self.cells.lock().unwrap_or_else(|e| e.into_inner())
    }

    fn dir(&self) -> Option<PathBuf> {
        self.dir.lock().unwrap_or_else(|e| e.into_inner()).clone()
    }

    /// Carga una sola vez los trabajos guardados. Lo que estaba a medias
    /// cuando el tablero se reinició queda en `error` con `retry`.
    pub(crate) fn ensure_loaded(&self, hooks: &Path) {
        self.loaded.get_or_init(|| self.load(hooks));
    }

    fn load(&self, hooks: &Path) {
        let dir = hooks.join("session-handoffs").join(".jobs");
        *self.dir.lock().unwrap_or_else(|e| e.into_inner()) = Some(dir.clone());
        let Ok(entries) = fs::read_dir(&dir) else {
            return;
        };
        for entry in entries.flatten() {
            let path = entry.path();
            if path.extension().and_then(|e| e.to_str()) != Some("json") {
                // Temporales de una escritura cortada.
                let _ = fs::remove_file(&path);
                continue;
            }
            let loaded = fs::read(&path)
                .ok()
                .and_then(|raw| serde_json::from_slice::<Value>(&raw).ok())
                .and_then(|value| load_job(&value));
            let Some((mut state, resume)) = loaded else {
                let _ = fs::remove_file(&path);
                continue;
            };
            if state.phase == Phase::Done {
                let _ = fs::remove_file(&path);
                continue;
            }
            if !state.terminal() {
                let failed = state.phase;
                state.error = Some(JobError {
                    code: "server_restarted".into(),
                    message: "El tablero se reinició a media operación. Revisa el panel y reintenta."
                        .into(),
                    phase: failed,
                });
                state.phase = Phase::Error;
                state.actions = vec!["retry".into(), "dismiss".into()];
            }
            // El cliente pudo ver un `seq` mayor que el guardado: sin este
            // salto descartaría para siempre lo que venga después.
            state.seq = state.seq.saturating_add(RESTART_SEQ_JUMP);
            state.finished = Some(Instant::now());
            let key = (state.session.clone(), state.pane.clone());
            let cell = new_cell(state, resume);
            let ours = {
                let mut cells = self.cells();
                // Nunca se pisa una celda ya reclamada.
                let slot = cells.entry(key).or_insert_with(|| cell.clone());
                Arc::ptr_eq(slot, &cell)
            };
            if ours {
                self.persist(&cell);
            }
        }
    }

    /// Guarda el trabajo si sigue siendo el registrado para su pane (uno ya
    /// descartado no debe resucitar su archivo).
    fn persist(&self, cell: &JobCell) {
        let Some(dir) = self.dir() else {
            return;
        };
        let state = cell.state();
        let resume = cell.resume();
        let mut value = state.to_json();
        value["params"] = json!({
            "goal": state.goal,
            "keepTerminal": state.keep_terminal,
            "closeTerminal": state.kind == Kind::Exit && !state.keep_terminal,
            "forceClose": state.force_close,
        });
        value["resume"] = json!({
            "agentPid": resume.agent_pid,
            "agentStart": resume.agent_start,
            "agentForeground": resume.agent_foreground,
            "panePid": resume.pane_pid,
            "paneStart": resume.pane_start,
            "cwd": resume.cwd,
            "launchCmd": resume.launch_cmd,
            "launchSent": resume.launch_sent,
            "oldSid": resume.old_sid,
            "oldTranscript": resume.old_transcript,
            "remainSet": resume.remain_set,
            "members": resume
                .members
                .iter()
                .take(MEMBERS_SAVED_MAX)
                .map(member_json)
                .collect::<Vec<_>>(),
        });
        let _io = self.io.lock().unwrap_or_else(|e| e.into_inner());
        let registered = self
            .cells()
            .get(&(state.session.clone(), state.pane.clone()))
            .is_some_and(|current| std::ptr::eq(Arc::as_ptr(current), cell));
        if !registered {
            return;
        }
        let file = job_file(&dir, &state.session, &state.pane);
        let written = fs::create_dir_all(&dir).and_then(|()| {
            let _ = fs::set_permissions(&dir, fs::Permissions::from_mode(0o700));
            write_atomic(&file, value.to_string().as_bytes())
        });
        if let Err(error) = written {
            // Sin archivo el trabajo sigue en memoria, pero no sobreviviría
            // a un reinicio del tablero.
            eprintln!(
                "comandos: no se pudo guardar el trabajo de handoff {}: {error}",
                file.display()
            );
        }
    }

    fn forget(&self, session: &str, pane: &str) {
        if let Some(dir) = self.dir() {
            let _io = self.io.lock().unwrap_or_else(|e| e.into_inner());
            let _ = fs::remove_file(job_file(&dir, session, pane));
        }
    }

    fn sweep(&self, cells: &mut HashMap<PaneKey, Arc<JobCell>>) {
        cells.retain(|_, cell| {
            let state = cell.tx.borrow();
            !(state.phase == Phase::Done
                && state.finished.is_some_and(|t| t.elapsed() > DONE_TTL))
        });
    }

    pub(crate) fn get(&self, session: &str, pane: &str) -> Option<JobState> {
        let mut cells = self.cells();
        self.sweep(&mut cells);
        cells
            .get(&(session.to_owned(), pane.to_owned()))
            .map(|cell| cell.state())
    }

    /// `true` mientras un trabajo no terminal tiene el pane.
    pub(crate) fn active(&self, session: &str, pane: &str) -> bool {
        self.cells()
            .get(&(session.to_owned(), pane.to_owned()))
            .is_some_and(|cell| !cell.tx.borrow().terminal())
    }

    /// Hay un trabajo no terminal en ese pane, sea cual sea el nombre de
    /// sesión con que llegó la petición (el id de pane es único en tmux).
    pub(crate) fn active_in_pane(&self, pane: &str) -> bool {
        self.cells()
            .iter()
            .any(|(key, cell)| key.1 == pane && !cell.tx.borrow().terminal())
    }

    /// Hay un trabajo no terminal en algún pane de la sesión.
    pub(crate) fn active_in_session(&self, session: &str) -> bool {
        self.cells()
            .iter()
            .any(|(key, cell)| key.0 == session && !cell.tx.borrow().terminal())
    }

    /// `handoffJobs` de `/session-feed`: activos y terminados sin caducar.
    pub(crate) fn list_json(&self) -> Vec<Value> {
        let mut cells = self.cells();
        if cells.is_empty() {
            return Vec::new();
        }
        self.sweep(&mut cells);
        let mut out: Vec<(PaneKey, Value)> = cells
            .iter()
            .map(|(key, cell)| (key.clone(), cell.tx.borrow().to_json()))
            .collect();
        out.sort_by(|a, b| a.0.cmp(&b.0));
        out.into_iter().map(|(_, value)| value).collect()
    }

    /// Hay algún trabajo en fase terminal (lo único que `prune` puede quitar).
    pub(crate) fn has_terminal(&self) -> bool {
        self.cells().values().any(|cell| cell.tx.borrow().terminal())
    }

    /// Caduca las identidades viejas por tiempo.
    pub(crate) fn sweep_stale(&self) {
        let mut stale = self.stale.lock().unwrap_or_else(|e| e.into_inner());
        if !stale.is_empty() {
            let now = Instant::now();
            stale.retain(|_, old| now < old.until);
        }
    }

    /// Quita los trabajos terminados de panes que ya no existen. Uno activo
    /// lo resuelve su propio corredor (`pane_gone`).
    pub(crate) fn prune(&self, live: &BTreeSet<PaneKey>) {
        let mut gone = Vec::new();
        {
            let mut cells = self.cells();
            if !cells.is_empty() {
                cells.retain(|key, cell| {
                    let keep = live.contains(key) || !cell.tx.borrow().terminal();
                    if !keep {
                        gone.push(key.clone());
                    }
                    keep
                });
            }
        }
        for (session, pane) in gone {
            self.forget(&session, &pane);
        }
        let mut stale = self.stale.lock().unwrap_or_else(|e| e.into_inner());
        if !stale.is_empty() {
            let now = Instant::now();
            stale.retain(|key, old| live.contains(key) && now < old.until);
        }
    }

    /// No hay alerta de contexto mientras el pane tiene un trabajo activo ni
    /// mientras su tarjeta siga apuntando a la sesión que el handoff cerró.
    pub(crate) fn suppresses_alert(
        &self,
        session: &str,
        pane: &str,
        card: &Map<String, Value>,
    ) -> bool {
        if self.active(session, pane) {
            return true;
        }
        let mut stale = self.stale.lock().unwrap_or_else(|e| e.into_inner());
        if stale.is_empty() {
            return false;
        }
        let key = (session.to_owned(), pane.to_owned());
        let Some(old) = stale.get(&key) else {
            return false;
        };
        if Instant::now() >= old.until {
            stale.remove(&key);
            return false;
        }
        let text = |name: &str| card.get(name).and_then(Value::as_str).unwrap_or("");
        (!old.sid.is_empty() && text("agentSessionId") == old.sid)
            || (!old.transcript.is_empty() && text("transcriptPath") == old.transcript)
    }

    fn remember_stale(&self, session: &str, pane: &str, sid: &str, transcript: &str) {
        if sid.is_empty() && transcript.is_empty() {
            return;
        }
        self.stale.lock().unwrap_or_else(|e| e.into_inner()).insert(
            (session.to_owned(), pane.to_owned()),
            StaleIdentity {
                sid: sid.to_owned(),
                transcript: transcript.to_owned(),
                until: Instant::now() + STALE_IDENTITY_TTL,
            },
        );
    }

    /// Toma el pane para `fresh` o devuelve lo que ya lo tiene.
    pub(crate) fn claim(&self, fresh: JobState) -> Claim {
        let mut cells = self.cells();
        let key = (fresh.session.clone(), fresh.pane.clone());
        if let Some(cell) = cells.get(&key) {
            let state = cell.state();
            match state.phase {
                Phase::Error => {
                    if state.kind == Kind::Handoff && fresh.kind == Kind::Handoff {
                        return Claim::Failed(cell.clone());
                    }
                }
                Phase::Done => {
                    if state.kind == Kind::Handoff
                        && fresh.kind == Kind::Handoff
                        && state
                            .finished
                            .is_some_and(|t| t.elapsed() <= ALREADY_DONE_WINDOW)
                    {
                        return Claim::RecentDone(state);
                    }
                }
                _ => return Claim::Active(cell.clone()),
            }
        }
        // Un trabajo terminal que se pisa (un `exit` en error, un «listo»
        // viejo) pudo dejar `remain-on-exit` puesto: lo hereda el nuevo, que
        // lo quita al terminar.
        let resume = Resume {
            remain_set: cells.get(&key).is_some_and(|old| old.resume().remain_set),
            ..Resume::default()
        };
        let cell = new_cell(fresh, resume);
        cells.insert(key, cell.clone());
        Claim::New(cell)
    }

    /// Cambia el trabajo en `error` `old` por `fresh` (otro id, parámetros
    /// nuevos). `None` si `old` ya no es el registrado o ya no está en error.
    /// El `remain-on-exit` que dejó puesto el viejo lo hereda el nuevo, que
    /// lo quita al terminar.
    fn replace_failed(&self, old: &Arc<JobCell>, fresh: JobState) -> Option<Arc<JobCell>> {
        let key = (fresh.session.clone(), fresh.pane.clone());
        let cell = {
            let mut cells = self.cells();
            let current = cells.get(&key)?;
            if !Arc::ptr_eq(current, old) || current.tx.borrow().phase != Phase::Error {
                return None;
            }
            let resume = Resume {
                remain_set: old.resume().remain_set,
                ..Resume::default()
            };
            let cell = new_cell(fresh, resume);
            cells.insert(key.clone(), cell.clone());
            cell
        };
        self.forget(&key.0, &key.1);
        Some(cell)
    }

    /// `exit`: toma el pane aunque tenga un trabajo terminal, que se
    /// devuelve para reponerlo si la validación del `exit` lo rechaza.
    /// `Err` con el trabajo activo que ya tiene el pane.
    #[allow(clippy::type_complexity)]
    fn claim_over_terminal(
        &self,
        fresh: JobState,
    ) -> Result<(Arc<JobCell>, Option<Arc<JobCell>>), Arc<JobCell>> {
        let mut cells = self.cells();
        let key = (fresh.session.clone(), fresh.pane.clone());
        let displaced = match cells.get(&key) {
            Some(cell) if !cell.tx.borrow().terminal() => return Err(cell.clone()),
            Some(cell) => Some(cell.clone()),
            None => None,
        };
        let resume = Resume {
            remain_set: displaced.as_ref().is_some_and(|old| old.resume().remain_set),
            ..Resume::default()
        };
        let cell = new_cell(fresh, resume);
        cells.insert(key, cell.clone());
        Ok((cell, displaced))
    }

    /// Repone el trabajo que `claim_over_terminal` desplazó, si el pane
    /// quedó libre.
    fn restore(&self, displaced: Arc<JobCell>) {
        let state = displaced.state();
        if state.phase != Phase::Error {
            return;
        }
        let ours = {
            let mut cells = self.cells();
            let slot = cells
                .entry((state.session.clone(), state.pane.clone()))
                .or_insert_with(|| displaced.clone());
            Arc::ptr_eq(slot, &displaced)
        };
        if ours {
            self.persist(&displaced);
        }
    }

    /// Vuelve a poner en marcha un trabajo en `error`. Dos reintentos a la
    /// vez: solo el primero lo consigue.
    fn reactivate(
        &self,
        session: &str,
        pane: &str,
        job_id: Option<&str>,
        force_close: bool,
    ) -> Option<Arc<JobCell>> {
        let cells = self.cells();
        let cell = cells.get(&(session.to_owned(), pane.to_owned()))?;
        let mut taken = false;
        cell.tx.send_if_modified(|state| {
            if state.phase != Phase::Error || job_id.is_some_and(|id| id != state.id) {
                return false;
            }
            if force_close && !state.actions.iter().any(|a| a == "force_close") {
                return false;
            }
            state.resumed_from = state.error.as_ref().map(|e| e.phase);
            state.retry_actions = std::mem::take(&mut state.actions);
            state.phase = Phase::Preparing;
            state.phase_at_ms = now_ms();
            state.error = None;
            state.detail = "reintentando".into();
            state.finished = None;
            state.force_close = force_close;
            state.seq += 1;
            taken = true;
            true
        });
        taken.then(|| cell.clone())
    }

    /// Borra un trabajo terminal (`dismiss`, o el `exit` que cerró su pane).
    pub(crate) fn dismiss(&self, session: &str, pane: &str, job_id: Option<&str>) -> bool {
        self.take_terminal(session, pane, job_id).is_some()
    }

    /// Como `dismiss`, pero devuelve el trabajo quitado (para dejar el pane
    /// como estaba: `remain-on-exit`, pane muerto).
    fn take_terminal(
        &self,
        session: &str,
        pane: &str,
        job_id: Option<&str>,
    ) -> Option<Arc<JobCell>> {
        let key = (session.to_owned(), pane.to_owned());
        let removed = {
            let mut cells = self.cells();
            let matches = cells.get(&key).is_some_and(|cell| {
                let state = cell.tx.borrow();
                state.terminal() && job_id.is_none_or(|id| id == state.id)
            });
            if matches { cells.remove(&key) } else { None }
        };
        if removed.is_some() {
            self.forget(session, pane);
        }
        removed
    }

    fn remove_exact(&self, cell: &Arc<JobCell>) {
        let state = cell.state();
        let key = (state.session.clone(), state.pane.clone());
        {
            let mut cells = self.cells();
            if cells.get(&key).is_some_and(|c| Arc::ptr_eq(c, cell)) {
                cells.remove(&key);
            }
        }
        self.forget(&state.session, &state.pane);
    }
}

fn load_job(value: &Value) -> Option<(JobState, Resume)> {
    let text = |v: &Value, key: &str| v.get(key).and_then(Value::as_str).unwrap_or("").to_owned();
    let flag = |v: &Value, key: &str| v.get(key).and_then(Value::as_bool).unwrap_or(false);
    let session = text(value, "session");
    let pane = text(value, "pane");
    if !py::is_session(&session) || py::is_pane(&pane) != Some(true) {
        return None;
    }
    let kind = match text(value, "kind").as_str() {
        "handoff" => Kind::Handoff,
        "exit" => Kind::Exit,
        _ => return None,
    };
    let phases: Vec<Phase> = value
        .get("phases")?
        .as_array()?
        .iter()
        .filter_map(|p| p.as_str().and_then(Phase::parse))
        .collect();
    let mut state = JobState::new(kind, &session, &pane);
    state.id = text(value, "id");
    state.phase = Phase::parse(&text(value, "phase"))?;
    state.phases = phases;
    state.seq = value.get("seq").and_then(Value::as_u64).unwrap_or(1);
    state.delivery = value
        .get("delivery")
        .and_then(Value::as_str)
        .map(str::to_owned);
    state.started_at_ms = value.get("startedAtMs").and_then(Value::as_i64).unwrap_or(0);
    state.phase_at_ms = value.get("phaseAtMs").and_then(Value::as_i64).unwrap_or(0);
    state.harness = text(value, "harness");
    state.reopen = flag(value, "reopen");
    state.force = flag(value, "force");
    state.handoff_id = text(value, "handoffId");
    state.handoff_path = text(value, "handoffPath");
    state.detail = text(value, "detail");
    state.closed = flag(value, "closed");
    state.reopened = flag(value, "reopened");
    state.survivors = value
        .get("survivors")
        .and_then(Value::as_array)
        .map(|a| a.iter().filter_map(|s| s.as_str().map(str::to_owned)).collect())
        .unwrap_or_default();
    state.actions = value
        .get("actions")
        .and_then(Value::as_array)
        .map(|a| a.iter().filter_map(|s| s.as_str().map(str::to_owned)).collect())
        .unwrap_or_default();
    if let Some(error) = value.get("error").filter(|e| e.is_object()) {
        state.error = Some(JobError {
            code: text(error, "code"),
            message: text(error, "message"),
            phase: Phase::parse(&text(error, "phase")).unwrap_or(Phase::Preparing),
        });
    }
    if let Some(params) = value.get("params") {
        state.goal = params
            .get("goal")
            .and_then(Value::as_str)
            .map(str::to_owned);
        state.keep_terminal = flag(params, "keepTerminal");
        state.force_close = flag(params, "forceClose");
    }
    let mut resume = Resume::default();
    if let Some(saved) = value.get("resume") {
        resume.agent_pid = saved.get("agentPid").and_then(Value::as_i64).unwrap_or(0);
        resume.agent_start = text(saved, "agentStart");
        resume.agent_foreground = flag(saved, "agentForeground");
        resume.pane_pid = saved.get("panePid").and_then(Value::as_i64).unwrap_or(0);
        resume.pane_start = text(saved, "paneStart");
        resume.cwd = text(saved, "cwd");
        resume.launch_cmd = text(saved, "launchCmd");
        resume.launch_sent = flag(saved, "launchSent");
        resume.old_sid = text(saved, "oldSid");
        resume.old_transcript = text(saved, "oldTranscript");
        resume.remain_set = flag(saved, "remainSet");
        resume.members = saved
            .get("members")
            .and_then(Value::as_array)
            .map(|rows| {
                rows.iter()
                    .take(MEMBERS_SAVED_MAX)
                    .filter_map(member_from)
                    .collect()
            })
            .unwrap_or_default();
    }
    Some((state, resume))
}

// ───────────────────────────── corredor ─────────────────────────────

struct Ctx {
    native: Arc<Native>,
    handle: Handle,
    opts: NativeOptions,
    env: Env,
    guard: Arc<ContextGuardState>,
    cell: Arc<JobCell>,
    aliases: HashMap<String, String>,
    session: String,
    pane: String,
}

/// Lo que hay ahora mismo en el pane.
#[derive(Debug, Clone, PartialEq)]
enum PaneNow {
    /// tmux contestó que no existe, o cambió de sesión.
    Gone,
    /// tmux no contestó (venció o falló) tras reintentar: no se sabe.
    Unavailable,
    /// Muerto con `remain-on-exit`.
    Dead,
    /// Un shell al frente y ningún agente.
    Shell,
    Agent { pid: i64 },
    /// Otro programa al frente.
    Busy(String),
}

/// Respuesta de una consulta a tmux sobre un pane.
enum Probe {
    Ok(String),
    /// tmux contestó que el destino no existe.
    Missing,
    /// tmux no contestó o falló por otra causa.
    Unavailable,
}

/// tmux dijo que el pane (o su servidor) ya no existe; cualquier otro fallo
/// es «no se sabe».
fn tmux_says_missing(stderr: &str) -> bool {
    let text = stderr.to_ascii_lowercase();
    [
        "can't find pane",
        "can't find window",
        "can't find session",
        "no such pane",
        "no server running",
        "no sessions",
        "error connecting to",
    ]
    .iter()
    .any(|needle| text.contains(needle))
}

/// `display-message -p -t <pane> <formato>` con reintentos: un tmux que
/// vence o falla una vez no es un pane cerrado.
fn probe_pane(env: &Env, pane: &str, format: &str, tries: usize) -> Probe {
    for attempt in 0..tries.max(1) {
        match (env.tmux)(&["display-message", "-p", "-t", pane, format]) {
            Ok(out) if out.returncode == 0 => return Probe::Ok(out.stdout),
            Ok(out) if tmux_says_missing(&out.stderr) => return Probe::Missing,
            _ => {}
        }
        if attempt + 1 < tries {
            std::thread::sleep(TMUX_RETRY_PAUSE);
        }
    }
    Probe::Unavailable
}

struct PaneFacts {
    cwd: String,
    pane_pid: i64,
    /// Inicio de la raíz del pane (`""` si no se puede leer o está muerto).
    pane_start: String,
    dead: bool,
}

enum FactsError {
    Unavailable,
    Missing,
    Moved,
}

impl FactsError {
    fn parts(&self) -> (StatusCode, &'static str, &'static str) {
        match self {
            FactsError::Unavailable => (
                StatusCode::SERVICE_UNAVAILABLE,
                "tmux_unavailable",
                TMUX_UNAVAILABLE,
            ),
            FactsError::Missing => (
                StatusCode::NOT_FOUND,
                "pane_not_found",
                "pane no encontrado en tmux",
            ),
            FactsError::Moved => (
                StatusCode::CONFLICT,
                "pane_moved",
                "el pane ya no pertenece a esa sesión",
            ),
        }
    }
}

fn read_pane_facts(
    env: &Env,
    proc_root: &Path,
    session: &str,
    pane: &str,
    tries: usize,
) -> Result<PaneFacts, FactsError> {
    let stdout = match probe_pane(
        env,
        pane,
        "#{session_name}\t#{pane_id}\t#{pane_current_path}\t#{pane_pid}\t#{pane_dead}",
        tries,
    ) {
        Probe::Ok(stdout) => stdout,
        Probe::Missing => return Err(FactsError::Missing),
        Probe::Unavailable => return Err(FactsError::Unavailable),
    };
    let parts: Vec<&str> = stdout.trim_end_matches(['\r', '\n']).split('\t').collect();
    if parts.len() < 4 || parts[0] != session || parts[1] != pane {
        return Err(FactsError::Moved);
    }
    let pane_pid: i64 = parts[3].parse().unwrap_or(0);
    let dead = parts.get(4).is_some_and(|flag| flag.trim() == "1");
    let pane_start = if dead {
        String::new()
    } else {
        proc_tree::read_proc(proc_root, pane_pid)
            .map(|root| root.start)
            .unwrap_or_default()
    };
    Ok(PaneFacts {
        cwd: parts[2].to_owned(),
        pane_pid,
        pane_start,
        dead,
    })
}

/// El agente del pane: el de menor profundidad bajo la raíz.
fn locate_agent(
    proc_root: &Path,
    registry: &Value,
    aliases: &HashMap<String, String>,
    pane_pid: i64,
) -> (Vec<Member>, Option<Member>) {
    let table = ProcTable::read(proc_root);
    if table.is_empty() {
        // Sin `/proc` (macOS): la búsqueda anterior, sin foto del árbol.
        let found = locate_pane_process(proc_root, pane_pid, registry).map(
            |(pid, agent, start)| Member {
                proc_ref: proc_tree::ProcRef {
                    pid,
                    ppid: pane_pid,
                    pgid: 1,
                    sid: 0,
                    tpgid: 1,
                    state: 'S',
                    start,
                    comm: agent.clone(),
                    depth: 1,
                },
                class: Class::Agent,
                label: agent.clone(),
                agent,
            },
        );
        return (Vec::new(), found);
    }
    let members = proc_tree::snapshot(proc_root, &table, pane_pid, aliases);
    let agent = members
        .iter()
        .filter(|m| m.class == Class::Agent && !m.proc_ref.zombie())
        .min_by_key(|m| (m.proc_ref.depth, !m.proc_ref.foreground(), m.proc_ref.pid))
        .cloned();
    (members, agent)
}

/// ¿Hay una operación de cambio de cuenta/modelo ejecutándose en ese pane?
/// Solo estados que de verdad teclean o esperan, y solo si la fila se movió
/// hace poco. Un diario que no abre o falla nunca bloquea.
fn journal_operation_running(opts: &NativeOptions, pane_key: &str) -> bool {
    let Ok(conn) = open_journal(&opts.journal_db) else {
        return false;
    };
    let clock = opts.clock_seconds.clone();
    let now = move || clock();
    let me = || i64::from(std::process::id());
    let Ok(store) = OperationStore::new(&conn, &me, &now) else {
        return false;
    };
    let Ok(Some(row)) = store.active_for_pane(pane_key) else {
        return false;
    };
    let state = row.get("state").and_then(Value::as_str).unwrap_or("");
    let Some(updated) = row.get("updated").and_then(Value::as_f64) else {
        return false;
    };
    if !CONFIG_RUNNING_STATES.contains(&state) || (now() - updated).abs() >= CONFIG_RECENT_SECS {
        return false;
    }
    // La fila de un tablero que ya murió no la ejecuta nadie.
    let owner = row.get("owner").and_then(Value::as_i64).unwrap_or(0);
    match i32::try_from(owner) {
        Ok(raw) if raw > 0 => !matches!(
            nix::sys::signal::kill(nix::unistd::Pid::from_raw(raw), None),
            Err(nix::errno::Errno::ESRCH)
        ),
        _ => true,
    }
}

/// La llave del pane en el diario (la misma que arma el cambio de cuenta).
fn journal_pane_key(env: &Env, proc_root: &Path, session: &str, pane: &str) -> Option<String> {
    let format = sc::identity_format();
    let out = (env.tmux)(&["display-message", "-p", "-t", pane, &format]).ok()?;
    let mut identity =
        sc::identity_from_output(out.returncode == 0, &out.stdout, session, pane).ok()?;
    let pid = identity
        .get("pid")
        .and_then(Value::as_str)
        .unwrap_or("")
        .to_owned();
    let start = sc::server_start(proc_root, &pid).ok()?;
    identity.insert("server_start".into(), Value::String(start));
    Some(sc::identity_key(&identity))
}

impl Ctx {
    fn jobs(&self) -> &HandoffJobs {
        &self.guard.handoff_jobs
    }

    fn update(&self, change: impl FnOnce(&mut JobState)) {
        self.cell.tx.send_modify(|state| {
            change(state);
            state.seq += 1;
        });
    }

    fn phase(&self, phase: Phase, detail: &str) {
        self.update(|state| {
            state.phase = phase;
            state.phase_at_ms = now_ms();
            state.detail = detail.to_owned();
        });
        self.jobs().persist(&self.cell);
    }

    fn detail(&self, detail: &str) {
        self.update(|state| state.detail = detail.to_owned());
    }

    fn set_resume(&self, change: impl FnOnce(&mut Resume)) {
        change(&mut self.cell.resume.lock().unwrap_or_else(|e| e.into_inner()));
    }

    /// Fallo con el trabajo conservado: el usuario decide.
    fn fail(&self, code: &str, message: &str, actions: &[&str]) {
        let actions: Vec<String> = actions.iter().map(|a| (*a).to_owned()).collect();
        self.fail_with(code, message, actions);
    }

    fn fail_with(&self, code: &str, message: &str, actions: Vec<String>) {
        // `remain-on-exit` fuera ANTES de publicar el error: un «Reintentar»
        // inmediato arranca otro corredor, que no debe cruzarse con la
        // limpieza de este.
        self.clear_remain();
        self.update(|state| mark_failed(state, code, message, actions));
        self.jobs().persist(&self.cell);
    }

    /// Rechazo de la validación previa: nada se tocó y no queda trabajo…
    /// salvo que ya se haya contestado un 202 con él: entonces se conserva
    /// como `error` para que el cliente que lo sigue vea por qué paró.
    fn reject(&self, status: StatusCode, code: &str, message: &str) {
        let mut kept = false;
        self.cell.tx.send_modify(|state| {
            // Dentro del candado del estado: `respond` marca `answered` y
            // después vuelve a leerlo, así que una de las dos ramas gana.
            if self.cell.answered.load(Ordering::SeqCst) {
                kept = true;
                mark_failed(state, code, message, vec!["retry".into(), "dismiss".into()]);
            } else {
                state.error = Some(JobError {
                    code: code.to_owned(),
                    message: message.to_owned(),
                    phase: state.phase,
                });
                state.phase = Phase::Error;
                state.rejected = Some(status.as_u16());
                state.finished = Some(Instant::now());
            }
            state.seq += 1;
        });
        if kept {
            self.jobs().persist(&self.cell);
        } else {
            self.jobs().remove_exact(&self.cell);
        }
    }

    fn done(&self, detail: &str) {
        // `remain-on-exit` fuera antes de publicar «Listo».
        self.clear_remain();
        self.update(|state| {
            state.phase = Phase::Done;
            state.phase_at_ms = now_ms();
            state.detail = detail.to_owned();
            state.finished = Some(Instant::now());
        });
        self.guard.clear_pane(&self.session, &self.pane);
        // Un trabajo terminado no necesita sobrevivir a un reinicio.
        self.jobs().forget(&self.session, &self.pane);
    }

    fn tmux(&self, args: &[&str]) -> Option<String> {
        match (self.env.tmux)(args) {
            Ok(out) if out.returncode == 0 => Some(out.stdout),
            _ => None,
        }
    }

    fn pane_facts(&self) -> Result<PaneFacts, FactsError> {
        read_pane_facts(
            &self.env,
            &self.opts.proc_root,
            &self.session,
            &self.pane,
            TMUX_TRIES,
        )
    }

    fn locate(&self, pane_pid: i64) -> (Vec<Member>, Option<Member>) {
        locate_agent(
            &self.opts.proc_root,
            &self.env.registry,
            &self.aliases,
            pane_pid,
        )
    }

    /// Un cambio de cuenta/modelo teclea en este mismo pane ahora mismo.
    fn config_op_running(&self) -> bool {
        journal_pane_key(&self.env, &self.opts.proc_root, &self.session, &self.pane)
            .is_some_and(|key| journal_operation_running(&self.opts, &key))
    }

    fn pane_now(&self) -> PaneNow {
        let out = match probe_pane(
            &self.env,
            &self.pane,
            "#{session_name}\t#{pane_id}\t#{pane_dead}\t#{pane_pid}",
            TMUX_TRIES,
        ) {
            Probe::Ok(out) => out,
            Probe::Missing => return PaneNow::Gone,
            Probe::Unavailable => return PaneNow::Unavailable,
        };
        let parts: Vec<&str> = out.trim().split('\t').collect();
        if parts.len() < 4 || parts[0] != self.session || parts[1] != self.pane {
            return PaneNow::Gone;
        }
        if parts[2] == "1" {
            return PaneNow::Dead;
        }
        let pane_pid: i64 = parts[3].parse().unwrap_or(0);
        let table = ProcTable::read(&self.opts.proc_root);
        if table.is_empty() {
            // Sin `/proc` (macOS) no se puede comprobar: comportamiento anterior.
            return PaneNow::Shell;
        }
        let members = proc_tree::snapshot(&self.opts.proc_root, &table, pane_pid, &self.aliases);
        let Some(root) = members.first().map(|m| m.proc_ref.clone()) else {
            return PaneNow::Busy("el panel está cerrando".into());
        };
        if let Some(agent) = members
            .iter()
            .filter(|m| m.class == Class::Agent && !m.proc_ref.zombie())
            .min_by_key(|m| (m.proc_ref.depth, m.proc_ref.pid))
        {
            return PaneNow::Agent {
                pid: agent.proc_ref.pid,
            };
        }
        // El grupo de primer plano de la tty: solo shells = un prompt libre.
        let front: Vec<&Member> = members
            .iter()
            .filter(|m| m.proc_ref.pgid == root.tpgid && !m.proc_ref.zombie())
            .collect();
        if front.is_empty() {
            return PaneNow::Busy(root.comm);
        }
        match front
            .iter()
            .find(|m| !SHELLS.contains(&m.proc_ref.comm.as_str()))
        {
            Some(other) => PaneNow::Busy(other.label.clone()),
            None => PaneNow::Shell,
        }
    }

    /// Espera a que el pane quede en un estado estable: shell al frente en
    /// dos lecturas seguidas (una raíz `zsh -c agente` muere un instante
    /// después que el agente), un agente en dos lecturas seguidas, o muerto,
    /// desaparecido o sin respuesta de tmux.
    fn wait_pane_ready(&self, limit: Duration) -> PaneNow {
        let started = Instant::now();
        let mut shell = 0;
        let mut agent = 0;
        loop {
            let now = self.pane_now();
            match now {
                PaneNow::Shell => {
                    shell += 1;
                    agent = 0;
                    if shell >= 2 {
                        return PaneNow::Shell;
                    }
                }
                PaneNow::Agent { .. } => {
                    agent += 1;
                    shell = 0;
                    if agent >= 2 {
                        return now;
                    }
                }
                PaneNow::Dead | PaneNow::Gone | PaneNow::Unavailable => return now,
                PaneNow::Busy(_) => {
                    shell = 0;
                    agent = 0;
                }
            }
            if started.elapsed() >= limit {
                return now;
            }
            std::thread::sleep(Duration::from_millis(250));
        }
    }

    fn set_remain(&self) {
        if self
            .tmux(&["set-option", "-p", "-t", &self.pane, "remain-on-exit", "on"])
            .is_some()
        {
            self.set_resume(|r| r.remain_set = true);
        }
    }

    /// Quita el `remain-on-exit` que puso este trabajo (también el que
    /// quedó puesto antes de un reinicio del tablero). Si tmux no contesta
    /// la marca se conserva para el siguiente intento.
    fn clear_remain(&self) {
        if !self.cell.resume().remain_set {
            return;
        }
        match (self.env.tmux)(&["set-option", "-p", "-u", "-t", &self.pane, "remain-on-exit"]) {
            Ok(out) if out.returncode == 0 || tmux_says_missing(&out.stderr) => {
                self.set_resume(|r| r.remain_set = false);
            }
            _ => {}
        }
    }

    /// Tras un `respawn-pane` propio la raíz del pane es otra: se anota para
    /// que un reintento no lo tome por un pane distinto.
    fn note_pane_identity(&self) {
        if let Ok(facts) = self.pane_facts() {
            self.set_resume(|r| {
                r.pane_pid = facts.pane_pid;
                r.pane_start = facts.pane_start.clone();
            });
            self.jobs().persist(&self.cell);
        }
    }

    /// `respawn-pane -k`: con `launch`, el comando y después un shell; sin
    /// él, el shell por defecto.
    fn respawn(&self, cwd: &str, launch: Option<&str>) -> Result<(), String> {
        let mut args: Vec<String> = vec![
            "respawn-pane".into(),
            "-k".into(),
            "-t".into(),
            self.pane.clone(),
        ];
        if !cwd.is_empty() && Path::new(cwd).is_dir() {
            args.push("-c".into());
            args.push(cwd.to_owned());
        }
        let mut script: Option<PathBuf> = None;
        if let Some(launch) = launch {
            let tail = "exec \"${SHELL:-/bin/sh}\"";
            if launch.len() < 3000 {
                args.push(format!("{launch}; {tail}"));
            } else {
                // Un comando largo no cabe en el protocolo de tmux: va en un
                // archivo que se borra a sí mismo al leerse.
                let mut nonce = [0u8; 16];
                getrandom::fill(&mut nonce).map_err(|e| e.to_string())?;
                let path = std::env::temp_dir()
                    .join(format!("comandos-respawn-{:032x}", u128::from_ne_bytes(nonce)));
                let quoted = shlex_quote(&path.display().to_string());
                let mut file = fs::OpenOptions::new()
                    .write(true)
                    .create_new(true)
                    .mode(0o600)
                    .open(&path)
                    .map_err(|e| e.to_string())?;
                file.write_all(format!("rm -f -- {quoted}\n{launch}\n").as_bytes())
                    .map_err(|e| e.to_string())?;
                args.push(format!(". {quoted}; {tail}"));
                script = Some(path);
            }
        }
        let refs: Vec<&str> = args.iter().map(String::as_str).collect();
        match (self.env.tmux)(&refs) {
            Ok(out) if out.returncode == 0 => {
                self.note_pane_identity();
                Ok(())
            }
            Ok(out) => {
                if let Some(path) = script {
                    let _ = fs::remove_file(path);
                }
                Err(out.stderr.trim().to_owned())
            }
            Err(message) => {
                if let Some(path) = script {
                    let _ = fs::remove_file(path);
                }
                Err(message)
            }
        }
    }

    /// Últimas líneas visibles del pane, para decir por qué no arrancó.
    fn pane_tail(&self) -> String {
        let text = self
            .tmux(&["capture-pane", "-p", "-t", &self.pane, "-S", "-12"])
            .unwrap_or_default();
        let lines: Vec<&str> = text
            .lines()
            .map(str::trim)
            .filter(|l| !l.is_empty())
            .collect();
        let tail: Vec<&str> = lines.iter().rev().take(3).rev().copied().collect();
        tail.join(" · ").chars().take(240).collect()
    }

    /// El agente `pid` es el que lanzó este trabajo: lleva el handoff en `argv`.
    fn launched_by_us(&self, state: &JobState, resume: &Resume, pid: i64) -> bool {
        state.kind == Kind::Handoff
            && resume.launch_sent
            && !state.handoff_path.is_empty()
            && agent_procs::proc_cmdline(&self.opts.proc_root, pid)
                .iter()
                .any(|arg| arg.contains(&state.handoff_path))
    }
}

/// Deja `state` en `error` conservando el trabajo. Un fallo en las
/// comprobaciones de un reintento se anota en la fase que había fallado.
fn mark_failed(state: &mut JobState, code: &str, message: &str, actions: Vec<String>) {
    let at = if state.phase == Phase::Preparing {
        state.resumed_from.unwrap_or(Phase::Preparing)
    } else {
        state.phase
    };
    state.error = Some(JobError {
        code: code.to_owned(),
        message: message.to_owned(),
        phase: at,
    });
    state.phase = Phase::Error;
    state.phase_at_ms = now_ms();
    state.actions = actions;
    state.finished = Some(Instant::now());
}

fn agent_gone(proc_root: &Path, pid: i64, start: &str) -> bool {
    if pid <= 0 {
        return true;
    }
    match proc_tree::read_proc(proc_root, pid) {
        Some(now) => now.start != start || now.zombie(),
        None => true,
    }
}

/// Dónde entra el corredor.
pub(crate) enum Mode {
    Fresh,
    /// `retry` o `force_close` sobre un trabajo en `error`.
    Resume,
}

/// Lanza el trabajo en una tarea propia: nada de lo que hace depende de que
/// la petición siga viva.
pub(crate) fn spawn_runner(native: &Arc<Native>, cell: Arc<JobCell>, mode: Mode) {
    let native = native.clone();
    tokio::spawn(async move {
        let state = cell.state();
        let opts = native.options().clone();
        let guard = native.context_guard.clone();
        // La tarjeta en caché da `agentSessionId`, transcript y cuenta.
        let cached_card: Option<Map<String, Value>> = if state.kind == Kind::Handoff {
            native.states_cached().await.ok().and_then(|states| {
                states.items.iter().find_map(|item| {
                    let obj = item.as_object()?;
                    (obj.get("session").and_then(Value::as_str) == Some(state.session.as_str())
                        && obj.get("pane").and_then(Value::as_str) == Some(state.pane.as_str()))
                    .then(|| obj.clone())
                })
            })
        } else {
            None
        };
        let handle = Handle::current();
        let now = (opts.clock)();
        let worker_cell = cell.clone();
        let worker_native = native.clone();
        let joined = tokio::task::spawn_blocking(move || {
            let env = build_lightweight_env(&opts, handle.clone());
            let ctx = new_ctx(worker_native, handle, opts, env, worker_cell);
            run_job(&ctx, mode, cached_card, now);
        })
        .await;
        if joined.is_err() && !cell.state().terminal() {
            // El corredor entró en pánico: el pane no puede quedar tomado.
            cell.tx.send_modify(|state| {
                mark_failed(
                    state,
                    "internal",
                    "El handoff falló por un error interno del tablero.",
                    vec!["retry".into(), "dismiss".into()],
                );
                state.seq += 1;
            });
            guard.handoff_jobs.persist(&cell);
        }
    });
}

fn new_ctx(
    native: Arc<Native>,
    handle: Handle,
    opts: NativeOptions,
    env: Env,
    cell: Arc<JobCell>,
) -> Ctx {
    let state = cell.state();
    let agents = providers::agent_set(None, &env.registry);
    let aliases = providers::process_aliases(&agents, &env.registry);
    Ctx {
        guard: native.context_guard.clone(),
        native,
        handle,
        session: state.session,
        pane: state.pane,
        opts,
        env,
        cell,
        aliases,
    }
}

fn run_job(ctx: &Ctx, mode: Mode, cached_card: Option<Map<String, Value>>, now: i64) {
    match mode {
        Mode::Fresh => run_fresh(ctx, cached_card, now),
        Mode::Resume => run_resume(ctx, cached_card, now),
    }
    // Toda salida del corredor (también un error) deja el pane sin
    // `remain-on-exit`; un reintento lo vuelve a poner si hace falta.
    ctx.clear_remain();
    let state = ctx.cell.state();
    if state.phase == Phase::Error && state.rejected.is_none() {
        ctx.jobs().persist(&ctx.cell);
    }
}

fn run_fresh(ctx: &Ctx, cached_card: Option<Map<String, Value>>, now: i64) {
    let state = ctx.cell.state();
    if ctx.config_op_running() {
        return ctx.reject(StatusCode::CONFLICT, "operation_in_progress", CONFIG_BUSY);
    }
    let facts = match ctx.pane_facts() {
        Ok(facts) => facts,
        Err(error) => {
            let (status, code, message) = error.parts();
            return ctx.reject(status, code, message);
        }
    };
    let (members, agent) = if facts.pane_pid > 0 && !facts.dead {
        ctx.locate(facts.pane_pid)
    } else {
        (Vec::new(), None)
    };
    let Some(agent) = agent else {
        if state.kind == Kind::Exit {
            // Nada que cerrar: «Terminar» sobre un pane sin agente es un éxito.
            ctx.update(|s| s.closed = true);
            if state.keep_terminal {
                let _ = pane_exit::restore_shell_tty(&ctx.env, &ctx.pane);
            }
            return finish_exit(ctx, "no había agente en el panel");
        }
        return ctx.reject(
            StatusCode::CONFLICT,
            "no_agent",
            "No hay un agente reconocido en este panel; no se cerró nada.",
        );
    };
    let agent_pid = agent.proc_ref.pid;
    let agent_start = agent.proc_ref.start.clone();
    let harness = agent.agent.clone();
    let foreground = agent.proc_ref.foreground();
    ctx.update(|s| s.harness = harness.clone());
    ctx.set_resume(|r| {
        r.agent_pid = agent_pid;
        r.agent_start = agent_start.clone();
        r.agent_foreground = foreground;
        r.pane_pid = facts.pane_pid;
        r.pane_start = facts.pane_start.clone();
        r.cwd = facts.cwd.clone();
        r.members = members;
        r.launch_cmd.clear();
        r.launch_sent = false;
    });

    if state.kind == Kind::Exit {
        return close_and_finish(ctx);
    }

    if !foreground {
        return ctx.reject(
            StatusCode::CONFLICT,
            "agent_not_foreground",
            "Hay otro programa al frente del panel; el agente no recibiría el cierre. No se tocó nada.",
        );
    }
    if state.reopen && !KNOWN_HARNESSES.contains(&harness.as_str()) {
        return ctx.reject(
            StatusCode::CONFLICT,
            "unknown_harness",
            &format!("No sé relanzar el motor «{harness}»; no se cerró nada."),
        );
    }
    if !state.force {
        let busy = find_active_busy_children(&ctx.opts.proc_root, agent_pid);
        if !busy.is_empty() {
            let message = format!(
                "Hay tareas activas en curso ({}). Espera a que terminen o reintenta con force: true.",
                busy.join(", ")
            );
            ctx.update(|s| s.active_children = busy);
            return ctx.reject(StatusCode::CONFLICT, "busy_children", &message);
        }
    }

    // Cuenta, modelo y permisos del proceso viejo, ANTES de cerrarlo.
    let cmdline = agent_procs::proc_cmdline(&ctx.opts.proc_root, agent_pid);
    let preserved_env = read_preserved_env(&ctx.opts.proc_root, agent_pid);
    let preserved_flags = extract_preserved_flags_for(&harness, &cmdline);

    let (sid, transcript_path) = resolve_transcript(
        ctx,
        cached_card.as_ref(),
        agent_pid,
        &agent_start,
        &harness,
        &cmdline,
        &facts.cwd,
    );
    ctx.set_resume(|r| {
        r.old_sid = sid.clone();
        r.old_transcript = transcript_path.clone();
    });

    // ── Guardar ──
    ctx.phase(Phase::Saving, "capturando la terminal y el estado de git");
    let raw_capture = match pane_exit::capture_handoff(
        &ctx.env, &ctx.pane, &harness, &harness, &facts.cwd, "", "",
    ) {
        Ok(text) => text,
        Err(_) => {
            return ctx.fail(
                "capture_failed",
                "No se pudo capturar el handoff del panel. El agente sigue abierto.",
                &["retry", "dismiss"],
            );
        }
    };
    let extract_fenced = |marker: &str| -> String {
        raw_capture
            .split(marker)
            .nth(1)
            .and_then(|rest| rest.split("```\n").nth(1))
            .and_then(|body| body.split("\n```").next())
            .unwrap_or("")
            .to_owned()
    };
    let git_block = extract_fenced("## Estado git");
    let term_tail = extract_fenced("## Últimos pasos visibles");

    let write_failed = |ctx: &Ctx, error: &dyn std::fmt::Display| {
        ctx.fail(
            "write_failed",
            &format!("No se pudo escribir el archivo de handoff ({error}). El agente sigue abierto."),
            &["retry", "dismiss"],
        );
    };
    // Se reserva el nombre y después el contenido entra con escritura
    // atómica: nunca queda un handoff a medias con ese nombre.
    let stub_path = match write_handoff_file(&ctx.opts.hooks, &ctx.session, &ctx.pane, now, "") {
        Ok(path) => path,
        Err(error) => return write_failed(ctx, &error),
    };
    let handoff_id = stub_path
        .file_stem()
        .and_then(|s| s.to_str())
        .unwrap_or("handoff")
        .to_owned();
    let tp_opt = (!transcript_path.is_empty()).then(|| Path::new(transcript_path.as_str()));
    let handoff_text = build_anchored_handoff_v2(
        &handoff_id,
        &harness,
        &facts.cwd,
        state.goal.as_deref(),
        &git_block,
        &term_tail,
        tp_opt,
        &sid,
    );
    if let Err(error) = write_atomic(&stub_path, handoff_text.as_bytes()) {
        let _ = fs::remove_file(&stub_path);
        return write_failed(ctx, &error);
    }
    if fs::metadata(&stub_path).map(|m| m.len()).unwrap_or(0) == 0 {
        let _ = fs::remove_file(&stub_path);
        return write_failed(ctx, &"quedó vacío");
    }
    write_handoff_meta(
        &stub_path,
        &handoff_id,
        &harness,
        &ctx.session,
        &ctx.pane,
        &facts.cwd,
        &sid,
        &transcript_path,
        now,
    );
    ctx.update(|s| {
        s.handoff_id = handoff_id.clone();
        s.handoff_path = stub_path.display().to_string();
    });
    if state.reopen {
        let fresh_base =
            sessions::agent_fresh(&ctx.opts, &harness).unwrap_or_else(|_| harness.clone());
        let launch = build_reopen_command_with_identity(
            &harness,
            &fresh_base,
            &stub_path,
            &preserved_env,
            &preserved_flags,
        );
        ctx.set_resume(|r| r.launch_cmd = launch);
    }
    close_and_finish(ctx);
}

/// SID y transcript de la sesión **actual** del pane.
fn resolve_transcript(
    ctx: &Ctx,
    cached_card: Option<&Map<String, Value>>,
    agent_pid: i64,
    agent_start: &str,
    harness: &str,
    cmdline: &[String],
    cwd: &str,
) -> (String, String) {
    let opts = &ctx.opts;
    let card_text = |name: &str| {
        cached_card
            .and_then(|c| c.get(name).and_then(Value::as_str))
            .unwrap_or("")
    };
    let mut sid = card_text("agentSessionId").to_owned();
    let mut transcript_path = Some(card_text("transcriptPath"))
        .filter(|p| !p.is_empty() && Path::new(p).is_file())
        .unwrap_or("")
        .to_owned();
    // La tarjeta en caché puede ser todavía la de la sesión anterior del
    // pane: un transcript sin tocar desde antes de que arrancara este agente
    // no es suyo.
    if !transcript_path.is_empty()
        && let Some(born) = proc_tree::start_epoch_secs(&opts.proc_root, agent_start)
    {
        let touched = fs::metadata(&transcript_path)
            .and_then(|m| m.modified())
            .ok()
            .and_then(|m| m.duration_since(UNIX_EPOCH).ok())
            .map(|d| d.as_secs());
        if touched.is_some_and(|t| t + 2 < born) {
            transcript_path.clear();
            sid.clear();
        }
    }
    let account = cached_card
        .and_then(|c| {
            c.get("harnessAccount")
                .and_then(Value::as_str)
                .filter(|s| !s.is_empty())
                .or_else(|| c.get("account").and_then(Value::as_str))
        })
        .unwrap_or("");

    if sid.is_empty() || transcript_path.is_empty() {
        let (fd_sid, fd_tp) = discover_sid_from_proc_fds(&opts.proc_root, agent_pid, harness);
        if sid.is_empty() && !fd_sid.is_empty() {
            sid = fd_sid;
        }
        if transcript_path.is_empty() && !fd_tp.is_empty() {
            transcript_path = fd_tp;
        }
    }
    if sid.is_empty() && !cmdline.is_empty() {
        if harness == "claude" {
            if let Some(s) = cmdline
                .windows(2)
                .find_map(|w| matches!(w[0].as_str(), "--resume" | "-r").then(|| w[1].clone()))
            {
                sid = s;
            }
        } else if harness == "agy" {
            sid = extract_agy_conversation_id(cmdline).unwrap_or_default();
        }
    }
    if transcript_path.is_empty() {
        match harness {
            "claude" if !sid.is_empty() => {
                if let Some(tp) = find_claude_transcript(&opts.home, cwd, account, &sid)
                    && let Some(s) = tp.to_str()
                {
                    transcript_path = s.to_owned();
                }
            }
            "agy" if !sid.is_empty() => {
                let tp = opts
                    .home
                    .join(".gemini/antigravity-cli/brain")
                    .join(&sid)
                    .join(".system_generated/logs/transcript.jsonl");
                if tp.is_file()
                    && let Some(s) = tp.to_str()
                {
                    transcript_path = s.to_owned();
                }
            }
            "codex" if !sid.is_empty() => {
                if let Some(tp) = find_codex_rollout(&opts.home, &sid)
                    && let Some(s) = tp.to_str()
                {
                    transcript_path = s.to_owned();
                }
            }
            _ => {}
        }
    }
    (sid, transcript_path)
}

fn run_resume(ctx: &Ctx, cached_card: Option<Map<String, Value>>, now: i64) {
    let state = ctx.cell.state();
    let resume = ctx.cell.resume();
    if ctx.config_op_running() {
        // Se conserva lo que el aviso ofrecía: el usuario reintenta después.
        let actions = if state.retry_actions.is_empty() {
            vec!["retry".to_owned(), "dismiss".to_owned()]
        } else {
            state.retry_actions.clone()
        };
        return ctx.fail_with("operation_in_progress", CONFIG_BUSY, actions);
    }
    // Antes de cualquier señal o tecla: ¿sigue siendo el mismo pane?
    let facts = match ctx.pane_facts() {
        Ok(facts) => facts,
        Err(FactsError::Unavailable) => {
            return ctx.fail("tmux_unavailable", TMUX_UNAVAILABLE, &["retry", "dismiss"]);
        }
        Err(FactsError::Missing) => {
            if state.kind == Kind::Exit && !state.keep_terminal && resume.agent_pid > 0 {
                // «Terminar y cerrar» y el pane ya no está: queda rematar al
                // agente guardado (si sigue vivo) y quitar la pestaña.
                return close_and_finish(ctx);
            }
            return ctx.fail("pane_gone", "El panel ya no existe.", &["dismiss"]);
        }
        Err(FactsError::Moved) => {
            return ctx.fail(
                "pane_moved",
                "El panel ya no pertenece a esa sesión.",
                &["dismiss"],
            );
        }
    };
    // Sin identidad o sin handoff guardado (falló antes de escribirlo) se
    // empieza de cero sobre lo que haya AHORA en el pane.
    let needs_file = state.kind == Kind::Handoff;
    let has_file = !state.handoff_path.is_empty() && Path::new(&state.handoff_path).is_file();
    if resume.agent_pid <= 0 || (needs_file && !has_file) {
        ctx.update(|s| {
            s.handoff_id.clear();
            s.handoff_path.clear();
            s.closed = false;
            s.survivors.clear();
        });
        return run_fresh(ctx, cached_card, now);
    }
    if resume.pane_pid > 0 {
        let same_pid = facts.pane_pid == resume.pane_pid;
        // Un pane muerto conserva el pid de su raíz, que ya no existe (o es
        // de otro): su inicio no dice nada.
        let same_start = facts.dead
            || resume.pane_start.is_empty()
            || facts.pane_start.is_empty()
            || facts.pane_start == resume.pane_start;
        if !same_pid || !same_start {
            return ctx.fail(
                "pane_changed",
                "El panel ya no es el mismo; empieza un handoff nuevo.",
                &["dismiss"],
            );
        }
    }
    // ¿Qué agente hay ahora? Solo se cierra el guardado.
    let (members_now, agent_now) = if facts.dead || facts.pane_pid <= 0 {
        (Vec::new(), None)
    } else {
        ctx.locate(facts.pane_pid)
    };
    let is_saved = |m: &Member| {
        m.class == Class::Agent
            && !m.proc_ref.zombie()
            && m.proc_ref.pid == resume.agent_pid
            && m.proc_ref.start == resume.agent_start
    };
    let saved_alive = members_now.iter().any(is_saved) || agent_now.as_ref().is_some_and(is_saved);
    if saved_alive {
        // Sigue vivo: su subárbol pudo cambiar desde la foto guardada.
        ctx.set_resume(|r| r.members = merge_members(members_now, &r.members));
    } else if let Some(other) = &agent_now {
        if ctx.launched_by_us(&state, &resume, other.proc_ref.pid) {
            // El relanzado de un intento anterior arrancó tarde: es el nuestro.
            ctx.update(|s| s.closed = true);
            return finish_delivery(ctx, &resume, other.proc_ref.pid);
        }
        return ctx.fail(
            "agent_changed",
            "En el panel hay otro agente; pulsa Handoff para empezar de cero.",
            &["dismiss"],
        );
    }
    close_and_finish(ctx);
}

/// «Forzar cierre»: lo que siga bajo la raíz del pane y no estaba en la
/// foto. Nunca la raíz, y nunca un agente (ni lo que cuelga de él): el único
/// agente que este trabajo cierra es el guardado, y sus descendientes ya
/// están en la foto.
fn force_sweep(ctx: &Ctx, resume: &Resume, planned: &[proc_tree::ProcRef]) -> Vec<proc_tree::ProcRef> {
    let proc_root = &ctx.opts.proc_root;
    let table = ProcTable::read(proc_root);
    let root_is_ours = table
        .get(resume.pane_pid)
        .is_some_and(|root| resume.pane_start.is_empty() || root.start == resume.pane_start);
    if resume.pane_pid <= 1 || !root_is_ours {
        return Vec::new();
    }
    let mut spared: std::collections::HashSet<i64> = std::collections::HashSet::new();
    let mut extra = Vec::new();
    // Por anchura: el padre siempre antes que el hijo.
    for member in proc_tree::snapshot(proc_root, &table, resume.pane_pid, &ctx.aliases)
        .into_iter()
        .skip(1)
    {
        let proc_ref = member.proc_ref;
        if member.class == Class::Agent || spared.contains(&proc_ref.ppid) {
            spared.insert(proc_ref.pid);
            continue;
        }
        if !planned.iter().any(|p| p.pid == proc_ref.pid) {
            extra.push(proc_ref);
        }
    }
    extra
}

/// Cierra el agente (si sigue vivo), limpia su árbol y, si toca, arranca la
/// sesión nueva y comprueba la entrega.
fn close_and_finish(ctx: &Ctx) {
    let state = ctx.cell.state();
    let resume = ctx.cell.resume();
    let proc_root = ctx.opts.proc_root.clone();
    let harness = state.harness.clone();
    let wants_pane = state.reopen || (state.kind == Kind::Exit && state.keep_terminal);

    // ── Cerrar ──
    if !agent_gone(&proc_root, resume.agent_pid, &resume.agent_start) {
        if wants_pane {
            // Si la raíz del pane es el agente, el pane moriría con él y la
            // pestaña desaparecería: se conserva muerto para relanzarlo.
            ctx.set_remain();
        }
        ctx.phase(
            Phase::Closing,
            &format!("esperando a que {harness} cierre"),
        );
        // Justo antes de teclear: ¿sigue el agente al frente de la tty? En
        // un reintento pudo quedar otro programa delante.
        let front = proc_tree::read_proc(&proc_root, resume.agent_pid)
            .filter(|now| now.start == resume.agent_start)
            .map(|now| now.foreground())
            .unwrap_or(resume.agent_foreground);
        if front {
            // Si tmux no deja teclear la salida, `SIGTERM` al pid exacto
            // antes de que la limpieza pase a `SIGKILL`.
            let _ = pane_exit::exit_current_or_term(
                &ctx.env,
                &ctx.pane,
                resume.agent_pid,
                &harness,
                &resume.agent_start,
            );
        } else {
            // El agente no está al frente: teclearle sería escribir en otro
            // programa. Solo la señal a su pid exacto.
            let _ = pane_exit::stop_owned_startup(&ctx.env, resume.agent_pid, &resume.agent_start);
        }
    }

    // ── Limpiar ──
    ctx.phase(Phase::Cleaning, "");
    if !agent_gone(&proc_root, resume.agent_pid, &resume.agent_start) {
        ctx.detail(&format!("{harness} no respondió; forzando el cierre"));
        let _ = pane_exit::force_kill_verified(&ctx.env, resume.agent_pid, &resume.agent_start);
    }
    if !agent_gone(&proc_root, resume.agent_pid, &resume.agent_start) {
        return ctx.fail(
            "agent_stuck",
            &format!("El agente ({harness}, pid {}) no cerró ni con la señal de fin.", resume.agent_pid),
            &["retry", "force_close", "dismiss"],
        );
    }
    ctx.update(|s| s.closed = true);

    let everything = state.kind == Kind::Exit || state.force_close;
    let policy = if everything {
        Policy::Everything
    } else {
        Policy::AgentAndInfra
    };
    let (mut reap_list, keep) = proc_tree::plan(&resume.members, resume.agent_pid, policy);
    if state.force_close {
        let extra = force_sweep(ctx, &resume, &reap_list);
        reap_list.extend(extra);
    }
    if !reap_list.is_empty() {
        ctx.detail(&format!("cerrando {} procesos del agente", reap_list.len()));
    }
    let stuck = proc_tree::reap(&proc_root, &reap_list, Duration::from_secs(2));
    let mut survivors: Vec<String> = keep
        .iter()
        .filter(|m| proc_tree::alive(&proc_root, &m.proc_ref))
        .map(|m| format!("{} ({})", m.label, m.proc_ref.pid))
        .collect();
    survivors.extend(
        stuck
            .iter()
            .map(|p| format!("{} ({}) no cerró", p.comm, p.pid)),
    );
    survivors.truncate(12);
    ctx.update(|s| s.survivors = survivors);

    if state.kind == Kind::Exit && !state.keep_terminal {
        // «Terminar y cerrar»: el pane lo cierra el corredor, también
        // cuando se llega aquí por «Reintentar» o «Forzar cierre».
        return finish_exit(ctx, "");
    }
    if !wants_pane {
        return ctx.done("");
    }

    // El relanzado ya se tecleó en un intento anterior y no dejó agente.
    let relaunching = state.kind == Kind::Handoff && resume.launch_sent;
    let ready = ctx.wait_pane_ready(if relaunching {
        PANE_RECHECK_LIMIT
    } else {
        PANE_READY_LIMIT
    });
    match &ready {
        PaneNow::Unavailable => {
            return ctx.fail("tmux_unavailable", TMUX_UNAVAILABLE, &["retry", "dismiss"]);
        }
        PaneNow::Gone => {
            return ctx.fail(
                "pane_gone",
                "El panel se cerró durante la operación. El handoff quedó guardado.",
                &["dismiss"],
            );
        }
        PaneNow::Agent { pid } => {
            if ctx.launched_by_us(&state, &resume, *pid) {
                return finish_delivery(ctx, &resume, *pid);
            }
            return ctx.fail(
                "agent_changed",
                "En el panel hay otro agente; pulsa Handoff para empezar de cero.",
                &["dismiss"],
            );
        }
        PaneNow::Busy(what) => {
            if state.kind == Kind::Exit {
                return ctx.done("");
            }
            if !relaunching {
                return ctx.fail(
                    "pane_not_shell",
                    &format!("Hay otro programa al frente del panel ({what}); no se tecleó nada."),
                    &["retry", "force_close", "dismiss"],
                );
            }
            // Puede ser el lanzador del intento anterior, todavía
            // arrancando: se espera sin volver a teclear.
        }
        PaneNow::Shell | PaneNow::Dead => {}
    }

    if state.kind == Kind::Exit {
        // «Terminar» conservando la terminal.
        if ready == PaneNow::Dead {
            if let Err(error) = ctx.respawn(&resume.cwd, None) {
                return ctx.fail(
                    "launch_failed",
                    &format!("El agente cerró, pero no se pudo reabrir el shell del panel: {error}"),
                    &["retry", "dismiss"],
                );
            }
        } else {
            let _ = pane_exit::restore_shell_tty(&ctx.env, &ctx.pane);
        }
        return ctx.done("");
    }

    start_and_deliver(ctx, &resume, ready);
}

/// Fin de un trabajo `exit`. Con «cerrar terminal»: foto → `kill-pane` →
/// limpieza del árbol (la misma secuencia de `exit-pane`), y la pestaña si
/// era su último pane.
fn finish_exit(ctx: &Ctx, detail: &str) {
    if ctx.cell.state().keep_terminal {
        return ctx.done(detail);
    }
    let closing = close_pane_and_tree(&ctx.native, &ctx.session, &ctx.pane);
    match ctx.handle.block_on(closing) {
        Ok(closed) => {
            ctx.update(|s| {
                s.closed_pane = closed.pane;
                s.closed_tab = closed.tab;
                s.leftover = closed.leftover;
            });
            ctx.done(detail);
        }
        Err(()) => ctx.fail(
            "tmux_unavailable",
            "El agente cerró, pero tmux no respondió al cerrar el panel; reintenta.",
            &["retry", "dismiss"],
        ),
    }
}

fn start_and_deliver(ctx: &Ctx, resume: &Resume, ready: PaneNow) {
    let state = ctx.cell.state();
    let harness = state.harness.clone();
    if resume.launch_cmd.trim().is_empty() {
        return ctx.fail(
            "launch_failed",
            "No hay comando de relanzado guardado para este panel.",
            &["dismiss"],
        );
    }
    // Solo se teclea con un shell libre (o un pane muerto que relanzar).
    let wait_only = matches!(ready, PaneNow::Busy(_));
    ctx.phase(
        Phase::Starting,
        &if wait_only {
            format!("esperando a que arranque {harness}")
        } else {
            format!("lanzando {harness}")
        },
    );
    let launch_failed = |ctx: &Ctx, why: &str| {
        ctx.fail(
            "launch_failed",
            &format!("El agente cerró, pero la sesión nueva no arrancó: {why}"),
            &["retry", "dismiss"],
        );
    };
    let mut respawned = false;
    if !wait_only {
        // Se anota ANTES de teclear: si el tablero muere a mitad, el
        // reintento sabe que el comando pudo llegar al pane.
        ctx.set_resume(|r| r.launch_sent = true);
        ctx.jobs().persist(&ctx.cell);
        if ready == PaneNow::Dead {
            respawned = true;
            if let Err(error) = ctx.respawn(&resume.cwd, Some(&resume.launch_cmd)) {
                return launch_failed(ctx, &error);
            }
        } else {
            let _ = pane_exit::restore_shell_tty(&ctx.env, &ctx.pane);
            if let Err(error) =
                pane_exit::send_configuration_command(&ctx.env, &ctx.pane, &resume.launch_cmd)
            {
                return launch_failed(ctx, &error);
            }
        }
    }

    // «Reabierto» = hay un proceso de agente nuevo bajo el pane.
    let started = Instant::now();
    let mut idle_shell = 0;
    let mut new_agent: Option<i64> = None;
    let mut busy_with = String::new();
    while started.elapsed() < START_LIMIT {
        std::thread::sleep(Duration::from_millis(300));
        match ctx.pane_now() {
            PaneNow::Agent { pid } => {
                new_agent = Some(pid);
                break;
            }
            PaneNow::Unavailable => {
                return ctx.fail("tmux_unavailable", TMUX_UNAVAILABLE, &["retry", "dismiss"]);
            }
            PaneNow::Gone => {
                return ctx.fail(
                    "pane_gone",
                    "El panel se cerró al lanzar la sesión nueva. El handoff quedó guardado.",
                    &["dismiss"],
                );
            }
            PaneNow::Dead => {
                if respawned {
                    return launch_failed(ctx, "el panel murió al lanzar");
                }
                // El shell que recibió el comando era una raíz `sh -c …` que
                // ya estaba saliendo.
                respawned = true;
                ctx.set_resume(|r| r.launch_sent = true);
                if let Err(error) = ctx.respawn(&resume.cwd, Some(&resume.launch_cmd)) {
                    return launch_failed(ctx, &error);
                }
            }
            PaneNow::Shell => {
                idle_shell += 1;
                busy_with.clear();
                // El comando terminó y volvió el prompt: no arrancó.
                if idle_shell >= 3 && started.elapsed() >= Duration::from_millis(1500) {
                    let tail = ctx.pane_tail();
                    let why = if tail.is_empty() {
                        "el comando terminó sin dejar un agente".to_owned()
                    } else {
                        tail
                    };
                    return launch_failed(ctx, &why);
                }
            }
            PaneNow::Busy(what) => {
                idle_shell = 0;
                busy_with = what;
            }
        }
    }
    let Some(pid) = new_agent else {
        // Venció el plazo sin un proceso de agente nuevo (un diálogo o un
        // lanzador lento): eso NO es «reabierto».
        let tail = ctx.pane_tail();
        let mut why = format!("no apareció el agente en {} s", START_LIMIT.as_secs());
        if !busy_with.is_empty() {
            why.push_str(&format!(" (al frente: {busy_with})"));
        }
        if !tail.is_empty() {
            why.push_str(&format!(" · {tail}"));
        }
        return launch_failed(ctx, &why);
    };
    finish_delivery(ctx, resume, pid);
}

/// Hay un agente nuevo (`pid`): se comprueba la entrega y se termina.
fn finish_delivery(ctx: &Ctx, resume: &Resume, pid: i64) {
    let state = ctx.cell.state();
    ctx.update(|s| s.reopened = true);

    // ── Entrega: el prompt viaja en `argv`, así que leerlo ahí la demuestra.
    ctx.phase(Phase::Sending, "comprobando la entrega");
    let mut delivery = "unconfirmed";
    let started = Instant::now();
    loop {
        let cmdline = agent_procs::proc_cmdline(&ctx.opts.proc_root, pid);
        if cmdline.iter().any(|arg| arg.contains(&state.handoff_path)) {
            delivery = "argv";
            break;
        }
        if cmdline.is_empty() || started.elapsed() >= DELIVERY_LIMIT {
            break;
        }
        std::thread::sleep(Duration::from_millis(250));
    }
    ctx.update(|s| s.delivery = Some(delivery.to_owned()));
    ctx.jobs()
        .remember_stale(&ctx.session, &ctx.pane, &resume.old_sid, &resume.old_transcript);
    ctx.done(if delivery == "argv" {
        ""
    } else {
        "no se pudo confirmar que el agente nuevo recibió el handoff; revisa el panel"
    });
}

// ───────────────────────────── peticiones ─────────────────────────────

/// Espera hasta que `ready(estado)` o venza `limit`.
pub(crate) async fn wait_until(
    cell: &JobCell,
    ready: impl Fn(&JobState) -> bool,
    limit: Duration,
) -> JobState {
    let mut rx = cell.tx.subscribe();
    let watching = async {
        loop {
            {
                let state = rx.borrow_and_update();
                if ready(&state) {
                    return state.clone();
                }
            }
            if rx.changed().await.is_err() {
                return cell.state();
            }
        }
    };
    tokio::time::timeout(limit, watching)
        .await
        .unwrap_or_else(|_| cell.state())
}

fn rejection(state: &JobState) -> Answer {
    let error = state.error.clone().unwrap_or(JobError {
        code: "internal".into(),
        message: "error".into(),
        phase: state.phase,
    });
    let status = state
        .rejected
        .and_then(|s| StatusCode::from_u16(s).ok())
        .unwrap_or(StatusCode::CONFLICT);
    let mut body = json!({"ok": false, "error": error.message, "code": error.code});
    if error.code == "busy_children" {
        body["busy"] = json!(true);
        body["activeChildren"] = json!(state.active_children);
    }
    reply(status, &body)
}

/// La respuesta de siempre de `handoff-terminate` (clientes sin `async`).
fn sync_reply(state: &JobState) -> Answer {
    if state.rejected.is_some() {
        return rejection(state);
    }
    let mut body = json!({
        "ok": state.phase == Phase::Done,
        "handoffId": state.handoff_id,
        "handoffPath": state.handoff_path,
        "closed": state.closed,
        "reopened": state.reopened,
        "job": state.to_json(),
    });
    match state.phase {
        Phase::Done => reply(StatusCode::OK, &body),
        Phase::Error => {
            let error = state.error.as_ref();
            body["error"] = json!(error.map(|e| e.message.as_str()).unwrap_or("error"));
            body["code"] = json!(error.map(|e| e.code.as_str()).unwrap_or("internal"));
            let status = if state.handoff_path.is_empty() {
                StatusCode::INTERNAL_SERVER_ERROR
            } else {
                StatusCode::BAD_GATEWAY
            };
            reply(status, &body)
        }
        _ => {
            body["error"] = json!("El handoff sigue en curso.");
            body["code"] = json!("still_running");
            reply(StatusCode::ACCEPTED, &body)
        }
    }
}

/// Estado con el que se va a contestar. Si no es terminal, el cliente se
/// queda siguiendo el trabajo: se marca `answered` (un rechazo posterior de
/// la validación previa ya no lo borra en silencio) y se vuelve a leer, por
/// si el rechazo llegó justo antes de la marca.
fn settle_answer(cell: &JobCell, state: JobState) -> JobState {
    if state.terminal() {
        return state;
    }
    cell.answered.store(true, Ordering::SeqCst);
    cell.state()
}

async fn respond(cell: &Arc<JobCell>, is_async: bool, attached: bool) -> Answer {
    if is_async {
        let state = wait_until(
            cell,
            |s| s.phase != Phase::Preparing || s.terminal(),
            ASYNC_WAIT,
        )
        .await;
        let state = settle_answer(cell, state);
        if state.rejected.is_some() {
            return rejection(&state);
        }
        return reply(
            StatusCode::ACCEPTED,
            &json!({"ok": true, "job": state.to_json(), "attached": attached}),
        );
    }
    let state = wait_until(cell, JobState::terminal, SYNC_WAIT).await;
    let state = settle_answer(cell, state);
    sync_reply(&state)
}

/// ¿Hay ahora mismo un agente (cualquiera) en el pane? Una sola consulta a
/// tmux; si falla o el pane no está, `false` (el reintento lo dirá mejor).
async fn pane_has_agent(native: &Arc<Native>, session: &str, pane: &str) -> bool {
    let opts = native.options().clone();
    let handle = Handle::current();
    let (session, pane) = (session.to_owned(), pane.to_owned());
    tokio::task::spawn_blocking(move || {
        let env = build_lightweight_env(&opts, handle);
        let Ok(facts) = read_pane_facts(&env, &opts.proc_root, &session, &pane, 1) else {
            return false;
        };
        if facts.dead || facts.pane_pid <= 0 {
            return false;
        }
        let agents = providers::agent_set(None, &env.registry);
        let aliases = providers::process_aliases(&agents, &env.registry);
        locate_agent(&opts.proc_root, &env.registry, &aliases, facts.pane_pid)
            .1
            .is_some()
    })
    .await
    .unwrap_or(false)
}

/// Deja el pane usable tras descartar un trabajo: sin el `remain-on-exit`
/// que puso y, si el trabajo cerró al agente y el pane quedó muerto, con un
/// shell nuevo (un pane muerto sin `remain-on-exit` se quedaría así).
async fn settle_dismissed(native: &Arc<Native>, cell: &JobCell) {
    let state = cell.state();
    let resume = cell.resume();
    if !resume.remain_set && !state.closed {
        return;
    }
    let tmux = &native.options().tmux;
    if resume.remain_set {
        let _ = tmux
            .run(&["set-option", "-p", "-u", "-t", &state.pane, "remain-on-exit"])
            .await;
    }
    let dead = tmux
        .run(&[
            "display-message",
            "-p",
            "-t",
            &state.pane,
            "#{session_name}\t#{pane_dead}",
        ])
        .await
        .ok()
        .filter(|out| out.ok)
        .is_some_and(|out| out.stdout.trim() == format!("{}\t1", state.session));
    if dead {
        let mut args = vec!["respawn-pane", "-k", "-t", state.pane.as_str()];
        if !resume.cwd.is_empty() && Path::new(&resume.cwd).is_dir() {
            args.extend(["-c", resume.cwd.as_str()]);
        }
        let _ = tmux.run(&args).await;
    }
}

pub(super) async fn handoff_terminate(native: &Arc<Native>, request: &Request) -> Answer {
    let data = light::data(request)?;
    let text = |key: &str| data.get(key).and_then(Value::as_str).unwrap_or("").to_owned();
    let session = text("session");
    let pane = text("pane");
    let reopen = data.get("reopen").and_then(Value::as_bool).unwrap_or(true);
    let force = data.get("force").and_then(Value::as_bool).unwrap_or(false);
    let is_async = data.get("async").and_then(Value::as_bool).unwrap_or(false);
    let action = text("action");
    let job_id = Some(text("jobId")).filter(|id| !id.is_empty());
    let goal = data
        .get("goal")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_owned);
    if !py::is_session(&session) || py::is_pane(&pane) != Some(true) {
        return reply(
            StatusCode::BAD_REQUEST,
            &json!({"ok": false, "error": "sesión y pane exactos requeridos", "code": "bad_request"}),
        );
    }
    if PROTECTED_EXIT_SESSIONS.contains(&session.as_str()) {
        return reply(
            StatusCode::FORBIDDEN,
            &json!({
                "ok": false,
                "error": format!("sesión interna protegida: {session}"),
                "code": "protected_session",
            }),
        );
    }
    let jobs = &native.context_guard.handoff_jobs;
    jobs.ensure_loaded(&native.options().hooks);

    let not_found = || {
        reply(
            StatusCode::CONFLICT,
            &json!({
                "ok": false,
                "error": "Ese aviso ya no existe o el trabajo ya no está en error.",
                "code": "job_not_found",
            }),
        )
    };
    if !action.is_empty() && job_id.is_none() {
        // El contrato exige `jobId`: sin él una acción vieja podría caer
        // sobre un trabajo nuevo del mismo pane.
        return reply(
            StatusCode::BAD_REQUEST,
            &json!({"ok": false, "error": "jobId requerido para esa acción", "code": "bad_request"}),
        );
    }
    match action.as_str() {
        "" => {}
        "dismiss" => {
            return match jobs.take_terminal(&session, &pane, job_id.as_deref()) {
                Some(cell) => {
                    settle_dismissed(native, &cell).await;
                    reply(StatusCode::OK, &json!({"ok": true, "job": Value::Null}))
                }
                None => not_found(),
            };
        }
        "retry" | "force_close" => {
            let Some(cell) =
                jobs.reactivate(&session, &pane, job_id.as_deref(), action == "force_close")
            else {
                return not_found();
            };
            spawn_runner(native, cell.clone(), Mode::Resume);
            return respond(&cell, true, false).await;
        }
        _ => {
            return reply(
                StatusCode::BAD_REQUEST,
                &json!({"ok": false, "error": "acción desconocida", "code": "bad_request"}),
            );
        }
    }

    // Como mucho dos vueltas: la segunda solo si otro cliente cambió el
    // trabajo en `error` mientras se miraba el pane.
    for _ in 0..3 {
        let fresh = || JobState::handoff(&session, &pane, reopen, force, goal.clone());
        match jobs.claim(fresh()) {
            Claim::New(cell) => {
                spawn_runner(native, cell.clone(), Mode::Fresh);
                return respond(&cell, is_async, false).await;
            }
            Claim::Active(cell) => {
                if cell.state().kind != Kind::Handoff {
                    return reply(
                        StatusCode::CONFLICT,
                        &json!({
                            "ok": false,
                            "error": "Ya se está cerrando el agente de este panel.",
                            "code": "operation_in_progress",
                        }),
                    );
                }
                // Otra superficie ya lo disparó: se observa el mismo trabajo.
                return respond(&cell, is_async, true).await;
            }
            Claim::RecentDone(state) => {
                return reply(
                    StatusCode::OK,
                    &json!({
                        "ok": true,
                        "alreadyDone": true,
                        "handoffId": state.handoff_id,
                        "handoffPath": state.handoff_path,
                        "closed": state.closed,
                        "reopened": state.reopened,
                        "job": state.to_json(),
                    }),
                );
            }
            Claim::Failed(old) => {
                if pane_has_agent(native, &session, &pane).await {
                    // Hay un agente AHORA (el mismo u otro que el usuario
                    // abrió a mano): el trabajo viejo —su handoff, su cuenta,
                    // su comando— ya no vale. Se descarta y se empieza de
                    // cero con los parámetros de ESTA petición.
                    if let Some(cell) = jobs.replace_failed(&old, fresh()) {
                        spawn_runner(native, cell.clone(), Mode::Fresh);
                        return respond(&cell, is_async, false).await;
                    }
                    continue;
                }
                // Shell libre: un clic nuevo retoma el trabajo fallido con
                // el mismo handoff, cuenta y permisos (un cliente viejo no
                // conoce `retry`).
                let id = old.state().id;
                if let Some(cell) = jobs.reactivate(&session, &pane, Some(&id), false) {
                    spawn_runner(native, cell.clone(), Mode::Resume);
                    return respond(&cell, is_async, false).await;
                }
            }
        }
    }
    not_found()
}

fn percent_decode(raw: &str) -> String {
    let bytes = raw.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        let hex = |b: u8| (b as char).to_digit(16);
        match bytes[i] {
            b'%' if bytes.len() >= i + 3 => {
                match (hex(bytes[i + 1]), hex(bytes[i + 2])) {
                    (Some(hi), Some(lo)) => {
                        out.push((hi * 16 + lo) as u8);
                        i += 3;
                        continue;
                    }
                    _ => out.push(b'%'),
                }
            }
            b'+' => out.push(b' '),
            other => out.push(other),
        }
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

/// `GET /api/session/handoff-status?session=&pane=`.
pub(super) async fn handoff_status(native: &Arc<Native>, request: &Request) -> Answer {
    let query = request.target.split_once('?').map(|(_, q)| q).unwrap_or("");
    let param = |name: &str| -> String {
        query
            .split('&')
            .find_map(|pair| {
                let (k, v) = pair.split_once('=')?;
                (k == name).then(|| percent_decode(v))
            })
            .unwrap_or_default()
    };
    let session = param("session");
    let pane = param("pane");
    if !py::is_session(&session) || py::is_pane(&pane) != Some(true) {
        return reply(
            StatusCode::BAD_REQUEST,
            &json!({"ok": false, "error": "sesión y pane exactos requeridos", "code": "bad_request"}),
        );
    }
    let jobs = &native.context_guard.handoff_jobs;
    jobs.ensure_loaded(&native.options().hooks);
    let job = jobs.get(&session, &pane).map(|state| state.to_json());
    reply(StatusCode::OK, &json!({"ok": true, "job": job}))
}

/// Resultado del cierre de `exit-pane`.
pub(super) enum ExitOutcome {
    /// Cerró (o no había agente).
    Done(JobState),
    /// Respuesta ya armada (rechazo o fallo).
    Reply(Answer),
}

/// El cierre de `exit-pane` como trabajo `exit`: mismo candado y mismas
/// reglas que el handoff. Con `keep_terminal == false` el corredor cierra
/// también el pane (y la pestaña si era el último).
pub(super) async fn run_exit(
    native: &Arc<Native>,
    session: &str,
    pane: &str,
    keep_terminal: bool,
) -> ExitOutcome {
    let jobs = &native.context_guard.handoff_jobs;
    jobs.ensure_loaded(&native.options().hooks);
    // Un trabajo terminal anterior no estorba a «Terminar», pero solo se
    // descarta cuando el `exit` pasa su validación: si se rechaza, el aviso
    // del handoff fallido (con su «Reintentar») sigue ahí.
    let claimed = jobs.claim_over_terminal(JobState::exit(session, pane, keep_terminal));
    let (cell, displaced, attached) = match claimed {
        Ok((cell, displaced)) => (cell, displaced, false),
        Err(active) => {
            let running = active.state();
            if running.kind == Kind::Exit && running.keep_terminal == keep_terminal {
                // Doble «Terminar»: el segundo observa el mismo trabajo.
                (active, None, true)
            } else {
                return ExitOutcome::Reply(reply(
                    StatusCode::CONFLICT,
                    &json!({
                        "ok": false,
                        "error": "Hay un handoff en curso en este panel; espera a que termine.",
                        "code": "handoff_in_progress",
                    }),
                ));
            }
        }
    };
    if !attached {
        spawn_runner(native, cell.clone(), Mode::Fresh);
    }
    let state = wait_until(&cell, JobState::terminal, Duration::from_secs(60)).await;
    let state = settle_answer(&cell, state);
    if state.rejected.is_some() {
        if let Some(old) = displaced {
            jobs.restore(old);
        }
        return ExitOutcome::Reply(rejection(&state));
    }
    match state.phase {
        Phase::Done => ExitOutcome::Done(state),
        _ => {
            let error = state.error.as_ref();
            ExitOutcome::Reply(reply(
                StatusCode::BAD_GATEWAY,
                &json!({
                    "ok": false,
                    "exited": state.closed,
                    "closedPane": false,
                    "closedTab": false,
                    "error": error
                        .map(|e| e.message.as_str())
                        .unwrap_or("El agente no cerró a tiempo."),
                    "code": error.map(|e| e.code.as_str()).unwrap_or("agent_stuck"),
                    "job": state.to_json(),
                }),
            ))
        }
    }
}

/// Foto de todo lo que cuelga de un pane (la raíz incluida), para limpiar
/// después de un `kill-pane`.
pub(super) fn pane_tree(opts: &NativeOptions, pane_pid: i64) -> Vec<proc_tree::ProcRef> {
    if pane_pid <= 1 {
        return Vec::new();
    }
    ProcTable::read(&opts.proc_root).subtree(pane_pid)
}

/// Termina lo que sobrevivió al `SIGHUP` de `kill-pane`. Devuelve cuántos
/// siguen vivos.
pub(super) fn reap_pane_tree(opts: &NativeOptions, tree: &[proc_tree::ProcRef]) -> usize {
    // Margen para que el `SIGHUP` de tmux haga su trabajo primero.
    let deadline = Instant::now() + Duration::from_millis(600);
    while Instant::now() < deadline
        && tree.iter().any(|p| proc_tree::alive(&opts.proc_root, p))
    {
        std::thread::sleep(Duration::from_millis(60));
    }
    proc_tree::reap(&opts.proc_root, tree, Duration::from_secs(2)).len()
}

#[cfg(test)]
mod tests {
    use super::super::tests::{temp_dir, test_post};
    use super::*;
    use crate::dash::native::tmux::{Tmux, private_socket};
    use comandos_runtime::session_operations::Journal;
    use std::net::{Ipv4Addr, SocketAddr};
    use std::sync::atomic::AtomicUsize;

    /// Agente falso: un script llamado `claude` (así lo reconoce el registro
    /// de motores). Sale con `/exit`; con marcas en su carpeta puede fallar
    /// una vez, ignorar el cierre o lanzar hijos.
    const FAKE_AGENT: &str = r#"#!/bin/sh
D="$(dirname "$0")"
if [ -e "$D/fail-once" ]; then rm -f "$D/fail-once"; echo "boom: no arranca"; exit 3; fi
echo "FAKE_AGENT_READY $*"
if [ -e "$D/spawn-kids" ]; then rm -f "$D/spawn-kids"; sleep 300 & "$D/mcp-server-fake" & fi
if [ -e "$D/stubborn" ]; then trap '' TERM INT HUP; while :; do sleep 1; done; fi
if [ -e "$D/term-mark" ]; then trap 'touch "$D/got-term"; exit 0' TERM; while :; do sleep 0.2; done; fi
while IFS= read -r line; do case "$line" in */exit*) exit 0;; esac; done
"#;

    /// Servidor tmux privado que se cierra SIEMPRE (también si la prueba
    /// falla): `kill-server` con su `-S` y después se borra la carpeta.
    struct Rig {
        dir: PathBuf,
        tmux_dir: PathBuf,
        tmux: Tmux,
        native: Arc<Native>,
        bin: PathBuf,
        pane: String,
    }

    impl Drop for Rig {
        fn drop(&mut self) {
            let _ = std::process::Command::new("tmux")
                .arg("-f")
                .arg("/dev/null")
                .arg("-S")
                .arg(private_socket(&self.tmux_dir))
                .arg("kill-server")
                .stdin(std::process::Stdio::null())
                .stdout(std::process::Stdio::null())
                .stderr(std::process::Stdio::null())
                .status();
            let _ = fs::remove_dir_all(&self.dir);
        }
    }

    const SESSION: &str = "hj";

    impl Rig {
        /// `root_agent`: la raíz del pane es el agente (sin shell debajo).
        async fn new(tag: &str, root_agent: bool, marks: &[&str]) -> Option<Rig> {
            let dir = temp_dir(tag);
            let hooks = dir.join(".claude/hooks");
            fs::create_dir_all(&hooks).unwrap();
            let bin = dir.join("bin");
            fs::create_dir_all(&bin).unwrap();
            for (name, body) in [
                ("claude", FAKE_AGENT),
                ("mcp-server-fake", "#!/bin/sh\nwhile :; do sleep 1; done\n"),
            ] {
                let path = bin.join(name);
                fs::write(&path, body).unwrap();
                fs::set_permissions(&path, fs::Permissions::from_mode(0o755)).unwrap();
            }
            for mark in marks {
                fs::write(bin.join(mark), "").unwrap();
            }
            let agent = bin.join("claude").display().to_string();
            fs::write(
                hooks.join("cc-notify.conf"),
                format!("AGENT_FRESH_CLAUDE=\"{agent}\"\n"),
            )
            .unwrap();
            let tmux_dir = dir.join("tmux-sock");
            fs::create_dir_all(&tmux_dir).unwrap();
            let tmux = Tmux::private(&tmux_dir);
            let command = if root_agent {
                agent.clone()
            } else {
                "bash --norc --noprofile".to_owned()
            };
            let cwd = dir.display().to_string();
            let started = tmux
                .run(&[
                    "new-session", "-d", "-x", "160", "-y", "40", "-s", SESSION, "-c", &cwd,
                    &command,
                ])
                .await;
            let state_db = hooks.join("app-state.sqlite3");
            let mut opts = NativeOptions::for_home(&dir, state_db);
            opts.tmux = tmux.clone();
            opts.repo_root = Some(PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../.."));
            let mut rig = Rig {
                dir,
                tmux_dir,
                tmux,
                native: Arc::new(Native::new(opts)),
                bin,
                pane: String::new(),
            };
            if !started.is_ok_and(|out| out.ok) {
                // Sin tmux en esta máquina la prueba no aplica.
                return None;
            }
            let panes = rig
                .tmux
                .run(&["list-panes", "-t", "=hj", "-F", "#{pane_id}"])
                .await
                .unwrap();
            rig.pane = panes.stdout.lines().next().unwrap_or("").trim().to_owned();
            assert!(rig.pane.starts_with('%'), "pane={:?}", rig.pane);
            if !root_agent {
                rig.keys("echo WORKING_CONTEXT_LINE").await;
                rig.keys(&agent).await;
            }
            rig.wait_screen("FAKE_AGENT_READY").await;
            Some(rig)
        }

        async fn keys(&self, line: &str) {
            let _ = self
                .tmux
                .run(&["send-keys", "-t", &self.pane, "-l", "--", line])
                .await;
            let _ = self.tmux.run(&["send-keys", "-t", &self.pane, "Enter"]).await;
        }

        async fn screen(&self) -> String {
            self.tmux
                .run(&["capture-pane", "-p", "-t", &self.pane, "-S", "-40"])
                .await
                .map(|out| out.stdout)
                .unwrap_or_default()
        }

        async fn wait_screen(&self, needle: &str) {
            for _ in 0..100 {
                if self.screen().await.contains(needle) {
                    return;
                }
                tokio::time::sleep(Duration::from_millis(50)).await;
            }
            panic!("{needle:?} never showed up: {:?}", self.screen().await);
        }

        async fn post(&self, target: &str, data: Value) -> (StatusCode, Value) {
            let route = if target.ends_with("exit-pane") {
                ContextGuardRoute::ExitPane
            } else {
                ContextGuardRoute::HandoffTerminate
            };
            body_of(answer(&self.native, route, &test_post(target, data)).await)
        }

        async fn handoff(&self, extra: Value) -> (StatusCode, Value) {
            let mut data = json!({"session": SESSION, "pane": self.pane});
            for (key, value) in extra.as_object().unwrap() {
                data[key] = value.clone();
            }
            self.post("/api/session/handoff-terminate", data).await
        }

        async fn status(&self) -> Value {
            status_of(&self.native, SESSION, &self.pane).await
        }

        /// Sondea el estado hasta una fase terminal.
        async fn wait_terminal(&self) -> Value {
            for _ in 0..600 {
                let job = self.status().await;
                if matches!(job["phase"].as_str(), Some("done" | "error")) {
                    return job;
                }
                tokio::time::sleep(Duration::from_millis(50)).await;
            }
            panic!("job never finished: {}", self.status().await);
        }

        async fn pane_pid(&self) -> i64 {
            let out = self
                .tmux
                .run(&["display-message", "-p", "-t", &self.pane, "#{pane_pid}"])
                .await
                .unwrap();
            out.stdout.trim().parse().unwrap_or(0)
        }

        /// La foto del pane como la toma el corredor: raíz, miembros y agente.
        async fn photo(&self) -> (i64, Vec<Member>, Option<Member>) {
            let pane_pid = self.pane_pid().await;
            let opts = self.native.options().clone();
            let registry = load_providers_json(&opts);
            let agents = providers::agent_set(None, &registry);
            let aliases = providers::process_aliases(&agents, &registry);
            let (members, agent) = locate_agent(&opts.proc_root, &registry, &aliases, pane_pid);
            (pane_pid, members, agent)
        }

        async fn agents(&self) -> usize {
            self.photo()
                .await
                .1
                .iter()
                .filter(|m| m.class == Class::Agent && !m.proc_ref.zombie())
                .count()
        }

        async fn wait_agents(&self, wanted: usize) {
            for _ in 0..100 {
                if self.agents().await == wanted {
                    return;
                }
                tokio::time::sleep(Duration::from_millis(50)).await;
            }
            panic!("expected {wanted} agents, screen: {:?}", self.screen().await);
        }

        fn hooks(&self) -> PathBuf {
            self.dir.join(".claude/hooks")
        }

        fn jobs(&self) -> &HandoffJobs {
            let jobs = &self.native.context_guard.handoff_jobs;
            jobs.ensure_loaded(&self.hooks());
            jobs
        }

        fn cell(&self) -> Arc<JobCell> {
            self.jobs()
                .cells()
                .get(&(SESSION.to_owned(), self.pane.clone()))
                .cloned()
                .expect("a job for the pane")
        }

        fn job_file_json(&self) -> Value {
            let file = job_file(
                &self.hooks().join("session-handoffs/.jobs"),
                SESSION,
                &self.pane,
            );
            serde_json::from_slice(&fs::read(file).unwrap()).unwrap()
        }

        /// «Reinicia el tablero»: otro `Native` sobre el mismo HOME y el
        /// mismo tmux privado.
        async fn restart(&mut self) {
            self.native.shutdown().await;
            let mut opts =
                NativeOptions::for_home(&self.dir, self.hooks().join("app-state.sqlite3"));
            opts.tmux = self.tmux.clone();
            opts.repo_root = Some(PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../.."));
            self.native = Arc::new(Native::new(opts));
        }

        /// Un `Ctx` como el del corredor, con el tmux envuelto por `wrap`.
        fn ctx(&self, cell: Arc<JobCell>, wrap: impl FnOnce(TmuxSync) -> TmuxSync) -> Ctx {
            let opts = self.native.options().clone();
            let handle = Handle::current();
            let mut env = build_lightweight_env(&opts, handle.clone());
            env.tmux = wrap(env.tmux.clone());
            new_ctx(self.native.clone(), handle, opts, env, cell)
        }

        /// Corre el corredor con `ctx` como lo haría `spawn_runner`.
        async fn run(&self, ctx: Ctx, mode: Mode) {
            tokio::task::spawn_blocking(move || run_job(&ctx, mode, None, 0))
                .await
                .unwrap();
        }

        /// Deja en el pane un trabajo de handoff en `error` (`launch_failed`,
        /// agente cerrado, shell libre) y devuelve su respuesta.
        async fn failed_launch(&self) -> Value {
            fs::write(self.bin.join("fail-once"), "").unwrap();
            let (status, body) = self.handoff(json!({"reopen": true})).await;
            assert_eq!(status, StatusCode::BAD_GATEWAY, "{body}");
            assert_eq!(body["code"], "launch_failed");
            assert_eq!(self.agents().await, 0);
            body
        }
    }

    /// tmux que falla las primeras `fails` llamadas a `command` (siempre, si
    /// es `usize::MAX`) y después contesta el de verdad.
    fn flaky(command: &'static str, fails: Arc<AtomicUsize>) -> impl FnOnce(TmuxSync) -> TmuxSync {
        move |real: TmuxSync| -> TmuxSync {
            Arc::new(move |args: &[&str]| {
                if args.first() == Some(&command) {
                    let left = fails.load(Ordering::SeqCst);
                    if left > 0 {
                        if left != usize::MAX {
                            fails.store(left - 1, Ordering::SeqCst);
                        }
                        return Err("tmux no respondió".to_owned());
                    }
                }
                real(args)
            })
        }
    }

    fn body_of(answer: Answer) -> (StatusCode, Value) {
        let Ok(reply) = answer else {
            panic!("handler fault");
        };
        let crate::ReplyBody::Bytes(bytes) = reply.body else {
            panic!("expected bytes body");
        };
        (reply.status, serde_json::from_slice(&bytes).unwrap())
    }

    async fn status_of(native: &Arc<Native>, session: &str, pane: &str) -> Value {
        let request = Request {
            method: http::Method::GET,
            target: format!(
                "/api/session/handoff-status?session={session}&pane={}",
                pane.replace('%', "%25")
            ),
            peer: SocketAddr::from((Ipv4Addr::LOCALHOST, 0)),
            headers: Vec::new(),
            body: bytes::Bytes::new(),
            data: None,
            internal_producer: false,
        };
        let (status, body) =
            body_of(answer(native, ContextGuardRoute::HandoffStatus, &request).await);
        assert_eq!(status, StatusCode::OK);
        body["job"].clone()
    }

    fn pid_alive(pid: i64) -> bool {
        proc_tree::read_proc(Path::new("/proc"), pid).is_some_and(|p| !p.zombie())
    }

    #[tokio::test]
    async fn phases_run_in_order_delivery_is_confirmed_and_second_click_starts_nothing() {
        let Some(rig) = Rig::new("job-happy", false, &[]).await else {
            return;
        };
        let (status, body) = rig.handoff(json!({"reopen": true})).await;
        assert_eq!(status, StatusCode::OK, "{body}");
        assert_eq!(body["ok"], true);
        assert_eq!(body["closed"], true);
        assert_eq!(body["reopened"], true);
        let job = &body["job"];
        assert_eq!(job["phase"], "done");
        assert_eq!(job["kind"], "handoff");
        assert_eq!(job["harness"], "claude");
        assert_eq!(job["delivery"], "argv", "the new agent must carry the handoff in argv");
        assert_eq!(
            job["phases"],
            json!(["preparing", "saving", "closing", "cleaning", "starting", "sending", "done"])
        );
        assert_eq!(job["step"], 7);
        assert_eq!(job["steps"], 7);
        assert!(job["error"].is_null());

        let handoff_path = PathBuf::from(body["handoffPath"].as_str().unwrap());
        let mode = fs::metadata(&handoff_path).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode, 0o600, "handoff file must be 0600");
        let content = fs::read_to_string(&handoff_path).unwrap();
        assert!(content.contains("# Handoff de ComandOS"));
        assert!(content.contains("WORKING_CONTEXT_LINE"));
        assert!(handoff_path.with_extension("meta.json").is_file());

        // Exactamente un agente (el nuevo) y con el handoff en pantalla.
        assert_eq!(rig.agents().await, 1);
        assert!(rig.screen().await.contains("Read the handoff at"));

        // Estado y feed lo publican; la validación previa no dejó candado.
        assert_eq!(rig.status().await["phase"], "done");
        let listed = rig.native.context_guard.handoff_jobs.list_json();
        assert_eq!(listed.len(), 1);
        assert_eq!(listed[0]["id"], job["id"]);

        // Segundo clic justo después de «listo»: devuelve el terminado y NO
        // mata la sesión nueva ni escribe otro handoff.
        let files_before = fs::read_dir(handoff_path.parent().unwrap()).unwrap().count();
        let (status, again) = rig.handoff(json!({"reopen": true, "force": true})).await;
        assert_eq!(status, StatusCode::OK, "{again}");
        assert_eq!(again["alreadyDone"], true);
        assert_eq!(again["job"]["id"], job["id"]);
        assert_eq!(
            fs::read_dir(handoff_path.parent().unwrap()).unwrap().count(),
            files_before
        );
        assert_eq!(rig.agents().await, 1);
        // Un trabajo terminado no deja archivo de trabajo.
        let jobs_dir = handoff_path.parent().unwrap().join(".jobs");
        assert_eq!(fs::read_dir(&jobs_dir).map(|d| d.count()).unwrap_or(0), 0);
        rig.native.shutdown().await;
    }

    #[tokio::test]
    async fn handoff_on_pane_root_agent_respawns_instead_of_losing_the_tab() {
        let Some(rig) = Rig::new("job-root", true, &[]).await else {
            return;
        };
        let (status, body) = rig.handoff(json!({"reopen": true})).await;
        assert_eq!(status, StatusCode::OK, "{body}");
        assert_eq!(body["reopened"], true);
        assert_eq!(body["job"]["delivery"], "argv");
        // El pane (y con él la sesión/pestaña) sigue existiendo.
        let panes = rig
            .tmux
            .run(&["list-panes", "-t", "=hj", "-F", "#{pane_id} #{pane_dead}"])
            .await
            .unwrap();
        assert_eq!(panes.stdout.trim(), format!("{} 0", rig.pane));
        assert_eq!(rig.agents().await, 1);
        // `remain-on-exit` no queda puesto en el pane.
        let option = rig
            .tmux
            .run(&["show-options", "-p", "-t", &rig.pane, "remain-on-exit"])
            .await
            .unwrap();
        assert_eq!(option.stdout.trim(), "");
        rig.native.shutdown().await;
    }

    #[tokio::test]
    async fn no_agent_never_signals_or_types_into_a_foreign_program() {
        let Some(rig) = Rig::new("job-noagent", false, &[]).await else {
            return;
        };
        // Sale el agente y queda un programa ajeno al frente.
        rig.keys("/exit").await;
        tokio::time::sleep(Duration::from_millis(300)).await;
        rig.keys("sleep 300").await;
        tokio::time::sleep(Duration::from_millis(300)).await;
        let before = rig.screen().await;
        let (status, body) = rig.handoff(json!({"reopen": true})).await;
        assert_eq!(status, StatusCode::CONFLICT, "{body}");
        assert_eq!(body["code"], "no_agent");
        assert!(body.get("busy").is_none(), "only busy_children may offer force");
        assert_eq!(rig.screen().await, before, "nothing may be typed");
        assert!(rig.status().await.is_null(), "a rejected request leaves no job");
        // «Terminar» sobre un pane sin agente: éxito sin tocar el programa.
        let (status, body) = rig
            .post(
                "/api/session/exit-pane",
                json!({"session": SESSION, "pane": rig.pane, "closeTerminal": false}),
            )
            .await;
        assert_eq!(status, StatusCode::OK, "{body}");
        assert_eq!(body["exited"], true);
        let out = rig
            .tmux
            .run(&["display-message", "-p", "-t", &rig.pane, "#{pane_current_command}"])
            .await
            .unwrap();
        assert_eq!(out.stdout.trim(), "sleep", "the foreign program must survive");
        rig.native.shutdown().await;
    }

    #[tokio::test]
    async fn dropped_request_keeps_the_job_and_a_second_surface_attaches() {
        let Some(rig) = Rig::new("job-drop", false, &[]).await else {
            return;
        };
        // El cliente corta a los 40 ms: el future de la petición se descarta.
        let request = test_post(
            "/api/session/handoff-terminate",
            json!({"session": SESSION, "pane": rig.pane, "reopen": true}),
        );
        let cut = tokio::time::timeout(
            Duration::from_millis(40),
            answer(&rig.native, ContextGuardRoute::HandoffTerminate, &request),
        )
        .await;
        assert!(cut.is_err(), "the request must still be running when it is cut");
        assert!(rig.native.context_guard.handoff_jobs.active(SESSION, &rig.pane));

        // Otra superficie dispara a la vez: se adjunta, nunca 409 ni «forzar».
        let (status, second) = rig.handoff(json!({"reopen": true, "async": true})).await;
        assert_eq!(status, StatusCode::ACCEPTED, "{second}");
        assert_eq!(second["attached"], true);
        let id = second["job"]["id"].clone();
        // Y «Terminar» en paralelo se rechaza con su propio código.
        let (status, exit) = rig
            .post(
                "/api/session/exit-pane",
                json!({"session": SESSION, "pane": rig.pane, "closeTerminal": true}),
            )
            .await;
        assert_eq!(status, StatusCode::CONFLICT, "{exit}");
        assert_eq!(exit["code"], "handoff_in_progress");

        let job = rig.wait_terminal().await;
        assert_eq!(job["phase"], "done", "{job}");
        assert_eq!(job["id"], id);
        assert_eq!(job["reopened"], true);
        assert_eq!(rig.agents().await, 1, "exactly one new agent, not two");
        let handoffs = fs::read_dir(rig.dir.join(".claude/hooks/session-handoffs"))
            .unwrap()
            .flatten()
            .filter(|e| e.path().extension().is_some_and(|x| x == "md"))
            .count();
        assert_eq!(handoffs, 1, "one handoff document, not one per click");
        rig.native.shutdown().await;
    }

    #[tokio::test]
    async fn launch_failure_is_reported_and_retry_reuses_handoff_and_identity() {
        let Some(rig) = Rig::new("job-retry", false, &[]).await else {
            return;
        };
        // El primer arranque de la sesión nueva falla.
        fs::write(rig.bin.join("fail-once"), "").unwrap();
        let (status, body) = rig.handoff(json!({"reopen": true})).await;
        assert_eq!(status, StatusCode::BAD_GATEWAY, "{body}");
        assert_eq!(body["ok"], false);
        assert_eq!(body["code"], "launch_failed");
        assert_eq!(body["closed"], true);
        assert_eq!(body["reopened"], false);
        assert!(body["error"].as_str().unwrap().contains("boom: no arranca"), "{body}");
        let job = &body["job"];
        assert_eq!(job["phase"], "error");
        assert_eq!(job["error"]["phase"], "starting");
        assert_eq!(job["step"], 5);
        assert_eq!(job["actions"], json!(["retry", "dismiss"]));
        let handoff_id = body["handoffId"].clone();
        assert_eq!(rig.agents().await, 0);
        // El error sobrevive en disco (reinicio del tablero).
        let job_files = rig.dir.join(".claude/hooks/session-handoffs/.jobs");
        assert_eq!(fs::read_dir(&job_files).unwrap().count(), 1);

        // «Forzar cierre» no se ofreció: se rechaza.
        let (status, refused) = rig
            .handoff(json!({"action": "force_close", "jobId": job["id"]}))
            .await;
        assert_eq!(status, StatusCode::CONFLICT);
        assert_eq!(refused["code"], "job_not_found");

        let (status, retried) = rig
            .handoff(json!({"action": "retry", "jobId": job["id"]}))
            .await;
        assert_eq!(status, StatusCode::ACCEPTED, "{retried}");
        let done = rig.wait_terminal().await;
        assert_eq!(done["phase"], "done", "{done}");
        assert_eq!(done["id"], job["id"]);
        assert_eq!(done["handoffId"], handoff_id, "same handoff document");
        assert_eq!(done["reopened"], true);
        assert_eq!(done["delivery"], "argv");
        assert_eq!(rig.agents().await, 1);
        let handoffs = fs::read_dir(rig.dir.join(".claude/hooks/session-handoffs"))
            .unwrap()
            .flatten()
            .filter(|e| e.path().extension().is_some_and(|x| x == "md"))
            .count();
        assert_eq!(handoffs, 1);
        rig.native.shutdown().await;
    }

    #[tokio::test]
    async fn handoff_reaps_infra_keeps_dev_servers_and_exit_kills_everything() {
        let Some(rig) = Rig::new("job-tree", false, &["spawn-kids"]).await else {
            return;
        };
        tokio::time::sleep(Duration::from_millis(300)).await;
        let (status, body) = rig.handoff(json!({"reopen": true})).await;
        assert_eq!(status, StatusCode::OK, "{body}");
        let survivors: Vec<String> = body["job"]["survivors"]
            .as_array()
            .unwrap()
            .iter()
            .map(|s| s.as_str().unwrap().to_owned())
            .collect();
        // El servidor de desarrollo (`sleep 300`) se conserva y se lista…
        let kept = survivors
            .iter()
            .find(|s| s.starts_with("sleep 300 ("))
            .unwrap_or_else(|| panic!("sleep must be listed: {survivors:?}"));
        let kept_pid: i64 = kept
            .trim_end_matches(')')
            .rsplit('(')
            .next()
            .unwrap()
            .parse()
            .unwrap();
        assert!(pid_alive(kept_pid));
        // …y el servidor MCP del agente viejo se limpió.
        assert!(
            !survivors.iter().any(|s| s.contains("mcp-server-fake")),
            "{survivors:?}"
        );
        let mcp_left = ProcTable::read(Path::new("/proc"))
            .subtree(1)
            .iter()
            .filter(|p| {
                agent_procs::proc_cmdline(Path::new("/proc"), p.pid)
                    .iter()
                    .any(|a| a.starts_with(rig.bin.to_str().unwrap()) && a.ends_with("mcp-server-fake"))
            })
            .count();
        assert_eq!(mcp_left, 0, "the old agent's MCP server must be gone");

        // «Terminar y cerrar»: el agente nuevo lanza hijos y se va todo.
        fs::write(rig.bin.join("spawn-kids"), "").unwrap();
        let (_, second) = rig
            .handoff(json!({"action": "dismiss", "jobId": body["job"]["id"]}))
            .await;
        assert_eq!(second["ok"], true);
        rig.keys("/exit").await;
        tokio::time::sleep(Duration::from_millis(300)).await;
        rig.keys(rig.bin.join("claude").to_str().unwrap()).await;
        tokio::time::sleep(Duration::from_millis(500)).await;
        assert_eq!(rig.agents().await, 1);
        let pane_pid: i64 = rig
            .tmux
            .run(&["display-message", "-p", "-t", &rig.pane, "#{pane_pid}"])
            .await
            .unwrap()
            .stdout
            .trim()
            .parse()
            .unwrap();
        let tree = ProcTable::read(Path::new("/proc")).subtree(pane_pid);
        assert!(tree.len() >= 4, "shell + agent + kids: {tree:?}");
        let (status, exit) = rig
            .post(
                "/api/session/exit-pane",
                json!({"session": SESSION, "pane": rig.pane, "closeTerminal": true}),
            )
            .await;
        assert_eq!(status, StatusCode::OK, "{exit}");
        assert_eq!(exit["ok"], true);
        assert_eq!(exit["closedPane"], true);
        assert_eq!(exit["leftoverProcesses"], 0);
        // Contrato: la respuesta de «Terminar y cerrar» también trae `job`.
        assert_eq!(exit["job"]["kind"], "exit");
        assert_eq!(exit["job"]["phase"], "done");
        for proc_ref in &tree {
            assert!(
                !proc_tree::alive(Path::new("/proc"), proc_ref),
                "survived the pane close: {proc_ref:?}"
            );
        }
        assert!(rig.status().await.is_null());
        // El que se conservó a propósito lo cierra la prueba.
        let _ = proc_tree::reap(
            Path::new("/proc"),
            &proc_tree::read_proc(Path::new("/proc"), kept_pid)
                .into_iter()
                .collect::<Vec<_>>(),
            Duration::from_millis(500),
        );
        rig.native.shutdown().await;
    }

    #[tokio::test]
    async fn stubborn_agent_is_killed_verified_before_reporting_closed() {
        let Some(rig) = Rig::new("job-stubborn", false, &["stubborn"]).await else {
            return;
        };
        let (status, body) = rig.handoff(json!({"reopen": false})).await;
        assert_eq!(status, StatusCode::OK, "{body}");
        assert_eq!(body["closed"], true);
        assert_eq!(body["reopened"], false);
        assert_eq!(
            body["job"]["phases"],
            json!(["preparing", "saving", "closing", "cleaning", "done"])
        );
        assert_eq!(rig.agents().await, 0, "SIGKILL must have closed it");
        rig.native.shutdown().await;
    }

    #[tokio::test]
    async fn restart_marks_a_running_job_failed_and_dismiss_clears_it() {
        let dir = temp_dir("job-restart");
        let hooks = dir.join(".claude/hooks");
        let jobs_dir = hooks.join("session-handoffs/.jobs");
        fs::create_dir_all(&jobs_dir).unwrap();
        let mut state = JobState::handoff("term-x", "%7", true, false, None);
        state.phase = Phase::Closing;
        state.handoff_id = "term-x-p7-1".into();
        // El archivo solo se escribe al cambiar de fase: el cliente ya pudo
        // ver un `seq` bastante mayor que este.
        state.seq = 3;
        let file = job_file(&jobs_dir, "term-x", "%7");
        fs::write(&file, state.to_json().to_string()).unwrap();
        fs::write(jobs_dir.join("garbage.json"), "{not json").unwrap();

        let native = Arc::new(Native::new(NativeOptions::for_home(
            &dir,
            hooks.join("app-state.sqlite3"),
        )));
        let job = status_of(&native, "term-x", "%7").await;
        assert_eq!(job["phase"], "error");
        assert_eq!(job["error"]["code"], "server_restarted");
        assert_eq!(job["error"]["phase"], "closing");
        assert_eq!(job["step"], 3);
        assert_eq!(job["actions"], json!(["retry", "dismiss"]));
        assert!(
            job["seq"].as_u64().unwrap() >= 3 + RESTART_SEQ_JUMP,
            "seq must jump past anything the client saw before the restart: {job}"
        );
        assert!(!jobs_dir.join("garbage.json").exists());
        let mode = fs::metadata(&file).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode, 0o600);

        // Una acción sin `jobId` es una petición mal formada, no un comodín.
        for action in ["dismiss", "retry", "force_close"] {
            let request = test_post(
                "/api/session/handoff-terminate",
                json!({"session": "term-x", "pane": "%7", "action": action}),
            );
            let (status, body) =
                body_of(answer(&native, ContextGuardRoute::HandoffTerminate, &request).await);
            assert_eq!(status, StatusCode::BAD_REQUEST, "{action}: {body}");
            assert_eq!(body["code"], "bad_request");
        }
        assert_eq!(status_of(&native, "term-x", "%7").await["phase"], "error");

        let request = test_post(
            "/api/session/handoff-terminate",
            json!({"session": "term-x", "pane": "%7", "action": "dismiss", "jobId": job["id"]}),
        );
        let (status, body) =
            body_of(answer(&native, ContextGuardRoute::HandoffTerminate, &request).await);
        assert_eq!(status, StatusCode::OK);
        assert!(body["job"].is_null());
        assert!(!file.exists());
        assert!(status_of(&native, "term-x", "%7").await.is_null());
        native.shutdown().await;
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn registry_attaches_expires_prunes_and_suppresses_stale_alerts() {
        let jobs = HandoffJobs::default();
        let Claim::New(cell) = jobs.claim(JobState::handoff("s", "%1", true, false, None)) else {
            panic!("first claim must be new");
        };
        assert!(jobs.active("s", "%1"));
        assert!(matches!(
            jobs.claim(JobState::handoff("s", "%1", true, true, None)),
            Claim::Active(_)
        ));
        assert!(matches!(
            jobs.claim(JobState::exit("s", "%1", false)),
            Claim::Active(_)
        ));
        // Otro pane de la misma sesión no se ve afectado.
        assert!(matches!(
            jobs.claim(JobState::handoff("s", "%2", true, false, None)),
            Claim::New(_)
        ));
        // Sin alerta de contexto a media operación.
        assert!(jobs.suppresses_alert("s", "%1", &Map::new()));

        // Terminado: 15 s de «ya está hecho», 60 s visible, después caduca.
        cell.tx.send_modify(|s| {
            s.phase = Phase::Done;
            s.finished = Some(Instant::now());
        });
        assert!(matches!(
            jobs.claim(JobState::handoff("s", "%1", true, false, None)),
            Claim::RecentDone(_)
        ));
        cell.tx
            .send_modify(|s| s.finished = Instant::now().checked_sub(Duration::from_secs(20)));
        assert_eq!(jobs.list_json().len(), 2);
        cell.tx
            .send_modify(|s| s.finished = Instant::now().checked_sub(Duration::from_secs(61)));
        assert!(jobs.get("s", "%1").is_none(), "done jobs expire after 60 s");

        // Tarjeta vieja tras el handoff: sin alerta hasta que cambie de sesión.
        jobs.remember_stale("s", "%1", "old-sid", "/t/old.jsonl");
        let card = |sid: &str, path: &str| {
            let mut map = Map::new();
            map.insert("agentSessionId".into(), json!(sid));
            map.insert("transcriptPath".into(), json!(path));
            map
        };
        assert!(jobs.suppresses_alert("s", "%1", &card("old-sid", "")));
        assert!(jobs.suppresses_alert("s", "%1", &card("", "/t/old.jsonl")));
        assert!(!jobs.suppresses_alert("s", "%1", &card("new-sid", "/t/new.jsonl")));
        assert!(!jobs.suppresses_alert("s", "%9", &card("old-sid", "")));

        // Un trabajo en error se queda hasta que el pane muere; uno activo no
        // se poda nunca desde fuera.
        let Claim::New(failed) = jobs.claim(JobState::handoff("s", "%3", true, false, None)) else {
            panic!("new");
        };
        failed.tx.send_modify(|s| {
            s.phase = Phase::Error;
            s.actions = vec!["retry".into()];
        });
        assert!(matches!(
            jobs.claim(JobState::handoff("s", "%3", true, false, None)),
            Claim::Failed(_)
        ));
        assert!(jobs.reactivate("s", "%3", Some("otro-id"), false).is_none());
        assert!(jobs.reactivate("s", "%3", None, true).is_none(), "force_close not offered");
        assert!(jobs.reactivate("s", "%3", None, false).is_some());
        assert!(jobs.reactivate("s", "%3", None, false).is_none(), "only one retry wins");
        failed.tx.send_modify(|s| s.phase = Phase::Error);
        jobs.prune(&BTreeSet::from([("s".to_owned(), "%2".to_owned())]));
        assert!(jobs.get("s", "%3").is_none(), "error job of a dead pane is pruned");
        assert!(jobs.get("s", "%2").is_some(), "an active job is never pruned from outside");
        assert!(!jobs.suppresses_alert("s", "%1", &card("old-sid", "")), "stale identity pruned");
    }

    #[test]
    fn codex_keeps_its_model_and_permission_flags_and_claude_short_flags_are_ignored() {
        let args = |items: &[&str]| items.iter().map(|s| (*s).to_owned()).collect::<Vec<_>>();
        let codex = args(&[
            "codex", "-m", "gpt-5.5", "--sandbox", "workspace-write", "-a", "never", "-c",
            "model_reasoning_effort=high", "--profile=work", "--search",
            "--dangerously-bypass-approvals-and-sandbox", "resume", "abc",
        ]);
        assert_eq!(
            extract_preserved_flags_for("codex", &codex),
            args(&[
                "-m", "gpt-5.5", "--sandbox", "workspace-write", "-a", "never", "-c",
                "model_reasoning_effort=high", "--profile=work", "--search",
                "--dangerously-bypass-approvals-and-sandbox",
            ])
        );
        // `claude -p` (imprimir) y `-c` (continuar) no son modelo ni permisos.
        let claude = args(&["claude", "-c", "-p", "hola", "--model", "opus"]);
        assert_eq!(extract_preserved_flags_for("claude", &claude), args(&["--model", "opus"]));
    }

    #[test]
    fn codex_reopen_command_keeps_flag_value_pairs_and_every_config_override() {
        let args = |items: &[&str]| items.iter().map(|s| (*s).to_owned()).collect::<Vec<_>>();
        let path = Path::new("/tmp/h.md");
        let flags = args(&[
            "-m", "gpt-5.5", "-c", "model_reasoning_effort=high", "-c",
            "sandbox_workspace_write.network_access=true", "--config", "a=1", "-s",
            "workspace-write", "--profile=work", "--search",
        ]);
        // El comando base ya trae `-m`: gana el suyo y no se repite; los dos
        // `-c` (y el `--config`) viajan completos, cada uno con su valor.
        let launched =
            build_reopen_command_with_identity("codex", "codex -m gpt-5.4 --search", path, &[], &flags);
        assert!(
            launched.starts_with(
                "codex -m gpt-5.4 --search -c model_reasoning_effort=high \
                 -c sandbox_workspace_write.network_access=true --config a=1 \
                 -s workspace-write --profile=work '"
            ),
            "{launched}"
        );
        assert!(!launched.contains("gpt-5.5"), "{launched}");
        // Nunca un valor suelto sin su flag.
        assert!(!launched.contains("high sandbox_workspace_write"), "{launched}");
        // La forma larga en la base también cuenta para la corta (y al revés).
        let long = build_reopen_command_with_identity(
            "codex",
            "codex --model gpt-5.4 --sandbox=read-only",
            path,
            &[],
            &args(&["-m", "gpt-5.5", "-s", "workspace-write", "-a", "never"]),
        );
        assert!(long.starts_with("codex --model gpt-5.4 --sandbox=read-only -a never '"), "{long}");
        // Un flag con valor al final sin su valor no se emite.
        let dangling =
            build_reopen_command_with_identity("codex", "codex", path, &[], &args(&["-c"]));
        assert!(dangling.starts_with("codex '"), "{dangling}");
        // Claude no cambia: sus flags con valor siguen deduplicándose y los
        // cortos de Codex no significan nada para él.
        let claude = build_reopen_command_with_identity(
            "claude",
            "claude --model opus",
            path,
            &[],
            &args(&["--model", "sonnet", "--effort", "high", "--dangerously-skip-permissions"]),
        );
        assert!(
            claude.starts_with("claude --model opus --effort high --dangerously-skip-permissions '"),
            "{claude}"
        );
    }

    #[test]
    fn prune_removes_expired_orphan_sidecars_and_keeps_fresh_ones() {
        let dir = temp_dir("job-prune");
        let old = SystemTime::now() - Duration::from_secs(HANDOFF_TTL_SECS + 3600);
        let touch = |name: &str, time: Option<SystemTime>| {
            let path = dir.join(name);
            fs::write(&path, "{}").unwrap();
            if let Some(time) = time {
                fs::File::options().write(true).open(&path).unwrap().set_modified(time).unwrap();
            }
        };
        touch("precompact-1.meta.json", Some(old));
        touch("precompact-2.meta.json", None);
        touch("a-p1-1.md", None);
        touch("a-p1-1.meta.json", Some(old));
        prune_old_handoffs(&dir);
        assert!(!dir.join("precompact-1.meta.json").exists(), "expired orphan sidecar");
        assert!(dir.join("precompact-2.meta.json").exists(), "fresh orphan sidecar stays");
        assert!(dir.join("a-p1-1.meta.json").exists(), "a sidecar with its .md stays");
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn job_json_matches_the_client_contract() {
        let mut state = JobState::handoff("term-r54", "%127", true, false, None);
        state.phase = Phase::Closing;
        let value = state.to_json();
        for key in [
            "id", "kind", "session", "pane", "phase", "phases", "step", "steps", "seq",
            "startedAtMs", "phaseAtMs", "harness", "reopen", "force", "handoffId",
            "handoffPath", "detail", "survivors", "delivery", "closed", "reopened", "error",
            "actions",
        ] {
            assert!(value.get(key).is_some(), "missing {key}");
        }
        assert_eq!(value["step"], 3);
        assert!(value["id"].as_str().unwrap().starts_with("term-r54-p127-"));
        let exit = JobState::exit("s", "%1", true).to_json();
        assert_eq!(exit["phases"], json!(["preparing", "closing", "cleaning", "done"]));
        assert_eq!(percent_decode("%25127"), "%127");
        assert_eq!(percent_decode("a%2"), "a%2");
        let (loaded, _) = load_job(&value).expect("round trip");
        assert_eq!(loaded.phase, Phase::Closing);
        assert_eq!(loaded.id, state.id);
        assert!(load_job(&json!({"session": "../x", "pane": "%1"})).is_none());
    }

    // ───────────── hallazgos del comité (P0/P1) ─────────────

    #[tokio::test]
    async fn failed_job_is_never_resumed_over_a_new_agent() {
        let Some(rig) = Rig::new("job-stale", false, &[]).await else {
            return;
        };
        let failed = rig.failed_launch().await;
        let old_id = failed["job"]["id"].clone();
        let old_handoff = failed["handoffId"].clone();

        // El usuario abre a mano un agente nuevo en el mismo pane.
        rig.keys(rig.bin.join("claude").to_str().unwrap()).await;
        rig.wait_agents(1).await;
        let new_agent = rig.photo().await.2.expect("the new agent").proc_ref;

        // «Forzar cierre» desde el aviso viejo: jamás mata a un agente
        // distinto del guardado, y no teclea ni señala nada.
        rig.cell().tx.send_modify(|s| {
            s.actions = vec!["retry".into(), "force_close".into(), "dismiss".into()];
        });
        let before = rig.screen().await;
        let (status, forced) = rig
            .handoff(json!({"action": "force_close", "jobId": old_id}))
            .await;
        assert_eq!(status, StatusCode::ACCEPTED, "{forced}");
        let job = rig.wait_terminal().await;
        assert_eq!(job["phase"], "error", "{job}");
        assert_eq!(job["id"], old_id);
        assert_eq!(job["error"]["code"], "agent_changed");
        assert_eq!(job["error"]["phase"], "starting", "the step that had failed");
        assert_eq!(job["actions"], json!(["dismiss"]));
        assert!(
            proc_tree::alive(Path::new("/proc"), &new_agent),
            "force_close must never kill an agent it did not save"
        );
        assert_eq!(rig.screen().await, before, "nothing may be typed");

        // Un clic nuevo (sin `action`) con un agente en el pane: el trabajo
        // viejo se descarta y corre uno nuevo con los parámetros de ESTA
        // petición (aquí `reopen: false`), sobre el agente de ahora.
        let (status, body) = rig.handoff(json!({"reopen": false})).await;
        assert_eq!(status, StatusCode::OK, "{body}");
        let job = &body["job"];
        assert_ne!(job["id"], old_id, "a new job, not the stale one");
        assert_eq!(job["reopen"], false);
        assert_eq!(
            job["phases"],
            json!(["preparing", "saving", "closing", "cleaning", "done"])
        );
        assert_ne!(body["handoffId"], old_handoff, "a fresh handoff of the new agent");
        assert_eq!(body["closed"], true);
        assert_eq!(body["reopened"], false);
        assert!(!proc_tree::alive(Path::new("/proc"), &new_agent));
        assert_eq!(rig.agents().await, 0);
        rig.native.shutdown().await;
    }

    #[tokio::test]
    async fn click_on_a_failed_job_with_a_free_shell_resumes_it() {
        let Some(rig) = Rig::new("job-reclick", false, &[]).await else {
            return;
        };
        let failed = rig.failed_launch().await;
        // Sin agente en el pane (shell libre) el clic nuevo vale como «Reintentar».
        let (status, body) = rig.handoff(json!({"reopen": true})).await;
        assert_eq!(status, StatusCode::OK, "{body}");
        assert_eq!(body["job"]["id"], failed["job"]["id"], "the same job");
        assert_eq!(body["handoffId"], failed["handoffId"], "the same handoff document");
        assert_eq!(body["reopened"], true);
        assert_eq!(body["job"]["delivery"], "argv");
        assert_eq!(rig.agents().await, 1);
        rig.native.shutdown().await;
    }

    #[tokio::test]
    async fn resume_refuses_a_pane_that_is_no_longer_the_same() {
        let Some(rig) = Rig::new("job-pane", false, &[]).await else {
            return;
        };
        let failed = rig.failed_launch().await;
        // El archivo del trabajo guarda la identidad del pane.
        let saved = rig.job_file_json();
        assert_eq!(saved["resume"]["panePid"], rig.pane_pid().await);
        let root_start = proc_tree::read_proc(Path::new("/proc"), rig.pane_pid().await)
            .unwrap()
            .start;
        assert_eq!(saved["resume"]["paneStart"], root_start);

        // Mismo pid con otro inicio: PID reciclado o reinicio de máquina.
        rig.cell().resume.lock().unwrap().pane_start = "1".into();
        let before = rig.screen().await;
        let (status, retried) = rig
            .handoff(json!({"action": "retry", "jobId": failed["job"]["id"]}))
            .await;
        assert_eq!(status, StatusCode::ACCEPTED, "{retried}");
        let job = rig.wait_terminal().await;
        assert_eq!(job["phase"], "error", "{job}");
        assert_eq!(job["error"]["code"], "pane_changed");
        assert_eq!(job["actions"], json!(["dismiss"]));
        assert_eq!(rig.screen().await, before, "nothing may be typed into another pane");

        // Y otro pid de raíz (un `respawn-pane` ajeno): lo mismo.
        {
            let cell = rig.cell();
            let mut resume = cell.resume.lock().unwrap();
            resume.pane_start = root_start;
            resume.pane_pid += 1;
        }
        let (status, _) = rig
            .handoff(json!({"action": "retry", "jobId": failed["job"]["id"]}))
            .await;
        assert_eq!(status, StatusCode::ACCEPTED);
        assert_eq!(rig.wait_terminal().await["error"]["code"], "pane_changed");
        assert_eq!(rig.screen().await, before);
        rig.native.shutdown().await;
    }

    #[tokio::test]
    async fn restart_keeps_the_photo_and_remain_and_retry_cleans_them() {
        let Some(mut rig) = Rig::new("job-reboot", false, &["spawn-kids"]).await else {
            return;
        };
        let proc = Path::new("/proc");
        let mut members = Vec::new();
        let mut agent = None;
        let mut pane_pid = 0;
        for _ in 0..100 {
            (pane_pid, members, agent) = rig.photo().await;
            if members.iter().any(|m| m.class == Class::Infra)
                && members.iter().any(|m| m.label == "sleep 300")
            {
                break;
            }
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
        let agent = agent.expect("the agent").proc_ref;
        // `sh …/mcp-server-fake`, hijo directo del agente.
        let mcp = members
            .iter()
            .find(|m| m.class == Class::Infra && m.proc_ref.ppid == agent.pid)
            .expect("the agent's MCP server")
            .clone();
        let dev = members
            .iter()
            .find(|m| m.label == "sleep 300")
            .expect("the dev server")
            .proc_ref
            .clone();

        // Un handoff sin relanzar que el tablero dejó a medias en «cerrando»:
        // foto tomada, `remain-on-exit` puesto.
        let handoff = rig.hooks().join("session-handoffs/hj-manual.md");
        fs::create_dir_all(handoff.parent().unwrap()).unwrap();
        fs::write(&handoff, "# Handoff de ComandOS\n").unwrap();
        let mut state = JobState::handoff(SESSION, &rig.pane, false, false, None);
        state.phase = Phase::Closing;
        state.harness = "claude".into();
        state.handoff_id = "hj-manual".into();
        state.handoff_path = handoff.display().to_string();
        state.seq = 9;
        let Claim::New(cell) = rig.jobs().claim(state) else {
            panic!("new");
        };
        *cell.resume.lock().unwrap() = Resume {
            agent_pid: agent.pid,
            agent_start: agent.start.clone(),
            agent_foreground: true,
            pane_pid,
            pane_start: members[0].proc_ref.start.clone(),
            cwd: rig.dir.display().to_string(),
            members: members.clone(),
            remain_set: true,
            ..Resume::default()
        };
        rig.jobs().persist(&cell);
        let set = rig
            .tmux
            .run(&["set-option", "-p", "-t", &rig.pane, "remain-on-exit", "on"])
            .await
            .unwrap();
        assert!(set.ok);
        let saved = rig.job_file_json();
        assert_eq!(saved["resume"]["remainSet"], true);
        let saved_members = saved["resume"]["members"].as_array().unwrap();
        assert_eq!(saved_members.len(), members.len());
        assert!(saved_members.iter().any(|m| {
            m["pid"] == mcp.proc_ref.pid && m["start"] == mcp.proc_ref.start && m["class"] == "infra"
        }));

        // El agente cae con el tablero: lo que lanzó queda huérfano (ya no
        // cuelga del pane) y solo la foto guardada lo recuerda.
        assert!(proc_tree::reap(proc, std::slice::from_ref(&agent), Duration::from_secs(2)).is_empty());
        assert!(proc_tree::alive(proc, &mcp.proc_ref));
        rig.restart().await;

        let job = rig.status().await;
        assert_eq!(job["error"]["code"], "server_restarted", "{job}");
        assert!(job["seq"].as_u64().unwrap() > RESTART_SEQ_JUMP);
        let loaded = rig.cell().resume();
        assert!(loaded.remain_set);
        assert_eq!(loaded.members.len(), members.len());
        assert_eq!(loaded.pane_start, members[0].proc_ref.start);

        let (status, retried) = rig
            .handoff(json!({"action": "retry", "jobId": job["id"]}))
            .await;
        assert_eq!(status, StatusCode::ACCEPTED, "{retried}");
        let done = rig.wait_terminal().await;
        assert_eq!(done["phase"], "done", "{done}");
        assert_eq!(done["closed"], true);
        // «Listo» con sus sobrevivientes, sin MCP huérfano y sin `remain-on-exit`.
        assert!(
            !proc_tree::alive(proc, &mcp.proc_ref),
            "the orphaned MCP server must be reaped from the saved photo"
        );
        let survivors = done["survivors"].as_array().unwrap();
        assert!(
            survivors.iter().any(|s| s == &json!(format!("sleep 300 ({})", dev.pid))),
            "{survivors:?}"
        );
        assert!(proc_tree::alive(proc, &dev));
        let option = rig
            .tmux
            .run(&["show-options", "-p", "-t", &rig.pane, "remain-on-exit"])
            .await
            .unwrap();
        assert_eq!(option.stdout.trim(), "", "remain-on-exit must not stay set");
        let _ = proc_tree::reap(proc, &[dev], Duration::from_millis(500));
        rig.native.shutdown().await;
    }

    #[test]
    fn saved_photo_round_trips_and_merges_with_a_fresh_one() {
        let member = |pid: i64, ppid: i64, depth: usize, class: Class, label: &str| Member {
            proc_ref: proc_tree::ProcRef {
                pid,
                ppid,
                pgid: pid,
                sid: pid,
                tpgid: -1,
                state: 'S',
                start: format!("s{pid}"),
                comm: "x".into(),
                depth,
            },
            class,
            agent: if class == Class::Agent { "claude".into() } else { String::new() },
            label: label.to_owned(),
        };
        let saved = vec![
            member(10, 2, 0, Class::Other, "bash"),
            member(20, 10, 1, Class::Agent, "claude"),
            member(30, 20, 2, Class::Infra, "mcp-server-x"),
            member(31, 30, 3, Class::Infra, "node"),
        ];
        for original in &saved {
            let back = member_from(&member_json(original)).expect("round trip");
            assert_eq!(back.proc_ref.pid, original.proc_ref.pid);
            assert_eq!(back.proc_ref.ppid, original.proc_ref.ppid);
            assert_eq!(back.proc_ref.start, original.proc_ref.start);
            assert_eq!(back.proc_ref.depth, original.proc_ref.depth);
            assert_eq!(back.class, original.class);
            assert_eq!(back.label, original.label);
        }
        // Sin inicio o con pid inválido no se puede revalidar: no se carga.
        assert!(member_from(&json!({"pid": 30, "start": ""})).is_none());
        assert!(member_from(&json!({"pid": 1, "start": "5"})).is_none());

        // El agente sigue vivo: lanzó otro hijo (40) y el 31 ya quedó huérfano.
        let fresh = vec![
            member(10, 2, 0, Class::Other, "bash"),
            member(20, 10, 1, Class::Agent, "claude"),
            member(30, 20, 2, Class::Infra, "mcp-server-x"),
            member(40, 20, 2, Class::Other, "pnpm dev"),
        ];
        let merged = merge_members(fresh, &saved);
        let pids: Vec<i64> = merged.iter().map(|m| m.proc_ref.pid).collect();
        assert_eq!(pids, vec![10, 20, 30, 40, 31], "parents before children, nothing lost");
        let (reap, keep) = proc_tree::plan(&merged, 20, Policy::AgentAndInfra);
        assert_eq!(reap.iter().map(|p| p.pid).collect::<Vec<_>>(), vec![30, 31]);
        assert_eq!(keep.iter().map(|m| m.proc_ref.pid).collect::<Vec<_>>(), vec![40]);
    }

    #[tokio::test]
    async fn slow_launcher_is_not_reported_done_and_retry_does_not_retype() {
        let Some(rig) = Rig::new("job-slow", false, &[]).await else {
            return;
        };
        // El relanzado pasa por un lanzador que tarda más que el plazo de
        // arranque: al vencer hay «otro programa» al frente, no un agente.
        let agent = rig.bin.join("claude");
        let launcher = rig.bin.join("launcher");
        fs::write(
            &launcher,
            format!(
                "#!/bin/sh\necho run >> \"$(dirname \"$0\")/launches\"\nsleep 7\nexec {} \"$@\"\n",
                agent.display()
            ),
        )
        .unwrap();
        fs::set_permissions(&launcher, fs::Permissions::from_mode(0o755)).unwrap();
        fs::write(
            rig.hooks().join("cc-notify.conf"),
            format!("AGENT_FRESH_CLAUDE=\"{}\"\n", launcher.display()),
        )
        .unwrap();

        let (status, body) = rig.handoff(json!({"reopen": true})).await;
        assert_eq!(status, StatusCode::BAD_GATEWAY, "{body}");
        assert_eq!(body["ok"], false);
        assert_eq!(body["code"], "launch_failed");
        assert_eq!(body["closed"], true);
        assert_eq!(body["reopened"], false, "no agent process means not reopened");
        assert_eq!(body["job"]["phase"], "error");
        assert_eq!(body["job"]["error"]["phase"], "starting");
        assert_eq!(body["job"]["actions"], json!(["retry", "dismiss"]));
        assert!(body["error"].as_str().unwrap().contains("no apareció el agente"), "{body}");
        assert_eq!(rig.agents().await, 0);

        // «Reintentar» con el lanzador todavía al frente: espera otro plazo
        // sin volver a teclear, y adopta al agente cuando por fin aparece.
        let (status, retried) = rig
            .handoff(json!({"action": "retry", "jobId": body["job"]["id"]}))
            .await;
        assert_eq!(status, StatusCode::ACCEPTED, "{retried}");
        let done = rig.wait_terminal().await;
        assert_eq!(done["phase"], "done", "{done}");
        assert_eq!(done["reopened"], true);
        assert_eq!(done["delivery"], "argv");
        assert_eq!(done["handoffId"], body["handoffId"]);
        rig.wait_screen("FAKE_AGENT_READY Read the handoff").await;
        assert_eq!(rig.agents().await, 1, "exactly one new agent");
        // El comando se tecleó una sola vez: el lanzador corrió una vez.
        let launches = fs::read_to_string(rig.bin.join("launches")).unwrap();
        assert_eq!(launches.lines().count(), 1, "the launch must not be typed twice");
        rig.native.shutdown().await;
    }

    #[tokio::test]
    async fn tmux_failure_is_retried_and_never_taken_for_a_closed_pane() {
        let Some(rig) = Rig::new("job-tmux", false, &[]).await else {
            return;
        };
        let failed = rig.failed_launch().await;
        let cell = rig.cell();

        // Falla dos veces y a la tercera contesta: el pane sigue ahí.
        let fails = Arc::new(AtomicUsize::new(2));
        let ctx = rig.ctx(cell.clone(), flaky("display-message", fails.clone()));
        let now = tokio::task::spawn_blocking(move || ctx.pane_now()).await.unwrap();
        assert_eq!(now, PaneNow::Shell);
        assert_eq!(fails.load(Ordering::SeqCst), 0);

        // tmux no contesta nunca: «no se sabe», jamás «el pane se cerró».
        let never = || flaky("display-message", Arc::new(AtomicUsize::new(usize::MAX)));
        let ctx = rig.ctx(cell.clone(), never());
        let now = tokio::task::spawn_blocking(move || ctx.pane_now()).await.unwrap();
        assert_eq!(now, PaneNow::Unavailable);

        // Un reintento con tmux caído lo dice con su código y deja reintentar.
        let before = rig.screen().await;
        assert!(rig.jobs().reactivate(SESSION, &rig.pane, None, false).is_some());
        rig.run(rig.ctx(cell.clone(), never()), Mode::Resume).await;
        let job = rig.status().await;
        assert_eq!(job["phase"], "error", "{job}");
        assert_eq!(job["error"]["code"], "tmux_unavailable");
        assert_eq!(job["error"]["message"], "tmux no respondió; reintenta");
        assert_eq!(job["error"]["phase"], "starting");
        assert_eq!(job["actions"], json!(["retry", "dismiss"]));
        assert_eq!(rig.screen().await, before);

        // Solo cuando tmux contesta que no existe el pane es «cerrado».
        let gone = |_real: TmuxSync| -> TmuxSync {
            Arc::new(|_args: &[&str]| {
                Ok(TmuxResult {
                    returncode: 1,
                    stdout: String::new(),
                    stderr: "can't find pane: %99".into(),
                })
            })
        };
        let ctx = rig.ctx(cell.clone(), gone);
        let now = tokio::task::spawn_blocking(move || ctx.pane_now()).await.unwrap();
        assert_eq!(now, PaneNow::Gone);
        assert!(rig.jobs().reactivate(SESSION, &rig.pane, None, false).is_some());
        rig.run(rig.ctx(cell.clone(), gone), Mode::Resume).await;
        let job = rig.status().await;
        assert_eq!(job["error"]["code"], "pane_gone");
        assert_eq!(job["actions"], json!(["dismiss"]));

        // Con tmux de vuelta, el mismo trabajo termina bien.
        let (status, _) = rig
            .handoff(json!({"action": "retry", "jobId": failed["job"]["id"]}))
            .await;
        assert_eq!(status, StatusCode::ACCEPTED);
        let done = rig.wait_terminal().await;
        assert_eq!(done["phase"], "done", "{done}");
        assert_eq!(done["reopened"], true);
        rig.native.shutdown().await;
    }

    #[tokio::test]
    async fn exit_and_close_retry_closes_the_pane_too() {
        let Some(rig) = Rig::new("job-exit-close", false, &["spawn-kids"]).await else {
            return;
        };
        // Un segundo pane: cerrar el del agente no se lleva la sesión.
        let cwd = rig.dir.display().to_string();
        let split = rig
            .tmux
            .run(&[
                "split-window", "-d", "-h", "-t", &rig.pane, "-c", &cwd,
                "bash --norc --noprofile",
            ])
            .await
            .unwrap();
        assert!(split.ok, "{}", split.stderr);
        tokio::time::sleep(Duration::from_millis(300)).await;
        let (pane_pid, members, agent) = rig.photo().await;
        let agent = agent.expect("the agent").proc_ref;
        let tree = ProcTable::read(Path::new("/proc")).subtree(pane_pid);
        assert!(tree.len() >= 4, "shell + agent + kids: {tree:?}");

        // «Terminar y cerrar» quedó en `agent_stuck` (lo arma la prueba: un
        // agente de verdad siempre cae con SIGKILL).
        let mut state = JobState::exit(SESSION, &rig.pane, false);
        state.harness = "claude".into();
        state.phase = Phase::Error;
        state.error = Some(JobError {
            code: "agent_stuck".into(),
            message: "El agente no cerró.".into(),
            phase: Phase::Cleaning,
        });
        state.actions = vec!["retry".into(), "force_close".into(), "dismiss".into()];
        state.finished = Some(Instant::now());
        let Claim::New(cell) = rig.jobs().claim(state) else {
            panic!("new");
        };
        *cell.resume.lock().unwrap() = Resume {
            agent_pid: agent.pid,
            agent_start: agent.start.clone(),
            agent_foreground: true,
            pane_pid,
            pane_start: members[0].proc_ref.start.clone(),
            cwd,
            members,
            ..Resume::default()
        };
        rig.jobs().persist(&cell);
        assert_eq!(rig.job_file_json()["params"]["closeTerminal"], true);

        let (status, retried) = rig
            .handoff(json!({"action": "force_close", "jobId": cell.state().id}))
            .await;
        assert_eq!(status, StatusCode::ACCEPTED, "{retried}");
        let done = rig.wait_terminal().await;
        assert_eq!(done["phase"], "done", "{done}");
        assert_eq!(done["kind"], "exit");
        assert_eq!(done["closed"], true);
        // El corredor cerró el pane: no queda nadie más que lo haga.
        let panes = rig
            .tmux
            .run(&["list-panes", "-t", "=hj", "-F", "#{pane_id}"])
            .await
            .unwrap();
        let left: Vec<&str> = panes.stdout.lines().map(str::trim).collect();
        assert_eq!(left.len(), 1, "{left:?}");
        assert!(!left.contains(&rig.pane.as_str()), "the pane must be closed: {left:?}");
        for proc_ref in &tree {
            assert!(
                !proc_tree::alive(Path::new("/proc"), proc_ref),
                "survived the pane close: {proc_ref:?}"
            );
        }
        rig.native.shutdown().await;
    }

    #[tokio::test]
    async fn handoff_and_account_change_exclude_each_other() {
        let Some(rig) = Rig::new("job-config", false, &[]).await else {
            return;
        };
        // (a) Con un handoff en curso en el pane, el cambio de cuenta/modelo
        // responde su 409 antes de tocar el diario.
        let Claim::New(cell) =
            rig.jobs().claim(JobState::handoff(SESSION, &rig.pane, true, false, None))
        else {
            panic!("new");
        };
        let configured = crate::dash::native::ops::configure::session_configure(
            &rig.native,
            json!({
                "session": SESSION,
                "pane": rig.pane,
                "requestId": "req-handoff-busy-1",
                "agent": "claude",
            }),
        )
        .await;
        let Ok((status, body)) = configured else {
            panic!("session_configure declined instead of answering the conflict");
        };
        assert_eq!(status, StatusCode::CONFLICT, "{body}");
        assert_eq!(body["ok"], false);
        assert!(body["error"].as_str().unwrap().contains("Hay un handoff en curso"), "{body}");
        rig.jobs().remove_exact(&cell);

        // (b) Con un cambio de cuenta ejecutándose en el pane, handoff y
        // «Terminar» responden 409 `operation_in_progress` sin tocar nada.
        let opts = rig.native.options().clone();
        let key = {
            let (opts, pane, handle) = (opts.clone(), rig.pane.clone(), Handle::current());
            tokio::task::spawn_blocking(move || {
                let env = build_lightweight_env(&opts, handle);
                journal_pane_key(&env, &opts.proc_root, SESSION, &pane)
            })
            .await
            .unwrap()
            .expect("pane key")
        };
        let conn = open_journal(&opts.journal_db).unwrap();
        let clock = opts.clock_seconds.clone();
        let now = move || clock();
        let me = || i64::from(std::process::id());
        let store = OperationStore::new(&conn, &me, &now).unwrap();
        let request = json!({"session": SESSION, "pane": rig.pane, "agent": "claude"});
        assert!(store.claim("op-running-0001", &key, &request).unwrap());
        assert!(journal_operation_running(&opts, &key), "validating + recent");

        let before = rig.screen().await;
        let (status, body) = rig.handoff(json!({"reopen": true})).await;
        assert_eq!(status, StatusCode::CONFLICT, "{body}");
        assert_eq!(body["code"], "operation_in_progress");
        assert!(body.get("busy").is_none());
        let (status, body) = rig
            .post(
                "/api/session/exit-pane",
                json!({"session": SESSION, "pane": rig.pane, "closeTerminal": false}),
            )
            .await;
        assert_eq!(status, StatusCode::CONFLICT, "{body}");
        assert_eq!(body["code"], "operation_in_progress");
        assert!(rig.status().await.is_null(), "a rejected request leaves no job");
        assert_eq!(rig.screen().await, before, "nothing may be typed");
        assert_eq!(rig.agents().await, 1);

        // Aparcada (espera al usuario): no bloquea.
        store.stage("op-running-0001", "awaiting_confirmation", None, None).unwrap();
        assert!(!journal_operation_running(&opts, &key));
        store.stage("op-running-0001", "recovery_required", None, None).unwrap();
        assert!(!journal_operation_running(&opts, &key));
        // Ejecutando pero sin moverse hace rato: una fila vieja no bloquea.
        store.stage("op-running-0001", "applying", None, None).unwrap();
        assert!(journal_operation_running(&opts, &key));
        conn.execute("UPDATE session_operations SET updated = updated - 600", ())
            .unwrap();
        assert!(!journal_operation_running(&opts, &key));
        // Otro pane no se ve afectado, y un diario que no abre no bloquea.
        assert!(!journal_operation_running(&opts, "otra|llave"));
        let mut broken = opts.clone();
        broken.journal_db = rig.dir.join("no/such/dir/\0bad.sqlite3");
        assert!(!journal_operation_running(&broken, &key));

        let (status, body) = rig.handoff(json!({"reopen": false})).await;
        assert_eq!(status, StatusCode::OK, "{body}");
        assert_eq!(body["closed"], true);
        rig.native.shutdown().await;
    }

    #[tokio::test]
    async fn closing_a_split_during_a_handoff_is_refused() {
        use crate::dash::native::terminal::{self, TerminalRoute};
        let Some(rig) = Rig::new("job-split", false, &[]).await else {
            return;
        };
        let cwd = rig.dir.display().to_string();
        let split = rig
            .tmux
            .run(&["split-window", "-d", "-h", "-t", &rig.pane, "-c", &cwd, "bash --norc --noprofile"])
            .await
            .unwrap();
        assert!(split.ok, "{}", split.stderr);
        let Claim::New(cell) =
            rig.jobs().claim(JobState::handoff(SESSION, &rig.pane, true, false, None))
        else {
            panic!("new");
        };
        let close = test_post(
            "/terminal-panes",
            json!({"session": SESSION, "action": "close", "pane": rig.pane, "identity": "x"}),
        );
        let (status, body) =
            body_of(terminal::answer(&rig.native, TerminalRoute::Panes, &close).await);
        assert_eq!(status, StatusCode::CONFLICT, "{body}");
        assert_eq!(body["ok"], false);
        assert_eq!(body["code"], "handoff_in_progress");
        assert!(body["error"].as_str().unwrap().starts_with("Hay un handoff en curso en este panel"));
        // Otras acciones sobre el pane no se bloquean.
        let list = test_post("/terminal-panes", json!({"session": SESSION, "action": "list"}));
        if let Ok(reply) = terminal::answer(&rig.native, TerminalRoute::Panes, &list).await {
            assert_ne!(reply.status, StatusCode::CONFLICT);
        }
        let panes = rig
            .tmux
            .run(&["list-panes", "-t", "=hj", "-F", "#{pane_id}"])
            .await
            .unwrap();
        assert_eq!(panes.stdout.lines().count(), 2, "nothing was closed");
        // Sin trabajo en curso ya no es ese 409.
        rig.jobs().remove_exact(&cell);
        if let Ok(reply) = terminal::answer(&rig.native, TerminalRoute::Panes, &close).await {
            assert_ne!(reply.status, StatusCode::CONFLICT);
        }
        rig.native.shutdown().await;
    }

    // ───────────── P2 ─────────────

    #[tokio::test]
    async fn rejection_after_a_202_keeps_the_job_as_an_error() {
        let Some(rig) = Rig::new("job-late", false, &[]).await else {
            return;
        };
        rig.keys("/exit").await;
        rig.wait_agents(0).await;
        let Claim::New(cell) =
            rig.jobs().claim(JobState::handoff(SESSION, &rig.pane, true, false, None))
        else {
            panic!("new");
        };
        // El cliente ya recibió su 202 con el trabajo en «preparing».
        let seen = settle_answer(&cell, cell.state());
        assert_eq!(seen.phase, Phase::Preparing);
        rig.run(rig.ctx(cell.clone(), |real| real), Mode::Fresh).await;
        let job = rig.status().await;
        assert_eq!(job["phase"], "error", "the job must not vanish: {job}");
        assert_eq!(job["error"]["code"], "no_agent");
        assert_eq!(job["actions"], json!(["retry", "dismiss"]));
        assert_eq!(rig.job_file_json()["error"]["code"], "no_agent");
        rig.native.shutdown().await;
    }

    #[tokio::test]
    async fn agent_gets_sigterm_before_sigkill_when_tmux_cannot_type() {
        let Some(rig) = Rig::new("job-term", false, &["term-mark"]).await else {
            return;
        };
        tokio::time::sleep(Duration::from_millis(300)).await;
        let Claim::New(cell) = rig.jobs().claim(JobState::exit(SESSION, &rig.pane, true)) else {
            panic!("new");
        };
        let no_keys = flaky("send-keys", Arc::new(AtomicUsize::new(usize::MAX)));
        rig.run(rig.ctx(cell, no_keys), Mode::Fresh).await;
        let job = rig.status().await;
        assert_eq!(job["phase"], "done", "{job}");
        assert_eq!(job["closed"], true);
        assert!(
            rig.bin.join("got-term").exists(),
            "the agent must get SIGTERM (and a chance to save) before SIGKILL"
        );
        assert_eq!(rig.agents().await, 0);
        rig.native.shutdown().await;
    }

    #[tokio::test]
    async fn double_exit_attaches_to_the_running_exit() {
        let Some(rig) = Rig::new("job-double-exit", false, &[]).await else {
            return;
        };
        let data = json!({"session": SESSION, "pane": rig.pane, "closeTerminal": false});
        let (first, second) = tokio::join!(
            rig.post("/api/session/exit-pane", data.clone()),
            rig.post("/api/session/exit-pane", data.clone()),
        );
        for (status, body) in [&first, &second] {
            assert_eq!(*status, StatusCode::OK, "{body}");
            assert_eq!(body["ok"], true);
            assert_eq!(body["exited"], true);
        }
        assert_eq!(first.1["job"]["id"], second.1["job"]["id"], "one job, observed twice");
        assert_eq!(rig.agents().await, 0);
        rig.native.shutdown().await;
    }
}
