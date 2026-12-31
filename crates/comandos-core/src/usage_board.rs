//! Tablero de Consumos (Ajustes › Consumos): proyectos → sesiones y, por
//! cuenta, la semana dibujada como curva con su proyección hasta el reinicio.
//!
//! Nunca hay dinero. El peso de un turno para repartir el cupo de una cuenta
//! es una mezcla de sus tokens (la salida pesa más que la entrada, y leer de
//! la caché casi nada); con ese peso se estima qué parte de la semana se llevó
//! cada proyecto y la forma de la curva, cuyo último punto es el porcentaje
//! real que da el proveedor.
use crate::analytics_week::{TZ, account_id, project_of};
use chrono::{Datelike, NaiveDate, TimeZone, Timelike};
use serde_json::{Map, Value, json};
use std::collections::{BTreeMap, HashMap};

/// Días por omisión que cubre la tabla y su tendencia.
pub const DAYS: usize = 14;
const HOUR: f64 = 3600.0;
const DAY: f64 = 86_400.0;
const WEEK: f64 = 7.0 * DAY;
const MONTH: f64 = 30.0 * DAY;
/// Dos turnos separados por más de esto no cuentan como tiempo seguido.
const GAP_S: f64 = 900.0;

/// Un turno de la base (`usage_turns`): una respuesta del modelo.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct Turn {
    pub provider: String,
    pub account: String,
    pub git_root: String,
    pub pane_pwd: String,
    pub session: String,
    pub at: f64,
    pub input: i64,
    pub output: i64,
    pub cache_read: i64,
    pub cache_write: i64,
    pub model: String,
}

/// Un tramo (`usage_spans`): lo que tardó un turno pedido por la persona.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct Span {
    pub provider: String,
    pub account: String,
    pub git_root: String,
    pub session: String,
    pub started: f64,
    pub finished: f64,
}

impl Turn {
    /// Tokens que se generaron o se leyeron por primera vez (sin la caché leída).
    pub fn new_tokens(&self) -> i64 {
        self.input.max(0) + self.output.max(0) + self.cache_write.max(0)
    }
    /// Peso del turno en el cupo: proporcional a lo que cuesta generarlo.
    pub fn weight(&self) -> f64 {
        self.input.max(0) as f64
            + 1.25 * self.cache_write.max(0) as f64
            + 0.1 * self.cache_read.max(0) as f64
            + 5.0 * self.output.max(0) as f64
    }
}

pub struct BoardInput<'a> {
    pub now: f64,
    /// Filas de cuota (`LimitsCache`): provider, account, window, scope,
    /// percent, resets_at.
    pub limits: &'a [Value],
    /// Cuentas de la columna de Consumos (color, nombre de la herramienta, plan).
    pub accounts: &'a [Value],
    pub turns: &'a [Turn],
    pub spans: &'a [Span],
}

fn tz() -> chrono_tz::Tz {
    TZ.parse().unwrap_or(chrono_tz::America::Mexico_City)
}

const DAYS_ES: [&str; 7] = ["lun", "mar", "mié", "jue", "vie", "sáb", "dom"];
const DAYS_EN: [&str; 7] = ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"];
const MONTHS_ES: [&str; 12] = ["ene", "feb", "mar", "abr", "may", "jun", "jul", "ago", "sep", "oct", "nov", "dic"];
const MONTHS_EN: [&str; 12] = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"];

fn local(at: f64) -> Option<chrono::DateTime<chrono_tz::Tz>> {
    tz().timestamp_opt(at as i64, 0).single()
}

/// «jue 4 dic 04:45» / «Thu Dec 4 04:45»: con fecha, porque la tabla abarca dos semanas.
pub fn label(at: f64) -> Value {
    match local(at) {
        Some(t) => {
            let d = t.weekday().num_days_from_monday() as usize;
            let m = t.month0() as usize;
            let hm = format!("{:02}:{:02}", t.hour(), t.minute());
            json!({
                "es": format!("{} {} {} {hm}", DAYS_ES.get(d).copied().unwrap_or_default(), t.day(), MONTHS_ES.get(m).copied().unwrap_or_default()),
                "en": format!("{} {} {} {hm}", DAYS_EN.get(d).copied().unwrap_or_default(), MONTHS_EN.get(m).copied().unwrap_or_default(), t.day()),
            })
        }
        None => Value::Null,
    }
}

fn day_of(at: f64) -> Option<NaiveDate> {
    local(at).map(|t| t.date_naive())
}

fn midnight(date: NaiveDate) -> Option<f64> {
    let civil = date.and_hms_opt(0, 0, 0)?;
    tz().from_local_datetime(&civil)
        .earliest()
        .map(|t| t.timestamp() as f64)
}

/// El nombre que la gente reconoce de cada herramienta.
fn cli_name(provider: &str) -> &str {
    match provider {
        "claude" => "Claude",
        "codex" => "Codex",
        "grok" => "Grok",
        "opencode" => "OpenCode",
        "omp" => "Oh My Pi",
        "muse" => "Muse Code",
        "glm" => "GLM · Z.ai",
        "agy" => "Antigravity",
        other => other,
    }
}

fn cli_color(provider: &str) -> &'static str {
    match provider {
        "opencode" => "#2fd3c0",
        "omp" => "#f2a65a",
        "muse" => "#4F8CFF",
        "glm" => "#10B981",
        "agy" => "#5BD6A0",
        "codex" => "#7A9DFF",
        "grok" => "#c9cdd6",
        _ => "#8A93A6",
    }
}

