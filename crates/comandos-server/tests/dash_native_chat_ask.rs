//! La tarjeta de pregunta del chat (`ask` de GET `/chat/transcript`) y su
//! respuesta (POST `/chat/answer`), contra un menú de verdad en un tmux privado.
//!
//! Cada pane corre `menu.sh <modo> <bitácora>`: un menú de terminal escrito en
//! bash (solo builtins) que pinta lo que pintan los agentes, mueve su cursor con
//! las flechas y anota en la bitácora lo que se eligió. Lo que la bitácora dice es
//! exactamente lo que el «agente» recibió.
mod support;

use serde_json::{Value, json};
use std::{path::PathBuf, time::Duration};
use support::{FakeLegacy, Front, TestHome, front, request_body, run_tmux, tmux_available};

const MENU: &str = r#"
mode=$1; log=$2; cur=0; typed=""; t0=0; t1=0; open=1; step=1
stty -icanon -echo 2>/dev/null
say() { printf '%s\n' "$1" >> "$log"; }
mark() { if [ "$1" = "$cur" ]; then printf '❯'; else printf ' '; fi; }
tick() { if [ "$1" = 1 ]; then printf '[✔]'; else printf '[ ]'; fi; }
draw() {
  printf '\033[H\033[2J\033[3J'
  if [ $open = 0 ]; then printf '● Hecho.\n'; return; fi
  case $mode in
    single|deaf)
      n=3
      printf '● Voy a borrar build.\n\nDo you want to proceed?\n'
      printf '%s 1. Yes\n%s 2. Yes, always\n%s 3. No\n' "$(mark 0)" "$(mark 1)" "$(mark 2)"
      printf '\nEsc to cancel\n' ;;
    perm)
      n=2
      if [ $step = 1 ]; then cmd='rm -rf build'; else cmd='git push --force origin main'; fi
      printf 'Bash command\n\n  %s\n\nDo you want to proceed?\n' "$cmd"
      printf '%s 1. Yes\n%s 2. No\n' "$(mark 0)" "$(mark 1)"
      printf '\nEsc to cancel\n' ;;
    multi)
      n=4
      printf '¿Qué pinto?\n\n'
      printf '%s 1. %s Diagramas\n%s 2. %s Videos\n' "$(mark 0)" "$(tick $t0)" "$(mark 1)" "$(tick $t1)"
      printf '%s 3. [ ] Type something\n%s    Submit\n' "$(mark 2)" "$(mark 3)"
      printf '\nEnter to select · Space to toggle · Esc to cancel\n' ;;
    free)
      n=3
      printf '¿Cómo lo llamo?\n\n'
      printf '%s 1. Alfa\n%s 2. Beta\n%s 3. %s\n' "$(mark 0)" "$(mark 1)" "$(mark 2)" "${typed:-Type something}"
      printf '\nEnter to select · ↑/↓ to navigate · Esc to cancel\n' ;;
    tall)
      n=16
      printf '¿Cuál módulo?\n'
      for i in 0 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do printf '%s %d. Módulo %d\n' "$(mark $i)" $((i+1)) $((i+1)); done
      printf '\nEsc to cancel\n' ;;
    raw)
      n=2
      printf '╭──────────────╮\n│ ❯ 3. Sí      │\n│   4. No      │\n╰──────────────╯\nEsc to cancel\n' ;;
    plain)
      n=2
      printf 'Elige la base\n\n    Postgres\n    SQLite\n\nEnter to select · Esc to cancel\n' ;;
    doubled|instant)
      n=3
      printf ' ❯ 1. Postgres\n      La de siempre\n   2. SQLite\n ❯ 1. Postgres\n      La de siempre\n   2. SQLite\n   3. Type something.\n'
      printf '\nEnter to select · ↑/↓ to navigate · Esc to cancel\n' ;;
  esac
}
draw
say ready
while IFS= read -rsn1 k; do
  if [ $open = 0 ] || [ $mode = deaf ]; then say "late:$k"; continue; fi
  case "$k" in
    $'\033') read -rsn2 -t 0.2 rest
      case "$rest" in
        '[A') [ $cur -gt 0 ] && cur=$((cur-1)) ;;
        '[B') [ $cur -lt $((n-1)) ] && cur=$((cur+1)) ;;
      esac ;;
    '') case $mode in
        multi) if [ $cur = 3 ]; then say "submit:$t0$t1"; open=0; fi ;;
        free) if [ $cur = 2 ]; then say "free:$typed"; else say "pick:$((cur+1))"; fi; open=0 ;;
        doubled) say "enter"; open=0 ;;
        perm) say "pick:$((cur+1)):$step"; if [ $step = 1 ]; then step=2; cur=0; else open=0; fi ;;
        *) say "pick:$((cur+1))"; open=0 ;;
      esac ;;
    ' ') if [ $mode = multi ]; then
        [ $cur = 0 ] && t0=$((1-t0)); [ $cur = 1 ] && t1=$((1-t1))
      elif [ $mode = free ] && [ $cur = 2 ]; then typed="$typed "; fi ;;
    [0-9]) if [ $mode = doubled ]; then say "digit:$k"; elif [ $mode = instant ]; then say "digit:$k"; open=0; elif [ $mode = free ] && [ $cur = 2 ]; then typed="$typed$k"; fi ;;
    x) if [ $mode = doubled ]; then mode=raw; elif [ $mode = free ] && [ $cur = 2 ]; then typed="${typed}x"; fi ;;
    *) if [ $mode = free ] && [ $cur = 2 ]; then typed="$typed$k"; fi ;;
  esac
  draw
