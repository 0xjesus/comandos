//! Wiring between `App` and the pure native GTK3 left sidebar (`ui::sidebar`).
//! Also owns lazy `WebContext` creation so `cc-app` boots with 0 WebKit processes.

use super::*;
use crate::ui::sidebar::SidebarAction;

impl App {
    /// Returns the single shared `WebContext`, creating it lazily on first demand
    /// (Settings, News, Extensions, New Session, or Chat) so normal terminal sessions
    /// boot and run with 0 WebKit processes.
    pub(in crate::ui) fn ensure_web_context(&self) -> webkit2gtk::WebContext {
        self.web_context
            .borrow_mut()
            .get_or_insert_with(|| ui::webview::build_web_context(&self.cfg))
            .clone()
    }

    pub(super) fn install_sidebar(self: &Rc<Self>) {
        let weak = Rc::downgrade(self);
        self.sidebar.connect_action(Rc::new(move |action| {
            let Some(app) = weak
                .upgrade()
                .filter(|a| !a.closed.load(Ordering::Acquire))
            else {
                return;
            };
            match action {
                SidebarAction::OpenSession { session, pane } => {
                    let label = app
                        .feed
                        .feed
                        .borrow()
                        .as_ref()
                        .and_then(|f| f.sessions.get(&session))
                        .map(|e| e.label.clone())
                        .unwrap_or_else(|| session.clone());
                    app.open_existing(&session, &label, true);
                    if pane.starts_with('%') {
                        let _ = app.handlers.invoke("select_pane", &json!({"pane": pane}));
                    }
                    app.sidebar_refresh_feed();
                }
                SidebarAction::HoverSession(session) => {
                    app.feed_highlight(session.as_deref().unwrap_or(""));
                }
                SidebarAction::OpenSettings => {
                    if let Err(error) = app.open_settings_window() {
                        app.status.set_text(&error.to_string());
                    }
                }
                SidebarAction::OpenRemote => {
                    if let Err(error) = app.open_remote_window() {
                        app.status.set_text(&error.to_string());
                    }
                }
                SidebarAction::OpenServersModal => {
                    if let Err(error) = app.open_servers_window() {
                        app.status.set_text(&error.to_string());
                    }
                }
                SidebarAction::ToggleReader => {
                    if let Err(error) = app
                        .handlers
                        .invoke("T18.reader", &json!({"action": "toggle"}))
                    {
                        app.status.set_text(&error.to_string());
                    }
                }
                SidebarAction::NewSession => {
                    if let Err(error) = app.open_new_session_window() {
                        app.status.set_text(&error.to_string());
                    }
                }
                SidebarAction::RefreshUsage => {
                    app.sidebar_refresh_usage();
                }
                SidebarAction::RefreshServers => {
                    app.sidebar_refresh_servers();
                }
                SidebarAction::SwitchAccount { harness, alias } => {
                    app.sidebar_switch_account(harness, alias);
                }
                SidebarAction::OpenSsh(host) => {
                    app.sidebar_open_ssh(host);
                }
            }
        }));
    }

    pub(super) fn sidebar_refresh_feed(&self) {
        let feed_guard = self.feed.feed.borrow();
        let open_session = self.feed_open();
        let mut session_icons: BTreeMap<String, gdk_pixbuf::Pixbuf> = BTreeMap::new();
        if let Some(feed) = feed_guard.as_ref() {
            let looks = self.t17.looks.borrow();
            let icons_map = looks.get("icons").and_then(Value::as_object);
            for session in feed.sessions.keys() {
                if let Some(look) = icons_map.and_then(|m| m.get(session)) {
                    let s = |k: &str| look.get(k).and_then(Value::as_str).unwrap_or("");
                    let key = s("k");
                    let letters_key = format!("letters|{}|{}", s("letters"), s("mono"));
                    let cached = {
                        let icons = self.t17.icons.borrow();
                        icons.get(key).or_else(|| icons.get(&letters_key)).cloned()
                    };
                    let pb = cached.or_else(|| {
                        let p = ui::icons::letters_pixbuf(s("letters"), s("mono"), 18)?;
                        self.t17
                            .icons
                            .borrow_mut()
                            .insert(letters_key.clone(), p.clone());
                        Some(p)
                    });
                    if let Some(pb) = pb {
                        session_icons.insert(session.clone(), pb);
                    }
                }
            }
        }
        self.sidebar
            .update_feed(feed_guard.as_ref(), open_session.as_deref(), session_icons);
    }

