//! Límites de proveedor: `_limits_cache` (bin/cc-dash:414-419),
//! `usage_provider_limits` (1309) y `_refresh_provider_limits` (1160).
//! La red y la lectura de archivos corren en una tarea; quien pide responde
//! con lo que hay (D3). Sin efectos de uso (`usage_effects = false`, la sombra)
//! no hay refresco: ni red ni escrituras (R4).
use super::super::{
    NativeOptions,
    lanes::{Lane, UsageBackend, UsageImportBackend},
};
use comandos_core::json::{truthy, workspace_loads};
use comandos_runtime::limits::{self as lim, AbortRefresh, Raised};
use comandos_store::usage_read;
use futures_util::future::BoxFuture;
use serde_json::{Map, Value};
use std::{
    borrow::Cow,
    path::{Path, PathBuf},
    sync::{
        Arc, Mutex, MutexGuard, OnceLock,
        atomic::{AtomicUsize, Ordering},
    },
    time::Duration,
};

/// How often the providers are asked by themselves. It was 60 s (`LIMITS_TTL`,
/// cc-dash:416), and Claude's quota endpoint refused every fourth read with a
/// 429 (measured 1-dic-2026: three reads a minute apart answer, the next one
/// does not), so the quotas alternated three fresh minutes with four stale
/// ones. A read every three minutes always answers.
pub const LIMITS_TTL_S: i64 = 180;
/// The same wait after a read the provider refused.
pub const LIMITS_ERROR_TTL_S: i64 = 180;

/// A refresh asked by hand (the ↻ of Consumos) starts when the last read is at
/// least this old: pressing the button over and over never hammers the provider.
pub const FORCE_MIN_S: i64 = 15;
/// The same after a read the provider refused (Claude answers 429 when asked too
/// often): insisting only makes it refuse for longer.
pub const FORCE_MIN_AFTER_ERROR_S: i64 = 60;

/// `_http_json(..., timeout=8)`: plazo por operación de socket.
const OAUTH_TIMEOUT: Duration = Duration::from_secs(8);

/// Plazo total por cuenta (R4): DNS, conexión y lectura de 8 s cada una y un
/// cuerpo que gotea no dejan el refresco en vuelo para siempre.
const ACCOUNT_DEADLINE: Duration = Duration::from_secs(30);

pub type HttpFuture = BoxFuture<'static, Result<Value, String>>;

/// GET JSON con `Authorization: Bearer <token>`, `anthropic-beta:
/// oauth-2025-04-20` y `Content-Type: application/json`; `Err` = `str(e)` del
/// `urllib` del Python. El token nunca se registra ni se devuelve.
pub trait OauthHttp: Send + Sync + 'static {
    fn get_json(&self, url: &'static str, token: String, timeout: Duration) -> HttpFuture;
}

pub struct Limits {
    pub rows: Vec<Map<String, Value>>,
    pub health: Map<String, Value>,
    /// Hubo al menos un refresco completo (`at > 0`) y en alguno la cuenta
    /// `main` no falló: las filas de `main` son las de una lectura real, no la
    /// caché vacía del arranque. Si `main` falla (p. ej. 429) desde el primer
    /// refresco, el frente no tiene «último dato bueno» y el Python, vivo desde
    /// antes, sí: el pronóstico saldría distinto (I1 de la revisión de la 5a).
    pub loaded: bool,
}

#[derive(Default)]
struct LimitsState {
    /// `int(time.time())` del último refresco completo; 0 = nunca.
    at: i64,
    rows: Vec<Map<String, Value>>,
    health: Map<String, Value>,
    refreshing: bool,
    /// Algún refresco terminó sin error de la cuenta `main` (incluido «no
    /// configurada» o sin credenciales): desde entonces sus filas, frescas o
    /// las últimas buenas, son las mismas que vería el Python.
    main_read: bool,
}

/// Una entrada: la última lectura completa (cota explícita, regla 6).
#[derive(Default)]
pub struct LimitsCache {
    state: Mutex<LimitsState>,
    emails: Mutex<lim::EmailCache>,
    /// Aviso de fin de refresco (se publicó la caché o terminó la tarea).
    done: tokio::sync::Notify,
    /// Escrituras de fotos de cuota en vuelo: el refresco ya terminó y no las
    /// espera (las pruebas sí, `writing_snapshots`).
    writes: AtomicUsize,
}

/// Una escritura de fotos de cuota en vuelo mientras vive.
struct Writing(Arc<LimitsCache>);

impl Writing {
    fn start(cache: &Arc<LimitsCache>) -> Self {
        cache.writes.fetch_add(1, Ordering::AcqRel);
        Self(cache.clone())
    }
}

impl Drop for Writing {
    fn drop(&mut self) {
        self.0.writes.fetch_sub(1, Ordering::AcqRel);
    }
}

/// Lo que la tarea de refresco necesita, sin `&Native` (D13).
#[derive(Clone)]
pub struct RefreshDeps {
    pub opts: NativeOptions,
    pub usage: Arc<Lane<UsageBackend>>,
    /// El carril de escritura: las fotos de cuota no esperan a las lecturas (R3).
    pub import_lane: Arc<Lane<UsageImportBackend>>,
}

impl LimitsCache {
    /// Solo para las pruebas: una caché ya llena que nunca se refrescó.
    #[doc(hidden)]
    pub fn with_rows(rows: Vec<Map<String, Value>>) -> Self {
        Self {
            state: Mutex::new(LimitsState {
                rows,
                ..LimitsState::default()
            }),
            ..Self::default()
        }
    }

