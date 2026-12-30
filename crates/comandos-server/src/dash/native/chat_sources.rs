//! Where the chat of each agent lives and how to read it. Claude Code and Codex
//! keep one JSONL per conversation (`chat.rs`); Oh My Pi too, under
//! `~/.omp/agent/sessions/<folder>/`; OpenCode keeps every session in one SQLite
//! base; Antigravity keeps one SQLite base per conversation with protobuf steps.
#[cfg(test)]
use super::chat::{MAX_MESSAGES, group};
use super::chat::{Backward, Line, Page, clip, collect, cursor, noise, normalize_epoch_ms, source_key, tool_line};
use comandos_store::usage_import::{Pb, pb_fields};
use rusqlite::{Connection, OpenFlags, params};
use serde_json::{Map, Value};
use std::{
    os::unix::fs::MetadataExt,
    path::{Path, PathBuf},
    time::SystemTime,
};

/// What the chat reads for a pane.
#[derive(Debug, Clone, PartialEq)]
pub enum Source {
    /// A JSONL transcript (Claude Code, Codex, Oh My Pi, Muse Code).
    File(String),
    /// One session of OpenCode's base.
    OpenCode { db: String, session: String },
    /// One Antigravity conversation.
    Agy(String),
}

impl Source {
    /// How the path cache keeps it.
    pub fn key(&self) -> String {
        match self {
            Source::File(path) => path.clone(),
            Source::OpenCode { db, session } => format!("opencode:{session}:{db}"),
            Source::Agy(db) => format!("agy:{db}"),
        }
    }

    pub fn from_key(key: &str) -> Source {
        if let Some(rest) = key.strip_prefix("opencode:")
            && let Some((session, db)) = rest.split_once(':')
        {
            return Source::OpenCode { db: db.to_owned(), session: session.to_owned() };
        }
        match key.strip_prefix("agy:") {
            Some(db) => Source::Agy(db.to_owned()),
            None => Source::File(key.to_owned()),
        }
    }

    fn files(&self) -> Vec<PathBuf> {
        match self {
            Source::File(path) => vec![PathBuf::from(path)],
            Source::OpenCode { db, .. } | Source::Agy(db) => vec![PathBuf::from(db), PathBuf::from(format!("{db}-wal"))],
        }
    }

    /// The token that changes when the conversation moves, and the seconds since it
    /// last did (clients show «working» while it is fresh). `None` when it is gone.
    pub fn stamp(&self) -> Option<(String, u64)> {
        let mut token = match self {
            Source::OpenCode { session, .. } => session.clone(),
            _ => String::new(),
        };
        let mut newest: Option<SystemTime> = None;
        for (i, path) in self.files().iter().enumerate() {
            let Ok(meta) = std::fs::metadata(path) else {
                if i == 0 {
                    return None;
                }
                continue;
            };
            token.push_str(&format!(":{}:{}:{}:{}", meta.ino(), meta.len(), meta.mtime(), meta.mtime_nsec()));
            if let Ok(at) = meta.modified() {
                newest = Some(newest.map_or(at, |n| n.max(at)));
            }
        }
        let age = newest.and_then(|m| m.elapsed().ok()).map_or(0, |d| d.as_secs());
        Some((token.trim_start_matches(':').to_owned(), age))
    }
}

/// Where a live Oh My Pi, OpenCode or Antigravity keeps the conversation the pane
/// shows. `snapshot` is the pane's inspection (`agent`, `processPid`, `resume_id`,
/// `transcriptPath`).
pub fn locate(home: &Path, proc_root: &Path, snapshot: &Map<String, Value>) -> Option<Source> {
    let agent = snapshot.get("agent").and_then(Value::as_str).unwrap_or("");
    let text = |k: &str| snapshot.get(k).and_then(Value::as_str).filter(|s| !s.is_empty()).map(str::to_owned);
    let cwd = || {
        let pid = snapshot.get("processPid").and_then(Value::as_i64)?;
        #[cfg(target_os = "macos")]
        if proc_root == Path::new("/proc") && pid > 0 {
            let out = std::process::Command::new("/usr/sbin/lsof")
                .args(["-a", "-d", "cwd", "-p", &pid.to_string(), "-Fn"])
                .output()
                .ok()?;
            if out.status.success() {
                return String::from_utf8_lossy(&out.stdout)
                    .lines()
                    .find_map(|l| l.strip_prefix('n'))
                    .map(PathBuf::from)
                    .filter(|p| p.is_absolute());
            }
            return None;
        }
        std::fs::read_link(proc_root.join(pid.to_string()).join("cwd")).ok()
    };
    match agent {
        "omp" => omp_session(home, &cwd()?, text("resume_id").as_deref()).map(Source::File),
        "muse" => {
            let pid = snapshot.get("processPid").and_then(Value::as_i64).unwrap_or(0);
            muse_session(home, &cwd()?, pid, text("resume_id").as_deref()).map(Source::File)
        }
        "opencode" => {
            let db = home.join(".local/share/opencode/opencode.db");
            let db = db.to_str()?.to_owned();
            let session = match text("resume_id") {
                Some(id) => id,
                None => opencode_latest(&db, cwd()?.to_str()?)?,
            };
            Some(Source::OpenCode { db, session })
        }
        "agy" => {
            let db = text("transcriptPath").filter(|p| p.ends_with(".db") && Path::new(p).is_file())?;
            Some(Source::Agy(db))
        }
        _ => None,
    }
}

/// The folder Oh My Pi gives a working directory: the path under the home with
/// every `/` as `-` (`~/codebase/x` → `-codebase-x`, `/tmp` → `-tmp`).
pub fn omp_folder(home: &Path, cwd: &Path) -> String {
    let rel = cwd.strip_prefix(home).map(|r| format!("/{}", r.display())).unwrap_or_else(|_| cwd.display().to_string());
    let rel = rel.trim_end_matches('/');
    if rel.is_empty() { "-".into() } else { rel.replace('/', "-") }
}

