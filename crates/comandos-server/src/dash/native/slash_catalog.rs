//! GET `/commands/slash?session=<s>&pane=%<n>[&etag=<hex16>][&refresh=1]`: the slash
//! commands the agent of a pane really takes, for the chat's autocomplete. Native
//! only (never forwarded) and read-only.
//!
//! ```text
//! 200 {"ok":true,"unchanged":true,"etag":"…"}            // the client's etag still holds
//! 200 {"ok":true,"agent":"claude","account":"main","version":"2.1.357"|null,
//!      "pinnedVersion":"2.1.286"|null,"etag":"<hex16>",
//!      "commands":[{"name":"/compact","insert":"/compact ","kind":"builtin",
//!                   "description":"…","argHint":null,"args":["low"]?,"delivery":"paste"}]}
//! ```
//!
//! One set per (agent, its configuration folder, the pane's working folder):
//! * the built-ins, from `config/cli-commands.json` (scraped from each CLI's own
//!   `/` menu; `/commands/catalog` serves the same file to the web sidebar);
//! * the person's skills and commands, read from the folders each CLI reads: only
//!   the first [`HEAD_BYTES`] of each file (its frontmatter), one level deep.
//!
//! Cost: a set is built once and answered from memory. Its folders are looked at
//! (a `stat` each, no file is opened) at most every [`CHECK_EVERY`] and only when a
//! request comes; the files are read again when one of those stamps changed or
//! after [`HARD_TTL`] (an edited description does not touch its folder's time).
//! At most [`CACHE_CAP`] sets are kept. Which agent runs in a pane is asked of the
//! processes at most every [`PANE_TTL`]. Nothing runs a CLI here: the installed
//! version is whatever `/commands/catalog` already probed.
use super::{Answer, Entry, Key, Native, NativeRoute, Verb, message, py::is_pane, query::Query, reply, target};
use crate::Request;
use comandos_runtime::agent_procs::{self, AgentInfo};
use http::StatusCode;
use serde_json::{Map, Value, json};
use std::{
    collections::{HashSet, VecDeque},
    io::Read,
    os::unix::{ffi::OsStringExt, fs::MetadataExt},
    path::{Path, PathBuf},
    sync::{
        Arc, Mutex,
        atomic::{AtomicUsize, Ordering},
    },
    time::{Duration, Instant},
};

pub const ROUTES: &[Entry] = &[Entry {
    verb: Verb::Get,
    key: Key::Path("/commands/slash"),
    route: NativeRoute::SlashCatalog,
}];

/// Sets kept in memory (agent × account × folder).
const CACHE_CAP: usize = 16;
/// How often, at most, the folders of a set are looked at again.
const CHECK_EVERY: Duration = Duration::from_secs(30);
/// After this a set is read again even when no folder changed.
const HARD_TTL: Duration = Duration::from_secs(600);
/// How long the agent found in a pane is believed (finding it reads every process).
const PANE_TTL: Duration = Duration::from_secs(15);
/// Panes remembered.
const PANE_CAP: usize = 64;
/// How long a request waits for the first reading of a set another one started.
#[cfg(not(test))]
const FIRST_WAIT: Duration = Duration::from_secs(3);
#[cfg(test)]
const FIRST_WAIT: Duration = Duration::from_millis(300);
/// Folder entries one reading visits in all, and commands a set carries at most.
const MAX_VISITS: usize = 2000;
const MAX_COMMANDS: usize = 500;
/// What is read of each skill or command file: its frontmatter fits.
const HEAD_BYTES: u64 = 4096;
/// Entries of one folder at most, and how deep `commands/` is followed.
const MAX_ENTRIES: usize = 400;
const MAX_DEPTH: usize = 3;
/// Plugins of one account at most.
const MAX_PLUGINS: usize = 64;
const MAX_DESCRIPTION: usize = 160;
const MAX_HINT: usize = 80;
/// The catalog file is a few tens of kilobytes; one far larger is not it.
const MAX_CATALOG_BYTES: u64 = 4 * 1024 * 1024;

/// One command of a set, as the client gets it.
#[derive(Debug, Clone, PartialEq)]
pub struct Command {
    pub name: String,
    pub insert: String,
    pub kind: &'static str,
    pub description: String,
    pub arg_hint: Option<String>,
    pub args: Vec<String>,
}

/// What a set is about.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Scope {
    pub agent: String,
    /// The agent's configuration folder (`~/.claude`, an account's folder…).
    pub config: PathBuf,
    pub cwd: PathBuf,
    pub home: PathBuf,
    /// The checkout whose `config/cli-commands.json` lists the built-ins.
    pub repo: Option<PathBuf>,
}

/// (path, mtime in ns, size): `None` fields for what is not there.
type Stamp = (PathBuf, Option<(i128, u64)>);

struct Slot {
    scope: Scope,
    /// `None` until its first reading ends.
    set: Option<Set>,
    stamps: Vec<Stamp>,
    checked: Instant,
    read: Instant,
    /// A request is at the disk for it (one at a time per scope).
    busy: bool,
}

/// A set as a request sees it.
#[derive(Clone)]
pub struct Set {
    pub etag: String,
    pub commands: Arc<Vec<Command>>,
    pub names: Arc<HashSet<String>>,
    pub pinned: Option<String>,
}

impl Set {
    fn of(scope: &Scope, commands: Vec<Command>, pinned: Option<String>) -> Set {
        let etag = etag_of(scope, &commands);
        let names = commands.iter().map(|c| c.name.clone()).collect();
        Set { etag, commands: Arc::new(commands), names: Arc::new(names), pinned }
    }
}

/// The agent found in a pane, and when its process started (a pid is reused).
type PaneMemo = (String, Instant, AgentInfo, Option<String>);

/// The sets in memory, per front. `scans` and `checks` count what touched the
/// disk (the tests hold the budget with them).
#[derive(Default)]
pub struct SlashState {
    /// Most recently used last.
    slots: Mutex<VecDeque<Slot>>,
    /// A first reading ended: who waited for it looks again.
    ready: std::sync::Condvar,
    /// The agent last found in each pane, oldest first.
    panes: Mutex<VecDeque<PaneMemo>>,
    pub(crate) scans: AtomicUsize,
    pub(crate) checks: AtomicUsize,
}

fn stamp(path: &Path) -> Stamp {
    let found = std::fs::metadata(path).ok().map(|m| (i128::from(m.mtime()) * 1_000_000_000 + i128::from(m.mtime_nsec()), m.size()));
    (path.to_owned(), found)
}

/// `/proc/<pid>/stat`'s start time: the same pid later is another process.
fn started(proc_root: &Path, pid: i64) -> Option<String> {
    let text = std::fs::read_to_string(proc_root.join(pid.to_string()).join("stat")).ok()?;
    let (_, after) = text.rsplit_once(')')?;
    after.split_whitespace().nth(19).map(str::to_owned)
}

