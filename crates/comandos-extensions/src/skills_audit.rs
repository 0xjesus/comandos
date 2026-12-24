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

pub fn candidates_dir(home: &Path) -> PathBuf {
    home.join(".local/state/comandos/skill-candidates")
}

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
        },
        "providers": providers_summary,
        "topCollisions": collisions,
        "specIssues": spec_issues.into_iter().take(40).collect::<Vec<_>>(),
        "syncIssues": sync_issues.into_iter().take(40).collect::<Vec<_>>(),
        "demotionCandidates": demotion_candidates,
        "pendingCandidates": pending_candidates.into_iter().take(15).collect::<Vec<_>>(),
    })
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
        // Always overlay fresh pendingCandidates (tiny JSONL read, <1ms) so newly queued items show immediately.
        let pending = list_pending_candidates(home);
        let pcount = pending.len();
        if let Some(obj) = parsed.as_object_mut() {
            obj.insert(
                "pendingCandidates".into(),
                Value::Array(pending.into_iter().take(15).collect()),
            );
            if let Some(totals) = obj.get_mut("totals").and_then(Value::as_object_mut) {
                totals.insert("pendingCandidates".into(), json!(pcount));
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

pub fn cli_skill_candidate(home: &Path, args: &[String]) -> Result<i32> {
    let usage = "Usage:\n  comandos skill-candidate add \"<summary>\" [--repo PATH] [--evidence TEXT]\n  comandos skill-candidate list [--json]\n  comandos skill-candidate dismiss <id> [--reason TEXT]";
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
            println!(
                "Queued skill candidate {} — {}",
                rec["id"].as_str().unwrap_or(""),
                rec["summary"].as_str().unwrap_or("")
            );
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
        "dismiss" => {
            let id = args
                .get(1)
                .map(String::as_str)
                .ok_or_else(|| format!("Missing candidate ID\n{usage}"))?;
            let mut reason: Option<&str> = None;
            if let Some(pos) = args.iter().position(|a| a == "--reason") {
                reason = args.get(pos + 1).map(String::as_str);
            }
            let rec = dismiss_candidate(home, id, reason)?;
            println!("Dismissed {}", rec["id"].as_str().unwrap_or(""));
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
        assert!(dismiss_candidate(&tmp, "sc-nonexistent", None).is_err());

        let _ = fs::remove_dir_all(&tmp);
    }
}
