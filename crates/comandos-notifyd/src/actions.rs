//! Acciones de los popups (`send_key`, `choose`, `send_text`, `open_session`
//! de `bin/cc-notifyd`): primero el tablero (`POST /key`, `/send`, `/focus`,
//! que sabe en qué pestaña vive cada agente) y, si no responde, tmux directo
//! sobre la sesión o el pane exacto del aviso.
//!
//! Todo bloquea (red y procesos): se llama desde un hilo propio
//! ([`in_background`]), nunca desde el de GTK (ruling 3 del sub-plan).
//!
//! tmux: en producción `tmux <args>` sin socket, como el Python (mismo argv
//! byte a byte). Con `--tmux-socket <ruta>` (solo pruebas) todo va con
//! `tmux -S <ruta> <args>`: nunca el servidor del usuario.
use crate::dash::{DashClient, HANDOFF_TIMEOUT, POST_TIMEOUT};
use crate::markup::py_strip;
use crate::notice::{Lang, Notice};
use crate::stack::valid_pane;
use serde_json::{Map, Value};
use std::ffi::OsString;
use std::io::Read;
use std::path::PathBuf;
use std::process::{Command, Stdio};
use std::sync::mpsc;
use std::time::{Duration, Instant};

/// `ALLOWED_KEYS`: lo único que se teclea con `send_key`.
pub const ALLOWED_KEYS: [&str; 5] = ["Enter", "Escape", "1", "2", "3"];
/// Plazo de `tmux()` (5 s), `wmctrl -a` (2 s) y `xprop` (350 ms).
pub const TMUX_TIMEOUT: Duration = Duration::from_secs(5);
pub const WMCTRL_TIMEOUT: Duration = Duration::from_secs(2);
pub const XPROP_TIMEOUT: Duration = Duration::from_millis(350);
/// `choose`: el `Enter` de confirmación sale 250 ms después del dígito.
pub const CHOOSE_DELAY: Duration = Duration::from_millis(250);
/// Paso del sondeo de un proceso hijo.
const POLL: Duration = Duration::from_millis(5);

/// `SESSION_RE = ^[A-Za-z0-9._-]{1,80}$` con `match` (el `$` admite un `\n` final).
pub fn valid_session(session: &str) -> bool {
    let core = session.strip_suffix('\n').unwrap_or(session);
    (1..=80).contains(&core.len())
        && core
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-'))
}

/// A quién va la acción: la sesión del aviso y, si lo trae, su pane.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Target {
    pub session: String,
    pub pane: String,
}

impl Target {
    /// `_target_payload(sess, pane, **extra)`: `session`, los extra y `pane`
    /// solo si cumple `PANE_RE` (en ese orden, como el `dict` del Python).
    pub fn payload(&self, extra: &[(&str, &str)]) -> Value {
        let mut map = Map::new();
        map.insert("session".into(), Value::String(self.session.clone()));
        for (key, value) in extra {
            map.insert((*key).into(), Value::String((*value).into()));
        }
        if valid_pane(&self.pane) {
            map.insert("pane".into(), Value::String(self.pane.clone()));
        }
        Value::Object(map)
    }
}

/// Resultado de un proceso: `returncode == 0` y su salida estándar.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Ran {
    pub ok: bool,
    pub stdout: String,
}

/// Ejecuta `command` con salidas capturadas y un plazo. Como el `except` de
/// `tmux()`: si no arranca, vence el plazo (se mata) o la salida no es UTF-8
/// (`text=True`), devuelve `Ran { ok: false, stdout: "" }`.
fn run_captured(mut command: Command, timeout: Duration) -> Ran {
    command
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    let Ok(mut child) = command.spawn() else {
        return Ran::default();
    };
    // Lectores en hilos propios: un hijo que llena la tubería no se bloquea, y
    // si un nieto se quedara con ella el plazo sigue mandando.
    let (out_tx, out_rx) = mpsc::channel();
    let (err_tx, err_rx) = mpsc::channel();
    for (pipe, tx) in [
        (
            child
                .stdout
                .take()
                .map(|p| Box::new(p) as Box<dyn Read + Send>),
            out_tx,
        ),
        (
            child
                .stderr
                .take()
                .map(|p| Box::new(p) as Box<dyn Read + Send>),
            err_tx,
        ),
    ] {
        let _ = std::thread::Builder::new()
            .name("notifyd-pipe".into())
            .spawn(move || {
                let mut buf = Vec::new();
                if let Some(mut pipe) = pipe {
                    let _ = pipe.read_to_end(&mut buf);
                }
                let _ = tx.send(buf);
            });
    }
    let deadline = Instant::now() + timeout;
    let status = loop {
        match child.try_wait() {
            Ok(Some(status)) => break Some(status),
            Ok(None) if Instant::now() < deadline => std::thread::sleep(POLL),
            _ => {
                let _ = child.kill();
                let _ = child.wait();
                break None;
            }
        }
    };
    let Some(status) = status else {
        return Ran::default();
    };
    let remaining = deadline.saturating_duration_since(Instant::now());
    let (Ok(out), Ok(err)) = (
        out_rx.recv_timeout(remaining),
        err_rx.recv_timeout(remaining),
    ) else {
        return Ran::default();
    };
    match (String::from_utf8(out), std::str::from_utf8(&err)) {
        (Ok(stdout), Ok(_)) => Ran {
            ok: status.success(),
            stdout,
        },
        _ => Ran::default(),
    }
}

