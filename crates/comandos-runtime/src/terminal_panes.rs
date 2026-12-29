//! Callback-owned pane controls; this library never invokes tmux.
use crate::{pane_typing::TmuxResult, terminal_history::friendly_path};
use comandos_core::json::dumps;
use serde_json::{Map, Value, json};
use sha2::{Digest, Sha256};
use std::sync::{Condvar, Mutex};
use std::thread::ThreadId;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PaneError(pub String);
impl std::fmt::Display for PaneError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.0)
    }
}
impl std::error::Error for PaneError {}
pub type Result<T> = std::result::Result<T, PaneError>;
pub const FOCUS_KEY_BASE: usize = 900;
pub const FOCUS_KEY_COUNT: usize = 32;
const INVENTORY_FORMAT: &str = "#{pane_id}\t#{pane_active}\t#{pane_current_command}\t#{pane_index}\t#{pane_current_path}\t#{pane_left}\t#{pane_top}\t#{pane_width}\t#{pane_height}";
const STABLE_FIELDS: [&str; 6] = [
    "socket_path",
    "pid",
    "server_start",
    "session_id",
    "pane_id",
    "pane_pid",
];
// Match Python's global RLock, including callback reentry on the owning thread.
static SERIAL: Mutex<(Option<ThreadId>, usize)> = Mutex::new((None, 0));
static READY: Condvar = Condvar::new();
struct SerialGuard;
impl SerialGuard {
    fn acquire() -> Self {
        let owner = std::thread::current().id();
        let mut state = SERIAL
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        while state.0.is_some_and(|current| current != owner) {
            state = READY
                .wait(state)
                .unwrap_or_else(std::sync::PoisonError::into_inner);
        }
        state.0 = Some(owner);
        state.1 += 1;
        Self
    }
}
impl Drop for SerialGuard {
    fn drop(&mut self) {
        let mut state = SERIAL
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        state.1 -= 1;
        if state.1 == 0 {
            state.0 = None;
            READY.notify_all();
        }
    }
}
fn error(message: &str) -> PaneError {
    PaneError(message.into())
}
fn digits(value: &str) -> bool {
    !value.is_empty() && value.bytes().all(|b| b.is_ascii_digit())
}
fn pane_id(value: &str) -> bool {
    value.strip_prefix('%').is_some_and(digits)
}
fn machine_number(value: &str) -> bool {
    digits(value.strip_prefix(['$', '%']).unwrap_or(value))
}
fn machine_string(value: &Value) -> Option<String> {
    match value {
        Value::String(s) => Some(s.clone()),
        Value::Number(n) if !n.as_str().contains(['.', 'e', 'E']) => Some(n.to_string()),
        _ => None,
    }
}
fn splitlines(text: &str) -> Vec<&str> {
    let mut rows = Vec::new();
    let mut start = 0;
    let mut iter = text.char_indices().peekable();
    while let Some((at, ch)) = iter.next() {
        if matches!(
            ch,
            '\n' | '\r'
                | '\u{b}'
                | '\u{c}'
                | '\u{1c}'
                | '\u{1d}'
                | '\u{1e}'
                | '\u{85}'
                | '\u{2028}'
                | '\u{2029}'
        ) {
            rows.push(&text[start..at]);
            start = at + ch.len_utf8();
            if ch == '\r'
                && iter.peek().is_some_and(|(_, c)| *c == '\n')
                && let Some((i, c)) = iter.next()
            {
                start = i + c.len_utf8();
            }
        }
    }
    if start < text.len() {
        rows.push(&text[start..]);
    }
    rows
}
/// Version includes only stable identity fields with Python's sorted default ASCII JSON.
pub fn version(identity: &Value) -> Result<String> {
    let object = identity
        .as_object()
        .ok_or_else(|| error("No se pudo verificar la identidad del panel"))?;
    let stable: Map<String, Value> = STABLE_FIELDS
        .iter()
        .map(|key| {
            (
                (*key).into(),
                object.get(*key).cloned().unwrap_or_else(|| json!("")),
            )
        })
        .collect();
    let raw = dumps(&Value::Object(stable), true, false).map_err(PaneError)?;
    Ok(format!("{:x}", Sha256::digest(raw.as_bytes())))
}
pub fn focus_key(index: usize) -> String {
    format!("\u{1b}[4242;{index}~")
}
struct Pane {
    public: Value,
    raw: Value,
}
fn inventory(
    tmux: &mut impl FnMut(&[&str]) -> Result<TmuxResult>,
    identify: &mut impl FnMut(&str, &str) -> Result<Value>,
    session: &str,
    home: &str,
) -> Result<Vec<Pane>> {
    let target = format!("={session}:");
    let result = tmux(&["list-panes", "-t", &target, "-F", INVENTORY_FORMAT])?;
    if result.returncode != 0 {
        return Err(error("No se encuentra la sesión"));
    }
    let mut panes = Vec::new();
    for line in splitlines(&result.stdout) {
        let head = line.splitn(5, '\t').collect::<Vec<_>>();
        let &[id, active, command, index, rest] = head.as_slice() else {
            return Err(error("No se pudo leer la lista de paneles"));
        };
        if !pane_id(id) || !digits(index) {
            return Err(error("No se pudo leer la lista de paneles"));
        }
        let index = index
            .parse::<u64>()
            .map_err(|_| error("No se pudo leer la lista de paneles"))?;
        // Orden de claves del Python: id, active, title, path, geometría, index, identity.
        let mut public = Map::new();
        public.insert("id".into(), json!(id));
        public.insert("active".into(), json!(active == "1"));
        public.insert(
            "title".into(),
            json!(command.chars().take(100).collect::<String>()),
        );
        // La ruta puede traer tabuladores: la geometría va al final, se lee desde la derecha.
        let mut parts = rest.rsplitn(5, '\t').collect::<Vec<_>>();
        parts.reverse();
        let (path, geometry) = match parts.as_slice() {
            &[path, left, top, width, height]
                if [left, top, width, height].iter().all(|p| digits(p)) =>
            {
                (path, Some([left, top, width, height]))
            }
            _ => (rest, None),
        };
        public.insert(
            "path".into(),
            json!(
                friendly_path(path, home)
                    .chars()
                    .take(300)
                    .collect::<String>()
            ),
        );
        if let Some(values) = geometry {
            for (key, raw) in ["left", "top", "width", "height"].iter().zip(values) {
                let value = raw
                    .parse::<u64>()
                    .map_err(|_| error("No se pudo leer la lista de paneles"))?;
                public.insert((*key).into(), json!(value));
            }
        }
        public.insert("index".into(), json!(index));
        // `identify` es `_pane_identity` del llamador: él valida pane y sesión.
        // Los dígitos de la identidad se validan en `execute`, antes del `if-shell`.
        let raw = identify(session, id)?;
        public.insert("identity".into(), json!(version(&raw)?));
        panes.push(Pane {
            public: Value::Object(public),
            raw,
        });
    }
    if panes.is_empty() {
        return Err(error("No hay paneles disponibles"));
    }
    Ok(panes)
}
fn public(panes: &[Pane]) -> Value {
    Value::Array(panes.iter().map(|p| p.public.clone()).collect())
}
fn ensure_focus_keys(tmux: &mut impl FnMut(&[&str]) -> Result<TmuxResult>) -> Result<()> {
    let mut args = Vec::new();
    for i in 0..FOCUS_KEY_COUNT {
        args.extend([
            "set-option".into(),
            "-s".into(),
            format!("user-keys[{}]", FOCUS_KEY_BASE + i),
            focus_key(i),
            ";".into(),
            "bind-key".into(),
            "-n".into(),
            format!("User{}", FOCUS_KEY_BASE + i),
            "select-pane".into(),
            "-t".into(),
            format!(":.{i}"),
            ";".into(),
        ]);
    }
    args.pop();
    let refs = args.iter().map(String::as_str).collect::<Vec<_>>();
    if tmux(&refs)?.returncode != 0 {
        return Err(error("No se pudo preparar el foco del dispositivo"));
    }
    Ok(())
}
fn remote_focus(
    tmux: &mut impl FnMut(&[&str]) -> Result<TmuxResult>,
    session: &str,
) -> Result<Value> {
    let target = format!("={session}");
    let result = tmux(&[
        "list-clients",
        "-t",
        &target,
        "-F",
        "#{client_flags}\t#{pane_id}",
    ])?;
    if result.returncode != 0 {
        return Ok(Value::Null);
    }
    let mut seen = std::collections::HashSet::new();
    for row in splitlines(&result.stdout) {
        if let Some((flags, pane)) = row.split_once('\t')
            && flags.split(',').any(|f| f == "active-pane")
            && pane_id(pane)
        {
            seen.insert(pane);
        }
    }
    Ok(if seen.len() == 1 {
        seen.into_iter().next().map_or(Value::Null, |p| json!(p))
    } else {
        Value::Null
    })
}
pub fn execute(
    mut tmux: impl FnMut(&[&str]) -> Result<TmuxResult>,
    mut identify: impl FnMut(&str, &str) -> Result<Value>,
    mut save_snapshot: impl FnMut(&str, &str) -> Result<Value>,
    data: &Value,
    home: &str,
) -> Result<Value> {
    let data = data
        .as_object()
        .ok_or_else(|| error("Solicitud inválida"))?;
    let session = data
        .get("session")
        .and_then(Value::as_str)
        .filter(|s| {
            !s.is_empty()
                && s.len() <= 120
                && s.bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
        })
        .ok_or_else(|| error("Sesión inválida"))?;
    let action = match data.get("action") {
        None => "list",
        Some(value) => value
            .as_str()
            .ok_or_else(|| error("Acción de panel inválida"))?,
    };
    if !["list", "select", "close", "split", "resize", "zoom", "unzoom"].contains(&action) {
        return Err(error("Acción de panel inválida"));
    }
    let axis = if action == "resize" {
        let axis = match data.get("axis").and_then(Value::as_str) {
            Some("x") => "-x",
            Some("y") => "-y",
            _ => return Err(error("Tamaño de panel inválido")),
        };
        let size = data
            .get("size")
            .and_then(Value::as_u64)
            .filter(|n| (2..=1000).contains(n))
            .ok_or_else(|| error("Tamaño de panel inválido"))?;
        Some((axis, size.to_string()))
    } else {
        None
    };
    let split_flag = if action == "split" {
        Some(match data.get("direction").and_then(Value::as_str) {
            Some("right") => "-h",
            Some("down") => "-v",
            _ => return Err(error("Dirección de split inválida")),
        })
    } else {
        None
    };
    let _guard = SerialGuard::acquire();
    let panes = inventory(&mut tmux, &mut identify, session, home)?;
    if action == "list" {
        return Ok(
            json!({"ok":true,"panes":public(&panes),"remoteFocus":remote_focus(&mut tmux,session)?}),
        );
    }
    if action == "unzoom" || action == "zoom" {
        let want_zoom = action == "zoom";
        let target_pane = data
            .get("pane")
            .and_then(Value::as_str)
            .and_then(|wanted| panes.iter().find(|p| p.public["id"].as_str() == Some(wanted)))
            .or_else(|| panes.iter().find(|p| p.public["active"] == json!(true)))
            .or_else(|| panes.first());
        let zoomed = if let Some(tp) = target_pane
            && let Some(tid) = tp.public["id"].as_str()
        {
            if want_zoom && tp.public["active"] != json!(true) {
                let _ = tmux(&["select-pane", "-t", tid])?;
            }
            set_window_zoom(&mut tmux, tid, panes.len(), want_zoom)?
        } else {
            false
        };
        let after = inventory(&mut tmux, &mut identify, session, home)?;
        return Ok(json!({"ok":true,"zoomed":zoomed,"panes":public(&after)}));
    }
    let pane = panes
        .iter()
        .find(|p| data.get("pane") == Some(&p.public["id"]));
    if let Some((axis, size)) = axis {
        let pane = pane.ok_or_else(|| error("Ese panel ya no existe"))?;
        let id = pane.public["id"]
            .as_str()
            .ok_or_else(|| error("No se pudo leer la lista de paneles"))?;
        if tmux(&["resize-pane", "-t", id, axis, &size])?.returncode != 0 {
            return Err(error("tmux no pudo cambiar el tamaño del panel"));
        }
        return Ok(
            json!({"ok":true,"panes":public(&inventory(&mut tmux,&mut identify,session,home)?)}),
        );
    }
    let pane = pane
        .filter(|p| data.get("identity") == Some(&p.public["identity"]))
        .ok_or_else(|| error("El panel cambió. Abre Paneles y vuelve a elegirlo"))?;
    if action == "close" && panes.len() <= 1 {
        return Err(error("El último panel permanece abierto"));
    }
    let id = pane.public["id"]
        .as_str()
        .ok_or_else(|| error("No se pudo leer la lista de paneles"))?;
    let snapshot = if action == "close" {
        let saved = save_snapshot(session, id)?;
        let fresh = inventory(&mut tmux, &mut identify, session, home)?;
        if fresh.len() <= 1
            || !fresh.iter().any(|p| {
                p.public["id"] == pane.public["id"]
                    && p.public["identity"] == pane.public["identity"]
            })
        {
            return Err(error(
                "El panel cambió mientras se guardaba. No se ha cerrado",
            ));
        }
        Some(saved)
    } else {
        None
    };
    if action == "select" && data.get("scope") == Some(&json!("client")) {
        let index = pane.public["index"]
            .as_u64()
            .filter(|i| *i < FOCUS_KEY_COUNT as u64)
            .ok_or_else(|| error("Este panel no admite foco por dispositivo"))?;
        ensure_focus_keys(&mut tmux)?;
        return Ok(
            json!({"ok":true,"panes":public(&panes),"clientKeys":focus_key(index as usize)}),
        );
    }
    let mut checks = Vec::new();
    for key in ["pid", "session_id", "pane_id", "pane_pid"] {
        let value = machine_string(&pane.raw[key])
            .filter(|s| machine_number(s))
            .ok_or_else(|| error("No se pudo verificar la identidad del panel"))?;
        checks.push(format!("#{{==:#{{{key}}},{value}}}"));
    }
    if action == "close" {
        checks.push("#{>:#{window_panes},1}".into());
    }
    let mut condition = checks
        .pop()
        .ok_or_else(|| error("No se pudo verificar la identidad del panel"))?;
    for check in checks {
        condition = format!("#{{&&:{check},{condition}}}");
    }
    let command = if let Some(flag) = split_flag {
        format!("split-window {flag} -t {id} -c \"#{{pane_current_path}}\"")
    } else {
        format!(
            "{} -t {id}",
            if action == "close" {
                "kill-pane"
            } else {
                "select-pane"
            }
        )
    };
    // Foto de lo que cuelga del pane ANTES de cerrarlo: `kill-pane` solo
    // manda SIGHUP y lo que lo ignore (o haya hecho `setsid`) quedaría
    // huérfano.
    let doomed = if action == "close" {
        machine_string(&pane.raw["pane_pid"])
            .and_then(|pid| pid.parse::<i64>().ok())
            .filter(|pid| *pid > 1)
            .map(|pid| {
                crate::proc_tree::ProcTable::read(std::path::Path::new("/proc")).subtree(pid)
            })
            .unwrap_or_default()
    } else {
        Vec::new()
    };
    let result = tmux(&[
        "if-shell",
        "-F",
        "-t",
        id,
        &condition,
        &command,
        "display-message -p COMANDOS_PANE_CHANGED",
    ])?;
    if result.returncode != 0 || result.stdout.contains("COMANDOS_PANE_CHANGED") {
        return Err(error("El panel cambió. La acción no se ha aplicado"));
    }
    crate::proc_tree::reap_after_close(std::path::Path::new("/proc"), doomed);
    let zoomed_opt = if action == "select"
        && let Some(want_zoom) = data.get("zoom").and_then(Value::as_bool)
    {
        Some(set_window_zoom(&mut tmux, id, panes.len(), want_zoom)?)
    } else {
        None
    };
    let after = inventory(&mut tmux, &mut identify, session, home)?;
    let mut response = json!({"ok":true,"panes":public(&after)});
    if let Some(zoomed) = zoomed_opt {
        response["zoomed"] = json!(zoomed);
    }
    if action == "split" {
        response["opened"] = after
            .iter()
            .find(|p| {
                !panes
                    .iter()
                    .any(|before| before.public["id"] == p.public["id"])
            })
            .map_or(Value::Null, |p| p.public["id"].clone());
    }
    if let Some(snapshot) = snapshot {
        response["closed"] = json!(id);
        response["snapshot"] = snapshot;
    }
    Ok(response)
}