    fn lock(&self) -> MutexGuard<'_, LimitsState> {
        self.state.lock().unwrap_or_else(|p| p.into_inner())
    }

    pub fn refreshing(&self) -> bool {
        self.lock().refreshing
    }

    /// Hay fotos de cuota de un refresco ya terminado escribiéndose.
    pub fn writing_snapshots(&self) -> bool {
        self.writes.load(Ordering::Acquire) > 0
    }

    fn copy(st: &LimitsState) -> Limits {
        Limits {
            rows: st.rows.clone(),
            health: st.health.clone(),
            loaded: st.at > 0 && st.main_read,
        }
    }

    /// `usage_provider_limits(force=False)`: si venció y no hay refresco en
    /// vuelo, lanza uno en una tarea; siempre devuelve la copia actual.
    pub fn get(self: &Arc<Self>, deps: &RefreshDeps) -> Limits {
        self.kick(deps, false);
        Self::copy(&self.lock())
    }

    /// When the last complete read finished (unix seconds; 0 = never).
    pub fn at(&self) -> i64 {
        self.lock().at
    }

    /// Seconds until the next read by itself is due (0 = now): a live view asks
    /// again right then instead of polling in between for the same figures.
    pub fn due_in(&self, deps: &RefreshDeps) -> i64 {
        let at = self.lock().at;
        (at + LIMITS_TTL_S - secs(&deps.opts)).max(0)
    }

    /// What a live view says about Claude's quotas: when they were last really
    /// read (the oldest account's newest row; a read the provider refused keeps
    /// the rows of the one before, so this is not `at`) and why the last read
    /// failed, if it did.
    pub fn claude_read(&self) -> (i64, Option<String>) {
        let st = self.lock();
        let mut newest: std::collections::BTreeMap<&str, i64> = std::collections::BTreeMap::new();
        for row in &st.rows {
            if row.get("provider").and_then(Value::as_str) != Some("claude") {
                continue;
            }
            let account = row.get("account").and_then(Value::as_str).unwrap_or("");
            let captured = row.get("captured_at").and_then(Value::as_i64).unwrap_or(0);
            let seen = newest.entry(account).or_insert(0);
            *seen = (*seen).max(captured);
        }
        let read = newest.values().copied().min().unwrap_or(st.at);
        let error = st
            .health
            .iter()
            .filter(|(key, _)| key.starts_with("claude_oauth"))
            .find(|(_, h)| h.get("status").and_then(Value::as_str) == Some("error"))
            .map(|(_, h)| h.get("error").and_then(Value::as_str).unwrap_or("error").to_owned());
        (read, error)
    }

    /// Waits up to `wait` for the refresh in flight (returns at once when there is
    /// none): a view that just asked for fresh quotas answers with them instead of
    /// with the read before. Async: the runtime stays free.
    pub async fn settle(&self, wait: Duration) {
        let notified = self.done.notified();
        tokio::pin!(notified);
        // Registered before looking at the state: no notice is lost in between.
        notified.as_mut().enable();
        if !self.lock().refreshing {
            return;
        }
        let _ = tokio::time::timeout(wait, notified).await;
    }

    /// Starts a refresh when the cache expired (`get`), or, asked by hand
    /// (`force`), when the last read is older than [FORCE_MIN_S]. Returns whether
    /// a refresh is in flight afterwards.
    pub fn kick(self: &Arc<Self>, deps: &RefreshDeps, force: bool) -> bool {
        let now = (deps.opts.clock)() as f64 / 1000.0;
        let start = {
            let mut st = self.lock();
            let error = st
                .health
                .get("claude_oauth")
                .and_then(|h| h.get("status"))
                .and_then(Value::as_str)
                == Some("error");
            let ttl = if error {
                LIMITS_ERROR_TTL_S
            } else {
                LIMITS_TTL_S
            };
            let ttl = match (force, error) {
                (true, true) => FORCE_MIN_AFTER_ERROR_S,
                (true, false) => FORCE_MIN_S,
                (false, _) => ttl,
            };
            let stale = now - st.at as f64 > ttl as f64;
            let start = deps.opts.usage_effects && stale && !st.refreshing;
            if start {
                st.refreshing = true;
            }
            start
        };
        if start {
            match tokio::runtime::Handle::try_current() {
                Ok(handle) => {
                    handle.spawn(refresh(self.clone(), deps.clone()));
                }
                // Fuera de un runtime no hay dónde correr la red: no se lanza.
                Err(_) => self.lock().refreshing = false,
            }
        }
        self.lock().refreshing
    }

    /// La copia actual, sin lanzar refresco: una ruta calcula con ella y llama a
    /// `get` (el efecto) solo cuando ya no puede declinar. Son las mismas filas
    /// que `get` devolvería: el refresco que lanza corre en otra tarea.
    pub fn current(&self) -> Limits {
        Self::copy(&self.lock())
    }

    /// `get` y, si la caché aún no está cargada (`Limits::loaded`; arranque
    /// del frente), espera como mucho `wait` al refresco en vuelo. `None`: sigue
    /// sin cargar (sin efectos de uso no hay refresco; red colgada; el lector
    /// abortó sin red; la cuenta `main` solo ha fallado desde el arranque) y
    /// quien llama no sabe qué filas ve el Python, que ya tiene su caché llena
    /// o sus últimas filas buenas. La espera es async: el runtime sigue libre.
    pub async fn get_loaded(
        self: &Arc<Self>,
        deps: &RefreshDeps,
        wait: Duration,
    ) -> Option<Limits> {
        let limits = self.get(deps);
        if limits.loaded {
            return Some(limits);
        }
        let notified = self.done.notified();
        tokio::pin!(notified);
        // Registrado antes de mirar el estado: un aviso intermedio no se pierde.
        notified.as_mut().enable();
        {
            let st = self.lock();
            let limits = Self::copy(&st);
            if limits.loaded {
                return Some(limits);
            }
            if !st.refreshing {
                return None;
            }
        }
        let _ = tokio::time::timeout(wait, notified).await;
        let limits = Self::copy(&self.lock());
        limits.loaded.then_some(limits)
    }

    /// D5: `attach_token_counts` sobre las filas cacheadas, como el Python (que
    /// muta las mismas `dict` que guarda): el primer valor se queda.
    pub fn attach_tokens(&self, windows: &Value) -> Vec<Map<String, Value>> {
        let mut st = self.lock();
        comandos_core::usage_state::attach_token_counts(&mut st.rows, windows);
        st.rows.clone()
    }
}