fn acc_id(provider: &str, account: &str) -> String {
    account_id(provider, &json!(account)).unwrap_or_else(|_| format!("{provider}:main"))
}

fn project(git_root: &str, pane_pwd: &str) -> String {
    let path = if git_root.is_empty() { pane_pwd } else { git_root };
    project_of(&json!(path)).unwrap_or_else(|_| "Sin carpeta".into())
}

/// Ventana semanal de una cuenta: la fila `7d` sin alcance (la general).
#[derive(Debug, Clone, PartialEq)]
struct Window {
    percent: f64,
    reset: f64,
    /// Última lectura guardada: el proveedor no respondió ahora.
    stale: bool,
}

fn windows(limits: &[Value], win: &str) -> HashMap<String, Window> {
    let mut out = HashMap::new();
    for row in limits {
        let get = |k: &str| row.get(k).and_then(Value::as_str).unwrap_or_default();
        if get("window") != win || !get("scope").is_empty() {
            continue;
        }
        let percent = row.get("percent").and_then(Value::as_f64);
        let reset = row.get("resets_at").and_then(Value::as_f64).unwrap_or(0.0);
        if let Some(percent) = percent {
            out.insert(
                acc_id(get("provider"), get("account")),
                Window {
                    percent,
                    reset,
                    stale: row.get("stale").and_then(Value::as_bool) == Some(true),
                },
            );
        }
    }
    out
}

/// La ventana (semanal 7d o mensual 30d) de una cuenta: curva estimada, proyección y ejes.
fn window_curve(w: &Window, turns: &[&Turn], now: f64, span_secs: f64) -> Value {
    let reset = if w.reset > now { w.reset } else { now };
    let start = reset - span_secs;
    let inside: Vec<&&Turn> = turns.iter().filter(|t| t.at >= start && t.at <= now).collect();
    let total: f64 = inside.iter().map(|t| t.weight()).sum();
    // Una cubeta por hora; el último punto es siempre el porcentaje real.
    let mut buckets: BTreeMap<i64, f64> = BTreeMap::new();
    for t in &inside {
        *buckets.entry(((t.at - start) / HOUR) as i64).or_default() += t.weight();
    }
    let mut curve = vec![json!([start, 0.0])];
    let mut acc = 0.0;
    if total > 0.0 {
        for (hour, weight) in &buckets {
            acc += weight;
            let at = (start + (*hour as f64 + 1.0) * HOUR).min(now);
            curve.push(json!([at, round1(acc / total * w.percent)]));
        }
    }
    curve.push(json!([now, round1(w.percent)]));
    // Ritmo de las últimas 24 h (o desde que empezó la ventana).
    let from = (now - DAY).max(start);
    let recent: f64 = inside.iter().filter(|t| t.at >= from).map(|t| t.weight()).sum();
    let pace = if total > 0.0 && now > from {
        recent / total * w.percent / ((now - from) / HOUR)
    } else if now > start {
        w.percent / ((now - start) / HOUR)
    } else {
        0.0
    };
    let at_reset = w.percent + pace * (reset - now) / HOUR;
    let out = (pace > 0.0 && w.percent < 100.0)
        .then(|| now + (100.0 - w.percent) / pace * HOUR)
        .filter(|at| *at < reset);
    let out = if w.percent >= 100.0 { Some(now) } else { out };
    let mut axis = Vec::new();
    let total_days = ((span_secs / DAY).round() as usize).clamp(1, 31);
    let step_days = if total_days > 10 { 5 } else { 1 };
    if let Some(mut d) = day_of(start) {
        for idx in 0..=total_days {
            d = d.succ_opt().unwrap_or(d);
            if idx % step_days != 0 {
                continue;
            }
            if let Some(at) = midnight(d).filter(|at| *at > start && *at < reset) {
                let i = d.weekday().num_days_from_monday() as usize;
                axis.push(json!({
                    "at": at,
                    "es": DAYS_ES.get(i).copied().unwrap_or_default(),
                    "en": DAYS_EN.get(i).copied().unwrap_or_default(),
                    "n": d.day(),
                }));
            }
        }
    }
    json!({
        "percent": round1(w.percent),
        "stale": w.stale,
        "start": start,
        "reset": reset,
        "resetLabel": label(reset),
        "curve": curve,
        "estimated": total > 0.0,
        "pace": (pace * 100.0).round() / 100.0,
        "atReset": round1(at_reset.min(999.0)),
        "out": out,
        "outLabel": out.map(label).unwrap_or(Value::Null),
        "axis": axis,
    })
}

fn round1(v: f64) -> f64 {
    (v * 10.0).round() / 10.0
}

#[derive(Default)]
struct Tally {
    new_tokens: i64,
    turns: usize,
    responses: usize,
    span_secs: f64,
    stamps: Vec<f64>,
    weight_by_acc: HashMap<String, f64>,
    spark: Vec<i64>,
    sessions: std::collections::BTreeSet<String>,
    first: f64,
    last: f64,
    accounts: HashMap<String, usize>,
    models: HashMap<String, usize>,
    by_hour: BTreeMap<i64, usize>,
}

impl Tally {
    fn hours(&self) -> f64 {
        if self.turns > 0 {
            return self.span_secs / HOUR;
        }
        // Sin tramos: tiempo seguido entre respuestas (huecos de hasta 15 min).
        let mut s = self.stamps.clone();
        s.sort_by(f64::total_cmp);
        s.windows(2)
            .map(|w| {
                let gap = w.get(1).copied().unwrap_or(0.0) - w.first().copied().unwrap_or(0.0);
                if gap <= GAP_S { gap } else { 0.0 }
            })
            .sum::<f64>()
            / HOUR
    }
    fn top<'a>(m: &'a HashMap<String, usize>) -> &'a str {
        m.iter()
            .max_by_key(|(k, n)| (**n, std::cmp::Reverse((*k).clone())))
            .map(|(k, _)| k.as_str())
            .unwrap_or_default()
    }
}

