//! Foco + repisa wiring: the shelf beside the tab area, the fixed terminal
//! width and tmux zoom so a tab with several agent panes shows one at a time.
use super::*;
use ui::focus::{self, Card, FocusShelf};

pub(super) struct Owned {
    pub row: gtk::Box,
    pub shelf: Rc<FocusShelf>,
    pub enabled: Cell<bool>,
    /// Sessions already zoomed once in this run; a manual unzoom is respected.
    pub zoomed: RefCell<BTreeSet<String>>,
    /// Full `(pane_id, command)` list per session (survives tmux zoom when `owner.panes` only has the active pane).
    pub tab_panes: RefCell<BTreeMap<String, Vec<(String, String)>>>,
    pub fit_idle: RefCell<Option<glib::SourceId>>,
    pub busy: Cell<bool>,
    /// Claude Code's gray tool noise is hidden in every terminal.
    pub noise_hidden: Cell<bool>,
}

impl Default for Owned {
    fn default() -> Self {
        let row = gtk::Box::new(gtk::Orientation::Horizontal, 0);
        row.style_context().add_class("fs-row");
        Self {
            row,
            shelf: FocusShelf::new(),
            // A view you turn on: the splits stay as they are by default.
            enabled: Cell::new(false),
            zoomed: RefCell::new(BTreeSet::new()),
            tab_panes: RefCell::new(BTreeMap::new()),
            fit_idle: RefCell::new(None),
            busy: Cell::new(false),
            // Off by default: hiding rows made the gray text jump and split scroll
            // and selection between the app and tmux. The eye button turns it on.
            noise_hidden: Cell::new(false),
        }
    }
}

impl App {
    /// Ajustes cambió el idioma: la ventana lo toma sin reiniciarse. El tablero
    /// de la izquierda se recarga en el idioma nuevo; las pestañas y la barra de
    /// foco cambian sus textos, y lo que se dibuja con cada refresco ya sale así.
    pub(super) fn apply_language(self: &Rc<Self>) {
        let english =
            config::ui_lang(self.cfg.hooks_dir(), std::env::var("LANG").ok().as_deref()) == "en";
        if english == self.english.get() {
            return;
        }
        self.english.set(english);
        for tab in self.labels.borrow().values().chain(self.group_labels.borrow().values()) {
            tab.set_language(english);
        }
        self.focus.shelf.set_language(english);
        webkit2gtk::WebViewExt::reload(&self.webview);
    }
    pub(super) fn install_focus(self: &Rc<Self>) {
        self.focus.shelf.set_language(self.english.get());
        let weak = Rc::downgrade(self);
        self.focus.shelf.connect_card(Rc::new(move |card: &Card| {
            if let Some(app) = weak.upgrade().filter(|a| !a.closed.load(Ordering::Acquire)) {
                app.focus_open(card);
            }
        }));
        let weak = Rc::downgrade(self);
        self.focus.shelf.connect_show_all(Rc::new(move || {
            if let Some(app) = weak.upgrade() {
                app.focus_set_enabled(false);
            }
        }));
        // The switch lives with the other strip buttons: nothing beside the
        // terminals takes their width.
        let toggle = ui::icons::button("columns", 18, "Foco: una terminal grande y los demás paneles como tarjetas");
        toggle.style_context().add_class("cc-key");
        toggle.style_context().add_class("cc-key-focus");
        let weak = Rc::downgrade(self);
        toggle.connect_clicked(move |_| {
            if let Some(app) = weak.upgrade() {
                let on = !app.focus.enabled.get();
                app.focus_set_enabled(on);
            }
        });
        self.tab_layout.actions().pack_start(&toggle, false, false, 0);
        toggle.show();
        let noise = ui::icons::button(
            "eye",
            18,
            "Texto gris de Claude Code (herramientas, archivos leídos): visible. Clic para ocultarlo",
        );
        noise.set_widget_name("noise-toggle");
        noise.style_context().add_class("cc-key");
        let weak = Rc::downgrade(self);
        noise.connect_clicked(move |button| {
            if let Some(app) = weak.upgrade() {
                let hidden = !app.focus.noise_hidden.get();
                app.focus.noise_hidden.set(hidden);
                for term in app.terms.borrow().values() {
                    term.set_hide_noise(hidden);
                }
                let tip = if hidden {
                    "Texto gris de Claude Code (herramientas, archivos leídos): oculto. Clic para verlo"
                } else {
                    "Texto gris de Claude Code (herramientas, archivos leídos): visible. Clic para ocultarlo"
                };
                button.set_tooltip_text(Some(tip));
                let theme = app.applied_theme.borrow().clone();
                let style = app.applied_button_style.borrow().clone();
                if let (Some(theme), Some(style)) = (theme, style) {
                    app.paint_theme(&theme, &style);
                }
            }
        });
        self.tab_layout.actions().pack_start(&noise, false, false, 0);
        // Hidden while the gray-text filter is retired (see `set_hide_noise`).
        noise.set_no_show_all(true);
        noise.hide();
        crate::term::lag::watch_main_loop();
        let weak = Rc::downgrade(self);
        self.notebook.connect_switch_page(move |_, _, _| {
            let weak = weak.clone();
            glib::idle_add_local_once(move || {
                if let Some(app) = weak.upgrade().filter(|a| !a.closed.load(Ordering::Acquire)) {
                    app.focus_refresh();
                }
            });
        });
        let weak = Rc::downgrade(self);
        self.focus.row.connect_size_allocate(move |_, _| {
            if let Some(app) = weak.upgrade() {
                app.focus_fit_soon();
            }
        });
    }

