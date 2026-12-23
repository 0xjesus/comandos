//! Python desktop wrapped URL/local-path rules; native OSC8 stays in engine/select.
use regex::Regex;
use std::sync::OnceLock;
const WRAP: &str = r"[ \t]*\r?\n[ \t]*";
const URL: &str = r#"https?://(?:[^\s'"<>\]\)]+|[ \t]*\r?\n[ \t]*[^\s'"<>\]\)]+)+"#;
fn wrap() -> Option<&'static Regex> {
    static VALUE: OnceLock<Result<Regex, regex::Error>> = OnceLock::new();
    VALUE.get_or_init(|| Regex::new(WRAP)).as_ref().ok()
}
fn patterns() -> Option<&'static [Regex; 2]> {
    static VALUE: OnceLock<Result<[Regex; 2], regex::Error>> = OnceLock::new();
    VALUE
        .get_or_init(|| {
            Ok([
                Regex::new(URL)?,
                Regex::new(r"(?:~/|/|[\w.+@%,=~-]+/)(?:[\w.+@%,=~/-]+|[ \t]*\r?\n[ \t]*[\w.+@%,=~/-]+)+(?::\d+){0,2}")?,
            ])
        })
        .as_ref()
        .ok()
}
/// Sentence punctuation right after a link is prose, not part of it
/// («…subtitulado.mp4.» gave «Ruta local invalida», 13-oct).
pub fn trim_trailing_punctuation(link: &str) -> &str {
    link.trim_end_matches(['.', ',', ';', ':', '!', '?'])
}
pub fn normalize_wrapped_url_text(text: &str) -> String {
    let (Some(patterns), Some(wrap)) = (patterns(), wrap()) else {
        return text.to_owned();
    };
    let Some(url) = patterns.first() else {
        return text.to_owned();
    };
    url.replace_all(text, |caps: &regex::Captures<'_>| {
        wrap.replace_all(caps.get(0).map_or("", |m| m.as_str()), "")
            .into_owned()
    })
    .into_owned()
}
pub fn url_from_wrapped_text(
    text: &str,
    fragment: &str,
    row: Option<usize>,
    col: Option<usize>,
) -> Option<String> {
    let (Some(patterns), Some(wrap)) = (patterns(), wrap()) else {
        return None;
    };
    let point = row.zip(col).and_then(|(row, col)| {
        let mut offset = 0;
        for (index, line) in text.split_inclusive('\n').enumerate() {
            if index == row {
                return Some(offset + line.char_indices().nth(col).map_or(line.len(), |(i, _)| i));
            }
            offset += line.len();
        }
        None
    });
    let frag = normalize_wrapped_url_text(fragment).trim().to_owned();
    let mut candidates = Vec::new();
    for (index, pattern) in patterns.iter().enumerate() {
        for m in pattern.find_iter(text) {
            let joined = if index == 0 {
                join_url_match(m.as_str(), false)
            } else {
                trim_trailing_punctuation(&wrap.replace_all(m.as_str(), "")).to_owned()
            };
            if joined.is_empty() {
                continue;
            }
            let body = joined
                .rsplit_once(':')
                .filter(|(_, n)| !n.is_empty() && n.bytes().all(|b| b.is_ascii_digit()))
                .map_or(joined.as_str(), |(body, _)| body);
            if !joined.starts_with("http")
                && ((body.starts_with('/') && body.matches('/').count() < 2)
                    || !comandos_core::chat_markdown::is_local_path_candidate(&joined))
            {
                continue;
            }
            candidates.push((m.start(), m.end(), joined));
        }
    }
    let candidates: Vec<_> = candidates
        .iter()
        .enumerate()
        .filter(|(index, m)| {
            !candidates
                .iter()
                .enumerate()
                .any(|(other, o)| other != *index && o.0 <= m.0 && m.1 <= o.1)
        })
        .map(|(_, m)| m)
        .collect();
    for candidate in &candidates {
        if (!frag.is_empty() && (candidate.2.contains(&frag) || frag.contains(&candidate.2)))
            || point.is_some_and(|p| candidate.0 <= p && p < candidate.1)
        {
            return Some(candidate.2.clone());
        }
    }
    if frag.is_empty() && point.is_none() && candidates.len() == 1 {
        return candidates.first().map(|c| c.2.clone());
    }
    (!frag.is_empty()).then_some(frag)
}

