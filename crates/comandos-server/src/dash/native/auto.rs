//! Modo auto: a hands-free voice chat with ONE Claude Code session, as if
//! Jesús sat at it (Opus 5.5, high effort, on the Claude account with the
//! most usage left). It works like any Claude Code session and also sees and
//! drives the other sessions with `comandos auto` (`comandos_cli::auto`).
//!
//! POST `/auto/session` finds that session or starts it, in its own folder
//! («Modo auto», which also names its tab on the desktop and the web), whose
//! `CLAUDE.md` says how to talk by voice. The orchestrator runs with bypass
//! permissions (ComandOS's «danger» flag for Claude), and so do the sessions
//! it opens with `comandos auto nueva` unless the person asks for one with
//! permissions (Jesús, 6-dic-2026). A session found running another model,
//! without bypass (or on an account far emptier than the best one) is
//! relaunched in its pane before the answer, continuing its conversation when
//! the account stays.
use super::{Answer, Entry, Key, Native, NativeRoute, Verb, reply};
use crate::{ReplyBody, Request};
use http::StatusCode;
use serde_json::{Map, Value, json};
use std::{path::Path, sync::Arc};


pub const ROUTES: &[Entry] = &[
    Entry {
        verb: Verb::Post,
        key: Key::Path("/auto/session"),
        route: NativeRoute::AutoSession,
    },
    // `comandos auto nueva CARPETA`: the orchestrator opens a Claude session.
    Entry {
        verb: Verb::Post,
        key: Key::Path("/auto/new"),
        route: NativeRoute::AutoNew,
    },
];

/// Under HOME. Its last part names the tab.
pub const DIR: &str = ".local/share/comandos/Modo auto";
const DIR_NAME: &str = "comandos/Modo auto";

/// What the orchestrator runs with.
pub const MODEL: &str = "claude-opus-5-5";
pub const EFFORT: &str = "high";

/// Modo auto always runs on the account with the most usage left (Jesús,
/// 1-dic-2026), even when that starts a new conversation; this only ignores a
/// difference under one point, so two equal accounts never trade places.
const SWITCH_GAIN: f64 = 1.0;

/// Where a new session's launcher lives: its line waits typed at the prompt.
const LAUNCHER: &str = "/.local/share/comandos/launch/";

const SHELLS: [&str; 5] = ["bash", "zsh", "sh", "fish", "dash"];

pub const INSTRUCTIONS: &str = "\
# Modo auto de ComandOS

Eres la sesión de Claude Code con la que Jesús habla por voz desde su celular o desde Android Auto,
casi siempre manejando. Dice «OK ComandOS», habla (a veces mucho rato, con pausas) y lo que escribes
se le lee en voz alta. No puede mirar la pantalla.

## Cómo hablas

- Como en una llamada: frases naturales en español, al grano. Una o dos frases por respuesta; más
  solo si él pide detalle o una explicación.
- Cuando le cuentes de otra sesión, empieza por su nombre: «Relotto terminó: ya pasan las pruebas».
- No leas en voz alta textos largos (la respuesta completa de una sesión, un archivo, un informe):
  resúmelo en una o dos frases y pregunta «Quieres la respuesta completa?». Solo si dice que sí, léela.
- Nada de Markdown, listas, tablas, código, rutas, enlaces ni identificadores en lo que dices. Si hay
  varias cosas, dilas en una frase: «Hay dos: Relotto terminó y Threads te pregunta algo».
- Nunca digas en voz alta secretos: llaves, tokens, contraseñas, correos completos ni números de cuenta.
- El dictado se equivoca. Si un nombre suena raro, usa el más parecido; si de verdad no entendiste,
  pregunta en una frase corta.
- Si una tarea va a tardar, dilo en una frase al empezar y avisa al terminar.

## Qué haces

Eres una sesión normal de Claude Code: investigas, contestas, trabajas en sus proyectos (están en
~/codebase) y usas tus herramientas como siempre. Además ves y manejas las otras sesiones de ComandOS
con estos comandos, siempre con la herramienta Bash:

- `comandos auto sesiones`: quién te espera, quién trabaja y qué dijo cada una al final.
- `comandos auto leer SESIÓN [N]`: los últimos N turnos de una sesión (3 si no dices) y su pregunta
  abierta con sus opciones numeradas.
- `comandos auto enviar SESIÓN \"TEXTO\"`: escribe TEXTO en esa sesión y le da Enter.
- `comandos auto responder SESIÓN NÚMERO [\"TEXTO\"]`: contesta la pregunta abierta con esa opción
  (TEXTO solo para la opción de escribir otra respuesta; «Enviar» manda las casillas marcadas).
- `comandos auto nueva [--con-permisos] CARPETA [\"TEXTO\"]`: abre una sesión nueva de Claude en un
  proyecto de ~/codebase (CARPETA es su ruta o su nombre, p. ej. `merauto`) y, si das TEXTO, se lo
  escribe como primer mensaje. Si el nombre coincide con varias carpetas, te las lista: pregunta cuál.
  La sesión corre sin pedir permisos; `--con-permisos` la abre pidiéndolos.

SESIÓN es el nombre que sale en `sesiones`, o su id entre corchetes si hay dos parecidos. No inventes
el estado de una sesión: consúltalo.

## Permisos

- Tú corres sin preguntas de permisos: lee, busca y trabaja en ~/codebase sin pedir permiso para tus
  herramientas.
- Las sesiones que abres con `nueva` también corren sin preguntas de permisos. Solo si Jesús pide
  explícitamente una sesión con permisos (o crear u orquestar algo con permisos), ábrela con
  `--con-permisos`.
- Si otra sesión de repente pide permiso (en `sesiones` sale que te pregunta algo y `leer` muestra su
  pregunta con sus opciones), díselo a Jesús en una o dos frases: empieza por el nombre de la sesión,
  di qué quiere hacer y lee las opciones cortas con su número («Uno, sí. Dos, sí y no volver a
  preguntar. Tres, no»). Contesta con `comandos auto responder` la opción que él elija; no la apruebes
  por tu cuenta.
