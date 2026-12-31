//! Left sidebar shell: «Sesiones» feed, «Consumos» quota cards and the Servers sheet.
use crate::escape::text as esc;
use serde_json::{Value, json};
pub fn at<'a>(v: &'a Value, k: &str) -> &'a Value {
    v.get(k).unwrap_or(&Value::Null)
}
pub fn txt(v: &Value) -> String {
    match v {
        Value::Null => String::new(),
        Value::String(s) => s.clone(),
        _ => v.to_string(),
    }
}
pub fn yes(v: &Value) -> bool {
    match v {
        Value::Null => false,
        Value::Bool(b) => *b,
        Value::Number(n) => n.as_f64().is_some_and(|n| n != 0.),
        Value::String(s) => !s.is_empty(),
        _ => true,
    }
}
pub fn pick(v: &Value, keys: &[&str], default: &str) -> String {
    keys.iter()
        .map(|k| at(v, k))
        .find(|v| yes(v))
        .map(txt)
        .unwrap_or_else(|| default.into())
}
pub fn arr(v: &Value) -> Vec<Value> {
    v.as_array().cloned().unwrap_or_default()
}

/// Toolbar: views (Sesiones, Consumos) and the Servers sheet button.
pub fn tools_html() -> String {
    r#"<div class="cs-tools" role="toolbar" aria-label="Barra lateral"><button type="button" data-flat class="tb" data-sidebar-view="sessions" role="tab" aria-selected="true"><span class="lb">Sesiones</span><b class="fs-n" hidden></b></button><button type="button" data-flat class="tb" data-sidebar-view="usage" role="tab" aria-selected="false"><span data-icon="chart" data-size="15"></span><span class="lb">Consumos</span></button><button type="button" data-flat class="tb cs-server-button" data-sheet="srv" aria-label="Servidores" title="Servidores"><span data-icon="server" data-size="15"></span></button></div>"#.into()
}

/// Sheet header: title and close button.
pub fn head_html() -> String {
    "<div class=\"cs-head\"><div class=\"sh-h\"><span class=\"sh-t\"></span><button type=\"button\" data-flat class=\"cls\" data-sheet-close title=\"Cerrar (Esc)\">Cerrar <kbd>Esc</kbd></button></div></div>".into()
}

/// Whole sidebar: toolbar, Servers sheet and the view area (Sessions feed or
/// account usage), which takes all the remaining height.
pub fn shell_html() -> String {
    format!(
        "{}<div class=\"sec-cmds cs-sheet\" role=\"dialog\" aria-label=\"Servidores\" hidden>{}<div class=\"cs-srv\"><div class=\"cs-srv-slot\"></div></div></div><div class=\"cs-empty-terms\"><div class=\"cs-feed\" role=\"region\" aria-label=\"Sesiones\"></div><div class=\"et-lim\" hidden><div class=\"cs-credits\"></div><div class=\"et-h\"><b>Uso de tus cuentas</b><small data-limits-age>% usado</small><button data-flat data-sf-limits-refresh aria-label=\"Actualizar límites\" title=\"Actualizar límites\">↻</button></div><div class=\"cs-limits\"></div></div></div>",
        tools_html(),
        head_html()
    )
}

/// Views that exist; anything else falls back to the Sessions feed.
pub fn view_name(name: &str) -> &'static str {
    match name {
        "usage" => "usage",
        _ => "sessions",
    }
}

/// Only the Servers sheet remains.
pub fn sheet_name(name: &str) -> &'static str {
    match name {
        "srv" => "srv",
        _ => "",
    }
}

