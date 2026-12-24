//! GET `/commands/slash`: los comandos `/` del agente de un pane, por agente,
//! cuenta y carpeta, sin tocar el Python y sin correr ninguna CLI.
//!
//! Los «agentes» son `sleep` con otro nombre (`fake_agent`) en un tmux privado;
//! sus carpetas de configuración viven en el HOME de la prueba.
mod support;

use serde_json::{Value, json};
use std::time::{Duration, Instant};
use support::{FakeLegacy, TestHome, fake_agent, front, get, request_body, run_tmux, tmux_available};

const CATALOG: &str = r#"{"version":1,"clis":[
  {"id":"claude","pinnedVersion":"2.1.286","groups":[{"title":"Sesión","commands":[
    {"text":"/compact ","description":"Clear conversation history but keep a summary"},
    {"text":"/clear","description":"Start over"},
    {"text":"/effort ","description":"Set effort level","args":["low","high"]},
    {"text":"/grill-me","description":"El integrado"}]}]},
  {"id":"codex","pinnedVersion":"0.159.2","groups":[{"title":"","commands":[{"text":"/status","description":"Estado"}]}]}]}"#;

fn put(home: &TestHome, path: &str, text: &str) {
    let full = home.root.join(path);
    std::fs::create_dir_all(full.parent().unwrap()).unwrap();
    std::fs::write(full, text).unwrap();
}

/// Una sesión cuyo pane es `agent` (con `env` delante), en `dir`.
fn agent_session(home: &TestHome, session: &str, dir: &str, env: &str, agent: &std::path::Path) -> String {
    let dir = home.root.join(dir);
    std::fs::create_dir_all(&dir).unwrap();
    let command = format!("exec env {env} {} 300", agent.display());
    run_tmux(home, &["new-session", "-d", "-s", session, "-c", dir.to_str().unwrap(), &command]);
    let name = agent.file_name().unwrap().to_str().unwrap();
    let started = Instant::now();
    loop {
        let target = format!("={session}:");
        let now = run_tmux(home, &["display-message", "-p", "-t", &target, "#{pane_current_command}\t#{pane_id}"]);
        let (command, pane) = now.trim().split_once('\t').unwrap();
        if command == name {
            return pane.to_owned();
        }
        assert!(started.elapsed() < Duration::from_secs(5), "el agente no arrancó: {now}");
        std::thread::sleep(Duration::from_millis(50));
    }
}

async fn slash(port: u16, query: &str) -> (u16, Value) {
    let wire = get(port, &format!("/commands/slash{query}")).await;
    (wire.status, serde_json::from_slice(&wire.body).unwrap_or(Value::Null))
}

fn names(doc: &Value) -> Vec<&str> {
    doc["commands"].as_array().into_iter().flatten().filter_map(|c| c["name"].as_str()).collect()
}

