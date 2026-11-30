//! Opens Ajustes the way the desktop does (`?panel=chains` + `cc-center-panel`) in an
//! off-screen web view, times how long it takes to show, presses its X and reports
//! every message the page sends to the app (`centro`).
//! settings_probe [url] [selector-del-cierre]
use gtk::prelude::*;
use std::{
    cell::RefCell,
    rc::Rc,
    time::{Duration, Instant},
};
use webkit2gtk::{UserContentManagerExt, WebViewExt};

fn pump(ms: u64) {
    let end = Instant::now() + Duration::from_millis(ms);
    while Instant::now() < end {
        while gtk::events_pending() {
            gtk::main_iteration();
        }
        std::thread::sleep(Duration::from_millis(4));
    }
}

fn eval(view: &webkit2gtk::WebView, js: &str) -> String {
    use javascriptcore::ValueExt;
    let out: Rc<RefCell<Option<String>>> = Rc::new(RefCell::new(None));
    let slot = out.clone();
    view.evaluate_javascript(js, None, None, None::<&gio::Cancellable>, move |r| {
        *slot.borrow_mut() = Some(match r {
            Ok(v) => v.to_str().to_string(),
            Err(e) => format!("ERR {e}"),
        });
    });
    let end = Instant::now() + Duration::from_secs(10);
    while out.borrow().is_none() && Instant::now() < end {
        while gtk::events_pending() {
            gtk::main_iteration();
        }
        std::thread::sleep(Duration::from_millis(2));
    }
    out.borrow_mut().take().unwrap_or_else(|| "TIMEOUT (la página no contesta)".into())
}

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let url = args
        .first()
        .cloned()
        .unwrap_or_else(|| "http://127.0.0.1:4777/?panel=chains&v=probe&session=&pane=".into());
    let panel = args.get(1).cloned().unwrap_or_else(|| "settings".into());
    gtk::init().expect("gtk");
    let content = webkit2gtk::UserContentManager::new();
    content.register_script_message_handler("centro");
    let start = Instant::now();
    let log: Rc<RefCell<Vec<(f64, String)>>> = Rc::default();
    {
        let log = log.clone();
        content.connect_script_message_received(Some("centro"), move |_, result| {
            use javascriptcore::ValueExt;
            let raw = result.js_value().map(|v| v.to_str().to_string()).unwrap_or_default();
            log.borrow_mut().push((start.elapsed().as_secs_f64(), raw));
        });
    }
    let token = std::fs::read_to_string(
        std::env::var("HOME").unwrap_or_default() + "/.claude/hooks/dash-token",
    )
    .unwrap_or_default();
    let seed = format!(
        "try{{localStorage.setItem('cc_token',{});localStorage.setItem('cc-center-panel',JSON.stringify({{panel:{},at:Date.now()}}));}}catch(e){{}}",
        serde_json::to_string(token.trim()).unwrap(),
        serde_json::to_string(&panel).unwrap()
    );
    content.add_script(&webkit2gtk::UserScript::new(
        &seed,
        webkit2gtk::UserContentInjectedFrames::TopFrame,
        webkit2gtk::UserScriptInjectionTime::Start,
        &[],
        &[],
    ));
    let view = webkit2gtk::WebView::builder().user_content_manager(&content).build();
    let window = gtk::OffscreenWindow::new();
    // Like the desktop: «chainModal» closes (destroys) the window right inside the
    // message callback. `COMANDOS_PROBE_IDLE=1` defers it to an idle instead.
    let closed_at: Rc<RefCell<Option<(f64, f64)>>> = Rc::default();
    {
        let w = window.clone();
        let closed_at = closed_at.clone();
        let idle = std::env::var("COMANDOS_PROBE_IDLE").is_ok();
        content.connect_script_message_received(Some("centro"), move |_, result| {
            use javascriptcore::ValueExt;
            let raw = result.js_value().map(|v| v.to_str().to_string()).unwrap_or_default();
            if raw.contains("chainModal") && closed_at.borrow().is_none() {
                let t = Instant::now();
                if idle {
                    let w = w.clone();
                    glib::idle_add_local_once(move || w.close());
                } else {
                    w.close();
                }
                *closed_at.borrow_mut() = Some((start.elapsed().as_secs_f64(), t.elapsed().as_secs_f64() * 1000.0));
            }
        });
    }
    view.set_size_request(1240, 820);
    window.add(&view);
    window.show_all();
    view.load_uri(&url);
    // Time until the panel is on screen.
    let shown_js = "(()=>{const m=document.querySelector('#settings');if(!m)return 'no-settings';const r=m.getBoundingClientRect();const cs=getComputedStyle(m);return (cs.display!=='none'&&cs.visibility!=='hidden'&&r.width>0)?'shown':'hidden'})()";
    let mut shown_at = None;
    while start.elapsed() < Duration::from_secs(20) {
        pump(100);
        if !view.is_loading() && eval(&view, shown_js) == "shown" {
            shown_at = Some(start.elapsed().as_secs_f64());
            break;
        }
    }
    println!("panel visible a los: {:?} s", shown_at);
    println!("mensajes hasta ahora: {:?}", log.borrow());
    println!("raíz: {}", eval(&view, "document.documentElement.className+' | body: '+document.body.className+' | ONLY_PANEL='+window.ONLY_PANEL+' | X rect='+JSON.stringify(document.querySelector('#settings .modal-close').getBoundingClientRect())+' | panel rect='+JSON.stringify(document.querySelector('#settings .modal-panel')?.getBoundingClientRect())"));
    // Responsiveness: how long a trivial script takes, five times.
    for _ in 0..5 {
        let t = Instant::now();
        let _ = eval(&view, "1");
        print!("{:.0}ms ", t.elapsed().as_secs_f64() * 1000.0);
        pump(200);
    }
    println!("← respuesta a un script trivial");
    // Every tab: how long the click blocks the page, and how long until it answers.
    let tabs = eval(&view, "JSON.stringify([...document.querySelectorAll('#settings .mtab')].map(b=>b.dataset.mtab))");
    println!("pestañas: {tabs}");
    let names: Vec<String> = serde_json::from_str(&tabs).unwrap_or_default();
    for _round in 0..2 {
        for name in &names {
            let t = Instant::now();
            let r = eval(&view, &format!("(()=>{{const t=performance.now();document.querySelector('#settings .mtab[data-mtab=\"{name}\"]').click();return Math.round(performance.now()-t)}})()"));
            let click = t.elapsed().as_secs_f64() * 1000.0;
            let mut worst: f64 = 0.0;
            for _ in 0..10 {
                pump(100);
                let t = Instant::now();
                let _ = eval(&view, "1");
                worst = worst.max(t.elapsed().as_secs_f64() * 1000.0);
            }
            println!("  {name}: clic JS {r} ms · ida y vuelta {click:.0} ms · peor respuesta en 1 s {worst:.0} ms");
        }
    }
    // The project-icon editor inside Temas: open it and close it.
    let _ = eval(&view, "document.querySelector('#settings .mtab[data-mtab=\"appearance\"]').click()");
    pump(300);
    println!("editor de íconos: {}", eval(&view, "(()=>{const b=document.querySelector('#pi-list button, #pi-list [data-session], #pi-list .pi-row');if(!b)return 'sin filas: '+(document.querySelector('#pi-list')||{}).innerHTML?.slice(0,200);b.click();const e=document.querySelector('#pi-editor');return 'abierto='+!!(e&&!e.hidden&&getComputedStyle(e).display!=='none')+' '+(e?e.outerHTML.slice(0,300):'')})()"));
    pump(500);
    println!("cerrar editor: {}", eval(&view, "(()=>{const e=document.querySelector('#pi-editor');if(!e)return 'no hay';const x=[...e.querySelectorAll('button')].map(b=>b.textContent.trim()+'|'+(b.getAttribute('aria-label')||''));return JSON.stringify(x)})()"));
    println!(
        "botones de cierre: {}",
        eval(&view, "JSON.stringify([...document.querySelectorAll('#settings button, #settings [data-close], #settings .x, #settings .close')].filter(b=>/cerrar|close|×|✕/i.test((b.getAttribute('aria-label')||'')+(b.title||'')+b.textContent)).map(b=>b.outerHTML.slice(0,160)))")
    );
    let t = Instant::now();
    println!(
        "clic en la X: {}",
        eval(&view, "(()=>{const b=[...document.querySelectorAll('#settings button, #settings [data-close]')].find(b=>/cerrar|close|×|✕/i.test((b.getAttribute('aria-label')||'')+(b.title||'')+b.textContent));if(!b)return 'sin X';b.click();return 'ok'})()")
    );
    pump(3000);
    println!("ventana cerrada (s, ms dentro del callback): {:?}", closed_at.borrow());
    let t2 = Instant::now();
    pump(500);
    println!("el bucle sigue vivo: 500 ms de bombeo tardaron {:.0} ms", t2.elapsed().as_secs_f64() * 1000.0);
    println!("mensajes: {:?}", log.borrow());
}