/// The account's quotas, in the order the card shows them: the week, each
/// model's weekly limit (all of them with `models`, from the live view; else the
/// tightest, `model`), the month (Codex Free) and the 5-hour block. `k` says which.
pub fn acc_limits(a: &Value) -> Vec<Value> {
    let mut ls = Vec::new();
    if !at(a, "week").is_null() {
        ls.push(json!({"k":"week","n":"Semana","u":at(a,"week"),"left":at(a,"left"),"reset":at(a,"reset")}));
    }
    let listed = arr(at(a, "models"));
    let models = if listed.is_empty() { vec![at(a, "model").clone()] } else { listed };
    for model in models.iter().filter(|m| yes(m)) {
        ls.push(json!({"k":"model","n":at(model,"n"),"u":at(model,"v"),"left":model.get("left").filter(|v|!v.is_null()).unwrap_or(at(a,"left")),"reset":model.get("reset").filter(|v|!v.is_null()).unwrap_or(at(a,"reset"))}));
    }
    let month = at(a, "month");
    if yes(month) {
        ls.push(json!({"k":"month","n":"Mes","u":at(month,"v"),"left":at(month,"left"),"reset":at(month,"reset")}));
    }
    if !at(a, "h5").is_null() {
        ls.push(
            json!({"k":"h5","n":"5 horas","u":at(a,"h5"),"left":at(a,"h5Left"),"reset":at(a,"h5Reset")}),
        );
    }
    ls.into_iter()
        .filter_map(|mut l| {
            let n = at(&l, "u").as_f64().filter(|n| n.is_finite())?;
            if let Some(o) = l.as_object_mut() {
                o.insert("u".into(), json!((n + 0.5).floor().clamp(0., 100.)));
            }
            Some(l)
        })
        .collect()
}
/// The card's big number: the weekly limit, the one that matters most; without
/// one, the monthly (Codex Free); else the tightest. With what it is, for its caption.
pub fn main_limit(limits: &[Value]) -> Option<(&Value, &'static str)> {
    let kind = |k: &str| limits.iter().find(|l| at(l, "k") == k);
    kind("week")
        .map(|l| (l, "semana"))
        .or_else(|| kind("month").map(|l| (l, "mes")))
        .or_else(|| {
            limits
                .iter()
                .max_by(|a, b| at(a, "u").as_f64().unwrap_or(0.).total_cmp(&at(b, "u").as_f64().unwrap_or(0.)))
                .map(|l| (l, "más alto"))
        })
}
pub fn can_switch(a: &Value, cur: &str) -> bool {
    !cur.is_empty()
        && at(a, "id") != cur
        && cur.split(':').next() == at(a, "provider").as_str()
        && ["claude", "codex", "grok"].contains(&txt(at(a, "provider")).as_str())
        && !acc_limits(a).is_empty()
        && acc_limits(a)
            .iter()
            .all(|l| at(l, "u").as_f64().is_some_and(|n| n < 100.))
}
fn measured(v: &Value) -> Option<f64> {
    v.as_f64().filter(|n| n.is_finite() && *n >= 0.)
}
fn num(n: f64) -> String {
    if n == 0. { "0".into() } else { n.to_string() }
}
pub fn token_text(v: &Value) -> String {
    let Some(n) = measured(v) else {
        return "—".into();
    };
    for (scale, unit) in [(1e9, "B"), (1e6, "M"), (1000., "K")] {
        if n >= scale {
            return format!("{}{unit}", fixed(n / scale, 1));
        }
    }
    num(n)
}
fn hours(d: &Value) -> String {
    at(d, "h")
        .as_f64()
        .filter(|n| n.is_finite())
        .map(|n| {
            format!(
                "{} h · {} ses",
                fixed(n, 1),
                d.get("ses")
                    .filter(|v| !v.is_null())
                    .map(txt)
                    .unwrap_or_else(|| "0".into())
            )
        })
        .unwrap_or_else(|| "—".into())
}
fn tone(u: f64) -> &'static str {
    if u >= 90. {
        "bad"
    } else if u >= 70. {
        "warn"
    } else {
        ""
    }
}
fn color(a: &Value) -> String {
    let value = pick(a, &["color"], "");
    if value.starts_with('#')
        && [4, 5, 7, 9].contains(&value.len())
        && value
            .get(1..)
            .is_some_and(|s| s.bytes().all(|b| b.is_ascii_hexdigit()))
    {
        value
    } else {
        "var(--brand)".into()
    }
}
fn limit_detail(a: &Value, limits: &[Value], cur: &str, pending: bool) -> String {
    let pair = |k: &str, v: &str| format!("<span>{}</span><b>{}</b>", esc(k), esc(v));
    let mut html = String::new();
    for l in limits {
        let reset = if yes(at(l, "reset")) {
            format!("reinicia {}", txt(at(l, "reset")))
        } else if yes(at(l, "left")) {
            format!("se reinicia en {}", txt(at(l, "left")))
        } else {
            "sin reinicio reportado".into()
        };
        html.push_str(&pair(
            &txt(at(l, "n")),
            &format!("{}% · {reset}", num(at(l, "u").as_f64().unwrap_or(0.))),
        ));
    }
    if limits.is_empty() {
        let m = at(a, "measured");
        html.push_str(&pair("Modelo", &{
            let models = arr(at(m, "models"))
                .iter()
                .map(txt)
                .collect::<Vec<_>>()
                .join(" · ");
            if models.is_empty() {
                "—".into()
            } else {
                models
            }
        }));
        html.push_str(&pair(
            "Costo semana",
            &measured(at(m, "costUsd"))
                .map(|n| format!("${}", fixed(n, 2)))
                .unwrap_or_else(|| "—".into()),
        ));
    } else {
        html.push_str(&pair("Hoy", &hours(at(a, "hoy"))));
        html.push_str(&pair("Semana", &hours(at(a, "sem"))));
    }
    if yes(at(a, "plan")) {
        html.push_str(&pair("Plan", &txt(at(a, "plan"))));
    }
    let switch = if can_switch(a, cur) {
        format!(
            "<button type=\"button\" data-flat data-limit-action=\"switch\" class=\"pri\"{}>{}</button>",
            if pending { " disabled" } else { "" },
            esc(&format!("Seguir este pane en {} →", txt(at(a, "alias"))))
        )
    } else {
        String::new()
    };
    format!(
        "<div class=\"det\"><div class=\"kv\">{html}</div><div class=\"acts\">{switch}</div></div>"
    )
}
pub fn limits_html(accounts: &Value, cur: &str, opts: &Value) -> String {
    let accounts = arr(accounts)
        .into_iter()
        .filter(|a| at(a, "id").is_string())
        .collect::<Vec<_>>();
    if accounts.is_empty() {
        return "<div class=\"wait\">Sin límites que mostrar</div>".into();
    }
    let mut html = String::new();
    for a in accounts {
        let limits = acc_limits(&a);
        let main = main_limit(&limits);
        let peak = main.map(|(l, _)| l);
        let color = color(&a);
        let current = !cur.is_empty() && at(&a, "id") == cur;
        let open = at(opts, "openId") == at(&a, "id");
        let logo = logo(&txt(at(&a, "provider")));
        let logo = if logo.is_empty() {
            esc(&pick(&a, &["cli"], "?")
                .chars()
                .next()
                .unwrap_or('?')
                .to_string())
        } else {
            logo.into()
        };
        let name = format!(
            "<span class=\"logo\">{logo}</span><span class=\"nm\"><b>{}</b><small>{}</small></span>{}",
            esc(&txt(at(&a, "cli"))),
            esc(&txt(at(&a, "alias"))),
            if current {
                "<span class=\"pane\">este pane</span>"
            } else {
                ""
            }
        );
        let content = if let Some(peak) = peak {
            let u = at(peak, "u").as_f64().unwrap_or(0.);
            let mut meters = String::new();
            for l in &limits {
                let u = at(l, "u").as_f64().unwrap_or(0.);
                let c = if u >= 90. {
                    "var(--bad)"
                } else if u >= 70. {
                    "var(--warn)"
                } else {
                    &color
                };
                let segments = (0..20)
                    .map(|i| {
                        format!(
                            "<i class=\"{}\"></i>",
                            if (i as f64) < (u / 5. + 0.5).floor() {
                                "on"
                            } else {
                                ""
                            }
                        )
                    })
                    .collect::<String>();
                meters.push_str(&format!("<div class=\"meter\" style=\"--lc:{c}\"><span class=\"meter-name\">{}</span><span class=\"seg\" aria-hidden=\"true\">{segments}</span><b class=\"meter-value {}\">{}%</b><span class=\"r\">{}</span></div>",esc(&txt(at(l,"n"))),tone(u),num(u),if yes(at(l,"left")){format!("se reinicia en {}",esc(&txt(at(l,"left"))))}else{"sin reinicio reportado".into()}));
            }
            format!(
                "<div class=\"row1\">{name}<b class=\"big {}\">{}%</b><small class=\"big-n\">{}</small></div>{meters}",
                tone(u),
                num(u),
                main.map_or("", |(_, what)| what)
            )
        } else {
            let m = at(&a, "measured");
            format!(
                "<div class=\"free-head\">{name}<span class=\"tag\">sin cuota</span></div><div class=\"fr\"><span><b>{}</b>sesiones · semana</span><span><b>{}</b>tokens · semana</span><span><b>{}</b>costo · semana</span></div>",
                measured(at(m, "sessions"))
                    .map(num)
                    .unwrap_or_else(|| "—".into()),
                token_text(at(m, "tokens")),
                measured(at(m, "costUsd"))
                    .map(|n| format!("${}", fixed(n, 2)))
                    .unwrap_or_else(|| "—".into())
            )
        };
        let used = main
            .map(|(p, what)| format!("{}% usado ({what})", num(at(p, "u").as_f64().unwrap_or(0.))))
            .unwrap_or_else(|| "consumo medido".into());
        html.push_str(&format!("<div class=\"card{}{}{}\" data-account=\"{}\" style=\"--ac:{color}\"><button type=\"button\" data-flat class=\"usage-toggle\" aria-expanded=\"{open}\" aria-label=\"{}: {used}\">{content}</button>{}</div>",if peak.is_none(){" free"}else{""},if current{" cur"}else{""},if open{" open"}else{""},esc(&txt(at(&a,"id"))),esc(&format!("{} {}",txt(at(&a,"cli")),txt(at(&a,"alias")))),limit_detail(&a,&limits,cur,yes(at(opts,"pending")))));
    }
    format!("<div class=\"cs-lim\">{html}</div>")
}