/// Cómo se llama a tmux en la caída (`tmux(*args)` del Python).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct TmuxRunner {
    program: OsString,
    socket: Option<PathBuf>,
}

impl TmuxRunner {
    /// Producción: `tmux` del `PATH` y el entorno del proceso, como el Python.
    pub fn system() -> TmuxRunner {
        TmuxRunner {
            program: "tmux".into(),
            socket: None,
        }
    }

    /// `--tmux-socket <ruta>`: `tmux -S <ruta> …` (servidor privado de pruebas).
    pub fn with_socket(socket: PathBuf) -> TmuxRunner {
        TmuxRunner {
            program: "tmux".into(),
            socket: Some(socket),
        }
    }

    /// Otro ejecutable (pruebas: un `tmux` falso que anota su argv).
    pub fn with_program(program: OsString, socket: Option<PathBuf>) -> TmuxRunner {
        TmuxRunner { program, socket }
    }

    /// Argumentos completos tras el ejecutable: `-S <ruta>` delante si hay socket.
    pub fn argv(&self, args: &[&str]) -> Vec<OsString> {
        let mut argv = Vec::with_capacity(args.len() + 2);
        if let Some(socket) = &self.socket {
            argv.push("-S".into());
            argv.push(socket.clone().into_os_string());
        }
        argv.extend(args.iter().map(OsString::from));
        argv
    }

    /// `tmux(*args)`: plazo de 5 s; cualquier fallo es `returncode 1` sin salida.
    pub fn run(&self, args: &[&str]) -> Ran {
        let mut command = Command::new(&self.program);
        command.args(self.argv(args));
        if self.socket.is_some() {
            // Con socket propio, nada del entorno apunta al servidor del usuario.
            command.env_remove("TMUX");
        }
        run_captured(command, TMUX_TIMEOUT)
    }
}

/// Lo que tocan las acciones: el tablero, tmux y `wmctrl`.
#[derive(Clone, Debug)]
pub struct Effects {
    pub dash: DashClient,
    pub tmux: TmuxRunner,
    /// `wmctrl` (producción: el del `PATH`).
    pub wmctrl: OsString,
}

impl Effects {
    /// `dash(path, payload)`: `true` si el tablero respondió sin error. El
    /// cuerpo es el `json.dumps(payload)` del Python, byte a byte.
    fn dash(&self, path: &str, payload: &Value) -> bool {
        self.dash_with_timeout(path, payload, POST_TIMEOUT)
    }

    fn dash_with_timeout(&self, path: &str, payload: &Value, timeout: Duration) -> bool {
        let Ok(body) = comandos_core::json::response_dumps(payload) else {
            return false;
        };
        self.dash.post_body(path, &body, timeout)
    }

    /// POST cuyo resultado va en el cuerpo: estado y JSON, o `None` sin respuesta.
    fn dash_reply(&self, path: &str, payload: &Value, timeout: Duration) -> Option<(u16, Value)> {
        let body = comandos_core::json::response_dumps(payload).ok()?;
        self.dash.post_reply(path, &body, timeout)
    }

    /// `_pane_alive(pane)`: tmux 3.2a devuelve `rc=0` con destinos muertos,
    /// así que se compara la salida.
    fn pane_alive(&self, pane: &str) -> bool {
        valid_pane(pane)
            && py_strip(
                &self
                    .tmux
                    .run(&["display-message", "-p", "-t", pane, "#{pane_id}"])
                    .stdout,
            ) == pane
    }

    /// `alive(sess)`: `has-session -t =<sesión>`.
    fn session_alive(&self, session: &str) -> bool {
        valid_session(session)
            && self
                .tmux
                .run(&["has-session", "-t", &format!("={session}")])
                .ok
    }

    /// `_fallback_target(sess, pane)`: con pane, SOLO ese pane (varios agentes
    /// por sesión: el activo puede ser otro); sin pane, `=<sesión>:`.
    fn fallback_target(&self, target: &Target) -> Option<String> {
        if !target.pane.is_empty() {
            return self.pane_alive(&target.pane).then(|| target.pane.clone());
        }
        self.session_alive(&target.session)
            .then(|| format!("={}:", target.session))
    }
}

/// `send_key(sess, key, pane)`.
pub fn send_key(fx: &Effects, target: &Target, key: &str) {
    if !ALLOWED_KEYS.contains(&key) || !valid_session(&target.session) {
        return;
    }
    if !target.pane.is_empty() && !valid_pane(&target.pane) {
        return;
    }
    if fx.dash("/key", &target.payload(&[("key", key)])) {
        return;
    }
    if let Some(dest) = fx.fallback_target(target) {
        fx.tmux.run(&["send-keys", "-t", &dest, key]);
    }
}

/// `choose(sess, digit, pane)`: el dígito y, 250 ms después, `Enter`. El
/// Python programa el `Enter` con `GLib.timeout_add`; aquí la acción ya corre
/// en su propio hilo, así que espera ahí (mismo orden y plazo, sin GTK).
pub fn choose(fx: &Effects, target: &Target, digit: &str) {
    send_key(fx, target, digit);
    std::thread::sleep(CHOOSE_DELAY);
    send_key(fx, target, "Enter");
}

