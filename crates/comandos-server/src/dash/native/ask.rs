//! The choice an agent waits on, read from its screen, and the answer to it.
//!
//! [`parse`] reads every terminal menu the agents draw: Claude Code permissions and
//! plans, its question menus (tabs, descriptions under each option, `[ ]` / `[✔]`
//! checkboxes, «Type something», an unnumbered «Submit» row, a rule and «Chat about
//! this»), and Codex approvals (`›`). POST `/chat/answer` answers it the way a person
//! does: it reads the screen again, checks it is the same menu ([`signature`]), moves
//! the cursor with ↑/↓ to the chosen row (typing the text first for «Type something»)
//! and presses Enter. Every client (web, desktop, phone) answers through it.
use super::{Answer, Entry, Key, Native, NativeRoute, Verb, reply, target};
use crate::Request;
use http::StatusCode;
use serde_json::{Value, json};
use std::{sync::Arc, time::Duration};

pub const ROUTES: &[Entry] = &[Entry {
    verb: Verb::Post,
    key: Key::Path("/chat/answer"),
    route: NativeRoute::ChatAnswer,
}];

/// Lines of context above the question.
const MAX_DETAIL: usize = 8;
/// Longest text typed into «Type something».
const MAX_TEXT: usize = 2000;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Kind {
    /// A numbered option.
    Option,
    /// «Type something»: the answer is free text typed on it.
    Free,
    /// The unnumbered row that ends a multiple choice («Submit»).
    Submit,
    /// «Chat about this»: leave the menu and talk instead.
    Chat,
}

