//! Vigilante de modelos del frente (Tarea 6 de la 2f-3): `_model_watch_cycle`
//! (bin/cc-dash:696), `_model_watch_cycle_locked` (701), `_model_watch_notify`
//! (678), `_model_watch_loop` (766) y `_force_model_watch_cycle` (1523).
//!
//! - Un ciclo a la vez: el candado es `CliState::watch` (= `_MODEL_WATCH_LOCK`,
//!   junto al estado `_model_watch_state`), compartido por el bucle y por
//!   `?refresh=1` de `/commands/catalog`.
//! - Cada vuelta: versiones de los CLIs y marca de los catálogos locales; con
//!   `force`, un cambio o 6 h desde el último escaneo completo: calentar el
//!   catálogo de CLIs (`catalog_cli::warm`), `watch_models`, avisos de
//!   modelos nuevos, `watch_news` y su aviso, y el latido `heartbeatAt`; si
//!   no, solo el latido (con `versions` si faltaba).
//! - «Cambio» de catálogo es cambio de CONTENIDO (`CatalogMark`), no de
//!   `mtime`: Codex reescribe `models_cache.json` cada ~5 min con los mismos
//!   modelos y otro `fetched_at`, y Grok el suyo en cada sondeo; con la firma
//!   `(mtime, tamaño, inodo)` del Python cada vuelta de 600 s era un escaneo
//!   completo (CLIs, binarios y las siete fuentes de noticias por red).
//! - Avisos: `notice_emit("announcement", …)` (app-state) y `POST
//!   127.0.0.1:4778/notify` con plazo de 3 s (`NotifyPost::post_checked`),
//!   sin mirar `DESKTOP_NOTIFY`, como el Python. El texto va completo (el
//!   Python cortaba a 140 caracteres y a 4 modelos).
//! - `except Exception: pass`: lo que el Python lanzaría y lo que el port no
//!   reproduce con certeza (`model_watch::Fault`) terminan la vuelta sin
//!   tocar `_model_watch_state` ni escribir más.
//!
//! Ligereza: los CLIs y la red corren en el pool de bloqueo: en el ciclo
//! completo, un salto para versiones y firma, otro para `watch_models`, otro
//! para las noticias y otro para el latido (más los del calentamiento del
//! catálogo); en el barato, dos. Los binarios versionados se leen por trozos
//! (`model_watch`).
//! Desviaciones de la red de noticias (`Feeds`): plazo total por petición de
//! cuatro veces el de socket del Python y cuerpo acotado a 16 MiB (el
//! `urllib` del Python no tiene ni lo uno ni lo otro).
use super::Stop;
use crate::dash::native::{Native, NativeOptions, catalog_cli, light, tmux::run_program};
use comandos_core::json::{indent_dumps, response_dumps, workspace_loads_bytes};
use comandos_runtime::{
    hooks::py,
    model_catalog::{MAX_CACHE_BYTES, Paths as CatalogPaths, catalog_paths},
    model_watch::{self, Host, Paths, Watch, WatchPaths},
    news_watch::{self, Endpoints, Fetch, Fetched, Sources},
    providers,
};
use serde_json::{Map, Value, json};
use std::{
    ffi::{OsStr, OsString},
    hash::{DefaultHasher, Hasher},
    io::{self, Read},
    path::{Path, PathBuf},
    sync::{Arc, Mutex, Weak},
    time::Duration,
};
use tokio::runtime::Handle;

/// `time.sleep(90)` antes de la primera vuelta (no competir con el arranque).
pub const FIRST_DELAY: Duration = Duration::from_secs(90);
/// `time.sleep(600)` entre vueltas.
pub const PERIOD: Duration = Duration::from_secs(600);
/// Escaneo completo como mucho cada 6 h sin cambios.
const FULL_EVERY: f64 = 6.0 * 3600.0;
/// `urlopen(..., timeout=3)` de los avisos.
const NOTIFY_TIMEOUT: Duration = Duration::from_secs(3);
/// Tope del cuerpo de un feed.
const FEED_BODY_CAP: usize = 16 * 1024 * 1024;
/// Plazo total de una petición de feed, en múltiplos del de socket.
const FEED_DEADLINE_FACTOR: u32 = 4;
/// Límites reales del transporte de avisos, los de `Notice::from_value` de
/// cc-notifyd (`crates/comandos-notifyd/src/notice.rs`): `body` se queda en
/// 400 caracteres y `full` (lo que pinta «Ver TODO») en 60 000. Un texto que
/// no cabe en `body` viaja además entero en `full`; nada se corta aquí por
/// debajo de esos topes.
const NOTIFYD_BODY_CHARS: usize = 400;
const NOTIFYD_FULL_CHARS: usize = 60_000;