    fn focus_set_enabled(self: &Rc<Self>, on: bool) {
        self.focus.enabled.set(on);
        let theme = self.applied_theme.borrow().clone();
        let style = self.applied_button_style.borrow().clone();
        if let (Some(theme), Some(style)) = (theme, style) {
            self.paint_theme(&theme, &style);
        }
        if !on {
            // Unzoom every tab Focus zoomed (not only the currently visible one).
            let mut to_unzoom: Vec<String> = self.focus.zoomed.borrow().iter().cloned().collect();
            self.focus.zoomed.borrow_mut().clear();
            if let Some(key) = self.current_session()
                && !to_unzoom.contains(&key)
            {
                to_unzoom.push(key);
            }
            self.focus_unzoom_many(to_unzoom);
        } else if let Some(key) = self.current_session() {
            self.focus.zoomed.borrow_mut().remove(&key);
        }
        self.focus_refresh();
    }

    /// The tab area changed size: re-snap the terminal width after this
    /// allocation (never resize from inside it).
    fn focus_fit_soon(self: &Rc<Self>) {
        if self.focus.fit_idle.borrow().is_some() {
            return;
        }
        let weak = Rc::downgrade(self);
        *self.focus.fit_idle.borrow_mut() = Some(glib::idle_add_local_once(move || {
            if let Some(app) = weak.upgrade() {
                app.focus.fit_idle.borrow_mut().take();
                app.focus_fit();
            }
        }));
    }

    fn focus_term(&self) -> Option<TermView> {
        let key = self.current_session()?;
        self.terms.borrow().get(&key).cloned()
    }

    /// Shows the shelf at the width that leaves the terminal on a column step.
    fn focus_fit(self: &Rc<Self>) {
        let shelf = &self.focus.shelf.widget;
        let usable = self.focus.enabled.get()
            && !self.chat.on.get()
            && !self.t18.mosaic.borrow().on
            && self.focus_term().is_some();
        let Some(term) = self.focus_term().filter(|_| usable) else {
            shelf.set_visible(false);
            return;
        };
        let avail = f64::from(self.focus.row.allocated_width());
        let (cell_w, padding) = term.cell_layout();
        // Whatever the tab area adds around the terminal counts as chrome too;
        // several tabs docked side by side are not one terminal to snap.
        let area = self.focus.row.allocated_width()
            - if shelf.is_visible() { shelf.allocated_width() } else { 0 };
        let around = if term.widget().allocated_width() > 1 && shelf.is_visible() {
            f64::from((area - term.widget().allocated_width()).max(0))
        } else {
            0.
        };
        let around = if around > 160. { 0. } else { around };
        match focus::snap(avail, cell_w, padding + around) {
            Some((_, term_px)) => {
                let width = focus::shelf_width(avail, term_px) as i32;
                if shelf.width_request() != width {
                    shelf.set_size_request(width, -1);
                }
                if !shelf.is_visible() {
                    shelf.set_visible(true);
                }
            }
            None => shelf.set_visible(false),
        }
    }