/// The session file of an Oh My Pi in `cwd`: the one named by `--resume`, else the
/// one written last.
fn omp_session(home: &Path, cwd: &Path, resume: Option<&str>) -> Option<String> {
    let dir = home.join(".omp/agent/sessions").join(omp_folder(home, cwd));
    let mut best: Option<(SystemTime, PathBuf)> = None;
    for entry in std::fs::read_dir(&dir).ok()?.flatten() {
        let path = entry.path();
        let name = entry.file_name();
        let Some(name) = name.to_str() else { continue };
        if !name.ends_with(".jsonl") || !path.is_file() {
            continue;
        }
        if resume.is_some_and(|id| name.contains(id)) {
            return path.to_str().map(str::to_owned);
        }
        let Ok(at) = entry.metadata().and_then(|m| m.modified()) else { continue };
        if best.as_ref().is_none_or(|(b, _)| at > *b) {
            best = Some((at, path));
        }
    }
    best.and_then(|(_, p)| p.to_str().map(str::to_owned))
}

/// The `session.jsonl` of a Muse Code in `cwd`, from Muse's own session index: the
/// session named by `muse resume <id>`, else the top session of that folder whose
/// log says it runs in process `pid` (`route_facts`), else the one that moved last.
/// A subagent's or a side chat's session is never the pane's.
fn muse_session(home: &Path, cwd: &Path, pid: i64, resume: Option<&str>) -> Option<String> {
    let db = home.join(".local/share/muse/session-index.db");
    let conn = open(db.to_str()?).ok()?;
    if let Some(id) = resume
        && let Ok(path) = conn.query_row(
            "select session_log_path from sessions where session_id = ?1 or session_name = ?1 limit 1",
            params![id],
            |r| r.get::<_, String>(0),
        )
        && Path::new(&path).is_file()
    {
        return Some(path);
    }
    let mut stmt = conn
        .prepare(
            "select session_log_path from sessions where workspace_root = ?1 \
             and layout = 'session_jsonl' and msp_parent_session_id is null \
             and msp_spawned_by_parent_session_id is null \
             order by coalesce(updated_at_us, created_at_us) desc limit 8",
        )
        .ok()?;
    let paths: Vec<String> = stmt
        .query_map(params![cwd.to_str()?], |r| r.get(0))
        .ok()?
        .flatten()
        .filter(|p: &String| Path::new(p).is_file())
        .collect();
    paths
        .iter()
        .find(|p| pid > 0 && muse_pid(p) == Some(pid))
        .or_else(|| paths.first())
        .cloned()
}

/// The process a Muse Code session log says it runs in: `route_facts.record.pid`,
/// written in the first lines.
pub fn muse_pid(path: &str) -> Option<i64> {
    use std::io::BufRead;
    let file = std::fs::File::open(path).ok()?;
    std::io::BufReader::new(file)
        .lines()
        .take(40)
        .map_while(std::io::Result::ok)
        .filter(|l| l.contains("\"route_facts\""))
        .find_map(|l| {
            let v: Value = serde_json::from_str(&l).ok()?;
            v["payload"]["record"]["pid"].as_i64()
        })
}

/// Read-only. A base in WAL mode that nobody has open has no `-shm` yet, and a
/// read-only connection cannot create it: then it is read as it is on disk.
/// Never fall back to `immutable=1` on a busy/locked database or when a live
/// `-wal` journal exists — `immutable=1` ignores `-wal` and hides active turns.
fn open(db: &str) -> rusqlite::Result<Connection> {
    let flags = OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX | OpenFlags::SQLITE_OPEN_URI;
    let conn = Connection::open_with_flags(format!("file:{db}?mode=ro"), flags)?;
    let _ = conn.busy_timeout(std::time::Duration::from_millis(500));
    match conn.query_row("select count(*) from sqlite_master", [], |r| r.get::<_, i64>(0)) {
        Ok(_) => Ok(conn),
        Err(err) => {
            let busy = matches!(
                &err,
                rusqlite::Error::SqliteFailure(e, _)
                    if matches!(e.code, rusqlite::ErrorCode::DatabaseBusy | rusqlite::ErrorCode::DatabaseLocked)
            );
            let wal_exists = std::path::Path::new(&format!("{db}-wal")).exists();
            if busy || wal_exists {
                Err(err)
            } else {
                Connection::open_with_flags(format!("file:{db}?immutable=1"), flags)
            }
        }
    }
}

/// The OpenCode session of `cwd` that moved last (a top session, not a subagent).
fn opencode_latest(db: &str, cwd: &str) -> Option<String> {
    let conn = open(db).ok()?;
    conn.query_row(
        "select id from session where directory = ?1 and parent_id is null order by time_updated desc limit 1",
        params![cwd],
        |r| r.get(0),
    )
    .ok()
}

/// The last [`MAX_MESSAGES`] messages of `lines`, as `(role, text)` pairs.
#[cfg(test)]
fn turns(lines: Vec<Line>) -> Vec<(&'static str, String)> {
    let all = group("", lines.into_iter());
    let skip = all.len().saturating_sub(MAX_MESSAGES);
    all.into_iter().skip(skip).map(|m| (m.role, m.text)).collect()
}

/// The name of a base in message ids: its path, its inode and the session in it.
fn db_key(db: &str, session: &str) -> Option<String> {
    let meta = std::fs::metadata(db).ok()?;
    Some(source_key(&[db.as_bytes(), &meta.ino().to_le_bytes(), session.as_bytes()]))
}

/// Part rows one request may read: what the chat read whole on every poll before paging.
const OPENCODE_MAX_ROWS: usize = 3000;
const OPENCODE_BATCH: usize = 256;