/// Completes a clicked link fragment from its own pane's text (`capture-pane -J`, which
/// joins tmux soft wraps and excludes neighbouring panes). Agent hard wraps are joined
/// too, but a local path is only extended when `exists` confirms the longer path, so an
/// unrelated next line never gets glued on. `None` keeps the caller's fragment.
/// Whether `next_line` (after a `\n`) can legitimately continue an `http(s)://` URL `acc`.
/// Prevents gluing the next terminal line onto a bare domain/TLD (e.g.
/// `https://app.example.io\npython3/` -> `https://app.example.iopython3/`).
fn url_allows_next_line(acc: &str, raw_next_line: &str, require_indent: bool) -> bool {
    if require_indent && !raw_next_line.starts_with([' ', '\t']) {
        return false;
    }
    let next_trimmed = raw_next_line.trim_start_matches([' ', '\t']);
    let mut words = next_trimmed.split_whitespace();
    let Some(first) = words.next() else {
        return false;
    };
    if first.starts_with("http://")
        || first.starts_with("https://")
        || first.starts_with(['-', '*', '•', '❯', '$', '#'])
    {
        return false;
    }
    let after_scheme = acc
        .strip_prefix("https://")
        .or_else(|| acc.strip_prefix("http://"))
        .unwrap_or("");
    // Never glue arbitrary text onto a bare host/TLD without a path/query/port boundary.
    if !after_scheme.contains('/') {
        let starts_boundary = first.starts_with(['/', '?', '#', ':']);
        let broken_host = acc.ends_with(['.', '-']);
        if !starts_boundary && !broken_host {
            return false;
        }
    }
    let has_component = first
        .trim_end_matches(['.', ',', ';', '!'])
        .contains(['/', '?', '&', '=', '#', '%', '_', '-', ':']);
    let acc_ends_delim = acc.ends_with(['/', '?', '&', '=', '#', '%', '_', '-', '.']);
    has_component || (acc_ends_delim && words.next().is_none())
}

/// Joins an `http(s)://` regex match line-by-line, stopping at the first `\n` that does
/// not pass [`url_allows_next_line`].
fn join_url_match(raw_match: &str, require_indent: bool) -> String {
    let mut lines = raw_match.split('\n');
    let Some(first) = lines.next() else {
        return String::new();
    };
    let mut acc = first.trim_end_matches(['\r', ' ', '\t']).to_owned();
    for next in lines {
        let next = next.trim_end_matches('\r');
        if !url_allows_next_line(&acc, next, require_indent) {
            break;
        }
        acc.push_str(next.trim_start_matches([' ', '\t']));
    }
    trim_trailing_punctuation(&acc).to_owned()
}

pub fn complete_from_pane(
    text: &str,
    fragment: &str,
    exists: impl Fn(&str) -> bool,
) -> Option<String> {
    let (Some(patterns), Some(wrap)) = (patterns(), wrap()) else {
        return None;
    };
    let frag = normalize_wrapped_url_text(fragment).trim().to_owned();
    if frag.is_empty() {
        return None;
    }
    let frag = trim_trailing_punctuation(&frag).to_owned();
    let mut best: Option<String> = None;
    let mut keep = |candidate: String| {
        if best.as_ref().is_none_or(|b| candidate.len() > b.len()) {
            best = Some(candidate);
        }
    };
    let found = |joined: &str| {
        let body = joined
            .split_once(':')
            .filter(|(_, n)| n.split(':').all(|n| !n.is_empty() && n.bytes().all(|b| b.is_ascii_digit())))
            .map_or(joined, |(body, _)| body);
        exists(body)
    };
    for (index, pattern) in patterns.iter().enumerate() {
        for m in pattern.find_iter(text) {
            if index == 0 {
                // `capture-pane -p -J` already joined tmux soft wraps; any remaining `\n`
                // is a hard break unless an agent TUI indented the continuation of a URL.
                let joined = join_url_match(m.as_str(), true);
                if joined.contains(&frag) {
                    keep(joined);
                }
                continue;
            }
            let joined =
                trim_trailing_punctuation(&wrap.replace_all(m.as_str(), "")).to_owned();
            if !joined.contains(&frag) {
                continue;
            }
            // A hard wrap may glue the next line onto the path («notes.md» + «- item»):
            // try the path up to each line break, longest first, and keep one that exists.
            let heads = wrap.find_iter(m.as_str()).map(|brk| {
                trim_trailing_punctuation(&wrap.replace_all(&m.as_str()[..brk.start()], ""))
                    .to_owned()
            });
            let mut prefixes: Vec<String> = heads.collect();
            prefixes.push(joined);
            for prefix in prefixes.into_iter().rev() {
                if found(&prefix) {
                    keep(prefix);
                    break;
                }
            }
        }
    }
    best
}

