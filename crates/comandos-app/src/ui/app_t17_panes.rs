use super::*;
use ui::overlays::{self, Drag, PaneOverlay, PaneWidget, ResizeWish};
impl App {
    pub(super) fn install_pane_overlays(self: &Rc<Self>) {
        let weak = Rc::downgrade(self);
        self.t17.sources.borrow_mut().push(glib::timeout_add_local(
            Duration::from_secs(2),
            move || {
                let Some(app) = weak.upgrade().filter(|a| !a.closed.load(Ordering::Acquire)) else {
                    return glib::ControlFlow::Break;
                };
                if app.presence_visible.get() {
                    app.refresh_pane_models();
                    app.refresh_project_icons();
                }
                glib::ControlFlow::Continue
            },
        ));
        for notebook in [&self.notebook, self.workspace.widget()] {
            let weak = Rc::downgrade(self);
            let id = notebook.connect_switch_page(move |_, _, _| {
                if let Some(app) = weak.upgrade() {
                    app.refresh_visible_geometry();
                }
            });
            self.t17
                .signals
                .borrow_mut()
                .push((notebook.clone().upcast(), id));
        }
        let tmux = self.tmux.clone();
        let weak = Rc::downgrade(self);
        let ticket = self.t17.scope.ticket();
        self.jobs.spawn(
            move || tmux.read(&["show-options", "-gv", "prefix"]),
            move |result| {
                if let Some(app) = weak.upgrade().filter(|a| !a.closed.load(Ordering::Acquire))
                    && ticket.current()
                {
                    let raw = result
                        .ok()
                        .filter(|out| out.ok())
                        .map(|out| out.stdout.trim().to_string())
                        .filter(|s| !s.is_empty())
                        .unwrap_or_else(|| "C-b".into());
                    let mut name = raw.as_str();
                    let mut mask = gdk::ModifierType::empty();
                    while name.len() > 2 && name.as_bytes().get(1) == Some(&b'-') {
                        let bit = match name.as_bytes().first() {
                            Some(b'C') => gdk::ModifierType::CONTROL_MASK,
                            Some(b'M') => gdk::ModifierType::MOD1_MASK,
                            Some(b'S') => gdk::ModifierType::SHIFT_MASK,
                            _ => break,
                        };
                        mask |= bit;
                        name = &name[2..];
                    }
                    let key = gdk::keys::Key::from_name(name);
                    if key != gdk::keys::constants::VoidSymbol {
                        app.t17.prefix.set((*key.to_lower(), mask));
                    }
                }
            },
        );
    }
    pub(super) fn attach_pane_overlay(
        self: &Rc<Self>,
        key: &str,
        term: &TermView,
    ) -> Rc<PaneOverlay> {
        self.attach_pane_overlay_at(key, term, key)
    }
    pub(super) fn attach_pane_overlay_at(
        self: &Rc<Self>,
        key: &str,
        term: &TermView,
        view_id: &str,
    ) -> Rc<PaneOverlay> {
        let owner = PaneOverlay::new(key, term);
        let weak_owner = Rc::downgrade(&owner);
        owner.widget.connect_local("draw", true, move |values| {
            if let Some(owner) = weak_owner.upgrade()
                && let Some(cr) = values.get(1).and_then(|v| v.get::<cairo::Context>().ok())
            {
                owner.draw(&cr);
            }
            Some(false.to_value())
        });
        let weak = Rc::downgrade(self);
        let d = Rc::downgrade(&owner);
        term.widget().connect_size_allocate(move |_, _| {
            if let (Some(app), Some(owner)) = (weak.upgrade(), d.upgrade()) {
                owner.reposition(app.pane_focused(&owner));
                app.pane_geo_soon(&owner);
                // The pty resizes after RESIZE_QUIET_MS and tmux re-lays the
                // panes right after: read the real geometry then, not in 2 s.
                if let Some(old) = owner.settle.borrow_mut().take() {
                    old.remove();
                }
                let weak = Rc::downgrade(&app);
                let d = Rc::downgrade(&owner);
                *owner.settle.borrow_mut() = Some(glib::timeout_add_local_once(
                    Duration::from_millis(crate::term::settle::RESIZE_QUIET_MS + 140),
                    move || {
                        if let (Some(app), Some(owner)) = (weak.upgrade(), d.upgrade()) {
                            owner.settle.borrow_mut().take();
                            app.pane_geo_soon(&owner);
                        }
                    },
                ));
            }
        });
        let weak = Rc::downgrade(self);
        let d = Rc::downgrade(&owner);
        term.widget().connect_button_release_event(move |_, _| {
            if let (Some(app), Some(owner)) = (weak.upgrade(), d.upgrade()) {
                app.pane_geo_soon(&owner);
            }
            glib::Propagation::Proceed
        });
        let weak = Rc::downgrade(self);
        let d = Rc::downgrade(&owner);
        term.widget().connect_button_press_event(move |_, event| {
            if let (Some(app), Some(owner)) = (weak.upgrade(), d.upgrade()) {
                let (x, y) = event.position();
                let geom = owner.term.cell_geometry();
                let col = ((x - geom.origin_x) / geom.cell_w).floor();
                let row = ((y - geom.origin_y) / geom.cell_h).floor();
                let selected = owner
                    .panes
                    .borrow()
                    .iter()
                    .find(|p| {
                        f64::from(p.geometry.left) <= col
                            && col < f64::from(p.geometry.left) + f64::from(p.geometry.width)
                            && f64::from(p.geometry.top) - 1.0 <= row
                            && row < f64::from(p.geometry.top) + f64::from(p.geometry.height)
                    })
                    .map(|p| p.geometry.id.clone());
                if let Some(selected) = selected {
                    for p in owner.panes.borrow_mut().iter_mut() {
                        p.active = p.geometry.id == selected;
                    }
                    owner.reposition(app.pane_focused(&owner));
                }
            }
            glib::Propagation::Proceed
        });
        let weak = Rc::downgrade(self);
        let d = Rc::downgrade(&owner);
        let key = key.to_string();
        term.widget().connect_focus_in_event(move |_, _| {
            if let (Some(app), Some(owner)) = (weak.upgrade(), d.upgrade()) {
                if !app.auxiliary_current(&owner) {
                    app.t18.focused.borrow_mut().take();
                    app.workspace.note_focus(&key);
                }
                owner.reposition(true);
                app.refresh_visible_geometry();
            }
            glib::Propagation::Proceed
        });
        let weak = Rc::downgrade(self);
        let d = Rc::downgrade(&owner);
        let hover_owner = Rc::downgrade(&owner);
        term.widget().connect_motion_notify_event(move |_, event| {
            if let Some(owner) = hover_owner.upgrade() {
                owner.hover_at(Some(event.position()));
            }
            glib::Propagation::Proceed
        });
        let hover_owner = Rc::downgrade(&owner);
        term.widget().connect_leave_notify_event(move |_, _| {
            if let Some(owner) = hover_owner.upgrade() {
                owner.hover_at(None);
            }
            glib::Propagation::Proceed
        });
        let focus_owner = Rc::downgrade(&owner);
        term.widget().connect_focus_out_event(move |_, _| {
            if let Some(owner) = focus_owner.upgrade() {
                owner.reposition(false);
            }
            glib::Propagation::Proceed
        });
        let epoch = std::time::Instant::now();
        term.on_key_observer(Rc::new(move |event| {
            if let (Some(app), Some(owner)) = (weak.upgrade(), d.upgrade()) {
                let now = epoch.elapsed().as_secs_f64();
                let (key, mask) = app.t17.prefix.get();
                let mods = event.state()
                    & (gdk::ModifierType::CONTROL_MASK | gdk::ModifierType::MOD1_MASK);
                if *event.keyval().to_lower() == key && mods == mask {
                    owner.prefix_until.set(now + 1.5);
                } else if now < owner.prefix_until.get() {
                    owner.prefix_until.set(now + 0.6);
                    if let Some(source) = owner.prefix_timer.borrow_mut().take() {
                        source.remove();
                    }
                    let weak = Rc::downgrade(&app);
                    let d = Rc::downgrade(&owner);
                    *owner.prefix_timer.borrow_mut() = Some(glib::timeout_add_local_once(
                        Duration::from_millis(60),
                        move || {
                            if let (Some(app), Some(owner)) = (weak.upgrade(), d.upgrade()) {
                                owner.prefix_timer.borrow_mut().take();
                                app.pane_geo_soon(&owner);
                            }
                        },
                    ));
                }
            }
        }));
        let d = Rc::downgrade(&owner);
        term.widget().connect_destroy(move |_| {
            if let Some(owner) = d.upgrade() {
                owner.cancel();
            }
        });
        if let Some(old) = self
            .t17
            .boxes
            .borrow_mut()
            .insert(view_id.to_string(), owner.clone())
        {
            old.cancel();
        }
        owner
    }
    fn pane_current(&self, owner: &PaneOverlay) -> bool {
        !self.closed.load(Ordering::Acquire)
            && owner.scope.ticket().current()
            && !owner.term.cleanup_cancellation().load(Ordering::Acquire)
            && (self.auxiliary_current(owner)
                || self.terms.borrow().get(&owner.session).is_some_and(|t| {
                    Arc::ptr_eq(
                        &t.cleanup_cancellation(),
                        &owner.term.cleanup_cancellation(),
                    )
                }))
    }
    fn pane_visible(&self, owner: &PaneOverlay) -> bool {
        if !self.presence_visible.get() {
            return false;
        }
        if self.auxiliary_current(owner) {
            return self.auxiliary_visible(owner);
        }
        self.active_notebook()
            .current_page()
            .and_then(|i| self.active_notebook().nth_page(Some(i)))
            .is_some_and(|page| {
                page == owner.widget.clone().upcast::<gtk::Widget>()
                    || owner.widget.is_ancestor(&page)
            })
    }
    fn pane_focused(&self, owner: &PaneOverlay) -> bool {
        if self.auxiliary_current(owner) {
            self.auxiliary_focused(owner)
        } else {
            self.current_session().as_deref() == Some(owner.session.as_str())
        }
    }
    pub(super) fn refresh_visible_geometry(self: &Rc<Self>) {
        for owner in self.t17.boxes.borrow().values() {
            if self.pane_visible(owner) {
                self.pane_geo_soon(owner);
            }
        }
    }
    pub(super) fn refresh_pane_models(self: &Rc<Self>) {
        self.refresh_visible_geometry();
        if self.t17.models_busy.replace(true) {
            return;
        }
        let state = self.state.clone();
        let home = self.cfg.home().to_path_buf();
        let ticket = self.t17.scope.ticket();
        let weak = Rc::downgrade(self);
        self.jobs.spawn(
            move || {
                state
                    .read_pane_document("app-tab-models.json")
                    .map(|mut models| {
                        expect_models(&mut models, &home);
                        models
                    })
            },
            move |result| {
                let Some(app) = weak.upgrade().filter(|a| !a.closed.load(Ordering::Acquire)) else {
                    return;
                };
                app.t17.models_busy.set(false);
                if !ticket.current() {
                    return;
                }
                match result {
                    Ok(models) => {
                        *app.t17.models.borrow_mut() = models;
                        app.update_tab_model_labels();
                        for owner in app.t17.boxes.borrow().values() {
                            if app.pane_visible(owner) {
                                app.place_pane_pills(owner);
                            }
                        }
                    }
                    Err(error) => app.status.set_text(&format!("Pane models: {error:?}")),
                }
            },
        );
    }
    /// Each session's project look, every 30 s; icons only for keys not seen yet.
    fn refresh_project_icons(self: &Rc<Self>) {
        let now = glib::monotonic_time() as f64 / 1e6;
        if self.t17.looks_busy.get() || now - self.t17.looks_at.get() < 30.0 {
            return;
        }
        self.t17.looks_busy.set(true);
        self.t17.looks_at.set(now);
        let dash = self.dash.clone();
        let known: BTreeSet<String> = self.t17.icons.borrow().keys().cloned().collect();
        let weak = Rc::downgrade(self);
        self.jobs.spawn(
            move || {
                let looks = dash.get("/project-icons", Duration::from_secs(5)).ok()?;
                let mut keys: BTreeSet<String> = looks
                    .get("icons")
                    .and_then(Value::as_object)
                    .into_iter()
                    .flatten()
                    .filter_map(|(_, v)| v.get("k").and_then(Value::as_str).map(str::to_owned))
                    .collect();
                keys.retain(|k| !known.contains(k));
                let mut images = Vec::new();
                for key in keys {
                    if let Ok((200, got)) = dash.post("/project-icon", &json!({"k": key}), Duration::from_secs(5))
                        && let Some(src) = got.get("src").and_then(Value::as_str)
                    {
                        images.push((key, src.to_owned()));
                    }
                }
                Some((looks, images))
            },
            move |result| {
                let Some(app) = weak.upgrade().filter(|a| !a.closed.load(Ordering::Acquire)) else {
                    return;
                };
                app.t17.looks_busy.set(false);
                let Some((looks, images)) = result else { return };
                for (key, src) in images {
                    // «H · como Android»: the session's look says whether the icon
                    // fills its square or is a bare logo on its colour.
                    let look = looks
                        .get("icons")
                        .and_then(Value::as_object)
                        .and_then(|all| all.values().find(|v| v.get("k").and_then(Value::as_str) == Some(key.as_str())));
                    let full = look.and_then(|l| l.get("full")).and_then(Value::as_bool).unwrap_or(true);
                    let dark = look.and_then(|l| l.get("dark")).and_then(Value::as_bool).unwrap_or(false);
                    let color = look
                        .and_then(|l| l.get("tint").and_then(Value::as_str).filter(|c| c.len() == 7).or_else(|| l.get("mono").and_then(Value::as_str)))
                        .unwrap_or("#8B7CFF")
                        .to_owned();
                    if let Some(raw) = ui::icons::data_pixbuf(&src, 36)
                        && let Some(pixbuf) = ui::icons::shaped_pixbuf(&raw, 18, full, dark, &color)
                    {
                        app.t17.icons.borrow_mut().insert(key, pixbuf);
                    }
                }
                *app.t17.looks.borrow_mut() = looks;
                app.update_tab_model_labels();
                app.sidebar_refresh_feed();
            },
        );
    }

