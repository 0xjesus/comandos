//! Foto del árbol de procesos de un pane y limpieza verificada.
//!
//! Un cierre de agente (`pane_exit`) solo señala el pid anotado. Lo que ese
//! agente lanzó (hubs MCP, agentes anidados, servidores de desarrollo) queda
//! huérfano en cuanto el padre muere: se reasigna a `systemd --user` y ya no
//! se puede encontrar por parentesco. Por eso la foto se toma **antes** de
//! cerrar y la limpieza se hace después, sobre esa lista.
//!
//! Reglas (las mismas de `pane_exit`): solo pids exactos y positivos, solo si
//! su inicio (`/proc/<pid>/stat`, campo 22) sigue siendo el de la foto, nunca
//! grupos de procesos ni patrones, nunca el propio proceso ni el pid 1.
//!
//! Solo Linux: sin `/proc` la tabla sale vacía y nada se señala.
//!
//! Design references (see `docs/REFERENCES.md` §5):
//! - PID-reuse protection via field 22 (`starttime`): Linux `proc_pid_stat(5)`
//!   and the race-free process-identity principle of `pidfd_open(2)`.
use nix::{errno::Errno, sys::signal, unistd::Pid};
use std::{
    collections::{HashMap, HashSet},
    fs,
    path::Path,
    time::{Duration, Instant},
};

/// Una fila de `/proc/<pid>/stat`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ProcRef {
    pub pid: i64,
    pub ppid: i64,
    /// Grupo de procesos.
    pub pgid: i64,
    /// Sesión (`setsid`).
    pub sid: i64,
    /// Grupo en primer plano de su tty (`-1` sin tty).
    pub tpgid: i64,
    /// `R`, `S`, `Z`…
    pub state: char,
    /// Inicio (campo 22): junto con el pid identifica al proceso.
    pub start: String,
    pub comm: String,
    /// Distancia a la raíz de la consulta (`0` = la raíz).
    pub depth: usize,
}

impl ProcRef {
    /// En el grupo de primer plano de su terminal.
    pub fn foreground(&self) -> bool {
        self.pgid > 0 && self.pgid == self.tpgid
    }

    pub fn zombie(&self) -> bool {
        self.state == 'Z'
    }
}

/// Qué es un proceso para la limpieza de un handoff.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Class {
    /// Un CLI de agente (alias del registro de motores).
    Agent,
    /// Infraestructura del agente: hubs y servidores MCP.
    Infra,
    /// Lo demás: tareas del usuario (servidores de desarrollo, compilaciones).
    Other,
}

/// Todos los procesos, leídos en un solo recorrido de `/proc`.
#[derive(Debug, Default)]
pub struct ProcTable {
    by_pid: HashMap<i64, ProcRef>,
    children: HashMap<i64, Vec<i64>>,
}

fn parse_stat(pid: i64, raw: &[u8]) -> Option<ProcRef> {
    let open = raw.iter().position(|b| *b == b'(')?;
    let close = raw.iter().rposition(|b| *b == b')')?;
    if close <= open {
        return None;
    }
    let comm = String::from_utf8_lossy(raw.get(open + 1..close)?).into_owned();
    let rest = std::str::from_utf8(raw.get(close + 1..)?).ok()?;
    let fields: Vec<&str> = rest.split_ascii_whitespace().collect();
    let num = |i: usize| fields.get(i).and_then(|t| t.parse::<i64>().ok());
    Some(ProcRef {
        pid,
        state: fields.first()?.chars().next()?,
        ppid: num(1)?,
        pgid: num(2)?,
        sid: num(3)?,
        tpgid: num(5)?,
        start: (*fields.get(19)?).to_owned(),
        comm,
        depth: 0,
    })
}

