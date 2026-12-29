//! Contenido visible de un popup (`make_popup` de `bin/cc-notifyd`) calculado
//! sin GTK: textos (`TR` es/en), vista previa, «Ver TODO», icono de estado y
//! texto que se copia. `popup.rs` construye las ventanas a partir de esto.
use crate::markup::{Block, blocks, py_prefix, py_splitlines, py_strip};
use crate::notice::{Lang, Notice};
use crate::stack::{popup_key, valid_pane};
use crate::theme::{Tokens, kind_icon};

/// Claves de `TR` y los textos sueltos de `make_popup`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Text {
    WaitingTag,
    DoneTag,
    SeeAll,
    SeeLess,
    Copy,
    Copied,
    Open,
    CloseAll,
    CloseAllTip,
    ArrowTip,
    ProjectTip,
    CloseTip,
    ContextLimitTag,
    RestartCleanHandoff,
    TerminateHandoff,
    ExitAndCloseTerminal,
    ConfirmCloseTerminal,
    IgnoreThisPrompt,
    IgnoreThisPromptTip,
    HubApprovalTag,
    ApproveOnce,
    DenyAction,
    SkillProposalTag,
    ForgeSkill,
    DismissSkill,
    ActionErrorTag,
}

/// `tr(clave)` (y los literales `"…" if UI_LANG == "es" else "…"`).
pub fn tr(text: Text, lang: Lang) -> &'static str {
    let (es, en) = match text {
        Text::WaitingTag => ("espera tu respuesta", "waiting for your answer"),
        Text::DoneTag => ("listo", "done"),
        Text::SeeAll => ("… Ver TODO", "… View ALL"),
        Text::SeeLess => ("… Ver menos", "… View less"),
        Text::Copy => ("Copiar", "Copy"),
        Text::Copied => ("Copiado ✓", "Copied ✓"),
        Text::Open => ("Abrir", "Open"),
        Text::CloseAll => ("Cerrar todas · {n}", "Close all · {n}"),
        Text::CloseAllTip => (
            "Cierra todos los avisos de la pila (igual que la ✕ de cada uno)",
            "Closes every notice in the stack (same as each one's ✕)",
        ),
        Text::ArrowTip => ("Expandir / colapsar", "Expand / collapse"),
        Text::ProjectTip => ("Abrir la sesion", "Open the session"),
        Text::CloseTip => ("Cerrar (Esc)", "Close (Esc)"),
        Text::ContextLimitTag => ("sesión cara (≥200k)", "expensive session (≥200k)"),
        Text::RestartCleanHandoff => (
            "Reiniciar limpia con Handoff (0k)",
            "Restart clean with Handoff (0k)",
        ),
        Text::TerminateHandoff => ("Solo terminar con Handoff", "Terminate only with Handoff"),
        Text::ExitAndCloseTerminal => (
            "Terminar sesión y cerrar terminal",
            "End session & close terminal",
        ),
        Text::ConfirmCloseTerminal => (
            "¿Cerrar terminal? Confirmar",
            "Close terminal? Confirm",
        ),
        Text::IgnoreThisPrompt => ("Ignorar SOLO este prompt", "Ignore ONLY this prompt"),
        Text::IgnoreThisPromptTip => (
            "Volverá a salir en el siguiente prompt",
            "Will reappear on your next prompt",
        ),
        Text::HubApprovalTag => ("requiere aprobación", "needs approval"),
        Text::ApproveOnce => ("Aprobar 1 vez", "Approve once"),
        Text::DenyAction => ("Rechazar", "Deny"),
        Text::SkillProposalTag => ("nueva skill propuesta", "new skill proposal"),
        Text::ForgeSkill => ("Forjar skill", "Forge skill"),
        Text::DismissSkill => ("Archivar", "Archive"),
        Text::ActionErrorTag => ("acción no completada", "action not completed"),
    };
    match lang {
        Lang::Es => es,
        Lang::En => en,
    }
}

/// Etiqueta del botón «Ignorar SOLO este prompt» durante la cuenta regresiva anti-reflejo.
pub fn ignore_countdown_label(base: &str, remaining_secs: u32) -> String {
    if remaining_secs > 0 {
        format!("{base} ({remaining_secs}s)")
    } else {
        base.to_string()
    }
}

/// `tr("close_all").format(n=n)`.
pub fn close_all_label(n: usize, lang: Lang) -> String {
    tr(Text::CloseAll, lang).replace("{n}", &n.to_string())
}