/// `_model_watch_state`: versiones y marcas de los catálogos de la última
/// vuelta y hora (`time.time()`) del último escaneo completo.
#[derive(Default)]
pub struct WatchState {
    versions: Map<String, Value>,
    last_full: f64,
    catalog: Option<Vec<CatalogMark>>,
}

/// Marca de un catálogo local: el sello barato del archivo (`mtime` en ns,
/// tamaño, inodo) y la huella de lo que el catálogo lee de él. El sello solo
/// ahorra releer un archivo intacto; lo que decide si hubo cambio es la
/// huella.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
struct CatalogMark {
    stamp: Option<(i128, u64, u64)>,
    digest: Option<u64>,
}

/// El candado del vigilante (`_MODEL_WATCH_LOCK`) de este frente.
pub fn lock(native: &Native) -> &Arc<tokio::sync::Mutex<WatchState>> {
    &native.cli.watch
}

// ---------------------------------------------------------------------------
// Red de noticias
// ---------------------------------------------------------------------------

/// Los feeds de `news_watch`: a dónde se pide y los clientes `reqwest` (uno
/// por plazo, sin conexiones ociosas: como el `urllib`, cada petición abre la
/// suya).
pub struct Feeds {
    endpoints: Endpoints,
    clients: Mutex<Vec<(Duration, reqwest::Client)>>,
}

impl Feeds {
    pub fn new(endpoints: Endpoints) -> Self {
        Self {
            endpoints,
            clients: Mutex::new(Vec::new()),
        }
    }

    /// Las URLs del Python: `COMANDOS_SEARX` del proceso (o su valor por
    /// omisión) y los hosts públicos.
    pub fn production() -> Self {
        let searx = std::env::var("COMANDOS_SEARX").ok();
        Self::new(Endpoints::production(searx.as_deref()))
    }

    pub fn endpoints(&self) -> &Endpoints {
        &self.endpoints
    }

    fn client(&self, timeout: Duration) -> Result<reqwest::Client, String> {
        let mut clients = self.clients.lock().unwrap_or_else(|p| p.into_inner());
        if let Some((_, client)) = clients.iter().find(|(t, _)| *t == timeout) {
            return Ok(client.clone());
        }
        let client = reqwest::Client::builder()
            .http1_only()
            .connect_timeout(timeout)
            .read_timeout(timeout)
            .pool_max_idle_per_host(0)
            .redirect(urllib_redirects())
            .build()
            .map_err(|e| e.to_string())?;
        clients.push((timeout, client.clone()));
        Ok(client)
    }
}

/// `HTTPRedirectHandler` de `urllib`: sigue 301, 302, 303 y 307 (como mucho
/// 10 destinos y 4 veces el mismo); el resto (308 incluido) vuelve como
/// respuesta y `news_watch` decide.
fn urllib_redirects() -> reqwest::redirect::Policy {
    reqwest::redirect::Policy::custom(|attempt| match attempt.status().as_u16() {
        301 | 302 | 303 | 307 => {
            let target = attempt.url().clone();
            let previous = attempt.previous();
            let repeats = previous.iter().skip(1).filter(|u| **u == target).count();
            if previous.len() > 10 || repeats >= 4 {
                attempt.error("redirect loop")
            } else {
                attempt.follow()
            }
        }
        _ => attempt.stop(),
    })
}

/// El `Fetch` del frente: la petición en el runtime, esperada desde el pool
/// de bloqueo.
struct FrontFetch {
    handle: Handle,
    feeds: Arc<Feeds>,
}