    /// The project's icon (or letters) and tint on each tab.
    fn paint_tab_project(&self, session: &str, tab: &ui::tab_label::TabLabel) {
        let looks = self.t17.looks.borrow();
        let Some(look) = looks.get("icons").and_then(|i| i.get(session)) else {
            return;
        };
        let s = |k: &str| look.get(k).and_then(Value::as_str).unwrap_or("");
        let key = s("k");
        // «Calma total»: in colour only on the open tab and while the session works.
        // The tab you are on (the one the session list marks as open).
        let open = self.feed_open().as_deref() == Some(session);
        let working = tab.look().class == Some("k5-work");
        let lively = open || working;
        // Each borrow ends before the next one: storing the letters square below
        // while a read was still open crashed the window («already borrowed»).
        let letters_key = format!("letters|{}|{}", s("letters"), s("mono"));
        let cached = {
            let icons = self.t17.icons.borrow();
            icons.get(key).or_else(|| icons.get(&letters_key)).cloned()
        };
        let pixbuf = cached.or_else(|| {
            let p = ui::icons::letters_pixbuf(s("letters"), s("mono"), 18)?;
            self.t17.icons.borrow_mut().insert(letters_key.clone(), p.clone());
            Some(p)
        });
        if let Some(pixbuf) = pixbuf {
            // The halo takes the project's colour (its icon's, or its letters').
            let c = if s("tint").len() == 7 { s("tint") } else { s("mono") };
            let part = |i: usize| c.get(i..i + 2).and_then(|h| u8::from_str_radix(h, 16).ok()).map_or(0.55, |v| f64::from(v) / 255.0);
            let rgb = (part(1), part(3), part(5));
            tab.set_project(&pixbuf, !lively, working, rgb);
            // F · the ring in the project's colour and «cuánto lleva» after it.
            let since = if working {
                self.feed.feed.borrow().as_ref().and_then(|f| f.sessions.get(session)).map_or(0., |e| e.work_since)
            } else {
                0.
            };
            tab.set_work(since, Some(rgb));
        }
        let on = looks.get("tint").and_then(Value::as_bool).unwrap_or(false);
        let tint = s("tint");
        let asking = tab.look().class == Some("k5-ask");
        let wanted = if on && lively && !asking && tint.len() == 7 && tint.starts_with('#') { tint.to_owned() } else { String::new() };
        let mut current = tab.tint.borrow_mut();
        if current.as_ref().map(|(c, _)| c.as_str()).unwrap_or("") != wanted {
            if let Some((_, old)) = current.take() {
                tab.item.style_context().remove_provider(&old);
            }
            if !wanted.is_empty() {
                let css = gtk::CssProvider::new();
                let (r, g, b) = (
                    u8::from_str_radix(&wanted[1..3], 16).unwrap_or(0),
                    u8::from_str_radix(&wanted[3..5], 16).unwrap_or(0),
                    u8::from_str_radix(&wanted[5..7], 16).unwrap_or(0),
                );
                let text = format!("* {{ background-color: rgba({r},{g},{b},0.16); box-shadow: inset 0 0 0 1px rgba({r},{g},{b},0.30); }}");
                if css.load_from_data(text.as_bytes()).is_ok() {
                    tab.item.style_context().add_provider(&css, gtk::STYLE_PROVIDER_PRIORITY_USER);
                    *current = Some((wanted, css));
                }
            }
        }
    }

