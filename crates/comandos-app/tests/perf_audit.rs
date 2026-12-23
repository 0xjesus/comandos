//! Permanent performance regression auditor for ComandOS GTK + WebKit + WASM.
//! Runs with `cargo test -p comandos-app --test perf_audit` (0 LLM tokens, <10ms)
//! to prevent re-introducing duplicate WebContexts, busy GTK/WASM timers, or
//! Service Worker cache bloat inside `cc-app`.

use std::path::PathBuf;

fn repo_root() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .parent()
        .and_then(|p| p.parent())
        .expect("workspace root")
        .to_path_buf()
}

fn read_src(rel: &str) -> String {
    let path = repo_root().join(rel);
    std::fs::read_to_string(&path)
        .unwrap_or_else(|e| panic!("failed to read {}: {e}", path.display()))
}

#[test]
fn chat_webview_is_lazy_and_shares_dashboard_web_context() {
    let chat_page = read_src("crates/comandos-app/src/ui/chat_page.rs");
    assert!(
        chat_page.contains("pub fn view_in_context(")
            && chat_page.contains("builder = builder.web_context(ctx);"),
        "chat_page.rs must expose view_in_context and attach shared WebContext"
    );

    let app_chat = read_src("crates/comandos-app/src/ui/app_chat.rs");
    assert!(
        app_chat.contains("web: RefCell<Option<webkit2gtk::WebView>>"),
        "app_chat.rs View.web must remain lazy (RefCell<Option<WebView>>) to avoid spawning a 2nd WebKitWebProcess at startup"
    );
    assert!(
        app_chat.contains("chat_page::view_in_context(Some(&shared_ctx)"),
        "app_chat.rs must pass shared WebContext to chat_page::view_in_context to prevent duplicate WebKitNetworkProcess"
    );
}

#[test]
fn gtk_bridge_has_no_10ms_busy_poll_loop() {
    let app_t13 = read_src("crates/comandos-app/src/ui/app_t13.rs");
    assert!(
        !app_t13.contains("Duration::from_millis(10)"),
        "app_t13.rs must not poll bridge_queue at 100 Hz (10ms); use event-driven idle_add_local_once + slow fallback"
    );
    assert!(
        app_t13.contains("drain_bridge_queue"),
        "app_t13.rs must keep event-driven drain_bridge_queue"
    );
}

#[test]
fn webkit_memory_pressure_and_document_viewer_cache_stay_enabled() {
    let webview = read_src("crates/comandos-app/src/ui/webview.rs");
    assert!(
        webview.contains("MemoryPressureSettings::new()")
            && webview.contains("set_memory_pressure_settings")
            && webview.contains("CacheModel::DocumentViewer"),
        "webview.rs must configure MemoryPressureSettings and CacheModel::DocumentViewer"
    );
}

#[test]
fn service_worker_is_disabled_inside_desktop_cc_app() {
    let ui = read_src("crates/comandos-web/src/components/foundation_ui.rs");
    assert!(
        ui.contains("exported(\"inApp\"") && ui.contains("getRegistrations"),
        "foundation_ui.rs must skip registering /sw.js inside cc-app (inApp()) and unregister stale desktop SWs to prevent CacheStorage bloat"
    );
}

#[test]
fn dashboard_wasm_avoids_idle_timer_and_reflow_storms() {
    let theme = read_src("crates/comandos-web/src/components/theme_preferences.rs");
    assert!(
        !theme.contains("250.0.into()"),
        "theme_preferences.rs must not run a 250ms setInterval(refresh_ranges)"
    );

    let usage = read_src("crates/comandos-web/src/components/usage_board_web.rs");
    assert!(
        !usage.contains("WATCH_MS: f64 = 400.0"),
        "usage_board_web.rs must not poll offsetParent every 400ms while Settings is closed"
    );

    let health = read_src("crates/comandos-web/src/components/system_health_web.rs");
    assert!(
        !health.contains("WATCH_MS: f64 = 450.0"),
        "system_health_web.rs must not poll offsetParent every 450ms while Settings is closed"
    );

    let models = read_src("crates/comandos-web/src/components/foundation_helpers_model_controls.rs");
    assert!(
        models.contains("MOTOR_STATUS_BUSY") && models.contains("MOTOR_PENDING"),
        "foundation_helpers_model_controls.rs must guard MOTOR_PENDING before spawn_local"
    );

    let wizard = read_src("crates/comandos-web/src/components/foundation_helpers_wizard.rs");
    assert!(
        wizard.contains("ACTIVE_TAB_BUSY") && wizard.contains("__appLeftHidden"),
        "foundation_helpers_wizard.rs must guard /active-tab with ACTIVE_TAB_BUSY and pause when left panel is hidden"
    );

    let marks = read_src("crates/comandos-web/src/components/work_marks_web.rs");
    assert!(
        !marks.contains("5000.into()"),
        "work_marks_web.rs must not poll /work-marks every 5s while decorate() is retired"
    );

    let feed = read_src("crates/comandos-web/src/components/session_feed.rs");
    assert!(
        feed.contains("last_raw") && feed.contains("__appLeftHidden"),
        "session_feed.rs must diff raw JSON before reparsing/painting and pause when left panel is hidden"
    );
}

#[test]
fn left_panel_hide_hook_and_animation_pause_exist() {
    let lifecycle = read_src("crates/comandos-web/src/components/foundation_lifecycle.rs");
    assert!(
        lifecycle.contains("publish(\"appLeftPanel\"") && lifecycle.contains("app-left-hidden"),
        "foundation_lifecycle.rs must export window.appLeftPanel(hidden) to pause polling & animations when GTK hides the sidebar"
    );

    let css = read_src("crates/comandos-web-view/src/index_page.css");
    assert!(
        css.contains("body.app-left-hidden"),
        "index_page.css must pause animations when body.app-left-hidden is active"
    );
    assert!(
        !css.contains("animation:blink 2s ease-in-out infinite"),
        "index_page.css .row.s-working .dot must use stepped animation instead of 60fps ease-in-out"
    );
}

#[test]
fn startup_uses_native_gtk_sidebar_and_lazy_web_context() {
    let app = read_src("crates/comandos-app/src/ui/app.rs");
    assert!(
        app.contains("ui::sidebar::Sidebar::new(")
            && app.contains("web_context: RefCell<Option<webkit2gtk::WebContext>>")
            && !app.contains("ui::webview::create_observed("),
        "app.rs must boot with pure native GTK sidebar and lazy WebContext (0 WebKit processes at startup)"
    );
}