impl Fetch for FrontFetch {
    fn get(&self, url: &str, headers: &[(&str, &str)], timeout: Duration) -> Fetched {
        let client = match self.feeds.client(timeout) {
            Ok(client) => client,
            Err(e) => return Fetched::Failed(e),
        };
        let mut request = client.get(url);
        for (name, value) in headers {
            request = request.header(*name, *value);
        }
        let fetch = async move {
            let response = request.send().await.map_err(|e| e.to_string())?;
            let status = response.status();
            if !status.is_success() {
                let location = response
                    .headers()
                    .get(reqwest::header::LOCATION)
                    .and_then(|v| v.to_str().ok())
                    .map(str::to_owned);
                return Ok(Fetched::Status {
                    code: status.as_u16(),
                    location,
                });
            }
            let mut response = response;
            let mut body = Vec::new();
            while let Some(chunk) = response.chunk().await.map_err(|e| e.to_string())? {
                if body.len() + chunk.len() > FEED_BODY_CAP {
                    return Err("respuesta de más de 16 MiB".to_owned());
                }
                body.extend_from_slice(&chunk);
            }
            Ok(Fetched::Body(body))
        };
        let deadline = timeout * FEED_DEADLINE_FACTOR;
        match self.handle.block_on(tokio::time::timeout(deadline, fetch)) {
            Ok(Ok(fetched)) => fetched,
            Ok(Err(e)) => Fetched::Failed(e),
            Err(_) => Fetched::Failed("timed out".into()),
        }
    }
}

// ---------------------------------------------------------------------------
// CLIs
// ---------------------------------------------------------------------------

/// `providers.which` y `_run` del frente: los programas con el entorno de los
/// hijos del frente, esperados desde el pool de bloqueo.
struct FrontHost {
    handle: Handle,
    opts: NativeOptions,
}

impl Host for FrontHost {
    fn which(&self, name: &str) -> Option<PathBuf> {
        providers::which_in_dirs(
            name,
            self.opts.search_path.as_deref(),
            &self.opts.home,
            &self.opts.user_bin_dirs,
        )
    }

    fn run(
        &self,
        exe: &Path,
        args: &[&str],
        timeout: Duration,
        env: &[(&str, &OsStr)],
    ) -> Option<String> {
        let mut program = self.opts.program(exe);
        for (name, value) in env {
            program
                .env
                .push((OsString::from(name), value.to_os_string()));
        }
        let output = self
            .handle
            .block_on(run_program(&program, args, timeout))
            .ok()?;
        Some(output.stdout + &output.stderr)
    }
}

fn model_paths(opts: &NativeOptions) -> Paths {
    Paths {
        home: opts.home.clone(),
        codex_home: opts.codex_home.clone(),
        cwd: opts.cwd.clone(),
    }
}

/// Los bytes que se escriben van a la huella, sin copia intermedia.
struct Digest(DefaultHasher);

impl io::Write for Digest {
    fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
        self.0.write(bytes);
        Ok(bytes.len())
    }

    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

/// Huella de lo que `model_catalog` usa de un catálogo: su lista `models`
/// (el documento entero si no la trae). `fetched_at`, `etag` y demás
/// metadatos de la descarga no cuentan. `None`: ilegible ahora mismo (a medio
/// escribir, p. ej.). Lectura acotada como la del catálogo (`MAX_CACHE_BYTES`).
fn content_digest(path: &Path) -> Option<u64> {
    let mut raw = Vec::new();
    std::fs::File::open(path)
        .ok()?
        .take(MAX_CACHE_BYTES as u64 + 1)
        .read_to_end(&mut raw)
        .ok()?;
    let mut digest = Digest(DefaultHasher::new());
    if raw.len() > MAX_CACHE_BYTES {
        // El catálogo lo descarta entero: toda versión gigante vale lo mismo.
        return Some(digest.0.finish());
    }
    let doc = workspace_loads_bytes(&raw)?;
    let used = doc.get("models").unwrap_or(&doc);
    serde_json::to_writer(&mut digest, used).ok()?;
    digest.0.write_u8(1);
    Some(digest.0.finish())
}