    /// Each tab's account after its model, from `/session-feed` (`accountLabel` of
    /// its splits, in order, each name once; the tooltip has the full aliases).
    pub(super) fn update_tab_accounts(&self) {
        let feed = self.feed.feed.borrow();
        for (session, tab) in self.labels.borrow().iter().filter(|(key, _)| key.as_str() != "local") {
            let entry = feed.as_ref().and_then(|f| f.sessions.get(session.split(':').next().unwrap_or(session)));
            let (text, tip) = entry.map_or_else(Default::default, |e| crate::feed::tab_account(e, self.english.get()));
            tab.set_account(&text, &tip);
        }
    }
    pub(super) fn update_tab_model_labels(&self) {
        self.update_tab_accounts();
        let models = self.t17.models.borrow();
        for (session, tab) in self
            .labels
            .borrow()
            .iter()
            .filter(|(key, _)| key.as_str() != "local")
        {
            let panes = models
                .get(session.split(':').next().unwrap_or(session))
                .and_then(|m| m.get("panes"))
                .and_then(Value::as_array);
            let known = panes
                .into_iter()
                .flatten()
                .filter_map(|p| p.get("model").and_then(Value::as_str))
                .filter(|s| !s.is_empty())
                .collect::<Vec<_>>();
            let text = known.first().map_or_else(String::new, |first| {
                format!(
                    "{first}{}",
                    if known.len() > 1 {
                        format!(" +{}", known.len() - 1)
                    } else {
                        String::new()
                    }
                )
            });
            self.paint_tab_project(session.split(':').next().unwrap_or(session), tab);
            // The tool's logo before the model (the first pane with one).
            let agent = panes
                .into_iter()
                .flatten()
                .filter_map(|p| p.get("harness").and_then(Value::as_str))
                .find(|h| ui::icons::logo_svg(h).is_some())
                .unwrap_or("");
            for widget in tab.row.children() {
                if widget.style_context().has_class("tab-model")
                    && let Some(label) = widget.downcast_ref::<gtk::Label>()
                    && label.text() != text
                {
                    label.set_text(&text);
                }
                // The image's name remembers which logo it shows.
                // The tool, discreet: small, grey and faint before the model.
                if let Some(image) = widget.downcast_ref::<gtk::Image>()
                    && image != &tab.project
                {
                    let name = format!("logo-{agent}");
                    if image.widget_name() != name {
                        match ui::icons::logo_pixbuf(agent, 10, "#C9CDD6") {
                            Some(pixbuf) => {
                                pixbuf.saturate_and_pixelate(&pixbuf, 0.0, false);
                                image.set_from_pixbuf(Some(&pixbuf));
                                image.set_opacity(0.55);
                                image.show();
                            }
                            None => image.hide(),
                        }
                        image.set_widget_name(&name);
                    }
                }
            }
        }
    }
    pub(super) fn pane_geo_soon(self: &Rc<Self>, owner: &Rc<PaneOverlay>) {
        if !self.pane_current(owner) || !self.pane_visible(owner) || owner.timer.borrow().is_some()
        {
            return;
        }
        let weak = Rc::downgrade(self);
        let d = Rc::downgrade(owner);
        *owner.timer.borrow_mut() = Some(glib::timeout_add_local_once(
            Duration::from_millis(16),
            move || {
                if let (Some(app), Some(owner)) = (weak.upgrade(), d.upgrade()) {
                    owner.timer.borrow_mut().take();
                    let next = owner.gate.borrow_mut().request();
                    if let Some(ticket) = next {
                        app.request_pane_geometry(&owner, ticket);
                    }
                }
            },
        ));
    }
    fn request_pane_geometry(self: &Rc<Self>, owner: &Rc<PaneOverlay>, serial: u64) {
        if !self.pane_current(owner) || !self.pane_visible(owner) {
            owner.gate.borrow_mut().pause();
            return;
        }
        let session = owner.session.clone();
        let tmux = self.tmux.clone();
        let instance = owner.term.cleanup_cancellation();
        let ticket = owner.scope.ticket();
        let work_ticket = ticket.clone();
        let weak = Rc::downgrade(self);
        let d = Rc::downgrade(owner);
        self.jobs.spawn(
            move || {
                overlays::read_geometry_when(&tmux, &session, || {
                    work_ticket.current() && !instance.load(Ordering::Acquire)
                })
            },
            move |result| {
                let (Some(app), Some(owner)) = (weak.upgrade(), d.upgrade()) else {
                    return;
                };
                let (publish, next) = owner.gate.borrow_mut().finish(serial);
                if !ticket.current() || !app.pane_current(&owner) || !app.pane_visible(&owner) {
                    owner.gate.borrow_mut().pause();
                    return;
                }
                if publish {
                    match result {
                        Ok(panes) => {
                            *owner.panes.borrow_mut() = panes;
                            app.sync_pane_grips(&owner);
                            app.place_pane_pills(&owner);
                        }
                        Err(error) => {
                            app.status.set_text(&error);
                            owner.panes.borrow_mut().clear();
                            app.sync_pane_grips(&owner);
                            app.place_pane_pills(&owner);
                        }
                    }
                }
                if let Some(next) = next {
                    app.request_pane_geometry(&owner, next);
                }
            },
        );
    }
    fn place_pane_pills(self: &Rc<Self>, owner: &Rc<PaneOverlay>) {
        let models = self.t17.models.borrow();
        let info = models.get(owner.session.split(':').next().unwrap_or(&owner.session));
        let panes = info
            .and_then(|v| v.get("panes"))
            .and_then(Value::as_array)
            .cloned()
            .unwrap_or_default();
        let mut chips = String::new();
        let mut guards_sig = String::new();
        for pane in panes.iter().take(6) {
            let field = |k| pane.get(k).and_then(Value::as_str).unwrap_or_default();
            let pid = field("pane");
            if CHIP_HARNESSES.contains(&field("harness")) {
                self.want_chip(owner, pid, field("harness"), field("hAcct"), CHIP_FRESH_SECONDS);
                let key = chip_key(&owner.session, pid);
                if let Some((_, data)) = self.t17.chips.borrow().get(&key) {
                    chips.push_str(&chip_digest(data));
                }
            }
            if let Some(g) = self.pane_guard_health(&owner.session, pid) {
                guards_sig.push_str(&g.to_string());
            }
        }
        for rec in owner.panes.borrow().iter() {
            if overlays::is_shell(&rec.command)
                && let Some(g) = self.pane_guard_health(&owner.session, &rec.geometry.id)
            {
                guards_sig.push_str(&rec.geometry.id);
                guards_sig.push_str(&g.to_string());
            }
        }
        let theme = self.applied_theme.borrow();
        let values = theme.as_ref().map(|t| &t.values);
        let color = |key, fallback: &str| {
            values
                .and_then(|v| v.get(key))
                .and_then(Value::as_str)
                .unwrap_or(fallback)
                .to_string()
        };
        let fg = color("fg", "#ECECEC");
        let brand = color("brand", "#8B7CFF");
        let line = color("line", "#223044");
        let bg = color("bg", "#0A0D13");
        *owner.colors.borrow_mut() = (line, brand.clone(), bg);
        owner.reposition(self.pane_focused(owner));
        let geometry = owner
            .panes
            .borrow()
            .iter()
            .map(|p| (p.geometry.id.clone(), p.command.clone()))
            .collect::<Vec<_>>();
        let title = self
            .registry
            .borrow()
            .to_json()
            .get(&owner.session)
            .and_then(Value::as_str)
            .unwrap_or(&owner.session)
            .to_string();
        let split = owner.panes.borrow().len() > 1;
        let signature = format!(
            "{title}|{split}|{chips}|{guards_sig}|{}|{:?}|{fg}|{brand}",
            panes
                .iter()
                .take(6)
                .map(Value::to_string)
                .collect::<Vec<_>>()
                .join(","),
            geometry
        );
        if *owner.signature.borrow() == signature {
            self.place_pane_guards(owner, &title);
            return;
        }
        // Never destroy pill anchor widgets while a pane popover (chip or account) is open:
        // removing the anchor causes GTK3 to close the popover immediately.
        if self.has_open_pane_popover() {
            self.t17.pills_dirty.set(true);
            return;
        }
        *owner.signature.borrow_mut() = signature;
        // Take the list first: removing a widget re-enters `reposition`,
        // which borrows `pills` again (panic on account switch, 13-oct).
        let old = std::mem::take(&mut *owner.pills.borrow_mut());
        for pill in old {
            owner.widget.remove(&pill.widget);
        }
        owner.ai.borrow_mut().clear();
        owner.ai_frame.borrow_mut().clear();
        let mut placed = BTreeSet::new();
        for pane in panes.iter().take(6) {
            let id = pane.get("pane").and_then(Value::as_str).unwrap_or_default();
            let records = owner.panes.borrow();
            let Some(record) = records.iter().find(|r| r.geometry.id == id) else {
                continue;
            };
            if overlays::is_shell(&record.command) {
                continue;
            }
            drop(records);
            let Some(row) = owner.layout.borrow().rows.get(id).copied() else {
                continue;
            };
            let card = pane_card(pane, &title, &fg);
            if owner.session != "local" {
                let ai = gtk::Image::new();
                card.pack_start(&ai, false, false, 0);
                card.reorder_child(&ai, 0);
                owner.ai.borrow_mut().push(ai);
            }
            card.set_halign(gtk::Align::Start);
            card.set_valign(gtk::Align::Start);
            owner.widget.add_overlay(&card);
            owner.widget.set_overlay_pass_through(&card, true);
            card.show_all();
            // Natural width of the card's text, before reposition stretches it.
            let card_text = card.preferred_width().1;
            owner.pills.borrow_mut().push(PaneWidget {
                pane: id.into(),
                kind: "card",
                widget: card.upcast(),
                width: card_text,
            });
            let keys = gtk::Box::new(gtk::Orientation::Horizontal, 10);
            keys.style_context().add_class("pane-card-keys");
            let harness = pane
                .get("harness")
                .and_then(Value::as_str)
                .unwrap_or_default();
            let alias = pane
                .get("hAcct")
                .and_then(Value::as_str)
                .filter(|s| !s.is_empty() && *s != "unknown" && matches!(harness, "claude" | "codex" | "grok"));
            let summary = self
                .t17
                .chips
                .borrow()
                .get(&chip_key(&owner.session, id))
                .map(|(_, v)| v.clone())
                .filter(|v| v["ok"] == true);
            let guard = self.pane_guard_health(&owner.session, id);
            let button = chip_button(alias, summary.as_ref(), guard.as_ref(), self.english.get(), &fg);
            button.set_valign(gtk::Align::Center);
            let weak = Rc::downgrade(self);
            let d = Rc::downgrade(owner);
            let target = (id.to_string(), harness.to_string(), alias.unwrap_or_default().to_string());
            button.connect_clicked(move |b| {
                if let (Some(app), Some(owner)) = (weak.upgrade(), d.upgrade())
                    && app.pane_current(&owner)
                {
                    let g = app.pane_guard_health(&owner.session, &target.0);
                    app.chip_popover(b, &owner, &target.0, &target.1, &target.2, g.as_ref());
                }
            });
            keys.pack_start(&button, false, false, 0);
            if split {
                let close_btn = gtk::Button::new();
                let x_lbl = gtk::Label::new(Some("×"));
                x_lbl.set_widget_name("tier-FSD");
                close_btn.add(&x_lbl);
                close_btn.set_relief(gtk::ReliefStyle::None);
                close_btn.set_can_focus(false);
                close_btn.set_valign(gtk::Align::Center);
                close_btn.style_context().add_class("pane-split-close");
                close_btn.set_sensitive(self.writable());
                close_btn.set_tooltip_text(Some(if self.english.get() {
                    "Close this split pane"
                } else {
                    "Cerrar este split"
                }));
                let weak = Rc::downgrade(self);
                let d = Rc::downgrade(owner);
                let close_pane_id = id.to_string();
                close_btn.connect_clicked(move |_| {
                    if let (Some(app), Some(owner)) = (weak.upgrade(), d.upgrade())
                        && app.pane_current(&owner)
                    {
                        app.close_split(&owner.session, &close_pane_id);
                    }
                });
                keys.pack_start(&close_btn, false, false, 0);
            }
            keys.set_halign(gtk::Align::Start);
            keys.set_valign(gtk::Align::Start);
            owner.widget.add_overlay(&keys);
            keys.show_all();
            overlays::set_key_tier(keys.upcast_ref(), 'F');
            let width = keys.preferred_width().1;
            owner.pills.borrow_mut().push(PaneWidget {
                pane: id.into(),
                kind: "keys",
                widget: keys.upcast(),
                width,
            });
            placed.insert(id.to_string());
            let _ = row;
        }
        for record in owner.panes.borrow().iter() {
            if placed.contains(&record.geometry.id)
                || !overlays::is_shell(&record.command)
                || record.geometry.width < 24
            {
                continue;
            }
            let pill = gtk::Box::new(gtk::Orientation::Horizontal, 6);
            pill.style_context().add_class("pane-pill");
            pill.style_context().add_class("pp-shell");
            pill.set_halign(gtk::Align::Start);
            pill.set_valign(gtk::Align::Start);
            let button = gtk::Button::new();
            let contents = gtk::Box::new(gtk::Orientation::Horizontal, 6);
            contents.pack_start(&svg_image("layers", 13, &brand), false, false, 0);
            let label = gtk::Label::new(None);
            label.set_markup(&format!(
                "<span foreground=\"{fg}\" weight=\"bold\">{}</span>",
                if self.english.get() {
                    "Start AI here"
                } else {
                    "Iniciar IA aquí"
                }
            ));
            contents.pack_start(&label, false, false, 0);
            button.add(&contents);
            button.set_relief(gtk::ReliefStyle::None);
            button.style_context().add_class("pill-btn");
            button.set_sensitive(self.writable());
            button.set_tooltip_text(Some(if self.english.get() {
                "Pick CLI, engine and account: starts in THIS terminal (Ctrl+Shift+A)"
            } else {
                "Elige CLI, motor y cuenta: arranca en ESTA terminal (Ctrl+Shift+A)"
            }));
            let weak = Rc::downgrade(self);
            let d = Rc::downgrade(owner);
            let pane = record.geometry.id.clone();
            button.connect_clicked(move |_| {
                if let (Some(app), Some(owner)) = (weak.upgrade(), d.upgrade())
                    && app.pane_current(&owner)
                {
                    owner.term.widget().grab_focus();
                    app.start_ai_in_pane(&owner.session, &pane);
                }
            });
            pill.pack_start(&button, false, false, 0);
            owner.widget.add_overlay(&pill);
            pill.show_all();
            let shell_width = pill.preferred_width().1;
            owner.pills.borrow_mut().push(PaneWidget {
                pane: record.geometry.id.clone(),
                kind: "shell",
                widget: pill.upcast(),
                width: shell_width,
            });
            // Compact right-side unified 2B chip on shell panes as well.
            let shell_keys = gtk::Box::new(gtk::Orientation::Horizontal, 6);
            shell_keys.style_context().add_class("pane-card-keys");
            let guard = self.pane_guard_health(&owner.session, &record.geometry.id);
            let chip = chip_button(None, None, guard.as_ref(), self.english.get(), &fg);
            chip.set_valign(gtk::Align::Center);
            let weak = Rc::downgrade(self);
            let d = Rc::downgrade(owner);
            let pane_id = record.geometry.id.clone();
            chip.connect_clicked(move |b| {
                if let (Some(app), Some(owner)) = (weak.upgrade(), d.upgrade())
                    && app.pane_current(&owner)
                {
                    let g = app.pane_guard_health(&owner.session, &pane_id);
                    app.chip_popover(b, &owner, &pane_id, "", "", g.as_ref());
                }
            });
            shell_keys.pack_start(&chip, false, false, 0);
            if split {
                let close_btn = gtk::Button::new();
                let x_lbl = gtk::Label::new(Some("×"));
                x_lbl.set_widget_name("tier-FSD");
                close_btn.add(&x_lbl);
                close_btn.set_relief(gtk::ReliefStyle::None);
                close_btn.set_can_focus(false);
                close_btn.set_valign(gtk::Align::Center);
                close_btn.style_context().add_class("pane-split-close");
                close_btn.set_sensitive(self.writable());
                close_btn.set_tooltip_text(Some(if self.english.get() {
                    "Close this split pane"
                } else {
                    "Cerrar este split"
                }));
                let weak = Rc::downgrade(self);
                let d = Rc::downgrade(owner);
                let close_pane_id = record.geometry.id.clone();
                close_btn.connect_clicked(move |_| {
                    if let (Some(app), Some(owner)) = (weak.upgrade(), d.upgrade())
                        && app.pane_current(&owner)
                    {
                        app.close_split(&owner.session, &close_pane_id);
                    }
                });
                shell_keys.pack_start(&close_btn, false, false, 0);
            }
            shell_keys.set_halign(gtk::Align::Start);
            shell_keys.set_valign(gtk::Align::Start);
            owner.widget.add_overlay(&shell_keys);
            shell_keys.show_all();
            overlays::set_key_tier(shell_keys.upcast_ref(), 'F');
            let keys_width = shell_keys.preferred_width().1;
            owner.pills.borrow_mut().push(PaneWidget {
                pane: record.geometry.id.clone(),
                kind: "keys",
                widget: shell_keys.upcast(),
                width: keys_width,
            });
        }
        self.place_pane_guards(owner, &title);
        owner.reposition(self.pane_focused(owner));
    }
    pub(super) fn paint_pane_indicators(&self, seconds: f64) {
        if !self.presence_visible.get() {
            return;
        }
        for owner in self
            .t17
            .boxes
            .borrow()
            .values()
            .filter(|owner| self.pane_visible(owner))
        {
            let state = self
                .state_items
                .borrow()
                .get(&owner.session)
                .and_then(|v| v.get("status"))
                .and_then(Value::as_str)
                .unwrap_or_default()
                .to_string();
            owner.paint_ai(
                &state,
                if ui::header::animations_enabled() {
                    seconds
                } else {
                    0.0
                },
                self.english.get(),
            );
        }
    }
    fn sync_pane_grips(self: &Rc<Self>, owner: &Rc<PaneOverlay>) {
        let previous = owner
            .layout
            .borrow()
            .gutters
            .iter()
            .map(|g| (g.pane.clone(), g.orientation.clone()))
            .collect::<Vec<_>>();
        owner.reposition(self.pane_focused(owner));
        let gutters = owner.layout.borrow().gutters.clone();
        let next = gutters
            .iter()
            .map(|g| (g.pane.clone(), g.orientation.clone()))
            .collect::<Vec<_>>();
        if previous == next && owner.grips.borrow().len() == gutters.len() {
            return;
        }
        owner.drag.borrow_mut().take();
        owner.wanted.borrow_mut().take();
        owner.hot.set(None);
        let old = std::mem::take(&mut *owner.grips.borrow_mut());
        for grip in old {
            owner.widget.remove(&grip);
        }
        for (index, gutter) in gutters.iter().enumerate() {
            let grip = gtk::EventBox::new();
            grip.set_visible_window(false);
            grip.set_halign(gtk::Align::Start);
            grip.set_valign(gtk::Align::Start);
            grip.add_events(
                gdk::EventMask::BUTTON_PRESS_MASK
                    | gdk::EventMask::BUTTON_RELEASE_MASK
                    | gdk::EventMask::POINTER_MOTION_MASK
                    | gdk::EventMask::ENTER_NOTIFY_MASK
                    | gdk::EventMask::LEAVE_NOTIFY_MASK,
            );
            let d = Rc::downgrade(owner);
            grip.connect_enter_notify_event(move |w, _| {
                if let Some(owner) = d.upgrade() {
                    owner.hot.set(Some(index));
                    owner.cursor(w, "grab");
                    owner.widget.queue_draw();
                }
                glib::Propagation::Stop
            });
            let d = Rc::downgrade(owner);
            grip.connect_leave_notify_event(move |_, _| {
                if let Some(owner) = d.upgrade()
                    && owner.drag.borrow().is_none()
                {
                    owner.hot.set(None);
                    owner.widget.queue_draw();
                }
                glib::Propagation::Stop
            });
            let weak = Rc::downgrade(self);
            let d = Rc::downgrade(owner);
            let pane = gutter.pane.clone();
            let orientation = gutter.orientation.clone();
            grip.connect_button_press_event(move |w, event| {
                if event.button() != 1 {
                    return glib::Propagation::Proceed;
                }
                if let (Some(app), Some(owner)) = (weak.upgrade(), d.upgrade())
                    && app.writable()
                    && app.pane_current(&owner)
                {
                    let panes = owner.geometries();
                    let neighbor =
                        overlays::gutter_neighbor(&panes, &pane, &orientation).map(str::to_string);
                    if event.event_type() == gdk::EventType::DoubleButtonPress {
                        owner.drag.borrow_mut().take();
                        if let Some(size) = overlays::gutter_half(&panes, &pane, &orientation) {
                            *owner.wanted.borrow_mut() = Some(ResizeWish {
                                pane: pane.clone(),
                                orientation: orientation.clone(),
                                neighbor,
                                size,
                            });
                            app.send_gutter_resize(&owner);
                        }
                    } else if event.event_type() == gdk::EventType::ButtonPress {
                        owner.sent.borrow_mut().take();
                        *owner.drag.borrow_mut() = Some(Drag {
                            pane: pane.clone(),
                            orientation: orientation.clone(),
                            neighbor,
                        });
                        owner.cursor(w, "grabbing");
                    }
                    owner.hot.set(Some(index));
                    owner.widget.queue_draw();
                }
                glib::Propagation::Stop
            });
            let weak = Rc::downgrade(self);
            let d = Rc::downgrade(owner);
            grip.connect_motion_notify_event(move |w, event| {
                if let (Some(app), Some(owner)) = (weak.upgrade(), d.upgrade())
                    && let Some(drag) = owner.drag.borrow().clone()
                {
                    let geom = owner.term.cell_geometry();
                    let (x, y) = event.position();
                    let x = f64::from(w.margin_start()) + x - geom.origin_x;
                    let y = f64::from(w.margin_top()) + y - geom.origin_y;
                    if geom.cell_w >= 4.0 && geom.cell_h >= 6.0 {
                        let cell = if drag.orientation == "v" {
                            (x / geom.cell_w).floor()
                        } else {
                            (y / geom.cell_h).floor()
                        };
                        if let Some(size) = overlays::gutter_target(
                            &owner.geometries(),
                            &drag.pane,
                            &drag.orientation,
                            cell,
                        )
                        .and_then(|v| v.as_f64())
                        {
                            *owner.wanted.borrow_mut() = Some(ResizeWish {
                                pane: drag.pane,
                                orientation: drag.orientation,
                                neighbor: drag.neighbor,
                                size: size as u16,
                            });
                            // Only a guide moves while dragging: every tmux
                            // resize makes each program redraw its whole pane,
                            // so the size is applied once, on release.
                            let _ = &app;
                            owner.widget.queue_draw();
                        }
                    }
                }
                glib::Propagation::Stop
            });
            let weak = Rc::downgrade(self);
            let d = Rc::downgrade(owner);
            grip.connect_button_release_event(move |w, event| {
                if event.button() != 1 {
                    return glib::Propagation::Proceed;
                }
                if let (Some(app), Some(owner)) = (weak.upgrade(), d.upgrade()) {
                    owner.drag.borrow_mut().take();
                    app.send_gutter_resize(&owner);
                    owner.cursor(w, "grab");
                    let (x, y) = event.position();
                    owner.hot.set(
                        (x >= 0.0
                            && y >= 0.0
                            && x < f64::from(w.allocated_width())
                            && y < f64::from(w.allocated_height()))
                        .then_some(index),
                    );
                    owner.widget.queue_draw();
                }
                glib::Propagation::Stop
            });
            owner.widget.add_overlay(&grip);
            grip.show();
            owner.grips.borrow_mut().push(grip);
        }
        owner.reposition(self.pane_focused(owner));
    }
    fn send_gutter_resize(self: &Rc<Self>, owner: &Rc<PaneOverlay>) {
        if !self.writable() || !self.pane_current(owner) || owner.resize_busy.get() {
            return;
        }
        let Some(wish) = owner
            .wanted
            .borrow()
            .clone()
            .filter(|wish| Some(wish) != owner.sent.borrow().as_ref())
        else {
            return;
        };
        let Some(neighbor) = wish.neighbor.clone() else {
            return;
        };
        owner.resize_busy.set(true);
        *owner.sent.borrow_mut() = Some(wish.clone());
        let ticket = owner.scope.ticket();
        let work_ticket = ticket.clone();
        let instance = owner.term.cleanup_cancellation();
        let tmux = self.tmux.clone();
        let session = owner.session.clone();
        let weak = Rc::downgrade(self);
        let d = Rc::downgrade(owner);
        self.jobs.spawn(
            move || {
                overlays::resize_neighbor_when(
                    &tmux,
                    &session,
                    &wish.pane,
                    &wish.orientation,
                    &neighbor,
                    wish.size,
                    || work_ticket.current() && !instance.load(Ordering::Acquire),
                )
            },
            move |result| {
                let (Some(app), Some(owner)) = (weak.upgrade(), d.upgrade()) else {
                    return;
                };
                owner.resize_busy.set(false);
                if !ticket.current() || !app.pane_current(&owner) {
                    return;
                }
                if let Err(error) = result {
                    app.status.set_text(&error);
                    owner.wanted.borrow_mut().take();
                }
                app.pane_geo_soon(&owner);
                app.send_gutter_resize(&owner);
            },
        );
    }
}
fn svg_image(name: &str, size: i32, color: &str) -> gtk::Widget {
    let svg = match name {
        "layers" => include_str!("../../../../dash/icons/layers.svg"),
        "user" => include_str!("../../../../dash/icons/user.svg"),
        "ia-spark" => include_str!("../../../../dash/icons/ia-spark.svg"),
        "anthropic" => include_str!("../../../../dash/icons/anthropic.svg"),
        "openai" => include_str!("../../../../dash/icons/openai.svg"),
        "grok" => include_str!("../../../../dash/icons/grok.svg"),
        "omp" => include_str!("../../../../dash/icons/omp.svg"),
        "muse" => include_str!("../../../../dash/icons/muse.svg"),
        "check" => include_str!("../../../../dash/icons/check.svg"),
        "shield-ok" => "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 24 24\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"2.3\" stroke-linecap=\"round\" stroke-linejoin=\"round\"><path d=\"M12 3 4 6v6c0 5 3.4 8.7 8 10 4.6-1.3 8-5 8-10V6l-8-3Z\"/><path d=\"m9 12 2 2 4-4\"/></svg>",
        "shield-warn" => "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 24 24\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"2.3\" stroke-linecap=\"round\" stroke-linejoin=\"round\"><path d=\"M12 3 4 6v6c0 5 3.4 8.7 8 10 4.6-1.3 8-5 8-10V6l-8-3Z\"/><path d=\"M12 9v4\"/><path d=\"M12 16h.01\"/></svg>",
        "shield-danger" => "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 24 24\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"2.3\" stroke-linecap=\"round\" stroke-linejoin=\"round\"><path d=\"M12 3 4 6v6c0 5 3.4 8.7 8 10 4.6-1.3 8-5 8-10V6l-8-3Z\"/><path d=\"m9.5 9.5 5 5\"/><path d=\"m14.5 9.5-5 5\"/></svg>",
        "guard-warn" => "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 24 24\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"2.2\" stroke-linecap=\"round\" stroke-linejoin=\"round\"><path d=\"M10.29 3.86 1.82 18a2 2 0 0 0 1.71 3h16.94a2 2 0 0 0 1.71-3L13.71 3.86a2 2 0 0 0-3.42 0z\"/><line x1=\"12\" y1=\"9\" x2=\"12\" y2=\"13\"/><line x1=\"12\" y1=\"17\" x2=\"12.01\" y2=\"17\"/></svg>",
        "guard-danger" => "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 24 24\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"2.2\" stroke-linecap=\"round\" stroke-linejoin=\"round\"><circle cx=\"12\" cy=\"12\" r=\"10\"/><line x1=\"12\" y1=\"8\" x2=\"12\" y2=\"12\"/><line x1=\"12\" y1=\"16\" x2=\"12.01\" y2=\"16\"/></svg>",
        _ => return gtk::Label::new(Some("⬤")).upcast(),
    };
    if let Ok(loader) = gdk_pixbuf::PixbufLoader::with_type("svg") {
        loader.set_size(size, size);
        if loader
            .write(svg.replace("currentColor", color).as_bytes())
            .is_ok()
            && loader.close().is_ok()
        {
            return gtk::Image::from_pixbuf(loader.pixbuf().as_ref()).upcast();
        }
    }
    gtk::Label::new(Some("⬤")).upcast()
}