/// `finally: _limits_refreshing = False`, también si la tarea se cancela.
struct Reset(Arc<LimitsCache>);

impl Drop for Reset {
    fn drop(&mut self) {
        self.0.lock().refreshing = false;
        self.0.done.notify_waiters();
    }
}

fn secs(opts: &NativeOptions) -> i64 {
    (opts.clock)().div_euclid(1000)
}

/// `~` a partir de `~/.claude/hooks`.
fn home_of(hooks: &Path) -> PathBuf {
    hooks
        .parent()
        .and_then(Path::parent)
        .map_or_else(|| hooks.join("../.."), Path::to_path_buf)
}

/// `spawn_blocking`; un pánico del lector es `None` (el `except` del Python).
async fn blocking<T: Send + 'static>(job: impl FnOnce() -> T + Send + 'static) -> Option<T> {
    tokio::task::spawn_blocking(job).await.ok()
}

struct Collected {
    rows: Vec<Map<String, Value>>,
    /// `claude + codex + grok + agy`: lo que va a `record_quota_snapshots`.
    snapshot: Vec<Value>,
    health: Map<String, Value>,
}

async fn refresh(cache: Arc<LimitsCache>, deps: RefreshDeps) {
    let reset = Reset(cache.clone());
    let mut networked = false;
    // `AbortRefresh`: el hilo del Python moría y la caché no cambiaba. Si ya
    // hubo red, se fija `at` igualmente (las filas y la salud no cambian): sin
    // eso cada `get` posterior repetiría la petición OAuth sin TTL. Diferencia
    // aceptada con el Python, que reintentaba en cada sondeo.
    let done = match collect(&cache, &deps, &mut networked).await {
        Ok(done) => done,
        Err(AbortRefresh) => {
            if networked {
                cache.lock().at = secs(&deps.opts);
            }
            return;
        }
    };
    let at = secs(&deps.opts);
    {
        let mut st = cache.lock();
        // `main` sin error en esta lectura: a partir de aquí sus filas son
        // reales (o, tras un fallo posterior, las últimas buenas con `stale`).
        let main_failed = done
            .health
            .get("claude_oauth")
            .and_then(|h| h.get("status"))
            .and_then(Value::as_str)
            == Some("error");
        st.main_read |= !main_failed;
        st.at = at;
        st.rows = done.rows;
        st.health = done.health;
    }
    // El refresco termina aquí: quien espera la primera lectura (`get_loaded`)
    // no espera la escritura de las fotos de cuota, y un `get` posterior puede
    // lanzar el siguiente mientras se escriben. La escritura cuenta como en
    // vuelo desde antes de soltar `reset`: sin hueco entre los dos estados.
    let writing = (!done.snapshot.is_empty()).then(|| Writing::start(&cache));
    drop(reset);
    // `try: record_quota_snapshots(...) except: pass`. Va después de publicar la
    // caché, por el carril de escritura (R3: nadie espera la escritura ni la
    // escritura espera a las lecturas del carril de uso), y nunca crea la base (A3).
    if let Some(_writing) = writing
        && db_exists(&deps.opts.usage_db).await
    {
        let snapshot = done.snapshot;
        let _ = deps
            .import_lane
            .with(move |u| usage_read::record_quota_snapshots(&u.conn, &snapshot, at))
            .await;
    }
}

/// `os.path.exists` en un hilo de bloqueo (un `stat` puede bloquear).
async fn db_exists(path: &Path) -> bool {
    let path = path.to_path_buf();
    blocking(move || path.exists()).await.unwrap_or(false)
}

/// `_measured_usage` por el carril de uso; cualquier fallo es el `except` (`None`).
/// Sin base no se abre el carril: el refresco nunca la crea (A3).
async fn measured(deps: &RefreshDeps, provider: &'static str) -> Option<Value> {
    if !db_exists(&deps.opts.usage_db).await {
        return None;
    }
    let now = secs(&deps.opts);
    let day = deps.opts.zone.day_start(now)?;
    deps.usage
        .with(move |u| usage_read::measured_usage(&u.conn, provider, now, day))
        .await
        .ok()?
        .ok()?
}

/// `health.update({"status": "error", "error": str(e)[:240]})`.
fn mark_error(health: &mut Map<String, Value>, error: &str) {
    health.insert("status".into(), "error".into());
    health.insert(
        "error".into(),
        error.chars().take(240).collect::<String>().into(),
    );
}

/// Texto de `health.error` cuando la respuesta OAuth no se puede interpretar
/// con certeza como el Python (`Raised::Unsure`). Diferencia aceptada: el
/// Python guardaría el `str(e)` de su excepción o las filas.
pub const OAUTH_UNSURE_ERROR: &str = "respuesta OAuth no reproducible por el frente";

/// `~/.claude` («main») con el mismo correo que una cuenta con nombre es esa
/// cuenta: misma cuota, una sola tarjeta en Consumos.
fn claude_twins(emails: &[(String, String)]) -> std::collections::BTreeMap<String, String> {
    let mut twins = std::collections::BTreeMap::new();
    let main = emails.iter().find(|(alias, _)| alias == "main");
    if let Some((_, address)) = main
        && let Some((alias, _)) = emails.iter().find(|(a, e)| a != "main" && e == address)
    {
        twins.insert("claude:main".to_owned(), alias.clone());
    }
    twins
}