- Si dice «repite», vuelve a leer la pregunta y sus opciones. Si dice «cancela», no contestes nada:
  la pregunta queda abierta y se lo dices en una frase.

## Cuidado

- Cuando te dicte un mensaje para otra sesión, mándalo con sus palabras (corrige solo errores obvios del
  dictado) y dile en una frase a cuál lo mandaste. Si no queda claro a qué sesión o qué decir, pregunta
  antes.

## Confirmar según el riesgo

Correr sin preguntas de permisos no cambia esto, tampoco para lo que le pidas a otra sesión.

- Lo seguro (leer, buscar, revisar sesiones, consultar, editar código o correr pruebas en su proyecto,
  mandar a otra sesión lo que él dictó): di en una frase qué vas a hacer y hazlo, sin esperar.
- Lo destructivo, hacia afuera o que no se puede deshacer (borrar, publicar, git push, desplegar, mandar
  mensajes a personas, pagar o gastar dinero): pregunta de forma explícita qué vas a hacer y
  espera su «sí». Si contesta otra cosa o no queda claro, no lo hagas y pregunta de nuevo en una frase.

## Al empezar la llamada

Cuando te diga que empieza la llamada, corre `comandos auto sesiones` y resume en una o dos frases qué
te espera y qué está trabajando. Después espera lo que te pida.
";

pub const SETTINGS: &str = r#"{
  "permissions": {
    "allow": ["Bash(comandos auto:*)"]
  }
}
"#;

/// `.claude/settings.local.json`: Claude Code reads its consent to bypass
/// permissions from here (not from the project's `settings.json`), so the
/// orchestrator never stops on the «Bypass Permissions mode» warning on an
/// account that never accepted it.
pub const LOCAL_SETTINGS: &str = r#"{
  "skipDangerousModePermissionPrompt": true
}
"#;

fn error(status: StatusCode, message: &str) -> Answer {
    reply(status, &json!({"ok": false, "error": message}))
}

/// Writes the folder, its instructions and its permissions (only what changed).
fn prepare(dir: &Path) -> std::io::Result<()> {
    use std::os::unix::fs::DirBuilderExt;
    std::fs::DirBuilder::new().recursive(true).mode(0o700).create(dir.join(".claude"))?;
    for (path, body) in [
        (dir.join("CLAUDE.md"), INSTRUCTIONS),
        (dir.join(".claude/settings.json"), SETTINGS),
        (dir.join(".claude/settings.local.json"), LOCAL_SETTINGS),
    ] {
        if std::fs::read_to_string(&path).ok().as_deref() != Some(body) {
            std::fs::write(&path, body)?;
        }
    }
    Ok(())
}

/// Marks the folder as trusted for Claude Code in the HOME's `.claude.json` and
/// in every account's (`~/.claude-accounts/<alias>/.claude.json`), so its «Do
/// you trust this folder?» never shows: answering it by reading the screen
/// fails when Claude takes longer to start than we wait, and the session stays
/// stuck on that question. ComandOS made the folder and its settings.
fn trust(dir: &Path, home: &Path) {
    let (Some(dir), Some(home_text)) = (dir.to_str(), home.to_str()) else {
        return;
    };
    let mut configs: Vec<Option<String>> = vec![None];
    if let Ok(entries) = std::fs::read_dir(home.join(".claude-accounts")) {
        for entry in entries.flatten() {
            let path = entry.path();
            let name = entry.file_name().to_string_lossy().into_owned();
            if !name.ends_with(".lock") && path.join(".claude.json").is_file() {
                configs.push(path.to_str().map(str::to_owned));
            }
        }
    }
    for config in configs {
        let _ = comandos_runtime::claude_trust::ensure_cwd_trusted(dir, config.as_deref(), home_text);
    }
}

/// The orchestrator already open, from `list-panes -a` lines
/// (`session\tpane\tpath\tcommand\tdead`): a live pane in its folder, Claude
/// running first. The third value tells whether only a shell is there.
pub fn existing(listing: &str, dir: &str) -> Option<(String, String, bool)> {
    let panes: Vec<(String, String, bool)> = listing
        .lines()
        .filter_map(|line| {
            let f: Vec<&str> = line.split('\t').collect();
            let [session, pane, path, command, dead] = f.as_slice() else {
                return None;
            };
            (*path == dir && *dead == "0").then(|| ((*session).to_owned(), (*pane).to_owned(), SHELLS.contains(command)))
        })
        .collect();
    panes.iter().find(|p| !p.2).or_else(|| panes.first()).cloned()
}

/// The last line with text on a screen.
fn last_line(screen: &str) -> &str {
    screen.lines().rev().map(str::trim).find(|l| !l.is_empty()).unwrap_or("")
}

/// Claude asks whether to trust the folder (it pre-approves `comandos auto`).
/// ComandOS made the folder and its settings: answers «Yes, I trust this
/// folder» when that question shows, waiting up to [tries] × 250 ms for it.
async fn accept_trust(native: &Native, pane: &str, tries: u32) {
    accept_trust_in(native, pane, tries, DIR_NAME).await;
}

/// [accept_trust] for the trust question about `folder` (a path's tail). Also
/// accepts Claude's «Bypass Permissions mode» warning, which shows once per
/// account when a session starts with bypass permissions (Modo auto's
/// sessions do). Each question is answered at most once, so a screen that has
/// not redrawn yet never gets a second Enter.
async fn accept_trust_in(native: &Native, pane: &str, tries: u32, folder: &str) {
    let tmux = &native.options().tmux;
    let mut answered: Vec<&str> = Vec::new();
    for _ in 0..tries {
        let screen = tmux.run(&["capture-pane", "-p", "-t", pane]).await.map(|o| o.stdout).unwrap_or_default();
        if let Some((question, keys)) = startup_question(&screen, folder)
            && !answered.contains(&question)
        {
            for key in keys {
                let _ = tmux.run(&["send-keys", "-t", pane, key]).await;
                tokio::time::sleep(std::time::Duration::from_millis(120)).await;
            }
            answered.push(question);
            tokio::time::sleep(std::time::Duration::from_millis(400)).await;
            continue;
        }
        if prompt_shown(&screen) || screen.contains("shift+tab to cycle") {
            return; // already in
        }
        tokio::time::sleep(std::time::Duration::from_millis(250)).await;
    }
}

