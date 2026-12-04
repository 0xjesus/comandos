//! Etiqueta de pestaña: dos canales de estado, favorito y edición en la tira.
use gdk::prelude::*;
use gtk::prelude::*;
use std::{
    cell::{Cell, RefCell},
    rc::Rc,
};
#[derive(Clone)]
pub struct TabLabel {
    pub item: gtk::EventBox,
    pub row: gtk::Box,
    /// The project's icon (or its letters), before the name.
    pub project: gtk::Image,
    /// The project's tint when Ajustes asks for it.
    pub tint: Rc<RefCell<Option<(String, gtk::CssProvider)>>>,
    /// The project icon in colour and in calm grey, and whether it is calm now
    /// («Calma total»: grey unless open, working or under the mouse).
    project_art: Rc<RefCell<Option<(gdk_pixbuf::Pixbuf, gdk_pixbuf::Pixbuf)>>>,
    project_calm: Rc<Cell<bool>>,
    hovered: Rc<Cell<bool>>,
    /// Its session works: a halo of `halo_rgb` breathes around the icon.
    working: Rc<Cell<bool>>,
    halo_rgb: Rc<Cell<(f64, f64, f64)>>,
    glow_level: Rc<Cell<u8>>,
    pub name: gtk::EventBox,
    pub text: gtk::Label,
    pub favorite: Option<gtk::Button>,
    pub close: Option<gtk::Button>,
    pub suggest: Option<gtk::Button>,
    pub indicator: gtk::Image,
    pub dot: gtk::EventBox,
    /// K5 marker (dot / ring), always 9×9 so the text never shifts.
    pub marker: gtk::DrawingArea,
    look: Rc<Cell<crate::feed::TileLook>>,
    ring_angle: Rc<Cell<f64>>,
    /// The working ring takes the project's colour (F · «Anillo del color»).
    ring_rgb: Rc<Cell<Option<(f64, f64, f64)>>>,
    /// The account the session runs on («signara»), after the model: a person
    /// mark and its short name. Hidden when the tool has a single account.
    account: gtk::Box,
    account_text: gtk::Label,
    /// «cuánto lleva»: minutes since the session started working, after the ring.
    elapsed: gtk::Label,
    work_since: Rc<Cell<f64>>,
    sticker: gtk::Label,
    state: Rc<RefCell<String>>,
    mark: Rc<RefCell<String>>,
    editing: Rc<Cell<bool>>,
    painted: Rc<RefCell<String>>,
    cache: Rc<RefCell<super::marks::IndicatorCache>>,
    favorite_on: Rc<Cell<bool>>,
    favorite_frame: Rc<Cell<usize>>,
    last_seconds: Rc<Cell<f64>>,
    english: Rc<Cell<bool>>,
}
impl TabLabel {
    pub fn diagnostic_state(&self) -> serde_json::Value {
        serde_json::json!({"state":*self.state.borrow(),"mark":*self.mark.borrow(),"editing":self.editing.get()})
    }
    pub fn new(text: &str, local: bool, closable: bool) -> Self {
        let item = gtk::EventBox::new();
        item.set_visible_window(true);
        item.style_context().add_class("strip-tab");
        let row = gtk::Box::new(gtk::Orientation::Horizontal, 8);
        row.set_margin_start(12);
        row.set_margin_end(12);
        let indicator = gtk::Image::new();
        let dot = gtk::EventBox::new();
        dot.set_visible_window(false);
        dot.add(&indicator);
        // Status lights are retired (11-oct): the AI indicator never shows.
        dot.set_no_show_all(true);
        row.pack_start(&dot, false, false, 0);
        let project = gtk::Image::new();
        project.set_no_show_all(true);
        project.set_valign(gtk::Align::Center);
        row.pack_start(&project, false, false, 0);
        let text = gtk::Label::new(Some(text));
        text.set_xalign(0.);
        text.set_ellipsize(pango::EllipsizeMode::End);
        text.set_max_width_chars(24);
        // The name keeps up to 10 letters when the tab is narrow; the model gives
        // way first (it ellipsizes down to «…»).
        text.set_width_chars(text.text().chars().count().min(10) as i32);
        text.style_context().add_class("tab-name");
        let name = gtk::EventBox::new();
        name.set_visible_window(false);
        name.add(&text);
        // The name never takes the spare room: a spacer does, so a narrow tab cuts the
        // model (ellipsized) only when there is really no room left, never with a gap.
        row.pack_start(&name, false, false, 0);
        let spacer = gtk::Box::new(gtk::Orientation::Horizontal, 0);
        row.pack_start(&spacer, true, true, 0);
        let model_icon = gtk::Image::new();
        model_icon.set_no_show_all(true);
        row.pack_start(&model_icon, false, false, 0);
        let model = gtk::Label::new(None);
        model.set_xalign(0.);
        model.style_context().add_class("tab-model");
        model.set_ellipsize(pango::EllipsizeMode::End);
        row.pack_start(&model, false, false, 0);
        // The account never ellipsizes: it is short, and the model gives way first.
        let account = gtk::Box::new(gtk::Orientation::Horizontal, 3);
        account.set_valign(gtk::Align::Center);
        account.set_no_show_all(true);
        let person = super::icons::image("user", 10, "#C9CDD6");
        person.set_opacity(0.55);
        person.set_valign(gtk::Align::Center);
        account.pack_start(&person, false, false, 0);
        let account_text = gtk::Label::new(None);
        account_text.set_xalign(0.);
        account_text.style_context().add_class("tab-model");
        account_text.style_context().add_class("tab-account");
        account.pack_start(&account_text, false, false, 0);
        person.show();
        account_text.show();
        row.pack_start(&account, false, false, 0);
        let look = Rc::new(Cell::new(crate::feed::TileLook::TODAY));
        let ring_angle = Rc::new(Cell::new(0.));
        let ring_rgb: Rc<Cell<Option<(f64, f64, f64)>>> = Rc::new(Cell::new(None));
        let marker = gtk::DrawingArea::new();
        marker.set_size_request(crate::feed::MARKER_SIZE, crate::feed::MARKER_SIZE);
        marker.set_valign(gtk::Align::Center);
        marker.set_halign(gtk::Align::Center);
        marker.style_context().add_class("k5-mark");
        {
            let look = look.clone();
            let angle = ring_angle.clone();
            let rgb = ring_rgb.clone();
            marker.connect_draw(move |area, cr| {
                draw_marker(area, cr, look.get().marker, angle.get(), rgb.get());
                glib::Propagation::Stop
            });
        }
        // Ring and time are one group that never shrinks: the row's 8 px from the
        // model, 4 px between ring and time, a fixed width so the digits do not jump.
        let work = gtk::Box::new(gtk::Orientation::Horizontal, 4);
        work.set_valign(gtk::Align::Center);
        work.pack_start(&marker, false, false, 0);
        let elapsed = gtk::Label::new(None);
        elapsed.set_xalign(0.);
        elapsed.set_width_chars(6);
        elapsed.set_valign(gtk::Align::Center);
        elapsed.style_context().add_class("tab-elapsed");
        elapsed.set_no_show_all(true);
        work.pack_start(&elapsed, false, false, 0);
        row.pack_start(&work, false, false, 0);
        let sticker = gtk::Label::new(None);
        sticker.set_valign(gtk::Align::Center);
        sticker.style_context().add_class("tab-sticker");
        sticker.set_no_show_all(true);
        let suggest = (!local).then(|| {
            row.pack_start(&sticker, false, false, 0);
            let b = gtk::Button::with_label("¿Hecho? ✓");
            b.set_relief(gtk::ReliefStyle::None);
            b.set_focus_on_click(false);
            b.style_context().add_class("tab-suggest");
            b.set_no_show_all(true);
            b.set_valign(gtk::Align::Center);
            row.pack_start(&b, false, false, 0);
            b
        });
        // Favorites are retired (11-oct): no star on tabs.
        let favorite: Option<gtk::Button> = None;
        let close = closable.then(|| {
            let b = gtk::Button::new();
            b.set_image(Some(&super::icons::image("close", 12, "#AAAAAA")));
            b.set_relief(gtk::ReliefStyle::None);
            b.style_context().add_class("tabclose");
            b.set_valign(gtk::Align::Center);
            row.pack_start(&b, false, false, 0);
            b
        });
        item.add(&row);
        item.add_events(
            gdk::EventMask::ENTER_NOTIFY_MASK
                | gdk::EventMask::LEAVE_NOTIFY_MASK
                | gdk::EventMask::BUTTON_PRESS_MASK,
        );
        let project_art: Rc<RefCell<Option<(gdk_pixbuf::Pixbuf, gdk_pixbuf::Pixbuf)>>> = Rc::new(RefCell::new(None));
        let project_calm = Rc::new(Cell::new(true));
        let hovered = Rc::new(Cell::new(false));
        {
            let (art, calm, hover, image) = (project_art.clone(), project_calm.clone(), hovered.clone(), project.clone());
            item.connect_enter_notify_event(move |w, _| {
                w.set_state_flags(gtk::StateFlags::PRELIGHT, false);
                hover.set(true);
                show_project(&image, &art, calm.get(), true, None);
                glib::Propagation::Proceed
            });
        }
        {
            let (art, calm, hover, image) = (project_art.clone(), project_calm.clone(), hovered.clone(), project.clone());
            item.connect_leave_notify_event(move |w, e| {
                if e.detail() != gdk::NotifyType::Inferior {
                    w.unset_state_flags(gtk::StateFlags::PRELIGHT);
                    hover.set(false);
                    show_project(&image, &art, calm.get(), false, None);
                }
                glib::Propagation::Proceed
            });
        }
        let out = Self {
            item,
            row,
            project,
            tint: Rc::new(RefCell::new(None)),
            project_art,
            project_calm,
            hovered,
            working: Rc::new(Cell::new(false)),
            halo_rgb: Rc::new(Cell::new((0.55, 0.49, 1.0))),
            glow_level: Rc::new(Cell::new(u8::MAX)),
            name,
            text,
            favorite,
            close,
            suggest,
            indicator,
            dot,
            marker,
            look,
            ring_angle,
            ring_rgb,
            account,
            account_text,
            elapsed,
            work_since: Rc::new(Cell::new(0.)),
            sticker,
            state: Rc::new(RefCell::new(String::new())),
            mark: Rc::new(RefCell::new("none".into())),
            editing: Rc::new(Cell::new(false)),
            painted: Rc::new(RefCell::new(String::new())),
            cache: Rc::new(RefCell::new(super::marks::IndicatorCache::default())),
            favorite_on: Rc::new(Cell::new(false)),
            favorite_frame: Rc::new(Cell::new(usize::MAX)),
            last_seconds: Rc::new(Cell::new(0.)),
            english: Rc::new(Cell::new(false)),
        };
        out.item.show_all();
        out.paint(0.);
        out
    }
    /// The project's icon. `calm` draws it in shade («En sombra») until the mouse is
    /// over it; `working` makes a halo of `rgb` breathe around it («Halo que respira»).
    pub fn set_project(&self, color: &gdk_pixbuf::Pixbuf, calm: bool, working: bool, rgb: (f64, f64, f64)) {
        let same = self.project_art.borrow().as_ref().is_some_and(|(c, _)| c == color);
        if !same {
            let shade = shade_pixbuf(color).unwrap_or_else(|| color.clone());
            *self.project_art.borrow_mut() = Some((color.clone(), shade));
        } else if self.project_calm.get() == calm && self.working.get() == working && self.halo_rgb.get() == rgb {
            return;
        }
        self.project_calm.set(calm);
        self.working.set(working);
        self.halo_rgb.set(rgb);
        self.glow_level.set(u8::MAX);
        show_project(&self.project, &self.project_art, calm, self.hovered.get(), None);
        self.project.show();
    }
    /// One beat of the halo (the window's animation tick).
    fn breathe(&self, seconds: f64) {
        if !self.working.get() || self.project_art.borrow().is_none() {
            return;
        }
        // Ten levels of glow: the icon is redrawn only when the level changes (about
        // 8 times a second), not on every tick; a smooth breath for a fraction of
        // the CPU.
        let glow = 0.5 - 0.5 * (std::f64::consts::TAU * seconds / 2.4).cos();
        let level = (glow * 10.).round() as u8;
        if self.glow_level.replace(level) == level {
            return;
        }
        let glow = f64::from(level) / 10.;
        show_project(&self.project, &self.project_art, self.project_calm.get(), self.hovered.get(), Some((glow, self.halo_rgb.get())));
    }
    /// The account after the model: `text` is its short name («signara»), empty to
    /// hide it; `tip` names the full aliases.
    pub fn set_account(&self, text: &str, tip: &str) {
        if self.account_text.text() != text {
            self.account_text.set_text(text);
        }
        self.account.set_tooltip_text((!tip.is_empty()).then_some(tip));
        if text.is_empty() {
            self.account.hide();
        } else {
            self.account.show();
        }
    }
    pub fn widget(&self) -> gtk::Widget {
        self.item.clone().upcast()
    }
    pub fn set_language(&self, english: bool) {
        self.english.set(english);
        self.set_favorite(self.favorite_on.get());
        self.paint(self.last_seconds.get());
    }
    pub fn set_text(&self, text: &str) {
        self.text.set_text(text);
        self.text.set_width_chars(text.chars().count().min(10) as i32);
    }
    pub fn set_favorite(&self, value: bool) {
        if let Some(b) = &self.favorite {
            b.set_tooltip_text(Some(match (self.english.get(), value) {
                (true, true) => "Remove from favorites",
                (true, false) => "Add to favorites",
                (false, true) => "Quitar de favoritos",
                (false, false) => "Marcar como favorita",
            }));
            if self.favorite_on.replace(value) == value {
                return;
            }

            self.favorite_frame.set(usize::MAX);
            b.set_label(if value { "" } else { "☆" });
            if !value {
                b.set_image(gtk::Image::NONE);
            } else {
                self.paint_favorite(0.);
            }
            if value {
                b.style_context().add_class("favorite");
                b.set_opacity(1.);
            } else {
                b.style_context().remove_class("favorite");
            }
        }
    }
    /// K5 state from `/session-feed`: one class on the tile and the marker.
    pub fn set_look(&self, look: crate::feed::TileLook) {
        if self.look.replace(look) == look && self.k5_class_matches(look.class) {
            return;
        }
        let context = self.item.style_context();
        for class in crate::feed::K5_CLASSES {
            if Some(class) != look.class {
                context.remove_class(class);
            }
        }
        if let Some(class) = look.class {
            context.add_class(class);
        }
        // «Te pregunta» paints the tile in the brand colour with dark text: the
        // project's tint (a provider above the app's CSS) would lay a dark wash over
        // it and leave black text on a dark tile. It comes back with the next paint.
        if look.class == Some("k5-ask") {
            if let Some((_, tint)) = self.tint.borrow_mut().take() {
                context.remove_provider(&tint);
            }
        }
        self.marker.queue_draw();
    }
    fn k5_class_matches(&self, class: Option<&str>) -> bool {
        let context = self.item.style_context();
        crate::feed::K5_CLASSES
            .iter()
            .all(|c| context.has_class(c) == (Some(*c) == class))
    }
    pub fn look(&self) -> crate::feed::TileLook {
        self.look.get()
    }
    /// Linked hover with the web feed row (border 35 %, background +7 %).
    pub fn set_highlight(&self, on: bool) {
        let context = self.item.style_context();
        if on {
            context.add_class(crate::feed::HIGHLIGHT_CLASS);
        } else {
            context.remove_class(crate::feed::HIGHLIGHT_CLASS);
        }
    }
    /// F · the ring in the project's colour and how long it has been working.
    /// `since` is 0 when the session does not work (the time hides).
    pub fn set_work(&self, since: f64, rgb: Option<(f64, f64, f64)>) {
        if self.ring_rgb.replace(rgb) != rgb {
            self.marker.queue_draw();
        }
        self.work_since.set(since);
        self.show_elapsed();
    }
    pub fn ring_color(&self) -> Option<(f64, f64, f64)> {
        self.ring_rgb.get()
    }
    fn show_elapsed(&self) {
        let since = self.work_since.get();
        let working = since > 0. && self.look.get().marker == crate::feed::Marker::Ring;
        if !working {
            if self.elapsed.is_visible() {
                self.elapsed.hide();
            }
            return;
        }
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_or(0., |d| d.as_secs_f64());
        let text = crate::feed::worked(now, since);
        // Painted in the project's colour, like the ring (markup, no provider per tab).
        let markup = match self.ring_rgb.get() {
            Some((r, g, b)) => {
                let hex = |v: f64| (v.clamp(0., 1.) * 255.).round() as u8;
                format!(
                    "<span foreground=\"#{:02X}{:02X}{:02X}\">{}</span>",
                    hex(r),
                    hex(g),
                    hex(b),
                    glib::markup_escape_text(&text)
                )
            }
            None => glib::markup_escape_text(&text).to_string(),
        };
        if self.elapsed.label() != markup {
            self.elapsed.set_markup(&markup);
            self.elapsed.set_tooltip_text(Some(&if self.english.get() {
                format!("Working for {text}")
            } else {
                format!("Lleva {text} trabajando")
            }));
        }
        if !self.elapsed.is_visible() {
            self.elapsed.show();
        }
    }
    /// Advance the working ring; only redraws the 9 px slot.
    pub fn spin(&self, angle: f64) -> bool {
        if self.look.get().marker != crate::feed::Marker::Ring {
            return false;
        }
        self.ring_angle.set(angle);
        self.marker.queue_draw();
        true
    }
    pub fn set_state(&self, state: &str) {
        if *self.state.borrow() == state {
            return;
        }
        *self.state.borrow_mut() = state.into();
        self.paint(self.last_seconds.get());
    }
    pub fn set_mark(&self, mark: &str) {
        if *self.mark.borrow() == mark {
            return;
        }
        *self.mark.borrow_mut() = mark.into();
        self.paint(self.last_seconds.get());
    }
    pub fn paint(&self, seconds: f64) {
        self.breathe(seconds);
        if self.work_since.get() > 0. {
            self.show_elapsed();
        }
        self.last_seconds.set(seconds);
        // Hecho / Aparcado / Esperando and «¿Hecho? ✓» are retired (11-oct).
        self.sticker.hide();
        if let Some(suggest) = &self.suggest {
            suggest.hide();
        }
        if !self.dot.is_visible() {
            return;
        }
        self.paint_favorite(seconds);
        use comandos_core::work_marks as marks;
        let state = marks::ai_status(&self.state.borrow());
        let scale = self.indicator.scale_factor().max(1);
        let frame = marks::ai_frame_index(state, seconds).unwrap_or(0);
        let signature = format!(
            "{state}:{scale}:{frame}:{}:{}",
            self.mark.borrow(),
            self.english.get()
        );
        if *self.painted.borrow() == signature {
            return;
        }
        *self.painted.borrow_mut() = signature;
        if let Some(pb) =
            self.cache
                .borrow_mut()
                .pixbuf(&format!("ai:{state}"), None, frame, scale, None)
        {
            if let Some(surface) = pb.create_surface(scale, self.indicator.window().as_ref()) {
                self.indicator.set_from_surface(Some(&surface));
            } else {
                self.indicator.set_from_pixbuf(Some(&pb));
            }
        }
        self.indicator.set_tooltip_text(Some(&format!(
            "IA: {}",
            marks::ai_label(state, self.english.get())
        )));
    }
    fn paint_favorite(&self, seconds: f64) {
        if !self.favorite_on.get() {
            return;
        }
        let frame = comandos_core::work_marks::frame_index("favorite", seconds).unwrap_or(0);
        if self.favorite_frame.replace(frame) == frame {
            return;
        }
        if let Some(button) = &self.favorite
            && let Some(pb) = self.cache.borrow_mut().pixbuf(
                "favorite",
                None,
                frame,
                self.indicator.scale_factor().max(1),
                None,
            )
        {
            button.set_image(Some(&gtk::Image::from_pixbuf(Some(&pb))));
            button.set_always_show_image(true);
        }
    }
    pub fn begin_rename(&self, save: Rc<dyn Fn(String)>) {
        if self.editing.replace(true) {
            return;
        }
        let entry = gtk::Entry::new();
        let current = self.text.text().to_string();
        entry.set_text(&current);
        let n = (current.chars().count() + 1).clamp(6, 28) as i32;
        entry.set_width_chars(n);
        entry.set_max_width_chars(n);
        entry.set_has_frame(false);
        entry.set_alignment(0.);
        entry.style_context().add_class("tab-rename");
        self.name.hide();
        self.row.pack_start(&entry, false, false, 0);
        self.row.reorder_child(&entry, 1);
        entry.show();
        entry.grab_focus();
        entry.select_region(0, -1);
        let weak = entry.downgrade();
        let row = self.row.downgrade();
        let name = self.name.clone();
        let editing = self.editing.clone();
        let finish: Rc<dyn Fn(bool)> = Rc::new(move |accept| {
            if !editing.replace(false) {
                return;
            }
            if let Some(entry) = weak.upgrade() {
                let value = entry.text().trim().to_string();
                if let Some(row) = row.upgrade() {
                    row.remove(&entry);
                }
                name.show();
                if accept && !value.is_empty() && value != current {
                    save(value);
                }
            }
        });
        let f = finish.clone();
        entry.connect_activate(move |_| f(true));
        let f = finish.clone();
        entry.connect_focus_out_event(move |_, _| {
            f(true);
            glib::Propagation::Proceed
        });
        entry.connect_key_press_event(move |_, e| {
            if matches!(
                e.keyval(),
                gdk::keys::constants::Return | gdk::keys::constants::KP_Enter
            ) {
                finish(true);
                glib::Propagation::Stop
            } else if e.keyval() == gdk::keys::constants::Escape {
                finish(false);
                glib::Propagation::Stop
            } else {
                glib::Propagation::Proceed
            }
        });
    }
}
/// Marker colour comes from CSS (`.k5-mark { color }`), so every theme applies.
fn draw_marker(
    area: &gtk::DrawingArea,
    cr: &cairo::Context,
    marker: crate::feed::Marker,
    angle: f64,
    project: Option<(f64, f64, f64)>,
) {
    use crate::feed::Marker;
    if marker == Marker::None {
        return;
    }
    let color = area.style_context().color(area.state_flags());
    let (w, h) = (
        f64::from(area.allocated_width()),
        f64::from(area.allocated_height()),
    );
    let (cx, cy) = (w / 2., h / 2.);
    match marker {
        Marker::Ask | Marker::Dot => {
            cr.set_source_rgba(color.red(), color.green(), color.blue(), color.alpha());
            cr.arc(cx, cy, 3.5, 0., std::f64::consts::TAU);
            let _ = cr.fill();
        }
        Marker::Ring => {
            // 9 px ring, 1.5 px line, a quarter missing at the top: in the
            // project's colour at 85 %, or the theme's at 60 % without one.
            match project {
                Some((r, g, b)) => cr.set_source_rgba(r, g, b, 0.85),
                None => cr.set_source_rgba(
                    color.red(),
                    color.green(),
                    color.blue(),
                    color.alpha() * 0.6,
                ),
            }
            cr.set_line_width(1.5);
            let quarter = std::f64::consts::FRAC_PI_4;
            let start = -quarter + angle;
            cr.arc(cx, cy, 3.75, start, start + 6. * quarter);
            let _ = cr.stroke();
        }
        Marker::None => {}
    }
}
pub fn tab_label(label: &str, favorite: bool) -> gtk::Box {
    let tab = TabLabel::new(label, false, true);
    tab.set_favorite(favorite);
    tab.row.clone()
}