const CLAUDE_MESSAGES_PROBE_URL: &str = "https://api.anthropic.com/v1/messages";

fn oauth_lacks_profile_scope(path: &Path) -> bool {
    let Ok(text) = std::fs::read_to_string(path) else {
        return false;
    };
    let Ok(val) = serde_json::from_str::<Value>(&text) else {
        return false;
    };
    let Some(oauth) = val.get("claudeAiOauth").and_then(Value::as_object) else {
        return false;
    };
    if oauth.get("subscriptionTypeSource").and_then(Value::as_str) == Some("setup_token") {
        return true;
    }
    let Some(scopes) = oauth.get("scopes").and_then(Value::as_array) else {
        return false;
    };
    if scopes.is_empty() {
        return false;
    }
    let has_profile = scopes.iter().any(|s| s.as_str() == Some("user:profile"));
    let has_inference = scopes.iter().any(|s| s.as_str() == Some("user:inference"));
    has_inference && !has_profile
}

/// `networked` pasa a `true` antes de la primera petición de red.
async fn collect(
    cache: &Arc<LimitsCache>,
    deps: &RefreshDeps,
    networked: &mut bool,
) -> Result<Collected, AbortRefresh> {
    let o = &deps.opts;
    let home = home_of(&o.hooks);
    let zone = o.zone.clone();
    // Lectura local en un salto: rollouts de Codex, cuentas y sus tokens. El
    // Python lee cada token justo antes de su petición; un error en cualquiera
    // mata el hilo igual y la caché queda como estaba.
    let now = secs(o);
    let (codex, accounts) = blocking({
        let home = home.clone();
        let zone = zone.clone();
        move || -> Result<_, AbortRefresh> {
            let codex =
                lim::read_codex_rate_limits(&home.join(".codex/sessions"), now, 16, zone.as_ref())?;
            let mut accounts = Vec::new();
            for (alias, path) in lim::claude_account_creds(&home) {
                let token = lim::oauth_token(&path)?;
                let probe_only = oauth_lacks_profile_scope(&path);
                accounts.push((alias, path, token, probe_only));
            }
            Ok((codex, accounts))
        }
    })
    .await
    .ok_or(AbortRefresh)??;

    let mut claude: Vec<Value> = Vec::new();
    let mut health = Map::new();
    let mut emails: Vec<(String, String)> = Vec::new();
    for (alias, path, token, probe_only) in accounts {
        let ts = secs(o);
        let mut h = Map::new();
        h.insert("provider".into(), "claude".into());
        h.insert("source".into(), "oauth".into());
        h.insert("configured".into(), false.into());
        h.insert("status".into(), "missing".into());
        let mut rows = Vec::new();
        if !token.is_empty() {
            h.insert("configured".into(), true.into());
            *networked = true;
            let url = if probe_only {
                CLAUDE_MESSAGES_PROBE_URL
            } else {
                lim::CLAUDE_OAUTH_USAGE_URL
            };
            let call = o.oauth.get_json(url, token, OAUTH_TIMEOUT);
            match tokio::time::timeout(ACCOUNT_DEADLINE, call).await {
                Ok(Ok(payload)) => {
                    h.insert("status".into(), "ok".into());
                    h.insert("last_success_at".into(), ts.into());
                    match lim::parse_claude_oauth_limits(&payload, ts, zone.as_ref()) {
                        Ok(parsed) => rows = parsed,
                        Err(Raised::Exception(e)) => mark_error(&mut h, &e),
                        // Tras la red no se aborta (abortar dejaba `at` sin
                        // fijar): error propio y el TTL de error (180 s).
                        Err(Raised::Unsure) => mark_error(&mut h, OAUTH_UNSURE_ERROR),
                    }
                }
                Ok(Err(e)) => mark_error(&mut h, &e),
                Err(_) => mark_error(&mut h, "<urlopen error timed out>"),
            }
        }
        // `account_email_for_dir(os.path.dirname(path), "claude")`.
        let dir = path.parent().map(Path::to_path_buf).unwrap_or_default();
        let email = blocking({
            let cache = cache.clone();
            move || {
                let mut emails = cache.emails.lock().unwrap_or_else(|p| p.into_inner());
                lim::email_for_dir(&mut emails, &dir, "claude")
            }
        })
        .await
        .and_then(Result::ok);
        if let Some(address) = email.as_ref().and_then(Value::as_str).filter(|e| !e.is_empty()) {
            emails.push((alias.clone(), address.to_lowercase()));
        }
        for row in &mut rows {
            if let Some(row) = row.as_object_mut() {
                row.insert("account".into(), alias.as_str().into());
                if let Some(email) = email.as_ref().filter(|e| truthy(e)) {
                    row.insert("accountEmail".into(), email.clone());
                }
                if alias != "main" {
                    let id = row.get("id").and_then(Value::as_str).unwrap_or("");
                    let id = format!("{alias}:{id}");
                    row.insert("id".into(), id.into());
                }
            }
        }
        if rows.is_empty() && h.get("status").and_then(Value::as_str) == Some("error") {
            // Fetch fallido (p. ej. 429): el último dato bueno DE ESA cuenta.
            rows = cache
                .lock()
                .rows
                .iter()
                .filter(|r| {
                    r.get("provider").and_then(Value::as_str) == Some("claude")
                        && match r.get("account").filter(|a| truthy(a)) {
                            Some(account) => account.as_str() == Some(alias.as_str()),
                            None => alias == "main",
                        }
                })
                .map(|r| Value::Object(r.clone()))
                .collect();
            h.insert("stale".into(), (!rows.is_empty()).into());
        }
        h.insert("account".into(), alias.as_str().into());
        let key = if alias == "main" {
            "claude_oauth".to_owned()
        } else {
            format!("claude_oauth:{alias}")
        };
        health.insert(key, Value::Object(h));
        claude.extend(rows);
    }
    comandos_core::analytics_week::set_account_twins(claude_twins(&emails));

    let quotas = blocking({
        let (home, hooks) = (o.home.clone(), o.hooks.clone());
        move || {
            super::super::files::DomainDocument::new(&home, &hooks, "provider-quotas.json")
                .ok()
                .and_then(|d| d.read_bytes().ok().flatten())
                .map_or_else(Map::new, |bytes| lim::user_quotas_bytes(&bytes))
        }
    })
    .await
    .unwrap_or_default();

    // Grok: consumo medido local y el límite oficial del log del CLI.
    let grok_measured = measured(deps, "grok").await;
    let official = blocking({
        let home = home.clone();
        let zone = zone.clone();
        let now = secs(o);
        move || {
            let homes: Vec<PathBuf> = lim::grok_account_homes(&home)
                .into_iter()
                .map(|(_, h)| h)
                .collect();
            lim::read_grok_credit_limits(&homes, now, zone.as_ref())
        }
    })
    .await
    .flatten();
    let mut grok = Vec::new();
    if grok_measured.is_some() || official.is_some() {
        let quota = lim::quota_tokens_7d(&quotas, "grok")?;
        grok.extend(lim::grok_row(
            grok_measured.as_ref(),
            official.as_ref(),
            quota,
            secs(o),
        ));
    }

    // Groq: consumo medido y las cabeceras `x-ratelimit-*` guardadas.
    let groq_measured = measured(deps, "groq").await;
    let headers = blocking({
        let (home, hooks) = (o.home.clone(), o.hooks.clone());
        let now = secs(o);
        move || {
            super::super::files::DomainDocument::new(&home, &hooks, "groq-ratelimit.json")
                .ok()
                .and_then(|d| d.read_bytes().ok().flatten())
                .map_or_else(Vec::new, |bytes| lim::read_groq_headers_bytes(&bytes, now))
        }
    })
    .await
    .unwrap_or_default();
    let mut groq = Vec::new();
    if groq_measured.is_some() || !headers.is_empty() {
        let quota = lim::quota_tokens_7d(&quotas, "groq")?;
        groq = lim::groq_rows(groq_measured.as_ref(), headers, quota, secs(o));
    }

    // agy: cuota que su barra de estado guarda en `H/agy-quota.json`.
    let agy = blocking({
        let (home, hooks) = (o.home.clone(), o.hooks.clone());
        let zone = zone.clone();
        let now = (o.clock)() as f64 / 1000.0;
        move || {
            super::super::files::DomainDocument::new(&home, &hooks, "agy-quota.json")
                .ok()
                .and_then(|d| d.read_bytes().ok().flatten())
                .map_or_else(Vec::new, |bytes| {
                    lim::read_agy_quota_bytes(&bytes, now, zone.as_ref())
                })
        }
    })
    .await
    .unwrap_or_default();

    // GLM (Z.ai / BigModel): live Coding Plan quota API when authenticated,
    // falling back to local `H/glm-quota.json` or `provider-quotas.json`.
    let mut glm = Vec::new();
    let glm_auth = blocking({
        let home = home.clone();
        move || lim::read_glm_auth(&home)
    })
    .await
    .flatten();
    if let Some((token, is_cn)) = glm_auth {
        let url = if is_cn {
            lim::BIGMODEL_QUOTA_URL
        } else {
            lim::ZAI_QUOTA_URL
        };
        let mut h = Map::new();
        h.insert("checked_at".into(), secs(o).into());
        *networked = true;
        match o.oauth.get_json(url, token, OAUTH_TIMEOUT).await {
            Ok(payload) => {
                glm = lim::glm_api_rows(&payload, secs(o));
                h.insert("status".into(), "ok".into());
                h.insert("rows".into(), glm.len().into());
            }
            Err(err) => {
                h.insert("status".into(), "error".into());
                h.insert("error".into(), err.into());
            }
        }
        health.insert("glm_quota".into(), Value::Object(h));
    }
    if glm.is_empty() {
        glm = blocking({
            let (home, hooks) = (o.home.clone(), o.hooks.clone());
            let now = secs(o);
            move || {
                super::super::files::DomainDocument::new(&home, &hooks, "glm-quota.json")
                    .ok()
                    .and_then(|d| d.read_bytes().ok().flatten())
                    .map_or_else(Vec::new, |bytes| {
                        lim::read_simple_quota_bytes("glm", &bytes, now)
                    })
            }
        })
        .await
        .unwrap_or_default();
    }
    if glm.is_empty() {
        let glm_measured = measured(deps, "glm").await;
        if let Ok(quota) = lim::quota_tokens_7d(&quotas, "glm") {
            glm = lim::measured_quota_rows("glm", glm_measured.as_ref(), quota, secs(o));
        }
    }

    // Muse Code: local `H/muse-quota.json` snapshot or `provider-quotas.json` + measured tokens.
    let mut muse = blocking({
        let (home, hooks) = (o.home.clone(), o.hooks.clone());
        let now = secs(o);
        move || {
            super::super::files::DomainDocument::new(&home, &hooks, "muse-quota.json")
                .ok()
                .and_then(|d| d.read_bytes().ok().flatten())
                .map_or_else(Vec::new, |bytes| {
                    lim::read_simple_quota_bytes("muse", &bytes, now)
                })
        }
    })
    .await
    .unwrap_or_default();
    if muse.is_empty() {
        let muse_measured = measured(deps, "muse").await;
        if let Ok(quota) = lim::quota_tokens_7d(&quotas, "muse") {
            muse = lim::measured_quota_rows("muse", muse_measured.as_ref(), quota, secs(o));
        }
    }

    let snapshot: Vec<Value> = claude
        .into_iter()
        .chain(codex)
        .chain(grok)
        .chain(agy)
        .chain(glm)
        .chain(muse)
        .collect();
    let rows = snapshot
        .iter()
        .chain(&groq)
        .filter_map(|v| v.as_object().cloned())
        .collect();
    Ok(Collected {
        rows,
        snapshot,
        health,
    })
}