/// `send_text(sess, text, pane)`: el texto literal (`-l --`) y `Enter`.
pub fn send_text(fx: &Effects, target: &Target, text: &str) {
    let text = py_strip(text);
    if text.is_empty() || !valid_session(&target.session) {
        return;
    }
    if !target.pane.is_empty() && !valid_pane(&target.pane) {
        return;
    }
    if fx.dash("/send", &target.payload(&[("text", text)])) {
        return;
    }
    if let Some(dest) = fx.fallback_target(target) {
        fx.tmux.run(&["send-keys", "-t", &dest, "-l", "--", text]);
        fx.tmux.run(&["send-keys", "-t", &dest, "Enter"]);
    }
}

/// `open_session(sess, pane)`: el tablero enfoca la pestaña correcta; si no
/// responde, `switch-client -t =<sesión>` y `wmctrl -a <sesión>` (2 s).
pub fn open_session(fx: &Effects, target: &Target) {
    if !valid_session(&target.session) {
        return;
    }
    if fx.dash("/focus", &target.payload(&[])) {
        return;
    }
    fx.tmux
        .run(&["switch-client", "-t", &format!("={}", target.session)]);
    let mut wmctrl = Command::new(&fx.wmctrl);
    wmctrl.args(["-a", &target.session]);
    run_captured(wmctrl, WMCTRL_TIMEOUT);
}

/// `POST /api/hub/approval-decide` (`{ id, decision: "approve" | "deny" }`):
/// 1-click user approval/denial for protected MCP hub actions (`whatsapp/send_message`, etc.).
pub fn hub_approval_decide(fx: &Effects, id: &str, approve: bool) -> bool {
    if id.trim().is_empty() {
        return false;
    }
    let payload = serde_json::json!({
        "id": id.trim(),
        "decision": if approve { "approve" } else { "deny" },
    });
    let ok = fx.dash("/api/hub/approval-decide", &payload);
    if !ok {
        eprintln!(
            "comandos-notifyd: hub_approval_decide fallo via HTTP para id={id:?} (approve={approve})"
        );
    }
    ok
}

/// `POST /api/system-health/skill-candidate/{forge|dismiss}` (`{ id }`):
/// 1-click user action on a `skill_proposal` popup to launch the Skill Forger
/// with the smartest available model or permanently dismiss the proposal.
pub fn skill_proposal_decide(fx: &Effects, id: &str, forge: bool) -> bool {
    if id.trim().is_empty() {
        return false;
    }
    let route = if forge {
        "/api/system-health/skill-candidate/forge"
    } else {
        "/api/system-health/skill-candidate/dismiss"
    };
    let payload = serde_json::json!({ "id": id.trim() });
    let ok = fx.dash(route, &payload);
    if !ok {
        eprintln!(
            "comandos-notifyd: skill_proposal_decide fallo via HTTP en {route} para id={id:?}"
        );
    }
    ok
}

/// Por qué el tablero no completó una acción: su `code` estable (vacío si no
/// lo dio) y su texto literal (`error`).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ActionFailure {
    pub code: String,
    pub message: String,
}

impl ActionFailure {
    /// El único rechazo que puede repetirse con `force: true`: el agente tiene
    /// tareas en curso. Cualquier otro (pane movido, sin agente, otra operación
    /// en curso, agente atascado…) NUNCA se fuerza.
    pub fn can_force(&self) -> bool {
        self.code == "busy_children"
    }
}

/// Resultado de `handoff-terminate` / `exit-pane`: hecho SOLO con un 2xx cuyo
/// cuerpo dice `ok: true`. Un 502 `agent_stuck`, un 409 con su `code` o un 200
/// con `ok: false` son fallos con la causa del servidor; sin respuesta (tablero
/// caído o plazo vencido) no se da nada por hecho.
pub fn action_result(reply: Option<(u16, Value)>) -> Result<(), ActionFailure> {
    let Some((status, body)) = reply else {
        return Err(ActionFailure {
            code: "no_response".into(),
            message: "El tablero no respondió a tiempo. La acción puede seguir en curso: revisa el pane antes de repetirla.".into(),
        });
    };
    if (200..300).contains(&status) && body.get("ok").and_then(Value::as_bool) == Some(true) {
        return Ok(());
    }
    let field = |key: &str| {
        body.get(key)
            .and_then(Value::as_str)
            .map(py_strip)
            .unwrap_or_default()
            .to_string()
    };
    let message = field("error");
    Err(ActionFailure {
        code: field("code"),
        message: if message.is_empty() {
            format!("El tablero respondió HTTP {status} sin indicar la causa.")
        } else {
            message
        },
    })
}

/// La acción del popup que falló (para el título del aviso de error).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum FailedAction {
    Handoff,
    ExitPane,
}

/// Tipo de aviso de una acción del popup que el tablero no completó: no se
/// cierra solo ni lo suprime el foco, y no es un «te espera» (el barrido no lo toca).
pub const ACTION_ERROR_KIND: &str = "action_error";

