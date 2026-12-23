//! Chat view over the terminal area: the session's agent transcript as a conversation,
//! and ‹ › / swipe to move between sessions.
//! The session header (‹ name ›) and the bottom bar (keys + composer) live outside the
//! view and serve both modes: in the terminal the page inside the frame hides its own bar
//! (`dock`) and the keys and actions are forwarded to it.
//! One 1 s timer; it fetches only while the view is visible and the page is shown, and
//! the server answers `unchanged` when the transcript did not move.
//! «Ponerse al día» (the deck key beside the chat's, like the APK): a queue of the
//! splits that wait or finished, walked with ‹ › and swipe; sending or answering moves on.
#[cfg(target_arch = "wasm32")]
pub use web::{install, on_tab_switch, tab_agent, tab_detail, tab_pane};

#[cfg(target_arch = "wasm32")]
mod web {
use super::{CatchCard, PaneRow, Verdict, chip_tooltip, pane_word, pill_text, ext_harness, ask_drawn, ask_html, ask_signature, catch_bar, catch_next, catch_up_deck, choose, cut, fallback_id, hub_approval_html, mcp_short_summary, md_style_select_html, normalize_md_style, pane_label, pane_number, remaining, restore, split_label, split_tabs_html, swipe, verdict, working, MD_STYLE_KEY};
use comandos_web_view::escape::text as esc;
use comandos_web_view::session_feed as sf_view;
use crate::components::session_feed as sf;
use crate::components::web_support::*;
use comandos_web_dom::port::*;
use serde_json::json;
use std::{
    cell::{Cell, RefCell},
    rc::Rc,
};
use wasm_bindgen::{JsCast, JsValue};
use wasm_bindgen_futures::spawn_local;

const STORE: &str = "comandos.viewMode";
/// A transcript request older than this no longer blocks the next refresh.
const STUCK_MS: f64 = 15000.;
const BUBBLE: &str = r#"<svg width="18" height="18" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M21 12a8 8 0 0 1-11.6 7.1L4 20l1-4.6A8 8 0 1 1 21 12Z"/></svg>"#;
const DECK: &str = r#"<svg width="19" height="19" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M7 3h10"/><path d="M5 7h14"/><rect x="3" y="11" width="18" height="10" rx="2"/></svg>"#;
const TERM: &str = r#"<svg width="18" height="18" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="m5 8 4 4-4 4M12 17h7"/></svg>"#;

#[derive(Default)]
struct Chat {
    on: Cell<bool>,
    session: RefCell<String>,
    token: RefCell<String>,
    /// When the transcript request in flight started (0: none). One that never answers
    /// stops blocking the refresh after `STUCK_MS`.
    busy: Cell<f64>,
    ticks: Cell<u32>,
    swipe: Cell<Option<(f64, f64)>>,
    /// Older messages are folded behind a button until asked for.
    expanded: Cell<bool>,
    /// The transcript as last received (role, server-rendered HTML), and the slice drawn
    /// into `.cv-list` (one child each): a refresh rewrites only the tail that changed.
    messages: RefCell<Vec<(String, String)>>,
    shown: RefCell<Vec<(String, String)>>,
    age: Cell<f64>,
    /// Session whose name the header shows.
    titled: RefCell<String>,
    /// Chips drawn in the dock (unchanged rows skip the DOM).
    chips: RefCell<String>,
    /// `session|pane` → (when, MCP/skills summary) for the account chip, as the
    /// terminal's pane header reads it (`/pane-extensions … summary=1`).
    ext: RefCell<std::collections::HashMap<String, (f64, serde_json::Value)>>,
    ext_busy: RefCell<std::collections::HashSet<String>>,
    /// `session|pane` last focused in the terminal frame for this phone.
    synced: RefCell<String>,
    /// The bubble being edited in place (only here; the agent never sees it). While it is
    /// open the refresh does not touch the list (`paused`) and draws once it closes.
    editing: RefCell<Option<JsValue>>,
    dirty: Cell<bool>,
    paused: Cell<bool>,
    /// A message is on its way: a second tap must not send it (or an Enter) again.
    sending: Cell<bool>,
    /// Signature of the permission prompt drawn under the messages (empty: none).
    ask: RefCell<String>,
    /// What the drawn card shows ([`ask_drawn`]): the menu plus its cursor.
    ask_drawn: RefCell<String>,
    /// An answer to it is on its way.
    answering: Cell<bool>,
    /// Active MCP hub approval id drawn under the messages (empty: none).
    hub_id: RefCell<String>,
    /// A hub approval decision is in flight.
    hub_busy: Cell<bool>,
    /// The pane the drawn menu is on (the transcript's).
    ask_pane: RefCell<String>,
    /// «Type something» as it is written on the card: the pending fill (a
    /// `setTimeout` id; 0: none), one on its way, and the text to fill after it.
    fill_timer: Cell<i32>,
    filling: Cell<bool>,
    fill_next: RefCell<Option<(usize, String)>>,
    /// The answer on its way ticks a multiple choice: catching up stays on this split.
    stay: Cell<bool>,
    /// «Ponerse al día»: the splits to go through (empty: off), the one shown, and the
    /// pending move to the next one (a `setTimeout` id; 0: none).
    deck: RefCell<Vec<CatchCard>>,
    at: Cell<usize>,
    advance: Cell<i32>,
    /// 2B unified right-side chip popover state.
    guard_open: Cell<bool>,
    guard_armed: Cell<bool>,
    guard_arm_timer: Cell<i32>,
    guard_busy: Cell<bool>,
    guard_force_handoff: RefCell<Option<(String, String, f64)>>,
    guard_status: RefCell<Option<(String, bool)>>,
    guard_status_timer: Cell<i32>,
    /// Last rendered HTML for the C · Pestañas header slots (avoids DOM churn).
    tabs_html: RefCell<String>,
    chip_html: RefCell<String>,
    pop_html: RefCell<String>,
}
/// Shared by chat and terminal: C · Pestañas header (split tabs + sub-bar with session/model & 2B chip)
/// above, keys and composer below.
const BARS: &str = r#"<header id="cv-head" class="cv-head"><div class="cv-tabs-row" role="tablist" aria-label="Panes de la sesión" hidden></div><div class="cv-sub"><div class="cv-sub-l"><button type="button" class="cv-nav-btn" data-cv="prev" aria-label="Sesión anterior" title="Sesión anterior">‹</button><button type="button" class="cv-nav-btn" data-cv="next" aria-label="Sesión siguiente" title="Sesión siguiente">›</button><b class="cv-sess-name"></b><span class="cv-vsep" aria-hidden="true"></span><span class="cv-meta"></span></div><div class="cv-sub-r"><span class="cv-style-slot"></span><span class="cv-chip-slot"></span></div></div><div class="cv-pop-host" hidden></div></header><div id="cv-dock"><div class="cv-queue" role="group" aria-label="Ponerse al día" hidden><button type="button" class="cv-q-prev" data-cv="prev" title="Split anterior" aria-label="Split anterior">‹</button><div class="cv-q-at"><b></b><span></span></div><button type="button" class="cv-q-next" data-cv="next">Siguiente ›</button></div><div class="cv-panes" role="toolbar" aria-label="Panes de la sesión" hidden></div><div class="cv-keys" role="toolbar" aria-label="Teclas y herramientas de la terminal"><button type="button" class="hot" data-key="escape">Esc</button><button type="button" class="hot" data-key="ctrlc" title="Interrumpir (Ctrl+C)" aria-label="Enviar Ctrl+C">Ctrl+C</button><button type="button" data-action="mode">Seleccionar</button><button type="button" data-action="panes">Paneles</button><button type="button" data-key="backspace" title="Borrar un carácter (Backspace)" aria-label="Borrar un carácter en la terminal">⌫</button><button type="button" data-action="history">Historial</button><button type="button" data-action="copy">Copiar</button><button type="button" data-action="paste">Pegar</button><button type="button" data-action="keyboard" title="Escribir directo en la terminal">Teclado directo</button><button type="button" data-action="ctrl">Ctrl</button><button type="button" data-key="tab">Tab</button><button type="button" data-key="left" aria-label="Izquierda" title="Izquierda"><svg aria-hidden="true" viewBox="0 0 24 24"><path d="m15 18-6-6 6-6"/></svg></button><button type="button" data-key="up" aria-label="Arriba" title="Arriba"><svg aria-hidden="true" viewBox="0 0 24 24"><path d="m18 15-6-6-6 6"/></svg></button><button type="button" data-key="down" aria-label="Abajo" title="Abajo"><svg aria-hidden="true" viewBox="0 0 24 24"><path d="m6 9 6 6 6-6"/></svg></button><button type="button" data-key="right" aria-label="Derecha" title="Derecha"><svg aria-hidden="true" viewBox="0 0 24 24"><path d="m9 18 6-6-6-6"/></svg></button><button type="button" data-cv-key="1">1</button><button type="button" data-cv-key="2">2</button></div><form class="cv-compose"><textarea rows="1" aria-label="Mensaje para la sesión" placeholder="Escribe a la sesión…"></textarea><button type="submit" aria-label="Enviar (vacío: Enter)" title="Enviar; vacío envía Enter"><svg width="20" height="20" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M5 12h14M13 6l6 6-6 6"/></svg></button></form></div>"#;
const SKELETON: &str = "<div class=\"cv-skel\" role=\"status\" aria-label=\"Cargando conversación\"><div class=\"cv-load-bar\"><i></i></div><i></i><i></i><i></i></div>";

fn text(v: &JsValue) -> String {
    v.as_string().unwrap_or_default()
}
fn el() -> JsValue {
    id("chat-view")
}
fn tabs() -> Vec<String> {
    all(&id("tabbar"), ".apptab")
        .iter()
        .map(|t| text(&get(t, "_target")))
        .filter(|t| t.starts_with("term:"))
        .collect()
}
/// The dock's «Teclado directo» key mirrors the active terminal's own (same origin):
/// pressed while keys typed over the terminal go straight to it.
fn direct_keyboard() -> bool {
    get(&get(&frame(), "contentWindow"), "__comandosKeyboardDirect") == JsValue::TRUE
}
fn keyboard_key() {
    let key = query(&id("cv-dock"), "[data-action='keyboard']");
    let direct = direct_keyboard();
    attr(&key, "aria-pressed", if direct { "true" } else { "false" });
    attr(&key, "title", if direct { "Teclado directo activo: lo que tecleas va a la terminal. Tócalo para escribir en el cuadro de mensaje" } else { "Escribir directo en la terminal" });
}
/// The active session's terminal frame (null when none is open).
fn frame() -> JsValue {
    let active = global("activeTerm");
    if !truthy(&active) {
        return JsValue::NULL;
    }
    get(&call(&global("openTerms"), "get", &[active]).unwrap_or(JsValue::NULL), "frame")
}
fn post(frame: &JsValue, message: serde_json::Value) -> bool {
    let window = get(frame, "contentWindow");
    truthy(&window)
        && from_json(&message)
            .and_then(|m| call(&window, "postMessage", &[m, get(&global("location"), "origin")]))
            .is_ok()
}
fn toolbar(term: serde_json::Value) -> bool {
    post(&frame(), json!({"source":"comandos","type":"toolbar","term":term}))
}
const DOCK: &str = r#"{"source":"comandos","type":"dock","on":true}"#;
fn dock_all() {
    let frames = invoke(&get(&global("Array"), "from"), &[call(&global("openTerms"), "values", &[]).unwrap_or(JsValue::NULL)])
        .unwrap_or(JsValue::NULL);
    for i in 0..number(&get(&frames, "length")) as u32 {
        let _ = post(&get(&get(&frames, &i.to_string()), "frame"), serde_json::from_str(DOCK).unwrap_or_default());
    }
}
/// Whether `source` (a message's window) is one of the open session terminals.
fn is_session_frame(source: &JsValue) -> bool {
    let frames = invoke(&get(&global("Array"), "from"), &[call(&global("openTerms"), "values", &[]).unwrap_or(JsValue::NULL)])
        .unwrap_or(JsValue::NULL);
    (0..number(&get(&frames, "length")) as u32)
        .any(|i| get(&get(&get(&frames, &i.to_string()), "frame"), "contentWindow") == *source)
}
/// The live panes of a session, in tmux order (`/states` rows, polled by the page).
fn rows(session: &str) -> Vec<PaneRow> {
    let state = invoke(&global("__comandosState"), &[]).unwrap_or_else(|_| global("S"));
    let list = get(&state, "list");
    let mut out: Vec<PaneRow> = Vec::new();
    for i in 0..number(&get(&list, "length")) as u32 {
        let it = get(&list, &i.to_string());
        let pane = text(&get(&it, "pane"));
        if text(&get(&it, "session")) != session
            || pane.is_empty()
            || !truthy(&get(&it, "alive"))
            || out.iter().any(|r| r.pane == pane)
        {
            continue;
        }
        out.push(PaneRow {
            pane,
            agent: text(&get(&it, "agent")),
            model: text(&get(&it, "model")),
            status: text(&get(&it, "status")),
            active: truthy(&get(&it, "paneActive")),
            title: text(&get(&it, "agentTitle")),
            account: text(&get(&it, "account")),
        });
    }
    out.sort_by_key(|r| pane_number(&r.pane));
    out
}
fn saved(session: &str) -> String {
    comandos_web_dom::storage::get(&format!("comandos.pane.{session}")).unwrap_or_default()
}
fn save(session: &str, pane: &str) {
    if saved(session) == pane {
        return;
    }
    let _ = comandos_web_dom::storage::set(&format!("comandos.pane.{session}"), pane);
    // The tab names the split this device writes to: redraw it now, not at the next poll.
    let _ = invoke(&global("renderTabbar"), &[]);
    sf::notify_pane_changed();
}
/// «2 · Claude · opus-5.5» for a session's tab on a remote dashboard: the split this
/// device writes to (`None` on the desktop app, which has no chat view, or without agent).
pub fn tab_detail(session: &str) -> Option<String> {
    if !truthy(&el()) {
        return None;
    }
    let rows = rows(session);
    if rows.is_empty() {
        return None;
    }
    split_label(&rows, &choose(&rows, &saved(session)).0)
}
/// The split a remote tab names ([tab_detail]); `None` where tabs show every split.
pub fn tab_pane(session: &str) -> Option<String> {
    if !truthy(&el()) {
        return None;
    }
    let rows = rows(session);
    if rows.is_empty() {
        return None;
    }
    Some(choose(&rows, &saved(session)).0)
}
/// The tool a session's tab shows: its chosen split's, or its first agent's. Empty
/// for a terminal. Works on the desktop too (it only reads the state).
pub fn tab_agent(session: &str) -> String {
    let rows = rows(session);
    let chosen = choose(&rows, &saved(session)).0;
    rows.iter()
        .find(|r| r.pane == chosen && !r.agent.is_empty())
        .or_else(|| rows.iter().find(|r| !r.agent.is_empty()))
        .map(|r| r.agent.clone())
        .unwrap_or_default()
}
fn closest(node: &JsValue, selector: &str) -> JsValue {
    if !truthy(node) {
        return JsValue::NULL;
    }
    call(node, "closest", &[selector.into()]).unwrap_or(JsValue::NULL)
}
/// Text is selected (a long press on the phone): gestures must not move away from it.
fn selecting() -> bool {
    let sel = call(&js_sys::global(), "getSelection", &[]).unwrap_or(JsValue::NULL);
    truthy(&sel) && !truthy(&get(&sel, "isCollapsed"))
}
/// The draft grows with its text up to about six lines (CSS caps it), where
/// `field-sizing` does not do it already (Safari).
fn grow(area: &JsValue) {
    let native = call(&global("CSS"), "supports", &["field-sizing".into(), "content".into()]).is_ok_and(|v| truthy(&v));
    if native || !truthy(area) {
        return;
    }
    style(area, "height", "auto");
    style(area, "height", &format!("{}px", number(&get(area, "scrollHeight")) + 2.));
}
/// «Copiado ✓» on the button for a moment.
fn flash(button: &JsValue) {
    classes(button, "ok", true);
    let b = button.clone();
    later(function(move |_| {
        classes(&b, "ok", false);
        Ok(JsValue::UNDEFINED)
    }), 1600.);
}
fn failed() {
    toast("No se pudo copiar; mantén presionado el texto para seleccionarlo");
}
/// The async clipboard, only where the browser offers it (HTTPS or localhost).
fn clipboard() -> Option<JsValue> {
    let clip = get(&global("navigator"), "clipboard");
    (truthy(&global("isSecureContext")) && truthy(&clip)).then_some(clip)
}
fn construct(name: &str, args: &[JsValue]) -> Option<JsValue> {
    use wasm_bindgen::JsCast;
    let ctor = global(name).dyn_into::<js_sys::Function>().ok()?;
    js_sys::Reflect::construct(&ctor, &args.iter().cloned().collect::<js_sys::Array>()).ok()
}
fn blob(body: &str, kind: &str) -> Option<JsValue> {
    let options = object();
    set(&options, "type", &kind.into()).ok()?;
    construct("Blob", &[js_sys::Array::of1(&body.into()).into(), options])
}
/// Copies through a hidden field, inside the tap itself (works without HTTPS).
fn field_copy(value: &str) -> bool {
    let Ok(field) = call(&doc(), "createElement", &["textarea".into()]) else { return false };
    let _ = set(&field, "value", &value.into());
    attr(&field, "readonly", "");
    for (k, v) in [("position", "fixed"), ("top", "0"), ("left", "-9999px"), ("opacity", "0"), ("font-size", "16px")] {
        style(&field, k, v);
    }
    let _ = call(&get(&doc(), "body"), "appendChild", std::slice::from_ref(&field));
    let _ = call(&field, "select", &[]);
    let _ = call(&field, "setSelectionRange", &[0.into(), 1_000_000.into()]);
    let ok = call(&doc(), "execCommand", &["copy".into()]).is_ok_and(|v| truthy(&v));
    let _ = call(&field, "remove", &[]);
    ok
}
/// Selects a node and copies it: the browser puts both the formatted and the plain text.
fn selection_copy(node: &JsValue) -> bool {
    let (Ok(sel), Ok(range)) = (call(&js_sys::global(), "getSelection", &[]), call(&doc(), "createRange", &[])) else { return false };
    if call(&range, "selectNodeContents", std::slice::from_ref(node)).is_err() {
        return false;
    }
    let _ = call(&sel, "removeAllRanges", &[]);
    let _ = call(&sel, "addRange", &[range]);
    let ok = call(&doc(), "execCommand", &["copy".into()]).is_ok_and(|v| truthy(&v));
    let _ = call(&sel, "removeAllRanges", &[]);
    ok
}
/// Exact text (a code block).
fn copy_plain(value: String, button: JsValue) {
    if let Some(clip) = clipboard()
        && let Ok(pending) = call(&clip, "writeText", &[value.as_str().into()])
    {
        spawn_local(async move {
            if wait(Ok(pending)).await.is_ok() || field_copy(&value) {
                flash(&button);
            } else {
                failed();
            }
        });
        return;
    }
    if field_copy(&value) { flash(&button) } else { failed() }
}
/// A bubble with its formatting (HTML) plus clean text, for WhatsApp, Docs or a mail.
fn copy_rich(body: &JsValue, button: JsValue) {
    if !truthy(body) {
        return;
    }
    let copy = call(body, "cloneNode", &[true.into()]).unwrap_or(JsValue::NULL);
    for chrome in all(&copy, ".cv-copy-bar,.cv-code-head,.cv-tbl-head,.cv-acts,.cv-tsum") {
        let _ = call(&chrome, "remove", &[]);
    }
    let _ = call(&copy, "removeAttribute", &["contenteditable".into()]);
    let plain = text(&get(&copy, "innerText")).trim().to_owned();
    let html = format!("<meta charset=\"utf-8\"><div>{}</div>", text(&get(&copy, "innerHTML")));
    let item = (|| {
        let parts = object();
        set(&parts, "text/html", &blob(&html, "text/html")?).ok()?;
        set(&parts, "text/plain", &blob(&plain, "text/plain")?).ok()?;
        construct("ClipboardItem", &[parts])
    })();
    if let (Some(clip), Some(item)) = (clipboard(), item)
        && let Ok(pending) = call(&clip, "write", &[js_sys::Array::of1(&item).into()])
    {
        spawn_local(async move {
            if wait(Ok(pending)).await.is_ok() {
                flash(&button);
                return;
            }
            let ok = match call(&get(&global("navigator"), "clipboard"), "writeText", &[plain.as_str().into()]) {
                Ok(p) => wait(Ok(p)).await.is_ok(),
                Err(_) => false,
            };
            if ok { flash(&button) } else { failed() }
        });
        return;
    }
    if selection_copy(body) || field_copy(&plain) { flash(&button) } else { failed() }
}
fn step(delta: i32) {
    let list = tabs();
    if list.is_empty() {
        return;
    }
    let current = format!("term:{}", text(&global("activeTerm")));
    let at = list.iter().position(|t| *t == current).unwrap_or(0) as i32;
    let next = (at + delta).rem_euclid(list.len() as i32) as usize;
    let _ = invoke(&global("showView"), &[list[next].as_str().into(), true.into()]);
}

impl Chat {
    /// The pane this phone writes to and reads as chat (empty: let the server pick).
    fn target(&self, session: &str) -> (String, Vec<PaneRow>) {
        let rows = rows(session);
        let before = saved(session);
        let (pane, closed) = choose(&rows, &before);
        if closed {
            let name = rows.iter().find(|r| r.pane == pane).map(pane_label).unwrap_or_default();
            toast(&format!("El pane que veías se cerró; ahora estás en {name}"));
        }
        if !rows.is_empty() && pane != before {
            save(session, &pane);
        }
        (pane, rows)
    }
    /// Big chips above the keys (every pane, one alone too: its title and account) and the composer naming its target.
    /// Fetches the MCP/skills summary of each agent pane at most every 10 minutes.
    fn want_ext(self: &Rc<Self>, session: &str, rows: &[PaneRow]) {
        let now = js_sys::Date::now();
        for r in rows.iter().filter(|r| ext_harness(&r.agent)) {
            let key = format!("{session}|{}", r.pane);
            if self.ext.borrow().get(&key).is_some_and(|(at, _)| now - at < 600_000.)
                || !self.ext_busy.borrow_mut().insert(key.clone())
            {
                continue;
            }
            let enc = |v: &str| text(&invoke(&global("encodeURIComponent"), &[v.into()]).unwrap_or(JsValue::NULL));
            let path = format!(
                "/pane-extensions?session={}&pane={}&harness={}&account={}&summary=1",
                enc(session),
                enc(&r.pane),
                enc(&r.agent),
                enc(&r.account)
            );
            let me = self.clone();
            spawn_local(async move {
                let reply = request("GET", &path, JsValue::UNDEFINED).await;
                me.ext_busy.borrow_mut().remove(&key);
                let data = reply
                    .ok()
                    .filter(|r| number(&get(r, "status")) < 300.)
                    .map(|r| to_json(&get(&r, "body")))
                    .filter(|v| v["ok"] == true)
                    .unwrap_or(serde_json::Value::Null);
                me.ext.borrow_mut().insert(key, (js_sys::Date::now(), data));
                let active = text(&global("activeTerm"));
                if !active.is_empty() {
                    let (p, rows) = me.target(&active);
                    me.paint_guard_chip(&active, &p, &rows);
                }
            });
        }
    }
    fn chips(&self, session: &str, pane: &str, rows: &[PaneRow]) {
        let split = rows.len() > 1;
        // Pills only in a split: a lone pane is the session itself, named in the header.
        let html: String = rows
            .iter()
            .filter(|_| split)
            .enumerate()
            .map(|(i, r)| {
                let on = r.pane == pane;
                format!(
                    "<span class=\"cv-pane-wrap{}\"><button type=\"button\" class=\"cv-pane\" data-cv-pane=\"{}\" aria-pressed=\"{on}\" title=\"{}\"><i class=\"{}\"></i><b>{}</b>{}{}</button><button type=\"button\" class=\"cv-pane-x\" data-cv-close-pane=\"{}\" title=\"Cerrar split\" aria-label=\"Cerrar split\">×</button></span>",
                    if on { " on" } else { "" },
                    esc(&r.pane),
                    esc(&chip_tooltip(r)),
                    esc(&r.status),
                    i + 1,
                    comandos_web_view::command_sidebar::logo_mark(&r.agent),
                    pill_text(r),
                    esc(&r.pane),
                )
            })
            .collect();
        // C · Pestañas top row: split tabs live at the top of #cv-head.
        let tabs = split_tabs_html(rows, pane);
        if *self.tabs_html.borrow() != tabs {
            let row_el = query(&id("cv-head"), ".cv-tabs-row");
            if truthy(&row_el) {
                let _ = set(&row_el, "innerHTML", &tabs.clone().into());
                let _ = set(&row_el, "hidden", &tabs.is_empty().into());
            }
            self.tabs_html.replace(tabs);
        }
        // 2B unified right-side chip + optional popover inside #cv-head.
        self.paint_guard_chip(session, pane, rows);
        // Wide screens have no chips: the placeholder alone names the split it writes to.
        let target = rows
            .iter()
            .position(|r| r.pane == pane)
            .filter(|_| split)
            .map(|i| format!("Escribe a {} · {}…", i + 1, pane_word(&rows[i])))
            .unwrap_or_else(|| "Escribe a la sesión…".into());
        let memo = format!("{html}\u{0}{target}");
        if *self.chips.borrow() == memo {
            return;
        }
        let host = query(&id("cv-dock"), ".cv-panes");
        let _ = set(&host, "innerHTML", &html.clone().into());
        let _ = set(&host, "hidden", &html.is_empty().into());
        attr(&query(&id("cv-dock"), "textarea"), "placeholder", &target);
        self.chips.replace(memo);
    }
    fn paint_guard_chip(&self, session: &str, pane: &str, rows: &[PaneRow]) {
        let active_row = rows
            .iter()
            .find(|r| r.pane == pane)
            .or_else(|| rows.first());
        let g = sf::guard_health(session, (!pane.is_empty()).then_some(pane));
        let harness = active_row.map(|r| r.agent.as_str()).unwrap_or("");
        let acct = active_row
            .map(|r| r.account.as_str())
            .filter(|a| !a.is_empty() && *a != "unknown")
            .map(str::to_owned)
            .unwrap_or_else(|| sf::tab_account(session, (!pane.is_empty()).then_some(pane)).0);
        let summary = if ext_harness(harness) && !pane.is_empty() {
            self.ext
                .borrow()
                .get(&format!("{session}|{pane}"))
                .map(|(_, v)| v.clone())
                .unwrap_or_default()
        } else {
            serde_json::Value::Null
        };
        let mcp_short = if ext_harness(harness) {
            mcp_short_summary(&summary)
        } else {
            String::new()
        };
        let chip = sf_view::unified_guard_chip_html(
            &g,
            &acct,
            &mcp_short,
            pane,
            harness,
            self.guard_open.get(),
            english(),
        );
        if *self.chip_html.borrow() != chip {
            let slot = query(&id("cv-head"), ".cv-chip-slot");
            if truthy(&slot) {
                let _ = set(&slot, "innerHTML", &chip.clone().into());
            }
            self.chip_html.replace(chip);
        }
        let pop_host = query(&id("cv-head"), ".cv-pop-host");
        if truthy(&pop_host) {
            let pop = if self.guard_open.get() {
                let st = self.guard_status.borrow();
                sf_view::guard_popover_html(
                    &g,
                    session,
                    pane,
                    harness,
                    &acct,
                    &mcp_short,
                    self.guard_armed.get(),
                    st.as_ref().map(|(m, e)| (m.as_str(), *e)),
                    english(),
                )
            } else {
                String::new()
            };
            if *self.pop_html.borrow() != pop {
                let _ = set(&pop_host, "innerHTML", &pop.clone().into());
                let _ = set(&pop_host, "hidden", &pop.is_empty().into());
                self.pop_html.replace(pop);
            }
        }
    }
    fn guard_cancel_arm(&self) {
        let id = self.guard_arm_timer.replace(0);
        if id != 0 {
            let _ = invoke(&global("clearTimeout"), &[id.into()]);
        }
        self.guard_armed.set(false);
    }
    fn guard_close_pop(&self) {
        self.guard_cancel_arm();
        if self.guard_open.replace(false) {
            let session = text(&global("activeTerm"));
            if !session.is_empty() {
                let (pane, rows) = self.target(&session);
                self.paint_guard_chip(&session, &pane, &rows);
            }
        }
    }
    fn guard_set_status(self: &Rc<Self>, msg: String, is_err: bool, clear_ms: Option<i32>) {
        let old = self.guard_status_timer.replace(0);
        if old != 0 {
            let _ = invoke(&global("clearTimeout"), &[old.into()]);
        }
        self.guard_status.replace(Some((msg, is_err)));
        let session = text(&global("activeTerm"));
        if !session.is_empty() {
            let (pane, rows) = self.target(&session);
            self.paint_guard_chip(&session, &pane, &rows);
        }
        if let Some(ms) = clear_ms {
            let me = self.clone();
            let id = invoke(
                &global("setTimeout"),
                &[
                    function(move |_| {
                        me.guard_status_timer.set(0);
                        me.guard_status.replace(None);
                        let session = text(&global("activeTerm"));
                        if !session.is_empty() {
                            let (pane, rows) = me.target(&session);
                            me.paint_guard_chip(&session, &pane, &rows);
                        }
                        Ok(JsValue::UNDEFINED)
                    }),
                    ms.into(),
                ],
            );
            self.guard_status_timer
                .set(id.ok().and_then(|v| v.as_f64()).unwrap_or(0.) as i32);
        }
    }
    fn guard_act(self: &Rc<Self>, action: &str, session: String, pane: String) {
        match action {
            "arm-close" => {
                self.guard_cancel_arm();
                self.guard_armed.set(true);
                let (p, rows) = self.target(&session);
                self.paint_guard_chip(&session, if pane.is_empty() { &p } else { &pane }, &rows);
                let me = self.clone();
                let id = invoke(
                    &global("setTimeout"),
                    &[
                        function(move |_| {
                            me.guard_arm_timer.set(0);
                            me.guard_armed.set(false);
                            let s = text(&global("activeTerm"));
                            if !s.is_empty() {
                                let (p, rows) = me.target(&s);
                                me.paint_guard_chip(&s, &p, &rows);
                            }
                            Ok(JsValue::UNDEFINED)
                        }),
                        5000.into(),
                    ],
                );
                self.guard_arm_timer
                    .set(id.ok().and_then(|v| v.as_f64()).unwrap_or(0.) as i32);
            }
            "cancel-close" => {
                self.guard_cancel_arm();
                let s = text(&global("activeTerm"));
                if !s.is_empty() {
                    let (p, rows) = self.target(&s);
                    self.paint_guard_chip(&s, &p, &rows);
                }
            }
            "reopen" | "exit" | "confirm-close" => {
                if self.guard_busy.get() || session.is_empty() {
                    return;
                }
                self.guard_cancel_arm();
                self.guard_busy.set(true);
                let force_handoff = action == "reopen" && {
                    let mut slot = self.guard_force_handoff.borrow_mut();
                    let armed = slot.as_ref().is_some_and(|(ss, pp, exp)| {
                        ss == &session && pp == &pane && js_sys::Date::now() < *exp
                    });
                    if armed {
                        *slot = None;
                    }
                    armed
                };
                self.guard_set_status(
                    t(
                        if force_handoff {
                            "Forzando handoff..."
                        } else {
                            "Ejecutando..."
                        },
                        if force_handoff {
                            "Forcing handoff..."
                        } else {
                            "Running..."
                        },
                    ),
                    false,
                    None,
                );
                let me = self.clone();
                let act = action.to_owned();
                let session_for_resp = session.to_owned();
                let pane_for_resp = pane.to_owned();
                spawn_local(async move {
                    let (path, payload, ok_es, ok_en, err_es, err_en) = match act.as_str() {
                        "reopen" => (
                            "/api/session/handoff-terminate",
                            json!({"session": session, "pane": pane, "reopen": true, "force": force_handoff}),
                            "Handoff guardado y sesión reiniciada limpia",
                            "Handoff saved and fresh session started",
                            "No se pudo completar el handoff",
                            "Could not complete handoff",
                        ),
                        "exit" => (
                            "/api/session/exit-pane",
                            json!({"session": session, "pane": pane, "closeTerminal": false}),
                            "Sesión terminada · terminal libre",
                            "Session ended · terminal open",
                            "No se pudo terminar la sesión",
                            "Could not end session",
                        ),
                        _ => (
                            "/api/session/exit-pane",
                            json!({"session": session, "pane": pane, "closeTerminal": true}),
                            "Sesión terminada y terminal cerrada",
                            "Session ended and terminal closed",
                            "No se pudo cerrar la terminal",
                            "Could not close terminal",
                        ),
                    };
                    let body = from_utf16_json(&payload).unwrap_or(JsValue::NULL);
                    let resp = request("POST", path, body).await;
                    let status = resp
                        .as_ref()
                        .map(|r| number(&get(r, "status")))
                        .unwrap_or(0.0);
                    let ok = status == 200.0;
                    me.guard_busy.set(false);
                    if ok {
                        *me.guard_force_handoff.borrow_mut() = None;
                        let msg = t(ok_es, ok_en);
                        me.guard_set_status(msg.clone(), false, Some(2800));
                        toast(&msg);
                        sf::refresh_now();
                        me.tick(true);
                    } else if act == "reopen" && status == 409.0 {
                        *me.guard_force_handoff.borrow_mut() = Some((
                            session_for_resp,
                            pane_for_resp,
                            js_sys::Date::now() + 12_000.0,
                        ));
                        let msg = t(
                            "Proceso activo en curso · pulsa Handoff otra vez (12s) para forzar",
                            "Active process running · click Handoff again (12s) to force",
                        );
                        me.guard_set_status(msg.clone(), true, Some(12_000));
                        toast(&msg);
                    } else {
                        let err = sf::http_error_message(&resp, err_es, err_en);
                        me.guard_set_status(err.clone(), true, Some(6000));
                        toast(&err);
                    }
                });
            }
            _ => {}
        }
    }
    /// The terminal frame focuses the same pane for this phone only (tmux per-client
    /// focus): toolbar keys and the direct keyboard land there, the desktop keeps its own.
    fn sync(&self, session: &str, pane: &str, split: bool) {
        let key = format!("{session}|{pane}");
        if !split || pane.is_empty() || *self.synced.borrow() == key {
            return;
        }
        if post(&frame(), json!({"source":"comandos","type":"select-pane","pane":pane})) {
            self.synced.replace(key);
        }
    }
    fn head(&self, session: String) {
        let row = all(&id("tabbar"), ".apptab")
            .into_iter()
            .find(|t| text(&get(t, "_target")) == format!("term:{session}"));
        let field = |sel: &str| {
            row.as_ref()
                .map(|r| text(&get(&query(r, sel), "textContent")).trim().to_owned())
                .unwrap_or_default()
        };
        let model = if self.catching() {
            let at = format!("Al día {} de {}", self.at.get() + 1, self.deck.borrow().len());
            match tab_detail(&session) {
                Some(split) => format!("{at} · {split}"),
                None => at,
            }
        } else {
            field(".mdl")
        };
        let logo = comandos_web_view::command_sidebar::logo_mark(&tab_agent(&session));
        let name = Some(field(".lbl")).filter(|n| !n.is_empty()).unwrap_or(session);
        let _ = set(&query(&id("cv-head"), ".cv-sess-name"), "textContent", &name.into());
        let _ = set(
            &query(&id("cv-head"), ".cv-meta"),
            "innerHTML",
            &format!("{logo}<span>{}</span>", esc(&model)).into(),
        );
    }
    fn show(self: &Rc<Self>, on: bool) {
        self.on.set(on);
        let _ = call(&global("localStorage"), "setItem", &[STORE.into(), (if on { "chat" } else { "term" }).into()]);
        let _ = set(&el(), "hidden", &(!on).into());
        classes(&get(&doc(), "body"), "chat-on", on);
        let button = id("tab-chat");
        attr(&button, "aria-pressed", if on { "true" } else { "false" });
        attr(&button, "title", if on { "Ver terminal" } else { "Ver como chat" });
        attr(&button, "aria-label", if on { "Ver terminal" } else { "Ver como chat" });
        let _ = set(&button, "innerHTML", &(if on { TERM } else { BUBBLE }).into());
        if on {
            let active = text(&global("activeTerm"));
            if !active.is_empty() && text(&global("activeView")) != format!("term:{active}") {
                let _ = invoke(&global("showView"), &[format!("term:{active}").into(), true.into()]);
            }
            self.session.replace(String::new());
            self.tick(true);
        }
    }
    fn tick(self: &Rc<Self>, force: bool) {
        if text(&get(&doc(), "visibilityState")) == "hidden" {
            return;
        }
        let session = text(&global("activeTerm"));
        if session.is_empty() {
            return;
        }
        self.ticks.set(self.ticks.get().wrapping_add(1));
        let (pane, rows) = self.target(&session);
        self.want_ext(&session, &rows);
        self.chips(&session, &pane, &rows);
        self.sync(&session, &pane, rows.len() > 1);
        keyboard_key();
        // The header also shows over the terminal on phones; names and models change
        // rarely, so it is refreshed on a session move and every few seconds.
        if *self.titled.borrow() != session || self.ticks.get() % 5 == 0 {
            self.titled.replace(session.clone());
            self.head(session.clone());
        }
        if !self.on.get() {
            return;
        }
        let key = format!("{session}|{pane}");
        let moved = *self.session.borrow() != key;
        if moved {
            self.session.replace(key.clone());
            self.editing.replace(None);
            self.paused.set(false);
            self.token.replace(String::new());
            self.expanded.set(false);
            self.messages.borrow_mut().clear();
            self.shown.borrow_mut().clear();
            let _ = set(&query(&el(), ".cv-list"), "innerHTML", &SKELETON.into());
            attr(&query(&el(), ".cv-more"), "hidden", "");
            let _ = set(&query(&el(), ".cv-typing"), "hidden", &true.into());
            self.ask_card(&serde_json::Value::Null);
            self.hub_card(&serde_json::Value::Null);
        }
        let started = self.busy.get();
        if started > 0. && js_sys::Date::now() - started < STUCK_MS || !(force || moved || self.ticks.get() % 2 == 0) {
            return;
        }
        let started = js_sys::Date::now();
        self.busy.set(started);
        let me = self.clone();
        spawn_local(async move {
            let since = me.token.borrow().clone();
            let body = from_json(&json!({"session":session,"pane":pane,"since":since})).unwrap_or(JsValue::NULL);
            let reply = request("POST", "/chat/transcript", body).await;
            if me.busy.get() == started {
                me.busy.set(0.);
            }
            if *me.session.borrow() != key {
                return;
            }
            let Ok(reply) = reply else { return };
            // A refusal (busy server: 429, an error) keeps what is shown; it is not a
            // pane without an agent.
            if number(&get(&reply, "status")) >= 300. {
                return;
            }
            let v = to_json(&get(&reply, "body"));
            me.age.set(v["age"].as_f64().unwrap_or(f64::MAX));
            if !me.answering.get() {
                me.ask_pane.replace(v["pane"].as_str().unwrap_or("").to_owned());
                me.ask_card(&v["ask"]);
            }
            if !me.hub_busy.get() {
                me.hub_card(&v["hubApproval"]);
            }
            if v["unchanged"] == true {
                me.typing();
                return;
            }
            if v["agent"].is_null() {
                // The next answer with an agent draws in full, never `unchanged`.
                me.token.replace(String::new());
                me.shown.borrow_mut().clear();
                let empty = if rows.len() > 1 {
                    "<p class=\"cv-empty\">Este pane es una terminal sin agente con historial. Elige otro pane arriba del teclado o usa la terminal.</p>"
                } else {
                    "<p class=\"cv-empty\">Esta sesión no tiene un agente con conversación (Claude Code, Codex, OpenCode, Oh My Pi o Antigravity). Usa la terminal.</p>"
                };
                let _ = set(&query(&el(), ".cv-list"), "innerHTML", &empty.into());
                return;
            }
            me.token.replace(v["token"].as_str().unwrap_or("").into());
            let messages = v["messages"]
                .as_array()
                .map(|list| {
                    list.iter()
                        .map(|m| (m["r"].as_str().unwrap_or("t").to_owned(), m["h"].as_str().unwrap_or("").to_owned()))
                        .collect()
                })
                .unwrap_or_default();
            me.messages.replace(messages);
            me.draw(since.is_empty());
        });
    }
    /// Draws the visible slice into the list, rewriting only from the first message
    /// that changed, and keeps the reader at the bottom when they were there.
    fn draw(&self, first: bool) {
        if self.editing.borrow().is_some() {
            self.paused.set(true);
            self.typing();
            return;
        }
        let feed = query(&el(), ".cv-feed");
        let list = query(&el(), ".cv-list");
        let pinned = first
            || number(&get(&feed, "scrollHeight")) - number(&get(&feed, "scrollTop")) - number(&get(&feed, "clientHeight")) < 120.;
        let messages = self.messages.borrow();
        let folded = cut(&messages);
        let from = if self.expanded.get() { 0 } else { folded };
        for pending in all(&feed, ":scope > .cv-me.pending") {
            let _ = call(&pending, "remove", &[]);
        }
        let slice = &messages[from..];
        let mut shown = self.shown.borrow_mut();
        let children = get(&list, "children");
        let count = number(&get(&children, "length")) as usize;
        let keep = if count == shown.len() {
            shown.iter().zip(slice).take_while(|(a, b)| a == b).count()
        } else {
            0
        };
        if keep == 0 {
            let html = if slice.is_empty() {
                "<p class=\"cv-empty\">Sin conversación todavía. Escribe abajo o vuelve a la terminal.</p>".to_owned()
            } else {
                slice.iter().map(|(_, h)| h.as_str()).collect()
            };
            let _ = set(&list, "innerHTML", &html.into());
        } else {
            let mut start_append = keep;
            // Streaming morph: if the trailing rendered message updated in-place,
            // morph its `.cv-body` block by block so Mermaid SVGs, KaTeX, horizontal scroll
            // and text selection survive with zero flicker.
            if keep < count
                && keep < slice.len()
                && let Some((_, new_html)) = slice.get(keep)
            {
                let existing = get(&children, &keep.to_string());
                if truthy(&existing)
                    && invoke(&global("__cvMorphMessage"), &[existing, new_html.clone().into()])
                        .is_ok_and(|v| truthy(&v))
                {
                    start_append = keep + 1;
                }
            }
            for i in (start_append..count).rev() {
                let _ = call(&get(&children, &i.to_string()), "remove", &[]);
            }
            if let Some(tail) = slice.get(start_append..)
                && !tail.is_empty()
            {
                let _ = call(
                    &list,
                    "insertAdjacentHTML",
                    &[
                        "beforeend".into(),
                        tail.iter().map(|(_, h)| h.as_str()).collect::<String>().into(),
                    ],
                );
            }
        }
        // Diagrams, PDF previews (`chat_media.js`) and 1D per-block Copy/MD + tool collapse (`chat_enhance.js`).
        let _ = invoke(&global("__cvMedia"), &[list.clone()]);
        let _ = invoke(&global("__cvEnhance"), &[list.clone()]);
        *shown = if slice.is_empty() { Vec::new() } else { slice.to_vec() };
        let more = query(&el(), ".cv-more");
        let _ = set(&more, "hidden", &(folded == 0).into());
        let label = match (self.expanded.get(), folded) {
            (true, _) => "Ocultar mensajes anteriores".to_owned(),
            (false, 1) => "Ver 1 mensaje anterior".to_owned(),
            (false, n) => format!("Ver {n} mensajes anteriores"),
        };
        let _ = set(&more, "textContent", &label.into());
        drop(shown);
        drop(messages);
        self.typing();
        if pinned {
            let _ = set(&feed, "scrollTop", &get(&feed, "scrollHeight"));
        }
    }
    /// The permission prompt on the agent's screen, under the messages, with one button
    /// per option. Redrawn only when it changes.
    fn ask_card(&self, ask: &serde_json::Value) {
        let sig = ask_signature(ask);
        let drawn = ask_drawn(ask);
        if *self.ask.borrow() == sig && *self.ask_drawn.borrow() == drawn {
            return;
        }
        self.ask_drawn.replace(drawn);
        let host = query(&el(), ".cv-ask");
        let feed = query(&el(), ".cv-feed");
        let near = number(&get(&feed, "scrollHeight")) - number(&get(&feed, "scrollTop")) - number(&get(&feed, "clientHeight")) < 120.;
        // The person is writing in «Type something»: the redraw keeps the field as is.
        let old = query(&host, ".cv-ask-free input");
        let writing = truthy(&old) && *self.ask.borrow() == sig && js_sys::Object::is(&get(&global("document"), "activeElement"), &old);
        let kept = writing.then(|| (get(&old, "value"), get(&old, "selectionStart")));
        let _ = set(&host, "innerHTML", &ask_html(ask).into());
        if let Some((value, at)) = kept {
            let input = query(&host, ".cv-ask-free input");
            if truthy(&input) {
                let _ = set(&input, "value", &value);
                let _ = call(&input, "focus", &[]);
                let _ = call(&input, "setSelectionRange", &[at.clone(), at]);
            }
        }
        let _ = set(&host, "hidden", &sig.is_empty().into());
        self.ask.replace(sig);
        self.typing();
        if near {
            let _ = set(&feed, "scrollTop", &get(&feed, "scrollHeight"));
        }
    }
    /// Answers the menu the person saw with row [`row`] (and the text for «Type
    /// something»). The server reads the pane again, checks it is the same menu and
    /// moves the cursor to the row with ↑/↓ before Enter; a changed menu answers nothing.
    fn answer(self: &Rc<Self>, row: usize, typed: Option<String>) {
        let session = text(&global("activeTerm"));
        let sig = self.ask.borrow().clone();
        if self.answering.get() || session.is_empty() || sig.is_empty() {
            return;
        }
        let pane = Some(self.ask_pane.borrow().clone()).filter(|p| p.starts_with('%')).unwrap_or_else(|| self.target(&session).0);
        self.fill_cancel();
        self.answering.set(true);
        for b in all(&query(&el(), ".cv-ask"), "button,input") {
            let _ = set(&b, "disabled", &true.into());
        }
        let me = self.clone();
        spawn_local(async move {
            let mut body = json!({"session": session, "pane": pane, "sig": sig, "row": row});
            if let Some(t) = typed {
                body["text"] = t.into();
            }
            let reply = request("POST", "/chat/answer", from_json(&body).unwrap_or(JsValue::NULL)).await;
            me.answering.set(false);
            match reply {
                Ok(r) if number(&get(&r, "status")) < 300. => {
                    me.ask_card(&serde_json::Value::Null);
                    // A tick in a multiple choice leaves the menu open: stay on it.
                    if !me.stay.replace(false) {
                        me.catch_later();
                    }
                }
                Ok(r) => {
                    let why = text(&get(&get(&r, "body"), "error"));
                    toast(if why.is_empty() { "No se pudo responder." } else { &why });
                    me.ask.replace(String::new());
                }
                Err(_) => {
                    toast("Sin conexión con tu equipo: no respondí.");
                    me.ask.replace(String::new());
                }
            }
            me.tick(true);
        });
    }
    /// Inline confirmation card for a pending MCP hub approval (e.g. sending a
    /// WhatsApp/Telegram/Gmail message) so the user approves right inside the chat.
    fn hub_card(&self, hub: &serde_json::Value) {
        let id = hub["id"].as_str().unwrap_or("").to_owned();
        if *self.hub_id.borrow() == id {
            return;
        }
        let host = query(&el(), ".cv-hub");
        let feed = query(&el(), ".cv-feed");
        let near = number(&get(&feed, "scrollHeight"))
            - number(&get(&feed, "scrollTop"))
            - number(&get(&feed, "clientHeight"))
            < 120.;
        let _ = set(&host, "innerHTML", &hub_approval_html(hub).into());
        let _ = set(&host, "hidden", &id.is_empty().into());
        self.hub_id.replace(id);
        self.typing();
        if near {
            let _ = set(&feed, "scrollTop", &get(&feed, "scrollHeight"));
        }
    }
    fn decide_hub(self: &Rc<Self>, id: String, decision: String) {
        if self.hub_busy.get() || id.is_empty() || !matches!(decision.as_str(), "approve" | "deny") {
            return;
        }
        self.hub_busy.set(true);
        for b in all(&query(&el(), ".cv-hub"), "button") {
            let _ = set(&b, "disabled", &true.into());
        }
        let me = self.clone();
        spawn_local(async move {
            let body = json!({"id": id, "decision": decision});
            let reply = request(
                "POST",
                "/api/hub/approval-decide",
                from_json(&body).unwrap_or(JsValue::NULL),
            )
            .await;
            me.hub_busy.set(false);
            match reply {
                Ok(r) if number(&get(&r, "status")) < 300. => {
                    me.hub_card(&serde_json::Value::Null);
                    toast(if decision == "approve" { "Confirmado" } else { "Cancelado" });
                }
                Ok(r) => {
                    let why = text(&get(&get(&r, "body"), "error"));
                    toast(if why.is_empty() { "No se pudo confirmar." } else { &why });
                    me.hub_id.replace(String::new());
                }
                Err(_) => {
                    toast("Sin conexión con tu equipo: no confirmé.");
                    me.hub_id.replace(String::new());
                }
            }
            me.tick(true);
        });
    }
    /// «Type something» as the person writes it: the row in the terminal fills
    /// with the same text a moment after the last key (no Enter).
    fn fill_later(self: &Rc<Self>, row: usize, typed: String) {
        self.fill_cancel();
        let me = self.clone();
        let id = invoke(&global("setTimeout"), &[function(move |_| {
            me.fill_timer.set(0);
            me.fill(row, typed.clone());
            Ok(JsValue::UNDEFINED)
        }), 450.into()]);
        self.fill_timer.set(id.ok().and_then(|v| v.as_f64()).unwrap_or(0.) as i32);
    }
    fn fill_cancel(&self) {
        self.fill_next.replace(None);
        let id = self.fill_timer.replace(0);
        if id != 0 {
            let _ = invoke(&global("clearTimeout"), &[id.into()]);
        }
    }
    fn fill(self: &Rc<Self>, row: usize, typed: String) {
        let session = text(&global("activeTerm"));
        let sig = self.ask.borrow().clone();
        if self.answering.get() || session.is_empty() || sig.is_empty() {
            return;
        }
        if self.filling.get() {
            self.fill_next.replace(Some((row, typed)));
            return;
        }
        let pane = Some(self.ask_pane.borrow().clone()).filter(|p| p.starts_with('%')).unwrap_or_else(|| self.target(&session).0);
        self.filling.set(true);
        let me = self.clone();
        spawn_local(async move {
            let body = json!({"session": session, "pane": pane, "sig": sig, "row": row, "text": typed, "fill": true});
            let _ = request("POST", "/chat/answer", from_json(&body).unwrap_or(JsValue::NULL)).await;
            me.filling.set(false);
            if let Some((row, typed)) = me.fill_next.take() {
                me.fill(row, typed);
            } else {
                me.tick(true);
            }
        });
    }
    fn catching(&self) -> bool {
        !self.deck.borrow().is_empty()
    }
    /// The deck key: builds the queue from the feed, or leaves it.
    fn catch_toggle(self: &Rc<Self>) {
        self.catch_cancel();
        if self.catching() {
            self.catch_stop();
            toast("Saliste de Ponerse al día");
            return;
        }
        let me = self.clone();
        spawn_local(async move {
            let reply = request("GET", "/session-feed", JsValue::UNDEFINED).await;
            let deck = match reply {
                Ok(r) if number(&get(&r, "status")) < 300. => catch_up_deck(&to_json(&get(&r, "body"))),
                _ => {
                    toast("Sin conexión con tu equipo: no pude armar la cola.");
                    return;
                }
            };
            if deck.is_empty() {
                toast("Nada pendiente: ningún split te espera");
                return;
            }
            let n = deck.len();
            me.deck.replace(deck);
            me.at.set(0);
            me.catch_go();
            toast(&format!("{n} splits · «Siguiente», deslizar o enviar pasa al siguiente"));
        });
    }
    /// Opens the current card: its session, its split as this device's target, in chat.
    fn catch_go(self: &Rc<Self>) {
        let Some(card) = self.deck.borrow().get(self.at.get()).cloned() else { return };
        if card.pane.starts_with('%') {
            save(&card.session, &card.pane);
        }
        let open = call(&global("openTerms"), "has", &[card.session.as_str().into()]).is_ok_and(|v| truthy(&v));
        let _ = if open {
            invoke(&global("showView"), &[format!("term:{}", card.session).into(), true.into()])
        } else {
            invoke(&global("openTerm"), &[card.session.as_str().into(), card.label.as_str().into()])
        };
        self.catch_paint();
        if self.on.get() {
            self.tick(true);
        } else {
            self.show(true);
        }
        self.titled.replace(String::new());
        self.head(card.session);
    }
    fn catch_step(self: &Rc<Self>, delta: i32) {
        self.catch_cancel();
        match catch_next(self.at.get(), self.deck.borrow().len(), delta) {
            Some(at) => {
                self.at.set(at);
                self.catch_go();
            }
            None => {
                self.catch_stop();
                toast("Listo: ya te pusiste al día");
            }
        }
    }
    /// Sent or answered while catching up: on to the next split once the bubble had a
    /// moment on screen.
    fn catch_later(self: &Rc<Self>) {
        if !self.catching() {
            return;
        }
        self.catch_cancel();
        let me = self.clone();
        let id = invoke(&global("setTimeout"), &[function(move |_| {
            me.advance.set(0);
            me.catch_step(1);
            Ok(JsValue::UNDEFINED)
        }), 700.into()]);
        self.advance.set(id.ok().and_then(|v| v.as_f64()).unwrap_or(0.) as i32);
    }
    fn catch_cancel(&self) {
        let id = self.advance.replace(0);
        if id != 0 {
            let _ = invoke(&global("clearTimeout"), &[id.into()]);
        }
    }
    fn catch_stop(&self) {
        self.catch_cancel();
        self.deck.borrow_mut().clear();
        self.at.set(0);
        self.catch_paint();
        let session = text(&global("activeTerm"));
        if !session.is_empty() {
            self.head(session);
        }
    }
    /// The key lit and, over the message box, ‹ «Al día 3 de 9» «Siguiente».
    fn catch_paint(&self) {
        let on = self.catching();
        let key = id("tab-catchup");
        attr(&key, "aria-pressed", if on { "true" } else { "false" });
        let label = if on { "Salir de Ponerse al día" } else { "Ponerse al día" };
        attr(&key, "title", label);
        attr(&key, "aria-label", label);
        let bar = query(&id("cv-dock"), ".cv-queue");
        let _ = set(&bar, "hidden", &(!on).into());
        let deck = self.deck.borrow();
        let Some(card) = deck.get(self.at.get()) else { return };
        let (at, next, first, last) = catch_bar(self.at.get(), deck.len());
        let sub = match tab_detail(&card.session) {
            Some(split) => format!("{} · {split}", card.label),
            None => card.label.clone(),
        };
        let _ = set(&query(&bar, ".cv-q-at b"), "textContent", &at.into());
        let _ = set(&query(&bar, ".cv-q-at span"), "textContent", &sub.into());
        let _ = set(&query(&bar, ".cv-q-prev"), "disabled", &first.into());
        let button = query(&bar, ".cv-q-next");
        let _ = set(&button, "textContent", &next.into());
        attr(&button, "title", if last { "Último split: termina Ponerse al día" } else { "Pasar al siguiente split" });
    }
    fn typing(&self) {
        // A prompt waiting for an answer is not «working».
        let busy = working(&self.messages.borrow(), self.age.get())
            && self.ask.borrow().is_empty()
            && self.hub_id.borrow().is_empty();
        let _ = set(&query(&el(), ".cv-typing"), "hidden", &(!busy).into());
    }
    fn toggle_more(&self) {
        self.finish(true);
        let feed = query(&el(), ".cv-feed");
        let from_bottom = number(&get(&feed, "scrollHeight")) - number(&get(&feed, "scrollTop"));
        self.expanded.set(!self.expanded.get());
        self.draw(false);
        if self.expanded.get() {
            let _ = set(&feed, "scrollTop", &(number(&get(&feed, "scrollHeight")) - from_bottom).into());
        }
    }
    fn send(self: &Rc<Self>) {
        if self.sending.get() {
            return;
        }
        // While dictating, «Enviar» belongs to the dictation (it sends once transcribed).
        let dictation = global("__cvDictation");
        if truthy(&dictation) && call(&dictation, "state", &[]).ok().and_then(|v| v.as_string()).is_some_and(|s| s != "idle") {
            return;
        }
        let area = query(&id("cv-dock"), "textarea");
        let value = text(&get(&area, "value"));
        let session = text(&global("activeTerm"));
        if session.is_empty() {
            return;
        }
        // An empty draft makes the arrow a plain Enter: confirms the option highlighted in
        // the agent's menu (a model, a permission, …).
        if value.trim().is_empty() {
            self.press("yes");
            return;
        }
        // The draft stays in the box until the server confirms it.
        self.sending.set(true);
        if self.on.get() {
            let feed = query(&el(), ".cv-feed");
            let _ = call(&feed, "insertAdjacentHTML", &["beforeend".into(), format!("<div class=\"cv-me pending\"><p>{}</p></div>", esc(&value)).into()]);
            let _ = set(&query(&el(), ".cv-typing"), "hidden", &false.into());
            let _ = call(&feed, "append", &[query(&el(), ".cv-typing")]);
            let _ = set(&feed, "scrollTop", &get(&feed, "scrollHeight"));
        }
        let button = query(&id("cv-dock"), "button[type=submit]");
        classes(&button, "busy", true);
        let pane = self.target(&session).0;
        let me = self.clone();
        spawn_local(async move {
            let outcome = deliver(&session, &pane, &value).await;
            let area = query(&id("cv-dock"), "textarea");
            let current = text(&get(&area, "value"));
            match outcome {
                Ok(()) => {
                    let _ = set(&area, "value", &remaining(&value, &current).into());
                    me.catch_later();
                }
                Err(message) => {
                    // Never lost: the failed text goes back first, anything typed since after it.
                    let _ = set(&area, "value", &restore(&value, &current).into());
                    toast(&message);
                    for pending in all(&query(&el(), ".cv-feed"), ":scope > .cv-me.pending") {
                        let _ = call(&pending, "remove", &[]);
                    }
                }
            }
            grow(&area);
            classes(&button, "busy", false);
            me.sending.set(false);
            me.age.set(0.);
            me.tick(true);
        });
    }
    /// A terminal key: sent by the session's frame (it stays connected under the chat).
    fn press(&self, key: &str) {
        if toolbar(json!({"type":"toolbar","key":key})) {
            return;
        }
        match key {
            "yes" => self.key("Enter"),
            "escape" => self.key("Escape"),
            "tab" => self.key("Tab"),
            "up" => self.key("Up"),
            "down" => self.key("Down"),
            _ => toast("Abre una sesión primero"),
        }
    }
    /// A terminal tool (select, panes, history, copy, paste, direct keyboard, Ctrl): it acts
    /// on the terminal, so the chat gives way to it first. Paste in the chat fills the draft.
    fn action(self: &Rc<Self>, action: &str) {
        // Pegar fills this composer, in the chat and over a terminal in draft mode (its
        // own draft box is hidden under the dock); with «Teclado directo» on it pastes
        // into the terminal.
        if action == "paste" && (self.on.get() || !direct_keyboard()) {
            spawn_local(async move {
                let read = match call(&get(&global("navigator"), "clipboard"), "readText", &[]) {
                    Ok(p) => wasm_bindgen_futures::JsFuture::from(js_sys::Promise::resolve(&p)).await.ok().map(|v| text(&v)),
                    Err(_) => None,
                };
                match read {
                    Some(clip) if !clip.is_empty() => {
                        let area = query(&id("cv-dock"), "textarea");
                        let _ = set(&area, "value", &format!("{}{clip}", text(&get(&area, "value"))).into());
                        grow(&area);
                        let _ = call(&area, "focus", &[]);
                    }
                    _ => {
                        toast("No se pudo leer el portapapeles; mantén presionado el campo para pegar");
                    }
                }
            });
            return;
        }
        if self.on.get() {
            self.show(false);
        }
        if !toolbar(json!({"type":"action","action":action})) {
            toast("Abre una sesión primero");
        }
    }
    /// A bubble button: copy (with formatting), copy a code block, or edit in place.
    fn act(&self, act: &str, button: &JsValue) {
        let bubble = closest(button, ".cv-ai,.cv-me");
        match act {
            "copy-code" => {
                let code = query(&closest(button, ".cv-code"), "pre");
                copy_plain(text(&get(&code, "textContent")), button.clone());
            }
            "copy" => copy_rich(&query(&bubble, ".cv-body"), button.clone()),
            "read" => {
                let _ = call(&global("__cvSpeech"), "toggle", &[button.clone(), query(&bubble, ".cv-body")]);
            }
            "edit" => self.edit(&bubble),
            "done" => self.finish(true),
            "undo" => {
                if self.editing.borrow().as_ref() == Some(&bubble) {
                    self.finish(false);
                } else {
                    self.restore(&bubble);
                }
            }
            _ => {}
        }
    }
    /// The answer's text becomes editable right in its bubble; only one at a time.
    fn edit(&self, bubble: &JsValue) {
        if !truthy(bubble) {
            return;
        }
        self.finish(true);
        // Closing the previous edit may have redrawn the list without this bubble.
        if !truthy(&get(bubble, "isConnected")) {
            return;
        }
        let body = query(bubble, ".cv-body");
        attr(&body, "contenteditable", "true");
        classes(bubble, "editing", true);
        self.dirty.set(false);
        self.editing.replace(Some(bubble.clone()));
        let _ = call(&body, "focus", &[]);
    }
    /// Leaves edit mode keeping the changes («Listo») or going back to the agent's text.
    fn finish(&self, keep: bool) {
        let Some(bubble) = self.editing.take() else { return };
        let body = query(&bubble, ".cv-body");
        let _ = call(&body, "removeAttribute", &["contenteditable".into()]);
        let _ = call(&body, "blur", &[]);
        classes(&bubble, "editing", false);
        if keep {
            if self.dirty.get() {
                classes(&bubble, "edited", true);
            }
        } else {
            self.restore(&bubble);
        }
        if self.paused.replace(false) {
            self.draw(false);
        }
    }
    /// Puts back the bubble exactly as the server rendered it.
    fn restore(&self, bubble: &JsValue) {
        let children = get(&query(&el(), ".cv-list"), "children");
        let at = (0..number(&get(&children, "length")) as u32).find(|i| get(&children, &i.to_string()) == *bubble);
        if let Some(html) = at.and_then(|i| self.shown.borrow().get(i as usize).map(|(_, h)| h.clone())) {
            let _ = set(bubble, "outerHTML", &html.into());
            let list = query(&el(), ".cv-list");
            let _ = invoke(&global("__cvMedia"), &[list.clone()]);
            let _ = invoke(&global("__cvEnhance"), &[list]);
        }
    }
    fn key(&self, key: &str) {
        let session = text(&global("activeTerm"));
        if session.is_empty() {
            return;
        }
        let key = key.to_owned();
        let pane = self.target(&session).0;
        spawn_local(async move {
            let body = from_json(&json!({"session":session,"pane":pane,"key":key})).unwrap_or(JsValue::NULL);
            if !matches!(request("POST", "/key", body).await, Ok(r) if number(&get(&r, "status")) < 300.) {
                toast("No se pudo enviar la tecla");
            }
        });
    }
}

/// Pauses between attempts with the same `clientMessageId` (the route is idempotent).
const RETRY_PAUSES: [f64; 3] = [800., 2000., 5000.];
/// One attempt gives up after this long (a phone waking up can leave a request hanging).
const ATTEMPT_MS: f64 = 20000.;
const KEEP: &str = "El borrador se conserva.";

fn sleep(ms: f64) -> JsValue {
    js_sys::Promise::new(&mut |resolve, _| {
        later(resolve.into(), ms);
    })
    .into()
}
fn message_id() -> String {
    call(&global("crypto"), "randomUUID", &[])
        .ok()
        .and_then(|v| v.as_string())
        .filter(|id| (1..=64).contains(&id.len()))
        .unwrap_or_else(|| fallback_id(js_sys::Date::now(), js_sys::Math::random()))
}
/// POST with the dashboard token and a time limit. `None`: no answer (offline, timed out).
async fn post_json(path: &str, body: &serde_json::Value) -> Option<(u16, serde_json::Value)> {
    let headers = object();
    if let Ok(token) = invoke(&global("authToken"), &[])
        && truthy(&token)
    {
        set(&headers, "X-Comandos-Token", &token).ok()?;
    }
    set(&headers, "Content-Type", &"application/json".into()).ok()?;
    let options = object();
    set(&options, "method", &"POST".into()).ok()?;
    set(&options, "headers", &headers).ok()?;
    set(&options, "body", &body.to_string().into()).ok()?;
    let timer = get(&js_sys::global(), "AbortController")
        .dyn_into::<js_sys::Function>()
        .ok()
        .and_then(|class| js_sys::Reflect::construct(&class, &js_sys::Array::new()).ok())
        .and_then(|ctrl| {
            set(&options, "signal", &get(&ctrl, "signal")).ok()?;
            let abort = get(&ctrl, "abort").dyn_into::<js_sys::Function>().ok()?.bind0(&ctrl);
            Some(later(abort.into(), ATTEMPT_MS))
        });
    let answer = match wait(call(&js_sys::global(), "fetch", &[path.into(), options])).await {
        Ok(r) => {
            let status = number(&get(&r, "status")) as u16;
            let parsed = wait(call(&r, "json", &[])).await.map(|v| to_json(&v)).unwrap_or_default();
            Some((status, parsed))
        }
        Err(_) => None,
    };
    if let Some(timer) = timer {
        cancel(timer);
    }
    answer
}
/// `POST /session/message`, retried with the same id on a network error; an older server
/// without the route gets one plain `/send`. `Err` is the message for the toast.
async fn deliver(session: &str, pane: &str, value: &str) -> Result<(), String> {
    let body = json!({"clientMessageId": message_id(), "session": session, "pane": pane, "text": value, "submit": true});
    let mut still_running = false;
    for attempt in 0..=RETRY_PAUSES.len() {
        if let Some(pause) = attempt.checked_sub(1).and_then(|i| RETRY_PAUSES.get(i)) {
            let _ = wait(Ok(sleep(*pause))).await;
        }
        let answer = post_json("/session/message", &body).await;
        let (status, reply) = match &answer {
            Some((status, reply)) => (Some(*status), reply.clone()),
            None => (None, serde_json::Value::Null),
        };
        let field = |k: &str| reply.get(k).and_then(|v| v.as_str()).unwrap_or("").to_owned();
        match verdict(status, &field("code"), &field("status")) {
            Verdict::Sent => return Ok(()),
            Verdict::Retry => still_running = status == Some(202),
            Verdict::Legacy => {
                let body = from_json(&json!({"session": session, "pane": pane, "text": value})).unwrap_or(JsValue::NULL);
                return match request("POST", "/send", body).await {
                    Ok(r) if number(&get(&r, "status")) < 300. => Ok(()),
                    _ => Err(format!("No se pudo enviar el mensaje a la sesión. {KEEP}")),
                };
            }
            Verdict::Fail if field("status") == "uncertain" => {
                return Err(format!("El texto llegó a la sesión, pero no se confirmó su envío; revísala antes de reenviar. {KEEP}"));
            }
            Verdict::Fail => {
                let why = field("error");
                return Err(if why.is_empty() {
                    format!("No se pudo enviar el mensaje a la sesión. {KEEP}")
                } else {
                    format!("No se pudo enviar el mensaje a la sesión: {why}. {KEEP}")
                });
            }
        }
    }
    Err(if still_running {
        format!("El mensaje sigue entregándose; revisa la sesión antes de reenviarlo. {KEEP}")
    } else {
        format!("No se pudo enviar el mensaje a la sesión (sin conexión). {KEEP}")
    })
}

/// Mounts the view and its toggle once; remote dashboards only.
pub fn install() -> Result<(), JsValue> {
    let area = id("term-area");
    if !truthy(&area) || truthy(&el()) {
        return Ok(());
    }
    call(&area, "insertAdjacentHTML", &["beforeend".into(), r#"<section id="chat-view" hidden aria-label="Sesión como chat"><div class="cv-feed"><button type="button" class="cv-more" data-cv="more" hidden></button><div class="cv-list" aria-live="polite"></div><div class="cv-ask" role="group" aria-label="Permiso pendiente" hidden></div><div class="cv-hub" role="group" aria-label="Confirmación pendiente" hidden></div><div class="cv-typing" role="status" aria-label="El agente está trabajando" hidden><i></i><i></i><i></i></div></div></section>"#.into()])?;
    call(&area, "insertAdjacentHTML", &["afterend".into(), BARS.into()])?;
    // Initialize the 5-style Markdown switcher (persisted in localStorage; default: Lectura 1D).
    let initial_style = comandos_web_dom::storage::get(MD_STYLE_KEY).unwrap_or_default();
    let initial_style = normalize_md_style(&initial_style);
    attr(&el(), "data-md-style", initial_style);
    let style_slot = query(&id("cv-head"), ".cv-style-slot");
    if truthy(&style_slot) {
        let _ = set(&style_slot, "innerHTML", &md_style_select_html(initial_style).into());
    }
    listen(&id("cv-head"), "change", function(|args| {
        let target = get(&args.get(0), "target");
        if truthy(&get(&get(&target, "dataset"), "cvMdStyle")) {
            let next = normalize_md_style(&text(&get(&target, "value")));
            attr(&el(), "data-md-style", next);
            let _ = comandos_web_dom::storage::set(MD_STYLE_KEY, next);
        }
        Ok(JsValue::UNDEFINED)
    }));
    let open = id("tab-open");
    if truthy(&open) {
        call(&open, "insertAdjacentHTML", &["beforebegin".into(), format!(r#"<button type="button" id="tab-catchup" class="tab-nav-btn" aria-pressed="false" aria-label="Ponerse al día" title="Ponerse al día">{DECK}</button><button type="button" id="tab-chat" class="tab-nav-btn" aria-pressed="false" aria-label="Ver como chat" title="Ver como chat">{BUBBLE}</button>"#).into()])?;
    }
    // Mermaid and PDF previews: the libraries load only when a message needs them.
    if let Ok(f) = js_sys::Function::new_no_args(comandos_web_view::CHAT_MEDIA_JS).dyn_into::<js_sys::Function>() {
        let _ = f.call0(&JsValue::NULL);
    }
    // 1D Lectura per-block Copy (rendered / MD) and collapsible tool steps.
    if let Ok(f) = js_sys::Function::new_no_args(comandos_web_view::CHAT_ENHANCE_JS).dyn_into::<js_sys::Function>() {
        let _ = f.call0(&JsValue::NULL);
    }
    // «Leer»: a few lines that do nothing until an answer's button is pressed.
    if let Ok(f) = js_sys::Function::new_no_args(comandos_web_view::CHAT_SPEECH_JS).dyn_into::<js_sys::Function>() {
        let _ = f.call0(&JsValue::NULL);
    }
    // Dictation: a mic left of «Enviar»; attached before the box's own listeners so,
    // while it listens, «Enviar» and Enter end the dictation and send.
    if let Ok(f) = js_sys::Function::new_no_args(comandos_web_view::CHAT_DICTATION_JS).dyn_into::<js_sys::Function>() {
        let _ = f.call0(&JsValue::NULL);
        let form = query(&id("cv-dock"), ".cv-compose");
        let host = js_sys::Object::new();
        let _ = js_sys::Reflect::set(&host, &"box".into(), &query(&form, "textarea"));
        let _ = js_sys::Reflect::set(&host, &"send".into(), &query(&form, "button[type=submit]"));
        let _ = js_sys::Reflect::set(&host, &"anchor".into(), &form);
        let submit = form.clone();
        let _ = js_sys::Reflect::set(&host, &"submit".into(), &function(move |_| {
            let _ = call(&submit, "requestSubmit", &[]);
            Ok(JsValue::UNDEFINED)
        }));
        let _ = call(&global("__cvDictation"), "attach", &[host.into()]);
    }
    let chat = Rc::new(Chat::default());
    dock_all();
    let me_pane = chat.clone();
    // Frames that (re)load after this ask for nothing; they announce `ready`.
    listen(&js_sys::global(), "message", function(move |args| {
        let e = args.get(0);
        let data = get(&e, "data");
        let data = if data.is_string() { invoke(&get(&global("JSON"), "parse"), &[data]).unwrap_or(JsValue::NULL) } else { data };
        let from_term = text(&get(&data, "source")) == "comandos-term";
        let pane = text(&get(&data, "pane"));
        // A pane touched inside the terminal becomes this phone's target too.
        if from_term && text(&get(&data, "type")) == "pane-selected" && pane.starts_with('%')
            && get(&e, "source") == get(&frame(), "contentWindow")
        {
            let session = text(&global("activeTerm"));
            if !session.is_empty() {
                save(&session, &pane);
                me_pane.synced.replace(format!("{session}|{pane}"));
                me_pane.tick(true);
            }
        }
        let active_frame = get(&e, "source") == get(&frame(), "contentWindow");
        // The terminal says its keyboard mode: «Teclado directo» lights while it is on.
        if from_term && active_frame && text(&get(&data, "type")) == "keyboard" {
            keyboard_key();
        }
        // Typing over the terminal in draft mode lands in this composer.
        if from_term && active_frame && text(&get(&data, "type")) == "compose-focus" {
            let _ = call(&query(&id("cv-dock"), "textarea"), "focus", &[]);
        }
        if from_term && text(&get(&data, "type")) == "ready" {
            // A reloaded frame lost its per-client focus: select again, right away, so
            // this device's split wins over the one tmux attaches with.
            me_pane.synced.replace(String::new());
            me_pane.tick(true);
            let source = get(&e, "source");
            // Only session terminals hand their bar to this page. The side panel's
            // terminal keeps its own keys and draft: nothing here draws them for it.
            if !is_session_frame(&source) {
                return Ok(JsValue::UNDEFINED);
            }
            if let Ok(m) = invoke(&get(&global("JSON"), "parse"), &[DOCK.into()]) {
                let _ = call(&source, "postMessage", &[m, get(&global("location"), "origin")]);
            }
        }
        Ok(JsValue::UNDEFINED)
    }));
    let me = chat.clone();
    listen(&id("tab-chat"), "click", function(move |_| {
        if !me.on.get() && !has_term() {
            toast("Abre una sesión primero");
            return Ok(JsValue::UNDEFINED);
        }
        if me.on.get() && me.catching() {
            me.catch_stop();
        }
        me.show(!me.on.get());
        Ok(JsValue::UNDEFINED)
    }));
    let me = chat.clone();
    listen(&id("tab-catchup"), "click", function(move |_| {
        me.catch_toggle();
        Ok(JsValue::UNDEFINED)
    }));
    let me = chat.clone();
    let clicks = function(move |args| {
        let target = get(&args.get(0), "target");
        let button = call(&target, "closest", &["button".into()]).unwrap_or(JsValue::NULL);
        if !truthy(&button) {
            return Ok(JsValue::UNDEFINED);
        }
        let data = get(&button, "dataset");
        if let Ok(row) = text(&get(&data, "cvAsk")).parse::<usize>() {
            me.stay.set(truthy(&get(&data, "cvStay")));
            me.answer(row, None);
            return Ok(JsValue::UNDEFINED);
        }
        let hub_dec = text(&get(&data, "cvHub"));
        if !hub_dec.is_empty() {
            let id = text(&get(&data, "cvHubId"));
            me.decide_hub(id, hub_dec);
            return Ok(JsValue::UNDEFINED);
        }
        if let Ok(row) = text(&get(&data, "cvAskFree")).parse::<usize>() {
            let input = query(&closest(&button, ".cv-ask-free"), "input");
            let typed = text(&get(&input, "value")).trim().to_owned();
            if typed.is_empty() {
                let _ = call(&input, "focus", &[]);
            } else {
                me.stay.set(truthy(&get(&data, "cvStay")));
                me.answer(row, Some(typed));
            }
            return Ok(JsValue::UNDEFINED);
        }
        let act = text(&get(&data, "cvAct"));
        if !act.is_empty() {
            me.act(&act, &button);
            return Ok(JsValue::UNDEFINED);
        }
        if truthy(&get(&data, "cvGuardPop")) {
            let open = !me.guard_open.get();
            me.guard_open.set(open);
            if !open {
                me.guard_cancel_arm();
            }
            let session = text(&global("activeTerm"));
            if !session.is_empty() {
                let (pane, rows) = me.target(&session);
                me.paint_guard_chip(&session, &pane, &rows);
            }
            return Ok(JsValue::UNDEFINED);
        }
        let gp_act = text(&get(&data, "gpAction"));
        if !gp_act.is_empty() {
            let session = text(&get(&data, "session"));
            let pane = text(&get(&data, "pane"));
            me.guard_act(&gp_act, session, pane);
            return Ok(JsValue::UNDEFINED);
        }
        match text(&get(&data, "cv")).as_str() {
            "prev" | "next" => {
                me.guard_close_pop();
                let delta = if text(&get(&data, "cv")) == "prev" { -1 } else { 1 };
                if me.catching() {
                    me.catch_step(delta);
                } else {
                    step(delta);
                    me.tick(true);
                }
            }
            "more" => me.toggle_more(),
            _ => {}
        }
        let ext = text(&get(&data, "cvExt"));
        if !ext.is_empty() {
            me.guard_close_pop();
            let session = text(&global("activeTerm"));
            if !session.is_empty() {
                let _ = invoke(&global("openPaneExtensions"), &[session.into(), ext.into(), text(&get(&data, "cvH")).into()]);
            }
            return Ok(JsValue::UNDEFINED);
        }
        let close_pane = text(&get(&data, "cvClosePane"));
        if !close_pane.is_empty() {
            let session = text(&global("activeTerm"));
            if session.is_empty() {
                return Ok(JsValue::UNDEFINED);
            }
            let armed = text(&get(&data, "cvArmed")) == "1";
            if !armed {
                let _ = set(&data, "cvArmed", &"1".into());
                let _ = set(&button, "textContent", &"¿Cerrar?".into());
                let _ = call(&get(&button, "classList"), "add", &["armed".into()]);
                let btn = button.clone();
                let _ = invoke(&global("setTimeout"), &[function(move |_| {
                    let d = get(&btn, "dataset");
                    let _ = set(&d, "cvArmed", &"".into());
                    let _ = set(&btn, "textContent", &"×".into());
                    let _ = call(&get(&btn, "classList"), "remove", &["armed".into()]);
                    Ok(JsValue::UNDEFINED)
                }), 4000.into()]);
                return Ok(JsValue::UNDEFINED);
            }
            let _ = set(&data, "cvArmed", &"".into());
            let _ = set(&button, "disabled", &true.into());
            let _ = set(&button, "textContent", &"…".into());
            let me = me.clone();
            spawn_local(async move {
                let payload = json!({"session": session, "pane": close_pane, "closeTerminal": true});
                let body = from_utf16_json(&payload).unwrap_or(JsValue::NULL);
                let resp = request("POST", "/api/session/exit-pane", body).await;
                let ok = resp.as_ref().is_ok_and(|r| number(&get(r, "status")) == 200.0);
                if ok {
                    toast("Split cerrado");
                } else {
                    toast("No se pudo cerrar el split");
                }
                sf::refresh_now();
                me.tick(true);
            });
            return Ok(JsValue::UNDEFINED);
        }
        let pane = text(&get(&data, "cvPane"));
        if !pane.is_empty() {
            me.guard_close_pop();
            let session = text(&global("activeTerm"));
            if !session.is_empty() {
                save(&session, &pane);
                me.tick(true);
            }
        }
        let key = text(&get(&data, "cvKey"));
        if !key.is_empty() {
            me.key(&key);
        }
        let key = text(&get(&data, "key"));
        if !key.is_empty() {
            me.press(&key);
        }
        let action = text(&get(&data, "action"));
        if !action.is_empty() {
            me.action(&action);
        }
        Ok(JsValue::UNDEFINED)
    });
    for host in [el(), id("cv-head"), id("cv-dock")] {
        listen(&host, "click", clicks.clone());
    }
    // Close the 2B guard popover on outside click or Escape, and refresh 2B chip on feed polls.
    let me = chat.clone();
    listen(&doc(), "pointerdown", function(move |args| {
        if me.guard_open.get() {
            let target = get(&args.get(0), "target");
            if !truthy(&closest(&target, "[data-cv-guard-dialog],[data-cv-guard-pop]")) {
                me.guard_close_pop();
            }
        }
        Ok(JsValue::UNDEFINED)
    }));
    let me = chat.clone();
    listen(&js_sys::global(), "keydown", function(move |args| {
        if me.guard_open.get() && text(&get(&args.get(0), "key")) == "Escape" {
            me.guard_close_pop();
        }
        Ok(JsValue::UNDEFINED)
    }));
    let me = chat.clone();
    listen(&js_sys::global(), "comandos:feed", function(move |_| {
        let session = text(&global("activeTerm"));
        if !session.is_empty() {
            let (pane, rows) = me.target(&session);
            me.paint_guard_chip(&session, &pane, &rows);
        }
        Ok(JsValue::UNDEFINED)
    }));
    // Tapping a key or a pane chip leaves the keyboard and the draft's focus where they were.
    for row in [".cv-keys", ".cv-panes", ".cv-queue"] {
        listen(&query(&id("cv-dock"), row), "mousedown", function(|args| {
            let _ = call(&args.get(0), "preventDefault", &[]);
            Ok(JsValue::UNDEFINED)
        }));
    }
    let me = chat.clone();
    listen(&query(&id("cv-dock"), ".cv-compose"), "submit", function(move |args| {
        stop(&args.get(0));
        me.send();
        Ok(JsValue::UNDEFINED)
    }));
    let me = chat.clone();
    listen(&query(&id("cv-dock"), "textarea"), "keydown", function(move |args| {
        let e = args.get(0);
        let coarse = truthy(&call(&js_sys::global(), "matchMedia", &["(pointer:coarse)".into()]).map(|m| get(&m, "matches")).unwrap_or(JsValue::FALSE));
        if text(&get(&e, "key")) == "Enter" && !truthy(&get(&e, "shiftKey")) && !coarse {
            stop(&e);
            me.send();
        }
        Ok(JsValue::UNDEFINED)
    }));
    let area = query(&id("cv-dock"), "textarea");
    let grown = area.clone();
    listen(&area, "input", function(move |_| {
        grow(&grown);
        Ok(JsValue::UNDEFINED)
    }));
    let me = chat.clone();
    listen(&el(), "input", function(move |args| {
        if me.editing.borrow().is_some() {
            me.dirty.set(true);
        }
        let target = get(&args.get(0), "target");
        if let Ok(row) = text(&get(&get(&target, "dataset"), "cvAskFill")).parse::<usize>() {
            me.fill_later(row, text(&get(&target, "value")));
        }
        Ok(JsValue::UNDEFINED)
    }));
    // Enter in «Type something» answers with it, like its button.
    let me = chat.clone();
    listen(&el(), "keydown", function(move |args| {
        let e = args.get(0);
        let target = get(&e, "target");
        if text(&get(&e, "key")) != "Enter" || truthy(&get(&e, "isComposing")) {
            return Ok(JsValue::UNDEFINED);
        }
        if let Ok(row) = text(&get(&get(&target, "dataset"), "cvAskFill")).parse::<usize>() {
            stop(&e);
            let typed = text(&get(&target, "value")).trim().to_owned();
            if !typed.is_empty() {
                me.stay.set(truthy(&get(&get(&target, "dataset"), "cvStay")));
                me.answer(row, Some(typed));
            }
        }
        Ok(JsValue::UNDEFINED)
    }));
    let feed = query(&el(), ".cv-feed");
    let me = chat.clone();
    listen(&feed, "touchstart", function(move |args| {
        let e = args.get(0);
        // Scrolling code or a table sideways, editing, or selecting is not a swipe.
        let inside = closest(&get(&e, "target"), ".cv-code pre,.cv-table,[contenteditable=true],.cv-acts,.cv-code-head");
        if truthy(&inside) || selecting() {
            me.swipe.set(None);
            return Ok(JsValue::UNDEFINED);
        }
        let t = get(&get(&e, "touches"), "0");
        me.swipe.set(Some((number(&get(&t, "clientX")), number(&get(&t, "clientY")))));
        Ok(JsValue::UNDEFINED)
    }));
    let me = chat.clone();
    listen(&feed, "touchend", function(move |args| {
        let Some((x, y)) = me.swipe.take() else { return Ok(JsValue::UNDEFINED) };
        if selecting() {
            return Ok(JsValue::UNDEFINED);
        }
        let t = get(&get(&args.get(0), "changedTouches"), "0");
        let (dx, dy) = (number(&get(&t, "clientX")) - x, number(&get(&t, "clientY")) - y);
        let delta = swipe(dx, dy);
        if delta != 0 && me.catching() {
            me.catch_step(delta);
        } else if delta != 0 {
            step(delta);
        }
        Ok(JsValue::UNDEFINED)
    }));
    CHAT_HOOK.with(|slot| *slot.borrow_mut() = Some(chat.clone()));
    let me = chat.clone();
    let _ = invoke(&global("setInterval"), &[function(move |_| {
        me.tick(false);
        Ok(JsValue::UNDEFINED)
    }), 1000.into()]);
    let me = chat.clone();
    listen(&doc(), "visibilitychange", function(move |_| {
        me.tick(true);
        Ok(JsValue::UNDEFINED)
    }));
    let saved = call(&global("localStorage"), "getItem", &[STORE.into()]).ok().map(|v| text(&v));
    // Phones open in chat unless the person chose the terminal before.
    let phone = global("innerWidth").as_f64().is_some_and(|w| w <= 747.);
    if saved.as_deref() == Some("chat") || phone && saved.as_deref().unwrap_or("").is_empty() {
        chat.show(true);
    }
    Ok(())
}
fn has_term() -> bool {
    !text(&global("activeTerm")).is_empty()
}
thread_local! {
    static CHAT_HOOK: RefCell<Option<Rc<Chat>>> = const { RefCell::new(None) };
}
pub fn on_tab_switch() {
    CHAT_HOOK.with(|slot| {
        if let Some(chat) = slot.borrow().as_ref().cloned() {
            chat.tick(true);
        }
    });
}
}

/// One pane of the active session, from the `/states` rows.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct PaneRow {
    pub pane: String,
    pub agent: String,
    pub model: String,
    pub status: String,
    pub active: bool,
    /// The conversation's short title (`agentTitle`: Claude's, or the person's `/rename`).
    pub title: String,
    /// The agent account the pane runs on (`account`: «main», «relotto-jesus»).
    pub account: String,
}
/// «Claude · opus-5.5 · main»: the tool, its model and the account it runs on.
pub fn pane_detail(row: &PaneRow) -> String {
    let label = pane_label(row);
    match row.account.as_str() {
        "" | "unknown" => label,
        account if row.agent.is_empty() => label + " · " + account,
        account => format!("{label} · {account}"),
    }
}
/// The chip's text: the title over the detail, or the detail alone (escaped HTML).
pub fn chip_text(row: &PaneRow) -> String {
    use comandos_web_view::escape::text as esc;
    let detail = esc(&pane_detail(row));
    if row.title.is_empty() {
        format!("<span class=\"cv-pane-t\"><small>{detail}</small></span>")
    } else {
        format!("<span class=\"cv-pane-t\"><em>{}</em><small>{detail}</small></span>", esc(&row.title))
    }
}
/// A split pill's text: one short word (escaped HTML); the whole title is in the header.
pub fn pill_text(row: &PaneRow) -> String {
    use comandos_web_view::escape::text as esc;
    format!("<span class=\"cv-pane-t\"><em>{}</em></span>", esc(&pane_word(row)))
}
/// Words that never name a split on their own.
const FILLER: &[&str] = &[
    "de", "del", "la", "las", "el", "los", "en", "con", "para", "por", "a", "al", "y", "o", "u", "un", "una", "unos", "unas", "que", "se", "su", "sus",
    "lo", "le", "mi", "tu", "es", "the", "of", "and", "to", "for", "in", "on", "with",
];
/// One short word for a split's pill: the first name-like word after the first
/// (a capital, as in «Respuesta a Juna en Teams» → «Juna»), else the first word
/// that isn't filler; no title: the tool («Claude», «Terminal»). Same rule as the app.
pub fn pane_word(row: &PaneRow) -> String {
    let words: Vec<&str> = row
        .title
        .split_whitespace()
        .map(|w| w.trim_matches(|c: char| !c.is_alphanumeric()))
        .filter(|w| !w.is_empty() && !FILLER.contains(&w.to_lowercase().as_str()))
        .collect();
    let Some(first) = words.first() else {
        return pane_detail(row).split(" · ").next().unwrap_or_default().to_owned();
    };
    words.iter().skip(1).find(|w| w.chars().next().is_some_and(char::is_uppercase)).unwrap_or(first).to_string()
}
/// Tools whose pane header shows the account · MCP · skills chip.
pub fn ext_harness(agent: &str) -> bool {
    matches!(agent, "claude" | "codex" | "grok" | "opencode" | "agy" | "omp" | "muse")
}
/// The terminal header's chip in the chat dock: account, MCPs and skills; a tap opens
/// the pane's list (Cuenta · MCPs · Skills). `summary` is `/pane-extensions … summary=1`.
/// The header's MCP and skills marks (the app's plug and sparkles).
const PLUG: &str = "<svg viewBox=\"0 0 24 24\" aria-hidden=\"true\"><path d=\"M9 2v6M15 2v6M6 8h12v3a6 6 0 0 1-12 0V8zM12 17v5\"/></svg>";
const SPARK: &str = "<svg class=\"fill\" viewBox=\"0 0 24 24\" aria-hidden=\"true\"><path d=\"M11 3l1.8 5.2L18 10l-5.2 1.8L11 17l-1.8-5.2L4 10l5.2-1.8L11 3zM19 14l.9 2.6 2.6.9-2.6.9L19 21l-.9-2.6-2.6-.9 2.6-.9L19 14z\"/></svg>";
/// `localStorage` key for the persisted 5-style Markdown preference in Web Chat.
pub const MD_STYLE_KEY: &str = "comandos.chat.mdStyle";

/// The 5 user-approved Markdown reading styles (default: `lectura` = 1D).
pub const MD_STYLES: [(&str, &str); 5] = [
    ("lectura", "Lectura"),
    ("documento", "Documento"),
    ("terminal", "Terminal"),
    ("tarjetas", "Tarjetas"),
    ("denso", "Denso"),
];

pub fn normalize_md_style(raw: &str) -> &'static str {
    let lower = raw.trim().to_ascii_lowercase();
    for (key, _) in MD_STYLES {
        if key == lower {
            return key;
        }
    }
    "lectura"
}

/// Emoji-free 5-style Markdown `<select>` rendered in `#cv-head .cv-style-slot`.
pub fn md_style_select_html(current: &str) -> String {
    let cur = normalize_md_style(current);
    let opts: String = MD_STYLES
        .iter()
        .map(|(k, label)| {
            let sel = if *k == cur { " selected" } else { "" };
            format!("<option value=\"{k}\"{sel}>{label}</option>")
        })
        .collect();
    format!(
        "<select class=\"cv-style-sel\" data-cv-md-style=\"1\" aria-label=\"Estilo de lectura\" title=\"Estilo Markdown\">{opts}</select>"
    )
}

/// Compact zero-emoji MCP & skills summary for the 2B unified right-side chip.
pub fn mcp_short_summary(summary: &serde_json::Value) -> String {
    if summary["ok"] != true {
        return "MCPs · Skills".into();
    }
    let n = |v: &serde_json::Value| v.as_u64().unwrap_or(0);
    let on = n(&summary["mcps"]["on"]);
    let total = n(&summary["mcps"]["total"]);
    let sk = n(&summary["skills"]["on"]);
    let down = summary["mcps"]["down"].as_array().map_or(0, Vec::len);
    if down > 0 {
        format!("{on}/{total} MCP ({down} off) · {sk} sk")
    } else {
        format!("{on}/{total} MCP · {sk} sk")
    }
}

/// Entrega 1 (C · Pestañas): renders the split tabs row at the top of `#cv-head`.
pub fn split_tabs_html(rows: &[PaneRow], active_pane: &str) -> String {
    use comandos_web_view::escape::text as esc;
    if rows.is_empty() {
        return String::new();
    }
    let multi = rows.len() > 1;
    rows.iter()
        .enumerate()
        .map(|(i, r)| {
            let on = r.pane == active_pane || (active_pane.is_empty() && i == 0);
            let title = if r.title.is_empty() {
                pane_label(r)
            } else {
                r.title.clone()
            };
            let st_cls = match r.status.as_str() {
                "working" | "work" => "work",
                "waiting" | "ask" | "limit" => "wait",
                "done" => "done",
                _ => "idle",
            };
            let tab_btn = format!(
                "<button type=\"button\" role=\"tab\" class=\"cv-tab{}\" data-cv-pane=\"{}\" aria-selected=\"{on}\" title=\"{}\">\
                 <i class=\"cv-dot {st_cls}\" aria-hidden=\"true\"></i>{}\
                 <span>{}</span></button>",
                if on { " on" } else { "" },
                esc(&r.pane),
                esc(&chip_tooltip(r)),
                comandos_web_view::command_sidebar::logo_mark(&r.agent),
                esc(&title),
            );
            if multi {
                format!(
                    "<span class=\"cv-tab-wrap{}\">{tab_btn}<button type=\"button\" class=\"cv-tab-x\" data-cv-close-pane=\"{}\" title=\"Cerrar split\" aria-label=\"Cerrar split\">×</button></span>",
                    if on { " on" } else { "" },
                    esc(&r.pane),
                )
            } else {
                tab_btn
            }
        })
        .collect()
}

pub fn acct_chip(row: &PaneRow, summary: &serde_json::Value) -> String {
    use comandos_web_view::escape::text as esc;
    let n = |v: &serde_json::Value| v.as_u64().unwrap_or(0);
    let down = summary["mcps"]["down"].as_array().map_or(0, Vec::len);
    let (top, sub) = if summary["ok"] == true {
        (
            format!("{}/{} MCP", n(&summary["mcps"]["on"]), n(&summary["mcps"]["total"])),
            format!("{} skills", n(&summary["skills"]["on"])),
        )
    } else {
        ("MCPs".into(), "Skills".into())
    };
    let warn = if down > 0 { format!("<i class=\"down\">!{down}</i>") } else { String::new() };
    format!(
        "<button type=\"button\" class=\"cv-acct\" data-cv-ext=\"{}\" data-cv-h=\"{}\" title=\"Cuenta, MCPs y skills de este pane\"><span class=\"cv-pane-t\">{PLUG}<em>{top}{warn}</em>{SPARK}<small>{sub}</small></span></button>",
        esc(&row.pane),
        esc(&row.agent),
    )
}
/// The whole chip text on hover (the title may be cut on screen).
pub fn chip_tooltip(row: &PaneRow) -> String {
    if row.title.is_empty() { pane_detail(row) } else { format!("{} — {}", row.title, pane_detail(row)) }
}
pub fn pane_number(pane: &str) -> u64 {
    pane.trim_start_matches('%').parse().unwrap_or(u64::MAX)
}
/// The pane the phone writes to and reads as chat: the one saved for this tab while it
/// lives, else tmux's active one, else the first. A saved pane that closed gives way to
/// the next one (`true`: tell the person). No rows yet: keep what was saved.
pub fn choose(rows: &[PaneRow], saved: &str) -> (String, bool) {
    if rows.is_empty() || rows.iter().any(|r| r.pane == saved) {
        return (saved.to_owned(), false);
    }
    if !saved.is_empty() {
        let after = pane_number(saved);
        let next = rows.iter().find(|r| pane_number(&r.pane) > after).unwrap_or(&rows[0]);
        return (next.pane.clone(), true);
    }
    (rows.iter().find(|r| r.active).unwrap_or(&rows[0]).pane.clone(), false)
}
/// «2 · Claude · opus-5.5»: the split this device writes to, as the tab shows it (the
/// number only on a split, like the APK's tab bar). `None` without an agent.
pub fn split_label(rows: &[PaneRow], pane: &str) -> Option<String> {
    let i = rows.iter().position(|r| r.pane == pane).unwrap_or(0);
    let label = pane_label(rows.get(i)?);
    if label == "Terminal" {
        return None;
    }
    Some(if rows.len() > 1 { format!("{} · {label}", i + 1) } else { label })
}
/// One split to catch up on («Ponerse al día»), from `GET /session-feed`.
#[derive(Clone, Debug, PartialEq)]
pub struct CatchCard {
    pub session: String,
    pub label: String,
    /// tmux pane id; empty for a session the feed lists without panes.
    pub pane: String,
    pub waits: bool,
    pub ts: f64,
}
/// The splits to go through, like the APK's `buildCatchUpDeck`: every split that is not
/// working, those waiting for the person (a permission, a limit) first, then the ones
/// that finished, newest first. Busy splits and plain terminals stay out.
pub fn catch_up_deck(feed: &serde_json::Value) -> Vec<CatchCard> {
    let s = |v: &serde_json::Value, k: &str| v[k].as_str().unwrap_or("").to_owned();
    let waits = |state: &str| matches!(state, "ask" | "limit");
    let mut cards = Vec::new();
    for entry in feed["sessions"].as_array().into_iter().flatten() {
        let session = s(entry, "session");
        if session.is_empty() {
            continue;
        }
        let label = Some(s(entry, "label")).filter(|l| !l.is_empty()).unwrap_or_else(|| session.clone());
        let panes = entry["paneList"].as_array().cloned().unwrap_or_default();
        if panes.is_empty() {
            let state = s(entry, "state");
            if state != "work" {
                cards.push(CatchCard { pane: s(entry, "pane"), waits: waits(&state), ts: entry["ts"].as_f64().unwrap_or(0.), session, label });
            }
            continue;
        }
        let mut panes: Vec<&serde_json::Value> = panes.iter().collect();
        panes.sort_by_key(|p| pane_number(p["pane"].as_str().unwrap_or("")));
        for p in panes {
            let state = s(p, "state");
            if state == "work" || s(p, "agent").is_empty() {
                continue;
            }
            cards.push(CatchCard { session: session.clone(), label: label.clone(), pane: s(p, "pane"), waits: waits(&state), ts: p["ts"].as_f64().unwrap_or(0.) });
        }
    }
    cards.sort_by(|a, b| b.waits.cmp(&a.waits).then(b.ts.total_cmp(&a.ts)));
    cards
}
/// Where ‹ › leave the queue of `len` splits at `at`: before the first it stays put, past
/// the last one the queue ends (`None`).
/// The queue bar over the message box: «Al día 3 de 9», the forward key's text
/// («Terminar ✓» on the last split), and whether ‹ and that key end the queue.
pub fn catch_bar(at: usize, len: usize) -> (String, &'static str, bool, bool) {
    let last = at + 1 >= len;
    (format!("Al día {} de {}", at + 1, len), if last { "Terminar ✓" } else { "Siguiente ›" }, at == 0, last)
}
pub fn catch_next(at: usize, len: usize, delta: i32) -> Option<usize> {
    let next = at as i64 + i64::from(delta);
    if next < 0 {
        return Some(at);
    }
    (next < len as i64).then_some(next as usize)
}
/// One row of the menu an agent waits on (`ask.options` of `/chat/transcript`).
#[derive(Debug, Clone, PartialEq)]
pub struct AskRow {
    /// The digits («1»…), empty for an unnumbered row («Submit»).
    pub key: String,
    pub label: String,
    pub desc: Vec<String>,
    /// The terminal's cursor is on it.
    pub on: bool,
    /// Multiple choice: ticked or not.
    pub checked: Option<bool>,
    /// `option`, `free` («Type something»), `submit` or `chat` («Chat about this»).
    pub kind: String,
    /// What is typed in «Type something» on the screen.
    pub value: String,
}
/// Every row, in order: the row index is what `/chat/answer` moves the cursor to.
pub fn ask_rows(ask: &serde_json::Value) -> Vec<AskRow> {
    ask["options"]
        .as_array()
        .map(|list| {
            list.iter()
                .map(|o| AskRow {
                    key: o["key"].as_str().unwrap_or("").to_owned(),
                    label: o["label"].as_str().unwrap_or("").to_owned(),
                    desc: o["desc"].as_array().map(|d| d.iter().filter_map(|l| l.as_str()).map(str::to_owned).collect()).unwrap_or_default(),
                    on: o["on"] == true,
                    checked: o["checked"].as_bool(),
                    kind: o["kind"].as_str().unwrap_or("option").to_owned(),
                    value: o["value"].as_str().unwrap_or("").to_owned(),
                })
                .collect()
        })
        .unwrap_or_default()
}
/// The options a voice or a digit can name (numbered rows), for older callers.
pub fn ask_options(ask: &serde_json::Value) -> Vec<(String, String, bool)> {
    ask_rows(ask).into_iter().filter(|r| !r.key.is_empty()).map(|r| (r.key, r.label, r.on)).collect()
}
fn ask_detail(ask: &serde_json::Value) -> Vec<String> {
    ask["detail"]
        .as_array()
        .map(|d| d.iter().filter_map(|l| l.as_str()).filter(|l| !l.trim().is_empty()).map(str::to_owned).collect())
        .unwrap_or_default()
}
/// Tells «the same menu» from one that replaced it: the server's `sig` (what it asks
/// and offers, not the cursor nor the ticks). Empty when there is nothing to answer.
pub fn ask_signature(ask: &serde_json::Value) -> String {
    if ask_rows(ask).len() < 2 && ask_panel(ask).is_empty() {
        return String::new();
    }
    ask["sig"].as_str().unwrap_or("").to_owned()
}
/// The menu and where its cursor is: a panel the person works with the key row
/// (`/theme`, `/effort`) redraws its card as the cursor moves.
pub fn ask_drawn(ask: &serde_json::Value) -> String {
    let rows = ask_rows(ask);
    let at = rows.iter().position(|r| r.on).map_or(String::new(), |i| i.to_string());
    // Ticks and what is typed in «Type something» redraw it too.
    let marks: String = rows.iter().map(|r| match r.checked { Some(true) => 'x', Some(false) => 'o', None => '-' }).collect();
    let typed: Vec<&str> = rows.iter().filter(|r| r.kind == "free").map(|r| r.value.as_str()).collect();
    format!("{}:{at}:{marks}:{}", ask_signature(ask), typed.join("\u{1}"))
}
/// A Claude Code panel no row reader fits (`/memory`, `/mcp`), as its screen shows it.
pub fn ask_panel(ask: &serde_json::Value) -> Vec<String> {
    ask["panel"].as_array().map(|d| d.iter().filter_map(|l| l.as_str()).map(str::to_owned).collect()).unwrap_or_default()
}
/// The card for the menu an agent waits on, as the terminal draws it: its tabs, the
/// command or context, the question, every row (description under it, a box when it
/// is a multiple choice), a field for «Type something», «Chat about this» and «Submit».
/// A row answers with its index (`data-cv-ask`); the server moves the cursor to it.
pub fn ask_html(ask: &serde_json::Value) -> String {
    use comandos_web_view::escape::text as esc;
    let rows = ask_rows(ask);
    let opened = ask["opened"] == true;
    if rows.len() < 2 {
        let panel = ask_panel(ask);
        if panel.is_empty() {
            return String::new();
        }
        return format!(
            "<p class=\"cv-ask-title\">Menú abierto</p><pre class=\"cv-ask-panel\">{}</pre><p class=\"cv-ask-hint\">Muévete con las flechas y Tab de la barra; Enviar vacío es Enter y Esc lo cierra.</p>",
            esc(&panel.join("\n"))
        );
    }
    let detail = ask_detail(ask);
    let multi = ask["multi"] == true;
    let question = ask["question"].as_str().filter(|q| !q.trim().is_empty()).unwrap_or("El agente espera tu respuesta");
    let permission = ["proceed", "permit", "allow", "want to", "make this edit", "run"].iter().any(|w| question.to_lowercase().contains(w));
    let title = match (opened, permission) {
        (true, _) => "Menú abierto",
        (false, true) => "Pide permiso",
        (false, false) => "Te pregunta",
    };
    let mut html = format!("<p class=\"cv-ask-title\">{title}</p>");
    if let Some(tabs) = ask["tabs"].as_array().filter(|t| t.len() > 1) {
        html += "<div class=\"cv-ask-tabs\">";
        for t in tabs {
            let done = t["done"] == true;
            html += &format!(
                "<span class=\"cv-ask-tab{}\">{}{}</span>",
                if done { " done" } else { "" },
                if done { "✓ " } else { "" },
                esc(t["label"].as_str().unwrap_or(""))
            );
        }
        html += "</div>";
    }
    if !detail.is_empty() {
        html += &format!("<pre class=\"cv-ask-detail\">{}</pre>", esc(&detail.join("\n")));
    }
    html += &format!("<p class=\"cv-ask-q\">{}</p><div class=\"cv-ask-opts\">", esc(question));
    for (i, r) in rows.iter().enumerate() {
        let stay = if multi { " data-cv-stay" } else { "" };
        if r.kind == "free" {
            // In a multiple choice the row ticks as it fills; its button confirms it.
            let (tick, mark) = match r.checked {
                Some(true) => (" class=\"tick on\"", "✓".to_owned()),
                Some(false) => (" class=\"tick\"", String::new()),
                None if r.key.is_empty() => ("", "✎".to_owned()),
                None => ("", esc(&r.key)),
            };
            html += &format!(
                "<div class=\"cv-ask-free{}\"><b{tick}>{mark}</b><input type=\"text\" aria-label=\"Otra respuesta\" placeholder=\"Escribe otra respuesta…\" maxlength=\"2000\" enterkeyhint=\"{}\" value=\"{}\" data-cv-ask-fill=\"{i}\"{stay}><button type=\"button\" data-flat data-cv-ask-free=\"{i}\"{stay}>{}</button></div>",
                if r.on { " on" } else { "" },
                if multi { "done" } else { "send" },
                esc(&r.value),
                if multi { "Listo" } else { "Enviar" }
            );
            continue;
        }
        let class = match r.kind.as_str() {
            "chat" => " chat",
            "submit" => " submit",
            _ => "",
        };
        let (tick, mark) = match (r.kind.as_str(), r.checked) {
            ("submit", _) => ("", "↵".to_owned()),
            (_, Some(true)) => (" class=\"tick on\"", "✓".to_owned()),
            (_, Some(false)) => (" class=\"tick\"", String::new()),
            _ => ("", esc(&r.key)),
        };
        let label = if r.kind == "chat" { "Hablar de esto en el chat".to_owned() } else { esc(&r.label) };
        let desc: String = r.desc.iter().map(|d| format!("<small>{}</small>", esc(d))).collect();
        html += &format!(
            "<button type=\"button\" class=\"cv-ask-opt{class}{}\" data-flat data-cv-ask=\"{i}\"{}><b{tick}>{mark}</b><span><em>{label}</em>{desc}</span></button>",
            if r.on { " on" } else { "" },
            if multi && r.kind != "submit" { " data-cv-stay" } else { "" }
        );
    }
    html += "</div>";
    if multi {
        html += "<p class=\"cv-ask-hint\">Marca las que quieras; lo que escribas en «Otra respuesta» también se marca. Al final pulsa el botón azul.</p>";
    }
    html
}

/// Inline card for a pending MCP hub approval (Camino B): preview + primary action + Cancel.
pub fn hub_approval_html(hub: &serde_json::Value) -> String {
    use comandos_web_view::escape::text as esc;
    let id = hub["id"].as_str().unwrap_or("");
    if id.is_empty() {
        return String::new();
    }
    let server = hub["server"].as_str().unwrap_or("");
    let tool = hub["tool"].as_str().unwrap_or("");
    let preview = hub["preview"].as_str().unwrap_or("");
    let label = hub["actionLabel"]
        .as_str()
        .filter(|s| !s.trim().is_empty())
        .unwrap_or("Aprobar 1 vez");
    let heading = if label == "Enviar ahora" {
        "Confirmar envío"
    } else {
        "Confirmar acción"
    };
    let meta = if tool.is_empty() {
        server.to_owned()
    } else {
        format!("{server}/{tool}")
    };
    let mut html = format!(
        "<div class=\"cv-hub-head\"><p class=\"cv-hub-title\">{heading}</p><span class=\"cv-hub-meta\">{}</span></div>",
        esc(&meta)
    );
    if !preview.is_empty() {
        html += &format!("<pre class=\"cv-hub-prev\">{}</pre>", esc(preview));
    }
    let eid = esc(id);
    html += &format!(
        "<div class=\"cv-hub-acts\"><button type=\"button\" class=\"cv-hub-btn go\" data-flat data-cv-hub=\"approve\" data-cv-hub-id=\"{eid}\">{}</button><button type=\"button\" class=\"cv-hub-btn no\" data-flat data-cv-hub=\"deny\" data-cv-hub-id=\"{eid}\">Cancelar</button></div><p class=\"cv-hub-hint\">Confirmación de 1 uso en esta sesión. No necesitas ejecutar cc-approve.</p>",
        esc(label)
    );
    html
}
/// «Claude · opus-5.5», «Codex · gpt-6-astra», «Terminal».
pub fn pane_label(row: &PaneRow) -> String {
    let agent = match row.agent.as_str() {
        "" => return "Terminal".into(),
        "claude" => "Claude".to_owned(),
        "codex" => "Codex".to_owned(),
        "opencode" => "OpenCode".to_owned(),
        "omp" => "Oh My Pi".to_owned(),
        "muse" => "Muse Code".to_owned(),
        "agy" => "Antigravity".to_owned(),
        other => {
            let mut c = other.chars();
            c.next().map(|f| f.to_uppercase().chain(c).collect()).unwrap_or_default()
        }
    };
    let model = row.model.strip_prefix("claude-").unwrap_or(&row.model);
    let parts: Vec<&str> = model.split('-').collect();
    let model = match parts.as_slice() {
        [head @ .., a, b] if !head.is_empty() && a.bytes().all(|c| c.is_ascii_digit()) && b.bytes().all(|c| c.is_ascii_digit()) => {
            format!("{}-{a}.{b}", head.join("-"))
        }
        _ => model.to_owned(),
    };
    if model.is_empty() { agent } else { format!("{agent} · {model}") }
}

/// Where the collapsed view starts: the last agent answer (and what followed it), or
/// the last prompt while no answer exists yet.
pub fn cut(messages: &[(String, String)]) -> usize {
    messages
        .iter()
        .rposition(|(r, _)| r == "a")
        .or_else(|| messages.iter().rposition(|(r, _)| r == "u"))
        .unwrap_or(0)
}
/// A finger that moved mostly sideways and far enough changes session: +1 next, -1 back,
/// 0 for a scroll, a tap or a hesitant drag.
pub fn swipe(dx: f64, dy: f64) -> i32 {
    if dx.abs() > 70. && dx.abs() > dy.abs() * 2. {
        if dx < 0. { 1 } else { -1 }
    } else {
        0
    }
}
/// What the composer does with an answer of `POST /session/message` (`None`: no answer).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Verdict {
    Sent,
    /// Same `clientMessageId` again: the route never types a message twice.
    Retry,
    /// The server does not know the route: one plain `/send`.
    Legacy,
    Fail,
}
pub fn verdict(status: Option<u16>, code: &str, state: &str) -> Verdict {
    match status {
        None | Some(202) => Verdict::Retry,
        Some(200..=299) => Verdict::Sent,
        // The route's own 404s always carry a code (`session_gone`, `pane_gone`).
        Some(404) if code.is_empty() => Verdict::Legacy,
        // An uncertain receipt answers the same on every retry: the person decides.
        Some(500..) if state != "uncertain" => Verdict::Retry,
        Some(_) => Verdict::Fail,
    }
}
/// The draft after a failed send: the failed text first, then whatever was typed since.
pub fn restore(failed: &str, current: &str) -> String {
    if current.starts_with(failed) {
        current.to_owned()
    } else if current.trim().is_empty() {
        failed.to_owned()
    } else {
        format!("{failed}\n{current}")
    }
}
/// The draft after a delivered send: only what was typed after the sent text remains.
pub fn remaining(sent: &str, current: &str) -> String {
    match current.strip_prefix(sent) {
        Some(rest) => rest.trim_start_matches(['\n', '\r']).to_owned(),
        None => current.to_owned(),
    }
}
/// `clientMessageId` where `crypto.randomUUID` is missing (an insecure origin).
pub fn fallback_id(now_ms: f64, random: f64) -> String {
    format!("m{:x}-{:08x}", now_ms.max(0.) as u64, (random.clamp(0., 1.) * 4_294_967_295.) as u64)
}
/// The agent is still on it: the transcript moved recently and does not end in an answer.
pub fn working(messages: &[(String, String)], age: f64) -> bool {
    age < 90. && messages.last().is_some_and(|(r, _)| r != "a")
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn the_catch_up_deck_goes_split_by_split_waiting_first_busy_and_terminals_out() {
        let p = |id: &str, state: &str, ts: f64, agent: &str| serde_json::json!({"pane": id, "state": state, "ts": ts, "agent": agent});
        let feed = serde_json::json!({"now": 100, "sessions": [
            {"session": "a", "label": "Alfa", "state": "idle", "paneList": [p("%3", "idle", 50., "claude"), p("%1", "work", 90., "claude"), p("%2", "ask", 10., "claude")]},
            {"session": "b", "state": "idle", "paneList": [p("%7", "idle", 80., "claude"), p("%8", "idle", 99., "")]},
            {"session": "c", "state": "work", "pane": "%9"},
            {"session": "d", "state": "limit", "pane": "%4", "ts": 5},
        ]});
        let deck = catch_up_deck(&feed);
        let got: Vec<String> = deck.iter().map(|c| format!("{}{}", c.session, c.pane)).collect();
        assert_eq!(got, ["a%2", "d%4", "b%7", "a%3"]);
        assert_eq!(deck[0].label, "Alfa");
        assert_eq!(deck[2].label, "b", "no label: the session's name");
        assert!(catch_up_deck(&serde_json::Value::Null).is_empty());
    }
    #[test]
    fn the_catch_up_queue_walks_forward_and_back_and_ends_after_the_last_split() {
        assert_eq!(catch_next(0, 2, -1), Some(0), "the first split stays put going back");
        assert_eq!(catch_next(0, 2, 1), Some(1));
        assert_eq!(catch_next(1, 2, -1), Some(0));
        assert_eq!(catch_next(1, 2, 1), None, "past the last split the queue ends");
        assert_eq!(catch_bar(0, 3), ("Al día 1 de 3".to_owned(), "Siguiente ›", true, false));
        assert_eq!(catch_bar(2, 3), ("Al día 3 de 3".to_owned(), "Terminar ✓", false, true));
    }
    #[test]
    fn the_tab_names_the_split_this_device_writes_to() {
        let rows = vec![row("%2", "claude", "claude-opus-4-8", true), row("%9", "claude", "claude-fable-5-2", false)];
        assert_eq!(split_label(&rows, "%9").as_deref(), Some("2 · Claude · fable-5.2"));
        assert_eq!(split_label(&rows, "%2").as_deref(), Some("1 · Claude · opus-4.8"));
        assert_eq!(split_label(&rows, "%gone").as_deref(), Some("1 · Claude · opus-4.8"), "a closed split: the first");
        let one = vec![row("%4", "claude", "claude-opus-5-5", true)];
        assert_eq!(split_label(&one, "%4").as_deref(), Some("Claude · opus-5.5"), "no number without a split");
        assert_eq!(split_label(&[row("%1", "", "", true)], "%1"), None, "a plain terminal keeps the old label");
        assert_eq!(split_label(&[], "%1"), None);
    }
    #[test]
    fn the_menu_card_draws_every_row_and_answers_by_index() {
        let ask = serde_json::json!({
            "question": "¿Qué imágenes <debe> mostrar?", "detail": [], "multi": false, "sig": "abc123",
            "tabs": [{"label":"Imágenes","done":false},{"label":"Submit","done":true}],
            "options": [
                {"key":"1","label":"Solo internet","desc":["Enlaces http(s)."],"on":true,"checked":null,"kind":"option"},
                {"key":"2","label":"Cualquier ruta","desc":[],"on":false,"checked":null,"kind":"option"},
                {"key":"3","label":"Type something.","desc":[],"on":false,"checked":null,"kind":"free"},
                {"key":"4","label":"Chat about this","desc":[],"on":false,"checked":null,"kind":"chat"}
            ]});
        assert_eq!(ask_signature(&ask), "abc123");
        assert_eq!(ask_rows(&ask).len(), 4);
        let html = ask_html(&ask);
        assert!(html.contains("¿Qué imágenes &lt;debe&gt; mostrar?"), "escaped");
        assert!(html.contains("data-cv-ask=\"0\"") && html.contains("data-cv-ask=\"1\""));
        assert!(html.contains("<small>Enlaces http(s).</small>"));
        assert!(html.contains("data-cv-ask-free=\"2\""), "a field for «Type something»");
        assert!(html.contains("Hablar de esto en el chat"));
        assert!(html.contains("cv-ask-tab done"));
        let multi = serde_json::json!({"question":"q","sig":"s","multi":true,"options":[
            {"key":"1","label":"A","checked":true,"kind":"option"},
            {"key":"2","label":"B","checked":false,"kind":"option"},
            {"key":"","label":"Submit","kind":"submit","on":true}]});
        let m = ask_html(&multi);
        assert!(m.contains("<b class=\"tick on\">✓</b>") && m.contains("<b class=\"tick\"></b>") && m.contains("cv-ask-opt submit on"));
        assert_eq!(ask_signature(&serde_json::Value::Null), "");
        assert_eq!(ask_options(&multi).len(), 2, "unnumbered rows are not digits");
    }
    #[test]
    fn type_something_shows_what_is_typed_and_ticks_in_a_multiple_choice() {
        let multi = serde_json::json!({"question":"Qué frutas?","sig":"s","multi":true,"options":[
            {"key":"1","label":"Uva","checked":true,"kind":"option","on":false},
            {"key":"2","label":"Mango","checked":true,"kind":"free","value":"Mango","on":true},
            {"key":"","label":"Next","kind":"submit","on":false}]});
        let html = ask_html(&multi);
        assert!(html.contains("value=\"Mango\"") && html.contains("data-cv-ask-fill=\"1\""), "{html}");
        assert!(html.contains("cv-ask-free on\"><b class=\"tick on\">✓</b>"), "{html}");
        assert!(html.contains(">Listo</button>"));
        let mut changed = multi.clone();
        changed["options"][1]["value"] = "Mangos".into();
        assert_ne!(ask_drawn(&changed), ask_drawn(&multi), "what is typed redraws the card");
        let mut unticked = multi.clone();
        unticked["options"][0]["checked"] = false.into();
        assert_ne!(ask_drawn(&unticked), ask_drawn(&multi), "a tick redraws the card");
        assert_eq!(ask_signature(&changed), ask_signature(&multi), "but it is the same menu");
        let single = serde_json::json!({"question":"Qué color?","sig":"c","multi":false,"options":[
            {"key":"1","label":"Rojo","kind":"option","on":true},
            {"key":"2","label":"Type something else","kind":"free","value":""}]});
        let one = ask_html(&single);
        assert!(one.contains("<b>2</b>") && one.contains(">Enviar</button>") && one.contains("value=\"\""));
    }
    #[test]
    fn a_panel_the_person_opened_draws_its_rows_or_its_screen() {
        let effort = serde_json::json!({"question":"Effort","sig":"e1","opened":true,"across":true,"panel":[],"options":[
            {"key":"1","label":"low","kind":"option","on":false},
            {"key":"2","label":"high","kind":"option","on":true}]});
        let html = ask_html(&effort);
        assert!(html.contains("Menú abierto") && html.contains("cv-ask-opt on"));
        let moved = serde_json::json!({"question":"Effort","sig":"e1","opened":true,"options":[
            {"key":"1","label":"low","kind":"option","on":true},
            {"key":"2","label":"high","kind":"option","on":false}]});
        assert_eq!(ask_signature(&moved), ask_signature(&effort), "same menu to answer");
        assert_ne!(ask_drawn(&moved), ask_drawn(&effort), "but the card follows the cursor");
        let memory = serde_json::json!({"question":"Memory","sig":"m1","opened":true,"options":[],
            "panel":["Memory","","❯ User <instructions>","↑/↓ to navigate · Esc to close"]});
        assert_eq!(ask_signature(&memory), "m1");
        let html = ask_html(&memory);
        assert!(html.contains("cv-ask-panel") && html.contains("❯ User &lt;instructions&gt;"));
        assert!(!html.contains("data-cv-ask="), "nothing to tap: the key row works it");
    }
    fn m(r: &str, t: &str) -> (String, String) {
        (r.into(), t.into())
    }
    fn row(pane: &str, agent: &str, model: &str, active: bool) -> PaneRow {
        PaneRow { pane: pane.into(), agent: agent.into(), model: model.into(), active, ..PaneRow::default() }
    }
    #[test]
    fn the_account_chip_shows_mcps_and_skills_and_opens_the_list() {
        let mut r = row("%7", "claude", "", false);
        r.account = "main".into();
        let waiting = acct_chip(&r, &serde_json::Value::Null);
        assert!(waiting.contains("data-cv-ext=\"%7\"") && waiting.contains("<em>MCPs</em>") && waiting.contains("</svg><small>Skills</small>"), "{waiting}");
        let s = serde_json::json!({"ok":true,"mcps":{"on":34,"total":40,"down":["a","b"]},"skills":{"on":136}});
        let html = acct_chip(&r, &s);
        assert!(html.contains("<em>34/40 MCP<i class=\"down\">!2</i></em>"), "{html}");
        assert!(!html.contains('⚠'), "zero emojis");
        assert!(html.contains("</svg><small>136 skills</small>"), "{html}");
        assert_eq!(mcp_short_summary(&s), "34/40 MCP (2 off) · 136 sk");
        assert_eq!(mcp_short_summary(&serde_json::Value::Null), "MCPs · Skills");
        assert!(!ext_harness("") && ext_harness("codex"));
    }
    #[test]
    fn split_tabs_render_c_pestanas_row_without_emojis() {
        let mut r1 = row("%1", "claude", "claude-opus-5-5", true);
        r1.title = "Grill UX".into();
        r1.status = "working".into();
        let mut r2 = row("%2", "codex", "gpt-6", false);
        r2.status = "waiting".into();
        let html = split_tabs_html(&[r1, r2], "%1");
        assert!(html.contains("class=\"cv-tab on\""), "{html}");
        assert!(html.contains("data-cv-pane=\"%1\""));
        assert!(html.contains("data-cv-pane=\"%2\""));
        assert!(html.contains("Grill UX"));
        assert!(html.contains("Codex · gpt-6"));
        assert!(html.contains("cv-dot work"));
        assert!(html.contains("cv-dot wait"));
    }
    #[test]
    fn markdown_five_style_switcher_defaults_to_lectura_and_is_emoji_free() {
        assert_eq!(normalize_md_style(""), "lectura");
        assert_eq!(normalize_md_style("unknown"), "lectura");
        assert_eq!(normalize_md_style("DOCUMENTO"), "documento");
        assert_eq!(normalize_md_style("terminal"), "terminal");
        assert_eq!(normalize_md_style("tarjetas"), "tarjetas");
        assert_eq!(normalize_md_style("denso"), "denso");
        let sel = md_style_select_html("tarjetas");
        assert!(sel.contains("data-cv-md-style=\"1\""), "{sel}");
        assert!(sel.contains("<option value=\"lectura\">Lectura</option>"));
        assert!(sel.contains("<option value=\"documento\">Documento</option>"));
        assert!(sel.contains("<option value=\"terminal\">Terminal</option>"));
        assert!(sel.contains("<option value=\"tarjetas\" selected>Tarjetas</option>"));
        assert!(sel.contains("<option value=\"denso\">Denso</option>"));
    }
    #[test]
    fn a_pill_names_its_split_with_one_word() {
        let mut r = row("%7", "claude", "claude-opus-5-5", false);
        assert_eq!(pane_word(&r), "Claude");
        for (title, word) in [
            ("Respuesta a Juna en Teams", "Juna"),
            ("Matriz de notificaciones para feature testing", "Matriz"),
            ("«Video» de reportería v3", "Video"),
        ] {
            r.title = title.into();
            assert_eq!(pane_word(&r), word);
        }
        r.title = "<b>Hola</b>".into();
        assert_eq!(pill_text(&r), "<span class=\"cv-pane-t\"><em>b&gt;Hola&lt;/b</em></span>");
    }
    #[test]
    fn a_split_chip_names_its_conversation_and_account() {
        let mut r = row("%7", "claude", "claude-opus-5-5", false);
        assert_eq!(chip_text(&r), "<span class=\"cv-pane-t\"><small>Claude · opus-5.5</small></span>");
        r.account = "relotto-jesus".into();
        r.title = "Arreglo <del> dictado".into();
        assert_eq!(pane_detail(&r), "Claude · opus-5.5 · relotto-jesus");
        assert_eq!(
            chip_text(&r),
            "<span class=\"cv-pane-t\"><em>Arreglo &lt;del&gt; dictado</em><small>Claude · opus-5.5 · relotto-jesus</small></span>"
        );
        assert_eq!(chip_tooltip(&r), "Arreglo <del> dictado — Claude · opus-5.5 · relotto-jesus");
        r.account = "unknown".into();
        assert_eq!(pane_detail(&r), "Claude · opus-5.5");
    }
    #[test]
    fn the_phone_keeps_its_pane_and_moves_on_when_it_closes() {
        let rows = [row("%7", "claude", "", false), row("%39", "claude", "", true), row("%44", "", "", false)];
        assert_eq!(choose(&rows, ""), ("%39".into(), false), "first time: tmux's active pane");
        assert_eq!(choose(&rows, "%7"), ("%7".into(), false), "a saved pane wins over tmux focus");
        assert_eq!(choose(&rows, "%40"), ("%44".into(), true), "closed: the next one, with a notice");
        assert_eq!(choose(&rows, "%99"), ("%7".into(), true), "closed last: wrap to the first");
        assert_eq!(choose(&[], "%7"), ("%7".into(), false), "rows not loaded yet: keep it");
        assert_eq!(choose(&rows[..1], ""), ("%7".into(), false));
    }
    #[test]
    fn pane_chips_name_agent_and_model() {
        assert_eq!(pane_label(&row("%1", "claude", "claude-opus-5-5", false)), "Claude · opus-5.5");
        assert_eq!(pane_label(&row("%1", "claude", "claude-fable-5-1", false)), "Claude · fable-5.1");
        assert_eq!(pane_label(&row("%1", "codex", "gpt-6-astra", false)), "Codex · gpt-6-astra");
        assert_eq!(pane_label(&row("%1", "codex", "gpt-6.1-sol", false)), "Codex · gpt-6.1-sol");
        assert_eq!(pane_label(&row("%1", "claude", "", false)), "Claude");
        assert_eq!(pane_label(&row("%1", "", "", false)), "Terminal");
        assert_eq!(pane_label(&row("%1", "grok", "", false)), "Grok");
    }
    #[test]
    fn only_a_clear_sideways_swipe_changes_session() {
        assert_eq!(swipe(-120., 10.), 1);
        assert_eq!(swipe(120., -20.), -1);
        assert_eq!(swipe(-60., 0.), 0, "too short");
        assert_eq!(swipe(-100., 80.), 0, "mostly a scroll");
        assert_eq!(swipe(0., 0.), 0, "a tap");
    }
    #[test]
    fn a_failed_send_never_loses_the_draft() {
        assert_eq!(restore("hola", ""), "hola");
        assert_eq!(restore("hola", "hola"), "hola", "still in the box");
        assert_eq!(restore("hola", "hola y más"), "hola y más");
        assert_eq!(restore("hola", "nuevo"), "hola\nnuevo", "failed text first");
        assert_eq!(remaining("hola", "hola"), "");
        assert_eq!(remaining("hola", "hola\nsigue"), "sigue");
        assert_eq!(remaining("hola", "otra cosa"), "otra cosa", "edited: keep it");
    }
    #[test]
    fn only_network_errors_retry_and_old_servers_fall_back_once() {
        assert_eq!(verdict(Some(200), "", "delivered"), Verdict::Sent);
        assert_eq!(verdict(None, "", ""), Verdict::Retry);
        assert_eq!(verdict(Some(202), "", "delivering"), Verdict::Retry);
        assert_eq!(verdict(Some(502), "", ""), Verdict::Retry);
        assert_eq!(verdict(Some(503), "unavailable", "rejected"), Verdict::Retry);
        assert_eq!(verdict(Some(500), "partial", "uncertain"), Verdict::Fail);
        assert_eq!(verdict(Some(404), "pane_gone", "rejected"), Verdict::Fail);
        assert_eq!(verdict(Some(404), "", ""), Verdict::Legacy);
        assert_eq!(verdict(Some(409), "pane_busy", "rejected"), Verdict::Fail);
        assert_eq!(verdict(Some(401), "", ""), Verdict::Fail);
        assert_eq!(verdict(Some(422), "invalid", "rejected"), Verdict::Fail);
    }
    #[test]
    fn fallback_ids_fit_the_server_rule() {
        let id = fallback_id(1_791_115_200_000., 0.5);
        assert!(id.len() <= 64 && id.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-'), "{id}");
        assert_ne!(id, fallback_id(1_791_115_200_000., 0.25));
    }
    #[test]
    fn collapsed_view_starts_at_the_last_answer() {
        let list = [m("u", "a"), m("a", "b"), m("u", "c"), m("t", "Bash"), m("a", "d"), m("t", "Read")];
        assert_eq!(cut(&list), 4);
        assert_eq!(cut(&list[..4]), 1);
        assert_eq!(cut(&[m("t", "x"), m("u", "y")]), 1);
        assert!(working(&list, 5.));
        assert!(!working(&list, 600.));
        assert!(!working(&list[..5], 5.));
    }
    #[test]
    fn hub_approval_card_renders_send_and_cancel_actions() {
        let html = hub_approval_html(&serde_json::json!({
            "id": "ha-42",
            "server": "whatsapp",
            "tool": "send_message",
            "preview": "Para: <contacto>\nMensaje: Hola",
            "actionLabel": "Enviar ahora"
        }));
        assert!(html.contains("Confirmar envío"), "{html}");
        assert!(html.contains("whatsapp/send_message"), "{html}");
        assert!(html.contains("Para: &lt;contacto&gt;"), "{html}");
        assert!(html.contains("data-cv-hub=\"approve\" data-cv-hub-id=\"ha-42\">Enviar ahora<"), "{html}");
        assert!(html.contains("data-cv-hub=\"deny\" data-cv-hub-id=\"ha-42\">Cancelar<"), "{html}");
        assert!(hub_approval_html(&serde_json::Value::Null).is_empty());
    }
}