/// Pure presentation spec for the unified 2B right-chip guard segment (zero emojis).
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct GuardBadgeSpec {
    pub css_class: &'static str,
    pub icon_name: &'static str,
    pub color: &'static str,
    pub border_rgba: &'static str,
    pub bg_rgba: &'static str,
    pub label: String,
    pub tokens: u64,
    pub sleep_active: bool,
    pub hub_active: bool,
    pub tooltip: String,
}

pub(super) fn guard_badge_spec(guard: Option<&Value>, en: bool) -> GuardBadgeSpec {
    let status = guard
        .and_then(|g| g.get("status"))
        .and_then(Value::as_str)
        .unwrap_or("ok");
    let sleep_active = guard
        .and_then(|g| g.get("sleepActive"))
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let tokens = guard
        .and_then(|g| g.get("tokens"))
        .and_then(Value::as_u64)
        .unwrap_or(0);
    let hub_active = guard
        .and_then(|g| g.get("hubActive"))
        .and_then(Value::as_bool)
        .unwrap_or(true);
    let tok_k = tokens / 1_000;
    // Compact 2B right-chip label: "sleep", "42k", "148k", "218k", or "OK".
    let label = if sleep_active {
        "sleep".to_owned()
    } else if tokens >= 1_000 {
        format!("{tok_k}k")
    } else {
        "OK".to_owned()
    };
    let effective_status = if sleep_active || status == "danger" {
        "danger"
    } else if status == "warn" {
        "warn"
    } else {
        "ok"
    };
    let (css_class, icon_name, color, border_rgba, bg_rgba) = match effective_status {
        "danger" => (
            "guard-danger",
            "shield-danger",
            "#f85149",
            "rgba(248,81,73,0.62)",
            "rgba(248,81,73,0.14)",
        ),
        "warn" => (
            "guard-warn",
            "shield-warn",
            "#fbbf24",
            "rgba(251,191,36,0.55)",
            "rgba(251,191,36,0.10)",
        ),
        _ => (
            "guard-ok",
            "shield-ok",
            "#3fb950",
            "rgba(63,185,80,0.46)",
            "rgba(20,24,35,0.85)",
        ),
    };
    let tooltip = if sleep_active {
        if en {
            "Guard alert · active sleep process detected in this terminal".to_owned()
        } else {
            "Alerta Guard · proceso sleep detectado en esta terminal".to_owned()
        }
    } else if effective_status == "danger" {
        if en {
            format!("Guard alert · critical context ({tok_k}k tok) · run Handoff")
        } else {
            format!("Alerta Guard · contexto crítico ({tok_k}k tok) · haz Handoff")
        }
    } else if effective_status == "warn" {
        if en {
            format!("Guard active · high context ({tok_k}k tok) · plan Handoff before 200k")
        } else {
            format!("Guard activo · contexto alto ({tok_k}k tok) · haz Handoff antes de 200k")
        }
    } else if tokens >= 1_000 {
        if en {
            format!("Guard active · no sleep · {tok_k}k tok")
        } else {
            format!("Guard activo · sin sleep · {tok_k}k tok")
        }
    } else if en {
        "Guard active · no sleep".to_owned()
    } else {
        "Guard activo · sin sleep".to_owned()
    };
    GuardBadgeSpec {
        css_class,
        icon_name,
        color,
        border_rgba,
        bg_rgba,
        label,
        tokens,
        sleep_active,
        hub_active,
        tooltip,
    }
}