#[tokio::test]
async fn each_pane_gets_the_commands_of_its_agent_account_and_folder() {
    if !tmux_available() {
        return;
    }
    let home = TestHome::new_short("slash");
    put(&home, "repo/config/cli-commands.json", CATALOG);
    // The default account, another one, and a project with its own skill.
    put(&home, ".claude/skills/tdd/SKILL.md", "---\nname: tdd\ndescription: Desarrollo guiado por pruebas\nargument-hint: \"[qué]\"\n---\n");
    put(&home, ".claude/skills/grill-me/SKILL.md", "---\nname: grill-me\ndescription: La de la persona\n---\n");
    put(&home, ".claude/skills/oculta/SKILL.md", "---\nname: oculta\nuser-invocable: false\n---\n");
    put(&home, ".claude/skills/rota/SKILL.md", "---\nname: [no es: yaml\n");
    put(&home, "cuentas/trabajo/commands/desplegar.md", "---\ndescription: Despliega a pruebas\ndisable-slash-command: false\n---\n");
    put(&home, "cuentas/trabajo/commands/interno.md", "---\ndisable-slash-command: true\n---\n");
    put(&home, "cuentas/trabajo/settings.json", &json!({"enabledPlugins": {"fd@x": true, "off@x": false}}).to_string());
    put(
        &home,
        "cuentas/trabajo/plugins/installed_plugins.json",
        &json!({"version": 2, "plugins": {
            "fd@x": [{"installPath": home.root.join("plug/fd")}],
            "off@x": [{"installPath": home.root.join("plug/off")}],
        }})
        .to_string(),
    );
    put(&home, "plug/fd/skills/frontend-design/SKILL.md", "---\nname: frontend-design\ndescription: Diseño\n---\n");
    put(&home, "plug/off/skills/apagada/SKILL.md", "---\nname: apagada\n---\n");
    put(&home, "proyecto/.claude/skills/local/SKILL.md", "---\nname: local\ndescription: Del proyecto\n---\n");
    let claude = fake_agent(&home, "claude");
    let codex = fake_agent(&home, "codex");
    let main = agent_session(&home, "s1", "proyecto", "A=1", &claude);
    let work = agent_session(&home, "s2", "otro", &format!("CLAUDE_CONFIG_DIR={}", home.root.join("cuentas/trabajo").display()), &claude);
    let cdx = agent_session(&home, "s3", "otro", "A=1", &codex);
    run_tmux(&home, &["new-session", "-d", "-s", "s4", "cat"]);
    let shell = run_tmux(&home, &["display-message", "-p", "-t", "=s4:", "#{pane_id}"]).trim().to_owned();
    let legacy = FakeLegacy::start().await;
    // Un repo de la prueba: su propio catálogo (el real cambia con cada CLI) y el
    // registro de agentes real, que es con lo que se reconoce un proceso.
    let mut opts = home.options();
    let real = opts.repo_root.clone().expect("repo");
    std::fs::copy(real.join("config/providers.json"), home.root.join("repo/config/providers.json")).unwrap();
    opts.repo_root = Some(home.root.join("repo"));
    let front = front(&home, legacy.port, opts).await;
    let of = |pane: &str| format!("?session=s&pane={}", pane.replace('%', "%25"));

    let (status, doc) = slash(front.port, &of(&main)).await;
    assert_eq!(status, 200, "{doc}");
    assert_eq!((doc["ok"].as_bool(), doc["agent"].as_str(), doc["account"].as_str()), (Some(true), Some("claude"), Some("main")), "{doc}");
    assert_eq!(doc["pinnedVersion"], "2.1.286");
    assert_eq!(doc["version"], Value::Null, "no CLI is run to learn its version");
    assert_eq!(names(&doc), ["/compact", "/clear", "/effort", "/grill-me", "/local", "/rota", "/tdd"], "{doc}");
    let command = |doc: &Value, name: &str| -> Value {
        doc["commands"].as_array().unwrap().iter().find(|c| c["name"] == name).cloned().unwrap_or_else(|| panic!("{name}: {doc}"))
    };
    assert_eq!(
        command(&doc, "/compact"),
        json!({"name":"/compact","insert":"/compact ","kind":"builtin","description":"Clear conversation history but keep a summary","argHint":null,"delivery":"paste"})
    );
    assert_eq!(command(&doc, "/clear")["insert"], "/clear");
    assert_eq!(command(&doc, "/effort")["args"], json!(["low", "high"]));
    assert_eq!(command(&doc, "/grill-me")["description"], "El integrado", "the built-in hides the skill of its name");
    assert_eq!(
        command(&doc, "/tdd"),
        json!({"name":"/tdd","insert":"/tdd ","kind":"skill","description":"Desarrollo guiado por pruebas","argHint":"[qué]","delivery":"paste"})
    );
    assert_eq!(command(&doc, "/local")["kind"], "project");
    let etag = doc["etag"].as_str().unwrap().to_owned();
    assert_eq!(etag.len(), 16);

    // The same etag back: nothing to send.
    let (status, same) = slash(front.port, &format!("{}&etag={etag}", of(&main))).await;
    assert_eq!((status, &same), (200, &json!({"ok": true, "unchanged": true, "etag": etag})));
    let (_, other) = slash(front.port, &format!("{}&etag=0000000000000000", of(&main))).await;
    assert_eq!(names(&other).len(), 7, "an etag that is not the current one gets the whole set");

    // Another account of the same agent: its own commands and plugins.
    let (_, doc2) = slash(front.port, &of(&work)).await;
    assert_eq!(doc2["account"], "trabajo", "{doc2}");
    assert_eq!(names(&doc2), ["/compact", "/clear", "/effort", "/grill-me", "/desplegar", "/fd:frontend-design"], "{doc2}");
    assert_eq!(command(&doc2, "/desplegar")["kind"], "command");
    assert_eq!(command(&doc2, "/fd:frontend-design")["kind"], "plugin");
    assert_ne!(doc2["etag"], etag.as_str());

    // Codex: its built-ins only. A terminal: nothing, and not an error.
    let (_, doc3) = slash(front.port, &of(&cdx)).await;
    assert_eq!((doc3["agent"].as_str(), names(&doc3)), (Some("codex"), vec!["/status"]), "{doc3}");
    let (status, none) = slash(front.port, &of(&shell)).await;
    assert_eq!(status, 200, "{none}");
    assert_eq!((none["ok"].as_bool(), none["agent"].as_str(), names(&none).len()), (Some(true), Some(""), 0), "{none}");
    let (status, dead) = slash(front.port, "?session=s&pane=%25999").await;
    assert_eq!((status, names(&dead).len()), (200, 0), "{dead}");

    // A new skill shows after `refresh` (or the next look at the folders), with a new etag.
    put(&home, ".claude/skills/nueva/SKILL.md", "---\nname: nueva\n---\n");
    let (_, cached) = slash(front.port, &format!("{}&etag={etag}", of(&main))).await;
    assert_eq!(cached["unchanged"], true, "inside the 30 s the folders are not looked at");
    let (_, fresh) = slash(front.port, &format!("{}&etag={etag}&refresh=1", of(&main))).await;
    assert!(names(&fresh).contains(&"/nueva"), "{fresh}");
    assert_ne!(fresh["etag"], etag.as_str());

    // What is not a request for a pane is refused here, never forwarded.
    for bad in ["", "?session=s", "?session=s&pane=0", "?session=s&pane=%25", "?session=s&pane=%250;ls", "?pane=%250&pane=%251&x=%ZZ"] {
        let (status, doc) = slash(front.port, bad).await;
        assert!(status == 400 || (status == 200 && doc["ok"] == true), "{bad}: {status} {doc}");
        if bad.is_empty() || bad == "?session=s" || bad == "?session=s&pane=0" {
            assert_eq!((status, doc["ok"].as_bool()), (400, Some(false)), "{bad}: {doc}");
        }
    }
    let forwarded = legacy.requests().iter().filter(|r| r.contains("/commands/slash")).count();
    assert_eq!(forwarded, 0, "native only: {:?}", legacy.requests());
    front.stop().await;
}