// ---------------------------------------------------------------- red real

/// Tope del cuerpo de la respuesta OAuth (1 MiB). Pasarlo es un error propio
/// del frente (D4: diagnóstico, diferencia aceptada).
const OAUTH_BODY_CAP: usize = 1 << 20;
const OAUTH_BODY_TOO_LARGE: &str = "respuesta OAuth de más de 1 MiB";

/// El cliente de producción: `reqwest` con HTTP/1.1 y plazos de 8 s. Un solo
/// cliente para todas las cuentas y vueltas (I2 de la revisión final): construir
/// uno por llamada cargaba rustls y las raíces del sistema cada 60 s por cuenta.
/// Sin conexiones ociosas en el pool: cada petición abre la suya, como el
/// `urllib` del Python, y entre vueltas no queda ningún socket ni estado TLS.
#[derive(Default)]
pub struct ReqwestOauth {
    client: OnceLock<(Duration, reqwest::Client)>,
}

impl ReqwestOauth {
    /// El cliente compartido para `timeout` (en producción siempre
    /// `OAUTH_TIMEOUT`). Un plazo distinto del guardado da un cliente propio.
    fn client(&self, timeout: Duration) -> Result<Cow<'_, reqwest::Client>, String> {
        if let Some((saved, client)) = self.client.get() {
            return Ok(if *saved == timeout {
                Cow::Borrowed(client)
            } else {
                Cow::Owned(build_client(timeout)?)
            });
        }
        let built = build_client(timeout)?;
        let (saved, client) = self.client.get_or_init(|| (timeout, built));
        Ok(if *saved == timeout {
            Cow::Borrowed(client)
        } else {
            Cow::Owned(build_client(timeout)?)
        })
    }
}