/// Side of the canvas the project icon sits in: room for its halo, the same for all.
const CANVAS: i32 = 24;

/// «En sombra»: the colours stay, a bit less saturated and darker (≈ CSS
/// `brightness(.62) saturate(.8)`).
fn shade_pixbuf(color: &gdk_pixbuf::Pixbuf) -> Option<gdk_pixbuf::Pixbuf> {
    let out = color.copy()?;
    color.saturate_and_pixelate(&out, 0.8, false);
    let (w, h, stride, n) = (out.width() as usize, out.height() as usize, out.rowstride() as usize, out.n_channels() as usize);
    let mut bytes = out.read_pixel_bytes().to_vec();
    for y in 0..h {
        for x in 0..w {
            let i = y * stride + x * n;
            for c in 0..3 {
                if let Some(v) = bytes.get_mut(i + c) {
                    *v = (f64::from(*v) * 0.62).round() as u8;
                }
            }
        }
    }
    Some(gdk_pixbuf::Pixbuf::from_bytes(&glib::Bytes::from_owned(bytes), out.colorspace(), out.has_alpha(), out.bits_per_sample(), out.width(), out.height(), out.rowstride()))
}

/// The icon centred in its canvas, in colour or in shade, with the halo's glow
/// (0–1 and its colour) behind it when its session works.
fn show_project(
    image: &gtk::Image,
    art: &RefCell<Option<(gdk_pixbuf::Pixbuf, gdk_pixbuf::Pixbuf)>>,
    calm: bool,
    hovered: bool,
    halo: Option<(f64, (f64, f64, f64))>,
) {
    let Some((color, shade)) = &*art.borrow() else { return };
    let icon = if calm && !hovered { shade } else { color };
    let Ok(surface) = cairo::ImageSurface::create(cairo::Format::ARgb32, CANVAS, CANVAS) else { return };
    if let Ok(cr) = cairo::Context::new(&surface) {
        let mid = f64::from(CANVAS) / 2.0;
        if let Some((glow, (r, g, b))) = halo.filter(|(g, _)| *g > 0.01) {
            let gradient = cairo::RadialGradient::new(mid, mid, f64::from(icon.width()) / 2.0 - 1.0, mid, mid, mid);
            gradient.add_color_stop_rgba(0.0, r, g, b, 0.75 * glow);
            gradient.add_color_stop_rgba(1.0, r, g, b, 0.0);
            let _ = cr.set_source(&gradient);
            cr.arc(mid, mid, mid, 0.0, std::f64::consts::TAU);
            let _ = cr.fill();
        }
        let (x, y) = (f64::from(CANVAS - icon.width()) / 2.0, f64::from(CANVAS - icon.height()) / 2.0);
        cr.set_source_pixbuf(icon, x, y);
        let _ = cr.paint();
    }
    if let Some(pixbuf) = gdk::pixbuf_get_from_surface(&surface, 0, 0, CANVAS, CANVAS) {
        image.set_from_pixbuf(Some(&pixbuf));
    }
    image.set_opacity(1.0);
}