fn set_window_zoom<F>(
    tmux: &mut F,
    target: &str,
    pane_count: usize,
    want_zoom: bool,
) -> Result<bool>
where
    F: FnMut(&[&str]) -> Result<TmuxResult>,
{
    if pane_count <= 1 {
        return Ok(false);
    }
    let state = tmux(&["display-message", "-p", "-t", target, "#{window_zoomed_flag}"])?;
    let currently_zoomed = state.returncode == 0 && state.stdout.trim() == "1";
    if currently_zoomed != want_zoom {
        let res = tmux(&["resize-pane", "-Z", "-t", target])?;
        if res.returncode != 0 {
            return Err(error("tmux no pudo cambiar el zoom del panel"));
        }
    }
    Ok(want_zoom)
}

#[cfg(test)]
mod zoom_tests {
    use super::set_window_zoom;
    use crate::pane_typing::TmuxResult;
    use std::cell::{Cell, RefCell};

    #[test]
    fn zoom_and_unzoom_are_idempotent() {
        let calls: RefCell<Vec<Vec<String>>> = RefCell::new(Vec::new());
        let zoomed = Cell::new(false);
        let mut run = |args: &[&str]| -> super::Result<TmuxResult> {
            calls
                .borrow_mut()
                .push(args.iter().map(|s| (*s).to_owned()).collect());
            if args.first() == Some(&"display-message") {
                return Ok(TmuxResult {
                    returncode: 0,
                    stdout: if zoomed.get() { "1\n".into() } else { "0\n".into() },
                    stderr: String::new(),
                });
            }
            if args.first() == Some(&"resize-pane") && args.contains(&"-Z") {
                zoomed.set(!zoomed.get());
            }
            Ok(TmuxResult::default())
        };

        // 1-pane window: no-op
        assert!(!set_window_zoom(&mut run, "%1", 1, true).unwrap());
        assert!(calls.borrow().is_empty());

        // 2-pane window: zoom twice -> only 1 resize-pane -Z call!
        assert!(set_window_zoom(&mut run, "%1", 2, true).unwrap());
        assert!(set_window_zoom(&mut run, "%1", 2, true).unwrap());
        assert_eq!(
            calls
                .borrow()
                .iter()
                .filter(|c| c.first().map(String::as_str) == Some("resize-pane"))
                .count(),
            1
        );
        assert!(zoomed.get());

        // Unzoom twice -> only 1 more resize-pane -Z call!
        assert!(!set_window_zoom(&mut run, "%1", 2, false).unwrap());
        assert!(!set_window_zoom(&mut run, "%1", 2, false).unwrap());
        assert_eq!(
            calls
                .borrow()
                .iter()
                .filter(|c| c.first().map(String::as_str) == Some("resize-pane"))
                .count(),
            2
        );
        assert!(!zoomed.get());
    }
}