/// Las marcas de los cinco catálogos locales (`catalog_paths`). Con `known`
/// (las de la vuelta anterior), un archivo con el mismo sello no se relee, y
/// uno ilegible conserva su huella y se relee en la siguiente.
fn catalog_marks(opts: &NativeOptions, known: Option<&[CatalogMark]>) -> Vec<CatalogMark> {
    let paths = catalog_paths(
        &opts.home,
        &opts.cwd,
        opts.codex_home.as_deref(),
        opts.grok_home.as_deref(),
    );
    marks_of(&paths, known)
}

fn marks_of(paths: &CatalogPaths, known: Option<&[CatalogMark]>) -> Vec<CatalogMark> {
    use std::os::unix::fs::MetadataExt;
    [
        &paths.codex,
        &paths.grok,
        &paths.omp,
        &paths.opencode,
        &paths.refuseless,
    ]
    .into_iter()
    .enumerate()
    .map(|(i, path)| {
        let path = paths.cwd.join(path);
        let old = known.and_then(|k| k.get(i));
        let Some(stamp) = std::fs::metadata(&path).ok().map(|m| {
            (
                i128::from(m.mtime()) * 1_000_000_000 + i128::from(m.mtime_nsec()),
                m.size(),
                m.ino(),
            )
        }) else {
            return CatalogMark::default();
        };
        if let Some(old) = old.filter(|old| old.stamp == Some(stamp)) {
            return old.clone();
        }
        match content_digest(&path) {
            Some(digest) => CatalogMark {
                stamp: Some(stamp),
                digest: Some(digest),
            },
            None => CatalogMark {
                stamp: None,
                digest: old.and_then(|old| old.digest),
            },
        }
    })
    .collect()
}

/// ¿Cambió el contenido de algún catálogo respecto a la vuelta anterior? Sin
/// vuelta anterior, sí.
fn catalog_changed(known: Option<&[CatalogMark]>, marks: &[CatalogMark]) -> bool {
    known.is_none_or(|known| {
        known.len() != marks.len() || known.iter().zip(marks).any(|(a, b)| a.digest != b.digest)
    })
}

/// `int(time.time())`.
fn now_int(opts: &NativeOptions) -> i64 {
    let t = (opts.clock_seconds)().trunc();
    if t.is_finite() { t as i64 } else { 0 }
}

// ---------------------------------------------------------------------------
// Ciclo
// ---------------------------------------------------------------------------

/// `_model_watch_cycle(force)`: espera el candado y corre una vuelta.
pub async fn cycle(native: &Arc<Native>, force: bool) -> Option<Watch> {
    run_owned_cycle(native, force, None).await
}

/// `_force_model_watch_cycle()`: una vuelta completa salvo que otra termine
/// su escaneo mientras se espera el candado (coalesce por finalización).
pub async fn force_cycle(native: &Arc<Native>) {
    let started = (native.options().clock_seconds)();
    run_owned_cycle(native, true, Some(started)).await;
}

/// Esperar el candado no produce efectos. Una vez adquirido, la tarea
/// registrada conserva la guardia y termina escrituras y avisos aunque el
/// cliente se vaya o venza su plazo HTTP. No se crean tareas por los clientes
/// que cancelan mientras esperan otro ciclo.
async fn run_owned_cycle(native: &Arc<Native>, force: bool, started: Option<f64>) -> Option<Watch> {
    let mut state = Arc::clone(lock(native)).lock_owned().await;
    if started.is_some_and(|at| state.last_full >= at) {
        return None;
    }
    let job = native
        .tasks()
        .spawn_handle({
            let native = Arc::clone(native);
            async move { cycle_locked(&native, &mut state, force).await }
        })
        .ok()?;
    job.await.ok().flatten()
}

async fn blocking<T: Send + 'static>(job: impl FnOnce() -> T + Send + 'static) -> Option<T> {
    tokio::task::spawn_blocking(job).await.ok()
}

