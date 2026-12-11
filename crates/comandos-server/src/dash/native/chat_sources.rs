//! Where the chat of each agent lives and how to read it. Claude Code and Codex
//! keep one JSONL per conversation (`chat.rs`); Oh My Pi too, under
//! `~/.omp/agent/sessions/<folder>/`; OpenCode keeps every session in one SQLite
//! base; Antigravity keeps one SQLite base per conversation with protobuf steps.
use super::chat::{MAX_MESSAGES, clip, noise, tool_line};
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
            token.push_str(&format!(":{}:{}:{}", meta.ino(), meta.len(), meta.mtime_nsec()));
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
fn open(db: &str) -> rusqlite::Result<Connection> {
    let flags = OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX | OpenFlags::SQLITE_OPEN_URI;
    let conn = Connection::open_with_flags(format!("file:{db}?mode=ro"), flags)?;
    match conn.query_row("select count(*) from sqlite_master", [], |r| r.get::<_, i64>(0)) {
        Ok(_) => Ok(conn),
        Err(_) => Connection::open_with_flags(format!("file:{db}?immutable=1"), flags),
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

/// `(role, text)` pairs in order, merging consecutive tool lines like `chat::parse`.
#[derive(Default)]
struct Turns(Vec<(&'static str, String)>);

impl Turns {
    fn push(&mut self, role: &'static str, text: String) {
        if role == "t"
            && let Some(last) = self.0.last_mut()
            && last.0 == "t"
        {
            last.1.push('\n');
            last.1.push_str(&text);
            return;
        }
        self.0.push((role, text));
    }
    fn say(&mut self, role: &'static str, text: &str) {
        if !noise(text) {
            self.push(role, clip(text));
        }
    }
    fn done(self) -> Vec<(&'static str, String)> {
        let skip = self.0.len().saturating_sub(MAX_MESSAGES);
        self.0.into_iter().skip(skip).collect()
    }
}

/// The latest messages of an OpenCode session: what the person wrote, the answers
/// and one line per tool.
pub fn opencode_messages(db: &str, session: &str) -> Vec<(&'static str, String)> {
    let Ok(conn) = open(db) else { return Vec::new() };
    let Ok(mut stmt) = conn.prepare(
        "select m.data, p.data from part p join message m on m.id = p.message_id \
         where p.session_id = ?1 order by p.time_created desc, p.id desc limit 3000",
    ) else {
        return Vec::new();
    };
    let Ok(rows) = stmt.query_map(params![session], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?))) else {
        return Vec::new();
    };
    let mut rows: Vec<(String, String)> = rows.flatten().collect();
    rows.reverse();
    opencode_turns(rows.iter().map(|(m, p)| (m.as_str(), p.as_str())))
}

pub fn opencode_turns<'a>(rows: impl Iterator<Item = (&'a str, &'a str)>) -> Vec<(&'static str, String)> {
    let mut out = Turns::default();
    for (message, part) in rows {
        let (Ok(message), Ok(part)) = (serde_json::from_str::<Value>(message), serde_json::from_str::<Value>(part)) else {
            continue;
        };
        let role = match message["role"].as_str() {
            Some("user") => "u",
            Some("assistant") => "a",
            _ => continue,
        };
        match part["type"].as_str() {
            // Text OpenCode adds by itself (a file it attached, a summary) is not conversation.
            Some("text") if part["synthetic"] != true && part["ignored"] != true => {
                out.say(role, part["text"].as_str().unwrap_or(""));
            }
            Some("tool") => {
                out.push("t", tool_line(part["tool"].as_str().unwrap_or("tool"), &part["state"]["input"]));
            }
            _ => {}
        }
    }
    out.done()
}

/// The latest messages of an Antigravity conversation. Step 14 is what the person
/// wrote (`19.2`); step 15 is the model's turn: its answer (`20.1`) and the tools
/// it calls (`20.7`: name `2`, arguments `3`). Thinking (`20.3`) stays out.
pub fn agy_messages(db: &str) -> Vec<(&'static str, String)> {
    let Ok(conn) = open(db) else { return Vec::new() };
    let Ok(mut stmt) = conn.prepare("select step_type, step_payload from steps where step_type in (14, 15) order by idx") else {
        return Vec::new();
    };
    let Ok(rows) = stmt.query_map([], |r| Ok((r.get::<_, i64>(0)?, r.get::<_, Option<Vec<u8>>>(1)?))) else {
        return Vec::new();
    };
    let rows: Vec<(i64, Vec<u8>)> = rows.flatten().filter_map(|(k, b)| Some((k, b?))).collect();
    agy_turns(rows.iter().map(|(k, b)| (*k, b.as_slice())))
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

pub fn agy_turns<'a>(steps: impl Iterator<Item = (i64, &'a [u8])>) -> Vec<(&'static str, String)> {
    let mut out = Turns::default();
    for (kind, payload) in steps {
        match kind {
            14 => {
                if let Some(input) = field(payload, 19) {
                    out.say("u", utf8(field(input, 2)));
                }
            }
            15 => {
                let Some(turn) = field(payload, 20) else { continue };
                out.say("a", utf8(field(turn, 1)));
                for call in fields(turn, 7) {
                    let name = utf8(field(call, 2));
                    let args = Value::String(utf8(field(call, 3)).to_owned());
                    out.push("t", tool_line(if name.is_empty() { "tool" } else { name }, &args));
                }
            }
            _ => {}
        }
    }
    out.done()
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
        show("opencode", opencode_messages(&db, &sid));
        // The newest Antigravity conversation with an answer in it.
        let mut dbs: Vec<_> = std::fs::read_dir(home.join(".gemini/antigravity-cli/conversations")).unwrap().flatten().map(|e| (e.metadata().unwrap().modified().unwrap(), e.path())).collect();
        dbs.sort();
        if let Some((_, p)) = dbs.iter().rev().find(|(_, p)| p.extension().and_then(|x| x.to_str()) == Some("db")) {
            let c = open(p.to_str().unwrap());
            println!("agy open {}: {:?}", p.display(), c.as_ref().map(|c| c.query_row("select count(*) from steps", [], |r| r.get::<_, i64>(0))));
        }
        for (_, p) in dbs.iter().rev().filter(|(_, p)| p.extension().and_then(|x| x.to_str()) == Some("db")).take(20) {
            let turns = agy_messages(p.to_str().unwrap());
            if turns.iter().any(|t| t.0 == "a") {
                show("agy", turns);
                break;
            }
        }
    }
}
