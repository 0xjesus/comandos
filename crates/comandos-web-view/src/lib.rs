//! `comandos-web-view`: plantillas del tablero en Rust (Fase 3b, decisión T1:
//! `web-sys` + `maud`, sin framework). Crate puro: compila igual en host y en
//! `wasm32-unknown-unknown`, sin dependencias web.
//!
//! ## Regla de escape
//!
//! Todo texto que venga del usuario, del servidor o de otra sesión entra en el
//! HTML por `maud` (`(expr)` escapa `& < > "`) o por las funciones de
//! [`escape`], que copian byte a byte los escapes del JS heredado (`esc`,
//! `mdEsc`, `attrEsc`). `maud::PreEscaped` queda reservado para HTML que genera
//! el propio crate (iconos SVG, marcado fijo); nunca para texto ajeno.
//!
//! `maud` no escapa `'` y los `esc()` del JS sí (`&#39;`). Tras `innerHTML` el
//! DOM es el mismo (un nodo de texto con `'`) y `outerHTML` vuelve a serializar
//! igual, así que la paridad de DOM no cambia; si un port necesita la *cadena*
//! idéntica a la del JS (p. ej. para comparar antes de reescribir), usa
//! [`escape::text`].

#![deny(
    clippy::unwrap_used,
    clippy::expect_used,
    clippy::indexing_slicing,
    clippy::string_slice,
    clippy::panic,
    clippy::unreachable,
    clippy::todo,
    clippy::unimplemented
)]

pub mod escape;

/// Draws Mermaid diagrams and PDF previews in the chat messages (web and desktop):
/// `window.__cvMedia(root)`. Its libraries load from cdnjs only when needed, with SRI.
pub const CHAT_MEDIA_JS: &str = include_str!("chat_media.js");
/// Per-block Copy (rendered / Markdown) on blockquotes, code blocks, tables and full AI replies,
/// plus collapsible tool steps in 1D Lectura (`window.__cvEnhance(root)`).
pub const CHAT_ENHANCE_JS: &str = include_str!("chat_enhance.js");
/// «Leer» on an answer: a free voice reads it (shared with the desktop chat page).
pub const CHAT_SPEECH_JS: &str = include_str!("chat_speech.js");
/// Dictation in the chat box: «Revisar» or «Enviar» what was said, transcribed by the
/// person's own computer (shared with the desktop chat page).
pub const CHAT_DICTATION_JS: &str = include_str!("chat_dictation.js");
pub mod push_settings;
pub mod session_config;
pub mod term_page;

/// La macro de plantillas, para que los componentes no fijen otra versión.
pub use maud;

pub mod work_marks;

pub mod utf16;

pub mod news;

pub mod command_sidebar;
pub mod handoff_job;
pub mod session_feed;
pub mod index_page;

pub mod theme_preferences;
pub mod user_themes;
pub mod usage_board;
pub mod system_health;
