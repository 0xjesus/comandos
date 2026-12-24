//! `comandos-extensions hub` contra un catálogo falso con dos servidores stdio (un script
//! Python mínimo), uno roto y uno desactivado. HOME, catálogo y socket del broker son
//! temporales: nada toca la instalación real.
use serde_json::{Value, json};
use std::{
    io::{BufRead, BufReader, Write},
    path::PathBuf,
    process::{Child, ChildStdin, Command, Stdio},
    sync::{
        atomic::{AtomicUsize, Ordering},
        mpsc,
    },
    time::Duration,
};

static NEXT: AtomicUsize = AtomicUsize::new(0);

const FAKE: &str = r#"
import json, os, sys
name, log = sys.argv[1], sys.argv[2]
with open(log, 'a') as f:
    f.write(f'{name} {os.getpid()}\n')
tools = {
    'alpha': [
        {'name': 'send_message', 'description': 'Send a WhatsApp message to a chat',
         'inputSchema': {'type': 'object', 'properties': {'chat': {'type': 'string'}, 'text': {'type': 'string'}}, 'required': ['chat', 'text']}},
        {'name': 'list_chats', 'description': 'List recent chats', 'inputSchema': {'type': 'object'}},
    ],
    'beta': [
        {'name': 'create_task', 'description': 'Crear una tarea en ClickUp ' + 'x' * 400,
         'inputSchema': {'type': 'object', 'properties': {'title': {'type': 'string'}}}},
        {'name': 'explode', 'description': 'Always fails', 'inputSchema': {'type': 'object'}},
        {'name': 'soft_fail', 'description': 'Returns a tool error', 'inputSchema': {'type': 'object'}},
    ],
    'whatsapp': [
        {'name': 'list_chats', 'description': 'List WhatsApp chats', 'inputSchema': {'type': 'object'}},
        {'name': 'send_message', 'description': 'Send a WhatsApp message', 'inputSchema': {'type': 'object'}},
    ],
}[name]
for line in sys.stdin:
    m = json.loads(line)
    if 'id' not in m:
        continue
    method, p = m.get('method'), m.get('params') or {}
    out = {'jsonrpc': '2.0', 'id': m['id']}
    if method == 'initialize':
        out['result'] = {'protocolVersion': p.get('protocolVersion', '2025-03-26'), 'capabilities': {'tools': {}},
                         'serverInfo': {'name': name, 'version': '1'}, 'instructions': f'Servidor {name} de prueba. Más texto.'}
    elif method == 'tools/list':
        page = int(p.get('cursor') or 0)
        out['result'] = {'tools': tools[page:page + 1]}
        if page + 1 < len(tools):
            out['result']['nextCursor'] = str(page + 1)
    elif method == 'tools/call' and p['name'] == 'explode':
        out['error'] = {'code': -32000, 'message': 'kaboom'}
    elif method == 'tools/call' and p['name'] == 'soft_fail':
        out['result'] = {'content': [{'type': 'text', 'text': 'bad input'}], 'isError': True}
    elif method == 'tools/call':
        out['result'] = {'content': [{'type': 'text', 'text': json.dumps({'server': name, 'tool': p['name'], 'args': p.get('arguments')})}],
                         'structuredContent': {'pid': os.getpid()}}
    else:
        out['error'] = {'code': -32601, 'message': 'nope'}
    print(json.dumps(out), flush=True)
"#;