/// El tablero completo con 14 días por omisión (ver el módulo).
pub fn build(input: &BoardInput<'_>) -> Value {
    build_for_days(input, DAYS)
}

/// El tablero completo para una ventana de `days` días (`1..=30`, por omisión 14).
pub fn build_for_days(input: &BoardInput<'_>, days_count: usize) -> Value {
    let days_count = days_count.clamp(1, 30);
    let now = input.now;
    let week = windows(input.limits, "7d");
    let month = windows(input.limits, "30d");
    let block = windows(input.limits, "5h");
    let first_day = day_of(now).map(|d| d - chrono::Days::new(days_count as u64 - 1));
    let day_index = |at: f64| -> Option<usize> {
        let d = day_of(at)?;
        let i = d.signed_duration_since(first_day?).num_days();
        (0..days_count as i64).contains(&i).then_some(i as usize)
    };
    let since = first_day.and_then(midnight).unwrap_or(now - days_count as f64 * DAY);

    // Totales de la ventana principal (7d, o 30d si no hay 7d) para repartir su porcentaje.
    let mut acc_turns: HashMap<String, Vec<&Turn>> = HashMap::new();
    for t in input.turns {
        acc_turns.entry(acc_id(&t.provider, &t.account)).or_default().push(t);
    }
    let window_of = |acc: &str| {
        week.get(acc)
            .map(|w| (w.reset.max(now) - WEEK, w))
            .or_else(|| month.get(acc).map(|m| (m.reset.max(now) - MONTH, m)))
    };
    let acc_total: HashMap<String, f64> = acc_turns
        .iter()
        .filter_map(|(acc, ts)| {
            let (start, _) = window_of(acc)?;
            Some((
                acc.clone(),
                ts.iter().filter(|t| t.at >= start).map(|t| t.weight()).sum(),
            ))
        })
        .collect();

    // Proyecto → sesión.
    let mut projects: BTreeMap<String, (Tally, BTreeMap<String, Tally>)> = BTreeMap::new();
    let mut session_project: HashMap<String, String> = HashMap::new();
    for t in input.turns.iter().filter(|t| t.at >= since) {
        let proj = project(&t.git_root, &t.pane_pwd);
        let acc = acc_id(&t.provider, &t.account);
        let sess = if t.session.is_empty() { format!("{proj}·{acc}") } else { t.session.clone() };
        session_project.insert(sess.clone(), proj.clone());
        let in_week = window_of(&acc).is_some_and(|(start, _)| t.at >= start);
        let (p, sessions) = projects.entry(proj).or_default();
        if p.spark.len() != days_count {
            p.spark.resize(days_count, 0);
        }
        let s = sessions.entry(sess.clone()).or_default();
        if s.spark.len() != days_count {
            s.spark.resize(days_count, 0);
        }
        for tally in [p, s] {
            tally.new_tokens += t.new_tokens();
            tally.responses += 1;
            tally.stamps.push(t.at);
            tally.sessions.insert(sess.clone());
            if in_week {
                *tally.weight_by_acc.entry(acc.clone()).or_default() += t.weight();
            }
            if let Some(i) = day_index(t.at)
                && let Some(slot) = tally.spark.get_mut(i)
            {
                *slot += t.new_tokens();
            }
            tally.first = if tally.first == 0.0 { t.at } else { tally.first.min(t.at) };
            tally.last = tally.last.max(t.at);
            *tally.accounts.entry(acc.clone()).or_default() += 1;
            if !t.model.is_empty() {
                *tally.models.entry(t.model.clone()).or_default() += 1;
            }
        }
    }
    for sp in input.spans.iter().filter(|s| s.finished >= since) {
        let proj = session_project
            .get(&sp.session)
            .cloned()
            .unwrap_or_else(|| project(&sp.git_root, ""));
        let Some((p, sessions)) = projects.get_mut(&proj) else {
            continue;
        };
        let secs = (sp.finished - sp.started).clamp(0.0, 6.0 * HOUR);
        let hour = (sp.finished / HOUR) as i64;
        p.turns += 1;
        p.span_secs += secs;
        if let Some(s) = sessions.get_mut(&sp.session) {
            s.turns += 1;
            s.span_secs += secs;
            *s.by_hour.entry(hour).or_default() += 1;
        }
    }

    let share = |t: &Tally| -> Map<String, Value> {
        t.weight_by_acc
            .iter()
            .filter_map(|(acc, weight)| {
                let total = acc_total.get(acc).copied().filter(|v| *v > 0.0)?;
                let (_, w) = window_of(acc)?;
                Some((acc.clone(), json!(round1(weight / total * w.percent))))
            })
            .filter(|(_, v)| v.as_f64().is_some_and(|v| v >= 0.1))
            .collect()
    };
    let turns_of = |t: &Tally| if t.turns > 0 { t.turns } else { t.responses };
    let mut project_rows: Vec<Value> = projects
        .iter()
        .map(|(name, (p, sessions))| {
            let mut rows: Vec<Value> = sessions
                .iter()
                .map(|(id, s)| {
                    json!({
                        "id": id,
                        "account": Tally::top(&s.accounts),
                        "model": Tally::top(&s.models),
                        "started": s.first,
                        "last": s.last,
                        "lastLabel": label(s.last),
                        "newTokens": s.new_tokens,
                        "turns": turns_of(s),
                        "hours": round1(s.hours()),
                        "share": share(s),
                        "spark": s.spark,
                        "byHour": s.by_hour.iter().rev().take(48).rev()
                            .map(|(h, n)| json!([*h as f64 * HOUR, n])).collect::<Vec<_>>(),
                    })
                })
                .collect();
            rows.sort_by(|a, b| {
                b["last"].as_f64().unwrap_or(0.0).total_cmp(&a["last"].as_f64().unwrap_or(0.0))
            });
            json!({
                "name": name,
                "newTokens": p.new_tokens,
                "turns": turns_of(p),
                "hours": round1(p.hours()),
                "sessions": p.sessions.len(),
                "share": share(p),
                "spark": p.spark,
                "last": p.last,
                "rows": rows,
            })
        })
        .collect();
    // Primero lo que más pesa en la semana; luego lo más reciente.
    project_rows.sort_by(|a, b| {
        let w = |v: &Value| {
            v["share"]
                .as_object()
                .map(|m| m.values().filter_map(Value::as_f64).sum::<f64>())
                .unwrap_or(0.0)
        };
        w(b).total_cmp(&w(a)).then(
            b["newTokens"].as_i64().unwrap_or(0).cmp(&a["newTokens"].as_i64().unwrap_or(0)),
        )
    });

    // Cuentas con cupo semanal (7d) o mensual (30d, p. ej. Codex), en el orden de Consumos.
    let mut accounts = Vec::new();
    for a in input.accounts {
        let id = a.get("id").and_then(Value::as_str).unwrap_or_default().to_string();
        let w_opt = week.get(&id);
        let m_opt = month.get(&id);
        if w_opt.is_none() && m_opt.is_none() {
            continue;
        }
        let turns = acc_turns.get(&id).map(Vec::as_slice).unwrap_or_default();
        let h5 = block.get(&id).filter(|b| b.reset > now).map(|b| {
            json!({"percent": round1(b.percent), "reset": b.reset, "resetLabel": label(b.reset)})
        });
        let week_val = w_opt
            .map(|w| window_curve(w, turns, now, WEEK))
            .unwrap_or(Value::Null);
        let month_val = if w_opt.is_none() {
            m_opt
                .map(|m| window_curve(m, turns, now, MONTH))
                .unwrap_or(Value::Null)
        } else {
            Value::Null
        };
        accounts.push(json!({
            "id": id,
            "alias": a.get("alias").cloned().unwrap_or(Value::Null),
            "cli": a.get("cli").cloned().unwrap_or(Value::Null),
            "color": a.get("color").cloned().unwrap_or(Value::Null),
            "plan": a.get("plan").cloned().unwrap_or(Value::Null),
            "week": week_val,
            "month": month_val,
            "h5": h5,
        }));
    }

    // Herramientas sin cupo semanal (OpenCode, Oh My Pi, Antigravity sin lectura…):
    // lo que gastaron en los últimos 7 días, para que también se vean.
    let listed: std::collections::HashSet<String> = accounts
        .iter()
        .filter_map(|a| a["id"].as_str().map(str::to_owned))
        .collect();
    let mut metered: Vec<(f64, Value)> = Vec::new();
    for (id, ts) in &acc_turns {
        if listed.contains(id) {
            continue;
        }
        let recent: Vec<&&Turn> = ts.iter().filter(|t| t.at >= now - WEEK && t.at <= now).collect();
        if recent.is_empty() {
            continue;
        }
        let tokens: i64 = recent.iter().map(|t| t.new_tokens()).sum();
        let last = recent.iter().map(|t| t.at).fold(0.0, f64::max);
        let sessions: std::collections::HashSet<&str> = recent.iter().map(|t| t.session.as_str()).collect();
        let known = input.accounts.iter().find(|a| a["id"].as_str() == Some(id.as_str()));
        let (provider, alias) = id.split_once(':').unwrap_or((id.as_str(), "main"));
        let field = |k: &str| known.and_then(|a| a.get(k)).filter(|v| !v.is_null()).cloned();
        metered.push((
            last,
            json!({
                "id": id,
                "alias": field("alias").unwrap_or_else(|| json!(alias)),
                "cli": field("cli").unwrap_or_else(|| json!(cli_name(provider))),
                "color": field("color").unwrap_or_else(|| json!(cli_color(provider))),
                "plan": Value::Null,
                "week": Value::Null,
                "h5": Value::Null,
                "metered": {
                    "tokens": tokens,
                    "turns": recent.len(),
                    "sessions": sessions.len(),
                    "last": last,
                    "lastLabel": label(last),
                },
            }),
        ));
    }
    metered.sort_by(|a, b| b.0.total_cmp(&a.0));
    accounts.extend(metered.into_iter().map(|(_, v)| v));

    // Dónde hay cupo: la cuenta con más cupo principal (semana o mes) libre y sin bloque 5h agotado.
    let mut free: Vec<Value> = accounts
        .iter()
        .filter_map(|a| {
            let w = a.get("week").filter(|v| v.is_object())
                .or_else(|| a.get("month").filter(|v| v.is_object()))?;
            let left = 100.0 - w["percent"].as_f64()?;
            let blocked = a["h5"]["percent"].as_f64().is_some_and(|p| p >= 100.0);
            Some(json!({
                "account": a["id"],
                "left": round1(left.max(0.0)),
                "blocked": blocked,
                "out": w["out"],
                "outLabel": w["outLabel"],
                "resetLabel": w["resetLabel"],
            }))
        })
        .collect();
    free.sort_by(|a, b| {
        let key = |v: &Value| (!v["blocked"].as_bool().unwrap_or(false), v["left"].as_f64().unwrap_or(0.0));
        let (ba, la) = key(a);
        let (bb, lb) = key(b);
        bb.cmp(&ba).then(lb.total_cmp(&la))
    });

    let days: Vec<Value> = (0..days_count)
        .filter_map(|i| {
            let d = first_day? + chrono::Days::new(i as u64);
            let w = d.weekday().num_days_from_monday() as usize;
            let m = d.month0() as usize;
            Some(json!({
                "date": d.to_string(),
                "es": format!("{} {} {}", DAYS_ES.get(w).copied().unwrap_or_default(), d.day(), MONTHS_ES.get(m).copied().unwrap_or_default()),
                "en": format!("{} {} {}", DAYS_EN.get(w).copied().unwrap_or_default(), MONTHS_EN.get(m).copied().unwrap_or_default(), d.day()),
                "n": d.day(),
            }))
        })
        .collect();
    let insights = insights(now, &accounts, &free, input.turns);
    json!({
        "now": now,
        "days": days,
        "accounts": accounts,
        "projects": project_rows,
        "free": free,
        "insights": insights,
    })
}