    /// New feed or another tab: refresh the cards and zoom a fresh tab.
    pub(super) fn focus_refresh(self: &Rc<Self>) {
        self.focus_fit();
        if !self.focus.enabled.get() || self.chat.on.get() {
            return;
        }
        let Some(key) = self.current_session() else {
            return;
        };
        let (active, mut live_panes) = self
            .t17
            .boxes
            .borrow()
            .get(&key)
            .map(|owner| {
                let panes = owner.panes.borrow();
                let act = panes
                    .iter()
                    .find(|p| p.active)
                    .map(|p| p.geometry.id.clone());
                let live: Vec<(String, String)> = panes
                    .iter()
                    .map(|p| (p.geometry.id.clone(), p.command.clone()))
                    .collect();
                (act, live)
            })
            .unwrap_or((None, Vec::new()));
        if live_panes.len() > 1 {
            self.focus
                .tab_panes
                .borrow_mut()
                .insert(key.clone(), live_panes.clone());
        } else if let Some(cached) = self.focus.tab_panes.borrow().get(&key)
            && cached.len() > live_panes.len()
        {
            live_panes = cached.clone();
        }
        let feed = self.feed.feed.borrow();
        let fallback_feed;
        let feed_ref = match feed.as_ref() {
            Some(f) => f,
            None => {
                fallback_feed = crate::feed::Feed::default();
                &fallback_feed
            }
        };
        let registry = self.registry.borrow();
        let label = |session: &str| {
            registry
                .records()
                .find(|r| r.key == session)
                .map(|r| r.label.clone())
                .unwrap_or_default()
        };
        let cards = focus::cards_with_live(
            feed_ref,
            &key,
            active.as_deref(),
            &live_panes,
            &label,
            self.english.get(),
        );
        let feed_panes = feed_ref
            .sessions
            .get(&key)
            .map_or(0, |e| e.pane_list.len());
        let panes = feed_panes.max(live_panes.len()).max(1);
        self.focus.shelf.render(&cards, panes);
        drop(registry);
        // Busy with another tab: the next feed or tab switch tries again.
        if panes > 1 && !self.focus.busy.get() && !self.focus.zoomed.borrow().contains(&key) {
            self.focus.zoomed.borrow_mut().insert(key.clone());
            self.focus_zoom(&key, None);
        }
    }

