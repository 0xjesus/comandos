//! «Ficha viva» glue (design/ficha-viva-spec.md §2–4): polls `GET /session-feed`, paints the
//! K5 marks on the remote top-bar tiles (`#tabbar .apptab`), the «Sesiones» feed of the
//! left sidebar, the B4 preview card (hover; long press on touch) and posts
//! `POST /session-seen` for the session open in the remote.
//!
//! Model and HTML live in `comandos_web_view::session_feed` (host-tested). Here: state,
//! timers and events.
//!
//! - Remote (`WEBTERM`): tiles and feed are both in the page; hovering one highlights the
//!   other. A row opens the session like a tab and selects its pane in the frame.
//! - Desktop app (`inApp()`): the top bar is native GTK. A row asks the app to open the
//!   session (`{session, win, label}`, then `/terminal-panes` select, like the notices),
//!   row hover is sent as `{"feedHover": "<session>"}` (`""` on leave) and the app
//!   highlights a row through `window.ComandosFeed.hover(session)`. The app posts «seen».
//! - Absent route (404 until the server ships it): nothing new shows and polling backs off.
use crate::components::web_support::*;
use comandos_web_dom::port::*;
use comandos_web_view::handoff_job as hj;
use comandos_web_view::session_feed as view;
use serde_json::json;
use std::cell::RefCell;
use wasm_bindgen::{JsCast, JsValue};
use wasm_bindgen_futures::spawn_local;

const POLL_MS: f64 = 2500.0;
/// The route answered but is not the feed (old server): look again later, quietly.
const ABSENT_MS: f64 = 60_000.0;
const OFFLINE_MS: f64 = 10_000.0;
const PEEK_DELAY_MS: f64 = 350.0;
const PEEK_GRACE_MS: f64 = 150.0;
const LONG_PRESS_MS: f64 = 450.0;
/// `comandos-notifyd` `choose`: the digit, then `Enter` 250 ms later.
const CHOOSE_DELAY_MS: f64 = 250.0;
const SEEN_THROTTLE_MS: f64 = 2000.0;
const CHIP_KEY: &str = "comandos.feed.chip";
/// `GET /api/session/handoff-status` while a job of the pane on screen runs, and the
/// slower pace after rounds in a row without an answer.
const HJ_POLL_MS: f64 = 500.0;
const HJ_POLL_SLOW_MS: f64 = 5000.0;
const HJ_FAILS_BEFORE_SLOW: u8 = 4;
/// A status round older than this no longer blocks the next one (a request that never ended).
const HJ_ROUND_STALE_MS: f64 = 10_000.0;
/// How long «Forzar handoff» stays on offer after a `busy_children` refusal.
const HJ_FORCE_MS: f64 = 12_000.0;
const HJ_HIDDEN_MAX: usize = 16;
/// How long a POST may take before the pane is unlocked: `async: true` and job actions
/// answer in 1-3 s; `exit-pane` waits for the agent on the server (up to ~64 s).
const HJ_POST_MS: f64 = 20_000.0;
const HJ_EXIT_MS: f64 = 80_000.0;

struct Peek {
    session: String,
    touch: bool,
    el: JsValue,
}

#[derive(Default)]
struct Feed {
    data: Option<view::Feed>,
    last_raw: String,
    chip: view::Chip,
    busy: bool,
    until: f64,
    hover: String,
    peek: Option<Peek>,
    peek_timer: Option<JsValue>,
    hide_timer: Option<JsValue>,
    press_timer: Option<JsValue>,
    press: Option<(f64, f64)>,
    swallow_click: bool,
    seen: (String, f64),
    started: bool,
    key_listener: Option<JsValue>,
    frames: Vec<JsValue>,
    pg_folded_keys: Vec<String>,
    pg_last_session: String,
    pg_last_html: String,
    pg_armed_close: bool,
    pg_confirm_timer: Option<JsValue>,
    pg_status: Option<(String, bool)>,
    pg_status_timer: Option<JsValue>,
    /// Handoff/exit jobs by pane: the feed, the POST answers and the status polls, merged.
    hj: hj::Jobs,
    /// `session|pane` with a POST of this page on its way.
    hj_posting: Vec<String>,
    /// The `busy_children` refusal that may be forced, and when the offer ends.
    hj_force: Option<(hj::ForceOffer, f64)>,
    hj_force_timer: Option<JsValue>,
    /// Finished jobs hidden here («Cerrar aviso» on a done job), by id.
    hj_hidden: Vec<String>,
    /// The one status timer, its callback (made once) and the round on its way (0: none).
    hj_timer: Option<JsValue>,
    hj_tick: Option<JsValue>,
    hj_round: f64,
    hj_fails: u8,
}

thread_local! {
    static FEED: RefCell<Feed> = RefCell::new(Feed::default());
}

/// Runs `f` on the state unless it is already borrowed (a re-entrant event): then skips.
fn with<R: Default>(f: impl FnOnce(&mut Feed) -> R) -> R {
    FEED.with(|c| {
        c.try_borrow_mut()
            .map(|mut s| f(&mut s))
            .unwrap_or_default()
    })
}

fn now_ms() -> f64 {
    js_sys::Date::now()
}
fn text(v: &JsValue) -> String {
    if truthy(v) {
        utf16_string(v)
    } else {
        String::new()
    }
}
fn has_class(el: &JsValue, k: &str) -> bool {
    call(&get(el, "classList"), "contains", &[k.into()]).is_ok_and(|v| truthy(&v))
}
fn closest(el: &JsValue, selector: &str) -> JsValue {
    if !truthy(el) {
        return JsValue::NULL;
    }
    call(el, "closest", &[selector.into()]).unwrap_or(JsValue::NULL)
}
fn in_app() -> bool {
    invoke(&global("inApp"), &[]).is_ok_and(|v| truthy(&v))
}
fn remote() -> bool {
    truthy(&global("WEBTERM"))
}
fn visible() -> bool {
    get(&doc(), "visibilityState").as_string().as_deref() != Some("hidden")
        && !truthy(&global("__appLeftHidden"))
}
fn day_start() -> f64 {
    let d = js_sys::Date::new_0();
    d.set_hours(0);
    d.set_minutes(0);
    d.set_seconds(0);
    d.set_milliseconds(0);
    d.get_time() / 1000.0
}
fn sleep(ms: f64) -> JsValue {
    js_sys::Promise::new(&mut |resolve, _| {
        later(resolve.into(), ms);
    })
    .into()
}
fn post(message: serde_json::Value) {
    let handler = get(&get(&global("webkit"), "messageHandlers"), "centro");
    if truthy(&handler) {
        let _ = call(
            &handler,
            "postMessage",
            &[utf16_value(&message.to_string())],
        );
    }
}
fn entry(session: &str) -> Option<view::Entry> {
    with(|s| {
        s.data
            .as_ref()
            .and_then(|d| d.sessions.iter().find(|e| e.session == session).cloned())
    })
}
/// The account a tab shows after its model, and its tooltip (see
/// `view::Entry::tab_account`): the split `pane`'s, else every split's.
pub fn tab_account(session: &str, pane: Option<&str>) -> (String, String) {
    entry(session).map(|e| e.tab_account(pane, english())).unwrap_or_default()
}

/// Live `GuardHealth` for `(session, pane)` from `/session-feed`.
pub fn guard_health(session: &str, pane: Option<&str>) -> view::GuardHealth {
    entry(session)
        .map(|e| e.pane_guard_health(pane).clone())
        .unwrap_or_default()
}

/// Refreshes the pane-scoped 3E guard when the user switches sessions or splits.
pub fn notify_pane_changed() {
    paint_pane_guard();
}

/// Triggers an immediate `/session-feed` poll (for example after a guard action).
pub fn refresh_now() {
    with(|s| s.until = 0.0);
    let _ = tick();
}
fn feed_now() -> f64 {
    with(|s| s.data.as_ref().map(|d| d.now).unwrap_or_default())
}

