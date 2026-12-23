//! Offscreen performance auditor for a dashboard WebView (never opens a window on screen):
//! measures WebKitWebProcess + UI CPU %, RSS/PSS MB, process count, and RAM growth rate,
//! both as-is and with animations paused (`appLeftPanel(true)`).
//! Usage: webview_cpu [url] [width] [height] [seconds]
use gtk::prelude::*;
use std::time::{Duration, Instant};
use webkit2gtk::{CacheModel, MemoryPressureSettings, WebContext, WebContextExt, WebViewExt, WebsiteDataManager};

fn ticks(pid: u32) -> u64 {
    std::fs::read_to_string(format!("/proc/{pid}/stat"))
        .ok()
        .and_then(|s| {
            let rest = s.rsplit_once(')')?.1.split_whitespace().collect::<Vec<_>>();
            Some(rest.get(11)?.parse::<u64>().ok()? + rest.get(12)?.parse::<u64>().ok()?)
        })
        .unwrap_or(0)
}
fn proc_mem_mb(pid: u32) -> (f64, f64) {
    let Ok(raw) = std::fs::read_to_string(format!("/proc/{pid}/smaps_rollup")) else {
        return (0.0, 0.0);
    };
    let mut rss = 0.0;
    let mut pss = 0.0;
    for line in raw.lines() {
        if let Some(v) = line.strip_prefix("Rss:") {
            rss = v.split_whitespace().next().and_then(|n| n.parse::<f64>().ok()).unwrap_or(0.0) / 1024.0;
        } else if let Some(v) = line.strip_prefix("Pss:") {
            pss = v.split_whitespace().next().and_then(|n| n.parse::<f64>().ok()).unwrap_or(0.0) / 1024.0;
        }
    }
    (rss, pss)
}
fn child_processes(prefix: &str) -> Vec<u32> {
    let me = std::process::id().to_string();
    std::fs::read_dir("/proc")
        .into_iter()
        .flatten()
        .flatten()
        .filter_map(|e| e.file_name().to_str()?.parse::<u32>().ok())
        .filter(|pid| {
            std::fs::read_to_string(format!("/proc/{pid}/stat")).ok().is_some_and(|s| {
                s.contains(prefix)
                    && s.rsplit_once(')').and_then(|(_, r)| r.split_whitespace().nth(1)) == Some(me.as_str())
            })
        })
        .collect()
}
fn pump(ms: u64) {
    let end = Instant::now() + Duration::from_millis(ms);
    while Instant::now() < end {
        while gtk::events_pending() {
            gtk::main_iteration();
        }
        std::thread::sleep(Duration::from_millis(4));
    }
}
fn measure(label: &str, secs: u64) {
    let pids = child_processes("(WebKitWebProces");
    let net_pids = child_processes("(WebKitNetworkPr");
    let a: u64 = pids.iter().map(|p| ticks(*p)).sum();
    let me0 = ticks(std::process::id());
    let (_rss0, pss0): (f64, f64) = pids.iter().map(|p| proc_mem_mb(*p)).fold((0.0, 0.0), |acc, x| (acc.0 + x.0, acc.1 + x.1));
    pump(secs * 1000);
    let b: u64 = pids.iter().map(|p| ticks(*p)).sum();
    let me1 = ticks(std::process::id());
    let (rss1, pss1): (f64, f64) = pids.iter().map(|p| proc_mem_mb(*p)).fold((0.0, 0.0), |acc, x| (acc.0 + x.0, acc.1 + x.1));
    let web_cpu = b.saturating_sub(a) as f64 / secs as f64;
    let ui_cpu = me1.saturating_sub(me0) as f64 / secs as f64;
    let growth_per_min = (pss1 - pss0) * (60.0 / secs as f64);
    println!(
        "{label}: web_cpu={web_cpu:.1}% ui_cpu={ui_cpu:.1}% | web_procs={} net_procs={} | rss={rss1:.1}MB pss={pss1:.1}MB (delta_pss={:+.1}MB/min)",
        pids.len(),
        net_pids.len(),
        growth_per_min,
    );
}
fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let url = args.first().cloned().unwrap_or_else(|| "http://127.0.0.1:4777/?web=native&app=1&anwin=1".into());
    let width: i32 = args.get(1).and_then(|v| v.parse().ok()).unwrap_or(352);
    let height: i32 = args.get(2).and_then(|v| v.parse().ok()).unwrap_or(1000);
    let secs: u64 = args.get(3).and_then(|v| v.parse().ok()).unwrap_or(10);
    gtk::init().expect("gtk");
    let mut mp = MemoryPressureSettings::new();
    mp.set_memory_limit(512);
    mp.set_conservative_threshold(0.55);
    mp.set_strict_threshold(0.80);
    mp.set_kill_threshold(0.0);
    mp.set_poll_interval(5.0);
    WebsiteDataManager::set_memory_pressure_settings(&mut mp);
    let ctx = WebContext::with_website_data_manager(&WebsiteDataManager::new_ephemeral());
    ctx.set_cache_model(CacheModel::DocumentViewer);
    let view = webkit2gtk::WebView::builder().web_context(&ctx).build();
    let window = gtk::OffscreenWindow::new();
    view.set_size_request(width, height);
    window.add(&view);
    window.show_all();
    view.load_uri(&url);
    pump(8000);
    measure("visible", secs);
    view.evaluate_javascript(
        "window.appLeftPanel&&appLeftPanel(true);void 0;",
        None, None, None::<&gio::Cancellable>, |_| {},
    );
    pump(1000);
    measure("left-hidden", secs);
}
