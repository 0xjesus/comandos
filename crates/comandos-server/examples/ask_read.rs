//! What the chat draws for a terminal screen: `ask_read <screen.txt>…`, each file a
//! `tmux capture-pane -p` of an agent. Prints the menu `ask.rs` reads from it (the
//! card of desktop, web and phone), or «nada» when the chat shows no card.
use comandos_server::dash::native::ask;

fn main() {
    for path in std::env::args().skip(1) {
        let screen = std::fs::read_to_string(&path).unwrap_or_else(|e| panic!("{path}: {e}"));
        println!("== {path}");
        let Some(m) = ask::parse(&screen) else {
            // Sin menú legible: la tarjeta «raw» si la pantalla espera algo, o nada.
            match ask::card_of_screen(&screen, "claude") {
                serde_json::Value::Null => println!("   nada"),
                card => {
                    println!("   [raw] {}", card["question"].as_str().unwrap_or(""));
                    for l in card["panel"].as_array().into_iter().flatten() {
                        println!("   | {}", l.as_str().unwrap_or(""));
                    }
                }
            }
            continue;
        };
        let kind = match (m.opened, m.across) {
            (true, true) => "panel, ←/→",
            (true, false) => "panel",
            _ => "pregunta",
        };
        println!("   [{kind}] {}", m.question);
        for d in &m.detail {
            println!("   · {d}");
        }
        for r in &m.rows {
            let tick = match r.checked {
                Some(true) => "[x] ",
                Some(false) => "[ ] ",
                None => "",
            };
            println!("   {} {}. {tick}{}", if r.cursor { "❯" } else { " " }, r.key, r.label);
            for d in &r.desc {
                println!("        {d}");
            }
        }
        for l in &m.panel {
            println!("   | {l}");
        }
    }
}