/// A pane header as the app draws it, `width` px wide, for the `header_shot` bench:
/// the same card, the same buttons and the same fitting as `place_pane_pills`.
pub fn header_preview(pane: &Value, title: &str, account: &str, summary: Option<&Value>, width: i32) -> gtk::Widget {
    let fg = "#ECECEC";
    let area = gtk::Overlay::new();
    let floor = gtk::Box::new(gtk::Orientation::Horizontal, 0);
    floor.set_size_request(width, 34);
    area.add(&floor);
    let card = pane_card(pane, title, fg);
    card.set_halign(gtk::Align::Start);
    card.set_valign(gtk::Align::Start);
    card.show_all();
    let card_text = card.preferred_width().1;
    card.set_size_request(width, 30);
    area.add_overlay(&card);
    let keys = gtk::Box::new(gtk::Orientation::Horizontal, 10);
    keys.style_context().add_class("pane-card-keys");
    keys.pack_start(
        &chip_button(Some(account), summary, pane.get("guardHealth"), false, fg),
        false,
        false,
        0,
    );
    keys.set_halign(gtk::Align::Start);
    keys.set_valign(gtk::Align::Start);
    keys.show_all();
    overlays::set_key_tier(keys.upcast_ref(), 'F');
    let full = keys.preferred_width().1;
    area.add_overlay(&keys);
    match overlays::fit_keys(keys.upcast_ref(), width, card_text, full) {
        Some(used) => {
            keys.set_margin_start((width - used - 8).max(0));
            keys.set_margin_top(4);
        }
        None => keys.hide(),
    }
    area.upcast()
}
fn pane_card(p: &Value, title: &str, fg: &str) -> gtk::Box {
    let text = |name| p.get(name).and_then(Value::as_str).unwrap_or_default();
    let harness = if text("harness").is_empty() {
        "?"
    } else {
        text("harness")
    };
    let motor = if text("motor").is_empty() {
        "?"
    } else {
        text("motor")
    };
    let state = if text("state").is_empty() {
        "detecting"
    } else {
        text("state")
    };
    let known = matches!(
        motor,
        "claude" | "codex" | "grok" | "opencode" | "gemini" | "acp" | "agy" | "omp" | "muse"
    );
    let card = gtk::Box::new(gtk::Orientation::Horizontal, 8);
    for class in [
        "pane-pill",
        "pane-card",
        &format!("pp-{}", if known { motor } else { "x" }),
    ] {
        card.style_context().add_class(class);
    }
    card.set_valign(gtk::Align::Start);
    let name = gtk::Label::new(None);
    name.set_markup(&format!(
        "<span foreground=\"{fg}\" weight=\"bold\">{}</span>",
        glib::markup_escape_text(title)
    ));
    name.set_ellipsize(pango::EllipsizeMode::End);
    name.set_max_width_chars(18);
    card.pack_start(&name, false, false, 0);
    let sep = gtk::Separator::new(gtk::Orientation::Vertical);
    sep.set_valign(gtk::Align::Center);
    card.pack_start(&sep, false, false, 0);
    if motor != harness
        && let Some(icon) = match harness {
            "claude" => Some("anthropic"),
            "codex" => Some("openai"),
            "grok" => Some("grok"),
            "acp" | "opencode" => Some("layers"),
            "agy" => Some("gemini"),
            "omp" => Some("omp"),
            "muse" => Some("muse"),
            _ => None,
        }
    {
        card.pack_start(&svg_image(icon, 12, "#8A8F98"), false, false, 0);
    }
    let (letter, color) = match motor {
        "claude" => ("A".to_string(), "#d97757"),
        "codex" => ("O".into(), "#10a37f"),
        "grok" => ("G".into(), "#fb923c"),
        "opencode" => ("OC".into(), "#f0abfc"),
        "gemini" => ("G".into(), "#4285f4"),
        "agy" => ("AG".into(), "#93c5fd"),
        "omp" => ("π".into(), "#c4b5fd"),
        "muse" => ("M".into(), "#4f8cff"),
        "acp" => ("AC".into(), "#67e8f9"),
        _ => (
            motor.chars().take(2).collect::<String>().to_uppercase(),
            "#56627a",
        ),
    };
    let badge = gtk::EventBox::new();
    badge.style_context().add_class("pp-logo");
    badge
        .style_context()
        .add_class(&format!("pp-logo-{}", if known { motor } else { "x" }));
    let provider = gtk::CssProvider::new();
    if provider
        .load_from_data(format!(".pp-logo{{background-color:{color};}}").as_bytes())
        .is_ok()
    {
        badge
            .style_context()
            .add_provider(&provider, gtk::STYLE_PROVIDER_PRIORITY_APPLICATION);
    }
    let glyph = gtk::Label::new(Some(&letter));
    glyph.style_context().add_class("pp-logo-glyph");
    glyph.set_halign(gtk::Align::Center);
    glyph.set_valign(gtk::Align::Center);
    badge.add(&glyph);
    badge.set_valign(gtk::Align::Center);
    card.pack_start(&badge, false, false, 0);
    let model = gtk::Label::new(None);
    let esc = glib::markup_escape_text;
    model.set_markup(&match state {"changing"=>format!("<span foreground=\"{fg}\" weight=\"bold\">{}</span>",esc(&format!("→ {}",if text("target").is_empty(){"…"}else{text("target")}))),"verified"=>format!("<span foreground=\"{fg}\" weight=\"bold\" font_family=\"Ubuntu Sans Mono\">{}</span>{}",esc(text("model")),if text("effort").is_empty(){String::new()}else{format!("<span foreground=\"#8A8F98\"> {}</span>",esc(text("effort")))}),_ if !text("expected").is_empty()=>format!("<span foreground=\"#8A8F98\" font_family=\"Ubuntu Sans Mono\">{}</span>",esc(text("expected"))),_=>"<span foreground=\"#8A8F98\">…</span>".into()});
    card.pack_start(&model, false, false, 0);
    let (state_color, symbol) = match state {
        "verified" => ("#4ADE80", "✓"),
        "changing" => ("#FBBF24", "⟳"),
        _ => ("#9CA3AF", "◌"),
    };
    let label = gtk::Label::new(None);
    label.set_markup(&format!(
        "<span foreground=\"{state_color}\" weight=\"bold\">{symbol}</span>"
    ));
    card.pack_start(&label, false, false, 0);
    let mut tooltip = format!(
        "{harness} → {motor} · {}",
        if text("model").is_empty() {
            "?"
        } else {
            text("model")
        }
    );
    for field in ["effort", "tierSym"] {
        if !text(field).is_empty() {
            tooltip.push_str(&format!(" · {}", text(field)));
        }
    }
    let ha = text("hAcct");
    let ma = text("mAcct");
    if !ha.is_empty() && ha != "unknown" {
        tooltip.push_str(&format!(
            " · cuenta {ha}{}",
            if ma.is_empty() || ma == "unknown" || ma == ha {
                String::new()
            } else {
                format!("→{ma}")
            }
        ));
    }
    if !text("pane").is_empty() {
        tooltip.push_str(&format!(" · pane {}", text("pane")));
    }
    tooltip.push_str(match state {
        "verified" => " · verificado en el proceso vivo",
        "changing" => " · cambio de motor en curso",
        "detecting" if !text("expected").is_empty() => {
            " · modelo con el que la cuenta abre sesiones; se confirma con la primera respuesta"
        }
        "detecting" => " · detectando, aun sin confirmar",
        _ => "",
    });
    card.set_tooltip_text(Some(&tooltip));
    card
}
/// A Claude pane that has not answered yet gets `expected`: the model its
/// account starts new sessions with. The header shows it as not confirmed
/// instead of an empty label.
fn expect_models(models: &mut Value, home: &std::path::Path) {
    let mut defaults = BTreeMap::<String, String>::new();
    let panes = models
        .as_object_mut()
        .into_iter()
        .flat_map(|sessions| sessions.values_mut())
        .filter_map(|session| session.get_mut("panes").and_then(Value::as_array_mut))
        .flatten();
    for pane in panes {
        let field = |name: &str| pane.get(name).and_then(Value::as_str).unwrap_or("");
        if field("state") != "detecting" || field("harness") != "claude" {
            continue;
        }
        let account = field("hAcct").to_owned();
        let expected = defaults
            .entry(account)
            .or_insert_with_key(|account| account_default_model(home, account))
            .clone();
        if !expected.is_empty()
            && let Some(pane) = pane.as_object_mut()
        {
            pane.insert("expected".into(), json!(expected));
        }
    }
}
/// The `model` of the account's Claude Code settings, shortened like the
/// confirmed labels (`claude-opus-5-5[1m]` reads `opus-5-5`).
fn account_default_model(home: &std::path::Path, account: &str) -> String {
    let dir = match account {
        "main" => home.join(".claude"),
        "" | "unknown" | "." | ".." => return String::new(),
        name if name.contains('/') => return String::new(),
        name => home.join(".claude-accounts").join(name),
    };
    std::fs::read(dir.join("settings.json"))
        .ok()
        .and_then(|bytes| serde_json::from_slice::<Value>(&bytes).ok())
        .and_then(|settings| {
            let model = settings.get("model")?.as_str()?;
            Some(model.split('[').next()?.trim().replace("claude-", ""))
        })
        .unwrap_or_default()
}
/// CLIs whose panes get the header chip.
pub(super) const CHIP_HARNESSES: &[&str] = &["claude", "codex", "grok", "opencode", "agy", "omp", "muse"];
/// How long a chip summary stays fresh before the header asks the dashboard again. Each
/// answer costs the dashboard seconds of work, so the list asks again when opened instead.
pub(super) const CHIP_FRESH_SECONDS: f64 = 600.0;
/// Opening the list refreshes a summary older than this.
const CHIP_OPEN_FRESH_SECONDS: f64 = 60.0;
pub(super) fn chip_key(session: &str, pane: &str) -> String {
    format!("{session}|{pane}")
}
fn now_seconds() -> f64 {
    glib::monotonic_time() as f64 / 1e6
}
/// What the chip draws from a summary: a new answer rebuilds the header only when it changes.
fn chip_digest(data: &Value) -> String {
    format!(
        "{}/{}/{}/{}",
        data["mcps"]["on"],
        data["mcps"]["total"],
        data["mcps"]["down"].as_array().map_or(0, Vec::len),
        data["skills"]["on"]
    )
}
/// The unified 2B header chip: left guard segment (shield SVG + 42k/sleep/OK)
/// separated by a subtle 1px vertical divider from account + MCP + skills.
/// Each part is named after the widths it shows at (`F` wide, `S` short, `D` dot) for `fit_keys`.
pub(super) fn chip_button(
    alias: Option<&str>,
    summary: Option<&Value>,
    guard: Option<&Value>,
    english: bool,
    fg: &str,
) -> gtk::Button {
    let spec = guard_badge_spec(guard, english);
    let button = gtk::Button::new();
    let content = gtk::Box::new(gtk::Orientation::Horizontal, 5);
    let part = |widget: gtk::Widget, tiers: &str| {
        widget.set_widget_name(&format!("tier-{tiers}"));
        content.pack_start(&widget, false, false, 0);
    };
    let label = |markup: &str| {
        let l = gtk::Label::new(None);
        l.set_markup(markup);
        l.upcast::<gtk::Widget>()
    };
    let esc = |t: &str| glib::markup_escape_text(t).to_string();
    let dim = "#8A8F98";

    // Left segment: shield SVG + compact guard value (42k / sleep / OK).
    part(svg_image(spec.icon_name, 12, spec.color), "FSD");
    part(
        label(&format!(
            "<span font_family=\"Ubuntu Sans Mono\" foreground=\"{}\" weight=\"bold\">{}</span>",
            spec.color,
            esc(&spec.label)
        )),
        "FS",
    );

    let is_shell = alias.is_none() && summary.is_none();

    // Subtle 1px vertical divider between guard segment and account/MCP/skills.
    let vsep = gtk::Box::new(gtk::Orientation::Vertical, 0);
    vsep.set_size_request(1, 12);
    vsep.set_valign(gtk::Align::Center);
    vsep.set_margin_start(2);
    vsep.set_margin_end(2);
    vsep.style_context().add_class("chip-vsep");
    part(vsep.upcast(), if is_shell { "F" } else { "FS" });

    let mut tip = spec.tooltip.clone();
    if let Some(alias) = alias {
        part(svg_image("user", 12, fg), "F");
        part(label(&format!("<span foreground=\"{fg}\">{}</span>", esc(alias))), "F");
        let initial = alias.chars().next().map(|c| c.to_uppercase().to_string()).unwrap_or_default();
        let avatar = label(&format!("<span foreground=\"#CFC7FF\" weight=\"bold\">{}</span>", esc(&initial)));
        avatar.style_context().add_class("chip-av");
        part(avatar, "S");
        tip.push_str(&format!(" · {}: {alias}", if english { "Account" } else { "Cuenta" }));
    } else if !is_shell {
        part(svg_image("ia-spark", 12, fg), "FS");
    } else {
        part(
            label(&format!(
                "<span foreground=\"{dim}\">{}</span>",
                if english { "Shell" } else { "Terminal" }
            )),
            "F",
        );
    }

    let mono = |t: String| format!("<span font_family=\"Ubuntu Sans Mono\" foreground=\"{fg}\">{t}</span>");
    let sep = format!("<span foreground=\"{dim}\">·</span>");
    match summary {
        Some(data) => {
            let count = |v: &Value| v.as_u64().unwrap_or(0);
            let (on, total) = (count(&data["mcps"]["on"]), count(&data["mcps"]["total"]));
            let skills = count(&data["skills"]["on"]);
            let down = data["mcps"]["down"].as_array().map_or(0, Vec::len);
            part(
                label(&format!(
                    "{sep} {} MCP {sep} {} sk",
                    mono(format!("{on}/{total}")),
                    mono(skills.to_string())
                )),
                "F",
            );
            part(label(&mono(format!("{on}/{total}"))), "S");
            if down > 0 {
                part(
                    label(&format!("<span foreground=\"#f85149\" weight=\"bold\">!{down}</span>")),
                    "FSD",
                );
            }
            tip.push_str(&format!(" · {on}/{total} MCP · {skills} skills"));
            if down > 0 {
                tip.push_str(&if english {
                    format!(" · {down} not connected")
                } else {
                    format!(" · {down} sin conectar")
                });
            }
        }
        None if !is_shell => {
            part(label(&format!("{sep} <span foreground=\"{dim}\">MCPs · Skills</span>")), "F");
        }
        None => {}
    }

    button.add(&content);
    button.set_relief(gtk::ReliefStyle::None);
    button.style_context().add_class("pill-btn");
    button.style_context().add_class("pane-chip");
    button.style_context().add_class(spec.css_class);
    // Tinted 2B pill border + subtle background matching guard status (overrides button themes).
    let flat = gtk::CssProvider::new();
    let css = format!(
        "button{{border:1px solid {bd};box-shadow:none;outline:none;background-color:{bg};background-image:none;min-height:18px;padding:1px 9px 1px 7px;border-radius:999px;}}button:hover{{background-color:rgba(139,124,255,0.16);border-color:#8b7cff;}}",
        bd = spec.border_rgba,
        bg = spec.bg_rgba,
    );
    if flat.load_from_data(css.as_bytes()).is_ok() {
        button
            .style_context()
            .add_provider(&flat, gtk::STYLE_PROVIDER_PRIORITY_USER);
    }
    button.set_tooltip_text(Some(&tip));
    button
}
impl App {
    /// Asks the dashboard for a pane's chip summary when it has none or it went stale.
    pub(super) fn want_chip(self: &Rc<Self>, owner: &Rc<PaneOverlay>, pane: &str, harness: &str, account: &str, fresh: f64) {
        let key = chip_key(&owner.session, pane);
        let now = now_seconds();
        if self
            .t17
            .chips
            .borrow()
            .get(&key)
            .is_some_and(|(at, _)| now - at < fresh)
            || !self.t17.chips_busy.borrow_mut().insert(key.clone())
        {
            return;
        }
        let path = format!(
            "/pane-extensions?session={}&pane={}&harness={}&account={}&summary=1",
            ui::webview::encode_query(&owner.session),
            ui::webview::encode_query(pane),
            ui::webview::encode_query(harness),
            ui::webview::encode_query(account)
        );
        let client = self.dash.isolated();
        let weak = Rc::downgrade(self);
        let d = Rc::downgrade(owner);
        self.jobs.spawn(
            move || client.get(&path, Duration::from_secs(20)).ok(),
            move |result| {
                let Some(app) = weak.upgrade().filter(|a| !a.closed.load(Ordering::Acquire)) else {
                    return;
                };
                app.t17.chips_busy.borrow_mut().remove(&key);
                let data = result.unwrap_or(Value::Null);
                let changed = app
                    .t17
                    .chips
                    .borrow()
                    .get(&key)
                    .is_none_or(|(_, old)| chip_digest(old) != chip_digest(&data));
                app.t17.chips.borrow_mut().insert(key.clone(), (now_seconds(), data.clone()));
                // If the chip popover is currently open for this pane, populate it live in-place!
                let live_cb = app.t17.chip_refresh.borrow();
                if let Some((open_key, refresh)) = live_cb.as_ref()
                    && *open_key == key
                {
                    refresh(&data);
                }
                drop(live_cb);
                // A rebuild would take the open list's anchor away; flush_dirty_pills runs on close.
                if changed && let Some(owner) = d.upgrade() && app.pane_visible(&owner) {
                    if app.has_open_pane_popover() {
                        app.t17.pills_dirty.set(true);
                    } else {
                        app.place_pane_pills(&owner);
                    }
                }
            },
        );
    }
    /// The chip's list: Guard · Cuenta · MCPs · Skills, built from live guard health
    /// and the cached extension summary.
    pub(super) fn chip_popover(
        self: &Rc<Self>,
        chip: &gtk::Button,
        owner: &Rc<PaneOverlay>,
        pane: &str,
        harness: &str,
        alias: &str,
        guard: Option<&Value>,
    ) {
        if let Some(old) = self.t17.chip_open.borrow_mut().take() {
            old.popdown();
        }
        // The chip updates after the list closes: a rebuild would take its anchor away.
        if !harness.is_empty() {
            self.want_chip(owner, pane, harness, alias, CHIP_OPEN_FRESH_SECONDS);
        }
        let en = self.english.get();
        let spec = guard_badge_spec(guard, en);
        let data = self
            .t17
            .chips
            .borrow()
            .get(&chip_key(&owner.session, pane))
            .map(|(_, v)| v.clone())
            .filter(|v| v["ok"] == true);
        let pop = gtk::Popover::new(Some(chip));
        pop.set_position(gtk::PositionType::Bottom);
        pop.set_constrain_to(gtk::PopoverConstraint::Window);
        pop.set_modal(true);
        pop.style_context().add_class("acct-pop");
        pop.style_context().add_class("chip-pop");
        let outer = gtk::Box::new(gtk::Orientation::Vertical, 6);
        outer.set_margin_top(12);
        outer.set_margin_bottom(12);
        outer.set_margin_start(12);
        outer.set_margin_end(12);
        let stack = gtk::Stack::new();
        // Every tab the same height: switching tabs never moves or flips the list.
        stack.set_vhomogeneous(true);
        stack.set_size_request(356, -1);
        let switcher = gtk::StackSwitcher::new();
        switcher.set_stack(Some(&stack));
        switcher.set_homogeneous(true);
        // Separate tabs with air between them, not GTK's joined "linked" buttons.
        switcher.style_context().remove_class("linked");
        switcher.set_spacing(6);
        switcher.set_margin_bottom(6);
        outer.pack_start(&switcher, false, false, 0);
        outer.pack_start(&stack, false, false, 0);
        let title = |t: &str| {
            let l = gtk::Label::new(Some(t));
            l.style_context().add_class("acct-title");
            l.set_halign(gtk::Align::Start);
            l
        };
        let note = |t: &str| {
            let l = gtk::Label::new(Some(t));
            l.style_context().add_class("acct-note");
            l.set_xalign(0.0);
            l.set_line_wrap(true);
            l.set_max_width_chars(42);
            l
        };
        let row = |color: &str, name: &str, right: &str, bad: bool| {
            let r = gtk::Box::new(gtk::Orientation::Horizontal, 8);
            r.style_context().add_class("chip-row");
            let dot = gtk::Label::new(None);
            dot.set_markup(&format!("<span foreground=\"{color}\">●</span>"));
            r.pack_start(&dot, false, false, 0);
            let n = gtk::Label::new(Some(name));
            n.style_context().add_class("chip-name");
            n.set_xalign(0.0);
            n.set_ellipsize(pango::EllipsizeMode::End);
            r.pack_start(&n, true, true, 0);
            let side = gtk::Label::new(Some(right));
            side.style_context().add_class(if bad { "chip-bad" } else { "acct-dim" });
            r.pack_end(&side, false, false, 0);
            r
        };
        let list = |v: &Value| v.as_array().cloned().unwrap_or_default();
        let session = owner.session.clone();

        // Tab 1: Guard
        let guard_tab = gtk::Box::new(gtk::Orientation::Vertical, 4);
        guard_tab.pack_start(
            &title(if en { "PANE GUARD STATUS" } else { "ESTADO DEL GUARD" }),
            false,
            false,
            0,
        );
        let sleep_text = if spec.sleep_active {
            if en { "Detected" } else { "Detectado" }
        } else if en {
            "None"
        } else {
            "Ninguno"
        };
        guard_tab.pack_start(
            &row(
                if spec.sleep_active { "#f85149" } else { "#3fb950" },
                if en { "Sleep processes" } else { "Procesos sleep" },
                sleep_text,
                spec.sleep_active,
            ),
            false,
            false,
            0,
        );
        let tok_k = spec.tokens / 1_000;
        let pct = ((spec.tokens as f64 / 350_000.0) * 100.0).round().min(999.0) as u64;
        let ctx_color = if spec.tokens >= 350_000 {
            "#f85149"
        } else if spec.tokens >= 220_000 {
            "#fbbf24"
        } else {
            "#3fb950"
        };
        guard_tab.pack_start(
            &row(
                ctx_color,
                if en { "Context" } else { "Contexto" },
                &format!("{tok_k}k / 350k ({pct}%)"),
                spec.tokens >= 350_000,
            ),
            false,
            false,
            0,
        );
        let hook_installed = self.cfg.hooks_dir().join("cc-context-guard.sh").is_file();
        guard_tab.pack_start(
            &row(
                if hook_installed { "#3fb950" } else { "#fbbf24" },
                "cc-context-guard.sh",
                if hook_installed {
                    if en { "Active" } else { "Activo" }
                } else if en {
                    "Missing"
                } else {
                    "No encontrado"
                },
                !hook_installed,
            ),
            false,
            false,
            0,
        );
        let hub_summary = match &data {
            Some(d) => format!(
                "{}/{} MCP · {} sk",
                d["mcps"]["on"].as_u64().unwrap_or(0),
                d["mcps"]["total"].as_u64().unwrap_or(0),
                d["skills"]["on"].as_u64().unwrap_or(0)
            ),
            None if harness.is_empty() => {
                if en { "Shell terminal" } else { "Terminal sin agente" }.to_owned()
            }
            None => if en { "Reading…" } else { "Leyendo…" }.to_owned(),
        };
        guard_tab.pack_start(
            &row(
                if spec.hub_active { "#3fb950" } else { "#fbbf24" },
                if en { "Hub MCP / Skills" } else { "Hub MCP / Skills" },
                &hub_summary,
                !spec.hub_active,
            ),
            false,
            false,
            0,
        );
        guard_tab.pack_start(&note(&spec.tooltip), false, false, 0);
        stack.add_titled(&guard_tab, "guard", "Guard");

        // Tab 2: Cuenta
        let acct = gtk::Box::new(gtk::Orientation::Vertical, 4);
        acct.pack_start(&title(if en { "ACCOUNT" } else { "CUENTA" }), false, false, 0);
        if alias.is_empty() {
            acct.pack_start(
                &note(if en { "This CLI does not switch accounts here." } else { "Este CLI no cambia de cuenta desde aquí." }),
                false,
                false,
                0,
            );
        } else {
            acct.pack_start(&row("#8B7CF6", alias, if en { "current" } else { "actual" }, false), false, false, 0);
            let change = gtk::Button::with_label(if en { "Switch account…" } else { "Cambiar de cuenta…" });
            change.style_context().add_class("acct-row");
            let weak = Rc::downgrade(self);
            let (chip1, p, s) = (chip.clone(), pop.clone(), session.clone());
            let (pn, h, a) = (pane.to_string(), harness.to_string(), alias.to_string());
            change.connect_clicked(move |_| {
                p.popdown();
                if let Some(app) = weak.upgrade() {
                    app.account_popover(&chip1, &s, &pn, &h, &a, false);
                }
            });
            acct.pack_start(&change, false, false, 0);
            let manage = gtk::Button::with_label(if en {
                "Add, edit or delete accounts…"
            } else {
                "Añadir, editar o eliminar cuentas…"
            });
            manage.style_context().add_class("acct-row");
            let weak = Rc::downgrade(self);
            let (chip, p, s) = (chip.clone(), pop.clone(), session.clone());
            let (pn, h, a) = (pane.to_string(), harness.to_string(), alias.to_string());
            manage.connect_clicked(move |_| {
                p.popdown();
                if let Some(app) = weak.upgrade() {
                    app.account_popover(&chip, &s, &pn, &h, &a, true);
                }
            });
            acct.pack_start(&manage, false, false, 0);
        }
        stack.add_titled(&acct, "acct", if en { "Account" } else { "Cuenta" });

        // Tab 3: MCPs & Tab 4: Skills (populated immediately if cached, or with live Spinner + in-place refresh)
        let mcps = gtk::Box::new(gtk::Orientation::Vertical, 4);
        let skills = gtk::Box::new(gtk::Orientation::Vertical, 4);
        let down = data.as_ref().map_or(0, |d| list(&d["mcps"]["down"]).len());
        populate_chip_extensions(&mcps, &skills, data.as_ref(), harness, en);
        let mcp_title = if down > 0 { format!("MCPs ({down})") } else { "MCPs".into() };
        stack.add_titled(&mcps, "mcp", &mcp_title);
        stack.add_titled(&skills, "sk", "Skills");

        if !harness.is_empty() {
            let open_key = chip_key(&owner.session, pane);
            let mcps_w = mcps.downgrade();
            let skills_w = skills.downgrade();
            let stack_w = stack.downgrade();
            let h_owned = harness.to_owned();
            *self.t17.chip_refresh.borrow_mut() = Some((
                open_key,
                Box::new(move |fresh: &Value| {
                    let (Some(m), Some(s)) = (mcps_w.upgrade(), skills_w.upgrade()) else {
                        return;
                    };
                    let ok_val = (fresh["ok"] == true).then_some(fresh);
                    populate_chip_extensions(&m, &s, ok_val, &h_owned, en);
                    if let Some(st) = stack_w.upgrade() {
                        let down_n = ok_val
                            .and_then(|d| d["mcps"]["down"].as_array())
                            .map_or(0, Vec::len);
                        let lbl = if down_n > 0 {
                            format!("MCPs ({down_n})")
                        } else {
                            "MCPs".into()
                        };
                        st.set_child_title(&m, Some(&lbl));
                    }
                }),
            ));
        }

        // Session exit & handoff actions with visible inline status feedback.
        let exit_sep = gtk::Separator::new(gtk::Orientation::Horizontal);
        exit_sep.set_margin_top(6);
        exit_sep.set_margin_bottom(4);
        outer.pack_start(&exit_sep, false, false, 0);

        let feedback = gtk::Label::new(None);
        feedback.style_context().add_class("guard-action-status");
        feedback.set_xalign(0.0);
        feedback.set_line_wrap(true);
        feedback.set_max_width_chars(42);
        feedback.set_no_show_all(true);

        let exit_box = gtk::Box::new(gtk::Orientation::Vertical, 5);
        if !harness.is_empty() {
            let handoff_btn = gtk::Button::with_label(if en {
                "Generate handoff & open clean session"
            } else {
                "Generar handoff y abrir sesión limpia"
            });
            handoff_btn.style_context().add_class("acct-primary");
            let weak = Rc::downgrade(self);
            let s = session.clone();
            let pn = pane.to_string();
            let fb = feedback.downgrade();
            let pop_w = pop.downgrade();
            handoff_btn.connect_clicked(move |btn| {
                if let Some(app) = weak.upgrade() {
                    app.request_handoff_pane(&s, &pn, true, Some(fb.clone()), Some(btn.downgrade()), Some(pop_w.clone()));
                }
            });
            exit_box.pack_start(&handoff_btn, false, false, 0);
        }

        if !harness.is_empty() {
            let exit_only_btn = gtk::Button::with_label(if en {
                "End session (/exit)"
            } else {
                "Terminar sesión (/exit)"
            });
            exit_only_btn.style_context().add_class("acct-row");
            exit_only_btn.style_context().add_class("guard-exit-btn");
            {
                let weak = Rc::downgrade(self);
                let s = session.clone();
                let pn = pane.to_string();
                let fb = feedback.downgrade();
                let pop_w = pop.downgrade();
                exit_only_btn.connect_clicked(move |btn| {
                    if let Some(app) = weak.upgrade() {
                        app.request_exit_pane(&s, &pn, false, Some(fb.clone()), Some(btn.downgrade()), Some(pop_w.clone()));
                    }
                });
            }
            exit_box.pack_start(&exit_only_btn, false, false, 0);
        }

        let close_base_lbl = if en {
            "End session & close terminal"
        } else {
            "Terminar sesión y cerrar terminal"
        };
        let close_confirm_lbl = if en {
            "Close terminal? Confirm"
        } else {
            "¿Cerrar terminal? Confirmar"
        };
        let exit_close_btn = gtk::Button::with_label(close_base_lbl);
        exit_close_btn.style_context().add_class("acct-row");
        exit_close_btn.style_context().add_class("guard-close-btn");
        {
            let weak = Rc::downgrade(self);
            let s = session.clone();
            let pn = pane.to_string();
            let fb = feedback.downgrade();
            let pop_w = pop.downgrade();
            let armed = Rc::new(Cell::new(false));
            let timer: Rc<RefCell<Option<glib::SourceId>>> = Rc::new(RefCell::new(None));
            exit_close_btn.connect_clicked(move |btn| {
                if armed.get() {
                    if let Some(tid) = timer.borrow_mut().take() {
                        tid.remove();
                    }
                    armed.set(false);
                    btn.style_context().remove_class("guard-confirm-armed");
                    if let Some(app) = weak.upgrade() {
                        app.request_exit_pane(&s, &pn, true, Some(fb.clone()), Some(btn.downgrade()), Some(pop_w.clone()));
                    }
                    return;
                }
                armed.set(true);
                btn.set_label(close_confirm_lbl);
                btn.style_context().add_class("guard-confirm-armed");
                if let Some(old) = timer.borrow_mut().take() {
                    old.remove();
                }
                let btn_w = btn.downgrade();
                let armed_c = Rc::clone(&armed);
                let timer_c = Rc::clone(&timer);
                let tid = glib::timeout_add_seconds_local_once(5, move || {
                    timer_c.borrow_mut().take();
                    armed_c.set(false);
                    if let Some(b) = btn_w.upgrade() {
                        b.set_label(close_base_lbl);
                        b.style_context().remove_class("guard-confirm-armed");
                    }
                });
                *timer.borrow_mut() = Some(tid);
            });
        }
        exit_box.pack_start(&exit_close_btn, false, false, 0);
        exit_box.pack_start(&feedback, false, false, 0);
        outer.pack_start(&exit_box, false, false, 0);

        pop.add(&outer);
        outer.show_all();
        stack.set_visible_child_name(if spec.css_class != "guard-ok" || harness.is_empty() {
            "guard"
        } else if down > 0 {
            "mcp"
        } else {
            "guard"
        });
        let weak = Rc::downgrade(self);
        pop.connect_closed(move |_| {
            if let Some(app) = weak.upgrade() {
                app.t17.chip_open.borrow_mut().take();
                app.t17.chip_refresh.borrow_mut().take();
                app.flush_dirty_pills();
            }
        });
        *self.t17.chip_open.borrow_mut() = Some(pop.clone());
        pop.popup();
    }

