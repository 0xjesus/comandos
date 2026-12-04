//! Draws the desktop chat page off screen (no window is shown) to a PNG, with WebKit,
//! from a saved `/chat/transcript` answer: `{"messages":[{r,t,h}], "ask":…, "busy":…}`.
//!
//! chat_shot <transcript.json> <out.png> [width] [height] [theme]
//!
//! With `CHAT_SPEAK_MP3=<file.mp3>` it also presses «Leer» on the first answer
//! (muted), answers the page's request with that audio as the app does, and prints
//! what the button did: it must say «reading» and then come back by itself.
//!
//! With `CHAT_EVAL`, a dictation's recording (`stt`) is saved to `CHAT_STT_OUT` (a
//! WAV) and answered with `CHAT_STT_TEXT`, as the app does with the server's text;
//! every message the page sends (`send`) is printed.
use comandos_app::ui::chat_page;
use gtk::prelude::*;
use serde_json::{Value, json};
use std::{cell::RefCell, rc::Rc, time::Duration};
use webkit2gtk::WebViewExt;

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let [input, out, rest @ ..] = args.as_slice() else {
        eprintln!("uso: chat_shot <transcript.json> <out.png> [ancho] [alto] [tema]");
        std::process::exit(2);
    };
    let width: i32 = rest.first().and_then(|w| w.parse().ok()).unwrap_or(1100);
    let height: i32 = rest.get(1).and_then(|h| h.parse().ok()).unwrap_or(900);
    let theme_name = rest.get(2).map(String::as_str).unwrap_or("noche");
    gtk::init().expect("gtk");
    let data: Value = serde_json::from_str(&std::fs::read_to_string(input).expect("json")).expect("json");
    let theme = comandos_app::theme::desktop_theme(theme_name, &Value::Null).expect("tema");
    let ready = Rc::new(RefCell::new(false));
    let flag = ready.clone();
    let asked: Rc<RefCell<Vec<u64>>> = Rc::default();
    let seen: Rc<RefCell<Vec<String>>> = Rc::default();
    let (asks, probes) = (asked.clone(), seen.clone());
    let dictations: Rc<RefCell<Vec<u64>>> = Rc::default();
    let heard = dictations.clone();
    let view = chat_page::view(move |m| {
        match m["type"].as_str() {
            Some("ready") => *flag.borrow_mut() = true,
            Some("speak") => asks.borrow_mut().extend(m["id"].as_u64()),
            Some("probe") => probes.borrow_mut().push(m["class"].as_str().unwrap_or("").to_owned()),
            Some("stt") => {
                use base64::Engine;
                let audio = base64::engine::general_purpose::STANDARD.decode(m["audio"].as_str().unwrap_or("")).unwrap_or_default();
                println!("stt: {} bytes de WAV", audio.len());
                if let Ok(out) = std::env::var("CHAT_STT_OUT") {
                    let _ = std::fs::write(out, audio);
                }
                heard.borrow_mut().extend(m["id"].as_u64());
            }
            Some("send") => println!("send: {}", m["text"].as_str().unwrap_or("")),
            _ => {}
        }
    });
    view.set_size_request(width, height);
    // `CHAT_WINDOW=real`: a real window outside the screen that never takes the focus
    // (WebKit opens the microphone only for a page shown in a real window).
    let _window: gtk::Widget = if std::env::var("CHAT_WINDOW").as_deref() == Ok("real") {
        let w = gtk::Window::new(gtk::WindowType::Toplevel);
        w.set_accept_focus(false);
        w.set_focus_on_map(false);
        w.set_skip_taskbar_hint(true);
        w.set_skip_pager_hint(true);
        w.set_decorated(false);
        w.move_(-4000, -4000);
        w.add(&view);
        w.show_all();
        w.move_(-4000, -4000);
        w.upcast()
    } else {
        let w = gtk::OffscreenWindow::new();
        w.add(&view);
        w.show_all();
        w.upcast()
    };
    let pump = |ms: u64| {
        let end = std::time::Instant::now() + Duration::from_millis(ms);
        while std::time::Instant::now() < end {
            while gtk::events_pending() {
                gtk::main_iteration();
            }
            std::thread::sleep(Duration::from_millis(5));
        }
    };
    for _ in 0..400 {
        if *ready.borrow() {
            break;
        }
        pump(10);
    }
    let messages = data["messages"].clone();
    let state = json!({"messages": messages, "folded": 12, "busy": data["busy"], "first": true, "ask": data["ask"]});
    for script in [
        chat_page::call("theme", &chat_page::theme_vars(Some(&theme))),
        chat_page::call("update", &state),
    ] {
        view.evaluate_javascript(&script, None, None, None::<&gio::Cancellable>, |_| {});
    }
    pump(1200);
    // `CHAT_EVAL=<js>`: runs it in the page (`say(text)` prints a line here; `AUDIO`
    // is `CHAT_SPEAK_MP3` as a data: address) and waits `CHAT_EVAL_MS`.
    if let Ok(js) = std::env::var("CHAT_EVAL") {
        use base64::Engine;
        let audio = std::env::var("CHAT_SPEAK_MP3").ok().and_then(|f| std::fs::read(f).ok()).map(|b| format!("data:audio/mpeg;base64,{}", base64::engine::general_purpose::STANDARD.encode(b))).unwrap_or_default();
        let script = format!("(()=>{{const say=(t)=>window.webkit.messageHandlers.chat.postMessage(JSON.stringify({{type:'probe',class:String(t)}}));const AUDIO={};try{{{js}}}catch(e){{say('error: '+e)}}}})();void 0;", json!(audio));
        view.evaluate_javascript(&script, None, None, None::<&gio::Cancellable>, |_| {});
        let wait = std::env::var("CHAT_EVAL_MS").ok().and_then(|m| m.parse().ok()).unwrap_or(6000u64);
        let text = std::env::var("CHAT_STT_TEXT").unwrap_or_default();
        for _ in 0..wait / 100 {
            pump(100);
            for id in dictations.borrow_mut().drain(..) {
                let answer = chat_page::call("dictated", &json!({"id": id, "text": text}));
                view.evaluate_javascript(&answer, None, None, None::<&gio::Cancellable>, |_| {});
            }
        }
        for line in seen.borrow().iter() {
            println!("eval: {line}");
        }
    } else if let Ok(mp3) = std::env::var("CHAT_SPEAK_MP3") {
        use base64::Engine;
        let audio = format!("data:audio/mpeg;base64,{}", base64::engine::general_purpose::STANDARD.encode(std::fs::read(mp3).expect("mp3")));
        let run = |script: &str| view.evaluate_javascript(script, None, None, None::<&gio::Cancellable>, |_| {});
        const PROBE: &str = "window.webkit.messageHandlers.chat.postMessage(JSON.stringify({type:'probe',class:document.querySelector('[data-cv-act=read]').className+' '+JSON.stringify(__cvSpeech.state())}));void 0;";
        run("__cvSpeech.volume=0;document.querySelector('[data-cv-act=read]').click();void 0;");
        pump(400);
        let ids = asked.borrow().clone();
        println!("leer: {} pedido(s) de audio", ids.len());
        for id in ids {
            run(&chat_page::call("audio", &json!({"id": id, "url": audio})));
        }
        pump(600);
        run(PROBE);
        // To the end of the audio: the button must return on its own.
        for _ in 0..40 {
            pump(500);
            run(PROBE);
            pump(100);
            if seen.borrow().last().is_some_and(|c| !c.contains("reading")) {
                break;
            }
        }
        let seen = seen.borrow();
        println!("leer: al sonar «{}», al terminar «{}» ({} lecturas del botón, {} pedidos en total)", seen.first().map_or("", String::as_str), seen.last().map_or("", String::as_str), seen.len(), asked.borrow().len());
    }
    let done = Rc::new(RefCell::new(None));
    let slot = done.clone();
    view.snapshot(
        webkit2gtk::SnapshotRegion::Visible,
        webkit2gtk::SnapshotOptions::NONE,
        None::<&gio::Cancellable>,
        move |result| {
            *slot.borrow_mut() = Some(result);
        },
    );
    for _ in 0..500 {
        if done.borrow().is_some() {
            break;
        }
        pump(10);
    }
    let surface = done.borrow_mut().take().expect("snapshot").expect("snapshot");
    let image = cairo::ImageSurface::try_from(surface).expect("image surface");
    let (w, h) = (image.width(), image.height());
    let pixbuf = gdk::pixbuf_get_from_surface(&image, 0, 0, w, h).expect("pixbuf");
    pixbuf.savev(out, "png", &[]).expect("png");
    println!("{w}x{h} -> {out}");
}