    /// Deterministically zooms the tab's active (or selected) pane when the tab has >1 panes.
    fn focus_zoom(self: &Rc<Self>, key: &str, select: Option<String>) {
        if self.focus.busy.replace(true) || !self.writable() {
            self.focus.busy.set(false);
            return;
        }
        let en = self.english.get();
        self.set_busy_status(if en { "Focusing pane…" } else { "Enfocando panel…" });
        let tmux = self.tmux.clone();
        let target = format!("={key}:");
        let key_owned = key.to_string();
        let weak = Rc::downgrade(self);
        self.jobs.spawn(
            move || -> Result<Vec<(String, String)>, String> {
                let out = tmux
                    .read(&[
                        "list-panes",
                        "-t",
                        &target,
                        "-F",
                        "#{pane_id} #{pane_active} #{window_zoomed_flag} #{pane_current_command}",
                    ])
                    .map_err(|e| format!("{e:?}"))?;
                let rows: Vec<Vec<&str>> =
                    out.stdout.lines().map(|l| l.split_whitespace().collect()).collect();
                let all_panes: Vec<(String, String)> = rows
                    .iter()
                    .filter_map(|r| {
                        let id = r.first()?.to_string();
                        let cmd = r.get(3).copied().unwrap_or("").to_string();
                        Some((id, cmd))
                    })
                    .collect();
                if rows.len() <= 1 {
                    return Ok(all_panes);
                }
                let zoomed = rows.iter().any(|r| r.get(2) == Some(&"1"));
                let current_active = rows
                    .iter()
                    .find(|r| r.get(1) == Some(&"1"))
                    .and_then(|r| r.first().copied())
                    .unwrap_or("");
                if let Some(pane) = &select {
                    if zoomed && current_active != pane.as_str() {
                        // Unzoom first so `select-pane` switches deterministically across tmux versions.
                        tmux.mutate(&["resize-pane", "-Z", "-t", &target])
                            .map_err(|e| format!("{e:?}"))?;
                        tmux.mutate(&["select-pane", "-t", pane])
                            .map_err(|e| format!("{e:?}"))?;
                        tmux.mutate(&["resize-pane", "-Z", "-t", pane])
                            .map_err(|e| format!("{e:?}"))?;
                    } else if !zoomed {
                        tmux.mutate(&["select-pane", "-t", pane])
                            .map_err(|e| format!("{e:?}"))?;
                        tmux.mutate(&["resize-pane", "-Z", "-t", pane])
                            .map_err(|e| format!("{e:?}"))?;
                    }
                } else if !zoomed && !current_active.is_empty() {
                    tmux.mutate(&["resize-pane", "-Z", "-t", current_active])
                        .map_err(|e| format!("{e:?}"))?;
                }
                Ok(all_panes)
            },
            move |result| {
                let Some(app) = weak.upgrade().filter(|a| !a.closed.load(Ordering::Acquire)) else {
                    return;
                };
                app.focus.busy.set(false);
                match result {
                    Ok(all_panes) => {
                        app.finish_busy_status("");
                        if all_panes.len() > 1 {
                            app.focus
                                .tab_panes
                                .borrow_mut()
                                .insert(key_owned.clone(), all_panes);
                        } else {
                            app.focus.tab_panes.borrow_mut().remove(&key_owned);
                        }
                    }
                    Err(error) => app.finish_busy_status(&format!("Foco: {error}")),
                }
                if let Some(owner) = app.t17.boxes.borrow().get(&key_owned) {
                    owner.signature.borrow_mut().clear();
                }
                app.refresh_visible_geometry();
                app.focus_refresh();
            },
        );
    }

    fn focus_unzoom_many(self: &Rc<Self>, keys: Vec<String>) {
        if !self.writable() || keys.is_empty() {
            return;
        }
        let en = self.english.get();
        self.set_busy_status(if en { "Restoring splits…" } else { "Restaurando splits…" });
        let tmux = self.tmux.clone();
        let weak = Rc::downgrade(self);
        self.jobs.spawn(
            move || {
                for key in &keys {
                    let target = format!("={key}:");
                    let zoomed = tmux
                        .read(&["display-message", "-p", "-t", &target, "#{window_zoomed_flag}"])
                        .is_ok_and(|o| o.stdout.trim() == "1");
                    if zoomed {
                        let _ = tmux.mutate(&["resize-pane", "-Z", "-t", &target]);
                    }
                }
                keys
            },
            move |keys| {
                if let Some(app) = weak.upgrade().filter(|a| !a.closed.load(Ordering::Acquire)) {
                    app.finish_busy_status("");
                    for key in keys {
                        if let Some(owner) = app.t17.boxes.borrow().get(&key) {
                            owner.signature.borrow_mut().clear();
                        }
                    }
                    app.refresh_visible_geometry();
                }
            },
        );
    }

    fn focus_open(self: &Rc<Self>, card: &Card) {
        match &card.pane {
            Some(pane) => {
                self.focus.zoomed.borrow_mut().insert(card.session.clone());
                self.focus_zoom(&card.session, Some(pane.clone()));
                if let Some(term) = self.terms.borrow().get(&card.session) {
                    term.widget().grab_focus();
                }
            }
            None => self.select(&card.session),
        }
    }
}