#[cfg(target_os = "macos")]
fn parse_macos_proc_row(line: &str) -> Option<ProcRef> {
    let mut words = line.split_whitespace();
    let pid: i64 = words.next()?.parse().ok()?;
    let ppid: i64 = words.next()?.parse().ok()?;
    let pgid: i64 = words.next()?.parse().ok()?;
    let tpgid: i64 = words.next()?.parse().ok()?;
    let state = words.next()?.chars().next()?;
    let weekday = words.next()?;
    if !["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"].contains(&weekday) {
        return None;
    }
    let month_str = words.next()?;
    let month = [
        "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
    ]
    .iter()
    .position(|m| *m == month_str)?;
    let day: u32 = words.next()?.parse().ok()?;
    let clock: Vec<_> = words.next()?.split(':').collect();
    let [h, m, s] = clock.as_slice() else {
        return None;
    };
    let year: i32 = words.next()?.parse().ok()?;
    let time = chrono::NaiveDate::from_ymd_opt(year, u32::try_from(month).ok()? + 1, day)?
        .and_hms_opt(h.parse().ok()?, m.parse().ok()?, s.parse().ok()?)?;
    let start = u64::try_from(time.and_utc().timestamp()).ok()?.to_string();
    let comm_raw = words.collect::<Vec<_>>().join(" ");
    let comm = Path::new(comm_raw.trim())
        .file_name()
        .and_then(|f| f.to_str())
        .unwrap_or(comm_raw.trim())
        .to_owned();
    if pid <= 0 || comm.is_empty() {
        return None;
    }
    Some(ProcRef {
        pid,
        state,
        ppid,
        pgid,
        sid: pgid,
        tpgid,
        start,
        comm,
        depth: 0,
    })
}

/// Lee una sola fila (para revalidar antes de señalar).
pub fn read_proc(proc_root: &Path, pid: i64) -> Option<ProcRef> {
    if pid <= 0 {
        return None;
    }
    #[cfg(target_os = "macos")]
    if proc_root == Path::new("/proc") {
        let out = std::process::Command::new("/bin/ps")
            .args(["-p", &pid.to_string(), "-o", "pid=,ppid=,pgid=,tpgid=,state=,lstart=,comm="])
            .output()
            .ok()?;
        if !out.status.success() {
            return None;
        }
        return String::from_utf8_lossy(&out.stdout)
            .lines()
            .find_map(parse_macos_proc_row);
    }
    let raw = fs::read(proc_root.join(pid.to_string()).join("stat")).ok()?;
    parse_stat(pid, &raw)
}

/// Segundos Unix en que arrancó un proceso con ese `start` (ticks desde el
/// arranque del sistema en Linux; epoch directo en macOS). `None` si no se puede leer `btime`.
pub fn start_epoch_secs(proc_root: &Path, start: &str) -> Option<u64> {
    #[cfg(target_os = "macos")]
    if proc_root == Path::new("/proc") {
        return start.parse::<u64>().ok();
    }
    let ticks: u64 = start.parse().ok()?;
    let stat = fs::read_to_string(proc_root.join("stat")).ok()?;
    let btime: u64 = stat
        .lines()
        .find_map(|line| line.strip_prefix("btime "))?
        .trim()
        .parse()
        .ok()?;
    let hz = nix::unistd::sysconf(nix::unistd::SysconfVar::CLK_TCK)
        .ok()
        .flatten()
        .and_then(|v| u64::try_from(v).ok())
        .filter(|v| *v > 0)
        .unwrap_or(100);
    Some(btime + ticks / hz)
}

impl ProcTable {
    /// Un recorrido de `/proc` (o `ps` en macOS). Los procesos que desaparecen a
    /// media lectura se saltan.
    pub fn read(proc_root: &Path) -> Self {
        let mut table = ProcTable::default();
        #[cfg(target_os = "macos")]
        if proc_root == Path::new("/proc") {
            if let Ok(out) = std::process::Command::new("/bin/ps")
                .args(["-axo", "pid=,ppid=,pgid=,tpgid=,state=,lstart=,comm="])
                .output()
                && out.status.success()
            {
                for line in String::from_utf8_lossy(&out.stdout).lines() {
                    if let Some(proc_ref) = parse_macos_proc_row(line) {
                        let pid = proc_ref.pid;
                        table.children.entry(proc_ref.ppid).or_default().push(pid);
                        table.by_pid.insert(pid, proc_ref);
                    }
                }
                for kids in table.children.values_mut() {
                    kids.sort_unstable();
                }
            }
            return table;
        }
        let Ok(entries) = fs::read_dir(proc_root) else {
            return table;
        };
        for entry in entries.flatten() {
            let name = entry.file_name();
            let Some(name) = name.to_str() else {
                continue;
            };
            if name.is_empty() || !name.bytes().all(|b| b.is_ascii_digit()) {
                continue;
            }
            let Ok(pid) = name.parse::<i64>() else {
                continue;
            };
            let Ok(raw) = fs::read(entry.path().join("stat")) else {
                continue;
            };
            if let Some(proc_ref) = parse_stat(pid, &raw) {
                table.children.entry(proc_ref.ppid).or_default().push(pid);
                table.by_pid.insert(pid, proc_ref);
            }
        }
        for kids in table.children.values_mut() {
            kids.sort_unstable();
        }
        table
    }