    /// Merges live `guardHealth` for `(session, pane)` across `app-tab-models.json`,
    /// `/state` `pane_items`, and `/session-feed` (`paneList` + `contextAlerts`/`contextWarnings`).
    pub(super) fn pane_guard_health(&self, session: &str, pane: &str) -> Option<Value> {
        let base_session = session.split(':').next().unwrap_or(session);
        let mut base = self
            .t17
            .models
            .borrow()
            .get(base_session)
            .and_then(|v| v.get("panes"))
            .and_then(Value::as_array)
            .and_then(|arr| arr.iter().find(|p| p.get("pane").and_then(Value::as_str) == Some(pane)))
            .and_then(|p| p.get("guardHealth"))
            .cloned();
        if base.is_none() {
            base = self
                .pane_items
                .borrow()
                .get(pane)
                .and_then(|v| v.get("guardHealth"))
                .cloned();
        }
        let feed = self.feed.feed.borrow();
        if let Some(feed) = feed.as_ref() {
            if base.is_none() {
                base = feed
                    .sessions
                    .get(base_session)
                    .and_then(|s| s.pane_list.iter().find(|p| p.pane == pane))
                    .and_then(|p| p.guard_health.clone());
            }
            let alert = feed
                .context_alerts
                .iter()
                .find(|a| a.session == base_session && a.pane == pane);
            let warn = feed
                .context_warnings
                .iter()
                .find(|w| w.session == base_session && w.pane == pane);
            if alert.is_some() || warn.is_some() {
                let mut obj = base
                    .as_ref()
                    .and_then(Value::as_object)
                    .cloned()
                    .unwrap_or_default();
                let prev_tokens = obj.get("tokens").and_then(Value::as_u64).unwrap_or(0);
                let prev_sleep = obj.get("sleepActive").and_then(Value::as_bool).unwrap_or(false);
                if let Some(a) = alert {
                    obj.insert("status".into(), json!("danger"));
                    obj.insert("tokens".into(), json!(prev_tokens.max(a.tokens)));
                    obj.insert("sleepActive".into(), json!(prev_sleep || a.sleep_active));
                } else if let Some(w) = warn {
                    if obj.get("status").and_then(Value::as_str) != Some("danger") {
                        obj.insert("status".into(), json!("warn"));
                    }
                    obj.insert("tokens".into(), json!(prev_tokens.max(w.tokens)));
                }
                base = Some(Value::Object(obj));
            }
        }
        base
    }

    /// Resolves the 3E `PaneGuardView` for `(session, pane)`.
    pub(super) fn pane_guard_view(
        &self,
        session: &str,
        pane: &str,
        fallback_title: &str,
    ) -> Option<crate::feed::PaneGuardView> {
        let base_session = session.split(':').next().unwrap_or(session);
        let guard = self.pane_guard_health(session, pane);
        let sleep_active = guard
            .as_ref()
            .and_then(|g| g.get("sleepActive"))
            .and_then(Value::as_bool)
            .unwrap_or(false);
        let fallback_tokens = guard
            .as_ref()
            .and_then(|g| g.get("tokens"))
            .and_then(Value::as_u64)
            .unwrap_or(0);
        let feed = self.feed.feed.borrow();
        let alert = feed
            .as_ref()
            .and_then(|f| f.context_alerts.iter().find(|a| a.session == base_session && a.pane == pane));
        let warning = feed
            .as_ref()
            .and_then(|f| f.context_warnings.iter().find(|w| w.session == base_session && w.pane == pane));
        let key = chip_key(base_session, pane);
        let mut states = self.t17.guard_states.borrow_mut();
        let state = states.entry(key).or_default();
        crate::feed::resolve_pane_guard(
            alert,
            warning,
            sleep_active,
            fallback_tokens,
            fallback_title,
            state,
            self.english.get(),
        )
    }

    /// Refreshes 3E pane guard overlays across all visible terminal panes AND the Chat view.
    pub(super) fn sync_pane_guards(self: &Rc<Self>) {
        let boxes: Vec<Rc<PaneOverlay>> = self.t17.boxes.borrow().values().cloned().collect();
        for owner in boxes {
            if self.pane_visible(&owner) {
                self.place_pane_pills(&owner);
            }
        }
        self.chat_sync_guard();
    }

    fn place_pane_guards(self: &Rc<Self>, owner: &Rc<PaneOverlay>, title: &str) {
        let records: Vec<String> = owner.panes.borrow().iter().map(|p| p.geometry.id.clone()).collect();
        let mut resolved: Vec<(String, crate::feed::PaneGuardView)> = Vec::new();
        let mut sig = String::new();
        for pane_id in &records {
            if let Some(view) = self.pane_guard_view(&owner.session, pane_id, title) {
                sig.push_str(&format!(
                    "{pane_id}:{:?}:{:?}:{}:{}:{};",
                    view.mode, view.severity, view.is_sleep, view.tokens / 1_000, view.ignored_count
                ));
                resolved.push((pane_id.clone(), view));
            }
        }
        if *owner.guard_signature.borrow() == sig {
            return;
        }
        *owner.guard_signature.borrow_mut() = sig;
        // Take the list first before removing GTK widgets (no_widget_removal_under_borrow).
        let old = std::mem::take(&mut *owner.guards.borrow_mut());
        for g in old {
            owner.widget.remove(&g.widget);
        }
        for (pane_id, view) in resolved {
            // Non-blocking by default: always render the slim bar instead of a blocking veil.
            let (kind, widget): (&'static str, gtk::Widget) = match view.mode {
                crate::feed::GuardMode::FoldedBar | crate::feed::GuardMode::ExpandedVeil => (
                    "guard-strip",
                    self.build_guard_strip(&owner.session, &pane_id, &view).upcast(),
                ),
            };
            widget.set_halign(gtk::Align::Start);
            widget.set_valign(gtk::Align::Start);
            owner.widget.add_overlay(&widget);
            widget.show_all();
            owner.guards.borrow_mut().push(PaneWidget {
                pane: pane_id,
                kind,
                widget,
                width: 0,
            });
        }
        owner.reposition(self.pane_focused(owner));
    }

