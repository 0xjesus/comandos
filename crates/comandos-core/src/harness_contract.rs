//! Mandatory `harnessContract` schema gate for `config/providers.json`.
//!
//! Pure domain rules: validates that every runnable agent harness declares
//! MCP hub config, skills budget (<= 80), send guard, context monitor with
//! required popup, handoff-and-exit action, and cheap-model browser policy.
//!
//! Design references (see `docs/REFERENCES.md` §3):
//! - Context-length accuracy degradation: Chroma, *Context Rot* (2025), and
//!   Liu et al., *Lost in the Middle* (TACL 2024, arXiv:2307.03172).
//! - Prompt-cache ephemeral TTL economics: Anthropic *Prompt Caching* docs.
use serde_json::Value;

pub const MAX_SKILLS_BUDGET: u64 = 80;
pub const DEFAULT_WARN_TOKENS: u64 = 220_000;
pub const DEFAULT_POPUP_TOKENS: u64 = 350_000;
pub const DEFAULT_SNOOZE_DELTA_TOKENS: u64 = 50_000;

/// Context monitor settings extracted from a harness's `harnessContract`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ContextMonitorContract {
    pub source: String,
    pub warn_tokens: u64,
    pub popup_tokens: u64,
    pub popup_required: bool,
}

impl Default for ContextMonitorContract {
    fn default() -> Self {
        Self {
            source: String::new(),
            warn_tokens: DEFAULT_WARN_TOKENS,
            popup_tokens: DEFAULT_POPUP_TOKENS,
            popup_required: true,
        }
    }
}

/// Returns whether a harness key in `config/providers.json` must carry `harnessContract`.
/// `"shell"` is a raw shell, `"acp"` is a meta-client delegating to underlying harnesses,
/// and `motorOnly: true` entries are model providers rather than standalone harnesses.
pub fn requires_harness_contract(name: &str, spec: &Value) -> bool {
    if matches!(name, "shell" | "acp") {
        return false;
    }
    if spec.get("motorOnly").and_then(Value::as_bool) == Some(true) {
        return false;
    }
    true
}

/// Extracts `contextMonitor` for a given harness from a parsed `providers.json` registry.
pub fn context_monitor_for(registry: &Value, harness: &str) -> Option<ContextMonitorContract> {
    let cm = registry
        .get("harnesses")?
        .get(harness)?
        .get("harnessContract")?
        .get("contextMonitor")?;
    let source = cm.get("source")?.as_str()?.trim().to_owned();
    if source.is_empty() {
        return None;
    }
    let warn_tokens = cm
        .get("warnTokens")
        .and_then(Value::as_u64)
        .unwrap_or(DEFAULT_WARN_TOKENS);
    let popup_tokens = cm
        .get("popupTokens")
        .and_then(Value::as_u64)
        .unwrap_or(DEFAULT_POPUP_TOKENS);
    let popup_required = cm
        .get("popupRequired")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    Some(ContextMonitorContract {
        source,
        warn_tokens,
        popup_tokens,
        popup_required,
    })
}

fn non_empty_str<'a>(obj: &'a Value, key: &str, ctx: &str) -> Result<&'a str, String> {
    obj.get(key)
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .ok_or_else(|| format!("{ctx}.{key} must be a non-empty string"))
}

