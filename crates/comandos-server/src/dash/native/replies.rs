//! GET `/replies?after=SEQ&wait=SEGUNDOS`: el feed de respuestas terminadas y
//! permisos abiertos que escriben los hooks (`comandos_runtime::replies`), para el
//! Modo auto y «Leer lo nuevo» del teléfono. Ruta solo nativa.
//!
//! `{"ok":true,"seq":ÚLTIMO,"events":[{"seq","session","pane","agent","kind","turn","text","at_ms"}]}`
//! con los eventos de `seq` mayor que `after`, en orden. `kind` es `done`, `ask`
//! o `ask_cleared`; `session` y `pane` son los de `/state` y `/chat/transcript`.
//! Con `wait` (0 a 25 s) y nada nuevo, espera a que llegue algo. Si `after` es
//! mayor que el último `seq` (el archivo se borró), responde todo lo que hay.
use super::{Answer, Entry, Key, Native, NativeRoute, Verb, query::Query, reply};
use crate::Request;
use comandos_runtime::replies;
use http::StatusCode;
use serde_json::{Value, json};
use std::{
    os::unix::fs::MetadataExt,
    path::Path,
    sync::{Arc, Mutex},
    time::{Duration, Instant},
};

pub const ROUTES: &[Entry] = &[Entry {
    verb: Verb::Get,
    key: Key::Path("/replies"),
    route: NativeRoute::Replies,
}];

pub const MAX_WAIT: f64 = 25.0;
const POLL: Duration = Duration::from_millis(200);

/// Huella del archivo: cambia con cada escritura (append o recorte).
type Stamp = (u64, u64, i64, i64);

/// Los últimos eventos leídos y la huella del archivo de donde salieron.
#[derive(Default)]
pub struct Cache(Mutex<Option<(Stamp, Arc<Vec<Value>>)>>);

impl Cache {
    /// Los eventos del archivo (los últimos `KEEP`), releídos solo si cambió.
    pub fn events(&self, path: &Path) -> Arc<Vec<Value>> {
        let stamp = std::fs::metadata(path)
            .map(|m| (m.ino(), m.len(), m.mtime(), m.mtime_nsec()))
            .unwrap_or_default();
        let mut cached = self.0.lock().unwrap_or_else(|e| e.into_inner());
        if let Some((seen, events)) = cached.as_ref()
            && *seen == stamp
        {
            return events.clone();
        }
        let mut events = replies::read(path);
        let drop = events.len().saturating_sub(replies::KEEP);
        events.drain(..drop);
        let events = Arc::new(events);
        *cached = Some((stamp, events.clone()));
        events
    }
}

/// La respuesta para `after` sobre `events` (ya en orden de `seq`).
pub fn page(events: &[Value], after: u64) -> Value {
    let latest = events.last().and_then(|e| e["seq"].as_u64()).unwrap_or(0);
    let after = if after > latest { 0 } else { after };
    let newer: Vec<&Value> = events
        .iter()
        .filter(|e| e["seq"].as_u64().is_some_and(|s| s > after))
        .collect();
    json!({"ok": true, "seq": latest, "events": newer})
}

fn newer_than(events: &[Value], after: u64) -> bool {
    let latest = events.last().and_then(|e| e["seq"].as_u64()).unwrap_or(0);
    latest != after
}

fn bad(message: &str) -> Answer {
    reply(StatusCode::BAD_REQUEST, &json!({"ok": false, "error": message}))
}

