//! System Health & Dual-AI Auditors API (`GET /api/system-health`,
//! `POST /api/system-health/run-doctor`). Zero LLM token cost.

use super::{Answer, context_guard, reply};
use comandos_core::harness_contract::{DEFAULT_POPUP_TOKENS, DEFAULT_WARN_TOKENS};
use hyper::StatusCode;
use serde_json::{Value, json};
use std::{
    fs,
    os::unix::fs::MetadataExt,
    path::{Path, PathBuf},
    process::Command,
    sync::{LazyLock, Mutex},
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};

const DOCTOR_CACHE_TTL: Duration = Duration::from_secs(45);
const DEFAULT_SPILL_BYTES: usize = 8 * 1024;
const COLD_CACHE_MIN_TOKENS: u64 = 150_000;
const COLD_CACHE_IDLE_SECS: u64 = 300;
const CRITICAL_TOKENS: u64 = 420_000;

static DOCTOR_CACHE: LazyLock<Mutex<Option<(Instant, Value)>>> = LazyLock::new(|| Mutex::new(None));

fn home_dir() -> PathBuf {
    std::env::var_os("HOME")
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from("/tmp"))
}

fn find_doctor_bin() -> Option<PathBuf> {
    let candidates = [
        home_dir().join(".local/bin/cc-token-doctor"),
        PathBuf::from("/usr/local/bin/cc-token-doctor"),
    ];
    for c in candidates {
        if c.is_file() {
            return Some(c);
        }
    }
    None
}

fn exec_doctor(args: &[&str]) -> Option<Value> {
    let bin = find_doctor_bin()?;
    let output = Command::new(bin).args(args).output().ok()?;
    let raw = String::from_utf8_lossy(&output.stdout);
    serde_json::from_str::<Value>(raw.trim()).ok()
}

fn cached_or_run_doctor(force_refresh: bool) -> (Option<Value>, Option<Value>) {
    if !force_refresh
        && let Ok(guard) = DOCTOR_CACHE.lock()
        && let Some((at, val)) = guard.as_ref()
        && at.elapsed() < DOCTOR_CACHE_TTL
    {
        let health = val.get("checks_health").cloned().or_else(|| exec_doctor(&["--health", "--json"]));
        return (Some(val.clone()), health);
    }
    let full = exec_doctor(&["--json"]);
    let health = full
        .as_ref()
        .and_then(|v| v.get("checks_health").cloned())
        .or_else(|| exec_doctor(&["--health", "--json"]));
    if let Some(ref val) = full
        && let Ok(mut guard) = DOCTOR_CACHE.lock()
    {
        *guard = Some((Instant::now(), val.clone()));
    }
    (full, health)
}

fn read_recent_handoffs(home: &Path, limit: usize) -> Vec<Value> {
    let dir = home.join(".claude/hooks/session-handoffs");
    let Ok(entries) = fs::read_dir(&dir) else {
        return Vec::new();
    };
    let mut rows: Vec<(u64, String, u64)> = Vec::new();
    for entry in entries.flatten() {
        let path = entry.path();
        if path.extension().and_then(|e| e.to_str()) != Some("md") {
            continue;
        }
        let Ok(meta) = entry.metadata() else {
            continue;
        };
        if !meta.is_file() {
            continue;
        }
        let mtime = meta
            .modified()
            .ok()
            .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
            .map(|d| d.as_secs())
            .unwrap_or(0);
        let name = entry.file_name().to_string_lossy().into_owned();
        rows.push((mtime, name, meta.len()));
    }
    rows.sort_by(|a, b| b.0.cmp(&a.0));
    rows.truncate(limit);
    rows.into_iter()
        .map(|(mtime, name, bytes)| {
            json!({
                "name": name,
                "bytes": bytes,
                "mtimeSecs": mtime,
            })
        })
        .collect()
}

