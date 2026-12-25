//! Deterministic Skill Fleet Auditor & Candidate Queue (0 LLM tokens).
//!
//! Monitors:
//! - Canonical skill spec (`~/.agents/skills/*/SKILL.md`: frontmatter, lengths, lines, scripts)
//! - Cross-provider sync across `agy`, `claude`, `codex` (broken symlinks, missing, divergent copies)
//! - Header token/char budget vs 16,000-char cap
//! - Pairwise TF-IDF cosine similarity collisions (sibling hijacking)
//! - 60-day Claude JSONL usage & demotion candidates (manual / project-local)
//! - Pending skill candidates queued by agents or hooks (`skill-candidate add`)

use crate::{Result, skills};
use chrono::Utc;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::{
    collections::{BTreeMap, BTreeSet, HashMap, HashSet},
    fs,
    io::{BufRead, BufReader, Write},
    os::unix::fs::PermissionsExt,
    path::{Path, PathBuf},
    time::{Duration, SystemTime, UNIX_EPOCH},
};

pub const HEADER_BUDGET_CHARS: usize = 16_000;
pub const DESC_WARN_CHARS: usize = 240;
pub const DESC_FAIL_CHARS: usize = 270;
pub const SKILL_MD_WARN_LINES: usize = 100;
pub const SKILL_MD_FAIL_LINES: usize = 500;
pub const COLLISION_WARN: f64 = 0.35;
pub const COLLISION_HIGH: f64 = 0.50;
pub const USAGE_WINDOW_DAYS: u64 = 60;
const MAX_JSONL_FILES: usize = 400;
const MAX_JSONL_BYTES_PER_FILE: usize = 4 * 1024 * 1024;

const STOP_WORDS: &[&str] = &[
    "the", "and", "for", "with", "that", "this", "from", "when", "use", "using", "into", "your",
    "any", "all", "are", "not", "can", "also", "only", "before", "after", "about", "para", "con",
    "los", "las", "del", "una", "uno", "por", "que", "usar", "usa", "cuando", "como", "sobre",
    "sin", "mas", "solo", "todo", "todos", "sus", "desde", "hasta", "entre", "esta", "este",
    "skill", "skills", "agent", "agente", "agentes", "tool", "tools", "user", "usuario",
];

const SIDE_EFFECT_HINTS: &[&str] = &[
    "deploy", "publicar", "publish", "enviar", "send", "delete", "borrar", "comprar", "vender",
    "release", "push", "migra", "pauta", "ads", "pagar", "pago", "wallet", "x402", "bitso",
    "bybit", "telegram", "whatsapp", "gmail", "mail", "correo", "resend", "mandrill",
];

const PROJECT_SPECIFIC_PREFIXES: &[&str] = &[
    "merauto-", "sava-", "lola-", "guero-", "bufalo-", "samuel-", "easy-outfit", "codemagic-",
    "mrp-", "push-mrp", "scarlett-", "agentia-", "jesus-", "0xjesus-", "0xai-", "comandos-",
];

pub fn audit_snapshot_path(home: &Path) -> PathBuf {
    home.join(".local/state/comandos/skills-audit.json")
}

pub fn radar_snapshot_path(home: &Path) -> PathBuf {
    home.join(".local/state/comandos/skills-radar.json")
}

pub fn forge_config_path(home: &Path) -> PathBuf {
    home.join(".config/comandos/skill-forge.json")
}

pub fn candidates_dir(home: &Path) -> PathBuf {
    home.join(".local/state/comandos/skill-candidates")
}

pub fn sessions_log_path(home: &Path) -> PathBuf {
    candidates_dir(home).join("sessions.jsonl")
}

pub const RADAR_SOURCES: &[(&str, &str)] = &[
    ("agentskills-spec", "https://agentskills.io/specification"),
    (
        "anthropic-skills-spec",
        "https://raw.githubusercontent.com/anthropics/skills/main/spec/agent-skills-spec.md",
    ),
];

pub fn candidates_queue_path(home: &Path) -> PathBuf {
    candidates_dir(home).join("queue.jsonl")
}

pub fn candidates_dismissed_path(home: &Path) -> PathBuf {
    candidates_dir(home).join("dismissed.jsonl")
}

#[derive(Debug, Clone)]
struct SkillRecord {
    name: String,
    folder: String,
    description: String,
    header_chars: usize,
    manual_only: bool,
    fingerprint: String,
}

#[derive(Debug, Clone)]
struct ProviderSpec {
    id: &'static str,
    rel_dir: &'static str,
    supports_disable_model_invocation: bool,
}

const AUDIT_PROVIDERS: &[ProviderSpec] = &[
    ProviderSpec {
        id: "agy",
        rel_dir: ".gemini/config/skills",
        supports_disable_model_invocation: false,
    },
    ProviderSpec {
        id: "claude",
        rel_dir: ".claude/skills",
        supports_disable_model_invocation: true,
    },
    ProviderSpec {
        id: "codex",
        rel_dir: ".codex/skills",
        supports_disable_model_invocation: false,
    },
];

fn fold_ascii(text: &str) -> String {
    text.chars()
        .flat_map(char::to_lowercase)
        .map(|c| match c {
            'á' | 'à' | 'ä' | 'â' => 'a',
            'é' | 'è' | 'ë' | 'ê' => 'e',
            'í' | 'ì' | 'ï' | 'î' => 'i',
            'ó' | 'ò' | 'ö' | 'ô' => 'o',
            'ú' | 'ù' | 'ü' | 'û' => 'u',
            'ñ' => 'n',
            c => c,
        })
        .collect()
}

fn tokenize(text: &str) -> Vec<String> {
    fold_ascii(text)
        .split(|c: char| !c.is_alphanumeric())
        .filter(|w| w.len() >= 3 && !STOP_WORDS.contains(w))
        .map(str::to_owned)
        .collect()
}

fn unquote_yaml(raw: &str) -> String {
    let trimmed = raw.trim();
    if trimmed.len() >= 2
        && ((trimmed.starts_with('"') && trimmed.ends_with('"'))
            || (trimmed.starts_with('\'') && trimmed.ends_with('\'')))
    {
        let inner = &trimmed[1..trimmed.len() - 1];
        if trimmed.starts_with('"') {
            inner.replace("\\\"", "\"").replace("\\\\", "\\")
        } else {
            inner.replace("''", "'")
        }
    } else {
        trimmed.to_owned()
    }
}

/// Parses minimal YAML frontmatter from `SKILL.md`.
/// Returns `(fields_map, body_str)` or `None` if frontmatter delimiters are missing.
fn parse_frontmatter(content: &str) -> Option<(BTreeMap<String, String>, &str)> {
    let rest = content
        .strip_prefix("---\n")
        .or_else(|| content.strip_prefix("---\r\n"))?;
    let mut offset = 0usize;
    let mut end_start = None;
    let mut body_start = None;
    for line in rest.split_inclusive('\n') {
        let trimmed = line.trim_end_matches(&['\r', '\n'][..]);
        if trimmed == "---" {
            end_start = Some(offset);
            body_start = Some(offset + line.len());
            break;
        }
        offset += line.len();
    }
    let end = end_start?;
    let fm_text = &rest[..end];
    let body = &rest[body_start.unwrap_or(end)..];

    let mut fields: BTreeMap<String, String> = BTreeMap::new();
    let mut current_key: Option<String> = None;
    for raw_line in fm_text.lines() {
        let trimmed = raw_line.trim();
        if trimmed.is_empty() || trimmed.starts_with('#') {
            continue;
        }
        let indented = raw_line.starts_with(' ') || raw_line.starts_with('\t');
        if indented {
            if let Some(ref k) = current_key
                && let Some(val) = fields.get_mut(k)
            {
                if !val.is_empty() {
                    val.push(' ');
                }
                val.push_str(trimmed);
            }
            continue;
        }
        if let Some((k, v)) = raw_line.split_once(':') {
            let key = k.trim().to_owned();
            let val = v.trim();
            if val == "|" || val == ">" || val == "|-" || val == ">-" {
                fields.insert(key.clone(), String::new());
                current_key = Some(key);
            } else {
                fields.insert(key.clone(), unquote_yaml(val));
                current_key = Some(key);
            }
        }
    }
    Some((fields, body))
}

fn valid_skill_name(name: &str) -> bool {
    !name.is_empty()
        && name.len() <= 64
        && !name.starts_with('-')
        && !name.ends_with('-')
        && name
            .chars()
            .all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == '-')
}

