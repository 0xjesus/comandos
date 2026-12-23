//! Chat view of the current session. The header (session and pane chips) is native;
//! the messages and the composer are a web page (`chat_page`) drawn from the HTML the
//! server renders for each message, like the phone: markdown, highlighted code, tables,
//! copy and edit in place, a card for approvals, files and pasted images. It is its
//! own page of the terminal stack, so nothing that re-shows the tabs or the mosaic can
//! draw tmux under it. It opens and closes only with the tab strip's chat button; the
//! wheel always scrolls tmux. The timer only fetches while the view is visible; an
//! unchanged transcript costs one tiny answer from the server.
//! «Ponerse al día» (the key beside the chat's) walks a queue of the splits that wait or
//! finished, like the phone: ‹ › in the header, and sending or answering moves on.
use super::*;
use crate::catch_up;
use crate::ui::chat_page;
use webkit2gtk::WebViewExt;

/// One message: role (`a` answer, `u` prompt, `t` tool calls), its text and its HTML.
type Message = (String, String, String);

#[derive(Default)]
pub(super) struct Owned {
    pub(super) on: Cell<bool>,
    view: RefCell<Option<View>>,
    /// `session|pane` the list shows.
    session: RefCell<String>,
    /// Pane chosen for the chat ("" = the window's active pane).
    pane: RefCell<String>,
    /// Pane the server answered for.
    answered: RefCell<String>,
    token: RefCell<String>,
    busy: Cell<bool>,
    chips: RefCell<String>,
    guard_sig: RefCell<String>,
    /// The transcript as last received; older turns stay folded until asked for.
    messages: RefCell<Vec<Message>>,
    expanded: Cell<bool>,
    /// Seconds since the transcript moved, as the server reported it.
    age: Cell<u64>,
    /// What the agent waits on (approval card), as last sent to the page.
    ask: RefCell<Value>,
    /// Active MCP hub approval id currently shown inline (empty: none).
    hub_approval: RefCell<String>,
    /// Scripts for the page before it finished loading.
    queue: RefCell<Vec<String>>,
    ready: Cell<bool>,
    /// «Ponerse al día»: the splits to go through, and the pending move to the next one.
    deck: RefCell<catch_up::Queue>,
    advance: RefCell<Option<glib::SourceId>>,
}
struct View {
    stack: gtk::Stack,
    /// Lazily created on first `chat_show(true)` so tmux-only sessions do not spawn
    /// a second WebKitWebProcess at startup.
    web: RefCell<Option<webkit2gtk::WebView>>,
    overlay: gtk::Overlay,
    guard_strip: gtk::Box,
    guard_veil: RefCell<Option<gtk::Widget>>,
    tabs_scroll: gtk::ScrolledWindow,
    tabs: gtk::Box,
    title: gtk::Label,
    model_box: gtk::Box,
    right_chip: gtk::Box,
    toggle: gtk::Button,
    catch_key: gtk::Button,
}

/// Where the collapsed view starts: the last agent answer (and what followed it), or
/// the last prompt while no answer exists yet.
fn cut(messages: &[Message]) -> usize {
    messages
        .iter()
        .rposition(|(r, _, _)| r == "a")
        .or_else(|| messages.iter().rposition(|(r, _, _)| r == "u"))
        .unwrap_or(0)
}

/// Agents whose transcript the chat can show.
pub(super) fn is_agent(command: &str) -> bool {
    matches!(command, "claude" | "codex" | "opencode" | "omp" | "muse" | "agy")
}

/// Chip text for a pane: its number and what runs there.
fn pane_label(n: usize, command: &str) -> String {
    let what = match command {
        "claude" => "Claude".to_owned(),
        "codex" => "Codex".to_owned(),
        "opencode" => "OpenCode".to_owned(),
        "omp" => "Oh My Pi".to_owned(),
        "muse" => "Muse Code".to_owned(),
        "agy" => "Antigravity".to_owned(),
        c if ui::overlays::is_shell(c) => "Terminal".to_owned(),
        c => c.to_owned(),
    };
    format!("{n} · {what}")
}

/// Words that never name a split on their own.
#[cfg(test)]
const FILLER: &[&str] = &[
    "de", "del", "la", "las", "el", "los", "en", "con", "para", "por", "a", "al", "y", "o", "u", "un", "una", "unos", "unas", "que", "se", "su", "sus",
    "lo", "le", "mi", "tu", "es", "the", "of", "and", "to", "for", "in", "on", "with",
];

/// One short word for a split's chip: the first name-like word after the first
/// (a capital, as in «Respuesta a Juna en Teams» → «Juna»), else the first word
/// that isn't filler; no title: what runs there. Same rule as the web and the app.
#[cfg(test)]
fn pane_word(title: &str, command: &str) -> String {
    let words: Vec<&str> = title
        .split_whitespace()
        .map(|w| w.trim_matches(|c: char| !c.is_alphanumeric()))
        .filter(|w| !w.is_empty() && !FILLER.contains(&w.to_lowercase().as_str()))
        .collect();
    let Some(first) = words.first() else {
        return pane_label(0, command).trim_start_matches("0 · ").to_owned();
    };
    words.iter().skip(1).find(|w| w.chars().next().is_some_and(char::is_uppercase)).unwrap_or(first).to_string()
}

/// «1 · Claude · relotto-jesus»: the pane's number, what runs there and its account.
fn chip_detail(n: usize, command: &str, account: &str) -> String {
    let label = pane_label(n, command);
    if account.is_empty() { label } else { format!("{label} · {account}") }
}

/// Tool mark badge glyph and color for a split tab (emoji-free).
fn tool_mark(command: &str) -> (&'static str, &'static str) {
    match command {
        "claude" => ("A", "#d97757"),
        "codex" => ("O", "#10a37f"),
        "grok" => ("G", "#fb923c"),
        "opencode" => ("OC", "#f0abfc"),
        "gemini" => ("G", "#4285f4"),
        "agy" => ("AG", "#93c5fd"),
        "omp" => ("π", "#c4b5fd"),
        "muse" => ("M", "#4f8cff"),
        "acp" => ("AC", "#67e8f9"),
        c if ui::overlays::is_shell(c) => ("T", "#384154"),
        _ => ("?", "#56627a"),
    }
}

/// Validates and normalizes the chat Markdown style key (`lectura` default).
fn valid_md_style(raw: &str) -> &'static str {
    match raw.trim() {
        "documento" => "documento",
        "terminal" => "terminal",
        "tarjetas" => "tarjetas",
        "denso" => "denso",
        _ => "lectura",
    }
}

fn md_style_path() -> Option<std::path::PathBuf> {
    let home = std::env::var_os("HOME")?;
    Some(std::path::Path::new(&home).join(".local/state/comandos/chat-md-style"))
}

fn load_md_style() -> &'static str {
    md_style_path()
        .and_then(|p| std::fs::read_to_string(p).ok())
        .map_or("lectura", |s| valid_md_style(&s))
}

fn save_md_style(raw: &str) {
    let style = valid_md_style(raw);
    if let Some(path) = md_style_path() {
        if let Some(parent) = path.parent() {
            let _ = std::fs::create_dir_all(parent);
        }
        let _ = std::fs::write(path, style);
    }
}

/// Extracts `(plain, optional_html)` from a JS `copy` message.
/// - `mode: "markdown"` -> strictly plain raw Markdown (`html: None`).
/// - `mode: "rendered"` (default) -> clean plain text + `Some(html)` when non-empty.
fn clipboard_payload(message: &Value) -> Option<(String, Option<String>)> {
    let plain = message["plain"].as_str().unwrap_or("");
    if plain.is_empty() {
        return None;
    }
    let mode = message["mode"].as_str().unwrap_or("rendered");
    if mode == "markdown" {
        return Some((plain.to_owned(), None));
    }
    let html = message["html"]
        .as_str()
        .filter(|h| !h.is_empty())
        .map(str::to_owned);
    Some((plain.to_owned(), html))
}