/// Publishes `window.ComandosFeed` and starts polling once the page is a real document.
pub fn install() -> Result<(), JsValue> {
    let api = object();
    method(&api, "hover", |a| {
        set_hover(&text(&a.get(0)), false);
        Ok(JsValue::UNDEFINED)
    })?;
    method(&api, "guardHealth", |a| {
        let session = text(&a.get(0));
        let pane = text(&a.get(1));
        let g = guard_health(&session, (!pane.is_empty()).then_some(pane.as_str()));
        Ok(from_utf16_json(&json!({
            "status": g.severity(),
            "sleepActive": g.sleep_active,
            "tokens": g.tokens,
            "hubActive": g.hub_active,
            "label": g.label,
            "shortLabel": g.short_label(),
        }))
        .unwrap_or(JsValue::NULL))
    })?;
    method(&api, "refresh", |_| {
        refresh_now();
        Ok(JsValue::UNDEFINED)
    })?;
    set(&js_sys::global(), "ComandosFeed", &api)?;
    // Only a browser document with fetch polls (not the node contract tests).
    if !global("fetch").is_function() || get(&doc(), "visibilityState").as_string().is_none() {
        return Ok(());
    }
    if get(&doc(), "readyState").as_string().as_deref() == Some("loading") {
        listen(&doc(), "DOMContentLoaded", function(|_| start()));
    } else {
        later(function(|_| start()), 0.0);
    }
    Ok(())
}

fn start() -> Result<JsValue, JsValue> {
    if with(|s| std::mem::replace(&mut s.started, true)) {
        return Ok(JsValue::UNDEFINED);
    }
    if let Ok(saved) = call(
        &get(&js_sys::global(), "localStorage"),
        "getItem",
        &[CHIP_KEY.into()],
    ) {
        let chip = view::Chip::parse(&text(&saved));
        with(|s| s.chip = chip);
    }
    call(
        &js_sys::global(),
        "setInterval",
        &[function(|_| tick()), POLL_MS.into()],
    )?;
    // The project icons arrived or the tint changed: paint the list again.
    listen(
        &js_sys::global(),
        "comandos:looks",
        function(|_| {
            paint_feed();
            Ok(JsValue::UNDEFINED)
        }),
    );
    listen(
        &doc(),
        "visibilitychange",
        function(|_| {
            if visible() {
                with(|s| s.until = 0.0);
                tick()?;
            } else {
                hide_peek();
            }
            // Hidden: the status timer stops. Shown again: it resumes if a job still runs.
            hj_schedule();
            Ok(JsValue::UNDEFINED)
        }),
    );
    let keys = function(|a| on_key(&a.get(0)));
    with(|s| s.key_listener = Some(keys.clone()));
    call(
        &js_sys::global(),
        "addEventListener",
        &["keydown".into(), keys, true.into()],
    )?;
    call(
        &doc(),
        "addEventListener",
        &[
            "pointerdown".into(),
            function(|a| {
                let target = get(&a.get(0), "target");
                let outside = with(|s| {
                    s.peek.as_ref().is_some_and(|p| {
                        p.touch
                            && !call(&p.el, "contains", std::slice::from_ref(&target))
                                .is_ok_and(|v| truthy(&v))
                    })
                });
                if outside {
                    hide_peek();
                }
                Ok(JsValue::UNDEFINED)
            }),
            true.into(),
        ],
    )?;
    tick()
}

fn tick() -> Result<JsValue, JsValue> {
    bind_bar();
    bind_feed();
    if !visible() || has_class(&get(&doc(), "body"), "only-panel") {
        return Ok(JsValue::UNDEFINED);
    }
    let go = with(|s| {
        if s.busy || now_ms() < s.until {
            false
        } else {
            s.busy = true;
            true
        }
    });
    if !go {
        return Ok(JsValue::UNDEFINED);
    }
    spawn_local(async {
        let result = request("GET", "/session-feed", JsValue::UNDEFINED).await;
        let status = result
            .as_ref()
            .map(|r| number(&get(r, "status")))
            .unwrap_or(0.0);
        let raw_200 = match &result {
            Ok(r) if status == 200.0 => js_sys::JSON::stringify(&get(r, "body"))
                .ok()
                .and_then(|s| s.as_string()),
            _ => None,
        };
        if let Some(ref raw) = raw_200 {
            let unchanged = with(|s| {
                if s.data.is_some() && s.last_raw == *raw {
                    s.busy = false;
                    s.until = 0.0;
                    true
                } else {
                    false
                }
            });
            if unchanged {
                return;
            }
        }
        let parsed = match &result {
            Ok(r) if status == 200.0 => view::parse(&to_utf16_json(&get(r, "body"))),
            _ => None,
        };
        // No route on this server (404 until it ships) or a page that is not the feed.
        // Anything else (offline, 401, 5xx) is transient: keep what is shown.
        let absent = [200.0, 404.0, 405.0, 501.0].contains(&status);
        let changed = with(|s| {
            s.busy = false;
            match parsed {
                Some(feed) => {
                    s.hj.merge_feed(&feed.handoff_jobs);
                    s.data = Some(feed);
                    s.last_raw = raw_200.unwrap_or_default();
                    s.until = 0.0;
                    true
                }
                None => {
                    s.last_raw.clear();
                    s.until = now_ms() + if absent { ABSENT_MS } else { OFFLINE_MS };
                    absent && s.data.take().is_some()
                }
            }
        });
        if changed {
            seen_visible();
            paint();
        }
    });
    Ok(JsValue::UNDEFINED)
}

/// Everything the feed draws, after new data or a local change.
fn paint() {
    let on = with(|s| s.data.is_some());
    let root = get(&doc(), "documentElement");
    if on {
        attr(&root, "data-feed", "1");
    } else {
        let _ = call(&root, "removeAttribute", &["data-feed".into()]);
    }
    for tile in all(&doc(), "#tabbar .apptab") {
        decorate(&tile, &get(&tile, "_session"));
    }
    paint_feed();
    paint_tab();
    refresh_peek();
    paint_pane_guard();
    announce();
}

/// Tells the other surfaces (the chat header's 2B chip and popover) to read the state again.
fn announce() {
    if let Ok(ctor) = global("Event").dyn_into::<js_sys::Function>()
        && let Ok(ev) = js_sys::Reflect::construct(&ctor, &js_sys::Array::of1(&"comandos:feed".into()))
    {
        let _ = call(&js_sys::global(), "dispatchEvent", &[ev]);
    }
}

/// K5 classes and mark of one top-bar tile; `make_tab` calls it after each render too.
pub fn decorate(tile: &JsValue, session: &JsValue) {
    let session = text(session);
    let (on, cls, hl, worked) = with(|s| {
        let e = s
            .data
            .as_ref()
            .and_then(|d| d.sessions.iter().find(|e| e.session == session));
        let now = s.data.as_ref().map_or(0.0, |d| d.now);
        (
            s.data.is_some(),
            e.map(|e| view::mark_class(view::mark(e))).unwrap_or(""),
            !s.hover.is_empty() && s.hover == session,
            e.filter(|e| e.state == view::State::Work).map(|e| view::worked(now, e.work_since)).unwrap_or_default(),
        )
    });
    // «F»: the ring in the project's colour and, after it, how long it has been working.
    let pc = crate::components::project_icons::project_color(&session);
    let style = get(tile, "style");
    if pc.is_empty() {
        let _ = call(&style, "removeProperty", &["--pc".into()]);
    } else {
        let _ = call(&style, "setProperty", &["--pc".into(), pc.into()]);
    }
    for c in view::TILE_CLASSES {
        classes(tile, c, c == cls);
    }
    classes(tile, "fs-hl", hl);
    let mark = query(tile, ".fs-mk");
    if !on {
        if truthy(&mark) {
            let _ = call(&mark, "remove", &[]);
        }
        return;
    }
    if !truthy(&mark)
        && let Ok(el) = call(&doc(), "createElement", &["i".into()])
    {
        set_class(&el, "fs-mk");
        attr(&el, "aria-hidden", "true");
        let close = query(tile, ".x");
        let _ = if truthy(&close) {
            call(tile, "insertBefore", &[el, close])
        } else {
            call(tile, "appendChild", &[el])
        };
    }
    let time = query(tile, ".fs-el");
    if worked.is_empty() {
        if truthy(&time) {
            let _ = call(&time, "remove", &[]);
        }
    } else if truthy(&time) {
        if text(&get(&time, "textContent")) != worked {
            let _ = set(&time, "textContent", &worked.into());
        }
    } else if let Ok(el) = call(&doc(), "createElement", &["span".into()]) {
        set_class(&el, "fs-el");
        let _ = set(&el, "textContent", &worked.into());
        let mark = query(tile, ".fs-mk");
        let _ = call(&mark, "after", &[el]);
    }
}
fn set_class(el: &JsValue, name: &str) {
    let _ = set(el, "className", &name.into());
}