fn check_scripts_dir(skill_dir: &Path, skill_name: &str, issues: &mut Vec<Value>) {
    let scripts_dir = skill_dir.join("scripts");
    if !scripts_dir.is_dir() {
        return;
    }
    let Ok(entries) = fs::read_dir(&scripts_dir) else {
        return;
    };
    for entry in entries.flatten() {
        let path = entry.path();
        let fname = entry.file_name().to_string_lossy().to_string();
        if fname.starts_with('.') {
            continue;
        }
        let Ok(meta) = fs::metadata(&path) else {
            issues.push(json!({
                "skill": skill_name,
                "severity": "error",
                "kind": "script_unreadable",
                "detail": format!("scripts/{fname} cannot be read")
            }));
            continue;
        };
        if !meta.is_file() {
            continue;
        }
        if meta.len() == 0 {
            issues.push(json!({
                "skill": skill_name,
                "severity": "warn",
                "kind": "script_empty",
                "detail": format!("scripts/{fname} is empty")
            }));
        }
        let ext = path.extension().and_then(|e| e.to_str()).unwrap_or("");
        if matches!(ext, "sh" | "py") && (meta.permissions().mode() & 0o111 == 0) {
            issues.push(json!({
                "skill": skill_name,
                "severity": "info",
                "kind": "script_not_executable",
                "detail": format!("scripts/{fname} lacks +x permission")
            }));
        }
    }
}

fn check_deep_refs(body: &str, skill_name: &str, issues: &mut Vec<Value>) {
    // Flag local markdown links deeper than one directory level (e.g. `references/sub/foo.md`).
    let mut rest = body;
    while let Some(idx) = rest.find("](") {
        let after = &rest[idx + 2..];
        let Some(end) = after.find(')') else {
            break;
        };
        let target = after[..end].trim();
        rest = &after[end + 1..];
        if target.starts_with("http://")
            || target.starts_with("https://")
            || target.starts_with("file://")
            || target.starts_with('#')
            || target.starts_with('/')
            || target.starts_with('~')
            || target.starts_with("../")
        {
            continue;
        }
        let clean = target.split('#').next().unwrap_or(target);
        if clean.matches('/').count() >= 2 {
            issues.push(json!({
                "skill": skill_name,
                "severity": "warn",
                "kind": "deep_reference",
                "detail": format!("reference '{clean}' is nested >1 level deep")
            }));
            break;
        }
    }
}

fn compute_tfidf_collisions(records: &[SkillRecord]) -> Vec<Value> {
    let n = records.len();
    if n < 2 {
        return Vec::new();
    }
    let docs: Vec<Vec<String>> = records
        .iter()
        .map(|r| tokenize(&format!("{} {}", r.name, r.description)))
        .collect();
    let mut df: HashMap<String, usize> = HashMap::new();
    for tokens in &docs {
        let uniq: HashSet<&String> = tokens.iter().collect();
        for t in uniq {
            *df.entry(t.clone()).or_insert(0) += 1;
        }
    }
    let nf = n as f64;
    let vecs: Vec<(HashMap<String, f64>, f64)> = docs
        .iter()
        .map(|tokens| {
            let mut tf: HashMap<String, f64> = HashMap::new();
            for t in tokens {
                *tf.entry(t.clone()).or_insert(0.0) += 1.0;
            }
            let mut weights: HashMap<String, f64> = HashMap::with_capacity(tf.len());
            let mut norm_sq = 0.0;
            for (term, count) in tf {
                let d = *df.get(&term).unwrap_or(&1) as f64;
                let idf = ((nf + 1.0) / (d + 1.0)).ln() + 1.0;
                let w = count * idf;
                norm_sq += w * w;
                weights.insert(term, w);
            }
            (weights, norm_sq.sqrt())
        })
        .collect();

    let mut pairs: Vec<(f64, usize, usize, Vec<String>)> = Vec::new();
    for i in 0..n {
        let (ref wi, ni) = vecs[i];
        if ni <= f64::EPSILON {
            continue;
        }
        for j in (i + 1)..n {
            let (ref wj, nj) = vecs[j];
            if nj <= f64::EPSILON {
                continue;
            }
            let mut dot = 0.0;
            let mut shared: Vec<(f64, String)> = Vec::new();
            let (smaller, larger) = if wi.len() <= wj.len() {
                (wi, wj)
            } else {
                (wj, wi)
            };
            for (term, &va) in smaller {
                if let Some(&vb) = larger.get(term) {
                    let prod = va * vb;
                    dot += prod;
                    shared.push((prod, term.clone()));
                }
            }
            let sim = dot / (ni * nj);
            if sim.is_finite() && sim >= COLLISION_WARN {
                shared.sort_by(|a, b| b.0.total_cmp(&a.0));
                let top_terms: Vec<String> = shared.into_iter().take(4).map(|(_, t)| t).collect();
                pairs.push((sim, i, j, top_terms));
            }
        }
    }
    pairs.sort_by(|a, b| b.0.total_cmp(&a.0));
    pairs
        .into_iter()
        .take(12)
        .map(|(sim, i, j, shared_terms)| {
            let rounded = (sim * 100.0).round() / 100.0;
            json!({
                "a": records[i].name,
                "b": records[j].name,
                "score": rounded,
                "severity": if sim >= COLLISION_HIGH { "high" } else { "warn" },
                "sharedTerms": shared_terms,
            })
        })
        .collect()
}

fn scan_claude_usage_60d(home: &Path, skill_names: &[String]) -> (HashMap<String, usize>, usize) {
    let mut counts: HashMap<String, usize> = skill_names.iter().map(|s| (s.clone(), 0)).collect();
    let projects_dir = home.join(".claude/projects");
    if !projects_dir.is_dir() || skill_names.is_empty() {
        return (counts, 0);
    }
    let cutoff = SystemTime::now()
        .checked_sub(Duration::from_secs(USAGE_WINDOW_DAYS * 86_400))
        .unwrap_or(UNIX_EPOCH);

    let mut files: Vec<(SystemTime, PathBuf)> = Vec::new();
    let Ok(proj_entries) = fs::read_dir(&projects_dir) else {
        return (counts, 0);
    };
    for proj in proj_entries.flatten() {
        let ppath = proj.path();
        if !ppath.is_dir() {
            continue;
        }
        let Ok(sub) = fs::read_dir(&ppath) else {
            continue;
        };
        for item in sub.flatten() {
            let path = item.path();
            if path.extension().and_then(|e| e.to_str()) != Some("jsonl") {
                continue;
            }
            if let Ok(meta) = fs::metadata(&path)
                && let Ok(mtime) = meta.modified()
                && mtime >= cutoff
            {
                files.push((mtime, path));
            }
        }
    }
    files.sort_by(|a, b| b.0.cmp(&a.0));
    files.truncate(MAX_JSONL_FILES);
    let scanned_files = files.len();

    // Pre-build search needles per skill so each line scan is lightweight.
    let needles: Vec<(String, String, String)> = skill_names
        .iter()
        .map(|s| (s.clone(), format!("/{s}/SKILL.md"), format!("\"skill\":\"{s}\"")))
        .collect();

    for (_, path) in files {
        let Ok(file) = fs::File::open(&path) else {
            continue;
        };
        let mut reader = BufReader::new(file);
        let mut buf = String::new();
        let mut bytes_read = 0usize;
        let mut seen_in_session: HashSet<usize> = HashSet::new();
        while bytes_read < MAX_JSONL_BYTES_PER_FILE {
            buf.clear();
            let Ok(n) = reader.read_line(&mut buf) else {
                break;
            };
            if n == 0 {
                break;
            }
            bytes_read += n;
            // Fast skip lines that cannot possibly reference a skill invocation.
            if !buf.contains("SKILL.md") && !buf.contains("\"skill\"") {
                continue;
            }
            for (idx, (_, path_needle, tool_needle)) in needles.iter().enumerate() {
                if !seen_in_session.contains(&idx)
                    && (buf.contains(path_needle.as_str()) || buf.contains(tool_needle.as_str()))
                {
                    seen_in_session.insert(idx);
                }
            }
        }
        for idx in seen_in_session {
            if let Some(c) = counts.get_mut(&needles[idx].0) {
                *c += 1;
            }
        }
    }
    (counts, scanned_files)
}

fn demotion_reasons(r: &SkillRecord, uses_60d: usize) -> Vec<&'static str> {
    let mut reasons = Vec::new();
    let lower_name = r.name.to_ascii_lowercase();
    let folded_desc = fold_ascii(&r.description);
    if PROJECT_SPECIFIC_PREFIXES
        .iter()
        .any(|p| lower_name.starts_with(p))
    {
        reasons.push("project_specific");
    }
    if SIDE_EFFECT_HINTS
        .iter()
        .any(|h| lower_name.contains(h) || folded_desc.contains(h))
    {
        reasons.push("external_side_effect");
    }
    if uses_60d == 0 {
        reasons.push("zero_uses_60d");
    }
    reasons
}

pub fn list_pending_candidates(home: &Path) -> Vec<Value> {
    let mut dismissed: HashSet<String> = HashSet::new();
    if let Ok(raw) = fs::read_to_string(candidates_dismissed_path(home)) {
        for line in raw.lines() {
            if let Ok(v) = serde_json::from_str::<Value>(line)
                && let Some(id) = v.get("id").and_then(Value::as_str)
            {
                dismissed.insert(id.to_owned());
            }
        }
    }
    let Ok(raw) = fs::read_to_string(candidates_queue_path(home)) else {
        return Vec::new();
    };
    let mut items = Vec::new();
    for line in raw.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }
        if let Ok(v) = serde_json::from_str::<Value>(trimmed) {
            let id = v.get("id").and_then(Value::as_str).unwrap_or("");
            if !id.is_empty() && !dismissed.contains(id) {
                items.push(v);
            }
        }
    }
    items.reverse();
    items
}