/// El aviso que deja a la vista la causa literal cuando el handoff o el cierre
/// pedidos desde un popup no se completaron (antes solo iba a stderr y el popup
/// ya se había cerrado). No ofrece forzar: con `busy_children` dice dónde hacerlo.
pub fn failure_notice(
    target: &Target,
    action: FailedAction,
    failure: &ActionFailure,
    lang: Lang,
) -> Notice {
    let title = match (action, lang) {
        (FailedAction::Handoff, Lang::Es) => "Handoff no completado",
        (FailedAction::Handoff, Lang::En) => "Handoff not completed",
        (FailedAction::ExitPane, Lang::Es) => "No se pudo terminar la sesión",
        (FailedAction::ExitPane, Lang::En) => "Could not end the session",
    };
    let hint = match (failure.can_force(), lang) {
        (false, _) => "",
        (true, Lang::Es) => "\n\nPulsa Handoff en el panel de ComandOS; si sigue habiendo tareas activas, ahí aparecerá Forzar.",
        (true, Lang::En) => "\n\nPress Handoff in the ComandOS panel; if tasks are still running, Force will appear there.",
    };
    let full = format!("{}{hint}", failure.message);
    Notice {
        title: title.into(),
        body: full.chars().take(400).collect(),
        session: target.session.clone(),
        kind: ACTION_ERROR_KIND.into(),
        pane: target.pane.clone(),
        full,
        ..Notice::default()
    }
}

/// `POST /api/session/handoff-terminate` (`reopen: true|false`), síncrono (sin
/// `async`): espera el final. `Err` lleva la causa literal del servidor.
pub fn handoff_terminate(fx: &Effects, target: &Target, reopen: bool) -> Result<(), ActionFailure> {
    if !valid_session(&target.session) || !valid_pane(&target.pane) {
        eprintln!(
            "comandos-notifyd: handoff_terminate rechazado: destino invalido session={:?} pane={:?}",
            target.session, target.pane
        );
        return Err(ActionFailure {
            code: "bad_request".into(),
            message: "Destino inválido: el aviso no trae una sesión y un pane válidos.".into(),
        });
    }
    let payload = serde_json::json!({
        "session": target.session,
        "pane": target.pane,
        "reopen": reopen,
    });
    let result = action_result(fx.dash_reply(
        "/api/session/handoff-terminate",
        &payload,
        HANDOFF_TIMEOUT,
    ));
    if let Err(failure) = &result {
        eprintln!(
            "comandos-notifyd: handoff_terminate no se completó para {}:{} (reopen={reopen}, code={:?}): {}",
            target.session, target.pane, failure.code, failure.message
        );
    }
    result
}

/// `POST /api/session/context-snooze` (`mode: "this_prompt"`, ignora SOLO este prompt).
pub fn context_snooze(fx: &Effects, target: &Target, _delta_tokens: u64) -> bool {
    if !valid_session(&target.session) || !valid_pane(&target.pane) {
        eprintln!(
            "comandos-notifyd: context_snooze rechazado: destino invalido session={:?} pane={:?}",
            target.session, target.pane
        );
        return false;
    }
    let payload = serde_json::json!({
        "session": target.session,
        "pane": target.pane,
        "mode": "this_prompt",
    });
    let ok = fx.dash("/api/session/context-snooze", &payload);
    if !ok {
        eprintln!(
            "comandos-notifyd: context_snooze fallo via HTTP para {}:{}",
            target.session, target.pane
        );
    }
    ok
}

/// `POST /api/session/exit-pane` (`closeTerminal: true|false`). Hecho solo si
/// el cuerpo dice `ok: true` (502 `agent_stuck`, 409 `handoff_in_progress`).
/// El servidor espera al agente y limpia sus procesos: mismo plazo que el handoff.
pub fn exit_pane(fx: &Effects, target: &Target, close_terminal: bool) -> Result<(), ActionFailure> {
    if !valid_session(&target.session) || !valid_pane(&target.pane) {
        eprintln!(
            "comandos-notifyd: exit_pane rechazado: destino invalido session={:?} pane={:?}",
            target.session, target.pane
        );
        return Err(ActionFailure {
            code: "bad_request".into(),
            message: "Destino inválido: el aviso no trae una sesión y un pane válidos.".into(),
        });
    }
    let payload = serde_json::json!({
        "session": target.session,
        "pane": target.pane,
        "closeTerminal": close_terminal,
    });
    let result = action_result(fx.dash_reply("/api/session/exit-pane", &payload, HANDOFF_TIMEOUT));
    if let Err(failure) = &result {
        eprintln!(
            "comandos-notifyd: exit_pane no se completó para {}:{} (closeTerminal={close_terminal}, code={:?}): {}",
            target.session, target.pane, failure.code, failure.message
        );
    }
    result
}

/// Extrae el ID hexadecimal de ventana de `xprop -root _NET_ACTIVE_WINDOW`.
pub fn parse_active_window_id(xprop_root_stdout: &str) -> Option<String> {
    let raw = xprop_root_stdout.split('#').nth(1)?;
    let token = raw
        .split(|c: char| c.is_whitespace() || c == ',')
        .find(|s| !s.is_empty())?;
    let hex = token.strip_prefix("0x").or_else(|| token.strip_prefix("0X"))?;
    if hex.is_empty() || !hex.bytes().all(|b| b.is_ascii_hexdigit()) {
        return None;
    }
    if u64::from_str_radix(hex, 16).ok()? == 0 {
        return None;
    }
    Some(format!("0x{}", hex.to_ascii_lowercase()))
}