fn active_session() -> String {
    if in_app() {
        text(&get(&global("ACTIVE_TAB"), "session"))
    } else {
        text(&global("activeTerm"))
    }
}

fn paint_feed() {
    let el = query(&doc(), "#command-sidebar .cs-feed");
    if !truthy(&el) {
        return;
    }
    let active = active_session();
    let html = with(|s| {
        s.data.as_ref().map(|d| {
            view::feed_html(
                d,
                &view::View {
                    chip: s.chip,
                    day_start: day_start(),
                    en: english(),
                    hl: &s.hover,
                    active: &active,
                    looks: crate::components::project_icons::looks().as_ref(),
                },
            )
        })
    })
    .unwrap_or_default();
    if text(&get(&el, "__fsHtml")) != html {
        let scroll = query(&el, ".fs-scroll");
        let top = get(&scroll, "scrollTop");
        let _ = set(&el, "innerHTML", &utf16_value(&html));
        let _ = set(&el, "__fsHtml", &utf16_value(&html));
        let scroll = query(&el, ".fs-scroll");
        if truthy(&scroll) && truthy(&top) {
            let _ = set(&scroll, "scrollTop", &top);
        }
    }
    bind_feed();
}

fn paint_tab() {
    let button = query(&doc(), "#command-sidebar [data-sidebar-view=\"sessions\"]");
    if !truthy(&button) {
        return;
    }
    // The tab is always shown (default view); only the waiting badge follows the feed.
    let waiting = with(|s| {
        s.data
            .as_ref()
            .map(|d| view::counts(&d.sessions).waiting)
            .unwrap_or(0)
    });
    let label = query(&button, ".lb");
    if truthy(&label) {
        let _ = set(&label, "textContent", &t("Sesiones", "Sessions").into());
    }
    let badge = query(&button, ".fs-n");
    if truthy(&badge) {
        let _ = set(&badge, "textContent", &waiting.to_string().into());
        let _ = set(&badge, "hidden", &(waiting == 0).into());
        attr(
            &badge,
            "aria-label",
            &t(
                &format!("Sesiones que te esperan: {waiting}"),
                &format!("Sessions waiting for you: {waiting}"),
            ),
        );
    }
}

/// Linked hover: a feed row and its top-bar tile light up together.
fn set_hover(session: &str, from_row: bool) {
    let changed = with(|s| {
        if s.hover == session {
            false
        } else {
            s.hover = session.to_string();
            true
        }
    });
    if !changed {
        return;
    }
    for row in all(&doc(), "#command-sidebar .cs-feed .fs-row") {
        let on = !session.is_empty() && text(&get(&get(&row, "dataset"), "session")) == session;
        classes(&row, "hl", on);
    }
    for tile in all(&doc(), "#tabbar .apptab") {
        classes(
            &tile,
            "fs-hl",
            !session.is_empty() && text(&get(&tile, "_session")) == session,
        );
    }
    if from_row && in_app() {
        post(json!({ "feedHover": session }));
    }
}

fn row_session(el: &JsValue) -> String {
    let row = closest(el, ".cs-feed .fs-row");
    text(&get(&get(&row, "dataset"), "session"))
}

fn bind_feed() {
    let el = query(&doc(), "#command-sidebar .cs-feed");
    if !truthy(&el) || truthy(&get(&el, "__fsBound")) {
        return;
    }
    let _ = set(&el, "__fsBound", &true.into());
    listen(
        &el,
        "click",
        function(|a| {
            let e = a.get(0);
            let target = get(&e, "target");
            let chip = closest(&target, "[data-chip]");
            if truthy(&chip) {
                let chip = view::Chip::parse(&text(&get(&get(&chip, "dataset"), "chip")));
                with(|s| s.chip = chip);
                let _ = call(
                    &get(&js_sys::global(), "localStorage"),
                    "setItem",
                    &[CHIP_KEY.into(), chip.key().into()],
                );
                paint_feed();
                return Ok(JsValue::UNDEFINED);
            }
            let session = row_session(&target);
            if !session.is_empty() {
                open(&session);
            }
            Ok(JsValue::UNDEFINED)
        }),
    );
    listen(
        &el,
        "keydown",
        function(|a| {
            let e = a.get(0);
            let key = text(&get(&e, "key"));
            let target = get(&e, "target");
            if (key == "Enter" || key == " ") && has_class(&target, "fs-row") {
                stop(&e);
                open(&row_session(&target));
            }
            Ok(JsValue::UNDEFINED)
        }),
    );
    listen(
        &el,
        "mouseover",
        function(|a| {
            let e = a.get(0);
            let to = row_session(&get(&e, "target"));
            if to != row_session(&get(&e, "relatedTarget")) && !to.is_empty() {
                set_hover(&to, true);
            }
            Ok(JsValue::UNDEFINED)
        }),
    );
    listen(
        &el,
        "mouseout",
        function(|a| {
            let e = a.get(0);
            let from = row_session(&get(&e, "target"));
            let to = row_session(&get(&e, "relatedTarget"));
            if from != to && to.is_empty() {
                set_hover("", true);
            }
            Ok(JsValue::UNDEFINED)
        }),
    );
}

fn tile_of(el: &JsValue) -> JsValue {
    closest(el, "#tabbar .apptab")
}