pub fn list_archived_candidates(home: &Path) -> Vec<Value> {
    let mut archived_meta: HashMap<String, Value> = HashMap::new();
    if let Ok(raw) = fs::read_to_string(candidates_dismissed_path(home)) {
        for line in raw.lines() {
            if let Ok(v) = serde_json::from_str::<Value>(line)
                && let Some(id) = v.get("id").and_then(Value::as_str)
            {
                archived_meta.insert(id.to_owned(), v);
            }
        }
    }
    if archived_meta.is_empty() {
        return Vec::new();
    }
    let Ok(raw) = fs::read_to_string(candidates_queue_path(home)) else {
        return Vec::new();
    };
    let mut items = Vec::new();
    for line in raw.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }
        if let Ok(mut v) = serde_json::from_str::<Value>(trimmed) {
            let id = v.get("id").and_then(Value::as_str).unwrap_or("").to_owned();
            if let Some(meta) = archived_meta.get(&id) {
                if let Some(obj) = v.as_object_mut() {
                    obj.insert(
                        "archivedAt".into(),
                        meta.get("dismissedAt").cloned().unwrap_or(Value::Null),
                    );
                    obj.insert(
                        "reason".into(),
                        meta.get("reason").cloned().unwrap_or(json!("archived_by_user")),
                    );
                }
                items.push(v);
            }
        }
    }
    items.reverse();
    items
}

pub fn restore_candidate(home: &Path, id: &str) -> Result<Value> {
    let target = id.trim();
    if target.is_empty() {
        return Err("Missing candidate ID to restore".into());
    }
    let path = candidates_dismissed_path(home);
    let raw = fs::read_to_string(&path)
        .map_err(|_| format!("Candidate '{target}' not found in archive"))?;
    let mut kept = Vec::new();
    let mut removed = false;
    for line in raw.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }
        let is_target = serde_json::from_str::<Value>(trimmed)
            .ok()
            .and_then(|v| v.get("id").and_then(Value::as_str).map(|s| s == target))
            .unwrap_or(false);
        if is_target {
            removed = true;
        } else {
            kept.push(trimmed.to_owned());
        }
    }
    if !removed {
        return Err(format!("Candidate '{target}' not found in archive"));
    }
    let tmp = path.with_extension("jsonl.tmp");
    let content = if kept.is_empty() {
        String::new()
    } else {
        format!("{}\n", kept.join("\n"))
    };
    fs::write(&tmp, content).map_err(|e| format!("Failed writing archive temp: {e}"))?;
    fs::rename(&tmp, &path).map_err(|e| format!("Failed updating archive: {e}"))?;
    Ok(json!({"id": target, "restored": true}))
}

pub fn add_candidate(
    home: &Path,
    summary: &str,
    repo: Option<&str>,
    evidence: Option<&str>,
) -> Result<Value> {
    let cleaned: String = summary
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ");
    if cleaned.is_empty() {
        return Err("Missing candidate summary (non-empty description required)".into());
    }
    let summary_bounded: String = cleaned.chars().take(300).collect();
    let now = Utc::now();
    let ts = now.to_rfc3339();
    let date_tag = now.format("%Y%m%d").to_string();
    let mut hasher = Sha256::new();
    hasher.update(summary_bounded.as_bytes());
    hasher.update(ts.as_bytes());
    let digest = format!("{:x}", hasher.finalize());
    let id = format!("sc-{date_tag}-{}", &digest[..6]);

    let record = json!({
        "id": id,
        "createdAt": ts,
        "summary": summary_bounded,
        "repo": repo.unwrap_or(""),
        "evidence": evidence.unwrap_or(""),
        "source": "explicit",
    });

    let dir = candidates_dir(home);
    fs::create_dir_all(&dir).map_err(|e| format!("Failed creating {}: {e}", dir.display()))?;
    let mut file = fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(candidates_queue_path(home))
        .map_err(|e| format!("Failed opening candidate queue: {e}"))?;
    writeln!(file, "{record}").map_err(|e| format!("Failed writing candidate: {e}"))?;
    Ok(record)
}

pub fn dismiss_candidate(home: &Path, id: &str, reason: Option<&str>) -> Result<Value> {
    let target = id.trim();
    if target.is_empty() {
        return Err("Missing candidate ID to dismiss".into());
    }
    let pending = list_pending_candidates(home);
    if !pending
        .iter()
        .any(|c| c.get("id").and_then(Value::as_str) == Some(target))
    {
        return Err(format!("Candidate '{target}' not found in pending queue"));
    }
    let record = json!({
        "id": target,
        "dismissedAt": Utc::now().to_rfc3339(),
        "reason": reason.unwrap_or("dismissed_by_user"),
    });
    let dir = candidates_dir(home);
    fs::create_dir_all(&dir).map_err(|e| format!("Failed creating {}: {e}", dir.display()))?;
    let mut file = fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(candidates_dismissed_path(home))
        .map_err(|e| format!("Failed opening dismissed log: {e}"))?;
    writeln!(file, "{record}").map_err(|e| format!("Failed writing dismissal: {e}"))?;
    Ok(record)
}

