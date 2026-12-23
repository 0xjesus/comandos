//! Pure native GTK3 left sidebar (`app.t18.left`), replacing the embedded WebKit
//! dashboard WebView. Renders:
//! - Slim top utility bar (Remoto, Resúmenes, + Nueva, clock, Ajustes)
//! - 3 tabs: `Sesiones` (live feed from `poll.rs`), `Consumos` (`/usage/state` + `/accounts`),
//!   and `Servidores` (`/ssh`)
//!
//! Zero WebKit, zero JS, zero background timers while idle; inherits all ComandOS themes
//! via `app-original.css` (`@BG@`, `@PANEL@`, `@BRAND@`, `@WAITING@`, `@WORKING@`, `@DONE@`).

use crate::feed::{ContextAlert, Feed, FeedEntry, FeedState};
use gtk::prelude::*;
use serde_json::Value;
use std::{
    cell::{Cell, RefCell},
    collections::BTreeMap,
    rc::Rc,
};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Filter {
    All,
    Unread,
    Ask,
    Work,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Tab {
    Sessions,
    Usage,
    Servers,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SidebarAction {
    OpenSession { session: String, pane: String },
    HoverSession(Option<String>),
    OpenSettings,
    OpenRemote,
    OpenServersModal,
    ToggleReader,
    NewSession,
    RefreshUsage,
    RefreshServers,
    SwitchAccount { harness: String, alias: String },
    OpenSsh(String),
}

type ActionCallback = Rc<dyn Fn(SidebarAction)>;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct FeedCounts {
    pub all: usize,
    pub unread: usize,
    pub ask: usize,
    pub work: usize,
}

pub fn feed_counts(entries: &[&FeedEntry]) -> FeedCounts {
    let mut c = FeedCounts {
        all: entries.len(),
        ..Default::default()
    };
    for e in entries {
        if e.state.waits() {
            c.ask += 1;
        }
        if e.unread {
            c.unread += 1;
        }
        if e.state == FeedState::Work {
            c.work += 1;
        }
    }
    c
}

pub fn matches_filter(entry: &FeedEntry, filter: Filter, query: &str) -> bool {
    let pass = match filter {
        Filter::All => true,
        Filter::Unread => entry.unread || entry.state.waits(),
        Filter::Ask => entry.state.waits(),
        Filter::Work => entry.state == FeedState::Work,
    };
    if !pass {
        return false;
    }
    let q = query.trim().to_ascii_lowercase();
    if q.is_empty() {
        return true;
    }
    entry.label.to_ascii_lowercase().contains(&q)
        || entry.session.to_ascii_lowercase().contains(&q)
        || entry.agent.to_ascii_lowercase().contains(&q)
        || entry.model.to_ascii_lowercase().contains(&q)
        || entry.reply.to_ascii_lowercase().contains(&q)
        || entry.prompt.to_ascii_lowercase().contains(&q)
}

pub fn sort_entries<'a>(entries: &mut Vec<&'a FeedEntry>) {
    entries.sort_by(|a, b| {
        let rank = |e: &FeedEntry| -> u8 {
            if e.state.waits() {
                0
            } else if e.state == FeedState::Work {
                1
            } else if e.unread {
                2
            } else {
                3
            }
        };
        rank(a)
            .cmp(&rank(b))
            .then_with(|| b.ts.total_cmp(&a.ts))
            .then_with(|| a.session.cmp(&b.session))
    });
}

pub fn format_ago(ts: f64, now: f64, english: bool) -> String {
    if ts <= 0.0 || now <= 0.0 {
        return String::new();
    }
    let diff = (now - ts).max(0.0) as u64;
    if diff < 60 {
        if english { "now".into() } else { "ahora".into() }
    } else if diff < 3600 {
        format!("{}m", diff / 60)
    } else if diff < 86_400 {
        format!("{}h", diff / 3600)
    } else {
        format!("{}d", diff / 86_400)
    }
}

pub fn format_reset(resets_at: f64, now: f64, english: bool) -> String {
    if resets_at <= 0.0 || now <= 0.0 || resets_at <= now {
        return String::new();
    }
    let diff = (resets_at - now) as u64;
    let days = diff / 86_400;
    let hours = (diff % 86_400) / 3600;
    let mins = (diff % 3600) / 60;
    let prefix = if english { "resets" } else { "resetea" };
    if days > 0 {
        format!("{prefix} {days}d {hours}h")
    } else if hours > 0 {
        format!("{prefix} {hours}h {mins}m")
    } else {
        format!("{prefix} {mins}m")
    }
}

pub fn snippet_for(entry: &FeedEntry) -> String {
    let raw = if let Some(ask) = &entry.ask
        && !ask.question.trim().is_empty()
    {
        ask.question.as_str()
    } else if !entry.reply.trim().is_empty() {
        entry.reply.as_str()
    } else {
        entry.prompt.as_str()
    };
    let clean: String = raw
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ");
    let mut chars = clean.chars();
    let head: String = chars.by_ref().take(120).collect();
    if chars.next().is_some() {
        format!("{head}…")
    } else {
        head
    }
}

fn format_tokens_short(n: u64) -> String {
    if n >= 1_000_000 {
        format!("{:.1}M", n as f64 / 1_000_000.0)
    } else if n >= 1_000 {
        format!("{}k", n / 1_000)
    } else {
        n.to_string()
    }
}

pub struct Sidebar {
    pub root: gtk::Box,
    stack: gtk::Stack,
    active_tab: Cell<Tab>,
    english: Cell<bool>,
    clock_label: gtk::Label,
    last_clock: RefCell<String>,
    tab_sessions: gtk::Button,
    tab_usage: gtk::Button,
    tab_servers: gtk::Button,
    btn_remote: gtk::Button,
    btn_news: gtk::Button,
    btn_new: gtk::Button,
    btn_settings: gtk::Button,
    // Sessions page
    filter: Cell<Filter>,
    query: RefCell<String>,
    chip_all: gtk::Button,
    chip_unread: gtk::Button,
    chip_ask: gtk::Button,
    chip_work: gtk::Button,
    search: gtk::SearchEntry,
    feed_list: gtk::Box,
    rows: RefCell<BTreeMap<String, gtk::Box>>,
    highlighted: RefCell<String>,
    last_feed: RefCell<Option<Feed>>,
    last_open: RefCell<Option<String>>,
    last_icons: RefCell<BTreeMap<String, gdk_pixbuf::Pixbuf>>,
    last_sig: RefCell<String>,
    // Usage page
    usage_list: gtk::Box,
    usage_status: gtk::Label,
    usage_title: gtk::Label,
    // Servers page
    servers_list: gtk::Box,
    servers_status: gtk::Label,
    servers_title: gtk::Label,
    servers_manage: gtk::Button,
    // Callback
    on_action: RefCell<Option<ActionCallback>>,
}

impl Sidebar {
    pub fn new(english: bool) -> Rc<Self> {
        let root = gtk::Box::new(gtk::Orientation::Vertical, 0);
        root.style_context().add_class("sb-root");
        root.set_hexpand(true);
        root.set_vexpand(true);

        // 1. Slim utility bar
        let top = gtk::Box::new(gtk::Orientation::Horizontal, 4);
        top.style_context().add_class("sb-top");

        let btn_new = gtk::Button::with_label(if english { "+ New" } else { "+ Nueva" });
        btn_new.style_context().add_class("sb-top-btn");
        btn_new.style_context().add_class("sb-top-pri");
        btn_new.set_relief(gtk::ReliefStyle::None);
        btn_new.set_focus_on_click(false);

        let btn_remote = gtk::Button::with_label(if english { "Remote" } else { "Remoto" });
        btn_remote.style_context().add_class("sb-top-btn");
        btn_remote.set_relief(gtk::ReliefStyle::None);
        btn_remote.set_focus_on_click(false);

        let btn_news = gtk::Button::with_label(if english { "News" } else { "Resúmenes" });
        btn_news.style_context().add_class("sb-top-btn");
        btn_news.set_relief(gtk::ReliefStyle::None);
        btn_news.set_focus_on_click(false);

        let clock_label = gtk::Label::new(Some(""));
        clock_label.style_context().add_class("sb-clock");

        let btn_settings = gtk::Button::with_label("⚙");
        btn_settings.style_context().add_class("sb-top-btn");
        btn_settings.set_relief(gtk::ReliefStyle::None);
        btn_settings.set_focus_on_click(false);
        btn_settings.set_tooltip_text(Some(if english { "Settings" } else { "Ajustes" }));

        top.pack_start(&btn_new, false, false, 0);
        top.pack_start(&btn_remote, false, false, 0);
        top.pack_start(&btn_news, false, false, 0);
        top.pack_end(&btn_settings, false, false, 0);
        top.pack_end(&clock_label, false, false, 4);
        root.pack_start(&top, false, false, 0);

        // 2. Mode tabs (Sesiones | Consumos | Servidores)
        let tabs = gtk::Box::new(gtk::Orientation::Horizontal, 4);
        tabs.style_context().add_class("sb-tabs");

        let tab_sessions = gtk::Button::with_label(if english { "Sessions" } else { "Sesiones" });
        let tab_usage = gtk::Button::with_label(if english { "Usage" } else { "Consumos" });
        let tab_servers = gtk::Button::with_label(if english { "Servers" } else { "Servidores" });
        for b in [&tab_sessions, &tab_usage, &tab_servers] {
            b.style_context().add_class("sb-tab");
            b.set_relief(gtk::ReliefStyle::None);
            b.set_focus_on_click(false);
            tabs.pack_start(b, true, true, 0);
        }
        tab_sessions.style_context().add_class("sb-tab-on");
        root.pack_start(&tabs, false, false, 0);

        // 3. Stack
        let stack = gtk::Stack::new();
        stack.set_transition_type(gtk::StackTransitionType::None);
        stack.set_hexpand(true);
        stack.set_vexpand(true);

        // --- Page 1: Sessions ---
        let sessions_page = gtk::Box::new(gtk::Orientation::Vertical, 6);
        sessions_page.style_context().add_class("sb-page");

        let chips_box = gtk::Box::new(gtk::Orientation::Horizontal, 4);
        chips_box.style_context().add_class("sb-chips");
        let chip_all = gtk::Button::with_label(if english { "All" } else { "Todas" });
        let chip_unread = gtk::Button::with_label(if english { "Unread" } else { "Sin leer" });
        let chip_ask = gtk::Button::with_label(if english { "Waiting" } else { "Permisos" });
        let chip_work = gtk::Button::with_label(if english { "Working" } else { "Activas" });
        for c in [&chip_all, &chip_unread, &chip_ask, &chip_work] {
            c.style_context().add_class("sb-chip");
            c.set_relief(gtk::ReliefStyle::None);
            c.set_focus_on_click(false);
            chips_box.pack_start(c, false, false, 0);
        }
        chip_all.style_context().add_class("sb-chip-on");
        sessions_page.pack_start(&chips_box, false, false, 0);

        let search = gtk::SearchEntry::new();
        search.style_context().add_class("sb-search");
        search.set_placeholder_text(Some(if english {
            "Filter sessions…"
        } else {
            "Filtrar sesiones…"
        }));
        sessions_page.pack_start(&search, false, false, 0);

        let feed_scroll = gtk::ScrolledWindow::new(gtk::Adjustment::NONE, gtk::Adjustment::NONE);
        feed_scroll.set_policy(gtk::PolicyType::Never, gtk::PolicyType::Automatic);
        feed_scroll.set_hexpand(true);
        feed_scroll.set_vexpand(true);
        feed_scroll.style_context().add_class("sb-scroll");
        let feed_list = gtk::Box::new(gtk::Orientation::Vertical, 4);
        feed_list.style_context().add_class("sb-list");
        feed_scroll.add(&feed_list);
        sessions_page.pack_start(&feed_scroll, true, true, 0);
        stack.add_named(&sessions_page, "sessions");

        // --- Page 2: Usage ---
        let usage_page = gtk::Box::new(gtk::Orientation::Vertical, 6);
        usage_page.style_context().add_class("sb-page");
        let usage_head = gtk::Box::new(gtk::Orientation::Horizontal, 6);
        usage_head.style_context().add_class("sb-sec-head");
        let usage_title = gtk::Label::new(Some(if english {
            "Account usage & quotas"
        } else {
            "Consumos y cuotas"
        }));
        usage_title.set_xalign(0.0);
        usage_title.style_context().add_class("sb-sec-title");
        let usage_status = gtk::Label::new(Some(""));
        usage_status.style_context().add_class("sb-sec-meta");
        let usage_refresh = gtk::Button::with_label("↻");
        usage_refresh.style_context().add_class("sb-mini-btn");
        usage_refresh.set_relief(gtk::ReliefStyle::None);
        usage_refresh.set_focus_on_click(false);
        usage_head.pack_start(&usage_title, true, true, 0);
        usage_head.pack_end(&usage_refresh, false, false, 0);
        usage_head.pack_end(&usage_status, false, false, 4);
        usage_page.pack_start(&usage_head, false, false, 0);

        let usage_scroll = gtk::ScrolledWindow::new(gtk::Adjustment::NONE, gtk::Adjustment::NONE);
        usage_scroll.set_policy(gtk::PolicyType::Never, gtk::PolicyType::Automatic);
        usage_scroll.set_hexpand(true);
        usage_scroll.set_vexpand(true);
        usage_scroll.style_context().add_class("sb-scroll");
        let usage_list = gtk::Box::new(gtk::Orientation::Vertical, 8);
        usage_list.style_context().add_class("sb-list");
        usage_scroll.add(&usage_list);
        usage_page.pack_start(&usage_scroll, true, true, 0);
        stack.add_named(&usage_page, "usage");

        // --- Page 3: Servers ---
        let servers_page = gtk::Box::new(gtk::Orientation::Vertical, 6);
        servers_page.style_context().add_class("sb-page");
        let servers_head = gtk::Box::new(gtk::Orientation::Horizontal, 6);
        servers_head.style_context().add_class("sb-sec-head");
        let servers_title = gtk::Label::new(Some(if english {
            "SSH Servers"
        } else {
            "Servidores SSH"
        }));
        servers_title.set_xalign(0.0);
        servers_title.style_context().add_class("sb-sec-title");
        let servers_status = gtk::Label::new(Some(""));
        servers_status.style_context().add_class("sb-sec-meta");
        let servers_refresh = gtk::Button::with_label("↻");
        servers_refresh.style_context().add_class("sb-mini-btn");
        servers_refresh.set_relief(gtk::ReliefStyle::None);
        servers_refresh.set_focus_on_click(false);
        let servers_manage = gtk::Button::with_label(if english { "Manage" } else { "Gestionar" });
        servers_manage.style_context().add_class("sb-mini-btn");
        servers_manage.set_relief(gtk::ReliefStyle::None);
        servers_manage.set_focus_on_click(false);
        servers_head.pack_start(&servers_title, true, true, 0);
        servers_head.pack_end(&servers_manage, false, false, 0);
        servers_head.pack_end(&servers_refresh, false, false, 0);
        servers_head.pack_end(&servers_status, false, false, 4);
        servers_page.pack_start(&servers_head, false, false, 0);

        let servers_scroll = gtk::ScrolledWindow::new(gtk::Adjustment::NONE, gtk::Adjustment::NONE);
        servers_scroll.set_policy(gtk::PolicyType::Never, gtk::PolicyType::Automatic);
        servers_scroll.set_hexpand(true);
        servers_scroll.set_vexpand(true);
        servers_scroll.style_context().add_class("sb-scroll");
        let servers_list = gtk::Box::new(gtk::Orientation::Vertical, 4);
        servers_list.style_context().add_class("sb-list");
        servers_scroll.add(&servers_list);
        servers_page.pack_start(&servers_scroll, true, true, 0);
        stack.add_named(&servers_page, "servers");

        stack.set_visible_child_name("sessions");
        root.pack_start(&stack, true, true, 0);
        root.show_all();

        let sb = Rc::new(Self {
            root,
            stack,
            active_tab: Cell::new(Tab::Sessions),
            english: Cell::new(english),
            clock_label,
            last_clock: RefCell::new(String::new()),
            tab_sessions,
            tab_usage,
            tab_servers,
            btn_remote,
            btn_news,
            btn_new,
            btn_settings,
            filter: Cell::new(Filter::All),
            query: RefCell::new(String::new()),
            chip_all,
            chip_unread,
            chip_ask,
            chip_work,
            search,
            feed_list,
            rows: RefCell::new(BTreeMap::new()),
            highlighted: RefCell::new(String::new()),
            last_feed: RefCell::new(None),
            last_open: RefCell::new(None),
            last_icons: RefCell::new(BTreeMap::new()),
            last_sig: RefCell::new(String::new()),
            usage_list,
            usage_status,
            usage_title,
            servers_list,
            servers_status,
            servers_title,
            servers_manage,
            on_action: RefCell::new(None),
        });

        sb.wire_controls(&usage_refresh, &servers_refresh);
        sb.tick_clock();
        sb
    }

    fn wire_controls(
        self: &Rc<Self>,
        usage_refresh: &gtk::Button,
        servers_refresh: &gtk::Button,
    ) {
        let emit_on_click = |btn: &gtk::Button, sb: &Rc<Self>, action: SidebarAction| {
            let weak = Rc::downgrade(sb);
            btn.connect_clicked(move |_| {
                if let Some(sb) = weak.upgrade() {
                    sb.emit(action.clone());
                }
            });
        };
        emit_on_click(&self.btn_new, self, SidebarAction::NewSession);
        emit_on_click(&self.btn_remote, self, SidebarAction::OpenRemote);
        emit_on_click(&self.btn_news, self, SidebarAction::ToggleReader);
        emit_on_click(&self.btn_settings, self, SidebarAction::OpenSettings);
        emit_on_click(usage_refresh, self, SidebarAction::RefreshUsage);
        emit_on_click(servers_refresh, self, SidebarAction::RefreshServers);
        emit_on_click(&self.servers_manage, self, SidebarAction::OpenServersModal);

        for (btn, tab) in [
            (&self.tab_sessions, Tab::Sessions),
            (&self.tab_usage, Tab::Usage),
            (&self.tab_servers, Tab::Servers),
        ] {
            let weak = Rc::downgrade(self);
            btn.connect_clicked(move |_| {
                if let Some(sb) = weak.upgrade() {
                    sb.select_tab(tab);
                }
            });
        }

        for (chip, filter) in [
            (&self.chip_all, Filter::All),
            (&self.chip_unread, Filter::Unread),
            (&self.chip_ask, Filter::Ask),
            (&self.chip_work, Filter::Work),
        ] {
            let weak = Rc::downgrade(self);
            chip.connect_clicked(move |_| {
                if let Some(sb) = weak.upgrade() {
                    sb.set_filter(filter);
                }
            });
        }

        let weak = Rc::downgrade(self);
        self.search.connect_search_changed(move |entry| {
            if let Some(sb) = weak.upgrade() {
                *sb.query.borrow_mut() = entry.text().to_string();
                sb.last_sig.borrow_mut().clear();
                sb.rebuild_feed();
            }
        });
    }

    pub fn connect_action(&self, cb: ActionCallback) {
        *self.on_action.borrow_mut() = Some(cb);
    }

    fn emit(&self, action: SidebarAction) {
        if let Some(cb) = self.on_action.borrow().as_ref() {
            cb(action);
        }
    }

    pub fn active_tab(&self) -> Tab {
        self.active_tab.get()
    }

    pub fn select_tab(&self, tab: Tab) {
        self.active_tab.set(tab);
        for (btn, t) in [
            (&self.tab_sessions, Tab::Sessions),
            (&self.tab_usage, Tab::Usage),
            (&self.tab_servers, Tab::Servers),
        ] {
            let ctx = btn.style_context();
            if t == tab {
                ctx.add_class("sb-tab-on");
            } else {
                ctx.remove_class("sb-tab-on");
            }
        }
        let name = match tab {
            Tab::Sessions => "sessions",
            Tab::Usage => "usage",
            Tab::Servers => "servers",
        };
        self.stack.set_visible_child_name(name);
        match tab {
            Tab::Usage => self.emit(SidebarAction::RefreshUsage),
            Tab::Servers => self.emit(SidebarAction::RefreshServers),
            Tab::Sessions => {}
        }
    }

    fn set_filter(&self, filter: Filter) {
        if self.filter.get() == filter {
            return;
        }
        self.filter.set(filter);
        for (btn, f) in [
            (&self.chip_all, Filter::All),
            (&self.chip_unread, Filter::Unread),
            (&self.chip_ask, Filter::Ask),
            (&self.chip_work, Filter::Work),
        ] {
            let ctx = btn.style_context();
            if f == filter {
                ctx.add_class("sb-chip-on");
            } else {
                ctx.remove_class("sb-chip-on");
            }
        }
        self.last_sig.borrow_mut().clear();
        self.rebuild_feed();
    }

    pub fn tick_clock(&self) {
        let now = chrono::Local::now().format("%H:%M").to_string();
        let mut prev = self.last_clock.borrow_mut();
        if *prev != now {
            *prev = now.clone();
            self.clock_label.set_text(&now);
        }
    }

    pub fn set_language(&self, english: bool) {
        if self.english.replace(english) == english {
            return;
        }
        self.btn_new
            .set_label(if english { "+ New" } else { "+ Nueva" });
        self.btn_remote
            .set_label(if english { "Remote" } else { "Remoto" });
        self.btn_news
            .set_label(if english { "News" } else { "Resúmenes" });
        self.btn_settings
            .set_tooltip_text(Some(if english { "Settings" } else { "Ajustes" }));
        self.tab_usage
            .set_label(if english { "Usage" } else { "Consumos" });
        self.tab_servers
            .set_label(if english { "Servers" } else { "Servidores" });
        self.search.set_placeholder_text(Some(if english {
            "Filter sessions…"
        } else {
            "Filtrar sesiones…"
        }));
        self.usage_title.set_text(if english {
            "Account usage & quotas"
        } else {
            "Consumos y cuotas"
        });
        self.servers_title.set_text(if english {
            "SSH Servers"
        } else {
            "Servidores SSH"
        });
        self.servers_manage
            .set_label(if english { "Manage" } else { "Gestionar" });
        self.last_sig.borrow_mut().clear();
        self.rebuild_feed();
    }

    pub fn highlight_session(&self, session: &str) {
        let prev = self.highlighted.replace(session.to_owned());
        if prev == session {
            return;
        }
        let rows = self.rows.borrow();
        if let Some(old) = rows.get(&prev) {
            old.style_context().remove_class("sb-hl");
        }
        if !session.is_empty()
            && let Some(next) = rows.get(session)
        {
            next.style_context().add_class("sb-hl");
        }
    }

    pub fn update_feed(
        &self,
        feed: Option<&Feed>,
        open_session: Option<&str>,
        session_icons: BTreeMap<String, gdk_pixbuf::Pixbuf>,
    ) {
        *self.last_feed.borrow_mut() = feed.cloned();
        *self.last_open.borrow_mut() = open_session.map(str::to_owned);
        *self.last_icons.borrow_mut() = session_icons;
        self.rebuild_feed();
    }

    fn rebuild_feed(&self) {
        let english = self.english.get();
        let feed_guard = self.last_feed.borrow();
        let Some(feed) = feed_guard.as_ref() else {
            if self.last_sig.borrow().as_str() != "empty" {
                *self.last_sig.borrow_mut() = "empty".into();
                self.clear_container(&self.feed_list);
                self.rows.borrow_mut().clear();
                let lbl = gtk::Label::new(Some(if english {
                    "Connecting to sessions…"
                } else {
                    "Conectando con sesiones…"
                }));
                lbl.style_context().add_class("sb-empty");
                self.feed_list.pack_start(&lbl, false, false, 12);
                self.feed_list.show_all();
            }
            return;
        };

        let all_entries: Vec<&FeedEntry> = feed.sessions.values().collect();
        let counts = feed_counts(&all_entries);

        // Update tab badge & filter chips
        let badge = counts.ask + counts.unread;
        let base_tab = if english { "Sessions" } else { "Sesiones" };
        self.tab_sessions.set_label(&if badge > 0 {
            format!("{base_tab} ({badge})")
        } else {
            base_tab.into()
        });
        self.chip_all.set_label(&format!(
            "{} {}",
            if english { "All" } else { "Todas" },
            counts.all
        ));
        self.chip_unread.set_label(&format!(
            "{} {}",
            if english { "Unread" } else { "Sin leer" },
            counts.unread
        ));
        self.chip_ask.set_label(&format!(
            "{} {}",
            if english { "Waiting" } else { "Permisos" },
            counts.ask
        ));
        self.chip_work.set_label(&format!(
            "{} {}",
            if english { "Working" } else { "Activas" },
            counts.work
        ));

        let filter = self.filter.get();
        let query = self.query.borrow().clone();
        let open_session = self.last_open.borrow().clone();

        let mut visible: Vec<&FeedEntry> = all_entries
            .into_iter()
            .filter(|e| matches_filter(e, filter, &query))
            .collect();
        sort_entries(&mut visible);

        // Compute compact signature to skip GTK widget rebuilds when nothing changed.
        let mut sig = format!(
            "{:?}|{}|{:?}|{}|",
            filter,
            query,
            open_session,
            feed.context_alerts.len()
        );
        let now_min = (feed.now / 60.0) as u64;
        sig.push_str(&now_min.to_string());
        for e in &visible {
            let icon_present = self.last_icons.borrow().contains_key(&e.session);
            sig.push(';');
            sig.push_str(&e.session);
            sig.push(':');
            sig.push_str(&e.label);
            sig.push(':');
            sig.push_str(match e.state {
                FeedState::Ask => "a",
                FeedState::Limit => "l",
                FeedState::Work => "w",
                FeedState::Idle => "i",
            });
            sig.push(if e.unread { 'u' } else { 'r' });
            sig.push(if icon_present { '1' } else { '0' });
            sig.push(':');
            sig.push_str(&e.panes.to_string());
            sig.push(':');
            sig.push_str(&((e.ts / 60.0) as u64).to_string());
            sig.push(':');
            sig.push_str(&snippet_for(e));
        }
        if *self.last_sig.borrow() == sig {
            return;
        }
        *self.last_sig.borrow_mut() = sig;

        self.clear_container(&self.feed_list);
        self.rows.borrow_mut().clear();

        if visible.is_empty() {
            let lbl = gtk::Label::new(Some(if english {
                "No sessions match this filter."
            } else {
                "Sin sesiones con este filtro."
            }));
            lbl.style_context().add_class("sb-empty");
            self.feed_list.pack_start(&lbl, false, false, 12);
            self.feed_list.show_all();
            return;
        }

        let alerts_by_session: BTreeMap<&str, &ContextAlert> = feed
            .context_alerts
            .iter()
            .map(|a| (a.session.as_str(), a))
            .collect();

        let (waiting, rest): (Vec<&FeedEntry>, Vec<&FeedEntry>) =
            visible.into_iter().partition(|e| e.state.waits());

        let icons = self.last_icons.borrow();
        let hl = self.highlighted.borrow().clone();

        if !waiting.is_empty() {
            let hdr = gtk::Label::new(Some(&format!(
                "{} · {}",
                if english { "WAITING FOR YOU" } else { "TE ESPERA" },
                waiting.len()
            )));
            hdr.set_xalign(0.0);
            hdr.style_context().add_class("sb-group");
            hdr.style_context().add_class("sb-group-wait");
            self.feed_list.pack_start(&hdr, false, false, 2);
            for entry in waiting {
                let row = self.build_session_row(
                    entry,
                    feed.now,
                    open_session.as_deref() == Some(entry.session.as_str()),
                    hl == entry.session,
                    icons.get(&entry.session),
                    alerts_by_session.get(entry.session.as_str()).copied(),
                );
                self.feed_list.pack_start(&row, false, false, 0);
            }
        }

        if !rest.is_empty() {
            if !self.feed_list.children().is_empty() {
                let hdr = gtk::Label::new(Some(if english {
                    "SESSIONS"
                } else {
                    "SESIONES"
                }));
                hdr.set_xalign(0.0);
                hdr.style_context().add_class("sb-group");
                self.feed_list.pack_start(&hdr, false, false, 2);
            }
            for entry in rest {
                let row = self.build_session_row(
                    entry,
                    feed.now,
                    open_session.as_deref() == Some(entry.session.as_str()),
                    hl == entry.session,
                    icons.get(&entry.session),
                    alerts_by_session.get(entry.session.as_str()).copied(),
                );
                self.feed_list.pack_start(&row, false, false, 0);
            }
        }

        self.feed_list.show_all();
    }

    fn build_session_row(
        &self,
        entry: &FeedEntry,
        now: f64,
        is_open: bool,
        is_hl: bool,
        icon: Option<&gdk_pixbuf::Pixbuf>,
        alert: Option<&ContextAlert>,
    ) -> gtk::EventBox {
        let english = self.english.get();
        let ev = gtk::EventBox::new();
        ev.add_events(
            gdk::EventMask::BUTTON_PRESS_MASK
                | gdk::EventMask::ENTER_NOTIFY_MASK
                | gdk::EventMask::LEAVE_NOTIFY_MASK,
        );

        let card = gtk::Box::new(gtk::Orientation::Horizontal, 8);
        card.style_context().add_class("sb-row");
        if is_open {
            card.style_context().add_class("sb-active");
        }
        if is_hl {
            card.style_context().add_class("sb-hl");
        }
        match entry.state {
            FeedState::Ask | FeedState::Limit => card.style_context().add_class("sb-ask"),
            FeedState::Work => card.style_context().add_class("sb-work"),
            FeedState::Idle if entry.unread => card.style_context().add_class("sb-unread"),
            FeedState::Idle => {}
        }

        // Icon or status dot
        let av_box = gtk::Box::new(gtk::Orientation::Vertical, 0);
        av_box.set_valign(gtk::Align::Start);
        av_box.set_margin_top(2);
        if let Some(pb) = icon {
            let img = gtk::Image::from_pixbuf(Some(pb));
            img.style_context().add_class("sb-icon");
            av_box.pack_start(&img, false, false, 0);
        } else {
            let dot = gtk::Label::new(Some("●"));
            dot.style_context().add_class("sb-dot");
            av_box.pack_start(&dot, false, false, 0);
        }
        card.pack_start(&av_box, false, false, 0);

        // Text column
        let col = gtk::Box::new(gtk::Orientation::Vertical, 2);
        col.set_hexpand(true);

        let top_line = gtk::Box::new(gtk::Orientation::Horizontal, 4);
        let title_text = if entry.label.is_empty() {
            &entry.session
        } else {
            &entry.label
        };
        let title = gtk::Label::new(Some(title_text));
        title.set_xalign(0.0);
        title.set_ellipsize(pango::EllipsizeMode::End);
        title.style_context().add_class("sb-title");
        top_line.pack_start(&title, true, true, 0);

        let state_dot = gtk::Label::new(Some(match entry.state {
            FeedState::Ask | FeedState::Limit => "●",
            FeedState::Work => "◌",
            FeedState::Idle if entry.unread => "●",
            FeedState::Idle => "",
        }));
        state_dot.style_context().add_class("sb-state-dot");
        if !state_dot.text().is_empty() {
            top_line.pack_end(&state_dot, false, false, 0);
        }

        let time_str = if entry.state == FeedState::Work && entry.work_since > 0.0 {
            format_ago(entry.work_since, now, english)
        } else {
            format_ago(entry.ts, now, english)
        };
        if !time_str.is_empty() {
            let tm = gtk::Label::new(Some(&time_str));
            tm.style_context().add_class("sb-time");
            top_line.pack_end(&tm, false, false, 0);
        }
        col.pack_start(&top_line, false, false, 0);

        // Meta line (agent/model + panes + guard alert)
        let mut meta_parts = Vec::new();
        if !entry.agent.is_empty() {
            meta_parts.push(entry.agent.clone());
        }
        if entry.panes > 1 {
            meta_parts.push(format!("{}p", entry.panes));
        }
        if !meta_parts.is_empty() || alert.is_some() {
            let meta_row = gtk::Box::new(gtk::Orientation::Horizontal, 6);
            if !meta_parts.is_empty() {
                let meta = gtk::Label::new(Some(&meta_parts.join(" · ")));
                meta.set_xalign(0.0);
                meta.set_ellipsize(pango::EllipsizeMode::End);
                meta.style_context().add_class("sb-meta");
                meta_row.pack_start(&meta, true, true, 0);
            }
            if let Some(a) = alert {
                let pill = gtk::Label::new(Some(&format!("{}!", format_tokens_short(a.tokens))));
                pill.style_context().add_class("sb-guard-pill");
                if a.severity == "critical" || a.severity == "danger" {
                    pill.style_context().add_class("sb-guard-danger");
                }
                meta_row.pack_end(&pill, false, false, 0);
            }
            col.pack_start(&meta_row, false, false, 0);
        }

        // Snippet
        let snip = snippet_for(entry);
        if !snip.is_empty() {
            let sl = gtk::Label::new(Some(&snip));
            sl.set_xalign(0.0);
            sl.set_line_wrap(true);
            sl.set_line_wrap_mode(pango::WrapMode::WordChar);
            sl.set_lines(2);
            sl.set_ellipsize(pango::EllipsizeMode::End);
            sl.style_context().add_class("sb-snippet");
            col.pack_start(&sl, false, false, 0);
        }

        card.pack_start(&col, true, true, 0);
        ev.add(&card);

        self.rows
            .borrow_mut()
            .insert(entry.session.clone(), card);

        // Events
        let session = entry.session.clone();
        let pane = entry.pane.clone();
        let cb = self.on_action.borrow().clone();
        ev.connect_button_press_event(move |_, btn| {
            if btn.button() == 1 {
                if let Some(ref f) = cb {
                    f(SidebarAction::OpenSession {
                        session: session.clone(),
                        pane: pane.clone(),
                    });
                }
                return glib::Propagation::Stop;
            }
            glib::Propagation::Proceed
        });

        let session_in = entry.session.clone();
        let cb_in = self.on_action.borrow().clone();
        ev.connect_enter_notify_event(move |_, _| {
            if let Some(ref f) = cb_in {
                f(SidebarAction::HoverSession(Some(session_in.clone())));
            }
            glib::Propagation::Proceed
        });
        let cb_out = self.on_action.borrow().clone();
        ev.connect_leave_notify_event(move |_, _| {
            if let Some(ref f) = cb_out {
                f(SidebarAction::HoverSession(None));
            }
            glib::Propagation::Proceed
        });

        ev
    }

    pub fn update_usage(&self, usage_state: Option<&Value>, accounts: &[Value]) {
        let english = self.english.get();
        self.clear_container(&self.usage_list);
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_or(0.0, |d| d.as_secs_f64());

        let Some(state) = usage_state else {
            self.usage_status.set_text(if english { "offline" } else { "sin datos" });
            let lbl = gtk::Label::new(Some(if english {
                "Click ↻ to load quotas."
            } else {
                "Toca ↻ para cargar consumos."
            }));
            lbl.style_context().add_class("sb-empty");
            self.usage_list.pack_start(&lbl, false, false, 12);
            self.usage_list.show_all();
            return;
        };

        let generated_at = state
            .get("generated_at")
            .and_then(Value::as_f64)
            .unwrap_or(now);
        self.usage_status
            .set_text(&format_ago(generated_at, now, english));

        // Quotas / Limits
        let limits = state
            .get("limits")
            .and_then(Value::as_array)
            .cloned()
            .unwrap_or_default();
        if !limits.is_empty() {
            let hdr = gtk::Label::new(Some(if english { "LIVE QUOTAS" } else { "CUOTAS ACTIVAS" }));
            hdr.set_xalign(0.0);
            hdr.style_context().add_class("sb-group");
            self.usage_list.pack_start(&hdr, false, false, 2);

            for lim in &limits {
                let provider = lim.get("provider").and_then(Value::as_str).unwrap_or("");
                let label = lim.get("label").and_then(Value::as_str).unwrap_or("");
                let pct = lim.get("percent").and_then(Value::as_f64);
                let resets = lim.get("resets_at").and_then(Value::as_f64).unwrap_or(0.0);
                let verdict = lim.get("verdict").and_then(Value::as_str).unwrap_or("");
                let account = lim.get("account").and_then(Value::as_str).unwrap_or("");

                let card = gtk::Box::new(gtk::Orientation::Vertical, 4);
                card.style_context().add_class("sb-card");

                let top = gtk::Box::new(gtk::Orientation::Horizontal, 6);
                let title_txt = if account.is_empty() {
                    format!("{provider} · {label}")
                } else {
                    format!("{provider} ({account}) · {label}")
                };
                let t = gtk::Label::new(Some(&title_txt));
                t.set_xalign(0.0);
                t.set_ellipsize(pango::EllipsizeMode::End);
                t.style_context().add_class("sb-title");
                top.pack_start(&t, true, true, 0);

                if let Some(p) = pct {
                    let pv = gtk::Label::new(Some(&format!("{p:.0}%")));
                    pv.style_context().add_class("sb-pct");
                    if p >= 90.0 {
                        pv.style_context().add_class("sb-pct-danger");
                    } else if p >= 70.0 {
                        pv.style_context().add_class("sb-pct-warn");
                    }
                    top.pack_end(&pv, false, false, 0);
                }
                card.pack_start(&top, false, false, 0);

                if let Some(p) = pct {
                    let bar = gtk::ProgressBar::new();
                    bar.set_fraction((p / 100.0).clamp(0.0, 1.0));
                    bar.style_context().add_class("sb-bar");
                    if p >= 90.0 {
                        bar.style_context().add_class("sb-bar-danger");
                    } else if p >= 70.0 {
                        bar.style_context().add_class("sb-bar-warn");
                    } else {
                        bar.style_context().add_class("sb-bar-ok");
                    }
                    card.pack_start(&bar, false, false, 0);
                }

                let mut sub = Vec::new();
                let rtxt = format_reset(resets, now, english);
                if !rtxt.is_empty() {
                    sub.push(rtxt);
                }
                if !verdict.is_empty() {
                    sub.push(verdict.to_owned());
                }
                if !sub.is_empty() {
                    let sl = gtk::Label::new(Some(&sub.join(" · ")));
                    sl.set_xalign(0.0);
                    sl.set_ellipsize(pango::EllipsizeMode::End);
                    sl.style_context().add_class("sb-meta");
                    card.pack_start(&sl, false, false, 0);
                }

                self.usage_list.pack_start(&card, false, false, 0);
            }
        }

        // Accounts switcher
        for group in accounts {
            let harness = group
                .get("harness")
                .and_then(Value::as_str)
                .unwrap_or("claude");
            let list = group
                .get("accounts")
                .and_then(Value::as_array)
                .cloned()
                .unwrap_or_default();
            if list.is_empty() {
                continue;
            }
            let hdr = gtk::Label::new(Some(&format!(
                "{} · {}",
                if english { "ACCOUNTS" } else { "CUENTAS" },
                harness.to_ascii_uppercase()
            )));
            hdr.set_xalign(0.0);
            hdr.style_context().add_class("sb-group");
            self.usage_list.pack_start(&hdr, false, false, 2);

            for acc in list {
                let alias = acc.get("alias").and_then(Value::as_str).unwrap_or("");
                let identity = acc.get("identity").and_then(Value::as_str).unwrap_or("");
                if alias.is_empty() {
                    continue;
                }
                let card = gtk::Box::new(gtk::Orientation::Horizontal, 6);
                card.style_context().add_class("sb-card");

                let info = gtk::Box::new(gtk::Orientation::Vertical, 2);
                let name = gtk::Label::new(Some(alias));
                name.set_xalign(0.0);
                name.style_context().add_class("sb-title");
                info.pack_start(&name, false, false, 0);
                if !identity.is_empty() {
                    let id_lbl = gtk::Label::new(Some(identity));
                    id_lbl.set_xalign(0.0);
                    id_lbl.set_ellipsize(pango::EllipsizeMode::End);
                    id_lbl.style_context().add_class("sb-meta");
                    info.pack_start(&id_lbl, false, false, 0);
                }
                if let Some(lims) = acc.get("limits").and_then(Value::as_array) {
                    let parts: Vec<String> = lims
                        .iter()
                        .filter_map(|l| {
                            let lb = l.get("label").and_then(Value::as_str)?;
                            let p = l.get("percent").and_then(Value::as_f64)?;
                            Some(format!("{lb} {p:.0}%"))
                        })
                        .collect();
                    if !parts.is_empty() {
                        let lp = gtk::Label::new(Some(&parts.join(" · ")));
                        lp.set_xalign(0.0);
                        lp.style_context().add_class("sb-meta");
                        info.pack_start(&lp, false, false, 0);
                    }
                }
                card.pack_start(&info, true, true, 0);

                let sw = gtk::Button::with_label(if english { "Use" } else { "Usar" });
                sw.style_context().add_class("sb-mini-btn");
                sw.set_valign(gtk::Align::Center);
                sw.set_relief(gtk::ReliefStyle::None);
                sw.set_focus_on_click(false);
                let cb = self.on_action.borrow().clone();
                let h = harness.to_owned();
                let a = alias.to_owned();
                sw.connect_clicked(move |_| {
                    if let Some(ref f) = cb {
                        f(SidebarAction::SwitchAccount {
                            harness: h.clone(),
                            alias: a.clone(),
                        });
                    }
                });
                card.pack_end(&sw, false, false, 0);
                self.usage_list.pack_start(&card, false, false, 0);
            }
        }

        self.usage_list.show_all();
    }

    pub fn update_servers(&self, hosts: &[Value]) {
        let english = self.english.get();
        self.clear_container(&self.servers_list);
        self.servers_status
            .set_text(&format!("{}", hosts.len()));

        if hosts.is_empty() {
            let lbl = gtk::Label::new(Some(if english {
                "No SSH hosts configured."
            } else {
                "Sin servidores SSH configurados."
            }));
            lbl.style_context().add_class("sb-empty");
            self.servers_list.pack_start(&lbl, false, false, 12);
            self.servers_list.show_all();
            return;
        }

        for item in hosts {
            let host = item.get("host").and_then(Value::as_str).unwrap_or("");
            if host.is_empty() {
                continue;
            }
            let hostname = item.get("hostname").and_then(Value::as_str).unwrap_or("");
            let user = item.get("user").and_then(Value::as_str).unwrap_or("");
            let sub = match (user.is_empty(), hostname.is_empty()) {
                (false, false) => format!("{user}@{hostname}"),
                (true, false) => hostname.to_owned(),
                _ => String::new(),
            };

            let btn = gtk::Button::new();
            btn.style_context().add_class("sb-ssh-btn");
            btn.set_relief(gtk::ReliefStyle::None);
            btn.set_focus_on_click(false);
            let inner = gtk::Box::new(gtk::Orientation::Vertical, 1);
            let h_lbl = gtk::Label::new(Some(host));
            h_lbl.set_xalign(0.0);
            h_lbl.style_context().add_class("sb-title");
            inner.pack_start(&h_lbl, false, false, 0);
            if !sub.is_empty() {
                let s_lbl = gtk::Label::new(Some(&sub));
                s_lbl.set_xalign(0.0);
                s_lbl.set_ellipsize(pango::EllipsizeMode::End);
                s_lbl.style_context().add_class("sb-meta");
                inner.pack_start(&s_lbl, false, false, 0);
            }
            btn.add(&inner);

            let cb = self.on_action.borrow().clone();
            let host_owned = host.to_owned();
            btn.connect_clicked(move |_| {
                if let Some(ref f) = cb {
                    f(SidebarAction::OpenSsh(host_owned.clone()));
                }
            });
            self.servers_list.pack_start(&btn, false, false, 0);
        }

        self.servers_list.show_all();
    }

    fn clear_container(&self, container: &gtk::Box) {
        for child in container.children() {
            container.remove(&child);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample(session: &str, state: FeedState, unread: bool, ts: f64) -> FeedEntry {
        FeedEntry {
            session: session.into(),
            label: format!("Proj {session}"),
            state,
            unread,
            ts,
            seen: 0.0,
            pane: "%1".into(),
            panes: 1,
            agent: "agy".into(),
            model: "gemini-4-neon-high".into(),
            prompt: "hello".into(),
            reply: "done".into(),
            ask: None,
            pane_list: vec![],
            work_since: 0.0,
        }
    }

    #[test]
    fn counts_filter_and_sort_prioritize_waiting_then_working_then_unread() {
        let a = sample("idle", FeedState::Idle, false, 500.0);
        let b = sample("work", FeedState::Work, false, 400.0);
        let c = sample("ask", FeedState::Ask, true, 100.0);
        let d = sample("unread", FeedState::Idle, true, 300.0);
        let all = vec![&a, &b, &c, &d];
        let counts = feed_counts(&all);
        assert_eq!(counts, FeedCounts { all: 4, unread: 2, ask: 1, work: 1 });

        let mut sorted = all.clone();
        sort_entries(&mut sorted);
        let names: Vec<&str> = sorted.iter().map(|e| e.session.as_str()).collect();
        assert_eq!(names, vec!["ask", "work", "unread", "idle"]);

        assert!(matches_filter(&c, Filter::Ask, ""));
        assert!(!matches_filter(&b, Filter::Ask, ""));
        assert!(matches_filter(&b, Filter::Work, "agy"));
        assert!(!matches_filter(&b, Filter::Work, "nomatch"));
    }

    #[test]
    fn format_ago_and_reset_humanize_durations() {
        assert_eq!(format_ago(1000.0, 1020.0, false), "ahora");
        assert_eq!(format_ago(1000.0, 1300.0, false), "5m");
        assert_eq!(format_ago(1000.0, 8200.0, true), "2h");
        assert_eq!(format_reset(10_000.0, 6_400.0, false), "resetea 1h 0m");
    }
}
