//! GET /analytics/week (8326, `analytics_week_query` 6616 → `analytics_week_payload`
//! 6589): la semana de Analytics por cuenta con los turnos, tramos y fotos de cuota
//! de la base de uso, los registros de Pomodoro de app-state y la caché de límites
//! del frente; con `sidebar=1`, solo `{"accounts": [...]}`: las cuotas y el
//! consumo medido de la columna (`analytics_week.sidebar_week`, lo mismo que
//! `sidebar_accounts` deja en `accounts`) sin calcular la semana entera. `demo=<nombre>` sirve los datos de ejemplo
//! del mockup (`tests/fixtures/analytics`).
//!
//! Orden de efectos: las dos lecturas (carril de uso y app-state) van primero y
//! son el punto de declinar; la política de Pomodoro es idempotente (como en
//! `/pomodoro`); el refresco de límites se lanza solo cuando ya no se declina.
use super::super::{
    Answer, Fault, Native,
    files::{self, Strict},
    light::{error, read_reply},
    py::{self, NumError},
    query::Query,
};
use crate::{HandlerError, Reply, Request};
use comandos_core::{
    analytics_week::{self, WeekInput, WeekRows},
    focus::policy_v1,
};
use comandos_store::{
    focus, pomodoro,
    usage_read::{self, ReadError, WeekRow},
};
use http::StatusCode;
use serde_json::Value;
use std::{
    path::PathBuf,
    sync::{LazyLock, Mutex},
};

const BOARD_CACHE_TTL_MS: i64 = 25_000;
const SIDEBAR_CACHE_TTL_MS: i64 = 15_000;

type BoardCacheKey = (PathBuf, usize, i64, i64, i64);
static BOARD_CACHE: LazyLock<Mutex<Option<(BoardCacheKey, bytes::Bytes)>>> =
    LazyLock::new(|| Mutex::new(None));

type SidebarCacheKey = (PathBuf, i64, bool, i64, i64, i64, u64);
static SIDEBAR_CACHE: LazyLock<Mutex<Option<(SidebarCacheKey, bytes::Bytes)>>> =
    LazyLock::new(|| Mutex::new(None));

/// Reads fresh local `agy-quota.json` (<0.5 ms, zero network) so Antigravity
/// quotas update immediately instead of waiting on Claude's 180 s OAuth TTL.
fn read_fresh_local_agy(native: &Native, now: f64) -> (Vec<Value>, i64) {
    let opts = native.options();
    let bytes = files::DomainDocument::new(&opts.home, &opts.hooks, "agy-quota.json")
        .ok()
        .and_then(|d| d.read_bytes().ok().flatten());
    let Some(bytes) = bytes else {
        return (Vec::new(), 0);
    };
    let rows = comandos_runtime::limits::read_agy_quota_bytes(&bytes, now, opts.zone.as_ref());
    let cap = rows
        .first()
        .and_then(|r| r.get("captured_at"))
        .and_then(Value::as_i64)
        .unwrap_or(0);
    (rows, cap)
}

fn overlay_agy_limits(limits: &mut Vec<Value>, fresh_agy: Vec<Value>) {
    if fresh_agy.is_empty() {
        return;
    }
    limits.retain(|r| r.get("provider").and_then(Value::as_str) != Some("agy"));
    limits.extend(fresh_agy);
}

fn file_mtime_token(path: &std::path::Path) -> u64 {
    let mut h = 0u64;
    for candidate in [path.to_path_buf(), path.with_extension("sqlite-wal")] {
        if let Ok(m) = std::fs::metadata(&candidate) {
            let len = m.len();
            let secs = m
                .modified()
                .ok()
                .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
                .map(|d| d.as_secs())
                .unwrap_or(0);
            h = h.wrapping_mul(131).wrapping_add(secs).wrapping_mul(31).wrapping_add(len);
        }
    }
    h
}