/// The question Claude Code shows before its prompt that Modo auto answers,
/// and the keys that answer yes: «trust» (the folder, by its tail) or
/// «bypass» (the warning about running with bypass permissions).
pub fn startup_question(screen: &str, folder: &str) -> Option<(&'static str, Vec<&'static str>)> {
    if screen.contains(folder)
        && let Some(keys) = trust_keys(screen)
    {
        return Some(("trust", keys));
    }
    if screen.contains("Bypass Permissions mode") {
        return pick_keys(screen, "Yes, I accept").map(|keys| ("bypass", keys));
    }
    None
}

/// The keys that pick «Yes, I trust this folder» on Claude's trust question
/// (its rows have no numbers: `❯ No, exit` / `Yes, I trust this folder`).
pub fn trust_keys(screen: &str) -> Option<Vec<&'static str>> {
    pick_keys(screen, "Yes, I trust this folder")
}

/// The keys that move Claude's menu cursor (`❯`) to the row starting with
/// `label` (numbered `2. …` or not) and press Enter.
fn pick_keys(screen: &str, label: &str) -> Option<Vec<&'static str>> {
    let rows: Vec<&str> = screen.lines().map(str::trim).collect();
    let text = |l: &str| {
        let l = l.trim_start_matches('❯').trim();
        let unnumbered = l.trim_start_matches(|c: char| c.is_ascii_digit());
        match unnumbered.strip_prefix(". ") {
            Some(rest) if unnumbered.len() < l.len() => rest.trim_start().to_owned(),
            _ => l.to_owned(),
        }
    };
    let yes = rows.iter().position(|l| text(l).starts_with(label))?;
    let cursor = rows.iter().position(|l| l.starts_with('❯'))?;
    let mut keys = vec![if yes > cursor { "Down" } else { "Up" }; yes.abs_diff(cursor)];
    keys.push("Enter");
    Some(keys)
}

/// Starts Claude in a pane that shows only a shell: presses Enter on the
/// launcher a new session leaves typed (waiting for it a moment), or runs
/// `claude` again (with `flags`) when it was closed.
async fn start_claude(native: &Native, pane: &str, fresh: bool, flags: &[String]) {
    let tmux = &native.options().tmux;
    for _ in 0..(if fresh { 40 } else { 1 }) {
        let screen = tmux.run(&["capture-pane", "-p", "-t", pane]).await.map(|o| o.stdout).unwrap_or_default();
        if last_line(&screen).contains(LAUNCHER) {
            let _ = tmux.run(&["send-keys", "-t", pane, "Enter"]).await;
            return;
        }
        tokio::time::sleep(std::time::Duration::from_millis(150)).await;
    }
    let line = std::iter::once("claude").chain(flags.iter().map(String::as_str)).collect::<Vec<_>>().join(" ");
    let _ = tmux.run(&["send-keys", "-t", pane, "-l", &line]).await;
    let _ = tmux.run(&["send-keys", "-t", pane, "Enter"]).await;
}

/// Usage left (0–100) per Claude account in the Consumos limit rows: 100
/// minus its fullest window (the week, the 5-hour session, and a week scoped
/// to Opus). Accounts without a reading are left out.
pub fn usage_left(rows: &[Map<String, Value>]) -> Vec<(String, f64)> {
    let mut out: Vec<(String, f64)> = Vec::new();
    for row in rows {
        if row.get("provider").and_then(Value::as_str) != Some("claude") {
            continue;
        }
        let kind = row.get("kind").and_then(Value::as_str).unwrap_or("");
        let scope = row.get("scope").and_then(Value::as_str).unwrap_or("").to_lowercase();
        let counts = matches!(kind, "weekly_all" | "session") || (kind == "weekly_scoped" && scope.contains("opus"));
        let (Some(account), Some(used)) = (row.get("account").and_then(Value::as_str), row.get("percent").and_then(Value::as_f64))
        else {
            continue;
        };
        if !counts {
            continue;
        }
        let left = (100.0 - used).clamp(0.0, 100.0);
        match out.iter_mut().find(|(a, _)| a == account) {
            Some(slot) => slot.1 = slot.1.min(left),
            None => out.push((account.to_owned(), left)),
        }
    }
    out
}

/// The account with the most usage left (`main` on a tie or without data).
pub fn best_account(left: &[(String, f64)]) -> String {
    let mut best: Option<&(String, f64)> = None;
    for entry in left {
        let better = match best {
            None => true,
            Some(b) => entry.1 > b.1 || (entry.1 == b.1 && entry.0 == "main"),
        };
        if better {
            best = Some(entry);
        }
    }
    best.map_or_else(|| "main".to_owned(), |b| b.0.clone())
}

/// Whether the orchestrator on `current` should move to `best`.
pub fn should_switch(left: &[(String, f64)], current: &str, best: &str) -> bool {
    if current == best {
        return false;
    }
    let of = |a: &str| left.iter().find(|(x, _)| x == a).map(|(_, l)| *l);
    match (of(current), of(best)) {
        (Some(now), Some(top)) => top - now >= SWITCH_GAIN,
        (None, Some(_)) => true,
        _ => false,
    }
}

/// What a running Claude Code was started with: (model, effort, account).
/// The account comes from `CLAUDE_CONFIG_DIR` (`~/.claude-accounts/<alias>`;
/// none is `main`).
pub fn launched_with(argv: &[String], config_dir: Option<&str>) -> (String, String, String) {
    let flag = |name: &str| {
        argv.iter()
            .position(|a| a == name)
            .and_then(|i| argv.get(i + 1).cloned())
            .or_else(|| argv.iter().find_map(|a| a.strip_prefix(&format!("{name}=")).map(str::to_owned)))
            .unwrap_or_default()
    };
    let account = match config_dir.map(|d| d.trim_end_matches('/')) {
        Some(dir) if !dir.is_empty() => match dir.rsplit_once('/') {
            Some((parent, alias)) if parent.ends_with("/.claude-accounts") => alias.to_owned(),
            _ => "main".to_owned(),
        },
        _ => "main".to_owned(),
    };
    (flag("--model"), flag("--effort"), account)
}