/// An OpenCode session read backwards: `part` rows by `(time_created, id)`,
/// [`OPENCODE_BATCH`] at a time. A part row is one line at most, so the cursor
/// is the row itself and a page costs the rows it holds (an index seek each
/// batch), whatever the size of the base.
struct OpenCodeBack<'a> {
    conn: Connection,
    session: &'a str,
    /// Rows before `(time, id)` are still to read.
    next: (i64, String),
    read: usize,
    done: bool,
}

impl Backward for OpenCodeBack<'_> {
    fn older(&mut self) -> Option<Vec<Line>> {
        if self.done || self.read >= OPENCODE_MAX_ROWS {
            return None;
        }
        let rows: Option<Vec<(String, i64, String, String)>> = (|| {
            let mut stmt = self
                .conn
                .prepare(
                    "select p.id, p.time_created, m.data, p.data from part p join message m on m.id = p.message_id \
                     where p.session_id = ?1 and (p.time_created < ?2 or (p.time_created = ?2 and p.id < ?3)) \
                     order by p.time_created desc, p.id desc limit ?4",
                )
                .ok()?;
            let rows = stmt
                .query_map(params![self.session, self.next.0, self.next.1, OPENCODE_BATCH as i64], |r| {
                    Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?))
                })
                .ok()?
                .flatten()
                .collect();
            Some(rows)
        })();
        // A database that is locked or has another schema ends the history
        // here: left open, the same cursor would be offered forever.
        let Some(rows) = rows else {
            self.done = true;
            return None;
        };
        self.read += rows.len();
        self.done = rows.len() < OPENCODE_BATCH;
        if let Some((id, time, ..)) = rows.last() {
            self.next = (*time, id.clone());
        }
        Some(
            rows.iter()
                .rev()
                .filter_map(|(id, time, message, part)| {
                    let (role, text) = opencode_line(message, part)?;
                    Some(Line { role, text, at: format!("{time}.{id}"), kind: "", ts: normalize_epoch_ms(*time) })
                })
                .collect(),
        )
    }

    fn at_start(&self) -> bool {
        self.done
    }

    fn resume(&self) -> String {
        format!("{}.{}", self.next.0, if self.next.1.is_empty() { "0" } else { &self.next.1 })
    }
}

/// The latest `limit` messages of an OpenCode session (what the person wrote,
/// the answers and one line per tool), or the page before the cursor `before`.
/// `None`: the cursor is not of this session.
pub fn opencode_page(db: &str, session: &str, before: Option<&str>, limit: usize) -> Option<Page> {
    let key = db_key(db, session)?;
    let next = match before {
        None => (i64::MAX, String::new()),
        Some(before) => {
            let (of, time, id) = cursor(before)?;
            if of != key {
                return None;
            }
            (time.parse().ok()?, id.to_owned())
        }
    };
    let mut back = OpenCodeBack { conn: open(db).ok()?, session, next, read: 0, done: false };
    Some(collect(&key, limit, &mut back))
}

/// Searches up to `max_rows` most recent OpenCode `part` rows of `session`
/// (newest-first) and calls `visit(role, text, ts)` on each decoded message.
pub(super) fn opencode_scan_recent(
    db: &str,
    session: &str,
    max_rows: usize,
    visit: &mut dyn FnMut(&'static str, &str, Option<i64>) -> bool,
) {
    let Ok(conn) = open(db) else { return };
    let Ok(mut stmt) = conn.prepare(
        "select p.time_created, m.data, p.data from part p join message m on m.id = p.message_id \
         where p.session_id = ?1 order by p.time_created desc, p.id desc limit ?2",
    ) else {
        return;
    };
    let Ok(rows) = stmt.query_map(params![session, max_rows as i64], |r| {
        Ok((r.get::<_, i64>(0)?, r.get::<_, String>(1)?, r.get::<_, String>(2)?))
    }) else {
        return;
    };
    for row in rows.flatten() {
        let (time, message, part) = row;
        if let Some((role, text)) = opencode_line(&message, &part) {
            if !visit(role, &text, normalize_epoch_ms(time)) {
                break;
            }
        }
    }
}

/// What one part row says, if anything.
fn opencode_line(message: &str, part: &str) -> Option<(&'static str, String)> {
    let message = serde_json::from_str::<Value>(message).ok()?;
    let part = serde_json::from_str::<Value>(part).ok()?;
    let role = match message["role"].as_str() {
        Some("user") => "u",
        Some("assistant") => "a",
        _ => return None,
    };
    match part["type"].as_str() {
        // Text OpenCode adds by itself (a file it attached, a summary) is not conversation.
        Some("text") if part["synthetic"] != true && part["ignored"] != true => {
            let text = part["text"].as_str().unwrap_or("");
            (!noise(text)).then(|| (role, clip(text)))
        }
        Some("tool") => Some(("t", tool_line(part["tool"].as_str().unwrap_or("tool"), &part["state"]["input"]))),
        _ => None,
    }
}

#[cfg(test)]
pub fn opencode_turns<'a>(rows: impl Iterator<Item = (&'a str, &'a str)>) -> Vec<(&'static str, String)> {
    turns(
        rows.filter_map(|(message, part)| opencode_line(message, part))
            .map(|(role, text)| Line { role, text, at: String::new(), kind: "", ts: None })
            .collect(),
    )
}

/// Steps and payload bytes one request may read (a step with a screenshot is megabytes).
const AGY_MAX_ROWS: usize = 2048;
const AGY_MAX_BYTES: usize = 24 * 1024 * 1024;
const AGY_BATCH: usize = 32;

/// An Antigravity conversation read backwards: steps 14 and 15 by `idx`,
/// [`AGY_BATCH`] at a time. A line is `<idx>.<part>`: part 0 is the prompt or
/// the answer of the step, part n its n-th tool call. Only the steps of a page
/// are decoded; before paging every poll decoded the whole conversation.
struct AgyBack {
    conn: Connection,
    /// Steps with `idx` below this are still to read.
    next: i64,
    stop: Option<(i64, u32)>,
    read: usize,
    bytes: usize,
    done: bool,
}