/// `capture-pane` range for what a pane shows, from
/// `#{pane_in_mode}|#{scroll_position}|#{pane_height}`. Scrolled back in copy mode
/// (the mouse wheel enters it) the bottom of the pane is not what was clicked
/// (29-oct: every path read after scrolling gave «Ruta local invalida»). Three lines of
/// margin keep a link cut by the edge of the view whole.
pub fn shown_lines(view: &str) -> Vec<String> {
    let mut fields = view.trim().split('|').map(|f| f.parse::<i64>().ok());
    match (fields.next().flatten(), fields.next().flatten(), fields.next().flatten()) {
        (Some(1), Some(scroll), Some(height)) if scroll > 0 && height > 0 => vec![
            "-S".into(),
            (-scroll - 3).to_string(),
            "-E".into(),
            (height - 1 - scroll + 3).to_string(),
        ],
        _ => Vec::new(),
    }
}

/// `capture-pane` range for the pane's recent history, when the text moved on.
pub fn recent_lines() -> Vec<String> {
    vec!["-S".into(), "-2000".into()]
}

/// One primary press owns its URL and cell until the matching release.
#[derive(Debug, Clone, PartialEq)]
pub struct PrimaryPress {
    position: (f64, f64),
    pub point: (u16, u16),
    pub link: Option<String>,
}
impl PrimaryPress {
    pub fn new(position: (f64, f64), point: (u16, u16), link: Option<String>) -> Self {
        Self {
            position,
            point,
            link,
        }
    }
    pub fn release(self, position: (f64, f64), button: u32) -> Option<Self> {
        (button == 1
            && (position.0 - self.position.0).abs() < 5.
            && (position.1 - self.position.1).abs() < 5.)
            .then_some(self)
    }
}

pub fn link_at(
    engine: &super::engine::TermEngine,
    point: super::engine::Point,
    row: u16,
    col: u16,
) -> Option<String> {
    use super::engine::{RowRender, find_urls};
    if let Some(url) = engine.hyperlink_at(row, col) {
        return Some(url);
    }
    let native = find_urls(engine.engine(), point.0)
        .into_iter()
        .find(|url| url.start <= point && point <= url.end)
        .map(|url| url.url);
    let mut rendered = RowRender::default();
    let (cols, rows) = engine.size();
    let first = usize::from(row.saturating_sub(3));
    let mut owned: Vec<Vec<String>> = Vec::new();
    for line in first..usize::from(row.saturating_add(5).min(rows)) {
        engine.render_line(line, &mut rendered);
        let mut cells = vec![String::from(" "); usize::from(cols)];
        for run in &rendered.runs {
            let mut next = usize::from(run.col);
            for (c, t) in run.cell_texts() {
                if let Some(cell) = cells.get_mut(usize::from(c)) {
                    *cell = t.to_owned();
                }
                next = usize::from(c) + 1;
            }
            // The second cell of a wide character holds nothing.
            for c in next..usize::from(run.col.saturating_add(run.cells)) {
                if let Some(cell) = cells.get_mut(c) {
                    cell.clear();
                }
            }
        }
        owned.push(cells);
    }
    link_in_cells(&owned, usize::from(row) - first, usize::from(col), native, |i| {
        engine.row_wraps(first + i)
    })
}