pub fn logo(id: &str) -> &'static str {
    // Los mismos archivos que dibuja la ventana del escritorio (`ui::icons::logo`).
    match id {
        "claude" => include_str!("../../../dash/icons/logo-claude.svg").trim_end(),
        "codex" => include_str!("../../../dash/icons/logo-codex.svg").trim_end(),
        "grok" => include_str!("../../../dash/icons/logo-grok.svg").trim_end(),
        "opencode" => include_str!("../../../dash/icons/logo-opencode.svg").trim_end(),
        "agy" => include_str!("../../../dash/icons/logo-agy.svg").trim_end(),
        "omp" => include_str!("../../../dash/icons/logo-omp.svg").trim_end(),
        "muse" => include_str!("../../../dash/icons/logo-muse.svg").trim_end(),
        "glm" => include_str!("../../../dash/icons/logo-glm.svg").trim_end(),
        _ => "",
    }
}

/// The tool's logo, small, to sit before its name (tabs, chat header, pane chips,
/// session list, Consumos). Empty for a terminal or a tool without one.
pub fn logo_mark(agent: &str) -> String {
    let svg = logo(agent);
    if svg.is_empty() {
        String::new()
    } else {
        format!("<i class=\"plogo\" data-a=\"{agent}\" aria-hidden=\"true\">{svg}</i>")
    }
}