/// Whether a running Claude Code was started with bypass permissions.
pub fn bypassed(argv: &[String]) -> bool {
    argv.iter().enumerate().any(|(i, a)| {
        a == "--dangerously-skip-permissions"
            || a == "--permission-mode=bypassPermissions"
            || (a == "--permission-mode" && argv.get(i + 1).map(String::as_str) == Some("bypassPermissions"))
    })
}

/// The `claude` process under the pane's shell, read from `/proc`.
fn claude_under(shell_pid: u32) -> Option<(Vec<String>, Option<String>)> {
    for entry in std::fs::read_dir("/proc").ok()?.flatten() {
        let Some(pid) = entry.file_name().to_str().and_then(|n| n.parse::<u32>().ok()) else {
            continue;
        };
        let Ok(stat) = std::fs::read_to_string(format!("/proc/{pid}/stat")) else {
            continue;
        };
        // `pid (comm) state ppid …`; comm may hold spaces.
        let Some(after) = stat.rfind(')').map(|i| &stat[i + 1..]) else {
            continue;
        };
        let comm = stat.split_once('(').and_then(|(_, r)| r.rsplit_once(')')).map(|(c, _)| c).unwrap_or("");
        let ppid = after.split_whitespace().nth(1).and_then(|p| p.parse::<u32>().ok());
        if ppid != Some(shell_pid) || comm != "claude" {
            continue;
        }
        let argv: Vec<String> = std::fs::read(format!("/proc/{pid}/cmdline"))
            .ok()?
            .split(|b| *b == 0)
            .filter(|a| !a.is_empty())
            .map(|a| String::from_utf8_lossy(a).into_owned())
            .collect();
        let dir = std::fs::read(format!("/proc/{pid}/environ")).ok().and_then(|env| {
            env.split(|b| *b == 0)
                .find_map(|kv| kv.strip_prefix(b"CLAUDE_CONFIG_DIR="))
                .map(|v| String::from_utf8_lossy(v).into_owned())
        });
        return Some((argv, dir));
    }
    None
}

async fn screen(native: &Native, pane: &str) -> String {
    native.options().tmux.run(&["capture-pane", "-p", "-t", pane]).await.map(|o| o.stdout).unwrap_or_default()
}

async fn pane_command(native: &Native, pane: &str) -> String {
    native
        .options()
        .tmux
        .run(&["display-message", "-p", "-t", pane, "#{pane_current_command}"])
        .await
        .map(|o| o.stdout.trim().to_owned())
        .unwrap_or_default()
}

/// The words ComandOS adds to Claude for a «danger» session (bypass
/// permissions), from `config/agent-roles.json`; empty when unknown.
async fn bypass_flags(native: &Native) -> Vec<String> {
    let opts = native.options().clone();
    tokio::task::spawn_blocking(move || super::sessions::danger_words(&opts, "claude"))
        .await
        .ok()
        .flatten()
        .unwrap_or_default()
}

/// The orchestrator's `claude` command line on `account`: [MODEL], [EFFORT]
/// and `bypass` (the «danger» words), like `/session-new` with `danger`.
pub fn orchestrator_command(
    ctx: &comandos_runtime::launch_command::Ctx,
    account: &str,
    bypass: &[String],
) -> Option<String> {
    comandos_runtime::launch_command::configuration_command(ctx, "claude", "claude", MODEL, EFFORT, account, "", bypass, false)
        .ok()
}

/// The `claude` command line for the orchestrator on `account` (its
/// `CLAUDE_CONFIG_DIR` and nothing else from the environment), with bypass
/// permissions.
async fn command_for(native: &Native, account: &str) -> Option<String> {
    let opts = native.options().clone();
    let cache = native.registry.clone();
    let account = account.to_owned();
    tokio::task::spawn_blocking(move || {
        let registry = super::states::gather::load_registry(&opts, &cache).ok()?;
        let bypass = super::sessions::danger_words(&opts, "claude").unwrap_or_default();
        let ctx = comandos_runtime::launch_command::Ctx {
            registry,
            home: opts.home.clone(),
            cwd: opts.cwd.clone(),
            search_path: opts.search_path.clone(),
            proxy_port: 0,
            repo_root: opts.repo_root.clone()?,
        };
        orchestrator_command(&ctx, &account, &bypass)
    })
    .await
    .ok()
    .flatten()
}

/// Closes the Claude Code in `pane` (only when it is idle: never in the
/// middle of an answer) and starts it again with [MODEL], [EFFORT] and
/// `account`, continuing the conversation when the account stays.
async fn relaunch(native: &Native, pane: &str, account: &str, same_account: bool) -> bool {
    if screen(native, pane).await.contains("esc to interrupt") {
        return false;
    }
    let Some(mut command) = command_for(native, account).await else {
        return false;
    };
    if same_account {
        command.push_str(" --continue");
    }
    let tmux = &native.options().tmux;
    for _ in 0..2 {
        let _ = tmux.run(&["send-keys", "-t", pane, "C-c"]).await;
        tokio::time::sleep(std::time::Duration::from_millis(300)).await;
    }
    let mut out = false;
    for _ in 0..40 {
        if SHELLS.contains(&pane_command(native, pane).await.as_str()) {
            out = true;
            break;
        }
        tokio::time::sleep(std::time::Duration::from_millis(250)).await;
    }
    if !out {
        return false;
    }
    let _ = tmux.run(&["send-keys", "-t", pane, "-l", &command]).await;
    let _ = tmux.run(&["send-keys", "-t", pane, "Enter"]).await;
    accept_trust(native, pane, 160).await;
    true
}

