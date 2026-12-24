//! `hub`: two-tool stdio MCP server giving on-demand access to the full shared MCP
//! catalog. Harnesses that inject every MCP server's tool definitions on every turn
//! pay huge upfront context overhead (~1,100 tools, ~500k tokens per message); through
//! the hub they pay for two tools (`search_tools` and `call_tool`) and load schemas
//! lazily via progressive disclosure.
//!
//! Design references (see `docs/REFERENCES.md` for full citations):
//! - Progressive tool discovery & tool-result offloading: Anthropic, *Code execution
//!   with MCP* (2025) and *Advanced Tool Use / Tool Search Tool* (2025).
//! - On-demand bounded session memory (`query_previous_session`): Packer et al.,
//!   *MemGPT: Towards LLMs as Operating Systems* (arXiv:2310.08560, 2023) and
//!   Anthropic, *Effective Context Engineering for AI Agents* (2025).
//! - Human-in-the-loop protected tool confirmation: Model Context Protocol Tools
//!   Specification (2025-06-18).
//!
//! - `search_tools` (legacy alias: `buscar_herramientas`) queries a per-server
//!   `tools/list` index cached in `state_dir/hub/<server>.json`. Built lazily via
//!   parallel `serve <server>` probes (per-server timeout) and refreshed in the
//!   background after 24 h or when the catalog fingerprint changes.
//! - `call_tool` (legacy alias: `usar_herramienta`) forwards `tools/call` to a
//!   persistent `serve <server>` child spawned on first use, reused for the hub's
//!   lifetime, and terminated with it.
//!
//! Children are the exact same `serve` process used by direct clients: shared broker,
//! credentials, and `enabled_tools`/`disabled_tools` filters included.
use crate::{
    Result, config,
    serve::normalize,
    transport::{MAX_INFLIGHT, Transport, line},
};
use serde_json::{Map, Value, json};
use std::{
    collections::{BTreeMap, HashMap},
    fs::{self, OpenOptions},
    io::Write,
    os::unix::fs::{DirBuilderExt, OpenOptionsExt},
    path::{Path, PathBuf},
    sync::{
        Arc, Mutex,
        atomic::{AtomicU64, Ordering},
    },
    time::{Duration, SystemTime, UNIX_EPOCH},
};
use tokio::{
    io::{AsyncWriteExt, BufReader},
    sync::{OnceCell, Semaphore, mpsc, watch},
    task::{AbortHandle, JoinSet},
};

/// Server name declared by MCP clients for the hub.
pub const NAME: &str = "comandos";
pub const SEARCH: &str = "search_tools";
pub const SEARCH_LEGACY: &str = "buscar_herramientas";
pub const CALL: &str = "call_tool";
pub const CALL_LEGACY: &str = "usar_herramienta";
pub const QUERY_HANDOFF_TOOL: &str = "query_previous_session";
pub const QUERY_HANDOFF_TOOL_LEGACY: &str = "consultar_sesion_anterior";
pub const LIST_SESSIONS_TOOL: &str = "list_sessions";
pub const LIST_SESSIONS_TOOL_LEGACY: &str = "listar_sesiones";
pub const OPEN_SESSION_TOOL: &str = "open_session";
pub const OPEN_SESSION_TOOL_LEGACY: &str = "abrir_sesion";
pub const SEND_TO_SESSION_TOOL: &str = "send_to_session";
pub const SEND_TO_SESSION_TOOL_LEGACY: &str = "enviar_a_sesion";
pub const READ_SESSION_TOOL: &str = "read_session";
pub const READ_SESSION_TOOL_LEGACY: &str = "leer_sesion";
pub const FOCUS_SESSION_TOOL: &str = "focus_session";
pub const FOCUS_SESSION_TOOL_LEGACY: &str = "enfocar_sesion";
pub const CLOSE_TAB_TOOL: &str = "close_tab";
pub const CLOSE_TAB_TOOL_LEGACY: &str = "cerrar_pestana";
pub const SEND_KEY_TOOL: &str = "send_key";
pub const SEND_KEY_TOOL_LEGACY: &str = "enviar_tecla";
pub const DEFAULT_APPROVAL_TTL_SECS: u64 = 120;
pub const DEFAULT_APPROVAL_USES: u64 = 1;

pub fn guard_policy_path(home: &Path) -> PathBuf {
    home.join(".config/comandos/extensions/guard-policy.json")
}

pub fn approvals_path(home: &Path) -> PathBuf {
    config::state_dir(home).join("approvals.json")
}

fn default_protected_rules() -> BTreeMap<String, Vec<String>> {
    let mut rules = BTreeMap::new();
    let add = |map: &mut BTreeMap<String, Vec<String>>, servers: &[&str], patterns: &[&str]| {
        let pats: Vec<String> = patterns.iter().map(|p| (*p).to_owned()).collect();
        for server in servers {
            map.insert((*server).to_owned(), pats.clone());
        }
    };
    add(
        &mut rules,
        &["whatsapp"],
        &[
            "send_*",
            "schedule_message",
            "reschedule_message",
            "edit_message",
            "delete_message",
        ],
    );
    add(&mut rules, &["telegram"], &["send_*", "edit_*", "delete_*"]);
    add(
        &mut rules,
        &["gmail", "*gmail*", "*-mail", "proton*", "outlook*"],
        &["send_*", "reply_*", "delete_*", "trash_*"],
    );
    add(
        &mut rules,
        &["bitso", "bybit", "binance", "coinbase", "kraken"],
        &["*place*", "*cancel*", "*close*", "*withdraw*", "*transfer*"],
    );
    add(
        &mut rules,
        &["cloudflare", "digitalocean"],
        &["*delete*", "*destroy*", "*purge*"],
    );
    rules
}

/// Case-insensitive glob matcher supporting `*` (0+ chars) and `?` (1 char).
pub fn glob_match(pattern: &str, text: &str) -> bool {
    let p: Vec<char> = pattern.to_ascii_lowercase().chars().collect();
    let t: Vec<char> = text.to_ascii_lowercase().chars().collect();
    let (mut pi, mut ti) = (0usize, 0usize);
    let mut star_idx: Option<usize> = None;
    let mut match_idx = 0usize;
    while ti < t.len() {
        if pi < p.len() && (p[pi] == '?' || p[pi] == t[ti]) {
            pi += 1;
            ti += 1;
        } else if pi < p.len() && p[pi] == '*' {
            star_idx = Some(pi);
            match_idx = ti;
            pi += 1;
        } else if let Some(s) = star_idx {
            pi = s + 1;
            match_idx += 1;
            ti = match_idx;
        } else {
            return false;
        }
    }
    while pi < p.len() && p[pi] == '*' {
        pi += 1;
    }
    pi == p.len()
}

/// Read-only tools always pass freely with zero friction.
pub fn is_read_only_tool(tool: &str) -> bool {
    let lower = tool.trim().to_ascii_lowercase();
    if matches!(
        lower.as_str(),
        "status" | "ping" | "health" | "healthcheck" | "whoami" | "info" | "version"
    ) {
        return true;
    }
    const PREFIXES: &[&str] = &[
        "list_",
        "get_",
        "search_",
        "read_",
        "check_",
        "fetch_",
        "find_",
        "describe_",
        "show_",
        "view_",
        "inspect_",
        "count_",
    ];
    PREFIXES.iter().any(|p| lower.starts_with(p))
}

fn load_protected_rules(home: &Path) -> BTreeMap<String, Vec<String>> {
    let mut rules = default_protected_rules();
    let path = guard_policy_path(home);
    let Ok(bytes) = fs::read(&path) else {
        return rules;
    };
    let Ok(doc) = config::parse_json(&bytes) else {
        return rules;
    };
    if doc.get("merge_defaults").and_then(Value::as_bool) == Some(false) {
        rules.clear();
    }
    if let Some(protected) = doc.get("protected").and_then(Value::as_object) {
        for (server, patterns) in protected {
            if let Some(arr) = patterns.as_array() {
                let pats: Vec<String> = arr
                    .iter()
                    .filter_map(Value::as_str)
                    .map(str::to_owned)
                    .collect();
                rules.insert(server.to_ascii_lowercase(), pats);
            }
        }
    }
    rules
}

/// Returns `true` if calling `(server, tool)` requires an active explicit approval.
pub fn is_protected(home: &Path, server: &str, tool: &str) -> bool {
    if is_read_only_tool(tool) {
        return false;
    }
    let server_norm = crate::catalog::alias(server).to_ascii_lowercase();
    let rules = load_protected_rules(home);
    for (server_pat, tool_pats) in &rules {
        if glob_match(server_pat, &server_norm)
            && tool_pats.iter().any(|pat| glob_match(pat, tool))
        {
            return true;
        }
    }
    false
}

fn now_epoch_secs() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs()
}

struct ApprovalsLock(fs::File);
impl ApprovalsLock {
    fn acquire(home: &Path) -> Result<Self> {
        let root = config::state_dir(home);
        config::private_dir(&root)?;
        let lock_path = root.join("approvals.lock");
        let file = OpenOptions::new()
            .read(true)
            .write(true)
            .create(true)
            .truncate(false)
            .mode(0o600)
            .custom_flags(nix::libc::O_NOFOLLOW)
            .open(&lock_path)
            .map_err(|_| config::err(&lock_path))?;
        file.lock().map_err(|_| config::err(&lock_path))?;
        Ok(Self(file))
    }
}
impl Drop for ApprovalsLock {
    fn drop(&mut self) {
        let _ = self.0.unlock();
    }
}

fn read_approvals_entries(path: &Path, now: u64) -> (Vec<Value>, bool) {
    let Ok(bytes) = fs::read(path) else {
        return (Vec::new(), false);
    };
    let Ok(doc) = config::parse_json(&bytes) else {
        return (Vec::new(), false);
    };
    let raw = doc["approvals"].as_array().cloned().unwrap_or_default();
    let before = raw.len();
    let kept: Vec<Value> = raw
        .into_iter()
        .filter(|entry| {
            entry["server"].as_str().is_some_and(|s| !s.is_empty())
                && entry["expires_at"].as_u64().is_some_and(|exp| exp > now)
                && entry["remaining_uses"].as_u64().is_some_and(|u| u > 0)
        })
        .collect();
    let pruned = kept.len() != before;
    (kept, pruned)
}

/// Grants a time-limited, use-counted approval for protected actions on `server` (or `*`).
pub fn approve(home: &Path, server: &str, ttl_secs: u64, uses: u64) -> Result<Value> {
    let trimmed = server.trim();
    if trimmed.is_empty() {
        return Err("Missing server name".into());
    }
    let normalized = if trimmed == "*" {
        "*".to_owned()
    } else {
        let aliased = crate::catalog::alias(trimmed).to_ascii_lowercase();
        if !safe(&aliased) {
            return Err(format!("Invalid server name: {trimmed}"));
        }
        aliased
    };
    if ttl_secs == 0 {
        return Err("ttl_secs must be greater than 0".into());
    }
    if uses == 0 {
        return Err("uses must be greater than 0".into());
    }
    let _lock = ApprovalsLock::acquire(home)?;
    let path = approvals_path(home);
    let now = now_epoch_secs();
    let expires_at = now.saturating_add(ttl_secs);
    let (mut entries, _) = read_approvals_entries(&path, now);
    entries.push(json!({
        "server": normalized,
        "created_at": now,
        "expires_at": expires_at,
        "remaining_uses": uses,
    }));
    config::save_json(&path, &json!({"version": 1, "approvals": entries}))?;
    let expires_at_utc = chrono::DateTime::from_timestamp(expires_at as i64, 0)
        .map(|dt| dt.to_rfc3339())
        .unwrap_or_else(|| expires_at.to_string());
    Ok(json!({
        "server": normalized,
        "ttl_secs": ttl_secs,
        "remaining_uses": uses,
        "expires_at": expires_at,
        "expires_at_utc": expires_at_utc,
        "approvals_path": path.to_string_lossy(),
    }))
}

/// Atomically consumes one valid, unexpired approval matching `server` (or `*`).
pub fn consume_approval(home: &Path, server: &str) -> Result<bool> {
    let target = crate::catalog::alias(server).to_ascii_lowercase();
    let _lock = ApprovalsLock::acquire(home)?;
    let path = approvals_path(home);
    if !path.exists() {
        return Ok(false);
    }
    let now = now_epoch_secs();
    let (mut entries, pruned) = read_approvals_entries(&path, now);
    let idx = entries
        .iter()
        .position(|e| {
            e["server"]
                .as_str()
                .is_some_and(|s| s.eq_ignore_ascii_case(&target))
        })
        .or_else(|| entries.iter().position(|e| e["server"].as_str() == Some("*")));
    if let Some(i) = idx {
        let remaining = entries[i]["remaining_uses"]
            .as_u64()
            .unwrap_or(0)
            .saturating_sub(1);
        if remaining == 0 {
            entries.remove(i);
        } else {
            entries[i]["remaining_uses"] = json!(remaining);
        }
        config::save_json(&path, &json!({"version": 1, "approvals": entries}))?;
        return Ok(true);
    }
    if pruned {
        config::save_json(&path, &json!({"version": 1, "approvals": entries}))?;
    }
    Ok(false)
}
const TTL: f64 = 24.0 * 3600.0;
const LIST_TIMEOUT: Duration = Duration::from_secs(20);
const START_TIMEOUT: Duration = Duration::from_secs(30);
/// Una búsqueda espera al índice como mucho esto; lo que falte sale como «indexando».
const SEARCH_WAIT: Duration = Duration::from_secs(25);
/// Un servidor que no listó no se reintenta antes de esto, tampoco desde otra sesión:
/// así un servidor caído no cuesta `LIST_TIMEOUT` en la primera búsqueda de cada panel.
const RETRY_AFTER: f64 = 600.0;
const CONCURRENCY: usize = 8;
const DESCRIPTION: usize = 300;
const SUMMARY: usize = 70;
const INSTRUCTIONS: usize = 2000;
const DEFAULT_LIMIT: usize = 15;
const MAX_LIMIT: usize = 50;
const MAX_PAGES: usize = 30;
const DEFAULT_SPILL_BYTES: usize = 8 * 1024;
const SPILL_PREVIEW_HEAD_CHARS: usize = 2200;
const SPILL_PREVIEW_TAIL_CHARS: usize = 600;
const SPILL_TTL_SECS: u64 = 24 * 3600;
const SCHEMA_BUDGET_SINGLE: usize = 4096;
const SCHEMA_BUDGET_MULTI: usize = 1500;
const SEARCH_TOTAL_BUDGET: usize = 16 * 1024;
const HANDOFF_QUERY_MAX_BYTES: usize = 4800;
const HANDOFF_TRANSCRIPT_TAIL_BYTES: usize = 8 * 1024 * 1024;
const INTERACTIVE_APPROVAL_TTL_SECS: u64 = 90;