/// Validates a single harness's `harnessContract` block.
pub fn validate_harness_contract(name: &str, spec: &Value) -> Result<(), String> {
    let ctx = format!("harnesses.{name}.harnessContract");
    let contract = spec
        .get("harnessContract")
        .filter(|v| v.is_object())
        .ok_or_else(|| format!("{ctx} is missing or not an object"))?;

    // 1. mcp
    let mcp = contract
        .get("mcp")
        .filter(|v| v.is_object())
        .ok_or_else(|| format!("{ctx}.mcp is missing"))?;
    let mode = non_empty_str(mcp, "mode", &format!("{ctx}.mcp"))?;
    if !matches!(mode, "hub" | "direct") {
        return Err(format!("{ctx}.mcp.mode must be 'hub' or 'direct', got '{mode}'"));
    }
    non_empty_str(mcp, "configPath", &format!("{ctx}.mcp"))?;
    let format = non_empty_str(mcp, "format", &format!("{ctx}.mcp"))?;
    if !matches!(format, "json" | "toml" | "jsonc") {
        return Err(format!("{ctx}.mcp.format must be json|toml|jsonc, got '{format}'"));
    }
    non_empty_str(mcp, "key", &format!("{ctx}.mcp"))?;

    // 2. skills
    let skills = contract
        .get("skills")
        .filter(|v| v.is_object())
        .ok_or_else(|| format!("{ctx}.skills is missing"))?;
    non_empty_str(skills, "path", &format!("{ctx}.skills"))?;
    let budget = skills
        .get("maxBudget")
        .and_then(Value::as_u64)
        .ok_or_else(|| format!("{ctx}.skills.maxBudget must be a positive integer"))?;
    if budget == 0 || budget > MAX_SKILLS_BUDGET {
        return Err(format!(
            "{ctx}.skills.maxBudget must be in 1..={MAX_SKILLS_BUDGET}, got {budget}"
        ));
    }

    // 3. sendGuard
    let guard = non_empty_str(contract, "sendGuard", &ctx)?;
    if !matches!(guard, "hub+hook" | "hub") {
        return Err(format!("{ctx}.sendGuard must be 'hub+hook' or 'hub', got '{guard}'"));
    }

    // 4. contextMonitor
    let cm = contract
        .get("contextMonitor")
        .filter(|v| v.is_object())
        .ok_or_else(|| format!("{ctx}.contextMonitor is missing"))?;
    non_empty_str(cm, "source", &format!("{ctx}.contextMonitor"))?;
    let warn = cm
        .get("warnTokens")
        .and_then(Value::as_u64)
        .filter(|&n| n > 0)
        .ok_or_else(|| format!("{ctx}.contextMonitor.warnTokens must be > 0"))?;
    let popup = cm
        .get("popupTokens")
        .and_then(Value::as_u64)
        .filter(|&n| n >= warn)
        .ok_or_else(|| format!("{ctx}.contextMonitor.popupTokens must be >= warnTokens"))?;
    let _ = popup;
    if cm.get("popupRequired").and_then(Value::as_bool) != Some(true) {
        return Err(format!("{ctx}.contextMonitor.popupRequired must be true"));
    }

    // 5. handoffAction
    let handoff = contract
        .get("handoffAction")
        .filter(|v| v.is_object())
        .ok_or_else(|| format!("{ctx}.handoffAction is missing"))?;
    let strategy = non_empty_str(handoff, "strategy", &format!("{ctx}.handoffAction"))?;
    if strategy != "capture_handoff_and_exit" {
        return Err(format!(
            "{ctx}.handoffAction.strategy must be 'capture_handoff_and_exit', got '{strategy}'"
        ));
    }
    if handoff.get("verifyProcessExit").and_then(Value::as_bool) != Some(true) {
        return Err(format!("{ctx}.handoffAction.verifyProcessExit must be true"));
    }
    if handoff.get("reopenFresh").and_then(Value::as_bool) != Some(true) {
        return Err(format!("{ctx}.handoffAction.reopenFresh must be true"));
    }

    // 6. browserPolicy
    let bp = contract
        .get("browserPolicy")
        .filter(|v| v.is_object())
        .ok_or_else(|| format!("{ctx}.browserPolicy is missing"))?;
    non_empty_str(bp, "publicJsEngine", &format!("{ctx}.browserPolicy"))?;
    non_empty_str(bp, "authenticatedEngine", &format!("{ctx}.browserPolicy"))?;
    let cheap = bp
        .get("cheapModels")
        .and_then(Value::as_array)
        .ok_or_else(|| format!("{ctx}.browserPolicy.cheapModels must be a non-empty array"))?;
    if cheap.is_empty()
        || cheap
            .iter()
            .any(|v| v.as_str().map(str::trim).is_none_or(str::is_empty))
    {
        return Err(format!(
            "{ctx}.browserPolicy.cheapModels must contain non-empty model strings"
        ));
    }
    let default_cheap = non_empty_str(bp, "defaultCheapModel", &format!("{ctx}.browserPolicy"))?;
    if !cheap.iter().any(|v| v.as_str() == Some(default_cheap)) {
        return Err(format!(
            "{ctx}.browserPolicy.defaultCheapModel '{default_cheap}' must appear in cheapModels"
        ));
    }
    if bp.get("askBeforeWebNav").and_then(Value::as_bool) != Some(true) {
        return Err(format!("{ctx}.browserPolicy.askBeforeWebNav must be true"));
    }
    let comp = bp
        .get("screenshotCompression")
        .filter(|v| v.is_object())
        .ok_or_else(|| format!("{ctx}.browserPolicy.screenshotCompression is missing"))?;
    non_empty_str(comp, "format", &format!("{ctx}.browserPolicy.screenshotCompression"))?;
    let quality = comp
        .get("quality")
        .and_then(Value::as_u64)
        .ok_or_else(|| format!("{ctx}.browserPolicy.screenshotCompression.quality missing"))?;
    if !(1..=100).contains(&quality) {
        return Err(format!(
            "{ctx}.browserPolicy.screenshotCompression.quality must be in 1..=100"
        ));
    }
    let max_width = comp
        .get("maxWidth")
        .and_then(Value::as_u64)
        .ok_or_else(|| format!("{ctx}.browserPolicy.screenshotCompression.maxWidth missing"))?;
    if max_width == 0 {
        return Err(format!(
            "{ctx}.browserPolicy.screenshotCompression.maxWidth must be > 0"
        ));
    }
    Ok(())
}