    pub fn is_empty(&self) -> bool {
        self.by_pid.is_empty()
    }

    pub fn get(&self, pid: i64) -> Option<&ProcRef> {
        self.by_pid.get(&pid)
    }

    /// La raíz (profundidad 0) y todos sus descendientes, por anchura: los
    /// más cercanos a la raíz primero. Vacío si la raíz no existe.
    pub fn subtree(&self, root: i64) -> Vec<ProcRef> {
        let mut out = Vec::new();
        let Some(first) = self.by_pid.get(&root) else {
            return out;
        };
        let mut seen: HashSet<i64> = HashSet::from([root]);
        let mut queue: std::collections::VecDeque<(i64, usize)> =
            std::collections::VecDeque::from([(root, 0)]);
        out.push(first.clone());
        while let Some((pid, depth)) = queue.pop_front() {
            for child in self.children.get(&pid).map(Vec::as_slice).unwrap_or(&[]) {
                if !seen.insert(*child) {
                    continue;
                }
                if let Some(proc_ref) = self.by_pid.get(child) {
                    let mut proc_ref = proc_ref.clone();
                    proc_ref.depth = depth + 1;
                    out.push(proc_ref);
                    queue.push_back((*child, depth + 1));
                }
            }
        }
        out
    }

    /// `true` si `pid` es `root` o desciende de él.
    pub fn descends_from(&self, pid: i64, root: i64) -> bool {
        let mut cur = pid;
        for _ in 0..64 {
            if cur == root {
                return true;
            }
            let Some(proc_ref) = self.by_pid.get(&cur) else {
                return false;
            };
            if proc_ref.ppid <= 1 || proc_ref.ppid == cur {
                return false;
            }
            cur = proc_ref.ppid;
        }
        false
    }
}

fn basename(arg: &str) -> &str {
    arg.rsplit('/').next().unwrap_or(arg)
}

/// El agente de un `cmdline` con la regla de `agent_procs`: el primer alias
/// entre los tres primeros argumentos (por su nombre de archivo).
pub fn agent_of(cmdline: &[String], aliases: &HashMap<String, String>) -> Option<String> {
    cmdline
        .iter()
        .take(3)
        .find_map(|arg| aliases.get(basename(arg)))
        .filter(|agent| !agent.is_empty())
        .cloned()
}

const COMMAND_SHELLS: [&str; 9] = [
    "sh", "bash", "zsh", "dash", "fish", "ksh", "tcsh", "csh", "nu",
];

/// Nombre de un ejecutable o paquete de infraestructura (hub o servidor MCP).
fn infra_name(name: &str) -> bool {
    let lower = name.to_ascii_lowercase();
    // `paquete@1.2.3` (npx/uvx) y `script.py` / `script.js`.
    let lower = match lower.split_once('@') {
        Some((head, _)) if !head.is_empty() => head,
        _ => lower.as_str(),
    };
    let stem = [".js", ".mjs", ".cjs", ".py", ".ts", ".sh"]
        .iter()
        .find_map(|ext| lower.strip_suffix(ext))
        .unwrap_or(lower);
    stem == "cc-extensions"
        || stem == "comandos-extensions"
        || stem.starts_with("mcp-server-")
        || stem.starts_with("mcp_server_")
        || stem.ends_with("-mcp")
        || stem.ends_with("-mcp-server")
}

/// Un argumento que nombra un ejecutable, un script o un paquete de
/// infraestructura. El texto de un `-c` (con espacios) nunca es un nombre.
fn infra_arg(arg: &str) -> bool {
    if arg.is_empty() || arg.chars().any(char::is_whitespace) {
        return false;
    }
    let parts: Vec<&str> = arg.split('/').filter(|p| !p.is_empty()).collect();
    if parts.contains(&"@modelcontextprotocol") {
        return true;
    }
    if parts.last().is_some_and(|name| infra_name(name)) {
        return true;
    }
    // El paquete instalado: `…/node_modules/<paquete>/…`,
    // `…/node_modules/@ámbito/<paquete>/…`, `…/site-packages/<paquete>/…`.
    parts.windows(2).enumerate().any(|(i, w)| {
        if !matches!(w[0], "node_modules" | "site-packages") {
            return false;
        }
        if w[1].starts_with('@') {
            return parts.get(i + 2).is_some_and(|name| infra_name(name));
        }
        infra_name(w[1])
    })
}