/// `ANALYTICS_LOOKBACK_S`: 8 días de la semana anterior + 8 de esta + margen.
const LOOKBACK_S: f64 = 17.0 * 86400.0;

/// `quota_snapshots(USAGE_DB, since=now - 40 * 86400)`.
const SNAPSHOT_LOOKBACK_S: f64 = 40.0 * 86400.0;

/// `ANALYTICS_DEMO_DIR`, relativo al checkout del heredado.
const DEMO_DIR: &str = "tests/fixtures/analytics";

fn failure() -> Fault {
    Fault::Error(HandlerError::Failure)
}

/// How long a live Consumos view waits for the quota read it just started: a
/// usual read takes about a second; past this it answers with what there is and
/// says `refreshing`, and the view asks again shortly.
const LIVE_WAIT: std::time::Duration = std::time::Duration::from_millis(2500);
/// The same when the person pressed ↻: they are waiting for exactly this read.
const LIVE_FRESH_WAIT: std::time::Duration = std::time::Duration::from_secs(10);

pub async fn answer(native: &Native, request: &Request) -> Answer {
    // D10: con el carril de uso apagado el Python es dueño del dominio entero.
    if !native.usage.enabled() {
        return Err(Fault::Decline);
    }
    let query = Query::parse(&request.target)?;
    // `int((query.get("offset") or ["0"])[0])`; lo que el port no reproduce
    // (no ASCII, fuera de `i64`) declina.
    let offset = match py::int(query.first("offset").unwrap_or("0")) {
        Ok(n) => n,
        Err(NumError::Invalid) => return error(StatusCode::BAD_REQUEST, "offset inválido"),
        Err(_) => return Err(Fault::Decline),
    };
    if offset != 0 && offset != -1 {
        return error(
            StatusCode::BAD_REQUEST,
            "solo esta semana (0) o la anterior (-1)",
        );
    }
    // `re.sub(r"[^a-z]", "", …)`: solo quedan las minúsculas ASCII.
    let demo: String = query
        .first("demo")
        .unwrap_or("")
        .chars()
        .filter(char::is_ascii_lowercase)
        .collect();
    if !demo.is_empty() {
        return demo_answer(native, &demo, offset).await;
    }
    if query.first("sidebar") == Some("1") {
        // `live=1` (Consumos on screen): answer with the quotas of right now.
        // `fresh=1` (its ↻): read them again even if the last read is recent.
        let live = query.first("live") == Some("1");
        let fresh = query.first("fresh") == Some("1");
        return sidebar_payload(native, offset, live.then_some(fresh)).await;
    }
    payload(native, offset).await
}

/// `open(ANALYTICS_DEMO_DIR/week-<demo>[-prev].json)` + `json.load`: no existe
/// → 404; JSON roto → la excepción sin capturar (500); otro `OSError` o una
/// lectura incierta → se declina.
async fn demo_answer(native: &Native, demo: &str, offset: i64) -> Answer {
    let Some(root) = native.options().repo_root.clone() else {
        return Err(Fault::Decline);
    };
    let suffix = if offset != 0 { "-prev" } else { "" };
    let path = root
        .join(DEMO_DIR)
        .join(format!("week-{demo}{suffix}.json"));
    let read = tokio::task::spawn_blocking(move || files::read_json_strict(&path))
        .await
        .map_err(|_| Fault::Decline)?;
    match read {
        Strict::Value(value) => read_reply(&value),
        Strict::Missing => error(
            StatusCode::NOT_FOUND,
            "no hay datos de ejemplo con ese nombre",
        ),
        Strict::Unreadable => Err(failure()),
        Strict::Unsure => Err(Fault::Decline),
    }
}

/// Una excepción que el Python no captura (500); lo demás (SQL, BLOB, texto no
/// UTF-8, incierto) se declina: las lecturas no tienen efectos.
fn read_fault(error: ReadError) -> Fault {
    match error {
        ReadError::Raises => failure(),
        ReadError::Sql(_) | ReadError::Undecodable | ReadError::Unsure => Fault::Decline,
    }
}