fn bind_bar() {
    let bar = id("tabbar");
    if !truthy(&bar) || truthy(&get(&bar, "__fsBound")) {
        return;
    }
    let _ = set(&bar, "__fsBound", &true.into());
    listen(
        &bar,
        "pointerover",
        function(|a| {
            let e = a.get(0);
            if text(&get(&e, "pointerType")) != "mouse" {
                return Ok(JsValue::UNDEFINED);
            }
            let tile = tile_of(&get(&e, "target"));
            if !truthy(&tile) || tile_of(&get(&e, "relatedTarget")) == tile {
                return Ok(JsValue::UNDEFINED);
            }
            let session = text(&get(&tile, "_session"));
            set_hover(&session, false);
            schedule_peek(tile, session);
            Ok(JsValue::UNDEFINED)
        }),
    );
    listen(
        &bar,
        "pointerout",
        function(|a| {
            let e = a.get(0);
            if text(&get(&e, "pointerType")) != "mouse" {
                return Ok(JsValue::UNDEFINED);
            }
            let tile = tile_of(&get(&e, "target"));
            if !truthy(&tile) || tile_of(&get(&e, "relatedTarget")) == tile {
                return Ok(JsValue::UNDEFINED);
            }
            set_hover("", false);
            cancel_timer(|s| &mut s.peek_timer);
            let open = with(|s| s.peek.as_ref().is_some_and(|p| !p.touch));
            if open {
                let timer = later(
                    function(|_| {
                        with(|s| s.hide_timer = None);
                        hide_peek();
                        Ok(JsValue::UNDEFINED)
                    }),
                    PEEK_GRACE_MS,
                );
                cancel_timer(|s| &mut s.hide_timer);
                with(|s| s.hide_timer = Some(timer));
            }
            Ok(JsValue::UNDEFINED)
        }),
    );
    listen(
        &bar,
        "pointerdown",
        function(|a| {
            let e = a.get(0);
            if text(&get(&e, "pointerType")) == "mouse" {
                return Ok(JsValue::UNDEFINED);
            }
            let tile = tile_of(&get(&e, "target"));
            cancel_timer(|s| &mut s.press_timer);
            if !truthy(&tile) || !with(|s| s.data.is_some()) {
                return Ok(JsValue::UNDEFINED);
            }
            let session = text(&get(&tile, "_session"));
            let at = (number(&get(&e, "clientX")), number(&get(&e, "clientY")));
            let timer = later(
                function(move |_| {
                    with(|s| {
                        s.press_timer = None;
                        s.press = None;
                        s.swallow_click = true;
                    });
                    show_peek(&tile, &session, true);
                    Ok(JsValue::UNDEFINED)
                }),
                LONG_PRESS_MS,
            );
            with(|s| {
                s.press_timer = Some(timer);
                s.press = Some(at);
                s.swallow_click = false;
            });
            Ok(JsValue::UNDEFINED)
        }),
    );
    listen(
        &bar,
        "pointermove",
        function(|a| {
            let e = a.get(0);
            let (x, y) = (number(&get(&e, "clientX")), number(&get(&e, "clientY")));
            let moved = with(|s| {
                s.press
                    .is_some_and(|(px, py)| (x - px).abs() > 10.0 || (y - py).abs() > 10.0)
            });
            if moved {
                cancel_timer(|s| &mut s.press_timer);
                with(|s| s.press = None);
            }
            Ok(JsValue::UNDEFINED)
        }),
    );
    for event in ["pointerup", "pointercancel"] {
        listen(
            &bar,
            event,
            function(|_| {
                cancel_timer(|s| &mut s.press_timer);
                with(|s| s.press = None);
                Ok(JsValue::UNDEFINED)
            }),
        );
    }
    // The click that ends a long press must not open the session under it.
    let _ = call(
        &bar,
        "addEventListener",
        &[
            "click".into(),
            function(|a| {
                if with(|s| std::mem::take(&mut s.swallow_click)) {
                    stop(&a.get(0));
                }
                Ok(JsValue::UNDEFINED)
            }),
            true.into(),
        ],
    );
    listen(
        &bar,
        "contextmenu",
        function(|a| {
            let e = a.get(0);
            if with(|s| s.press.is_some() || s.swallow_click || s.peek.is_some()) {
                let _ = call(&e, "preventDefault", &[]);
            }
            Ok(JsValue::UNDEFINED)
        }),
    );
}

fn cancel_timer(pick: impl FnOnce(&mut Feed) -> &mut Option<JsValue>) {
    if let Some(timer) = with(|s| pick(s).take()) {
        cancel(timer);
    }
}

fn schedule_peek(tile: JsValue, session: String) {
    cancel_timer(|s| &mut s.peek_timer);
    let same = with(|s| {
        s.peek
            .as_ref()
            .is_some_and(|p| !p.touch && p.session == session)
    });
    if same {
        // Back on the tile whose card is still up within the grace period.
        cancel_timer(|s| &mut s.hide_timer);
        return;
    }
    if !with(|s| s.data.is_some()) {
        return;
    }
    let timer = later(
        function(move |_| {
            with(|s| s.peek_timer = None);
            show_peek(&tile, &session, false);
            Ok(JsValue::UNDEFINED)
        }),
        PEEK_DELAY_MS,
    );
    with(|s| s.peek_timer = Some(timer));
}

fn show_peek(tile: &JsValue, session: &str, touch: bool) {
    let Some(e) = entry(session) else {
        hide_peek();
        return;
    };
    let el = with(|s| s.peek.as_ref().map(|p| p.el.clone())).unwrap_or_else(|| {
        let el = call(&doc(), "createElement", &["div".into()]).unwrap_or(JsValue::NULL);
        if truthy(&el) {
            let _ = call(
                &get(&doc(), "body"),
                "appendChild",
                std::slice::from_ref(&el),
            );
            bind_peek(&el);
        }
        el
    });
    if !truthy(&el) {
        return;
    }
    set_class(&el, if touch { "fs-peek touch" } else { "fs-peek" });
    attr(&el, "role", if touch { "dialog" } else { "tooltip" });
    let html = view::card_html(&e, feed_now(), english(), touch);
    let _ = set(&el, "innerHTML", &utf16_value(&html));
    let _ = set(&el, "__fsHtml", &utf16_value(&html));
    place(&el, tile, touch);
    cancel_timer(|s| &mut s.hide_timer);
    let previous = with(|s| {
        s.peek.replace(Peek {
            session: session.to_string(),
            touch,
            el: el.clone(),
        })
    });
    if previous.is_none() && !touch {
        watch_frames();
    }
}

fn place(el: &JsValue, tile: &JsValue, touch: bool) {
    let width = number(&get(&js_sys::global(), "innerWidth"));
    let put = |k: &str, v: String| style(el, k, &v);
    if touch {
        let bar = id("app-navigation");
        let anchor = if truthy(&bar) { bar } else { tile.clone() };
        let rect = call(&anchor, "getBoundingClientRect", &[]).unwrap_or(JsValue::NULL);
        put("top", format!("{}px", number(&get(&rect, "bottom")) + 6.0));
        put("left", "8px".into());
        put("width", format!("{}px", (width - 16.0).max(0.0)));
        return;
    }
    let rect = call(tile, "getBoundingClientRect", &[]).unwrap_or(JsValue::NULL);
    let w = 320f64.min(width - 16.0).max(0.0);
    let mut left = number(&get(&rect, "left"));
    if left + w > width - 8.0 {
        left = number(&get(&rect, "right")) - w;
    }
    put("top", format!("{}px", number(&get(&rect, "bottom")) + 6.0));
    put("left", format!("{}px", left.max(8.0)));
    put("width", format!("{w}px"));
}

fn bind_peek(el: &JsValue) {
    listen(
        el,
        "click",
        function(|a| {
            let e = a.get(0);
            let Some((session, touch)) =
                with(|s| s.peek.as_ref().map(|p| (p.session.clone(), p.touch)))
            else {
                return Ok(JsValue::UNDEFINED);
            };
            if !touch {
                return Ok(JsValue::UNDEFINED);
            }
            stop(&e);
            let option = closest(&get(&e, "target"), ".fs-opt[data-key]");
            hide_peek();
            if truthy(&option) {
                choose(&session, &text(&get(&get(&option, "dataset"), "key")));
            } else {
                open(&session);
            }
            Ok(JsValue::UNDEFINED)
        }),
    );
}

fn refresh_peek() {
    let Some((session, touch, el)) = with(|s| {
        s.peek
            .as_ref()
            .map(|p| (p.session.clone(), p.touch, p.el.clone()))
    }) else {
        return;
    };
    let Some(e) = entry(&session) else {
        hide_peek();
        return;
    };
    let html = view::card_html(&e, feed_now(), english(), touch);
    if text(&get(&el, "__fsHtml")) != html {
        let _ = set(&el, "innerHTML", &utf16_value(&html));
        let _ = set(&el, "__fsHtml", &utf16_value(&html));
    }
}

fn hide_peek() {
    cancel_timer(|s| &mut s.peek_timer);
    cancel_timer(|s| &mut s.hide_timer);
    let Some(peek) = with(|s| s.peek.take()) else {
        return;
    };
    let _ = call(&peek.el, "remove", &[]);
    unwatch_frames();
}