fn inspect_spill_dir() -> Value {
    let uid = fs::metadata(home_dir()).map(|m| m.uid()).unwrap_or(1000);
    let dir = std::env::temp_dir().join(format!("comandos-mcp-spill-{uid}"));
    let threshold = std::env::var("COMANDOS_HUB_SPILL_BYTES")
        .ok()
        .and_then(|v| v.parse::<usize>().ok())
        .unwrap_or(DEFAULT_SPILL_BYTES);
    let mut file_count = 0usize;
    let mut total_bytes = 0u64;
    if let Ok(entries) = fs::read_dir(&dir) {
        for entry in entries.flatten() {
            if let Ok(meta) = entry.metadata()
                && meta.is_file()
            {
                file_count += 1;
                total_bytes = total_bytes.saturating_add(meta.len());
            }
        }
    }
    json!({
        "enabled": threshold > 0,
        "thresholdBytes": threshold,
        "fileCount": file_count,
        "totalBytes": total_bytes,
    })
}

fn read_guard_policy(home: &Path) -> Value {
    let policy_path = home.join(".config/comandos/extensions/guard-policy.json");
    let custom = fs::read_to_string(&policy_path)
        .ok()
        .and_then(|s| serde_json::from_str::<Value>(&s).ok());
    let mut rules: Vec<Value> = Vec::new();
    let merge_defaults = custom
        .as_ref()
        .and_then(|v| v.get("merge_defaults").and_then(Value::as_bool))
        .unwrap_or(true);
    if merge_defaults {
        for (group, patterns) in [
            ("Mensajería (WhatsApp / Telegram)", "send_*, edit_*, delete_*, schedule_*"),
            ("Correo (MCP mail)", "send_*, reply_*, delete_*, trash_*"),
            ("Exchanges / Finanzas", "*place*, *cancel*, *close*, *withdraw*, *transfer*"),
            ("Infraestructura Cloud", "*delete*, *destroy*, *purge*"),
        ] {
            rules.push(json!({ "scope": group, "patterns": patterns, "source": "default" }));
        }
    }
    if let Some(obj) = custom
        .as_ref()
        .and_then(|v| v.get("protected").and_then(Value::as_object))
    {
        for (server, pats) in obj {
            let pat_str = pats
                .as_array()
                .map(|arr| {
                    arr.iter()
                        .filter_map(Value::as_str)
                        .collect::<Vec<_>>()
                        .join(", ")
                })
                .unwrap_or_default();
            rules.push(json!({ "scope": server, "patterns": pat_str, "source": "policy" }));
        }
    }
    let approvals_path = home.join(".local/state/comandos/extensions/approvals.json");
    let persistent = fs::read_to_string(&approvals_path)
        .ok()
        .and_then(|s| serde_json::from_str::<Value>(&s).ok())
        .and_then(|v| v.get("approvals").cloned())
        .unwrap_or_else(|| json!([]));

    json!({
        "hasCustomPolicy": custom.is_some(),
        "protectedRules": rules,
        "persistent": persistent,
        "live": context_guard::hub_approvals_snapshot(),
    })
}

fn read_quality_history(home: &Path, limit: usize) -> Vec<Value> {
    let path = home.join(".local/state/comandos/quality-checks.jsonl");
    let Ok(raw) = fs::read_to_string(&path) else {
        return Vec::new();
    };
    let mut rows: Vec<Value> = raw
        .lines()
        .filter(|l| !l.trim().is_empty())
        .filter_map(|l| serde_json::from_str::<Value>(l).ok())
        .collect();
    rows.reverse();
    rows.truncate(limit);
    rows
}