    fn sidebar_refresh_usage(self: &Rc<Self>) {
        if self.closed.load(Ordering::Acquire) || self.sidebar_usage_busy.replace(true) {
            return;
        }
        let dash = self.dash.clone();
        let weak = Rc::downgrade(self);
        self.jobs.spawn(
            move || {
                let usage = dash.get("/usage/state", Duration::from_secs(5)).ok();
                let mut accounts = Vec::new();
                for harness in ["claude", "agy", "codex"] {
                    let path = format!("/accounts?harness={harness}");
                    if let Ok(val) = dash.get(&path, Duration::from_secs(4))
                        && val
                            .get("accounts")
                            .and_then(Value::as_array)
                            .is_some_and(|a| !a.is_empty())
                    {
                        accounts.push(val);
                    }
                }
                (usage, accounts)
            },
            move |(usage, accounts)| {
                let Some(app) = weak
                    .upgrade()
                    .filter(|a| !a.closed.load(Ordering::Acquire))
                else {
                    return;
                };
                app.sidebar_usage_busy.set(false);
                app.sidebar.update_usage(usage.as_ref(), &accounts);
            },
        );
    }

    fn sidebar_refresh_servers(self: &Rc<Self>) {
        if self.closed.load(Ordering::Acquire) || self.sidebar_servers_busy.replace(true) {
            return;
        }
        let dash = self.dash.clone();
        let weak = Rc::downgrade(self);
        self.jobs.spawn(
            move || {
                dash.get("/ssh", Duration::from_secs(4))
                    .ok()
                    .and_then(|v| v.as_array().cloned())
                    .unwrap_or_default()
            },
            move |hosts| {
                let Some(app) = weak
                    .upgrade()
                    .filter(|a| !a.closed.load(Ordering::Acquire))
                else {
                    return;
                };
                app.sidebar_servers_busy.set(false);
                app.sidebar.update_servers(&hosts);
            },
        );
    }

    fn sidebar_open_ssh(self: &Rc<Self>, host: String) {
        if !self.writable() || host.is_empty() {
            return;
        }
        let dash = self.dash.clone();
        let weak = Rc::downgrade(self);
        let label = format!("ssh:{host}");
        self.jobs.spawn(
            move || dash.post("/ssh-connect", &json!({"host": host}), Duration::from_secs(8)),
            move |result| {
                let Some(app) = weak
                    .upgrade()
                    .filter(|a| !a.closed.load(Ordering::Acquire))
                else {
                    return;
                };
                match result {
                    Ok((200, val)) => {
                        if let Some(session) = val.get("session").and_then(Value::as_str) {
                            app.open_existing(session, &label, true);
                        }
                    }
                    Ok((code, val)) => {
                        let msg = val
                            .get("error")
                            .and_then(Value::as_str)
                            .unwrap_or("SSH connect failed");
                        app.status.set_text(&format!("SSH ({code}): {msg}"));
                    }
                    Err(e) => app.status.set_text(&format!("SSH: {e:?}")),
                }
            },
        );
    }

    fn sidebar_switch_account(self: &Rc<Self>, harness: String, alias: String) {
        if !self.writable() {
            return;
        }
        let Some(key) = self.current_session() else {
            self.status.set_text(if self.english.get() {
                "Open a session to switch account"
            } else {
                "Abre una sesión para cambiar cuenta"
            });
            return;
        };
        let session = key.split(':').next().unwrap_or(&key).to_owned();
        let pane = self
            .t17
            .boxes
            .borrow()
            .get(&key)
            .and_then(|o| {
                o.panes
                    .borrow()
                    .iter()
                    .find(|p| p.active)
                    .map(|p| p.geometry.id.clone())
            })
            .unwrap_or_default();
        let dash = self.dash.clone();
        let weak = Rc::downgrade(self);
        let alias_c = alias.clone();
        self.jobs.spawn(
            move || {
                dash.post(
                    "/account/switch",
                    &json!({
                        "session": session,
                        "pane": pane,
                        "harness": harness,
                        "alias": alias,
                        "interrupt": true,
                    }),
                    Duration::from_secs(20),
                )
            },
            move |result| {
                let Some(app) = weak
                    .upgrade()
                    .filter(|a| !a.closed.load(Ordering::Acquire))
                else {
                    return;
                };
                match result {
                    Ok((200, _)) => {
                        app.status.set_text(&format!("Cuenta -> {alias_c}"));
                        app.sidebar_refresh_usage();
                    }
                    Ok((code, val)) => {
                        let msg = val
                            .get("error")
                            .and_then(Value::as_str)
                            .unwrap_or("Error");
                        app.status.set_text(&format!("Cuenta ({code}): {msg}"));
                    }
                    Err(e) => app.status.set_text(&format!("Cuenta: {e:?}")),
                }
            },
        );
    }
}