pub fn audit(home: &Path) -> Value {
    let canonical_dir = home.join(".agents/skills");
    let mut records: Vec<SkillRecord> = Vec::new();
    let mut spec_issues: Vec<Value> = Vec::new();
    let mut canonical_map: BTreeMap<String, SkillRecord> = BTreeMap::new();

    if let Ok(entries) = fs::read_dir(&canonical_dir) {
        let mut dirs: Vec<(String, PathBuf)> = entries
            .flatten()
            .filter_map(|e| {
                let name = e.file_name().to_string_lossy().to_string();
                let path = e.path();
                (!name.starts_with('.') && path.is_dir()).then_some((name, path))
            })
            .collect();
        dirs.sort_by(|a, b| a.0.cmp(&b.0));

        for (folder, path) in dirs {
            let skill_md = path.join("SKILL.md");
            let content = match fs::read_to_string(&skill_md) {
                Ok(c) => c,
                Err(_) => {
                    spec_issues.push(json!({
                        "skill": folder,
                        "severity": "error",
                        "kind": "missing_or_invalid_skill_md",
                        "detail": "SKILL.md missing or invalid UTF-8"
                    }));
                    continue;
                }
            };
            let lines = content.lines().count();
            let Some((fm, body)) = parse_frontmatter(&content) else {
                spec_issues.push(json!({
                    "skill": folder,
                    "severity": "error",
                    "kind": "missing_frontmatter",
                    "detail": "SKILL.md missing YAML frontmatter (---)"
                }));
                continue;
            };
            let name = fm.get("name").cloned().unwrap_or_default();
            let desc = fm.get("description").cloned().unwrap_or_default();
            let manual_only = fm
                .get("disable-model-invocation")
                .is_some_and(|v| v.eq_ignore_ascii_case("true"));

            if name.is_empty() {
                spec_issues.push(json!({
                    "skill": folder,
                    "severity": "error",
                    "kind": "missing_name",
                    "detail": "frontmatter missing 'name'"
                }));
            } else {
                if !valid_skill_name(&name) {
                    spec_issues.push(json!({
                        "skill": folder,
                        "severity": "warn",
                        "kind": "invalid_name_format",
                        "detail": format!("name '{name}' violates lowercase/digits/hyphens <=64 rule")
                    }));
                }
                if name != folder {
                    spec_issues.push(json!({
                        "skill": folder,
                        "severity": "warn",
                        "kind": "name_folder_mismatch",
                        "detail": format!("frontmatter name '{name}' != folder '{folder}'")
                    }));
                }
            }

            let desc_chars = desc.chars().count();
            if desc_chars == 0 {
                spec_issues.push(json!({
                    "skill": folder,
                    "severity": "error",
                    "kind": "empty_description",
                    "detail": "frontmatter missing non-empty 'description'"
                }));
            } else if desc_chars > DESC_FAIL_CHARS {
                spec_issues.push(json!({
                    "skill": folder,
                    "severity": "error",
                    "kind": "description_over_hard_cap",
                    "detail": format!("description is {desc_chars} chars (hard cap {DESC_FAIL_CHARS})")
                }));
            } else if desc_chars > DESC_WARN_CHARS {
                spec_issues.push(json!({
                    "skill": folder,
                    "severity": "warn",
                    "kind": "description_over_warn",
                    "detail": format!("description is {desc_chars} chars (target <= {DESC_WARN_CHARS})")
                }));
            }

            if lines > SKILL_MD_FAIL_LINES {
                spec_issues.push(json!({
                    "skill": folder,
                    "severity": "error",
                    "kind": "skill_md_too_long",
                    "detail": format!("SKILL.md has {lines} lines (max {SKILL_MD_FAIL_LINES})")
                }));
            } else if lines > SKILL_MD_WARN_LINES {
                spec_issues.push(json!({
                    "skill": folder,
                    "severity": "info",
                    "kind": "skill_md_over_100_lines",
                    "detail": format!("SKILL.md has {lines} lines (target < {SKILL_MD_WARN_LINES})")
                }));
            }

            check_scripts_dir(&path, &folder, &mut spec_issues);
            check_deep_refs(body, &folder, &mut spec_issues);

            let effective_name = if name.is_empty() { folder.clone() } else { name };
            let header_chars = effective_name.chars().count() + desc_chars + 6;
            let fp = skills::fingerprint(&path).unwrap_or_default();
            let rec = SkillRecord {
                name: effective_name,
                folder: folder.clone(),
                description: desc,
                header_chars,
                manual_only,
                fingerprint: fp,
            };
            canonical_map.insert(folder, rec.clone());
            records.push(rec);
        }
    }

    // Cross-provider sync & per-provider ambient header budget.
    let mut providers_summary: Vec<Value> = Vec::new();
    let mut sync_issues: Vec<Value> = Vec::new();
    let mut broken_symlinks = 0usize;
    let mut over_budget_providers = 0usize;

    for prov in AUDIT_PROVIDERS {
        let pdir = home.join(prov.rel_dir);
        let mut seen: BTreeSet<String> = BTreeSet::new();
        let mut total_linked = 0usize;
        let mut ambient_count = 0usize;
        let mut header_chars = 0usize;
        let mut prov_broken = 0usize;
        let mut prov_divergent = 0usize;
        let mut prov_orphan = 0usize;

        if let Ok(entries) = fs::read_dir(&pdir) {
            for entry in entries.flatten() {
                let fname = entry.file_name().to_string_lossy().to_string();
                if fname.starts_with('.') {
                    continue;
                }
                let path = entry.path();
                let Ok(lmeta) = fs::symlink_metadata(&path) else {
                    continue;
                };
                if lmeta.file_type().is_symlink() && !path.exists() {
                    broken_symlinks += 1;
                    prov_broken += 1;
                    sync_issues.push(json!({
                        "provider": prov.id,
                        "skill": fname,
                        "severity": "error",
                        "kind": "broken_symlink",
                        "detail": format!("broken symlink in {}", prov.rel_dir)
                    }));
                    continue;
                }
                if !path.is_dir() {
                    continue;
                }
                seen.insert(fname.clone());
                total_linked += 1;
                if let Some(canon) = canonical_map.get(&fname) {
                    if !lmeta.file_type().is_symlink() {
                        let local_fp = skills::fingerprint(&path).unwrap_or_default();
                        if !local_fp.is_empty() && local_fp != canon.fingerprint {
                            prov_divergent += 1;
                            sync_issues.push(json!({
                                "provider": prov.id,
                                "skill": fname,
                                "severity": "warn",
                                "kind": "divergent_copy",
                                "detail": format!("non-symlink copy in {} differs from canonical ~/.agents/skills/{fname}", prov.rel_dir)
                            }));
                        }
                    }
                    let counted_ambient =
                        !(prov.supports_disable_model_invocation && canon.manual_only);
                    if counted_ambient {
                        ambient_count += 1;
                        header_chars += canon.header_chars;
                    }
                } else {
                    prov_orphan += 1;
                    ambient_count += 1;
                    if let Ok(raw) = fs::read_to_string(path.join("SKILL.md"))
                        && let Some((fm, _)) = parse_frontmatter(&raw)
                    {
                        let d = fm.get("description").map(|s| s.chars().count()).unwrap_or(0);
                        header_chars += fname.chars().count() + d + 6;
                    }
                    sync_issues.push(json!({
                        "provider": prov.id,
                        "skill": fname,
                        "severity": "info",
                        "kind": "non_canonical_skill",
                        "detail": format!("exists in {} but not in ~/.agents/skills", prov.rel_dir)
                    }));
                }
            }
        }

        let mut prov_missing = 0usize;
        for canon_folder in canonical_map.keys() {
            if !seen.contains(canon_folder) {
                prov_missing += 1;
                sync_issues.push(json!({
                    "provider": prov.id,
                    "skill": canon_folder,
                    "severity": "warn",
                    "kind": "missing_in_provider",
                    "detail": format!("canonical skill not linked in {}", prov.rel_dir)
                }));
            }
        }

        let over_budget = header_chars > HEADER_BUDGET_CHARS;
        if over_budget {
            over_budget_providers += 1;
        }
        providers_summary.push(json!({
            "provider": prov.id,
            "dir": prov.rel_dir,
            "total": total_linked,
            "ambient": ambient_count,
            "headerChars": header_chars,
            "estTokens": header_chars / 4,
            "budgetChars": HEADER_BUDGET_CHARS,
            "overBudget": over_budget,
            "broken": prov_broken,
            "missing": prov_missing,
            "divergent": prov_divergent,
            "orphan": prov_orphan,
        }));
    }

    let collisions = compute_tfidf_collisions(&records);
    let high_collisions = collisions
        .iter()
        .filter(|c| c.get("severity").and_then(Value::as_str) == Some("high"))
        .count();

    let all_names: Vec<String> = records.iter().map(|r| r.name.clone()).collect();
    let (usage_60d, claude_sessions_scanned) = scan_claude_usage_60d(home, &all_names);

    let mut demotion_candidates: Vec<Value> = Vec::new();
    let mut zero_use_count = 0usize;
    for r in &records {
        let uses = *usage_60d.get(&r.name).unwrap_or(&0);
        if uses == 0 {
            zero_use_count += 1;
        }
        if r.manual_only {
            continue;
        }
        let reasons = demotion_reasons(r, uses);
        // Require at least 2 signals (e.g. project_specific + zero_uses_60d, or external_side_effect + zero_uses_60d).
        if reasons.len() >= 2 {
            demotion_candidates.push(json!({
                "skill": r.name,
                "folder": r.folder,
                "uses60d": uses,
                "headerChars": r.header_chars,
                "reasons": reasons,
            }));
        }
    }
    demotion_candidates.sort_by(|a, b| {
        b["reasons"]
            .as_array()
            .map_or(0, Vec::len)
            .cmp(&a["reasons"].as_array().map_or(0, Vec::len))
            .then_with(|| {
                b["headerChars"]
                    .as_u64()
                    .unwrap_or(0)
                    .cmp(&a["headerChars"].as_u64().unwrap_or(0))
            })
    });
    let total_demotion_candidates = demotion_candidates.len();
    demotion_candidates.truncate(20);

    let pending_candidates = list_pending_candidates(home);
    let pending_count = pending_candidates.len();
    let archived_candidates = list_archived_candidates(home);
    let archived_count = archived_candidates.len();

    let spec_errors = spec_issues
        .iter()
        .filter(|i| i.get("severity").and_then(Value::as_str) == Some("error"))
        .count();
    let spec_warns = spec_issues
        .iter()
        .filter(|i| i.get("severity").and_then(Value::as_str) == Some("warn"))
        .count();
    let sync_warns = sync_issues
        .iter()
        .filter(|i| i.get("severity").and_then(Value::as_str) == Some("warn"))
        .count();

    let canonical_header_chars: usize = records.iter().map(|r| r.header_chars).sum();
    let max_provider_header_chars = providers_summary
        .iter()
        .filter_map(|p| p.get("headerChars").and_then(Value::as_u64))
        .max()
        .unwrap_or(canonical_header_chars as u64) as usize;

    let verdict = if broken_symlinks > 0 || over_budget_providers > 0 || spec_errors > 0 {
        "ROJO"
    } else if high_collisions > 0 || sync_warns > 0 || spec_warns > 0 {
        "AMARILLO"
    } else {
        "VERDE"
    };

    let now_secs = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);

    json!({
        "ok": verdict == "VERDE",
        "verdict": verdict,
        "generatedAtSecs": now_secs,
        "generatedAt": Utc::now().to_rfc3339(),
        "totals": {
            "canonical": records.len(),
            "canonicalHeaderChars": canonical_header_chars,
            "canonicalEstTokens": canonical_header_chars / 4,
            "maxProviderHeaderChars": max_provider_header_chars,
            "budgetChars": HEADER_BUDGET_CHARS,
            "budgetPct": ((max_provider_header_chars as f64 / HEADER_BUDGET_CHARS as f64) * 100.0).round(),
            "brokenSymlinks": broken_symlinks,
            "specErrors": spec_errors,
            "specWarns": spec_warns,
            "syncWarns": sync_warns,
            "collisions": collisions.len(),
            "highCollisions": high_collisions,
            "zeroUse60d": zero_use_count,
            "claudeSessionsScanned": claude_sessions_scanned,
            "demotionCandidates": total_demotion_candidates,
            "pendingCandidates": pending_count,
            "archivedCandidates": archived_count,
        },
        "providers": providers_summary,
        "topCollisions": collisions,
        "specIssues": spec_issues.into_iter().take(40).collect::<Vec<_>>(),
        "syncIssues": sync_issues.into_iter().take(40).collect::<Vec<_>>(),
        "demotionCandidates": demotion_candidates,
        "pendingCandidates": pending_candidates.into_iter().take(15).collect::<Vec<_>>(),
        "archivedCandidates": archived_candidates.into_iter().take(25).collect::<Vec<_>>(),
        "radar": load_radar_snapshot(home),
    })
}