fn fixed(n: f64, places: usize) -> String {
    // Number.toFixed rounds the exact binary value, with ties away from zero.
    // Multiplying in f64 first loses that distinction (1.15 becomes 1.2).
    // The original renderer uses only zero and one fractional digit.
    if !n.is_finite() || n.abs() >= 1e21 {
        return num(n);
    }
    let bits = n.abs().to_bits();
    let raw_exponent = ((bits >> 52) & 0x7ff) as i32;
    let mantissa =
        u128::from(bits & ((1_u64 << 52) - 1)) | if raw_exponent == 0 { 0 } else { 1_u128 << 52 };
    let exponent = if raw_exponent == 0 {
        -1074
    } else {
        raw_exponent - 1075
    };
    let scale = 10_u128.pow(places as u32);
    let numerator = mantissa * scale;
    let rounded = if exponent >= 0 {
        numerator.checked_shl(exponent as u32).unwrap_or(0)
    } else {
        let shift = (-exponent) as u32;
        if shift >= 128 {
            0
        } else {
            let denominator = 1_u128 << shift;
            (numerator >> shift) + u128::from(numerator & (denominator - 1) >= denominator / 2)
        }
    };
    let sign = if n < 0. { "-" } else { "" };
    if places == 0 {
        format!("{sign}{rounded}")
    } else {
        let whole = rounded / scale;
        let fraction = rounded % scale;
        format!("{sign}{whole}.{fraction:0places$}")
    }
}