/// Terminal frames are same-origin documents; while the card is shown, keys typed with a
/// terminal focused must reach the card too.
fn watch_frames() {
    let Some(listener) = with(|s| s.key_listener.clone()) else {
        return;
    };
    let mut watched = Vec::new();
    for frame in all(&doc(), "iframe") {
        let win = get(&frame, "contentWindow");
        if truthy(&win)
            && call(
                &win,
                "addEventListener",
                &["keydown".into(), listener.clone(), true.into()],
            )
            .is_ok()
        {
            watched.push(win);
        }
    }
    with(|s| s.frames = watched);
}
fn unwatch_frames() {
    let (listener, frames) = with(|s| (s.key_listener.clone(), std::mem::take(&mut s.frames)));
    let Some(listener) = listener else {
        return;
    };
    for win in frames {
        let _ = call(
            &win,
            "removeEventListener",
            &["keydown".into(), listener.clone(), true.into()],
        );
    }
}

/// With the card shown over a tile that waits on a menu, 1–9 answer it. No other key.
fn on_key(e: &JsValue) -> Result<JsValue, JsValue> {
    let Some(session) = with(|s| {
        s.peek
            .as_ref()
            .filter(|p| !p.touch)
            .map(|p| p.session.clone())
    }) else {
        return Ok(JsValue::UNDEFINED);
    };
    if ["ctrlKey", "metaKey", "altKey", "isComposing"]
        .iter()
        .any(|k| truthy(&get(e, k)))
    {
        return Ok(JsValue::UNDEFINED);
    }
    let key = text(&get(e, "key"));
    let Some(entry) = entry(&session) else {
        return Ok(JsValue::UNDEFINED);
    };
    if !view::digits(&entry).contains(&key.as_str()) {
        return Ok(JsValue::UNDEFINED);
    }
    stop(e);
    let _ = call(e, "stopImmediatePropagation", &[]);
    hide_peek();
    choose(&session, &key);
    Ok(JsValue::UNDEFINED)
}

/// Same as a notification's answer: `POST /key` with the digit, `Enter` 250 ms later.
fn choose(session: &str, digit: &str) {
    let Some(e) = entry(session) else {
        return;
    };
    let session = e.session.clone();
    let pane = e.pane.clone();
    let digit = digit.to_string();
    spawn_local(async move {
        let send = |key: &str| {
            from_utf16_json(&json!({"session": session, "pane": pane, "key": key}))
                .unwrap_or(JsValue::NULL)
        };
        let ok =
            |r: &Result<JsValue, JsValue>| matches!(r, Ok(r) if number(&get(r, "status")) < 300.0);
        let first = request("POST", "/key", send(&digit)).await;
        let sent = ok(&first) && {
            let _ = wait(Ok(sleep(CHOOSE_DELAY_MS))).await;
            ok(&request("POST", "/key", send("Enter")).await)
        };
        if !sent {
            toast(&t("No se pudo enviar la tecla", "Could not send the key"));
        }
    });
}

fn valid_pane(pane: &str) -> bool {
    pane.strip_prefix('%')
        .is_some_and(|d| !d.is_empty() && d.bytes().all(|b| b.is_ascii_digit()))
}

/// Opens a session from the feed or a preview card, and selects its pane.
fn open(session: &str) {
    if session.is_empty() {
        return;
    }
    let e = entry(session).unwrap_or_default();
    let label = if e.label.is_empty() {
        session.to_string()
    } else {
        e.label.clone()
    };
    let pane = if valid_pane(&e.pane) {
        e.pane.clone()
    } else {
        String::new()
    };
    let sess = utf16_value(session);
    if in_app() {
        // The desktop app opens the tab (`BridgeMsg::OpenSession`) and the server selects
        // the pane, exactly like opening a notice's session.
        let _ = invoke(
            &global("openInApp"),
            &[sess.clone(), "claude".into(), utf16_value(&label)],
        );
        if !pane.is_empty() {
            spawn_local(async move {
                let api = |body: serde_json::Value| {
                    invoke(
                        &global("api"),
                        &[
                            "/terminal-panes".into(),
                            from_utf16_json(&body).unwrap_or(JsValue::NULL),
                        ],
                    )
                };
                let session = utf16_string(&sess);
                let Ok(list) = wait(api(json!({"session": session, "action": "list"}))).await
                else {
                    return;
                };
                let panes = get(&list, "panes");
                let hit = if js_sys::Array::is_array(&panes) {
                    js_sys::Array::from(&panes)
                        .iter()
                        .find(|p| text(&get(p, "id")) == pane)
                } else {
                    None
                };
                if let Some(hit) = hit {
                    let body = json!({"session": session, "action": "select", "pane": pane,
                        "identity": to_utf16_json(&get(&hit, "identity"))});
                    let _ = wait(api(body)).await;
                }
            });
        }
        return;
    }
    if remote() {
        let open = call(&global("openTerms"), "has", std::slice::from_ref(&sess))
            .is_ok_and(|v| truthy(&v));
        let _ = if open {
            invoke(
                &global("showView"),
                &[utf16_value(&format!("term:{session}")), true.into()],
            )
        } else {
            invoke(&global("openTerm"), &[sess.clone(), utf16_value(&label)])
        };
        if !pane.is_empty() {
            let _ = invoke(&global("selectPaneInFrame"), &[sess, utf16_value(&pane)]);
        }
        return;
    }
    let body = from_utf16_json(&json!({ "session": session })).unwrap_or(JsValue::NULL);
    if let Ok(p) = invoke(&global("api"), &["/focus".into(), body]) {
        spawn_local(async move {
            let _ = wait(Ok(p)).await;
        });
    }
}

/// The session the remote shows right now (none while the panel covers the terminal).
fn visible_session() -> String {
    if in_app() || !remote() || !visible() || !has_class(&id("term-area"), "on") {
        return String::new();
    }
    text(&global("activeTerm"))
}

/// `show_view` calls it: opening a session's view in the remote marks it seen
/// and updates the pane-scoped 3E guard to the newly focused session.
pub fn viewed() {
    let session = visible_session();
    if !session.is_empty() {
        post_seen(&session, false);
    }
    paint_pane_guard();
}

fn seen_visible() {
    let session = visible_session();
    if !session.is_empty() {
        post_seen(&session, true);
    }
}

fn post_seen(session: &str, only_if_new: bool) {
    let go = with(|s| {
        let Some(d) = s.data.as_mut() else {
            return false;
        };
        let now = d.now;
        let Some(e) = d.sessions.iter_mut().find(|e| e.session == session) else {
            return false;
        };
        if only_if_new && !view::needs_seen(e) {
            return false;
        }
        let at = now_ms();
        if s.seen.0 == session && at - s.seen.1 < SEEN_THROTTLE_MS {
            return false;
        }
        view::mark_seen(e, now);
        s.seen = (session.to_string(), at);
        true
    });
    if !go {
        return;
    }
    let body = from_utf16_json(&json!({ "session": session })).unwrap_or(JsValue::NULL);
    spawn_local(async move {
        let _ = request("POST", "/session-seen", body).await;
    });
    paint();
}

const PANE_GUARD_HOST_ID: &str = "cc-pane-guard-host";

fn show_toast(es: &str, en: &str, is_err: bool) {
    let msg = if english() { en } else { es };
    if global("toast").is_function() {
        let _ = invoke(&global("toast"), &[utf16_value(msg), is_err.into()]);
    }
}

fn remove_pane_guard() {
    cancel_timer(|s| &mut s.pg_confirm_timer);
    cancel_timer(|s| &mut s.pg_status_timer);
    let existing = id(PANE_GUARD_HOST_ID);
    if truthy(&existing) {
        let _ = call(&existing, "remove", &[]);
    }
    with(|s| {
        s.pg_last_html.clear();
        s.pg_armed_close = false;
        s.pg_status = None;
    });
}

