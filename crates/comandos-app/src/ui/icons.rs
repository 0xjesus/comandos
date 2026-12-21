//! SVG de la misma familia Lucide que el escritorio Python y el tablero.
use gtk::prelude::*;
pub fn image(name: &str, pixels: i32, color: &str) -> gtk::Image {
    let svg = match name {
        "plus" => include_str!("../../../../dash/icons/plus.svg"),
        "terminal" => include_str!("../../../../dash/icons/terminal.svg"),
        "chat" => include_str!("../../../../dash/icons/chat.svg"),
        "deck" => include_str!("../../../../dash/icons/deck.svg"),
        "arrow-up-down" => include_str!("../../../../dash/icons/arrow-up-down.svg"),
        "rows" => include_str!("../../../../dash/icons/rows.svg"),
        "chevron-left" => include_str!("../../../../dash/icons/chevron-left.svg"),
        "chevron-right" => include_str!("../../../../dash/icons/chevron-right.svg"),
        "chevron-up" => include_str!("../../../../dash/icons/chevron-up.svg"),
        "chevron-down" => include_str!("../../../../dash/icons/chevron-down.svg"),
        "panel-left" => include_str!("../../../../dash/icons/panel-left.svg"),
        "close" => include_str!("../../../../dash/icons/close.svg"),
        "minimize" => include_str!("../../../../dash/icons/minimize.svg"),
        "maximize" => include_str!("../../../../dash/icons/maximize.svg"),
        "timer" => include_str!("../../../../dash/icons/timer.svg"),
        "bell" => include_str!("../../../../dash/icons/bell.svg"),
        "settings" => include_str!("../../../../dash/icons/settings.svg"),
        "folder-open" => include_str!("../../../../dash/icons/folder-open.svg"),
        "file" => include_str!("../../../../dash/icons/file.svg"),
        "copy" => include_str!("../../../../dash/icons/copy.svg"),
        "external-link" => include_str!("../../../../dash/icons/external-link.svg"),
        "sparkles" => include_str!("../../../../dash/icons/sparkles.svg"),
        "columns" => include_str!("../../../../dash/icons/columns.svg"),
        "layers" => include_str!("../../../../dash/icons/layers.svg"),
        "eye" => include_str!("../../../../dash/icons/eye.svg"),
        "eye-off" => include_str!("../../../../dash/icons/eye-off.svg"),
        "omp" => include_str!("../../../../dash/icons/omp.svg"),
        "muse" => include_str!("../../../../dash/icons/muse.svg"),
        "user" => include_str!("../../../../dash/icons/user.svg"),
        "terminal-clean" => "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"18\" height=\"18\" viewBox=\"0 0 24 24\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"2\" stroke-linecap=\"round\" stroke-linejoin=\"round\"><rect x=\"2\" y=\"4\" width=\"20\" height=\"16\" rx=\"3\"/><path d=\"m6 9 3 3-3 3\"/><path d=\"m14.5 9.5 4 4\"/><path d=\"m18.5 9.5-4 4\"/></svg>",

        _ => return gtk::Image::from_icon_name(Some(name), gtk::IconSize::SmallToolbar),
    };
    let svg = svg.replace("currentColor", color);
    if let Ok(loader) = gdk_pixbuf::PixbufLoader::with_type("svg") {
        loader.set_size(pixels, pixels);
        if loader.write(svg.as_bytes()).is_ok() && loader.close().is_ok() {
            return gtk::Image::from_pixbuf(loader.pixbuf().as_ref());
        }
    }
    gtk::Image::from_icon_name(Some(name), gtk::IconSize::SmallToolbar)
}
/// The logo of a tool (Claude, Codex, OpenCode, Oh My Pi, Antigravity, Grok), the
/// same files the web draws. `None` for a terminal or an unknown tool.
pub fn logo_svg(agent: &str) -> Option<&'static str> {
    Some(match agent {
        "claude" => include_str!("../../../../dash/icons/logo-claude.svg"),
        "codex" => include_str!("../../../../dash/icons/logo-codex.svg"),
        "grok" => include_str!("../../../../dash/icons/logo-grok.svg"),
        "opencode" => include_str!("../../../../dash/icons/logo-opencode.svg"),
        "agy" => include_str!("../../../../dash/icons/logo-agy.svg"),
        "omp" => include_str!("../../../../dash/icons/logo-omp.svg"),
        "muse" => include_str!("../../../../dash/icons/logo-muse.svg"),
        _ => return None,
    })
}

pub fn logo_pixbuf(agent: &str, pixels: i32, color: &str) -> Option<gdk_pixbuf::Pixbuf> {
    let svg = logo_svg(agent)?.replace("currentColor", color);
    let loader = gdk_pixbuf::PixbufLoader::with_type("svg").ok()?;
    loader.set_size(pixels, pixels);
    loader.write(svg.as_bytes()).ok()?;
    loader.close().ok()?;
    loader.pixbuf()
}