impl Backward for AgyBack {
    fn older(&mut self) -> Option<Vec<Line>> {
        if self.done || self.read >= AGY_MAX_ROWS || self.bytes >= AGY_MAX_BYTES {
            return None;
        }
        let rows: Option<Vec<(i64, i64, Option<Vec<u8>>, Option<Vec<u8>>)>> = (|| {
            if let Ok(mut stmt) = self.conn.prepare(
                "select idx, step_type, step_payload, metadata from steps \
                 where step_type in (14, 15) and idx < ?1 order by idx desc limit ?2",
            ) {
                let rows = stmt
                    .query_map(params![self.next, AGY_BATCH as i64], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)))
                    .ok()?
                    .flatten()
                    .collect();
                return Some(rows);
            }
            let mut stmt = self
                .conn
                .prepare(
                    "select idx, step_type, step_payload from steps \
                     where step_type in (14, 15) and idx < ?1 order by idx desc limit ?2",
                )
                .ok()?;
            let rows = stmt
                .query_map(params![self.next, AGY_BATCH as i64], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, None)))
                .ok()?
                .flatten()
                .collect();
            Some(rows)
        })();
        // Same as OpenCode: a query that fails ends the history here.
        let Some(rows) = rows else {
            self.done = true;
            return None;
        };
        self.read += rows.len();
        self.done = rows.len() < AGY_BATCH;
        if let Some((idx, ..)) = rows.last() {
            self.next = *idx;
        }
        let mut lines = Vec::new();
        for (idx, kind, payload, meta) in rows.iter().rev() {
            let Some(payload) = payload else { continue };
            self.bytes += payload.len();
            let ts = meta.as_deref().and_then(agy_metadata_ts);
            agy_lines(*kind, payload, &mut |part, role, text| {
                if self.stop.is_none_or(|stop| (*idx, part) < stop) {
                    lines.push(Line { role, text, at: format!("{idx}.{part}"), kind: "", ts });
                }
            });
        }
        Some(lines)
    }

    fn at_start(&self) -> bool {
        self.done
    }

    fn resume(&self) -> String {
        format!("{}.0", self.next.max(0))
    }
}

/// Scans up to `max_steps` most recent Antigravity user/assistant steps
/// (newest-first, bounded by `max_bytes` payload) and calls `visit(role, text, ts)`.
pub(super) fn agy_scan_recent(
    db: &str,
    max_steps: usize,
    max_bytes: usize,
    visit: &mut dyn FnMut(&'static str, &str, Option<i64>) -> bool,
) {
    let Ok(conn) = open(db) else { return };
    let rows: Vec<(i64, Option<Vec<u8>>, Option<Vec<u8>>)> = if let Ok(mut stmt) = conn.prepare(
        "select step_type, step_payload, metadata from steps \
         where step_type in (14, 15) order by idx desc limit ?1",
    ) {
        stmt.query_map(params![max_steps as i64], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))
            .ok()
            .into_iter()
            .flatten()
            .flatten()
            .collect()
    } else if let Ok(mut stmt) = conn.prepare(
        "select step_type, step_payload from steps \
         where step_type in (14, 15) order by idx desc limit ?1",
    ) {
        stmt.query_map(params![max_steps as i64], |r| Ok((r.get(0)?, r.get(1)?, None)))
            .ok()
            .into_iter()
            .flatten()
            .flatten()
            .collect()
    } else {
        return;
    };
    let mut bytes = 0usize;
    let mut stop = false;
    for (kind, payload, meta) in rows {
        if stop {
            break;
        }
        let Some(payload) = payload else { continue };
        bytes += payload.len();
        let ts = meta.as_deref().and_then(agy_metadata_ts);
        agy_lines(kind, &payload, &mut |_, role, text| {
            if !stop && !visit(role, &text, ts) {
                stop = true;
            }
        });
        if bytes >= max_bytes {
            break;
        }
    }
}

/// Latest unanswered `ask_question` tool call in an Antigravity SQLite DB.
/// Returns `None` once the user replies (step 14) or the model advances to a
/// turn without `ask_question`.
pub fn agy_pending(db: &str) -> Option<super::ask::Pending> {
    let conn = open(db).ok()?;
    let mut stmt = conn
        .prepare(
            "select step_type, step_payload from steps \
             where step_type in (14, 15) order by idx desc limit 1",
        )
        .ok()?;
    let (kind, payload): (i64, Option<Vec<u8>>) =
        stmt.query_row([], |r| Ok((r.get(0)?, r.get(1)?))).ok()?;
    if kind != 15 {
        return None;
    }
    let payload = payload?;
    let turn = field(&payload, 20)?;
    for call in fields(turn, 7).into_iter().rev() {
        let name = utf8(field(call, 2));
        if name != "ask_question" {
            continue;
        }
        let raw_args = utf8(field(call, 3));
        let Ok(args) = serde_json::from_str::<Value>(raw_args) else {
            continue;
        };
        let q_val = match &args["questions"] {
            Value::Array(_) => args["questions"].clone(),
            Value::String(s) => serde_json::from_str::<Value>(s).unwrap_or(Value::Null),
            _ => Value::Null,
        };
        let Some(arr) = q_val.as_array() else { continue };
        let multi_q = arr.len() > 1;
        let questions: Vec<super::ask::Question> = arr
            .iter()
            .enumerate()
            .map(|(i, q)| {
                let text = q["question"].as_str().unwrap_or("").trim().to_owned();
                let multi = q["is_multi_select"] == true || q["multiSelect"] == true;
                let options: Vec<(String, String)> = q["options"]
                    .as_array()
                    .into_iter()
                    .flatten()
                    .filter_map(|o| match o {
                        Value::String(s) => {
                            let s = s.trim();
                            (!s.is_empty()).then(|| (s.to_owned(), String::new()))
                        }
                        Value::Object(m) => {
                            let label = m.get("label").and_then(Value::as_str).unwrap_or("").trim();
                            let desc = m.get("description").and_then(Value::as_str).unwrap_or("").trim();
                            (!label.is_empty()).then(|| (label.to_owned(), desc.to_owned()))
                        }
                        _ => None,
                    })
                    .collect();
                super::ask::Question {
                    text,
                    header: if multi_q { format!("Pregunta {}", i + 1) } else { String::new() },
                    multi,
                    options,
                }
            })
            .filter(|q| !q.options.is_empty())
            .collect();
        if !questions.is_empty() {
            return Some(super::ask::Pending::Questions(questions));
        }
    }
    None
}