/// Lo que sale de la base de uso en un trabajo: turnos y tramos ya reducidos
/// (`WeekRows`) y las fotos de cuota.
type UsageRows = (WeekRows, Vec<Value>);

async fn payload(native: &Native, offset: i64) -> Answer {
    let now = (native.options().clock)() as f64 / 1000.0;
    let since = now - LOOKBACK_S;
    // `int(since)` de `quota_snapshots`: trunca hacia cero.
    let snapshots_since = (now - SNAPSHOT_LOOKBACK_S) as i64;
    // El Python vivo lee siempre las columnas anchas (`cost_usd, model,
    // tmux_session, agent`), con o sin `sidebar`: mismo texto SQL. Las filas se
    // reducen al leerlas (no se guardan: la base real tiene decenas de miles de
    // turnos en la ventana); un error del cálculo queda guardado para `build`,
    // tras las lecturas, como en el Python.
    let rows = native
        .usage
        .with(move |u| -> Result<UsageRows, ReadError> {
            let mut rows = WeekRows::new(now);
            usage_read::each_week_row(&u.conn, since, true, |kind, row| match kind {
                WeekRow::Turn => rows.push_turn(row),
                WeekRow::Span => rows.push_span(row),
            })?;
            let snapshots = usage_read::quota_snapshots(&u.conn, snapshots_since)?;
            Ok((rows, snapshots))
        })
        .await?;
    let (rows, snapshots) = rows.map_err(read_fault)?;
    // `pomodoro.records(pomodoro_store().conn, int(since * 1000), None)`.
    let from_ms = (since * 1000.0) as i64;
    let clock = native.options().clock.clone();
    let records = native
        .with_state(move |b| -> Result<Vec<Value>, Fault> {
            // `pomodoro_store()`: la política se activa una vez (idempotente).
            if !b.pomodoro_policy {
                focus::ensure_policy(&b.conn, &policy_v1(), clock()).map_err(|_| Fault::Decline)?;
                b.pomodoro_policy = true;
            }
            pomodoro::records(&b.conn, Some(from_ms), None, None).map_err(|_| Fault::Decline)
        })
        .await??;
    // Las filas de `usage_provider_limits()`; su refresco se lanza abajo.
    let limits: Vec<Value> = native
        .limits
        .current()
        .rows
        .into_iter()
        .map(Value::Object)
        .collect();
    // Cálculo y serialización fuera del hilo del runtime (semanas de turnos).
    let built = tokio::task::spawn_blocking(move || {
        build(&WeekInput {
            now,
            offset,
            limits: &limits,
            rows: &rows,
            snapshots: &snapshots,
            records: &records,
            tz_name: analytics_week::TZ,
        })
    })
    .await
    // Un pánico del hilo de cálculo: todavía no hubo efectos (ni el refresco
    // de límites), así que se declina en vez de responder 500.
    .map_err(|_| Fault::Decline)?;
    if let Err(Fault::Decline) = built {
        return Err(Fault::Decline);
    }
    // Ya no se declina: `usage_provider_limits()` lanza el refresco si venció
    // (también cuando `build_week` lanza, como en el Python, que lo llama antes).
    let _ = native.limits.get(&native.refresh_deps());
    built
}