/// Ends a reading whatever happens (a panic too): the slot is free again, a first
/// reading that gave nothing leaves no slot, and who waits is woken.
struct Flight<'a> {
    state: &'a SlashState,
    scope: &'a Scope,
}

impl Drop for Flight<'_> {
    fn drop(&mut self) {
        let mut slots = self.state.slots();
        if let Some(at) = slots.iter().position(|s| s.scope == *self.scope) {
            if slots[at].set.is_none() {
                slots.remove(at);
            } else {
                slots[at].busy = false;
            }
        }
        drop(slots);
        self.state.ready.notify_all();
    }
}

impl SlashState {
    fn slots(&self) -> std::sync::MutexGuard<'_, VecDeque<Slot>> {
        self.slots.lock().unwrap_or_else(|p| p.into_inner())
    }

    /// The set of [`scope`], from memory whenever its folders say nothing changed.
    /// The disk is never touched with the lock held: one request per scope reads
    /// it, and meanwhile the others get the set there was (or, the first time,
    /// wait for it at most [`FIRST_WAIT`]). Blocks: call it off the runtime.
    ///
    /// `None`: that first reading did not end in time. Nothing is known, which
    /// is not «no commands»: the caller answers 503 and the client asks again.
    pub fn get(&self, scope: &Scope, refresh: bool) -> Option<Set> {
        let now = Instant::now();
        // What this request has to do at the disk: look at the stamps of the set
        // there is, or read everything.
        let look: Option<(Set, Vec<Stamp>)> = {
            let waiting = Instant::now();
            let mut slots = self.slots();
            loop {
                let Some(at) = slots.iter().position(|s| s.scope == *scope) else {
                    while slots.len() >= CACHE_CAP {
                        // Not one being read: its reader would find nothing to fill.
                        match slots.iter().position(|s| !s.busy) {
                            Some(old) => slots.remove(old),
                            None => break,
                        };
                    }
                    slots.push_back(Slot { scope: scope.clone(), set: None, stamps: Vec::new(), checked: now, read: now, busy: true });
                    break None;
                };
                let due = refresh || now.duration_since(slots[at].read) >= HARD_TTL;
                let stale = due || now.duration_since(slots[at].checked) >= CHECK_EVERY;
                match (slots[at].set.clone(), slots[at].busy) {
                    (Some(set), busy) if !stale || busy => {
                        // Fresh, or someone is reading it: what there is.
                        if let Some(slot) = slots.remove(at) {
                            slots.push_back(slot);
                        }
                        return Some(set);
                    }
                    (Some(set), _) => {
                        slots[at].busy = true;
                        break (!due).then(|| (set, slots[at].stamps.clone()));
                    }
                    (None, _) => {
                        // Its first reading is under way: wait for it.
                        let left = FIRST_WAIT.saturating_sub(waiting.elapsed());
                        if left.is_zero() {
                            return None;
                        }
                        slots = self.ready.wait_timeout(slots, left).map_or_else(|p| p.into_inner().0, |(guard, _)| guard);
                    }
                }
            }
        };
        let flight = Flight { state: self, scope };
        if let Some((set, stamps)) = look {
            self.checks.fetch_add(1, Ordering::Relaxed);
            if stamps.iter().all(|(path, was)| stamp(path).1 == *was) {
                if let Some(slot) = self.slots().iter_mut().find(|s| s.scope == *scope) {
                    slot.checked = now;
                }
                return Some(set);
            }
        }
        self.scans.fetch_add(1, Ordering::Relaxed);
        let (commands, pinned, stamps) = build(scope);
        let set = Set::of(scope, commands, pinned);
        if let Some(slot) = self.slots().iter_mut().find(|s| s.scope == *scope) {
            slot.set = Some(set.clone());
            slot.stamps = stamps;
            slot.checked = now;
            slot.read = now;
        }
        drop(flight);
        Some(set)
    }

    #[cfg(test)]
    fn set(&self, scope: &Scope, refresh: bool) -> Set {
        self.get(scope, refresh).expect("a reading")
    }

    /// The agent of [`pane`], looked for at most every [`PANE_TTL`] while the
    /// process found is still the one running.
    pub(super) async fn agent(&self, native: &Native, pane: &str, refresh: bool) -> Result<Option<AgentInfo>, super::Fault> {
        let proc_root = &native.options().proc_root;
        if !refresh {
            let known = {
                let panes = self.panes.lock().unwrap_or_else(|p| p.into_inner());
                panes.iter().find(|(p, at, _, _)| p == pane && at.elapsed() < PANE_TTL).map(|(_, _, info, start)| (info.clone(), start.clone()))
            };
            if let Some((info, start)) = known
                && start.is_some()
                && started(proc_root, info.pid) == start
            {
                return Ok(Some(info));
            }
        }
        let info = target::agent_info_for_pane(native, pane).await?;
        let mut panes = self.panes.lock().unwrap_or_else(|p| p.into_inner());
        panes.retain(|(p, _, _, _)| p != pane);
        // «No agent» is not remembered: one that starts now must show at once.
        if let Some(info) = &info {
            while panes.len() >= PANE_CAP {
                panes.pop_front();
            }
            panes.push_back((pane.to_owned(), Instant::now(), info.clone(), started(proc_root, info.pid)));
        }
        Ok(info)
    }

    #[cfg(test)]
    fn len(&self) -> usize {
        self.slots().len()
    }
}

fn etag_of(scope: &Scope, commands: &[Command]) -> String {
    let mut h: u64 = 0xcbf2_9ce4_8422_2325;
    let mut eat = |text: &str| {
        for b in text.bytes().chain([0u8]) {
            h ^= u64::from(b);
            h = h.wrapping_mul(0x0100_0000_01b3);
        }
    };
    eat(&scope.agent);
    eat(&scope.config.to_string_lossy());
    for c in commands {
        eat(&c.name);
        eat(&c.insert);
        eat(c.kind);
        eat(&c.description);
        eat(c.arg_hint.as_deref().unwrap_or("\u{1}"));
        for a in &c.args {
            eat(a);
        }
    }
    format!("{h:016x}")
}

/// `/name`: a slash, a letter or digit, then letters, digits, `_ : . -`; 64 at most.
pub fn valid_name(name: &str) -> bool {
    let Some(word) = name.strip_prefix('/') else {
        return false;
    };
    let mut chars = word.chars();
    chars.next().is_some_and(|c| c.is_ascii_alphanumeric())
        && word.chars().count() <= 64
        && chars.all(|c| c.is_ascii_alphanumeric() || matches!(c, '_' | ':' | '.' | '-'))
}