/// The latest `limit` messages of an Antigravity conversation, or the page
/// before the cursor `before`. `None`: the cursor is not of this conversation.
pub fn agy_page(db: &str, before: Option<&str>, limit: usize) -> Option<Page> {
    let key = db_key(db, "")?;
    let (next, stop) = match before {
        None => (i64::MAX, None),
        Some(before) => {
            let (of, idx, part) = cursor(before)?;
            if of != key {
                return None;
            }
            let (idx, part) = (idx.parse::<i64>().ok()?, part.parse::<u32>().ok()?);
            // The earlier parts of the cursor's own step are before it.
            match part {
                0 => (idx, None),
                _ => (idx.checked_add(1)?, Some((idx, part))),
            }
        }
    };
    let mut back = AgyBack { conn: open(db).ok()?, next, stop, read: 0, bytes: 0, done: false };
    Some(collect(&key, limit, &mut back))
}

fn field<'a>(buf: &'a [u8], want: u64) -> Option<&'a [u8]> {
    pb_fields(buf)?.into_iter().find_map(|(f, v)| (f == want).then_some(v).and_then(Pb::bytes))
}

fn fields<'a>(buf: &'a [u8], want: u64) -> Vec<&'a [u8]> {
    pb_fields(buf)
        .unwrap_or_default()
        .into_iter()
        .filter_map(|(f, v)| (f == want).then_some(v).and_then(Pb::bytes))
        .collect()
}

fn utf8(bytes: Option<&[u8]>) -> &str {
    bytes.and_then(|b| std::str::from_utf8(b).ok()).unwrap_or("")
}

/// Decodes Antigravity step `metadata` protobuf creation timestamp (`field 1` ->
/// `Timestamp { seconds: field 1, nanos: field 2 }`) into UTC epoch milliseconds.
fn agy_metadata_ts(meta: &[u8]) -> Option<i64> {
    let ts_msg = field(meta, 1)?;
    let mut secs: Option<u64> = None;
    let mut nanos: u64 = 0;
    for (f, v) in pb_fields(ts_msg)? {
        if let Pb::Varint(n) = v {
            match f {
                1 => secs = Some(n),
                2 => nanos = n,
                _ => {}
            }
        }
    }
    let s = i64::try_from(secs?).ok()?;
    if s < 1_500_000_000 {
        return None;
    }
    Some(s.saturating_mul(1000).saturating_add((nanos / 1_000_000) as i64))
}