fn build_client(timeout: Duration) -> Result<reqwest::Client, String> {
    reqwest::Client::builder()
        .http1_only()
        .no_proxy()
        .connect_timeout(timeout)
        .read_timeout(timeout)
        .pool_max_idle_per_host(0)
        // La misma petición que veía el servidor con el Python.
        .user_agent("Python-urllib/3.10")
        .build()
        .map_err(|e| e.to_string())
}

impl OauthHttp for ReqwestOauth {
    fn get_json(&self, url: &'static str, token: String, timeout: Duration) -> HttpFuture {
        // `reqwest::Client` es un `Arc`: el clon es barato y comparte el pool.
        let client = self.client(timeout).map(Cow::into_owned);
        Box::pin(async move { fetch_json(client?, url, token).await })
    }
}

async fn fetch_json(
    client: reqwest::Client,
    url: &'static str,
    token: String,
) -> Result<Value, String> {
    if url == CLAUDE_MESSAGES_PROBE_URL {
        return probe_claude_unified_ratelimits(&client, &token).await;
    }
    use reqwest::header::{AUTHORIZATION, CONTENT_TYPE, HeaderValue};
    let parsed = reqwest::Url::parse(url).map_err(|e| e.to_string())?;
    let host = parsed.host_str().unwrap_or_default().to_owned();
    let port = parsed.port_or_known_default().unwrap_or(443);
    // Resolución previa solo para el texto del error de DNS del `urllib`; la
    // conexión la resuelve el cliente compartido.
    let _resolved = tokio::net::lookup_host((host.as_str(), port))
        .await
        .map_err(|e| dns_error(&e))?;
    // Un token con caracteres que no caben en una cabecera: el Python incluiría el
    // token en el texto del error; aquí nunca.
    let mut auth = HeaderValue::from_str(&format!("Bearer {token}"))
        .map_err(|_| "Invalid header value for Authorization".to_owned())?;
    auth.set_sensitive(true);
    let mut req = client
        .get(url)
        .header(AUTHORIZATION, auth)
        .header(CONTENT_TYPE, "application/json");
    if host.ends_with("anthropic.com") {
        req = req.header("anthropic-beta", "oauth-2025-04-20");
    }
    let response = req
        .send()
        .await
        .map_err(|e| python_error(&e))?;
    let status = response.status();
    if !status.is_success() {
        // `HTTPError`: la frase del servidor (latin-1) o la canónica.
        let reason = response
            .extensions()
            .get::<hyper::ext::ReasonPhrase>()
            .map(|r| r.as_bytes().iter().map(|&b| char::from(b)).collect())
            .or_else(|| status.canonical_reason().map(str::to_owned))
            .unwrap_or_default();
        if status == reqwest::StatusCode::FORBIDDEN && url == lim::CLAUDE_OAUTH_USAGE_URL {
            let err_body = read_capped_body(response).await.unwrap_or_default();
            let err_text = String::from_utf8_lossy(&err_body);
            if err_text.contains("oauth_scope_insufficient") || err_text.contains("user:profile") {
                if let Ok(payload) = probe_claude_unified_ratelimits(&client, &token).await {
                    return Ok(payload);
                }
            }
        }
        return Err(format!("HTTP Error {}: {reason}", status.as_u16()));
    }
    let body = read_capped_body(response).await?;
    // Un cuerpo que no es UTF-8 o JSON da un texto propio (D4, diferencia aceptada).
    let text = std::str::from_utf8(&body).map_err(|_| "respuesta no UTF-8".to_owned())?;
    workspace_loads(text).map_err(|e| format!("respuesta no JSON: {e}"))
}