    /// Slim 28px 3E top bar scoped to one pane (used for >=120k warnings or folded >=200k/sleep).
    pub(super) fn build_guard_strip(
        self: &Rc<Self>,
        session: &str,
        pane: &str,
        view: &crate::feed::PaneGuardView,
    ) -> gtk::Box {
        let en = self.english.get();
        let is_danger = view.severity == crate::feed::GuardSeverity::Danger;
        let strip = gtk::Box::new(gtk::Orientation::Horizontal, 8);
        strip.style_context().add_class("guard-strip");
        strip
            .style_context()
            .add_class(if is_danger { "danger" } else { "warn" });
        strip.set_size_request(-1, 28);

        let icon = if is_danger { "shield-danger" } else { "shield-warn" };
        let color = if is_danger { "#f85149" } else { "#fbbf24" };
        strip.pack_start(&svg_image(icon, 13, color), false, false, 0);

        let text = gtk::Label::new(Some(&format!("{}: {}", view.project, view.summary_line)));
        text.style_context().add_class("guard-strip-text");
        text.set_xalign(0.0);
        text.set_ellipsize(pango::EllipsizeMode::End);
        strip.pack_start(&text, true, true, 0);

        let status_lbl = gtk::Label::new(None);
        status_lbl.style_context().add_class("guard-action-status");
        status_lbl.set_ellipsize(pango::EllipsizeMode::End);
        status_lbl.set_max_width_chars(26);
        status_lbl.set_no_show_all(true);
        strip.pack_start(&status_lbl, false, false, 0);

        let acts = gtk::Box::new(gtk::Orientation::Horizontal, 5);
        acts.set_valign(gtk::Align::Center);

        if is_danger {
            let expand = gtk::Button::with_label(if en { "Expand" } else { "Expandir" });
            expand.style_context().add_class("guard-btn");
            let weak = Rc::downgrade(self);
            let key = chip_key(session.split(':').next().unwrap_or(session), pane);
            expand.connect_clicked(move |_| {
                if let Some(app) = weak.upgrade() {
                    app.t17.guard_states.borrow_mut().entry(key.clone()).or_default().folded = false;
                    app.sync_pane_guards();
                }
            });
            acts.pack_start(&expand, false, false, 0);
        }

        let handoff = gtk::Button::with_label("Handoff");
        handoff.style_context().add_class("guard-btn");
        handoff.style_context().add_class("pri");
        {
            let weak = Rc::downgrade(self);
            let s = session.to_string();
            let pn = pane.to_string();
            let fb = status_lbl.downgrade();
            handoff.connect_clicked(move |btn| {
                if let Some(app) = weak.upgrade() {
                    app.request_handoff_pane(&s, &pn, true, Some(fb.clone()), Some(btn.downgrade()), None);
                }
            });
        }
        acts.pack_start(&handoff, false, false, 0);

        let exit_btn = gtk::Button::with_label(if en { "End" } else { "Terminar" });
        exit_btn.style_context().add_class("guard-btn");
        {
            let weak = Rc::downgrade(self);
            let s = session.to_string();
            let pn = pane.to_string();
            let fb = status_lbl.downgrade();
            exit_btn.connect_clicked(move |btn| {
                if let Some(app) = weak.upgrade() {
                    app.request_exit_pane(&s, &pn, false, Some(fb.clone()), Some(btn.downgrade()), None);
                }
            });
        }
        acts.pack_start(&exit_btn, false, false, 0);

        let close_base = if en { "Close" } else { "Cerrar" };
        let close_confirm = if en { "Confirm close" } else { "Sí, cerrar" };
        let close_btn = gtk::Button::with_label(close_base);
        close_btn.style_context().add_class("guard-btn");
        close_btn.style_context().add_class("dng");
        {
            let weak = Rc::downgrade(self);
            let s = session.to_string();
            let pn = pane.to_string();
            let fb = status_lbl.downgrade();
            let armed = Rc::new(Cell::new(false));
            let timer: Rc<RefCell<Option<glib::SourceId>>> = Rc::new(RefCell::new(None));
            close_btn.connect_clicked(move |btn| {
                if armed.get() {
                    if let Some(tid) = timer.borrow_mut().take() {
                        tid.remove();
                    }
                    armed.set(false);
                    btn.style_context().remove_class("guard-confirm-armed");
                    if let Some(app) = weak.upgrade() {
                        app.request_exit_pane(&s, &pn, true, Some(fb.clone()), Some(btn.downgrade()), None);
                    }
                    return;
                }
                armed.set(true);
                btn.set_label(close_confirm);
                btn.style_context().add_class("guard-confirm-armed");
                if let Some(old) = timer.borrow_mut().take() {
                    old.remove();
                }
                let btn_w = btn.downgrade();
                let armed_c = Rc::clone(&armed);
                let timer_c = Rc::clone(&timer);
                let tid = glib::timeout_add_seconds_local_once(5, move || {
                    timer_c.borrow_mut().take();
                    armed_c.set(false);
                    if let Some(b) = btn_w.upgrade() {
                        b.set_label(close_base);
                        b.style_context().remove_class("guard-confirm-armed");
                    }
                });
                *timer.borrow_mut() = Some(tid);
            });
        }
        acts.pack_start(&close_btn, false, false, 0);
        strip.pack_end(&acts, false, false, 0);
        strip
    }

    /// 3E translucent dark pane-scoped overlay card (ONLY inside the affected pane).
    pub(super) fn build_guard_veil(
        self: &Rc<Self>,
        session: &str,
        pane: &str,
        view: &crate::feed::PaneGuardView,
    ) -> gtk::Box {
        let en = self.english.get();
        let veil = gtk::Box::new(gtk::Orientation::Vertical, 0);
        veil.style_context().add_class("guard-veil");
        veil.set_hexpand(true);
        veil.set_vexpand(true);

        let card = gtk::Box::new(gtk::Orientation::Vertical, 10);
        card.style_context().add_class("guard-veil-card");
        card.set_halign(gtk::Align::Center);
        card.set_valign(gtk::Align::Center);
        card.set_size_request(440, -1);

        // Header row: danger badge + fold button («Ver terminal (plegar arriba)»).
        let head = gtk::Box::new(gtk::Orientation::Horizontal, 8);
        let badge = gtk::Box::new(gtk::Orientation::Horizontal, 5);
        badge.style_context().add_class("guard-badge");
        badge.style_context().add_class("guard-danger");
        badge.set_valign(gtk::Align::Center);
        badge.pack_start(&svg_image("shield-danger", 12, "#f85149"), false, false, 0);
        let badge_lbl = gtk::Label::new(Some(&view.badge_text));
        badge_lbl.style_context().add_class("guard-veil-badge-lbl");
        badge.pack_start(&badge_lbl, false, false, 0);
        head.pack_start(&badge, false, false, 0);

        let fold_btn = gtk::Button::with_label(if en {
            "View terminal (fold to top)"
        } else {
            "Ver terminal (plegar arriba)"
        });
        fold_btn.style_context().add_class("guard-btn");
        {
            let weak = Rc::downgrade(self);
            let key = chip_key(session.split(':').next().unwrap_or(session), pane);
            fold_btn.connect_clicked(move |_| {
                if let Some(app) = weak.upgrade() {
                    app.t17.guard_states.borrow_mut().entry(key.clone()).or_default().folded = true;
                    app.sync_pane_guards();
                }
            });
        }
        head.pack_end(&fold_btn, false, false, 0);
        card.pack_start(&head, false, false, 0);

        let title_text = if view.model.is_empty() {
            view.project.clone()
        } else {
            format!("{} · {}", view.project, view.model)
        };
        let title_lbl = gtk::Label::new(Some(&title_text));
        title_lbl.style_context().add_class("guard-veil-title");
        title_lbl.set_xalign(0.0);
        title_lbl.set_ellipsize(pango::EllipsizeMode::End);
        card.pack_start(&title_lbl, false, false, 0);

        let desc_text = if en {
            format!(
                "{}. Protects only this pane; all other tabs and Usage stay unobstructed.",
                view.summary_line
            )
        } else {
            format!(
                "{}. Solo protege este pane; las demás pestañas y Consumos siguen libres.",
                view.summary_line
            )
        };
        let desc_lbl = gtk::Label::new(Some(&desc_text));
        desc_lbl.style_context().add_class("guard-veil-desc");
        desc_lbl.set_xalign(0.0);
        desc_lbl.set_line_wrap(true);
        desc_lbl.set_max_width_chars(56);
        card.pack_start(&desc_lbl, false, false, 0);

        let status_lbl = gtk::Label::new(None);
        status_lbl.style_context().add_class("guard-action-status");
        status_lbl.set_xalign(0.0);
        status_lbl.set_line_wrap(true);
        status_lbl.set_max_width_chars(56);
        status_lbl.set_no_show_all(true);

        let actions = gtk::Box::new(gtk::Orientation::Vertical, 7);
        let handoff_btn = gtk::Button::with_label(if en {
            "Generate handoff & open clean session"
        } else {
            "Generar handoff y abrir sesión limpia"
        });
        handoff_btn.style_context().add_class("guard-btn");
        handoff_btn.style_context().add_class("pri");
        handoff_btn.style_context().add_class("guard-btn-lg");
        {
            let weak = Rc::downgrade(self);
            let s = session.to_string();
            let pn = pane.to_string();
            let fb = status_lbl.downgrade();
            handoff_btn.connect_clicked(move |btn| {
                if let Some(app) = weak.upgrade() {
                    app.request_handoff_pane(&s, &pn, true, Some(fb.clone()), Some(btn.downgrade()), None);
                }
            });
        }
        actions.pack_start(&handoff_btn, false, false, 0);

        let row2 = gtk::Box::new(gtk::Orientation::Horizontal, 7);
        row2.set_homogeneous(true);
        let exit_btn = gtk::Button::with_label(if en {
            "End session"
        } else {
            "Terminar sesión"
        });
        exit_btn.style_context().add_class("guard-btn");
        {
            let weak = Rc::downgrade(self);
            let s = session.to_string();
            let pn = pane.to_string();
            let fb = status_lbl.downgrade();
            exit_btn.connect_clicked(move |btn| {
                if let Some(app) = weak.upgrade() {
                    app.request_exit_pane(&s, &pn, false, Some(fb.clone()), Some(btn.downgrade()), None);
                }
            });
        }
        row2.pack_start(&exit_btn, true, true, 0);

        let close_base = if en {
            "End & close terminal"
        } else {
            "Terminar y cerrar terminal"
        };
        let close_confirm = if en {
            "Close terminal? Confirm"
        } else {
            "¿Cerrar terminal? Confirmar"
        };
        let close_btn = gtk::Button::with_label(close_base);
        close_btn.style_context().add_class("guard-btn");
        close_btn.style_context().add_class("dng");
        {
            let weak = Rc::downgrade(self);
            let s = session.to_string();
            let pn = pane.to_string();
            let fb = status_lbl.downgrade();
            let armed = Rc::new(Cell::new(false));
            let timer: Rc<RefCell<Option<glib::SourceId>>> = Rc::new(RefCell::new(None));
            close_btn.connect_clicked(move |btn| {
                if armed.get() {
                    if let Some(tid) = timer.borrow_mut().take() {
                        tid.remove();
                    }
                    armed.set(false);
                    btn.style_context().remove_class("guard-confirm-armed");
                    if let Some(app) = weak.upgrade() {
                        app.request_exit_pane(&s, &pn, true, Some(fb.clone()), Some(btn.downgrade()), None);
                    }
                    return;
                }
                armed.set(true);
                btn.set_label(close_confirm);
                btn.style_context().add_class("guard-confirm-armed");
                if let Some(old) = timer.borrow_mut().take() {
                    old.remove();
                }
                let btn_w = btn.downgrade();
                let armed_c = Rc::clone(&armed);
                let timer_c = Rc::clone(&timer);
                let tid = glib::timeout_add_seconds_local_once(5, move || {
                    timer_c.borrow_mut().take();
                    armed_c.set(false);
                    if let Some(b) = btn_w.upgrade() {
                        b.set_label(close_base);
                        b.style_context().remove_class("guard-confirm-armed");
                    }
                });
                *timer.borrow_mut() = Some(tid);
            });
        }
        row2.pack_start(&close_btn, true, true, 0);
        actions.pack_start(&row2, false, false, 0);
        card.pack_start(&actions, false, false, 0);
        card.pack_start(&status_lbl, false, false, 0);

        veil.pack_start(&card, true, false, 0);
        veil
    }

    fn request_handoff_pane(
        self: &Rc<Self>,
        session: &str,
        pane: &str,
        reopen: bool,
        feedback: Option<glib::WeakRef<gtk::Label>>,
        button: Option<glib::WeakRef<gtk::Button>>,
        popover: Option<glib::WeakRef<gtk::Popover>>,
    ) {
        thread_local! {
            static FORCE_ARMED: RefCell<Option<(String, String, std::time::Instant)>> = const { RefCell::new(None) };
        }
        let en = self.english.get();
        let sess = session.split(':').next().unwrap_or(session).to_string();
        let pn = pane.to_string();
        let force_handoff = FORCE_ARMED.with(|slot| {
            let mut guard = slot.borrow_mut();
            let armed = guard.as_ref().is_some_and(|(s, p, exp)| {
                s == &sess && p == &pn && std::time::Instant::now() < *exp
            });
            if armed {
                *guard = None;
            }
            armed
        });
        let running_msg = if force_handoff {
            if en { "Forcing handoff…" } else { "Forzando handoff…" }
        } else if en {
            "Running handoff…"
        } else {
            "Ejecutando handoff…"
        };
        self.set_busy_status(running_msg);
        if let Some(lbl) = feedback.as_ref().and_then(glib::WeakRef::upgrade) {
            lbl.style_context().remove_class("err");
            lbl.set_text(running_msg);
            lbl.show();
        }
        let prev_btn_lbl = button
            .as_ref()
            .and_then(glib::WeakRef::upgrade)
            .and_then(|btn| set_button_loading(&btn, running_msg));
        let dash = self.dash.clone();
        let sess_req = sess.clone();
        let pn_req = pn.clone();
        let weak = Rc::downgrade(self);
        self.jobs.spawn(
            move || {
                dash.post(
                    "/api/session/handoff-terminate",
                    &json!({"session": sess_req, "pane": pn_req, "reopen": reopen, "force": force_handoff}),
                    Duration::from_secs(45),
                )
            },
            move |result| {
                let Some(app) = weak.upgrade().filter(|a| !a.closed.load(Ordering::Acquire)) else {
                    return;
                };
                if let Some(btn) = button.as_ref().and_then(glib::WeakRef::upgrade) {
                    restore_button_loading(&btn, prev_btn_lbl.as_deref());
                }
                let is_busy_409 = matches!(&result, Ok((409, _)));
                match guard_action_outcome(
                    result,
                    if reopen {
                        if en {
                            "Handoff saved and clean session opened"
                        } else {
                            "Handoff guardado y sesión abierta limpia"
                        }
                    } else if en {
                        "Handoff saved and session ended"
                    } else {
                        "Handoff guardado y sesión terminada"
                    },
                    if en { "Handoff failed" } else { "Error al ejecutar handoff" },
                ) {
                    Ok(ok_msg) => {
                        FORCE_ARMED.with(|slot| *slot.borrow_mut() = None);
                        app.finish_busy_status(&ok_msg);
                        if let Some(lbl) = feedback.as_ref().and_then(glib::WeakRef::upgrade) {
                            lbl.style_context().remove_class("err");
                            lbl.set_text(&ok_msg);
                            lbl.show();
                        }
                        if let Some(pop) = popover.as_ref().and_then(glib::WeakRef::upgrade) {
                            pop.popdown();
                        }
                        app.refresh_pane_models();
                    }
                    Err(err_msg) => {
                        let shown_msg = if is_busy_409 {
                            FORCE_ARMED.with(|slot| {
                                *slot.borrow_mut() = Some((
                                    sess.clone(),
                                    pn.clone(),
                                    std::time::Instant::now() + Duration::from_secs(12),
                                ));
                            });
                            if en {
                                "Active process running · click Handoff again (12s) to force".to_owned()
                            } else {
                                "Proceso activo en curso · pulsa Handoff otra vez (12s) para forzar".to_owned()
                            }
                        } else {
                            err_msg
                        };
                        app.finish_busy_status(&shown_msg);
                        if let Some(lbl) = feedback.as_ref().and_then(glib::WeakRef::upgrade) {
                            lbl.style_context().add_class("err");
                            lbl.set_text(&shown_msg);
                            lbl.show();
                        }
                    }
                }
            },
        );
    }