/// Flecha de plegado (cerrado / abierto), cruz de cierre y viñeta de reserva del icono.
pub const ARROW_CLOSED: &str = "›";
pub const ARROW_OPEN: &str = "⌄";
pub const CLOSE_GLYPH: &str = "×";
pub const ICON_FALLBACK: &str = "•";
/// Lado del icono de estado, en píxeles.
pub const ICON_SIZE: i32 = 15;

/// El SVG del icono de estado ya tintado (`_icon_image`), o `None` si no hay
/// color utilizable o el archivo no se lee (el Python pinta entonces `•`).
pub fn icon_svg(icons_dir: &std::path::Path, model: &PopupModel) -> Option<Vec<u8>> {
    let color = model.icon_color.as_deref()?;
    let raw = std::fs::read(icons_dir.join(format!("{}.svg", model.icon))).ok()?;
    Some(crate::theme::recolor_svg(&raw, color))
}

/// Topes de la vista previa colapsada: 8 líneas con texto o más de 520 caracteres.
const PREVIEW_LINES: usize = 8;
const PREVIEW_CHARS: usize = 520;
/// Recorte del texto completo que se pinta en «Ver TODO» (`full[:16000]`).
pub const FULL_CHARS: usize = 16_000;

/// Lo que muestra un popup.
#[derive(Clone, Debug, PartialEq)]
pub struct PopupModel {
    /// Clave en `by_session`: un popup por agente (`sesión|pane`).
    pub key: String,
    pub session: String,
    /// El pane solo si cumple `PANE_RE`; si no, vacío.
    pub pane: String,
    pub kind: String,
    pub waiting: bool,
    pub context_limit: bool,
    pub hub_approval: bool,
    pub skill_proposal: bool,
    /// `false` en `context_limit`: sin botón `×`, sin Escape, excluido de «Cerrar todas».
    pub show_close_button: bool,
    pub title: String,
    pub event_id: String,
    pub severity: String,
    pub critical: bool,
    pub tokens: u64,
    pub threshold: u64,
    pub ignored_count: u32,
    pub cost_multiplier: f64,
    pub saturation_fraction: f64,
    pub ignore_cooldown_secs: u32,
    /// Icono de Lucide y su color; color `None` = viñeta `•` (como el Python).
    pub icon: &'static str,
    pub icon_color: Option<String>,
    pub kind_tip: &'static str,
    pub arrow_tip: &'static str,
    /// `project or session`.
    pub project: String,
    pub project_tip: &'static str,
    /// Primera línea con texto (la línea gris bajo el nombre).
    pub first_line: String,
    /// Vista previa renderizada (`build_full_widget(head_txt)`), si hay texto.
    pub preview: Option<Vec<Block>>,
    /// Texto que va al portapapeles con «Copiar» (`full or src`), si hay texto.
    pub copy: Option<String>,
    /// El texto completo de «Ver TODO», si difiere de la vista previa.
    pub see_all: Option<Vec<Block>>,
    pub copy_label: &'static str,
    pub copied_label: &'static str,
    pub see_all_label: &'static str,
    pub see_less_label: &'static str,
    pub open_label: &'static str,
    pub close_tip: &'static str,
    pub restart_handoff_label: &'static str,
    pub terminate_handoff_label: &'static str,
    pub exit_close_label: &'static str,
    pub confirm_close_label: &'static str,
    pub ignore_prompt_label: &'static str,
    pub ignore_prompt_tip: &'static str,
    pub approve_once_label: &'static str,
    pub deny_action_label: &'static str,
    pub forge_skill_label: &'static str,
    pub dismiss_skill_label: &'static str,
    /// Los «listo» se cierran solos a los 10 s; los «te espera» y «sesión cara», no.
    pub auto_close: bool,
}

/// `(texto or "")` y la `or` de Python sobre cadenas.
fn or<'a>(first: &'a str, second: &'a str) -> &'a str {
    if first.is_empty() { second } else { first }
}

/// Vista previa: líneas desde el principio hasta 8 con texto o más de 520 caracteres
/// (paridad exacta con `bin/cc-notifyd` para avisos clásicos).
fn preview_head(src: &str) -> String {
    let mut head = Vec::new();
    let mut chars = 0;
    let mut shown = 0;
    for line in py_splitlines(src) {
        head.push(line);
        chars += line.chars().count();
        if !py_strip(line).is_empty() {
            shown += 1;
        }
        if shown >= PREVIEW_LINES || chars > PREVIEW_CHARS {
            break;
        }
    }
    head.join("\n")
}

