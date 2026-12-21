//! `comandos hook agy [EVENTO]`: transcripción de `adapters/agy-hooks.sh` (hooks
//! planos de Antigravity CLI en `~/.gemini/config/hooks.json`). El payload es
//! camelCase y no trae el evento (llega como argumento). Registra el proceso `agy`
//! antecesor en `native-processes/<pid>.json` (el bloque `python3 -c` del bash),
//! entrega el evento al pipeline de `hook claude` y responde `{}` (no intervenir).
use super::adapter::{arg, jq_get, jq_values, notify, proc_stat, pwd};
use super::input::{clock, env_bytes};
use super::py;
use super::state_file::mktemp;
use comandos_store::usage_import::{Pb, pb_fields};
use rusqlite::{Connection, OpenFlags};
use serde_json::Value;
use std::ffi::OsStr;
use std::io::{Read, Write};
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::DirBuilderExt;
use std::path::{Path, PathBuf};

const MAX_FULL_BYTES: usize = 60_000;

pub fn run(args: &[String]) -> i32 {
    let mut raw = Vec::new();
    let _ = std::io::stdin().read_to_end(&mut raw);
    if std::env::var_os("COMANDOS_SILENT_AGENT").is_some_and(|v| v == "1") {
        println!("{{}}");
        return 0;
    }
    let event = args
        .first()
        .filter(|e| !e.is_empty())
        .map_or("done", String::as_str);
    let home = PathBuf::from(OsStr::from_bytes(&env_bytes("HOME")));
    let _ = record_process(&home, super::text::strip_nl(&raw), event);
    let values = jq_values(&raw);
    let mut cwd = jq_get(&values, |v| {
        let paths = super::adapter::get(v, "workspacePaths")?;
        let first = match paths {
            Value::Array(items) => items.first().unwrap_or(&Value::Null),
            Value::Null => &Value::Null,
            _ => return Err(()),
        };
        Ok(Some(if super::adapter::truthy(first) {
            first.clone()
        } else {
            Value::String(String::new())
        }))
    });
    if cwd.is_empty() {
        cwd = pwd();
    }
    // El bash lo lanzaba en segundo plano y callado; aquí corre en proceso.
    // Cuando `event == "working"`, `notify` -> `claude::run` entra en `UserPromptSubmit`
    // y envía en segundo plano `POST /api/session/context-prompt` al tablero local.
    let mut notify_args = vec![
        arg("--agent"),
        arg("agy"),
        arg("--event"),
        arg(event),
        arg("--cwd"),
        cwd,
    ];
    if let Some(full) = reply_text(&home, &values, event) {
        notify_args.push(arg("--full"));
        notify_args.push(full.into_bytes());
    }
    notify(&notify_args);
    println!("{{}}");
    0
}

fn clip_utf8(text: &str, max_bytes: usize) -> &str {
    if text.len() <= max_bytes {
        return text;
    }
    let mut end = max_bytes;
    while end > 0 && !text.is_char_boundary(end) {
        end -= 1;
    }
    &text[..end]
}

fn pb_bytes(buf: &[u8], want: u64) -> Option<&[u8]> {
    pb_fields(buf)?
        .into_iter()
        .find_map(|(f, v)| (f == want).then_some(v).and_then(Pb::bytes))
}

/// Extrae el texto de respuesta de un paso `step_type = 15` (`20 -> 1`).
fn step15_text(payload: &[u8]) -> Option<String> {
    let turn = pb_bytes(payload, 20)?;
    let text = std::str::from_utf8(pb_bytes(turn, 1)?).ok()?.trim();
    (!text.is_empty()).then(|| text.to_owned())
}

fn open_ro(db: &Path) -> rusqlite::Result<Connection> {
    let flags = OpenFlags::SQLITE_OPEN_READ_ONLY
        | OpenFlags::SQLITE_OPEN_NO_MUTEX
        | OpenFlags::SQLITE_OPEN_URI;
    let path = db
        .to_str()
        .ok_or_else(|| rusqlite::Error::InvalidPath(db.to_path_buf()))?;
    let conn = Connection::open_with_flags(format!("file:{path}?mode=ro"), flags)?;
    match conn.query_row("select count(*) from sqlite_master", [], |r| {
        r.get::<_, i64>(0)
    }) {
        Ok(_) => Ok(conn),
        Err(_) => Connection::open_with_flags(format!("file:{path}?immutable=1"), flags),
    }
}