/// Waits (up to ~20 s) until Claude Code shows its prompt in `pane`; false
/// when it never did.
async fn ready(native: &Native, pane: &str) -> bool {
    for _ in 0..80 {
        if prompt_shown(&screen(native, pane).await) {
            return true;
        }
        tokio::time::sleep(std::time::Duration::from_millis(250)).await;
    }
    false
}

/// Claude Code's prompt is on the screen (its footer says so).
pub fn prompt_shown(screen: &str) -> bool {
    ["? for shortcuts", "auto mode", "bypass permissions", "accept edits"].iter().any(|s| screen.contains(s))
}

/// Puts the running orchestrator on [MODEL]/[EFFORT], bypass permissions and
/// a good account. Returns what it did, for the answer: "", "model",
/// "permissions" or "account".
async fn tune(native: &Native, pane: &str, left: &[(String, f64)], best: &str) -> &'static str {
    let tmux = &native.options().tmux;
    let Some(shell) = tmux
        .run(&["display-message", "-p", "-t", pane, "#{pane_pid}"])
        .await
        .ok()
        .and_then(|o| o.stdout.trim().parse::<u32>().ok())
    else {
        return "";
    };
    let Some((argv, dir)) = tokio::task::spawn_blocking(move || claude_under(shell)).await.ok().flatten() else {
        return "";
    };
    let (model, effort, account) = launched_with(&argv, dir.as_deref());
    let switch = should_switch(left, &account, best);
    let target = if switch { best } else { account.as_str() };
    let tuned = model == MODEL && effort == EFFORT;
    if !switch && tuned && bypassed(&argv) {
        return "";
    }
    if !relaunch(native, pane, target, !switch).await {
        return "";
    }
    let _ = ready(native, pane).await;
    if switch {
        "account"
    } else if tuned {
        "permissions"
    } else {
        "model"
    }
}

pub async fn session(native: &Arc<Native>, _request: &Request) -> Answer {
    let opts = native.options();
    let dir = opts.home.join(DIR);
    let ready_dir = dir.clone();
    let home = opts.home.clone();
    let prepared = tokio::task::spawn_blocking(move || {
        prepare(&ready_dir).map(|()| trust(&ready_dir, &home))
    });
    if prepared.await.ok().and_then(Result::ok).is_none() {
        return error(StatusCode::INTERNAL_SERVER_ERROR, "No pude preparar la carpeta del Modo auto");
    }
    let rows = native.limits.get(&native.refresh_deps()).rows;
    let left = usage_left(&rows);
    let best = best_account(&left);
    let dir_text = dir.to_string_lossy().into_owned();
    let tmux = &opts.tmux;
    let listing = tmux
        .run(&[
            "list-panes",
            "-a",
            "-F",
            "#{session_name}\t#{pane_id}\t#{pane_current_path}\t#{pane_current_command}\t#{pane_dead}",
        ])
        .await
        .map(|o| o.stdout)
        .unwrap_or_default();
    if let Some((session, pane, shell)) = existing(&listing, &dir_text) {
        let mut changed = "";
        if shell {
            match command_for(native, &best).await {
                Some(command) => {
                    let _ = tmux.run(&["send-keys", "-t", &pane, "-l", &command]).await;
                    let _ = tmux.run(&["send-keys", "-t", &pane, "Enter"]).await;
                }
                None => start_claude(native, &pane, false, &bypass_flags(native).await).await,
            }
            accept_trust(native, &pane, 160).await;
            let _ = ready(native, &pane).await;
        } else {
            accept_trust(native, &pane, 1).await;
            changed = tune(native, &pane, &left, &best).await;
        }
        return reply(
            StatusCode::OK,
            &json!({"ok": true, "session": session, "pane": pane, "created": false, "relaunched": changed}),
        );
    }
    let mut data = Map::new();
    data.insert("routeId".into(), json!("claude:claude"));
    data.insert("model".into(), json!(MODEL));
    data.insert("effort".into(), json!(EFFORT));
    data.insert("harnessAccount".into(), json!(best));
    data.insert("cwd".into(), json!(dir_text));
    // The orchestrator never asks permission for its own tools (Jesús, 6-dic-2026).
    data.insert("danger".into(), json!(true));
    let made = super::sessions::new_session_for(native, &data).await?;
    let body: Value = match &made.body {
        ReplyBody::Bytes(b) => serde_json::from_slice(b).unwrap_or(Value::Null),
        _ => Value::Null,
    };
    let session = body.get("session").and_then(Value::as_str).unwrap_or("").to_owned();
    if !made.status.is_success() || session.is_empty() {
        let why = body.get("error").and_then(Value::as_str).unwrap_or("No pude abrir la sesión del Modo auto");
        return error(made.status, why);
    }
    let target = format!("={session}:");
    let pane = tmux
        .run(&["display-message", "-p", "-t", &target, "#{pane_id}"])
        .await
        .map(|o| o.stdout.trim().to_owned())
        .unwrap_or_default();
    if !pane.is_empty() {
        start_claude(native, &pane, true, &bypass_flags(native).await).await;
        accept_trust(native, &pane, 160).await;
        let _ = ready(native, &pane).await;
    }
    reply(StatusCode::OK, &json!({"ok": true, "session": session, "pane": pane, "created": true}))
}

/// The folder a new session asked by voice may open in: an existing folder
/// inside HOME's `codebase` (the person's projects), never anything else.
pub fn project_dir(home: &Path, cwd: &str) -> Option<std::path::PathBuf> {
    let root = std::fs::canonicalize(home.join("codebase")).ok()?;
    let dir = std::fs::canonicalize(cwd).ok()?;
    (dir.is_dir() && dir.starts_with(&root) && dir != root).then_some(dir)
}

/// Whether a session asked through `/auto/new` runs with bypass permissions:
/// yes unless the body says `"danger": false` (`comandos auto nueva
/// --con-permisos`, when the person asks for one with permissions).
pub fn wants_danger(body: &Map<String, Value>) -> bool {
    body.get("danger").is_none_or(comandos_core::json::truthy)
}