struct Fixture {
    root: PathBuf,
}
impl Fixture {
    fn new() -> Self {
        let root = std::env::temp_dir().join(format!(
            "comandos-hub-{}-{}",
            std::process::id(),
            NEXT.fetch_add(1, Ordering::Relaxed)
        ));
        let _ = std::fs::remove_dir_all(&root);
        std::fs::create_dir_all(root.join("home")).unwrap();
        std::fs::create_dir_all(root.join("run")).unwrap();
        let script = root.join("fake.py");
        std::fs::write(&script, FAKE).unwrap();
        let log = root.join("starts.log");
        let server = |name: &str| json!({"command":"/usr/bin/python3","args":["-I",script,name,log],"shared":false});
        let catalog = json!({"version":1,"servers":{
            "alpha":server("alpha"),
            "beta":server("beta"),
            // Registra su arranque y muere (no tiene herramientas en el script).
            "broken":server("broken"),
            "off":{"command":"/usr/bin/python3","args":["-c","raise SystemExit(9)"],"enabled":false},
        }});
        std::fs::write(root.join("catalog.json"), catalog.to_string()).unwrap();
        Self { root }
    }
    fn home(&self) -> PathBuf {
        self.root.join("home")
    }
    fn starts(&self, name: &str) -> Vec<i32> {
        std::fs::read_to_string(self.root.join("starts.log"))
            .unwrap_or_default()
            .lines()
            .filter_map(|l| l.split_once(' '))
            .filter(|(n, _)| *n == name)
            .map(|(_, pid)| pid.parse().unwrap())
            .collect()
    }
    fn hub(&self) -> Hub {
        self.hub_with_env(&[])
    }
    fn hub_with_env(&self, extra_env: &[(&str, &str)]) -> Hub {
        let mut cmd = Command::new(env!("CARGO_BIN_EXE_comandos-extensions"));
        cmd.arg("--home")
            .arg(self.home())
            .arg("--catalog")
            .arg(self.root.join("catalog.json"))
            .arg("hub")
            .env("HOME", self.home())
            .env("XDG_RUNTIME_DIR", self.root.join("run"))
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null());
        for (k, v) in extra_env {
            cmd.env(k, v);
        }
        let mut child = cmd.spawn().unwrap();
        let stdout = child.stdout.take().unwrap();
        let (tx, rx) = mpsc::channel();
        std::thread::spawn(move || {
            for line in BufReader::new(stdout).lines() {
                let Ok(line) = line else { break };
                if tx.send(line).is_err() {
                    break;
                }
            }
        });
        Hub {
            stdin: Some(child.stdin.take().unwrap()),
            child,
            lines: rx,
            next: 0,
        }
    }
}
impl Drop for Fixture {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.root);
    }
}