fn build_payload(force_refresh: bool) -> Value {
    let home = home_dir();
    let (doctor, health) = cached_or_run_doctor(force_refresh);
    let now_secs = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);
    let timers = health
        .as_ref()
        .and_then(|h| h.get("timers").cloned())
        .unwrap_or_else(|| json!([]));
    let last_7d = health
        .as_ref()
        .and_then(|h| h.get("last_7d").cloned())
        .unwrap_or_else(|| json!({}));
    let last_30d = health
        .as_ref()
        .and_then(|h| h.get("last_30d").cloned())
        .unwrap_or_else(|| json!({}));
    let last_run = health
        .as_ref()
        .and_then(|h| h.get("last_run").cloned())
        .unwrap_or(Value::Null);

    let skills_audit = comandos_extensions::skills_audit::load_or_run(&home, force_refresh);

    json!({
        "ok": true,
        "generatedAtSecs": now_secs,
        "doctorAvailable": doctor.is_some(),
        "doctor": doctor.unwrap_or(Value::Null),
        "guards": {
            "warnTokens": DEFAULT_WARN_TOKENS,
            "popupTokens": DEFAULT_POPUP_TOKENS,
            "criticalTokens": CRITICAL_TOKENS,
            "coldCacheMinTokens": COLD_CACHE_MIN_TOKENS,
            "coldCacheIdleSecs": COLD_CACHE_IDLE_SECS,
            "sleepGuardEnabled": context_guard::sleep_guard_enabled_pub(),
            "spill": inspect_spill_dir(),
            "handoffs": read_recent_handoffs(&home, 8),
        },
        "hubApproval": read_guard_policy(&home),
        "auditors": {
            "timers": timers,
            "last7d": last_7d,
            "last30d": last_30d,
            "lastRun": last_run,
            "history": read_quality_history(&home, 20),
        },
        "skillsAudit": skills_audit,
    })
}

pub async fn get_health() -> Answer {
    let payload = tokio::task::spawn_blocking(|| build_payload(false))
        .await
        .unwrap_or_else(|_| json!({"ok": false, "error": "system-health task failed"}));
    reply(StatusCode::OK, &payload)
}

pub async fn run_doctor() -> Answer {
    let payload = tokio::task::spawn_blocking(|| build_payload(true))
        .await
        .unwrap_or_else(|_| json!({"ok": false, "error": "run-doctor task failed"}));
    reply(StatusCode::OK, &payload)
}

pub async fn dismiss_skill_candidate(request: &crate::Request) -> Answer {
    let data: serde_json::Map<String, Value> =
        serde_json::from_slice(&request.body).unwrap_or_default();
    let id = data
        .get("id")
        .and_then(Value::as_str)
        .unwrap_or("")
        .trim()
        .to_owned();
    let reason = data
        .get("reason")
        .and_then(Value::as_str)
        .map(|s| s.trim().to_owned())
        .filter(|s| !s.is_empty());
    if id.is_empty() {
        return reply(
            StatusCode::BAD_REQUEST,
            &json!({"ok": false, "error": "Missing candidate id"}),
        );
    }
    let outcome = tokio::task::spawn_blocking(move || {
        let home = home_dir();
        comandos_extensions::skills_audit::dismiss_candidate(&home, &id, reason.as_deref())?;
        Ok::<Value, String>(build_payload(false))
    })
    .await;
    match outcome {
        Ok(Ok(payload)) => reply(StatusCode::OK, &payload),
        Ok(Err(msg)) => reply(StatusCode::NOT_FOUND, &json!({"ok": false, "error": msg})),
        Err(_) => reply(
            StatusCode::INTERNAL_SERVER_ERROR,
            &json!({"ok": false, "error": "dismiss task failed"}),
        ),
    }
}

pub async fn restore_skill_candidate(request: &crate::Request) -> Answer {
    let data: serde_json::Map<String, Value> =
        serde_json::from_slice(&request.body).unwrap_or_default();
    let id = data
        .get("id")
        .and_then(Value::as_str)
        .unwrap_or("")
        .trim()
        .to_owned();
    if id.is_empty() {
        return reply(
            StatusCode::BAD_REQUEST,
            &json!({"ok": false, "error": "Missing candidate id"}),
        );
    }
    let outcome = tokio::task::spawn_blocking(move || {
        let home = home_dir();
        comandos_extensions::skills_audit::restore_candidate(&home, &id)?;
        Ok::<Value, String>(build_payload(false))
    })
    .await;
    match outcome {
        Ok(Ok(payload)) => reply(StatusCode::OK, &payload),
        Ok(Err(msg)) => reply(StatusCode::NOT_FOUND, &json!({"ok": false, "error": msg})),
        Err(_) => reply(
            StatusCode::INTERNAL_SERVER_ERROR,
            &json!({"ok": false, "error": "restore task failed"}),
        ),
    }
}