/// Lee la última respuesta no vacía del asistente desde la base SQLite de `agy`.
fn last_assistant_text(db: &Path) -> Option<String> {
    if !db.is_file() {
        return None;
    }
    let conn = open_ro(db).ok()?;
    let mut stmt = conn
        .prepare("SELECT step_payload FROM steps WHERE step_type = 15 ORDER BY idx DESC LIMIT 12")
        .ok()?;
    let rows = stmt
        .query_map([], |r| r.get::<_, Option<Vec<u8>>>(0))
        .ok()?;
    for payload in rows.flatten().flatten() {
        if let Some(text) = step15_text(&payload) {
            return Some(text);
        }
    }
    None
}

fn reply_text(home: &Path, values: &[Value], event: &str) -> Option<String> {
    if event != "done" {
        return None;
    }
    for value in values {
        if let Some(obj) = value.as_object() {
            for key in ["response", "lastAssistantMessage", "message", "text"] {
                if let Some(text) = obj.get(key).and_then(Value::as_str).map(str::trim)
                    && !text.is_empty()
                {
                    return Some(clip_utf8(text, MAX_FULL_BYTES).to_owned());
                }
            }
        }
    }
    let sid = values.iter().find_map(|v| {
        v.as_object()?
            .get("conversationId")
            .and_then(Value::as_str)
            .filter(|s| sid_ok(s))
    })?;
    let db = home
        .join(".gemini/antigravity-cli/conversations")
        .join(format!("{sid}.db"));
    let text = last_assistant_text(&db)?;
    Some(clip_utf8(&text, MAX_FULL_BYTES).to_owned())
}

fn sid_ok(s: &str) -> bool {
    (1..=256).contains(&s.len())
        && s.bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
}

fn model_ok(s: &str) -> bool {
    (1..=200).contains(&s.len())
        && s.bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"_.:/-".contains(&b))
}

/// `Path(os.fsdecode(argv[0])).name`.
fn path_name(argv0: &[u8]) -> &[u8] {
    let trimmed = &argv0[..argv0.iter().rposition(|&b| b != b'/').map_or(0, |i| i + 1)];
    let start = trimmed
        .iter()
        .rposition(|&b| b == b'/')
        .map_or(0, |i| i + 1);
    &trimmed[start..]
}