    fn request_exit_pane(
        self: &Rc<Self>,
        session: &str,
        pane: &str,
        close_terminal: bool,
        feedback: Option<glib::WeakRef<gtk::Label>>,
        button: Option<glib::WeakRef<gtk::Button>>,
        popover: Option<glib::WeakRef<gtk::Popover>>,
    ) {
        let en = self.english.get();
        let running_msg = if close_terminal {
            if en { "Closing terminal…" } else { "Cerrando terminal…" }
        } else if en {
            "Ending session…"
        } else {
            "Terminando sesión…"
        };
        self.set_busy_status(running_msg);
        if let Some(lbl) = feedback.as_ref().and_then(glib::WeakRef::upgrade) {
            lbl.style_context().remove_class("err");
            lbl.set_text(running_msg);
            lbl.show();
        }
        let prev_btn_lbl = button
            .as_ref()
            .and_then(glib::WeakRef::upgrade)
            .and_then(|btn| set_button_loading(&btn, running_msg));
        let dash = self.dash.clone();
        let sess = session.split(':').next().unwrap_or(session).to_string();
        let pn = pane.to_string();
        let weak = Rc::downgrade(self);
        self.jobs.spawn(
            move || {
                dash.post(
                    "/api/session/exit-pane",
                    &json!({"session": sess, "pane": pn, "closeTerminal": close_terminal}),
                    Duration::from_secs(15),
                )
            },
            move |result| {
                let Some(app) = weak.upgrade().filter(|a| !a.closed.load(Ordering::Acquire)) else {
                    return;
                };
                if let Some(btn) = button.as_ref().and_then(glib::WeakRef::upgrade) {
                    restore_button_loading(&btn, prev_btn_lbl.as_deref());
                }
                let ok_text = if close_terminal {
                    if en {
                        "Session ended and terminal closed"
                    } else {
                        "Sesión terminada y terminal cerrada"
                    }
                } else if en {
                    "Session ended · terminal open"
                } else {
                    "Sesión terminada · terminal libre"
                };
                let fail_prefix = if en {
                    "Could not end session"
                } else {
                    "No se pudo terminar la sesión"
                };
                match guard_action_outcome(result, ok_text, fail_prefix) {
                    Ok(ok_msg) => {
                        app.finish_busy_status(&ok_msg);
                        if let Some(lbl) = feedback.as_ref().and_then(glib::WeakRef::upgrade) {
                            lbl.style_context().remove_class("err");
                            lbl.set_text(&ok_msg);
                            lbl.show();
                        }
                        if let Some(pop) = popover.as_ref().and_then(glib::WeakRef::upgrade) {
                            pop.popdown();
                        }
                        app.refresh_pane_models();
                    }
                    Err(err_msg) => {
                        app.finish_busy_status(&err_msg);
                        if let Some(lbl) = feedback.as_ref().and_then(glib::WeakRef::upgrade) {
                            lbl.style_context().add_class("err");
                            lbl.set_text(&err_msg);
                            lbl.show();
                        }
                    }
                }
            },
        );
    }
}

/// Replaces a text button's content with a spinning `gtk::Spinner` + label while an action runs.
fn set_button_loading(btn: &gtk::Button, busy_text: &str) -> Option<String> {
    let prev = btn.label().map(|s| s.to_string());
    btn.set_sensitive(false);
    if let Some(child) = btn.child() {
        btn.remove(&child);
    }
    let row = gtk::Box::new(gtk::Orientation::Horizontal, 6);
    row.set_halign(gtk::Align::Center);
    row.set_valign(gtk::Align::Center);
    let spin = gtk::Spinner::new();
    spin.set_size_request(13, 13);
    spin.start();
    let lbl = gtk::Label::new(Some(busy_text));
    row.pack_start(&spin, false, false, 0);
    row.pack_start(&lbl, false, false, 0);
    btn.add(&row);
    row.show_all();
    prev
}

fn restore_button_loading(btn: &gtk::Button, prev_label: Option<&str>) {
    if let Some(child) = btn.child() {
        btn.remove(&child);
    }
    if let Some(lbl) = prev_label {
        btn.set_label(lbl);
    }
    btn.set_sensitive(true);
}

fn populate_chip_extensions(
    mcps: &gtk::Box,
    skills: &gtk::Box,
    data: Option<&Value>,
    harness: &str,
    en: bool,
) {
    for c in mcps.children() {
        mcps.remove(&c);
    }
    for c in skills.children() {
        skills.remove(&c);
    }
    let title = |t: &str| {
        let l = gtk::Label::new(Some(t));
        l.style_context().add_class("acct-title");
        l.set_halign(gtk::Align::Start);
        l
    };
    let note = |t: &str| {
        let l = gtk::Label::new(Some(t));
        l.style_context().add_class("acct-note");
        l.set_xalign(0.0);
        l.set_line_wrap(true);
        l.set_max_width_chars(42);
        l
    };
    let loading_row = |t: &str| {
        let b = gtk::Box::new(gtk::Orientation::Horizontal, 8);
        b.style_context().add_class("cc-loading-row");
        let sp = gtk::Spinner::new();
        sp.set_size_request(14, 14);
        sp.start();
        let l = gtk::Label::new(Some(t));
        b.pack_start(&sp, false, false, 0);
        b.pack_start(&l, false, false, 0);
        b
    };
    let row = |color: &str, name: &str, right: &str, bad: bool| {
        let r = gtk::Box::new(gtk::Orientation::Horizontal, 8);
        r.style_context().add_class("chip-row");
        let dot = gtk::Label::new(None);
        dot.set_markup(&format!("<span foreground=\"{color}\">●</span>"));
        r.pack_start(&dot, false, false, 0);
        let n = gtk::Label::new(Some(name));
        n.style_context().add_class("chip-name");
        n.set_xalign(0.0);
        n.set_ellipsize(pango::EllipsizeMode::End);
        r.pack_start(&n, true, true, 0);
        let side = gtk::Label::new(Some(right));
        side.style_context().add_class(if bad { "chip-bad" } else { "acct-dim" });
        r.pack_end(&side, false, false, 0);
        r
    };
    let uses = |n: u64| match (n, en) {
        (0, _) => String::new(),
        (1, true) => "1 use".into(),
        (1, false) => "1 uso".into(),
        (n, true) => format!("{n} uses"),
        (n, false) => format!("{n} usos"),
    };
    let list = |v: &Value| v.as_array().cloned().unwrap_or_default();
    let scrolled = |child: &gtk::Box| {
        let sw = gtk::ScrolledWindow::new(gtk::Adjustment::NONE, gtk::Adjustment::NONE);
        sw.set_policy(gtk::PolicyType::Never, gtk::PolicyType::Automatic);
        sw.set_propagate_natural_height(true);
        sw.set_max_content_height(320);
        sw.add(child);
        sw
    };
    let size = |t: u64| {
        if t >= 1000 {
            format!("{:.1}k", t as f64 / 1000.0)
        } else {
            t.to_string()
        }
    };

    match data {
        None if harness.is_empty() => {
            let msg = if en {
                "No AI agent in this terminal."
            } else {
                "Sin agente IA en esta terminal."
            };
            mcps.pack_start(&note(msg), false, false, 0);
            skills.pack_start(&note(msg), false, false, 0);
        }
        None => {
            mcps.pack_start(
                &loading_row(if en { "Loading MCP servers…" } else { "Cargando MCPs…" }),
                false,
                false,
                0,
            );
            skills.pack_start(
                &loading_row(if en { "Loading skills…" } else { "Cargando skills…" }),
                false,
                false,
                0,
            );
        }
        Some(d) => {
            let up = list(&d["mcps"]["up"]);
            let down_list = list(&d["mcps"]["down"]);
            mcps.pack_start(
                &title(&if en {
                    format!("{} OF {} CONNECTED", d["mcps"]["on"], d["mcps"]["total"])
                } else {
                    format!("{} DE {} CONECTADOS", d["mcps"]["on"], d["mcps"]["total"])
                }),
                false,
                false,
                0,
            );
            let rows = gtk::Box::new(gtk::Orientation::Vertical, 0);
            for m in &down_list {
                let why = m["why"].as_str().unwrap_or_default();
                rows.pack_start(&row("#F25F5C", m["name"].as_str().unwrap_or_default(), why, true), false, false, 0);
            }
            for m in &up {
                let calls = uses(m["calls"].as_u64().unwrap_or(0));
                rows.pack_start(&row("#4ADE80", m["name"].as_str().unwrap_or_default(), &calls, false), false, false, 0);
            }
            mcps.pack_start(&scrolled(&rows), false, false, 0);
            if !down_list.is_empty() {
                mcps.pack_start(
                    &note(if en {
                        "To reconnect: /mcp in the pane."
                    } else {
                        "Para reconectarlos: /mcp en el pane."
                    }),
                    false,
                    false,
                    0,
                );
            }

            let k = d["skills"]["tokens"].as_u64().unwrap_or(0) / 1000;
            skills.pack_start(
                &title(&if en {
                    format!("{} ACTIVE · ~{k}K TOKENS", d["skills"]["on"])
                } else {
                    format!("{} ACTIVAS · ~{k}K TOKENS", d["skills"]["on"])
                }),
                false,
                false,
                0,
            );
            let used = list(&d["skills"]["used"]);
            if used.is_empty() {
                skills.pack_start(
                    &note(if en {
                        "None used in this conversation yet."
                    } else {
                        "Ninguna usada en esta conversación todavía."
                    }),
                    false,
                    false,
                    0,
                );
            }
            for s in &used {
                let calls = uses(s["calls"].as_u64().unwrap_or(0));
                skills.pack_start(&row("#3FC1C9", s["name"].as_str().unwrap_or_default(), &calls, false), false, false, 0);
            }
            skills.pack_start(
                &title(if en { "ALL · BY SIZE" } else { "TODAS · POR TAMAÑO" }),
                false,
                false,
                0,
            );
            let sk_rows = gtk::Box::new(gtk::Orientation::Vertical, 0);
            for s in list(&d["skills"]["list"]) {
                let tokens = size(s["tokens"].as_u64().unwrap_or(0));
                sk_rows.pack_start(&row("#5B6678", s["name"].as_str().unwrap_or_default(), &tokens, false), false, false, 0);
            }
            skills.pack_start(&scrolled(&sk_rows), false, false, 0);
            if d["complete"] == false {
                skills.pack_start(
                    &note(if en {
                        "Partial history: some may be missing."
                    } else {
                        "Historial parcial: puede faltar alguna."
                    }),
                    false,
                    false,
                    0,
                );
            }
        }
    }
    mcps.show_all();
    skills.show_all();
}

/// Converts an HTTP action result into explicit user-visible success or error text (never silent).
pub(super) fn guard_action_outcome<E: std::fmt::Debug>(
    result: Result<(u16, Value), E>,
    ok_message: &str,
    fail_prefix: &str,
) -> Result<String, String> {
    match result {
        Ok((status, body)) if (200..300).contains(&status) && body.get("ok") != Some(&Value::Bool(false)) => {
            Ok(ok_message.to_owned())
        }
        Ok((status, body)) => {
            let detail = body
                .get("error")
                .and_then(Value::as_str)
                .filter(|s| !s.trim().is_empty())
                .map(|s| s.to_owned())
                .unwrap_or_else(|| format!("HTTP {status}"));
            Err(format!("{fail_prefix}: {detail}"))
        }
        Err(err) => Err(format!("{fail_prefix}: {err:?}")),
    }
}

#[cfg(test)]
mod guard_badge_tests {
    use super::*;

    #[test]
    fn guard_badge_spec_renders_green_amber_red_with_zero_emojis() {
        let ok = guard_badge_spec(
            Some(&json!({"status": "ok", "sleepActive": false, "tokens": 42_000, "label": "OK 42k"})),
            false,
        );
        assert_eq!(ok.css_class, "guard-ok");
        assert_eq!(ok.icon_name, "shield-ok");
        assert_eq!(ok.color, "#3fb950");
        assert_eq!(ok.label, "42k");
        assert!(ok.tooltip.contains("sin sleep"));
        assert!(ok.tooltip.contains("42k tok"));

        let idle = guard_badge_spec(None, false);
        assert_eq!(idle.css_class, "guard-ok");
        assert_eq!(idle.icon_name, "shield-ok");
        assert_eq!(idle.label, "OK");

        let warn = guard_badge_spec(
            Some(&json!({"status": "warn", "sleepActive": false, "tokens": 145_000})),
            false,
        );
        assert_eq!(warn.css_class, "guard-warn");
        assert_eq!(warn.icon_name, "shield-warn");
        assert_eq!(warn.color, "#fbbf24");
        assert_eq!(warn.label, "145k");

        let danger = guard_badge_spec(
            Some(&json!({"status": "danger", "sleepActive": true, "tokens": 10_000})),
            false,
        );
        assert_eq!(danger.css_class, "guard-danger");
        assert_eq!(danger.icon_name, "shield-danger");
        assert_eq!(danger.color, "#f85149");
        assert_eq!(danger.label, "sleep");

        for spec in [&ok, &idle, &warn, &danger] {
            for emoji in ["⚡", "⚠", "🔴", "✅"] {
                assert!(!spec.label.contains(emoji));
                assert!(!spec.tooltip.contains(emoji));
            }
        }
    }

    #[test]
    fn guard_action_outcome_surfaces_http_and_transport_errors() {
        assert_eq!(
            guard_action_outcome::<&str>(Ok((200, json!({"ok": true}))), "Listo", "Fallo"),
            Ok("Listo".to_owned())
        );
        assert_eq!(
            guard_action_outcome::<&str>(
                Ok((500, json!({"ok": false, "error": "pane no encontrado"}))),
                "Listo",
                "Fallo"
            ),
            Err("Fallo: pane no encontrado".to_owned())
        );
        assert_eq!(
            guard_action_outcome::<&str>(Ok((502, json!({}))), "Listo", "Fallo"),
            Err("Fallo: HTTP 502".to_owned())
        );
        assert!(
            guard_action_outcome(Err("connection refused"), "Listo", "Fallo")
                .unwrap_err()
                .contains("connection refused")
        );
    }
}
