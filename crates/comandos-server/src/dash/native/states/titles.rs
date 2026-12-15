//! The short title of a Claude conversation, for the split chips of the chat view.
//!
//! Claude Code appends `{"type":"ai-title","aiTitle":…}` to its transcript as the
//! conversation goes, and `{"type":"custom-title","customTitle":…}` when the person
//! renames it (`/rename`); both repeat. The newest custom title wins, else the
//! newest AI title. Transcripts reach hundreds of MB, so each one is read once from
//! its last [`FIRST_READ`] bytes and afterwards only the bytes it grew.
use serde_json::Value;
use std::collections::HashMap;
use std::fs::File;
use std::io::{Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};
use std::sync::{LazyLock, Mutex};
use std::time::{Duration, Instant};

/// How much of a transcript's end is read the first time it is seen.
const FIRST_READ: u64 = 2 * 1024 * 1024;
/// Most bytes read per poll when a transcript grew (a long tool result).
const STEP_READ: u64 = 4 * 1024 * 1024;
/// A conversation id without a transcript is looked up again after this.
const MISSING_TTL: Duration = Duration::from_secs(60);
/// Longest title sent; Claude's are a few words.
const MAX_CHARS: usize = 60;

#[derive(Default)]
struct Seen {
    /// Bytes of the transcript already read (always at a line end).
    read: u64,
    custom: String,
    ai: String,
}

#[derive(Default)]
struct Cache {
    paths: HashMap<String, PathBuf>,
    missing: HashMap<String, Instant>,
    seen: HashMap<PathBuf, Seen>,
}

static CACHE: LazyLock<Mutex<Cache>> = LazyLock::new(Mutex::default);

/// The title of Claude conversation `sid`, or empty.
pub fn claude_title(home: &Path, sid: &str) -> String {
    if !valid_sid(sid) {
        return String::new();
    }
    let mut cache = CACHE.lock().unwrap_or_else(|e| e.into_inner());
    let path = match cache.paths.get(sid) {
        Some(p) => p.clone(),
        None => {
            if cache.missing.get(sid).is_some_and(|at| at.elapsed() < MISSING_TTL) {
                return String::new();
            }
            match locate(home, sid) {
                Some(p) => {
                    cache.missing.remove(sid);
                    cache.paths.insert(sid.to_owned(), p.clone());
                    p
                }
                None => {
                    cache.missing.insert(sid.to_owned(), Instant::now());
                    return String::new();
                }
            }
        }
    };
    let seen = cache.seen.entry(path.clone()).or_default();
    if update(&path, seen).is_err() {
        cache.seen.remove(&path);
        cache.paths.remove(sid);
        return String::new();
    }
    let seen = &cache.seen[&path];
    let title = if seen.custom.is_empty() { &seen.ai } else { &seen.custom };
    shorten(title)
}

fn valid_sid(sid: &str) -> bool {
    sid.len() == 36 && sid.chars().all(|c| c.is_ascii_hexdigit() || c == '-')
}

/// `<config>/projects/*/<sid>.jsonl` for `~/.claude` and every `~/.claude-accounts/*`.
fn locate(home: &Path, sid: &str) -> Option<PathBuf> {
    let mut configs = vec![home.join(".claude")];
    if let Ok(dir) = std::fs::read_dir(home.join(".claude-accounts")) {
        configs.extend(dir.flatten().map(|e| e.path()).filter(|p| p.is_dir()));
    }
    let name = format!("{sid}.jsonl");
    for config in configs {
        let Ok(projects) = std::fs::read_dir(config.join("projects")) else { continue };
        for project in projects.flatten() {
            let candidate = project.path().join(&name);
            if candidate.is_file() {
                return Some(candidate);
            }
        }
    }
    None
}

/// Reads what the transcript grew since the last call and keeps the newest titles.
fn update(path: &Path, seen: &mut Seen) -> std::io::Result<()> {
    let mut file = File::open(path)?;
    let len = file.metadata()?.len();
    if len < seen.read {
        // Rewritten from scratch: start over.
        *seen = Seen::default();
    }
    if len == seen.read {
        return Ok(());
    }
    let first = seen.read == 0 && seen.custom.is_empty() && seen.ai.is_empty();
    let limit = if first { FIRST_READ } else { STEP_READ };
    let from = seen.read.max(len.saturating_sub(limit));
    file.seek(SeekFrom::Start(from))?;
    let mut bytes = Vec::with_capacity((len - from) as usize);
    file.take(len - from).read_to_end(&mut bytes)?;
    // Only whole lines: a line still being written is read on the next call.
    let Some(end) = bytes.iter().rposition(|b| *b == b'\n') else {
        return Ok(());
    };
    let mut start = 0;
    if from > seen.read || (from > 0 && first) {
        // Jumped into the middle of a line: skip to the next one.
        match bytes.iter().position(|b| *b == b'\n') {
            Some(i) => start = i + 1,
            None => return Ok(()),
        }
    }
    if start <= end {
        scan(&bytes[start..=end], seen);
    }
    seen.read = from + end as u64 + 1;
    Ok(())
}