/// `sidebar=1`: la columna de Consumos lee solo `accounts` (cada 60 s mientras
/// está a la vista), así que se responde `{"accounts": [...]}` con lo mismo que
/// `build_week` + `sidebar_accounts` dejan ahí, sin calcular la semana entera:
/// los turnos desde `sidebar_since` (no los 17 días), sin Pomodoro ni sesiones
/// a la vista, y las fotos de cuota solo para una semana pasada (`weekUsed`).
///
/// `live`: the view asks for the quotas of now (`Some(true)` = its ↻ was
/// pressed). The refresh starts before answering and is waited for a moment, so
/// the answer carries this read and not the one before (the plain route answers
/// with what it has and refreshes afterwards: each poll showed the previous
/// minute). The body then also says when Claude's quotas were last really read
/// (`limitsAt`, `limitsAge`), why the last read failed if it did (`limitsError`),
/// whether a read is still in flight (`refreshing`) and in how many seconds the
/// next one is due (`limitsNext`).
async fn sidebar_payload(native: &Native, offset: i64, live: Option<bool>) -> Answer {
    // Keep local consumption imports (OpenCode, Muse, GLM, OMP, Claude, Codex,
    // AGY) up to date when the Consumos sidebar is actively polling — not only
    // when `/usage/state` is called.
    if live.is_some() {
        native
            .import
            .maybe_start(native.import_deps(), native.usage.enabled(), None);
    }
    if let Some(fresh) = live {
        let wait = if fresh { LIVE_FRESH_WAIT } else { LIVE_WAIT };
        if native.limits.kick(&native.refresh_deps(), fresh) {
            native.limits.settle(wait).await;
        }
    }
    let clock_ms = (native.options().clock)();
    let now = clock_ms as f64 / 1000.0;
    let (fresh_agy, agy_cap) = read_fresh_local_agy(native, now);
    let cache_dir = native.options().hooks.clone();
    let limits_at = native.limits.claude_read().0;
    let db_stamp = file_mtime_token(&native.options().usage_db);
    let is_fresh_req = live == Some(true);
    let sidebar_key: SidebarCacheKey = (
        cache_dir.clone(),
        offset,
        live.is_some(),
        clock_ms.div_euclid(SIDEBAR_CACHE_TTL_MS),
        limits_at,
        agy_cap,
        db_stamp,
    );
    if !is_fresh_req
        && !native.limits.refreshing()
        && let Ok(guard) = SIDEBAR_CACHE.lock()
        && let Some((k, body)) = guard.as_ref()
        && *k == sidebar_key
    {
        return Ok(Reply::bytes(StatusCode::OK, "application/json", body.clone()));
    }
    let since = match analytics_week::sidebar_since(now, offset, analytics_week::TZ) {
        // Nunca antes que la ventana de la semana entera: mismas filas o menos.
        Ok(at) => at.max(now - LOOKBACK_S),
        Err(_) => return Err(failure()),
    };
    let snapshots_since = (now - SNAPSHOT_LOOKBACK_S) as i64;
    let past = offset < 0;
    let current = native.limits.current();
    let read = live.map(|_| {
        (
            native.limits.claude_read(),
            native.limits.refreshing(),
            native.limits.due_in(&native.refresh_deps()),
        )
    });
    let rows = native
        .usage
        .with(move |u| -> Result<(WeekRows, Vec<Value>, Vec<Value>), ReadError> {
            let mut rows = WeekRows::new(now);
            usage_read::each_week_row(&u.conn, since, true, |kind, row| match kind {
                WeekRow::Turn => rows.push_turn(row),
                WeekRow::Span => rows.push_span(row),
            })?;
            let snapshots = if past {
                usage_read::quota_snapshots(&u.conn, snapshots_since)?
            } else {
                Vec::new()
            };
            // Una cuenta que no contestó (429 tras un reinicio) toma su última
            // lectura guardada, como el tablero; con lectura en vivo no se usa.
            let stored = usage_read::current_quota_snapshots(&u.conn, now as i64)?;
            Ok((rows, snapshots, stored))
        })
        .await?;
    let (rows, snapshots, stored) = rows.map_err(read_fault)?;
    let mut limits: Vec<Value> = current.rows.into_iter().map(Value::Object).collect();
    overlay_agy_limits(&mut limits, fresh_agy);
    add_stored(&mut limits, stored);
    let built = tokio::task::spawn_blocking(move || {
        // Live view: every per-model weekly limit and the monthly one, beside the
        // Python-shaped rows (which keep only the tightest model).
        let extras = if read.is_some() { analytics_week::limit_extras(&limits, now, analytics_week::TZ).ok() } else { None };
        let mut accounts = analytics_week::sidebar_week(&WeekInput {
            now,
            offset,
            limits: &limits,
            rows: &rows,
            snapshots: &snapshots,
            records: &[],
            tz_name: analytics_week::TZ,
        })
        .map_err(|_| failure())?;
        if let Some(extras) = extras {
            for a in &mut accounts {
                let id = a["id"].as_str().unwrap_or_default().to_owned();
                if let (Some(map), Some(x)) = (a.as_object_mut(), extras.get(&id)) {
                    map.insert("models".into(), x["models"].clone());
                    map.insert("month".into(), x["month"].clone());
                }
            }
        }
        let mut body = serde_json::Map::new();
        body.insert("accounts".into(), Value::Array(accounts));
        if let Some(((at, failed), refreshing, next)) = read {
            // When the next read by itself is due: the view comes back then.
            body.insert("limitsNext".into(), next.into());
            body.insert("limitsAt".into(), at.into());
            // Why the last read failed (Claude refuses with 429 when asked too
            // often): the rows are then the last good ones.
            if let Some(why) = failed {
                body.insert("limitsError".into(), why.into());
            }
            // Seconds since that read (-1 = never), by this machine's clock: the
            // view shows «hace N s» right even when its own clock is off.
            let age = if at > 0 { (now as i64 - at).max(0) } else { -1 };
            body.insert("limitsAge".into(), age.into());
            body.insert("refreshing".into(), refreshing.into());
        }
        Reply::json(StatusCode::OK, &Value::Object(body)).map_err(|_| Fault::Decline)
    })
    .await
    .map_err(|_| Fault::Decline)?;
    if let Err(Fault::Decline) = built {
        return Err(Fault::Decline);
    }
    if let Ok(ref rep) = built
        && let crate::ReplyBody::Bytes(ref b) = rep.body
        && !native.limits.refreshing()
        && let Ok(mut guard) = SIDEBAR_CACHE.lock()
    {
        *guard = Some((sidebar_key, b.clone()));
    }
    let _ = native.limits.get(&native.refresh_deps());
    built
}