/// Clases de ventana (`WM_CLASS`, instancia o clase, sin distinguir mayúsculas)
/// de ComandOS Desktop: la app Flutter (`app.comandos.desktop`) y los nombres
/// de sus versiones anteriores.
const COMANDOS_WM_CLASSES: [&str; 4] =
    ["app.comandos.desktop", "comandos_desktop", "comandos-app", "cc-app"];

/// Comprueba si la salida de `xprop -id <win> WM_CLASS _NET_WM_NAME` pertenece a ComandOS Desktop.
///
/// Decide solo por `WM_CLASS` y por nombre exacto. Un «contiene comandos»
/// también valía para el popup de `comandos-notifyd`, y el título valía para
/// cualquier ventana que empezara por «ComandOS» (el gestor de archivos en la
/// carpeta del repo, un editor, una pestaña del navegador): con el foco en
/// una de esas, un aviso «listo» no se pintaba en ningún lado.
pub fn is_comandos_window_props(xprop_win_stdout: &str) -> bool {
    xprop_win_stdout
        .lines()
        .filter(|line| line.starts_with("WM_CLASS"))
        .filter_map(|line| line.split_once('='))
        .flat_map(|(_, value)| value.split(','))
        .map(|name| name.trim().trim_matches('"').to_ascii_lowercase())
        .any(|name| COMANDOS_WM_CLASSES.contains(&name.as_str()))
}

/// Tipos de aviso cuyo popup flotante sobra mientras ComandOS Desktop tiene el
/// foco, porque la app ya los lleva por dentro y nadie tiene que decidir nada
/// en el popup:
/// - `context_limit`: lo maneja `3E · Guardia de Pane` dentro de `comandos-app`.
/// - `info` (anuncios: noticias de skills/MCPs, modelos nuevos): quien lo
///   manda ya lo dejó en app-state (`notice_emit("announcement", …)`), que es
///   lo que sirve `/notices`.
/// - `done` («listo»): la sesión queda marcada sin leer en la barra de sesiones.
///
/// Fuera a propósito, se pintan siempre: `waiting` («te espera») y
/// `hub_approval` exigen una acción y la app enfocada puede estar mostrando
/// otra sesión (en escritorio no corre `NoticeWatcher`, que es solo móvil);
/// también cualquier tipo desconocido.
pub fn focus_suppressible(kind: &str) -> bool {
    matches!(kind, "context_limit" | "info" | "done")
}

/// Suprime el popup flotante de un aviso `focus_suppressible` cuando ComandOS
/// Desktop está enfocado. Solo deja de pintarse: el registro del aviso (lo
/// escribe quien lo manda, antes del POST) y los sonidos (cc-notifyd no emite
/// ninguno) no pasan por aquí.
pub fn should_suppress_popup(kind: &str, comandos_focused: bool) -> bool {
    comandos_focused && focus_suppressible(kind)
}

/// El foco de ComandOS para un aviso de tipo `kind`: `probe` (la consulta a
/// X11, dos `xprop`) solo corre para los tipos que el foco puede suprimir.
pub fn focus_for(kind: &str, probe: impl FnOnce() -> bool) -> bool {
    focus_suppressible(kind) && probe()
}

/// Si el foco de ComandOS puede suprimir ESTE aviso. Un «listo» solo cuando
/// nombra su sesión: ese es el fin de turno que la app enfocada ya muestra
/// (sesión sin leer y aviso por dentro). Un `done` sin sesión es un popup
/// pedido a propósito (recordatorios y enlaces guardados del tablero web por
/// `/notify-popup`, alertas de modelo) que nadie más pinta: sale siempre.
pub fn focus_suppressible_notice(kind: &str, session: &str) -> bool {
    focus_suppressible(kind) && (kind != "done" || !session.trim().is_empty())
}

/// Consulta X11 (`xprop`, plazo corto 350 ms) fuera del hilo de GTK para saber si la
/// ventana activa pertenece a ComandOS Desktop.
pub fn is_comandos_desktop_focused() -> bool {
    if std::env::var_os("DISPLAY").is_none_or(|d| d.is_empty()) {
        return false;
    }
    let mut root_cmd = Command::new("xprop");
    root_cmd.args(["-root", "_NET_ACTIVE_WINDOW"]);
    let root = run_captured(root_cmd, XPROP_TIMEOUT);
    if !root.ok {
        return false;
    }
    let Some(win_id) = parse_active_window_id(&root.stdout) else {
        return false;
    };
    let mut win_cmd = Command::new("xprop");
    win_cmd.args(["-id", &win_id, "WM_CLASS", "_NET_WM_NAME"]);
    let props = run_captured(win_cmd, XPROP_TIMEOUT);
    props.ok && is_comandos_window_props(&props.stdout)
}