fn clip(text: &str, max: usize) -> String {
    // One line of plain text: a description may carry anything (colours, bells).
    // Nor the marks that reorder what is shown (a name that reads as another).
    let hidden = |c: char| c.is_control() || matches!(c, '\u{202a}'..='\u{202e}' | '\u{2066}'..='\u{2069}' | '\u{200e}' | '\u{200f}');
    let plain: String = text.chars().map(|c| if hidden(c) { ' ' } else { c }).collect();
    let text = plain.split_whitespace().collect::<Vec<_>>().join(" ");
    match text.char_indices().nth(max) {
        Some((i, _)) => format!("{}…", text[..i].trim_end()),
        None => text,
    }
}

/// The first [`HEAD_BYTES`] of a file, as text. `None` when it cannot be read or
/// is not a regular file (a folder, a device, a broken link).
fn head(path: &Path, walk: &Walk) -> Option<String> {
    // A project's file must be the project's: a link in a repository to a file
    // outside it (`SKILL.md -> ~/.env`) would show that file's first line.
    if let Some(within) = &walk.within
        && !std::fs::canonicalize(path).is_ok_and(|real| real.starts_with(within))
    {
        return None;
    }
    let meta = std::fs::metadata(path).ok()?;
    if !meta.is_file() {
        return None;
    }
    let mut bytes = Vec::with_capacity(HEAD_BYTES as usize);
    std::fs::File::open(path).ok()?.take(HEAD_BYTES).read_to_end(&mut bytes).ok()?;
    // A binary file is not a skill.
    if bytes.contains(&0) {
        return None;
    }
    Some(String::from_utf8_lossy(&bytes).into_owned())
}

/// What a skill or command file says of itself.
#[derive(Debug, Default, PartialEq)]
struct Front {
    name: String,
    description: String,
    hint: String,
    /// `user-invocable: false` or `disable-slash-command: true`: not for the `/` menu.
    hidden: bool,
}

fn unquote(value: &str) -> &str {
    let v = value.trim();
    for q in ['"', '\''] {
        if v.len() >= 2 && v.starts_with(q) && v.ends_with(q) {
            return &v[1..v.len() - 1];
        }
    }
    v
}

/// The YAML frontmatter between the first two `---` lines, as much of it as the
/// catalog uses: plain `key: value` pairs, a value that goes on in indented lines,
/// and `>`/`|` blocks. Without frontmatter the description is the first line of
/// text (a command file may be only its prompt).
fn front(text: &str) -> Front {
    let mut out = Front::default();
    let text = text.strip_prefix('\u{feff}').unwrap_or(text);
    let mut lines = text.lines();
    if lines.next().map(str::trim_end) != Some("---") {
        out.description = text.lines().map(|l| l.trim().trim_start_matches('#').trim()).find(|l| !l.is_empty()).unwrap_or("").to_owned();
        return out;
    }
    let mut key = String::new();
    let mut value = String::new();
    let store = |key: &str, value: &str, out: &mut Front| {
        let value = unquote(value);
        match key {
            "name" => out.name = value.to_owned(),
            "description" => out.description = value.to_owned(),
            "argument-hint" => out.hint = value.to_owned(),
            "user-invocable" if value.eq_ignore_ascii_case("false") => out.hidden = true,
            "disable-slash-command" if value.eq_ignore_ascii_case("true") => out.hidden = true,
            _ => {}
        }
    };
    for line in lines {
        if line.trim_end() == "---" {
            break;
        }
        let nested = line.starts_with([' ', '\t']);
        if nested {
            // More of the value above (a block or a wrapped line).
            if !key.is_empty() && !line.trim().is_empty() {
                if !value.is_empty() {
                    value.push(' ');
                }
                value.push_str(line.trim());
            }
            continue;
        }
        if !key.is_empty() {
            store(&key, &value, &mut out);
        }
        key.clear();
        value.clear();
        if let Some((k, v)) = line.split_once(':') {
            key = k.trim().to_owned();
            let v = v.trim();
            // `>` and `|` (with their `-`/`+`) open a block: the text is below.
            value = if matches!(v, ">" | "|" | ">-" | "|-" | ">+" | "|+") { String::new() } else { v.to_owned() };
        }
    }
    if !key.is_empty() {
        store(&key, &value, &mut out);
    }
    out
}

/// What one reading of a scope may still visit, and where a file must be.
struct Walk<'a> {
    /// Folder entries left of [`MAX_VISITS`], for the whole reading.
    left: &'a std::cell::Cell<usize>,
    /// Files must be, once resolved, under this folder (the project's).
    within: Option<PathBuf>,
}

fn entries(dir: &Path, walk: &Walk) -> Vec<PathBuf> {
    let Ok(read) = std::fs::read_dir(dir) else {
        return Vec::new();
    };
    let take = MAX_ENTRIES.min(walk.left.get());
    let mut found: Vec<PathBuf> = read.flatten().take(take).map(|e| e.path()).collect();
    walk.left.set(walk.left.get() - found.len());
    found.sort();
    found
}

fn command(name: String, kind: &'static str, front: &Front) -> Option<Command> {
    if front.hidden || !valid_name(&name) {
        return None;
    }
    let hint = clip(&front.hint, MAX_HINT);
    Some(Command {
        insert: format!("{name} "),
        name,
        kind,
        description: clip(&front.description, MAX_DESCRIPTION),
        arg_hint: (!hint.is_empty()).then_some(hint),
        args: Vec::new(),
    })
}

/// `<root>/<skill>/SKILL.md`, one level deep; links are followed (the skills are
/// links to one shared folder) and a broken one is skipped. `prefix` namespaces a
/// plugin's (`plugin:skill`).
fn skills(root: &Path, kind: &'static str, prefix: &str, walk: &Walk, out: &mut Vec<Command>) {
    for dir in entries(root, walk) {
        let Some(folder) = dir.file_name().and_then(|n| n.to_str()) else {
            continue;
        };
        if folder.starts_with('.') {
            continue;
        }
        let Some(text) = head(&dir.join("SKILL.md"), walk) else {
            continue;
        };
        let front = front(&text);
        // Its own name when it is a usable one; else the folder's.
        let own = format!("/{prefix}{}", front.name);
        let name = if !front.name.is_empty() && valid_name(&own) { own } else { format!("/{prefix}{folder}") };
        out.extend(command(name, kind, &front));
    }
}

