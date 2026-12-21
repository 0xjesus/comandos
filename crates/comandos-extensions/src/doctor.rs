//! Conformance checker (`cc-extensions doctor [provider|--all]`).
use crate::{
    Result, catalog,
    config::{self, Document, read_config, state_dir},
    hub,
    skills::{self, SKILL_BUDGET_MAX},
};
use serde_json::{Value, json};
use std::{
    fs,
    path::{Path, PathBuf},
};

pub const PROVIDERS: [&str; 7] = [
    "claude", "agy", "codex", "grok", "opencode", "omp", "muse",
];

const DEFAULT_CRITICAL_SAFETY_SKILLS: [&str; 3] = ["whatsapp", "telegram", "gmail"];

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Level {
    Pass,
    Warn,
    Fail,
}
impl Level {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Pass => "PASS",
            Self::Warn => "WARN",
            Self::Fail => "FAIL",
        }
    }
}

#[derive(Debug, Clone)]
pub struct TargetCheck {
    pub provider: String,
    pub path: PathBuf,
    pub config_status: Level,
    pub config_detail: String,
    pub hub_status: Level,
    pub hub_detail: String,
    pub skills_status: Level,
    pub skills_detail: String,
    pub guard_status: Level,
    pub guard_detail: String,
}
impl TargetCheck {
    pub fn overall(&self) -> Level {
        if [
            self.config_status,
            self.hub_status,
            self.skills_status,
            self.guard_status,
        ]
        .contains(&Level::Fail)
        {
            Level::Fail
        } else if [
            self.config_status,
            self.hub_status,
            self.skills_status,
            self.guard_status,
        ]
        .contains(&Level::Warn)
        {
            Level::Warn
        } else {
            Level::Pass
        }
    }
}

#[derive(Debug, Clone)]
pub struct Report {
    pub checks: Vec<TargetCheck>,
    pub skipped: Vec<String>,
    pub live_serve_processes: usize,
}
impl Report {
    pub fn failed(&self) -> bool {
        self.checks.iter().any(|c| c.overall() == Level::Fail)
    }
}

fn critical_safety_skills(home: &Path) -> Vec<String> {
    let mut names: Vec<String> = DEFAULT_CRITICAL_SAFETY_SKILLS
        .iter()
        .map(|s| (*s).to_owned())
        .collect();
    let policy_path = hub::guard_policy_path(home);
    if let Ok(bytes) = fs::read(policy_path)
        && let Ok(doc) = config::parse_json(&bytes)
        && let Some(arr) = doc.get("critical_skills").and_then(Value::as_array)
    {
        for name in arr.iter().filter_map(Value::as_str) {
            if !names.iter().any(|n| n == name) {
                names.push(name.to_owned());
            }
        }
    }
    let canonical = home.join(".agents/skills");
    names
        .into_iter()
        .filter(|name| skills::is_valid_skill(&canonical.join(name)))
        .collect()
}

fn skills_dir_for_target(home: &Path, target: &catalog::Target) -> PathBuf {
    let accounts_root = home.join(format!(".{}-accounts", target.kind));
    if target.path.starts_with(&accounts_root)
        && let Some(parent) = target.path.parent()
    {
        return parent.join("skills");
    }
    match target.kind {
        "claude" => home.join(".claude/skills"),
        "agy" => home.join(".gemini/config/skills"),
        "codex" => home.join(".codex/skills"),
        "grok" => home.join(".grok/skills"),
        "opencode" => home.join(".config/opencode/skills"),
        "omp" => home.join(".omp/agent/skills"),
        "muse" => {
            let dot = home.join(".muse/skills");
            if dot.exists() {
                dot
            } else {
                home.join(".config/muse/skills")
            }
        }
        _ => home.join(".agents/skills"),
    }
}