/// Variante acotada para aprobaciones/esperas: recorta líneas gigantes sin saltos
/// para que el popup no desborde el monitor; el texto completo sigue en «Ver TODO».
fn preview_head_bounded(src: &str) -> String {
    let mut head: Vec<String> = Vec::new();
    let mut chars = 0;
    let mut shown = 0;
    for line in py_splitlines(src) {
        let line_chars = line.chars().count();
        if chars + line_chars > PREVIEW_CHARS {
            let budget = PREVIEW_CHARS
                .saturating_sub(chars)
                .max(if head.is_empty() { PREVIEW_CHARS } else { 0 });
            if budget > 0 {
                let clipped: String = line.chars().take(budget).collect();
                head.push(format!("{clipped}…"));
            }
            break;
        }
        head.push(line.to_string());
        chars += line_chars;
        if !py_strip(line).is_empty() {
            shown += 1;
        }
        if shown >= PREVIEW_LINES {
            break;
        }
    }
    head.join("\n")
}

/// `make_popup(title, body, session, kind, project, options, full, expanded, pane)`
/// sin GTK. `tokens` es el tema vigente (solo da el color del icono).
pub fn popup_model(notice: &Notice, lang: Lang, tokens: &Tokens) -> PopupModel {
    let full = py_strip(&notice.full).to_string();
    let pane = if valid_pane(&notice.pane) {
        notice.pane.clone()
    } else {
        String::new()
    };
    let waiting = notice.kind == "waiting";
    let context_limit = notice.kind == "context_limit";
    let hub_approval = notice.kind == "hub_approval";
    let skill_proposal = notice.kind == "skill_proposal";
    // Un handoff o cierre pedido desde un popup que el tablero no completó: la causa
    // queda a la vista hasta que se cierre a mano (no es «listo» ni se cierra solo).
    let action_error = notice.kind == crate::actions::ACTION_ERROR_KIND;
    let critical = context_limit
        && (notice.severity == "critical"
            || notice.tokens >= 250_000
            || notice.ignored_count >= 2);
    let severity = if !context_limit {
        String::new()
    } else if critical {
        "critical".to_string()
    } else {
        "high".to_string()
    };
    let cost_multiplier = f64::from(notice.cost_multiplier_tenths.max(10)) / 10.0;
    let saturation_fraction = if notice.tokens > 0 {
        (notice.tokens as f64 / 250_000.0).clamp(0.0, 1.0)
    } else if context_limit {
        0.8
    } else {
        0.0
    };
    let (icon, icon_color) = kind_icon(&notice.kind, tokens);
    let text = or(&full, &notice.body);
    let first_line = py_splitlines(text)
        .into_iter()
        .map(py_strip)
        .find(|line| !line.is_empty())
        .unwrap_or_default()
        .to_string();
    let src = py_strip(text).to_string();
    let head = (!src.is_empty()).then(|| {
        if hub_approval || waiting || skill_proposal {
            preview_head_bounded(&src)
        } else {
            preview_head(&src)
        }
    });
    let head_txt = head.clone().unwrap_or_default();
    let see_all = (!full.is_empty() && full != py_strip(&head_txt))
        .then(|| blocks(py_prefix(&full, FULL_CHARS)));
    PopupModel {
        key: if hub_approval && !notice.event_id.is_empty() {
            format!("hub|{}", notice.event_id)
        } else if skill_proposal && !notice.event_id.is_empty() {
            format!("skill|{}", notice.event_id)
        } else {
            popup_key(&notice.session, &pane)
        },
        session: notice.session.clone(),
        pane,
        kind: notice.kind.clone(),
        waiting,
        context_limit,
        hub_approval,
        skill_proposal,
        show_close_button: !context_limit,
        title: strip_context_emojis(&notice.title),
        event_id: notice.event_id.clone(),
        severity,
        critical,
        tokens: notice.tokens,
        threshold: if notice.threshold > 0 {
            notice.threshold
        } else {
            200_000
        },
        ignored_count: notice.ignored_count,
        cost_multiplier,
        saturation_fraction,
        ignore_cooldown_secs: notice.ignore_cooldown_secs.max(1),
        icon,
        icon_color,
        kind_tip: tr(
            if action_error {
                Text::ActionErrorTag
            } else if hub_approval {
                Text::HubApprovalTag
            } else if skill_proposal {
                Text::SkillProposalTag
            } else if context_limit {
                Text::ContextLimitTag
            } else if waiting {
                Text::WaitingTag
            } else {
                Text::DoneTag
            },
            lang,
        ),
        arrow_tip: tr(Text::ArrowTip, lang),
        project: or(&notice.project, &notice.session).to_string(),
        project_tip: tr(Text::ProjectTip, lang),
        first_line,
        preview: head.as_deref().map(blocks),
        copy: (!src.is_empty()).then(|| or(&full, &src).to_string()),
        see_all,
        copy_label: tr(Text::Copy, lang),
        copied_label: tr(Text::Copied, lang),
        see_all_label: tr(Text::SeeAll, lang),
        see_less_label: tr(Text::SeeLess, lang),
        open_label: tr(Text::Open, lang),
        close_tip: tr(Text::CloseTip, lang),
        restart_handoff_label: tr(Text::RestartCleanHandoff, lang),
        terminate_handoff_label: tr(Text::TerminateHandoff, lang),
        exit_close_label: tr(Text::ExitAndCloseTerminal, lang),
        confirm_close_label: tr(Text::ConfirmCloseTerminal, lang),
        ignore_prompt_label: tr(Text::IgnoreThisPrompt, lang),
        ignore_prompt_tip: tr(Text::IgnoreThisPromptTip, lang),
        approve_once_label: tr(Text::ApproveOnce, lang),
        deny_action_label: tr(Text::DenyAction, lang),
        forge_skill_label: tr(Text::ForgeSkill, lang),
        dismiss_skill_label: tr(Text::DismissSkill, lang),
        auto_close: !waiting && !context_limit && !hub_approval && !skill_proposal && !action_error,
    }
}