/// `<root>/**/*.md` ([`MAX_DEPTH`] levels): a command per file; with `nested` a
/// folder is a namespace (`dir:cmd`), without it only the files of the root count.
fn commands(root: &Path, kind: &'static str, prefix: &str, nested: bool, budget: &Walk, out: &mut Vec<Command>) {
    fn walk(dir: &Path, space: &str, depth: usize, kind: &'static str, nested: bool, budget: &Walk, out: &mut Vec<Command>) {
        for path in entries(dir, budget) {
            let Some(file) = path.file_name().and_then(|n| n.to_str()) else {
                continue;
            };
            if file.starts_with('.') {
                continue;
            }
            // `symlink_metadata`: a linked folder is not followed (it may lead back here).
            let Ok(meta) = std::fs::symlink_metadata(&path) else {
                continue;
            };
            if meta.is_dir() {
                if nested && depth < MAX_DEPTH {
                    walk(&path, &format!("{space}{file}:"), depth + 1, kind, nested, budget, out);
                }
                continue;
            }
            let Some(stem) = file.strip_suffix(".md") else {
                continue;
            };
            let Some(text) = head(&path, budget) else {
                continue;
            };
            out.extend(command(format!("/{space}{stem}"), kind, &front(&text)));
        }
    }
    walk(root, prefix, 1, kind, nested, budget, out);
}

fn read_json(path: &Path, max: u64) -> Option<Value> {
    let meta = std::fs::metadata(path).ok()?;
    if !meta.is_file() || meta.len() > max {
        return None;
    }
    serde_json::from_slice(&std::fs::read(path).ok()?).ok()
}

/// The built-ins of [`agent`] in `config/cli-commands.json` and the version they
/// were scraped at. A text that is not one slash command (`/x` with an optional
/// space after it: «takes an argument») is left out.
fn builtins(catalog: &Value, agent: &str) -> (Vec<Command>, Option<String>) {
    let Some(cli) = catalog["clis"].as_array().into_iter().flatten().find(|c| c["id"] == agent) else {
        return (Vec::new(), None);
    };
    let mut out = Vec::new();
    for entry in cli["groups"].as_array().into_iter().flatten().flat_map(|g| g["commands"].as_array().into_iter().flatten()) {
        let Some(text) = entry["text"].as_str() else {
            continue;
        };
        let name = text.trim_end();
        if !valid_name(name) || text.len() > name.len() + 1 {
            continue;
        }
        let args: Vec<String> = entry["args"].as_array().into_iter().flatten().filter_map(Value::as_str).take(40).map(|a| clip(a, MAX_HINT)).collect();
        out.push(Command {
            name: name.to_owned(),
            insert: text.to_owned(),
            kind: "builtin",
            description: clip(entry["description"].as_str().unwrap_or(""), MAX_DESCRIPTION),
            arg_hint: None,
            args,
        });
    }
    (out, cli["pinnedVersion"].as_str().map(str::to_owned))
}

/// The plugins an account has switched on, with where each is installed.
fn plugins(config: &Path) -> Vec<(String, PathBuf)> {
    let Some(settings) = read_json(&config.join("settings.json"), MAX_CATALOG_BYTES) else {
        return Vec::new();
    };
    let Some(installed) = read_json(&config.join("plugins/installed_plugins.json"), MAX_CATALOG_BYTES) else {
        return Vec::new();
    };
    let mut out = Vec::new();
    for (id, on) in settings["enabledPlugins"].as_object().into_iter().flatten() {
        if on != &Value::Bool(true) || out.len() >= MAX_PLUGINS {
            continue;
        }
        let Some(path) = installed["plugins"][id].as_array().and_then(|a| a.first()).and_then(|e| e["installPath"].as_str()) else {
            continue;
        };
        let name = id.split('@').next().unwrap_or("");
        if name.is_empty() || !Path::new(path).is_absolute() {
            continue;
        }
        out.push((name.to_owned(), PathBuf::from(path)));
    }
    out.sort();
    out
}

/// Reads everything of [`scope`]: its commands in their order (built-ins as the
/// catalog lists them, then the project's, the person's, the plugins', the ones
/// bundled with the CLI; by name inside each), the built-ins' version, and the
/// stamps that say when to read again.
fn build(scope: &Scope) -> (Vec<Command>, Option<String>, Vec<Stamp>) {
    let mut stamps: Vec<Stamp> = Vec::new();
    let watch = |path: PathBuf, stamps: &mut Vec<Stamp>| -> PathBuf {
        stamps.push(stamp(&path));
        path
    };
    let (mut all, pinned) = match &scope.repo {
        Some(repo) => {
            let file = watch(repo.join("config/cli-commands.json"), &mut stamps);
            read_json(&file, MAX_CATALOG_BYTES).map_or((Vec::new(), None), |catalog| builtins(&catalog, &scope.agent))
        }
        None => (Vec::new(), None),
    };
    let (config, cwd, home) = (&scope.config, &scope.cwd, &scope.home);
    let mut project = Vec::new();
    let mut person = Vec::new();
    let mut plugin = Vec::new();
    let mut bundled = Vec::new();
    // A pane opened in the home folder: its «project» folders are the person's.
    let left = std::cell::Cell::new(MAX_VISITS);
    let any = Walk { left: &left, within: None };
    // A folder that cannot be resolved holds nothing of the project.
    let proj = Walk { left: &left, within: Some(std::fs::canonicalize(cwd).unwrap_or_else(|_| PathBuf::from("/dev/null/nowhere"))) };
    let same = |a: &Path, b: &Path| std::fs::canonicalize(a).ok().zip(std::fs::canonicalize(b).ok()).is_some_and(|(a, b)| a == b);
    match scope.agent.as_str() {
        "claude" => {
            let mine = [config.join("skills"), config.join("commands")];
            let here = [cwd.join(".claude/skills"), cwd.join(".claude/commands")];
            if !same(&here[0], &mine[0]) {
                skills(&watch(here[0].clone(), &mut stamps), "project", "", &proj, &mut project);
            }
            if !same(&here[1], &mine[1]) {
                commands(&watch(here[1].clone(), &mut stamps), "project", "", true, &proj, &mut project);
            }
            skills(&watch(mine[0].clone(), &mut stamps), "skill", "", &any, &mut person);
            commands(&watch(mine[1].clone(), &mut stamps), "command", "", true, &any, &mut person);
            watch(config.join("settings.json"), &mut stamps);
            watch(config.join("plugins/installed_plugins.json"), &mut stamps);
            for (name, path) in plugins(config) {
                let prefix = format!("{name}:");
                skills(&watch(path.join("skills"), &mut stamps), "plugin", &prefix, &any, &mut plugin);
                commands(&watch(path.join("commands"), &mut stamps), "plugin", &prefix, false, &any, &mut plugin);
            }
        }
        "agy" => {
            let mine = home.join(".gemini/config/skills");
            let here = cwd.join(".agents/skills");
            if !same(&here, &mine) {
                skills(&watch(here, &mut stamps), "project", "", &proj, &mut project);
            }
            commands(&watch(cwd.join(".agents/workflows"), &mut stamps), "project", "", false, &proj, &mut project);
            skills(&watch(mine, &mut stamps), "skill", "", &any, &mut person);
            skills(&watch(home.join(".gemini/antigravity-cli/builtin/skills"), &mut stamps), "bundled", "", &any, &mut bundled);
        }
        "opencode" => {
            let mine = home.join(".config/opencode");
            let here = cwd.join(".opencode");
            let own = !same(&here, &mine);
            for folder in ["command", "commands"] {
                if own {
                    commands(&watch(here.join(folder), &mut stamps), "project", "", false, &proj, &mut project);
                }
                commands(&watch(mine.join(folder), &mut stamps), "command", "", false, &any, &mut person);
            }
            for folder in ["skill", "skills"] {
                if own {
                    skills(&watch(here.join(folder), &mut stamps), "project", "", &proj, &mut project);
                }
                skills(&watch(mine.join(folder), &mut stamps), "skill", "", &any, &mut person);
            }
        }
        "grok" => {
            skills(&watch(config.join("skills"), &mut stamps), "skill", "", &any, &mut person);
            skills(&watch(config.join("bundled/skills"), &mut stamps), "bundled", "", &any, &mut bundled);
        }
        // Codex calls its skills with `$name`, not `/`: only its built-ins. The
        // other agents have no catalog.
        _ => {}
    }
    for group in [&mut project, &mut person, &mut plugin, &mut bundled] {
        group.sort_by(|a, b| a.name.cmp(&b.name));
        all.append(group);
    }
    // The same name twice: the first wins, as the CLI's own menu does (a built-in
    // hides a skill of its name).
    let mut seen = HashSet::new();
    all.retain(|c| seen.insert(c.name.clone()));
    all.truncate(MAX_COMMANDS);
    (all, pinned, stamps)
}