fn set_pg_status(msg: String, is_err: bool, clear_after_ms: Option<f64>) {
    cancel_timer(|s| &mut s.pg_status_timer);
    with(|s| s.pg_status = Some((msg, is_err)));
    hj_changed();
    if let Some(ms) = clear_after_ms {
        let timer = later(
            function(|_| {
                with(|s| {
                    s.pg_status = None;
                    s.pg_status_timer = None;
                });
                hj_changed();
                Ok(JsValue::UNDEFINED)
            }),
            ms,
        );
        with(|s| s.pg_status_timer = Some(timer));
    }
}

fn current_pane_guard_alert() -> Option<view::PaneGuardAlert> {
    let session = active_session();
    if session.is_empty() {
        return None;
    }
    let pane = crate::components::chat_view::tab_pane(&session);
    with(|s| {
        s.data
            .as_ref()
            .and_then(|d| view::active_pane_guard(d, &session, pane.as_deref()))
    })
}

/// The pane area is on screen with a session open: the only place a job strip shows.
fn pane_area_session() -> Option<String> {
    let area = id("term-area");
    let session = active_session();
    (truthy(&area) && !session.is_empty() && has_class(&area, "on")).then_some(session)
}

/// Entrega 3 (3E · Guardia de Pane Plegable):
/// Renders strictly inside `#term-area` (never full-screen over `document.body`).
/// - `>=120k` starts folded as a slim 28px top strip inside the pane.
/// - `>=200k` or `sleep` renders a translucent veil over ONLY `#term-area` with
///   «Ver terminal (plegar arriba)» that folds it to the 28px strip (and re-expands
///   automatically on the next prompt when `event_id`/`prompt_seq` advances).
///
/// The pane's handoff job goes first, as a progress strip: while it runs the alert (and
/// its Handoff / Terminar / Cerrar buttons) is not drawn; once it ends the alert is back.
fn paint_pane_guard() {
    let Some(session) = pane_area_session() else {
        remove_pane_guard();
        hj_schedule();
        return;
    };
    let switched = with(|s| {
        if s.pg_last_session != session {
            s.pg_last_session = session.clone();
            s.pg_armed_close = false;
            s.pg_status = None;
            true
        } else {
            false
        }
    });
    if switched {
        cancel_timer(|s| &mut s.pg_confirm_timer);
        cancel_timer(|s| &mut s.pg_status_timer);
    }
    let alert = current_pane_guard_alert();
    let pane = crate::components::chat_view::tab_pane(&session)
        .or_else(|| alert.as_ref().map(|a| a.pane.clone()));
    let en = english();
    let now = now_ms();
    // The job strip (or the «Forzar» offer) of this pane, and whether a job locks its buttons.
    let (top, locked) = with(|s| {
        let job = s.hj.for_pane(&session, pane.as_deref());
        let key = job
            .map(hj::HandoffJob::key)
            .or_else(|| pane.as_ref().map(|p| format!("{session}|{p}")))
            .unwrap_or_default();
        let posting = s.hj_posting.contains(&key);
        // A live «Forzar» offer goes before a job that already ended (an old «Listo»
        // must not hide the button); a running job goes before everything.
        let offer = s
            .hj_force
            .as_ref()
            .filter(|(o, until)| o.key() == key && now < *until)
            .map(|(o, _)| o);
        match (job, offer) {
            (Some(j), _) if j.is_active() => (hj::strip_html(j, posting, en), true),
            (_, Some(offer)) => (hj::force_offer_html(offer, posting, en), posting),
            (Some(j), None) if j.is_done() && s.hj_hidden.contains(&j.id) => {
                (String::new(), posting)
            }
            (Some(j), None) => (hj::strip_html(j, posting, en), posting),
            (None, None) => (String::new(), posting),
        }
    });
    let mut veil = false;
    let below = match alert.as_ref().filter(|_| !locked) {
        Some(alert) => {
            let key = alert.key();
            let (folded, armed, status) = with(|s| {
                let folded = !alert.is_danger || s.pg_folded_keys.contains(&key);
                (folded, s.pg_armed_close, s.pg_status.clone())
            });
            veil = !folded && alert.is_danger;
            view::pane_guard_html(
                alert,
                folded,
                armed,
                status.as_ref().map(|(m, e)| (m.as_str(), *e)),
                en,
            )
        }
        // No alert to carry it: a refusal still shows, in the server's words.
        None => with(|s| s.pg_status.clone())
            .map(|(m, e)| hj::notice_html(&m, e))
            .unwrap_or_default(),
    };
    let html = format!("{top}{below}");
    if html.is_empty() {
        remove_pane_guard();
        hj_schedule();
        return;
    }
    let existing = id(PANE_GUARD_HOST_ID);
    if !(truthy(&existing) && with(|s| s.pg_last_html == html)) {
        let host = if truthy(&existing) {
            existing
        } else {
            let Ok(el) = call(&doc(), "createElement", &["div".into()]) else {
                return;
            };
            let _ = set(&el, "id", &PANE_GUARD_HOST_ID.into());
            let _ = call(&id("term-area"), "appendChild", std::slice::from_ref(&el));
            bind_pane_guard(&el);
            el
        };
        classes(&host, "veil-open", veil);
        // A long cause scrolls inside the strip: keep its place across repaints.
        let scrolled = get(&query(&host, ".cc-hj"), "scrollTop");
        let _ = set(&host, "innerHTML", &utf16_value(&html));
        if number(&scrolled) > 0.0 {
            let _ = set(&query(&host, ".cc-hj"), "scrollTop", &scrolled);
        }
        with(|s| s.pg_last_html = html);
    }
    hj_schedule();
}

/// A job, an offer or a message changed: the pane strip and the chat popover read it again.
fn hj_changed() {
    paint_pane_guard();
    announce();
}

/// What the chat popover shows for the pane: the job's line (else the «Forzar» offer, else
/// the last message of this pane area) and how its buttons behave.
pub fn handoff_view(session: &str, pane: &str) -> (Option<(String, bool)>, view::PopoverJob) {
    let en = english();
    let now = now_ms();
    with(|s| {
        let posting = s.hj_posting.contains(&format!("{session}|{pane}"));
        let job = s
            .hj
            .get(session, pane)
            .filter(|j| !(j.is_done() && s.hj_hidden.contains(&j.id)));
        let offer = s
            .hj_force
            .as_ref()
            .filter(|(o, until)| o.session == session && o.pane == pane && now < *until)
            .map(|(o, _)| o);
        let running = job.is_some_and(hj::HandoffJob::is_active);
        let status = match (job, offer) {
            (Some(j), _) if running => Some(hj::status_line(j, en)),
            (_, Some(o)) => Some((o.text(en), true)),
            (Some(j), None) => Some(hj::status_line(j, en)),
            (None, None) => s
                .pg_status
                .clone()
                .filter(|_| s.pg_last_session == session),
        };
        let failed = job.filter(|j| j.is_error() && offer.is_none());
        (
            status,
            view::PopoverJob {
                locked: posting || running,
                force: offer.is_some() && !running,
                error_job: failed.map(|j| j.id.clone()).unwrap_or_default(),
                retry: failed.is_some_and(|j| j.allows("retry")),
                force_close: failed.is_some_and(|j| j.allows("force_close")),
            },
        )
    })
}

/// Panes of the session on screen whose job still runs on the server: what is polled.
fn hj_wanted() -> (String, Vec<String>) {
    if !visible() {
        return Default::default();
    }
    let Some(session) = pane_area_session() else {
        return Default::default();
    };
    let panes = with(|s| s.hj.active_panes(&session));
    (session, panes)
}