/// Counts live `cc-extensions serve` / `comandos-extensions serve` processes on Linux.
pub fn live_serve_process_count() -> usize {
    let my_pid = std::process::id();
    let Ok(entries) = fs::read_dir("/proc") else {
        return 0;
    };
    let mut count = 0usize;
    for entry in entries.flatten() {
        let Some(pid_str) = entry.file_name().to_str().map(str::to_owned) else {
            continue;
        };
        let Ok(pid) = pid_str.parse::<u32>() else {
            continue;
        };
        if pid == my_pid {
            continue;
        }
        let Ok(raw) = fs::read(entry.path().join("cmdline")) else {
            continue;
        };
        if raw.is_empty() {
            continue;
        }
        let args: Vec<&str> = raw
            .split(|&b| b == 0)
            .filter(|s| !s.is_empty())
            .filter_map(|s| std::str::from_utf8(s).ok())
            .collect();
        let Some(prog) = args.first() else {
            continue;
        };
        let bin = Path::new(prog)
            .file_name()
            .and_then(|n| n.to_str())
            .unwrap_or(prog);
        let is_ext = matches!(bin, "cc-extensions" | "comandos-extensions");
        let has_serve = args.iter().skip(1).any(|a| *a == "serve" || *a == "serve-direct");
        if is_ext && has_serve {
            count += 1;
        }
    }
    count
}