/// «25 M», «872 k», «950».
fn fmt_tokens(n: f64) -> String {
    if n >= 1e6 {
        let m = n / 1e6;
        if m >= 10.0 { format!("{m:.0} M") } else { format!("{m:.1} M") }
    } else if n >= 1e3 {
        format!("{:.0} k", n / 1e3)
    } else {
        format!("{n:.0}")
    }
}

/// «main (Claude)»: dos herramientas pueden tener una cuenta con el mismo nombre.
fn acc_name(a: &Value) -> String {
    let alias = a["alias"].as_str().unwrap_or_default();
    let cli = a["cli"].as_str().unwrap_or_default();
    if cli.is_empty() { format!("«{alias}»") } else { format!("«{alias}» ({cli})") }
}

fn lab_of(v: &Value, en: bool) -> String {
    v[if en { "en" } else { "es" }].as_str().unwrap_or_default().to_owned()
}

fn insight(kind: &str, level: &str, es: (String, String), en: (String, String)) -> Value {
    json!({"kind": kind, "level": level, "es": {"title": es.0, "text": es.1}, "en": {"title": en.0, "text": en.1}})
}

/// Lo que conviene saber de la semana, en palabras: qué cuenta se agota antes de
/// reiniciar y a cuál pasarse, qué proyecto y modelo gastan más (contra la semana
/// anterior), picos raros de una sesión (un bucle) y cupo que se va a perder.
pub fn insights(now: f64, accounts: &[Value], free: &[Value], turns: &[Turn]) -> Vec<Value> {
    let mut out = Vec::new();
    let by_id = |id: &str| accounts.iter().find(|a| a["id"].as_str() == Some(id));
    // A dónde pasarse: la de más semana libre, sin el bloque agotado.
    let spare = |not: &str| {
        free.iter()
            .filter(|f| f["account"].as_str() != Some(not) && !f["blocked"].as_bool().unwrap_or(false))
            .find(|f| f["left"].as_f64().unwrap_or(0.0) >= 25.0)
            .and_then(|f| Some((by_id(f["account"].as_str()?)?, f["left"].as_f64()?)))
    };

    // 1. Dónde te quedas sin cupo primero.
    let mut weekly: Vec<&Value> = accounts.iter().filter(|a| a["week"].is_object()).collect();
    weekly.sort_by(|a, b| {
        let at = |v: &Value| v["week"]["out"].as_f64().unwrap_or(f64::MAX);
        at(a).total_cmp(&at(b))
    });
    let mut warned = 0;
    for a in &weekly {
        let w = &a["week"];
        let pct = w["percent"].as_f64().unwrap_or(0.0);
        let name = acc_name(a);
        let id = a["id"].as_str().unwrap_or_default();
        let alt = spare(id);
        let alt_es = alt.map(|(b, left)| format!(" Para seguir, usa {} (le queda {left:.0} %).", acc_name(b))).unwrap_or_default();
        let alt_en = alt.map(|(b, left)| format!(" To keep going, use {} ({left:.0} % left).", acc_name(b))).unwrap_or_default();
        if pct >= 100.0 {
            out.push(insight("runout", "crit",
                (format!("{name} está agotada"), format!("No tiene cupo hasta el {}.{alt_es}", lab_of(&w["resetLabel"], false))),
                (format!("{name} is used up"), format!("No room until {}.{alt_en}", lab_of(&w["resetLabel"], true)))));
            warned += 1;
        } else if w["out"].is_number() && warned < 2 {
            out.push(insight("runout", "warn",
                (format!("{name} se agota antes de reiniciar"),
                 format!("Va en {pct:.0} %. Al ritmo de las últimas 24 h llega al 100 % el {} y reinicia hasta el {}.{alt_es}", lab_of(&w["outLabel"], false), lab_of(&w["resetLabel"], false))),
                (format!("{name} runs out before its reset"),
                 format!("At {pct:.0} %. At the pace of the last 24 h it hits 100 % on {} and resets on {}.{alt_en}", lab_of(&w["outLabel"], true), lab_of(&w["resetLabel"], true)))));
            warned += 1;
        }
    }
    if warned == 0
        && let Some(top) = weekly.iter().max_by(|a, b| a["week"]["percent"].as_f64().unwrap_or(0.0).total_cmp(&b["week"]["percent"].as_f64().unwrap_or(0.0)))
    {
        let w = &top["week"];
        let pct = w["percent"].as_f64().unwrap_or(0.0);
        let at = w["atReset"].as_f64().unwrap_or(pct).max(pct);
        out.push(insight("runout", "good",
            ("Ninguna cuenta se agota antes de reiniciar".into(),
             format!("La más usada es {} con {pct:.0} %; a este ritmo llegará a ≈ {at:.0} % cuando reinicie el {}.", acc_name(top), lab_of(&w["resetLabel"], false))),
            ("No account runs out before its reset".into(),
             format!("The busiest is {} at {pct:.0} %; at this pace it reaches ≈ {at:.0} % when it resets on {}.", acc_name(top), lab_of(&w["resetLabel"], true)))));
    }

    // 2. Picos raros: una hora de una sesión muy por encima de su hora normal.
    let mut hours: HashMap<&str, BTreeMap<i64, (f64, usize, &Turn)>> = HashMap::new();
    for t in turns.iter().filter(|t| t.at >= now - 7.0 * DAY && !t.session.is_empty()) {
        let slot = hours.entry(t.session.as_str()).or_default().entry((t.at / HOUR) as i64).or_insert((0.0, 0, t));
        slot.0 += t.new_tokens() as f64;
        slot.1 += 1;
    }
    let mut spikes: Vec<(f64, Value)> = Vec::new();
    for slots in hours.values() {
        let recent = slots.iter().filter(|(h, _)| (**h as f64) * HOUR >= now - DAY).max_by(|a, b| a.1.0.total_cmp(&b.1.0));
        let Some((hour, (tokens, answers, t))) = recent else { continue };
        let mut others: Vec<f64> = slots.iter().filter(|(h, _)| *h != hour).map(|(_, v)| v.0).collect();
        if others.len() < 3 {
            continue;
        }
        others.sort_by(f64::total_cmp);
        let normal = others[others.len() / 2].max(1.0);
        let times = tokens / normal;
        // Un bucle: muchas respuestas en una hora, o una hora que multiplica la normal.
        if !((*tokens >= 3e6 && times >= 4.0) || *answers >= 200) {
            continue;
        }
        let proj = project(&t.git_root, &t.pane_pwd);
        let when = label(*hour as f64 * HOUR);
        let acc = by_id(&acc_id(&t.provider, &t.account)).map(acc_name).unwrap_or_else(|| format!("«{}»", t.account));
        spikes.push((times, insight("spike", "warn",
            (format!("Pico raro en {proj}"),
             format!("Una sesión de {acc} gastó {} tokens en la hora del {} ({answers} respuestas), {times:.0} veces su hora normal. Si sigue así, revisa que no esté atorada en un bucle.", fmt_tokens(*tokens), lab_of(&when, false))),
            (format!("Unusual spike in {proj}"),
             format!("A {acc} session spent {} tokens in the hour of {} ({answers} answers), {times:.0}× its usual hour. If it keeps going, check it is not stuck in a loop.", fmt_tokens(*tokens), lab_of(&when, true))))));
    }
    spikes.sort_by(|a, b| b.0.total_cmp(&a.0));
    out.extend(spikes.into_iter().take(2).map(|(_, v)| v));

    // 3. Cupo que se va a perder: poca semana usada y reinicio cerca.
    for a in &weekly {
        let w = &a["week"];
        let pct = w["percent"].as_f64().unwrap_or(0.0);
        let reset = w["reset"].as_f64().unwrap_or(0.0);
        if pct < 15.0 && reset > now && reset - now <= 3.0 * DAY {
            out.push(insight("idle", "info",
                (format!("Cupo sin usar en {}", acc_name(a)),
                 format!("Va en {pct:.0} % y reinicia el {}: lo que no uses se pierde. Mándale trabajo pesado antes.", lab_of(&w["resetLabel"], false))),
                (format!("Unused room on {}", acc_name(a)),
                 format!("At {pct:.0} % and it resets on {}: what you don't use is lost. Send it heavy work first.", lab_of(&w["resetLabel"], true)))));
        }
    }

    // 4. En qué se va: el proyecto y el modelo que más gastan, contra la semana anterior.
    let mut this: HashMap<String, f64> = HashMap::new();
    let mut last: HashMap<String, f64> = HashMap::new();
    let mut models: HashMap<String, f64> = HashMap::new();
    for t in turns {
        let n = t.new_tokens() as f64;
        if t.at >= now - WEEK {
            *this.entry(project(&t.git_root, &t.pane_pwd)).or_default() += n;
            if !t.model.is_empty() {
                *models.entry(t.model.clone()).or_default() += n;
            }
        } else if t.at >= now - 2.0 * WEEK {
            *last.entry(project(&t.git_root, &t.pane_pwd)).or_default() += n;
        }
    }
    let total: f64 = this.values().sum();
    if let Some((proj, tokens)) = this.iter().max_by(|a, b| a.1.total_cmp(b.1))
        && total > 0.0
    {
        let share = tokens / total * 100.0;
        let before = last.get(proj).copied().unwrap_or(0.0);
        let (vs_es, vs_en) = if before <= 0.0 {
            ("la semana anterior no tuvo uso".to_owned(), "it had no use the week before".to_owned())
        } else {
            let d = (tokens / before - 1.0) * 100.0;
            if d >= 0.0 {
                (format!("{d:.0} % más que la semana anterior"), format!("{d:.0} % more than the week before"))
            } else {
                (format!("{:.0} % menos que la semana anterior", -d), format!("{:.0} % less than the week before", -d))
            }
        };
        let model = models.iter().max_by(|a, b| a.1.total_cmp(b.1)).map(|(m, n)| (m.trim_start_matches("claude-").to_owned(), n / models.values().sum::<f64>() * 100.0));
        let (m_es, m_en) = model.map(|(m, p)| (format!(" El modelo que más gasta es {m} ({p:.0} % de los tokens)."), format!(" The model that spends the most is {m} ({p:.0} % of tokens)."))).unwrap_or_default();
        out.push(insight("burn", "info",
            (format!("En qué se va: {proj}"),
             format!("{} tokens nuevos en 7 días, el {share:.0} % de todo; {vs_es}.{m_es}", fmt_tokens(*tokens))),
            (format!("Where it goes: {proj}"),
             format!("{} new tokens in 7 days, {share:.0} % of everything; {vs_en}.{m_en}", fmt_tokens(*tokens)))));
    }
    out
}