/// Hubs y servidores MCP reconocibles por su ejecutable o su paquete:
/// `argv[0]` y los dos primeros argumentos que no son opciones (`uvx
/// mcp-server-x`, `npx -y @modelcontextprotocol/server-git`, `uv run
/// mcp-server-x`, `node …/node_modules/mcp-server-x/index.js`). Nunca el
/// texto de un `sh -c '…'`: `zsh -c 'cd mcp-server-x && pnpm dev'` es una
/// tarea del usuario, no infraestructura.
fn infra_cmdline(cmdline: &[String]) -> bool {
    let Some(first) = cmdline.first() else {
        return false;
    };
    if infra_arg(first) {
        return true;
    }
    let shell = COMMAND_SHELLS.contains(&basename(first).trim_start_matches('-'));
    let runs_text = shell
        && cmdline.iter().skip(1).take(4).any(|arg| {
            arg.starts_with('-') && !arg.starts_with("--") && arg.ends_with('c')
        });
    if runs_text {
        return false;
    }
    cmdline
        .iter()
        .skip(1)
        .take(6)
        .filter(|arg| !arg.starts_with('-'))
        .take(2)
        .any(|arg| infra_arg(arg))
}

/// Una fila de la foto con su clase y su línea de comando.
#[derive(Debug, Clone)]
pub struct Member {
    pub proc_ref: ProcRef,
    pub class: Class,
    /// Agente reconocido (solo `Class::Agent`).
    pub agent: String,
    /// Línea de comando corta para mostrar («pnpm dev»).
    pub label: String,
}

/// Nombre de opción o variable que guarda un secreto (`--token`,
/// `--api-key`, `GITHUB_TOKEN`, `--client-secret`…).
fn secret_name(name: &str) -> bool {
    let lower = name.trim_start_matches('-').to_ascii_lowercase().replace('_', "-");
    ["token", "key", "secret", "password", "passwd", "apikey", "credentials"]
        .iter()
        .any(|word| lower == *word || lower.ends_with(&format!("-{word}")))
}

/// `esquema://usuario:clave@host` → `esquema://***@host`.
fn redact_url_credentials(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    let mut rest = text;
    while let Some(at) = rest.find("://") {
        let (head, tail) = rest.split_at(at + 3);
        out.push_str(head);
        let authority_end = tail
            .find(|c: char| c == '/' || c == '?' || c == '#' || c.is_whitespace())
            .unwrap_or(tail.len());
        let authority = &tail[..authority_end];
        match authority.rfind('@') {
            // Todo el `usuario[:clave]`: un token suele ir como usuario.
            Some(split) => {
                out.push_str("***");
                out.push_str(&authority[split..]);
            }
            None => out.push_str(authority),
        }
        rest = &tail[authority_end..];
    }
    out.push_str(rest);
    out
}

/// La línea de comando sin secretos: valores tras `--token=…`, `--token …`,
/// `NOMBRE_TOKEN=…` y credenciales en URL. Lo que sale de aquí viaja en JSON
/// a los clientes (`survivors`).
pub fn redact_cmdline(cmdline: &[String]) -> Vec<String> {
    let mut out = Vec::with_capacity(cmdline.len());
    let mut hide_next = false;
    for arg in cmdline {
        if hide_next {
            hide_next = false;
            if !arg.starts_with('-') {
                out.push("***".to_owned());
                continue;
            }
        }
        if let Some((name, value)) = arg.split_once('=')
            && !value.is_empty()
            && secret_name(name)
        {
            out.push(format!("{name}=***"));
            continue;
        }
        if arg.starts_with('-') && !arg.contains('=') && secret_name(arg) {
            hide_next = true;
        }
        out.push(redact_url_credentials(arg));
    }
    out
}

fn label(cmdline: &[String], comm: &str) -> String {
    if cmdline.is_empty() {
        return comm.to_owned();
    }
    let head: Vec<String> = cmdline.iter().take(5).cloned().collect();
    let safe = redact_cmdline(&head);
    let mut out = String::new();
    for (i, arg) in safe.iter().take(4).enumerate() {
        let piece = if i == 0 { basename(arg) } else { arg.as_str() };
        if !out.is_empty() {
            out.push(' ');
        }
        out.push_str(piece);
        if out.chars().count() > 60 {
            break;
        }
    }
    out.chars().take(60).collect()
}

