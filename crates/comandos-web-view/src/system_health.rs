//! Vista pura (maud) de la pestaña «Ajustes › Salud · Auditores».
//! Sin estado ni dependencias WASM; todo dato se escapa vía `maud`.

use maud::{Markup, html};
use serde_json::Value;

fn str_at<'a>(v: &'a Value, path: &[&str]) -> &'a str {
    let mut cur = v;
    for key in path {
        match cur.get(*key) {
            Some(next) => cur = next,
            None => return "",
        }
    }
    cur.as_str().unwrap_or("")
}

fn u64_at(v: &Value, path: &[&str]) -> u64 {
    let mut cur = v;
    for key in path {
        match cur.get(*key) {
            Some(next) => cur = next,
            None => return 0,
        }
    }
    cur.as_u64()
        .or_else(|| cur.as_f64().map(|n| n.max(0.0) as u64))
        .unwrap_or(0)
}

fn f64_at(v: &Value, path: &[&str]) -> f64 {
    let mut cur = v;
    for key in path {
        match cur.get(*key) {
            Some(next) => cur = next,
            None => return 0.0,
        }
    }
    cur.as_f64().unwrap_or(0.0)
}

fn fmt_k(n: u64) -> String {
    if n >= 1_000_000 {
        format!("{:.2}M", n as f64 / 1_000_000.0)
    } else if n >= 1_000 {
        format!("{:.1}k", n as f64 / 1_000.0)
    } else {
        n.to_string()
    }
}

fn fmt_bytes(b: u64) -> String {
    if b >= 1_048_576 {
        format!("{:.1} MB", b as f64 / 1_048_576.0)
    } else if b >= 1024 {
        format!("{:.1} KB", b as f64 / 1024.0)
    } else {
        format!("{b} B")
    }
}

fn short_ts(ts: &str) -> String {
    let mut out = String::new();
    for ch in ts.chars().take(16) {
        out.push(if ch == 'T' { ' ' } else { ch });
    }
    if out.is_empty() { "—".into() } else { out }
}

