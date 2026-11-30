//! A small, local log of what the window does around the centre panels (Ajustes)
//! and of the moments the window stops answering, so a «se traba» can be read back
//! instead of guessed. `$XDG_RUNTIME_DIR/comandos-app-events.log`, capped at 512 KB;
//! it never holds message bodies beyond their first 120 characters.
use std::{io::Write, path::PathBuf, time::SystemTime};

fn path() -> Option<PathBuf> {
    std::env::var_os("XDG_RUNTIME_DIR").map(|d| PathBuf::from(d).join("comandos-app-events.log"))
}

pub fn note(what: &str) {
    let Some(path) = path() else { return };
    if std::fs::metadata(&path).is_ok_and(|m| m.len() > 512 * 1024) {
        let _ = std::fs::rename(&path, path.with_extension("log.1"));
    }
    let now = SystemTime::now()
        .duration_since(SystemTime::UNIX_EPOCH)
        .map_or(0.0, |d| d.as_secs_f64());
    let line: String = what.chars().take(200).collect();
    if let Ok(mut f) = std::fs::OpenOptions::new().create(true).append(true).open(&path) {
        let _ = writeln!(f, "{now:.3} {line}");
    }
}

/// Notes every stretch over 300 ms in which the main loop did not run.
pub fn watch_main_loop() {
    let last = std::rc::Rc::new(std::cell::Cell::new(std::time::Instant::now()));
    glib::timeout_add_local(std::time::Duration::from_millis(100), move || {
        let gap = last.get().elapsed();
        if gap > std::time::Duration::from_millis(400) {
            note(&format!("main-loop stalled {} ms", gap.as_millis() - 100));
        }
        last.set(std::time::Instant::now());
        glib::ControlFlow::Continue
    });
}
