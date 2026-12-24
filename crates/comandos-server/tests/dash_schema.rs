use bytes::Bytes;
use comandos_server::{
    ReplyBody, Request,
    dash::{
        native::{self, NativeRoute},
        router::{self, RouteClass},
    },
};
use http::{Method, StatusCode};
use serde_json::Value;
use std::net::{Ipv4Addr, SocketAddr};

fn fake_get(target: &str) -> Request {
    Request {
        method: Method::GET,
        target: target.to_owned(),
        peer: SocketAddr::from((Ipv4Addr::LOCALHOST, 40000)),
        headers: Vec::new(),
        data: None,
        body: Bytes::new(),
        internal_producer: false,
    }
}

fn reply_bytes(reply: comandos_server::Reply) -> (StatusCode, Vec<u8>) {
    let bytes = match reply.body {
        ReplyBody::Bytes(b) => b.to_vec(),
        _ => panic!("expected static bytes reply"),
    };
    (reply.status, bytes)
}

#[test]
fn schema_http_routes_exist_in_native_router() {
    for action in comandos_core::schema::actions() {
        for r in action.http_routes {
            let method = Method::from_bytes(r.method.as_bytes()).expect("valid HTTP method");
            assert!(
                native::route(&method, r.path).is_some(),
                "schema action '{}' declares {} {}, which is not registered in comandos-server native router",
                action.name,
                r.method,
                r.path
            );
        }
    }
}

#[test]
fn api_schema_route_is_native_and_auth_protected() {
    assert_eq!(native::route(&Method::GET, "/api/schema"), Some(NativeRoute::Schema));
    assert_eq!(
        native::route(&Method::GET, "/api/schema?action=open_session"),
        Some(NativeRoute::Schema)
    );
    assert_eq!(
        native::route(&Method::GET, "/api/schema?compact=1"),
        Some(NativeRoute::Schema)
    );
    assert_ne!(native::route(&Method::POST, "/api/schema"), Some(NativeRoute::Schema));
    assert!(matches!(
        router::classify_with(&Method::GET, "/api/schema", &|_| true, true),
        RouteClass::Native(NativeRoute::Schema)
    ));

    use comandos_core::dashboard_access::{Method as GateMethod, Request as GateReq, request_admission};
    let headers = [("Host", "localhost:4777")];
    let remote_no_token = GateReq {
        method: GateMethod::Get,
        path: "/api/schema",
        peer_ip: Some("192.0.2.10"),
        headers: &headers,
    };
    assert_eq!(
        request_admission(&remote_no_token, b"fixture-token", true)
            .unwrap_err()
            .status,
        401
    );
    let local_req = GateReq {
        peer_ip: Some("127.0.0.1"),
        ..remote_no_token
    };
    assert!(request_admission(&local_req, b"fixture-token", true).is_ok());
}

#[test]
fn api_schema_handler_serves_index_action_compact_and_404() {
    let (status, bytes) = reply_bytes(native::schema::answer(&fake_get("/api/schema")));
    assert_eq!(status, StatusCode::OK);
    let doc: Value = serde_json::from_slice(&bytes).unwrap();
    assert_eq!(doc["server"], "comandos");
    assert_eq!(doc["total"], comandos_core::schema::actions().len());

    let (status, bytes) =
        reply_bytes(native::schema::answer(&fake_get("/api/schema?action=abrir_sesion")));
    assert_eq!(status, StatusCode::OK);
    let action: Value = serde_json::from_slice(&bytes).unwrap();
    assert_eq!(action["name"], "open_session");
    assert_eq!(action["inputSchema"]["required"][0], "cwd");

    let (status, bytes) =
        reply_bytes(native::schema::answer(&fake_get("/api/schema?compact=1")));
    assert_eq!(status, StatusCode::OK);
    let text = String::from_utf8(bytes).unwrap();
    assert!(text.contains("open_session("));

    let (status, bytes) =
        reply_bytes(native::schema::answer(&fake_get("/api/schema?action=no_existe")));
    assert_eq!(status, StatusCode::NOT_FOUND);
    let err: Value = serde_json::from_slice(&bytes).unwrap();
    assert!(err["error"].as_str().unwrap().contains("Unknown action"));
}