pub async fn answer(native: &Native, request: &Request) -> Answer {
    let query = Query::parse(&request.target)?;
    let after = match query.first("after").map(str::parse::<u64>) {
        None => 0,
        Some(Ok(n)) => n,
        Some(Err(_)) => return bad("after debe ser un entero"),
    };
    let wait = match query.first("wait").map(str::parse::<f64>) {
        None => 0.0,
        Some(Ok(w)) if w.is_finite() => w.clamp(0.0, MAX_WAIT),
        Some(_) => return bad("wait debe ser un número de segundos"),
    };
    let path = native.options().hooks.join(replies::FILE);
    let deadline = Instant::now() + Duration::from_secs_f64(wait);
    loop {
        let events = native.replies.events(&path);
        // `after` adelante del archivo (se borró) también es «hay algo nuevo».
        if newer_than(&events, after) || Instant::now() >= deadline {
            return reply(StatusCode::OK, &page(&events, after));
        }
        tokio::time::sleep(POLL.min(deadline.saturating_duration_since(Instant::now()))).await;
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::dash::native::{NativeOptions, route};
    use comandos_runtime::replies::{Place, Signal, record};
    use http::Method;

    struct Home(std::path::PathBuf);
    impl Home {
        fn new(tag: &str) -> Self {
            let dir = std::env::temp_dir().join(format!("replies-route-{tag}-{}", std::process::id()));
            let _ = std::fs::remove_dir_all(&dir);
            std::fs::create_dir_all(dir.join(".claude/hooks")).unwrap();
            Home(dir)
        }
        fn hooks(&self) -> std::path::PathBuf {
            self.0.join(".claude/hooks")
        }
        fn native(&self) -> Arc<Native> {
            Arc::new(Native::new(NativeOptions::for_home(&self.0, self.0.join("state.sqlite3"))))
        }
    }
    impl Drop for Home {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    fn get(target: &str) -> Request {
        Request {
            method: Method::GET,
            target: target.to_owned(),
            peer: "127.0.0.1:1".parse().unwrap(),
            headers: Vec::new(),
            data: None,
            body: bytes::Bytes::new(),
            internal_producer: false,
        }
    }

    async fn body(native: &Native, target: &str) -> Value {
        let Ok(reply) = answer(native, &get(target)).await else {
            panic!("{target} sin respuesta");
        };
        let crate::ReplyBody::Bytes(bytes) = reply.body else {
            panic!("{target}: cuerpo en stream");
        };
        serde_json::from_slice(&bytes).unwrap()
    }

    fn done(hooks: &Path, session: &str, pane: &str, text: &str) {
        let place = Place {
            session,
            pane,
            agent: "claude",
            conversation: "c",
        };
        record(hooks, &place, Signal::Done { text, id: "" }, 1_700_000_000_000);
    }

    #[test]
    fn the_route_is_a_native_get() {
        assert_eq!(route(&Method::GET, "/replies?after=3&wait=25"), Some(NativeRoute::Replies));
        assert_eq!(route(&Method::GET, "/replies"), Some(NativeRoute::Replies));
    }

    #[tokio::test]
    async fn events_come_in_order_after_the_given_seq_with_the_panes_ids() {
        let home = Home::new("order");
        let native = home.native();
        let empty = body(&native, "/replies").await;
        assert_eq!(empty, json!({"ok": true, "seq": 0, "events": []}));
        done(&home.hooks(), "relotto", "%3", "uno");
        done(&home.hooks(), "threads", "%12", "dos");
        let all = body(&native, "/replies?after=0").await;
        assert_eq!(all["seq"], 2);
        let events = all["events"].as_array().unwrap();
        assert_eq!(events.len(), 2);
        assert_eq!(
            events[1],
            json!({"seq": 2, "session": "threads", "pane": "%12", "agent": "claude",
                   "kind": "done", "turn": events[1]["turn"], "text": "dos",
                   "at_ms": 1_700_000_000_000_i64})
        );
        assert!(events[1]["turn"].as_str().unwrap().starts_with("d-"));
        let rest = body(&native, "/replies?after=1").await;
        assert_eq!(rest["events"].as_array().unwrap().len(), 1);
        assert_eq!(rest["events"][0]["seq"], 2);
        // The same Stop again adds nothing.
        done(&home.hooks(), "threads", "%12", "dos");
        assert_eq!(body(&native, "/replies?after=2").await["events"], json!([]));
        // A cursor past the file (it was deleted) gets everything there is.
        assert_eq!(body(&native, "/replies?after=99").await["events"].as_array().unwrap().len(), 2);
    }

    #[tokio::test]
    async fn a_waiting_poll_returns_when_a_reply_lands() {
        let home = Home::new("wait");
        let native = home.native();
        done(&home.hooks(), "relotto", "%3", "uno");
        let hooks = home.hooks();
        let started = Instant::now();
        let writer = tokio::spawn(async move {
            tokio::time::sleep(Duration::from_millis(400)).await;
            done(&hooks, "relotto", "%3", "dos");
        });
        let page = body(&native, "/replies?after=1&wait=10").await;
        writer.await.unwrap();
        let took = started.elapsed();
        assert!(took >= Duration::from_millis(400) && took < Duration::from_secs(5), "{took:?}");
        assert_eq!(page["seq"], 2);
        assert_eq!(page["events"][0]["text"], "dos");
        // Nothing new: it answers empty once the wait is over.
        let started = Instant::now();
        let page = body(&native, "/replies?after=2&wait=0.3").await;
        assert!(started.elapsed() >= Duration::from_millis(300));
        assert_eq!(page, json!({"ok": true, "seq": 2, "events": []}));
    }

    #[tokio::test]
    async fn an_ask_and_its_clearing_reach_the_phone() {
        let home = Home::new("ask");
        let native = home.native();
        let place = Place {
            session: "relotto",
            pane: "%3",
            agent: "claude",
            conversation: "c",
        };
        let ask = Signal::Ask {
            text: "Bash · git push",
            material: "Bash{git push}",
            fallback: false,
        };
        record(&home.hooks(), &place, ask, 5);
        replies::clear_if_open(&home.hooks(), &place, 6);
        let page = body(&native, "/replies?after=0").await;
        let events = page["events"].as_array().unwrap();
        let kinds: Vec<&str> = events.iter().map(|e| e["kind"].as_str().unwrap()).collect();
        assert_eq!(kinds, ["ask", "ask_cleared"]);
        assert_eq!(events[0]["text"], "Bash · git push");
        assert_eq!(events[0]["turn"], events[1]["turn"]);
        assert_eq!((events[1]["session"].as_str(), events[1]["pane"].as_str()), (Some("relotto"), Some("%3")));
    }

    #[tokio::test]
    async fn bad_numbers_are_refused() {
        let home = Home::new("bad");
        let native = home.native();
        for target in ["/replies?after=-1", "/replies?after=x", "/replies?wait=nan", "/replies?wait=y"] {
            let Ok(reply) = answer(&native, &get(target)).await else {
                panic!("{target}");
            };
            assert_eq!(reply.status, StatusCode::BAD_REQUEST, "{target}");
        }
        // Waits beyond the cap are cut to it, not refused.
        assert_eq!(page(&[], 0), json!({"ok": true, "seq": 0, "events": []}));
    }
}