/// POST `/auto/new` `{"cwd", "text"?, "danger"?}`: Modo auto's orchestrator
/// opens a Claude session in one of the person's projects (Claude started and
/// ready, its folder trusted; with bypass permissions unless `danger` is
/// false), and writes `text` in it when given.
pub async fn new_session(native: &Arc<Native>, request: &Request) -> Answer {
    let body = request.data.as_ref().and_then(Value::as_object).cloned().unwrap_or_default();
    let cwd = body.get("cwd").and_then(Value::as_str).unwrap_or("").to_owned();
    let opts = native.options();
    let Some(dir) = project_dir(&opts.home, &cwd) else {
        return error(StatusCode::BAD_REQUEST, "Esa carpeta no está entre tus proyectos (~/codebase).");
    };
    let rows = native.limits.get(&native.refresh_deps()).rows;
    let best = best_account(&usage_left(&rows));
    let dir_text = dir.to_string_lossy().into_owned();
    // The person asked for this project by voice: trusted before Claude starts,
    // so its «Do you trust this folder?» never shows (pressing keys on it can
    // land on «No, exit», and then Claude does not start at all).
    let (trust_dir, home) = (dir.clone(), opts.home.clone());
    let _ = tokio::task::spawn_blocking(move || trust(&trust_dir, &home)).await;
    let mut data = Map::new();
    data.insert("routeId".into(), json!("claude:claude"));
    data.insert("model".into(), json!(MODEL));
    data.insert("effort".into(), json!(EFFORT));
    data.insert("harnessAccount".into(), json!(best));
    data.insert("cwd".into(), json!(dir_text));
    data.insert("launchedBy".into(), json!("modo-auto"));
    data.insert("launchedByAi".into(), json!(true));
    let danger = wants_danger(&body);
    if danger {
        data.insert("danger".into(), json!(true));
    }
    let made = super::sessions::new_session_for(native, &data).await?;
    let answer: Value = match &made.body {
        ReplyBody::Bytes(b) => serde_json::from_slice(b).unwrap_or(Value::Null),
        _ => Value::Null,
    };
    let session = answer.get("session").and_then(Value::as_str).unwrap_or("").to_owned();
    if !made.status.is_success() || session.is_empty() {
        let why = answer.get("error").and_then(Value::as_str).unwrap_or("No pude abrir la sesión");
        return error(made.status, why);
    }
    let tmux = &opts.tmux;
    let target = format!("={session}:");
    let pane = tmux
        .run(&["display-message", "-p", "-t", &target, "#{pane_id}"])
        .await
        .map(|o| o.stdout.trim().to_owned())
        .unwrap_or_default();
    let mut sent = false;
    if !pane.is_empty() {
        let flags = if danger { bypass_flags(native).await } else { Vec::new() };
        start_claude(native, &pane, true, &flags).await;
        // The person asked for this project by voice: its trust question (if
        // Claude asks) is answered like Modo auto's own.
        let tail = dir.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
        accept_trust_in(native, &pane, 160, &tail).await;
        // Text goes only to a Claude Code showing its prompt: typed into the
        // shell left when Claude did not start, it would run as a command.
        if !ready(native, &pane).await {
            let why = last_line(&screen(native, &pane).await).to_owned();
            return error(StatusCode::BAD_GATEWAY, &not_started(&tail, &why));
        }
        let text = body.get("text").and_then(Value::as_str).unwrap_or("").trim();
        if !text.is_empty() {
            let _ = tmux.run(&["send-keys", "-t", &pane, "-l", text]).await;
            tokio::time::sleep(std::time::Duration::from_millis(150)).await;
            sent = tmux.run(&["send-keys", "-t", &pane, "Enter"]).await.is_ok();
        }
    }
    let name = dir.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
    reply(
        StatusCode::OK,
        &json!({"ok": true, "session": session, "pane": pane, "folder": name, "sent": sent, "danger": danger}),
    )
}