/// The link under column `col` of row `clicked` in rows of drawn cells (a
/// few rows around the click, so a link cut over two lines is joined).
/// `native` is the URL the terminal itself found there; `wraps(i)` says
/// row `i` continues on the next one.
pub fn link_in_cells(
    owned: &[Vec<String>],
    clicked: usize,
    col: usize,
    native: Option<String>,
    wraps: impl Fn(usize) -> bool,
) -> Option<String> {
    let cols = owned.iter().map(Vec::len).max().unwrap_or(0);
    let grid: Vec<Vec<&str>> = owned
        .iter()
        .map(|l| l.iter().map(String::as_str).collect())
        .collect();
    // The window grid holds every pane of a split side by side: keep the clicked pane's
    // columns, between tmux's borders, so a cut link never joins the next pane's words
    // (2-nov: «…/auditoria-redes-20261102/» + a word from the left pane).
    let border = |cell: &str| matches!(cell, "│" | "┃" | "║");
    let joint = |cell: &str| {
        border(cell)
            || matches!(
                cell,
                "┼" | "┬"
                    | "┴"
                    | "├"
                    | "┤"
                    | "╋"
                    | "┳"
                    | "┻"
                    | "┣"
                    | "┫"
                    | "╬"
                    | "╦"
                    | "╩"
            )
    };
    let here = grid.get(clicked).cloned().unwrap_or_default();
    let left = (0..col.min(here.len()))
        .rev()
        .find(|&c| here.get(c).is_some_and(|cell| border(cell)));
    let right = (col + 1..here.len()).find(|&c| here.get(c).is_some_and(|cell| border(cell)));
    let start = left.map_or(0, |c| c + 1);
    let end = right.unwrap_or(cols);
    let same_pane = |line: &[&str]| {
        [left, right]
            .into_iter()
            .flatten()
            .all(|c| line.get(c).is_some_and(|cell| joint(cell)))
    };
    let mut text = String::new();
    let mut lines_ok = Vec::new();
    for line in &grid {
        lines_ok.push(same_pane(line));
        text.push_str(
            &line
                .get(start..end.min(line.len()))
                .unwrap_or_default()
                .concat(),
        );
        text.push('\n');
    }
    let col = grid
        .get(clicked)
        .and_then(|l| l.get(start..col.max(start).min(l.len())))
        .map_or(0, |cells| cells.concat().chars().count());
    let lines: Vec<_> = text.split_inclusive('\n').collect();
    let continues = |index: usize| {
        if !lines_ok.get(index + 1).copied().unwrap_or(false) {
            return false;
        }
        if left.is_none() && right.is_none() && wraps(index) {
            return true;
        }
        let Some((previous, next)) = lines.get(index).zip(lines.get(index + 1)) else {
            return false;
        };
        let prev_trim = previous.trim_end();
        let prev_last = prev_trim.split_whitespace().last().unwrap_or_default();
        if prev_last.starts_with("http://") || prev_last.starts_with("https://") {
            return url_allows_next_line(prev_last, next, true);
        }
        let mut words = next.split_whitespace();
        let fragment = words.next().unwrap_or_default();
        let has_component = fragment
            .trim_end_matches(['.', ',', ';', '!'])
            .contains(['/', '?', '&', '=', '#', '%', '_', '-', '.', ':']);
        // A TUI may wrap inside a padded column. Require an indented URL
        // component, rather than treating every hard newline as a soft wrap.
        next.starts_with([' ', '\t'])
            && !fragment.starts_with("http://")
            && !fragment.starts_with("https://")
            && (has_component
                || (words.next().is_none()
                    && prev_trim
                        .ends_with(['/', '?', '&', '=', '#', '%', '_', '-', '.'])))
    };
    let mut top = clicked;
    let mut bottom = clicked;
    while top > 0 && continues(top - 1) {
        top -= 1;
    }
    while bottom + 1 < lines.len() && continues(bottom) {
        bottom += 1;
    }
    let joined = lines.get(top..=bottom).unwrap_or_default().concat();
    let wrapped = url_from_wrapped_text(&joined, "", Some(clicked - top), Some(col));
    match (native, wrapped) {
        (Some(native), Some(wrapped))
            if wrapped.starts_with(&native) && !text.contains(&wrapped) =>
        {
            Some(wrapped)
        }
        (Some(native), _) => Some(native),
        (None, wrapped) => wrapped,
    }
}

/// Whether a gesture should be forwarded to the terminal application.
pub fn report_mouse(shift: bool, link_gesture: bool) -> bool {
    !shift && !link_gesture
}