/// El bloque de Python: liga la observación a un `agy` antecesor real (como mucho
/// diez niveles por encima de este proceso), nunca a la última sesión de la carpeta.
fn record_process(home: &Path, raw: &[u8], event: &str) -> Option<()> {
    let data = py::json_load(raw)?;
    let data = data.as_object()?;
    let sid = data
        .get("conversationId")
        .map_or(Some(""), Value::as_str)?
        .to_string();
    if !sid_ok(&sid) {
        return None;
    }
    // El `python3` del bash empezaba por su padre: el propio proceso del hook.
    let mut pid = std::process::id();
    let mut found = None;
    for _ in 0..10 {
        #[cfg(target_os = "macos")]
        let argv = {
            let args = crate::agent_procs::proc_cmdline(Path::new("/proc"), i64::from(pid));
            args.first()?.as_bytes().to_vec()
        };
        #[cfg(not(target_os = "macos"))]
        let argv = std::fs::read(format!("/proc/{pid}/cmdline")).ok()?;
        let (parent, start) = proc_stat(pid)?;
        let argv0 = argv.split(|&b| b == 0).next().unwrap_or_default();
        if path_name(argv0) == b"agy" {
            found = Some(start);
            break;
        }
        pid = parent;
    }
    let start = found?;
    let mut text = format!(
        "{{\"pid\": {pid}, \"start\": \"{start}\", \"harness\": \"agy\", \"sessionId\": \"{sid}\", \"parentId\": \"\", \"busy\": {}, \"updatedAt\": {}",
        event == "working",
        clock().1
    );
    if let Some(model) = data.get("modelName").and_then(Value::as_str)
        && model_ok(model)
    {
        text.push_str(&format!(", \"model\": \"{model}\""));
    }
    text.push('}');
    let root = home.join(".claude/hooks/native-processes");
    super::state_file::write_process(home, &root, pid, text.as_bytes(), clock().1, || {
        if let Some(parent) = root.parent() {
            std::fs::create_dir_all(parent).ok()?;
        }
        match std::fs::DirBuilder::new().mode(0o700).create(&root) {
            Ok(()) => {}
            Err(_) if root.is_dir() => {}
            Err(_) => return None,
        }
        let (temp, mut file) = mktemp(&root, b".agy-", 8, "")?;
        file.write_all(text.as_bytes()).ok()?;
        drop(file);
        std::fs::rename(&temp, root.join(format!("{pid}.json"))).ok()
    })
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

    fn pb_len(field: u64, data: &[u8]) -> Vec<u8> {
        let mut out = Vec::new();
        varint((field << 3) | 2, &mut out);
        varint(data.len() as u64, &mut out);
        out.extend_from_slice(data);
        out
    }

    fn step15_payload(answer: Option<&str>, tool_name: Option<&str>) -> Vec<u8> {
        let mut turn = Vec::new();
        if let Some(text) = answer {
            turn.extend(pb_len(1, text.as_bytes()));
        }
        if let Some(name) = tool_name {
            let call = pb_len(2, name.as_bytes());
            turn.extend(pb_len(7, &call));
        }
        pb_len(20, &turn)
    }

    #[test]
    fn last_assistant_text_skips_tool_only_step15_rows() {
        let root = std::env::temp_dir().join(format!(
            "comandos-agy-hook-db-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir_all(&root).unwrap();
        let db = root.join("conv-1.db");
        let conn = Connection::open(&db).unwrap();
        conn.execute(
            "CREATE TABLE steps (idx INTEGER PRIMARY KEY, step_type INTEGER, step_payload BLOB)",
            [],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO steps (idx, step_type, step_payload) VALUES (?1, ?2, ?3)",
            rusqlite::params![1, 15, step15_payload(Some("Older reply"), None)],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO steps (idx, step_type, step_payload) VALUES (?1, ?2, ?3)",
            rusqlite::params![2, 15, step15_payload(Some("Final answer with utf8: café"), None)],
        )
        .unwrap();
        // Tool-only step 15 (no field 1) and whitespace-only step 15 after the real reply.
        conn.execute(
            "INSERT INTO steps (idx, step_type, step_payload) VALUES (?1, ?2, ?3)",
            rusqlite::params![3, 15, step15_payload(None, Some("run_command"))],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO steps (idx, step_type, step_payload) VALUES (?1, ?2, ?3)",
            rusqlite::params![4, 15, step15_payload(Some("   \n  "), Some("read_file"))],
        )
        .unwrap();
        drop(conn);

        assert_eq!(
            last_assistant_text(&db).as_deref(),
            Some("Final answer with utf8: café")
        );

        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn reply_text_prefers_stdin_and_falls_back_to_db() {
        let root = std::env::temp_dir().join(format!(
            "comandos-agy-reply-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        let convs = root.join(".gemini/antigravity-cli/conversations");
        std::fs::create_dir_all(&convs).unwrap();
        let db = convs.join("conv-abc.db");
        let conn = Connection::open(&db).unwrap();
        conn.execute(
            "CREATE TABLE steps (idx INTEGER PRIMARY KEY, step_type INTEGER, step_payload BLOB)",
            [],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO steps (idx, step_type, step_payload) VALUES (?1, ?2, ?3)",
            rusqlite::params![1, 15, step15_payload(Some("From SQLite"), None)],
        )
        .unwrap();
        drop(conn);

        let from_stdin = jq_values(br#"{"conversationId":"conv-abc","response":"From stdin"}"#);
        assert_eq!(
            reply_text(&root, &from_stdin, "done").as_deref(),
            Some("From stdin")
        );
        assert_eq!(reply_text(&root, &from_stdin, "working"), None);

        let from_db = jq_values(br#"{"conversationId":"conv-abc"}"#);
        assert_eq!(
            reply_text(&root, &from_db, "done").as_deref(),
            Some("From SQLite")
        );

        assert_eq!(clip_utf8("áéíóú", 3), "á");

        let _ = std::fs::remove_dir_all(&root);
    }
}