fn clip_multiline(text: &str, limit: usize) -> String {
    let normalized = text.replace("\r\n", "\n");
    let trimmed = normalized.trim();
    if trimmed.chars().count() <= limit {
        return trimmed.to_owned();
    }
    let mut out: String = trimmed.chars().take(limit.saturating_sub(1)).collect();
    out.push('…');
    out
}

fn format_approval_preview(server: &str, tool: &str, arguments: &Value) -> String {
    let mut parts = Vec::new();
    if let Some(obj) = arguments.as_object() {
        for (label, keys, max_len, preserve_lines) in [
            (
                "Para",
                &["recipient", "to", "chat_jid", "chat_id", "phone", "channel", "symbol"][..],
                600,
                false,
            ),
            ("CC", &["cc", "bcc"][..], 600, false),
            ("Asunto", &["subject", "title", "name", "side"][..], 600, false),
            (
                "Mensaje",
                &["message", "text", "body", "content", "amount", "quantity", "qty"][..],
                8_000,
                true,
            ),
        ] {
            for k in keys {
                if let Some(val) = obj.get(*k) {
                    let s = match val {
                        Value::String(s) => s.clone(),
                        Value::Number(n) => n.to_string(),
                        Value::Array(a) => a
                            .iter()
                            .filter_map(Value::as_str)
                            .take(20)
                            .collect::<Vec<_>>()
                            .join(", "),
                        _ => continue,
                    };
                    let formatted = if preserve_lines {
                        clip_multiline(&s, max_len)
                    } else {
                        clip(&s, max_len)
                    };
                    if !formatted.is_empty() {
                        parts.push(format!("{label}: {formatted}"));
                        break;
                    }
                }
            }
        }
    }
    if parts.is_empty() {
        let fallback = clip_multiline(&arguments.to_string(), 4_000);
        format!("{server}/{tool} · {fallback}")
    } else {
        format!("{server}/{tool}\n{}", parts.join("\n"))
    }
}

/// Requests a 1-click interactive approval via `cc-dash` (`POST /api/hub/approval-request`)
/// and waits up to 90s polling `GET /api/hub/approval-status`.
/// Returns:
/// - `None` if interactive approval is disabled, running in an isolated test home, or `cc-dash` is offline.
/// - `Some(Ok(()))` if the user clicked "Aprobar 1 vez".
/// - `Some(Err(msg))` if the user clicked "Rechazar" or approval timed out.
async fn request_interactive_approval(
    home: &Path,
    server: &str,
    tool: &str,
    arguments: &Value,
) -> Option<std::result::Result<(), String>> {
    if std::env::var("COMANDOS_HUB_INTERACTIVE_APPROVAL")
        .ok()
        .is_some_and(|v| matches!(v.trim(), "0" | "false" | "no"))
    {
        return None;
    }
    // Only engage interactive desktop/mobile popups when running against a real ComandOS home
    // (keeps isolated tempdir unit tests fast and strictly non-interactive).
    let hooks_dir = home.join(".claude/hooks");
    if !hooks_dir.is_dir() && std::env::var("COMANDOS_DASH_URL").is_err() {
        return None;
    }
    let dash_url = std::env::var("COMANDOS_DASH_URL")
        .ok()
        .filter(|s| !s.trim().is_empty())
        .unwrap_or_else(|| "http://127.0.0.1:4777".to_owned());
    let dash_base = dash_url.trim_end_matches('/');
    let token = fs::read_to_string(hooks_dir.join("dash-token"))
        .ok()
        .map(|s| s.trim().to_owned())
        .filter(|s| !s.is_empty());

    let client = reqwest::Client::builder()
        .connect_timeout(Duration::from_secs(2))
        .timeout(Duration::from_secs(5))
        .build()
        .ok()?;

    let preview = format_approval_preview(server, tool, arguments);
    let pane = std::env::var("TMUX_PANE").ok().unwrap_or_default();
    let mut req = client
        .post(format!("{dash_base}/api/hub/approval-request"))
        .json(&json!({
            "server": server,
            "tool": tool,
            "preview": preview,
            "pane": pane,
            "ttlSecs": INTERACTIVE_APPROVAL_TTL_SECS,
        }));
    if let Some(ref tok) = token {
        req = req.header("X-Comandos-Token", tok);
    }
    let resp = req.send().await.ok()?;
    if !resp.status().is_success() {
        return None;
    }
    let body: Value = resp.json().await.ok()?;
    let id = body.get("id").and_then(Value::as_str)?.to_owned();

    let deadline = tokio::time::Instant::now() + Duration::from_secs(INTERACTIVE_APPROVAL_TTL_SECS + 2);
    while tokio::time::Instant::now() < deadline {
        tokio::time::sleep(Duration::from_millis(350)).await;
        let mut poll = client.get(format!("{dash_base}/api/hub/approval-status?id={id}"));
        if let Some(ref tok) = token {
            poll = poll.header("X-Comandos-Token", tok);
        }
        let Ok(st_resp) = poll.send().await else {
            continue;
        };
        let Ok(st_body) = st_resp.json::<Value>().await else {
            continue;
        };
        match st_body.get("status").and_then(Value::as_str) {
            Some("approved") => return Some(Ok(())),
            Some("denied") => {
                return Some(Err(format!(
                    "Action denied by user in chat or notification: {server}/{tool}."
                )));
            }
            Some("expired") => {
                return Some(Err(format!(
                    "Approval timed out for {server}/{tool}. Retry to prompt again or authorize 1 use with: cc-approve {server} 120"
                )));
            }
            _ => {}
        }
    }
    Some(Err(format!(
        "Tiempo de aprobación agotado ({INTERACTIVE_APPROVAL_TTL_SECS}s) para {server}/{tool}. Reintenta o autoriza manualmente con: cc-approve {server} 120"
    )))
}

fn dash_http_config(home: &Path) -> (String, Option<String>) {
    let dash_url = std::env::var("COMANDOS_DASH_URL")
        .ok()
        .filter(|s| !s.trim().is_empty())
        .unwrap_or_else(|| "http://127.0.0.1:4777".to_owned());
    let dash_base = dash_url.trim_end_matches('/').to_owned();
    let token = fs::read_to_string(home.join(".claude/hooks/dash-token"))
        .ok()
        .map(|s| s.trim().to_owned())
        .filter(|s| !s.is_empty());
    (dash_base, token)
}

fn builtin_tools() -> Vec<Value> {
    comandos_core::schema::mcp_tools()
}

fn valid_session_token(raw: &str) -> bool {
    !raw.is_empty()
        && raw.len() <= 80
        && raw
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, '-' | '_' | '.'))
}

fn valid_pane_token(raw: &str) -> bool {
    raw.starts_with('%')
        && raw.len() >= 2
        && raw.len() <= 16
        && raw[1..].chars().all(|c| c.is_ascii_digit())
}

async fn list_comandos_sessions(home: &Path, args: &Value) -> Value {
    let include_dead = args
        .get("include_dead")
        .or_else(|| args.get("incluir_muertas"))
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let (dash_base, token) = dash_http_config(home);
    let Ok(client) = reqwest::Client::builder()
        .connect_timeout(Duration::from_secs(2))
        .timeout(Duration::from_secs(6))
        .build()
    else {
        return tool_error("Failed to initialize HTTP client for cc-dash.");
    };
    let mut tabs_req = client.get(format!("{dash_base}/tabs"));
    let mut state_req = client.get(format!("{dash_base}/state"));
    if let Some(ref tok) = token {
        tabs_req = tabs_req.header("X-Comandos-Token", tok);
        state_req = state_req.header("X-Comandos-Token", tok);
    }
    let tabs: Vec<Value> = match tabs_req.send().await {
        Ok(r) if r.status().is_success() => r.json().await.unwrap_or_default(),
        Ok(r) => return tool_error(&format!("cc-dash /tabs returned HTTP {}", r.status())),
        Err(e) => return tool_error(&format!("Failed to connect to cc-dash ({dash_base}): {e}")),
    };
    let state: Vec<Value> = match state_req.send().await {
        Ok(r) if r.status().is_success() => r.json().await.unwrap_or_default(),
        _ => Vec::new(),
    };
    let tab_names: std::collections::HashSet<String> = tabs
        .iter()
        .filter_map(|t| t.get("session").and_then(Value::as_str).map(str::to_owned))
        .collect();
    let agents: Vec<Value> = state
        .into_iter()
        .filter(|s| include_dead || s.get("status").and_then(Value::as_str) != Some("dead"))
        .map(|s| {
            let sess = s.get("session").and_then(Value::as_str).unwrap_or("");
            json!({
                "session": sess,
                "pane": s.get("pane").cloned().unwrap_or(Value::Null),
                "agent": s.get("agent").cloned().unwrap_or(Value::Null),
                "status": s.get("status").cloned().unwrap_or(Value::Null),
                "cwd": s.get("cwd").cloned().unwrap_or(Value::Null),
                "in_tabbar": tab_names.contains(sess),
            })
        })
        .collect();
    text_result(&json!({
        "tabs": tabs,
        "live_agents": agents,
        "total_tabs": tabs.len(),
        "total_agents": agents.len(),
    }))
}

async fn open_comandos_session(home: &Path, args: &Value) -> Value {
    let cwd = args
        .get("cwd")
        .and_then(Value::as_str)
        .map(str::trim)
        .unwrap_or("");
    if cwd.is_empty() {
        return tool_error("Falta el parámetro obligatorio cwd (ruta absoluta de la carpeta).");
    }
    let agent = args
        .get("agent")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or("claude");
    let mut body = Map::new();
    body.insert("cwd".into(), json!(cwd));
    body.insert("agent".into(), json!(agent));
    for (k, dst) in [
        ("label", "label"),
        ("model", "model"),
        ("effort", "effort"),
        ("account", "account"),
    ] {
        if let Some(v) = args.get(k).and_then(Value::as_str).map(str::trim).filter(|s| !s.is_empty()) {
            body.insert(dst.into(), json!(v));
        }
    }
    if let Some(danger) = args.get("danger").and_then(Value::as_bool) {
        body.insert("danger".into(), json!(danger));
    }
    let launched_by = args
        .get("launched_by")
        .or_else(|| args.get("launchedBy"))
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_owned)
        .or_else(|| {
            std::env::var("COMANDOS_AI_CONTROLLER")
                .ok()
                .map(|s| s.trim().to_owned())
                .filter(|s| !s.is_empty())
        })
        .unwrap_or_else(|| "ai".to_owned());
    body.insert("launchedBy".into(), json!(launched_by));
    body.insert("launchedByAi".into(), json!(true));
    let prompt = args
        .get("prompt")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_owned);

    let (dash_base, token) = dash_http_config(home);
    let Ok(client) = reqwest::Client::builder()
        .connect_timeout(Duration::from_secs(2))
        .timeout(Duration::from_secs(25))
        .build()
    else {
        return tool_error("No se pudo inicializar cliente HTTP hacia cc-dash.");
    };
    let mut req = client
        .post(format!("{dash_base}/session-new"))
        .json(&Value::Object(body));
    if let Some(ref tok) = token {
        req = req.header("X-Comandos-Token", tok);
    }
    let resp = match req.send().await {
        Ok(r) => r,
        Err(e) => return tool_error(&format!("No se pudo conectar a cc-dash ({dash_base}): {e}")),
    };
    let status = resp.status();
    let mut payload: Value = resp.json().await.unwrap_or_else(|_| json!({}));
    if !status.is_success() {
        let msg = payload
            .get("error")
            .and_then(Value::as_str)
            .unwrap_or("Error creando la sesión en ComandOS");
        return tool_error(&format!("POST /session-new falló (HTTP {status}): {msg}"));
    }
    let session = payload
        .get("session")
        .and_then(Value::as_str)
        .unwrap_or("")
        .to_owned();
    let mut prompt_sent = false;
    if let Some(ref text) = prompt
        && !session.is_empty()
    {
        let delay = if agent == "shell" {
            Duration::from_millis(600)
        } else {
            Duration::from_millis(3000)
        };
        tokio::time::sleep(delay).await;
        let mut send_req = client
            .post(format!("{dash_base}/send"))
            .json(&json!({"session": session, "text": text}));
        if let Some(ref tok) = token {
            send_req = send_req.header("X-Comandos-Token", tok);
        }
        if let Ok(sr) = send_req.send().await
            && sr.status().is_success()
        {
            prompt_sent = true;
        }
    }
    if let Some(obj) = payload.as_object_mut() {
        obj.insert("in_tabbar".into(), json!(true));
        if prompt.is_some() {
            obj.insert("prompt_sent".into(), json!(prompt_sent));
        }
    }
    text_result(&payload)
}