/// Foto del árbol de `root` (la raíz incluida, profundidad 0) con la clase de
/// cada proceso. Un hijo de infraestructura es infraestructura (los
/// lanzadores `npx`/`uvx`/`node` de un hub).
pub fn snapshot(
    proc_root: &Path,
    table: &ProcTable,
    root: i64,
    aliases: &HashMap<String, String>,
) -> Vec<Member> {
    let tree = table.subtree(root);
    let mut class_of: HashMap<i64, Class> = HashMap::new();
    let mut out = Vec::with_capacity(tree.len());
    for proc_ref in tree {
        let cmdline = crate::agent_procs::proc_cmdline(proc_root, proc_ref.pid);
        let agent = agent_of(&cmdline, aliases).unwrap_or_default();
        let parent_infra = class_of.get(&proc_ref.ppid) == Some(&Class::Infra);
        let class = if parent_infra || infra_cmdline(&cmdline) {
            Class::Infra
        } else if !agent.is_empty() {
            Class::Agent
        } else {
            Class::Other
        };
        class_of.insert(proc_ref.pid, class);
        out.push(Member {
            label: label(&cmdline, &proc_ref.comm),
            agent: if class == Class::Agent { agent } else { String::new() },
            class,
            proc_ref,
        });
    }
    out
}

/// Sigue vivo el mismo proceso de la foto (mismo inicio y no zombie).
pub fn alive(proc_root: &Path, target: &ProcRef) -> bool {
    match read_proc(proc_root, target.pid) {
        Some(now) => now.start == target.start && !now.zombie(),
        None => false,
    }
}

fn send(proc_root: &Path, target: &ProcRef, sig: signal::Signal) {
    // Nunca el pid 1, pids no positivos ni este mismo proceso.
    if target.pid <= 1 || target.pid == i64::from(std::process::id()) {
        return;
    }
    // Revalidar justo antes de señalar: un pid reciclado tiene otro inicio.
    if !alive(proc_root, target) {
        return;
    }
    let Ok(raw) = i32::try_from(target.pid) else {
        return;
    };
    match signal::kill(Pid::from_raw(raw), sig) {
        Ok(()) | Err(Errno::ESRCH) => {}
        Err(_) => {}
    }
}

fn wait_gone(proc_root: &Path, targets: &[ProcRef], limit: Duration) -> Vec<ProcRef> {
    let deadline = Instant::now() + limit;
    loop {
        let left: Vec<ProcRef> = targets
            .iter()
            .filter(|t| alive(proc_root, t))
            .cloned()
            .collect();
        if left.is_empty() || Instant::now() >= deadline {
            return left;
        }
        std::thread::sleep(Duration::from_millis(50));
    }
}

/// `SIGTERM` → espera `grace` → `SIGKILL` → verificación (≤1 s). Devuelve los
/// que siguen vivos. Los más cercanos a la raíz reciben `SIGTERM` primero
/// para que cierren a sus hijos ordenadamente.
pub fn reap(proc_root: &Path, targets: &[ProcRef], grace: Duration) -> Vec<ProcRef> {
    let mut ordered: Vec<ProcRef> = targets
        .iter()
        .filter(|t| alive(proc_root, t))
        .cloned()
        .collect();
    if ordered.is_empty() {
        return ordered;
    }
    ordered.sort_by_key(|t| t.depth);
    for target in &ordered {
        send(proc_root, target, signal::Signal::SIGTERM);
    }
    let left = wait_gone(proc_root, &ordered, grace);
    if left.is_empty() {
        return left;
    }
    for target in &left {
        send(proc_root, target, signal::Signal::SIGKILL);
    }
    wait_gone(proc_root, &left, Duration::from_secs(1))
}

/// Tras un `kill-pane` / `kill-session`: en un hilo aparte (la respuesta no
/// espera) da 600 ms al `SIGHUP` de tmux y termina lo que siga vivo de la
/// foto. Un hilo por cierre, de vida ≤ ~4 s.
pub fn reap_after_close(proc_root: &Path, tree: Vec<ProcRef>) {
    if tree.is_empty() {
        return;
    }
    let proc_root = proc_root.to_path_buf();
    let _ = std::thread::Builder::new()
        .name("comandos-reap".into())
        .spawn(move || {
            let left = wait_gone(&proc_root, &tree, Duration::from_millis(600));
            if !left.is_empty() {
                reap(&proc_root, &left, Duration::from_secs(2));
            }
        });
}

/// Qué limpiar tras cerrar el agente `agent_pid`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Policy {
    /// Handoff con relanzado: agentes anidados, infraestructura y sus
    /// descendientes. Las tareas del usuario se conservan.
    AgentAndInfra,
    /// Forzar cierre, terminar o cerrar el pane: todo lo que colgaba del
    /// agente.
    Everything,
}