/// Strips legacy alert emojis (`⚠`, `🔴`, `⚡`, `✅`) so popup titles remain strictly emoji-free.
fn strip_context_emojis(s: &str) -> String {
    let cleaned = s.replace(['⚠', '🔴', '⚡', '✅'], "");
    cleaned.split_whitespace().collect::<Vec<_>>().join(" ")
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::theme::tokens;
    use serde_json::json;

    #[test]
    fn a_failed_action_stays_visible_with_its_literal_cause() {
        let notice = Notice {
            title: "Handoff no completado".into(),
            body: "El agente no cerró tras SIGKILL".into(),
            full: "El agente no cerró tras SIGKILL".into(),
            session: "term-r54".into(),
            pane: "%127".into(),
            kind: crate::actions::ACTION_ERROR_KIND.into(),
            ..Notice::default()
        };
        let tk = tokens(&json!({}), &json!("noche")).unwrap();
        let model = popup_model(&notice, Lang::Es, &tk);
        assert!(!model.auto_close, "the cause stays until closed by hand");
        assert!(model.show_close_button);
        assert!(!model.waiting && !model.context_limit, "the sweep and the handoff buttons skip it");
        assert_eq!(model.key, "term-r54|%127");
        assert_eq!(model.first_line, "El agente no cerró tras SIGKILL");
        assert_eq!(model.kind_tip, "acción no completada");
        assert_eq!(model.icon, "bell", "never the «listo» check");
        let waiting = popup_model(&Notice { kind: "waiting".into(), ..notice.clone() }, Lang::Es, &tk);
        assert!(model.icon_color.is_some());
        assert_ne!(model.icon_color, waiting.icon_color, "the theme's error colour, not the waiting amber");
    }

    #[test]
    fn context_limit_popup_model_is_sticky_without_close_button_and_with_cooldown() {
        let notice = Notice::from_payload(&json!({
            "title": "SESIÓN QUEMANDO CUOTA · 215k tokens",
            "body": "Demo (opus) reenvía 215k tokens en cada turno (~2.2× más caro). Haz Handoff ahora.",
            "session": "demo",
            "kind": "context_limit",
            "project": "Demo",
            "pane": "%12",
            "eventId": "ctx-demo-%12-p2",
            "severity": "high",
            "tokens": 215000,
            "threshold": 200000,
            "ignoredCount": 1,
            "costMultiplier": 2.2,
            "ignoreCooldownSecs": 3,
        }))
        .unwrap();
        let tk = tokens(&json!({}), &json!("noche")).unwrap();
        let m = popup_model(&notice, Lang::Es, &tk);
        assert!(m.context_limit);
        assert!(!m.auto_close, "context_limit popup must be sticky");
        assert!(!m.show_close_button, "context_limit must NOT have a close × button");
        assert!(!m.critical);
        assert_eq!(m.ignored_count, 1);
        assert_eq!(m.ignore_cooldown_secs, 3);
        assert_eq!(m.event_id, "ctx-demo-%12-p2");
        assert_eq!(m.restart_handoff_label, "Reiniciar limpia con Handoff (0k)");
        assert_eq!(m.terminate_handoff_label, "Solo terminar con Handoff");
        assert_eq!(m.exit_close_label, "Terminar sesión y cerrar terminal");
        assert_eq!(m.confirm_close_label, "¿Cerrar terminal? Confirmar");
        assert_eq!(m.ignore_prompt_label, "Ignorar SOLO este prompt");
        for txt in [
            m.title.as_str(),
            m.restart_handoff_label,
            m.terminate_handoff_label,
            m.exit_close_label,
            m.confirm_close_label,
            m.ignore_prompt_label,
        ] {
            for emoji in ["⚡", "⚠", "🔴", "✅"] {
                assert!(!txt.contains(emoji), "unexpected emoji in {txt:?}");
            }
        }
        assert_eq!(
            ignore_countdown_label(m.ignore_prompt_label, 3),
            "Ignorar SOLO este prompt (3s)"
        );
        assert_eq!(
            ignore_countdown_label(m.ignore_prompt_label, 0),
            "Ignorar SOLO este prompt"
        );
        assert_eq!(m.key, "demo|%12");

        // Escalation to critical at >=250k or ignoredCount >= 2 (legacy emojis stripped)
        let crit = Notice::from_payload(&json!({
            "title": "🔴 COSTO CRÍTICO · 260k tokens (ignorado 2 veces)",
            "body": "Demo reenvía 260k tokens.",
            "session": "demo",
            "kind": "context_limit",
            "project": "Demo",
            "pane": "%12",
            "tokens": 260000,
            "ignoredCount": 2,
        }))
        .unwrap();
        let mc = popup_model(&crit, Lang::Es, &tk);
        assert!(mc.critical);
        assert_eq!(mc.severity, "critical");
        assert_eq!(mc.title, "COSTO CRÍTICO · 260k tokens (ignorado 2 veces)");
        assert!((mc.saturation_fraction - 1.0).abs() < 1e-6);
    }

    #[test]
    fn hub_approval_popup_model_is_sticky_with_unique_key_and_labels() {
        let notice = Notice::from_payload(&json!({
            "title": "Autorizar whatsapp/send_message",
            "body": "Acción: whatsapp/send_message\nPara: +15550100123\nMensaje: Mensaje de prueba",
            "session": "",
            "kind": "hub_approval",
            "project": "MCP · whatsapp",
            "eventId": "ha-1234-abcd",
        }))
        .unwrap();
        let tk = tokens(&json!({}), &json!("noche")).unwrap();
        let m = popup_model(&notice, Lang::Es, &tk);
        assert!(m.hub_approval);
        assert!(!m.context_limit);
        assert!(!m.auto_close, "hub_approval must stay open until user decides");
        assert!(m.show_close_button);
        assert_eq!(m.key, "hub|ha-1234-abcd");
        assert_eq!(m.event_id, "ha-1234-abcd");
        assert_eq!(m.approve_once_label, "Aprobar 1 vez");
        assert_eq!(m.deny_action_label, "Rechazar");
        assert_eq!(m.kind_tip, "requiere aprobación");
        assert_eq!(m.icon, "bell", "hub_approval should use waiting bell icon, not green done check");
    }

    #[test]
    fn preview_head_caps_giant_single_line_command_and_enables_see_all() {
        let giant = format!("ssh root@host {}", "a".repeat(1200));
        let notice = Notice::from_payload(&json!({
            "title": "Aprobación MCP · bash",
            "body": giant,
            "full": giant,
            "kind": "hub_approval",
            "project": "MCP · bash",
            "eventId": "ha-giant-1",
        }))
        .unwrap();
        let tk = tokens(&json!({}), &json!("noche")).unwrap();
        let m = popup_model(&notice, Lang::Es, &tk);
        let head = preview_head_bounded(&giant);
        assert!(head.chars().count() <= PREVIEW_CHARS + 1, "head too long: {}", head.chars().count());
        assert!(head.ends_with('…'));
        assert!(m.see_all.is_some(), "full giant command must remain available via Ver TODO");
    }
}