pub fn render(data: &Value, running: bool, en: bool) -> String {
    let doctor = data.get("doctor").unwrap_or(&Value::Null);
    let guards = data.get("guards").unwrap_or(&Value::Null);
    let hub = data.get("hubApproval").unwrap_or(&Value::Null);
    let auditors = data.get("auditors").unwrap_or(&Value::Null);

    let claude_med = u64_at(doctor, &["startup", "summary", "claude_24h_median"]);
    let claude_n = u64_at(doctor, &["startup", "summary", "claude_24h_n"]);
    let agy_med = u64_at(doctor, &["startup", "summary", "agy_24h_median"]);
    let agy_n = u64_at(doctor, &["startup", "summary", "agy_24h_n"]);
    let skills_cnt = u64_at(doctor, &["skills", "summary", "count"]);
    let skills_tok = u64_at(doctor, &["skills", "summary", "est_tokens"]);
    let sqlite_mb = f64_at(doctor, &["runtime", "summary", "sqlite_mb"]);
    let issues = doctor
        .get("issues")
        .and_then(Value::as_array)
        .cloned()
        .unwrap_or_default();
    let top_procs = doctor
        .get("runtime")
        .and_then(|r| r.get("summary"))
        .and_then(|s| s.get("top_procs"))
        .and_then(Value::as_array)
        .cloned()
        .unwrap_or_default();
    let mcp_issues = doctor
        .get("mcps")
        .and_then(|m| m.get("issues"))
        .and_then(Value::as_array)
        .map(Vec::len)
        .unwrap_or(0);
    let perf = doctor.get("performance").unwrap_or(&Value::Null);
    let perf_ok = perf.get("ok").and_then(Value::as_bool).unwrap_or(true);
    let perf_issues = perf
        .get("issues")
        .and_then(Value::as_array)
        .cloned()
        .unwrap_or_default();
    let perf_web_n = u64_at(perf, &["summary", "webkit_web_count"]);
    let perf_net_n = u64_at(perf, &["summary", "webkit_net_count"]);
    let perf_pss_mb = f64_at(perf, &["summary", "webkit_total_pss_mb"]);
    let perf_max_rss = f64_at(perf, &["summary", "webkit_max_rss_mb"]);
    let perf_web_cpu = f64_at(perf, &["summary", "webkit_cpu"]);
    let perf_app_cpu = f64_at(perf, &["summary", "cc_app_cpu"]);
    let perf_dash_cpu = f64_at(perf, &["summary", "dash_cpu"]);
    let perf_cache_mb = f64_at(perf, &["summary", "cache_total_mb"]);
    let perf_lag_mb = f64_at(perf, &["summary", "lag_log_mb"]);

    let warn_tok = u64_at(guards, &["warnTokens"]);
    let popup_tok = u64_at(guards, &["popupTokens"]);
    let crit_tok = u64_at(guards, &["criticalTokens"]);
    let cold_tok = u64_at(guards, &["coldCacheMinTokens"]);
    let cold_min = u64_at(guards, &["coldCacheIdleSecs"]) / 60;
    let sleep_on = guards
        .get("sleepGuardEnabled")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let spill_on = guards
        .get("spill")
        .and_then(|s| s.get("enabled"))
        .and_then(Value::as_bool)
        .unwrap_or(true);
    let spill_thr = u64_at(guards, &["spill", "thresholdBytes"]);
    let spill_cnt = u64_at(guards, &["spill", "fileCount"]);
    let spill_bytes = u64_at(guards, &["spill", "totalBytes"]);
    let handoffs = guards
        .get("handoffs")
        .and_then(Value::as_array)
        .cloned()
        .unwrap_or_default();

    let rules = hub
        .get("protectedRules")
        .and_then(Value::as_array)
        .cloned()
        .unwrap_or_default();
    let live_pending = hub
        .get("live")
        .and_then(|l| l.get("pending"))
        .and_then(Value::as_array)
        .cloned()
        .unwrap_or_default();
    let live_history = hub
        .get("live")
        .and_then(|l| l.get("history"))
        .and_then(Value::as_array)
        .cloned()
        .unwrap_or_default();

    let timers = auditors
        .get("timers")
        .and_then(Value::as_array)
        .cloned()
        .unwrap_or_default();
    let runs_7d = u64_at(auditors, &["last7d", "runs"]);
    let pct_7d = f64_at(auditors, &["last7d", "ok_pct"]);
    let tok_7d = u64_at(auditors, &["last7d", "tokens_total"]);
    let runs_30d = u64_at(auditors, &["last30d", "runs"]);
    let pct_30d = f64_at(auditors, &["last30d", "ok_pct"]);
    let tok_30d = u64_at(auditors, &["last30d", "tokens_total"]);
    let history = auditors
        .get("history")
        .and_then(Value::as_array)
        .cloned()
        .unwrap_or_default();

    let doctor_ok = issues.is_empty();
    let doctor_badge_cls = if doctor_ok { "sh-badge ok" } else { "sh-badge warn" };
    let doctor_badge_txt = if doctor_ok {
        if en { "Clean (0 issues)" } else { "Limpio (0 hallazgos)" }.to_owned()
    } else if en {
        format!("{} open", issues.len())
    } else {
        format!("{} abiertos", issues.len())
    };

    let markup: Markup = html! {
        div class="sh-grid" {
            // Card 1: Eficiencia Turno 1 & Recursos
            section class="sh-card" {
                header class="sh-card-h" {
                    div {
                        h4 { (if en { "Turn-1 Efficiency & Resources" } else { "Eficiencia Turno 1 & Recursos" }) }
                        p class="sh-sub" { (if en { "Startup medians, skills/MCP hygiene, SQLite & RAM" } else { "Mediana de arranque 24h, skills/MCPs, SQLite y RAM" }) }
                    }
                    div class="sh-card-acts" {
                        span class=(doctor_badge_cls) { (doctor_badge_txt) }
                        button type="button" class="test sh-btn" id="sh-run-doctor" disabled[running] {
                            (if running {
                                if en { "Running…" } else { "Ejecutando…" }
                            } else if en {
                                "Run doctor now (0 tok)"
                            } else {
                                "Correr doctor ahora (0 tok)"
                            })
                        }
                    }
                }
                div class="sh-kpis" {
                    div class="sh-kpi" {
                        span class="sh-kl" { (format!("Claude 24h (n={claude_n})")) }
                        b class="sh-kv" { (if claude_med > 0 { format!("{} tok", fmt_k(claude_med)) } else { "—".into() }) }
                    }
                    div class="sh-kpi" {
                        span class="sh-kl" { (format!("AGY 24h (n={agy_n})")) }
                        b class="sh-kv" { (if agy_med > 0 { format!("{} tok", fmt_k(agy_med)) } else { "—".into() }) }
                    }
                    div class="sh-kpi" {
                        span class="sh-kl" { "Skills" }
                        b class="sh-kv" { (format!("{skills_cnt} · ~{} tok", fmt_k(skills_tok))) }
                    }
                    div class="sh-kpi" {
                        span class="sh-kl" { "SQLite · MCPs" }
                        b class="sh-kv" { (format!("{sqlite_mb:.0} MB · {mcp_issues} alert")) }
                    }
                }
                @if !top_procs.is_empty() {
                    div class="sh-sec-t" { (if en { "Top RAM processes" } else { "RAM top procesos" }) }
                    div class="sh-chips" {
                        @for p in top_procs.iter().take(4) {
                            span class="sh-chip" {
                                (str_at(p, &["comm"])) " · " (format!("{:.0} MB", f64_at(p, &["mb"])))
                            }
                        }
                    }
                }
                @if !issues.is_empty() {
                    div class="sh-sec-t" { (if en { "Open findings" } else { "Hallazgos abiertos" }) }
                    ul class="sh-issues" {
                        @for it in issues.iter().take(8) {
                            li { (it.as_str().unwrap_or("")) }
                        }
                    }
                }
            }

            // Card 1B: Auditor de Rendimiento (WebKit, CPU & Caché)
            section class="sh-card" {
                header class="sh-card-h" {
                    div {
                        h4 { (if en { "Performance · WebKit & Runtime" } else { "Rendimiento · WebKit & Runtime" }) }
                        p class="sh-sub" { (if en { "Live WebKit processes, real PSS/RSS, idle CPU & disk cache" } else { "Procesos WebKit vivos, RAM real (PSS/RSS), CPU y caché en disco" }) }
                    }
                    span class=(if perf_ok { "sh-badge ok" } else { "sh-badge warn" }) {
                        (if perf_ok {
                            if en { "Optimal" } else { "Óptimo" }.to_owned()
                        } else if en {
                            format!("{} alerts", perf_issues.len())
                        } else {
                            format!("{} alertas", perf_issues.len())
                        })
                    }
                }
                div class="sh-kpis" {
                    div class="sh-kpi" {
                        span class="sh-kl" { (if en { "WebKit procs" } else { "Procesos WebKit" }) }
                        b class="sh-kv" { (format!("{perf_web_n} web · {perf_net_n} net")) }
                    }
                    div class="sh-kpi" {
                        span class="sh-kl" { "WebKit RAM (PSS · max)" }
                        b class="sh-kv" { (format!("{perf_pss_mb:.0} MB · {perf_max_rss:.0} MB")) }
                    }
                    div class="sh-kpi" {
                        span class="sh-kl" { (if en { "Live CPU (web / app / dash)" } else { "CPU vivo (web / app / dash)" }) }
                        b class="sh-kv" { (format!("{perf_web_cpu:.1}% / {perf_app_cpu:.1}% / {perf_dash_cpu:.1}%")) }
                    }
                    div class="sh-kpi" {
                        span class="sh-kl" { (if en { "WebKit disk cache" } else { "Caché WebKit disco" }) }
                        b class="sh-kv" { (format!("{perf_cache_mb:.0} MB · lag {perf_lag_mb:.1} MB")) }
                    }
                }
                @if !perf_issues.is_empty() {
                    div class="sh-sec-t" { (if en { "Performance alerts" } else { "Alertas de rendimiento" }) }
                    ul class="sh-issues" {
                        @for it in perf_issues.iter().take(6) {
                            li { (it.as_str().unwrap_or("")) }
                        }
                    }
                }
            }

            // Card 2: Guards & Handoff v2 + Spill MCP
            section class="sh-card" {
                header class="sh-card-h" {
                    div {
                        h4 { "Guards & Handoff v2" }
                        p class="sh-sub" { (if en { "Context thresholds, sleep guard, MCP spill & recent handoffs" } else { "Umbrales de contexto, detector sleep, spill MCP y handoffs recientes" }) }
                    }
                    span class=(if sleep_on { "sh-badge warn" } else { "sh-badge ok" }) {
                        (if sleep_on { "sleep ON" } else { "sleep OFF" })
                    }
                }
                div class="sh-kpis" {
                    div class="sh-kpi" {
                        span class="sh-kl" { (if en { "Warn / Popup / Crit" } else { "Aviso / Popup / Crít" }) }
                        b class="sh-kv" { (format!("{} / {} / {}", fmt_k(warn_tok), fmt_k(popup_tok), fmt_k(crit_tok))) }
                    }
                    div class="sh-kpi" {
                        span class="sh-kl" { "Cold-cache" }
                        b class="sh-kv" { (format!("{} · {}m", fmt_k(cold_tok), cold_min)) }
                    }
                    div class="sh-kpi" {
                        span class="sh-kl" { "Spill MCP" }
                        b class="sh-kv" {
                            (if spill_on {
                                format!(">{} · {} ({})", fmt_bytes(spill_thr), spill_cnt, fmt_bytes(spill_bytes))
                            } else {
                                "OFF".into()
                            })
                        }
                    }
                }
                div class="sh-sec-t" { (if en { "Latest Handoffs v2" } else { "Últimos Handoffs v2" }) }
                @if handoffs.is_empty() {
                    div class="sh-empty" { (if en { "No saved handoffs yet." } else { "Sin handoffs guardados todavía." }) }
                } @else {
                    table class="sh-tbl" {
                        thead {
                            tr {
                                th { (if en { "File" } else { "Archivo" }) }
                                th class="r" { (if en { "Size" } else { "Peso" }) }
                            }
                        }
                        tbody {
                            @for h in handoffs.iter().take(6) {
                                tr {
                                    td class="mono" { (str_at(h, &["name"])) }
                                    td class="r mono" { (fmt_bytes(u64_at(h, &["bytes"]))) }
                                }
                            }
                        }
                    }
                }
            }

            // Card 3: Guarda 1-Clic MCP
            section class="sh-card" {
                header class="sh-card-h" {
                    div {
                        h4 { (if en { "1-Click MCP Guard" } else { "Guarda 1-Clic MCP" }) }
                        p class="sh-sub" { (if en { "Protected servers & recent approval/rejection decisions" } else { "Servidores protegidos e historial de aprobaciones/rechazos" }) }
                    }
                    span class="sh-badge ok" {
                        (format!("{} {}", rules.len(), if en { "rules" } else { "reglas" }))
                    }
                }
                table class="sh-tbl" {
                    thead {
                        tr {
                            th { (if en { "Scope" } else { "Ámbito" }) }
                            th { (if en { "Protected tools" } else { "Acciones protegidas" }) }
                        }
                    }
                    tbody {
                        @for r in rules.iter().take(8) {
                            tr {
                                td { (str_at(r, &["scope"])) }
                                td class="mono" { (str_at(r, &["patterns"])) }
                            }
                        }
                    }
                }
                div class="sh-sec-t" { (if en { "Recent 1-Click Decisions" } else { "Decisiones 1-Clic recientes" }) }
                @if live_pending.is_empty() && live_history.is_empty() {
                    div class="sh-empty" { (if en { "No pending or recent 1-click requests in this daemon session." } else { "Sin solicitudes 1-clic pendientes ni recientes en esta sesión del daemon." }) }
                } @else {
                    ul class="sh-events" {
                        @for item in live_pending.iter().chain(live_history.iter()).take(8) {
                            @let st = str_at(item, &["status"]);
                            @let bcls = if st == "approved" { "sh-badge ok" } else if st == "denied" { "sh-badge err" } else { "sh-badge warn" };
                            li {
                                span class="mono" { (str_at(item, &["server"])) "/" (str_at(item, &["tool"])) }
                                span class=(bcls) { (st) }
                            }
                        }
                    }
                }
            }

            // Card 4: Auditores Dual-IA & Timers
            section class="sh-card" {
                header class="sh-card-h" {
                    div {
                        h4 { (if en { "Dual-AI Auditors & Timers" } else { "Auditores Dual-IA & Timers" }) }
                        p class="sh-sub" { (if en { "Scheduled timers, 7d/30d health rate, token spend & verdicts" } else { "Timers activos, salud 7d/30d, tokens gastados y veredictos" }) }
                    }
                }
                div class="sh-kpis" {
                    div class="sh-kpi" {
                        span class="sh-kl" { (if en { "7d runs · health" } else { "7d corridas · salud" }) }
                        b class="sh-kv" { (format!("{runs_7d} · {pct_7d:.0}%")) }
                    }
                    div class="sh-kpi" {
                        span class="sh-kl" { (if en { "7d tokens" } else { "Tokens 7d" }) }
                        b class="sh-kv" { (fmt_k(tok_7d)) }
                    }
                    div class="sh-kpi" {
                        span class="sh-kl" { (if en { "30d runs · health" } else { "30d corridas · salud" }) }
                        b class="sh-kv" { (format!("{runs_30d} · {pct_30d:.0}%")) }
                    }
                    div class="sh-kpi" {
                        span class="sh-kl" { (if en { "30d tokens" } else { "Tokens 30d" }) }
                        b class="sh-kv" { (fmt_k(tok_30d)) }
                    }
                }
                @if !timers.is_empty() {
                    div class="sh-sec-t" { "Timers systemd" }
                    table class="sh-tbl" {
                        thead {
                            tr {
                                th { "Unit" }
                                th { (if en { "State" } else { "Estado" }) }
                                th { (if en { "Next run" } else { "Próxima corrida" }) }
                            }
                        }
                        tbody {
                            @for t in timers.iter() {
                                @let act = str_at(t, &["active"]);
                                tr {
                                    td class="mono" { (str_at(t, &["unit"])) }
                                    td { span class=(if act == "active" { "sh-badge ok" } else { "sh-badge err" }) { (act) } }
                                    td class="mono" { (str_at(t, &["next"])) }
                                }
                            }
                        }
                    }
                }
                div class="sh-sec-t" { (if en { "Audit History" } else { "Historial de revisiones" }) }
                @if history.is_empty() {
                    div class="sh-empty" { (if en { "No recorded checks yet." } else { "Aún no hay corridas registradas." }) }
                } @else {
                    table class="sh-tbl" {
                        thead {
                            tr {
                                th { (if en { "Date" } else { "Fecha" }) }
                                th { (if en { "Type / Models" } else { "Tipo / Modelos" }) }
                                th class="r" { "Tokens" }
                                th class="r" { (if en { "Verdict" } else { "Veredicto" }) }
                            }
                        }
                        tbody {
                            @for row in history.iter().take(12) {
                                @let ok = row.get("ok").and_then(Value::as_bool).unwrap_or(false);
                                @let verdict = str_at(row, &["verdict"]);
                                @let vlabel = if !verdict.is_empty() { verdict } else if ok { "VERDE" } else { "ROJO" };
                                @let vcls = if ok || vlabel == "VERDE" { "sh-badge ok" } else { "sh-badge err" };
                                @let toks = u64_at(row, &["tokens_in"]).saturating_add(u64_at(row, &["tokens_out"]));
                                @let summary = str_at(row, &["summary"]);
                                tr title=(summary) {
                                    td class="mono" { (short_ts(str_at(row, &["ts"]))) }
                                    td {
                                        span class="mono" { (str_at(row, &["kind"])) }
                                        @let models = str_at(row, &["models"]);
                                        @if !models.is_empty() {
                                            " · " span class="sh-dim" { (models) }
                                        }
                                        @if !summary.is_empty() {
                                            div class="sh-dim" { (summary) }
                                        }
                                    }
                                    td class="r mono" { (fmt_k(toks)) }
                                    td class="r" { span class=(vcls) { (vlabel) } }
                                }
                            }
                        }
                    }
                }
            }

            @let sa = data.get("skillsAudit").unwrap_or(&Value::Null);
            @let sa_totals = sa.get("totals").unwrap_or(&Value::Null);
            @let sa_verdict = str_at(sa, &["verdict"]);
            @let sa_vcls = match sa_verdict {
                "VERDE" => "sh-badge ok",
                "AMARILLO" => "sh-badge warn",
                "ROJO" => "sh-badge err",
                _ => "sh-badge",
            };
            @let sa_collisions = sa.get("topCollisions").and_then(Value::as_array).map(Vec::as_slice).unwrap_or(&[]);
            @let sa_demotions = sa.get("demotionCandidates").and_then(Value::as_array).map(Vec::as_slice).unwrap_or(&[]);
            @let sa_pending = sa.get("pendingCandidates").and_then(Value::as_array).map(Vec::as_slice).unwrap_or(&[]);
            @let sa_sync = sa.get("syncIssues").and_then(Value::as_array).map(Vec::as_slice).unwrap_or(&[]);
            @let sa_spec = sa.get("specIssues").and_then(Value::as_array).map(Vec::as_slice).unwrap_or(&[]);
            section class="sh-card" {
                header class="sh-card-h" {
                    div {
                        h4 { (if en { "Skills Fleet Auditor" } else { "Auditor de Skills" }) }
                        p class="sh-sub" {
                            (if en {
                                "Header budget, TF-IDF trigger collisions, agy/claude/codex sync, 60d usage & candidates"
                            } else {
                                "Presupuesto de header, colisiones TF-IDF, sincronía agy/claude/codex, uso 60d y candidatas"
                            })
                        }
                    }
                    span class=(sa_vcls) { (if sa_verdict.is_empty() { "N/A" } else { sa_verdict }) }
                }
                @if sa.is_null() {
                    div class="sh-empty" {
                        (if en { "No skills audit snapshot yet. Click Run doctor or run `comandos skills-audit --write`." } else { "Sin snapshot de auditoría aún. Usa Ejecutar doctor o `comandos skills-audit --write`." })
                    }
                } @else {
                    div class="sh-kpis" {
                        div class="sh-kpi" {
                            span class="sh-kl" { (if en { "Canonical" } else { "Canónicas" }) }
                            b class="sh-kv" { (u64_at(sa_totals, &["canonical"])) }
                        }
                        div class="sh-kpi" {
                            span class="sh-kl" { "Header / 16k" }
                            b class="sh-kv" { (format!("{}/{} ({:.0}%)", u64_at(sa_totals, &["maxProviderHeaderChars"]), u64_at(sa_totals, &["budgetChars"]), f64_at(sa_totals, &["budgetPct"]))) }
                        }
                        div class="sh-kpi" {
                            span class="sh-kl" { (if en { "Collisions" } else { "Colisiones" }) }
                            b class="sh-kv" { (format!("{} hi / {}", u64_at(sa_totals, &["highCollisions"]), u64_at(sa_totals, &["collisions"]))) }
                        }
                        div class="sh-kpi" {
                            span class="sh-kl" { (if en { "Broken / Sync" } else { "Rotos / Sync" }) }
                            b class="sh-kv" { (format!("{} / {}", u64_at(sa_totals, &["brokenSymlinks"]), u64_at(sa_totals, &["syncWarns"]))) }
                        }
                        div class="sh-kpi" {
                            span class="sh-kl" { (if en { "Demote" } else { "A manual" }) }
                            b class="sh-kv" { (u64_at(sa_totals, &["demotionCandidates"])) }
                        }
                        div class="sh-kpi" {
                            span class="sh-kl" { (if en { "Queued" } else { "Propuestas" }) }
                            b class="sh-kv" { (u64_at(sa_totals, &["pendingCandidates"])) }
                        }
                    }
                    @if !sa_pending.is_empty() {
                        div class="sh-sec-t" { (if en { "Pending skill candidates" } else { "Propuestas de nuevas skills" }) }
                        ul class="sh-events" {
                            @for c in sa_pending.iter().take(6) {
                                @let cid = str_at(c, &["id"]);
                                li {
                                    span class="mono" { (cid) }
                                    " · " (str_at(c, &["summary"]))
                                    " "
                                    button type="button" class="test sh-btn" data-skill-forge=(cid) { (if en { "Forge" } else { "Forjar" }) }
                                    " "
                                    button type="button" class="sh-btn" data-skill-dismiss=(cid) { (if en { "Dismiss" } else { "Descartar" }) }
                                }
                            }
                        }
                    }
                    @let radar = sa.get("radar").unwrap_or(&Value::Null);
                    @if !radar.is_null() {
                        @let rstatus = str_at(radar, &["status"]);
                        div class="sh-sec-t" {
                            (if en { "Upstream Best-Practices Radar: " } else { "Radar de Best Practices: " })
                            span class="mono" { (rstatus) }
                            @let rchecked = short_ts(str_at(radar, &["checkedAt"]));
                            @if !rchecked.is_empty() {
                                " · " (rchecked)
                            }
                        }
                        @let rprop = str_at(radar, &["proposal"]);
                        @if !rprop.is_empty() {
                            div class="sh-dim" { (rprop) }
                        }
                    }
                    @if !sa_collisions.is_empty() {
                        div class="sh-sec-t" { (if en { "Top trigger collisions (TF-IDF)" } else { "Colisiones de trigger (TF-IDF)" }) }
                        ul class="sh-issues" {
                            @for col in sa_collisions.iter().take(6) {
                                li {
                                    span class="mono" { (format!("{} ↔ {}", str_at(col, &["a"]), str_at(col, &["b"]))) }
                                    " " span class="sh-dim" { (format!("({:.2})", f64_at(col, &["score"]))) }
                                }
                            }
                        }
                    }
                    @if !sa_sync.is_empty() || !sa_spec.is_empty() {
                        div class="sh-sec-t" { (if en { "Spec & sync findings" } else { "Hallazgos de spec y sincronía" }) }
                        ul class="sh-issues" {
                            @for iss in sa_sync.iter().take(5) {
                                li { span class="mono" { (format!("[{}] {}", str_at(iss, &["provider"]), str_at(iss, &["skill"]))) } " · " (str_at(iss, &["detail"])) }
                            }
                            @for iss in sa_spec.iter().take(5) {
                                li { span class="mono" { (str_at(iss, &["skill"])) } " · " (str_at(iss, &["detail"])) }
                            }
                        }
                    }
                    @if !sa_demotions.is_empty() {
                        div class="sh-sec-t" { (if en { "Candidates for manual / project-local" } else { "Candidatas a manual / por proyecto" }) }
                        div class="sh-chips" {
                            @for d in sa_demotions.iter().take(10) {
                                span class="sh-chip" { (format!("{} ({}c)", str_at(d, &["skill"]), u64_at(d, &["headerChars"]))) }
                            }
                        }
                    }
                }
            }
        }
    };
    markup.into_string()
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn renders_four_cards_and_escapes_html() {
        let data = json!({
            "doctor": {
                "issues": ["<script>alert(1)</script>"],
                "startup": { "summary": { "claude_24h_median": 55281, "claude_24h_n": 7, "agy_24h_median": 17845, "agy_24h_n": 41 } },
                "skills": { "summary": { "count": 77, "est_tokens": 2944 } },
                "runtime": { "summary": { "sqlite_mb": 2598.6, "top_procs": [{ "comm": "tmux", "mb": 3989.3 }] } },
                "mcps": { "issues": [] },
                "performance": {
                    "ok": false,
                    "issues": ["WebKit en cc-app quema 18.0% CPU en reposo (umbral 15%)"],
                    "summary": {
                        "webkit_web_count": 1,
                        "webkit_net_count": 1,
                        "webkit_total_pss_mb": 240.0,
                        "webkit_max_rss_mb": 210.0,
                        "webkit_cpu": 18.0,
                        "cc_app_cpu": 4.2,
                        "dash_cpu": 3.1,
                        "cache_total_mb": 12.5,
                        "lag_log_mb": 0.4
                    }
                }
            },
            "guards": {
                "warnTokens": 220000, "popupTokens": 350000, "criticalTokens": 420000,
                "coldCacheMinTokens": 150000, "coldCacheIdleSecs": 300,
                "sleepGuardEnabled": false,
                "spill": { "enabled": true, "thresholdBytes": 8192, "fileCount": 3, "totalBytes": 45000 },
                "handoffs": [{ "name": "test.md", "bytes": 3200 }]
            },
            "hubApproval": {
                "protectedRules": [{ "scope": "Correo", "patterns": "send_*" }],
                "live": { "pending": [], "history": [] }
            },
            "auditors": {
                "timers": [{ "unit": "cc-token-doctor.timer", "active": "active", "next": "tomorrow" }],
                "last7d": { "runs": 3, "ok_pct": 66.7, "tokens_total": 121990 },
                "last30d": { "runs": 3, "ok_pct": 66.7, "tokens_total": 121990 },
                "history": [{ "ts": "2026-12-22T02:33:22+00:00", "kind": "committee_dual_ai", "ok": true, "verdict": "VERDE", "tokens_in": 120000, "tokens_out": 1500, "models": "Dual-AI" }]
            },
            "skillsAudit": {
                "ok": false,
                "verdict": "AMARILLO",
                "totals": {
                    "canonical": 93, "maxProviderHeaderChars": 14200, "budgetChars": 16000, "budgetPct": 89.0,
                    "brokenSymlinks": 0, "syncWarns": 1, "collisions": 3, "highCollisions": 1,
                    "demotionCandidates": 8, "pendingCandidates": 1
                },
                "topCollisions": [{ "a": "skill-a", "b": "skill-b", "score": 0.62, "severity": "high" }],
                "pendingCandidates": [{ "id": "sc-20261224-abc123", "summary": "<img src=x onerror=alert(1)>" }],
                "demotionCandidates": [{ "skill": "legacy-one", "headerChars": 210 }]
            }
        });
        let html = render(&data, false, false);
        assert!(html.contains("Eficiencia Turno 1"));
        assert!(html.contains("Rendimiento · WebKit &amp; Runtime"));
        assert!(html.contains("1 web · 1 net"));
        assert!(html.contains("Guards &amp; Handoff v2"));
        assert!(html.contains("Guarda 1-Clic MCP"));
        assert!(html.contains("Auditores Dual-IA"));
        assert!(html.contains("Auditor de Skills"));
        assert!(html.contains("skill-a ↔ skill-b"));
        assert!(html.contains("VERDE"));
        assert!(!html.contains("<script>"));
        assert!(!html.contains("<img src=x"));
    }
}