/// Keeps ONE status timer alive while a job of the pane area runs, and none otherwise
/// (no job, page hidden, pane area gone). Called after every change; cheap when idle.
fn hj_schedule() {
    if hj_wanted().1.is_empty() {
        cancel_timer(|s| &mut s.hj_timer);
        with(|s| s.hj_fails = 0);
        return;
    }
    if with(|s| s.hj_timer.is_some()) {
        return;
    }
    // One callback for every round: a closure per tick would pile up.
    let tick = with(|s| s.hj_tick.clone()).unwrap_or_else(|| {
        let f = function(|_| {
            with(|s| s.hj_timer = None);
            hj_poll();
            Ok(JsValue::UNDEFINED)
        });
        with(|s| s.hj_tick = Some(f.clone()));
        f
    });
    let slow = with(|s| s.hj_fails >= HJ_FAILS_BEFORE_SLOW);
    let timer = later(tick, if slow { HJ_POLL_SLOW_MS } else { HJ_POLL_MS });
    let kept = with(|s| {
        s.hj_timer = Some(timer.clone());
        Some(())
    });
    // The state was busy and the handle was not kept: never leave a timer nobody owns.
    if kept.is_none() {
        cancel(timer);
    }
}

/// One status round: a request per pane with a running job, one after another. The next
/// round is scheduled only when this one ends, so slow answers never pile up.
fn hj_poll() {
    let (session, panes) = hj_wanted();
    if panes.is_empty() {
        return;
    }
    let now = now_ms();
    let go = with(|s| {
        if s.hj_round != 0.0 && now - s.hj_round < HJ_ROUND_STALE_MS {
            false
        } else {
            s.hj_round = now;
            true
        }
    });
    if !go {
        return;
    }
    spawn_local(async move {
        let mut changed = false;
        let mut finished = false;
        let mut answered = false;
        for pane in panes {
            let path = format!(
                "/api/session/handoff-status?session={}&pane={}",
                String::from(js_sys::encode_uri_component(&session)),
                String::from(js_sys::encode_uri_component(&pane)),
            );
            let Ok(r) = request("GET", &path, JsValue::UNDEFINED).await else {
                continue;
            };
            let body = to_utf16_json(&get(&r, "body"));
            if number(&get(&r, "status")) != 200.0
                || body.get("ok").and_then(serde_json::Value::as_bool) != Some(true)
            {
                continue;
            }
            answered = true;
            match body.get("job") {
                Some(v) if v.is_null() => changed |= with(|s| s.hj.remove(&session, &pane)),
                Some(v) => {
                    if let Some(job) = hj::HandoffJob::parse(v) {
                        let ended = !job.is_active();
                        if with(|s| s.hj.upsert(job)) {
                            changed = true;
                            finished |= ended;
                        }
                    }
                }
                None => {}
            }
        }
        with(|s| {
            s.hj_round = 0.0;
            s.hj_fails = if answered { 0 } else { s.hj_fails.saturating_add(1) };
        });
        if changed {
            hj_changed();
        }
        if finished {
            // The session's state changed with it (new agent, alert gone): read the feed now.
            refresh_now();
        }
        hj_schedule();
    });
}

/// A POST with a deadline: `None` when the dashboard did not answer in `ms`. The request
/// is not cancelled (the server may still act on it): its late answer is dropped and the
/// feed / `handoff-status` show whatever job really exists.
async fn post_within(path: &'static str, body: JsValue, ms: f64) -> Option<Result<JsValue, JsValue>> {
    let timer = std::rc::Rc::new(std::cell::Cell::new(JsValue::NULL));
    let slot = timer.clone();
    // The timer resolves with nothing; an answer is always an object.
    let deadline = js_sys::Promise::new(&mut |resolve, _| slot.set(later(resolve.into(), ms)));
    let answer = promise(async move { request("POST", path, body).await });
    let first = js_sys::Promise::race(js_sys::Array::of2(&answer, &deadline).as_ref());
    let out = wait(Ok(first.into())).await;
    cancel(timer.replace(JsValue::NULL));
    match out {
        Ok(v) if !truthy(&v) => None,
        other => Some(other),
    }
}

/// The deadline passed: say so, unlock (done by the caller) and read the real state.
fn hj_no_answer() {
    hj_say(
        t(
            "El tablero no respondió. Si el trabajo arrancó, su avance aparecerá aquí.",
            "The dashboard did not answer. If the job started, its progress will show here.",
        ),
        true,
        8000.0,
    );
    refresh_now();
}

fn hj_clear_force() {
    cancel_timer(|s| &mut s.hj_force_timer);
    with(|s| s.hj_force = None);
}

/// A literal message for the pane area: toast (whole text) and the strip / popover line.
fn hj_say(msg: String, is_err: bool, ms: f64) {
    show_toast(&msg, &msg, is_err);
    set_pg_status(msg, is_err, Some(ms));
}

/// Marks a POST for the pane as on its way; `false` when one already is, or a job runs.
fn hj_admit(session: &str, pane: &str, placeholder: Option<&str>) -> bool {
    let key = format!("{session}|{pane}");
    with(|s| {
        if s.hj_posting.contains(&key) {
            return None;
        }
        if placeholder.is_some() && s.hj.get(session, pane).is_some_and(hj::HandoffJob::is_active) {
            return None;
        }
        s.hj_posting.push(key);
        if let Some(kind) = placeholder {
            s.hj.upsert(hj::HandoffJob::local(session, pane, kind));
        }
        Some(())
    })
    .is_some()
}

fn hj_release(session: &str, pane: &str) {
    let key = format!("{session}|{pane}");
    with(|s| {
        s.hj_posting.retain(|k| *k != key);
        s.hj.remove_local(session, pane);
    });
}

/// Handoff of a pane (`async: true`): the server answers with a job and this page follows
/// it. `force` goes out only while the `busy_children` offer for this very pane is alive.
pub fn handoff_start(session: &str, pane: &str, force: bool) {
    if session.is_empty() {
        return;
    }
    let now = now_ms();
    let offered = with(|s| {
        s.hj_force
            .as_ref()
            .is_some_and(|(o, until)| o.session == session && o.pane == pane && now < *until)
    });
    if force && !offered {
        return;
    }
    if !hj_admit(session, pane, Some("handoff")) {
        return;
    }
    hj_clear_force();
    hj_post(
        session.to_owned(),
        pane.to_owned(),
        json!({"session": session, "pane": pane, "reopen": true, "force": force, "async": true}),
        "",
    );
}

/// `retry`, `force_close` or `dismiss` on the pane's job in error (pane strip and chat
/// popover share it). Anything else is ignored.
pub fn handoff_job_action(session: &str, pane: &str, action: &str, job_id: &str) {
    let action = match action {
        "retry" => "retry",
        "force_close" => "force_close",
        "dismiss" => "dismiss",
        _ => return,
    };
    if session.is_empty() || job_id.is_empty() || !hj_admit(session, pane, None) {
        return;
    }
    hj_post(
        session.to_owned(),
        pane.to_owned(),
        json!({"session": session, "pane": pane, "action": action, "jobId": job_id}),
        action,
    );
}