pub fn inspect(home: &Path, catalog_path: Option<&Path>, filter: Option<&str>) -> Result<Report> {
    let selected: Vec<&str> = match filter {
        None | Some("--all") | Some("all") => PROVIDERS.to_vec(),
        Some(provider) => {
            if let Some(found) = PROVIDERS.iter().copied().find(|p| *p == provider) {
                vec![found]
            } else {
                return Err(format!(
                    "Unknown provider: {provider}. Expected one of: {}, --all",
                    PROVIDERS.join(", ")
                ));
            }
        }
    };

    let cat_path = catalog_path
        .map(Path::to_path_buf)
        .unwrap_or_else(|| config::catalog_path(home));
    let catalog_enabled = config::read_bytes(&cat_path)
        .ok()
        .flatten()
        .and_then(|b| config::parse_json(&b).ok())
        .and_then(|c| {
            c["servers"].as_object().map(|s| {
                s.values()
                    .filter(|v| v.get("enabled").is_none_or(crate::py_truthy))
                    .count()
            })
        })
        .unwrap_or(0);

    let policies = read_config(&state_dir(home).join("client-policies.json"))
        .unwrap_or_else(|_| json!({}));
    let all_targets = catalog::targets(home)?;
    let required_safety = critical_safety_skills(home);
    let claude_hook_active = home.join(".claude/hooks/whatsapp-send-guard.sh").is_file();

    let mut checks = Vec::new();
    let mut skipped = Vec::new();

    for provider in selected {
        let installed: Vec<&catalog::Target> = all_targets
            .iter()
            .filter(|t| t.kind == provider && !t.mail_only && t.path.exists())
            .collect();
        if installed.is_empty() {
            skipped.push(provider.to_owned());
            continue;
        }
        for target in installed {
            let (config_status, config_detail, parsed) = match config::read_bytes(&target.path) {
                Ok(raw) => match Document::parse(&target.path, raw.as_deref()) {
                    Ok(doc) => (Level::Pass, "valid".to_owned(), Some(doc)),
                    Err(e) => (Level::Fail, format!("parse error: {e}"), None),
                },
                Err(e) => (Level::Fail, format!("read error: {e}"), None),
            };

            let (hub_status, hub_detail) = if let Some(doc) = &parsed {
                match doc.data.get(target.key) {
                    Some(Value::Object(map)) => {
                        let has_hub = map.contains_key(hub::NAME);
                        let leaked: Vec<&String> = map
                            .keys()
                            .filter(|k| k.as_str() != hub::NAME && k.as_str() != "node_repl")
                            .collect();
                        if !catalog::target_uses_hub(target, Some(&policies)) {
                            (
                                Level::Warn,
                                format!("direct opt-out ({} direct entries)", leaked.len()),
                            )
                        } else if !leaked.is_empty() {
                            let sample = leaked
                                .iter()
                                .take(5)
                                .map(|s| s.as_str())
                                .collect::<Vec<_>>()
                                .join(", ");
                            (
                                Level::Fail,
                                format!("{} leaked direct MCPs ({sample})", leaked.len()),
                            )
                        } else if has_hub || catalog_enabled == 0 {
                            (Level::Pass, "comandos hub only (0 leaked)".to_owned())
                        } else {
                            (
                                Level::Fail,
                                "missing comandos hub entry".to_owned(),
                            )
                        }
                    }
                    None if catalog_enabled == 0 => {
                        (Level::Pass, "no enabled servers (0 leaked)".to_owned())
                    }
                    None => (Level::Fail, format!("missing {} section", target.key)),
                    Some(_) => (Level::Fail, format!("invalid {} section", target.key)),
                }
            } else {
                (Level::Fail, "skipped due to config error".to_owned())
            };

            let sdir = skills_dir_for_target(home, target);
            let (skills_status, skills_detail) = match skills::count_in_dir(&sdir) {
                Ok(count) => {
                    let missing: Vec<&String> = required_safety
                        .iter()
                        .filter(|name| !skills::is_valid_skill(&sdir.join(name)))
                        .collect();
                    if count > SKILL_BUDGET_MAX {
                        (
                            Level::Warn,
                            format!(
                                "{count}/{SKILL_BUDGET_MAX} (over budget{})",
                                if missing.is_empty() {
                                    String::new()
                                } else {
                                    format!(
                                        "; missing safety skills: {}",
                                        missing
                                            .iter()
                                            .map(|s| s.as_str())
                                            .collect::<Vec<_>>()
                                            .join(", ")
                                    )
                                }
                            ),
                        )
                    } else if !missing.is_empty() {
                        (
                            Level::Warn,
                            format!(
                                "{count}/{SKILL_BUDGET_MAX} (missing safety skills: {})",
                                missing
                                    .iter()
                                    .map(|s| s.as_str())
                                    .collect::<Vec<_>>()
                                    .join(", ")
                            ),
                        )
                    } else {
                        (Level::Pass, format!("{count}/{SKILL_BUDGET_MAX}"))
                    }
                }
                Err(e) => (Level::Warn, format!("unreadable skills dir: {e}")),
            };

            let (guard_status, guard_detail) = if target.kind == "claude" && claude_hook_active {
                (Level::Pass, "hub+hook".to_owned())
            } else {
                (Level::Pass, "hub".to_owned())
            };

            checks.push(TargetCheck {
                provider: provider.to_owned(),
                path: target.path.clone(),
                config_status,
                config_detail,
                hub_status,
                hub_detail,
                skills_status,
                skills_detail,
                guard_status,
                guard_detail,
            });
        }
    }

    Ok(Report {
        checks,
        skipped,
        live_serve_processes: live_serve_process_count(),
    })
}

pub fn run(home: &Path, catalog_path: Option<&Path>, filter: Option<&str>) -> Result<i32> {
    let report = inspect(home, catalog_path, filter)?;
    for check in &report.checks {
        println!(
            "[{}] {} ({})",
            check.overall().as_str(),
            check.provider,
            check.path.display()
        );
        println!(
            "  config: {} ({})",
            check.config_status.as_str(),
            check.config_detail
        );
        println!("  hub:    {} ({})", check.hub_status.as_str(), check.hub_detail);
        println!(
            "  skills: {} ({})",
            check.skills_status.as_str(),
            check.skills_detail
        );
        println!(
            "  guard:  {} ({})",
            check.guard_status.as_str(),
            check.guard_detail
        );
    }
    if !report.skipped.is_empty() {
        println!("Skipped (not installed): {}", report.skipped.join(", "));
    }
    println!(
        "Live cc-extensions serve processes: {}",
        report.live_serve_processes
    );
    if report.failed() {
        println!("Doctor: FAIL");
        Ok(1)
    } else {
        println!("Doctor: PASS");
        Ok(0)
    }
}