#[cfg(test)]
#[allow(clippy::unwrap_used)]
mod tests {
    use super::*;
    #[test]
    fn shell_keeps_sessions_usage_and_servers_only() {
        let html = shell_html();
        for kept in [
            "data-sidebar-view=\"sessions\"",
            "data-sidebar-view=\"usage\"",
            "Consumos",
            "data-sheet=\"srv\"",
            "cs-srv-slot",
            "cs-feed",
            "cs-limits",
            "cs-credits",
            "Uso de tus cuentas",
        ] {
            assert!(html.contains(kept), "{kept}");
        }
        for gone in [
            "data-sidebar-view=\"files\"",
            "Archivos",
            "cs-explorer",
            "cs-more",
            "data-sheet=\"cmds\"",
            "data-sheet=\"chains\"",
            "cs-footer",
            "sec-terms",
            "cs-terms",
            "class=\"mini\"",
            "et-foot",
            "cs-search",
        ] {
            assert!(!html.contains(gone), "{gone}");
        }
    }
    #[test]
    fn removed_views_and_sheets_fall_back() {
        assert_eq!(view_name("usage"), "usage");
        assert_eq!(view_name("files"), "sessions");
        assert_eq!(view_name(""), "sessions");
        assert_eq!(sheet_name("srv"), "srv");
        assert_eq!(sheet_name("cmds"), "");
        assert_eq!(sheet_name("chains"), "");
    }
    #[test]
    fn quota_cards_never_link_to_the_retired_analytics_modal() {
        let html = limits_html(
            &json!([{"id":"claude:main","provider":"claude","cli":"Claude","alias":"main","week":20}]),
            "claude:other",
            &json!({"openId":"claude:main"}),
        );
        assert!(html.contains("data-limit-action=\"switch\""));
        assert!(!html.contains("analytics"));
        assert!(!html.contains("Analytics"));
    }
    #[test]
    fn the_big_number_is_the_week_and_every_model_gets_its_meter() {
        let a = json!({"id":"claude:main","provider":"claude","cli":"Claude","alias":"main","week":52,"h5":95,
            "model":{"n":"Fable","v":73},
            "models":[{"n":"Fable","v":73,"left":"3d"},{"n":"Opus","v":40,"left":"3d"}]});
        let limits = acc_limits(&a);
        let names: Vec<String> = limits.iter().map(|l| txt(at(l, "n"))).collect();
        assert_eq!(names, ["Semana", "Fable", "Opus", "5 horas"]);
        let (main, what) = main_limit(&limits).unwrap();
        assert_eq!((at(main, "u").as_f64(), what), (Some(52.), "semana"), "not the 95 % of the 5 h block");
        let html = limits_html(&json!([a]), "", &json!({}));
        assert!(html.contains("<b class=\"big \">52%</b><small class=\"big-n\">semana</small>"), "{html}");
        // An older answer without `models` still shows the tightest model.
        let old = acc_limits(&json!({"week":10,"model":{"n":"Fable","v":20}}));
        assert_eq!(old.iter().map(|l| txt(at(l, "n"))).collect::<Vec<_>>(), ["Semana", "Fable"]);
        // Codex Free: only a monthly limit, and it is the big number.
        let codex = acc_limits(&json!({"week":null,"month":{"n":"Mes","v":95,"left":"25d"}}));
        assert_eq!(main_limit(&codex).map(|(l, w)| (at(l, "u").as_f64(), w)), Some((Some(95.), "mes")));
        // No week and no month: the tightest, said as such.
        let agy = acc_limits(&json!({"h5":30,"models":[{"n":"Claude·GPT","v":10}]}));
        assert_eq!(main_limit(&agy).map(|(l, w)| (at(l, "u").as_f64(), w)), Some((Some(30.), "más alto")));
    }
    #[test]
    fn led_measurements_do_not_coerce_strings_or_invent_quotas() {
        assert!(acc_limits(&json!({"week":"90","h5":null})).is_empty());
        assert_eq!(
            acc_limits(&json!({"week":999}))
                .first()
                .unwrap()
                .get("u")
                .unwrap()
                .as_f64(),
            Some(100.)
        );
        let html = limits_html(
            &json!([{"id":"custom","provider":"custom","cli":"X","alias":"main","measured":{"tokens":-1,"costUsd":-1}}]),
            "",
            &json!({}),
        );
        assert!(!html.contains("NaN"));
        assert!(!html.contains("class=\"seg\""));
        assert!(html.contains("sin cuota"));
        assert_eq!(token_text(&json!(21600000)), "21.6M");
        assert_eq!(token_text(&json!(1000000000)), "1.0B");
        assert_eq!(token_text(&json!(1000)), "1.0K");
        assert_eq!(token_text(&json!(0)), "0");
    }
    #[test]
    fn switch_only_between_same_supported_provider_below_every_limit() {
        let account = json!({"id":"claude:main","provider":"claude","week":20,"model":{"v":99}});
        assert!(can_switch(&account, "claude:other"));
        assert!(!can_switch(&account, "claude:main"));
        assert!(!can_switch(&account, "codex:other"));
        assert!(!can_switch(
            &json!({"id":"claude:main","provider":"claude","week":20,"model":{"v":100}}),
            "claude:other"
        ));
        assert!(!can_switch(
            &json!({"id":"opencode:main","provider":"opencode","week":20}),
            "opencode:other"
        ));
        assert!(!can_switch(
            &json!({"id":"claude:main","provider":"claude","measured":{"tokens":200}}),
            "claude:other"
        ));
    }
}