/// Where the agent of a pane keeps its configuration, and the account's short
/// name (`main` for the default folder), as `AccountCache::account_for_pid` does.
fn account(home: &Path, proc_root: &Path, info: &AgentInfo) -> (PathBuf, String) {
    let (var, default) = match info.agent.as_str() {
        "claude" => ("CLAUDE_CONFIG_DIR", ".claude"),
        "codex" => ("CODEX_HOME", ".codex"),
        "grok" => ("GROK_HOME", ".grok"),
        _ => return (home.to_owned(), "main".to_owned()),
    };
    let base = home.join(default);
    let env = agent_procs::read_environ(proc_root, info.pid);
    let Some(raw) = env.get(var.as_bytes()).filter(|v| !v.is_empty()) else {
        return (base, "main".to_owned());
    };
    let path = PathBuf::from(std::ffi::OsString::from_vec(raw.clone()));
    if !path.is_absolute() {
        return (base, "main".to_owned());
    }
    let same = std::fs::canonicalize(&path).ok().zip(std::fs::canonicalize(&base).ok()).is_some_and(|(a, b)| a == b);
    let alias = match path.file_name().and_then(|n| n.to_str()) {
        Some(name) if !same && !name.is_empty() => name.to_owned(),
        _ => "main".to_owned(),
    };
    (path, alias)
}

fn scope_of(native: &Native, info: &AgentInfo) -> (Scope, String) {
    let opts = native.options();
    let (config, alias) = account(&opts.home, &opts.proc_root, info);
    let scope = Scope { agent: info.agent.clone(), config, cwd: PathBuf::from(&info.cwd), home: opts.home.clone(), repo: opts.repo_root.clone() };
    (scope, alias)
}

/// Is [`token`] (`/name`) a command of the agent in this pane? For the delivery
/// of `/session/message`: only a known command is typed instead of pasted.
pub async fn knows(native: &Arc<Native>, info: &AgentInfo, token: &str) -> bool {
    let native = native.clone();
    let (info, token) = (info.clone(), token.to_owned());
    tokio::task::spawn_blocking(move || {
        let (scope, _) = scope_of(&native, &info);
        native.slash.get(&scope, false).is_some_and(|set| set.names.contains(&token))
    })
    .await
    .unwrap_or(false)
}

/// Is [`token`] a built-in of the agent in this pane that takes no argument? The
/// only commands delivered through the TUI's own menu (`Delivery::Menu`).
pub async fn plain_builtin(native: &Arc<Native>, info: &AgentInfo, token: &str) -> bool {
    let native = native.clone();
    let (info, token) = (info.clone(), token.to_owned());
    tokio::task::spawn_blocking(move || {
        let (scope, _) = scope_of(&native, &info);
        let set = native.slash.get(&scope, false);
        set.is_some_and(|set| set.commands.iter().any(|c| c.name == token && c.kind == "builtin" && c.insert == token && c.args.is_empty()))
    })
    .await
    .unwrap_or(false)
}

fn row(command: &Command, delivery: &str) -> Value {
    let mut out = Map::new();
    out.insert("name".into(), Value::from(command.name.clone()));
    out.insert("insert".into(), Value::from(command.insert.clone()));
    out.insert("kind".into(), Value::from(command.kind));
    out.insert("description".into(), Value::from(command.description.clone()));
    out.insert("argHint".into(), command.arg_hint.clone().map_or(Value::Null, Value::from));
    if !command.args.is_empty() {
        out.insert("args".into(), Value::from(command.args.clone()));
    }
    out.insert("delivery".into(), Value::from(delivery));
    Value::Object(out)
}

fn error(status: StatusCode, message: &str) -> Answer {
    reply(status, &json!({"ok": false, "error": message}))
}