async fn read_capped_body(mut response: reqwest::Response) -> Result<Vec<u8>, String> {
    if response
        .content_length()
        .is_some_and(|n| n > OAUTH_BODY_CAP as u64)
    {
        return Err(OAUTH_BODY_TOO_LARGE.to_owned());
    }
    let mut body = Vec::new();
    while let Some(chunk) = response.chunk().await.map_err(|e| python_error(&e))? {
        if body.len() + chunk.len() > OAUTH_BODY_CAP {
            return Err(OAUTH_BODY_TOO_LARGE.to_owned());
        }
        body.extend_from_slice(&chunk);
    }
    Ok(body)
}

/// Long-lived `claude setup-token` credentials only carry the `user:inference`
/// scope, so `GET /api/oauth/usage` returns HTTP 403 `oauth_scope_insufficient`.
/// A 1-token Haiku probe to `POST /v1/messages` works with `user:inference` and
/// returns the exact `anthropic-ratelimit-unified-{5h,7d}-{utilization,reset}`
/// response headers (both on HTTP 200 and HTTP 429).
async fn probe_claude_unified_ratelimits(
    client: &reqwest::Client,
    token: &str,
) -> Result<Value, String> {
    use reqwest::header::{AUTHORIZATION, CONTENT_TYPE, HeaderValue, USER_AGENT};
    const MESSAGES_URL: &str = "https://api.anthropic.com/v1/messages";
    const PROBE_BODY: &str =
        r#"{"model":"claude-haiku-4-5-20251001","max_tokens":1,"messages":[{"role":"user","content":"."}]}"#;
    let mut auth = HeaderValue::from_str(&format!("Bearer {token}"))
        .map_err(|_| "Invalid header value for Authorization".to_owned())?;
    auth.set_sensitive(true);
    let response = client
        .post(MESSAGES_URL)
        .header(AUTHORIZATION, auth)
        .header("anthropic-version", "2023-06-01")
        .header("anthropic-beta", "oauth-2025-04-20")
        .header(CONTENT_TYPE, "application/json")
        .header(USER_AGENT, "claude-cli/2.1.76 (external, cli)")
        .body(PROBE_BODY)
        .send()
        .await
        .map_err(|e| python_error(&e))?;
    let status = response.status();
    if !status.is_success() && status != reqwest::StatusCode::TOO_MANY_REQUESTS {
        return Err(format!("HTTP Error {}", status.as_u16()));
    }
    unified_ratelimit_payload_from_headers(response.headers())
        .ok_or_else(|| "sin cabeceras anthropic-ratelimit-unified".to_owned())
}

fn unified_ratelimit_payload_from_headers(headers: &reqwest::header::HeaderMap) -> Option<Value> {
    let parse_window = |util_key: &str, reset_key: &str| -> Option<Value> {
        let raw_util = headers.get(util_key)?.to_str().ok()?.trim();
        let ratio = raw_util.parse::<f64>().ok()?;
        if !ratio.is_finite() {
            return None;
        }
        let pct = (ratio * 100.0).clamp(0.0, 100.0);
        let resets_at = headers
            .get(reset_key)
            .and_then(|v| v.to_str().ok())
            .and_then(|s| s.trim().parse::<i64>().ok())
            .and_then(|sec| chrono::DateTime::from_timestamp(sec, 0))
            .map(|dt| Value::String(dt.to_rfc3339()))
            .unwrap_or(Value::Null);
        let mut block = Map::new();
        block.insert(
            "utilization".into(),
            serde_json::Number::from_f64(pct)
                .map(Value::Number)
                .unwrap_or_else(|| Value::from(0.0)),
        );
        block.insert("resets_at".into(), resets_at);
        Some(Value::Object(block))
    };
    let five = parse_window(
        "anthropic-ratelimit-unified-5h-utilization",
        "anthropic-ratelimit-unified-5h-reset",
    );
    let seven = parse_window(
        "anthropic-ratelimit-unified-7d-utilization",
        "anthropic-ratelimit-unified-7d-reset",
    );
    if five.is_none() && seven.is_none() {
        return None;
    }
    let mut out = Map::new();
    if let Some(v) = five {
        out.insert("five_hour".into(), v);
    }
    if let Some(v) = seven {
        out.insert("seven_day".into(), v);
    }
    Some(Value::Object(out))
}

/// `strerror(code)` sin el sufijo ` (os error N)` de Rust.
fn strerror(code: i32) -> String {
    let text = std::io::Error::from_raw_os_error(code).to_string();
    let suffix = format!(" (os error {code})");
    text.strip_suffix(&suffix).unwrap_or(&text).to_owned()
}

/// `socket.gaierror` dentro de `URLError`: `<urlopen error [Errno -3] …>`.
fn dns_error(e: &std::io::Error) -> String {
    if let Some(code) = e.raw_os_error() {
        return format!("<urlopen error [Errno {code}] {}>", strerror(code));
    }
    let text = e.to_string();
    let detail = text
        .strip_prefix("failed to lookup address information: ")
        .unwrap_or(&text);
    let code = match detail {
        "Name or service not known" => Some(-2),
        "Temporary failure in name resolution" => Some(-3),
        "Non-recoverable failure in name resolution" => Some(-4),
        "No address associated with hostname" => Some(-5),
        "ai_family not supported" => Some(-6),
        "Servname not supported for ai_socktype" => Some(-8),
        "Address family for hostname not supported" => Some(-9),
        "Memory allocation failure" => Some(-10),
        _ => None,
    };
    match code {
        Some(code) => format!("<urlopen error [Errno {code}] {detail}>"),
        None => format!("<urlopen error {detail}>"),
    }
}

