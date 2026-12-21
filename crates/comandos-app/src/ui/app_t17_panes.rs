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
    fn refresh_pane_models(self: &Rc<Self>) {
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
        for pane in panes.iter().take(6) {
            let field = |k| pane.get(k).and_then(Value::as_str).unwrap_or_default();
            if CHIP_HARNESSES.contains(&field("harness")) {
                self.want_chip(owner, field("pane"), field("harness"), field("hAcct"), CHIP_FRESH_SECONDS);
                let key = chip_key(&owner.session, field("pane"));
                if let Some((_, data)) = self.t17.chips.borrow().get(&key) {
                    chips.push_str(&chip_digest(data));
                }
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
        let signature = format!(
            "{title}|{chips}|{}|{:?}|{fg}|{brand}",
            panes
                .iter()
                .take(6)
                .map(Value::to_string)
                .collect::<Vec<_>>()
                .join(","),
            geometry
        );
        if *owner.signature.borrow() == signature {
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
            let button = chip_button(alias, summary.as_ref(), self.english.get(), &fg);
            button.set_valign(gtk::Align::Center);
            let weak = Rc::downgrade(self);
            let d = Rc::downgrade(owner);
            let target = (id.to_string(), harness.to_string(), alias.unwrap_or_default().to_string());
            button.connect_clicked(move |b| {
                if let (Some(app), Some(owner)) = (weak.upgrade(), d.upgrade())
                    && app.pane_current(&owner)
                {
                    owner.term.widget().grab_focus();
                    app.chip_popover(b, &owner, &target.0, &target.1, &target.2);
                }
            });
            keys.pack_start(&button, false, false, 0);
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
            pill.pack_start(&guard_badge_widget(None, self.english.get()), false, false, 0);
            owner.widget.add_overlay(&pill);
            pill.show_all();
            owner.pills.borrow_mut().push(PaneWidget {
                pane: record.geometry.id.clone(),
                kind: "shell",
                widget: pill.upcast(),
                width: 0,
            });
        }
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

/// Pure presentation spec for the per-terminal guard health badge (zero emojis).
#[derive(Debug, Clone, PartialEq, Eq)]
struct GuardBadgeSpec {
    css_class: &'static str,
    icon_name: &'static str,
    color: &'static str,
    label: String,
    tooltip: String,
}

fn guard_badge_spec(guard: Option<&Value>, en: bool) -> GuardBadgeSpec {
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
    let raw_label = guard
        .and_then(|g| g.get("label"))
        .and_then(Value::as_str)
        .unwrap_or("");
    let tok_k = tokens / 1_000;
    let label = if !raw_label.is_empty() {
        raw_label.to_owned()
    } else if sleep_active {
        "sleep".to_owned()
    } else if tokens >= 1_000 {
        if status == "ok" {
            format!("OK {tok_k}k")
        } else {
            format!("{tok_k}k")
        }
    } else {
        "OK".to_owned()
    };
    let (css_class, icon_name, color) = match status {
        "danger" => ("guard-danger", "guard-danger", "#f85149"),
        "warn" => ("guard-warn", "guard-warn", "#fbbf24"),
        _ => ("guard-ok", "check", "#3fb950"),
    };
    let tooltip = if sleep_active {
        if en {
            "Guard alert · active sleep process detected in this terminal".to_owned()
        } else {
            "Alerta Guard · proceso sleep detectado en esta terminal".to_owned()
        }
    } else if status == "danger" {
        if en {
            format!("Guard alert · critical context ({tok_k}k tok) · run Handoff")
        } else {
            format!("Alerta Guard · contexto crítico ({tok_k}k tok) · haz Handoff")
        }
    } else if status == "warn" {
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
        label,
        tooltip,
    }
}

fn guard_badge_widget(guard: Option<&Value>, en: bool) -> gtk::Box {
    let spec = guard_badge_spec(guard, en);
    let badge = gtk::Box::new(gtk::Orientation::Horizontal, 3);
    badge.style_context().add_class("guard-badge");
    badge.style_context().add_class(spec.css_class);
    badge.set_valign(gtk::Align::Center);
    badge.pack_start(&svg_image(spec.icon_name, 11, spec.color), false, false, 0);
    let lbl = gtk::Label::new(None);
    lbl.set_markup(&format!(
        "<span foreground=\"{}\" weight=\"bold\" size=\"x-small\">{}</span>",
        spec.color,
        glib::markup_escape_text(&spec.label)
    ));
    badge.pack_start(&lbl, false, false, 0);
    badge.set_tooltip_text(Some(&spec.tooltip));
    badge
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
    keys.pack_start(&chip_button(Some(account), summary, false, fg), false, false, 0);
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
    let guard_spec = guard_badge_spec(p.get("guardHealth"), false);
    card.pack_start(&guard_badge_widget(p.get("guardHealth"), false), false, false, 0);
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
    tooltip.push_str(&format!(" · {}", guard_spec.tooltip));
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
/// The header chip (grill 7): account and extensions in one piece. Each part is named
/// after the widths it shows at — `F` wide, `S` short, `D` just a dot — for `fit_keys`.
pub(super) fn chip_button(alias: Option<&str>, summary: Option<&Value>, english: bool, fg: &str) -> gtk::Button {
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
    let mut tip = String::new();
    if let Some(alias) = alias {
        part(svg_image("user", 12, fg), "F");
        part(label(&format!("<span foreground=\"{fg}\">{}</span>", esc(alias))), "F");
        let initial = alias.chars().next().map(|c| c.to_uppercase().to_string()).unwrap_or_default();
        let avatar = label(&format!("<span foreground=\"#CFC7FF\" weight=\"bold\">{}</span>", esc(&initial)));
        avatar.style_context().add_class("chip-av");
        part(avatar, "S");
        tip = format!("{}: {alias}", if english { "Account" } else { "Cuenta" });
    } else {
        part(svg_image("ia-spark", 12, fg), "FS");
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
                    "{sep} {} MCP {sep} {} skills",
                    mono(format!("{on}/{total}")),
                    mono(skills.to_string())
                )),
                "F",
            );
            part(label(&mono(format!("{on}/{total}"))), "S");
            if down > 0 {
                part(label(&format!("<span foreground=\"#F25F5C\" weight=\"bold\">⚠{down}</span>")), "FSD");
            } else {
                part(label("<span foreground=\"#4ADE80\">●</span>"), "D");
            }
            if !tip.is_empty() {
                tip.push_str(" · ");
            }
            tip.push_str(&format!("{on}/{total} MCP · {skills} skills"));
            if down > 0 {
                tip.push_str(&if english { format!(" · {down} not connected") } else { format!(" · {down} sin conectar") });
            }
        }
        None => {
            part(label(&format!("{sep} <span foreground=\"{dim}\">MCPs · Skills</span>")), "F");
            if alias.is_some() {
                part(svg_image("ia-spark", 12, dim), "D");
            }
        }
    }
    button.add(&content);
    button.set_relief(gtk::ReliefStyle::None);
    button.style_context().add_class("pill-btn");
    button.style_context().add_class("pane-chip");
    // Flat like the card text beside it: the app's button themes add a frame that
    // sticks out over the tile's top edge, so this widget's own rule wins over them.
    let flat = gtk::CssProvider::new();
    if flat
        .load_from_data(
            b"button{border:none;box-shadow:none;outline:none;background:none;background-image:none;min-height:16px;padding:2px 12px;border-radius:7px;}button:hover{background-color:rgba(148,148,148,0.18);}",
        )
        .is_ok()
    {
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
                app.t17.chips.borrow_mut().insert(key, (now_seconds(), data));
                // A rebuild would take the open list's anchor away; the next pass picks it up.
                if changed
                    && app.t17.chip_open.borrow().is_none()
                    && let Some(owner) = d.upgrade()
                    && app.pane_visible(&owner)
                {
                    app.place_pane_pills(&owner);
                }
            },
        );
    }
    /// The chip's list: Cuenta · MCPs · Skills, built from the cached summary. Nothing
    /// web and no full extensions panel (Jesús, grill 7).
    pub(super) fn chip_popover(
        self: &Rc<Self>,
        chip: &gtk::Button,
        owner: &Rc<PaneOverlay>,
        pane: &str,
        harness: &str,
        alias: &str,
    ) {
        if let Some(old) = self.t17.chip_open.borrow_mut().take() {
            old.popdown();
        }
        // The chip updates after the list closes: a rebuild would take its anchor away.
        self.want_chip(owner, pane, harness, alias, CHIP_OPEN_FRESH_SECONDS);
        let en = self.english.get();
        let data = self
            .t17
            .chips
            .borrow()
            .get(&chip_key(&owner.session, pane))
            .map(|(_, v)| v.clone())
            .filter(|v| v["ok"] == true);
        let pop = gtk::Popover::new(Some(chip));
        pop.set_position(gtk::PositionType::Bottom);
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
        stack.set_size_request(340, -1);
        let switcher = gtk::StackSwitcher::new();
        switcher.set_stack(Some(&stack));
        switcher.set_homogeneous(true);
        // Separate tabs with air between them, not GTK's joined "linked" buttons.
        switcher.style_context().remove_class("linked");
        switcher.set_spacing(8);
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
            l.set_max_width_chars(40);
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
        let uses = |n: u64| match (n, en) {
            (0, _) => String::new(),
            (1, true) => "1 use".into(),
            (1, false) => "1 uso".into(),
            (n, true) => format!("{n} uses"),
            (n, false) => format!("{n} usos"),
        };
        let list = |v: &Value| v.as_array().cloned().unwrap_or_default();
        // The whole breakdown, scrolling past ~16 rows instead of cutting the list.
        let scrolled = |child: &gtk::Box| {
            let sw = gtk::ScrolledWindow::new(gtk::Adjustment::NONE, gtk::Adjustment::NONE);
            sw.set_policy(gtk::PolicyType::Never, gtk::PolicyType::Automatic);
            sw.set_propagate_natural_height(true);
            sw.set_max_content_height(320);
            sw.add(child);
            sw
        };
        let size = |t: u64| if t >= 1000 { format!("{:.1}k", t as f64 / 1000.0) } else { t.to_string() };
        let session = owner.session.clone();
        // Cuenta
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
            // Añadir, renombrar, volver a iniciar sesión o eliminar cuentas (12-nov).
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
        // MCPs
        let mcps = gtk::Box::new(gtk::Orientation::Vertical, 4);
        let down = data.as_ref().map_or(0, |d| list(&d["mcps"]["down"]).len());
        match &data {
            None => {
                mcps.pack_start(&note(if en { "Reading…" } else { "Leyendo…" }), false, false, 0);
            }
            Some(d) => {
                let up = list(&d["mcps"]["up"]);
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
                for m in list(&d["mcps"]["down"]) {
                    let why = m["why"].as_str().unwrap_or_default();
                    rows.pack_start(&row("#F25F5C", m["name"].as_str().unwrap_or_default(), why, true), false, false, 0);
                }
                for m in &up {
                    let calls = uses(m["calls"].as_u64().unwrap_or(0));
                    rows.pack_start(&row("#4ADE80", m["name"].as_str().unwrap_or_default(), &calls, false), false, false, 0);
                }
                mcps.pack_start(&scrolled(&rows), false, false, 0);
                if down > 0 {
                    mcps.pack_start(
                        &note(if en { "To reconnect: /mcp in the pane." } else { "Para reconectarlos: /mcp en el pane." }),
                        false,
                        false,
                        0,
                    );
                }
            }
        }
        let mcp_title = if down > 0 { format!("MCPs ({down})") } else { "MCPs".into() };
        stack.add_titled(&mcps, "mcp", &mcp_title);
        // Skills
        let skills = gtk::Box::new(gtk::Orientation::Vertical, 4);
        match &data {
            None => {
                skills.pack_start(&note(if en { "Reading…" } else { "Leyendo…" }), false, false, 0);
            }
            Some(d) => {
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
                        &note(if en { "None used in this conversation yet." } else { "Ninguna usada en esta conversación todavía." }),
                        false,
                        false,
                        0,
                    );
                }
                for s in &used {
                    let calls = uses(s["calls"].as_u64().unwrap_or(0));
                    skills.pack_start(&row("#3FC1C9", s["name"].as_str().unwrap_or_default(), &calls, false), false, false, 0);
                }
                skills.pack_start(&title(if en { "ALL · BY SIZE" } else { "TODAS · POR TAMAÑO" }), false, false, 0);
                let rows = gtk::Box::new(gtk::Orientation::Vertical, 0);
                for s in list(&d["skills"]["list"]) {
                    let tokens = size(s["tokens"].as_u64().unwrap_or(0));
                    rows.pack_start(&row("#5B6678", s["name"].as_str().unwrap_or_default(), &tokens, false), false, false, 0);
                }
                skills.pack_start(&scrolled(&rows), false, false, 0);
                if d["complete"] == false {
                    skills.pack_start(
                        &note(if en { "Partial history: some may be missing." } else { "Historial parcial: puede faltar alguna." }),
                        false,
                        false,
                        0,
                    );
                }
            }
        }
        stack.add_titled(&skills, "sk", "Skills");

        // Session exit actions: «Terminar sesión» (1 click) + «Terminar sesión y cerrar terminal» (2-click micro-confirm).
        let exit_sep = gtk::Separator::new(gtk::Orientation::Horizontal);
        exit_sep.set_margin_top(6);
        exit_sep.set_margin_bottom(4);
        outer.pack_start(&exit_sep, false, false, 0);

        let exit_box = gtk::Box::new(gtk::Orientation::Vertical, 4);
        let exit_only_btn = gtk::Button::with_label(if en {
            "End session"
        } else {
            "Terminar sesión"
        });
        exit_only_btn.style_context().add_class("acct-row");
        exit_only_btn.style_context().add_class("guard-exit-btn");
        {
            let weak = Rc::downgrade(self);
            let p = pop.clone();
            let s = session.clone();
            let pn = pane.to_string();
            exit_only_btn.connect_clicked(move |_| {
                p.popdown();
                if let Some(app) = weak.upgrade() {
                    app.request_exit_pane(&s, &pn, false);
                }
            });
        }
        exit_box.pack_start(&exit_only_btn, false, false, 0);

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
            let p = pop.clone();
            let s = session.clone();
            let pn = pane.to_string();
            let armed = Rc::new(Cell::new(false));
            let timer: Rc<RefCell<Option<glib::SourceId>>> = Rc::new(RefCell::new(None));
            exit_close_btn.connect_clicked(move |btn| {
                if armed.get() {
                    if let Some(tid) = timer.borrow_mut().take() {
                        tid.remove();
                    }
                    armed.set(false);
                    p.popdown();
                    if let Some(app) = weak.upgrade() {
                        app.request_exit_pane(&s, &pn, true);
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
        outer.pack_start(&exit_box, false, false, 0);

        pop.add(&outer);
        outer.show_all();
        stack.set_visible_child_name(if down > 0 || alias.is_empty() { "mcp" } else { "acct" });
        let weak = Rc::downgrade(self);
        pop.connect_closed(move |_| {
            if let Some(app) = weak.upgrade() {
                app.t17.chip_open.borrow_mut().take();
            }
        });
        *self.t17.chip_open.borrow_mut() = Some(pop.clone());
        pop.popup();
    }

    fn request_exit_pane(self: &Rc<Self>, session: &str, pane: &str, close_terminal: bool) {
        let dash = self.dash.clone();
        let sess = session.to_string();
        let pn = pane.to_string();
        let en = self.english.get();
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
                match result {
                    Ok((200, _)) => {
                        app.status.set_text(if close_terminal {
                            if en {
                                "Session ended and terminal closed"
                            } else {
                                "Sesión terminada y terminal cerrada"
                            }
                        } else if en {
                            "Session ended · terminal open"
                        } else {
                            "Sesión terminada · terminal libre"
                        });
                        app.refresh_pane_models();
                    }
                    _ => {
                        app.status.set_text(if en {
                            "Could not end session"
                        } else {
                            "No se pudo terminar la sesión"
                        });
                    }
                }
            },
        );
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
        assert_eq!(ok.icon_name, "check");
        assert_eq!(ok.color, "#3fb950");
        assert_eq!(ok.label, "OK 42k");
        assert!(ok.tooltip.contains("sin sleep"));
        assert!(ok.tooltip.contains("42k tok"));

        let warn = guard_badge_spec(
            Some(&json!({"status": "warn", "sleepActive": false, "tokens": 145_000, "label": "145k"})),
            false,
        );
        assert_eq!(warn.css_class, "guard-warn");
        assert_eq!(warn.color, "#fbbf24");
        assert_eq!(warn.label, "145k");

        let danger = guard_badge_spec(
            Some(&json!({"status": "danger", "sleepActive": true, "tokens": 10_000, "label": "sleep"})),
            false,
        );
        assert_eq!(danger.css_class, "guard-danger");
        assert_eq!(danger.color, "#f85149");
        assert_eq!(danger.label, "sleep");

        for spec in [&ok, &warn, &danger] {
            for emoji in ["⚡", "⚠", "🔴", "✅"] {
                assert!(!spec.label.contains(emoji));
                assert!(!spec.tooltip.contains(emoji));
            }
        }
    }
}