async fn send_to_comandos_session(home: &Path, args: &Value) -> Value {
    let session = args
        .get("session")
        .and_then(Value::as_str)
        .map(str::trim)
        .unwrap_or("");
    let text = args.get("text").and_then(Value::as_str).unwrap_or("");
    if !valid_session_token(session) {
        return tool_error("Invalid or empty session parameter.");
    }
    if text.trim().is_empty() {
        return tool_error("Empty text parameter.");
    }
    let pane = args
        .get("pane")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty());
    if let Some(p) = pane
        && !valid_pane_token(p)
    {
        return tool_error("Invalid pane parameter (expected %N format).");
    }
    let paste_only = args
        .get("paste_only")
        .or_else(|| args.get("solo_pegar"))
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let endpoint = if paste_only { "/paste" } else { "/send" };
    let mut body = Map::new();
    body.insert("session".into(), json!(session));
    body.insert("text".into(), json!(text));
    if let Some(p) = pane {
        body.insert("pane".into(), json!(p));
    }
    let controller = std::env::var("COMANDOS_AI_CONTROLLER")
        .ok()
        .map(|s| s.trim().to_owned())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| "AI".to_owned());
    body.insert("aiController".into(), json!(controller));
    let (dash_base, token) = dash_http_config(home);
    let Ok(client) = reqwest::Client::builder()
        .connect_timeout(Duration::from_secs(2))
        .timeout(Duration::from_secs(10))
        .build()
    else {
        return tool_error("Failed to initialize HTTP client for cc-dash.");
    };
    let mut req = client
        .post(format!("{dash_base}{endpoint}"))
        .json(&Value::Object(body));
    if let Some(ref tok) = token {
        req = req.header("X-Comandos-Token", tok);
    }
    match req.send().await {
        Ok(r) if r.status().is_success() => text_result(&json!({
            "ok": true,
            "session": session,
            "pane": pane,
            "mode": if paste_only { "paste" } else { "send" },
        })),
        Ok(r) => {
            let status = r.status();
            let err_body: Value = r.json().await.unwrap_or_else(|_| json!({}));
            let msg = err_body
                .get("error")
                .and_then(Value::as_str)
                .unwrap_or("Failed to send to session");
            tool_error(&format!("POST {endpoint} failed (HTTP {status}): {msg}"))
        }
        Err(e) => tool_error(&format!("Failed to connect to cc-dash ({dash_base}): {e}")),
    }
}

async fn read_comandos_session(home: &Path, args: &Value) -> Value {
    let session = args
        .get("session")
        .and_then(Value::as_str)
        .map(str::trim)
        .unwrap_or("");
    if !valid_session_token(session) {
        return tool_error("Invalid or empty session parameter.");
    }
    let pane = args
        .get("pane")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty());
    if let Some(p) = pane
        && !valid_pane_token(p)
    {
        return tool_error("Invalid pane parameter (expected %N format).");
    }
    let lines = args
        .get("lines")
        .or_else(|| args.get("lineas"))
        .and_then(Value::as_u64)
        .unwrap_or(80)
        .clamp(10, 200);
    let target = pane.map(str::to_owned).unwrap_or_else(|| format!("={session}:"));
    let start_arg = format!("-{lines}");
    let capture = tokio::process::Command::new("tmux")
        .args(["capture-pane", "-p", "-t", &target, "-S", &start_arg])
        .output()
        .await;
    let output_text = match capture {
        Ok(out) if out.status.success() => {
            let raw = String::from_utf8_lossy(&out.stdout);
            let trimmed = raw.trim_end();
            // Keep tail bounded (<= 6000 chars) so tool output never bloats context.
            let char_count = trimmed.chars().count();
            if char_count > 6000 {
                let skip = char_count - 6000;
                format!("…(truncated)…\n{}", trimmed.chars().skip(skip).collect::<String>())
            } else {
                trimmed.to_owned()
            }
        }
        Ok(out) => {
            let err = String::from_utf8_lossy(&out.stderr).trim().to_owned();
            return tool_error(&format!(
                "Failed to capture session '{session}': {}",
                if err.is_empty() { "session or pane not found" } else { &err }
            ));
        }
        Err(e) => return tool_error(&format!("Failed to run tmux capture-pane: {e}")),
    };
    let (dash_base, token) = dash_http_config(home);
    let mut state_summary = Value::Null;
    if let Ok(client) = reqwest::Client::builder()
        .connect_timeout(Duration::from_secs(1))
        .timeout(Duration::from_secs(3))
        .build()
    {
        let mut req = client.get(format!("{dash_base}/state"));
        if let Some(ref tok) = token {
            req = req.header("X-Comandos-Token", tok);
        }
        if let Ok(r) = req.send().await
            && r.status().is_success()
            && let Ok(items) = r.json::<Vec<Value>>().await
        {
            if let Some(found) = items.into_iter().find(|it| {
                it.get("session").and_then(Value::as_str) == Some(session)
                    && pane.is_none_or(|p| it.get("pane").and_then(Value::as_str) == Some(p))
            }) {
                state_summary = json!({
                    "agent": found.get("agent"),
                    "status": found.get("status"),
                    "pane": found.get("pane"),
                    "cwd": found.get("cwd"),
                });
            }
        }
    }
    text_result(&json!({
        "session": session,
        "pane": pane,
        "state": state_summary,
        "output": output_text,
    }))
}

async fn focus_comandos_session(home: &Path, args: &Value) -> Value {
    let session = args
        .get("session")
        .and_then(Value::as_str)
        .map(str::trim)
        .unwrap_or("");
    if !valid_session_token(session) {
        return tool_error("Invalid or empty session parameter.");
    }
    let pane = args
        .get("pane")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty());
    if let Some(p) = pane
        && !valid_pane_token(p)
    {
        return tool_error("Invalid pane parameter (expected %N format).");
    }
    let mut body = Map::new();
    body.insert("session".into(), json!(session));
    if let Some(p) = pane {
        body.insert("pane".into(), json!(p));
    }
    let (dash_base, token) = dash_http_config(home);
    let Ok(client) = reqwest::Client::builder()
        .connect_timeout(Duration::from_secs(2))
        .timeout(Duration::from_secs(6))
        .build()
    else {
        return tool_error("Failed to initialize HTTP client for cc-dash.");
    };
    let mut req = client
        .post(format!("{dash_base}/focus"))
        .json(&Value::Object(body));
    if let Some(ref tok) = token {
        req = req.header("X-Comandos-Token", tok);
    }
    match req.send().await {
        Ok(r) if r.status().is_success() => text_result(&json!({
            "ok": true,
            "session": session,
            "pane": pane,
        })),
        Ok(r) => {
            let status = r.status();
            let err_body: Value = r.json().await.unwrap_or_else(|_| json!({}));
            let msg = err_body
                .get("error")
                .and_then(Value::as_str)
                .unwrap_or("Failed to focus session");
            tool_error(&format!("POST /focus failed (HTTP {status}): {msg}"))
        }
        Err(e) => tool_error(&format!("Failed to connect to cc-dash ({dash_base}): {e}")),
    }
}

async fn close_comandos_tab(home: &Path, args: &Value) -> Value {
    let session = args
        .get("session")
        .and_then(Value::as_str)
        .map(str::trim)
        .unwrap_or("");
    if !valid_session_token(session) {
        return tool_error("Invalid or empty session parameter.");
    }
    let mut body = Map::new();
    body.insert("session".into(), json!(session));
    if let Some(ephemeral) = args.get("ephemeral").and_then(Value::as_bool) {
        body.insert("ephemeral".into(), json!(ephemeral));
    }
    let (dash_base, token) = dash_http_config(home);
    let Ok(client) = reqwest::Client::builder()
        .connect_timeout(Duration::from_secs(2))
        .timeout(Duration::from_secs(6))
        .build()
    else {
        return tool_error("Failed to initialize HTTP client for cc-dash.");
    };
    let mut req = client
        .post(format!("{dash_base}/tab-close"))
        .json(&Value::Object(body));
    if let Some(ref tok) = token {
        req = req.header("X-Comandos-Token", tok);
    }
    match req.send().await {
        Ok(r) if r.status().is_success() => text_result(&json!({
            "ok": true,
            "session": session,
        })),
        Ok(r) => {
            let status = r.status();
            let err_body: Value = r.json().await.unwrap_or_else(|_| json!({}));
            let msg = err_body
                .get("error")
                .and_then(Value::as_str)
                .unwrap_or("Failed to close tab");
            tool_error(&format!("POST /tab-close failed (HTTP {status}): {msg}"))
        }
        Err(e) => tool_error(&format!("Failed to connect to cc-dash ({dash_base}): {e}")),
    }
}

async fn send_key_to_comandos_session(home: &Path, args: &Value) -> Value {
    let session = args
        .get("session")
        .and_then(Value::as_str)
        .map(str::trim)
        .unwrap_or("");
    if !valid_session_token(session) {
        return tool_error("Invalid or empty session parameter.");
    }
    let pane = args
        .get("pane")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty());
    if let Some(p) = pane
        && !valid_pane_token(p)
    {
        return tool_error("Invalid pane parameter (expected %N format).");
    }
    let key = args
        .get("key")
        .or_else(|| args.get("tecla"))
        .and_then(Value::as_str)
        .map(str::trim)
        .unwrap_or("");
    if !comandos_core::schema::is_allowed_key(key) {
        return tool_error(&format!(
            "Invalid key '{key}'. Allowed keys: {}.",
            comandos_core::schema::ALLOWED_KEYS.join(", ")
        ));
    }
    let mut body = Map::new();
    body.insert("session".into(), json!(session));
    body.insert("key".into(), json!(key));
    if let Some(p) = pane {
        body.insert("pane".into(), json!(p));
    }
    let (dash_base, token) = dash_http_config(home);
    let Ok(client) = reqwest::Client::builder()
        .connect_timeout(Duration::from_secs(2))
        .timeout(Duration::from_secs(6))
        .build()
    else {
        return tool_error("Failed to initialize HTTP client for cc-dash.");
    };
    let mut req = client
        .post(format!("{dash_base}/key"))
        .json(&Value::Object(body));
    if let Some(ref tok) = token {
        req = req.header("X-Comandos-Token", tok);
    }
    match req.send().await {
        Ok(r) if r.status().is_success() => text_result(&json!({
            "ok": true,
            "session": session,
            "pane": pane,
            "key": key,
        })),
        Ok(r) => {
            let status = r.status();
            let err_body: Value = r.json().await.unwrap_or_else(|_| json!({}));
            let msg = err_body
                .get("error")
                .and_then(Value::as_str)
                .unwrap_or("Failed to send key");
            tool_error(&format!("POST /key failed (HTTP {status}): {msg}"))
        }
        Err(e) => tool_error(&format!("Failed to connect to cc-dash ({dash_base}): {e}")),
    }
}

#[derive(Clone)]
struct TranscriptTurn {
    idx: usize,
    role: &'static str,
    text: String,
}

fn sanitize_handoff_id(raw: &str) -> Option<String> {
    let trimmed = raw.trim().trim_end_matches(".md");
    if trimmed.is_empty()
        || trimmed.len() > 160
        || trimmed.contains("..")
        || !trimmed
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, '-' | '_' | '.'))
    {
        return None;
    }
    Some(trimmed.to_owned())
}

fn read_tail_utf8(path: &Path, max_bytes: usize) -> std::io::Result<String> {
    use std::io::{Read, Seek, SeekFrom};
    let mut f = fs::File::open(path)?;
    let len = f.metadata()?.len();
    let skip_first_partial = len > max_bytes as u64;
    if skip_first_partial {
        f.seek(SeekFrom::End(-(max_bytes as i64)))?;
    }
    let mut buf = Vec::new();
    f.take(max_bytes as u64).read_to_end(&mut buf)?;
    let mut text = String::from_utf8_lossy(&buf).into_owned();
    if skip_first_partial
        && let Some(pos) = text.find('\n')
    {
        text.drain(..=pos);
    }
    Ok(text)
}

fn extract_backtick_path_from_md(md: &str) -> Option<String> {
    for line in md.lines() {
        let trimmed = line.trim();
        for prefix in ["Archivo:", "- Transcript completo:", "Transcript completo:"] {
            if let Some(rest) = trimmed.strip_prefix(prefix)
                && let Some(start) = rest.find('`')
                && let Some(end) = rest[start + 1..].find('`')
            {
                let candidate = rest[start + 1..start + 1 + end].trim();
                if !candidate.is_empty() {
                    return Some(candidate.to_owned());
                }
            }
        }
    }
    None
}