/// Ejecuta una acción fuera del hilo de GTK (el Python bloqueaba el bucle).
pub fn in_background(name: &str, action: impl FnOnce() + Send + 'static) {
    if let Err(err) = std::thread::Builder::new()
        .name(name.to_string())
        .spawn(action)
    {
        eprintln!("comandos-notifyd: no se pudo lanzar {name}: {err}");
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::{Read, Write};
    use std::net::TcpListener;

    #[test]
    fn context_limit_actions_post_expected_endpoints_and_payloads() {
        let listener = TcpListener::bind(("127.0.0.1", 0)).unwrap();
        let port = listener.local_addr().unwrap().port();
        let server = std::thread::spawn(move || {
            let mut seen = Vec::new();
            for _ in 0..5 {
                let (mut stream, _) = listener.accept().unwrap();
                let mut buf = [0u8; 4096];
                let n = stream.read(&mut buf).unwrap();
                let req = String::from_utf8_lossy(&buf[..n]).into_owned();
                seen.push(req);
                let _ = stream.write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 11\r\n\r\n{\"ok\":true}");
            }
            seen
        });
        let fx = Effects {
            dash: DashClient::parse(&format!("http://127.0.0.1:{port}")).unwrap(),
            tmux: TmuxRunner::system(),
            wmctrl: "wmctrl".into(),
        };
        let target = Target {
            session: "demo".into(),
            pane: "%7".into(),
        };
        assert_eq!(handoff_terminate(&fx, &target, true), Ok(()));
        assert_eq!(handoff_terminate(&fx, &target, false), Ok(()));
        assert!(context_snooze(&fx, &target, 50_000));
        assert_eq!(exit_pane(&fx, &target, false), Ok(()));
        assert_eq!(exit_pane(&fx, &target, true), Ok(()));

        let seen = server.join().unwrap();
        assert!(seen[0].starts_with("POST /api/session/handoff-terminate "));
        assert!(seen[0].contains("\"reopen\": true"));
        assert!(!seen[0].contains("async") && !seen[0].contains("force"), "sync, never forced");
        assert!(seen[1].starts_with("POST /api/session/handoff-terminate "));
        assert!(seen[1].contains("\"reopen\": false"));
        assert!(seen[2].starts_with("POST /api/session/context-snooze "));
        assert!(seen[2].contains("\"mode\": \"this_prompt\""));
        assert!(seen[3].starts_with("POST /api/session/exit-pane "));
        assert!(seen[3].contains("\"closeTerminal\": false"));
        assert!(seen[4].starts_with("POST /api/session/exit-pane "));
        assert!(seen[4].contains("\"closeTerminal\": true"));
    }

    #[test]
    fn x11_focus_parser_and_context_limit_suppression_work() {
        assert_eq!(
            parse_active_window_id("_NET_ACTIVE_WINDOW(WINDOW): window id # 0x4200007\n").as_deref(),
            Some("0x4200007")
        );
        assert_eq!(
            parse_active_window_id("_NET_ACTIVE_WINDOW(WINDOW): window id # 0x0\n"),
            None
        );
        assert_eq!(parse_active_window_id("no such property"), None);

        assert!(is_comandos_window_props(
            "WM_CLASS(STRING) = \"comandos-app\", \"Comandos-app\"\n_NET_WM_NAME(UTF8_STRING) = \"ComandOS\"\n"
        ));
        assert!(is_comandos_window_props(
            "WM_CLASS(STRING) = \"cc-app\", \"Cc-app\"\n"
        ));
        assert!(!is_comandos_window_props(
            "WM_CLASS(STRING) = \"google-chrome\", \"Google-chrome\"\n_NET_WM_NAME(UTF8_STRING) = \"Docs\"\n"
        ));
        // La app Flutter real.
        assert!(is_comandos_window_props(
            "WM_CLASS(STRING) = \"app.comandos.desktop\", \"App.comandos.desktop\"\n_NET_WM_NAME(UTF8_STRING) = \"ComandOS\"\n"
        ));
        // El propio popup de notifyd no es la app.
        assert!(!is_comandos_window_props(
            "WM_CLASS(STRING) = \"comandos-notifyd\", \"Comandos-notifyd\"\n_NET_WM_NAME(UTF8_STRING) = \"ComandOS\"\n"
        ));
        // Ni una ventana ajena cuyo título empieza por «ComandOS».
        assert!(!is_comandos_window_props(
            "WM_CLASS(STRING) = \"org.gnome.Nautilus\", \"Org.gnome.Nautilus\"\n_NET_WM_NAME(UTF8_STRING) = \"ComandOS\"\n"
        ));
        assert!(!is_comandos_window_props(
            "WM_CLASS(STRING) = \"brave-browser\", \"Brave-browser\"\n_NET_WM_NAME(UTF8_STRING) = \"Comandos de git - Brave\"\n"
        ));
        // Sin WM_CLASS no se afirma nada.
        assert!(!is_comandos_window_props("_NET_WM_NAME(UTF8_STRING) = \"ComandOS\"\n"));
        assert!(!is_comandos_window_props(""));

        assert!(should_suppress_popup("context_limit", true));
        assert!(!should_suppress_popup("context_limit", false));
        assert!(!should_suppress_popup("waiting", true));
    }

    #[test]
    fn an_action_is_done_only_when_the_body_says_ok() {
        use serde_json::json;
        assert_eq!(action_result(Some((200, json!({"ok": true, "closed": true})))), Ok(()));
        assert_eq!(action_result(Some((202, json!({"ok": true})))), Ok(()));
        // El estado solo no basta: 200 con `ok: false`, sin `ok` o sin JSON no es «hecho».
        for body in [json!({"ok": false, "error": "no cerró"}), json!({}), Value::Null] {
            assert!(action_result(Some((200, body.clone()))).is_err(), "{body}");
        }
        // La causa literal y el código del servidor.
        let stuck = action_result(Some((
            502,
            json!({"ok": false, "exited": false, "code": "agent_stuck", "error": "  El agente no cerró tras SIGKILL\n"}),
        )))
        .unwrap_err();
        assert_eq!(stuck.code, "agent_stuck");
        assert_eq!(stuck.message, "El agente no cerró tras SIGKILL");
        // Sin causa: se dice el estado, nunca un mensaje vacío.
        let bare = action_result(Some((409, json!({"ok": false})))).unwrap_err();
        assert_eq!((bare.code.as_str(), bare.message.contains("HTTP 409")), ("", true));
        // Sin respuesta (tablero caído o plazo vencido): tampoco se da por hecho.
        let lost = action_result(None).unwrap_err();
        assert_eq!(lost.code, "no_response");
        assert!(!lost.can_force());
    }

    #[test]
    fn force_is_only_for_busy_children() {
        let failure = |code: &str| ActionFailure {
            code: code.into(),
            message: "x".into(),
        };
        assert!(failure("busy_children").can_force());
        for code in [
            "pane_moved",
            "no_agent",
            "agent_not_foreground",
            "operation_in_progress",
            "unknown_harness",
            "handoff_in_progress",
            "tmux_unavailable",
            "agent_stuck",
            "no_response",
            "",
        ] {
            assert!(!failure(code).can_force(), "{code}");
        }
    }

    #[test]
    fn a_failed_action_becomes_a_notice_with_the_literal_cause() {
        let target = Target {
            session: "term-r54".into(),
            pane: "%127".into(),
        };
        let stuck = ActionFailure {
            code: "agent_stuck".into(),
            message: "El agente no cerró tras SIGKILL".into(),
        };
        let notice = failure_notice(&target, FailedAction::Handoff, &stuck, Lang::Es);
        assert_eq!(notice.title, "Handoff no completado");
        assert_eq!(notice.body, "El agente no cerró tras SIGKILL");
        assert_eq!(notice.full, notice.body);
        assert_eq!((notice.session.as_str(), notice.pane.as_str()), ("term-r54", "%127"));
        assert_eq!(notice.kind, ACTION_ERROR_KIND);
        // Se pinta siempre (el foco no lo suprime) y el barrido de «te espera» no lo cierra.
        assert!(!should_suppress_popup(&notice.kind, true));
        assert_ne!(notice.kind, "waiting");
        // `busy_children`: no se fuerza desde el popup; se dice dónde.
        let busy = ActionFailure {
            code: "busy_children".into(),
            message: "El agente tiene tareas activas: cargo build".into(),
        };
        let notice = failure_notice(&target, FailedAction::Handoff, &busy, Lang::Es);
        assert!(notice.full.starts_with("El agente tiene tareas activas: cargo build"));
        assert!(notice.full.contains("Pulsa Handoff en el panel de ComandOS; si sigue habiendo tareas activas, ahí aparecerá Forzar."));
        assert!(!failure_notice(&target, FailedAction::Handoff, &stuck, Lang::En).full.contains("Force"));
        assert_eq!(
            failure_notice(&target, FailedAction::ExitPane, &stuck, Lang::Es).title,
            "No se pudo terminar la sesión"
        );
        // Un texto largo queda entero en `full`; el cuerpo se recorta por carácter.
        let long = ActionFailure {
            code: String::new(),
            message: "ñ".repeat(900),
        };
        let notice = failure_notice(&target, FailedAction::Handoff, &long, Lang::Es);
        assert_eq!(notice.body.chars().count(), 400);
        assert_eq!(notice.full.chars().count(), 900);
    }

    #[test]
    fn a_refused_handoff_or_exit_is_reported_not_assumed() {
        let listener = TcpListener::bind(("127.0.0.1", 0)).unwrap();
        let port = listener.local_addr().unwrap().port();
        let replies: [(u16, &str); 4] = [
            (409, r#"{"ok":false,"error":"No hay un agente reconocido en el pane","code":"no_agent"}"#),
            (409, r#"{"ok":false,"error":"El agente tiene tareas activas: cargo","code":"busy_children","busy":true,"activeChildren":["cargo"]}"#),
            (502, r#"{"ok":false,"exited":false,"code":"agent_stuck","error":"El agente no cerró"}"#),
            (200, r#"{"ok":false,"error":"no se pudo relanzar","code":"launch_failed"}"#),
        ];
        let server = std::thread::spawn(move || {
            for (status, body) in replies {
                let (mut stream, _) = listener.accept().unwrap();
                let mut buf = [0u8; 4096];
                let _ = stream.read(&mut buf).unwrap();
                let _ = stream.write_all(
                    format!(
                        "HTTP/1.1 {status} X\r\nContent-Length: {}\r\n\r\n{body}",
                        body.len()
                    )
                    .as_bytes(),
                );
            }
        });
        let fx = Effects {
            dash: DashClient::parse(&format!("http://127.0.0.1:{port}")).unwrap(),
            tmux: TmuxRunner::system(),
            wmctrl: "wmctrl".into(),
        };
        let target = Target {
            session: "demo".into(),
            pane: "%7".into(),
        };
        let no_agent = handoff_terminate(&fx, &target, true).unwrap_err();
        assert_eq!(no_agent.code, "no_agent");
        assert_eq!(no_agent.message, "No hay un agente reconocido en el pane");
        assert!(!no_agent.can_force());
        assert!(handoff_terminate(&fx, &target, true).unwrap_err().can_force());
        let stuck = exit_pane(&fx, &target, true).unwrap_err();
        assert_eq!((stuck.code.as_str(), stuck.message.as_str()), ("agent_stuck", "El agente no cerró"));
        // Un 200 con `ok: false` (respuesta síncrona de un handoff fallido) tampoco es «hecho».
        assert_eq!(handoff_terminate(&fx, &target, true).unwrap_err().code, "launch_failed");
        server.join().unwrap();
        // Destino inválido: ni siquiera se llama al tablero.
        let bad = Target {
            session: "demo".into(),
            pane: "7".into(),
        };
        assert_eq!(handoff_terminate(&fx, &bad, true).unwrap_err().code, "bad_request");
        assert_eq!(exit_pane(&fx, &bad, false).unwrap_err().code, "bad_request");
    }

    #[test]
    fn a_done_without_session_is_never_suppressed_by_focus() {
        assert!(focus_suppressible_notice("done", "term-r1"));
        assert!(!focus_suppressible_notice("done", ""));
        assert!(!focus_suppressible_notice("done", "  "));
        assert!(focus_suppressible_notice("info", ""));
        assert!(focus_suppressible_notice("context_limit", ""));
        assert!(!focus_suppressible_notice("waiting", "term-r1"));
        assert!(!focus_suppressible_notice("hub_approval", "term-r1"));
    }

    #[test]
    fn focus_suppresses_only_informational_kinds() {
        // Informativos que la app ya lleva por dentro: sin popup con foco.
        for kind in ["context_limit", "info", "done"] {
            assert!(focus_suppressible(kind), "{kind}");
            assert!(should_suppress_popup(kind, true), "{kind}");
            // Sin foco (otra ventana, app minimizada o cerrada) se pintan.
            assert!(!should_suppress_popup(kind, false), "{kind}");
        }
        // Exigen acción o son desconocidos: se pintan siempre.
        for kind in ["waiting", "hub_approval", "", "error", "INFO", "done "] {
            assert!(!focus_suppressible(kind), "{kind:?}");
            assert!(!should_suppress_popup(kind, true), "{kind:?}");
            assert!(!should_suppress_popup(kind, false), "{kind:?}");
        }
    }

    #[test]
    fn focus_is_probed_only_for_suppressible_kinds() {
        let probes = std::cell::Cell::new(0);
        let probe = |focused: bool| {
            probes.set(probes.get() + 1);
            focused
        };
        // Sin `xprop` para lo que se pinta de todos modos.
        for kind in ["waiting", "hub_approval", "otro"] {
            assert!(!focus_for(kind, || probe(true)), "{kind}");
        }
        assert_eq!(probes.get(), 0);
        for kind in ["info", "done", "context_limit"] {
            assert!(focus_for(kind, || probe(true)), "{kind}");
            assert!(!focus_for(kind, || probe(false)), "{kind}");
        }
        assert_eq!(probes.get(), 6);
    }

    #[test]
    fn hub_approval_decide_posts_approve_and_deny() {
        let listener = TcpListener::bind(("127.0.0.1", 0)).unwrap();
        let port = listener.local_addr().unwrap().port();
        let server = std::thread::spawn(move || {
            let mut seen = Vec::new();
            for _ in 0..2 {
                let (mut stream, _) = listener.accept().unwrap();
                let mut buf = [0u8; 4096];
                let n = stream.read(&mut buf).unwrap();
                seen.push(String::from_utf8_lossy(&buf[..n]).into_owned());
                let _ = stream.write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 11\r\n\r\n{\"ok\":true}");
            }
            seen
        });
        let fx = Effects {
            dash: DashClient::parse(&format!("http://127.0.0.1:{port}")).unwrap(),
            tmux: TmuxRunner::system(),
            wmctrl: "wmctrl".into(),
        };
        assert!(hub_approval_decide(&fx, "ha-1", true));
        assert!(hub_approval_decide(&fx, "ha-2", false));
        let seen = server.join().unwrap();
        assert!(seen[0].starts_with("POST /api/hub/approval-decide "));
        assert!(seen[0].contains("\"id\":\"ha-1\"") || seen[0].contains("\"id\": \"ha-1\""));
        assert!(seen[0].contains("\"decision\":\"approve\"") || seen[0].contains("\"decision\": \"approve\""));
        assert!(seen[1].starts_with("POST /api/hub/approval-decide "));
        assert!(seen[1].contains("\"id\":\"ha-2\"") || seen[1].contains("\"id\": \"ha-2\""));
        assert!(seen[1].contains("\"decision\":\"deny\"") || seen[1].contains("\"decision\": \"deny\""));
    }
}