/// Una TUI como la de OpenCode (bash, solo builtins): al teclear `/help` abre su
/// menú con esa fila; Enter con el menú abierto corre el comando, sin él manda el
/// texto «al modelo»; `C-u` borra la entrada. La bitácora dice qué pasó.
const OPENCODE: &str = r#"
log=$1; typed=""
stty -icanon -echo 2>/dev/null
say() { printf '%s\n' "$1" >> "$log"; }
menu() { case "$typed" in /help|/hel|/he) return 0 ;; esac; return 1; }
draw() {
  printf '\033[H\033[2J\033[3J\n\n'
  if menu; then printf '   ┃ /help       Help                                   ┃\n'; fi
  printf '   ┃\n   ┃  %s\n   ┃\n   ┃  Build · Modelo\n' "$typed"
}
draw
say ready
while IFS= read -rsn1 k; do
  case "$k" in
    '') if menu; then say "run:$typed"; else say "model:$typed"; fi; typed="" ;;
    $'\025') say "clear:$typed"; typed="" ;;
    *) typed="$typed$k" ;;
  esac
  draw
done
"#;

#[tokio::test]
async fn opencode_gets_enter_only_with_its_menu_on_the_command() {
    if !tmux_available() {
        return;
    }
    let home = TestHome::new_short("slash-oc");
    put(
        &home,
        "repo/config/cli-commands.json",
        r#"{"version":1,"clis":[{"id":"opencode","pinnedVersion":"1.19.6","groups":[{"title":"","commands":[
            {"text":"/help","description":"Help"},{"text":"/share","description":"Share"},{"text":"/init ","description":"Init"}]}]}]}"#,
    );
    put(&home, "menu.sh", OPENCODE);
    let agent = home.root.join("bin/opencode");
    std::fs::create_dir_all(agent.parent().unwrap()).unwrap();
    std::fs::copy("/bin/bash", &agent).unwrap();
    let log = home.root.join("oc.log");
    let command = format!("exec {} {} {}", agent.display(), home.root.join("menu.sh").display(), log.display());
    run_tmux(&home, &["new-session", "-d", "-s", "s1", "-x", "100", "-y", "30", &command]);
    let read = || std::fs::read_to_string(&log).unwrap_or_default();
    for _ in 0..80 {
        if read() == "ready\n" {
            break;
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    assert_eq!(read(), "ready\n");
    let legacy = FakeLegacy::start().await;
    let mut opts = home.options();
    let real = opts.repo_root.clone().expect("repo");
    std::fs::copy(real.join("config/providers.json"), home.root.join("repo/config/providers.json")).unwrap();
    opts.repo_root = Some(home.root.join("repo"));
    let front = front(&home, legacy.port, opts).await;
    let (_, doc) = slash(front.port, "?session=s1&pane=%250").await;
    assert_eq!((doc["agent"].as_str(), names(&doc)), (Some("opencode"), vec!["/help", "/share", "/init"]), "{doc}");
    assert_eq!(doc["commands"][0]["delivery"], "menu");
    let send = |id: &str, text: &str| {
        let body = json!({"clientMessageId": id, "session": "s1", "pane": "%0", "text": text}).to_string();
        let port = front.port;
        async move {
            let wire = request_body(port, "POST", "/session/message", "", &body).await;
            (wire.status, serde_json::from_slice::<Value>(&wire.body).unwrap_or(Value::Null))
        }
    };
    // Its menu opens on the command: Enter runs it.
    let (status, done) = send("o1", "/help").await;
    assert_eq!((status, done["status"].as_str(), done["delivery"].as_str()), (200, Some("delivered"), Some("menu")), "{done}");
    tokio::time::sleep(Duration::from_millis(300)).await;
    assert_eq!(read(), "ready\nrun:/help\n");
    // A built-in its menu does not list (here): no Enter, nothing goes to the
    // model, and what was typed is taken back.
    let (status, no) = send("o2", "/share").await;
    assert_eq!((status, no["status"].as_str(), no["code"].as_str()), (500, Some("uncertain"), Some("not_run")), "{no}");
    tokio::time::sleep(Duration::from_millis(300)).await;
    assert_eq!(read(), "ready\nrun:/help\nclear:/share\n");
    // With an argument (the menu closes) or plain text: delivered as always.
    let (status, plain) = send("o3", "/init ahora").await;
    assert_eq!((status, plain.get("delivery")), (200, None), "{plain}");
    tokio::time::sleep(Duration::from_millis(300)).await;
    assert!(read().ends_with("model:/init ahora\n"), "{}", read());
    front.stop().await;
}
