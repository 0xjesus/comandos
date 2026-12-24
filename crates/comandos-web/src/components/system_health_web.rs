//! Ajustes › Salud · Auditores: consulta `GET /api/system-health` y dispara
//! `POST /api/system-health/run-doctor` (0 tokens) al tocar «Correr doctor ahora».

#[cfg(not(target_arch = "wasm32"))]
pub fn mount() -> Result<(), wasm_bindgen::JsValue> {
    Ok(())
}
#[cfg(not(target_arch = "wasm32"))]
pub fn attach() -> Result<(), wasm_bindgen::JsValue> {
    Ok(())
}

#[cfg(target_arch = "wasm32")]
pub use web::{attach, mount};

#[cfg(target_arch = "wasm32")]
mod web {
    use crate::components::web_support::*;
    use comandos_web_dom::port::*;
    use comandos_web_view::system_health as view;
    use std::cell::{Cell, RefCell};
    use wasm_bindgen::JsValue;

    const REFRESH_MS: f64 = 45_000.0;
    const WATCH_MS: f64 = 5_000.0;

    thread_local! {
        static DATA: RefCell<serde_json::Value> = const { RefCell::new(serde_json::Value::Null) };
        static LOADED: Cell<f64> = const { Cell::new(0.0) };
        static LOADING: Cell<bool> = const { Cell::new(false) };
        static RUNNING_DOCTOR: Cell<bool> = const { Cell::new(false) };
    }

    fn host() -> JsValue {
        id("system-health-board")
    }

    fn visible() -> bool {
        let modal = id("settings");
        let body = get(&doc(), "body");
        let open = (truthy(&modal)
            && call(&get(&modal, "classList"), "contains", &["open".into()])
                .is_ok_and(|v| truthy(&v)))
            || (truthy(&body)
                && call(&get(&body, "classList"), "contains", &["only-panel".into()])
                    .is_ok_and(|v| truthy(&v)));
        if !open {
            return false;
        }
        let h = host();
        truthy(&h) && truthy(&get(&h, "offsetParent"))
    }

    fn render() -> Result<(), JsValue> {
        let h = host();
        let data = DATA.with(|d| d.borrow().clone());
        if !truthy(&h) || data.is_null() {
            return Ok(());
        }
        let html = view::render(&data, RUNNING_DOCTOR.with(Cell::get), english());
        set(&h, "innerHTML", &html.into())
    }

    fn load() -> JsValue {
        if LOADING.with(|l| l.replace(true)) {
            return JsValue::UNDEFINED;
        }
        let fetched = invoke(&global("api"), &["/api/system-health".into()]);
        promise(async move {
            let result = wait(fetched).await;
            LOADING.with(|l| l.set(false));
            LOADED.with(|l| l.set(js_sys::Date::now()));
            let payload = result.as_ref().map(to_json).unwrap_or_default();
            if payload.get("ok").and_then(serde_json::Value::as_bool) == Some(true) {
                DATA.with(|d| *d.borrow_mut() = payload);
                render()?;
            } else if DATA.with(|d| d.borrow().is_null()) {
                let h = host();
                if truthy(&h) {
                    set(
                        &h,
                        "innerHTML",
                        &format!(
                            "<div class=\"desc\">{}</div>",
                            t(
                                "No se pudo cargar Salud · Auditores. Reintentando…",
                                "Could not load Health & Auditors. Retrying…"
                            )
                        )
                        .into(),
                    )?;
                }
            }
            Ok(JsValue::UNDEFINED)
        })
    }

    fn run_doctor() -> JsValue {
        if RUNNING_DOCTOR.with(|r| r.replace(true)) {
            return JsValue::UNDEFINED;
        }
        let _ = render();
        let opts = object();
        let _ = set(&opts, "method", &"POST".into());
        let fetched = invoke(
            &global("api"),
            &["/api/system-health/run-doctor".into(), opts],
        );
        promise(async move {
            let result = wait(fetched).await;
            RUNNING_DOCTOR.with(|r| r.set(false));
            LOADED.with(|l| l.set(js_sys::Date::now()));
            let payload = result.as_ref().map(to_json).unwrap_or_default();
            if payload.get("ok").and_then(serde_json::Value::as_bool) == Some(true) {
                DATA.with(|d| *d.borrow_mut() = payload);
            }
            render()?;
            Ok(JsValue::UNDEFINED)
        })
    }

    fn post_skill_candidate_action(path: &'static str, id_val: String) -> JsValue {
        let opts = object();
        let _ = set(&opts, "method", &"POST".into());
        let body = serde_json::json!({"id": id_val}).to_string();
        let _ = set(&opts, "body", &body.into());
        let fetched = invoke(&global("api"), &[path.into(), opts]);
        promise(async move {
            let result = wait(fetched).await;
            let payload = result.as_ref().map(to_json).unwrap_or_default();
            if payload.get("skillsAudit").is_some() {
                DATA.with(|d| *d.borrow_mut() = payload);
                render()?;
            } else {
                let _ = load();
            }
            Ok(JsValue::UNDEFINED)
        })
    }

    fn watch() {
        let stale = js_sys::Date::now() - LOADED.with(Cell::get) > REFRESH_MS;
        if stale && visible() {
            let _ = load();
        }
    }

    pub fn mount() -> Result<(), JsValue> {
        set(
            &js_sys::global(),
            "loadSystemHealth",
            &function(|_| Ok(load())),
        )
    }

    pub fn attach() -> Result<(), JsValue> {
        let h = host();
        if !truthy(&h) {
            return Ok(());
        }
        listen(
            &h,
            "click",
            function(|a| {
                let target = get(&a.get(0), "target");
                let btn = call(&target, "closest", &["#sh-run-doctor".into()])?;
                if truthy(&btn) {
                    let _ = run_doctor();
                    return Ok(JsValue::UNDEFINED);
                }
                let forge_btn = call(&target, "closest", &["[data-skill-forge]".into()])?;
                if truthy(&forge_btn) {
                    let cid = call(&forge_btn, "getAttribute", &["data-skill-forge".into()])?
                        .as_string()
                        .unwrap_or_default();
                    if !cid.is_empty() {
                        let _ = post_skill_candidate_action(
                            "/api/system-health/skill-candidate/forge",
                            cid,
                        );
                    }
                    return Ok(JsValue::UNDEFINED);
                }
                let dismiss_btn = call(&target, "closest", &["[data-skill-dismiss]".into()])?;
                if truthy(&dismiss_btn) {
                    let cid = call(&dismiss_btn, "getAttribute", &["data-skill-dismiss".into()])?
                        .as_string()
                        .unwrap_or_default();
                    if !cid.is_empty() {
                        let _ = post_skill_candidate_action(
                            "/api/system-health/skill-candidate/dismiss",
                            cid,
                        );
                    }
                }
                Ok(JsValue::UNDEFINED)
            }),
        );
        listen(
            &js_sys::global(),
            "comandos:lang",
            function(|_| {
                render()?;
                Ok(JsValue::UNDEFINED)
            }),
        );
        if visible() {
            let _ = load();
        }
        call(
            &js_sys::global(),
            "setInterval",
            &[
                function(|_| {
                    watch();
                    Ok(JsValue::UNDEFINED)
                }),
                WATCH_MS.into(),
            ],
        )?;
        Ok(())
    }
}