pub fn load_radar_snapshot(home: &Path) -> Value {
    fs::read_to_string(radar_snapshot_path(home))
        .ok()
        .and_then(|raw| serde_json::from_str::<Value>(&raw).ok())
        .unwrap_or(Value::Null)
}

fn normalize_command_skeleton(cmd: &str) -> Option<String> {
    let first = cmd.lines().next().unwrap_or("").trim();
    if first.len() < 12 || first.starts_with('#') {
        return None;
    }
    let parts: Vec<&str> = first.split_whitespace().collect();
    if parts.len() < 2 {
        return None;
    }
    let head = parts[0];
    // Skip trivial read-only shell navigation commands.
    if matches!(
        head,
        "ls" | "cd" | "pwd" | "cat" | "head" | "tail" | "echo" | "rg" | "grep" | "find" | "git"
    ) && parts.len() <= 3
    {
        return None;
    }
    let mut norm = Vec::with_capacity(parts.len().min(6));
    for p in parts.iter().take(6) {
        if p.starts_with('/') || p.starts_with("~/") {
            norm.push("<PATH>");
        } else if p.len() >= 7 && p.chars().all(|c| c.is_ascii_hexdigit()) {
            norm.push("<SHA>");
        } else if p.chars().all(|c| c.is_ascii_digit()) {
            norm.push("<N>");
        } else {
            norm.push(*p);
        }
    }
    Some(norm.join(" "))
}

/// Deterministic offline miner over recent session transcripts (0 LLM tokens).
/// Surfaces repeated command workflows across >=3 sessions and >=2 repos,
/// or explicit reusability cues from user prompts, skipping already dismissed/queued items.
pub fn mine_candidates(home: &Path, write: bool) -> Result<Value> {
    let existing_pending = list_pending_candidates(home);
    let mut known_summaries: HashSet<String> = existing_pending
        .iter()
        .filter_map(|v| v.get("summary").and_then(Value::as_str).map(fold_ascii))
        .collect();
    let mut dismissed_fingerprints: HashSet<String> = HashSet::new();
    if let Ok(raw) = fs::read_to_string(candidates_dismissed_path(home)) {
        for line in raw.lines() {
            if let Ok(v) = serde_json::from_str::<Value>(line) {
                if let Some(fp) = v.get("fingerprint").and_then(Value::as_str) {
                    dismissed_fingerprints.insert(fp.to_owned());
                }
                if let Some(id) = v.get("id").and_then(Value::as_str) {
                    dismissed_fingerprints.insert(id.to_owned());
                }
            }
        }
    }

    let cutoff = SystemTime::now()
        .checked_sub(Duration::from_secs(30 * 86_400))
        .unwrap_or(UNIX_EPOCH);
    let mut files: Vec<(SystemTime, String, PathBuf)> = Vec::new();

    // 1. Hook-recorded sessions (`sessions.jsonl`)
    if let Ok(raw) = fs::read_to_string(sessions_log_path(home)) {
        for line in raw.lines().rev().take(200) {
            if let Ok(v) = serde_json::from_str::<Value>(line)
                && let Some(tp) = v.get("transcript").and_then(Value::as_str)
            {
                let p = PathBuf::from(tp);
                if let Ok(meta) = fs::metadata(&p)
                    && let Ok(mt) = meta.modified()
                    && mt >= cutoff
                {
                    let cwd = v
                        .get("cwd")
                        .and_then(Value::as_str)
                        .unwrap_or("unknown")
                        .to_owned();
                    files.push((mt, cwd, p));
                }
            }
        }
    }

    // 2. Claude project JSONLs modified in last 30 days
    let projects_dir = home.join(".claude/projects");
    if let Ok(proj_entries) = fs::read_dir(&projects_dir) {
        for proj in proj_entries.flatten() {
            let ppath = proj.path();
            if !ppath.is_dir() {
                continue;
            }
            let repo_label = proj.file_name().to_string_lossy().to_string();
            let Ok(sub) = fs::read_dir(&ppath) else {
                continue;
            };
            for item in sub.flatten() {
                let path = item.path();
                if path.extension().and_then(|e| e.to_str()) != Some("jsonl") {
                    continue;
                }
                if let Ok(meta) = fs::metadata(&path)
                    && let Ok(mt) = meta.modified()
                    && mt >= cutoff
                {
                    files.push((mt, repo_label.clone(), path));
                }
            }
        }
    }

    let mut seen_paths: HashSet<PathBuf> = HashSet::new();
    files.sort_by(|a, b| b.0.cmp(&a.0));
    files.retain(|(_, _, p)| seen_paths.insert(p.clone()));
    files.truncate(200);

    // Map command skeleton -> (session_count, distinct_repos, sample_transcript)
    let mut cmd_stats: HashMap<String, (usize, BTreeSet<String>, String)> = HashMap::new();
    for (_, repo, path) in &files {
        let Ok(file) = fs::File::open(path) else {
            continue;
        };
        let mut reader = BufReader::new(file);
        let mut buf = String::new();
        let mut bytes_read = 0usize;
        let mut seen_cmds: HashSet<String> = HashSet::new();
        while bytes_read < 2 * 1024 * 1024 {
            buf.clear();
            let Ok(n) = reader.read_line(&mut buf) else {
                break;
            };
            if n == 0 {
                break;
            }
            bytes_read += n;
            if !buf.contains("\"command\"") {
                continue;
            }
            if let Ok(v) = serde_json::from_str::<Value>(&buf) {
                let mut stack = vec![&v];
                while let Some(node) = stack.pop() {
                    if let Some(obj) = node.as_object() {
                        if let Some(c) = obj.get("command").and_then(Value::as_str)
                            && let Some(skel) = normalize_command_skeleton(c)
                        {
                            seen_cmds.insert(skel);
                        }
                        for val in obj.values() {
                            if val.is_object() || val.is_array() {
                                stack.push(val);
                            }
                        }
                    } else if let Some(arr) = node.as_array() {
                        for val in arr {
                            if val.is_object() || val.is_array() {
                                stack.push(val);
                            }
                        }
                    }
                }
            }
        }
        let tp_str = path.to_string_lossy().to_string();
        for skel in seen_cmds {
            let entry = cmd_stats
                .entry(skel)
                .or_insert_with(|| (0, BTreeSet::new(), tp_str.clone()));
            entry.0 += 1;
            entry.1.insert(repo.clone());
        }
    }

    let mut ranked: Vec<(usize, usize, String, Vec<String>, String)> = cmd_stats
        .into_iter()
        .filter(|(_, (count, repos, _))| *count >= 3 && repos.len() >= 2)
        .map(|(skel, (count, repos, tp))| {
            let rlist: Vec<String> = repos.into_iter().take(4).collect();
            (count, rlist.len(), skel, rlist, tp)
        })
        .collect();
    ranked.sort_by(|a, b| b.1.cmp(&a.1).then_with(|| b.0.cmp(&a.0)));

    let mut proposed = Vec::new();
    for (count, repo_count, skel, repos, sample_tp) in ranked {
        if proposed.len() >= 5 {
            break;
        }
        let summary = format!("Repeated workflow across {repo_count} repos ({count}x): `{skel}`");
        let folded = fold_ascii(&summary);
        let mut h = Sha256::new();
        h.update(skel.as_bytes());
        let fp = format!("{:x}", h.finalize());
        if known_summaries.contains(&folded) || dismissed_fingerprints.contains(&fp) {
            continue;
        }
        known_summaries.insert(folded);
        let evidence = format!(
            "occurrences={count}, repos={}, sample_transcript={sample_tp}",
            repos.join(", ")
        );
        if write {
            if let Ok(mut rec) = add_candidate(home, &summary, repos.first().map(String::as_str), Some(&evidence)) {
                if let Some(obj) = rec.as_object_mut() {
                    obj.insert("source".into(), json!("miner"));
                    obj.insert("fingerprint".into(), json!(fp));
                }
                proposed.push(rec);
            }
        } else {
            proposed.push(json!({
                "summary": summary,
                "occurrences": count,
                "repos": repos,
                "evidence": evidence,
                "fingerprint": fp,
            }));
        }
    }

    Ok(json!({
        "ok": true,
        "sessionsScanned": files.len(),
        "written": write,
        "proposedCount": proposed.len(),
        "proposed": proposed,
    }))
}