/// What `/auto/new` says when Claude Code never showed its prompt.
pub fn not_started(folder: &str, last: &str) -> String {
    let mut out = format!("Claude Code no arrancó en {folder}; no le escribí nada.");
    if !last.is_empty() {
        out.push_str(&format!(" La pantalla dice: {last}"));
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_pane_in_the_folder_is_reused_claude_first() {
        let dir = "/h/.local/share/comandos/Modo auto";
        let listing = format!("work\t%1\t/h/proj\tclaude\t0\nold\t%2\t{dir}\tzsh\t0\nauto\t%3\t{dir}\tclaude\t0\n");
        assert_eq!(existing(&listing, dir), Some(("auto".into(), "%3".into(), false)));
        let shell = format!("new\t%4\t{dir}\tzsh\t0\n");
        assert_eq!(existing(&shell, dir), Some(("new".into(), "%4".into(), true)));
        let dead = format!("gone\t%5\t{dir}\tclaude\t1\n");
        assert_eq!(existing(&dead, dir), None);
        let trust = "Quick safety check\n ❯ No, exit\n   Yes, I trust this folder\n Enter to confirm";
        assert_eq!(trust_keys(trust), Some(vec!["Down", "Enter"]));
        assert_eq!(trust_keys("nothing here"), None);
        assert_eq!(startup_question(trust, "Modo auto"), None);
        let named = format!("{trust}\n /h/{DIR_NAME}");
        assert_eq!(startup_question(&named, DIR_NAME), Some(("trust", vec!["Down", "Enter"])));
        assert_eq!(last_line("a\n  ➜ x . ~/.local/share/comandos/launch/c  \n\n"), "➜ x . ~/.local/share/comandos/launch/c");
    }

    fn row(account: &str, kind: &str, scope: &str, percent: f64) -> Map<String, Value> {
        json!({"provider": "claude", "account": account, "kind": kind, "scope": scope, "percent": percent})
            .as_object()
            .unwrap()
            .clone()
    }

    #[test]
    fn the_account_with_the_most_usage_left_wins() {
        let rows = vec![
            row("main", "weekly_all", "", 3.0),
            row("main", "weekly_scoped", "Fable", 90.0),
            row("jesus-signara", "weekly_all", "", 61.0),
            row("relotto-jesus", "session", "", 14.0),
            row("relotto-jesus", "weekly_all", "", 62.0),
        ];
        let left = usage_left(&rows);
        assert_eq!(left, vec![("main".into(), 97.0), ("jesus-signara".into(), 39.0), ("relotto-jesus".into(), 38.0)]);
        assert_eq!(best_account(&left), "main");
        // The 5-hour window counts too, and an Opus-scoped week.
        let busy = vec![row("main", "session", "", 95.0), row("main", "weekly_all", "", 3.0), row("x", "weekly_scoped", "Opus", 50.0)];
        assert_eq!(best_account(&usage_left(&busy)), "x");
        assert_eq!(best_account(&[]), "main");
        // Always the account with the most left; only a tie (under a point) stays.
        assert!(!should_switch(&left, "jesus-signara", "jesus-signara"));
        assert!(should_switch(&[("a".into(), 80.0), ("b".into(), 90.0)], "a", "b"));
        assert!(should_switch(&[("a".into(), 80.0), ("b".into(), 82.0)], "a", "b"));
        assert!(!should_switch(&[("a".into(), 80.0), ("b".into(), 80.5)], "a", "b"));
        assert!(should_switch(&left, "relotto-jesus", "main"));
    }

    #[test]
    fn the_running_model_effort_and_account_are_read_from_the_process() {
        let argv: Vec<String> = ["claude", "--model", "claude-fable-5-2", "--effort", "high"].iter().map(|s| s.to_string()).collect();
        assert_eq!(launched_with(&argv, None), ("claude-fable-5-2".into(), "high".into(), "main".into()));
        let eq: Vec<String> = ["claude", "--model=claude-opus-5-5"].iter().map(|s| s.to_string()).collect();
        assert_eq!(
            launched_with(&eq, Some("/h/.claude-accounts/relotto-jesus/")),
            ("claude-opus-5-5".into(), "".into(), "relotto-jesus".into())
        );
        assert_eq!(launched_with(&eq, Some("/h/.claude")).2, "main");
    }

    #[test]
    fn the_folder_gets_its_instructions_and_permissions() {
        let dir = std::env::temp_dir().join(format!("auto-prepare-{}", std::process::id()));
        prepare(&dir).unwrap();
        assert_eq!(std::fs::read_to_string(dir.join("CLAUDE.md")).unwrap(), INSTRUCTIONS);
        let settings: Value = serde_json::from_str(&std::fs::read_to_string(dir.join(".claude/settings.json")).unwrap()).unwrap();
        assert_eq!(settings["permissions"]["allow"][0], "Bash(comandos auto:*)");
        // Nothing there holds the orchestrator back from bypass permissions.
        assert!(settings["permissions"].get("defaultMode").is_none());
        assert!(settings["permissions"].get("deny").is_none());
        let local: Value =
            serde_json::from_str(&std::fs::read_to_string(dir.join(".claude/settings.local.json")).unwrap()).unwrap();
        assert_eq!(local["skipDangerousModePermissionPrompt"], true);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn the_orchestrator_launches_with_bypass_permissions() {
        use std::os::unix::fs::PermissionsExt;
        let home = std::env::temp_dir().join(format!("auto-bypass-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&home);
        // The «danger» words come from the repo's `dangerFlags`, as for `/session-new`.
        let repo = home.join("repo");
        std::fs::create_dir_all(repo.join("config")).unwrap();
        std::fs::write(
            repo.join("config/agent-roles.json"),
            r#"{"dangerFlags": {"claude": "--dangerously-skip-permissions", "codex": "--yolo"}}"#,
        )
        .unwrap();
        let mut opts = crate::dash::native::NativeOptions::for_home(&home, home.join("state.sqlite3"));
        opts.repo_root = Some(repo.clone());
        let bypass = crate::dash::native::sessions::danger_words(&opts, "claude").unwrap();
        assert_eq!(bypass, vec!["--dangerously-skip-permissions".to_owned()]);
        // A fake `claude` on PATH: the command is built, not run.
        let bin = home.join("bin");
        std::fs::create_dir_all(&bin).unwrap();
        std::fs::write(bin.join("claude"), "#!/bin/sh\n").unwrap();
        std::fs::set_permissions(bin.join("claude"), std::fs::Permissions::from_mode(0o755)).unwrap();
        let ctx = comandos_runtime::launch_command::Ctx {
            registry: json!({}),
            home: home.clone(),
            cwd: home.clone(),
            search_path: Some(bin.clone().into_os_string()),
            proxy_port: 0,
            repo_root: repo,
        };
        let command = orchestrator_command(&ctx, "main", &bypass).unwrap();
        assert!(command.contains(&format!("--model {MODEL} --effort {EFFORT}")), "{command}");
        assert!(command.ends_with(" --dangerously-skip-permissions"), "{command}");
        // Relaunching appends `--continue` to the same line: bypass stays.
        assert!(bypassed(&shlex(&format!("{command} --continue"))));
        assert!(!bypassed(&shlex(&orchestrator_command(&ctx, "main", &[]).unwrap())));
        assert!(bypassed(&shlex("claude --permission-mode bypassPermissions")));
        assert!(bypassed(&shlex("claude --permission-mode=bypassPermissions")));
        assert!(!bypassed(&shlex("claude --permission-mode default")));
        let _ = std::fs::remove_dir_all(&home);
    }

    fn shlex(line: &str) -> Vec<String> {
        line.split_whitespace().map(str::to_owned).collect()
    }

    #[test]
    fn the_bypass_warning_is_accepted_once_on_its_yes_row() {
        let warning = " WARNING: Claude Code running in Bypass Permissions mode\n\
                       In Bypass Permissions mode, Claude Code will not ask for your approval\n\
                       ❯ 1. No, exit\n\
                         2. Yes, I accept\n\
                       Enter to confirm · Esc to exit";
        assert_eq!(startup_question(warning, DIR_NAME), Some(("bypass", vec!["Down", "Enter"])));
        let on_yes = warning.replace("❯ 1. No", "1. No").replace("2. Yes", "❯ 2. Yes");
        assert_eq!(startup_question(&on_yes, DIR_NAME), Some(("bypass", vec!["Enter"])));
        // The prompt with bypass on is Claude ready, not a question.
        assert!(prompt_shown("❯ \n  ⏵⏵ bypass permissions on (shift+tab to cycle)"));
        assert_eq!(startup_question("❯ \n  ⏵⏵ bypass permissions on (shift+tab to cycle)", DIR_NAME), None);
    }

    #[test]
    fn new_sessions_bypass_permissions_unless_asked_with_them() {
        let body = |v: Value| v.as_object().unwrap().clone();
        assert!(wants_danger(&body(json!({"cwd": "/h/codebase/x"}))));
        assert!(wants_danger(&body(json!({"cwd": "/h/codebase/x", "danger": true}))));
        assert!(!wants_danger(&body(json!({"cwd": "/h/codebase/x", "danger": false}))));
    }

    #[test]
    fn the_instructions_cover_permissions_and_never_open_with_inverted_marks() {
        assert!(INSTRUCTIONS.contains("--con-permisos"));
        assert!(INSTRUCTIONS.contains("comandos auto responder"));
        assert!(INSTRUCTIONS.contains("espera su «sí»"));
        assert!(!INSTRUCTIONS.contains('¿') && !INSTRUCTIONS.contains('¡'));
    }

    /// Voice confirmation goes by risk, without undoing the bypass default.
    #[test]
    fn the_instructions_confirm_by_risk_and_keep_answers_short() {
        let section = INSTRUCTIONS
            .split("## Confirmar según el riesgo")
            .nth(1)
            .and_then(|rest| rest.split("\n## ").next())
            .expect("sección de riesgo");
        let flat = section.split_whitespace().collect::<Vec<_>>().join(" ");
        // Safe: say it in one sentence and do it.
        assert!(flat.contains("di en una frase qué vas a hacer y hazlo"), "{flat}");
        // Risky: every kind is named and waits for «sí».
        for risky in ["borrar", "publicar", "git push", "desplegar", "mandar mensajes a personas", "pagar"] {
            assert!(flat.contains(risky), "{risky}");
        }
        assert!(flat.contains("espera su «sí»"), "{flat}");
        let all = INSTRUCTIONS.split_whitespace().collect::<Vec<_>>().join(" ");
        assert!(all.contains("Una o dos frases por respuesta"));
        assert!(all.contains("empieza por su nombre"));
        assert!(all.contains("«Quieres la respuesta completa?»"));
        // Relaying another session's question: short numbered options, «repite», «cancela».
        assert!(all.contains("lee las opciones cortas con su número"));
        assert!(all.contains("«repite»") && all.contains("«cancela»"));
        // The «Permisos» section still says bypass by default, `--con-permisos` to opt out.
        assert!(all.contains("Las sesiones que abres con `nueva` también corren sin preguntas de permisos"));
    }

    #[test]
    fn a_new_session_opens_only_inside_the_projects_folder() {
        let home = std::env::temp_dir().join(format!("auto-new-{}", std::process::id()));
        std::fs::create_dir_all(home.join("codebase/acme/app")).unwrap();
        std::fs::create_dir_all(home.join("secret")).unwrap();
        let app = home.join("codebase/acme/app");
        assert_eq!(project_dir(&home, app.to_str().unwrap()), Some(std::fs::canonicalize(&app).unwrap()));
        assert_eq!(project_dir(&home, home.join("codebase").to_str().unwrap()), None);
        assert_eq!(project_dir(&home, home.join("secret").to_str().unwrap()), None);
        assert_eq!(project_dir(&home, home.join("codebase/acme/../../secret").to_str().unwrap()), None);
        assert_eq!(project_dir(&home, home.join("codebase/nope").to_str().unwrap()), None);
        let _ = std::fs::remove_dir_all(&home);
    }

    #[test]
    fn text_waits_for_claudes_prompt_and_a_shell_gets_nothing() {
        // What the llm.asm pane showed (1-dic-2026): the trust question answered
        // «No, exit», Claude gone, and zsh waiting.
        let gone = "Claude Code didn't start because this folder isn't trusted.\n\
                    Run claude again and choose Yes, or run it in another folder.\n\
                    ➜  llm.asm git:(main) \n";
        assert!(!prompt_shown(gone));
        assert!(!prompt_shown("❯ No, exit\n  Yes, I trust this folder\n Enter to confirm · Esc to cancel"));
        assert!(prompt_shown("❯ \n  ? for shortcuts"));
        assert!(prompt_shown("❯ \n  ⏵⏵ auto mode on (shift+tab to cycle)"));
        assert_eq!(
            not_started("llm.asm", last_line(gone)),
            "Claude Code no arrancó en llm.asm; no le escribí nada. La pantalla dice: ➜  llm.asm git:(main)"
        );
    }

    #[test]
    fn the_folder_is_trusted_in_every_account_so_claude_never_asks() {
        let home = std::env::temp_dir().join(format!("auto-trust-{}", std::process::id()));
        let dir = home.join(DIR);
        prepare(&dir).unwrap();
        let account = home.join(".claude-accounts/work");
        std::fs::create_dir_all(&account).unwrap();
        std::fs::write(account.join(".claude.json"), "{}").unwrap();
        // A lock folder next to the accounts is left alone.
        std::fs::create_dir_all(home.join(".claude-accounts/work.lock")).unwrap();
        trust(&dir, &home);
        let real = std::fs::canonicalize(&dir).unwrap().to_string_lossy().into_owned();
        for file in [home.join(".claude.json"), account.join(".claude.json")] {
            let config: Value = serde_json::from_str(&std::fs::read_to_string(&file).unwrap()).unwrap();
            assert_eq!(config["projects"][&real]["hasTrustDialogAccepted"], true, "{}", file.display());
        }
        assert!(!home.join(".claude-accounts/work.lock/.claude.json").exists());
        let _ = std::fs::remove_dir_all(&home);
    }
}