fn parse_transcript_turns(raw: &str) -> Vec<TranscriptTurn> {
    let mut turns = Vec::new();
    for line in raw.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() || !trimmed.starts_with('{') {
            continue;
        }
        let Ok(v) = serde_json::from_str::<Value>(trimmed) else {
            continue;
        };
        let kind = v.get("type").and_then(Value::as_str).unwrap_or("");
        match kind {
            "USER_INPUT" => {
                let raw_c = v.get("content").and_then(Value::as_str).unwrap_or("");
                let cleaned = raw_c
                    .split("<USER_REQUEST>")
                    .nth(1)
                    .and_then(|s| s.split("</USER_REQUEST>").next())
                    .unwrap_or(raw_c)
                    .trim();
                if !cleaned.is_empty() {
                    turns.push(TranscriptTurn {
                        idx: turns.len() + 1,
                        role: "usuario",
                        text: clip(cleaned, 600),
                    });
                }
            }
            "PLANNER_RESPONSE" => {
                let mut parts = Vec::new();
                if let Some(txt) = v
                    .get("content")
                    .or_else(|| v.get("response"))
                    .or_else(|| v.get("text"))
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                {
                    parts.push(clip(txt, 520));
                }
                if let Some(calls) = v.get("tool_calls").and_then(Value::as_array) {
                    let names: Vec<&str> = calls
                        .iter()
                        .filter_map(|c| c.get("name").and_then(Value::as_str))
                        .take(6)
                        .collect();
                    if !names.is_empty() {
                        parts.push(format!("[intento tool: {}]", names.join(", ")));
                    }
                }
                if !parts.is_empty() {
                    turns.push(TranscriptTurn {
                        idx: turns.len() + 1,
                        role: "agente",
                        text: parts.join(" "),
                    });
                }
            }
            "user" | "assistant" => {
                let role = if kind == "user" { "usuario" } else { "agente" };
                let content = v
                    .get("message")
                    .and_then(|m| m.get("content"))
                    .or_else(|| v.get("content"));
                let mut parts = Vec::new();
                match content {
                    Some(Value::String(s)) if !s.trim().is_empty() => {
                        parts.push(clip(s, 520));
                    }
                    Some(Value::Array(blocks)) => {
                        for blk in blocks {
                            match blk.get("type").and_then(Value::as_str) {
                                Some("text") => {
                                    if let Some(t) = blk.get("text").and_then(Value::as_str)
                                        && !t.trim().is_empty()
                                    {
                                        parts.push(clip(t, 450));
                                    }
                                }
                                Some("tool_use") => {
                                    let name =
                                        blk.get("name").and_then(Value::as_str).unwrap_or("tool");
                                    let inp = blk
                                        .get("input")
                                        .map(|i| clip(&i.to_string(), 140))
                                        .unwrap_or_default();
                                    parts.push(format!("[intento tool {name}: {inp}]"));
                                }
                                Some("tool_result") => {
                                    let is_err = blk
                                        .get("is_error")
                                        .and_then(Value::as_bool)
                                        .unwrap_or(false);
                                    let tag = if is_err {
                                        "error tool"
                                    } else {
                                        "resultado tool"
                                    };
                                    let body = match blk.get("content") {
                                        Some(Value::String(s)) => clip(s, 260),
                                        Some(other) => clip(&other.to_string(), 260),
                                        None => String::new(),
                                    };
                                    if !body.is_empty() {
                                        parts.push(format!("[{tag}: {body}]"));
                                    }
                                }
                                _ => {}
                            }
                        }
                    }
                    _ => {}
                }
                if !parts.is_empty() {
                    turns.push(TranscriptTurn {
                        idx: turns.len() + 1,
                        role,
                        text: clip(&parts.join(" | "), 600),
                    });
                }
            }
            "response_item" => {
                if let Some(payload) = v.get("payload") {
                    let ptype = payload.get("type").and_then(Value::as_str).unwrap_or("");
                    if ptype == "message" {
                        let role = match payload.get("role").and_then(Value::as_str) {
                            Some("user") => "usuario",
                            _ => "agente",
                        };
                        if let Some(items) = payload.get("content").and_then(Value::as_array) {
                            let joined: Vec<String> = items
                                .iter()
                                .filter_map(|i| i.get("text").and_then(Value::as_str))
                                .map(|s| clip(s, 450))
                                .filter(|s| !s.is_empty())
                                .collect();
                            if !joined.is_empty() {
                                turns.push(TranscriptTurn {
                                    idx: turns.len() + 1,
                                    role,
                                    text: clip(&joined.join(" "), 600),
                                });
                            }
                        }
                    } else if ptype == "function_call_output"
                        && let Some(out) = payload.get("output").and_then(Value::as_str)
                    {
                        turns.push(TranscriptTurn {
                            idx: turns.len() + 1,
                            role: "herramienta",
                            text: format!("[resultado tool: {}]", clip(out, 320)),
                        });
                    }
                }
            }
            _ => {
                if let Some(r) = v.get("role").and_then(Value::as_str)
                    && matches!(r, "user" | "assistant")
                    && let Some(c) = v.get("content").and_then(Value::as_str)
                    && !c.trim().is_empty()
                {
                    turns.push(TranscriptTurn {
                        idx: turns.len() + 1,
                        role: if r == "user" { "usuario" } else { "agente" },
                        text: clip(c, 560),
                    });
                }
            }
        }
    }
    turns
}

fn query_previous_session(home: &Path, args: &Value) -> Value {
    let Some(handoff_id) = args
        .get("handoff_id")
        .and_then(Value::as_str)
        .and_then(sanitize_handoff_id)
    else {
        return tool_error("Invalid or empty handoff_id (pass only the handoff ID without paths).");
    };
    let question = args
        .get("question")
        .or_else(|| args.get("pregunta"))
        .and_then(Value::as_str)
        .map(str::trim)
        .unwrap_or("");
    if question.is_empty() {
        return tool_error("Missing 'question' with the keywords or query to search.");
    }
    let max_turns = args
        .get("max_turns")
        .or_else(|| args.get("max_turnos"))
        .and_then(Value::as_u64)
        .map(|n| (n as usize).clamp(1, 10))
        .unwrap_or(6);

    let handoffs_dir = home.join(".claude/hooks/session-handoffs");
    let meta_path = handoffs_dir.join(format!("{handoff_id}.meta.json"));
    let md_path = handoffs_dir.join(format!("{handoff_id}.md"));

    let mut harness = String::from("unknown");
    let mut transcript_str = String::new();
    if let Ok(raw_meta) = fs::read_to_string(&meta_path)
        && let Ok(meta) = serde_json::from_str::<Value>(&raw_meta)
    {
        if let Some(h) = meta.get("harness").and_then(Value::as_str) {
            harness = h.to_owned();
        }
        if let Some(tp) = meta.get("transcriptPath").and_then(Value::as_str) {
            transcript_str = tp.to_owned();
        }
    }
    if transcript_str.is_empty()
        && let Ok(md) = fs::read_to_string(&md_path)
        && let Some(tp) = extract_backtick_path_from_md(&md)
    {
        transcript_str = tp;
    }
    if transcript_str.is_empty() {
        return tool_error(&format!(
            "No transcript found for handoff_id '{handoff_id}'."
        ));
    }

    let Ok(home_canon) = fs::canonicalize(home) else {
        return tool_error("Failed to verify home directory.");
    };
    let Ok(tp_canon) = fs::canonicalize(&transcript_str) else {
        return tool_error(&format!(
            "Transcript file does not exist on disk for handoff_id '{handoff_id}'."
        ));
    };
    if !tp_canon.starts_with(&home_canon) {
        return tool_error("Transcript path rejected: outside the user's home directory.");
    }

    let raw = match read_tail_utf8(&tp_canon, HANDOFF_TRANSCRIPT_TAIL_BYTES) {
        Ok(s) => s,
        Err(e) => return tool_error(&format!("Failed to read transcript: {e}")),
    };
    let turns = parse_transcript_turns(&raw);
    if turns.is_empty() {
        return tool_error("Transcript contains no readable turns.");
    }

    let q_words = words(question);
    let q_fold = fold(question);
    let total_turns = turns.len();
    let mut scored: Vec<(i64, usize)> = Vec::new();
    for (pos, t) in turns.iter().enumerate() {
        let tf = fold(&t.text);
        let tw = words(&t.text);
        let mut score: i64 = 0;
        let mut matched_terms = 0i64;
        for qw in &q_words {
            if tw.contains(qw) {
                score += 10;
                matched_terms += 1;
            } else if qw.len() > 2 && tf.contains(qw.as_str()) {
                score += 5;
                matched_terms += 1;
            }
        }
        if !q_fold.is_empty() && tf.contains(&q_fold) {
            score += 25;
            matched_terms += 1;
        }
        if matched_terms > 0 {
            let recency_bonus = ((pos as i64) * 8) / (total_turns.max(1) as i64);
            scored.push((matched_terms * 100 + score + recency_bonus, pos));
        }
    }
    scored.sort_by(|a, b| b.0.cmp(&a.0).then_with(|| b.1.cmp(&a.1)));

    let mut chosen_positions: Vec<usize> = Vec::new();
    for &(_, pos) in scored.iter().take(max_turns) {
        if !chosen_positions.contains(&pos) {
            chosen_positions.push(pos);
        }
    }
    if let Some(&(_, best_pos)) = scored.first() {
        for next in (best_pos + 1)..=(best_pos + 2).min(total_turns - 1) {
            if !chosen_positions.contains(&next) {
                chosen_positions.push(next);
            }
        }
    }
    for tail_pos in total_turns.saturating_sub(2)..total_turns {
        if !chosen_positions.contains(&tail_pos) {
            chosen_positions.push(tail_pos);
        }
    }
    chosen_positions.sort_unstable();

    let mut out = format!(
        "Consulta sobre sesión anterior (handoff_id: {handoff_id} · harness: {harness} · turnos totales: {total_turns} · coincidencias: {})\n\
         Nota: [intento tool] indica llamada emitida, [resultado/error tool] indica desenlace real; revisa turnos posteriores por si hubo corrección.\n\n",
        scored.len()
    );
    for pos in chosen_positions {
        let t = &turns[pos];
        let entry = format!("[T{} · {}] {}\n", t.idx, t.role, clip(&t.text, 500));
        if out.len() + entry.len() > HANDOFF_QUERY_MAX_BYTES {
            out.push_str("… (recortado al presupuesto de 4.8 KB; haz una pregunta más específica si falta algo).\n");
            break;
        }
        out.push_str(&entry);
    }
    json!({"content": [{"type": "text", "text": out}]})
}

static SPILL_COUNTER: AtomicU64 = AtomicU64::new(0);

fn spill_threshold_bytes() -> usize {
    std::env::var("COMANDOS_HUB_SPILL_BYTES")
        .ok()
        .and_then(|v| v.trim().parse::<usize>().ok())
        .unwrap_or(DEFAULT_SPILL_BYTES)
}

fn default_spill_dir() -> PathBuf {
    if let Ok(dir) = std::env::var("COMANDOS_HUB_SPILL_DIR") {
        let trimmed = dir.trim();
        if !trimmed.is_empty() {
            return PathBuf::from(trimmed);
        }
    }
    let uid = std::env::var("UID")
        .ok()
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| {
            std::fs::read_to_string("/proc/self/status")
                .ok()
                .and_then(|s| {
                    s.lines()
                        .find(|l| l.starts_with("Uid:"))
                        .and_then(|l| l.split_whitespace().nth(1))
                        .map(|u| u.to_owned())
                })
                .unwrap_or_else(|| "user".to_owned())
        });
    std::env::temp_dir().join(format!("comandos-mcp-spill-{uid}"))
}

fn safe_filename_part(s: &str, max_len: usize) -> String {
    let cleaned: String = s
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || c == '-' || c == '_' {
                c
            } else {
                '_'
            }
        })
        .take(max_len)
        .collect();
    if cleaned.is_empty() {
        "x".to_owned()
    } else {
        cleaned
    }
}

fn take_head_chars(s: &str, max_chars: usize) -> &str {
    match s.char_indices().nth(max_chars) {
        Some((idx, _)) => &s[..idx],
        None => s,
    }
}

fn take_tail_chars(s: &str, max_chars: usize) -> &str {
    let total = s.chars().count();
    if total <= max_chars {
        return s;
    }
    match s.char_indices().nth(total - max_chars) {
        Some((idx, _)) => &s[idx..],
        None => s,
    }
}

fn json_structure_summary(v: &Value) -> String {
    match v {
        Value::Object(map) => {
            let mut parts = Vec::new();
            for (k, val) in map.iter().take(12) {
                let desc = match val {
                    Value::Array(a) => format!("{k}[{}]", a.len()),
                    Value::Object(o) => format!("{k}{{{}}}", o.len()),
                    _ => k.clone(),
                };
                parts.push(desc);
            }
            let suffix = if map.len() > 12 { ", …" } else { "" };
            format!(
                "Estructura JSON: objeto ({} llaves): [{}{}]",
                map.len(),
                parts.join(", "),
                suffix
            )
        }
        Value::Array(arr) => {
            let first_keys = arr
                .first()
                .and_then(|x| x.as_object())
                .map(|o| {
                    let ks: Vec<&str> = o.keys().take(10).map(|s| s.as_str()).collect();
                    format!(" · llaves[0]: [{}]", ks.join(", "))
                })
                .unwrap_or_default();
            format!("Estructura JSON: arreglo ({} elementos){first_keys}", arr.len())
        }
        _ => String::new(),
    }
}

fn prune_old_spills(dir: &Path) {
    let Ok(entries) = fs::read_dir(dir) else {
        return;
    };
    let cutoff = SystemTime::now()
        .checked_sub(Duration::from_secs(SPILL_TTL_SECS))
        .unwrap_or(UNIX_EPOCH);
    for entry in entries.flatten() {
        let Ok(meta) = entry.metadata() else {
            continue;
        };
        if meta.is_file()
            && meta.modified().is_ok_and(|m| m < cutoff)
        {
            let _ = fs::remove_file(entry.path());
        }
    }
}

fn spill_large_result(
    spill_dir: &Path,
    server: &str,
    tool: &str,
    result: &Value,
    threshold: usize,
) -> Value {
    if threshold == 0 {
        return result.clone();
    }
    let content = result.get("content").and_then(|c| c.as_array());
    let structured = result.get("structuredContent").filter(|v| !v.is_null());

    let mut text_blocks: Vec<&str> = Vec::new();
    let mut media_blocks: Vec<Value> = Vec::new();
    let mut text_bytes: usize = 0;

    if let Some(items) = content {
        for item in items {
            if item.get("type").and_then(|t| t.as_str()) == Some("text")
                && let Some(t) = item.get("text").and_then(|t| t.as_str())
            {
                text_bytes = text_bytes.saturating_add(t.len());
                text_blocks.push(t);
            } else {
                media_blocks.push(item.clone());
            }
        }
    }
    let structured_str = structured.and_then(|v| serde_json::to_string_pretty(v).ok());
    if let Some(ref s) = structured_str {
        text_bytes = text_bytes.saturating_add(s.len());
    }
    if text_bytes <= threshold {
        return result.clone();
    }

    let payload = if text_blocks.len() == 1 && structured_str.is_none() {
        text_blocks[0].to_owned()
    } else if text_blocks.is_empty() && structured_str.is_some() {
        structured_str.unwrap_or_default()
    } else {
        let mut obj = Map::new();
        if !text_blocks.is_empty() {
            obj.insert("text".into(), json!(text_blocks));
        }
        if let Some(sc) = structured {
            obj.insert("structuredContent".into(), sc.clone());
        }
        serde_json::to_string_pretty(&Value::Object(obj)).unwrap_or_else(|_| result.to_string())
    };

    let parsed_json = serde_json::from_str::<Value>(&payload).ok();
    let ext = if parsed_json.is_some() { "json" } else { "txt" };

    let mut builder = fs::DirBuilder::new();
    builder.recursive(true).mode(0o700);
    if builder.create(spill_dir).is_err() {
        return result.clone();
    }
    let _ = fs::set_permissions(spill_dir, std::os::unix::fs::PermissionsExt::from_mode(0o700));
    prune_old_spills(spill_dir);

    let ts_ms = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis())
        .unwrap_or(0);
    let seq = SPILL_COUNTER.fetch_add(1, Ordering::Relaxed);
    let fname = format!(
        "{ts_ms}-{}-{}-{}-{seq}.{ext}",
        safe_filename_part(server, 24),
        safe_filename_part(tool, 32),
        std::process::id()
    );
    let file_path = spill_dir.join(fname);
    let Ok(mut file) = OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(&file_path)
    else {
        return result.clone();
    };
    if file.write_all(payload.as_bytes()).is_err() {
        let _ = fs::remove_file(&file_path);
        return result.clone();
    }

    let payload_bytes = payload.len();
    let approx_tokens = payload_bytes.div_ceil(4);
    let head = take_head_chars(&payload, SPILL_PREVIEW_HEAD_CHARS);
    let tail = take_tail_chars(&payload, SPILL_PREVIEW_TAIL_CHARS);
    let omitted = payload_bytes.saturating_sub(head.len() + tail.len());

    let mut preview = format!(
        "[ComandOS hub · salida recortada: {payload_bytes} B (~{approx_tokens} tok) guardada completa en {}]",
        file_path.display()
    );
    if let Some(ref jv) = parsed_json {
        let summary = json_structure_summary(jv);
        if !summary.is_empty() {
            preview.push('\n');
            preview.push_str(&summary);
        }
    }
    preview.push_str("\n--- inicio ---\n");
    preview.push_str(head);
    if omitted > 0 {
        preview.push_str(&format!("\n... ({omitted} bytes omitidos) ...\n"));
        preview.push_str(tail);
    }
    preview.push_str(&format!(
        "\n--- fin ---\nPara leer solo lo necesario sin inflar el contexto usa jq / rg / head / tail sobre {}.",
        file_path.display()
    ));

    let mut out_content = vec![json!({"type": "text", "text": preview})];
    out_content.extend(media_blocks);
    let mut out = Map::new();
    out.insert("content".into(), Value::Array(out_content));
    if let Some(is_err) = result.get("isError").and_then(|v| v.as_bool()) {
        out.insert("isError".into(), Value::Bool(is_err));
    }
    Value::Object(out)
}