/// Validates every required harness in a parsed `config/providers.json`.
pub fn validate_providers_contracts(registry: &Value) -> Result<Vec<String>, Vec<String>> {
    let Some(harnesses) = registry.get("harnesses").and_then(Value::as_object) else {
        return Err(vec!["providers.json missing 'harnesses' object".into()]);
    };
    let mut validated = Vec::new();
    let mut errors = Vec::new();
    for (name, spec) in harnesses {
        if !requires_harness_contract(name, spec) {
            continue;
        }
        match validate_harness_contract(name, spec) {
            Ok(()) => validated.push(name.clone()),
            Err(err) => errors.push(err),
        }
    }
    if errors.is_empty() {
        Ok(validated)
    } else {
        Err(errors)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    const PROVIDERS_JSON: &str = include_str!("../../../config/providers.json");

    #[test]
    fn providers_json_satisfies_harness_contract() {
        let registry: Value =
            serde_json::from_str(PROVIDERS_JSON).expect("config/providers.json must be valid JSON");
        let validated = validate_providers_contracts(&registry)
            .unwrap_or_else(|errs| panic!("harnessContract schema gate failed:\n{}", errs.join("\n")));
        for required in ["claude", "agy", "codex", "grok", "opencode", "omp", "muse", "gemini"] {
            assert!(
                validated.iter().any(|h| h == required),
                "expected harness '{required}' to be validated; got {validated:?}"
            );
            let cm = context_monitor_for(&registry, required)
                .unwrap_or_else(|| panic!("missing contextMonitor for {required}"));
            assert!(cm.popup_required);
            assert_eq!(cm.warn_tokens, 220_000);
            assert_eq!(cm.popup_tokens, 350_000);
        }
        assert_eq!(
            registry["harnesses"]["claude"]["harnessContract"]["sendGuard"],
            json!("hub+hook")
        );
    }

    #[test]
    fn schema_gate_rejects_incomplete_or_unsafe_contracts() {
        let base: Value = serde_json::from_str(PROVIDERS_JSON).unwrap();

        // Missing harnessContract
        let mut missing = base.clone();
        missing["harnesses"]["codex"].as_object_mut().unwrap().remove("harnessContract");
        assert!(validate_providers_contracts(&missing).is_err());

        // popupRequired = false
        let mut no_popup = base.clone();
        no_popup["harnesses"]["claude"]["harnessContract"]["contextMonitor"]["popupRequired"] =
            json!(false);
        assert!(validate_providers_contracts(&no_popup).is_err());

        // skills.maxBudget > 80
        let mut too_many_skills = base.clone();
        too_many_skills["harnesses"]["agy"]["harnessContract"]["skills"]["maxBudget"] = json!(81);
        assert!(validate_providers_contracts(&too_many_skills).is_err());

        // missing handoffAction
        let mut no_handoff = base.clone();
        no_handoff["harnesses"]["grok"]["harnessContract"]
            .as_object_mut()
            .unwrap()
            .remove("handoffAction");
        assert!(validate_providers_contracts(&no_handoff).is_err());

        // missing mcp.mode
        let mut no_mcp_mode = base.clone();
        no_mcp_mode["harnesses"]["opencode"]["harnessContract"]["mcp"]
            .as_object_mut()
            .unwrap()
            .remove("mode");
        assert!(validate_providers_contracts(&no_mcp_mode).is_err());

        // empty browserPolicy.cheapModels
        let mut empty_cheap = base.clone();
        empty_cheap["harnesses"]["muse"]["harnessContract"]["browserPolicy"]["cheapModels"] =
            json!([]);
        assert!(validate_providers_contracts(&empty_cheap).is_err());
    }
}