/// Read-only upstream Agent Skills specification radar (0 LLM tokens when hash unchanged).
pub fn run_radar(home: &Path, write: bool) -> Result<Value> {
    let prev = load_radar_snapshot(home);
    let prev_hashes: BTreeMap<String, String> = prev
        .get("sources")
        .and_then(Value::as_array)
        .map(|arr| {
            arr.iter()
                .filter_map(|s| {
                    Some((
                        s.get("id")?.as_str()?.to_owned(),
                        s.get("sha256")?.as_str()?.to_owned(),
                    ))
                })
                .collect()
        })
        .unwrap_or_default();

    let client = reqwest::blocking::Client::builder()
        .connect_timeout(Duration::from_secs(5))
        .timeout(Duration::from_secs(12))
        .user_agent("comandos-skills-radar/1.0")
        .build()
        .map_err(|e| format!("Failed initializing HTTP client for radar: {e}"))?;

    let mut sources = Vec::new();
    let mut changed = Vec::new();
    let mut fetch_errors = Vec::new();

    for (id, url) in RADAR_SOURCES {
        match client.get(*url).send() {
            Ok(resp) if resp.status().is_success() => {
                let text = resp.text().unwrap_or_default();
                let normalized: String = text.split_whitespace().collect::<Vec<_>>().join(" ");
                let mut h = Sha256::new();
                h.update(normalized.as_bytes());
                let sha = format!("{:x}", h.finalize());
                let prev_sha = prev_hashes.get(*id).cloned();
                let did_change = prev_sha.as_ref().is_some_and(|p| p != &sha);
                if did_change {
                    changed.push(json!({
                        "id": id,
                        "url": url,
                        "previousSha": prev_sha,
                        "currentSha": sha,
                    }));
                }
                sources.push(json!({
                    "id": id,
                    "url": url,
                    "sha256": sha,
                    "bytes": normalized.len(),
                    "changed": did_change,
                }));
            }
            Ok(resp) => {
                fetch_errors.push(format!("{id}: HTTP {}", resp.status()));
                if let Some(old) = prev_hashes.get(*id) {
                    sources.push(json!({
                        "id": id,
                        "url": url,
                        "sha256": old,
                        "changed": false,
                        "error": format!("HTTP {}", resp.status()),
                    }));
                }
            }
            Err(e) => {
                fetch_errors.push(format!("{id}: {e}"));
                if let Some(old) = prev_hashes.get(*id) {
                    sources.push(json!({
                        "id": id,
                        "url": url,
                        "sha256": old,
                        "changed": false,
                        "error": e.to_string(),
                    }));
                }
            }
        }
    }

    let status = if !changed.is_empty() {
        "update_available"
    } else if prev_hashes.is_empty() && !sources.is_empty() {
        "baseline"
    } else if !fetch_errors.is_empty() && sources.is_empty() {
        "error"
    } else {
        "up_to_date"
    };

    let proposal = if !changed.is_empty() {
        Some(
            "Upstream Agent Skills spec changed. Review diff with `0x-deep-research` and propose a patch to ~/.agents/skills/write-a-skill/references/best-practices.md (never auto-apply)."
        )
    } else {
        None
    };

    let report = json!({
        "ok": status != "error",
        "status": status,
        "checkedAt": Utc::now().to_rfc3339(),
        "changedCount": changed.len(),
        "changed": changed,
        "sources": sources,
        "errors": fetch_errors,
        "proposal": proposal,
    });

    if write {
        let path = radar_snapshot_path(home);
        if let Some(parent) = path.parent() {
            fs::create_dir_all(parent)
                .map_err(|e| format!("Failed creating {}: {e}", parent.display()))?;
        }
        let tmp = path.with_extension("json.tmp");
        let serialized =
            serde_json::to_string_pretty(&report).map_err(|e| format!("JSON error: {e}"))?;
        fs::write(&tmp, serialized).map_err(|e| format!("Write error: {e}"))?;
        fs::rename(&tmp, &path).map_err(|e| format!("Rename error: {e}"))?;
    }
    Ok(report)
}

fn binary_available(home: &Path, bin: &str) -> bool {
    if home.join(".local/bin").join(bin).is_file() {
        return true;
    }
    std::env::var_os("PATH").is_some_and(|paths| {
        std::env::split_paths(&paths).any(|dir| dir.join(bin).is_file())
    })
}

/// Selects the strongest available AI model from `~/.config/comandos/skill-forge.json`
/// (or built-in priority order) and returns a ready-to-launch Forge session specification.
pub fn forge_candidate_spec(home: &Path, id: &str) -> Result<Value> {
    let target = id.trim();
    let pending = list_pending_candidates(home);
    let candidate = pending
        .into_iter()
        .find(|c| c.get("id").and_then(Value::as_str) == Some(target))
        .ok_or_else(|| format!("Candidate '{target}' not found in pending queue"))?;

    let defaults = json!([
        {"agent": "claude", "model": "claude-fable-5-2", "effort": "max"},
        {"agent": "claude", "model": "claude-opus-5-5", "effort": "max"},
        {"agent": "agy", "model": "Gemini Neon (High)", "effort": "high"}
    ]);
    let priority: Vec<Value> = fs::read_to_string(forge_config_path(home))
        .ok()
        .and_then(|raw| serde_json::from_str::<Value>(&raw).ok())
        .and_then(|v| v.as_array().cloned())
        .filter(|arr| !arr.is_empty())
        .unwrap_or_else(|| defaults.as_array().cloned().unwrap_or_default());

    let chosen = priority
        .iter()
        .find(|item| {
            let agent = item.get("agent").and_then(Value::as_str).unwrap_or("claude");
            binary_available(home, agent)
        })
        .cloned()
        .unwrap_or_else(|| json!({"agent": "claude", "model": "claude-fable-5-2", "effort": "max"}));

    let agent = chosen["agent"].as_str().unwrap_or("claude").to_owned();
    let model = chosen["model"].as_str().unwrap_or("claude-fable-5-2").to_owned();
    let effort = chosen["effort"].as_str().unwrap_or("max").to_owned();
    let summary = candidate["summary"].as_str().unwrap_or("").to_owned();
    let repo = candidate["repo"].as_str().unwrap_or("").trim().to_owned();
    let evidence = candidate["evidence"].as_str().unwrap_or("").to_owned();
    let cwd = if !repo.is_empty() && Path::new(&repo).is_dir() {
        repo.clone()
    } else {
        home.to_string_lossy().to_string()
    };

    let short_label: String = summary.chars().take(24).collect();
    let prompt = format!(
        "Read ~/.agents/skills/write-a-skill/SKILL.md and ~/.agents/skills/write-a-skill/references/best-practices.md first, then forge an agnostic, 2026-spec Agent Skill for approved candidate {target}.\n\
         - Summary: {summary}\n\
         - Repo/context: {repo}\n\
         - Evidence: {evidence}\n\
         Follow the full pipeline (admission + zero-sum header budget check via `comandos skills-audit --json`, distill from real evidence/transcripts, English name & <=240c description, <100 lines, <=3 modules, 10+10 trigger eval against nearest siblings, cross-model mini-eval). If it passes all gates, install and run `comandos skill-candidate dismiss {target} --reason forged && comandos skills-audit --write`. If it fails any gate, explain why and do not install."
    );

    Ok(json!({
        "candidateId": target,
        "agent": agent,
        "model": model,
        "effort": effort,
        "cwd": cwd,
        "label": format!("Forge · {short_label}"),
        "prompt": prompt,
    }))
}

pub fn cli_skills_mine(home: &Path, args: &[String]) -> Result<i32> {
    let mut as_json = false;
    let mut write = false;
    for a in args {
        match a.as_str() {
            "--json" => as_json = true,
            "--write" | "--save" => write = true,
            "-h" | "--help" => {
                println!("Usage: comandos skills-mine [--write] [--json]");
                return Ok(0);
            }
            other => return Err(format!("Unknown flag for skills-mine: {other}")),
        }
    }
    let res = mine_candidates(home, write)?;
    if as_json {
        println!(
            "{}",
            serde_json::to_string_pretty(&res).map_err(|e| format!("JSON error: {e}"))?
        );
    } else {
        println!(
            "Mined {} sessions -> {} candidate(s) (written={})",
            res["sessionsScanned"].as_u64().unwrap_or(0),
            res["proposedCount"].as_u64().unwrap_or(0),
            write
        );
        if let Some(items) = res["proposed"].as_array() {
            for it in items {
                println!("- {}", it["summary"].as_str().unwrap_or(""));
            }
        }
    }
    Ok(0)
}

pub fn cli_skills_radar(home: &Path, args: &[String]) -> Result<i32> {
    let mut as_json = false;
    let mut write = false;
    for a in args {
        match a.as_str() {
            "--json" => as_json = true,
            "--write" | "--save" => write = true,
            "-h" | "--help" => {
                println!("Usage: comandos skills-radar [--write] [--json]");
                return Ok(0);
            }
            other => return Err(format!("Unknown flag for skills-radar: {other}")),
        }
    }
    let res = run_radar(home, write)?;
    if as_json {
        println!(
            "{}",
            serde_json::to_string_pretty(&res).map_err(|e| format!("JSON error: {e}"))?
        );
    } else {
        println!(
            "Skills Radar — status: {} | changed: {} | checkedAt: {}",
            res["status"].as_str().unwrap_or("?"),
            res["changedCount"].as_u64().unwrap_or(0),
            res["checkedAt"].as_str().unwrap_or("")
        );
        if let Some(p) = res["proposal"].as_str() {
            println!("Proposal: {p}");
        }
    }
    Ok(0)
}