fn strip_verbose_schema_fields(v: &Value) -> Value {
    match v {
        Value::Object(map) => {
            let mut out = Map::new();
            for (k, val) in map {
                if matches!(k.as_str(), "examples" | "$comment" | "title") {
                    continue;
                }
                if k == "description" {
                    if let Some(s) = val.as_str() {
                        let short = clip(s, 80);
                        if !short.is_empty() {
                            out.insert(k.clone(), Value::String(short));
                        }
                    }
                    continue;
                }
                out.insert(k.clone(), strip_verbose_schema_fields(val));
            }
            Value::Object(out)
        }
        Value::Array(arr) => Value::Array(arr.iter().map(strip_verbose_schema_fields).collect()),
        other => other.clone(),
    }
}

fn compact_input_schema(schema: &Value, max_bytes: usize) -> Value {
    if schema.to_string().len() <= max_bytes {
        return schema.clone();
    }
    let trimmed = strip_verbose_schema_fields(schema);
    if trimmed.to_string().len() <= max_bytes {
        return trimmed;
    }
    let Some(obj) = schema.as_object() else {
        return trimmed;
    };
    let mut compact = Map::new();
    if let Some(t) = obj.get("type") {
        compact.insert("type".into(), t.clone());
    }
    if let Some(req) = obj.get("required") {
        compact.insert("required".into(), req.clone());
    }
    if let Some(props) = obj.get("properties").and_then(|p| p.as_object()) {
        let mut cprops = Map::new();
        for (k, v) in props {
            let mut spec = Map::new();
            if let Some(t) = v.get("type") {
                spec.insert("type".into(), t.clone());
            }
            if let Some(en) = v.get("enum").and_then(|e| e.as_array()) {
                let cut: Vec<Value> = en.iter().take(10).cloned().collect();
                spec.insert("enum".into(), Value::Array(cut));
            }
            cprops.insert(k.clone(), Value::Object(spec));
        }
        compact.insert("properties".into(), Value::Object(cprops));
    }
    compact.insert(
        "_compacted".into(),
        json!("Schema compacted; search this tool by exact name if you need full details."),
    );
    Value::Object(compact)
}

fn tool_definitions() -> Value {
    json!([
        {
            "name": SEARCH,
            "title": "Search ComandOS tools",
            "description": "Searches tools across ComandOS MCP servers, which are not preloaded into this session to save context. Returns matching server, tool, description, and inputSchema. Always call this before call_tool. With empty query and a server, lists that server's tools; with neither query nor server, lists available servers.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "query": {"type": "string", "description": "Keywords: action, topic, or tool name (e.g. 'send email', 'whatsapp messages', 'create task')."},
                    "server": {"type": "string", "description": "Optional: restrict search to this server."},
                    "limit": {"type": "integer", "minimum": 1, "maximum": MAX_LIMIT, "description": "Optional: max results (default: 15)."}
                },
                "required": ["query"]
            }
        },
        {
            "name": CALL,
            "title": "Call a ComandOS tool",
            "description": "Invokes a tool on a ComandOS MCP server found via search_tools. Pass the server, exact tool name, and arguments matching its inputSchema; outputs >8 KB are spilled to a private temp file and returned with a preview + path.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "server": {"type": "string", "description": "Server returned by search_tools."},
                    "tool": {"type": "string", "description": "Exact tool name."},
                    "arguments": {"type": "object", "additionalProperties": true, "description": "Arguments matching the tool's inputSchema."}
                },
                "required": ["server", "tool"]
            }
        }
    ])
}

#[derive(Clone)]
struct Listing {
    updated: f64,
    fingerprint: String,
    summary: String,
    tools: Arc<Vec<Value>>,
}
#[derive(Clone)]
struct Failure {
    reason: String,
    at: f64,
    fingerprint: String,
}
/// Cached server state in the hub index: its latest tool listing and latest failure.
#[derive(Clone, Default)]
struct Entry {
    listing: Option<Listing>,
    failure: Option<Failure>,
}
impl Entry {
    fn to_json(&self, name: &str) -> Value {
        let mut data = json!({"version":1,"server":name});
        if let Some(l) = &self.listing {
            data["updated_at"] = json!(l.updated);
            data["fingerprint"] = json!(l.fingerprint);
            data["summary"] = json!(l.summary);
            data["tools"] = json!(*l.tools);
        }
        if let Some(f) = &self.failure {
            data["failure"] = json!({"reason":f.reason,"at":f.at,"fingerprint":f.fingerprint});
        }
        data
    }
    fn from_json(data: &Value) -> Option<Self> {
        let listing = (|| {
            Some(Listing {
                updated: data
                    .get("updated_at")
                    .or_else(|| data.get("actualizado"))
                    .and_then(Value::as_f64)?,
                fingerprint: data
                    .get("fingerprint")
                    .or_else(|| data.get("huella"))
                    .and_then(Value::as_str)?
                    .to_owned(),
                summary: data
                    .get("summary")
                    .or_else(|| data.get("resumen"))
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .to_owned(),
                tools: Arc::new(
                    data.get("tools")
                        .or_else(|| data.get("herramientas"))
                        .and_then(Value::as_array)?
                        .clone(),
                ),
            })
        })();
        let failure = (|| {
            let f = data.get("failure").or_else(|| data.get("fallo"))?;
            Some(Failure {
                reason: f
                    .get("reason")
                    .or_else(|| f.get("motivo"))
                    .and_then(Value::as_str)?
                    .to_owned(),
                at: f
                    .get("at")
                    .or_else(|| f.get("en"))
                    .and_then(Value::as_f64)?,
                fingerprint: f
                    .get("fingerprint")
                    .or_else(|| f.get("huella"))
                    .and_then(Value::as_str)?
                    .to_owned(),
            })
        })();
        (listing.is_some() || failure.is_some()).then_some(Self { listing, failure })
    }
    fn failed_recently(&self, fingerprint: &str, now: f64) -> bool {
        self.failure
            .as_ref()
            .is_some_and(|f| f.fingerprint == fingerprint && now - f.at < RETRY_AFTER)
    }
}
struct Child {
    transport: Transport,
    summary: String,
}

struct Hub {
    home: PathBuf,
    catalog: PathBuf,
    program: String,
    prefix: Vec<String>,
    index: Mutex<HashMap<String, Entry>>,
    running: Mutex<HashMap<String, watch::Receiver<bool>>>,
    loaded: OnceCell<()>,
    permits: Arc<Semaphore>,
    children: tokio::sync::Mutex<HashMap<String, Arc<OnceCell<Arc<Child>>>>>,
}