/// Parte la foto en (limpiar, conservar). Nunca incluye la raíz de la foto
/// (el shell del pane) ni al agente principal, que ya cerró `pane_exit`.
/// Solo entra lo que desciende de `agent_pid`.
pub fn plan(
    members: &[Member],
    agent_pid: i64,
    policy: Policy,
) -> (Vec<ProcRef>, Vec<Member>) {
    let mut under_agent: HashSet<i64> = HashSet::from([agent_pid]);
    let mut doomed: HashSet<i64> = HashSet::new();
    let mut reap_list = Vec::new();
    let mut keep = Vec::new();
    // `members` viene por anchura: el padre siempre antes que el hijo.
    for member in members {
        let proc_ref = &member.proc_ref;
        if proc_ref.pid == agent_pid || !under_agent.contains(&proc_ref.ppid) {
            continue;
        }
        under_agent.insert(proc_ref.pid);
        let inherited = doomed.contains(&proc_ref.ppid);
        let hit = match policy {
            Policy::Everything => true,
            Policy::AgentAndInfra => {
                inherited || matches!(member.class, Class::Agent | Class::Infra)
            }
        };
        if hit {
            doomed.insert(proc_ref.pid);
            reap_list.push(proc_ref.clone());
        } else {
            keep.push(member.clone());
        }
    }
    (reap_list, keep)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::process::{Child, Command, Stdio};

    struct Kid(Child);
    impl Drop for Kid {
        fn drop(&mut self) {
            let _ = self.0.kill();
            let _ = self.0.wait();
        }
    }

    fn sh(script: &str) -> Kid {
        Kid(Command::new("sh")
            .args(["-c", script])
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .expect("sh"))
    }

    fn proc_root() -> &'static Path {
        Path::new("/proc")
    }

    fn wait_for<F: Fn() -> bool>(check: F) -> bool {
        for _ in 0..100 {
            if check() {
                return true;
            }
            std::thread::sleep(Duration::from_millis(20));
        }
        false
    }

    #[test]
    fn parse_stat_handles_spaces_and_parens_in_comm() {
        let raw = b"4242 (my (odd) name) S 1 4242 4242 34816 4242 4194304 0 0 0 0 0 0 0 0 20 0 1 0 987654 0 0";
        let parsed = parse_stat(4242, raw).expect("stat");
        assert_eq!(parsed.comm, "my (odd) name");
        assert_eq!(parsed.ppid, 1);
        assert_eq!(parsed.pgid, 4242);
        assert_eq!(parsed.tpgid, 4242);
        assert_eq!(parsed.start, "987654");
        assert!(parsed.foreground());
        assert!(parse_stat(1, b"garbage").is_none());
    }

    #[test]
    fn snapshot_finds_all_descendants_in_one_pass() {
        let kid = sh("sh -c 'sleep 30 & sleep 30 & wait' & wait");
        let root = i64::from(kid.0.id());
        assert!(wait_for(|| ProcTable::read(proc_root()).subtree(root).len() >= 4));
        let table = ProcTable::read(proc_root());
        let tree = table.subtree(root);
        assert_eq!(tree[0].pid, root);
        assert_eq!(tree[0].depth, 0);
        assert!(tree.iter().filter(|p| p.comm == "sleep").count() >= 2);
        assert!(tree.iter().all(|p| table.descends_from(p.pid, root)));
        assert!(tree.windows(2).all(|w| w[0].depth <= w[1].depth));
        assert!(!table.descends_from(1, root));
    }

    #[test]
    fn reap_terminates_then_kills_term_ignorer() {
        // El hijo ignora SIGTERM: solo SIGKILL lo saca.
        let kid = sh("trap '' TERM; sleep 30 & wait; sleep 30");
        let root = i64::from(kid.0.id());
        assert!(wait_for(|| ProcTable::read(proc_root()).subtree(root).len() >= 2));
        // Dar tiempo a que el `trap` quede instalado.
        std::thread::sleep(Duration::from_millis(150));
        let target = read_proc(proc_root(), root).expect("root");
        let started = Instant::now();
        let left = reap(proc_root(), &[target.clone()], Duration::from_millis(300));
        // Sigue como zombie hasta que su padre (esta prueba) lo coseche: un
        // zombie cuenta como cerrado.
        assert!(left.is_empty(), "left={left:?}");
        assert!(started.elapsed() >= Duration::from_millis(250));
        assert!(!alive(proc_root(), &target));
    }

    #[test]
    fn reap_reaches_setsid_grandchild() {
        let kid = sh("setsid sleep 30 & wait");
        let root = i64::from(kid.0.id());
        assert!(wait_for(|| {
            ProcTable::read(proc_root())
                .subtree(root)
                .iter()
                .any(|p| p.comm == "sleep" && p.sid == p.pid)
        }));
        let table = ProcTable::read(proc_root());
        let tree = table.subtree(root);
        let grandchild = tree
            .iter()
            .find(|p| p.comm == "sleep")
            .expect("sleep")
            .clone();
        assert_ne!(grandchild.sid, tree[0].sid, "setsid must detach the session");
        let left = reap(proc_root(), &[grandchild.clone()], Duration::from_millis(500));
        assert!(left.is_empty());
        assert!(wait_for(|| !alive(proc_root(), &grandchild)));
    }

    #[test]
    fn reap_never_signals_recycled_pid() {
        let kid = sh("sleep 30");
        let pid = i64::from(kid.0.id());
        let mut stale = read_proc(proc_root(), pid).expect("kid");
        // Mismo pid, otro inicio: como si el pid se hubiera reciclado.
        stale.start = "1".to_owned();
        let left = reap(proc_root(), &[stale], Duration::from_millis(100));
        assert!(left.is_empty(), "a foreign pid is never reported as ours");
        let live = read_proc(proc_root(), pid).expect("still there");
        assert!(!live.zombie(), "the foreign process must not be signalled");
        // Y nunca pids no positivos ni el 1.
        let bogus = ProcRef {
            pid: 1,
            ppid: 0,
            pgid: 1,
            sid: 1,
            tpgid: -1,
            state: 'S',
            start: read_proc(proc_root(), 1).map(|p| p.start).unwrap_or_default(),
            comm: "init".into(),
            depth: 0,
        };
        send(proc_root(), &bogus, signal::Signal::SIGTERM);
        assert!(read_proc(proc_root(), 1).is_some());
    }

    fn member(pid: i64, ppid: i64, depth: usize, class: Class) -> Member {
        Member {
            proc_ref: ProcRef {
                pid,
                ppid,
                pgid: pid,
                sid: pid,
                tpgid: -1,
                state: 'S',
                start: pid.to_string(),
                comm: "x".into(),
                depth,
            },
            class,
            agent: String::new(),
            label: format!("p{pid}"),
        }
    }

    #[test]
    fn handoff_policy_keeps_other_class() {
        // shell(10) → agente(20) → { hub(30) → npx(31), bash(40) → pnpm(41), claude -p(50) → node(51) }
        // y un hermano del agente bajo el shell (60) que no se toca.
        let members = vec![
            member(10, 1, 0, Class::Other),
            member(20, 10, 1, Class::Agent),
            member(60, 10, 1, Class::Other),
            member(30, 20, 2, Class::Infra),
            member(40, 20, 2, Class::Other),
            member(50, 20, 2, Class::Agent),
            member(31, 30, 3, Class::Infra),
            member(41, 40, 3, Class::Other),
            member(51, 50, 3, Class::Other),
        ];
        let (reap_list, keep) = plan(&members, 20, Policy::AgentAndInfra);
        let reaped: Vec<i64> = reap_list.iter().map(|p| p.pid).collect();
        let kept: Vec<i64> = keep.iter().map(|m| m.proc_ref.pid).collect();
        assert_eq!(reaped, vec![30, 50, 31, 51]);
        assert_eq!(kept, vec![40, 41]);

        let (reap_all, keep_none) = plan(&members, 20, Policy::Everything);
        let reaped: Vec<i64> = reap_all.iter().map(|p| p.pid).collect();
        assert_eq!(reaped, vec![30, 40, 50, 31, 41, 51]);
        assert!(keep_none.is_empty());
        // Nunca el shell raíz, el agente principal ni sus hermanos.
        assert!(!reaped.contains(&10) && !reaped.contains(&20) && !reaped.contains(&60));
    }

    #[test]
    fn agent_and_infra_are_recognised_from_cmdline() {
        let aliases: HashMap<String, String> =
            HashMap::from([("claude".to_owned(), "claude".to_owned())]);
        let args = |items: &[&str]| items.iter().map(|s| (*s).to_owned()).collect::<Vec<_>>();
        assert_eq!(
            agent_of(&args(&["/bin/sh", "/tmp/x/claude", "hola"]), &aliases).as_deref(),
            Some("claude")
        );
        assert_eq!(agent_of(&args(&["vim", "a", "b", "claude"]), &aliases), None);
        assert!(infra_cmdline(&args(&["/home/u/.local/bin/cc-extensions", "hub"])));
        assert!(infra_cmdline(&args(&["node", "/x/node_modules/@modelcontextprotocol/server-git/dist/index.js"])));
        assert!(infra_cmdline(&args(&["uvx", "mcp-server-fetch"])));
        assert!(!infra_cmdline(&args(&["pnpm", "dev"])));
        assert_eq!(label(&args(&["/usr/bin/pnpm", "dev"]), "node"), "pnpm dev");
        assert_eq!(label(&[], "sleep"), "sleep");
    }

    #[test]
    fn infra_is_decided_by_executable_or_package_never_by_shell_text() {
        let args = |items: &[&str]| items.iter().map(|s| (*s).to_owned()).collect::<Vec<_>>();
        // Un servidor de desarrollo dentro de una carpeta llamada como un
        // servidor MCP es una tarea del usuario.
        assert!(!infra_cmdline(&args(&["zsh", "-c", "cd mcp-server-x && pnpm dev"])));
        assert!(!infra_cmdline(&args(&["/bin/bash", "-lc", "cd ~/mcp-server-x; exec pnpm dev"])));
        assert!(!infra_cmdline(&args(&["sh", "-c", "mcp-server-x --watch & pnpm dev"])));
        assert!(!infra_cmdline(&args(&["node", "/repo/mcp-server-x/node_modules/.bin/vite"])));
        assert!(!infra_cmdline(&args(&["vim", "notes-about-mcp-server.md"])));
        assert!(!infra_cmdline(&[]));
        // Ejecutables y paquetes de verdad.
        assert!(infra_cmdline(&args(&["/usr/local/bin/mcp-server-git", "--repo", "."])));
        assert!(infra_cmdline(&args(&["npx", "-y", "@modelcontextprotocol/server-filesystem", "/x"])));
        assert!(infra_cmdline(&args(&["npx", "-y", "mcp-server-fetch@1.2.0"])));
        assert!(infra_cmdline(&args(&["uv", "run", "mcp-server-time"])));
        assert!(infra_cmdline(&args(&["python3", "-m", "mcp_server_git"])));
        assert!(infra_cmdline(&args(&["python3", "/opt/tools/mcp_server_git.py"])));
        assert!(infra_cmdline(&args(&["node", "/x/node_modules/mcp-server-foo/dist/index.js"])));
        assert!(infra_cmdline(&args(&["node", "/x/node_modules/@acme/github-mcp/dist/index.js"])));
        assert!(infra_cmdline(&args(&["sh", "/home/u/.local/bin/cc-extensions", "serve"])));
        assert!(infra_cmdline(&args(&["github-mcp"])));
    }

    #[test]
    fn labels_never_expose_secrets() {
        let args = |items: &[&str]| items.iter().map(|s| (*s).to_owned()).collect::<Vec<_>>();
        assert_eq!(
            label(&args(&["/usr/bin/tool", "--token=abc123", "serve"]), "tool"),
            "tool --token=*** serve"
        );
        assert_eq!(
            label(&args(&["tool", "--api-key", "sk-live-1", "run"]), "tool"),
            "tool --api-key *** run"
        );
        // El valor queda oculto aunque sea el quinto argumento (fuera de la etiqueta).
        assert_eq!(
            label(&args(&["tool", "a", "b", "--password", "hunter2"]), "tool"),
            "tool a b --password"
        );
        assert_eq!(
            label(&args(&["env", "GITHUB_TOKEN=ghp_x", "API_KEY=k", "node"]), "env"),
            "env GITHUB_TOKEN=*** API_KEY=*** node"
        );
        assert_eq!(
            redact_cmdline(&args(&[
                "psql",
                "postgres://ana:s3creta@db.local:5432/app",
                "--secret",
                "--verbose",
                "--client_secret=zzz",
                "--key",
                "k1",
                "--monkey=banana",
            ])),
            args(&[
                "psql",
                "postgres://***@db.local:5432/app",
                "--secret",
                "--verbose",
                "--client_secret=***",
                "--key",
                "***",
                "--monkey=banana",
            ])
        );
        assert_eq!(redact_url_credentials("https://host/a@b"), "https://host/a@b");
        assert_eq!(
            redact_url_credentials("git clone https://tok@github.com/x/y.git"),
            "git clone https://***@github.com/x/y.git"
        );
    }
}