impl Kind {
    fn name(self) -> &'static str {
        match self {
            Kind::Option => "option",
            Kind::Free => "free",
            Kind::Submit => "submit",
            Kind::Chat => "chat",
        }
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct Row {
    /// The digits («1»…); empty for an unnumbered row.
    pub key: String,
    pub label: String,
    /// The lines under it.
    pub desc: Vec<String>,
    pub cursor: bool,
    /// Multiple choice: ticked or not.
    pub checked: Option<bool>,
    pub kind: Kind,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Menu {
    pub question: String,
    pub detail: Vec<String>,
    /// The question tabs (label, answered).
    pub tabs: Vec<(String, bool)>,
    pub rows: Vec<Row>,
    /// The cursor moves with ←/→ (a slider like `/effort`), not ↑/↓.
    pub across: bool,
    /// A Claude Code panel the person opened (`/model`, `/config`…), not a question
    /// from the agent.
    pub opened: bool,
    /// A panel no row reader understands, as its screen shows it: the clients draw
    /// it and the key row works it. Empty when there are rows.
    pub panel: Vec<String>,
}

impl Menu {
    pub fn cursor(&self) -> Option<usize> {
        self.rows.iter().position(|r| r.cursor)
    }
    pub fn multi(&self) -> bool {
        self.rows.iter().any(|r| r.checked.is_some())
    }
}

/// Box drawing and the cursor marks a terminal dialog uses, trimmed off a screen line.
pub fn screen_line(line: &str) -> &str {
    line.trim_matches(|c: char| c.is_whitespace() || matches!(c, '│' | '┃' | '║' | '|' | '▌'))
}

const CURSORS: [char; 5] = ['❯', '›', '>', '▶', '→'];

/// (cursor here, the rest of the line without it).
fn cursor_of(line: &str) -> (bool, &str) {
    let t = screen_line(line);
    match t.chars().next() {
        Some(c) if CURSORS.contains(&c) => (true, t[c.len_utf8()..].trim_start()),
        _ => (false, t),
    }
}

/// `❯ 1. Yes` → (cursor, "1", "Yes"); `2) No` → (false, "2", "No");
/// `> [ ] 1. Yes` → (true, "1", "[ ] Yes") so AGY prefix-checkbox numbered menus parse too.
fn option_line(line: &str) -> Option<(bool, String, String)> {
    let (cursor, rest) = cursor_of(line);
    let (prefix_box, after_box) = checkbox_prefix(rest);
    let digits: String = after_box.chars().take_while(char::is_ascii_digit).collect();
    if digits.is_empty() || digits.len() > 2 {
        return None;
    }
    let after = &after_box[digits.len()..];
    let label = after.strip_prefix('.').or_else(|| after.strip_prefix(')'))?;
    if !label.starts_with(' ') || label.trim().is_empty() {
        return None;
    }
    let full = match prefix_box {
        Some(mark) => format!("{mark} {}", label.trim()),
        None => label.trim().to_owned(),
    };
    Some((cursor, digits, full))
}

/// The unnumbered row that closes a multiple choice, with or without the cursor.
fn submit_line(line: &str) -> Option<(bool, String)> {
    let (cursor, rest) = cursor_of(line);
    let word = rest.trim();
    let known = [
        "Submit",
        "Submit answers",
        "Next",
        "Done",
        "Confirm",
        "Confirmar",
        "Enviar",
        "Siguiente",
        "Continue",
        "Continuar",
        "Skip",
        "Omitir",
    ]
    .iter()
    .any(|w| word.eq_ignore_ascii_case(w));
    known.then(|| (cursor, word.to_owned()))
}

fn is_rule(line: &str) -> bool {
    let t = line.trim();
    t.chars().any(|c| matches!(c, '─' | '━' | '═' | '-' | '▔'))
        && t.chars().all(|c| matches!(c, '─' | '━' | '═' | '▔' | '╭' | '╮' | '╰' | '╯' | '┌' | '┐' | '└' | '┘' | '-' | '│' | ' '))
}

/// Lines under a menu that are not its hints (a status line, a prompt) before it
/// stops counting as open.
const MAX_BELOW: usize = 2;

/// `Enter to select · Tab/Arrow keys to navigate · Esc to cancel` and the like.
fn hint_line(line: &str) -> bool {
    let t = screen_line(line).to_lowercase();
    [
        "enter to",
        "enter submit",
        "enter confirm",
        "esc to",
        "esc skip",
        "space to",
        "space toggle",
        "to toggle",
        "to navigate",
        "to cancel",
        "to confirm",
        "tab to",
        "shift+tab",
        "ctrl+",
    ]
    .iter()
    .any(|h| t.contains(h))
}

/// `←  ☐ Imágenes  ☒ Extras  ✔ Submit  →`: the question tabs (label, answered);
/// «Submit» is where the answers are sent, not a question.
fn tabs_line(line: &str) -> Option<Vec<(String, bool)>> {
    let t = screen_line(line);
    if let Some(found) = ask_tabs(t) {
        return Some(found);
    }
    if !(t.starts_with('←') && t.ends_with('→')) {
        return None;
    }
    let inner = t.trim_start_matches('←').trim_end_matches('→');
    let mut tabs = Vec::new();
    let mut cur: Option<(String, bool)> = None;
    for c in inner.chars() {
        match c {
            '☐' | '☒' | '✔' | '✓' | '■' | '□' => {
                if let Some((l, d)) = cur.take() {
                    tabs.push((l.trim().to_owned(), d));
                }
                cur = Some((String::new(), c != '☐' && c != '□'));
            }
            c => {
                if let Some((l, _)) = cur.as_mut() {
                    l.push(c);
                }
            }
        }
    }
    if let Some((l, d)) = cur {
        tabs.push((l.trim().to_owned(), d));
    }
    tabs.retain(|(l, _)| !l.eq_ignore_ascii_case("submit"));
    (!tabs.is_empty()).then_some(tabs)
}

/// Claude Code 2.1.3xx: `Ask  Frutas ✔   Color   Submit` (several questions, the
/// answered ones ticked) or `Ask · Lenguajes` (one).
fn ask_tabs(t: &str) -> Option<Vec<(String, bool)>> {
    let rest = t.strip_prefix("Ask")?;
    if t.ends_with('?') {
        return None;
    }
    let rest = if let Some(one) = rest.strip_prefix(" · ") {
        one.to_owned()
    } else if rest.starts_with("  ") {
        rest.to_owned()
    } else {
        return None;
    };
    let tabs: Vec<(String, bool)> = rest
        .split("  ")
        .map(str::trim)
        .filter(|p| !p.is_empty())
        .map(|p| match p.strip_suffix('✔').or_else(|| p.strip_suffix('✓')) {
            Some(label) => (label.trim().to_owned(), true),
            None => (p.to_owned(), false),
        })
        .filter(|(l, _)| !l.eq_ignore_ascii_case("submit"))
        .collect();
    (!tabs.is_empty()).then_some(tabs)
}

/// A line of Claude's quoted question block: `│ text`, open on the right (a boxed
/// dialog closes its lines with `│` too).
fn quoted(line: &str) -> bool {
    let t = line.trim();
    t.starts_with('│') && !t.ends_with('│') && !screen_line(line).is_empty()
}

const CHECKBOX_MARKS: [(&str, bool); 16] = [
    ("[ ]", false),
    ("[✔]", true),
    ("[x]", true),
    ("[X]", true),
    ("[✓]", true),
    ("[*]", true),
    ("[●]", true),
    ("☐", false),
    ("☑", true),
    ("☒", true),
    ("□", false),
    ("■", true),
    ("( )", false),
    ("(●)", true),
    ("(•)", true),
    ("(x)", true),
];

fn checkbox_prefix(text: &str) -> (Option<&'static str>, &str) {
    for (mark, _) in CHECKBOX_MARKS {
        if let Some(rest) = text.strip_prefix(mark) {
            return (Some(mark), rest.trim_start());
        }
    }
    (None, text)
}

/// `[ ] Label` / `[✔] Label` / `☐ Label` / `☑ Label` → (Some(ticked), "Label").
fn checkbox(label: &str) -> (Option<bool>, String) {
    for (mark, on) in CHECKBOX_MARKS {
        if let Some(rest) = label.strip_prefix(mark) {
            return (Some(on), rest.trim().to_owned());
        }
    }
    (None, label.to_owned())
}

fn kind_of(label: &str) -> Kind {
    let l = label.trim().trim_end_matches('.').to_lowercase();
    if [
        "type something",
        "type something else",
        "type your own",
        "other",
        "otra",
        "otro",
        "otra opción",
        "otra respuesta",
        "escribe algo",
        "escribe otra cosa",
        "escribe algo más",
    ]
    .contains(&l.as_str())
    {
        Kind::Free
    } else if l == "chat about this" || l == "hablar de esto" {
        Kind::Chat
    } else {
        Kind::Option
    }
}

/// What the person typed in a «Type something» row: its label once it is not the
/// placeholder any more (Claude Code draws the typed text in its place).
pub fn free_value(row: &Row) -> &str {
    if row.kind == Kind::Free && kind_of(&row.label) != Kind::Free { &row.label } else { "" }
}

/// A line that belongs to the menu but is not a row: a description or a wrapped label
/// (indented), or a rule between rows.
fn inner_line(line: &str) -> bool {
    // `▸ More models` under `/model`'s rows is a row of its own, not a wrapped label.
    if screen_line(line).starts_with('▸') {
        return false;
    }
    let indented = line.starts_with("  ") || line.starts_with('\t') || line.starts_with("│  ");
    !screen_line(line).is_empty() && (indented || is_rule(line))
}

fn row_line(line: &str) -> bool {
    option_line(line).is_some() || submit_line(line).is_some()
}

/// What waits on an agent's screen: a numbered menu (permissions, plans, questions,
/// Codex), else an open Claude Code panel: a list with a cursor (`/theme`, `/config`,
/// the folder trust check), a slider (`/effort`) or, when no row reader fits, the
/// panel as it shows. `None` when nothing waits.
pub fn parse(screen: &str) -> Option<Menu> {
    let Some(mut menu) = numbered(screen) else {
        return opened(screen).or_else(|| bare(screen));
    };
    // A numbered list in a panel the person opened (`/model`): its title asks, the
    // line under it explains, and the rows read as columns. Under a `─` border (what
    // tmux shows) it must not look like the agent asking: a permission ends in «?»,
    // a question menu has tabs or «Type something».
    let asking = menu.question.trim_end().ends_with('?') || !menu.tabs.is_empty() || menu.rows.iter().any(|r| r.kind != Kind::Option);
    if let Some(title) = slash_title(screen, !asking) {
        menu.opened = true;
        if title != menu.question {
            menu.detail = vec![std::mem::replace(&mut menu.question, title)];
        }
        for r in &mut menu.rows {
            r.label = columns(&r.label);
        }
    } else if !asking && codex_picker(screen) {
        // Codex has no border: what sits over the title past a blank line is earlier
        // output (its welcome text, a warning), not the picker's.
        menu.opened = true;
        let lines: Vec<&str> = screen.lines().collect();
        let title = lines.iter().rposition(|l| screen_line(l) == menu.question).unwrap_or(0);
        let from = (0..title).rev().find(|&i| screen_line(lines[i]).is_empty()).map_or(0, |i| i + 1);
        menu.detail = lines[from..title].iter().map(|l| screen_line(l).to_owned()).collect();
    }
    if menu.opened {
        menu.detail.extend(dial(&screen.lines().collect::<Vec<_>>()));
    }
    Some(menu)
}

/// A picker the person opened in Codex (`/model`, its reasoning level, `/permissions`):
/// its key line goes back (`enter select · esc back`), where Claude's cancels.
fn codex_picker(screen: &str) -> bool {
    screen.lines().rev().filter(|l| !l.trim().is_empty()).take(3).any(|l| l.to_lowercase().contains("esc back"))
}

/// What ←/→ change beside a list: Claude's `● High effort ←/→ to adjust` under
/// `/model`, Antigravity's `Effort ◂ ●━━●━━◉──○ ▸` over its levels. One line for the
/// card: the key row's arrows move it.
fn dial(lines: &[&str]) -> Option<String> {
    if let Some(l) = lines.iter().find(|l| l.contains("←/→ to adjust") && !l.contains('·')) {
        let t = screen_line(l).trim_start_matches(['●', '○', '◉', ' ']);
        return Some(t.replace(" ←/→", " · ←/→"));
    }
    let at = lines.iter().position(|l| l.contains('◉') && l.contains(['━', '─']))?;
    let stops: Vec<char> = lines[at].chars().filter(|c| matches!(c, '●' | '◉' | '○')).collect();
    let on = stops.iter().position(|c| *c == '◉')?;
    let levels: Vec<&str> = lines.get(at + 1)?.split_whitespace().collect();
    if levels.len() != stops.len() {
        return None;
    }
    let name = screen_line(lines[at]).split_whitespace().next().filter(|w| w.chars().all(char::is_alphabetic))?;
    Some(format!("{name}: {} · ←/→", levels[on]))
}

/// The title of an open slash-command panel: under a `▔` border, or a `─` one when
/// [`plain`] says the menu does not ask like the agent does.
fn slash_title(screen: &str, plain: bool) -> Option<String> {
    let lines: Vec<&str> = screen.lines().collect();
    let filled: Vec<usize> = (0..lines.len()).filter(|&i| !lines[i].trim().is_empty()).collect();
    let foot = *filled.iter().rev().take(3).find(|&&i| panel_hint(lines[i]))?;
    let top = (0..foot).rev().find(|&i| {
        let t = lines[i].trim();
        t.chars().count() >= 10 && t.chars().all(|c| c == '▔' || (plain && c == '─'))
    })?;
    lines[top + 1..foot].iter().map(|l| screen_line(l)).find(|t| !t.is_empty()).map(columns)
}

/// The last block of rows with a cursor, numbered from 1 (a plain numbered list has
/// no cursor).
fn numbered(screen: &str) -> Option<Menu> {
    let lines: Vec<&str> = screen.lines().collect();
    let last = lines.iter().rposition(|l| row_line(l))?;
    // Walk up over rows, their descriptions and inner rules to the first row.
    let mut first = last;
    let mut i = last;
    while i > 0 {
        i -= 1;
        if row_line(lines[i]) {
            first = i;
        } else if inner_line(lines[i]) {
            // A rule above the first row is the menu's top border.
            if is_rule(lines[i]) && !lines[..i].iter().rev().find(|l| !screen_line(l).is_empty()).is_some_and(|l| row_line(l) || inner_line(l)) {
                break;
            }
        } else {
            break;
        }
    }
    // The last row's own description: indented lines down to a gap or a border.
    let mut end = last;
    while end + 1 < lines.len() && inner_line(lines[end + 1]) && !is_rule(lines[end + 1]) && end - last < 4 {
        end += 1;
    }
    // Output under the menu means it was answered and the screen moved on: nothing
    // waits there any more (only its key hints and borders may follow).
    let below = lines[end + 1..].iter().filter(|l| !screen_line(l).is_empty() && !is_rule(l) && !hint_line(l)).count();
    if below > MAX_BELOW {
        return None;
    }
    let mut rows: Vec<Row> = Vec::new();
    for line in &lines[first..=end] {
        if let Some((cursor, key, label)) = option_line(line) {
            let (checked, label) = checkbox(&label);
            let kind = kind_of(&label);
            rows.push(Row { key, label, desc: Vec::new(), cursor, checked, kind });
        } else if let Some((cursor, label)) = submit_line(line) {
            rows.push(Row { key: String::new(), label, desc: Vec::new(), cursor, checked: None, kind: Kind::Submit });
        } else if !is_rule(line)
            && let Some(prev) = rows.last_mut()
        {
            let more = screen_line(line);
            if !more.is_empty() {
                prev.desc.push(more.to_owned());
            }
        }
    }
    // Claude's question menus put a description under each option; everywhere else
    // (permissions, plans, Codex) an indented line is the label wrapping.
    let footer = lines[end + 1..].iter().take(4).any(|l| {
        let l = l.to_lowercase();
        l.contains("enter to select") || l.contains("to navigate")
    });
    let question_menu = footer || rows.iter().any(|r| r.checked.is_some() || r.kind != Kind::Option);
    if !question_menu {
        for r in &mut rows {
            for more in r.desc.drain(..) {
                r.label.push(' ');
                r.label.push_str(&more);
            }
        }
    }
    // Codex lays a row out in columns (`Switch to x      Fast and affordable…`).
    for r in &mut rows {
        if r.label.contains("  ") {
            r.label = columns(&r.label);
        }
    }
    let numbered: Vec<&Row> = rows.iter().filter(|r| !r.key.is_empty()).collect();
    let in_order = numbered.iter().enumerate().all(|(n, r)| r.key == (n + 1).to_string());
    if numbered.len() < 2 || !in_order || !rows.iter().any(|r| r.cursor) {
        return None;
    }
    // Above the rows: the question (skipping blanks), then its context up to a rule.
    let mut tabs = Vec::new();
    let mut question = String::new();
    let mut paragraph_rest: Option<String> = None;
    let mut at = first;
    while at > 0 {
        at -= 1;
        let t = screen_line(lines[at]);
        if t.is_empty() {
            continue;
        }
        if let Some(found) = tabs_line(lines[at]) {
            tabs = found;
            break;
        }
        if !is_rule(lines[at]) {
            question = t.to_owned();
            // Claude quotes a long question in a `│ ` block that wraps over
            // several lines: all of it is the question.
            while quoted(lines[at]) && at > 0 && quoted(lines[at - 1]) {
                at -= 1;
                question = format!("{} {question}", screen_line(lines[at]));
            }
            // Codex wraps a paragraph whose question comes first («Trust this
            // folder? Codex can read…»): the whole paragraph, cut at its «?».
            if !question.ends_with('?') && !quoted(lines[at]) {
                let col = indent(lines[at]);
                let mut start = at;
                while start > 0 && start + 8 > at {
                    let up = lines[start - 1];
                    if screen_line(up).is_empty() || is_rule(up) || indent(up) != col || tabs_line(up).is_some() {
                        break;
                    }
                    start -= 1;
                }
                if start < at {
                    let paragraph = lines[start..=at].iter().map(|l| screen_line(l)).collect::<Vec<_>>().join(" ");
                    if let Some(q) = paragraph.find('?') {
                        let rest = paragraph[q + 1..].trim().to_owned();
                        question = paragraph[..=q].trim().to_owned();
                        paragraph_rest = Some(rest).filter(|r| !r.is_empty());
                        at = start;
                    }
                }
            }
        }
        break;
    }
    let mut detail: Vec<String> = Vec::new();
    if !question.is_empty() {
        for line in lines[..at].iter().rev() {
            if is_rule(line) || detail.len() >= MAX_DETAIL {
                break;
            }
            if let Some(found) = tabs_line(line) {
                tabs = found;
                break;
            }
            let text = screen_line(line);
            if text.is_empty() && detail.is_empty() {
                continue;
            }
            // Two blank lines in a row: what is above is earlier output, not the
            // question's context (Codex has no border to stop at).
            if text.is_empty() && detail.last().is_some_and(String::is_empty) {
                break;
            }
            detail.push(text.to_owned());
        }
        while detail.last().is_some_and(String::is_empty) {
            detail.pop();
        }
        detail.reverse();
        detail.extend(paragraph_rest);
    }
    // Claude Code's question menus always end their options with «Type something
    // else»; once the person types, the row shows the text instead. The last option
    // of a question menu is that row.
    let review = rows.iter().any(|r| r.label.eq_ignore_ascii_case("submit answers"));
    let hints = lines[end + 1..].iter().take(4).any(|l| {
        let l = l.to_lowercase();
        l.contains("to toggle") || l.contains("to edit in") || l.contains("enter to submit")
    });
    let asking = !tabs.is_empty() || hints || rows.iter().any(|r| r.checked.is_some());
    if asking && !review && !rows.iter().any(|r| r.kind == Kind::Free)
        && let Some(r) = rows.iter_mut().rev().find(|r| r.kind == Kind::Option && !r.key.is_empty())
    {
        r.kind = Kind::Free;
        for more in r.desc.drain(..) {
            r.label.push(' ');
            r.label.push_str(&more);
        }
    }
    // The last tab («Submit») reviews every answer before sending them.
    if review {
        let mut above = Vec::new();
        let mut i = first;
        while i > 0 {
            i -= 1;
            if tabs_line(lines[i]).is_some() || is_rule(lines[i]) {
                break;
            }
            let t = one_line(screen_line(lines[i]));
            if !t.is_empty() {
                above.push(t);
            }
        }
        above.reverse();
        question = "Revisa tus respuestas".to_owned();
        detail = above;
    }
    Some(Menu { question, detail, tabs, rows, across: false, opened: false, panel: Vec::new() })
}

/// Lines a panel may show at most when no row reader fits it.
const MAX_PANEL: usize = 30;
/// Rows of an unnumbered list at most.
const MAX_ROWS: usize = 40;

/// The key line at the foot of a Claude Code panel (`↑/↓ to navigate · Enter to select
/// · Esc to close`). Never the working line (`esc to interrupt`) nor the mode line.
fn panel_hint(line: &str) -> bool {
    let t = screen_line(line).to_lowercase();
    [
        "esc to cancel",
        "esc to close",
        "esc to exit",
        "esc to go back",
        "esc skip",
        "enter to select",
        "enter to confirm",
        "enter to submit",
        "enter to save",
        "space to toggle",
        "space toggle",
        "to navigate",
        "enter confirm",
        "enter submit",
        "↑/↓ navigate",
    ]
    .iter()
    .any(|h| t.contains(h))
}

/// Columns of a line as a terminal counts them (box drawing and arrows are one each).
fn indent(line: &str) -> usize {
    line.chars().take_while(|c| *c == ' ').count()
}

/// `Auto-compact          on` → `Auto-compact · on`: the columns of a row, joined.
fn columns(text: &str) -> String {
    text.split("  ").map(str::trim).filter(|p| !p.is_empty()).collect::<Vec<_>>().join(" · ")
}

/// An open Claude Code panel: its top border, its body and the key line at its foot
/// (one of the last three lines with text).
fn opened(screen: &str) -> Option<Menu> {
    let lines: Vec<&str> = screen.lines().map(str::trim_end).collect();
    let filled: Vec<usize> = (0..lines.len()).filter(|&i| !lines[i].trim().is_empty()).collect();
    let foot = *filled.iter().rev().take(3).find(|&&i| panel_hint(lines[i]))?;
    // An indented rule is an underline (Antigravity's search field), not the border.
    let top = (0..foot).rev().find(|&i| {
        let t = lines[i].trim();
        indent(lines[i]) < 4 && t.chars().count() >= 10 && t.chars().all(|c| matches!(c, '─' | '━' | '▔'))
    })?;
    let body = &lines[top + 1..foot];
    // Antigravity's input box while it works (`>` between two rules over «esc to
    // cancel») is not a panel: nothing in it but the prompt.
    let prompt_only = |l: &&str| {
        let t = screen_line(l);
        t.is_empty() || is_rule(l) || t.chars().all(|c| CURSORS.contains(&c) || c == ' ')
    };
    if body.iter().all(prompt_only) {
        return None;
    }
    let title = body.iter().map(|l| screen_line(l)).find(|t| !t.is_empty()).unwrap_or("").to_owned();
    let title = columns(&title);
    let mut menu = slider(body).or_else(|| listed(body)).unwrap_or_else(|| {
        let mut panel: Vec<String> = body.iter().map(|l| (*l).to_owned()).collect();
        while panel.first().is_some_and(|l| l.trim().is_empty()) {
            panel.remove(0);
        }
        while panel.last().is_some_and(|l| l.trim().is_empty()) {
            panel.pop();
        }
        // Common indent off, so the narrow phone keeps the columns.
        let cut = panel.iter().filter(|l| !l.trim().is_empty()).map(|l| indent(l)).min().unwrap_or(0);
        let mut panel: Vec<String> = panel.iter().map(|l| l.chars().skip(cut).collect()).take(MAX_PANEL).collect();
        panel.push(screen_line(lines[foot]).to_owned());
        Menu { question: String::new(), detail: Vec::new(), tabs: Vec::new(), rows: Vec::new(), across: false, opened: true, panel }
    });
    if menu.question.is_empty() {
        menu.question = title;
    }
    menu.opened = true;
    if !menu.rows.is_empty() && !menu.across {
        menu.detail.extend(dial(body));
    }
    Some(menu)
}

/// A list with one cursor and no numbers (`/theme`, `/config`, the folder trust check):
/// the rows are the lines beside the cursor's, indented past its `❯` column and no
/// deeper than its text (two more for the `✔` of the current one: `❯   Auto` sits over
/// `✔ Dark mode`). Two cursors (`/memory` groups) are not a list.
fn listed(body: &[&str]) -> Option<Menu> {
    let cursors: Vec<usize> = (0..body.len()).filter(|&i| cursor_of(body[i]).0 && !cursor_of(body[i]).1.trim().is_empty()).collect();
    let [at] = cursors.as_slice() else { return None };
    let at = *at;
    let mark = body[at].chars().position(|c| CURSORS.contains(&c))?;
    let column = mark + 1 + body[at].chars().skip(mark + 1).take_while(|c| *c == ' ').count();
    let sibling = |l: &str| !l.trim().is_empty() && !is_rule(l) && (mark + 2..=column + 2).contains(&indent(l)) && !l.trim_start().starts_with(['╭', '│', '╰', '↓', '↑']);
    let mut first = at;
    while first > 0 && sibling(body[first - 1]) {
        first -= 1;
    }
    let mut last = at;
    while last + 1 < body.len() && sibling(body[last + 1]) && last - first + 1 < MAX_ROWS {
        last += 1;
    }
    if last == first {
        return None;
    }
    let rows: Vec<Row> = (first..=last)
        .enumerate()
        .map(|(n, i)| {
            let text = if i == at { cursor_of(body[i]).1 } else { body[i].trim() };
            let (checked, stripped) = checkbox(text);
            let label = match stripped.strip_prefix('✔') {
                Some(rest) => format!("{} ✔", columns(rest)),
                None => columns(&stripped),
            };
            let is_submit = checked.is_none() && submit_line(body[i]).is_some();
            let kind = if is_submit { Kind::Submit } else { kind_of(&label) };
            let key = if is_submit { String::new() } else { (n + 1).to_string() };
            Row { key, label, desc: Vec::new(), cursor: i == at, checked, kind }
        })
        .collect();
    // Above the rows: the panel's title, then what it explains (not a search box).
    let above: Vec<String> = body[..first]
        .iter()
        .filter(|l| !l.trim_start().starts_with(['╭', '│', '╰']) && !is_rule(l))
        .map(|l| columns(screen_line(l)))
        .filter(|t| !t.is_empty() && !t.eq_ignore_ascii_case("search:"))
        .collect();
    let question = above.first().cloned().unwrap_or_default();
    let detail = above.iter().skip(1).take(MAX_DETAIL).cloned().collect();
    Some(Menu { question, detail, tabs: Vec::new(), rows, across: false, opened: true, panel: Vec::new() })
}

/// A list with no border (Antigravity's folder trust check): the `>` row and its
/// siblings right above the key line (`↑/↓ Navigate · enter Confirm`). The question
/// is the line above that ends in «?»; what sits between explains it.
fn bare(screen: &str) -> Option<Menu> {
    let lines: Vec<&str> = screen.lines().map(str::trim_end).collect();
    let filled: Vec<usize> = (0..lines.len()).filter(|&i| !lines[i].trim().is_empty()).collect();
    let foot = *filled.iter().rev().take(3).find(|&&i| panel_hint(lines[i]))?;
    let from = foot.saturating_sub(16);
    let from = (from..foot).rev().find(|&i| is_rule(lines[i])).map_or(from, |i| i + 1);
    let body = &lines[from..foot];
    let mut menu = listed(body)?;
    // The first row: the cursor's line or a sibling above it with the first label.
    let label = menu.rows.first().map(|r| r.label.clone()).unwrap_or_default();
    let first = from + body.iter().position(|l| cursor_of(l).0 || (!label.is_empty() && screen_line(l) == label))?;
    let above: Vec<String> = lines[from..first].iter().map(|l| screen_line(l).to_owned()).filter(|t| !t.is_empty()).collect();
    match above.iter().rposition(|t| t.ends_with('?')) {
        Some(q) => {
            menu.question = above[q].clone();
            menu.detail = above[q + 1..].iter().take(MAX_DETAIL).cloned().collect();
        }
        None => {
            menu.question = above.last().cloned().unwrap_or_default();
            menu.detail = Vec::new();
        }
    }
    // The agent asks: not a panel the person opened.
    menu.opened = false;
    Some(menu)
}

/// A slider (`/effort`): a bar with `▲` over a line of levels; the level under the
/// mark is the cursor, ←/→ move it.
fn slider(body: &[&str]) -> Option<Menu> {
    let bar = body.iter().position(|l| l.contains('▲') && l.contains('─'))?;
    let line: Vec<char> = body[bar].chars().collect();
    let mark = line.iter().position(|c| *c == '▲')?;
    let start = line.iter().position(|c| matches!(c, '─' | '▲'))?;
    let end = line.iter().rposition(|c| matches!(c, '─' | '▲'))?;
    let scale: Vec<char> = body.get(bar + 1)?.chars().collect();
    let mut words: Vec<(usize, String)> = Vec::new();
    // Beside the bar: another setting of the panel (`Ultracode  off` over `Tab to toggle`).
    let mut beside: Vec<String> = Some(columns(&line[end + 1..].iter().collect::<String>())).filter(|t| !t.is_empty()).into_iter().collect();
    let mut i = 0;
    while i < scale.len() {
        if scale[i] == ' ' {
            i += 1;
            continue;
        }
        let from = i;
        while i < scale.len() && scale[i] != ' ' {
            i += 1;
        }
        let center = (from + i) / 2;
        if center + 3 >= start && center <= end + 3 {
            words.push((center, scale[from..i].iter().collect()));
        } else if from > end {
            let rest: String = scale[from..].iter().collect();
            beside.push(columns(&rest));
            break;
        }
    }
    if words.len() < 2 {
        return None;
    }
    let on = words.iter().enumerate().min_by_key(|(_, (c, _))| c.abs_diff(mark)).map(|(n, _)| n)?;
    let rows = words
        .into_iter()
        .enumerate()
        .map(|(n, (_, label))| Row { key: (n + 1).to_string(), label, desc: Vec::new(), cursor: n == on, checked: None, kind: Kind::Option })
        .collect();
    let question = body[..bar].iter().map(|l| screen_line(l)).find(|t| !t.is_empty()).unwrap_or("").to_owned();
    let detail = Some(beside.join(" · ")).filter(|t| !t.is_empty()).into_iter().collect();
    Some(Menu { question, detail, tabs: Vec::new(), rows, across: true, opened: true, panel: Vec::new() })
}

/// Identity of a menu: what it asks and offers, not where the cursor is nor what is
/// ticked (toggling a checkbox keeps it the same menu). FNV-1a, hex.
pub fn signature(m: &Menu) -> String {
    let mut text = m.question.clone();
    for r in &m.rows {
        text.push('\u{1}');
        text.push_str(&r.key);
        text.push(':');
        text.push_str(if r.kind == Kind::Free { "free" } else { &r.label });
    }
    for l in &m.panel {
        text.push('\u{2}');
        text.push_str(l);
    }
    let mut h: u64 = 0xcbf2_9ce4_8422_2325;
    for b in text.bytes() {
        h ^= u64::from(b);
        h = h.wrapping_mul(0x0100_0000_01b3);
    }
    format!("{h:016x}")
}

/// The menu as the clients draw it (`ask` of `/chat/transcript`).
/// When a multiple-choice menu (e.g. AGY `ask_question` with `space to toggle · enter to confirm`)
/// has checkboxes but no explicit `Submit` row, appends a virtual `Submit` button at index
/// `m.rows.len()` so every client (APK, Web, Desktop) can submit with one tap.
pub fn to_json(m: &Menu) -> Value {
    let mut options: Vec<Value> = m
        .rows
        .iter()
        .map(|r| {
            json!({
                "key": r.key,
                "label": r.label,
                "desc": r.desc,
                "on": r.cursor,
                "checked": r.checked,
                "kind": r.kind.name(),
                "value": free_value(r),
            })
        })
        .collect();
    if m.multi() && !m.rows.iter().any(|r| r.kind == Kind::Submit) {
        options.push(json!({
            "key": "",
            "label": "Enviar",
            "desc": [],
            "on": false,
            "checked": Value::Null,
            "kind": Kind::Submit.name(),
            "value": "",
        }));
    }
    json!({
        "question": m.question,
        "detail": m.detail,
        "tabs": m.tabs.iter().map(|(l, d)| json!({"label": l, "done": d})).collect::<Vec<_>>(),
        "multi": m.multi(),
        "sig": signature(m),
        "opened": m.opened,
        "across": m.across,
        "panel": m.panel,
        "options": options,
    })
}

/// The keys that answer [`m`] with row [`row`]: ↑/↓ from the cursor to it, then
/// Enter (the free text is typed in between).
pub fn moves(m: &Menu, row: usize) -> Option<Vec<&'static str>> {
    let cursor = m.cursor()?;
    if row >= m.rows.len() {
        return None;
    }
    let key = match (m.across, row > cursor) {
        (true, true) => "Right",
        (true, false) => "Left",
        (false, true) => "Down",
        (false, false) => "Up",
    };
    Some(std::iter::repeat_n(key, row.abs_diff(cursor)).collect())
}

fn error(status: StatusCode, message: &str) -> Answer {
    reply(status, &json!({"ok": false, "error": message}))
}

/// Moves the cursor of [`menu`] (read from [`pane`] just now) to [`row`] and, on a
/// «Type something» row with [`text`], replaces what is typed there with it. Enter
/// goes last when [`enter`]: it picks the row, or ticks it and moves on in a
/// multiple choice. The caller holds the pane's typing lock.
async fn drive(tmux: &super::tmux::Tmux, pane: &str, menu: &Menu, row: usize, text: Option<&str>, enter: bool) -> Result<(), &'static str> {
    let Some(mut keys) = moves(menu, row) else {
        return Err("Esa opción ya no está; no respondí");
    };
    let wanted = menu.rows[row].label.clone();
    let free = menu.rows[row].kind == Kind::Free;
    // A panel's cursor may skip a line read as a row (a note in `/config`): the
    // screen is read again after each move and Enter goes only on the chosen row.
    for _ in 0..4 {
        if keys.is_empty() {
            break;
        }
        let mut args = vec!["send-keys", "-t", pane];
        args.extend(std::mem::take(&mut keys));
        if !tmux.run(&args).await.is_ok_and(|o| o.ok) {
            return Err("tmux no pudo mover la selección");
        }
        tokio::time::sleep(Duration::from_millis(120)).await;
        if !menu.opened {
            break;
        }
        let now = tmux.run(&["capture-pane", "-p", "-t", pane]).await.map_err(|_| "No pude leer el pane")?;
        let Some(seen) = parse(&now.stdout) else {
            return Err("El menú se cerró; no respondí");
        };
        let Some(target) = seen.rows.iter().position(|r| r.label == wanted) else {
            return Err("Esa opción ya no se ve; no respondí");
        };
        keys = moves(&seen, target).unwrap_or_default();
    }
    if !keys.is_empty() {
        return Err("No pude llevar el cursor a esa opción; no respondí");
    }
    if free && let Some(t) = text {
        // What was typed before goes first: the caret may sit anywhere in it.
        if !free_value(&menu.rows[row]).is_empty() {
            if !tmux.run(&["send-keys", "-t", pane, "End", "C-u"]).await.is_ok_and(|o| o.ok) {
                return Err("tmux no pudo borrar el texto anterior");
            }
            tokio::time::sleep(Duration::from_millis(60)).await;
        }
        if !t.is_empty() {
            if !tmux.run(&["send-keys", "-t", pane, "-l", t]).await.is_ok_and(|o| o.ok) {
                return Err("tmux no pudo escribir el texto");
            }
            tokio::time::sleep(Duration::from_millis(120)).await;
        }
    }
    // Multiple-choice checkbox rows (AGY & Claude Code `space to toggle`) toggle with Space;
    // Submit rows, single-choice options, and free-text entries confirm with Enter.
    let confirm_key = if menu.rows[row].checked.is_some() && menu.rows[row].kind == Kind::Option {
        "Space"
    } else {
        "Enter"
    };
    if enter && !tmux.run(&["send-keys", "-t", pane, confirm_key]).await.is_ok_and(|o| o.ok) {
        return Err("tmux no pudo confirmar");
    }
    Ok(())
}