fn lock<T>(mutex: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    mutex
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
}
fn safe(name: &str) -> bool {
    !name.is_empty()
        && name.len() <= 128
        && name
            .bytes()
            .all(|c| c.is_ascii_alphanumeric() || c == b'_' || c == b'-')
}
/// Texto en una línea, sin espacios repetidos y cortado en `limit` caracteres.
fn clip(text: &str, limit: usize) -> String {
    let flat = text.split_whitespace().collect::<Vec<_>>().join(" ");
    if flat.chars().count() <= limit {
        return flat;
    }
    let mut out: String = flat.chars().take(limit.saturating_sub(1)).collect();
    out.push('…');
    out
}
/// Minúsculas y sin tildes, para comparar consultas en español con nombres en inglés.
fn fold(text: &str) -> String {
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
fn words(text: &str) -> Vec<String> {
    fold(text)
        .split(|c: char| !c.is_alphanumeric())
        .filter(|w| !w.is_empty())
        .map(str::to_owned)
        .collect()
}
fn text_result(value: &Value) -> Value {
    json!({"content":[{"type":"text","text":value.to_string()}]})
}
fn tool_error(message: &str) -> Value {
    json!({"content":[{"type":"text","text":message}],"isError":true})
}
fn summary_of(initialized: &Value) -> String {
    let title = initialized["serverInfo"]["title"].as_str().unwrap_or("");
    let text = if title.is_empty() {
        initialized["instructions"]
            .as_str()
            .and_then(|i| i.lines().map(str::trim).find(|l| !l.is_empty()))
            .unwrap_or("")
    } else {
        title
    };
    let sentence = text.split(". ").next().unwrap_or(text);
    clip(sentence.trim_start_matches('#').trim(), SUMMARY)
}
fn compact_tool(tool: &Value) -> Option<Value> {
    let name = tool["name"].as_str().filter(|n| !n.is_empty())?;
    let mut out = json!({"name":name,"description":tool["description"].as_str().unwrap_or(""),"inputSchema":tool.get("inputSchema").filter(|s| s.is_object()).cloned().unwrap_or_else(|| json!({"type":"object"}))});
    if let Some(title) = tool["title"].as_str().filter(|t| !t.is_empty()) {
        out["title"] = json!(title);
    }
    Some(out)
}

async fn rpc(transport: &Transport, method: &str, params: Value) -> Result<Value> {
    let response = transport
        .request(json!({"jsonrpc":"2.0","method":method,"params":params}))
        .await
        .map_err(|e| e.to_string())?;
    if let Some(error) = response.get("error") {
        return Err(clip(
            error["message"].as_str().unwrap_or("error del servidor"),
            200,
        ));
    }
    response
        .get("result")
        .filter(|r| r.is_object())
        .cloned()
        .ok_or_else(|| "respuesta inválida del servidor".into())
}
async fn list_tools(transport: &Transport) -> Result<Vec<Value>> {
    let mut tools = Vec::new();
    let mut cursor: Option<String> = None;
    for _ in 0..MAX_PAGES {
        let params = cursor
            .as_ref()
            .map(|c| json!({"cursor":c}))
            .unwrap_or_else(|| json!({}));
        let page = rpc(transport, "tools/list", params).await?;
        let items = page["tools"]
            .as_array()
            .ok_or("tools/list sin lista de herramientas")?;
        tools.extend(items.iter().filter_map(compact_tool));
        cursor = page["nextCursor"]
            .as_str()
            .filter(|c| !c.is_empty())
            .map(str::to_owned);
        if cursor.is_none() {
            return Ok(tools);
        }
    }
    Ok(tools)
}

impl Hub {
    fn new(home: &Path, catalog: &Path) -> Result<Self> {
        let executable = std::env::current_exe().map_err(|_| "Extension executable unavailable")?;
        let mut prefix = Vec::new();
        // El binario multicall (`comandos`) despacha primero `ext`; el autónomo no.
        if executable
            .file_name()
            .is_none_or(|name| name != "comandos-extensions")
        {
            prefix.push("ext".to_owned());
        }
        prefix.extend([
            "--home".into(),
            home.to_string_lossy().into_owned(),
            "--catalog".into(),
            catalog.to_string_lossy().into_owned(),
        ]);
        Ok(Self {
            home: home.into(),
            catalog: catalog.into(),
            program: executable
                .to_str()
                .ok_or("Extension executable unavailable")?
                .into(),
            prefix,
            index: Mutex::new(HashMap::new()),
            running: Mutex::new(HashMap::new()),
            loaded: OnceCell::new(),
            permits: Arc::new(Semaphore::new(CONCURRENCY)),
            children: tokio::sync::Mutex::new(HashMap::new()),
        })
    }

    /// Servidores habilitados del catálogo, leídos en cada uso: un cambio de catálogo se ve
    /// sin reiniciar el hub. Mismo criterio que `serve`.
    fn servers(&self) -> Result<Map<String, Value>> {
        use std::io::Read;
        let mut bytes = Vec::new();
        std::fs::File::open(&self.catalog)
            .map_err(|_| "Catalog unavailable")?
            .take(8 * 1024 * 1024 + 1)
            .read_to_end(&mut bytes)
            .map_err(|_| "Catalog unavailable")?;
        if bytes.len() > 8 * 1024 * 1024 {
            return Err("Catalog too large".into());
        }
        let mut catalog = config::parse_json(&bytes)?;
        if catalog["version"] != 1 {
            return Err("Unsupported catalog".into());
        }
        let servers = catalog["servers"]
            .as_object_mut()
            .map(std::mem::take)
            .unwrap_or_default();
        Ok(servers
            .into_iter()
            .filter(|(name, spec)| {
                name != NAME
                    && spec.as_object().is_some_and(|o| !o.is_empty())
                    && spec.get("enabled").is_none_or(crate::py_truthy)
            })
            .collect())
    }

    fn cache_path(&self, name: &str) -> PathBuf {
        config::state_dir(&self.home)
            .join("hub")
            .join(format!("{name}.json"))
    }

    /// Carga una vez el índice guardado en disco para los servidores del catálogo.
    async fn load_disk(self: &Arc<Self>) {
        self.loaded
            .get_or_init(|| async {
                let Ok(servers) = self.servers() else { return };
                let names: Vec<String> = servers.keys().filter(|n| safe(n)).cloned().collect();
                let hub = self.clone();
                let loaded = tokio::task::spawn_blocking(move || {
                    names
                        .into_iter()
                        .filter_map(|name| {
                            let raw = std::fs::read(hub.cache_path(&name)).ok()?;
                            let data: Value = serde_json::from_slice(&raw).ok()?;
                            Some((name, Entry::from_json(&data)?))
                        })
                        .collect::<Vec<_>>()
                })
                .await
                .unwrap_or_default();
                let mut index = lock(&self.index);
                for (name, entry) in loaded {
                    index.entry(name).or_insert(entry);
                }
            })
            .await;
    }

    fn child_spec(&self, name: &str) -> Value {
        let mut args = self.prefix.clone();
        args.extend(["serve".to_owned(), name.to_owned()]);
        json!({"command":self.program,"args":args})
    }

    async fn connect(&self, name: &str) -> Result<Child> {
        let transport = Transport::connect(&self.home, name, &self.child_spec(name))
            .await
            .map_err(|e| e.to_string())?;
        let initialized = rpc(&transport, "initialize", json!({"protocolVersion":normalize::LATEST_PROTOCOL_VERSION,"capabilities":{},"clientInfo":{"name":"comandos-hub","version":env!("CARGO_PKG_VERSION")}})).await?;
        transport
            .notify(json!({"jsonrpc":"2.0","method":"notifications/initialized"}))
            .await
            .map_err(|e| e.to_string())?;
        Ok(Child {
            transport,
            summary: summary_of(&initialized),
        })
    }

    /// Hijo persistente para `usar_herramienta`: se arranca una vez y se reutiliza.
    async fn child(&self, name: &str) -> Result<Arc<Child>> {
        for _ in 0..2 {
            let cell = self
                .children
                .lock()
                .await
                .entry(name.to_owned())
                .or_default()
                .clone();
            let result = cell
                .get_or_try_init(|| async {
                    tokio::time::timeout(START_TIMEOUT, self.connect(name))
                        .await
                        .map_err(|_| "tiempo de arranque agotado".to_owned())?
                        .map(Arc::new)
                })
                .await
                .cloned();
            let stale = match &result {
                Ok(child) => *child.transport.closed.borrow(),
                Err(_) => true,
            };
            if stale {
                let mut children = self.children.lock().await;
                if children.get(name).is_some_and(|c| Arc::ptr_eq(c, &cell)) {
                    children.remove(name);
                }
            }
            match result {
                Ok(child) if !stale => return Ok(child),
                Ok(_) => continue,
                Err(error) => return Err(error),
            }
        }
        Err("el servidor se cerró".into())
    }

    async fn live_child(&self, name: &str) -> Option<Arc<Child>> {
        let children = self.children.lock().await;
        children
            .get(name)
            .and_then(|cell| cell.get().cloned())
            .filter(|child| !*child.transport.closed.borrow())
    }

    async fn index_one(self: Arc<Self>, name: String, fingerprint: String) {
        let _permit = self.permits.clone().acquire_owned().await;
        let outcome = tokio::time::timeout(LIST_TIMEOUT, async {
            if let Some(child) = self.live_child(&name).await {
                return list_tools(&child.transport)
                    .await
                    .map(|tools| (tools, child.summary.clone()));
            }
            let mut child = self.connect(&name).await?;
            let tools = list_tools(&child.transport).await;
            child.transport.shutdown().await;
            tools.map(|tools| (tools, child.summary))
        })
        .await
        .unwrap_or_else(|_| Err("no respondió a tiempo".into()));
        let entry = {
            let mut index = lock(&self.index);
            let entry = index.entry(name.clone()).or_default();
            match outcome {
                Ok((tools, summary)) => {
                    entry.listing = Some(Listing {
                        updated: crate::metadata::now(),
                        fingerprint,
                        summary,
                        tools: Arc::new(tools),
                    });
                    entry.failure = None;
                }
                // Un refresco fallido conserva el listado anterior.
                Err(reason) => {
                    entry.failure = Some(Failure {
                        reason: clip(&reason, 200),
                        at: crate::metadata::now(),
                        fingerprint,
                    });
                }
            }
            entry.clone()
        };
        if safe(&name) {
            let path = self.cache_path(&name);
            let data = entry.to_json(&name);
            // Un fallo de disco no invalida el índice en memoria.
            let _ = tokio::task::spawn_blocking(move || config::save_json(&path, &data)).await;
        }
        lock(&self.running).remove(&name);
    }

    fn start(self: &Arc<Self>, name: &str, fingerprint: String) -> watch::Receiver<bool> {
        let mut running = lock(&self.running);
        if let Some(receiver) = running.get(name) {
            return receiver.clone();
        }
        let (done, receiver) = watch::channel(false);
        running.insert(name.to_owned(), receiver.clone());
        let hub = self.clone();
        let name = name.to_owned();
        tokio::spawn(async move {
            hub.index_one(name, fingerprint).await;
            let _ = done.send(true);
        });
        receiver
    }

    /// Deja indexados `servers`: espera a los que faltan (hasta `SEARCH_WAIT`) y refresca
    /// en segundo plano los caducados.
    async fn ensure(self: &Arc<Self>, servers: &[(&String, &Value)]) {
        self.load_disk().await;
        let mut waits = Vec::new();
        for (name, spec) in servers {
            let Ok(fingerprint) = config::fingerprint(spec) else {
                continue;
            };
            let now = crate::metadata::now();
            let entry = lock(&self.index).get(*name).cloned().unwrap_or_default();
            let current = entry
                .listing
                .as_ref()
                .filter(|l| l.fingerprint == fingerprint);
            let (start, wait) = if entry.failed_recently(&fingerprint, now) {
                (false, false)
            } else if let Some(listing) = current {
                (now - listing.updated > TTL, false)
            } else {
                (true, true)
            };
            if start {
                let mut receiver = self.start(name, fingerprint);
                if wait {
                    waits.push(async move {
                        let _ = receiver.wait_for(|done| *done).await;
                    });
                }
            }
        }
        let _ = tokio::time::timeout(SEARCH_WAIT, futures_util::future::join_all(waits)).await;
    }

    fn unavailable(&self, name: &str) -> Option<Value> {
        let entry = lock(&self.index).get(name).cloned().unwrap_or_default();
        let reason = match (&entry.listing, &entry.failure) {
            (Some(_), _) => return None,
            (None, Some(failure)) => format!("unavailable: {}", failure.reason),
            (None, None) if lock(&self.running).contains_key(name) => {
                "indexing; retry in a few seconds".to_owned()
            }
            (None, None) => "not indexed".to_owned(),
        };
        Some(json!({"server":name,"reason":reason}))
    }

    async fn instructions(self: &Arc<Self>) -> String {
        self.load_disk().await;
        let builtin = comandos_core::schema::compact_instructions(SEARCH, CALL);
        let servers = self.servers().unwrap_or_default();
        let header = format!(
            "{builtin}\n\nExternal MCP servers ({} available on demand via {SEARCH} + {CALL}):",
            servers.len()
        );
        let mut entries: Vec<(String, String)> = {
            let index = lock(&self.index);
            servers
                .iter()
                .map(|(name, spec)| {
                    let purpose = spec["description"]
                        .as_str()
                        .map(|d| clip(d, SUMMARY))
                        .filter(|d| !d.is_empty())
                        .or_else(|| match index.get(name) {
                            Some(Entry {
                                listing: Some(l), ..
                            }) if !l.summary.is_empty() => Some(l.summary.clone()),
                            _ => None,
                        })
                        .unwrap_or_default();
                    (name.clone(), purpose)
                })
                .collect()
        };
        entries.sort();
        let render = |with_purpose: bool| {
            let mut text = header.clone();
            for (name, purpose) in &entries {
                text.push_str("\n- ");
                text.push_str(name);
                if with_purpose && !purpose.is_empty() {
                    text.push_str(": ");
                    text.push_str(purpose);
                }
            }
            text
        };
        let full = render(true);
        if full.len() <= INSTRUCTIONS {
            return full;
        }
        let names = render(false);
        if names.len() <= INSTRUCTIONS {
            return names;
        }
        let mut text = header.clone();
        let mut shown = 0;
        for (name, _) in &entries {
            if text.len() + name.len() + 65 > INSTRUCTIONS {
                break;
            }
            text.push_str("\n- ");
            text.push_str(name);
            shown += 1;
        }
        text.push_str(&format!(
            "\n… and {} more (call {SEARCH} with empty query to list them).",
            entries.len() - shown
        ));
        text
    }

    async fn search(self: &Arc<Self>, args: &Value) -> Value {
        let query = args["query"].as_str().unwrap_or("").trim().to_owned();
        let server = args
            .get("server")
            .or_else(|| args.get("servidor"))
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(|s| crate::catalog::alias(s).to_owned());
        let limit_val = args.get("limit").or_else(|| args.get("limite"));
        let limit = limit_val
            .and_then(|v| v.as_u64().or_else(|| v.as_f64().map(|f| f.max(0.0) as u64)))
            .map(|n| (n as usize).clamp(1, MAX_LIMIT));
        let servers = match self.servers() {
            Ok(servers) => servers,
            Err(error) => return tool_error(&format!("Catalog unavailable: {error}")),
        };
        if let Some(server) = &server
            && server != NAME
            && !servers.contains_key(server)
        {
            return tool_error(&format!(
                "Unknown or disabled server: {server}. Available: {NAME}, {}",
                servers.keys().cloned().collect::<Vec<_>>().join(", ")
            ));
        }
        if query.is_empty() && server.is_none() {
            self.load_disk().await;
            let index = lock(&self.index);
            let mut list: Vec<Value> = servers
                .iter()
                .map(|(name, spec)| {
                    let mut row = json!({"server":name});
                    if let Some(d) = spec["description"].as_str() {
                        row["description"] = json!(clip(d, DESCRIPTION));
                    }
                    if let Some(Entry {
                        listing: Some(l), ..
                    }) = index.get(name)
                    {
                        if !l.summary.is_empty() && row.get("description").is_none() {
                            row["description"] = json!(l.summary);
                        }
                        row["tools"] = json!(l.tools.len());
                    }
                    row
                })
                .collect();
            list.push(json!({
                "server": NAME,
                "tools": builtin_tools().len(),
                "schema_resource": comandos_core::schema::RESOURCE_INDEX_URI,
                "description": "Built-in ComandOS actions: list, open, focus, close, send to, press keys in, and read visible sessions, plus query previous handoff sessions."
            }));
            list.sort_by(|a, b| a["server"].as_str().cmp(&b["server"].as_str()));
            return text_result(
                &json!({"servers":list,"next_step":format!("Call {SEARCH} with a query or server to inspect tools.")}),
            );
        }
        let targets: Vec<(&String, &Value)> = servers
            .iter()
            .filter(|(name, _)| server.as_ref().is_none_or(|s| s == *name))
            .collect();
        if !targets.is_empty() {
            self.ensure(&targets).await;
        }
        let mut unavailable = Vec::new();
        let mut listings = Vec::new();
        if server.is_none() || server.as_deref() == Some(NAME) {
            listings.push((NAME.to_owned(), Arc::new(builtin_tools())));
        }
        {
            let index = lock(&self.index);
            for (name, _) in &targets {
                if let Some(Entry {
                    listing: Some(listing),
                    ..
                }) = index.get(*name)
                {
                    listings.push(((*name).clone(), listing.tools.clone()));
                }
            }
        }
        for (name, _) in &targets {
            if let Some(row) = self.unavailable(name) {
                unavailable.push(row);
            }
        }
        let entry = |server: &str, tool: &Value, schema_budget: Option<usize>| {
            let mut row = json!({"server":server,"tool":tool["name"],"description":clip(tool["description"].as_str().unwrap_or(""),DESCRIPTION)});
            if let Some(budget) = schema_budget {
                row["inputSchema"] = compact_input_schema(&tool["inputSchema"], budget);
            }
            row
        };
        let mut result = if query.is_empty() {
            // Single-server listing: all its tools; include schemas only if they fit the budget.
            let (name, tools) = listings
                .first()
                .map(|(n, t)| (n.clone(), t.clone()))
                .unwrap_or_else(|| (server.clone().unwrap_or_default(), Arc::new(Vec::new())));
            let limit = limit.unwrap_or(DEFAULT_LIMIT);
            let schema_budget = (tools.len() <= limit).then_some(if tools.len() == 1 {
                SCHEMA_BUDGET_SINGLE
            } else {
                SCHEMA_BUDGET_MULTI
            });
            let mut used_bytes = 0usize;
            let mut omitted_schemas = 0usize;
            let mut rows = Vec::with_capacity(tools.len());
            for t in tools.iter() {
                let budget = schema_budget.filter(|_| used_bytes < SEARCH_TOTAL_BUDGET);
                let row = entry(&name, t, budget);
                if schema_budget.is_some() && budget.is_none() {
                    omitted_schemas += 1;
                }
                used_bytes = used_bytes.saturating_add(row.to_string().len());
                rows.push(row);
            }
            let mut result = json!({"server":name,"total":tools.len(),"tools":rows});
            if schema_budget.is_none() {
                result["note"] = json!(format!(
                    "inputSchema omitted for {} tools: search by exact name with {SEARCH} to inspect its schema.",
                    tools.len()
                ));
            } else if omitted_schemas > 0 {
                result["note"] = json!(format!(
                    "inputSchema omitted on {omitted_schemas} tool(s) to preserve context; search by exact name with {SEARCH} to inspect it."
                ));
            }
            result
        } else {
            let limit = limit.unwrap_or(DEFAULT_LIMIT);
            let tokens = words(&query);
            let exact = fold(&query);
            let mut scored = Vec::new();
            for (server, tools) in &listings {
                let server_words = words(server);
                let folded_server = fold(server);
                for tool in tools.iter() {
                    let name = tool["name"].as_str().unwrap_or("");
                    let folded_name = fold(name);
                    let name_words = words(name);
                    let title = fold(tool["title"].as_str().unwrap_or(""));
                    let description = fold(tool["description"].as_str().unwrap_or(""));
                    let description_words = words(&description);
                    let builtin_spec = (server == NAME)
                        .then(|| comandos_core::schema::find_action(name))
                        .flatten();
                    let alias_words: Vec<String> = builtin_spec
                        .map(|spec| spec.aliases.iter().flat_map(|a| words(a)).collect())
                        .unwrap_or_default();
                    let mut matched = 0;
                    let mut score = 0;
                    for token in &tokens {
                        let mut hit = 0;
                        if name_words.contains(token) || alias_words.contains(token) {
                            hit += 6;
                        } else if folded_name.contains(token.as_str())
                            || title.contains(token.as_str())
                        {
                            hit += 4;
                        }
                        if let Some(spec) = builtin_spec {
                            if spec.keywords.iter().any(|kw| *kw == token.as_str()) {
                                hit += 5;
                            } else if token.len() > 2
                                && spec.keywords.iter().any(|kw| kw.starts_with(token.as_str()))
                            {
                                hit += 3;
                            }
                        }
                        if server_words.contains(token) {
                            hit += 3;
                        } else if folded_server.contains(token.as_str()) {
                            hit += 2;
                        }
                        if description_words.contains(token) {
                            hit += 2;
                        } else if token.len() > 2 && description.contains(token.as_str()) {
                            hit += 1;
                        }
                        if hit > 0 {
                            matched += 1;
                            score += hit;
                        }
                    }
                    let exact_alias = builtin_spec.is_some_and(|spec| {
                        spec.aliases.iter().any(|al| {
                            let fal = fold(al);
                            fal == exact || format!("{folded_server} {fal}") == exact
                        })
                    });
                    if folded_name == exact
                        || format!("{folded_server} {folded_name}") == exact
                        || exact_alias
                    {
                        matched += 1;
                        score += 50;
                    }
                    if matched > 0 {
                        scored.push((matched * 100 + score, server.clone(), tool));
                    }
                }
            }
            scored.sort_by(|a, b| {
                b.0.cmp(&a.0)
                    .then_with(|| a.1.cmp(&b.1))
                    .then_with(|| a.2["name"].as_str().cmp(&b.2["name"].as_str()))
            });
            let total = scored.len();
            let chosen: Vec<_> = scored.into_iter().take(limit).collect();
            let per_tool_budget = if chosen.len() == 1 {
                SCHEMA_BUDGET_SINGLE
            } else {
                SCHEMA_BUDGET_MULTI
            };
            let mut used_bytes = 0usize;
            let mut omitted_schemas = 0usize;
            let mut hits = Vec::with_capacity(chosen.len());
            for (_, server, tool) in chosen {
                let budget = if used_bytes < SEARCH_TOTAL_BUDGET {
                    Some(per_tool_budget)
                } else {
                    omitted_schemas += 1;
                    None
                };
                let row = entry(&server, tool, budget);
                used_bytes = used_bytes.saturating_add(row.to_string().len());
                hits.push(row);
            }
            let mut result = json!({"total":total,"tools":hits});
            if total == 0 {
                result["note"] = json!(format!(
                    "No matches. Try different keywords or call {SEARCH} with an empty query to list servers."
                ));
            } else if omitted_schemas > 0 {
                result["note"] = json!(format!(
                    "inputSchema omitted on {omitted_schemas} result(s) to preserve context; search by exact name with {SEARCH} to inspect it."
                ));
            }
            result
        };
        if !unavailable.is_empty() {
            result["unavailable"] = json!(unavailable);
        }
        result["next_step"] = json!(format!(
            "Call {CALL} with server, tool, and arguments."
        ));
        text_result(&result)
    }

    async fn call(self: &Arc<Self>, args: &Value) -> Value {
        let (Some(server), Some(tool)) = (
            args.get("server")
                .or_else(|| args.get("servidor"))
                .and_then(Value::as_str)
                .filter(|s| !s.is_empty()),
            args.get("tool")
                .or_else(|| args.get("herramienta"))
                .and_then(Value::as_str)
                .filter(|s| !s.is_empty()),
        ) else {
            return tool_error(&format!("Missing server and tool (use {SEARCH})."));
        };
        let server = crate::catalog::alias(server);
        let arguments = match args.get("arguments").or_else(|| args.get("argumentos")) {
            None | Some(Value::Null) => json!({}),
            Some(Value::Object(o)) => Value::Object(o.clone()),
            // Some models pass arguments as a JSON-encoded string.
            Some(Value::String(s)) => match serde_json::from_str::<Value>(s) {
                Ok(v) if v.is_object() => v,
                _ => return tool_error("arguments must be a JSON object."),
            },
            Some(_) => return tool_error("arguments must be a JSON object."),
        };
        if server == NAME {
            let canonical = comandos_core::schema::find_action(tool)
                .map(|a| a.name)
                .unwrap_or(tool);
            return match canonical {
                QUERY_HANDOFF_TOOL => {
                    let home = self.home.clone();
                    tokio::task::spawn_blocking(move || query_previous_session(&home, &arguments))
                        .await
                        .unwrap_or_else(|_| tool_error("Failed querying previous session."))
                }
                LIST_SESSIONS_TOOL => list_comandos_sessions(&self.home, &arguments).await,
                OPEN_SESSION_TOOL => open_comandos_session(&self.home, &arguments).await,
                SEND_TO_SESSION_TOOL => send_to_comandos_session(&self.home, &arguments).await,
                READ_SESSION_TOOL => read_comandos_session(&self.home, &arguments).await,
                FOCUS_SESSION_TOOL => focus_comandos_session(&self.home, &arguments).await,
                CLOSE_TAB_TOOL => close_comandos_tab(&self.home, &arguments).await,
                SEND_KEY_TOOL => send_key_to_comandos_session(&self.home, &arguments).await,
                _ => {
                    let available = comandos_core::schema::actions()
                        .iter()
                        .map(|a| a.name)
                        .collect::<Vec<_>>()
                        .join(", ");
                    tool_error(&format!(
                        "Unknown built-in tool on {NAME}: {tool}. Available: {available}."
                    ))
                }
            };
        }
        match self.servers() {
            Ok(servers) if servers.contains_key(server) => {}
            Ok(_) => {
                return tool_error(&format!(
                    "Unknown or disabled server: {server}. Call {SEARCH} with an empty query to list available servers."
                ));
            }
            Err(error) => return tool_error(&format!("Catalog unavailable: {error}")),
        }
        if is_protected(&self.home, server, tool) {
            let home = self.home.clone();
            let server_name = server.to_owned();
            let approved =
                tokio::task::spawn_blocking(move || consume_approval(&home, &server_name))
                    .await
                    .unwrap_or(Ok(false));
            match approved {
                Ok(true) => {}
                Ok(false) => {
                    match request_interactive_approval(&self.home, server, tool, &arguments).await {
                        Some(Ok(())) => {}
                        Some(Err(msg)) => return tool_error(&msg),
                        None => {
                            return tool_error(&format!(
                                "Protected action blocked by hub guard: {server}/{tool} requires explicit approval. Authorize 1 use with: cc-approve {server} 120 (or: cc-extensions approve {server} 120 1)"
                            ));
                        }
                    }
                }
                Err(error) => {
                    return tool_error(&format!(
                        "Failed checking approval for {server}/{tool}: {error}. Authorize 1 use with: cc-approve {server} 120"
                    ));
                }
            }
        }
        let child = match self.child(server).await {
            Ok(child) => child,
            Err(error) => return tool_error(&format!("No se pudo iniciar {server}: {error}")),
        };
        let response = child
            .transport
            .request(json!({"jsonrpc":"2.0","method":"tools/call","params":{"name":tool,"arguments":arguments}}))
            .await;
        match response {
            Ok(response) => {
                if let Some(error) = response.get("error") {
                    return tool_error(&format!(
                        "{server}/{tool} falló: {}",
                        error["message"].as_str().unwrap_or("error del servidor")
                    ));
                }
                match response.get("result").filter(|r| r.is_object()) {
                    Some(result) => spill_large_result(
                        &default_spill_dir(),
                        server,
                        tool,
                        result,
                        spill_threshold_bytes(),
                    ),
                    None => tool_error(&format!("{server}/{tool}: respuesta inválida.")),
                }
            }
            Err(error) => tool_error(&format!("{server}/{tool} falló: {error}")),
        }
    }

    async fn close(&self) {
        let children = std::mem::take(&mut *self.children.lock().await);
        for cell in children.into_values() {
            if let Ok(cell) = Arc::try_unwrap(cell)
                && let Some(child) = cell.into_inner()
                && let Ok(mut child) = Arc::try_unwrap(child)
            {
                child.transport.shutdown().await;
            }
        }
    }
}

fn error(id: Value, code: i64, message: &str) -> Value {
    json!({"jsonrpc":"2.0","id":id,"error":{"code":code,"message":message}})
}

async fn respond(hub: Arc<Hub>, request: Value) -> Value {
    let id = request["id"].clone();
    let params = &request["params"];
    match request["method"].as_str().unwrap_or("") {
        "initialize" => {
            let version = normalize::negotiated_version(&params["protocolVersion"]).to_owned();
            json!({"jsonrpc":"2.0","id":id,"result":{
                "protocolVersion":version,
                "capabilities":{
                    "tools":{"listChanged":false},
                    "resources":{"subscribe":false,"listChanged":false}
                },
                "serverInfo":{"name":NAME,"title":"ComandOS","version":env!("CARGO_PKG_VERSION")},
                "instructions":hub.instructions().await,
            }})
        }
        _ => {
            let arguments = params
                .get("arguments")
                .filter(|a| a.is_object())
                .cloned()
                .unwrap_or_else(|| json!({}));
            let result = match params["name"].as_str().unwrap_or("") {
                SEARCH | SEARCH_LEGACY => hub.search(&arguments).await,
                CALL | CALL_LEGACY => hub.call(&arguments).await,
                other => return error(id, -32602, &format!("Unknown tool: {other}")),
            };
            json!({"jsonrpc":"2.0","id":id,"result":result})
        }
    }
}

pub async fn serve(home: &Path, catalog: &Path) -> Result<()> {
    let hub = Arc::new(Hub::new(home, catalog)?);
    let (input_tx, mut input_rx) = mpsc::channel(8);
    let (end_tx, mut end_rx) = watch::channel(false);
    let input = tokio::spawn(async move {
        let mut reader = BufReader::new(tokio::io::stdin());
        loop {
            match line(&mut reader).await {
                Ok(Some(bytes)) => {
                    if input_tx.send(bytes).await.is_err() {
                        break;
                    }
                }
                _ => {
                    let _ = end_tx.send(true);
                    break;
                }
            }
        }
    });
    let mut signals = tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate())
        .map_err(|_| "Signal setup failed")?;
    let (output_tx, mut output_rx) = mpsc::channel::<Value>(8);
    let (output_end, mut output_closed) = watch::channel(false);
    let writer = tokio::spawn(async move {
        let mut stdout = tokio::io::stdout();
        while let Some(value) = output_rx.recv().await {
            let mut bytes = value.to_string().into_bytes();
            bytes.push(b'\n');
            if stdout.write_all(&bytes).await.is_err() || stdout.flush().await.is_err() {
                break;
            }
        }
        let _ = output_end.send(true);
    });
    let mut jobs: JoinSet<(String, Value)> = JoinSet::new();
    let mut running: HashMap<String, AbortHandle> = HashMap::new();
    loop {
        tokio::select! {
            biased;
            _=end_rx.changed()=>break,
            _=signals.recv()=>break,
            _=tokio::signal::ctrl_c()=>break,
            _=output_closed.changed()=>break,
            Some(done)=jobs.join_next(),if !jobs.is_empty()=>{
                if let Ok((key,response))=done {
                    running.remove(&key);
                    if output_tx.send(response).await.is_err() {break;}
                }
            },
            bytes=input_rx.recv()=>{
                let Some(bytes)=bytes else {break};
                let request:Value=match comandos_core::json::parse_slice(&bytes) {
                    Ok(v)=>v,
                    Err(_)=>{if output_tx.send(error(Value::Null,-32700,"Parse error")).await.is_err(){break;}continue;}
                };
                let method=request["method"].as_str().unwrap_or("").to_owned();
                if request.get("id").is_none() {
                    if method=="notifications/cancelled" {
                        let key=request["params"]["requestId"].to_string();
                        if let Some(handle)=running.remove(&key) {handle.abort();}
                    }
                    continue;
                }
                let id=request["id"].clone();
                let key=id.to_string();
                let immediate=if request["jsonrpc"]!="2.0" || !matches!(id,Value::String(_)|Value::Number(_)) || method.is_empty() {
                    Some(error(id,-32600,"Invalid request"))
                } else {
                    match method.as_str() {
                        "ping"=>Some(json!({"jsonrpc":"2.0","id":id,"result":{}})),
                        "tools/list"=>Some(json!({"jsonrpc":"2.0","id":id,"result":{"tools":tool_definitions()}})),
                        "resources/list"=>Some(json!({"jsonrpc":"2.0","id":id,"result":{"resources":comandos_core::schema::mcp_resources()}})),
                        "resources/templates/list"=>Some(json!({"jsonrpc":"2.0","id":id,"result":{"resourceTemplates":comandos_core::schema::mcp_resource_templates()}})),
                        "resources/read"=>{
                            let uri=request["params"]["uri"].as_str().unwrap_or("");
                            match comandos_core::schema::read_resource(uri) {
                                Some(content)=>Some(json!({"jsonrpc":"2.0","id":id,"result":{"contents":[content]}})),
                                None=>Some(error(id,-32602,&format!("Unknown resource URI: {uri}. Available: {} or {}.",comandos_core::schema::RESOURCE_INDEX_URI,comandos_core::schema::RESOURCE_ACTION_TEMPLATE))),
                            }
                        }
                        "prompts/list"=>Some(json!({"jsonrpc":"2.0","id":id,"result":{"prompts":[]}})),
                        "initialize"|"tools/call" if running.contains_key(&key) || running.len()>=MAX_INFLIGHT => Some(error(id,-32000,"Request limit reached")),
                        "initialize"|"tools/call"=>None,
                        _=>Some(error(id,-32601,"Method not found")),
                    }
                };
                if let Some(response)=immediate {
                    if output_tx.send(response).await.is_err() {break;}
                    continue;
                }
                let hub=hub.clone();
                let task_key=key.clone();
                let handle=jobs.spawn(async move {(task_key,respond(hub,request).await)});
                running.insert(key,handle);
            },
        }
    }
    jobs.abort_all();
    while jobs.join_next().await.is_some() {}
    input.abort();
    writer.abort();
    hub.close().await;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn clip_and_fold_keep_text_short_and_accent_free() {
        assert_eq!(clip("  uno\n dos   tres ", 50), "uno dos tres");
        assert_eq!(clip("abcdef", 4), "abc…");
        assert_eq!(fold("Envíar Correo ÑU"), "enviar correo nu");
        assert_eq!(
            words("gmail-send_message: Envía"),
            ["gmail", "send", "message", "envia"]
        );
    }

    #[test]
    fn summary_prefers_title_then_first_instruction_sentence() {
        assert_eq!(
            summary_of(&json!({"serverInfo":{"title":"Correo"}})),
            "Correo"
        );
        assert_eq!(
            summary_of(
                &json!({"serverInfo":{},"instructions":"\n# Gmail de Jesús. Lee y envía.\nMás"})
            ),
            "Gmail de Jesús"
        );
        assert_eq!(summary_of(&json!({})), "");
    }

    #[test]
    fn tool_definitions_are_two_spanish_tools() {
        let tools = tool_definitions();
        let names: Vec<_> = tools
            .as_array()
            .unwrap()
            .iter()
            .map(|t| t["name"].as_str().unwrap())
            .collect();
        assert_eq!(names, [SEARCH, CALL]);
        assert!(tools.to_string().len() < 3000);
    }

    #[test]
    fn guard_rules_protect_sends_and_destructive_ops_while_allowing_reads() {
        let tmp = std::env::temp_dir().join(format!("comandos-guard-unit-{}", std::process::id()));
        let _ = fs::remove_dir_all(&tmp);
        fs::create_dir_all(&tmp).unwrap();

        assert!(is_protected(&tmp, "whatsapp", "send_message"));
        assert!(is_protected(&tmp, "whatsapp", "SEND_FILE"));
        assert!(is_protected(&tmp, "whatsapp", "schedule_message"));
        assert!(is_protected(&tmp, "whatsapp", "delete_message"));
        assert!(!is_protected(&tmp, "whatsapp", "list_chats"));
        assert!(!is_protected(&tmp, "whatsapp", "get_message"));

        assert!(is_protected(&tmp, "telegram", "send_message"));
        assert!(is_protected(&tmp, "telegram", "edit_message"));
        assert!(is_protected(&tmp, "telegram", "delete_message"));
        assert!(!is_protected(&tmp, "telegram", "list_dialogs"));

        for mail in ["gmail", "gmail-work", "corp-mail", "proton-mail"] {
            assert!(is_protected(&tmp, mail, "send_email"), "{mail}");
            assert!(is_protected(&tmp, mail, "reply_thread"), "{mail}");
            assert!(is_protected(&tmp, mail, "trash_message"), "{mail}");
            assert!(!is_protected(&tmp, mail, "search_emails"), "{mail}");
            assert!(!is_protected(&tmp, mail, "read_email"), "{mail}");
        }

        for ex in ["bitso", "bybit"] {
            assert!(is_protected(&tmp, ex, "place_order"), "{ex}");
            assert!(is_protected(&tmp, ex, "cancel_all_orders"), "{ex}");
            assert!(is_protected(&tmp, ex, "close_position"), "{ex}");
            assert!(is_protected(&tmp, ex, "withdraw_funds"), "{ex}");
            assert!(is_protected(&tmp, ex, "internal_transfer"), "{ex}");
            assert!(!is_protected(&tmp, ex, "get_cancelled_orders"), "{ex}");
            assert!(!is_protected(&tmp, ex, "list_closed_pnl"), "{ex}");
            assert!(!is_protected(&tmp, ex, "status"), "{ex}");
        }

        for infra in ["cloudflare", "digitalocean"] {
            assert!(is_protected(&tmp, infra, "delete_dns_record"), "{infra}");
            assert!(is_protected(&tmp, infra, "destroy_droplet"), "{infra}");
            assert!(is_protected(&tmp, infra, "purge_cache"), "{infra}");
            assert!(!is_protected(&tmp, infra, "list_zones"), "{infra}");
            assert!(!is_protected(&tmp, infra, "get_droplet"), "{infra}");
        }

        let _ = fs::remove_dir_all(&tmp);
    }

    #[test]
    fn spill_leaves_small_results_verbatim_and_respects_disable() {
        let tmp = std::env::temp_dir().join(format!("comandos-spill-small-{}", std::process::id()));
        let _ = fs::remove_dir_all(&tmp);
        let small = json!({
            "content": [{"type": "text", "text": "hola mundo"}],
            "isError": false
        });
        assert_eq!(
            spill_large_result(&tmp, "gmail", "search", &small, DEFAULT_SPILL_BYTES),
            small
        );
        assert!(!tmp.exists());

        let big = json!({
            "content": [{"type": "text", "text": "a".repeat(20_000)}]
        });
        assert_eq!(spill_large_result(&tmp, "gmail", "search", &big, 0), big);
        assert!(!tmp.exists());
    }

    #[test]
    fn spill_saves_large_json_and_preserves_media_and_error() {
        let tmp = std::env::temp_dir().join(format!("comandos-spill-big-{}", std::process::id()));
        let _ = fs::remove_dir_all(&tmp);
        let items: Vec<Value> = (0..200)
            .map(|i| json!({"id": i, "subject": format!("Correo número {i} con texto largo de prueba")}))
            .collect();
        let big_json = serde_json::to_string(&json!({"messages": items, "nextPage": "tok123"})).unwrap();
        assert!(big_json.len() > DEFAULT_SPILL_BYTES);

        let raw = json!({
            "content": [
                {"type": "text", "text": big_json},
                {"type": "image", "data": "iVBORw0KGgo=", "mimeType": "image/png"}
            ],
            "isError": true
        });
        let spilled = spill_large_result(&tmp, "gmail", "list_messages", &raw, DEFAULT_SPILL_BYTES);
        assert_eq!(spilled["isError"], true);
        let blocks = spilled["content"].as_array().unwrap();
        assert_eq!(blocks.len(), 2);
        assert_eq!(blocks[1]["type"], "image");
        let preview = blocks[0]["text"].as_str().unwrap();
        assert!(preview.contains("salida recortada:"));
        assert!(preview.contains("Estructura JSON: objeto"));
        assert!(preview.contains("messages[200]"));
        assert!(preview.len() < 4500);

        // Verify full original JSON was saved to disk intact
        let files: Vec<_> = fs::read_dir(&tmp).unwrap().flatten().collect();
        assert_eq!(files.len(), 1);
        let saved_path = files[0].path();
        assert_eq!(saved_path.extension().and_then(|e| e.to_str()), Some("json"));
        let saved = fs::read_to_string(&saved_path).unwrap();
        assert_eq!(saved, big_json);
        let _ = fs::remove_dir_all(&tmp);
    }

    #[test]
    fn compact_schema_preserves_small_and_shrinks_huge_keeping_required() {
        let small = json!({
            "type": "object",
            "properties": {"q": {"type": "string", "description": "query"}},
            "required": ["q"]
        });
        assert_eq!(compact_input_schema(&small, SCHEMA_BUDGET_MULTI), small);

        let mut props = Map::new();
        for i in 0..30 {
            props.insert(
                format!("campo_{i}"),
                json!({
                    "type": "string",
                    "description": "Descripción extremadamente larga para probar compactación ".repeat(5),
                    "examples": ["uno", "dos", "tres"]
                }),
            );
        }
        let huge = json!({
            "type": "object",
            "properties": props,
            "required": ["campo_0", "campo_1"]
        });
        assert!(huge.to_string().len() > 8000);
        let compact = compact_input_schema(&huge, SCHEMA_BUDGET_MULTI);
        assert!(compact.to_string().len() < 2000);
        assert_eq!(compact["required"], json!(["campo_0", "campo_1"]));
        assert_eq!(compact["properties"]["campo_0"]["type"], "string");
        assert!(compact.get("_compacted").is_some());
    }

    #[test]
    fn query_previous_session_returns_matches_revisions_and_caps_size() {
        let tmp = std::env::temp_dir().join(format!("comandos-qprev-{}", std::process::id()));
        let _ = fs::remove_dir_all(&tmp);
        let hdir = tmp.join(".claude/hooks/session-handoffs");
        fs::create_dir_all(&hdir).unwrap();
        let tp = tmp.join("session.jsonl");
        let mut lines = String::new();
        lines.push_str(&format!(
            "{}\n",
            json!({"type":"user","message":{"content":"Vamos a arreglar el timeout de Redis"}})
        ));
        lines.push_str(&format!(
            "{}\n",
            json!({"type":"assistant","message":{"content":[{"type":"text","text":"Probamos timeout de 5s en Redis"},{"type":"tool_use","name":"Edit","input":{"path":"redis.rs"}}]}})
        ));
        lines.push_str(&format!(
            "{}\n",
            json!({"type":"user","message":{"content":[{"type":"tool_result","is_error":true,"content":"timeout sigue fallando con 5s"}]}})
        ));
        lines.push_str(&format!(
            "{}\n",
            json!({"type":"assistant","message":{"content":[{"type":"text","text":"Decisión final: subimos timeout de Redis a 30s y agregamos backoff exponencial"}]}})
        ));
        for i in 0..80 {
            lines.push_str(&format!(
                "{}\n",
                json!({"type":"assistant","message":{"content":[{"type":"text","text":format!("Relleno de turno {i} {}", "z".repeat(300))}]}})
            ));
        }
        fs::write(&tp, lines).unwrap();
        fs::write(
            hdir.join("h-demo.meta.json"),
            json!({"harness":"claude","transcriptPath":tp.to_str().unwrap()}).to_string(),
        )
        .unwrap();

        let res = query_previous_session(
            &tmp,
            &json!({"handoff_id":"h-demo","question":"timeout Redis decisión"}),
        );
        assert!(res.get("isError").is_none());
        let text = res["content"][0]["text"].as_str().unwrap();
        assert!(text.contains("30s"));
        assert!(text.contains("backoff exponencial"));
        assert!(text.len() <= HANDOFF_QUERY_MAX_BYTES + 200);

        // Legacy Spanish parameter alias (`pregunta`) remains supported
        let legacy_res = query_previous_session(
            &tmp,
            &json!({"handoff_id":"h-demo","pregunta":"timeout Redis decisión"}),
        );
        assert!(legacy_res.get("isError").is_none());
        assert!(legacy_res["content"][0]["text"].as_str().unwrap().contains("30s"));

        // Reject path traversal
        let bad = query_previous_session(
            &tmp,
            &json!({"handoff_id":"../etc/passwd","question":"root"}),
        );
        assert_eq!(bad["isError"], true);

        // Reject transcript outside home
        fs::write(
            hdir.join("h-escape.meta.json"),
            json!({"harness":"claude","transcriptPath":"/etc/hosts"}).to_string(),
        )
        .unwrap();
        let esc = query_previous_session(
            &tmp,
            &json!({"handoff_id":"h-escape","question":"localhost"}),
        );
        assert_eq!(esc["isError"], true);

        let _ = fs::remove_dir_all(&tmp);
    }

    #[test]
    fn query_previous_session_parses_agy_transcript() {
        let tmp = std::env::temp_dir().join(format!("comandos-qprev-agy-{}", std::process::id()));
        let _ = fs::remove_dir_all(&tmp);
        let hdir = tmp.join(".claude/hooks/session-handoffs");
        fs::create_dir_all(&hdir).unwrap();
        let tp = tmp.join("transcript.jsonl");
        let lines = format!(
            "{}\n{}\n",
            json!({"type":"USER_INPUT","content":"<USER_REQUEST>Arregla el APK 2.4.49</USER_REQUEST>"}),
            json!({"type":"PLANNER_RESPONSE","content":"APK 2.4.49+67 subido a R2 y verificado HTTP 206","tool_calls":[{"name":"run_command"}]})
        );
        fs::write(&tp, lines).unwrap();
        fs::write(
            hdir.join("agy-1.meta.json"),
            json!({"harness":"agy","transcriptPath":tp.to_str().unwrap()}).to_string(),
        )
        .unwrap();
        let res = query_previous_session(
            &tmp,
            &json!({"handoff_id":"agy-1","question":"APK R2 206"}),
        );
        let text = res["content"][0]["text"].as_str().unwrap();
        assert!(text.contains("2.4.49+67"));
        assert!(text.contains("HTTP 206"));
        assert!(text.contains("[intento tool: run_command]"));
        let _ = fs::remove_dir_all(&tmp);
    }

    #[test]
    fn format_approval_preview_extracts_recipient_and_message() {
        let args = json!({
            "recipient": "+15550100123",
            "message": "Hola, mensaje de prueba."
        });
        let p = format_approval_preview("whatsapp", "send_message", &args);
        assert!(p.contains("whatsapp/send_message"));
        assert!(p.contains("Para: +15550100123"));
        assert!(p.contains("Mensaje: Hola, mensaje de prueba."));
    }

    #[test]
    fn format_approval_preview_preserves_full_long_email_body_and_newlines() {
        let body = format!(
            "Estimados:\n\n{}\n\nSaludos cordiales,\nJesús",
            "Doy seguimiento urgente a mi reclamo enviado el lunes 21 de diciembre. ".repeat(12)
        );
        let args = json!({
            "to": "servicioalcliente@toyota.com",
            "cc": "soporte@ejemplo.com",
            "subject": "Seguimiento urgente folio 01519909",
            "body": body
        });
        let p = format_approval_preview("gmail", "send_message", &args);
        assert!(p.contains("Para: servicioalcliente@toyota.com"));
        assert!(p.contains("CC: soporte@ejemplo.com"));
        assert!(p.contains("Asunto: Seguimiento urgente folio 01519909"));
        assert!(p.contains("Saludos cordiales,\nJesús"), "body was truncated or flattened: {p}");
        assert!(!p.ends_with('…'), "unexpected ellipsis truncation: {p}");
    }
}