/// What one step says. Step 14 is what the person wrote (`19.2`); step 15 is
/// the model's turn: its answer (`20.1`) and the tools it calls (`20.7`: name
/// `2`, arguments `3`). Thinking (`20.3`) stays out.
fn agy_lines(kind: i64, payload: &[u8], emit: &mut dyn FnMut(u32, &'static str, String)) {
    match kind {
        14 => {
            if let Some(input) = field(payload, 19) {
                let text = utf8(field(input, 2));
                if !noise(text) {
                    emit(0, "u", clip(text));
                }
            }
        }
        15 => {
            let Some(turn) = field(payload, 20) else { return };
            let text = utf8(field(turn, 1));
            if !noise(text) {
                emit(0, "a", clip(text));
            }
            for (n, call) in fields(turn, 7).into_iter().enumerate() {
                let name = utf8(field(call, 2));
                let args = Value::String(utf8(field(call, 3)).to_owned());
                emit(n as u32 + 1, "t", tool_line(if name.is_empty() { "tool" } else { name }, &args));
            }
        }
        _ => {}
    }
}

#[cfg(test)]
pub fn agy_turns<'a>(steps: impl Iterator<Item = (i64, &'a [u8])>) -> Vec<(&'static str, String)> {
    let mut lines = Vec::new();
    for (kind, payload) in steps {
        agy_lines(kind, payload, &mut |_, role, text| lines.push(Line { role, text, at: String::new(), kind: "", ts: None }));
    }
    turns(lines)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn varint(mut n: u64, out: &mut Vec<u8>) {
        loop {
            let b = (n & 0x7f) as u8;
            n >>= 7;
            if n == 0 {
                out.push(b);
                return;
            }
            out.push(b | 0x80);
        }
    }

    fn pb_bytes(field: u64, bytes: &[u8]) -> Vec<u8> {
        let mut out = Vec::new();
        varint((field << 3) | 2, &mut out);
        varint(bytes.len() as u64, &mut out);
        out.extend_from_slice(bytes);
        out
    }

    #[test]
    fn oh_my_pi_names_its_folder_after_the_path_under_home() {
        let home = Path::new("/srv/u");
        assert_eq!(omp_folder(home, Path::new("/srv/u/codebase/demo/mapa")), "-codebase-demo-mapa");
        assert_eq!(omp_folder(home, Path::new("/tmp")), "-tmp");
        assert_eq!(omp_folder(home, Path::new("/srv/u")), "-");
    }

    #[test]
    fn oh_my_pi_session_is_the_resumed_one_or_the_newest() {
        let home = std::env::temp_dir().join(format!("comandos-omp-{}", std::process::id()));
        let dir = home.join(".omp/agent/sessions/-p");
        std::fs::create_dir_all(dir.join("2026_b")).unwrap();
        std::fs::write(dir.join("2026_a.jsonl"), "{}").unwrap();
        std::thread::sleep(std::time::Duration::from_millis(20));
        std::fs::write(dir.join("2026_b.jsonl"), "{}").unwrap();
        std::fs::write(dir.join("2026_b/changes.jsonl"), "{}").unwrap();
        let newest = omp_session(&home, &home.join("p"), None).unwrap();
        let resumed = omp_session(&home, &home.join("p"), Some("2026_a")).unwrap();
        std::fs::remove_dir_all(&home).unwrap();
        assert!(newest.ends_with("/2026_b.jsonl"), "{newest}");
        assert!(resumed.ends_with("/2026_a.jsonl"), "{resumed}");
    }

    #[test]
    fn opencode_parts_become_prompts_answers_and_tool_lines() {
        let user = r#"{"role":"user"}"#;
        let ai = r#"{"role":"assistant"}"#;
        let rows = [
            (user, r#"{"type":"text","text":"arregla el login"}"#),
            (user, r#"{"type":"text","text":"<file>x</file>","synthetic":true}"#),
            (ai, r#"{"type":"reasoning","text":"pienso"}"#),
            (ai, r#"{"type":"tool","tool":"bash","state":{"status":"completed","input":{"command":"ls src"}}}"#),
            (ai, r#"{"type":"tool","tool":"read","state":{"input":{"filePath":"a.rs","path":"src/a.rs"}}}"#),
            (ai, r#"{"type":"step-finish"}"#),
            (ai, r#"{"type":"text","text":"Listo, **arreglado**."}"#),
        ];
        assert_eq!(
            opencode_turns(rows.into_iter()),
            vec![
                ("u", "arregla el login".into()),
                ("t", "bash · ls src\nread · src/a.rs".into()),
                ("a", "Listo, **arreglado**.".into()),
            ]
        );
    }

    #[test]
    fn antigravity_steps_become_prompts_answers_and_tool_lines() {
        let prompt = pb_bytes(19, &pb_bytes(2, "revisa la factura".as_bytes()));
        let mut call = pb_bytes(2, b"run_command");
        call.extend(pb_bytes(3, br#"{"CommandLine":"ls -la","toolSummary":"List"}"#));
        let mut turn = pb_bytes(1, "Ya la revisé.".as_bytes());
        turn.extend(pb_bytes(3, b"thinking that stays out"));
        turn.extend(pb_bytes(7, &call));
        let answer = pb_bytes(20, &turn);
        let steps = [(14, prompt.as_slice()), (132, b"x".as_slice()), (15, answer.as_slice())];
        assert_eq!(
            agy_turns(steps.into_iter()),
            vec![
                ("u", "revisa la factura".into()),
                ("a", "Ya la revisé.".into()),
                ("t", "run_command · ls -la".into()),
            ]
        );
    }

    fn scratch(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("comandos-chat-src-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    /// The live window and every page above it, joined oldest first.
    fn all_pages(limit: usize, read: impl Fn(Option<&str>) -> Option<Page>) -> Vec<(String, String)> {
        let window = read(None).unwrap();
        assert!(window.messages.len() <= limit);
        let mut pages = vec![window.messages];
        let (mut more, mut at) = (window.more, window.cursor);
        let mut guard = 0;
        while more {
            guard += 1;
            assert!(guard < 10_000, "paging never ends");
            let page = read(at.as_deref()).expect("a cursor the server gave");
            assert!(page.messages.len() <= limit);
            (more, at) = (page.more, page.cursor);
            pages.push(page.messages);
        }
        pages.into_iter().rev().flatten().map(|m| (m.id, m.text)).collect()
    }

    #[test]
    fn antigravity_pages_join_without_holes_or_repeats() {
        let dir = scratch("agy");
        let db = dir.join("c.db");
        let conn = Connection::open(&db).unwrap();
        conn.execute_batch("create table steps (idx integer primary key, step_type integer, step_payload blob)").unwrap();
        let mut expected: Vec<String> = Vec::new();
        for n in 0..150i64 {
            let prompt = pb_bytes(19, &pb_bytes(2, format!("pregunta {n}").as_bytes()));
            conn.execute("insert into steps values (?1, 14, ?2)", params![n * 4, prompt]).unwrap();
            conn.execute("insert into steps values (?1, 132, ?2)", params![n * 4 + 1, b"x".to_vec()]).unwrap();
            // An answer with two tool calls, then a step that only calls a tool: one group.
            let mut turn = pb_bytes(1, format!("respuesta {n}").as_bytes());
            for call in ["ls", "pwd"] {
                let mut c = pb_bytes(2, b"run_command");
                c.extend(pb_bytes(3, format!("{{\"CommandLine\":\"{call} {n}\"}}").as_bytes()));
                turn.extend(pb_bytes(7, &c));
            }
            conn.execute("insert into steps values (?1, 15, ?2)", params![n * 4 + 2, pb_bytes(20, &turn)]).unwrap();
            let mut c = pb_bytes(2, b"view_file");
            c.extend(pb_bytes(3, format!("{{\"AbsolutePath\":\"/a{n}\"}}").as_bytes()));
            conn.execute("insert into steps values (?1, 15, ?2)", params![n * 4 + 3, pb_bytes(20, &pb_bytes(7, &c))]).unwrap();
            expected.extend([
                format!("pregunta {n}"),
                format!("respuesta {n}"),
                format!("run_command · ls {n}\nrun_command · pwd {n}\nview_file · /a{n}"),
            ]);
        }
        drop(conn);
        let db = db.to_str().unwrap();
        for limit in [1, 7, 80, 200] {
            let got = all_pages(limit, |before| agy_page(db, before, limit));
            assert_eq!(got.iter().map(|(_, t)| t.clone()).collect::<Vec<_>>(), expected, "limit {limit}");
            let mut ids: Vec<&String> = got.iter().map(|(id, _)| id).collect();
            ids.dedup();
            assert_eq!(ids.len(), expected.len(), "limit {limit}: an id per message");
        }
        // The window and the page above it name a message the same way.
        let window = agy_page(db, None, 80).unwrap();
        assert!(window.more);
        let above = agy_page(db, window.cursor.as_deref(), 80).unwrap();
        let wide = agy_page(db, None, 160).unwrap();
        assert_eq!([above.messages, window.messages].concat(), wide.messages);
        // A tool group is named after its first call: part 1 of the answer's step.
        assert!(wide.messages.last().unwrap().id.ends_with(":598.1"), "{}", wide.messages.last().unwrap().id);
        assert!(agy_page(db, Some("0123456789ab:4.0"), 80).is_none(), "a cursor of another conversation");
        assert!(agy_page(db, Some("no"), 80).is_none());
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn opencode_pages_join_without_holes_or_repeats() {
        let dir = scratch("opencode");
        let db = dir.join("opencode.db");
        let conn = Connection::open(&db).unwrap();
        conn.execute_batch(
            "create table message (id text primary key, data text);
             create table part (id text primary key, message_id text, session_id text, time_created integer, data text);
             insert into message values ('m_u', '{\"role\":\"user\"}'), ('m_a', '{\"role\":\"assistant\"}');",
        )
        .unwrap();
        let mut expected: Vec<String> = Vec::new();
        let mut row = 0;
        let mut add = |message: &str, session: &str, time: i64, data: String| {
            row += 1;
            conn.execute("insert into part values (?1, ?2, ?3, ?4, ?5)", params![format!("prt_{row:05}"), message, session, time, data]).unwrap();
        };
        for n in 0..400i64 {
            // Parts of one answer share their millisecond: the row id orders them.
            add("m_u", "ses_1", n * 10, format!("{{\"type\":\"text\",\"text\":\"pregunta {n}\"}}"));
            add("m_a", "ses_1", n * 10 + 1, "{\"type\":\"reasoning\",\"text\":\"pienso\"}".into());
            add("m_a", "ses_1", n * 10 + 1, format!("{{\"type\":\"tool\",\"tool\":\"bash\",\"state\":{{\"input\":{{\"command\":\"ls {n}\"}}}}}}"));
            add("m_a", "ses_1", n * 10 + 1, format!("{{\"type\":\"tool\",\"tool\":\"read\",\"state\":{{\"input\":{{\"path\":\"/a{n}\"}}}}}}"));
            add("m_a", "ses_1", n * 10 + 1, format!("{{\"type\":\"text\",\"text\":\"respuesta {n}\"}}"));
            add("m_u", "ses_2", n * 10 + 2, "{\"type\":\"text\",\"text\":\"otra sesión\"}".into());
            expected.extend([format!("pregunta {n}"), format!("bash · ls {n}\nread · /a{n}"), format!("respuesta {n}")]);
        }
        drop(conn);
        let db = db.to_str().unwrap();
        for limit in [1, 7, 80, 200] {
            let got = all_pages(limit, |before| opencode_page(db, "ses_1", before, limit));
            assert_eq!(got.iter().map(|(_, t)| t.clone()).collect::<Vec<_>>(), expected, "limit {limit}");
            let mut ids: Vec<&String> = got.iter().map(|(id, _)| id).collect();
            ids.dedup();
            assert_eq!(ids.len(), expected.len(), "limit {limit}: an id per message");
        }
        let window = opencode_page(db, "ses_1", None, 80).unwrap();
        assert!(window.more);
        assert_eq!(window.messages.last().unwrap().text, "respuesta 399");
        // The cursor of one session says nothing in another.
        assert!(opencode_page(db, "ses_2", window.cursor.as_deref(), 80).is_none());
        let other = opencode_page(db, "ses_2", None, 80).unwrap();
        assert_eq!(other.messages.len(), 80);
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn sources_survive_the_path_cache() {
        for s in [
            Source::File("/a/b.jsonl".into()),
            Source::OpenCode { db: "/h/opencode.db".into(), session: "ses_1".into() },
            Source::Agy("/h/c.db".into()),
        ] {
            assert_eq!(Source::from_key(&s.key()), s);
        }
    }

    #[test]
    fn antigravity_pending_reads_open_ask_question_and_closes_on_user_turn() {
        let dir = scratch("agy-pending");
        let db = dir.join("conv.db");
        let conn = rusqlite::Connection::open(&db).unwrap();
        conn.execute("create table steps (idx integer primary key, step_type integer not null, step_payload blob not null)", []).unwrap();

        let prompt = pb_bytes(19, &pb_bytes(2, b"ayudame con la charla"));
        conn.execute("insert into steps values (0, 14, ?1)", [prompt.as_slice()]).unwrap();

        // Model turn with ask_question (array questions) followed by pending tool execution step 132.
        let args = br#"{"questions":[{"question":"Tono principal?","options":["(Recommended) Directo","Profundo"],"is_multi_select":false},{"question":"Formato?","options":["Demo","Slides"],"is_multi_select":true}]}"#;
        let mut call = pb_bytes(2, b"ask_question");
        call.extend(pb_bytes(3, args));
        let mut turn = pb_bytes(1, b"Te hago dos preguntas.");
        turn.extend(pb_bytes(7, &call));
        let answer = pb_bytes(20, &turn);
        conn.execute("insert into steps values (1, 15, ?1)", [answer.as_slice()]).unwrap();
        conn.execute("insert into steps values (2, 132, ?1)", [b"pending".as_slice()]).unwrap();

        let db_str = db.to_str().unwrap();
        let pending = agy_pending(db_str).expect("open ask_question");
        let super::super::ask::Pending::Questions(qs) = pending else { panic!("expected questions") };
        assert_eq!(qs.len(), 2);
        assert_eq!(qs[0].text, "Tono principal?");
        assert!(!qs[0].multi);
        assert_eq!(qs[0].options.len(), 2);
        assert_eq!(qs[0].options[0].0, "(Recommended) Directo");
        assert!(qs[1].multi);

        // Stringified `questions` payload is also accepted.
        let str_args = br#"{"questions":"[{\"question\":\"Sola?\",\"options\":[\"Si\",\"No\"]}]"}"#;
        let mut call2 = pb_bytes(2, b"ask_question");
        call2.extend(pb_bytes(3, str_args));
        let turn2 = pb_bytes(20, &pb_bytes(7, &call2));
        conn.execute("insert into steps values (3, 15, ?1)", [turn2.as_slice()]).unwrap();
        let super::super::ask::Pending::Questions(qs2) = agy_pending(db_str).expect("stringified ask_question") else {
            panic!("expected questions")
        };
        assert_eq!(qs2.len(), 1);
        assert_eq!(qs2[0].text, "Sola?");

        // Subsequent user turn (step_type = 14) closes the pending question.
        let reply = pb_bytes(19, &pb_bytes(2, b"Si"));
        conn.execute("insert into steps values (4, 14, ?1)", [reply.as_slice()]).unwrap();
        assert!(agy_pending(db_str).is_none());

        drop(conn);
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn antigravity_metadata_extracts_epoch_ms_timestamp() {
        let mut ts_pb = Vec::new();
        varint((1 << 3) | 0, &mut ts_pb);
        varint(1_798_610_728, &mut ts_pb);
        varint((2 << 3) | 0, &mut ts_pb);
        varint(182_667_130, &mut ts_pb);
        let meta = pb_bytes(1, &ts_pb);
        assert_eq!(agy_metadata_ts(&meta), Some(1_798_610_728_182));
        assert_eq!(agy_metadata_ts(&[]), None);
    }
}

/// Reads the newest real conversation of each agent under `COMANDOS_REAL_HOME`
/// (read-only) and prints what the chat would show. `cargo test -- --ignored`.
#[cfg(test)]
mod real {
    use super::*;
    #[test]
    #[ignore]
    fn real_conversations_read_back() {
        let Ok(home) = std::env::var("COMANDOS_REAL_HOME") else { return };
        let home = PathBuf::from(home);
        let newest = |dir: PathBuf, ext: &str| -> Option<String> {
            let mut all: Vec<(SystemTime, PathBuf)> = Vec::new();
            for e in std::fs::read_dir(dir).ok()?.flatten() {
                let p = e.path();
                if p.is_dir() {
                    for f in std::fs::read_dir(&p).ok()?.flatten() {
                        let fp = f.path();
                        if fp.extension().and_then(|x| x.to_str()) == Some(ext) && let Ok(m) = f.metadata().and_then(|m| m.modified()) {
                            all.push((m, fp));
                        }
                    }
                } else if p.extension().and_then(|x| x.to_str()) == Some(ext) && let Ok(m) = e.metadata().and_then(|m| m.modified()) {
                    all.push((m, p));
                }
            }
            all.sort();
            all.pop().and_then(|(_, p)| p.to_str().map(str::to_owned))
        };
        let show = |name: &str, turns: Vec<(&'static str, String)>| {
            let count = |r: &str| turns.iter().filter(|t| t.0 == r).count();
            println!("{name}: {} turns · u {} · a {} · t {}", turns.len(), count("u"), count("a"), count("t"));
            for (r, t) in turns.iter().rev().take(3).rev() {
                println!("  {r}: {}", t.chars().take(90).collect::<String>().replace('\n', " ⏎ "));
            }
            assert!(count("a") + count("t") > 0, "{name} read nothing");
        };
        if let Some(f) = newest(home.join(".omp/agent/sessions"), "jsonl") {
            let text = std::fs::read_to_string(&f).unwrap();
            show("omp", super::super::chat::parse(&text));
        }
        let db = home.join(".local/share/opencode/opencode.db");
        let db = db.to_str().unwrap().to_owned();
        let conn = open(&db).unwrap();
        let sid: String = conn.query_row("select id from session where parent_id is null order by time_updated desc limit 1", [], |r| r.get(0)).unwrap();
        let pairs = |page: Option<Page>| -> Vec<(&'static str, String)> {
            page.unwrap_or_default().messages.into_iter().map(|m| (m.role, m.text)).collect()
        };
        show("opencode", pairs(opencode_page(&db, &sid, None, MAX_MESSAGES)));
        // The newest Antigravity conversation with an answer in it.
        let mut dbs: Vec<_> = std::fs::read_dir(home.join(".gemini/antigravity-cli/conversations")).unwrap().flatten().map(|e| (e.metadata().unwrap().modified().unwrap(), e.path())).collect();
        dbs.sort();
        if let Some((_, p)) = dbs.iter().rev().find(|(_, p)| p.extension().and_then(|x| x.to_str()) == Some("db")) {
            let c = open(p.to_str().unwrap());
            println!("agy open {}: {:?}", p.display(), c.as_ref().map(|c| c.query_row("select count(*) from steps", [], |r| r.get::<_, i64>(0))));
        }
        for (_, p) in dbs.iter().rev().filter(|(_, p)| p.extension().and_then(|x| x.to_str()) == Some("db")).take(20) {
            let turns = pairs(agy_page(p.to_str().unwrap(), None, MAX_MESSAGES));
            if turns.iter().any(|t| t.0 == "a") {
                show("agy", turns);
                break;
            }
        }
    }
}