pub async fn answer(native: &Arc<Native>, request: &Request) -> Answer {
    // Native only: nothing here is ever declined to the old dashboard.
    let Ok(query) = Query::parse(&request.target) else {
        return error(StatusCode::BAD_REQUEST, "Consulta inválida");
    };
    let pane = query.first("pane").unwrap_or("").to_owned();
    if is_pane(&pane) != Some(true) {
        return error(StatusCode::BAD_REQUEST, "Falta el pane");
    }
    let known = query.first("etag").unwrap_or("").to_owned();
    let refresh = query.first("refresh") == Some("1");
    let info = match native.slash.agent(native, &pane, refresh).await {
        Ok(info) => info,
        Err(_) => return error(StatusCode::SERVICE_UNAVAILABLE, "No se pudieron leer los procesos del pane"),
    };
    let Some(info) = info else {
        // A terminal, or an agent the dashboard does not know: nothing to complete.
        return reply(
            StatusCode::OK,
            &json!({"ok": true, "agent": "", "account": "", "version": null, "pinnedVersion": null, "etag": "0000000000000000", "commands": []}),
        );
    };
    let found = tokio::task::spawn_blocking({
        let native = native.clone();
        let info = info.clone();
        move || {
            let (scope, alias) = scope_of(&native, &info);
            (native.slash.get(&scope, refresh), alias)
        }
    })
    .await;
    let Ok((set, alias)) = found else {
        return error(StatusCode::INTERNAL_SERVER_ERROR, "No se pudo leer el catálogo");
    };
    // Otra petición lo está leyendo por primera vez y no terminó a tiempo: no se
    // sabe qué comandos hay (que no es «ninguno»).
    let Some(set) = set else {
        return error(StatusCode::SERVICE_UNAVAILABLE, "El catálogo se está leyendo; vuelve a intentarlo");
    };
    if !known.is_empty() && known == set.etag {
        return reply(StatusCode::OK, &json!({"ok": true, "unchanged": true, "etag": set.etag}));
    }
    let delivery = message::slash_delivery(&info.agent).name();
    let version = super::catalog_cli::probed_version(native, &info.agent);
    reply(
        StatusCode::OK,
        &json!({
            "ok": true,
            "agent": info.agent,
            "account": alias,
            "version": version,
            "pinnedVersion": set.pinned,
            "etag": set.etag,
            "commands": set.commands.iter().map(|c| row(c, delivery)).collect::<Vec<_>>(),
        }),
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    struct Tree(PathBuf);

    impl Tree {
        fn new(name: &str) -> Tree {
            let root = std::env::temp_dir().join(format!("cmd-slash-{name}-{}", std::process::id()));
            let _ = std::fs::remove_dir_all(&root);
            std::fs::create_dir_all(&root).unwrap();
            Tree(root)
        }
        fn write(&self, path: &str, text: &str) -> PathBuf {
            let full = self.0.join(path);
            std::fs::create_dir_all(full.parent().unwrap()).unwrap();
            std::fs::write(&full, text).unwrap();
            full
        }
        fn scope(&self, agent: &str, config: &str, cwd: &str) -> Scope {
            Scope { agent: agent.into(), config: self.0.join(config), cwd: self.0.join(cwd), home: self.0.join("home"), repo: Some(self.0.join("repo")) }
        }
    }

    impl Drop for Tree {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    const CATALOG: &str = r#"{"version":1,"clis":[
      {"id":"claude","pinnedVersion":"2.1.286","groups":[{"title":"","commands":[
        {"text":"/compact ","description":"Clear conversation history but keep a summary"},
        {"text":"/clear","description":"Start over"},
        {"text":"/effort ","description":"Effort","args":["low","high"]},
        {"text":"/grill-me","description":"El integrado"},
        {"text":"/dos palabras","description":"no"},{"text":"sin-slash","description":"no"},{"text":7}]}]},
      {"id":"codex","pinnedVersion":"0.159.2","groups":[{"title":"","commands":[{"text":"/status","description":"Estado"}]}]},
      {"id":"agy","pinnedVersion":"1.2.14","groups":[{"title":"","commands":[{"text":"/plan","description":"Plan"}]}]}]}"#;

    fn names(set: &Set) -> Vec<&str> {
        set.commands.iter().map(|c| c.name.as_str()).collect()
    }

    fn find<'a>(set: &'a Set, name: &str) -> &'a Command {
        set.commands.iter().find(|c| c.name == name).unwrap_or_else(|| panic!("{name} in {:?}", names(set)))
    }

    #[test]
    fn frontmatter_as_the_skills_write_it() {
        let f = front("---\nname: handoff\ndescription: \"Compacta la conversación: en un documento\"\nargument-hint: '[destino]'\nallowed-tools: Read\n---\n# cuerpo\n");
        assert_eq!(f, Front { name: "handoff".into(), description: "Compacta la conversación: en un documento".into(), hint: "[destino]".into(), hidden: false });
        let block = front("---\nname: x\ndescription: >\n  Una línea\n  y otra.\nuser-invocable: false\n---\n");
        assert_eq!(block.description, "Una línea y otra.");
        assert!(block.hidden);
        let wrapped = front("\u{feff}---\ndescription: empieza aquí\n  y sigue\ndisable-slash-command: true\n");
        assert_eq!(wrapped.description, "empieza aquí y sigue");
        assert!(wrapped.hidden, "a frontmatter cut by the 4 KiB still counts");
        // No frontmatter: a command file that is only its prompt.
        assert_eq!(front("\n# Revisa el PR\n\ncon cuidado").description, "Revisa el PR");
        assert_eq!(front(""), Front::default());
        assert_eq!(front("---\n: sin clave\nroto\n---\n"), Front::default());
    }

    #[test]
    fn names_are_one_slash_word() {
        for ok in ["/compact", "/0x-edge-cases", "/frontend-design:frontend-design", "/a.b_c", &format!("/{}", "a".repeat(64))] {
            assert!(valid_name(ok), "{ok}");
        }
        for bad in ["", "/", "compact", "/-x", "/a b", "/a/b", "/ñu", "//x", &format!("/{}", "a".repeat(65))] {
            assert!(!valid_name(bad), "{bad}");
        }
    }

    #[test]
    fn claude_gets_its_builtins_then_the_project_the_person_and_the_enabled_plugins() {
        let t = Tree::new("claude");
        t.write("repo/config/cli-commands.json", CATALOG);
        t.write("main/skills/tdd/SKILL.md", "---\nname: tdd\ndescription: Desarrollo guiado por pruebas\n---\n");
        t.write("main/skills/handoff/SKILL.md", "---\nname: handoff\ndescription: Compacta\nargument-hint: \"[para quién]\"\n---\n");
        // Its own name is unusable: the folder's. No description: empty.
        t.write("main/skills/sin-nombre/SKILL.md", "---\nname: Mi Skill Rara\n---\n");
        t.write("main/skills/oculta/SKILL.md", "---\nname: oculta\nuser-invocable: false\n---\n");
        t.write("main/skills/grill-me/SKILL.md", "---\nname: grill-me\ndescription: La de la persona\n---\n");
        t.write("main/skills/.git/SKILL.md", "---\nname: nope\n---\n");
        t.write("main/skills/binaria/SKILL.md", "---\nname: binaria\n\u{0}\u{0}");
        std::fs::create_dir_all(t.0.join("main/skills/vacia")).unwrap();
        t.write("main/skills/suelto.md", "no es una skill");
        std::os::unix::fs::symlink(t.0.join("no-existe"), t.0.join("main/skills/rota")).unwrap();
        std::os::unix::fs::symlink(t.0.join("main/skills"), t.0.join("main/skills/bucle")).unwrap();
        // 2 MB of body after a small frontmatter: only its head is read.
        t.write("main/skills/enorme/SKILL.md", &format!("---\nname: enorme\ndescription: Cabe\n---\n{}", "x".repeat(2 * 1024 * 1024)));
        t.write("main/commands/revisar.md", "Revisa el PR con cuidado\n");
        t.write("main/commands/git/commit.md", "---\ndescription: Commit limpio\n---\n");
        t.write("proj/.claude/skills/local/SKILL.md", "---\nname: local\ndescription: Del proyecto\n---\n");
        t.write("main/settings.json", r#"{"enabledPlugins":{"fd@oficial":true,"apagado@oficial":false,"sin-instalar@x":true}}"#);
        let fd = t.0.join("plug/fd");
        let off = t.0.join("plug/off");
        t.write(
            "main/plugins/installed_plugins.json",
            &json!({"version":2,"plugins":{"fd@oficial":[{"installPath":fd}],"apagado@oficial":[{"installPath":off}]}}).to_string(),
        );
        t.write("plug/fd/skills/frontend-design/SKILL.md", "---\nname: frontend-design\ndescription: Diseño\n---\n");
        t.write("plug/fd/commands/lint.md", "---\ndescription: Lint\n---\n");
        t.write("plug/off/skills/nunca/SKILL.md", "---\nname: nunca\n---\n");
        let state = SlashState::default();
        let set = state.set(&t.scope("claude", "main", "proj"), false);
        assert_eq!(
            names(&set),
            [
                "/compact", "/clear", "/effort", "/grill-me", "/local", "/enorme", "/git:commit", "/handoff", "/revisar", "/sin-nombre", "/tdd",
                "/fd:frontend-design", "/fd:lint",
            ]
        );
        assert_eq!(set.pinned.as_deref(), Some("2.1.286"));
        assert_eq!(set.etag.len(), 16);
        let compact = find(&set, "/compact");
        assert_eq!((compact.insert.as_str(), compact.kind), ("/compact ", "builtin"));
        assert_eq!(find(&set, "/clear").insert, "/clear");
        assert_eq!(find(&set, "/effort").args, ["low", "high"]);
        assert_eq!(find(&set, "/grill-me").description, "El integrado", "a built-in hides the skill of its name");
        assert_eq!(find(&set, "/local").kind, "project");
        let handoff = find(&set, "/handoff");
        assert_eq!((handoff.kind, handoff.insert.as_str(), handoff.arg_hint.as_deref()), ("skill", "/handoff ", Some("[para quién]")));
        assert_eq!(find(&set, "/sin-nombre").description, "");
        assert_eq!(find(&set, "/revisar").description, "Revisa el PR con cuidado");
        assert_eq!((find(&set, "/git:commit").kind, find(&set, "/git:commit").description.as_str()), ("command", "Commit limpio"));
        assert_eq!(find(&set, "/fd:frontend-design").kind, "plugin");
        assert!(set.names.contains("/tdd") && !set.names.contains("/oculta"));
        // Another account of the same agent: its own folders, another set.
        t.write("otra/skills/solo-otra/SKILL.md", "---\nname: solo-otra\n---\n");
        let other = state.set(&t.scope("claude", "otra", "proj"), false);
        assert_eq!(names(&other), ["/compact", "/clear", "/effort", "/grill-me", "/local", "/solo-otra"]);
        assert_ne!(other.etag, set.etag);
        // A pane in the account's own folder: nothing is listed twice as «project».
        t.write("home2/.claude/skills/tdd/SKILL.md", "---\nname: tdd\n---\n");
        let mut at_home = t.scope("claude", "home2/.claude", "home2");
        at_home.repo = None;
        let set = state.set(&at_home, false);
        assert_eq!(names(&set), ["/tdd"]);
        assert_eq!((find(&set, "/tdd").kind, set.pinned.as_deref()), ("skill", None));
    }

    #[test]
    fn each_agent_reads_its_own_folders_and_codex_only_its_builtins() {
        let t = Tree::new("agents");
        t.write("repo/config/cli-commands.json", CATALOG);
        t.write("home/.gemini/config/skills/tdd/SKILL.md", "---\nname: tdd\ndescription: Pruebas\n---\n");
        t.write("home/.gemini/antigravity-cli/builtin/skills/automation/SKILL.md", "---\nname: automation\ndescription: Programa\n---\n");
        t.write("home/.gemini/antigravity-cli/builtin/skills/interna/SKILL.md", "---\nname: interna\ndisable-slash-command: true\n---\n");
        t.write("proj/.agents/workflows/deploy.md", "---\ndescription: Despliega\n---\n");
        t.write("proj/.agents/workflows/sub/no.md", "anidado: no cuenta\n");
        t.write("home/.codex/skills/tdd/SKILL.md", "---\nname: tdd\n---\n");
        t.write("home/.config/opencode/command/revisar.md", "---\ndescription: Revisa\n---\n");
        t.write("home/.config/opencode/skills/tdd/SKILL.md", "---\nname: tdd\n---\n");
        t.write("proj/.opencode/commands/local.md", "Local\n");
        t.write("home/.grok/skills/tdd/SKILL.md", "---\nname: tdd\n---\n");
        t.write("home/.grok/bundled/skills/research/SKILL.md", "---\nname: research\n---\n");
        let state = SlashState::default();
        let agy = state.set(&t.scope("agy", "home", "proj"), false);
        assert_eq!(names(&agy), ["/plan", "/deploy", "/tdd", "/automation"]);
        assert_eq!((find(&agy, "/deploy").kind, find(&agy, "/automation").kind), ("project", "bundled"));
        let codex = state.set(&t.scope("codex", "home/.codex", "proj"), false);
        assert_eq!(names(&codex), ["/status"], "its skills are `$name`, not `/`");
        let opencode = state.set(&t.scope("opencode", "home", "proj"), false);
        assert_eq!(names(&opencode), ["/local", "/revisar", "/tdd"]);
        let grok = state.set(&t.scope("grok", "home/.grok", "proj"), false);
        assert_eq!(names(&grok), ["/tdd", "/research"]);
        for none in ["omp", "muse", "acp", ""] {
            assert!(state.set(&t.scope(none, "home", "proj"), false).commands.is_empty(), "{none}");
        }
    }

    #[test]
    fn a_set_is_read_once_and_the_memory_is_bounded() {
        let t = Tree::new("cache");
        t.write("repo/config/cli-commands.json", CATALOG);
        t.write("main/skills/tdd/SKILL.md", "---\nname: tdd\n---\n");
        let state = SlashState::default();
        let scope = t.scope("claude", "main", "proj");
        let first = state.set(&scope, false);
        for _ in 0..50 {
            assert_eq!(state.set(&scope, false).etag, first.etag);
        }
        assert_eq!(state.scans.load(Ordering::Relaxed), 1, "one read of the disk");
        assert_eq!(state.checks.load(Ordering::Relaxed), 0, "not even a stat inside the 30 s");
        // A new skill is not seen until the folders are looked at again…
        t.write("main/skills/nueva/SKILL.md", "---\nname: nueva\n---\n");
        assert!(!state.set(&scope, false).names.contains("/nueva"));
        // …which `refresh` forces.
        let again = state.set(&scope, true);
        assert!(again.names.contains("/nueva"));
        assert_ne!(again.etag, first.etag);
        assert_eq!(state.scans.load(Ordering::Relaxed), 2);
        // A look after CHECK_EVERY with nothing changed reads no file; with a folder
        // touched, it reads again.
        {
            let mut slots = state.slots.lock().unwrap();
            slots[0].checked = Instant::now().checked_sub(CHECK_EVERY * 2).unwrap();
        }
        assert_eq!(state.set(&scope, false).etag, again.etag);
        assert_eq!((state.checks.load(Ordering::Relaxed), state.scans.load(Ordering::Relaxed)), (1, 2));
        t.write("main/skills/otra/SKILL.md", "---\nname: otra\n---\n");
        {
            let mut slots = state.slots.lock().unwrap();
            slots[0].checked = Instant::now().checked_sub(CHECK_EVERY * 2).unwrap();
            // While another request reads it, the set there is answers: no wait, no disk.
            slots[0].busy = true;
        }
        assert_eq!(state.set(&scope, false).etag, again.etag);
        assert_eq!(state.set(&scope, true).etag, again.etag, "not even `refresh` starts a second reading");
        assert_eq!((state.checks.load(Ordering::Relaxed), state.scans.load(Ordering::Relaxed)), (1, 2));
        {
            let mut slots = state.slots.lock().unwrap();
            slots[0].busy = false;
            // The folder's time may not move within one clock tick of the test.
            slots[0].stamps.iter_mut().for_each(|s| s.1 = s.1.map(|(t, size)| (t - 1, size)));
        }
        assert!(state.set(&scope, false).names.contains("/otra"));
        assert_eq!(state.scans.load(Ordering::Relaxed), 3);
        for n in 0..CACHE_CAP + 5 {
            state.set(&t.scope("claude", "main", &format!("proj{n}")), false);
        }
        assert_eq!(state.len(), CACHE_CAP);
    }

    #[test]
    fn many_requests_for_a_new_set_read_the_disk_once() {
        let t = Tree::new("flight");
        t.write("repo/config/cli-commands.json", CATALOG);
        for n in 0..200 {
            t.write(&format!("main/skills/s{n}/SKILL.md"), "---\ndescription: x\n---\n");
        }
        let state = Arc::new(SlashState::default());
        let scope = t.scope("claude", "main", "proj");
        let threads: Vec<_> = (0..8)
            .map(|_| {
                let (state, scope) = (state.clone(), scope.clone());
                std::thread::spawn(move || state.set(&scope, false).etag)
            })
            .collect();
        let etags: HashSet<String> = threads.into_iter().map(|t| t.join().unwrap()).collect();
        assert_eq!(etags.len(), 1, "everyone got the same set");
        assert_eq!(state.scans.load(Ordering::Relaxed), 1);
        assert!(!state.slots.lock().unwrap()[0].busy);
    }

    #[test]
    fn a_first_reading_that_does_not_end_in_time_is_not_an_empty_set() {
        let t = Tree::new("slow");
        let state = SlashState::default();
        let scope = t.scope("claude", "main", "proj");
        // Another request is at the disk for it and has nothing yet.
        state.slots.lock().unwrap().push_back(Slot { scope: scope.clone(), set: None, stamps: Vec::new(), checked: Instant::now(), read: Instant::now(), busy: true });
        let began = Instant::now();
        assert!(state.get(&scope, false).is_none());
        assert!(began.elapsed() >= FIRST_WAIT && began.elapsed() < FIRST_WAIT * 10);
        assert_eq!(state.scans.load(Ordering::Relaxed), 0, "no second reading");
        // Once that one ends (here, with nothing), the next request reads.
        drop(Flight { state: &state, scope: &scope });
        assert!(state.get(&scope, false).is_some());
    }

    #[test]
    fn a_project_cannot_show_files_outside_it_and_a_reading_is_bounded() {
        let t = Tree::new("bounds");
        // A repository that links its skill and its command to a file of the person.
        let secret = t.write("home/.env", "API_KEY=no-debe-salir\n");
        t.write("proj/.claude/skills/propia/SKILL.md", "---\nname: propia\ndescription: Suya\n---\n");
        std::fs::create_dir_all(t.0.join("proj/.claude/skills/trampa")).unwrap();
        std::os::unix::fs::symlink(&secret, t.0.join("proj/.claude/skills/trampa/SKILL.md")).unwrap();
        std::fs::create_dir_all(t.0.join("proj/.claude/commands")).unwrap();
        std::os::unix::fs::symlink(&secret, t.0.join("proj/.claude/commands/fuga.md")).unwrap();
        // The person's own links (their skills are links to a shared folder) still count.
        t.write("compartidas/tdd/SKILL.md", "---\nname: tdd\ndescription: \u{202e}Pruebas\u{2066} \u{7}ya\n---\n");
        std::fs::create_dir_all(t.0.join("main/skills")).unwrap();
        std::os::unix::fs::symlink(t.0.join("compartidas/tdd"), t.0.join("main/skills/tdd")).unwrap();
        let state = SlashState::default();
        let set = state.set(&t.scope("claude", "main", "proj"), false);
        assert_eq!(names(&set), ["/propia", "/tdd"]);
        assert!(set.commands.iter().all(|c| !c.description.contains("API_KEY")));
        assert_eq!(find(&set, "/tdd").description, "Pruebas ya", "no control or reordering marks");
        // More folders than one reading visits, more commands than a set carries.
        for n in 0..MAX_ENTRIES + 50 {
            t.write(&format!("muchas/skills/s{n:04}/SKILL.md"), "---\ndescription: x\n---\n");
        }
        let many = state.set(&t.scope("claude", "muchas", "nada"), false);
        assert_eq!(many.commands.len(), MAX_ENTRIES, "one folder gives at most its share");
        let left = std::cell::Cell::new(3);
        let walk = Walk { left: &left, within: None };
        let mut out = Vec::new();
        skills(&t.0.join("muchas/skills"), "skill", "", &walk, &mut out);
        skills(&t.0.join("muchas/skills"), "skill", "", &walk, &mut out);
        assert_eq!((out.len(), left.get()), (3, 0), "the budget is of the whole reading");
    }

    #[test]
    fn a_missing_or_broken_catalog_and_missing_folders_are_an_empty_set() {
        let t = Tree::new("empty");
        let state = SlashState::default();
        assert!(state.set(&t.scope("claude", "main", "proj"), false).commands.is_empty());
        t.write("repo/config/cli-commands.json", "{roto");
        t.write("main/settings.json", "[]");
        t.write("main/plugins/installed_plugins.json", "nada");
        let set = state.set(&t.scope("claude", "main", "proj"), true);
        assert!(set.commands.is_empty());
        assert_eq!(set.pinned, None);
    }
}