/// `analytics_week.build_week(...)`. Una excepción del port es la del Python
/// (500); lo que el codificador portado no puede escribir se declina (no hubo
/// efectos todavía).
fn build(input: &WeekInput<'_>) -> Answer {
    let result = analytics_week::build_week(input).map_err(|_| failure())?;
    Reply::json(StatusCode::OK, &result).map_err(|_| Fault::Decline)
}

/// Si el proveedor no contesta (p. ej. 429 tras un reinicio), la cuenta
/// conserva su última lectura guardada en vez de quedarse sin cupo. La clave usa
/// la cuenta ya resuelta (`account_id`), así que una gemela con lectura en vivo
/// no se pisa con la foto vieja de su otro nombre.
fn add_stored(limits: &mut Vec<Value>, stored: Vec<Value>) {
    let key = |row: &Value| {
        let get = |k: &str| row.get(k).and_then(Value::as_str).unwrap_or_default().to_owned();
        let account = analytics_week::account_id(&get("provider"), row.get("account").unwrap_or(&Value::Null))
            .unwrap_or_else(|_| format!("{}:main", get("provider")));
        (account, get("window"), get("scope"))
    };
    let mut live: std::collections::HashSet<_> = limits.iter().map(key).collect();
    // `current_quota_snapshots` viene por captura ascendente: la más reciente
    // primero, para que un ciclo viejo (otro login con ese nombre) no la tape.
    for mut row in stored.into_iter().rev() {
        if live.insert(key(&row))
            && let Some(map) = row.as_object_mut()
        {
            map.insert("stale".into(), Value::Bool(true));
            limits.push(row);
        }
    }
}