#[cfg(test)]
#[allow(clippy::unwrap_used, clippy::indexing_slicing)]
mod tests {
    use super::*;

    const NOW: f64 = 1_795_200_000.0; // vie 20 nov 2026, 12:40 en Ciudad de México

    fn turn(acc: &str, proj: &str, sess: &str, at: f64, out: i64) -> Turn {
        Turn {
            provider: "claude".into(),
            account: acc.into(),
            git_root: format!("/srv/{proj}"),
            session: sess.into(),
            at,
            input: 100,
            output: out,
            cache_read: 1000,
            cache_write: 10,
            model: "claude-opus-5-5".into(),
            ..Turn::default()
        }
    }

    fn limits() -> Vec<Value> {
        vec![
            json!({"provider":"claude","account":"main","window":"7d","scope":"","percent":60.0,"resets_at":NOW + 2.0 * DAY}),
            json!({"provider":"claude","account":"main","window":"7d","scope":"Fable","percent":30.0,"resets_at":NOW + 2.0 * DAY}),
            json!({"provider":"claude","account":"main","window":"5h","scope":"","percent":100.0,"resets_at":NOW + HOUR}),
            json!({"provider":"claude","account":"work","window":"7d","scope":"","percent":10.0,"resets_at":NOW + 5.0 * DAY}),
        ]
    }

