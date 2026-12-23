//! The desktop chat's messages and composer as one web page (`chat_page.html`), drawn
//! by WebKit from the HTML the server already renders for each message: markdown,
//! highlighted code, tables, copy and edit in place, an approval card and a composer
//! that takes files and pasted images. The header with the pane chips stays native.
use crate::theme::ThemeTokens;
use javascriptcore::ValueExt;
use serde_json::{Value, json};
use webkit2gtk::{
    NavigationPolicyDecisionExt, PermissionRequestExt, PolicyDecisionExt, SecurityManagerExt, SettingsExt,
    URIRequestExt, UserContentManagerExt, UserMediaPermissionRequestExt, WebContextExt, WebViewExt,
};
use gtk::prelude::*;

pub const DOCUMENT: &str = include_str!("chat_page.html");
/// Draws KaTeX math, Mermaid diagrams, PDF previews and lightbox zoom (shared with the web chat).
/// Loads offline from `/assets/chat-vendor/...` first, with SRI-pinned cdnjs fallback.
pub const MEDIA: &str = include_str!("../../../comandos-web-view/src/chat_media.js");
/// Unified per-block Copy/MD, file/web link copy, wrap toggle, and streaming morpher (shared with Web).
pub const ENHANCE: &str = include_str!("../../../comandos-web-view/src/chat_enhance.js");
/// «Leer» on an answer (shared with the web chat): asks the app for the audio.
pub const SPEECH: &str = include_str!("../../../comandos-web-view/src/chat_speech.js");
/// Dictation in the box (shared with the web chat): the page records, the app asks
/// the server to transcribe (`/stt`) and answers with `CV.dictated`.
pub const DICTATION: &str = include_str!("../../../comandos-web-view/src/chat_dictation.js");
/// Base the page loads at: the only address it may show; links open in the browser.
const BASE: &str = "comandos-chat://page/";

/// A message from the page: `{type, …}`.
pub fn parse(raw: &str) -> Option<Value> {
    serde_json::from_str::<Value>(raw).ok().filter(|v| v["type"].is_string())
}

/// The page's colors from a theme (missing tokens keep the page's defaults).
pub fn theme_vars(theme: Option<&ThemeTokens>) -> Value {
    let Some(theme) = theme else { return json!({}) };
    let token = |k: &str| theme.values.get(k).and_then(Value::as_str).unwrap_or("").to_owned();
    json!({
        "bg": token("bg"), "panel": token("panel"), "panel2": token("panel2"),
        "line": token("line"), "line2": token("line2"), "text": token("text"),
        "dim": token("dim"), "faint": token("faint"), "brand": token("brand"),
        "on-brand": token("onBrand"), "waiting": token("waiting"), "working": token("working"),
        "ok": token("ok"), "warn": token("warn"), "err": token("err"),
    })
}

/// `CV.<function>(<json>)`, as a statement that returns nothing to WebKit.
pub fn call(function: &str, arg: &Value) -> String {
    format!("window.CV&&CV.{function}({arg});void 0;")
}

/// A view showing the page; `on_message` gets each message the page posts.
pub fn view(on_message: impl Fn(Value) + 'static) -> webkit2gtk::WebView {
    view_in_context(None, on_message)
}