struct Hub {
    child: Child,
    stdin: Option<ChildStdin>,
    lines: mpsc::Receiver<String>,
    next: u64,
}
impl Hub {
    fn send(&mut self, value: &Value) {
        let stdin = self.stdin.as_mut().unwrap();
        writeln!(stdin, "{value}").unwrap();
        stdin.flush().unwrap();
    }
    fn request(&mut self, method: &str, params: Value) -> Value {
        self.next += 1;
        let id = self.next;
        self.send(&json!({"jsonrpc":"2.0","id":id,"method":method,"params":params}));
        loop {
            let line = self
                .lines
                .recv_timeout(Duration::from_secs(60))
                .expect("hub response");
            let value: Value = serde_json::from_str(&line).unwrap();
            if value["id"] == id {
                return value;
            }
        }
    }
    fn call(&mut self, tool: &str, arguments: Value) -> Value {
        let response = self.request("tools/call", json!({"name":tool,"arguments":arguments}));
        assert!(response.get("error").is_none(), "{response}");
        response["result"].clone()
    }
    fn search(&mut self, arguments: Value) -> Value {
        let result = self.call("search_tools", arguments);
        assert!(result.get("isError").is_none(), "{result}");
        serde_json::from_str(result["content"][0]["text"].as_str().unwrap()).unwrap()
    }
    fn initialize(&mut self) -> Value {
        let response = self.request(
            "initialize",
            json!({"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"test","version":"1"}}),
        );
        self.send(&json!({"jsonrpc":"2.0","method":"notifications/initialized"}));
        response["result"].clone()
    }
    fn close(mut self) -> std::process::ExitStatus {
        drop(self.stdin.take());
        for _ in 0..200 {
            if let Some(status) = self.child.try_wait().unwrap() {
                return status;
            }
            std::thread::sleep(Duration::from_millis(25));
        }
        let _ = self.child.kill();
        panic!("hub did not exit after stdin closed");
    }
}

fn gone(pid: i32) -> bool {
    for _ in 0..200 {
        match nix::sys::signal::kill(nix::unistd::Pid::from_raw(pid), None) {
            Err(nix::errno::Errno::ESRCH) => return true,
            _ => std::thread::sleep(Duration::from_millis(25)),
        }
    }
    false
}

fn names(result: &Value) -> Vec<String> {
    result["tools"]
        .as_array()
        .unwrap()
        .iter()
        .map(|t| {
            format!(
                "{}/{}",
                t["server"].as_str().unwrap(),
                t["tool"].as_str().unwrap()
            )
        })
        .collect()
}

#[test]
fn initialize_and_tools_list_expose_exactly_two_tools() {
    let fixture = Fixture::new();
    let mut hub = fixture.hub();
    let init = hub.initialize();
    assert_eq!(init["protocolVersion"], "2025-06-18");
    assert_eq!(init["serverInfo"]["name"], "comandos");
    assert!(init["capabilities"]["tools"].is_object());
    let instructions = init["instructions"].as_str().unwrap();
    assert!(instructions.len() < 2048, "{instructions}");
    for name in ["alpha", "beta", "broken"] {
        assert!(
            instructions.contains(&format!("- {name}")),
            "{instructions}"
        );
    }
    assert!(
        !instructions.contains("- off"),
        "disabled servers are not offered"
    );
    assert!(instructions.contains("search_tools"));
    let tools = hub.request("tools/list", json!({}))["result"]["tools"].clone();
    let listed: Vec<_> = tools
        .as_array()
        .unwrap()
        .iter()
        .map(|t| t["name"].as_str().unwrap().to_owned())
        .collect();
    assert_eq!(listed, ["search_tools", "call_tool"]);
    for tool in tools.as_array().unwrap() {
        assert_eq!(tool["inputSchema"]["type"], "object");
        assert!(tool["description"].as_str().unwrap().len() > 40);
    }
    assert_eq!(hub.request("ping", json!({}))["result"], json!({}));
    assert_eq!(
        hub.request("unknown/method", json!({}))["error"]["code"],
        -32601
    );
    assert_eq!(
        hub.request("tools/call", json!({"name":"nope","arguments":{}}))["error"]["code"],
        -32602
    );
    // Nada se indexa ni se arranca hasta la primera búsqueda.
    assert!(fixture.starts("alpha").is_empty());
    assert!(hub.close().success());
}

#[test]
fn search_indexes_lazily_ranks_and_reports_unavailable_servers() {
    let fixture = Fixture::new();
    let mut hub = fixture.hub();
    hub.initialize();
    let overview = hub.search(json!({"query":""}));
    let servers: Vec<_> = overview["servers"]
        .as_array()
        .unwrap()
        .iter()
        .map(|s| s["server"].as_str().unwrap())
        .collect();
    assert_eq!(servers, ["alpha", "beta", "broken", "comandos"]);
    assert!(
        fixture.starts("alpha").is_empty(),
        "overview does not index"
    );

    let found = hub.search(json!({"query":"whatsapp message"}));
    assert_eq!(names(&found)[0], "alpha/send_message");
    let first = &found["tools"][0];
    assert_eq!(first["inputSchema"]["required"], json!(["chat", "text"]));
    assert_eq!(first["description"], "Send a WhatsApp message to a chat");
    let unavailable = found["unavailable"].as_array().unwrap();
    assert_eq!(unavailable.len(), 1);
    assert_eq!(unavailable[0]["server"], "broken");
    assert!(
        unavailable[0]["reason"]
            .as_str()
            .unwrap()
            .starts_with("unavailable"),
        "{unavailable:?}"
    );
    // Spanish query without accents; long description is clipped.
    let task = hub.search(json!({"query":"crear tárea","limit":1}));
    assert_eq!(names(&task), ["beta/create_task"]);
    assert!(
        task["tools"][0]["description"]
            .as_str()
            .unwrap()
            .chars()
            .count()
            <= 300
    );
    // Empty query + server: lists its tools (paginated on the server).
    let beta = hub.search(json!({"query":"","server":"beta"}));
    assert_eq!(beta["total"], 3);
    assert_eq!(
        names(&beta),
        ["beta/create_task", "beta/explode", "beta/soft_fail"]
    );
    assert!(beta["tools"][0]["inputSchema"].is_object());
    let compact = hub.search(json!({"query":"","server":"beta","limit":2}));
    assert!(compact["tools"][0].get("inputSchema").is_none());
    assert!(compact["note"].is_string());
    let unknown = hub.call("search_tools", json!({"query":"x","server":"off"}));
    assert_eq!(unknown["isError"], true);
    // Index is built once per server and cached on disk.
    assert_eq!(fixture.starts("alpha").len(), 1);
    assert_eq!(fixture.starts("beta").len(), 1);
    assert_eq!(
        fixture.starts("broken").len(),
        1,
        "a failure is not retried at once"
    );
    let cache = fixture
        .home()
        .join(".local/state/comandos/extensions/hub/alpha.json");
    let cached: Value = serde_json::from_slice(&std::fs::read(&cache).unwrap()).unwrap();
    assert_eq!(cached["tools"].as_array().unwrap().len(), 2);
    assert_eq!(cached["summary"], "Servidor alpha de prueba");
    assert!(hub.close().success());
    for pid in fixture
        .starts("alpha")
        .into_iter()
        .chain(fixture.starts("beta"))
    {
        assert!(
            gone(pid),
            "indexing child {pid} must not outlive its listing"
        );
    }

    // Another hub reuses the on-disk index without restarting servers.
    let mut again = fixture.hub();
    let init = again.initialize();
    assert!(
        init["instructions"]
            .as_str()
            .unwrap()
            .contains("- alpha: Servidor alpha de prueba")
    );
    assert_eq!(
        names(&again.search(json!({"query":"send_message"})))[0],
        "alpha/send_message"
    );
    assert_eq!(fixture.starts("alpha").len(), 1);
    // The failure of `broken` is also cached on disk: not retried each session.
    let failed = again.search(json!({"query":"x","server":"broken"}));
    assert_eq!(failed["unavailable"][0]["server"], "broken");
    assert_eq!(fixture.starts("broken").len(), 1);
    assert!(again.close().success());
}

#[test]
fn call_round_trips_reuses_one_child_and_reports_errors_as_tool_errors() {
    let fixture = Fixture::new();
    let mut hub = fixture.hub();
    hub.initialize();
    let result = hub.call(
        "call_tool",
        json!({"server":"alpha","tool":"send_message","arguments":{"chat":"c1","text":"hola"}}),
    );
    assert!(result.get("isError").is_none(), "{result}");
    let text: Value = serde_json::from_str(result["content"][0]["text"].as_str().unwrap()).unwrap();
    assert_eq!(
        text,
        json!({"server":"alpha","tool":"send_message","args":{"chat":"c1","text":"hola"}})
    );
    let pid = result["structuredContent"]["pid"].as_i64().unwrap();
    // Arguments as JSON string, and omitted.
    let second = hub.call(
        "call_tool",
        json!({"server":"alpha","tool":"list_chats","arguments":"{\"n\":1}"}),
    );
    assert_eq!(second["structuredContent"]["pid"].as_i64().unwrap(), pid);
    let third = hub.call(
        "call_tool",
        json!({"server":"alpha","tool":"list_chats"}),
    );
    assert_eq!(third["structuredContent"]["pid"].as_i64().unwrap(), pid);
    assert_eq!(fixture.starts("alpha").len(), 1, "one persistent child");
    // A subsequent search reuses the live child instead of spawning another.
    hub.search(json!({"query":"chats","server":"alpha"}));
    assert_eq!(fixture.starts("alpha").len(), 1);

    let rpc_error = hub.call(
        "call_tool",
        json!({"server":"beta","tool":"explode","arguments":{}}),
    );
    assert_eq!(rpc_error["isError"], true);
    assert!(
        rpc_error["content"][0]["text"]
            .as_str()
            .unwrap()
            .contains("kaboom")
    );
    let soft = hub.call(
        "call_tool",
        json!({"server":"beta","tool":"soft_fail","arguments":{}}),
    );
    assert_eq!(
        soft,
        json!({"content":[{"type":"text","text":"bad input"}],"isError":true})
    );
    let broken = hub.call(
        "call_tool",
        json!({"server":"broken","tool":"x","arguments":{}}),
    );
    assert_eq!(broken["isError"], true);
    let disabled = hub.call(
        "call_tool",
        json!({"server":"off","tool":"x","arguments":{}}),
    );
    assert_eq!(disabled["isError"], true);
    let invalid = hub.call(
        "call_tool",
        json!({"server":"alpha","tool":"x","arguments":[1]}),
    );
    assert_eq!(invalid["isError"], true);
    // Hub stays alive after errors.
    assert_eq!(
        hub.call(
            "call_tool",
            json!({"server":"alpha","tool":"list_chats"})
        )["structuredContent"]["pid"]
            .as_i64()
            .unwrap(),
        pid
    );
    assert!(hub.close().success());
    for pid in fixture
        .starts("alpha")
        .into_iter()
        .chain(fixture.starts("beta"))
    {
        assert!(gone(pid), "child {pid} must die with the hub");
    }
}

#[test]
fn hub_guard_blocks_unapproved_send_and_allows_read_and_single_use_approval() {
    use std::os::unix::fs::PermissionsExt;
    let fixture = Fixture::new();
    // Add protected `whatsapp` server to this test's catalog.
    let script = fixture.root.join("fake.py");
    let log = fixture.root.join("starts.log");
    let mut catalog: Value =
        serde_json::from_str(&std::fs::read_to_string(fixture.root.join("catalog.json")).unwrap())
            .unwrap();
    catalog["servers"]["whatsapp"] = json!({
        "command": "/usr/bin/python3",
        "args": ["-I", script, "whatsapp", log],
        "shared": false
    });
    std::fs::write(fixture.root.join("catalog.json"), catalog.to_string()).unwrap();

    let mut hub = fixture.hub();
    hub.initialize();

    // 1. Read-only tool passes freely with zero friction.
    let read_res = hub.call(
        "call_tool",
        json!({"server":"whatsapp","tool":"list_chats","arguments":{}}),
    );
    assert!(read_res.get("isError").is_none(), "{read_res}");

    // 2. Protected send tool is blocked without approval and explains how to approve.
    let blocked = hub.call(
        "call_tool",
        json!({"server":"whatsapp","tool":"send_message","arguments":{"chat":"c1","text":"hi"}}),
    );
    assert_eq!(blocked["isError"], true, "{blocked}");
    let blocked_msg = blocked["content"][0]["text"].as_str().unwrap();
    assert!(
        blocked_msg.contains("cc-approve whatsapp 120"),
        "{blocked_msg}"
    );

    // 3. Grant a single-use approval via CLI `approve whatsapp 120 1` and verify 0600 perms.
    let approve_out = Command::new(env!("CARGO_BIN_EXE_comandos-extensions"))
        .arg("--home")
        .arg(fixture.home())
        .arg("approve")
        .arg("whatsapp")
        .arg("120")
        .arg("1")
        .output()
        .unwrap();
    assert!(
        approve_out.status.success(),
        "{}",
        String::from_utf8_lossy(&approve_out.stderr)
    );
    let granted: Value = serde_json::from_slice(&approve_out.stdout).unwrap();
    assert_eq!(granted["server"], "whatsapp");
    assert_eq!(granted["remaining_uses"], 1);
    assert!(granted["expires_at"].as_u64().unwrap() > 0);

    let approvals_file = fixture
        .home()
        .join(".local/state/comandos/extensions/approvals.json");
    assert_eq!(
        std::fs::metadata(&approvals_file)
            .unwrap()
            .permissions()
            .mode()
            & 0o777,
        0o600
    );

    // 4. Protected send tool now succeeds once.
    let allowed = hub.call(
        "call_tool",
        json!({"server":"whatsapp","tool":"send_message","arguments":{"chat":"c1","text":"hi"}}),
    );
    assert!(allowed.get("isError").is_none(), "{allowed}");
    let body: Value =
        serde_json::from_str(allowed["content"][0]["text"].as_str().unwrap()).unwrap();
    assert_eq!(body["server"], "whatsapp");
    assert_eq!(body["tool"], "send_message");

    // 5. Second call is blocked again because single-use approval was atomically consumed.
    let blocked_again = hub.call(
        "call_tool",
        json!({"server":"whatsapp","tool":"send_message","arguments":{"chat":"c1","text":"again"}}),
    );
    assert_eq!(blocked_again["isError"], true, "{blocked_again}");

    assert!(hub.close().success());
    for pid in fixture.starts("whatsapp") {
        assert!(gone(pid), "child {pid} must die with the hub");
    }
}

#[test]
fn send_guard_interactive_1click_approval_executes_or_denies() {
    use std::io::Read as _;
    use std::net::TcpListener;

    let fixture = Fixture::new();
    let script = fixture.root.join("fake.py");
    let log = fixture.root.join("starts.log");
    let cfg_path = fixture.root.join("catalog.json");
    let mut catalog: Value =
        serde_json::from_str(&std::fs::read_to_string(&cfg_path).unwrap()).unwrap();
    catalog["servers"]["whatsapp"] = json!({
        "command": "/usr/bin/python3",
        "args": ["-I", script, "whatsapp", log],
        "shared": false
    });
    std::fs::write(&cfg_path, catalog.to_string()).unwrap();

    // Mock cc-dash that approves first request ("ha-ok") and denies second ("ha-no").
    let listener = TcpListener::bind(("127.0.0.1", 0)).unwrap();
    let port = listener.local_addr().unwrap().port();
    let dash_thread = std::thread::spawn(move || {
        let mut req_num = 0usize;
        for _ in 0..4 {
            let (mut stream, _) = listener.accept().unwrap();
            let mut buf = [0u8; 4096];
            let n = stream.read(&mut buf).unwrap();
            let req = String::from_utf8_lossy(&buf[..n]);
            let first = req.lines().next().unwrap_or("");
            let body = if first.starts_with("POST /api/hub/approval-request ") {
                req_num += 1;
                let id = if req_num == 1 { "ha-ok" } else { "ha-no" };
                format!("{{\"ok\":true,\"id\":\"{id}\",\"status\":\"pending\"}}")
            } else if first.starts_with("GET /api/hub/approval-status?id=ha-ok ") {
                "{\"ok\":true,\"id\":\"ha-ok\",\"status\":\"approved\"}".to_owned()
            } else if first.starts_with("GET /api/hub/approval-status?id=ha-no ") {
                "{\"ok\":true,\"id\":\"ha-no\",\"status\":\"denied\"}".to_owned()
            } else {
                "{\"ok\":false}".to_owned()
            };
            let resp = format!(
                "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nConnection: close\r\nContent-Length: {}\r\n\r\n{body}",
                body.len()
            );
            let _ = stream.write_all(resp.as_bytes());
        }
    });

    let dash_url = format!("http://127.0.0.1:{port}");
    let mut hub = fixture.hub_with_env(&[("COMANDOS_DASH_URL", &dash_url)]);
    hub.initialize();

    // 1. Approved in 1 click -> executes immediately without cc-approve.
    let ok_res = hub.call(
        "call_tool",
        json!({"server":"whatsapp","tool":"send_message","arguments":{"chat":"+15550100123","text":"Mensaje de prueba"}}),
    );
    assert!(ok_res.get("isError").is_none(), "{ok_res}");
    let body: Value =
        serde_json::from_str(ok_res["content"][0]["text"].as_str().unwrap()).unwrap();
    assert_eq!(body["server"], "whatsapp");
    assert_eq!(body["tool"], "send_message");

    // 2. Denied in 1 click -> returns immediate clear rejection.
    let denied_res = hub.call(
        "call_tool",
        json!({"server":"whatsapp","tool":"send_message","arguments":{"chat":"+15550100123","text":"No enviar"}}),
    );
    assert_eq!(denied_res["isError"], true, "{denied_res}");
    let denied_msg = denied_res["content"][0]["text"].as_str().unwrap();
    assert!(
        denied_msg.to_lowercase().contains("denied"),
        "{denied_msg}"
    );

    dash_thread.join().unwrap();
    assert!(hub.close().success());
    for pid in fixture.starts("whatsapp") {
        assert!(gone(pid), "child {pid} must die with the hub");
    }
}

#[test]
fn builtin_comandos_session_tools_are_discoverable_and_call_dash() {
    use std::io::Read as _;
    use std::net::TcpListener;

    let fixture = Fixture::new();
    let listener = TcpListener::bind(("127.0.0.1", 0)).unwrap();
    let port = listener.local_addr().unwrap().port();
    let dash_thread = std::thread::spawn(move || {
        for _ in 0..4 {
            let (mut stream, _) = listener.accept().unwrap();
            let mut buf = [0u8; 4096];
            let n = stream.read(&mut buf).unwrap();
            let req = String::from_utf8_lossy(&buf[..n]);
            let first = req.lines().next().unwrap_or("");
            let body = if first.starts_with("GET /tabs ") {
                r#"[{"session":"local","label":"local"},{"session":"term-r42","label":"Demo"}]"#
                    .to_owned()
            } else if first.starts_with("GET /state ") {
                r#"[{"session":"term-r42","pane":"%9","agent":"agy","status":"idle","cwd":"/tmp/demo"}]"#
                    .to_owned()
            } else if first.starts_with("POST /session-new ") {
                r#"{"ok":true,"session":"term-r99","label":"Demo","cwd":"/tmp/demo","agent":"shell"}"#
                    .to_owned()
            } else if first.starts_with("POST /send ") {
                r#"{"ok":true}"#.to_owned()
            } else {
                r#"{"ok":false}"#.to_owned()
            };
            let resp = format!(
                "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nConnection: close\r\nContent-Length: {}\r\n\r\n{body}",
                body.len()
            );
            let _ = stream.write_all(resp.as_bytes());
        }
    });

    let dash_url = format!("http://127.0.0.1:{port}");
    let mut hub = fixture.hub_with_env(&[("COMANDOS_DASH_URL", &dash_url)]);
    hub.initialize();

    let listed = hub.call("search_tools", json!({"server":"comandos"}));
    assert!(listed.get("isError").is_none(), "{listed}");
    let listed_doc: Value =
        serde_json::from_str(listed["content"][0]["text"].as_str().unwrap()).unwrap();
    let names: Vec<&str> = listed_doc["tools"]
        .as_array()
        .unwrap()
        .iter()
        .filter_map(|h| h["tool"].as_str())
        .collect();
    for expected in [
        "query_previous_session",
        "list_sessions",
        "open_session",
        "send_to_session",
        "read_session",
    ] {
        assert!(names.contains(&expected), "missing {expected} in {names:?}");
    }

    let sessions = hub.call(
        "call_tool",
        json!({"server":"comandos","tool":"list_sessions","arguments":{}}),
    );
    assert!(sessions.get("isError").is_none(), "{sessions}");
    let sessions_doc: Value =
        serde_json::from_str(sessions["content"][0]["text"].as_str().unwrap()).unwrap();
    assert_eq!(sessions_doc["total_tabs"], 2);
    assert_eq!(sessions_doc["total_agents"], 1);

    let opened = hub.call(
        "call_tool",
        json!({"server":"comandos","tool":"open_session","arguments":{"cwd":"/tmp/demo","agent":"shell","label":"Demo"}}),
    );
    assert!(opened.get("isError").is_none(), "{opened}");
    let opened_doc: Value =
        serde_json::from_str(opened["content"][0]["text"].as_str().unwrap()).unwrap();
    assert_eq!(opened_doc["session"], "term-r99");
    assert_eq!(opened_doc["in_tabbar"], true);

    let sent = hub.call(
        "call_tool",
        json!({"server":"comandos","tool":"send_to_session","arguments":{"session":"term-r99","text":"echo ok"}}),
    );
    assert!(sent.get("isError").is_none(), "{sent}");

    dash_thread.join().unwrap();
    assert!(hub.close().success());
}

#[test]
fn legacy_spanish_tool_names_and_params_remain_supported_as_aliases() {
    let fixture = Fixture::new();
    let mut hub = fixture.hub();
    hub.initialize();

    let legacy_search = hub.call(
        "buscar_herramientas",
        json!({"query":"whatsapp","servidor":"alpha","limite":1}),
    );
    assert!(legacy_search.get("isError").is_none(), "{legacy_search}");
    let search_doc: Value =
        serde_json::from_str(legacy_search["content"][0]["text"].as_str().unwrap()).unwrap();
    assert_eq!(names(&search_doc), ["alpha/send_message"]);

    let legacy_call = hub.call(
        "usar_herramienta",
        json!({"servidor":"alpha","herramienta":"list_chats","argumentos":{}}),
    );
    assert!(legacy_call.get("isError").is_none(), "{legacy_call}");
    let call_doc: Value =
        serde_json::from_str(legacy_call["content"][0]["text"].as_str().unwrap()).unwrap();
    assert_eq!(call_doc["server"], "alpha");
    assert_eq!(call_doc["tool"], "list_chats");

    assert!(hub.close().success());
    for pid in fixture.starts("alpha") {
        assert!(gone(pid), "child {pid} must die with the hub");
    }
}

#[test]
fn comandos_schema_is_in_instructions_resources_and_bilingual_search() {
    let fixture = Fixture::new();
    let mut hub = fixture.hub();
    let init = hub.initialize();

    // 1. Layer 0: instructions include compact ComandOS built-ins within 2048-byte budget
    //    and declare resources capability.
    assert!(init["capabilities"]["resources"].is_object());
    let instructions = init["instructions"].as_str().unwrap();
    assert!(instructions.len() < 2048, "{instructions}");
    for expected in [
        "open_session(cwd",
        "list_sessions(",
        "focus_session(",
        "close_tab(",
        "send_key(",
        "comandos://schema",
    ] {
        assert!(
            instructions.contains(expected),
            "missing '{expected}' in instructions:\n{instructions}"
        );
    }

    // 2. Layer 1: MCP resources list, templates, and read (index, action, alias, invalid/traversal).
    let list_res = hub.request("resources/list", json!({}))["result"]["resources"].clone();
    let uris: Vec<&str> = list_res
        .as_array()
        .unwrap()
        .iter()
        .filter_map(|r| r["uri"].as_str())
        .collect();
    assert!(uris.contains(&"comandos://schema"));
    assert!(uris.contains(&"comandos://schema/open_session"));

    let tmpl = hub.request("resources/templates/list", json!({}))["result"]["resourceTemplates"]
        .clone();
    assert_eq!(tmpl[0]["uriTemplate"], "comandos://schema/{action}");

    let idx_read = hub.request("resources/read", json!({"uri": "comandos://schema"}));
    let idx_text = idx_read["result"]["contents"][0]["text"].as_str().unwrap();
    let idx_doc: Value = serde_json::from_str(idx_text).unwrap();
    assert_eq!(idx_doc["server"], "comandos");
    assert_eq!(idx_doc["total"], comandos_core::schema::actions().len());

    let alias_read =
        hub.request("resources/read", json!({"uri": "comandos://schema/abrir_sesion"}));
    let alias_doc: Value = serde_json::from_str(
        alias_read["result"]["contents"][0]["text"]
            .as_str()
            .unwrap(),
    )
    .unwrap();
    assert_eq!(alias_doc["name"], "open_session");

    let bad_uri = hub.request(
        "resources/read",
        json!({"uri": "comandos://schema/../etc/passwd"}),
    );
    assert_eq!(bad_uri["error"]["code"], -32602);

    // 3. Bilingual Spanish search on server="comandos" finds actions immediately
    //    without waking up any external server.
    let spanish_open = hub.call(
        "search_tools",
        json!({"server": "comandos", "query": "lanza una sesión"}),
    );
    assert!(spanish_open.get("isError").is_none(), "{spanish_open}");
    let doc: Value =
        serde_json::from_str(spanish_open["content"][0]["text"].as_str().unwrap()).unwrap();
    assert_eq!(doc["tools"][0]["tool"], "open_session");

    let spanish_close = hub.call(
        "search_tools",
        json!({"server": "comandos", "query": "cerrar pestaña"}),
    );
    let doc: Value =
        serde_json::from_str(spanish_close["content"][0]["text"].as_str().unwrap()).unwrap();
    assert_eq!(doc["tools"][0]["tool"], "close_tab");

    let spanish_key = hub.call(
        "search_tools",
        json!({"server": "comandos", "query": "enviar tecla"}),
    );
    let doc: Value =
        serde_json::from_str(spanish_key["content"][0]["text"].as_str().unwrap()).unwrap();
    assert_eq!(doc["tools"][0]["tool"], "send_key");

    assert!(
        fixture.starts("alpha").is_empty() && fixture.starts("beta").is_empty(),
        "searching server=comandos must never wake external MCP servers"
    );

    assert!(hub.close().success());
}

#[test]
fn builtin_tab_focus_close_and_send_key_and_aliases_work() {
    use std::io::{Read, Write};
    use std::net::TcpListener;

    let fixture = Fixture::new();
    let listener = TcpListener::bind(("127.0.0.1", 0)).unwrap();
    let port = listener.local_addr().unwrap().port();
    let dash_thread = std::thread::spawn(move || {
        for _ in 0..4 {
            let (mut stream, _) = listener.accept().unwrap();
            let mut buf = [0u8; 4096];
            let n = stream.read(&mut buf).unwrap();
            let req = String::from_utf8_lossy(&buf[..n]);
            let first = req.lines().next().unwrap_or("");
            let (status_line, body) = if first.starts_with("POST /focus ") {
                ("200 OK", r#"{"ok":true}"#)
            } else if first.starts_with("POST /tab-close ") {
                ("200 OK", r#"{"ok":true}"#)
            } else if first.starts_with("POST /key ") && req.contains(r#""session":"busy-sess""#) {
                ("409 Conflict", r#"{"error":"pane busy"}"#)
            } else if first.starts_with("POST /key ") {
                ("200 OK", r#"{"ok":true}"#)
            } else {
                ("404 Not Found", r#"{"error":"unexpected"}"#)
            };
            let resp = format!(
                "HTTP/1.1 {status_line}\r\nContent-Type: application/json\r\nConnection: close\r\nContent-Length: {}\r\n\r\n{body}",
                body.len()
            );
            let _ = stream.write_all(resp.as_bytes());
        }
    });

    let dash_url = format!("http://127.0.0.1:{port}");
    let mut hub = fixture.hub_with_env(&[("COMANDOS_DASH_URL", &dash_url)]);
    hub.initialize();

    let focused = hub.call(
        "call_tool",
        json!({"server": "comandos", "tool": "enfocar_sesion", "arguments": {"session": "term-r1", "pane": "%2"}}),
    );
    assert!(focused.get("isError").is_none(), "{focused}");

    let closed = hub.call(
        "call_tool",
        json!({"server": "comandos", "tool": "cerrar_pestana", "arguments": {"session": "term-r1"}}),
    );
    assert!(closed.get("isError").is_none(), "{closed}");

    let keyed = hub.call(
        "call_tool",
        json!({"server": "comandos", "tool": "enviar_tecla", "arguments": {"session": "term-r1", "key": "Enter"}}),
    );
    assert!(keyed.get("isError").is_none(), "{keyed}");

    let busy = hub.call(
        "call_tool",
        json!({"server": "comandos", "tool": "send_key", "arguments": {"session": "busy-sess", "key": "Escape"}}),
    );
    assert_eq!(busy["isError"], true);
    assert!(
        busy["content"][0]["text"]
            .as_str()
            .unwrap()
            .contains("409")
    );

    // Invalid key rejected locally before hitting cc-dash.
    let bad_key = hub.call(
        "call_tool",
        json!({"server": "comandos", "tool": "send_key", "arguments": {"session": "term-r1", "key": "Ctrl+Alt+Del"}}),
    );
    assert_eq!(bad_key["isError"], true);
    assert!(
        bad_key["content"][0]["text"]
            .as_str()
            .unwrap()
            .contains("Invalid key")
    );

    dash_thread.join().unwrap();
    assert!(hub.close().success());
}
