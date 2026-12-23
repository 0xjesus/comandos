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

/// `POST /api/session/handoff-terminate` (`reopen: true|false`).
pub fn handoff_terminate(fx: &Effects, target: &Target, reopen: bool) -> bool {
    if !valid_session(&target.session) || !valid_pane(&target.pane) {
        eprintln!(
            "comandos-notifyd: handoff_terminate rechazado: destino invalido session={:?} pane={:?}",
            target.session, target.pane
        );
        return false;
    }
    let payload = serde_json::json!({
        "session": target.session,
        "pane": target.pane,
        "reopen": reopen,
    });
    let ok = fx.dash_with_timeout("/api/session/handoff-terminate", &payload, HANDOFF_TIMEOUT);
    if !ok {
        eprintln!(
            "comandos-notifyd: handoff_terminate fallo via HTTP para {}:{} (reopen={reopen})",
            target.session, target.pane
        );
    }
    ok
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

/// `POST /api/session/exit-pane` (`closeTerminal: true|false`).
pub fn exit_pane(fx: &Effects, target: &Target, close_terminal: bool) -> bool {
    if !valid_session(&target.session) || !valid_pane(&target.pane) {
        eprintln!(
            "comandos-notifyd: exit_pane rechazado: destino invalido session={:?} pane={:?}",
            target.session, target.pane
        );
        return false;
    }
    let payload = serde_json::json!({
        "session": target.session,
        "pane": target.pane,
        "closeTerminal": close_terminal,
    });
    let ok = fx.dash("/api/session/exit-pane", &payload);
    if !ok {
        eprintln!(
            "comandos-notifyd: exit_pane fallo via HTTP para {}:{} (closeTerminal={close_terminal})",
            target.session, target.pane
        );
    }
    ok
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
        assert!(handoff_terminate(&fx, &target, true));
        assert!(handoff_terminate(&fx, &target, false));
        assert!(context_snooze(&fx, &target, 50_000));
        assert!(exit_pane(&fx, &target, false));
        assert!(exit_pane(&fx, &target, true));

        let seen = server.join().unwrap();
        assert!(seen[0].starts_with("POST /api/session/handoff-terminate "));
        assert!(seen[0].contains("\"reopen\": true"));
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