/// Same as [`view`], reusing `context` when provided so `cc-app` keeps a single
/// `WebContext` / `WebKitNetworkProcess` with its memory-pressure policy.
pub fn view_in_context(
    context: Option<&webkit2gtk::WebContext>,
    on_message: impl Fn(Value) + 'static,
) -> webkit2gtk::WebView {
    let content = webkit2gtk::UserContentManager::new();
    content.add_script(&webkit2gtk::UserScript::new(
        MEDIA,
        webkit2gtk::UserContentInjectedFrames::TopFrame,
        webkit2gtk::UserScriptInjectionTime::End,
        &[],
        &[],
    ));
    content.add_script(&webkit2gtk::UserScript::new(
        ENHANCE,
        webkit2gtk::UserContentInjectedFrames::TopFrame,
        webkit2gtk::UserScriptInjectionTime::End,
        &[],
        &[],
    ));
    content.add_script(&webkit2gtk::UserScript::new(
        SPEECH,
        webkit2gtk::UserContentInjectedFrames::TopFrame,
        webkit2gtk::UserScriptInjectionTime::End,
        &[],
        &[],
    ));
    content.add_script(&webkit2gtk::UserScript::new(
        DICTATION,
        webkit2gtk::UserContentInjectedFrames::TopFrame,
        webkit2gtk::UserScriptInjectionTime::End,
        &[],
        &[],
    ));
    content.register_script_message_handler("chat");
    content.connect_script_message_received(Some("chat"), move |_, result| {
        if let Some(message) = result.js_value().and_then(|v| parse(v.to_str().as_str())) {
            on_message(message);
        }
    });
    // «Leer» plays its audio seconds after the click (the voice is rendered first):
    // WebKit's default lets a page start only silent media by itself.
    let policies = webkit2gtk::WebsitePolicies::builder().autoplay(webkit2gtk::AutoplayPolicy::Allow).build();
    let mut builder = webkit2gtk::WebView::builder()
        .user_content_manager(&content)
        .website_policies(&policies);
    if let Some(ctx) = context {
        builder = builder.web_context(ctx);
    }
    let view = builder.build();
    view.set_hexpand(true);
    view.set_vexpand(true);
    if let Some(settings) = WebViewExt::settings(&view) {
        settings.set_enable_developer_extras(false);
        settings.set_enable_write_console_messages_to_stdout(true);
        settings.set_javascript_can_access_clipboard(true);
        // Dictation records from the microphone (never the camera).
        settings.set_enable_media_stream(true);
    }
    // The page's own address counts as secure, as the microphone requires.
    if let Some(ctx) = view.context() {
        ctx.set_cache_model(webkit2gtk::CacheModel::DocumentViewer);
        if let Some(security) = ctx.security_manager() {
            security.register_uri_scheme_as_secure("comandos-chat");
        }
    }
    // The microphone, only when the person pressed the mic (the page asks then).
    view.connect_permission_request(|_, request| {
        if let Some(media) = request.downcast_ref::<webkit2gtk::UserMediaPermissionRequest>() {
            if media.is_for_audio_device() && !media.is_for_video_device() {
                media.allow();
            } else {
                media.deny();
            }
            return true;
        }
        false
    });
    // The page never navigates: links go to the browser (the page posts them too).
    view.connect_decide_policy(|_, decision, _| {
        if let Some(navigation) = decision.downcast_ref::<webkit2gtk::NavigationPolicyDecision>()
            && let Some(uri) = navigation.navigation_action().and_then(|a| a.request()).and_then(|r| r.uri())
            && !uri.starts_with(BASE)
            && uri != "about:blank"
        {
            decision.ignore();
            return true;
        }
        false
    });
    view.load_html(DOCUMENT, Some(BASE));
    view
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn media_libraries_load_offline_first_with_sri_cdnjs_fallback() {
        assert!(MEDIA.contains("/assets/chat-vendor/katex.min.js"));
        assert!(MEDIA.contains("/assets/chat-vendor/mermaid.min.js"));
        assert!(MEDIA.contains("/assets/chat-vendor/pdf.min.js"));
        let urls: Vec<&str> = MEDIA.match_indices("https://").map(|(i, _)| &MEDIA[i..]).collect();
        assert!(!urls.is_empty());
        for u in urls {
            assert!(u.starts_with("https://cdnjs.cloudflare.com/ajax/libs/"), "{}", &u[..60.min(u.len())]);
        }
        assert!(MEDIA.matches("\"sha384-").count() >= 4, "every remote library and worker carry their hash");
        assert!(MEDIA.contains("securityLevel: \"strict\""));
        assert!(ENHANCE.contains("__cvEnhance") && ENHANCE.contains("__cvMorphMessage"));
    }

    #[test]
    fn page_messages_need_a_type() {
        assert_eq!(parse(r#"{"type":"send","text":"hola"}"#).unwrap()["text"], "hola");
        assert!(parse(r#"{"text":"x"}"#).is_none());
        assert!(parse("nope").is_none());
    }

    #[test]
    fn calls_are_statements_with_json_arguments() {
        assert_eq!(call("files", &json!([{"path":"/a b.png"}])), r#"window.CV&&CV.files([{"path":"/a b.png"}]);void 0;"#);
    }

    #[test]
    fn the_page_has_its_hooks_and_no_remote_code() {
        for hook in [
            "window.CV",
            "messageHandlers.chat",
            "\"attach\"",
            "\"image\"",
            "\"key\"",
            "id=\"ask\"",
            "data-md-pick=\"lectura\"",
            "data-md-pick=\"documento\"",
            "data-md-pick=\"terminal\"",
            "data-md-pick=\"tarjetas\"",
            "data-md-pick=\"denso\"",
            "__cvEnhance",
            "__cvCopyCallback",
            "__cvOpenFileCallback",
        ] {
            assert!(DOCUMENT.contains(hook), "{hook}");
        }
        assert!(!DOCUMENT.contains("<script src"), "everything inline");
        assert!(DOCUMENT.contains("\"answer\""), "menu rows answer through /chat/answer");
        assert!(!DOCUMENT.contains("http://") && !DOCUMENT.contains("https://"), "no network");
        for emoji in ["📄", "⚡", "⚠", "🔴", "✅"] {
            assert!(!DOCUMENT.contains(emoji), "unexpected emoji {emoji} in chat_page.html");
        }
    }
}
