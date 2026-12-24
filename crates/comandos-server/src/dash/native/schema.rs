//! `GET /api/schema`: canonical ComandOS action schema (pure, DB-free).
use super::{Entry, Key, NativeRoute, Verb, query::Query};
use crate::{Reply, Request};
use http::StatusCode;
use serde_json::json;

pub const ROUTES: &[Entry] = &[Entry {
    verb: Verb::Get,
    key: Key::ExactOrQuery("/api/schema"),
    route: NativeRoute::Schema,
}];

pub fn answer(request: &Request) -> Reply {
    let query = Query::parse(&request.target).ok();
    if let Some(action_name) = query.as_ref().and_then(|q| q.first("action")) {
        return match comandos_core::schema::find_action(action_name) {
            Some(spec) => {
                let body = comandos_core::schema::action_json(spec);
                Reply::json(StatusCode::OK, &body).unwrap_or_else(|_| {
                    Reply::bytes(StatusCode::INTERNAL_SERVER_ERROR, "application/json", r#"{"error":"serialization failed"}"#)
                })
            }
            None => {
                let available: Vec<&str> = comandos_core::schema::actions()
                    .iter()
                    .map(|a| a.name)
                    .collect();
                let err = json!({
                    "error": format!("Unknown action: {action_name}"),
                    "available": available,
                });
                Reply::json(StatusCode::NOT_FOUND, &err).unwrap_or_else(|_| {
                    Reply::bytes(StatusCode::NOT_FOUND, "application/json", r#"{"error":"Unknown action"}"#)
                })
            }
        };
    }
    if matches!(
        query.as_ref().and_then(|q| q.first("compact")),
        Some("1" | "true" | "yes")
    ) {
        return Reply::bytes(
            StatusCode::OK,
            "text/plain; charset=utf-8",
            comandos_core::schema::compact_text(),
        );
    }
    let body = comandos_core::schema::index_json();
    Reply::json(StatusCode::OK, &body).unwrap_or_else(|_| {
        Reply::bytes(
            StatusCode::INTERNAL_SERVER_ERROR,
            "application/json",
            r#"{"error":"serialization failed"}"#,
        )
    })
}