/// A `data:image/…;base64,…` project icon as a square pixbuf of `pixels`.
pub fn data_pixbuf(src: &str, pixels: i32) -> Option<gdk_pixbuf::Pixbuf> {
    use base64::Engine;
    let (head, body) = src.strip_prefix("data:")?.split_once(";base64,")?;
    let kind = match head {
        "image/svg+xml" => "svg",
        "image/x-icon" => "ico",
        _ => "png",
    };
    let bytes = base64::engine::general_purpose::STANDARD.decode(body).ok()?;
    let loader = gdk_pixbuf::PixbufLoader::with_type(kind).ok()?;
    if kind == "svg" {
        loader.set_size(pixels, pixels);
    }
    loader.write(&bytes).ok()?;
    loader.close().ok()?;
    let pixbuf = loader.pixbuf()?;
    if pixbuf.width() == pixels && pixbuf.height() == pixels {
        return Some(pixbuf);
    }
    // Keep its proportions: a wide logo is not squashed into a square.
    let (w, h) = (pixbuf.width().max(1), pixbuf.height().max(1));
    let k = f64::from(pixels) / f64::from(w.max(h));
    let (nw, nh) = (((f64::from(w) * k).round() as i32).max(1), ((f64::from(h) * k).round() as i32).max(1));
    pixbuf.scale_simple(nw, nh, gdk_pixbuf::InterpType::Bilinear)
}

/// The rounded square every project icon lives in («H · como Android»): 30 % corners.
fn rounded_square(cr: &cairo::Context, w: f64) {
    let rad = w * 0.3;
    cr.new_sub_path();
    cr.arc(w - rad, rad, rad, -std::f64::consts::FRAC_PI_2, 0.0);
    cr.arc(w - rad, w - rad, rad, 0.0, std::f64::consts::FRAC_PI_2);
    cr.arc(rad, w - rad, rad, std::f64::consts::FRAC_PI_2, std::f64::consts::PI);
    cr.arc(rad, rad, rad, std::f64::consts::PI, 1.5 * std::f64::consts::PI);
    cr.close_path();
}

/// A project icon as an Android launcher icon: `full` (it has its own background)
/// fills the rounded square to the edges; a bare logo goes at 78 % on a square of
/// the project's colour mixed into the dark panel (26 %), like the web and the phone.
/// A bare logo in dark ink (`dark`) goes on a light square instead.
pub fn shaped_pixbuf(icon: &gdk_pixbuf::Pixbuf, pixels: i32, full: bool, dark: bool, color: &str) -> Option<gdk_pixbuf::Pixbuf> {
    let hex = |i: usize| color.get(i..i + 2).and_then(|h| u8::from_str_radix(h, 16).ok()).map_or(0.55, |v| f64::from(v) / 255.0);
    let surface = cairo::ImageSurface::create(cairo::Format::ARgb32, pixels, pixels).ok()?;
    {
        let cr = cairo::Context::new(&surface).ok()?;
        let w = f64::from(pixels);
        rounded_square(&cr, w);
        if !full {
            let (k, base) = if dark { (0.10, (238.0, 241.0, 246.0)) } else { (0.26, (16.0, 20.0, 29.0)) };
            let mix = |c: f64, b: f64| b / 255.0 + (c - b / 255.0) * k;
            cr.set_source_rgb(mix(hex(1), base.0), mix(hex(3), base.1), mix(hex(5), base.2));
            cr.fill_preserve().ok()?;
        }
        cr.clip();
        let (iw, ih) = (f64::from(icon.width().max(1)), f64::from(icon.height().max(1)));
        let target = if full { w } else { w * 0.78 };
        let scale = if full { (target / iw).max(target / ih) } else { (target / iw).min(target / ih) };
        cr.translate((w - iw * scale) / 2.0, (w - ih * scale) / 2.0);
        cr.scale(scale, scale);
        cr.set_source_pixbuf(icon, 0.0, 0.0);
        cr.paint().ok()?;
    }
    gdk::pixbuf_get_from_surface(&surface, 0, 0, pixels, pixels)
}

/// A project without an icon: its two letters on its colour, rounded like an icon.
pub fn letters_pixbuf(letters: &str, color: &str, pixels: i32) -> Option<gdk_pixbuf::Pixbuf> {
    let hex = |i: usize| color.get(i..i + 2).and_then(|h| u8::from_str_radix(h, 16).ok()).map(|v| f64::from(v) / 255.0);
    let (r, g, b) = (hex(1)?, hex(3)?, hex(5)?);
    let surface = cairo::ImageSurface::create(cairo::Format::ARgb32, pixels, pixels).ok()?;
    {
        let cr = cairo::Context::new(&surface).ok()?;
        let w = f64::from(pixels);
        rounded_square(&cr, w);
        cr.set_source_rgb(r, g, b);
        cr.fill().ok()?;
        // Pango, so an emoji is drawn in colour too.
        let layout = pangocairo::functions::create_layout(&cr);
        let mut font = pango::FontDescription::from_string("Sans Bold");
        font.set_absolute_size(w * 0.42 * f64::from(pango::SCALE));
        layout.set_font_description(Some(&font));
        layout.set_text(letters);
        let (_, logical) = layout.pixel_extents();
        cr.set_source_rgb(1.0, 1.0, 1.0);
        cr.move_to((w - f64::from(logical.width())) / 2.0 - f64::from(logical.x()), (w - f64::from(logical.height())) / 2.0 - f64::from(logical.y()));
        pangocairo::functions::show_layout(&cr, &layout);
    }
    gdk::pixbuf_get_from_surface(&surface, 0, 0, pixels, pixels)
}

pub fn button(name: &str, pixels: i32, tooltip: &str) -> gtk::Button {
    let button = gtk::Button::new();
    button.set_widget_name(name);
    button.set_image(Some(&image(name, pixels, "#AAAAAA")));
    button.set_always_show_image(true);
    button.set_relief(gtk::ReliefStyle::None);
    button.style_context().add_class("tabplus");
    button.set_tooltip_text(Some(tooltip));
    button
}