pub fn run_and_save(home: &Path) -> Result<Value> {
    let report = audit(home);
    let path = audit_snapshot_path(home);
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent)
            .map_err(|e| format!("Failed creating {}: {e}", parent.display()))?;
    }
    let tmp = path.with_extension("json.tmp");
    let serialized =
        serde_json::to_string_pretty(&report).map_err(|e| format!("Serialize error: {e}"))?;
    fs::write(&tmp, serialized).map_err(|e| format!("Failed writing {}: {e}", tmp.display()))?;
    fs::rename(&tmp, &path).map_err(|e| format!("Failed replacing {}: {e}", path.display()))?;
    Ok(report)
}

/// Fast path for `GET /api/system-health`: loads snapshot from disk if fresh (< 24h)
/// and `!force_refresh`; regenerates and saves atomically if missing, corrupt, stale, or forced.
pub fn load_or_run(home: &Path, force_refresh: bool) -> Value {
    let path = audit_snapshot_path(home);
    if !force_refresh
        && let Ok(raw) = fs::read_to_string(&path)
        && let Ok(mut parsed) = serde_json::from_str::<Value>(&raw)
        && parsed.get("totals").is_some()
    {
        // Always overlay fresh pendingCandidates, archivedCandidates & radar snapshot (<1ms) so updates show immediately.
        let pending = list_pending_candidates(home);
        let pcount = pending.len();
        let archived = list_archived_candidates(home);
        let acount = archived.len();
        let radar = load_radar_snapshot(home);
        if let Some(obj) = parsed.as_object_mut() {
            obj.insert(
                "pendingCandidates".into(),
                Value::Array(pending.into_iter().take(15).collect()),
            );
            obj.insert(
                "archivedCandidates".into(),
                Value::Array(archived.into_iter().take(25).collect()),
            );
            obj.insert("radar".into(), radar);
            if let Some(totals) = obj.get_mut("totals").and_then(Value::as_object_mut) {
                totals.insert("pendingCandidates".into(), json!(pcount));
                totals.insert("archivedCandidates".into(), json!(acount));
            }
        }
        return parsed;
    }
    run_and_save(home).unwrap_or_else(|_| audit(home))
}

pub fn render_human_audit(report: &Value) -> String {
    let verdict = report["verdict"].as_str().unwrap_or("?");
    let t = &report["totals"];
    let mut out = format!(
        "ComandOS Skills Audit — Verdict: {verdict}\n\
         Canonical skills: {} | Max header: {}/{} chars (~{} tok, {}%)\n\
         Broken symlinks: {} | Spec errors/warns: {}/{} | Sync warns: {} | Collisions (high/all): {}/{}\n\
         Claude 60d usage: {} sessions scanned, {} skills with 0 uses | Demotion candidates: {} | Pending new candidates: {}\n",
        t["canonical"].as_u64().unwrap_or(0),
        t["maxProviderHeaderChars"].as_u64().unwrap_or(0),
        t["budgetChars"].as_u64().unwrap_or(HEADER_BUDGET_CHARS as u64),
        t["canonicalEstTokens"].as_u64().unwrap_or(0),
        t["budgetPct"].as_f64().unwrap_or(0.0),
        t["brokenSymlinks"].as_u64().unwrap_or(0),
        t["specErrors"].as_u64().unwrap_or(0),
        t["specWarns"].as_u64().unwrap_or(0),
        t["syncWarns"].as_u64().unwrap_or(0),
        t["highCollisions"].as_u64().unwrap_or(0),
        t["collisions"].as_u64().unwrap_or(0),
        t["claudeSessionsScanned"].as_u64().unwrap_or(0),
        t["zeroUse60d"].as_u64().unwrap_or(0),
        t["demotionCandidates"].as_u64().unwrap_or(0),
        t["pendingCandidates"].as_u64().unwrap_or(0),
    );
    if let Some(cols) = report["topCollisions"].as_array()
        && !cols.is_empty()
    {
        out.push_str("\nTop trigger collisions (TF-IDF):\n");
        for c in cols.iter().take(8) {
            out.push_str(&format!(
                "- [{}] {} <-> {} (score={}, shared={})\n",
                c["severity"].as_str().unwrap_or(""),
                c["a"].as_str().unwrap_or(""),
                c["b"].as_str().unwrap_or(""),
                c["score"].as_f64().unwrap_or(0.0),
                c["sharedTerms"]
                    .as_array()
                    .map(|a| a.iter().filter_map(Value::as_str).collect::<Vec<_>>().join(","))
                    .unwrap_or_default()
            ));
        }
    }
    if let Some(dems) = report["demotionCandidates"].as_array()
        && !dems.is_empty()
    {
        out.push_str("\nTop demotion candidates (manual / project-local):\n");
        for d in dems.iter().take(10) {
            out.push_str(&format!(
                "- {} ({} chars, uses60d={}) [{}]\n",
                d["skill"].as_str().unwrap_or(""),
                d["headerChars"].as_u64().unwrap_or(0),
                d["uses60d"].as_u64().unwrap_or(0),
                d["reasons"]
                    .as_array()
                    .map(|a| a.iter().filter_map(Value::as_str).collect::<Vec<_>>().join(", "))
                    .unwrap_or_default()
            ));
        }
    }
    out
}

pub fn cli_skills_audit(home: &Path, args: &[String]) -> Result<i32> {
    let mut as_json = false;
    let mut write_snapshot = false;
    for a in args {
        match a.as_str() {
            "--json" => as_json = true,
            "--write" | "--save" => write_snapshot = true,
            "-h" | "--help" => {
                println!("Usage: comandos skills-audit [--json] [--write]");
                return Ok(0);
            }
            other => return Err(format!("Unknown flag for skills-audit: {other}")),
        }
    }
    let report = if write_snapshot {
        run_and_save(home)?
    } else {
        audit(home)
    };
    if as_json {
        println!(
            "{}",
            serde_json::to_string_pretty(&report).map_err(|e| format!("JSON error: {e}"))?
        );
    } else {
        print!("{}", render_human_audit(&report));
    }
    Ok(if report["verdict"].as_str() == Some("ROJO") {
        1
    } else {
        0
    })
}

/// Best-effort fire-and-forget popup to local `cc-notifyd` (`127.0.0.1:4778/notify`).
/// Never fails the caller if `cc-notifyd` is unavailable.
pub fn notify_skill_proposal(candidate_id: &str, summary: &str, repo: &str, evidence: &str) {
    if cfg!(test) {
        return;
    }
    let notifyd_url = std::env::var("COMANDOS_NOTIFYD_URL")
        .ok()
        .filter(|s| !s.trim().is_empty())
        .unwrap_or_else(|| "http://127.0.0.1:4778".to_owned());
    let Ok(client) = reqwest::blocking::Client::builder()
        .connect_timeout(Duration::from_millis(400))
        .timeout(Duration::from_millis(1500))
        .build()
    else {
        return;
    };
    let mut detail = summary.to_owned();
    if !repo.is_empty() {
        detail.push_str(&format!("\nRepo: {repo}"));
    }
    if !evidence.is_empty() {
        detail.push_str(&format!("\nEvidencia: {evidence}"));
    }
    let payload = json!({
        "title": "Nueva skill reutilizable detectada",
        "body": summary,
        "full": detail,
        "session": "",
        "pane": "",
        "kind": "skill_proposal",
        "project": "Skill Forge · ComandOS",
        "options": "",
        "eventId": candidate_id,
    });
    let _ = client
        .post(format!("{}/notify", notifyd_url.trim_end_matches('/')))
        .json(&payload)
        .send();
}