done
"#;

struct Stage {
    home: TestHome,
    front: Front,
    _legacy: FakeLegacy,
    log: PathBuf,
}

fn read(path: &PathBuf) -> String {
    std::fs::read_to_string(path).unwrap_or_default()
}

async fn wait_log(path: &PathBuf, want: &str) -> String {
    for _ in 0..80 {
        if read(path) == want {
            break;
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    read(path)
}

/// `s1` con un pane que corre el menú en `mode`, de `width`×`height`. Con
/// `program`, ese ejecutable (una copia de bash con otro nombre) corre el guion.
async fn stage(tag: &str, mode: &str, size: (u16, u16), program: Option<&str>) -> Stage {
    let home = TestHome::new_short(tag);
    let script = home.root.join("menu.sh");
    std::fs::write(&script, MENU).unwrap();
    let log = home.root.join("menu.log");
    let shell = match program {
        Some(name) => {
            let path = home.root.join("bin").join(name);
            std::fs::create_dir_all(path.parent().unwrap()).unwrap();
            std::fs::copy("/bin/bash", &path).unwrap();
            path.display().to_string()
        }
        None => "/bin/bash".to_owned(),
    };
    let command = format!("exec {shell} {} {mode} {}", script.display(), log.display());
    let (w, h) = (size.0.to_string(), size.1.to_string());
    run_tmux(&home, &["new-session", "-d", "-s", "s1", "-x", &w, "-y", &h, &command]);
    assert_eq!(wait_log(&log, "ready\n").await, "ready\n", "the menu did not start");
    tokio::time::sleep(Duration::from_millis(150)).await;
    let legacy = FakeLegacy::start().await;
    let front = front(&home, legacy.port, home.options()).await;
    Stage { home, front, _legacy: legacy, log }
}

/// Un sondeo del chat; `since` es el `token` que el cliente ya tiene.
async fn poll(port: u16, since: &str) -> (u16, Value) {
    let body = json!({"session": "s1", "pane": "%0", "since": since, "html": false});
    let wire = request_body(port, "POST", "/chat/transcript", "", &body.to_string()).await;
    (wire.status, serde_json::from_slice(&wire.body).unwrap_or(Value::Null))
}

async fn answer(port: u16, body: Value) -> (u16, Value) {
    let wire = request_body(port, "POST", "/chat/answer", "", &body.to_string()).await;
    (wire.status, serde_json::from_slice(&wire.body).unwrap_or(Value::Null))
}

fn labels(card: &Value) -> Vec<&str> {
    card["options"].as_array().into_iter().flatten().filter_map(|o| o["label"].as_str()).collect()
}

fn screen(home: &TestHome) -> String {
    run_tmux(home, &["capture-pane", "-p", "-t", "%0"])
}

#[tokio::test]
async fn a_menu_on_screen_is_a_card_and_its_answer_says_whether_it_took() {
    if !tmux_available() {
        return;
    }
    let s = stage("ask-single", "single", (100, 30), None).await;
    let (status, doc) = poll(s.front.port, "").await;
    assert_eq!(status, 200, "{doc}");
    let card = &doc["ask"];
    assert_eq!(card["question"], "Do you want to proceed?", "{doc}\n{}", screen(&s.home));
    assert_eq!(labels(card), ["Yes", "Yes, always", "No"]);
    assert_eq!((card["source"].as_str(), card["answerable"].as_bool()), (Some("screen"), Some(true)), "{card}");
    let sig = card["sig"].as_str().unwrap().to_owned();
    // Another question's signature, a row that is not there: nothing is typed.
    let (status, stale) = answer(s.front.port, json!({"session":"s1","pane":"%0","sig":"0123456789abcdef","row":0})).await;
    assert_eq!(status, 409, "{stale}");
    assert_eq!(stale["ok"], false);
    let (status, gone) = answer(s.front.port, json!({"session":"s1","pane":"%0","sig":sig,"row":7})).await;
    assert_eq!(status, 409, "{gone}");
    let (status, bad) = answer(s.front.port, json!({"session":"s1","pane":"%0","sig":sig,"row":1,"text":"no lleva"})).await;
    assert_eq!(status, 409, "{bad}");
    tokio::time::sleep(Duration::from_millis(300)).await;
    assert_eq!(read(&s.log), "ready\n", "refused answers send no key");
    // The third row: two moves, Enter, and the menu is seen to close.
    let (status, done) = answer(s.front.port, json!({"session":"s1","pane":"%0","sig":sig,"row":2})).await;
    assert_eq!(status, 200, "{done}");
    assert_eq!(done, json!({"ok": true, "settled": true}));
    assert_eq!(wait_log(&s.log, "ready\npick:3\n").await, "ready\npick:3\n");
    // The screen was read and nothing waits: `null`, not a missing key.
    let (_, after) = poll(s.front.port, "").await;
    assert!(after.as_object().unwrap().contains_key("ask"), "{after}");
    assert_eq!(after["ask"], Value::Null, "{after}");
    // The card is gone: answering it again types nothing.
    let (status, late) = answer(s.front.port, json!({"session":"s1","pane":"%0","sig":sig,"row":0})).await;
    assert_eq!(status, 409, "{late}");
    tokio::time::sleep(Duration::from_millis(300)).await;
    assert_eq!(read(&s.log), "ready\npick:3\n");
    s.front.stop().await;
}

#[tokio::test]
async fn keys_the_agent_ignores_are_not_called_an_answer() {
    if !tmux_available() {
        return;
    }
    let s = stage("ask-deaf", "deaf", (100, 30), None).await;
    let (_, doc) = poll(s.front.port, "").await;
    let sig = doc["ask"]["sig"].as_str().unwrap_or_else(|| panic!("{doc}")).to_owned();
    let (status, done) = answer(s.front.port, json!({"session":"s1","pane":"%0","sig":sig,"row":0})).await;
    assert_eq!(status, 200, "{done}");
    assert_eq!(done, json!({"ok": true, "settled": false}), "the menu is still there: the client keeps the card");
    let (_, still) = poll(s.front.port, "").await;
    assert_eq!(still["ask"]["sig"], sig.as_str());
    s.front.stop().await;
}

#[tokio::test]
async fn a_multiple_choice_ticks_with_space_and_submits_with_enter() {
    if !tmux_available() {
        return;
    }
    let s = stage("ask-multi", "multi", (100, 30), None).await;
    let (_, doc) = poll(s.front.port, "").await;
    let card = &doc["ask"];
    assert_eq!(card["multi"], true, "{doc}\n{}", screen(&s.home));
    assert_eq!(labels(card)[..2], ["Diagramas", "Videos"]);
    let sig = card["sig"].as_str().unwrap().to_owned();
    // The person saw it ticked and it is not (another device unticked it): no key.
    let (status, moved) = answer(s.front.port, json!({"session":"s1","pane":"%0","sig":sig,"row":1,"checked":true})).await;
    assert_eq!(status, 409, "{moved}");
    let (_, doc) = poll(s.front.port, "").await;
    assert_eq!((doc["ask"]["options"][1]["checked"].as_bool(), doc["ask"]["options"][0]["on"].as_bool()), (Some(false), Some(true)), "nothing moved: {doc}");
    let (status, ticked) = answer(s.front.port, json!({"session":"s1","pane":"%0","sig":sig,"row":1,"checked":false})).await;
    assert_eq!((status, &ticked), (200, &json!({"ok": true, "settled": true})), "the tick is seen");
    let (_, doc) = poll(s.front.port, "").await;
    assert_eq!(doc["ask"]["sig"], sig.as_str(), "ticking keeps the same card");
    assert_eq!(doc["ask"]["options"][1]["checked"], true, "{doc}");
    assert_eq!(read(&s.log), "ready\n", "nothing was submitted yet");
    let submit = labels(&doc["ask"]).iter().position(|l| *l == "Submit").unwrap();
    let (status, sent) = answer(s.front.port, json!({"session":"s1","pane":"%0","sig":sig,"row":submit})).await;
    assert_eq!((status, &sent), (200, &json!({"ok": true, "settled": true})));
    assert_eq!(wait_log(&s.log, "ready\nsubmit:01\n").await, "ready\nsubmit:01\n");
    s.front.stop().await;
}

#[tokio::test]
async fn a_free_answer_is_written_on_its_row() {
    if !tmux_available() {
        return;
    }
    let s = stage("ask-free", "free", (100, 30), None).await;
    let (_, doc) = poll(s.front.port, "").await;
    let card = &doc["ask"];
    assert_eq!(card["options"][2]["kind"], "free", "{doc}\n{}", screen(&s.home));
    let sig = card["sig"].as_str().unwrap().to_owned();
    // Nothing written: there is nothing to send.
    let (status, empty) = answer(s.front.port, json!({"session":"s1","pane":"%0","sig":sig,"row":2})).await;
    assert_eq!(status, 409, "{empty}");
    let (status, done) = answer(s.front.port, json!({"session":"s1","pane":"%0","sig":sig,"row":2,"text":"Gama Delta"})).await;
    assert_eq!((status, &done), (200, &json!({"ok": true, "settled": true})));
    assert_eq!(wait_log(&s.log, "ready\nfree:Gama Delta\n").await, "ready\nfree:Gama Delta\n");
    s.front.stop().await;
}

#[tokio::test]
async fn a_menu_taller_than_the_pane_is_read_with_the_history_above() {
    if !tmux_available() {
        return;
    }
    let s = stage("ask-tall", "tall", (100, 12), None).await;
    assert!(!screen(&s.home).contains("1. Módulo 1\n"), "the first rows are off the screen");
    let (_, doc) = poll(s.front.port, "").await;
    let card = &doc["ask"];
    assert_eq!(card["source"], "scrollback", "{doc}\n{}", screen(&s.home));
    assert_eq!(card["question"], "¿Cuál módulo?");
    assert_eq!(labels(card).len(), 16);
    assert_eq!(card["answerable"], true);
    let sig = card["sig"].as_str().unwrap().to_owned();
    let (status, done) = answer(s.front.port, json!({"session":"s1","pane":"%0","sig":sig,"row":10})).await;
    assert_eq!((status, &done), (200, &json!({"ok": true, "settled": true})), "{}", screen(&s.home));
    assert_eq!(wait_log(&s.log, "ready\npick:11\n").await, "ready\npick:11\n");
    s.front.stop().await;
}

fn misses(home: &TestHome) -> Vec<PathBuf> {
    let dir = home.root.join(".local/state/comandos/ask-misses");
    let mut files: Vec<PathBuf> = std::fs::read_dir(dir).into_iter().flatten().flatten().map(|e| e.path()).collect();
    files.sort();
    files
}

#[tokio::test]
async fn a_waiting_screen_no_reader_understands_is_shown_raw_and_kept_once() {
    if !tmux_available() {
        return;
    }
    let s = stage("ask-raw", "raw", (100, 30), None).await;
    let (_, doc) = poll(s.front.port, "").await;
    let card = &doc["ask"];
    assert_eq!((card["source"].as_str(), card["answerable"].as_bool()), (Some("raw"), Some(false)), "{doc}");
    assert!(card["panel"].as_array().unwrap().iter().any(|l| l.as_str().unwrap().contains("3. Sí")), "{card}");
    let sig = card["sig"].as_str().unwrap().to_owned();
    // It cannot be answered from the card: no key goes to the pane.
    let (status, no) = answer(s.front.port, json!({"session":"s1","pane":"%0","sig":sig,"row":0})).await;
    assert_eq!(status, 409, "{no}");
    for _ in 0..5 {
        let (_, again) = poll(s.front.port, "").await;
        assert_eq!(again["ask"]["sig"], sig.as_str(), "the same screen is the same card");
    }
    // The recorder: in the test's home (never the person's), private, once.
    let mut files = misses(&s.home);
    for _ in 0..40 {
        if !files.is_empty() {
            break;
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
        files = misses(&s.home);
    }
    assert_eq!(files.len(), 1, "{files:?}");
    use std::os::unix::fs::PermissionsExt;
    assert_eq!(std::fs::metadata(&files[0]).unwrap().permissions().mode() & 0o777, 0o600);
    assert_eq!(std::fs::metadata(files[0].parent().unwrap()).unwrap().permissions().mode() & 0o777, 0o700);
    assert!(std::fs::read_to_string(&files[0]).unwrap().contains("3. Sí"));
    // A message must not be pasted (and entered) over it either.
    let body = json!({"clientMessageId":"m1","session":"s1","pane":"%0","text":"sigue con lo otro"});
    let wire = request_body(s.front.port, "POST", "/session/message", "", &body.to_string()).await;
    let refused: Value = serde_json::from_slice(&wire.body).unwrap_or(Value::Null);
    assert_eq!((wire.status, refused["code"].as_str()), (409, Some("prompt_open")), "{refused}");
    tokio::time::sleep(Duration::from_millis(400)).await;
    assert_eq!(read(&s.log), "ready\n", "not one key reached the dialog");
    assert!(!screen(&s.home).contains("sigue con"), "{}", screen(&s.home));
    s.front.stop().await;
}

#[tokio::test]
async fn the_card_of_one_permission_does_not_approve_the_next() {
    if !tmux_available() {
        return;
    }
    let s = stage("ask-perm", "perm", (100, 30), None).await;
    let (_, doc) = poll(s.front.port, "").await;
    let first = doc["ask"]["sig"].as_str().unwrap_or_else(|| panic!("{doc}")).to_owned();
    assert_eq!(doc["ask"]["detail"], json!(["Bash command", "", "rm -rf build"]), "{doc}");
    let (status, done) = answer(s.front.port, json!({"session":"s1","pane":"%0","sig":first,"row":0})).await;
    assert_eq!((status, &done), (200, &json!({"ok": true, "settled": true})), "another permission took its place");
    assert_eq!(wait_log(&s.log, "ready\npick:1:1\n").await, "ready\npick:1:1\n");
    // Same question, same rows, another command: the old card (or the tap of
    // another device that still shows it) is refused.
    let (status, stale) = answer(s.front.port, json!({"session":"s1","pane":"%0","sig":first,"row":0})).await;
    assert_eq!(status, 409, "{stale}");
    tokio::time::sleep(Duration::from_millis(300)).await;
    assert_eq!(read(&s.log), "ready\npick:1:1\n", "the push was not approved");
    let (_, doc) = poll(s.front.port, "").await;
    assert_eq!(doc["ask"]["detail"][2], "git push --force origin main", "{doc}");
    assert_ne!(doc["ask"]["sig"], first.as_str());
    s.front.stop().await;
}

#[tokio::test]
async fn a_digit_is_not_sent_when_the_chosen_option_is_no_longer_on_screen() {
    if !tmux_available() {
        return;
    }
    let s = stage("ask-swap", "doubled", (100, 30), Some("claude")).await;
    let questions = json!([{"question":"¿Qué base?","header":"Base","multiSelect":false,"options":[{"label":"Postgres"},{"label":"SQLite"}]}]);
    claude_transcript(&s, questions);
    let (_, doc) = poll(s.front.port, "").await;
    assert_eq!(doc["ask"]["source"], "transcript", "{doc}");
    let sig = doc["ask"]["sig"].as_str().unwrap().to_owned();
    // Another dialog opens in its place (also unread, also with its key line).
    run_tmux(&s.home, &["send-keys", "-t", "%0", "x"]);
    tokio::time::sleep(Duration::from_millis(300)).await;
    assert!(screen(&s.home).contains("3. Sí") && !screen(&s.home).contains("Postgres"), "{}", screen(&s.home));
    let (status, no) = answer(s.front.port, json!({"session":"s1","pane":"%0","sig":sig,"row":0})).await;
    assert_eq!(status, 409, "{no}");
    tokio::time::sleep(Duration::from_millis(400)).await;
    assert_eq!(read(&s.log), "ready\n", "no digit and no Enter for a dialog nobody saw");
    s.front.stop().await;
}

const SID: &str = "11111111-2222-3333-4444-555555555555";

/// El pane de `s` es un «Claude Code» (su proceso se llama `claude`) con una
/// conversación cuyo último registro es una pregunta sin responder.
fn claude_transcript(s: &Stage, questions: Value) -> PathBuf {
    let pid: i64 = run_tmux(&s.home, &["display-message", "-p", "-t", "%0", "#{pane_pid}"]).trim().parse().unwrap();
    let config = s.home.root.join(".claude");
    std::fs::create_dir_all(config.join("sessions")).unwrap();
    std::fs::create_dir_all(config.join("projects/-p")).unwrap();
    std::fs::write(config.join("sessions/1.json"), json!({"pid": pid, "sessionId": SID}).to_string()).unwrap();
    let path = config.join("projects/-p").join(format!("{SID}.jsonl"));
    let rows = [
        json!({"type":"user","message":{"role":"user","content":"elige la base"}}),
        json!({"type":"assistant","message":{"content":[{"type":"tool_use","id":"toolu_1","name":"AskUserQuestion","input":{"questions":questions}}]}}),
    ];
    std::fs::write(&path, rows.iter().map(|r| format!("{r}\n")).collect::<String>()).unwrap();
    path
}

#[tokio::test]
async fn a_question_the_screen_reader_misses_comes_from_the_transcript_with_every_poll() {
    if !tmux_available() {
        return;
    }
    let s = stage("ask-claude", "doubled", (100, 30), Some("claude")).await;
    let questions = json!([{"question":"¿Qué base de datos usamos para el módulo de reportes?","header":"Base","multiSelect":false,
        "options":[{"label":"Postgres","description":"La de siempre"},{"label":"SQLite","description":"Un archivo"}]}]);
    let transcript = claude_transcript(&s, questions);
    let (status, doc) = poll(s.front.port, "").await;
    assert_eq!(status, 200, "{doc}");
    assert_eq!(doc["agent"], "claude", "{doc}");
    let card = &doc["ask"];
    assert_eq!(card["source"], "transcript", "{doc}\n{}", screen(&s.home));
    assert_eq!(card["answerable"], true);
    assert_eq!(card["engine"], "claude");
    assert_eq!(card["question"], "¿Qué base de datos usamos para el módulo de reportes?");
    assert_eq!(card["questionFull"], "¿Qué base de datos usamos para el módulo de reportes?");
    assert_eq!(labels(card)[..2], ["Postgres", "SQLite"]);
    let sig = card["sig"].as_str().unwrap().to_owned();
    let token = doc["token"].as_str().unwrap().to_owned();
    // Nothing new in the conversation: the card still comes, and the transcript is
    // not read again for it.
    let (_, same) = poll(s.front.port, &token).await;
    assert_eq!(same["unchanged"], true, "{same}");
    assert_eq!(same["ask"]["sig"], sig.as_str(), "{same}");
    assert!(same.get("engine").is_none(), "{same}");
    // Four clients at once (desktop, phone, two tabs): none is told «busy».
    let port = s.front.port;
    let all = futures_join(port, &token).await;
    for (status, doc) in &all {
        assert_eq!(*status, 200, "{doc}");
        assert_eq!(doc["ask"]["sig"], sig.as_str(), "{doc}");
    }
    // «Other» and a text are written in the terminal, not through the digit.
    let (status, free) = answer(port, json!({"session":"s1","pane":"%0","sig":sig,"row":0,"text":"otra"})).await;
    assert_eq!(status, 409, "{free}");
    let (status, other) = answer(port, json!({"session":"s1","pane":"%0","sig":sig,"row":2})).await;
    assert_eq!(status, 409, "{other}");
    tokio::time::sleep(Duration::from_millis(300)).await;
    assert_eq!(read(&s.log), "ready\n");
    // The second option: its digit, then Enter.
    let (status, done) = answer(port, json!({"session":"s1","pane":"%0","sig":sig,"row":1})).await;
    assert_eq!((status, &done), (200, &json!({"ok": true, "settled": true})), "{}", screen(&s.home));
    assert_eq!(wait_log(&s.log, "ready\ndigit:2\nenter\n").await, "ready\ndigit:2\nenter\n");
    // The menu closed. The transcript still has the question open (the agent has
    // not written the answer yet): no card, and the digit is not sent again into
    // what is now the agent's prompt.
    let (_, after) = poll(port, "").await;
    assert_eq!(after["ask"], Value::Null, "{after}");
    let (status, late) = answer(port, json!({"session":"s1","pane":"%0","sig":sig,"row":0})).await;
    assert_eq!(status, 409, "{late}");
    tokio::time::sleep(Duration::from_millis(300)).await;
    assert_eq!(read(&s.log), "ready\ndigit:2\nenter\n");
    // Its slash commands and what they printed come as such.
    let more = [
        json!({"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"toolu_1","content":"SQLite"}]}}),
        json!({"type":"user","message":{"content":"<command-name>/effort</command-name>\n <command-message>effort</command-message>\n <command-args>high</command-args>"}}),
        json!({"type":"user","message":{"content":"<local-command-stdout>Set effort level to high</local-command-stdout>"}}),
    ];
    let mut text = std::fs::read_to_string(&transcript).unwrap();
    text.extend(more.iter().map(|r| format!("{r}\n")));
    std::fs::write(&transcript, text).unwrap();
    let (_, doc) = poll(port, &token).await;
    let messages = doc["messages"].as_array().unwrap_or_else(|| panic!("{doc}"));
    let command = messages.iter().find(|m| m.get("cmd").is_some()).unwrap_or_else(|| panic!("{doc}"));
    assert_eq!((command["r"].as_str(), command["t"].as_str()), (Some("u"), Some("/effort high")));
    assert_eq!(command["cmd"], json!({"n": "/effort", "a": "high"}));
    let printed = messages.iter().find(|m| m["k"] == "cmdout").unwrap_or_else(|| panic!("{doc}"));
    assert_eq!((printed["r"].as_str(), printed["t"].as_str()), (Some("t"), Some("Set effort level to high")));
    s.front.stop().await;
}

#[tokio::test]
async fn a_menu_that_answers_on_the_digit_gets_no_enter_after_it() {
    if !tmux_available() {
        return;
    }
    let s = stage("ask-instant", "instant", (100, 30), Some("claude")).await;
    let questions = json!([{"question":"¿Qué base?","header":"Base","multiSelect":false,"options":[{"label":"Postgres"},{"label":"SQLite"}]}]);
    claude_transcript(&s, questions);
    let (_, doc) = poll(s.front.port, "").await;
    assert_eq!(doc["ask"]["source"], "transcript", "{doc}\n{}", screen(&s.home));
    let sig = doc["ask"]["sig"].as_str().unwrap().to_owned();
    let (status, done) = answer(s.front.port, json!({"session":"s1","pane":"%0","sig":sig,"row":0})).await;
    assert_eq!((status, &done), (200, &json!({"ok": true, "settled": true})), "{}", screen(&s.home));
    tokio::time::sleep(Duration::from_millis(500)).await;
    // An Enter after the menu closed would land on the agent's prompt (`late:`).
    assert_eq!(read(&s.log), "ready\ndigit:1\n");
    s.front.stop().await;
}

async fn message(port: u16, id: &str, text: &str) -> (u16, Value) {
    let body = json!({"clientMessageId": id, "session": "s1", "pane": "%0", "text": text});
    let wire = request_body(port, "POST", "/session/message", "", &body.to_string()).await;
    (wire.status, serde_json::from_slice(&wire.body).unwrap_or(Value::Null))
}

#[tokio::test]
async fn a_sent_message_that_looks_like_a_list_does_not_lock_the_chat() {
    if !tmux_available() {
        return;
    }
    // What Claude Code shows after a two-line message «1. … / 2. …», idle again.
    let home = TestHome::new_short("ask-echo");
    let out = home.root.join("out");
    let script = format!(
        "printf '❯ 1. arregla X\\n  2. prueba Y\\n\\n● Hecho, las dos.\\n\\n────────\\n❯ \\n────────\\n  ? for shortcuts\\n'; cat > {}",
        out.display()
    );
    run_tmux(&home, &["new-session", "-d", "-s", "s1", "-x", "100", "-y", "30", &script]);
    tokio::time::sleep(Duration::from_millis(400)).await;
    let legacy = FakeLegacy::start().await;
    let front = front(&home, legacy.port, home.options()).await;
    let (status, doc) = poll(front.port, "").await;
    assert_eq!((status, &doc["ask"]), (200, &Value::Null), "no card: {doc}");
    assert!(doc.as_object().unwrap().contains_key("ask"));
    let (status, sent) = message(front.port, "e1", "y ahora despliega").await;
    assert_eq!((status, sent["status"].as_str()), (200, Some("delivered")), "{sent}");
    assert_eq!(wait_log(&out, "y ahora despliega\n").await, "y ahora despliega\n");
    front.stop().await;
}

#[tokio::test]
async fn a_question_nobody_polled_for_a_while_still_refuses_a_message() {
    if !tmux_available() {
        return;
    }
    // No numbers and no cursor a reader knows: only the transcript says it waits
    // (the screen alone, with its key line, is not taken for a dialog).
    let s = stage("ask-old", "plain", (100, 30), Some("claude")).await;
    let questions = json!([{"question":"¿Qué base?","header":"Base","multiSelect":false,"options":[{"label":"Postgres"},{"label":"SQLite"}]}]);
    claude_transcript(&s, questions);
    let (_, doc) = poll(s.front.port, "").await;
    assert_eq!(doc["ask"]["source"], "transcript", "{doc}");
    let sig = doc["ask"]["sig"].as_str().unwrap().to_owned();
    // The chat is closed; a message waits in the outbox longer than a card can be
    // answered by digit.
    tokio::time::sleep(Duration::from_millis(15_600)).await;
    let (status, late) = answer(s.front.port, json!({"session":"s1","pane":"%0","sig":sig,"row":0})).await;
    assert_eq!(status, 409, "the digit has its time limit: {late}");
    let (status, refused) = message(s.front.port, "q1", "sigue con lo otro").await;
    assert_eq!((status, refused["code"].as_str()), (409, Some("prompt_open")), "{refused}");
    tokio::time::sleep(Duration::from_millis(400)).await;
    assert_eq!(read(&s.log), "ready\n", "not one key reached the question");
    s.front.stop().await;
}

async fn futures_join(port: u16, since: &str) -> Vec<(u16, Value)> {
    let tasks: Vec<_> = (0..4)
        .map(|_| {
            let since = since.to_owned();
            tokio::spawn(async move { poll(port, &since).await })
        })
        .collect();
    let mut out = Vec::new();
    for task in tasks {
        out.push(task.await.unwrap());
    }
    out
}

#[tokio::test]
async fn several_questions_are_shown_whole_but_answered_in_the_terminal() {
    if !tmux_available() {
        return;
    }
    let s = stage("ask-many", "doubled", (100, 30), Some("claude")).await;
    let questions = json!([
        {"question":"¿Qué base?","header":"Base","multiSelect":false,"options":[{"label":"Postgres"},{"label":"SQLite"}]},
        {"question":"¿Y el caché?","header":"Caché","multiSelect":false,"options":[{"label":"Redis"},{"label":"Ninguno"}]},
    ]);
    claude_transcript(&s, questions);
    let (_, doc) = poll(s.front.port, "").await;
    let card = &doc["ask"];
    assert_eq!((card["source"].as_str(), card["answerable"].as_bool()), (Some("transcript"), Some(false)), "{doc}");
    assert_eq!(card["questionFull"], "¿Qué base?\n\n¿Y el caché?");
    let sig = card["sig"].as_str().unwrap().to_owned();
    let (status, no) = answer(s.front.port, json!({"session":"s1","pane":"%0","sig":sig,"row":0})).await;
    assert_eq!(status, 409, "{no}");
    tokio::time::sleep(Duration::from_millis(300)).await;
    assert_eq!(read(&s.log), "ready\n", "no digit for a card that cannot be answered by one");
    s.front.stop().await;
}