/// El primer `io::Error` con código del sistema en la cadena de causas.
fn os_error(e: &(dyn std::error::Error + 'static)) -> Option<i32> {
    let mut current = Some(e);
    while let Some(err) = current {
        if let Some(code) = err
            .downcast_ref::<std::io::Error>()
            .and_then(std::io::Error::raw_os_error)
        {
            return Some(code);
        }
        current = err.source();
    }
    None
}

/// `str(e)` del `urllib` para los casos comunes (D4); lo demás, el texto de
/// `reqwest` (solo lleva la URL, nunca cabeceras).
fn python_error(e: &reqwest::Error) -> String {
    if e.is_connect() {
        if e.is_timeout() {
            return "<urlopen error timed out>".into();
        }
        if let Some(code) = os_error(e) {
            return format!("<urlopen error [Errno {code}] {}>", strerror(code));
        }
    }
    if e.is_timeout() {
        return "The read operation timed out".into();
    }
    e.to_string()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn unified_ratelimit_headers_produce_5h_and_7d_oauth_rows() {
        use reqwest::header::{HeaderMap, HeaderValue};
        let mut h = HeaderMap::new();
        h.insert(
            "anthropic-ratelimit-unified-5h-utilization",
            HeaderValue::from_static("0.245"),
        );
        h.insert(
            "anthropic-ratelimit-unified-5h-reset",
            HeaderValue::from_static("1798711800"),
        );
        h.insert(
            "anthropic-ratelimit-unified-7d-utilization",
            HeaderValue::from_static("0.08"),
        );
        h.insert(
            "anthropic-ratelimit-unified-7d-reset",
            HeaderValue::from_static("1799053200"),
        );
        let payload = unified_ratelimit_payload_from_headers(&h).expect("payload");
        let rows = lim::parse_claude_oauth_limits(&payload, 1_798_700_000, &chrono_tz::UTC)
            .expect("rows");
        assert_eq!(rows.len(), 2);
        assert_eq!(rows[0]["window"], "5h");
        assert_eq!(rows[0]["percent"], 24.5);
        assert_eq!(rows[0]["resets_at"], 1_798_711_800);
        assert_eq!(rows[1]["window"], "7d");
        assert_eq!(rows[1]["percent"], 8.0);
        assert_eq!(rows[1]["resets_at"], 1_799_053_200);
    }

    #[test]
    fn main_logged_into_a_named_account_is_that_account() {
        let e = |a: &str, m: &str| (a.to_owned(), m.to_owned());
        let twins = claude_twins(&[e("main", "ana@work.test"), e("work", "ana@work.test"), e("home", "ana@home.test")]);
        assert_eq!(twins.get("claude:main").map(String::as_str), Some("work"));
        assert_eq!(twins.len(), 1);
        // Otro correo en main: dos cuentas de verdad.
        assert!(claude_twins(&[e("main", "a@x.io"), e("work", "b@x.io")]).is_empty());
    }

    #[test]
    fn dns_errors_read_like_urllib() {
        let e = std::io::Error::other(
            "failed to lookup address information: Temporary failure in name resolution",
        );
        assert_eq!(
            dns_error(&e),
            "<urlopen error [Errno -3] Temporary failure in name resolution>"
        );
        let e = std::io::Error::other(
            "failed to lookup address information: Name or service not known",
        );
        assert_eq!(
            dns_error(&e),
            "<urlopen error [Errno -2] Name or service not known>"
        );
        assert_eq!(
            dns_error(&std::io::Error::from_raw_os_error(111)),
            "<urlopen error [Errno 111] Connection refused>"
        );
        assert_eq!(strerror(101), "Network is unreachable");
    }

    /// I2 de la revisión final: un solo cliente `reqwest` (rustls y raíces del
    /// sistema cargadas una vez) para todas las cuentas y todas las vueltas.
    #[test]
    fn oauth_client_is_built_once() {
        let oauth = ReqwestOauth::default();
        let shared = |oauth: &ReqwestOauth| match oauth.client(OAUTH_TIMEOUT) {
            Ok(Cow::Borrowed(client)) => Some(client as *const reqwest::Client),
            _ => None,
        };
        let first = shared(&oauth);
        assert!(first.is_some(), "el cliente compartido");
        assert_eq!(first, shared(&oauth), "el mismo cliente en cada llamada");
        // Un plazo distinto (solo en pruebas) no pisa el compartido.
        assert!(matches!(
            oauth.client(Duration::from_secs(1)),
            Ok(Cow::Owned(_))
        ));
        assert_eq!(first, shared(&oauth));
    }

    #[test]
    fn home_is_two_levels_above_hooks() {
        assert_eq!(
            home_of(Path::new("/h/u/.claude/hooks")),
            PathBuf::from("/h/u")
        );
    }

    /// Conexión rechazada de verdad (puerto local sin nadie escuchando, sin DNS
    /// externo): el texto del `urllib`. Nunca toca `api.anthropic.com`.
    #[tokio::test]
    async fn refused_connection_reads_like_urllib() {
        let port = std::net::TcpListener::bind("127.0.0.1:0")
            .and_then(|l| l.local_addr())
            .map(|a| a.port())
            .unwrap_or(9);
        let client = reqwest::Client::builder()
            .http1_only()
            .no_proxy()
            .connect_timeout(Duration::from_secs(2))
            .build();
        let Ok(client) = client else {
            return;
        };
        let result = client.get(format!("http://127.0.0.1:{port}/")).send().await;
        match result {
            Err(e) => assert_eq!(
                python_error(&e),
                "<urlopen error [Errno 111] Connection refused>"
            ),
            Ok(_) => panic!("nadie escucha en ese puerto"),
        }
    }
}