pub fn cli_skill_candidate(home: &Path, args: &[String]) -> Result<i32> {
    let usage = "Usage:\n  comandos skill-candidate add \"<summary>\" [--repo PATH] [--evidence TEXT] [--no-popup]\n  comandos skill-candidate list [--json]\n  comandos skill-candidate dismiss <id> [--reason TEXT]";
    let Some(sub) = args.first().map(String::as_str) else {
        println!("{usage}");
        return Ok(0);
    };
    match sub {
        "-h" | "--help" => {
            println!("{usage}");
            Ok(0)
        }
        "add" => {
            let mut summary_parts: Vec<&str> = Vec::new();
            let mut repo: Option<String> = None;
            let mut evidence: Option<String> = None;
            let mut send_popup = true;
            let mut i = 1;
            while i < args.len() {
                match args[i].as_str() {
                    "--repo" => {
                        i += 1;
                        repo = args.get(i).cloned();
                    }
                    "--evidence" => {
                        i += 1;
                        evidence = args.get(i).cloned();
                    }
                    "--no-popup" => {
                        send_popup = false;
                    }
                    flag if flag.starts_with('-') => {
                        return Err(format!("Unknown flag: {flag}\n{usage}"));
                    }
                    text => summary_parts.push(text),
                }
                i += 1;
            }
            let summary = summary_parts.join(" ");
            let repo_val = repo.or_else(|| {
                std::env::current_dir()
                    .ok()
                    .map(|p| p.to_string_lossy().to_string())
            });
            let rec = add_candidate(home, &summary, repo_val.as_deref(), evidence.as_deref())?;
            let id = rec["id"].as_str().unwrap_or("");
            let sum = rec["summary"].as_str().unwrap_or("");
            if send_popup {
                notify_skill_proposal(
                    id,
                    sum,
                    repo_val.as_deref().unwrap_or(""),
                    evidence.as_deref().unwrap_or(""),
                );
            }
            println!("Queued skill candidate {id} — {sum}");
            Ok(0)
        }
        "list" => {
            let as_json = args.iter().any(|a| a == "--json");
            let items = list_pending_candidates(home);
            if as_json {
                println!(
                    "{}",
                    serde_json::to_string_pretty(&items).map_err(|e| format!("JSON error: {e}"))?
                );
            } else if items.is_empty() {
                println!("No pending skill candidates.");
            } else {
                for item in items {
                    println!(
                        "- {} [{}] {}",
                        item["id"].as_str().unwrap_or(""),
                        item["createdAt"]
                            .as_str()
                            .unwrap_or("")
                            .get(..10)
                            .unwrap_or(""),
                        item["summary"].as_str().unwrap_or("")
                    );
                }
            }
            Ok(0)
        }
        "dismiss" | "archive" => {
            let id = args
                .get(1)
                .map(String::as_str)
                .ok_or_else(|| format!("Missing candidate ID\n{usage}"))?;
            let mut reason: Option<&str> = None;
            if let Some(pos) = args.iter().position(|a| a == "--reason") {
                reason = args.get(pos + 1).map(String::as_str);
            }
            let rec = dismiss_candidate(home, id, reason)?;
            println!("Archived {}", rec["id"].as_str().unwrap_or(""));
            Ok(0)
        }
        "restore" => {
            let id = args
                .get(1)
                .map(String::as_str)
                .ok_or_else(|| format!("Missing candidate ID\n{usage}"))?;
            let rec = restore_candidate(home, id)?;
            println!("Restored {}", rec["id"].as_str().unwrap_or(""));
            Ok(0)
        }
        other => Err(format!("Unknown subcommand '{other}'\n{usage}")),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::symlink;

    fn mk_skill(root: &Path, folder: &str, content: &str) {
        let dir = root.join(folder);
        fs::create_dir_all(&dir).unwrap();
        fs::write(dir.join("SKILL.md"), content).unwrap();
    }

    #[test]
    fn audits_spec_sync_collisions_and_usage() {
        let tmp = std::env::temp_dir().join(format!(
            "comandos-skills-audit-test-{}",
            SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        let canon = tmp.join(".agents/skills");
        let agy = tmp.join(".gemini/config/skills");
        let claude = tmp.join(".claude/skills");
        let codex = tmp.join(".codex/skills");
        for d in [&canon, &agy, &claude, &codex] {
            fs::create_dir_all(d).unwrap();
        }

        // Two colliding skills
        mk_skill(
            &canon,
            "deploy-cloud",
            "---\nname: deploy-cloud\ndescription: Deploy docker containers to cloud VPS servers with live SHA verification and rollback.\n---\n# Body\n",
        );
        mk_skill(
            &canon,
            "vps-deploy",
            "---\nname: vps-deploy\ndescription: Deploy docker containers to cloud VPS servers with SHA verification and rollback.\n---\n# Body\n",
        );
        // One broken frontmatter skill
        mk_skill(&canon, "bad-skill", "# No frontmatter here\n");
        // One over-cap description skill
        let long_desc = "a".repeat(280);
        mk_skill(
            &canon,
            "long-desc",
            &format!("---\nname: long-desc\ndescription: {long_desc}\n---\n# Body\n"),
        );

        // Link valid skills to providers + add one broken symlink in agy + divergent copy in codex
        for name in ["deploy-cloud", "vps-deploy", "bad-skill", "long-desc"] {
            symlink(canon.join(name), agy.join(name)).unwrap();
            symlink(canon.join(name), claude.join(name)).unwrap();
            if name != "vps-deploy" {
                symlink(canon.join(name), codex.join(name)).unwrap();
            }
        }
        mk_skill(
            &codex,
            "vps-deploy",
            "---\nname: vps-deploy\ndescription: Divergent local copy\n---\n# Changed\n",
        );
        symlink(canon.join("deleted-skill"), agy.join("deleted-skill")).unwrap();

        // Recent Claude JSONL mentioning deploy-cloud
        let proj = tmp.join(".claude/projects/demo");
        fs::create_dir_all(&proj).unwrap();
        fs::write(
            proj.join("session.jsonl"),
            "{\"type\":\"tool\",\"path\":\"/home/u/.agents/skills/deploy-cloud/SKILL.md\"}\n",
        )
        .unwrap();

        let report = audit(&tmp);
        assert_eq!(report["verdict"], "ROJO");
        assert_eq!(report["totals"]["brokenSymlinks"], 1);
        assert!(report["totals"]["specErrors"].as_u64().unwrap() >= 2);
        assert!(report["totals"]["highCollisions"].as_u64().unwrap() >= 1);
        assert_eq!(report["totals"]["claudeSessionsScanned"], 1);

        let cols = report["topCollisions"].as_array().unwrap();
        assert_eq!(cols[0]["severity"], "high");

        let sync = report["syncIssues"].as_array().unwrap();
        assert!(sync.iter().any(|i| i["kind"] == "broken_symlink"));
        assert!(sync.iter().any(|i| i["kind"] == "divergent_copy"));

        // Save and reload snapshot + corrupt snapshot fallback
        let saved = run_and_save(&tmp).unwrap();
        assert_eq!(saved["verdict"], "ROJO");
        fs::write(audit_snapshot_path(&tmp), "{broken json").unwrap();
        let reloaded = load_or_run(&tmp, false);
        assert_eq!(reloaded["verdict"], "ROJO");

        let _ = fs::remove_dir_all(&tmp);
    }

    #[test]
    fn candidate_queue_add_list_dismiss_and_reject_empty() {
        let tmp = std::env::temp_dir().join(format!(
            "comandos-skill-cand-test-{}",
            SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        fs::create_dir_all(&tmp).unwrap();

        assert!(add_candidate(&tmp, "   ", None, None).is_err());
        let added = add_candidate(&tmp, "Automate release\nverification", Some("/repo"), Some("3x"))
            .unwrap();
        let id = added["id"].as_str().unwrap().to_owned();
        assert_eq!(added["summary"], "Automate release verification");

        let pending = list_pending_candidates(&tmp);
        assert_eq!(pending.len(), 1);
        assert_eq!(pending[0]["id"], id);

        dismiss_candidate(&tmp, &id, Some("merged")).unwrap();
        assert!(list_pending_candidates(&tmp).is_empty());
        assert_eq!(list_archived_candidates(&tmp).len(), 1);
        restore_candidate(&tmp, &id).unwrap();
        assert_eq!(list_pending_candidates(&tmp).len(), 1);
        assert!(list_archived_candidates(&tmp).is_empty());
        dismiss_candidate(&tmp, &id, Some("merged")).unwrap();
        assert!(dismiss_candidate(&tmp, "sc-nonexistent", None).is_err());

        // Forge spec generation for an active candidate
        let added2 = add_candidate(&tmp, "Verify release SHA", Some(&tmp.to_string_lossy()), Some("3x")).unwrap();
        let id2 = added2["id"].as_str().unwrap();
        let forge = forge_candidate_spec(&tmp, id2).unwrap();
        assert_eq!(forge["candidateId"], id2);
        assert!(forge["prompt"].as_str().unwrap().contains("write-a-skill"));

        // Deterministic miner finds command repeated >=3 times across >=2 repos
        let p1 = tmp.join(".claude/projects/repo-alpha");
        let p2 = tmp.join(".claude/projects/repo-beta");
        fs::create_dir_all(&p1).unwrap();
        fs::create_dir_all(&p2).unwrap();
        let line = "{\"tool_input\":{\"command\":\"scripts/rust-build-cache -- cargo test --quiet -p demo\"}}\n";
        fs::write(p1.join("s1.jsonl"), line).unwrap();
        fs::write(p1.join("s2.jsonl"), line).unwrap();
        fs::write(p2.join("s3.jsonl"), line).unwrap();
        let mined = mine_candidates(&tmp, true).unwrap();
        assert_eq!(mined["proposedCount"], 1);
        // Running miner again deduplicates cleanly
        let mined2 = mine_candidates(&tmp, true).unwrap();
        assert_eq!(mined2["proposedCount"], 0);

        let _ = fs::remove_dir_all(&tmp);
    }
}