    fn accounts() -> Vec<Value> {
        vec![
            json!({"id":"claude:main","alias":"main","cli":"Claude","color":"#8B7CFF"}),
            json!({"id":"claude:work","alias":"work","cli":"Claude","color":"#2fd3c0"}),
            json!({"id":"opencode:main","alias":"main","cli":"OpenCode"}),
        ]
    }

    #[test]
    fn shares_split_the_weekly_percent_by_weight() {
        let turns = vec![
            turn("main", "web", "s1", NOW - 3.0 * HOUR, 300),
            turn("main", "api", "s2", NOW - 2.0 * HOUR, 100),
            turn("main", "api", "s2", NOW - 30.0 * DAY, 100),
            turn("work", "api", "s3", NOW - HOUR, 50),
        ];
        let spans = vec![Span {
            provider: "claude".into(),
            account: "main".into(),
            session: "s2".into(),
            started: NOW - 2.0 * HOUR - 600.0,
            finished: NOW - 2.0 * HOUR,
            ..Span::default()
        }];
        let b = build(&BoardInput {
            now: NOW,
            limits: &limits(),
            accounts: &accounts(),
            turns: &turns,
            spans: &spans,
        });
        let projects = b["projects"].as_array().unwrap();
        assert_eq!(projects.len(), 2, "the 30-day-old turn is out");
        let web = projects.iter().find(|p| p["name"] == "web").unwrap();
        let api = projects.iter().find(|p| p["name"] == "api").unwrap();
        let main = web["share"]["claude:main"].as_f64().unwrap() + api["share"]["claude:main"].as_f64().unwrap();
        assert!((main - 60.0).abs() < 0.2, "{main}");
        assert!(web["share"]["claude:main"].as_f64().unwrap() > api["share"]["claude:main"].as_f64().unwrap());
        assert_eq!(api["turns"], 1, "spans count as turns");
        assert_eq!(api["hours"], 0.2);
        assert_eq!(web["turns"], 1, "without spans, responses");
        assert_eq!(api["sessions"], 2);
        assert_eq!(web["newTokens"], 410);
        assert_eq!(web["spark"].as_array().unwrap().len(), DAYS);
        assert_eq!(web["spark"][DAYS - 1], 410);
        assert_eq!(projects[0]["name"], "web", "the heaviest first");
    }