/// One line for «Type something»: newlines would press Enter in the menu.
fn one_line(text: &str) -> String {
    text.split_whitespace().collect::<Vec<_>>().join(" ")
}

/// A question the agent asks with a «Type something» row, open in [`screen`]: the
/// menu and that row. Permissions and panels the person opened have none.
pub fn free_row(screen: &str) -> Option<(Menu, usize)> {
    let menu = parse(screen)?;
    if menu.opened {
        return None;
    }
    let row = menu.rows.iter().position(|r| r.kind == Kind::Free)?;
    Some((menu, row))
}

/// Text sent to [`pane`] while it shows a question with a «Type something» row
/// ([`free_row`]): it answers on that row, as typing into the terminal does, and
/// Enter confirms it. The caller holds the pane's typing lock.
pub async fn answer_free(tmux: &super::tmux::Tmux, pane: &str, text: &str) -> Result<(), &'static str> {
    let screen = tmux.run(&["capture-pane", "-p", "-t", pane]).await.map_err(|_| "No pude leer el pane")?;
    let Some((menu, row)) = free_row(&screen.stdout) else {
        return Err("Ya no hay una pregunta abierta");
    };
    let text = one_line(text);
    drive(tmux, pane, &menu, row, Some(&text), true).await
}

/// POST `/chat/answer` `{session, pane, sig, row, text?, fill?}`. With `fill` the
/// text only fills the «Type something» row (no Enter): the terminal shows it as
/// it is written on the card.
pub async fn answer(native: &Arc<Native>, request: &Request) -> Answer {
    let Some(body) = request.data.as_ref().and_then(Value::as_object) else {
        return error(StatusCode::BAD_REQUEST, "Se esperaba {session, pane, sig, row}");
    };
    let session = body.get("session").and_then(Value::as_str).unwrap_or("");
    let pane = body.get("pane").and_then(Value::as_str).unwrap_or("");
    let sig = body.get("sig").and_then(Value::as_str).unwrap_or("");
    let Some(row) = body.get("row").and_then(Value::as_u64).and_then(|r| usize::try_from(r).ok()) else {
        return error(StatusCode::BAD_REQUEST, "Falta la opción");
    };
    let fill = body.get("fill").and_then(Value::as_bool).unwrap_or(false);
    let raw = body.get("text").and_then(Value::as_str);
    if raw.is_some_and(|t| t.chars().count() > MAX_TEXT || t.chars().any(|c| c.is_control() && c != '\n')) {
        return error(StatusCode::BAD_REQUEST, "Texto no válido");
    }
    let text = raw.map(one_line);
    // Without `fill` an empty text is no text; filling with nothing clears the row.
    let text = if fill { Some(text.unwrap_or_default()) } else { text.filter(|t| !t.is_empty()) };
    if session.is_empty() || sig.is_empty() || super::py::is_pane(pane) != Some(true) {
        return error(StatusCode::BAD_REQUEST, "Sesión o pane inválidos");
    }
    let pt = match target::post_target(native, "/chat/answer", &json!({"session": session, "pane": pane})).await {
        Ok(pt) => pt,
        Err(Ok(_)) => return error(StatusCode::BAD_REQUEST, "Sesión inválida"),
        Err(Err(fault)) => return Err(fault),
    };
    if pt.pane != pane {
        return error(StatusCode::NOT_FOUND, "Ese pane ya no existe");
    }
    let tmux = &native.options().tmux;
    if !native.typing.locks.acquire(pane) {
        return error(StatusCode::CONFLICT, "Se está escribiendo en ese pane; vuelve a intentarlo");
    }
    let result = async {
        // A phone swipe may have left tmux's history open: keys would scroll it.
        if let Ok(m) = tmux.run(&["display-message", "-p", "-t", pane, "#{pane_in_mode}"]).await
            && m.ok
            && m.stdout.trim() == "1"
        {
            let _ = tmux.run(&["send-keys", "-X", "-t", pane, "cancel"]).await;
        }
        let screen = tmux.run(&["capture-pane", "-p", "-t", pane]).await.map_err(|_| "No pude leer el pane")?;
        let Some(menu) = parse(&screen.stdout) else {
            return Err("Ya no hay una pregunta abierta; no respondí");
        };
        if signature(&menu) != sig {
            return Err("La pregunta cambió; no respondí");
        }
        // Synthetic Submit row appended by `to_json` for multi-select menus without a Submit row
        // (e.g. AGY `space to toggle · enter to confirm`): confirm directly with Enter.
        let virtual_submit =
            row == menu.rows.len() && menu.multi() && !menu.rows.iter().any(|r| r.kind == Kind::Submit);
        if virtual_submit {
            if !tmux.run(&["send-keys", "-t", pane, "Enter"]).await.is_ok_and(|o| o.ok) {
                return Err("tmux no pudo confirmar");
            }
            return Ok(());
        }
        if row >= menu.rows.len() {
            return Err("Esa opción ya no está; no respondí");
        }
        let free = menu.rows[row].kind == Kind::Free;
        if text.is_some() && !free {
            return Err("Esa opción no lleva texto");
        }
        // «Type something» with nothing typed, here or before: nothing to send.
        if free && !fill && text.is_none() && free_value(&menu.rows[row]).is_empty() {
            return Err("Escribe tu respuesta primero");
        }
        if fill && !free {
            return Err("Esa opción no lleva texto");
        }
        drive(tmux, pane, &menu, row, text.as_deref(), !fill).await
    }
    .await;
    native.typing.locks.release(pane);
    match result {
        Ok(()) => reply(StatusCode::OK, &json!({"ok": true})),
        Err(why) => error(StatusCode::CONFLICT, why),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Antigravity's folder trust check: no border, `>` cursor, its own key line.
    const AGY_TRUST: &str = "\
Accessing workspace:
/tmp/demo/prueba

Do you trust the contents of this project?
Antigravity CLI requires permission to read, edit, and execute files here.

> Yes, I trust this folder
  No, exit

  ↑/↓ Navigate · enter Confirm
                                                  auto · Gemini 3.8 Flash · high
";

    /// Codex's folder trust check: the question opens a wrapped paragraph.
    const CODEX_TRUST: &str = "\
  Folder access
  /tmp/demo/prueba

  Trust this folder? Codex can read, edit, and run files here, subject to your
  permission settings. Folder settings can run code automatically, even
  without a model request. Continue only if you trust these files. Your trust
  decision will be saved.

› 1. Trust and continue
  2. Back to Agent Command Center

  enter continue · esc back
";

    #[test]
    fn antigravity_working_input_box_is_not_a_menu() {
        let screen = "● Ran (find . -maxdepth 1 -type f | wc -l) (ctrl+o to expand)\n⣽  Initial evaluation reveals a single visible file...\n└ Tip: View and review artifacts with /artifact.\n────────────────────────────────────────\n>\n────────────────────────────────────────\nesc to cancel                                     auto · Gemini 3.8 Flash · high\n";
        assert!(parse(screen).is_none());
    }

    #[test]
    fn codex_rate_limit_menu_keeps_only_its_own_context() {
        let screen = "› Responde en una línea: ¿cuántos archivos hay en esta carpeta? Usa una\n  herramienta para contarlos.\n\n\n■ The 'gpt-6.1-sol' model is not supported when using Codex with a ChatGPT\naccount.\n\n\n  Approaching rate limits\n  Switch to gpt-6-luna for lower credit usage?\n\n› 1. Switch to gpt-6-luna                   Fast and affordable model for easier\n                                            tasks.\n  2. Keep current model\n  3. Keep current model (never show again)  Hide future rate limit reminders\n                                            about switching models\n\n  enter select · esc back\n";
        let m = parse(screen).expect("codex menu");
        assert_eq!(m.question, "Switch to gpt-6-luna for lower credit usage?");
        assert_eq!(m.detail, vec!["Approaching rate limits"]);
        assert_eq!(m.rows[0].label, "Switch to gpt-6-luna · Fast and affordable model for easier tasks.");
        assert_eq!(m.rows[1].label, "Keep current model");
    }

    #[test]
    fn antigravity_asks_with_a_bare_list() {
        let m = parse(AGY_TRUST).expect("agy trust");
        assert_eq!(m.question, "Do you trust the contents of this project?");
        assert_eq!(m.detail, vec!["Antigravity CLI requires permission to read, edit, and execute files here."]);
        let labels: Vec<&str> = m.rows.iter().map(|r| r.label.as_str()).collect();
        assert_eq!(labels, vec!["Yes, I trust this folder", "No, exit"]);
        assert!(m.rows[0].cursor && !m.opened);
        assert_eq!(moves(&m, 1), Some(vec!["Down"]));
    }

    #[test]
    fn codex_question_is_the_start_of_its_paragraph() {
        let m = parse(CODEX_TRUST).expect("codex trust");
        assert_eq!(m.question, "Trust this folder?");
        assert!(m.detail.last().is_some_and(|d| d.starts_with("Codex can read, edit, and run files here") && d.ends_with("decision will be saved.")), "{:?}", m.detail);
        assert_eq!(m.rows.len(), 2);
    }

    /// Claude Code's question menu, as tmux captured it (two questions, the first).
    const QUESTION: &str = "\
● Bash(echo listo)
  ⎿  listo
────────────────────────────────────────────────────────────
←  ☐ Imágenes  ☐ Extras  ✔ Submit  →

│ ¿Qué imágenes debe mostrar el chat?

❯ 1. Solo dentro del proyecto
     Archivos de imagen dentro de la carpeta de la sesión.
  2. Cualquier ruta de imagen
     Cualquier archivo .png que el agente nombre,
     esté donde esté.
  3. Solo imágenes de internet
     Solo enlaces http(s).
  4. Type something.
────────────────────────────────────────────────────────────
  5. Chat about this

Enter to select · Tab/Arrow keys to navigate · Esc to cancel
";

    /// Its multiple choice, cursor on «Submit».
    const MULTI: &str = "\
←  ☒ Imágenes  ☐ Extras  ✔ Submit  →

¿Qué más quieres que se pinte?

  1. [✔] Diagramas Mermaid
         Bloques mermaid dibujados.
  2. [ ] Videos y GIFs
         Archivos reproducibles.
  3. [ ] Type something
❯    Submit
────────────────────────────────────────────────────────────
  4. Chat about this

Enter to select · Tab/Arrow keys to navigate · Esc to cancel
";

    /// Claude Code's slash panels and its folder check, as tmux captured them.
    const TRUST: &str = "\
────────────────────────────────────────
 Accessing workspace:

 /srv/proyecto

 Quick safety check: Is this a project you created or one you trust?

 Claude Code'll be able to read, edit, and execute files here.

 Security guide

 ❯ No, exit
   Yes, I trust this folder

 Enter to confirm · Esc to cancel
";
    const THEME: &str = "\
▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔
  Theme

  Choose the text style that looks best with your terminal

      Auto (match terminal)
  ❯ ✔ Dark mode
      Light mode
      Dark mode (colorblind-friendly)

  ╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌
   1  function greet() {
   3  }
  ╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌
   Syntax theme: Monokai Extended (ctrl+t to disable)

  Enter to select · Esc to cancel
";
    const CONFIG: &str = "\
▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔
  Settings  Status   Config   Usage   Stats

  ╭──────────────────────────────╮
  │ ⌕ Search settings…           │
  ╰──────────────────────────────╯

  ❯ Auto-compact                                on
    Idle compaction                             on
    Thinking can't be turned off for Fable 5.2
    Prompt suggestions                          on
    ↓ 19 more

  ↓ to navigate · ↑ to switch tabs · Esc to go back
";
    const EFFORT: &str = "\
▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔
  Effort

                   Faster                             Smarter
                   ────────────────────▲─────────────────────      Ultracode  off
                   low     medium     high     xhigh      max      Tab to toggle

  ←/→ to adjust · s to use this session only · Enter to save · Esc to cancel
";
    const MODEL: &str = "\
▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔
  Select model
  Your pick is the default for new sessions. For other models, use --model.

    1.  Default (recommended)  Opus 5.5 · Best for everyday, complex tasks
    2.  Opus 5.5               For complex work and everyday tasks
  ❯ 3.  Fable 5.2 ✔            For your toughest challenges
    4.  Haiku 5.5              Fastest for quick answers
    ▸   More models

  ● High effort ←/→ to adjust

  s to use this session only · Enter to save · Esc to cancel
";
    const MEMORY: &str = "\
▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔
  Memory

  ❯ Auto-memory  on

  ❯ User instructions      Saved in ~/.claude/CLAUDE.md
    Project instructions   Saved in ./CLAUDE.md
    Open auto-memory folder

  ↑/↓ to navigate · Enter to select · Esc to close
";
    /// The prompt box with nothing open, and an agent at work.
    const IDLE: &str = "\
────────────────────────────────────────
❯ 
────────────────────────────────────────
  ⏵⏵ auto mode on (shift+tab to cycle)
";
    const WORKING: &str = "\
✻ Pensando… (12s · esc to interrupt)
────────────────────────────────────────
❯ 
────────────────────────────────────────
  ⏵⏵ auto mode on (shift+tab to cycle)
";

    fn labels(m: &Menu) -> Vec<&str> {
        m.rows.iter().map(|r| r.label.as_str()).collect()
    }

    #[test]
    fn an_unnumbered_list_with_one_cursor_is_a_menu() {
        let m = parse(TRUST).expect("trust check");
        assert_eq!(labels(&m), ["No, exit", "Yes, I trust this folder"]);
        assert_eq!(m.question, "Accessing workspace:");
        assert!(m.detail.iter().any(|d| d.starts_with("Quick safety check")));
        assert_eq!((m.cursor(), m.opened, m.across), (Some(0), true, false));
        assert_eq!(moves(&m, 1), Some(vec!["Down"]));

        let m = parse(THEME).expect("theme");
        assert_eq!(m.question, "Theme");
        assert_eq!(labels(&m), ["Auto (match terminal)", "Dark mode ✔", "Light mode", "Dark mode (colorblind-friendly)"]);
        assert_eq!(moves(&m, 0), Some(vec!["Up"]));
        // The cursor on another row pushes its text right of the `✔` row's.
        let moved = THEME.replace("      Auto (match terminal)\n  ❯ ✔ Dark mode", "  ❯   Auto (match terminal)\n    ✔ Dark mode");
        let m = parse(&moved).expect("theme, cursor moved");
        assert_eq!(labels(&m), ["Auto (match terminal)", "Dark mode ✔", "Light mode", "Dark mode (colorblind-friendly)"]);
        assert_eq!(m.cursor(), Some(0));
    }

    #[test]
    fn settings_read_as_name_and_value_without_the_search_box_or_the_more_line() {
        let m = parse(CONFIG).expect("config");
        assert_eq!(m.rows[0].label, "Auto-compact · on");
        assert_eq!(m.rows.len(), 4, "{:?}", labels(&m));
        assert!(m.rows.iter().all(|r| !r.label.contains("more") && !r.label.contains('⌕')));
        assert_eq!(m.question, "Settings · Status · Config · Usage · Stats");
    }

    #[test]
    fn the_effort_slider_is_a_row_per_level_moved_across() {
        let m = parse(EFFORT).expect("effort");
        assert_eq!(m.question, "Effort");
        assert_eq!(labels(&m), ["low", "medium", "high", "xhigh", "max"]);
        assert_eq!((m.cursor(), m.across), (Some(2), true));
        assert_eq!(moves(&m, 4), Some(vec!["Right", "Right"]));
        assert_eq!(moves(&m, 0), Some(vec!["Left", "Left"]));
    }

    #[test]
    fn the_model_picker_takes_its_title_and_keeps_more_models_apart() {
        let m = parse(MODEL).expect("model");
        assert_eq!(m.question, "Select model");
        assert!(m.detail[0].starts_with("Your pick is the default"));
        assert_eq!(m.rows.len(), 4);
        assert_eq!(m.rows[2].label, "Fable 5.2 ✔ · For your toughest challenges");
        assert_eq!(m.rows[3].label, "Haiku 5.5 · Fastest for quick answers");
        assert!(m.opened && m.cursor() == Some(2));
        // tmux shows the border as `─`: still the picker.
        let m = parse(&MODEL.replace('▔', "─")).expect("model under ─");
        assert_eq!((m.question.as_str(), m.opened), ("Select model", true));
        // A permission under the same border stays the agent asking.
        let perm = "────────────────────\n Bash command\n\n   rm -rf build\n\n Do you want to proceed?\n ❯ 1. Yes\n   2. No\n\n Esc to cancel";
        let m = parse(perm).expect("permission");
        assert_eq!((m.question.as_str(), m.opened), ("Do you want to proceed?", false));
    }

    /// Codex 0.172 `/model` (no border; its welcome text and a warning sit above).
    const CODEX_MODEL: &str = "\
  /model - choose what model and reasoning effort to use
  /review - review any changes and find issues

⚠ Heads up, you have less than 5% of your monthly limit left. Run /status for a breakdown.

  Select Model and Effort

› 1. GPT-6-Luna     Fast and affordable model for easier tasks.
  2. GPT-5.6-Terra  Legacy balanced model for agentic coding.
  3. GPT-5.6-Luna   Legacy fast model for simpler tasks.

  enter select · esc back
";
    /// Antigravity 1.5 `/model`: under its input box, a search field, then the effort.
    const AGY_MODEL: &str = "\
────────────────────────────────────────────────────────────
>
────────────────────────────────────────────────────────────
Switch Model

  Search:
          ────────────────────

> Gemini 4 Neon     (current)
  Gemini 4 Carbon
  Claude Opus 5.5

  Effort  ◂      ●━━━━━━━━━━●━━━━━━━━━━◉──────────○      ▸
                low      medium      high       xhigh
            Deeper reasoning for complex problems — slower but stronger

Keyboard: ↑/↓ Navigate  ←/→ Effort  enter Select  esc Go Back
";

    #[test]
    fn a_codex_picker_is_a_panel_without_the_output_above_it() {
        let m = parse(CODEX_MODEL).expect("codex /model");
        assert_eq!((m.question.as_str(), m.opened), ("Select Model and Effort", true));
        assert!(m.detail.is_empty(), "{:?}", m.detail);
        assert_eq!(m.rows[0].label, "GPT-6-Luna · Fast and affordable model for easier tasks.");
        assert_eq!((m.rows.len(), m.cursor()), (3, Some(0)));
        // The reasoning level that follows, with its own key line.
        let level = "  Select Reasoning Level for GPT-6-Luna\n\n  1. Low     Fast responses\n› 2. Medium  Everyday tasks\n\n  enter default · s session · esc back\n";
        let m = parse(&format!("• earlier output\n\n{level}")).expect("codex level");
        assert_eq!((m.question.as_str(), m.opened, m.cursor()), ("Select Reasoning Level for GPT-6-Luna", true, Some(1)));
        assert!(m.detail.is_empty(), "{:?}", m.detail);
    }

    #[test]
    fn antigravity_model_picker_keeps_its_title_and_says_the_effort() {
        let m = parse(AGY_MODEL).expect("agy /model");
        assert_eq!((m.question.as_str(), m.opened), ("Switch Model", true));
        assert_eq!(labels(&m), ["Gemini 4 Neon · (current)", "Gemini 4 Carbon", "Claude Opus 5.5"]);
        assert_eq!(m.detail, vec!["Effort: high · ←/→"]);
    }

    #[test]
    fn what_the_arrows_change_beside_a_list_or_a_bar_is_said() {
        let m = parse(MODEL).expect("model");
        assert_eq!(m.detail.last().map(String::as_str), Some("High effort · ←/→ to adjust"));
        let effort = EFFORT.replace("▲──────────────────\n", "▲──────────────────      Ultracode  off\n");
        let m = parse(&effort).expect("effort");
        assert_eq!(m.detail, vec!["Ultracode · off · Tab to toggle"]);
        assert_eq!(labels(&m), ["low", "medium", "high", "xhigh", "max"]);
    }

    #[test]
    fn a_panel_no_reader_fits_is_shown_as_it_is() {
        let m = parse(MEMORY).expect("memory");
        assert!(m.rows.is_empty(), "two cursors: no guessing");
        assert_eq!(m.question, "Memory");
        assert_eq!(m.panel.first().map(String::as_str), Some("Memory"));
        assert!(m.panel.iter().any(|l| l.contains("Project instructions")));
        assert_eq!(m.panel.last().map(String::as_str), Some("↑/↓ to navigate · Enter to select · Esc to close"));
        assert_eq!(moves(&m, 0), None, "nothing to pick: the key row works it");
        let v = to_json(&m);
        assert_eq!((v["opened"].as_bool(), v["panel"].as_array().map(Vec::len)), (Some(true), Some(m.panel.len())));
        // Moving the cursor redraws the panel: another card.
        assert_ne!(signature(&m), signature(&parse(&MEMORY.replace("❯ User", "  User").replace("  Project", "❯ Project")).unwrap()));
    }

    #[test]
    fn the_prompt_box_and_a_working_agent_are_not_panels() {
        assert_eq!(parse(IDLE), None);
        assert_eq!(parse(WORKING), None);
    }

    #[test]
    fn a_question_menu_with_descriptions_a_rule_and_tabs_is_read_whole() {
        let m = parse(QUESTION).expect("menu");
        assert_eq!(m.question, "¿Qué imágenes debe mostrar el chat?");
        assert_eq!(m.tabs, vec![("Imágenes".to_owned(), false), ("Extras".to_owned(), false)]);
        let labels: Vec<&str> = m.rows.iter().map(|r| r.label.as_str()).collect();
        assert_eq!(labels, ["Solo dentro del proyecto", "Cualquier ruta de imagen", "Solo imágenes de internet", "Type something.", "Chat about this"]);
        assert_eq!(m.rows[1].desc, ["Cualquier archivo .png que el agente nombre,", "esté donde esté."]);
        assert_eq!(m.rows[3].kind, Kind::Free);
        assert_eq!(m.rows[4].kind, Kind::Chat);
        assert_eq!(m.cursor(), Some(0));
        assert!(!m.multi());
        assert_eq!(moves(&m, 2).unwrap(), ["Down", "Down"]);
        assert_eq!(moves(&m, 0).unwrap(), Vec::<&str>::new());
        assert!(moves(&m, 9).is_none());
    }

    #[test]
    fn a_long_quoted_question_is_read_whole() {
        let screen = "\
❯ borra lo viejo
────────────────────────────────────────
←  ☐ Borrar  ✔ Submit  →

│ ¿Qué borro del proyecto viejo? Lo que se borra no se puede
│ recuperar. Antes de borrar dejo respaldo; el motor se
│ apagaría.

  1. [ ] Despliegues automáticos
         Quito los workflows que fallan.
  2. [ ] Servidor
         El droplet de la web.
❯    Submit
────────────────────────────────────────
  3. Chat about this

Enter to select · Tab/Arrow keys to navigate · Esc to cancel
";
        let m = parse(screen).expect("menu");
        assert_eq!(
            m.question,
            "¿Qué borro del proyecto viejo? Lo que se borra no se puede recuperar. Antes de borrar dejo respaldo; el motor se apagaría."
        );
        assert!(m.detail.is_empty(), "{:?}", m.detail);
        assert_eq!(m.tabs, vec![("Borrar".to_owned(), false)]);
        // A boxed dialog keeps one line as its question and the rest as context.
        let boxed = "\
╭──────────────────────────────╮
│ Bash command                 │
│   rm -rf build               │
│ Do you want to proceed?      │
│ ❯ 1. Yes                     │
│   2. No                      │
╰──────────────────────────────╯
";
        let m = parse(boxed).expect("boxed");
        assert_eq!(m.question, "Do you want to proceed?");
        assert_eq!(m.detail, vec!["Bash command".to_owned(), "rm -rf build".to_owned()]);
    }

    #[test]
    fn a_menu_the_screen_has_moved_past_is_not_open() {
        let answered = format!("{QUESTION}\n● Listo, solo imágenes de internet.\n  Edité dos archivos.\n  Corrí las pruebas.\n");
        assert_eq!(parse(&answered), None);
        // Its hints, a border and one status line still leave it open.
        let open = format!("{QUESTION}────────\n  ? for shortcuts\n");
        assert!(parse(&open).is_some());
    }

    #[test]
    fn a_multiple_choice_keeps_its_ticks_and_the_submit_row() {
        let m = parse(MULTI).expect("menu");
        assert!(m.multi());
        assert_eq!(m.rows[0].checked, Some(true));
        assert_eq!(m.rows[1].checked, Some(false));
        assert_eq!(m.rows[0].label, "Diagramas Mermaid");
        assert_eq!(m.rows[3].kind, Kind::Submit);
        assert_eq!(m.cursor(), Some(3), "the cursor on the unnumbered row still counts");
        assert_eq!(moves(&m, 1).unwrap(), ["Up", "Up"]);
        // Ticking keeps the same menu: the signature ignores ticks and the cursor.
        let ticked = MULTI.replace("[ ] Videos", "[✔] Videos").replace("❯    Submit", "     Submit").replace("  1. [✔]", "❯ 1. [✔]");
        assert_eq!(signature(&parse(&ticked).unwrap()), signature(&m));
    }

    #[test]
    fn permissions_plans_and_codex_still_read_and_plain_lists_do_not() {
        let perm = "Bash command\n\n  rm -rf build\n\nDo you want to proceed?\n❯ 1. Yes\n  2. Yes, and don't ask again\n  3. No, and tell Claude what to do differently (esc)\n";
        let m = parse(perm).unwrap();
        assert_eq!(m.question, "Do you want to proceed?");
        assert_eq!(m.detail, ["Bash command", "", "rm -rf build"]);
        assert_eq!(m.rows.len(), 3);
        let codex = parse("Allow command?\n› 1. Yes\n  2. No").unwrap();
        assert_eq!(codex.rows[0].label, "Yes");
        assert!(parse("Pasos:\n1. Compilar\n2. Probar\n\n> escribe aquí").is_none(), "no cursor");
        assert!(parse("❯ 2. algo\n  3. otro").is_none(), "not numbered from 1");
        assert!(parse("╭────╮\n│ > hola │\n╰────╯").is_none());
        assert_ne!(signature(&m), signature(&codex));
    }

    #[test]
    fn a_boxed_permission_joins_its_wrapped_labels() {
        let screen = "\
● Voy a subirlo.

╭──────────────────────────────────────────────╮
│ Bash command                                 │
│                                              │
│   git push origin main                       │
│   Push the fix                               │
│                                              │
│ Do you want to proceed?                      │
│ ❯ 1. Yes                                     │
│   2. Yes, and don't ask again for git push   │
│      commands in /srv/demo/repo              │
│   3. No, and tell Claude what to do          │
│   differently (esc)                          │
╰──────────────────────────────────────────────╯
";
        let m = parse(screen).expect("menu");
        assert_eq!(m.question, "Do you want to proceed?");
        assert_eq!(m.detail, ["Bash command", "", "git push origin main", "Push the fix"]);
        let labels: Vec<&str> = m.rows.iter().map(|r| r.label.as_str()).collect();
        assert_eq!(labels, ["Yes", "Yes, and don't ask again for git push commands in /srv/demo/repo", "No, and tell Claude what to do differently (esc)"]);
        assert!(m.rows.iter().all(|r| r.desc.is_empty()));
    }

    #[test]
    fn the_json_carries_what_every_client_draws() {
        let v = to_json(&parse(QUESTION).unwrap());
        assert_eq!(v["options"][0]["on"], true);
        assert_eq!(v["options"][3]["kind"], "free");
        assert_eq!(v["options"][4]["key"], "5");
        assert_eq!(v["options"][1]["desc"][1], "esté donde esté.");
        assert_eq!(v["multi"], false);
        assert!(v["sig"].as_str().is_some_and(|s| s.len() == 16));
    }

    #[test]
    fn agy_multi_select_prompts_parse_checkboxes_other_and_virtual_submit() {
        let agy_numbered = "\
Which platforms do you want? (select all that apply)

> 1. [ ] Linux
  2. [x] macOS
  3. [ ] Windows
  4. [ ] Other

  ↑/↓ Navigate · space to toggle · enter to confirm · esc skip
";
        let m = parse(agy_numbered).expect("agy numbered multi");
        assert!(m.multi());
        assert_eq!(m.rows[0].checked, Some(false));
        assert_eq!(m.rows[1].checked, Some(true));
        assert_eq!(m.rows[3].kind, Kind::Free);
        let j = to_json(&m);
        let opts = j["options"].as_array().unwrap();
        assert_eq!(opts.len(), 5, "virtual Submit appended when menu has no Submit row");
        assert_eq!(opts[4]["kind"], "submit");

        let agy_unnumbered = "\
Pick targets? (select all that apply)

> ☐ Linux
  ☑ macOS
  ☐ Other

  ↑/↓ Navigate · space to toggle · enter to submit
";
        let m2 = parse(agy_unnumbered).expect("agy unnumbered multi");
        assert!(m2.multi());
        assert_eq!(m2.rows[0].checked, Some(false));
        assert_eq!(m2.rows[1].checked, Some(true));
        assert_eq!(m2.rows[2].kind, Kind::Free);
        let j2 = to_json(&m2);
        assert_eq!(j2["options"].as_array().unwrap().last().unwrap()["kind"], "submit");
    }

    /// Claude Code 2.1.341, as tmux captured it: two questions, the first a
    /// multiple choice; then the same with text typed in «Type something else»;
    /// a single choice with text; the review tab; one question alone.
    const NEW_MULTI: &str = "\
────────────────────────────────────────────────────────────
  Ask  Frutas   Color   Submit

  Qué frutas te gustan?
  ❯ 1. [ ] Manzana
           Manzana
    2. [ ] Pera
           Pera
    3. [ ] Uva
           Uva
    4. [ ] Type something else
       Next

  ↑/↓ to navigate · ←/→ to switch · space to toggle · esc to cancel
";
    const NEW_TYPED: &str = "\
────────────────────────────────────────────────────────────
  Ask  Frutas ✔   Color   Submit

  Qué frutas te gustan?
    1. [ ] Manzana
           Manzana
    2. [ ] Pera
           Pera
  ❯ 3. [✔] Uva
           Uva
    4. [✔] Mango
       Next

  ↑/↓ to navigate · ←/→ to switch · space to toggle · esc to cancel
";
    const NEW_SINGLE_TYPED: &str = "\
────────────────────────────────────────────────────────────
  Ask  Frutas ✔   Color   Submit

  Qué color?
    1. Rojo
       Rojo
    2. Azul
       Azul
  ❯ 3. Verde

  ↑/↓ to navigate · enter to submit · ctrl+g to edit in VS Code · esc to cancel
";
    const NEW_REVIEW: &str = "\
────────────────────────────────────────────────────────────
  Ask  Frutas ✔   Color ✔   Submit

  Frutas:  Manita
  Color:   Verde

  ❯ 1. Submit answers
    2. Cancel

  ↑/↓ to navigate · ←/→ to switch · enter to select · esc to cancel
";
    const NEW_ONE: &str = "\
────────────────────────────────────────────────────────────
  Ask · Lenguajes

  Qué lenguajes usas?
  ❯ 1. [ ] Rust
           Rust
    2. [ ] Dart
           Dart
    3. [ ] Go
           Go
    4. [ ] Type something else
       Submit

  ↑/↓ to navigate · space to toggle · esc to cancel
";

    #[test]
    fn claude_code_2_1_question_menus_read_their_tabs_and_free_row() {
        let m = parse(NEW_MULTI).expect("menu");
        assert_eq!(m.question, "Qué frutas te gustan?");
        assert!(m.detail.is_empty(), "{:?}", m.detail);
        assert_eq!(m.tabs, vec![("Frutas".to_owned(), false), ("Color".to_owned(), false)]);
        assert!(m.multi());
        assert_eq!(m.rows[3].kind, Kind::Free);
        assert_eq!(free_value(&m.rows[3]), "");
        assert_eq!(m.rows[4].kind, Kind::Submit);
        assert_eq!(m.rows[4].label, "Next");
        // Typing replaces the placeholder: still the free row, same menu.
        let t = parse(NEW_TYPED).expect("typed");
        assert_eq!(t.tabs[0], ("Frutas".to_owned(), true));
        assert_eq!(t.rows[3].kind, Kind::Free);
        assert_eq!(t.rows[3].checked, Some(true));
        assert_eq!(free_value(&t.rows[3]), "Mango");
        assert_eq!(t.rows[2].kind, Kind::Option);
        assert_eq!(signature(&t), signature(&m));
        assert_eq!(to_json(&t)["options"][3]["value"], "Mango");
        let s = parse(NEW_SINGLE_TYPED).expect("single");
        assert_eq!(s.question, "Qué color?");
        assert_eq!(s.rows[0].label, "Rojo");
        assert_eq!(s.rows[0].desc, ["Rojo"]);
        assert_eq!(s.rows[2].kind, Kind::Free);
        assert_eq!(free_value(&s.rows[2]), "Verde");
        assert!(free_row(NEW_SINGLE_TYPED).is_some_and(|(_, r)| r == 2));
        let one = parse(NEW_ONE).expect("one");
        assert_eq!(one.tabs, vec![("Lenguajes".to_owned(), false)]);
        assert_eq!(one.rows[3].kind, Kind::Free);
        assert_eq!(one.rows[4].kind, Kind::Submit);
    }

    #[test]
    fn the_review_tab_lists_the_answers_and_has_no_free_row() {
        let m = parse(NEW_REVIEW).expect("review");
        assert_eq!(m.question, "Revisa tus respuestas");
        assert_eq!(m.detail, ["Frutas: Manita", "Color: Verde"]);
        assert!(m.rows.iter().all(|r| r.kind == Kind::Option));
        assert!(free_row(NEW_REVIEW).is_none());
    }

    #[test]
    fn permissions_take_no_typed_answer() {
        let perm = "Bash command\n\n  rm -rf build\n\nDo you want to proceed?\n❯ 1. Yes\n  2. Yes, and don't ask again\n  3. No, and tell Claude what to do differently (esc)\n";
        assert!(free_row(perm).is_none());
        assert!(parse(perm).unwrap().rows.iter().all(|r| r.kind == Kind::Option));
        assert_eq!(one_line("uno\n dos  tres"), "uno dos tres");
    }

    /// Against a real Claude Code question open in a private tmux:
    /// `COMANDOS_LIVE_ASK=<socket dir>:<pane>` (never the person's tmux).
    #[tokio::test]
    #[ignore]
    async fn live_claude_code_question_fills_ticks_and_answers() {
        let Ok(spec) = std::env::var("COMANDOS_LIVE_ASK") else { return };
        let (dir, pane) = spec.rsplit_once(':').unwrap();
        let tmux = crate::dash::native::tmux::Tmux::private(std::path::Path::new(dir));
        let read = || async { parse(&tmux.run(&["capture-pane", "-p", "-t", pane]).await.unwrap().stdout).expect("menu") };
        let m = read().await;
        let free = m.rows.iter().position(|r| r.kind == Kind::Free).expect("free row");
        drive(&tmux, pane, &m, free, Some("Kotlin"), false).await.unwrap();
        tokio::time::sleep(Duration::from_millis(400)).await;
        let m = read().await;
        assert_eq!(free_value(&m.rows[free]), "Kotlin", "{m:?}");
        drive(&tmux, pane, &m, free, Some("Zig"), false).await.unwrap();
        tokio::time::sleep(Duration::from_millis(400)).await;
        let m = read().await;
        assert_eq!(free_value(&m.rows[free]), "Zig", "replaced, not appended: {m:?}");
        let before = m.rows[0].checked;
        drive(&tmux, pane, &m, 0, None, true).await.unwrap();
        tokio::time::sleep(Duration::from_millis(400)).await;
        let m = read().await;
        assert_ne!(m.rows[0].checked, before, "Enter ticks in a multiple choice");
        answer_free(&tmux, pane, "Rust y\nZig").await.unwrap();
        tokio::time::sleep(Duration::from_millis(400)).await;
        let m = read().await;
        assert_eq!(free_value(&m.rows[free]), "Rust y Zig");
        assert_eq!(m.rows[free].checked, Some(true));
        assert_eq!(m.cursor().map(|c| m.rows[c].kind), Some(Kind::Submit), "Enter moved on to Submit");
    }
}