/// Text and HTML on the clipboard (HTML pastes with formatting in docs and mail).
fn copy_to_clipboard(plain: &str, html: Option<&str>) {
    if !gtk::is_initialized_main_thread() || plain.is_empty() {
        return;
    }
    let clipboard = gtk::Clipboard::get(&gdk::SELECTION_CLIPBOARD);
    match html {
        None => clipboard.set_text(plain),
        Some(html) => {
            let entry = |name: &str, info: u32| gtk::TargetEntry::new(name, gtk::TargetFlags::empty(), info);
            let targets = [
                entry("text/html", 0),
                entry("UTF8_STRING", 1),
                entry("text/plain;charset=utf-8", 1),
                entry("text/plain", 1),
                entry("STRING", 1),
                entry("TEXT", 1),
            ];
            let (plain, html) = (plain.to_owned(), html.to_owned());
            clipboard.set_with_data(&targets, move |_, data, info| {
                if info == 0 {
                    data.set(&gdk::Atom::intern("text/html"), 8, html.as_bytes());
                } else {
                    data.set_text(&plain);
                }
            });
        }
    }
    clipboard.store();
}

fn percent_decode_path(s: &str) -> String {
    let bytes = s.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%'
            && i + 2 < bytes.len()
            && let (Some(hi), Some(lo)) = (
                (bytes[i + 1] as char).to_digit(16),
                (bytes[i + 2] as char).to_digit(16),
            )
        {
            out.push(((hi << 4) | lo) as u8);
            i += 3;
            continue;
        }
        out.push(bytes[i]);
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

/// Opens a referenced local file or folder in Linux Files (`nautilus`):
/// - Directory -> opens the folder directly in `nautilus`
/// - File -> opens `nautilus --select <file>` (reveals and selects it in Files)
/// - Missing path -> opens the nearest existing parent directory in Files
fn open_local_file(raw: &str, base_dir: Option<&std::path::Path>) {
    let raw = raw.trim();
    if raw.is_empty() || raw.contains('\0') {
        return;
    }
    let decoded = if let Some(rest) = raw.strip_prefix("file://") {
        percent_decode_path(rest.strip_prefix("localhost").unwrap_or(rest))
    } else {
        raw.to_owned()
    };
    let mut path = if let Some(rest) = decoded.strip_prefix("~/") {
        std::env::var_os("HOME")
            .map(|h| std::path::PathBuf::from(h).join(rest))
            .unwrap_or_else(|| std::path::PathBuf::from(&decoded))
    } else if decoded == "~" {
        std::env::var_os("HOME")
            .map(std::path::PathBuf::from)
            .unwrap_or_else(|| std::path::PathBuf::from(&decoded))
    } else {
        std::path::PathBuf::from(&decoded)
    };
    if !path.is_absolute() {
        if let Some(root) = base_dir {
            let joined = root.join(&path);
            if joined.exists() {
                path = joined;
            }
        }
        if !path.is_absolute()
            && let Ok(cwd) = std::env::current_dir()
        {
            path = cwd.join(&path);
        }
    }
    let target = match std::fs::canonicalize(&path) {
        Ok(canon) => canon,
        Err(_) => {
            // Walk up to nearest existing parent folder so Files still opens cleanly.
            let mut cur = path.as_path();
            let mut found = None;
            while let Some(parent) = cur.parent() {
                if parent.exists() {
                    found = std::fs::canonicalize(parent).ok();
                    break;
                }
                cur = parent;
            }
            let Some(p) = found else { return };
            p
        }
    };

    let spawn = |bin: &str, args: &[&std::ffi::OsStr]| -> bool {
        std::process::Command::new(bin)
            .args(args)
            .stdin(std::process::Stdio::null())
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .spawn()
            .is_ok()
    };

    if target.is_dir() {
        if !spawn("nautilus", &[target.as_os_str()])
            && !spawn("gio", &[std::ffi::OsStr::new("open"), target.as_os_str()])
        {
            let _ = spawn("xdg-open", &[target.as_os_str()]);
        }
    } else if !spawn("nautilus", &[std::ffi::OsStr::new("--select"), target.as_os_str()]) {
        let dir = target.parent().unwrap_or(target.as_path());
        if !spawn("nautilus", &[dir.as_os_str()]) {
            let _ = spawn("xdg-open", &[dir.as_os_str()]);
        }
    }
}

fn open_url(url: &str) {
    if url.starts_with("http://") || url.starts_with("https://") || url.starts_with("mailto:") {
        let _ = gtk::show_uri_on_window(None::<&gtk::Window>, url, gtk::current_event_time());
    } else if url.starts_with("file://") || url.starts_with('/') || url.starts_with("~/") {
        open_local_file(url, None);
    }
}

/// A pasted or dropped image (a `data:` URL) saved where the agent can read it.
fn save_image(data_url: &str) -> Option<std::path::PathBuf> {
    let (head, body) = data_url.strip_prefix("data:")?.split_once(',')?;
    let (mime, encoding) = head.split_once(';')?;
    if encoding != "base64" || !mime.starts_with("image/") {
        return None;
    }
    let ext = match mime {
        "image/jpeg" => "jpg",
        "image/gif" => "gif",
        "image/webp" => "webp",
        _ => "png",
    };
    let bytes = glib::base64_decode(body);
    if bytes.is_empty() {
        return None;
    }
    let dir = glib::user_cache_dir().join("comandos").join("chat-files");
    std::fs::create_dir_all(&dir).ok()?;
    let stamp = glib::DateTime::now_local().ok()?.format("%Y%m%d-%H%M%S").ok()?;
    let mut path = dir.join(format!("imagen-{stamp}.{ext}"));
    let mut n = 2;
    while path.exists() {
        path = dir.join(format!("imagen-{stamp}-{n}.{ext}"));
        n += 1;
    }
    std::fs::write(&path, bytes).ok()?;
    Some(path)
}

/// Present while the person reads sessions as a chat, so a relaunch keeps the view.
fn chat_mark() -> Option<std::path::PathBuf> {
    let home = std::env::var_os("HOME")?;
    Some(std::path::Path::new(&home).join(".local/state/comandos/chat-view"))
}

/// Header `C · Pestañas`: top row of split tabs (active tab merged into the panel)
/// + slim sub-bar below with session name + model/effort on the left and unified 2B chip on the right.
fn build_head() -> (gtk::Box, gtk::ScrolledWindow, gtk::Box, gtk::Label, gtk::Box, gtk::Box) {
    let head = gtk::Box::new(gtk::Orientation::Vertical, 0);
    head.style_context().add_class("cv-head");

    // Row 1: Split tabs strip
    let tabs_scroll = gtk::ScrolledWindow::new(gtk::Adjustment::NONE, gtk::Adjustment::NONE);
    tabs_scroll.set_policy(gtk::PolicyType::Automatic, gtk::PolicyType::Never);
    tabs_scroll.set_shadow_type(gtk::ShadowType::None);
    tabs_scroll.style_context().add_class("cv-tabs-scroll");
    tabs_scroll.set_no_show_all(true);
    let tabs = gtk::Box::new(gtk::Orientation::Horizontal, 2);
    tabs.style_context().add_class("cv-tabs");
    tabs_scroll.add(&tabs);
    head.pack_start(&tabs_scroll, false, false, 0);

    // Row 2: Slim sub-bar (session + model/effort on left, unified 2B chip on right)
    let sub = gtk::Box::new(gtk::Orientation::Horizontal, 10);
    sub.style_context().add_class("cv-sub");
    let left = gtk::Box::new(gtk::Orientation::Horizontal, 8);
    left.set_valign(gtk::Align::Center);
    let title = gtk::Label::new(None);
    title.style_context().add_class("cv-title");
    title.set_xalign(0.0);
    title.set_ellipsize(pango::EllipsizeMode::End);
    title.set_max_width_chars(24);
    left.pack_start(&title, false, false, 0);

    let model_box = gtk::Box::new(gtk::Orientation::Horizontal, 6);
    model_box.set_valign(gtk::Align::Center);
    model_box.set_no_show_all(true);
    left.pack_start(&model_box, false, false, 0);

    let right_chip = gtk::Box::new(gtk::Orientation::Horizontal, 6);
    right_chip.set_valign(gtk::Align::Center);
    right_chip.set_no_show_all(true);

    sub.pack_start(&left, true, true, 0);
    sub.pack_end(&right_chip, false, false, 0);
    head.pack_start(&sub, false, false, 0);

    (head, tabs_scroll, tabs, title, model_box, right_chip)
}

impl App {
    /// Adds the chat as the `chat` page of the terminal stack (`term` is the other).
    pub(super) fn install_chat(self: &Rc<Self>, stack: &gtk::Stack) {
        let root = gtk::Box::new(gtk::Orientation::Vertical, 0);
        root.style_context().add_class("cv-root");
        let (bar, tabs_scroll, tabs, title, model_box, right_chip) = build_head();
        let guard_strip = gtk::Box::new(gtk::Orientation::Vertical, 0);
        guard_strip.set_no_show_all(true);
        let overlay = gtk::Overlay::new();
        overlay.set_hexpand(true);
        overlay.set_vexpand(true);
        root.pack_start(&bar, false, false, 0);
        root.pack_start(&guard_strip, false, false, 0);
        root.pack_start(&overlay, true, true, 0);
        root.show_all();
        stack.add_named(&root, "chat");
        let toggle = ui::icons::button("chat", 18, "Ver como chat");
        toggle.set_widget_name("chat");
        toggle.style_context().add_class("cc-key");
        let weak = Rc::downgrade(self);
        toggle.connect_clicked(move |_| {
            if let Some(app) = weak.upgrade() {
                let on = !app.chat.on.get();
                if on {
                    app.chat.pane.replace(String::new());
                } else if app.chat.deck.borrow().on() {
                    app.catch_stop();
                }
                app.chat_show(on);
            }
        });
        let catch_key = ui::icons::button("deck", 18, "Ponerse al día");
        catch_key.set_widget_name("catch-up");
        catch_key.style_context().add_class("cc-key");
        let weak = Rc::downgrade(self);
        catch_key.connect_clicked(move |_| {
            if let Some(app) = weak.upgrade() {
                app.catch_toggle();
            }
        });
        self.tab_layout.actions().pack_start(&catch_key, false, false, 0);
        self.tab_layout.actions().pack_start(&toggle, false, false, 0);
        catch_key.show();
        toggle.show();
        *self.chat.view.borrow_mut() = Some(View {
            stack: stack.clone(),
            web: RefCell::new(None),
            overlay,
            guard_strip,
            guard_veil: RefCell::new(None),
            tabs_scroll,
            tabs,
            title,
            model_box,
            right_chip,
            toggle,
            catch_key,
        });
        // A relaunch comes back in the view the person left (chat or terminal).
        if chat_mark().is_some_and(|p| p.exists()) {
            let weak = Rc::downgrade(self);
            glib::idle_add_local_once(move || {
                if let Some(app) = weak.upgrade() {
                    app.chat_show(true);
                }
            });
        }
        let weak_sw = Rc::downgrade(self);
        self.notebook.connect_switch_page(move |_, _, _| {
            let weak = weak_sw.clone();
            glib::idle_add_local_once(move || {
                if let Some(app) = weak.upgrade()
                    && app.chat.on.get()
                {
                    app.chat_tick(true);
                }
            });
        });
        let weak = Rc::downgrade(self);
        glib::timeout_add_local(Duration::from_millis(1500), move || {
            let Some(app) = weak.upgrade().filter(|a| !a.closed.load(Ordering::Acquire)) else {
                return glib::ControlFlow::Break;
            };
            app.chat_tick(false);
            glib::ControlFlow::Continue
        });
    }
    /// Creates the chat WebView on first use, sharing the dashboard's `WebContext`
    /// so `cc-app` never spawns a duplicate `WebKitNetworkProcess`.
    fn ensure_chat_web(self: &Rc<Self>) -> Option<webkit2gtk::WebView> {
        let overlay = {
            let guard = self.chat.view.borrow();
            let view = guard.as_ref()?;
            if let Some(existing) = view.web.borrow().as_ref() {
                return Some(existing.clone());
            }
            view.overlay.clone()
        };
        let weak = Rc::downgrade(self);
        let shared_ctx = self.ensure_web_context();
        let web = chat_page::view_in_context(Some(&shared_ctx), move |message| {
            if let Some(app) = weak.upgrade().filter(|a| !a.closed.load(Ordering::Acquire)) {
                app.chat_message(&message);
            }
        });
        // Right-click: the same menu as the terminal (copy, paste, the reply, splits,
        // close…) for the pane the chat shows. The composer keeps WebKit's text menu.
        let weak = Rc::downgrade(self);
        web.connect_context_menu(move |_, _, event, hit| {
            use webkit2gtk::HitTestResultExt;
            if hit.context_is_editable() {
                return false;
            }
            let Some(app) = weak.upgrade().filter(|a| !a.closed.load(Ordering::Acquire)) else { return false };
            let Ok(button) = event.clone().downcast::<gdk::EventButton>() else { return false };
            let Some(key) = app.current_session() else { return false };
            let pane = {
                let answered = app.chat.answered.borrow().clone();
                if answered.starts_with('%') { answered } else { app.chat.pane.borrow().clone() }
            };
            if !pane.starts_with('%') {
                return false;
            }
            app.terminal_menu(&key, &button, app_t16::MenuAt::Chat(pane));
            true
        });
        overlay.add(&web);
        web.show();
        if let Some(view) = &*self.chat.view.borrow() {
            *view.web.borrow_mut() = Some(web.clone());
        }
        Some(web)
    }
    /// Copy or Paste in the chat page (the selected text; the composer).
    pub(super) fn chat_edit(&self, command: &str) {
        if let Some(view) = &*self.chat.view.borrow()
            && let Some(web) = view.web.borrow().as_ref()
        {
            web.execute_editing_command(command);
        }
    }
    /// Runs `CV.<function>(arg)` in the page, or queues it until the page is ready.
    fn chat_js(&self, function: &str, arg: &Value) {
        let has_web = self
            .chat
            .view
            .borrow()
            .as_ref()
            .is_some_and(|v| v.web.borrow().is_some());
        if !has_web {
            return;
        }
        let script = chat_page::call(function, arg);
        if !self.chat.ready.get() {
            self.chat.queue.borrow_mut().push(script);
            return;
        }
        if let Some(view) = &*self.chat.view.borrow()
            && let Some(web) = view.web.borrow().as_ref()
        {
            web.evaluate_javascript(&script, None, None, None::<&gio::Cancellable>, |_| {});
        }
    }
    /// What the page asks for.
    fn chat_message(self: &Rc<Self>, message: &Value) {
        match message["type"].as_str().unwrap_or("") {
            "ready" => {
                self.chat.ready.set(true);
                if let Some(base) = self.cfg.dash_url() {
                    self.chat_js("assetBase", &json!(base));
                }
                let theme = chat_page::theme_vars(self.applied_theme.borrow().as_ref());
                self.chat_js("theme", &theme);
                self.chat_js("mdStyle", &json!(load_md_style()));
                let queued: Vec<String> = self.chat.queue.borrow_mut().drain(..).collect();
                if let Some(view) = &*self.chat.view.borrow()
                    && let Some(web) = view.web.borrow().as_ref()
                {
                    for script in queued {
                        web.evaluate_javascript(&script, None, None, None::<&gio::Cancellable>, |_| {});
                    }
                }
            }
            "md_style" => {
                if let Some(style) = message["style"].as_str() {
                    save_md_style(style);
                }
            }
            "send" => {
                if let Some(text) = message["text"].as_str().filter(|t| !t.trim().is_empty()) {
                    self.chat.age.set(0);
                    self.chat_post("/send", json!({"text": text}));
                }
            }
            "key" => {
                if let Some(key) = message["key"].as_str() {
                    self.chat_post("/key", json!({"key": key}));
                }
            }
            // A row of the menu card: the server reads the screen again and moves to it.
            "answer" => {
                if let (Some(sig), Some(row)) = (message["sig"].as_str(), message["row"].as_u64()) {
                    let text = message["text"].as_str().unwrap_or("");
                    let mut body = json!({"sig": sig, "row": row});
                    // A tick in a multiple choice keeps the split while catching up.
                    if message["fill"] == true || message["stay"] == true {
                        body["stay"] = true.into();
                    }
                    // `fill`: «Type something» as it is written (even emptied), no Enter.
                    if message["fill"] == true {
                        body["fill"] = true.into();
                        body["text"] = text.into();
                    } else if !text.trim().is_empty() {
                        body["text"] = text.into();
                    }
                    self.chat_post("/chat/answer", body);
                }
            }
            "hub_approval" => {
                if let (Some(id), Some(decision)) = (
                    message["id"].as_str().filter(|s| !s.is_empty()),
                    message["decision"]
                        .as_str()
                        .filter(|d| matches!(*d, "approve" | "deny")),
                ) {
                    let dash = self.dash.clone();
                    let body = json!({"id": id, "decision": decision});
                    let weak = Rc::downgrade(self);
                    self.jobs.spawn(
                        move || dash.post("/api/hub/approval-decide", &body, Duration::from_secs(5)),
                        move |result| {
                            let Some(app) = weak.upgrade() else { return };
                            match result {
                                Ok((status, _)) if status < 300 => {
                                    app.chat.hub_approval.replace(String::new());
                                    app.chat_js("hubApproval", &Value::Null);
                                }
                                Ok((_, body)) => {
                                    let why = body["error"].as_str().unwrap_or("No se pudo confirmar.");
                                    app.status.set_text(why);
                                    app.chat.hub_approval.replace(String::new());
                                }
                                Err(error) => {
                                    app.status.set_text(&format!("Chat: {error:?}"));
                                    app.chat.hub_approval.replace(String::new());
                                }
                            }
                            app.chat_tick(true);
                        },
                    );
                }
            }
            // The queue bar over the message box: ‹ and «Siguiente».
            "step" => {
                if self.chat.deck.borrow().on() {
                    self.catch_step(if message["delta"].as_i64() == Some(-1) { -1 } else { 1 });
                }
            }
            "more" => {
                self.chat.expanded.set(!self.chat.expanded.get());
                self.chat_draw(false, true);
            }
            "copy" => {
                if let Some((plain, html)) = clipboard_payload(message) {
                    copy_to_clipboard(&plain, html.as_deref());
                }
            }
            "open" => open_url(message["url"].as_str().unwrap_or("")),
            "open-file" => open_local_file(
                message["path"].as_str().unwrap_or(""),
                self.cfg.repo_root(),
            ),
            "attach" => self.chat_attach(),
            // Dictation: the server transcribes the page's recording with Whisper.
            "stt" => {
                if let (Some(id), Some(audio)) = (message["id"].as_u64(), message["audio"].as_str()) {
                    self.chat_stt(id, audio.to_owned());
                }
            }
            // «Leer»: the server renders the piece with Edge's voice; the page plays it.
            "speak" => {
                if let (Some(id), Some(text)) = (message["id"].as_u64(), message["text"].as_str()) {
                    self.chat_speak(id, text.to_owned());
                }
            }
            "image" => {
                if let Some(path) = message["data"].as_str().and_then(save_image) {
                    let data = message["data"].clone();
                    self.chat_js("files", &json!([{"path": path, "thumb": data}]));
                }
            }
            _ => {}
        }
    }
    /// One piece of an answer as audio for the page (`CV.audio`): a `data:` address,
    /// or none when the voice did not answer.
    fn chat_speak(self: &Rc<Self>, id: u64, text: String) {
        use base64::Engine;
        let dash = self.dash.clone();
        let weak = Rc::downgrade(self);
        let back = crate::jobs::to_main(move |url: Value| {
            if let Some(app) = weak.upgrade().filter(|a| !a.closed.load(Ordering::Acquire)) {
                app.chat_js("audio", &json!({"id": id, "url": url}));
            }
        });
        // Its own thread: a voice that takes seconds must not hold the short jobs.
        let work = move || {
            let url = match dash.post_bytes("/tts", &json!({"text": text}), Duration::from_secs(25)) {
                Ok((200, mp3)) if !mp3.is_empty() => Value::String(format!("data:audio/mpeg;base64,{}", base64::engine::general_purpose::STANDARD.encode(mp3))),
                _ => Value::Null,
            };
            let _ = back.send_blocking(url);
        };
        if crate::jobs::spawn_loop("speak", work).is_err() {
            self.chat_js("audio", &json!({"id": id, "url": Value::Null}));
        }
    }
    /// A dictation for the page (`CV.dictated`): its text, or why there is none.
    fn chat_stt(self: &Rc<Self>, id: u64, audio: String) {
        let dash = self.dash.clone();
        let weak = Rc::downgrade(self);
        let back = crate::jobs::to_main(move |answer: Value| {
            if let Some(app) = weak.upgrade().filter(|a| !a.closed.load(Ordering::Acquire)) {
                app.chat_js("dictated", &answer);
            }
        });
        // Its own thread: Whisper takes seconds and must not hold the short jobs.
        let work = move || {
            // Base64 of 16-bit 16 kHz audio: 4 characters per 3 bytes, 32 000 bytes a second.
            let seconds = (audio.len() as u64 * 3 / 4) / 32_000;
            let answer = match dash.post("/stt", &json!({"audio": audio, "format": "wav"}), Duration::from_secs(60 + 2 * seconds)) {
                Ok((200, body)) => json!({"id": id, "text": body["text"].as_str().unwrap_or("")}),
                Ok((_, body)) => json!({"id": id, "error": body["error"].as_str().unwrap_or("Tu computadora no pudo transcribir.")}),
                Err(_) => json!({"id": id, "error": "No pude llegar al servidor de ComandOS para transcribir."}),
            };
            let _ = back.send_blocking(answer);
        };
        if crate::jobs::spawn_loop("stt", work).is_err() {
            self.chat_js("dictated", &json!({"id": id, "error": "No pude empezar la transcripción."}));
        }
    }
    /// «+»: pick files; their paths go into the message (the agent reads them, and
    /// Claude takes image paths as images).
    fn chat_attach(self: &Rc<Self>) {
        let dialog = gtk::FileChooserNative::new(
            Some("Adjuntar archivos"),
            Some(&self.window),
            gtk::FileChooserAction::Open,
            Some("Adjuntar"),
            Some("Cancelar"),
        );
        dialog.set_select_multiple(true);
        if dialog.run() == gtk::ResponseType::Accept {
            let files: Vec<Value> = dialog
                .filenames()
                .into_iter()
                .map(|p| json!({"path": p.to_string_lossy()}))
                .collect();
            if !files.is_empty() {
                self.chat_js("files", &Value::Array(files));
            }
        }
        dialog.destroy();
    }
    fn chat_show(self: &Rc<Self>, on: bool) {
        self.chat.on.set(on);
        if let Some(mark) = chat_mark() {
            if on {
                let _ = mark.parent().map(std::fs::create_dir_all);
                let _ = std::fs::write(&mark, "");
            } else {
                let _ = std::fs::remove_file(&mark);
            }
        }
        let web = if on { self.ensure_chat_web() } else { None };
        if let Some(view) = &*self.chat.view.borrow() {
            view.stack.set_visible_child_name(if on { "chat" } else { "term" });
            if let Some(web) = web.as_ref() {
                web.grab_focus();
            }
            view.toggle.set_tooltip_text(Some(if on { "Ver terminal" } else { "Ver como chat" }));
            let ctx = view.toggle.style_context();
            if on { ctx.add_class("cv-on") } else { ctx.remove_class("cv-on") }
        }
        if !on {
            self.focus_refresh();
            self.focus_current_term();
            return;
        }
        self.focus_refresh();
        let theme = chat_page::theme_vars(self.applied_theme.borrow().as_ref());
        self.chat_js("theme", &theme);
        self.chat_js("focus", &Value::Null);
        self.chat.session.replace(String::new());
        self.chat_tick(true);
    }
    fn chat_title(&self, session: &str) -> String {
        let key = self.current_session().unwrap_or_default();
        self.labels
            .borrow()
            .get(&key)
            .map(|tab| tab.text.text().to_string())
            .filter(|t| !t.trim().is_empty())
            .unwrap_or_else(|| session.to_owned())
    }
    fn chat_target(&self) -> String {
        self.current_session()
            .and_then(|key| key.split(':').next().map(str::to_owned))
            .unwrap_or_default()
    }
    /// Header `C · Pestañas`: top row of split tabs + slim sub-bar with session, model/effort,
    /// and unified 2B right chip. Also syncs the chat view's 3E pane guard.
    fn chat_chips(self: &Rc<Self>) {
        let Some(key) = self.current_session() else { return };
        let records: Vec<(String, String, bool)> = {
            let boxes = self.t17.boxes.borrow();
            let Some(owner) = boxes.get(&key) else { return };
            let mut panes = owner.panes.borrow().clone();
            panes.sort_by_key(|p| (p.geometry.top, p.geometry.left));
            panes.into_iter().map(|p| (p.geometry.id, p.command, p.active)).collect()
        };
        let chosen = {
            let answered = self.chat.answered.borrow().clone();
            if answered.is_empty() {
                records.iter().find(|r| r.2).map(|r| r.0.clone()).unwrap_or_default()
            } else {
                answered
            }
        };
        let session = key.split(':').next().unwrap_or(&key).to_owned();
        // Title, account, and status class of each pane from live rows + feed.
        let extra: Vec<(String, String, &'static str)> = {
            let items = self.pane_items.borrow();
            let feed = self.feed.feed.borrow();
            let feed_panes = feed.as_ref().and_then(|f| f.sessions.get(&session)).map(|e| &e.pane_list);
            records
                .iter()
                .map(|(pane, _, _)| {
                    let it = items.get(pane);
                    let text = |k: &str| it.and_then(|v| v.get(k)).and_then(Value::as_str).unwrap_or("").to_owned();
                    let account = text("account");
                    let dot_cls = feed_panes
                        .and_then(|pl| pl.iter().find(|p| p.pane == *pane))
                        .map(|p| match p.state {
                            crate::feed::FeedState::Work => "work",
                            crate::feed::FeedState::Ask | crate::feed::FeedState::Limit => "wait",
                            crate::feed::FeedState::Idle if !p.reply.is_empty() => "done",
                            crate::feed::FeedState::Idle => "idle",
                        })
                        .unwrap_or_else(|| match text("status").as_str() {
                            "working" | "running" => "work",
                            "waiting" | "ask" => "wait",
                            "done" | "ready" => "done",
                            _ => "idle",
                        });
                    (text("agentTitle"), if account == "unknown" { String::new() } else { account }, dot_cls)
                })
                .collect()
        };
        let owner = self.t17.boxes.borrow().get(&key).cloned();
        let ext: Vec<Option<(String, String, String, Option<Value>, String, String, String, Option<Value>)>> = {
            let models = self.t17.models.borrow();
            let panes = models
                .get(&session)
                .and_then(|v| v.get("panes"))
                .and_then(Value::as_array)
                .cloned()
                .unwrap_or_default();
            records
                .iter()
                .map(|(pane, _, _)| {
                    let guard = self.pane_guard_health(&session, pane);
                    let row = panes.iter().find(|p| p.get("pane").and_then(Value::as_str) == Some(pane.as_str()));
                    let field = |k: &str| {
                        row.and_then(|r| r.get(k))
                            .and_then(Value::as_str)
                            .unwrap_or_default()
                            .to_owned()
                    };
                    let harness = field("harness");
                    let motor = {
                        let m = field("motor");
                        if m.is_empty() { harness.clone() } else { m }
                    };
                    let account = field("hAcct");
                    if app_t17_panes::CHIP_HARNESSES.contains(&harness.as_str())
                        && let Some(owner) = &owner
                    {
                        self.want_chip(owner, pane, &harness, &account, app_t17_panes::CHIP_FRESH_SECONDS);
                    }
                    let summary = owner.as_ref().and_then(|o| {
                        self.t17
                            .chips
                            .borrow()
                            .get(&app_t17_panes::chip_key(&o.session, pane))
                            .map(|(_, v)| v.clone())
                            .filter(|v| v["ok"] == true)
                    });
                    let model = field("model");
                    let effort = field("effort");
                    let state = field("state");
                    Some((harness, motor, account, summary, model, effort, state, guard))
                })
                .collect()
        };
        let digest: Vec<String> = ext
            .iter()
            .map(|e| {
                e.as_ref()
                    .map(|(h, mo, a, s, m, ef, st, g)| {
                        format!(
                            "{h}/{mo}/{a}/{m}/{ef}/{st}/{}/{}",
                            s.as_ref()
                                .map(|v| format!("{}{}{}", v["mcps"]["on"], v["mcps"]["total"], v["skills"]["on"]))
                                .unwrap_or_default(),
                            g.as_ref().map(Value::to_string).unwrap_or_default()
                        )
                    })
                    .unwrap_or_default()
            })
            .collect();
        let signature = format!("{chosen}|{records:?}|{extra:?}|{digest:?}");
        // An open popover keeps its chip anchor.
        if *self.chat.chips.borrow() == signature || self.t17.chip_open.borrow().is_some() {
            self.chat_sync_guard();
            return;
        }
        self.chat.chips.replace(signature);
        {
        let Some(view) = &*self.chat.view.borrow() else { return };
        for child in view.tabs.children() {
            view.tabs.remove(&child);
        }
        for child in view.model_box.children() {
            view.model_box.remove(&child);
        }
        for child in view.right_chip.children() {
            view.right_chip.remove(&child);
        }

        let target_session = self.chat_target();
        let name = self.chat_title(&target_session);
        view.title.set_text(&name);
        view.title.set_tooltip_text(Some(&name));
        view.tabs_scroll.set_visible(!records.is_empty());
        view.model_box.set_visible(false);
        view.right_chip.set_visible(false);

        let fg = self
            .applied_theme
            .borrow()
            .as_ref()
            .and_then(|t| t.values.get("fg").or_else(|| t.values.get("text")))
            .and_then(Value::as_str)
            .unwrap_or("#ECECEC")
            .to_owned();

        // Row 1: One tab per split (status dot + tool mark badge + full split title + × close button when >1 split).
        let multi_split = records.len() > 1;
        let active_session = owner
            .as_ref()
            .map(|o| o.session.clone())
            .unwrap_or_default();
        for (n, (pane, command, _)) in records.iter().enumerate() {
            let (agent_title, account, dot_cls) = extra
                .get(n)
                .map(|(t, a, d)| (t.as_str(), a.as_str(), *d))
                .unwrap_or(("", "", "idle"));
            let motor_hint = ext
                .get(n)
                .and_then(|e| e.as_ref())
                .map(|(_, mo, ..)| mo.as_str())
                .filter(|s| !s.is_empty())
                .unwrap_or(command.as_str());
            let detail = chip_detail(n + 1, command, account);
            let tab_title = if agent_title.is_empty() {
                detail.clone()
            } else {
                agent_title.to_owned()
            };

            let tab = gtk::Button::new();
            tab.style_context().add_class("cv-tab");
            if *pane == chosen {
                tab.style_context().add_class("on");
            }
            tab.set_relief(gtk::ReliefStyle::None);
            tab.set_can_focus(false);

            let row = gtk::Box::new(gtk::Orientation::Horizontal, 7);
            row.set_valign(gtk::Align::Center);

            // Status dot
            let dot = gtk::Box::new(gtk::Orientation::Horizontal, 0);
            dot.set_size_request(8, 8);
            dot.set_valign(gtk::Align::Center);
            dot.style_context().add_class("cv-dot");
            dot.style_context().add_class(dot_cls);
            row.pack_start(&dot, false, false, 0);

            // Tool mark badge
            let (glyph_txt, badge_color) = tool_mark(motor_hint);
            let badge = gtk::EventBox::new();
            badge.style_context().add_class("pp-logo");
            badge.set_valign(gtk::Align::Center);
            let prov = gtk::CssProvider::new();
            if prov
                .load_from_data(format!(".pp-logo{{background-color:{badge_color};}}").as_bytes())
                .is_ok()
            {
                badge
                    .style_context()
                    .add_provider(&prov, gtk::STYLE_PROVIDER_PRIORITY_APPLICATION);
            }
            let glyph = gtk::Label::new(Some(glyph_txt));
            glyph.style_context().add_class("pp-logo-glyph");
            glyph.set_halign(gtk::Align::Center);
            glyph.set_valign(gtk::Align::Center);
            badge.add(&glyph);
            row.pack_start(&badge, false, false, 0);

            // Full split title
            let lbl = gtk::Label::new(Some(&tab_title));
            lbl.style_context().add_class("cv-tab-title");
            lbl.set_ellipsize(pango::EllipsizeMode::End);
            lbl.set_max_width_chars(34);
            lbl.set_xalign(0.0);
            row.pack_start(&lbl, false, false, 0);

            tab.add(&row);
            let hint = if is_agent(command) {
                "Ver la conversación de este split"
            } else {
                "Este split es una terminal sin agente"
            };
            let tip = if agent_title.is_empty() {
                format!("{detail}\n{hint}")
            } else {
                format!("{agent_title}\n{detail}\n{hint}")
            };
            tab.set_tooltip_text(Some(&tip));
            let (weak, pane_id) = (Rc::downgrade(self), pane.clone());
            tab.connect_clicked(move |_| {
                if let Some(app) = weak.upgrade() {
                    app.chat.pane.replace(pane_id.clone());
                    app.chat_tick(true);
                }
            });
            if multi_split && !active_session.is_empty() {
                let wrap = gtk::Box::new(gtk::Orientation::Horizontal, 0);
                wrap.style_context().add_class("cv-tab-wrap");
                if *pane == chosen {
                    wrap.style_context().add_class("on");
                }
                wrap.pack_start(&tab, false, false, 0);
                let close_btn = gtk::Button::with_label("×");
                close_btn.set_relief(gtk::ReliefStyle::None);
                close_btn.set_can_focus(false);
                close_btn.set_valign(gtk::Align::Center);
                close_btn.style_context().add_class("cv-tab-x");
                close_btn.set_sensitive(self.writable());
                close_btn.set_tooltip_text(Some(if self.english.get() {
                    "Close this split pane"
                } else {
                    "Cerrar este split"
                }));
                let (weak, sess, pid) = (Rc::downgrade(self), active_session.clone(), pane.clone());
                close_btn.connect_clicked(move |_| {
                    if let Some(app) = weak.upgrade() {
                        app.close_split(&sess, &pid);
                    }
                });
                wrap.pack_start(&close_btn, false, false, 0);
                view.tabs.pack_start(&wrap, false, false, 0);
            } else {
                view.tabs.pack_start(&tab, false, false, 0);
            }
        }
        view.tabs.show_all();

        // Row 2: Slim sub-bar left (model + effort + check) & right (unified 2B chip).
        let at = records.iter().position(|(p, _, _)| *p == chosen);
        if let (Some(n), Some(owner)) = (at, &owner)
            && let Some((harness, motor, account, summary, model, effort, state, guard)) =
                ext.get(n).and_then(|e| e.as_ref())
        {
            if !model.is_empty() {
                let sep = gtk::Separator::new(gtk::Orientation::Vertical);
                sep.set_valign(gtk::Align::Center);
                sep.set_size_request(1, 13);
                view.model_box.pack_start(&sep, false, false, 0);

                let (glyph_txt, badge_color) = tool_mark(if motor.is_empty() { harness } else { motor });
                let badge = gtk::EventBox::new();
                badge.style_context().add_class("pp-logo");
                badge.set_valign(gtk::Align::Center);
                let prov = gtk::CssProvider::new();
                if prov
                    .load_from_data(format!(".pp-logo{{background-color:{badge_color};}}").as_bytes())
                    .is_ok()
                {
                    badge
                        .style_context()
                        .add_provider(&prov, gtk::STYLE_PROVIDER_PRIORITY_APPLICATION);
                }
                let glyph = gtk::Label::new(Some(glyph_txt));
                glyph.style_context().add_class("pp-logo-glyph");
                badge.add(&glyph);
                view.model_box.pack_start(&badge, false, false, 0);

                let esc = glib::markup_escape_text;
                let m_lbl = gtk::Label::new(None);
                m_lbl.style_context().add_class("cv-meta");
                m_lbl.set_markup(&if effort.is_empty() {
                    format!(
                        "<span foreground=\"{fg}\" weight=\"bold\">{}</span>",
                        esc(model)
                    )
                } else {
                    format!(
                        "<span foreground=\"{fg}\" weight=\"bold\">{}</span> <span foreground=\"#8A8F98\">{}</span>",
                        esc(model),
                        esc(effort)
                    )
                });
                view.model_box.pack_start(&m_lbl, false, false, 0);

                let (st_color, sym) = match state.as_str() {
                    "verified" => ("#3fb950", "✓"),
                    "changing" => ("#fbbf24", "⟳"),
                    _ => ("#9CA3AF", "◌"),
                };
                let chk = gtk::Label::new(None);
                chk.set_markup(&format!("<span foreground=\"{st_color}\" weight=\"bold\">{sym}</span>"));
                view.model_box.pack_start(&chk, false, false, 0);
                for child in view.model_box.children() {
                    child.show_all();
                }
                view.model_box.set_visible(true);
            }

            let alias = Some(account.as_str()).filter(|a| {
                !a.is_empty()
                    && *a != "unknown"
                    && matches!(harness.as_str(), "claude" | "codex" | "grok")
            });
            let chip = app_t17_panes::chip_button(
                alias,
                summary.as_ref(),
                guard.as_ref(),
                self.english.get(),
                &fg,
            );
            chip.set_valign(gtk::Align::Center);
            let weak = Rc::downgrade(self);
            let owner_w = Rc::downgrade(owner);
            let pane_id = records.get(n).map(|r| r.0.clone()).unwrap_or_default();
            let target = (pane_id, harness.clone(), alias.unwrap_or_default().to_owned());
            chip.connect_clicked(move |b| {
                if let (Some(app), Some(owner)) = (weak.upgrade(), owner_w.upgrade()) {
                    let g = app.pane_guard_health(&owner.session, &target.0);
                    app.chip_popover(b, &owner, &target.0, &target.1, &target.2, g.as_ref());
                }
            });
            view.right_chip.pack_start(&chip, false, false, 0);
            for child in view.right_chip.children() {
                child.show_all();
            }
            view.right_chip.set_visible(true);
        }
        }
        self.chat_sync_guard();
    }

    /// Syncs the 3E foldable pane guard inside the Chat view for the active chat pane.
    pub(super) fn chat_sync_guard(self: &Rc<Self>) {
        let session = self.chat_target();
        let pane = {
            let answered = self.chat.answered.borrow().clone();
            if answered.starts_with('%') {
                answered
            } else {
                let p = self.chat.pane.borrow().clone();
                if p.starts_with('%') {
                    p
                } else {
                    self.current_session()
                        .and_then(|k| {
                            self.t17
                                .boxes
                                .borrow()
                                .get(&k)
                                .and_then(|o| o.panes.borrow().iter().find(|p| p.active).map(|p| p.geometry.id.clone()))
                        })
                        .unwrap_or_default()
                }
            }
        };
        let fallback_title = self.chat_title(&session);
        let guard_view = if !session.is_empty() && pane.starts_with('%') {
            self.pane_guard_view(&session, &pane, &fallback_title)
        } else {
            None
        };
        let sig = guard_view
            .as_ref()
            .map(|v| {
                format!(
                    "{session}|{pane}|{:?}|{:?}|{}|{}|{}",
                    v.mode,
                    v.severity,
                    v.is_sleep,
                    v.tokens / 1_000,
                    v.ignored_count
                )
            })
            .unwrap_or_default();
        if *self.chat.guard_sig.borrow() == sig {
            return;
        }
        *self.chat.guard_sig.borrow_mut() = sig;

        let (strip_slot, overlay, prev_veil) = {
            let Some(view) = &*self.chat.view.borrow() else { return };
            (
                view.guard_strip.clone(),
                view.overlay.clone(),
                view.guard_veil.borrow_mut().take(),
            )
        };
        for child in strip_slot.children() {
            strip_slot.remove(&child);
        }
        if let Some(old_veil) = prev_veil {
            overlay.remove(&old_veil);
        }
        strip_slot.set_visible(false);

        let Some(v) = guard_view else { return };
        match v.mode {
            crate::feed::GuardMode::FoldedBar => {
                let strip = self.build_guard_strip(&session, &pane, &v);
                strip_slot.pack_start(&strip, false, false, 0);
                strip.show_all();
                strip_slot.set_visible(true);
            }
            crate::feed::GuardMode::ExpandedVeil => {
                let veil = self.build_guard_veil(&session, &pane, &v);
                veil.set_halign(gtk::Align::Fill);
                veil.set_valign(gtk::Align::Fill);
                overlay.add_overlay(&veil);
                veil.show_all();
                if let Some(view) = &*self.chat.view.borrow() {
                    *view.guard_veil.borrow_mut() = Some(veil.upcast());
                }
            }
        }
    }
    fn chat_tick(self: &Rc<Self>, force: bool) {
        if !self.chat.on.get() || !self.window.is_active() && !force {
            return;
        }
        let session = self.chat_target();
        if session.is_empty() {
            return;
        }
        let pane = self.chat.pane.borrow().clone();
        let identity = format!("{session}|{pane}");
        if *self.chat.session.borrow() != identity {
            self.chat.session.replace(identity.clone());
            self.chat.token.replace(String::new());
            self.chat.answered.replace(String::new());
            self.chat.messages.borrow_mut().clear();
            self.chat.expanded.set(false);
            self.chat.ask.replace(Value::Null);
            self.chat.hub_approval.replace(String::new());
            if let Some(view) = &*self.chat.view.borrow() {
                view.title.set_text(&self.chat_title(&session));
            }
            self.chat_js("update", &json!({"reset": true, "messages": [], "note": "Cargando conversación…", "ask": null, "hubApproval": null}));
        }
        self.chat_chips();
        if self.chat.busy.replace(true) {
            return;
        }
        let since = self.chat.token.borrow().clone();
        let dash = self.dash.clone();
        let body = json!({"session": session, "pane": pane, "since": since});
        let weak = Rc::downgrade(self);
        self.jobs.spawn(
            move || dash.post("/chat/transcript", &body, Duration::from_secs(5)),
            move |result| {
                let Some(app) = weak.upgrade() else { return };
                app.chat.busy.set(false);
                let Ok((_, v)) = result else { return };
                if *app.chat.session.borrow() != identity {
                    return;
                }
                app.chat.age.set(v["age"].as_u64().unwrap_or(u64::MAX));
                if let Some(pane) = v["pane"].as_str().filter(|p| p.starts_with('%')) {
                    app.chat.answered.replace(pane.to_owned());
                    app.chat_chips();
                }
                let ask = v.get("ask").cloned().unwrap_or(Value::Null);
                if *app.chat.ask.borrow() != ask {
                    app.chat.ask.replace(ask.clone());
                    app.chat_js("ask", &ask);
                }
                let hub = v.get("hubApproval").cloned().unwrap_or(Value::Null);
                let hub_id = hub["id"].as_str().unwrap_or("").to_owned();
                if *app.chat.hub_approval.borrow() != hub_id {
                    app.chat.hub_approval.replace(hub_id);
                    app.chat_js("hubApproval", &hub);
                }
                if v["unchanged"] == true {
                    app.chat_js("busy", &json!(app.chat_busy()));
                    return;
                }
                app.chat.token.replace(v["token"].as_str().unwrap_or("").into());
                if v["agent"].is_null() {
                    app.chat.messages.borrow_mut().clear();
                    let note = if app.chat.chips.borrow().contains("Terminal") {
                        "Este pane es una terminal sin Claude ni Codex. Elige otro pane arriba o vuelve a la terminal."
                    } else {
                        "Esta sesión no tiene un agente con conversación (Claude Code, Codex, OpenCode, Oh My Pi o Antigravity). Usa la terminal."
                    };
                    app.chat_js("update", &json!({"reset": true, "messages": [], "note": note}));
                    return;
                }
                let empty = Vec::new();
                *app.chat.messages.borrow_mut() = v["messages"]
                    .as_array()
                    .unwrap_or(&empty)
                    .iter()
                    .map(|m| {
                        let text = |k: &str| m[k].as_str().unwrap_or("").to_owned();
                        (m["r"].as_str().unwrap_or("t").to_owned(), text("t"), text("h"))
                    })
                    .collect();
                app.chat_draw(since.is_empty(), false);
            },
        );
    }
    /// «Working» while the transcript moved in the last 90 s and does not end in an answer.
    fn chat_busy(&self) -> bool {
        self.chat.age.get() < 90 && self.chat.messages.borrow().last().is_some_and(|(r, _, _)| r != "a")
    }
    /// Sends the visible slice (the last answer, or everything when expanded); the page
    /// redraws only from the first message that changed and waits while one is edited.
    fn chat_draw(self: &Rc<Self>, first: bool, keep_scroll: bool) {
        let state = {
            let messages = self.chat.messages.borrow();
            let folded = cut(&messages);
            let from = if self.chat.expanded.get() { 0 } else { folded };
            let slice: Vec<Value> = messages[from..].iter().map(|(r, t, h)| json!({"r": r, "t": t, "h": h})).collect();
            let note = slice.is_empty().then_some("Sin conversación todavía. Escribe abajo o vuelve a la terminal.");
            json!({
                "messages": slice,
                "folded": folded,
                "expanded": self.chat.expanded.get(),
                "busy": self.chat_busy(),
                "first": first,
                "keepScroll": keep_scroll,
                "note": note,
            })
        };
        self.chat_js("update", &state);
    }
    fn chat_post(self: &Rc<Self>, path: &'static str, mut body: Value) {
        let session = self.chat_target();
        if session.is_empty() || !self.writable() {
            return;
        }
        body["session"] = session.into();
        let pane = {
            let answered = self.chat.answered.borrow().clone();
            if answered.is_empty() { self.chat.pane.borrow().clone() } else { answered }
        };
        body["pane"] = pane.into();
        let stay = body.as_object_mut().and_then(|b| b.remove("stay")).is_some();
        let dash = self.dash.clone();
        let weak = Rc::downgrade(self);
        self.jobs.spawn(
            move || dash.post(path, &body, Duration::from_secs(5)),
            move |result| {
                let Some(app) = weak.upgrade() else { return };
                let done = matches!(&result, Ok((status, _)) if *status < 300);
                if let Err(error) = result {
                    app.status.set_text(&format!("Chat: {error:?}"));
                }
                if path == "/send" {
                    app.chat_js("sent", &Value::Null);
                }
                // Sent or answered while catching up: on to the next split once the
                // bubble had a moment on screen.
                if done && !stay && matches!(path, "/send" | "/chat/answer") && app.chat.deck.borrow().on() {
                    app.catch_later();
                }
                app.chat_tick(true);
            },
        );
    }
}

impl App {
    /// The deck key: starts the queue from the feed, or leaves it.
    fn catch_toggle(self: &Rc<Self>) {
        self.catch_cancel();
        if self.chat.deck.borrow().on() {
            self.catch_stop();
            self.status.set_text("Saliste de Ponerse al día");
            return;
        }
        let cards = catch_up::deck(self.feed.feed.borrow().as_ref());
        if !self.chat.deck.borrow_mut().start(cards) {
            self.status.set_text("Nada pendiente: ningún split te espera");
            return;
        }
        let n = self.chat.deck.borrow().len();
        self.catch_go();
        self.status.set_text(&format!("{n} splits · «Siguiente» o enviar pasa al siguiente split"));
    }
    /// Opens the current card: its tab, its split in the chat.
    fn catch_go(self: &Rc<Self>) {
        let Some(card) = self.chat.deck.borrow().current().cloned() else { return };
        if self.terms.borrow().contains_key(&card.session) {
            self.select(&card.session);
        } else {
            let label = self
                .feed
                .feed
                .borrow()
                .as_ref()
                .and_then(|f| f.sessions.get(&card.session))
                .map(|e| e.label.clone())
                .filter(|l| !l.is_empty())
                .unwrap_or_else(|| card.session.clone());
            self.open_tab(&card.session, "claude", &label, true);
        }
        self.chat.pane.replace(card.pane.clone());
        self.catch_paint();
        self.chat_show(true);
    }
    fn catch_step(self: &Rc<Self>, delta: i32) {
        self.catch_cancel();
        let next = self.chat.deck.borrow_mut().step(delta).is_some();
        if next {
            self.catch_go();
        } else {
            self.catch_paint();
            self.status.set_text("Listo: ya te pusiste al día");
        }
    }
    fn catch_later(self: &Rc<Self>) {
        self.catch_cancel();
        let weak = Rc::downgrade(self);
        let id = glib::timeout_add_local_once(Duration::from_millis(700), move || {
            if let Some(app) = weak.upgrade() {
                app.chat.advance.replace(None);
                app.catch_step(1);
            }
        });
        self.chat.advance.replace(Some(id));
    }
    fn catch_cancel(&self) {
        if let Some(id) = self.chat.advance.borrow_mut().take() {
            id.remove();
        }
    }
    fn catch_stop(&self) {
        self.catch_cancel();
        self.chat.deck.borrow_mut().stop();
        self.catch_paint();
    }
    /// The key lit and, over the message box, the bar with ‹ «Al día 3 de 9» and
    /// «Siguiente» while the queue runs.
    fn catch_paint(&self) {
        let bar = {
            let Some(view) = &*self.chat.view.borrow() else { return };
            let deck = self.chat.deck.borrow();
            let on = deck.on();
            let ctx = view.catch_key.style_context();
            if on { ctx.add_class("cv-on") } else { ctx.remove_class("cv-on") }
            view.catch_key.set_tooltip_text(Some(if on { "Salir de Ponerse al día" } else { "Ponerse al día" }));
            deck.current().map(|card| {
                let feed = self.feed.feed.borrow();
                let entry = feed.as_ref().and_then(|f| f.sessions.get(&card.session));
                let label = entry.map(|e| e.label.clone()).filter(|l| !l.is_empty()).unwrap_or_else(|| card.session.clone());
                let split = entry.and_then(|e| {
                    let n = catch_up::split_number(&e.pane_list, &card.pane)?;
                    let agent = e.pane_list.iter().find(|p| p.pane == card.pane).map(|p| p.agent.as_str()).unwrap_or("");
                    Some(pane_label(n, agent))
                });
                catch_up::bar(&deck, &label, split.as_deref())
            })
        };
        self.chat_js("queue", &bar.unwrap_or(Value::Null));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn collapsed_view_starts_at_the_last_answer() {
        let m = |r: &str| (r.to_owned(), String::new(), String::new());
        assert_eq!(cut(&[m("u"), m("a"), m("u"), m("t"), m("a"), m("t")]), 4);
        assert_eq!(cut(&[m("t"), m("u"), m("t")]), 1);
        assert_eq!(cut(&[]), 0);
    }

    #[test]
    fn chips_name_what_runs_in_each_pane() {
        assert_eq!(pane_label(1, "claude"), "1 · Claude");
        assert_eq!(pane_label(2, "zsh"), "2 · Terminal");
        assert_eq!(pane_label(3, "htop"), "3 · htop");
    }

    #[test]
    fn a_chip_names_its_split_with_one_word() {
        assert_eq!(pane_word("Respuesta a Juna en Teams", "claude"), "Juna");
        assert_eq!(pane_word("Matriz de notificaciones para feature testing", "claude"), "Matriz");
        assert_eq!(pane_word("", "codex"), "Codex");
    }
    #[test]
    fn chip_detail_names_the_account() {
        assert_eq!(chip_detail(2, "claude", "relotto-jesus"), "2 · Claude · relotto-jesus");
        assert_eq!(chip_detail(1, "zsh", ""), "1 · Terminal");
    }
    #[test]
    fn pasted_images_are_saved_and_other_data_is_refused() {
        // 1×1 transparent PNG.
        let png = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII=";
        let path = save_image(png).expect("saved");
        assert!(path.extension().is_some_and(|e| e == "png"));
        assert!(std::fs::read(&path).unwrap().starts_with(&[0x89, b'P', b'N', b'G']));
        std::fs::remove_file(path).unwrap();
        assert!(save_image("data:text/plain;base64,aG9sYQ==").is_none());
        assert!(save_image("hola").is_none());
    }

    #[test]
    fn clipboard_payload_honors_markdown_and_rendered_modes() {
        let md = clipboard_payload(&json!({
            "type": "copy",
            "mode": "markdown",
            "plain": "> Cita en **Markdown**",
            "html": "<blockquote><p>Cita</p></blockquote>"
        }))
        .unwrap();
        assert_eq!(md.0, "> Cita en **Markdown**");
        assert!(md.1.is_none(), "markdown mode must strip HTML");

        let rendered = clipboard_payload(&json!({
            "type": "copy",
            "mode": "rendered",
            "plain": "Cita limpia",
            "html": "<blockquote><p>Cita limpia</p></blockquote>"
        }))
        .unwrap();
        assert_eq!(rendered.0, "Cita limpia");
        assert_eq!(
            rendered.1.as_deref(),
            Some("<blockquote><p>Cita limpia</p></blockquote>")
        );

        assert!(clipboard_payload(&json!({"type": "copy", "mode": "markdown", "plain": ""})).is_none());
    }

    #[test]
    fn md_style_defaults_to_lectura_and_accepts_all_five_presets() {
        assert_eq!(valid_md_style(""), "lectura");
        assert_eq!(valid_md_style("unknown"), "lectura");
        for style in ["lectura", "documento", "terminal", "tarjetas", "denso"] {
            assert_eq!(valid_md_style(style), style);
        }
    }
}