fn scan(bytes: &[u8], seen: &mut Seen) {
    for line in bytes.split(|b| *b == b'\n') {
        let custom = contains(line, b"\"custom-title\"");
        if !custom && !contains(line, b"\"ai-title\"") {
            continue;
        }
        let Ok(v) = serde_json::from_slice::<Value>(line) else { continue };
        match v["type"].as_str() {
            Some("custom-title") => {
                if let Some(t) = v["customTitle"].as_str().map(str::trim).filter(|t| !t.is_empty()) {
                    seen.custom = t.to_owned();
                }
            }
            Some("ai-title") => {
                if let Some(t) = v["aiTitle"].as_str().map(str::trim).filter(|t| !t.is_empty()) {
                    seen.ai = t.to_owned();
                }
            }
            _ => {}
        }
    }
}

fn contains(hay: &[u8], needle: &[u8]) -> bool {
    hay.windows(needle.len()).any(|w| w == needle)
}

fn shorten(title: &str) -> String {
    let one_line: String = title.split_whitespace().collect::<Vec<_>>().join(" ");
    match one_line.char_indices().nth(MAX_CHARS) {
        Some((cut, _)) => format!("{}…", one_line[..cut].trim_end()),
        None => one_line,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;

    fn transcript(dir: &Path, account: Option<&str>, sid: &str) -> PathBuf {
        let config = match account {
            Some(a) => dir.join(".claude-accounts").join(a),
            None => dir.join(".claude"),
        };
        let project = config.join("projects/-p");
        std::fs::create_dir_all(&project).unwrap();
        project.join(format!("{sid}.jsonl"))
    }

    fn append(path: &Path, text: &str) {
        let mut f = std::fs::OpenOptions::new().create(true).append(true).open(path).unwrap();
        f.write_all(text.as_bytes()).unwrap();
    }

    #[test]
    fn the_newest_title_wins_and_a_rename_beats_claude_s_own() {
        let home = std::env::temp_dir().join(format!("comandos-titles-{}", std::process::id()));
        let sid = "11111111-2222-3333-4444-555555555555";
        let path = transcript(&home, Some("work"), sid);
        append(&path, "{\"type\":\"user\",\"message\":\"hola\"}\n");
        append(&path, &format!("{{\"type\":\"ai-title\",\"aiTitle\":\"Primer tema\",\"sessionId\":\"{sid}\"}}\n"));
        assert_eq!(claude_title(&home, sid), "Primer tema");
        append(&path, &format!("{{\"type\":\"ai-title\",\"aiTitle\":\"Arreglo del dictado\",\"sessionId\":\"{sid}\"}}\n"));
        assert_eq!(claude_title(&home, sid), "Arreglo del dictado");
        // A line still being written is not read yet.
        append(&path, "{\"type\":\"custom-title\",\"customTitle\":\"Mi nom");
        assert_eq!(claude_title(&home, sid), "Arreglo del dictado");
        append(&path, "bre\"}\n");
        assert_eq!(claude_title(&home, sid), "Mi nombre");
        append(&path, &format!("{{\"type\":\"ai-title\",\"aiTitle\":\"Otro\",\"sessionId\":\"{sid}\"}}\n"));
        assert_eq!(claude_title(&home, sid), "Mi nombre");
        let _ = std::fs::remove_dir_all(&home);
    }

    #[test]
    fn a_huge_transcript_is_read_from_its_end_and_bad_ids_are_refused() {
        let home = std::env::temp_dir().join(format!("comandos-titles-big-{}", std::process::id()));
        let sid = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee";
        let path = transcript(&home, None, sid);
        append(&path, "{\"type\":\"ai-title\",\"aiTitle\":\"Viejo\"}\n");
        let filler = format!("{{\"type\":\"assistant\",\"t\":\"{}\"}}\n", "x".repeat(1000));
        append(&path, &filler.repeat((FIRST_READ / 1000) as usize + 10));
        append(&path, "{\"type\":\"ai-title\",\"aiTitle\":\"  Titulo   largo de una conversación que no cabe en la ficha del split nunca jamás\"}\n");
        let t = claude_title(&home, sid);
        assert!(t.starts_with("Titulo largo de una"), "{t}");
        assert!(t.ends_with('…') && t.chars().count() <= MAX_CHARS + 1, "{t}");
        assert_eq!(claude_title(&home, "../../etc/passwd"), "");
        assert_eq!(claude_title(&home, "00000000-0000-0000-0000-000000000000"), "");
        let _ = std::fs::remove_dir_all(&home);
    }
}