/// GET `/usage/board`: el tablero de Ajustes › Consumos (proyectos → sesiones
/// y la semana/mes de cada cuenta). Acepta `?days=7|14|30` (por omisión 14).
pub async fn board(native: &Native, request: &Request) -> Answer {
    use comandos_core::usage_board::{self, BoardInput, DAYS};
    if !native.usage.enabled() {
        return error(StatusCode::SERVICE_UNAVAILABLE, "Consumos no disponible");
    }
    // Kick off throttled (60s) local consumption import when opening Settings › Consumos.
    native
        .import
        .maybe_start(native.import_deps(), native.usage.enabled(), None);
    let query = Query::parse(&request.target).ok();
    let days: usize = query
        .as_ref()
        .and_then(|q| q.first("days"))
        .and_then(|v| v.parse::<usize>().ok())
        .map(|d| d.clamp(1, 30))
        .unwrap_or(DAYS);
    let clock_ms = (native.options().clock)();
    let now = clock_ms as f64 / 1000.0;
    let (fresh_agy, agy_cap) = read_fresh_local_agy(native, now);
    let cache_dir = native.options().hooks.clone();
    let limits_at = native.limits.claude_read().0;
    let bucket = clock_ms.div_euclid(BOARD_CACHE_TTL_MS);
    let key: BoardCacheKey = (cache_dir, days, bucket, limits_at, agy_cap);
    if let Ok(guard) = BOARD_CACHE.lock()
        && let Some((cached_key, body)) = guard.as_ref()
        && *cached_key == key
    {
        return Ok(Reply::bytes(StatusCode::OK, "application/json", body.clone()));
    }
    let since = now - (days as f64 + 1.0) * 86400.0;
    let sidebar_since = match analytics_week::sidebar_since(now, 0, analytics_week::TZ) {
        Ok(at) => at.max(now - LOOKBACK_S),
        Err(_) => return Err(failure()),
    };
    let read = native
        .usage
        .with(move |u| {
            let mut rows = WeekRows::new(now);
            usage_read::each_week_row(&u.conn, sidebar_since, true, |kind, row| match kind {
                WeekRow::Turn => rows.push_turn(row),
                WeekRow::Span => rows.push_span(row),
            })?;
            let (turns, spans) = usage_read::board_rows(&u.conn, since)?;
            // Ventanas que aún no reinician: su última lectura guardada.
            let stored = usage_read::current_quota_snapshots(&u.conn, now as i64)?;
            Ok::<_, ReadError>((rows, turns, spans, stored))
        })
        .await?;
    let (rows, turns, spans, stored) = read.map_err(read_fault)?;
    let _ = native.limits.get(&native.refresh_deps());
    let mut limits: Vec<Value> = native
        .limits
        .current()
        .rows
        .into_iter()
        .map(Value::Object)
        .collect();
    overlay_agy_limits(&mut limits, fresh_agy);
    // Si el proveedor no contesta (p. ej. 429 tras un reinicio), la cuenta
    // conserva su última lectura en vez de desaparecer del tablero.
    add_stored(&mut limits, stored);
    let reply = tokio::task::spawn_blocking(move || {
        let accounts = analytics_week::sidebar_week(&WeekInput {
            now,
            offset: 0,
            limits: &limits,
            rows: &rows,
            snapshots: &[],
            records: &[],
            tz_name: analytics_week::TZ,
        })
        .map_err(|_| failure())?;
        let board = usage_board::build_for_days(
            &BoardInput {
                now,
                limits: &limits,
                accounts: &accounts,
                turns: &turns,
                spans: &spans,
            },
            days,
        );
        read_reply(&board)
    })
    .await
    .map_err(|_| failure())??;
    if let crate::ReplyBody::Bytes(ref b) = reply.body
        && let Ok(mut guard) = BOARD_CACHE.lock()
    {
        *guard = Some((key, b.clone()));
    }
    Ok(reply)
}