    #[test]
    fn a_stored_reading_is_marked_stale() {
        let mut l = limits();
        l[0]["stale"] = json!(true);
        let b = build(&BoardInput {
            now: NOW,
            limits: &l,
            accounts: &accounts(),
            turns: &[],
            spans: &[],
        });
        assert_eq!(b["accounts"][0]["week"]["stale"], true);
        assert_eq!(b["accounts"][1]["week"]["stale"], false);
        assert_eq!(b["accounts"][0]["week"]["estimated"], false);
    }

    #[test]
    fn accounts_get_a_curve_ending_at_the_real_percent() {
        let turns = vec![
            turn("main", "web", "s1", NOW - 4.0 * DAY, 300),
            turn("main", "web", "s1", NOW - 2.0 * HOUR, 300),
        ];
        let b = build(&BoardInput {
            now: NOW,
            limits: &limits(),
            accounts: &accounts(),
            turns: &turns,
            spans: &[],
        });
        let accs = b["accounts"].as_array().unwrap();
        assert_eq!(accs.len(), 2, "only accounts with a weekly window");
        let w = &accs[0]["week"];
        let curve = w["curve"].as_array().unwrap();
        assert_eq!(curve.first().unwrap()[1], 0.0);
        assert_eq!(curve.last().unwrap(), &json!([NOW, 60.0]));
        assert_eq!(w["reset"], NOW + 2.0 * DAY);
        assert!(w["estimated"].as_bool().unwrap());
        assert!(w["out"].as_f64().unwrap() > NOW, "half the week in the last day runs out");
        assert!(w["out"].as_f64().unwrap() < NOW + 2.0 * DAY);
        assert!(!w["axis"].as_array().unwrap().is_empty());
        assert_eq!(accs[0]["h5"]["percent"], 100.0);
        // Free room: the blocked 5 h account goes last.
        assert_eq!(b["free"][0]["account"], "claude:work");
        assert_eq!(b["free"][0]["left"], 90.0);
    }