/// `_model_watch_cycle_locked(force)`.
async fn cycle_locked(native: &Arc<Native>, state: &mut WatchState, force: bool) -> Option<Watch> {
    let opts = native.options().clone();
    let handle = Handle::current();
    let host = FrontHost {
        handle: handle.clone(),
        opts: opts.clone(),
    };
    let (versions, marks, host) = blocking({
        let opts = opts.clone();
        let known = state.catalog.clone();
        move || {
            let versions = model_watch::installed_versions(&host).ok();
            (versions, catalog_marks(&opts, known.as_deref()), host)
        }
    })
    .await?;
    let versions = versions?;
    let changed = versions != state.versions || catalog_changed(state.catalog.as_deref(), &marks);
    let due = (opts.clock_seconds)() - state.last_full > FULL_EVERY;
    if !(force || changed || due) {
        state.versions = versions.clone();
        // Sellos al día: un catálogo reescrito sin cambios no se relee otra vez.
        state.catalog = Some(marks);
        heartbeat(&opts, Some(versions)).await;
        return None;
    }
    // Comandos presentes en cada binario y ayudas: la primera petición de la
    // barra de comandos ya no lee cientos de MB.
    catalog_cli::warm(native).await;
    let (watch, marks) = blocking({
        let opts = opts.clone();
        move || {
            let paths = model_paths(&opts);
            let hooks = opts.hooks.clone();
            let registry = opts
                .repo_root
                .as_ref()
                .map(|r| r.join("config/providers.json"))
                .unwrap_or_default();
            // `grok_home=os.path.expanduser("~/.grok")`, nunca `GROK_HOME`.
            let grok = opts.home.join(".grok");
            let at = WatchPaths {
                paths: &paths,
                hooks: &hooks,
                registry: &registry,
                grok_home: Some(&grok),
            };
            let watch = model_watch::watch_models(&host, &at, now_int(&opts));
            // Después del sondeo: `grok models` reescribe su caché.
            (watch, catalog_marks(&opts, Some(&marks)))
        }
    })
    .await?;
    let watch = watch.ok()?;
    state.last_full = (opts.clock_seconds)();
    state.catalog = Some(marks);
    if !watch.news.is_empty() {
        notify_models(native, &watch.news, &versions).await;
    }
    // Noticias de skills y MCPs (patrón Radar): en las mismas vueltas.
    news(native, &opts, handle).await;
    state.versions = versions;
    heartbeat(&opts, None).await;
    Some(watch)
}

/// `_model_watch_notify(news, versions)`.
async fn notify_models(
    native: &Native,
    news: &[(String, Vec<String>)],
    versions: &Map<String, Value>,
) {
    for (prov, models) in news {
        // Todos los modelos: el Python dejaba cuatro y «…».
        let body = models.join(", ");
        let detail = if prov == "claude" {
            "detectados en el binario; disponibilidad sin verificar"
        } else {
            "detectados en el CLI; los catálogos locales actualizan el selector"
        };
        let cli = versions
            .get(prov)
            .map(py::str_of)
            .unwrap_or_else(|| "?".to_owned());
        let title = format!("Modelos nuevos de {prov} detectados");
        let excerpt = format!("{body} (CLI {cli}) — {detail}");
        notice(native, &title, &excerpt, "modelos").await;
    }
}

/// El cuerpo del POST a cc-notifyd: `{"title", "kind": "info", "project",
/// "body"}` con el texto entero y, si no cabe en el `body` de cc-notifyd,
/// también en `full`. El único recorte es el tope de `full` del receptor
/// (lo que pase de ahí no lo guardaría nadie).
fn notify_payload(title: &str, text: &str, project: &str) -> Value {
    let fits = text.chars().nth(NOTIFYD_BODY_CHARS).is_none();
    let text = match text.char_indices().nth(NOTIFYD_FULL_CHARS) {
        Some((end, _)) => text.get(..end).unwrap_or(text),
        None => text,
    };
    let mut payload = json!({"title": title, "kind": "info", "project": project, "body": text});
    if !fits {
        payload["full"] = text.into();
    }
    payload
}

