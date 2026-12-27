//! Notification SQLite state; callers supply their isolated or application connection.
use crate::{Error, Result, claim_delivery, get_event, latest_sequence, list_events};
use comandos_core::notifications::{self as policy, LiveCheck};
use rusqlite::{Connection, OptionalExtension, Transaction, TransactionBehavior, params};
use serde_json::{Value, json};
use std::collections::BTreeSet;

// The Python notification adapter always begins its own immediate transaction.
// A nested call fails before it can commit or roll back the caller's transaction.
fn transaction<T>(conn: &Connection, run: impl FnOnce() -> Result<T>) -> Result<T> {
    let tx = Transaction::new_unchecked(conn, TransactionBehavior::Immediate)?;
    crate::migrate::move_db::admit_write(conn)?;
    let result = run()?;
    tx.commit()?;
    Ok(result)
}

/// Upsert a heartbeat; interaction timestamps change only on explicit interaction.
pub fn record_presence(
    conn: &Connection,
    device_id: &str,
    visible: bool,
    can_play_audio: bool,
    interaction: bool,
    now_ms: i64,
    kind: &Value,
) -> Result<()> {
    if device_id.is_empty() || device_id.chars().count() > 200 {
        return Err(Error::Validation("deviceId inválido".into()));
    }
    let kind = if !comandos_core::legacy_truthy(kind) {
        "web".into()
    } else {
        match kind {
            Value::String(s) => s.clone(),
            Value::Bool(true) => "True".into(),
            other => other.to_string(),
        }
    };
    let kind: String = kind.chars().take(16).collect();
    transaction(conn, || {
        let row: Option<(bool, Option<i64>)> = conn
            .query_row(
                "SELECT visible,hidden_since_ms FROM client_presence WHERE device_id=?",
                [device_id],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .optional()?;
        let hidden = if visible {
            None
        } else {
            Some(
                row.filter(|(visible, _)| !*visible)
                    .and_then(|(_, hidden)| hidden)
                    .filter(|t| *t != 0)
                    .unwrap_or(now_ms),
            )
        };
        conn.execute("INSERT INTO client_presence(device_id,kind,visible,can_play_audio,last_seen_at_ms,last_interaction_at_ms,hidden_since_ms) VALUES(?,?,?,?,?,?,?) ON CONFLICT(device_id) DO UPDATE SET kind=excluded.kind,visible=excluded.visible,can_play_audio=excluded.can_play_audio,last_seen_at_ms=excluded.last_seen_at_ms,last_interaction_at_ms=COALESCE(excluded.last_interaction_at_ms,last_interaction_at_ms),hidden_since_ms=excluded.hidden_since_ms",params![device_id,kind,visible,can_play_audio,now_ms,interaction.then_some(now_ms),hidden])?;
        Ok(())
    })
}

pub fn clients(conn: &Connection, _now_ms: i64) -> Result<Vec<Value>> {
    let mut stmt = conn.prepare("SELECT device_id,kind,visible,can_play_audio,last_seen_at_ms,last_interaction_at_ms,hidden_since_ms FROM client_presence")?;
    Ok(stmt.query_map([], |r|Ok(json!({"deviceId":r.get::<_,String>(0)?,"kind":r.get::<_,String>(1)?,"visible":r.get::<_,bool>(2)?,"canPlayAudio":r.get::<_,bool>(3)?,"lastSeenAt":r.get::<_,i64>(4)?,"lastInteractionAt":r.get::<_,Option<i64>>(5)?,"hiddenSince":r.get::<_,Option<i64>>(6)?,"connected":true})))?.collect::<rusqlite::Result<Vec<_>>>()?)
}

pub fn mark_read(conn: &Connection, event_ids: &[Value], now_ms: i64) -> Result<Vec<String>> {
    let ids: Vec<_> = event_ids
        .iter()
        .filter_map(Value::as_str)
        .filter(|id| !id.is_empty())
        .take(1000)
        .map(str::to_string)
        .collect();
    transaction(conn, || {
        let mut stmt =
            conn.prepare("INSERT OR IGNORE INTO notice_reads(event_id,read_at_ms) VALUES(?,?)")?;
        for id in &ids {
            stmt.execute(params![id, now_ms])?;
        }
        Ok(())
    })?;
    Ok(ids)
}

pub fn load_prefs(conn: &Connection) -> Result<Value> {
    let row: Option<String> = conn
        .query_row("SELECT value FROM notice_prefs WHERE id=1", [], |r| {
            r.get(0)
        })
        .optional()?;
    let default = policy::default_prefs();
    Ok(row
        .and_then(|text| comandos_core::json::parse_value(&text).ok())
        .and_then(|update| policy::merge_prefs(&default, &update).ok())
        .unwrap_or(default))
}

pub fn save_prefs(conn: &Connection, update: &Value) -> Result<Value> {
    let prefs = policy::merge_prefs(&load_prefs(conn)?, update).map_err(Error::Validation)?;
    transaction(conn, || {
        conn.execute(
            "INSERT OR REPLACE INTO notice_prefs(id,value) VALUES(1,?)",
            [prefs.to_string()],
        )?;
        Ok(())
    })?;
    Ok(prefs)
}

pub fn recent(conn: &Connection) -> Result<Vec<Value>> {
    list_events(
        conn,
        (latest_sequence(conn)? - policy::HISTORY_WINDOW).max(0),
        policy::HISTORY_WINDOW,
    )
}
fn read_ids(conn: &Connection) -> Result<BTreeSet<String>> {
    let mut stmt = conn.prepare("SELECT event_id FROM notice_reads")?;
    Ok(stmt
        .query_map([], |r| r.get(0))?
        .collect::<rusqlite::Result<_>>()?)
}

/// A stored row without its integer `sequence` or string `eventId`: the
/// column contract is broken, reported like any other SQLite read failure.
fn broken_row(column: &str) -> Error {
    Error::Sql(rusqlite::Error::InvalidColumnType(
        0,
        column.into(),
        rusqlite::types::Type::Null,
    ))
}

fn event_id(event: &Value) -> Result<&str> {
    event["eventId"]
        .as_str()
        .ok_or_else(|| broken_row("event_id"))
}

/// Incremental cache of unread notice IDs for a single `StateBackend` connection.
/// Keyed by `(latest_sequence, notice_reads COUNT, notice_reads MAX(read_at_ms))`.
/// Because `events` is append-only in normal operation, new events only query
/// `WHERE sequence > last_seq`; any mark-read or rewind triggers a fast SQL rebuild.
#[derive(Default)]
pub struct NoticeUnreadCache {
    populated: bool,
    last_seq: i64,
    reads_count: i64,
    reads_max_ms: i64,
    unread_ids: Vec<String>,
}

/// Snapshot returned by `/notices/watch` in a single incremental pass.
pub struct WatchSnapshot {
    pub badge: i64,
    pub unread_tail: Vec<String>,
    pub pending: Vec<String>,
    pub latest: i64,
}

fn revision_parts(conn: &Connection) -> Result<(i64, i64, i64)> {
    let sequence = latest_sequence(conn)?;
    let (reads, last): (i64, i64) = conn.query_row(
        "SELECT COUNT(*),COALESCE(MAX(read_at_ms),0) FROM notice_reads",
        [],
        |r| Ok((r.get(0)?, r.get(1)?)),
    )?;
    Ok((sequence, reads, last))
}

fn read_pending_count(conn: &Connection, pending: &[String]) -> Result<i64> {
    if pending.is_empty() {
        return Ok(0);
    }
    let unique: BTreeSet<&str> = pending.iter().map(String::as_str).collect();
    let mut stmt = conn.prepare("SELECT 1 FROM notice_reads WHERE event_id = ?1 LIMIT 1")?;
    let mut extra = 0i64;
    for id in unique {
        if stmt.query_row([id], |_| Ok(())).optional()?.is_some() {
            extra += 1;
        }
    }
    Ok(extra)
}

fn sync_unread_cache(conn: &Connection, cache: &mut NoticeUnreadCache) -> Result<()> {
    let (seq, reads, last) = revision_parts(conn)?;
    if cache.populated
        && cache.last_seq == seq
        && cache.reads_count == reads
        && cache.reads_max_ms == last
    {
        return Ok(());
    }
    if cache.populated
        && seq > cache.last_seq
        && cache.reads_count == reads
        && cache.reads_max_ms == last
    {
        let mut stmt = conn.prepare(
            "SELECT e.event_id FROM events e \
             WHERE e.sequence > ?1 \
               AND COALESCE(e.kind, '') NOT IN ('prompt_accepted', 'turn_started') \
               AND NOT EXISTS (SELECT 1 FROM notice_reads r WHERE r.event_id = e.event_id) \
             ORDER BY e.sequence ASC",
        )?;
        let appended = stmt
            .query_map([cache.last_seq], |r| r.get::<_, String>(0))?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        cache.unread_ids.extend(appended);
        cache.last_seq = seq;
        return Ok(());
    }
    cache.unread_ids = unread_notice_ids(conn, None)?;
    cache.last_seq = seq;
    cache.reads_count = reads;
    cache.reads_max_ms = last;
    cache.populated = true;
    Ok(())
}

pub fn revision(conn: &Connection) -> Result<String> {
    let (sequence, reads, last) = revision_parts(conn)?;
    Ok(format!("{sequence}.{reads}.{last}"))
}

/// All-history unread count; pending requests use the same 500-event window as Python.
pub fn badge_count(conn: &Connection, is_live: LiveCheck<'_>) -> Result<i64> {
    let unread: i64 = conn.query_row(
        "SELECT COUNT(*) FROM events e \
         WHERE COALESCE(e.kind, '') NOT IN ('prompt_accepted', 'turn_started') \
           AND NOT EXISTS (SELECT 1 FROM notice_reads r WHERE r.event_id = e.event_id)",
        [],
        |r| r.get(0),
    )?;
    let pending = policy::live_pending(&recent(conn)?, is_live);
    Ok(unread + read_pending_count(conn, &pending)?)
}

/// Incremental cached variant of [`badge_count`] for long-lived `StateBackend` workers.
pub fn badge_count_cached(
    conn: &Connection,
    cache: &mut NoticeUnreadCache,
    is_live: LiveCheck<'_>,
) -> Result<i64> {
    sync_unread_cache(conn, cache)?;
    let pending = policy::live_pending(&recent(conn)?, is_live);
    Ok(cache.unread_ids.len() as i64 + read_pending_count(conn, &pending)?)
}

/// Single-pass cached snapshot for `/notices/watch` (avoids scanning `events` twice).
pub fn watch_snapshot_cached(
    conn: &Connection,
    cache: &mut NoticeUnreadCache,
    is_live: LiveCheck<'_>,
    tail_limit: usize,
) -> Result<WatchSnapshot> {
    sync_unread_cache(conn, cache)?;
    let history = recent(conn)?;
    let pending = policy::live_pending(&history, is_live);
    let badge = cache.unread_ids.len() as i64 + read_pending_count(conn, &pending)?;
    let start = cache.unread_ids.len().saturating_sub(tail_limit);
    let unread_tail = cache.unread_ids[start..].to_vec();
    let latest = cache.last_seq;
    Ok(WatchSnapshot {
        badge,
        unread_tail,
        pending,
        latest,
    })
}

pub fn unread_notice_ids(conn: &Connection, project: Option<&str>) -> Result<Vec<String>> {
    let project = project.filter(|s| !s.is_empty());
    match project {
        None => {
            let mut stmt = conn.prepare(
                "SELECT e.event_id FROM events e \
                 WHERE COALESCE(e.kind, '') NOT IN ('prompt_accepted', 'turn_started') \
                   AND NOT EXISTS (SELECT 1 FROM notice_reads r WHERE r.event_id = e.event_id) \
                 ORDER BY e.sequence ASC",
            )?;
            Ok(stmt
                .query_map([], |r| r.get::<_, String>(0))?
                .collect::<rusqlite::Result<Vec<_>>>()?)
        }
        Some(project) => {
            let mut stmt = conn.prepare(
                "SELECT e.event_id FROM events e \
                 WHERE COALESCE(e.kind, '') NOT IN ('prompt_accepted', 'turn_started', 'news_edition', 'announcement') \
                   AND e.project_key = ?1 \
                   AND NOT EXISTS (SELECT 1 FROM notice_reads r WHERE r.event_id = e.event_id) \
                 ORDER BY e.sequence ASC",
            )?;
            Ok(stmt
                .query_map([project], |r| r.get::<_, String>(0))?
                .collect::<rusqlite::Result<Vec<_>>>()?)
        }
    }
}

pub fn list_notices(
    conn: &Connection,
    after: i64,
    limit: i64,
    now_ms: i64,
    _device_id: Option<&str>,
    focus_active: bool,
    is_live: LiveCheck<'_>,
) -> Result<Value> {
    let prefs = load_prefs(conn)?;
    let present = clients(conn, now_ms)?;
    let history = recent(conn)?;
    let groups = policy::group_keys(&history, &prefs);
    let page = list_events(conn, after, limit)?;
    let read = read_ids(conn)?;
    let notices: Vec<_> = page
        .iter()
        .filter(|e| policy::classify(e)["notice"] == true)
        .map(|e| {
            let id = event_id(e)?;
            Ok(policy::notice(
                e,
                &present,
                &prefs,
                now_ms,
                &read,
                groups.get(id).map(String::as_str).unwrap_or(id),
                focus_active,
            ))
        })
        .collect::<Result<_>>()?;
    Ok(
        json!({"notices":notices,"nextAfter":page.last().map(|e|e["sequence"].clone()).unwrap_or(json!(after)),"pending":policy::live_pending(&history,is_live),"prefs":prefs,"focusActive":focus_active}),
    )
}

pub fn focus_block_active(conn: &Connection) -> bool {
    conn.query_row("SELECT b.mode,b.status FROM pomodoro_state s JOIN pomodoro_blocks b ON b.block_id=s.block_id WHERE s.id=1",[],|r|Ok((r.get::<_,String>(0)?,r.get::<_,String>(1)?))).is_ok_and(|(mode,status)|mode=="focus"&&status=="running")
}

fn operational(error: &Error) -> bool {
    // sqlite3.OperationalError includes a failed nested BEGIN and busy/locked DBs.
    matches!(error,Error::Sql(rusqlite::Error::SqliteFailure(e,_)) if matches!(e.extended_code & 0xff, 1|3|4|5|6|8|9|10|13|14|15|16|17))
}

/// Claim on the chosen device, using the shared empty-device delivery key so
/// changing the chosen speaker never permits the same event to sound twice.
pub fn claim_sound(
    conn: &Connection,
    event_id: &str,
    device_id: &str,
    now_ms: i64,
    focus_active: Option<bool>,
) -> Result<Value> {
    let Some(event) = get_event(conn, event_id)? else {
        return Ok(json!({"play":false,"reason":"Evento desconocido"}));
    };
    let focus_active = focus_active.unwrap_or_else(|| focus_block_active(conn));
    let route = policy::route_event(
        &event,
        &clients(conn, now_ms)?,
        &load_prefs(conn)?,
        now_ms,
        focus_active,
    );
    if route["sound"] != true {
        return Ok(json!({"play":false,"reason":"Solo visual"}));
    }
    if route["soundDevice"] != device_id {
        return Ok(json!({"play":false,"reason":"Suena en otro dispositivo"}));
    }
    match transaction(conn, || claim_delivery(conn, event_id, "sound", "", now_ms)) {
        Err(error) if operational(&error) => Ok(json!({"play":false,"reason":"Ocupado"})),
        Err(error) => Err(error),
        Ok(false) => Ok(json!({"play":false,"reason":"Ya sonó"})),
        Ok(true) => Ok(json!({"play":true,"cue":route["cue"]})),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn sqlite_error_classes_match_cpython_operational_error_mapping() {
        // Mapping in CPython 3.11 Modules/_sqlite/util.c, get_exception_class.
        let operational_codes = [1, 3, 4, 5, 6, 8, 9, 10, 13, 14, 15, 16, 17];
        for code in 1..=28 {
            let error = Error::Sql(rusqlite::Error::SqliteFailure(
                rusqlite::ffi::Error::new(code),
                None,
            ));
            assert_eq!(
                operational(&error),
                operational_codes.contains(&code),
                "SQLite primary code {code}"
            );
        }
        let extended_busy = Error::Sql(rusqlite::Error::SqliteFailure(
            rusqlite::ffi::Error::new(5 | (2 << 8)),
            None,
        ));
        assert!(operational(&extended_busy));
    }

    #[test]
    fn cached_notice_snapshot_matches_direct_queries_across_appends_and_reads() {
        let conn = Connection::open_in_memory().unwrap();
        conn.execute_batch(include_str!("../tests/fixtures/events.sql"))
            .unwrap();
        conn.execute_batch(include_str!("../tests/notification_schema.sql"))
            .unwrap();
        let insert = |id: &str, kind: &str, proj: &str, pane: &str, seq_ms: i64| {
            conn.execute(
                "INSERT INTO events(event_id,source,project_key,session_key,pane_id,kind,evidence,correlation,occurred_at_ms,received_at_ms) \
                 VALUES(?1,'hook',?2,'s',?3,?4,'{}','{}',?5,?5)",
                params![id, proj, pane, kind, seq_ms],
            )
            .unwrap();
        };
        insert("e1", "prompt_accepted", "p1", "%1", 10);
        insert("e2", "turn_completed", "p1", "%1", 20);
        insert("e3", "permission_requested", "p1", "%1", 30);

        let mut cache = NoticeUnreadCache::default();
        let snap1 = watch_snapshot_cached(&conn, &mut cache, None, 2000).unwrap();
        assert_eq!(snap1.badge, badge_count(&conn, None).unwrap());
        assert_eq!(snap1.badge, 2);
        assert_eq!(snap1.unread_tail, vec!["e2", "e3"]);
        assert_eq!(snap1.pending, vec!["e3"]);

        // Append a non-notice and a notice on another pane (incremental path: WHERE sequence > last_seq).
        insert("e4", "turn_started", "p1", "%2", 40);
        insert("e5", "announcement", "p1", "%2", 50);
        let snap2 = watch_snapshot_cached(&conn, &mut cache, None, 2000).unwrap();
        assert_eq!(snap2.badge, badge_count(&conn, None).unwrap());
        assert_eq!(snap2.badge, 3);
        assert_eq!(snap2.unread_tail, vec!["e2", "e3", "e5"]);
        assert_eq!(
            unread_notice_ids(&conn, Some("p1")).unwrap(),
            vec!["e2", "e3"]
        );

        // Mark e3 read: still pending when live, not counted when dead.
        mark_read(&conn, &[json!("e3")], 100).unwrap();
        assert_eq!(badge_count_cached(&conn, &mut cache, None).unwrap(), 3);
        assert_eq!(
            badge_count_cached(&conn, &mut cache, Some(&|_, _| false)).unwrap(),
            2
        );
        let snap3 = watch_snapshot_cached(&conn, &mut cache, None, 1).unwrap();
        assert_eq!(snap3.unread_tail, vec!["e5"]);
        assert_eq!(snap3.badge, 3);
    }
}