    #[test]
    fn insights_say_who_runs_out_where_it_goes_spikes_and_idle_room() {
        let acc = |id: &str, alias: &str, pct: f64, out: Option<f64>, reset: f64| json!({
            "id": id, "alias": alias, "cli": "Claude",
            "week": {"percent": pct, "out": out, "outLabel": out.map(label), "reset": reset, "resetLabel": label(reset), "atReset": pct * 2.0}
        });
        let accounts = vec![
            acc("claude:main", "main", 70.0, Some(NOW + DAY), NOW + 3.0 * DAY),
            acc("claude:work", "work", 5.0, None, NOW + 2.0 * DAY),
        ];
        let free = vec![json!({"account":"claude:work","left":95.0,"blocked":false}), json!({"account":"claude:main","left":30.0,"blocked":false})];
        let t = |session: &str, at: f64, tokens: i64, proj: &str| Turn {
            provider: "claude".into(), account: "main".into(), git_root: format!("/p/{proj}"), session: session.into(),
            at, input: tokens, model: "claude-opus-5-5".into(), ..Default::default()
        };
        let mut turns = vec![];
        for h in 1..6 {
            turns.push(t("s1", NOW - (h as f64) * 5.0 * HOUR, 200_000, "alfa"));
        }
        turns.push(t("s1", NOW - 0.5 * HOUR, 9_000_000, "alfa"));
        turns.push(t("s2", NOW - 9.0 * DAY, 1_000_000, "alfa"));
        let got = insights(NOW, &accounts, &free, &turns);
        let kinds: Vec<&str> = got.iter().map(|i| i["kind"].as_str().unwrap()).collect();
        assert_eq!(kinds, vec!["runout", "spike", "idle", "burn"], "{got:#?}");
        let runout = got[0]["es"]["text"].as_str().unwrap();
        assert!(runout.contains("Va en 70 %") && runout.contains("usa «work» (Claude) (le queda 95 %)"), "{runout}");
        assert!(got[1]["es"]["text"].as_str().unwrap().contains("9.0 M tokens"), "{}", got[1]);
        assert!(got[2]["es"]["title"].as_str().unwrap().contains("«work»"));
        let burn = got[3]["es"]["text"].as_str().unwrap();
        assert!(burn.contains("10 M tokens nuevos en 7 días, el 100 % de todo") && burn.contains("900 % más que la semana anterior") && burn.contains("opus-5-5"), "{burn}");
    }

    #[test]
    fn labels_are_local_weekday_and_time() {
        let l = label(NOW);
        assert_eq!(l["es"], "vie 20 nov 12:40");
        assert_eq!(l["en"], "Fri Nov 20 12:40");
    }

    #[test]
    fn monthly_quota_and_custom_days_window_are_included() {
        let limits = vec![json!({
            "provider": "codex",
            "account": "main",
            "window": "30d",
            "scope": "",
            "percent": 70.0,
            "resets_at": NOW + 10.0 * DAY,
        })];
        let accounts = vec![json!({
            "id": "codex:main",
            "alias": "main",
            "cli": "Codex",
            "color": "#10A37F",
            "plan": "Plus",
        })];
        let turns = vec![Turn {
            provider: "codex".into(),
            account: "main".into(),
            git_root: "/p/app".into(),
            session: "s1".into(),
            at: NOW - 2.0 * DAY,
            input: 500_000,
            output: 50_000,
            model: "gpt-5".into(),
            ..Default::default()
        }];
        let b7 = build_for_days(
            &BoardInput { now: NOW, limits: &limits, accounts: &accounts, turns: &turns, spans: &[] },
            7,
        );
        assert_eq!(b7["days"].as_array().unwrap().len(), 7);
        assert_eq!(b7["projects"][0]["spark"].as_array().unwrap().len(), 7);
        let acc = &b7["accounts"][0];
        assert_eq!(acc["id"], "codex:main");
        assert!(acc["week"].is_null());
        assert_eq!(acc["month"]["percent"], 70.0);
        assert_eq!(b7["free"][0]["account"], "codex:main");
        assert_eq!(b7["free"][0]["left"], 30.0);

        let b30 = build_for_days(
            &BoardInput { now: NOW, limits: &limits, accounts: &accounts, turns: &turns, spans: &[] },
            30,
        );
        assert_eq!(b30["days"].as_array().unwrap().len(), 30);
    }
}