/// El texto del aviso de noticias: una línea por noticia nueva, con su
/// título entero y su fuente (qué noticias son, no solo cuántas).
fn news_text(news: &[Value]) -> String {
    let field = |item: &Value, key: &str| {
        item.get(key)
            .and_then(Value::as_str)
            .map(str::trim)
            .unwrap_or_default()
            .to_owned()
    };
    news.iter()
        .filter_map(|item| {
            let (title, source) = (field(item, "title"), field(item, "source"));
            match (title.is_empty(), source.is_empty()) {
                (true, _) => None,
                (false, true) => Some(title),
                (false, false) => Some(format!("{title} · {source}")),
            }
        })
        .collect::<Vec<_>>()
        .join("\n")
}

/// `notice_emit("announcement", title, excerpt)` y el POST a cc-notifyd
/// (`notify_payload`).
async fn notice(native: &Native, title: &str, excerpt: &str, project: &str) {
    crate::dash::native::usage::pane_models::notice_emit(
        native,
        "announcement",
        title,
        excerpt,
        None,
        None,
    )
    .await;
    let payload = notify_payload(title, excerpt, project);
    if let Ok(body) = response_dumps(&payload) {
        native
            .options()
            .notifyd
            .post_checked(body, NOTIFY_TIMEOUT)
            .await;
    }
}

/// `watch_news(HOOKS)` y, si hay algo nuevo, su aviso con todas las noticias
/// nuevas (el Python mandaba solo la primera, cortada a 140 caracteres).
async fn news(native: &Native, opts: &NativeOptions, handle: Handle) {
    let fetch = FrontFetch {
        handle,
        feeds: Arc::clone(&opts.news_feeds),
    };
    let watched = blocking({
        let opts = opts.clone();
        move || {
            let seconds = Arc::clone(&opts.clock_seconds);
            let clock = move || seconds();
            let sources = Sources {
                fetch: &fetch,
                endpoints: fetch.feeds.endpoints(),
                clock: &clock,
            };
            news_watch::watch_news(&sources, &opts.hooks, now_int(&opts))
        }
    })
    .await;
    let Some(Ok(watched)) = watched else {
        return;
    };
    if watched.news.is_empty() {
        return;
    }
    let title = format!("Noticias de skills/MCPs ({})", watched.news.len());
    notice(native, &title, &news_text(&watched.news), "noticias").await;
}

/// El latido: `snap = _read_json_quiet(MODEL_WATCH_FILE) or {}`,
/// `snap["heartbeatAt"] = int(time.time())` (y en la vuelta barata
/// `snap.setdefault("versions", versions)`), `write_json_file(indent=1)`.
/// Todo error se traga; lo que el port no lee con certeza, no se reescribe.
async fn heartbeat(opts: &NativeOptions, versions: Option<Map<String, Value>>) {
    let opts = opts.clone();
    let _ = blocking(move || {
        let Ok(doc) =
            super::super::files::DomainDocument::new(&opts.home, &opts.hooks, "model-watch.json")
        else {
            return;
        };
        let Ok(access) = doc.access() else { return };
        let _lock = if access.mode() == comandos_store::unified::Mode::Sealed {
            None
        } else {
            let Ok(lock) = super::super::files::FileLock::acquire(&doc.file) else {
                return;
            };
            Some(lock)
        };
        let _ = access.with_write_transaction(|| {
            (|| {
                let mut snap = match light::value_from(doc.strict_under(&access)) {
                    Ok(Some(Value::Object(map))) => map,
                    Ok(Some(v)) if py::truthy(&v) => return,
                    Ok(_) => Map::new(),
                    Err(_) => return,
                };
                snap.insert("heartbeatAt".into(), now_int(&opts).into());
                if let Some(versions) = versions {
                    snap.entry("versions").or_insert(Value::Object(versions));
                }
                if let Ok(text) = indent_dumps(&Value::Object(snap), 1, true) {
                    let _ = doc.write_under(&access, text.as_bytes(), (opts.clock)());
                }
            })();
            Ok::<(), ()>(())
        });
    })
    .await;
}

// ---------------------------------------------------------------------------
// Bucle
// ---------------------------------------------------------------------------

/// `_model_watch_loop`: 90 s de espera, una vuelta, 600 s. Tarea registrada
/// del frente; se para con `stop`, con el frente apagado o soltado.
pub fn start(native: &Arc<Native>, stop: Arc<Stop>) -> bool {
    start_with(native, stop, FIRST_DELAY, PERIOD)
}