fn hj_post(session: String, pane: String, payload: serde_json::Value, action: &'static str) {
    hj_changed();
    spawn_local(async move {
        let body = from_utf16_json(&payload).unwrap_or(JsValue::NULL);
        let resp = post_within("/api/session/handoff-terminate", body, HJ_POST_MS).await;
        hj_release(&session, &pane);
        let Some(resp) = resp else {
            hj_no_answer();
            return;
        };
        let Ok(r) = resp else {
            hj_say(
                t(
                    "Error de red: el handoff no llegó al servidor",
                    "Network error: the handoff did not reach the server",
                ),
                true,
                8000.0,
            );
            return;
        };
        let status = number(&get(&r, "status")) as u16;
        let body = to_utf16_json(&get(&r, "body"));
        match hj::classify_reply(status, &body) {
            hj::Reply::Job(job) => {
                let already = body.get("alreadyDone").and_then(serde_json::Value::as_bool) == Some(true);
                with(|s| {
                    if already {
                        s.hj_hidden.retain(|h| *h != job.id);
                    }
                    s.hj.upsert(*job);
                });
                if already {
                    hj_say(
                        t(
                            "El handoff de este pane acaba de terminar; no se inició otro",
                            "This pane's handoff just finished; no new one was started",
                        ),
                        false,
                        6000.0,
                    );
                }
                hj_changed();
            }
            hj::Reply::Final => {
                if !action.is_empty() {
                    // Dismissed (or an action that left no job): nothing more to show.
                    with(|s| s.hj.remove(&session, &pane));
                    hj_changed();
                } else {
                    // A server without jobs answered when it was all done.
                    hj_say(
                        t(
                            "Handoff guardado y sesión reiniciada limpia",
                            "Handoff saved and fresh session started",
                        ),
                        false,
                        3000.0,
                    );
                }
                refresh_now();
            }
            hj::Reply::Busy { message, children } => {
                hj_clear_force();
                let offer = hj::ForceOffer {
                    session: session.clone(),
                    pane: pane.clone(),
                    message,
                    children,
                };
                show_toast(&offer.text(false), &offer.text(true), true);
                let timer = later(
                    function(|_| {
                        with(|s| {
                            s.hj_force = None;
                            s.hj_force_timer = None;
                        });
                        hj_changed();
                        Ok(JsValue::UNDEFINED)
                    }),
                    HJ_FORCE_MS,
                );
                with(|s| {
                    s.hj_force = Some((offer, now_ms() + HJ_FORCE_MS));
                    s.hj_force_timer = Some(timer);
                });
                hj_changed();
            }
            hj::Reply::Refused { code, message } => {
                if code == "job_not_found" {
                    // The job moved on (retried or dismissed elsewhere): drop what is shown
                    // and let the feed say what is there now.
                    with(|s| s.hj.remove(&session, &pane));
                    refresh_now();
                }
                let msg = if message.is_empty() {
                    if english() {
                        format!("Could not complete the handoff (HTTP {status})")
                    } else {
                        format!("No se pudo completar el handoff (HTTP {status})")
                    }
                } else {
                    message
                };
                hj_say(msg, true, 8000.0);
            }
        }
    });
}

/// «Terminar sesión» (`/exit`) of a pane, closing its terminal or not. Synchronous on the
/// server; done only when the body says `ok: true`, else the server's own words.
pub fn pane_exit(session: &str, pane: &str, close_terminal: bool) {
    if session.is_empty() || !hj_admit(session, pane, Some("exit")) {
        return;
    }
    hj_clear_force();
    hj_changed();
    let (session, pane) = (session.to_owned(), pane.to_owned());
    spawn_local(async move {
        let payload = json!({"session": session, "pane": pane, "closeTerminal": close_terminal});
        let body = from_utf16_json(&payload).unwrap_or(JsValue::NULL);
        let resp = post_within("/api/session/exit-pane", body, HJ_EXIT_MS).await;
        hj_release(&session, &pane);
        let Some(resp) = resp else {
            hj_no_answer();
            return;
        };
        let (status, body) = match &resp {
            Ok(r) => (number(&get(r, "status")) as u16, to_utf16_json(&get(r, "body"))),
            Err(_) => (0, serde_json::Value::Null),
        };
        match hj::exit_result(status, &body) {
            Ok(()) => {
                if let Some(job) = body.get("job").and_then(hj::HandoffJob::parse) {
                    with(|s| s.hj.upsert(job));
                }
                let (es, en) = if close_terminal {
                    ("Sesión terminada y terminal cerrada", "Session ended and terminal closed")
                } else {
                    ("Sesión terminada · terminal libre", "Session ended · terminal open")
                };
                hj_say(t(es, en), false, 3000.0);
                refresh_now();
            }
            Err(message) => {
                let msg = if !message.is_empty() {
                    message
                } else if status == 0 {
                    t(
                        "Error de red: no se pudo terminar la sesión",
                        "Network error: could not end the session",
                    )
                } else if english() {
                    format!("Could not end the session (HTTP {status})")
                } else {
                    format!("No se pudo terminar la sesión (HTTP {status})")
                };
                hj_say(msg, true, 8000.0);
            }
        }
    });
}

fn bind_pane_guard(host: &JsValue) {
    if truthy(&get(host, "__pgBound")) {
        return;
    }
    let _ = set(host, "__pgBound", &true.into());
    listen(
        host,
        "click",
        function(|args| {
            let e = args.get(0);
            let btn = closest(&get(&e, "target"), "[data-pg-action],[data-hj-action]");
            if !truthy(&btn) {
                return Ok(JsValue::UNDEFINED);
            }
            stop(&e);
            let data = get(&btn, "dataset");
            let session = text(&get(&data, "session"));
            let pane = text(&get(&data, "pane"));
            // The job strip: its own actions, always for the pane the button names.
            match text(&get(&data, "hjAction")).as_str() {
                "" => {}
                "hide" => {
                    let job = text(&get(&data, "job"));
                    with(|s| {
                        if !job.is_empty() && !s.hj_hidden.contains(&job) {
                            if s.hj_hidden.len() >= HJ_HIDDEN_MAX {
                                s.hj_hidden.remove(0);
                            }
                            s.hj_hidden.push(job);
                        }
                    });
                    hj_changed();
                    return Ok(JsValue::UNDEFINED);
                }
                "force" => {
                    handoff_start(&session, &pane, true);
                    return Ok(JsValue::UNDEFINED);
                }
                "cancel-force" => {
                    hj_clear_force();
                    hj_changed();
                    return Ok(JsValue::UNDEFINED);
                }
                action => {
                    handoff_job_action(&session, &pane, action, &text(&get(&data, "job")));
                    return Ok(JsValue::UNDEFINED);
                }
            }
            let action = text(&get(&data, "pgAction"));
            match action.as_str() {
                "fold" => {
                    if let Some(alert) = current_pane_guard_alert() {
                        let key = alert.key();
                        with(|s| {
                            if !s.pg_folded_keys.contains(&key) {
                                s.pg_folded_keys.push(key);
                            }
                            s.pg_armed_close = false;
                        });
                        cancel_timer(|s| &mut s.pg_confirm_timer);
                        paint_pane_guard();
                    }
                }
                "unfold" => {
                    if let Some(alert) = current_pane_guard_alert() {
                        let key = alert.key();
                        with(|s| {
                            s.pg_folded_keys.retain(|k| k != &key);
                            s.pg_armed_close = false;
                        });
                        cancel_timer(|s| &mut s.pg_confirm_timer);
                        paint_pane_guard();
                    }
                }
                "arm-close" => {
                    cancel_timer(|s| &mut s.pg_confirm_timer);
                    with(|s| s.pg_armed_close = true);
                    paint_pane_guard();
                    let timer = later(
                        function(|_| {
                            with(|s| {
                                s.pg_armed_close = false;
                                s.pg_confirm_timer = None;
                            });
                            paint_pane_guard();
                            Ok(JsValue::UNDEFINED)
                        }),
                        5000.0,
                    );
                    with(|s| s.pg_confirm_timer = Some(timer));
                }
                "cancel-close" => {
                    cancel_timer(|s| &mut s.pg_confirm_timer);
                    with(|s| s.pg_armed_close = false);
                    paint_pane_guard();
                }
                "reopen" | "exit" | "confirm-close" => {
                    if session.is_empty() {
                        return Ok(JsValue::UNDEFINED);
                    }
                    cancel_timer(|s| &mut s.pg_confirm_timer);
                    with(|s| s.pg_armed_close = false);
                    match action.as_str() {
                        "reopen" => handoff_start(&session, &pane, false),
                        "exit" => pane_exit(&session, &pane, false),
                        _ => pane_exit(&session, &pane, true),
                    }
                }
                _ => {}
            }
            Ok(JsValue::UNDEFINED)
        }),
    );
}
