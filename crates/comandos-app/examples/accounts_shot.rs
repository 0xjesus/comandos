//! Draws the pane's «Cuenta» popover off screen to PNGs, with the real desktop
//! CSS: the account list and the «Añadir, editar o eliminar cuentas» view.
//!
//! accounts_shot <dir> [theme] [button-style] [accounts]
use comandos_app::ui::accounts::Dialog;
use gtk::prelude::*;
use serde_json::json;
use std::{
    rc::Rc,
    sync::{Arc, atomic::AtomicBool},
    time::Duration,
};

// A box whose CSS name is "popover": a real popover only draws attached to a
// toplevel on screen, so this stands in for it with the same style rules.
mod imp {
    use gtk::subclass::prelude::*;
    #[derive(Default)]
    pub struct PopLike;
    #[glib::object_subclass]
    impl ObjectSubclass for PopLike {
        const NAME: &'static str = "AccountsShotPopLike";
        type Type = super::PopLike;
        type ParentType = gtk::Box;
        fn class_init(klass: &mut Self::Class) {
            klass.set_css_name("popover");
        }
    }
    impl ObjectImpl for PopLike {}
    impl WidgetImpl for PopLike {}
    impl ContainerImpl for PopLike {}
    impl BoxImpl for PopLike {}
}
glib::wrapper! {
    pub struct PopLike(ObjectSubclass<imp::PopLike>) @extends gtk::Box, gtk::Container, gtk::Widget, @implements gtk::Orientable;
}

fn pump(ms: u64) {
    let end = std::time::Instant::now() + Duration::from_millis(ms);
    while std::time::Instant::now() < end {
        while gtk::events_pending() {
            gtk::main_iteration();
        }
        std::thread::sleep(Duration::from_millis(5));
    }
}

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let dir = args.first().cloned().unwrap_or_else(|| ".".into());
    let theme_name = args.get(1).map(String::as_str).unwrap_or("noche");
    let style = args.get(2).map(String::as_str).unwrap_or("sutil");
    let count: usize = args.get(3).and_then(|n| n.parse().ok()).unwrap_or(4);
    gtk::init().expect("gtk");
    let theme = comandos_app::theme::desktop_theme(theme_name, &serde_json::Value::Null).expect("tema");
    let screen = gdk::Screen::default().expect("screen");
    for (css, priority) in [
        (comandos_app::theme::header_css(&theme), gtk::STYLE_PROVIDER_PRIORITY_APPLICATION),
        (comandos_app::theme::theme_css(&theme), gtk::STYLE_PROVIDER_PRIORITY_APPLICATION),
        (comandos_app::theme::button_style_css(style, &theme), gtk::STYLE_PROVIDER_PRIORITY_APPLICATION + 1),
    ] {
        let provider = gtk::CssProvider::new();
        provider.load_from_data(css.as_bytes()).expect("css");
        gtk::StyleContext::add_provider_for_screen(&screen, &provider, priority);
    }
    let names = ["main", "jesus-signara", "relotto-jesus", "jesus-relotto", "trabajo", "cliente-x", "otra"];
    let accounts: Vec<_> = names
        .iter()
        .take(count)
        .enumerate()
        .map(|(i, alias)| {
            let (week, fable, hours) = ([38, 9, 50, 0, 72, 95, 12][i], [50, 11, 75, 0, 20, 100, 3][i], [3, 0, 18, 0, 64, 88, 1][i]);
            json!({
                "alias": alias,
                "selectable": i != 3,
                "identity": if i == 3 { "" } else { "persona@ejemplo.com" },
                "limits": [
                    {"label": "Semana", "percent": week},
                    {"label": "Fable", "percent": fable},
                    {"label": "5 horas", "percent": hours},
                ],
            })
        })
        .collect();
    let data = json!({"accounts": accounts});
    let anchor = gtk::Button::new();
    let client = comandos_app::dash_client::DashClient::new(Some("http://127.0.0.1:9"), comandos_app::config::RunMode::Live).expect("client");
    let dialog = Dialog::new(&anchor, "fixture", "%1", "claude", Arc::new(AtomicBool::new(true)), client, false);
    // As with 900 px free under the button (the off-screen anchor has no window).
    dialog.max_height.set(comandos_app::ui::accounts::list_height_for(std::env::var("WIN_H").ok().and_then(|h| h.parse().ok()).unwrap_or(900)));
    let inner = dialog.pop.child().expect("child");
    dialog.pop.remove(&inner);
    let pop: PopLike = glib::Object::new();
    pop.style_context().add_class("acct-pop");
    pop.add(&inner);
    let window = gtk::OffscreenWindow::new();
    window.add(&pop);
    let clicked: Rc<dyn Fn(String, bool)> = Rc::new(|_, _| {});
    dialog.fill(&data, "jesus-signara", false, true, clicked);
    window.show_all();
    pump(500);
    let save = |name: &str| {
        let pixbuf = window.pixbuf().expect("pixbuf");
        let path = format!("{dir}/{name}.png");
        pixbuf.savev(&path, "png", &[]).expect("png");
        println!("{}x{} -> {path}", pixbuf.width(), pixbuf.height());
    };
    save("accounts-list");
    dialog.manage(&data, false, true, Rc::new(|_| {}));
    window.resize(1, 1);
    pump(500);
    save("accounts-manage");
}