/// `start` con las esperas inyectadas (pruebas).
pub fn start_with(
    native: &Arc<Native>,
    stop: Arc<Stop>,
    first: Duration,
    period: Duration,
) -> bool {
    let weak = Arc::downgrade(native);
    native.tasks().spawn(run(weak, stop, first, period)).is_ok()
}

async fn run(weak: Weak<Native>, stop: Arc<Stop>, first: Duration, period: Duration) {
    let mut wait = first;
    loop {
        tokio::select! {
            () = tokio::time::sleep(wait) => {}
            () = stop.wait() => return,
        }
        if stop.is_set() {
            return;
        }
        match weak.upgrade() {
            Some(native) if native.enabled() => {
                cycle(&native, false).await;
            }
            _ => return,
        }
        wait = period;
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::{Duration, SystemTime};

    fn dir(tag: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "comandos-model-watch-{tag}-{}-{}",
            std::process::id(),
            SystemTime::now()
                .duration_since(SystemTime::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir_all(dir.join(".codex")).unwrap();
        dir
    }

    fn cache(fetched_at: &str, models: &[&str]) -> String {
        let models: Vec<Value> = models.iter().map(|id| json!({"slug": id})).collect();
        json!({"fetched_at": fetched_at, "etag": fetched_at, "models": models}).to_string()
    }

    /// Reescribe el archivo en su sitio (mismo inodo) con otro `mtime`.
    fn rewrite(path: &Path, text: &str, mtime: SystemTime) {
        std::fs::write(path, text).unwrap();
        std::fs::File::options()
            .write(true)
            .open(path)
            .unwrap()
            .set_modified(mtime)
            .unwrap();
    }

    /// La causa del escaneo completo en cada vuelta: Codex reescribe su caché
    /// cada ~5 min con los mismos modelos y otro `fetched_at`. Eso ya no es
    /// un cambio; otros modelos, sí.
    #[test]
    fn rewritten_catalog_with_same_models_is_not_a_change() {
        let home = dir("firma");
        let paths = catalog_paths(&home, &home, None, None);
        let t0 = SystemTime::now() - Duration::from_secs(3_600);
        rewrite(&paths.codex, &cache("2026-12-23T20:19:07Z", &["gpt-9"]), t0);
        let first = marks_of(&paths, None);
        assert!(
            catalog_changed(None, &first),
            "sin vuelta anterior: escaneo"
        );
        assert_eq!(first.len(), 5);
        assert!(first[0].digest.is_some());
        // Los que no existen: sin marca.
        assert!(first[1..].iter().all(|m| *m == CatalogMark::default()));

        // Misma lista, otro `fetched_at`/`etag` y otro `mtime`.
        let t1 = t0 + Duration::from_secs(270);
        rewrite(&paths.codex, &cache("2026-12-23T20:23:37Z", &["gpt-9"]), t1);
        let second = marks_of(&paths, Some(&first));
        assert_ne!(second[0].stamp, first[0].stamp, "el sello sí cambió");
        assert!(!catalog_changed(Some(&first), &second));

        // Un modelo más: cambio.
        let t2 = t1 + Duration::from_secs(270);
        rewrite(
            &paths.codex,
            &cache("2026-12-23T20:28:08Z", &["gpt-9", "gpt-10"]),
            t2,
        );
        let third = marks_of(&paths, Some(&second));
        assert!(catalog_changed(Some(&second), &third));

        // Aparece otro catálogo: cambio.
        std::fs::create_dir_all(home.join(".grok")).unwrap();
        rewrite(&paths.grok, &cache("x", &["grok-9"]), t2);
        let fourth = marks_of(&paths, Some(&third));
        assert!(catalog_changed(Some(&third), &fourth));
        // Y desaparece: cambio.
        std::fs::remove_file(&paths.grok).unwrap();
        assert!(catalog_changed(
            Some(&fourth),
            &marks_of(&paths, Some(&fourth))
        ));
        let _ = std::fs::remove_dir_all(&home);
    }

    /// E/S acotada: un archivo con el mismo sello no se vuelve a leer, y uno
    /// ilegible (a medio escribir) no cuenta como cambio y se relee después.
    #[test]
    fn untouched_catalog_is_not_reread_and_unreadable_keeps_its_digest() {
        let home = dir("sello");
        let paths = catalog_paths(&home, &home, None, None);
        let t0 = SystemTime::now() - Duration::from_secs(3_600);
        let before = cache("a", &["gpt-9"]);
        rewrite(&paths.codex, &before, t0);
        let first = marks_of(&paths, None);
        // Mismo tamaño, inodo y `mtime` con otro contenido: si se releyera,
        // la huella cambiaría.
        let after = cache("a", &["gpt-8"]);
        assert_eq!(before.len(), after.len());
        rewrite(&paths.codex, &after, t0);
        let second = marks_of(&paths, Some(&first));
        assert_eq!(second, first);
        // Sin marcas previas sí se lee.
        assert_ne!(marks_of(&paths, None)[0].digest, first[0].digest);

        // A medio escribir: conserva la huella y queda sin sello.
        rewrite(
            &paths.codex,
            "{\"fetched_at\": \"b\", \"mod",
            t0 + Duration::from_secs(60),
        );
        let torn = marks_of(&paths, Some(&first));
        assert_eq!(torn[0].digest, first[0].digest);
        assert_eq!(torn[0].stamp, None);
        assert!(!catalog_changed(Some(&first), &torn));
        // Ya entero: se relee (no hay sello que lo evite) y, si es lo mismo
        // que antes, no hay cambio.
        rewrite(&paths.codex, &before, t0 + Duration::from_secs(60));
        let whole = marks_of(&paths, Some(&torn));
        assert!(whole[0].stamp.is_some());
        assert!(!catalog_changed(Some(&torn), &whole));
        let _ = std::fs::remove_dir_all(&home);
    }

    /// El aviso de noticias dice qué noticias son, todas y sin cortar a 140.
    #[test]
    fn news_notice_lists_every_item_in_full() {
        let long = "Anthropic publica un paquete de skills para Claude Code ".repeat(3);
        let long = long.trim();
        assert!(long.chars().count() > 140);
        let news = vec![
            json!({"source": "hackernews", "kind": "skill", "title": long, "url": "https://ex.test/1"}),
            json!({"source": "devpost", "kind": "hackathon", "title": "Cosmo Hacks 2026", "url": "https://ex.test/2"}),
            json!({"kind": "mcp", "title": " Sin fuente ", "url": "https://ex.test/3"}),
            json!({"source": "x", "url": "https://ex.test/4"}),
        ];
        let text = news_text(&news);
        assert_eq!(
            text,
            format!("{long} · hackernews\nCosmo Hacks 2026 · devpost\nSin fuente")
        );
        let payload = notify_payload("Noticias de skills/MCPs (4)", &text, "noticias");
        assert_eq!(payload["body"], Value::from(text.clone()));
        assert_eq!(payload["kind"], "info");
        assert_eq!(payload["project"], "noticias");
        // Cabe en el `body` de cc-notifyd: el cuerpo es el del Python, sin `full`.
        assert!(text.chars().count() <= NOTIFYD_BODY_CHARS);
        assert!(payload.get("full").is_none());
    }

    /// Lo que no cabe en el `body` de cc-notifyd viaja entero en `full`.
    #[test]
    fn long_notice_travels_whole_in_full() {
        let text = (1..=40)
            .map(|i| format!("Noticia número {i} con un título largo · fuente"))
            .collect::<Vec<_>>()
            .join("\n");
        assert!(text.chars().count() > NOTIFYD_BODY_CHARS);
        let payload = notify_payload("Noticias de skills/MCPs (40)", &text, "noticias");
        assert_eq!(payload["body"], Value::from(text.clone()));
        assert_eq!(payload["full"], Value::from(text));
        // Solo el tope del receptor recorta.
        let huge = "ñ".repeat(NOTIFYD_FULL_CHARS + 10);
        let payload = notify_payload("t", &huge, "noticias");
        assert_eq!(
            payload["full"].as_str().unwrap().chars().count(),
            NOTIFYD_FULL_CHARS
        );
        assert_eq!(payload["body"], payload["full"]);
    }
}