pub async fn forge_skill_candidate(request: &crate::Request) -> Answer {
    let data: serde_json::Map<String, Value> =
        serde_json::from_slice(&request.body).unwrap_or_default();
    let id = data
        .get("id")
        .and_then(Value::as_str)
        .unwrap_or("")
        .trim()
        .to_owned();
    if id.is_empty() {
        return reply(
            StatusCode::BAD_REQUEST,
            &json!({"ok": false, "error": "Missing candidate id"}),
        );
    }
    let home = home_dir();
    let spec_res = tokio::task::spawn_blocking({
        let home = home.clone();
        let id = id.clone();
        move || comandos_extensions::skills_audit::forge_candidate_spec(&home, &id)
    })
    .await;
    let spec = match spec_res {
        Ok(Ok(s)) => s,
        Ok(Err(msg)) => return reply(StatusCode::NOT_FOUND, &json!({"ok": false, "error": msg})),
        Err(_) => {
            return reply(
                StatusCode::INTERNAL_SERVER_ERROR,
                &json!({"ok": false, "error": "forge spec task failed"}),
            );
        }
    };

    let dash_base = std::env::var("COMANDOS_DASH_URL")
        .ok()
        .filter(|s| !s.trim().is_empty())
        .unwrap_or_else(|| "http://127.0.0.1:4777".to_owned());
    let dash_base = dash_base.trim_end_matches('/').to_owned();
    let token = fs::read_to_string(home.join(".claude/hooks/dash-token"))
        .ok()
        .map(|s| s.trim().to_owned())
        .filter(|s| !s.is_empty());

    let Ok(client) = reqwest::Client::builder()
        .connect_timeout(Duration::from_secs(2))
        .timeout(Duration::from_secs(20))
        .build()
    else {
        return reply(
            StatusCode::INTERNAL_SERVER_ERROR,
            &json!({"ok": false, "error": "HTTP client init failed"}),
        );
    };

    let body = json!({
        "cwd": spec["cwd"],
        "agent": spec["agent"],
        "model": spec["model"],
        "effort": spec["effort"],
        "label": spec["label"],
        "launchedBy": "skill-forge",
        "launchedByAi": true,
    });
    let mut req = client
        .post(format!("{dash_base}/session-new"))
        .json(&body);
    if let Some(ref tok) = token {
        req = req.header("X-Comandos-Token", tok);
    }
    let resp = match req.send().await {
        Ok(r) => r,
        Err(e) => {
            return reply(
                StatusCode::BAD_GATEWAY,
                &json!({"ok": false, "error": format!("Failed launching Forge session: {e}")}),
            );
        }
    };
    let status = resp.status();
    let payload: Value = resp.json().await.unwrap_or_else(|_| json!({}));
    if !status.is_success() {
        return reply(
            status,
            &json!({"ok": false, "error": payload.get("error").and_then(Value::as_str).unwrap_or("Failed creating Forge session")}),
        );
    }
    let session = payload
        .get("session")
        .and_then(Value::as_str)
        .unwrap_or("")
        .to_owned();
    let prompt = spec["prompt"].as_str().unwrap_or("").to_owned();

    if !session.is_empty() && !prompt.is_empty() {
        let send_client = client.clone();
        let send_base = dash_base.clone();
        let send_token = token.clone();
        let send_session = session.clone();
        tokio::spawn(async move {
            tokio::time::sleep(Duration::from_millis(3200)).await;
            let mut sreq = send_client
                .post(format!("{send_base}/send"))
                .json(&json!({"session": send_session, "text": prompt, "aiController": "skill-forge"}));
            if let Some(ref tok) = send_token {
                sreq = sreq.header("X-Comandos-Token", tok);
            }
            let _ = sreq.send().await;
        });
    }

    reply(
        StatusCode::OK,
        &json!({
            "ok": true,
            "candidateId": id,
            "session": session,
            "agent": spec["agent"],
            "model": spec["model"],
            "effort": spec["effort"],
        }),
    )
}
