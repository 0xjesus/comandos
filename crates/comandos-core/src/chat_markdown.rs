//! Agent markdown for the chat views, toolkit-neutral. CommonMark plus GitHub
//! extensions (tables, task lists, strikethrough, footnotes, `> [!NOTE]` alerts,
//! LaTeX math, file:// & path:line links), parsed by `pulldown-cmark`.
//!
//! - [`to_html`]: safe HTML rendered once by the server and inserted directly.
//!   All agent text is escaped, raw HTML stays text, tables emit fixed headers +
//!   horizontal scroll container, code blocks emit line-safe highlighting + wrap/copy
//!   controls, and every web/file link carries an inline copy action.
//! - [`to_plain`]: clean text for a clipboard (no `**`, bullets as «•»).
//! - [`tokens`]: syntax highlighter for fenced code across 18+ languages.

use pulldown_cmark::{
    Alignment, BlockQuoteKind, CodeBlockKind, Event, HeadingLevel, LinkType, Options, Parser, Tag,
    TagEnd, TextMergeStream,
};

/// Maximum code-block size (bytes) sent through the syntax highlighter.
/// Above this cap we fall back to escaped plain text to guarantee 60fps.
pub const MAX_HIGHLIGHT_BYTES: usize = 64 * 1024;

const COPY_ICO_SVG: &str = "<svg width=\"11\" height=\"11\" viewBox=\"0 0 24 24\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"2\" stroke-linecap=\"round\" stroke-linejoin=\"round\" aria-hidden=\"true\"><rect x=\"9\" y=\"9\" width=\"13\" height=\"13\" rx=\"2\"/><path d=\"M5 15H4a2 2 0 0 1-2-2V4a2 2 0 0 1 2-2h9a2 2 0 0 1 2 2v1\"/></svg>";

const IMG_ICO_SVG: &str = "<svg class=\"cv-img-ico\" width=\"14\" height=\"14\" viewBox=\"0 0 24 24\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"2\" stroke-linecap=\"round\" stroke-linejoin=\"round\" aria-hidden=\"true\"><rect x=\"3\" y=\"3\" width=\"18\" height=\"18\" rx=\"2\"/><circle cx=\"8.5\" cy=\"8.5\" r=\"1.5\"/><path d=\"M21 15l-5-5L5 21\"/></svg>";

const PLAY_ICO_SVG: &str = "<svg class=\"cv-media-ico\" width=\"13\" height=\"13\" viewBox=\"0 0 24 24\" fill=\"currentColor\" aria-hidden=\"true\"><polygon points=\"6,4 20,12 6,20\"/></svg>";

const AUDIO_ICO_SVG: &str = "<svg class=\"cv-media-ico\" width=\"13\" height=\"13\" viewBox=\"0 0 24 24\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"2\" stroke-linecap=\"round\" stroke-linejoin=\"round\" aria-hidden=\"true\"><polygon points=\"11 5 6 9 2 9 2 15 6 15 11 19 11 5\"/><path d=\"M15.54 8.46a5 5 0 0 1 0 7.07\"/><path d=\"M19.07 4.93a10 10 0 0 1 0 14.14\"/></svg>";

const VIEW_IMG_ICO_SVG: &str = "<svg class=\"cv-media-ico\" width=\"13\" height=\"13\" viewBox=\"0 0 24 24\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"2\" stroke-linecap=\"round\" stroke-linejoin=\"round\" aria-hidden=\"true\"><rect x=\"3\" y=\"3\" width=\"18\" height=\"18\" rx=\"2\"/><circle cx=\"8.5\" cy=\"8.5\" r=\"1.5\"/><path d=\"M21 15l-5-5L5 21\"/></svg>";

/// Escapes text for HTML content and attribute values.
pub fn escape(text: &str) -> String {
    let mut out = String::with_capacity(text.len() + 8);
    for c in text.chars() {
        match c {
            '&' => out.push_str("&amp;"),
            '<' => out.push_str("&lt;"),
            '>' => out.push_str("&gt;"),
            '"' => out.push_str("&quot;"),
            '\'' => out.push_str("&#39;"),
            c => out.push(c),
        }
    }
    out
}

fn url_encode_query(s: &str) -> String {
    let mut out = String::with_capacity(s.len() + 16);
    for b in s.bytes() {
        if b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.' | b'~' | b'/') {
            out.push(b as char);
        } else {
            out.push_str(&format!("%{b:02X}"));
        }
    }
    out
}

fn options() -> Options {
    Options::ENABLE_TABLES
        | Options::ENABLE_STRIKETHROUGH
        | Options::ENABLE_TASKLISTS
        | Options::ENABLE_FOOTNOTES
        | Options::ENABLE_GFM
        | Options::ENABLE_MATH
}

/// The language of a fence info string: «rust» from «Rust title="x"», «{.python}» or
/// «rust,no_run». At most 24 characters; anything else is the view's business.
pub fn code_lang(info: &str) -> String {
    let first = info.split_whitespace().next().unwrap_or("");
    let first = first.split(',').next().unwrap_or("");
    first
        .trim_matches(|c: char| matches!(c, '{' | '}' | '.'))
        .chars()
        .take(24)
        .collect::<String>()
        .to_lowercase()
}

/// Only addresses that open a web page or mail client; anything else is checked as a file link or stays text.
fn safe_href(url: &str, kind: LinkType) -> Option<String> {
    let url = url.trim();
    if kind == LinkType::Email {
        return (!url.is_empty() && !url.contains(':')).then(|| format!("mailto:{url}"));
    }
    let lower = url.to_ascii_lowercase();
    let scheme = ["http://", "https://"]
        .iter()
        .any(|s| lower.starts_with(s) && lower.len() > s.len())
        || lower.starts_with("mailto:");
    (scheme && !url.chars().any(char::is_control)).then(|| url.to_owned())
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct FileRef {
    path: String,
    line: String,
    copy_target: String,
}

fn has_file_extension(path: &str) -> bool {
    let name = path.rsplit('/').next().unwrap_or(path);
    let Some((stem, ext)) = name.rsplit_once('.') else {
        return false;
    };
    !stem.is_empty()
        && (1..=10).contains(&ext.len())
        && ext.chars().all(|c| c.is_ascii_alphanumeric())
        && ext.chars().any(|c| c.is_ascii_alphabetic())
}

fn split_path_and_line(raw: &str) -> (&str, String) {
    // Handles `/path/file.rs#L10-L20`, `/path/file.rs:123`, `/path/file.rs:123:4`, `/path/file.rs:10-20`
    if let Some((p, frag)) = raw.split_once('#') {
        let trimmed = frag.trim_start_matches(['L', 'l']);
        if !trimmed.is_empty()
            && trimmed
                .chars()
                .all(|c| c.is_ascii_digit() || matches!(c, '-' | 'L' | 'l'))
        {
            return (p, trimmed.replace(['L', 'l'], ""));
        }
    }
    if let Some((p, tail)) = raw.rsplit_once(':')
        && !tail.is_empty()
        && tail
            .chars()
            .all(|c| c.is_ascii_digit() || c == '-')
    {
        // Could be `path:line:col` -> check one more `:`
        if let Some((p2, line2)) = p.rsplit_once(':')
            && !line2.is_empty()
            && line2.chars().all(|c| c.is_ascii_digit())
        {
            return (p2, format!("{line2}:{tail}"));
        }
        return (p, tail.to_owned());
    }
    (raw, String::new())
}

/// Parses `file://...` or local filesystem / repo `path(:line)` references safely.
/// Rejects hostile schemes (`javascript:`, `data:`, `vbscript:`) and control chars.
fn parse_file_ref(raw: &str) -> Option<FileRef> {
    let raw = raw.trim();
    if raw.is_empty() || raw.chars().any(char::is_control) {
        return None;
    }
    let lower = raw.to_ascii_lowercase();
    if lower.starts_with("javascript:")
        || lower.starts_with("vbscript:")
        || lower.starts_with("data:")
        || lower.starts_with("http://")
        || lower.starts_with("https://")
        || lower.starts_with("mailto:")
    {
        return None;
    }
    if let Some(rest) = raw.strip_prefix("file://") {
        let rest = rest.strip_prefix("localhost").unwrap_or(rest);
        let (path, line) = split_path_and_line(rest);
        if !path.starts_with('/') || path.len() < 2 {
            return None;
        }
        let copy_target = if line.is_empty() {
            path.to_owned()
        } else {
            format!("{path}:{line}")
        };
        return Some(FileRef {
            path: path.to_owned(),
            line,
            copy_target,
        });
    }
    // Plain local/relative file reference in markdown links or bare prose.
    if raw.contains("://") {
        return None;
    }
    let (path, line) = split_path_and_line(raw);
    let is_abs = path.starts_with('/') && path.len() > 2 && path.matches('/').count() >= 2;
    let is_home = path.starts_with("~/") && path.len() > 2;
    let is_rel = (path.starts_with("./") || path.contains('/'))
        && !path.starts_with("//")
        && (has_file_extension(path) || !line.is_empty() || looks_like_dir_path(path));
    let is_simple_line = !line.is_empty() && has_file_extension(path);
    if !(is_abs || is_home || is_rel || is_simple_line) {
        return None;
    }
    // Reject obvious URLs or non-path tokens
    if path.contains(' ') || path.contains('<') || path.contains('>') || path.contains('"') {
        return None;
    }
    let copy_target = if line.is_empty() {
        path.to_owned()
    } else {
        format!("{path}:{line}")
    };
    Some(FileRef {
        path: path.to_owned(),
        line,
        copy_target,
    })
}

fn looks_like_dir_path(path: &str) -> bool {
    if path.len() < 3 || path.starts_with("//") {
        return false;
    }
    if path.starts_with("~/") || path.starts_with("./") || path.starts_with("../") {
        return path.len() > 2;
    }
    if path.ends_with('/') && path.matches('/').count() >= 2 {
        return true;
    }
    const ROOTS: &[&str] = &[
        "/home/",
        "/Users/",
        "/tmp/",
        "/var/",
        "/etc/",
        "/opt/",
        "/usr/",
        "/srv/",
        "/mnt/",
        "/media/",
        "/run/",
        "/root/",
        "/Volumes/",
    ];
    ROOTS
        .iter()
        .any(|r| path.starts_with(r) && path.len() > r.len())
}

/// Shared local file/folder reference check for both Chat markdown and GTK tmux terminal links.
/// Accepts real files (`foo/bar.rs`, `/tmp/doc.pdf`, `main.rs:42`) and directory paths
/// (`/home/user/INE`, `~/codebase`, `./crates`, `crates/comandos-app/src/`) while rejecting
/// prose/API false positives (`and/or`, `HTTP/1.1`, `Web/GTK/APK`, `/api/health`).
pub fn is_local_path_candidate(raw: &str) -> bool {
    let raw = raw.trim();
    if raw.is_empty() || raw.chars().any(char::is_control) {
        return false;
    }
    if raw.starts_with("file://") {
        return parse_file_ref(raw).is_some();
    }
    if raw.contains("://")
        || raw.contains(' ')
        || raw.contains('<')
        || raw.contains('>')
        || raw.contains('"')
    {
        return false;
    }
    let (path, line) = split_path_and_line(raw);
    if path.is_empty() || path.starts_with("//") {
        return false;
    }
    if looks_like_dir_path(path) {
        return true;
    }
    if has_file_extension(path) && (path.contains('/') || !line.is_empty()) {
        return true;
    }
    false
}

fn media_of_ext(ext: &str) -> Option<Media> {
    match ext {
        "png" | "jpg" | "jpeg" | "gif" | "webp" | "avif" | "svg" | "bmp" => Some(Media::Image),
        "mp3" | "wav" | "ogg" | "opus" | "m4a" | "aac" | "flac" => Some(Media::Audio),
        "mp4" | "webm" | "mov" | "m4v" | "ogv" => Some(Media::Video),
        "pdf" => Some(Media::Pdf),
        _ => None,
    }
}

fn local_media_of(path: &str) -> Option<Media> {
    let ok_root = (path.starts_with('/') && path.len() > 2)
        || (path.starts_with("~/") && path.len() > 3);
    if !ok_root {
        return None;
    }
    let lower = path.to_ascii_lowercase();
    let ext = lower.rsplit_once('.').map_or("", |(_, e)| e);
    media_of_ext(ext)
}

fn parse_code_media_path(cand: &str) -> Option<(Media, String)> {
    let raw = cand.trim();
    if raw.is_empty()
        || raw.chars().any(char::is_control)
        || raw.contains('<')
        || raw.contains('>')
        || raw.contains('"')
        || raw.contains("&&")
        || raw.contains("||")
        || raw.contains(';')
        || raw.contains('|')
        || raw.contains(" -")
    {
        return None;
    }
    let path = if let Some(rest) = raw.strip_prefix("file://") {
        rest.strip_prefix("localhost").unwrap_or(rest)
    } else if raw.contains("://") {
        return None;
    } else {
        raw
    };
    let kind = local_media_of(path)?;
    if matches!(kind, Media::Image | Media::Audio | Media::Video) {
        Some((kind, path.to_owned()))
    } else {
        None
    }
}

fn media_basename(target: &str) -> &str {
    let clean = target.split(['?', '#']).next().unwrap_or(target);
    clean.rsplit('/').next().filter(|s| !s.is_empty()).unwrap_or(clean)
}

fn local_media_url(path: &str) -> String {
    format!("/chat/media?path={}", url_encode_query(path))
}

fn media_trigger_html(kind: Media, url: &str, name: &str, local_path: Option<&str>, out: &mut String) {
    let (kind_str, verb, ico) = match kind {
        Media::Image => ("image", "Ver imagen", VIEW_IMG_ICO_SVG),
        Media::Audio => ("audio", "Escuchar audio", AUDIO_ICO_SVG),
        Media::Video => ("video", "Reproducir video", PLAY_ICO_SVG),
        Media::Pdf => return,
    };
    let src = escape(url);
    let label_name = if name.is_empty() { media_basename(url) } else { name };
    let esc_name = escape(label_name);
    let fp_attr = local_path
        .map(|p| format!(" data-file-path=\"{}\"", escape(p)))
        .unwrap_or_default();
    out.push_str(&format!(
        " <span class=\"cv-media-slot\" data-cv-media-slot=\"1\" data-media-kind=\"{kind_str}\" data-media-src=\"{src}\" data-media-name=\"{esc_name}\"{fp_attr}><button type=\"button\" class=\"cv-media-btn cv-media-btn-{kind_str}\" data-cv-media-toggle=\"1\" aria-expanded=\"false\" title=\"{verb}: {esc_name}\">{ico}<span>{verb}</span></button></span>"
    ));
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum BareKind {
    Web,
    File,
}

fn trim_trailing_punct(tail: &str, mut end: usize) -> usize {
    while end > 0
        && tail[..end].ends_with(['.', ',', ';', ':', '!', '?', ')', ']', '\'', '*', '_'])
    {
        if tail[..end].ends_with(')')
            && tail[..end].matches('(').count() >= tail[..end].matches(')').count()
        {
            break;
        }
        end -= tail[..end].chars().next_back().map_or(1, char::len_utf8);
    }
    end
}

/// Finds bare `http(s)://`, `file://`, absolute `/path/file` and `path/file.ext:line` spans.
fn bare_tokens(text: &str) -> Vec<(usize, usize, BareKind)> {
    let mut found = Vec::new();
    let bytes = text.as_bytes();
    let mut i = 0;
    while i < bytes.len() {
        let rest = &text[i..];
        let boundary = i == 0
            || text[..i]
                .chars()
                .next_back()
                .is_some_and(|c| c.is_whitespace() || matches!(c, '(' | '[' | '{' | '<' | '"' | '\'' | ','));
        if rest.starts_with("https://") || rest.starts_with("http://") {
            let end_raw = rest
                .find(|c: char| c.is_whitespace() || matches!(c, '<' | '>' | '"' | '`'))
                .unwrap_or(rest.len());
            let end = trim_trailing_punct(rest, end_raw);
            let scheme = if rest.starts_with("https://") { 8 } else { 7 };
            if end > scheme {
                found.push((i, i + end, BareKind::Web));
                i += end;
                continue;
            }
            i += scheme;
            continue;
        }
        if rest.starts_with("file://") {
            let end_raw = rest
                .find(|c: char| c.is_whitespace() || matches!(c, '<' | '>' | '"' | '`'))
                .unwrap_or(rest.len());
            let end = trim_trailing_punct(rest, end_raw);
            if end > 8 && parse_file_ref(&rest[..end]).is_some() {
                found.push((i, i + end, BareKind::File));
                i += end;
                continue;
            }
            i += 7;
            continue;
        }
        if boundary && (rest.starts_with('/') || rest.starts_with("~/") || rest.starts_with("./")) {
            let end_raw = rest
                .find(|c: char| c.is_whitespace() || matches!(c, '<' | '>' | '"' | '`' | ')'))
                .unwrap_or(rest.len());
            let end = trim_trailing_punct(rest, end_raw);
            let cand = &rest[..end];
            let (p, l) = split_path_and_line(cand);
            if (has_file_extension(p) || !l.is_empty() || looks_like_dir_path(p))
                && parse_file_ref(cand).is_some()
            {
                found.push((i, i + end, BareKind::File));
                i += end;
                continue;
            }
        }
        // Relative `dir/file.ext:123` or explicit trailing-slash folder `crates/comandos-app/src/`
        if boundary && rest.as_bytes().first().is_some_and(|b| b.is_ascii_alphanumeric()) {
            let end_raw = rest
                .find(|c: char| c.is_whitespace() || matches!(c, '<' | '>' | '"' | '`' | ')'))
                .unwrap_or(rest.len());
            let end = trim_trailing_punct(rest, end_raw);
            let cand = &rest[..end];
            if cand.contains(':') && !cand.contains("://") {
                let (p, l) = split_path_and_line(cand);
                if !l.is_empty() && has_file_extension(p) && parse_file_ref(cand).is_some() {
                    found.push((i, i + end, BareKind::File));
                    i += end;
                    continue;
                }
            } else if cand.ends_with('/')
                && cand.matches('/').count() >= 2
                && !cand.contains("://")
                && parse_file_ref(cand).is_some()
            {
                found.push((i, i + end, BareKind::File));
                i += end;
                continue;
            }
        }
        let step = rest.chars().next().map_or(1, char::len_utf8);
        i += step;
    }
    found
}

fn anchor_web(href: &str, title: &str) -> String {
    let title_attr = if title.is_empty() {
        String::new()
    } else {
        format!(" title=\"{}\"", escape(title))
    };
    format!(
        "<a href=\"{}\" target=\"_blank\" rel=\"noopener noreferrer\"{title_attr}>",
        escape(href)
    )
}

fn anchor_file(f: &FileRef, title: &str) -> String {
    let title_attr = if title.is_empty() {
        format!(" title=\"{}\"", escape(&f.copy_target))
    } else {
        format!(" title=\"{}\"", escape(title))
    };
    let href = if f.path.starts_with('/') {
        format!("file://{}", f.path)
    } else {
        f.copy_target.clone()
    };
    format!(
        "<a class=\"cv-file-link\" href=\"{}\" data-file-path=\"{}\" data-file-line=\"{}\"{title_attr}>",
        escape(&href),
        escape(&f.path),
        escape(&f.line)
    )
}

fn linkify(text: &str, out: &mut String) {
    let mut last = 0;
    for (start, end, kind) in bare_tokens(text) {
        out.push_str(&escape(&text[last..start]));
        let token = &text[start..end];
        match kind {
            BareKind::Web => {
                out.push_str(&anchor_web(token, ""));
                out.push_str(&escape(token));
                out.push_str("</a>");
                if let Some(mk) = media_of(token) {
                    media_html(mk, token, "", out);
                }
            }
            BareKind::File => {
                if let Some(f) = parse_file_ref(token) {
                    out.push_str(&anchor_file(&f, ""));
                    out.push_str(&escape(token));
                    out.push_str("</a>");
                    if let Some(mk) = local_media_of(&f.path)
                        && matches!(mk, Media::Image | Media::Audio | Media::Video)
                    {
                        let url = local_media_url(&f.path);
                        media_trigger_html(mk, &url, media_basename(&f.path), Some(&f.path), out);
                    }
                } else {
                    out.push_str(&escape(token));
                }
            }
        }
        last = end;
    }
    out.push_str(&escape(&text[last..]));
}

fn heading(level: HeadingLevel) -> u8 {
    match level {
        HeadingLevel::H1 => 1,
        HeadingLevel::H2 => 2,
        HeadingLevel::H3 => 3,
        HeadingLevel::H4 => 4,
        HeadingLevel::H5 => 5,
        HeadingLevel::H6 => 6,
    }
}

fn alert(kind: BlockQuoteKind) -> (&'static str, &'static str, &'static str, &'static str) {
    match kind {
        BlockQuoteKind::Note => (
            "note",
            "NOTE",
            "Nota",
            "<svg class=\"cv-alert-ico\" width=\"15\" height=\"15\" viewBox=\"0 0 24 24\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"2\" stroke-linecap=\"round\" stroke-linejoin=\"round\" aria-hidden=\"true\"><circle cx=\"12\" cy=\"12\" r=\"10\"/><line x1=\"12\" y1=\"16\" x2=\"12\" y2=\"12\"/><line x1=\"12\" y1=\"8\" x2=\"12.01\" y2=\"8\"/></svg>",
        ),
        BlockQuoteKind::Tip => (
            "tip",
            "TIP",
            "Consejo",
            "<svg class=\"cv-alert-ico\" width=\"15\" height=\"15\" viewBox=\"0 0 24 24\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"2\" stroke-linecap=\"round\" stroke-linejoin=\"round\" aria-hidden=\"true\"><path d=\"M9 18h6\"/><path d=\"M10 22h4\"/><path d=\"M12 2a7 7 0 0 0-4 12.7V17h8v-2.3A7 7 0 0 0 12 2z\"/></svg>",
        ),
        BlockQuoteKind::Important => (
            "important",
            "IMPORTANT",
            "Importante",
            "<svg class=\"cv-alert-ico\" width=\"15\" height=\"15\" viewBox=\"0 0 24 24\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"2\" stroke-linecap=\"round\" stroke-linejoin=\"round\" aria-hidden=\"true\"><path d=\"M21 15a2 2 0 0 1-2 2H7l-4 4V5a2 2 0 0 1 2-2h14a2 2 0 0 1 2 2z\"/><line x1=\"12\" y1=\"8\" x2=\"12\" y2=\"12\"/><line x1=\"12\" y1=\"16\" x2=\"12.01\" y2=\"16\"/></svg>",
        ),
        BlockQuoteKind::Warning => (
            "warning",
            "WARNING",
            "Advertencia",
            "<svg class=\"cv-alert-ico\" width=\"15\" height=\"15\" viewBox=\"0 0 24 24\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"2\" stroke-linecap=\"round\" stroke-linejoin=\"round\" aria-hidden=\"true\"><path d=\"M10.29 3.86L1.82 18a2 2 0 0 0 1.71 3h16.94a2 2 0 0 0 1.71-3L13.71 3.86a2 2 0 0 0-3.42 0z\"/><line x1=\"12\" y1=\"9\" x2=\"12\" y2=\"13\"/><line x1=\"12\" y1=\"17\" x2=\"12.01\" y2=\"17\"/></svg>",
        ),
        BlockQuoteKind::Caution => (
            "caution",
            "CAUTION",
            "Precaución",
            "<svg class=\"cv-alert-ico\" width=\"15\" height=\"15\" viewBox=\"0 0 24 24\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"2\" stroke-linecap=\"round\" stroke-linejoin=\"round\" aria-hidden=\"true\"><polygon points=\"7.86 2 16.14 2 22 7.86 22 16.14 16.14 22 7.86 22 2 16.14 2 7.86 7.86 2\"/><line x1=\"12\" y1=\"8\" x2=\"12\" y2=\"12\"/><line x1=\"12\" y1=\"16\" x2=\"12.01\" y2=\"16\"/></svg>",
        ),
    }
}

/// Renders syntax-highlighted code with safe per-line `<span class="cv-ln">` wrappers.
/// Closing/reopening token spans across newlines guarantees multiline comments and
/// template literals never produce malformed HTML.
pub fn highlight_html_lines(lang: &str, body: &str) -> String {
    let mut lines: Vec<String> = vec![String::new()];
    let pieces = if body.len() > MAX_HIGHLIGHT_BYTES {
        vec![(Tok::Plain, body.to_owned())]
    } else {
        tokens(lang, body)
    };
    for (kind, text) in pieces {
        let cls = kind.class();
        let mut first = true;
        for part in text.split('\n') {
            if !first {
                lines.push(String::new());
            }
            first = false;
            if part.is_empty() {
                continue;
            }
            if let Some(cur) = lines.last_mut() {
                if cls.is_empty() {
                    cur.push_str(&escape(part));
                } else {
                    cur.push_str("<span class=\"tk-");
                    cur.push_str(cls);
                    cur.push_str("\">");
                    cur.push_str(&escape(part));
                    cur.push_str("</span>");
                }
            }
        }
    }
    let mut out = String::with_capacity(body.len() * 2 + lines.len() * 32);
    for (idx, line) in lines.iter().enumerate() {
        if idx > 0 {
            out.push('\n');
        }
        out.push_str("<span class=\"cv-ln\">");
        if line.is_empty() {
            out.push(' ');
        } else {
            out.push_str(line);
        }
        out.push_str("</span>");
    }
    out
}

/// A fenced or indented block: fixed header with language, wrap toggle, Copy and MD buttons
/// above a horizontally scrollable highlighted `<pre><code class="cv-numbered">`.
fn code_block(lang: &str, body: &str, out: &mut String) {
    if lang == "mermaid" {
        out.push_str(&format!(
            "<div class=\"cv-mermaid\" data-src=\"{}\"></div>",
            escape(body)
        ));
    }
    let label = if lang.is_empty() { "código" } else { lang };
    out.push_str(&format!(
        "<div class=\"cv-code\" data-cv-blk=\"code\"><div class=\"cv-code-head\" contenteditable=\"false\" data-lang=\"{}\"><div class=\"cv-code-acts\"><button type=\"button\" class=\"cv-cp-btn cv-cp-wrap\" data-cv-wrap=\"1\" title=\"Alternar ajuste de línea\" aria-pressed=\"false\">Wrap</button><button type=\"button\" class=\"cv-cp-btn\" data-cv-blk-copy=\"rendered\" title=\"Copiar código\">{COPY_ICO_SVG}<span>Copiar</span></button><button type=\"button\" class=\"cv-cp-btn cv-cp-md\" data-cv-blk-copy=\"markdown\" title=\"Copiar bloque como Markdown\">MD</button></div></div><pre><code class=\"cv-numbered\">",
        escape(label)
    ));
    out.push_str(&highlight_html_lines(lang, body));
    out.push_str("</code></pre></div>");
}

/// What an internet address can be drawn as in the chat.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Media {
    Image,
    Audio,
    Video,
    Pdf,
}

/// The media an http(s) address points to, by its extension (query and fragment aside).
pub fn media_of(url: &str) -> Option<Media> {
    let lower = url.trim().to_ascii_lowercase();
    if !(lower.starts_with("https://") || lower.starts_with("http://")) {
        return None;
    }
    let path = lower.split(['?', '#']).next().unwrap_or("");
    let ext = path.rsplit_once('.').map_or("", |(_, e)| e);
    media_of_ext(ext)
}

/// The element for media at `url` (already a safe http(s) address).
fn media_html(kind: Media, url: &str, alt: &str, out: &mut String) {
    let src = escape(url);
    match kind {
        Media::Image => out.push_str(&format!(
            "<a class=\"cv-img\" href=\"{src}\" data-lightbox-src=\"{src}\" target=\"_blank\" rel=\"noopener noreferrer\"><img src=\"{src}\" alt=\"{}\" loading=\"lazy\" decoding=\"async\" referrerpolicy=\"no-referrer\"></a>",
            escape(alt)
        )),
        Media::Audio => {
            let name = if alt.is_empty() { media_basename(url) } else { alt };
            media_trigger_html(Media::Audio, url, name, None, out);
        }
        Media::Video => out.push_str(&format!(
            "<video class=\"cv-video\" src=\"{src}\" controls preload=\"metadata\" playsinline referrerpolicy=\"no-referrer\"></video>"
        )),
        Media::Pdf => {
            let name = url
                .rsplit('/')
                .next()
                .unwrap_or("documento.pdf")
                .split(['?', '#'])
                .next()
                .unwrap_or("");
            out.push_str(&format!(
                "<span class=\"cv-pdf\" data-src=\"{src}\"><a href=\"{src}\" target=\"_blank\" rel=\"noopener noreferrer\">PDF · {}</a></span>",
                escape(if alt.is_empty() { name } else { alt })
            ));
        }
    }
}

fn local_image_html(path: &str, alt: &str, out: &mut String) {
    let media_url = local_media_url(path);
    let src = escape(&media_url);
    out.push_str(&format!(
        "<a class=\"cv-img cv-img-local\" href=\"{src}\" data-lightbox-src=\"{src}\" data-file-path=\"{}\"><img src=\"{src}\" alt=\"{}\" loading=\"lazy\" decoding=\"async\"></a>",
        escape(path),
        escape(alt)
    ));
}

struct Table {
    align: Vec<Alignment>,
    head: bool,
    col: usize,
}

enum OpenLink {
    Anchor,
    Inert,
    ImageFallback { tag: &'static str },
}

/// Markdown as safe HTML for Web and GTK chat bubbles.
pub fn to_html(text: &str) -> String {
    let mut out = String::with_capacity(text.len() * 2);
    let mut code: Option<(String, String)> = None;
    let mut tables: Vec<Table> = Vec::new();
    let mut links: Vec<OpenLink> = Vec::new();
    let mut media: Option<(Media, String, String)> = None;
    let mut local_media: Option<(Media, String, String)> = None;
    let mut link_media: Vec<Option<(Media, String, Option<String>)>> = Vec::new();

    for event in TextMergeStream::new(Parser::new_ext(text, options())) {
        if let Some((_, _, alt)) = &mut media {
            match event {
                Event::Text(t) | Event::Code(t) => alt.push_str(&t),
                Event::End(TagEnd::Image) => {
                    let (kind, url, alt) =
                        media.take().unwrap_or((Media::Image, String::new(), String::new()));
                    media_html(kind, &url, &alt, &mut out);
                }
                _ => {}
            }
            continue;
        }
        if let Some((_, _, alt)) = &mut local_media {
            match event {
                Event::Text(t) | Event::Code(t) => alt.push_str(&t),
                Event::End(TagEnd::Image) => {
                    let (kind, path, alt) =
                        local_media.take().unwrap_or((Media::Image, String::new(), String::new()));
                    if kind == Media::Image {
                        local_image_html(&path, &alt, &mut out);
                    } else {
                        let url = local_media_url(&path);
                        let name = if alt.is_empty() { media_basename(&path) } else { &alt };
                        media_trigger_html(kind, &url, name, Some(&path), &mut out);
                    }
                }
                _ => {}
            }
            continue;
        }
        if let Some((_, body)) = &mut code {
            match event {
                Event::Text(t) => body.push_str(&t),
                Event::End(TagEnd::CodeBlock) => {
                    let (lang, body) = code.take().unwrap_or_default();
                    code_block(&lang, body.strip_suffix('\n').unwrap_or(&body), &mut out);
                }
                _ => {}
            }
            continue;
        }
        match event {
            Event::Start(tag) => match tag {
                Tag::Paragraph => out.push_str("<p>"),
                Tag::Heading { level, .. } => {
                    out.push_str(&format!("<h{} class=\"cv-h\">", heading(level)));
                }
                Tag::BlockQuote(None) => out.push_str("<blockquote>"),
                Tag::BlockQuote(Some(kind)) => {
                    let (class, kind_upper, title, svg) = alert(kind);
                    out.push_str(&format!(
                        "<blockquote class=\"cv-alert cv-alert-{class}\" data-alert=\"{kind_upper}\"><p class=\"cv-alert-t\">{svg}<span>{title}</span></p>"
                    ));
                }
                Tag::CodeBlock(kind) => {
                    let lang = match kind {
                        CodeBlockKind::Fenced(info) => code_lang(&info),
                        CodeBlockKind::Indented => String::new(),
                    };
                    code = Some((lang, String::new()));
                }
                Tag::HtmlBlock => out.push_str("<div class=\"cv-raw\">"),
                Tag::List(Some(1)) => out.push_str("<ol>"),
                Tag::List(Some(start)) => out.push_str(&format!("<ol start=\"{start}\">")),
                Tag::List(None) => out.push_str("<ul>"),
                Tag::Item => out.push_str("<li>"),
                Tag::FootnoteDefinition(name) => {
                    out.push_str(&format!("<div class=\"cv-fn\"><sup>{}</sup> ", escape(&name)));
                }
                Tag::Table(align) => {
                    out.push_str(&format!(
                        "<div class=\"cv-table\" data-cv-blk=\"table\"><div class=\"cv-tbl-head\" contenteditable=\"false\"><span class=\"cv-tbl-lbl\">Tabla</span><div class=\"cv-tbl-acts\"><button type=\"button\" class=\"cv-cp-btn\" data-cv-blk-copy=\"rendered\" title=\"Copiar tabla limpia\">{COPY_ICO_SVG}<span>Copiar</span></button><button type=\"button\" class=\"cv-cp-btn cv-cp-md\" data-cv-blk-copy=\"markdown\" title=\"Copiar tabla como Markdown\">MD</button></div></div><div class=\"cv-tbl-scroll\"><table>"
                    ));
                    tables.push(Table {
                        align,
                        head: false,
                        col: 0,
                    });
                }
                Tag::TableHead => {
                    out.push_str("<thead><tr>");
                    if let Some(t) = tables.last_mut() {
                        t.head = true;
                        t.col = 0;
                    }
                }
                Tag::TableRow => {
                    out.push_str("<tr>");
                    if let Some(t) = tables.last_mut() {
                        t.col = 0;
                    }
                }
                Tag::TableCell => {
                    let (cell, align) = tables.last().map_or(("td", Alignment::None), |t| {
                        (
                            if t.head { "th" } else { "td" },
                            t.align.get(t.col).copied().unwrap_or(Alignment::None),
                        )
                    });
                    let class = match align {
                        Alignment::Center => " class=\"cv-c\"",
                        Alignment::Right => " class=\"cv-r\"",
                        Alignment::Left | Alignment::None => "",
                    };
                    out.push_str(&format!("<{cell}{class}>"));
                }
                Tag::Emphasis => out.push_str("<em>"),
                Tag::Strong => out.push_str("<strong>"),
                Tag::Strikethrough => out.push_str("<del>"),
                Tag::Superscript => out.push_str("<sup>"),
                Tag::Subscript => out.push_str("<sub>"),
                Tag::Link {
                    link_type,
                    dest_url,
                    title,
                    ..
                } => {
                    if let Some(href) = safe_href(&dest_url, link_type) {
                        out.push_str(&anchor_web(&href, &title));
                        link_media.push(media_of(&href).map(|m| (m, href, None)));
                        links.push(OpenLink::Anchor);
                    } else if let Some(f) = parse_file_ref(&dest_url) {
                        out.push_str(&anchor_file(&f, &title));
                        let lm = local_media_of(&f.path)
                            .filter(|k| matches!(k, Media::Image | Media::Audio | Media::Video))
                            .map(|k| (k, local_media_url(&f.path), Some(f.path.clone())));
                        link_media.push(lm);
                        links.push(OpenLink::Anchor);
                    } else {
                        out.push_str(&format!(
                            "<span class=\"cv-link\" title=\"{}\">",
                            escape(&dest_url)
                        ));
                        link_media.push(None);
                        links.push(OpenLink::Inert);
                    }
                }
                Tag::Image {
                    link_type,
                    dest_url,
                    ..
                } => {
                    if let (Some(href), Some(kind)) =
                        (safe_href(&dest_url, link_type), media_of(&dest_url))
                    {
                        media = Some((kind, href, String::new()));
                        continue;
                    }
                    if let Some(f) = parse_file_ref(&dest_url)
                        && let Some(kind) = local_media_of(&f.path)
                        && matches!(kind, Media::Image | Media::Audio | Media::Video)
                    {
                        local_media = Some((kind, f.path, String::new()));
                        continue;
                    }
                    match safe_href(&dest_url, link_type) {
                        Some(href) => {
                            out.push_str(&format!(
                                "<a class=\"cv-img\" href=\"{}\" target=\"_blank\" rel=\"noopener noreferrer\">{IMG_ICO_SVG} ",
                                escape(&href)
                            ));
                            links.push(OpenLink::ImageFallback { tag: "a" });
                        }
                        None => {
                            out.push_str(&format!("<span class=\"cv-img\">{IMG_ICO_SVG} "));
                            links.push(OpenLink::ImageFallback { tag: "span" });
                        }
                    }
                }
                Tag::DefinitionList
                | Tag::DefinitionListTitle
                | Tag::DefinitionListDefinition
                | Tag::MetadataBlock(_) => {}
            },
            Event::End(tag) => match tag {
                TagEnd::Paragraph => out.push_str("</p>"),
                TagEnd::Heading(level) => out.push_str(&format!("</h{}>", heading(level))),
                TagEnd::BlockQuote(_) => out.push_str("</blockquote>"),
                TagEnd::HtmlBlock => out.push_str("</div>"),
                TagEnd::List(ordered) => out.push_str(if ordered { "</ol>" } else { "</ul>" }),
                TagEnd::Item => out.push_str("</li>"),
                TagEnd::FootnoteDefinition => out.push_str("</div>"),
                TagEnd::Table => {
                    out.push_str("</tbody></table></div></div>");
                    tables.pop();
                }
                TagEnd::TableHead => {
                    out.push_str("</tr></thead><tbody>");
                    if let Some(t) = tables.last_mut() {
                        t.head = false;
                    }
                }
                TagEnd::TableRow => out.push_str("</tr>"),
                TagEnd::TableCell => {
                    let cell = tables.last().map_or("td", |t| if t.head { "th" } else { "td" });
                    out.push_str(&format!("</{cell}>"));
                    if let Some(t) = tables.last_mut() {
                        t.col += 1;
                    }
                }
                TagEnd::Emphasis => out.push_str("</em>"),
                TagEnd::Strong => out.push_str("</strong>"),
                TagEnd::Strikethrough => out.push_str("</del>"),
                TagEnd::Superscript => out.push_str("</sup>"),
                TagEnd::Subscript => out.push_str("</sub>"),
                TagEnd::Link => {
                    match links.pop().unwrap_or(OpenLink::Inert) {
                        OpenLink::Anchor => out.push_str("</a>"),
                        OpenLink::Inert => out.push_str("</span>"),
                        OpenLink::ImageFallback { tag } => out.push_str(&format!("</{tag}>")),
                    }
                    if let Some(Some((kind, href, local_path))) = link_media.pop() {
                        if let Some(lp) = local_path {
                            media_trigger_html(kind, &href, media_basename(&lp), Some(&lp), &mut out);
                        } else {
                            media_html(kind, &href, "", &mut out);
                        }
                    }
                }
                TagEnd::Image => {
                    if let Some(OpenLink::ImageFallback { tag }) = links.pop() {
                        out.push_str(&format!("</{tag}>"));
                    }
                }
                TagEnd::CodeBlock
                | TagEnd::DefinitionList
                | TagEnd::DefinitionListTitle
                | TagEnd::DefinitionListDefinition
                | TagEnd::MetadataBlock(_) => {}
            },
            Event::Text(t) => {
                if links.is_empty() {
                    linkify(&t, &mut out);
                } else {
                    out.push_str(&escape(&t));
                }
            }
            Event::Code(t) => {
                out.push_str("<code>");
                out.push_str(&escape(&t));
                out.push_str("</code>");
                if links.is_empty() {
                    let cand = t.trim();
                    if let Some(href) = safe_href(cand, LinkType::Inline)
                        && let Some(kind) = media_of(&href)
                        && matches!(kind, Media::Image | Media::Audio | Media::Video)
                    {
                        media_trigger_html(kind, &href, media_basename(&href), None, &mut out);
                    } else if let Some((kind, path)) = parse_code_media_path(cand) {
                        let url = local_media_url(&path);
                        media_trigger_html(kind, &url, media_basename(&path), Some(&path), &mut out);
                    }
                }
            }
            Event::InlineMath(t) => {
                let esc = escape(&t);
                out.push_str(&format!(
                    "<span class=\"cv-math cv-math-inline\" data-tex=\"{esc}\"><code>{esc}</code></span>"
                ));
            }
            Event::DisplayMath(t) => {
                let esc = escape(&t);
                out.push_str(&format!(
                    "<div class=\"cv-math cv-math-block\" data-tex=\"{esc}\"><code>{esc}</code></div>"
                ));
            }
            Event::InlineHtml(t) => {
                let tag: String = t
                    .chars()
                    .filter(|c| !c.is_whitespace())
                    .collect::<String>()
                    .to_ascii_lowercase();
                if matches!(tag.as_str(), "<br>" | "<br/>") {
                    out.push_str("<br>");
                } else {
                    out.push_str(&escape(&t));
                }
            }
            Event::Html(t) => out.push_str(&escape(&t)),
            Event::FootnoteReference(name) => {
                out.push_str(&format!("<sup class=\"cv-fnref\">[{}]</sup>", escape(&name)));
            }
            Event::SoftBreak | Event::HardBreak => out.push_str("<br>"),
            Event::Rule => out.push_str("<hr>"),
            Event::TaskListMarker(done) => out.push_str(if done {
                "<input type=\"checkbox\" class=\"cv-cb cv-cb-done\" disabled checked> "
            } else {
                "<input type=\"checkbox\" class=\"cv-cb\" disabled> "
            }),
        }
    }
    if let Some((lang, body)) = code.take() {
        code_block(&lang, &body, &mut out);
    }
    out
}

/// Clean text for a clipboard: paragraphs apart, «•»/«1.» bullets, «☑»/«☐» tasks, code
/// as is, table cells split by tabs, quotes with «> », links as «text (address)».
pub fn to_plain(text: &str) -> String {
    struct List {
        next: Option<u64>,
    }
    let mut stack: Vec<String> = vec![String::new()];
    let mut lists: Vec<List> = Vec::new();
    let mut cell = 0usize;
    let mut link: Option<(String, usize)> = None;
    let mut code = false;
    let push = |stack: &mut Vec<String>, s: &str| {
        if let Some(top) = stack.last_mut() {
            top.push_str(s);
        }
    };
    let blank = |stack: &mut Vec<String>| {
        if let Some(top) = stack.last_mut() {
            if top.is_empty() || top.ends_with("\n\n") {
                return;
            }
            top.push_str(if top.ends_with('\n') { "\n" } else { "\n\n" });
        }
    };
    for event in TextMergeStream::new(Parser::new_ext(text, options())) {
        match event {
            Event::Start(tag) => match tag {
                Tag::Paragraph => {
                    if lists.is_empty() {
                        blank(&mut stack);
                    }
                }
                Tag::Heading { .. } => blank(&mut stack),
                Tag::BlockQuote(kind) => {
                    blank(&mut stack);
                    let mut inner = String::new();
                    if let Some(k) = kind {
                        inner.push_str(alert(k).2);
                        inner.push('\n');
                    }
                    stack.push(inner);
                }
                Tag::CodeBlock(_) => {
                    blank(&mut stack);
                    code = true;
                }
                Tag::List(start) => {
                    if lists.is_empty() {
                        blank(&mut stack);
                    } else if let Some(top) = stack.last_mut()
                        && !top.ends_with('\n')
                    {
                        top.push('\n');
                    }
                    lists.push(List { next: start });
                }
                Tag::Item => {
                    if let Some(top) = stack.last_mut()
                        && !top.is_empty()
                        && !top.ends_with('\n')
                    {
                        top.push('\n');
                    }
                    let indent = "  ".repeat(lists.len().saturating_sub(1));
                    let marker = match lists.last_mut() {
                        Some(List { next: Some(n) }) => {
                            let m = format!("{n}. ");
                            *n += 1;
                            m
                        }
                        _ => "• ".to_owned(),
                    };
                    push(&mut stack, &indent);
                    push(&mut stack, &marker);
                }
                Tag::Table(_) => blank(&mut stack),
                Tag::TableHead | Tag::TableRow => cell = 0,
                Tag::TableCell => {
                    if cell > 0 {
                        push(&mut stack, "\t");
                    }
                    cell += 1;
                }
                Tag::Link {
                    link_type,
                    dest_url,
                    ..
                } => {
                    let href = safe_href(&dest_url, link_type)
                        .or_else(|| parse_file_ref(&dest_url).map(|f| f.copy_target))
                        .unwrap_or_default();
                    let at = stack.last().map_or(0, String::len);
                    link = Some((href, at));
                }
                Tag::FootnoteDefinition(name) => {
                    blank(&mut stack);
                    push(&mut stack, &format!("[{name}] "));
                }
                _ => {}
            },
            Event::End(tag) => match tag {
                TagEnd::Paragraph | TagEnd::Heading(_) | TagEnd::FootnoteDefinition => {
                    if lists.is_empty() {
                        blank(&mut stack);
                    }
                }
                TagEnd::BlockQuote(_) => {
                    let inner = stack.pop().unwrap_or_default();
                    for line in inner.trim_end().lines() {
                        push(&mut stack, if line.is_empty() { ">\n" } else { "> " });
                        if !line.is_empty() {
                            push(&mut stack, line);
                            push(&mut stack, "\n");
                        }
                    }
                    blank(&mut stack);
                }
                TagEnd::CodeBlock => {
                    code = false;
                    blank(&mut stack);
                }
                TagEnd::List(_) => {
                    lists.pop();
                    if lists.is_empty() {
                        blank(&mut stack);
                    }
                }
                TagEnd::TableHead | TagEnd::TableRow => push(&mut stack, "\n"),
                TagEnd::Table => blank(&mut stack),
                TagEnd::Link => {
                    if let Some((href, at)) = link.take()
                        && !href.is_empty()
                    {
                        let shown = stack
                            .last()
                            .and_then(|s| s.get(at..))
                            .unwrap_or("")
                            .trim();
                        if shown != href && !shown.is_empty() {
                            push(&mut stack, &format!(" ({href})"));
                        } else if shown.is_empty() {
                            push(&mut stack, &href);
                        }
                    }
                }
                _ => {}
            },
            Event::Text(t) | Event::Code(t) | Event::InlineMath(t) | Event::DisplayMath(t) => {
                if code {
                    push(&mut stack, &t);
                } else {
                    push(&mut stack, &t);
                }
            }
            Event::InlineHtml(t) => {
                let tag: String = t
                    .chars()
                    .filter(|c| !c.is_whitespace())
                    .collect::<String>()
                    .to_ascii_lowercase();
                if matches!(tag.as_str(), "<br>" | "<br/>") {
                    push(&mut stack, " ");
                } else {
                    push(&mut stack, &t);
                }
            }
            Event::Html(t) => push(&mut stack, &t),
            Event::SoftBreak | Event::HardBreak => push(&mut stack, "\n"),
            Event::Rule => {
                blank(&mut stack);
                push(&mut stack, "---");
                blank(&mut stack);
            }
            Event::FootnoteReference(name) => push(&mut stack, &format!("[{name}]")),
            Event::TaskListMarker(done) => {
                if let Some(top) = stack.last_mut()
                    && top.ends_with("• ")
                {
                    let len = top.len() - "• ".len();
                    top.truncate(len);
                }
                push(&mut stack, if done { "☑ " } else { "☐ " });
            }
        }
    }
    stack.pop().unwrap_or_default().trim_end().to_owned()
}

/// What a piece of highlighted code is; views map it to a color.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Tok {
    Plain,
    Keyword,
    String,
    Number,
    Comment,
    Function,
    Kind,
    Added,
    Removed,
    Meta,
}

impl Tok {
    /// CSS class suffix for the HTML view (`tk-kw`, …); empty for plain text.
    pub fn class(self) -> &'static str {
        match self {
            Tok::Plain => "",
            Tok::Keyword => "kw",
            Tok::String => "str",
            Tok::Number => "num",
            Tok::Comment => "com",
            Tok::Function => "fn",
            Tok::Kind => "ty",
            Tok::Added => "add",
            Tok::Removed => "del",
            Tok::Meta => "meta",
        }
    }
}

#[derive(Clone, Copy, PartialEq)]
enum Lang {
    Rust,
    Js,
    Jsx,
    Python,
    Shell,
    Json,
    Yaml,
    Toml,
    Conf,
    Go,
    CLike,
    Sql,
    Css,
    Markup,
    GraphQl,
    Ruby,
    Markdown,
    Diff,
    Plain,
}

fn lang_of(name: &str, body: &str) -> Lang {
    match name {
        "rust" | "rs" => Lang::Rust,
        "jsx" | "tsx" => Lang::Jsx,
        "js" | "javascript" | "ts" | "typescript" | "mjs" | "cjs" => Lang::Js,
        "py" | "python" | "python3" => Lang::Python,
        "sh" | "bash" | "zsh" | "shell" | "console" | "shellsession" | "fish" => Lang::Shell,
        "json" | "jsonc" | "json5" | "jsonl" => Lang::Json,
        "yaml" | "yml" => Lang::Yaml,
        "toml" => Lang::Toml,
        "ini" | "env" | "dotenv" | "conf" | "nginx" | "dockerfile" | "make" | "makefile" => {
            Lang::Conf
        }
        "go" | "golang" => Lang::Go,
        "c" | "h" | "cpp" | "c++" | "hpp" | "java" | "kotlin" | "kt" | "swift" | "cs" | "csharp"
        | "dart" | "php" | "scala" => Lang::CLike,
        "sql" | "psql" | "sqlite" | "postgres" | "postgresql" | "mysql" => Lang::Sql,
        "css" | "scss" | "less" => Lang::Css,
        "html" | "xml" | "svg" | "vue" | "svelte" => Lang::Markup,
        "graphql" | "gql" => Lang::GraphQl,
        "rb" | "ruby" => Lang::Ruby,
        "md" | "markdown" => Lang::Markdown,
        "diff" | "patch" => Lang::Diff,
        "" if looks_like_diff(body) => Lang::Diff,
        _ => Lang::Plain,
    }
}

fn looks_like_diff(body: &str) -> bool {
    let lines: Vec<&str> = body.lines().filter(|l| !l.is_empty()).collect();
    lines
        .iter()
        .any(|l| l.starts_with("@@") || l.starts_with("+++ ") || l.starts_with("--- "))
        && lines.iter().all(|l| {
            l.starts_with(['+', '-', ' ', '@'])
                || l.starts_with("diff ")
                || l.starts_with("index ")
        })
}

fn keywords(lang: Lang) -> &'static [&'static str] {
    match lang {
        Lang::Rust => &[
            "as", "async", "await", "break", "const", "continue", "crate", "dyn", "else", "enum",
            "extern", "false", "fn", "for", "if", "impl", "in", "let", "loop", "match", "mod",
            "move", "mut", "pub", "ref", "return", "self", "Self", "static", "struct", "super",
            "trait", "true", "type", "unsafe", "use", "where", "while", "Some", "None", "Ok",
            "Err",
        ],
        Lang::Js | Lang::Jsx => &[
            "async", "await", "break", "case", "catch", "class", "const", "continue", "default",
            "delete", "do", "else", "export", "extends", "false", "finally", "for", "from",
            "function", "if", "import", "in", "instanceof", "let", "new", "null", "of", "return",
            "static", "super", "switch", "this", "throw", "true", "try", "typeof", "undefined",
            "var", "void", "while", "yield", "interface", "type", "enum", "implements", "readonly",
            "as", "declare", "namespace", "private", "public", "protected", "satisfies",
        ],
        Lang::Python => &[
            "and", "as", "assert", "async", "await", "break", "class", "continue", "def", "del",
            "elif", "else", "except", "False", "finally", "for", "from", "global", "if", "import",
            "in", "is", "lambda", "None", "nonlocal", "not", "or", "pass", "raise", "return",
            "True", "try", "while", "with", "yield", "self", "match", "case",
        ],
        Lang::Shell => &[
            "if", "then", "else", "elif", "fi", "for", "while", "until", "do", "done", "case",
            "esac", "in", "function", "return", "export", "local", "readonly", "set", "unset",
            "exit", "source", "trap", "shift",
        ],
        Lang::Json => &["true", "false", "null"],
        Lang::Yaml | Lang::Toml | Lang::Conf => &["true", "false", "null", "yes", "no", "on", "off"],
        Lang::Go => &[
            "break", "case", "chan", "const", "continue", "default", "defer", "else", "fallthrough",
            "for", "func", "go", "goto", "if", "import", "interface", "map", "package", "range",
            "return", "select", "struct", "switch", "type", "var", "nil", "true", "false",
        ],
        Lang::CLike => &[
            "auto", "break", "case", "catch", "class", "const", "continue", "default", "delete",
            "do", "else", "enum", "extends", "extern", "false", "final", "for", "fun", "func",
            "if", "implements", "import", "include", "interface", "let", "namespace", "new", "null",
            "nullptr", "override", "package", "private", "protected", "public", "return", "static",
            "struct", "switch", "template", "this", "throw", "true", "try", "typedef", "using",
            "val", "var", "virtual", "void", "while", "self",
        ],
        Lang::Sql => &[
            "select", "from", "where", "insert", "into", "values", "update", "set", "delete",
            "join", "left", "right", "inner", "outer", "on", "group", "by", "order", "limit",
            "offset", "having", "create", "table", "index", "view", "drop", "alter", "add",
            "primary", "key", "foreign", "references", "not", "null", "and", "or", "as",
            "distinct", "union", "all", "case", "when", "then", "else", "end", "in", "is", "like",
            "exists", "default", "begin", "commit", "with", "returning", "asc", "desc",
        ],
        Lang::GraphQl => &[
            "query", "mutation", "subscription", "fragment", "on", "type", "interface", "union",
            "enum", "input", "scalar", "extend", "implements", "directive", "schema", "true",
            "false", "null", "repeatable",
        ],
        Lang::Ruby => &[
            "alias", "and", "begin", "break", "case", "class", "def", "defined?", "do", "else",
            "elsif", "end", "ensure", "false", "for", "if", "in", "module", "next", "nil", "not",
            "or", "redo", "rescue", "retry", "return", "self", "super", "then", "true", "undef",
            "unless", "until", "when", "while", "yield", "require", "require_relative", "attr_reader",
            "attr_writer", "attr_accessor", "private", "protected", "public",
        ],
        Lang::Css | Lang::Markup | Lang::Markdown | Lang::Diff | Lang::Plain => &[],
    }
}

/// Collects tokens, merging neighbors of the same kind.
struct Tokens(Vec<(Tok, String)>);

impl Tokens {
    fn push(&mut self, kind: Tok, text: &str) {
        if text.is_empty() {
            return;
        }
        match self.0.last_mut() {
            Some((last, body)) if *last == kind => body.push_str(text),
            _ => self.0.push((kind, text.to_owned())),
        }
    }
}

fn prev_non_ws(chars: &[char], i: usize) -> Option<char> {
    let mut k = i;
    while k > 0 {
        k -= 1;
        if let Some(&c) = chars.get(k)
            && !c.is_whitespace()
        {
            return Some(c);
        }
    }
    None
}

/// Fenced code split into highlighted pieces; concatenated, they are exactly `body`.
/// Unknown languages come back as one plain piece.
pub fn tokens(lang_name: &str, body: &str) -> Vec<(Tok, String)> {
    let lang = lang_of(lang_name, body);
    let mut out = Tokens(Vec::new());
    match lang {
        Lang::Plain => {
            out.push(Tok::Plain, body);
            return out.0;
        }
        Lang::Diff => {
            for (i, line) in body.split('\n').enumerate() {
                if i > 0 {
                    out.push(Tok::Plain, "\n");
                }
                let kind = if line.starts_with("+++")
                    || line.starts_with("---")
                    || line.starts_with("@@")
                    || line.starts_with("diff ")
                {
                    Tok::Meta
                } else if line.starts_with('+') {
                    Tok::Added
                } else if line.starts_with('-') {
                    Tok::Removed
                } else {
                    Tok::Plain
                };
                out.push(kind, line);
            }
            return out.0;
        }
        Lang::Markdown => {
            for (i, line) in body.split('\n').enumerate() {
                if i > 0 {
                    out.push(Tok::Plain, "\n");
                }
                let trimmed = line.trim_start();
                if trimmed.starts_with('#') {
                    out.push(Tok::Keyword, line);
                } else if trimmed.starts_with('>') {
                    out.push(Tok::Comment, line);
                } else if trimmed.starts_with("```") || trimmed.starts_with("~~~") {
                    out.push(Tok::Meta, line);
                } else {
                    out.push(Tok::Plain, line);
                }
            }
            return out.0;
        }
        _ => {}
    }

    let words = keywords(lang);
    let chars: Vec<char> = body.chars().collect();
    let text = |from: usize, to: usize| {
        chars
            .get(from..to.min(chars.len()))
            .map(|s| s.iter().collect::<String>())
            .unwrap_or_default()
    };
    let line_comment: &[&str] = match lang {
        Lang::Python | Lang::Shell | Lang::Yaml | Lang::Toml | Lang::Conf | Lang::GraphQl | Lang::Ruby => {
            &["#"]
        }
        Lang::Sql => &["--"],
        Lang::Json | Lang::Css | Lang::Markup => &[],
        _ => &["//"],
    };
    let block_comment = matches!(
        lang,
        Lang::Rust | Lang::Js | Lang::Jsx | Lang::Go | Lang::CLike | Lang::Css | Lang::Sql
    );
    let starts =
        |i: usize, s: &str| s.chars().enumerate().all(|(k, c)| chars.get(i + k) == Some(&c));
    let mut line_start = true;
    let mut i = 0;

    while let Some(&c) = chars.get(i) {
        // Comments.
        if let Some(mark) = line_comment.iter().find(|m| starts(i, m)) {
            let word_start = i == 0 || chars.get(i - 1).is_some_and(|p| p.is_whitespace());
            if *mark != "#" || word_start {
                let end = chars
                    .get(i..)
                    .unwrap_or_default()
                    .iter()
                    .position(|&c| c == '\n')
                    .map_or(chars.len(), |n| i + n);
                out.push(Tok::Comment, &text(i, end));
                i = end;
                continue;
            }
        }
        if block_comment && starts(i, "/*") {
            let end = (i + 2..chars.len())
                .find(|&k| starts(k, "*/"))
                .map_or(chars.len(), |k| k + 2);
            out.push(Tok::Comment, &text(i, end));
            i = end;
            continue;
        }
        if lang == Lang::Markup && starts(i, "<!--") {
            let end = (i + 4..chars.len())
                .find(|&k| starts(k, "-->"))
                .map_or(chars.len(), |k| k + 3);
            out.push(Tok::Comment, &text(i, end));
            i = end;
            continue;
        }

        // Rust attributes: `#[...]` / `#![...]`
        if lang == Lang::Rust && c == '#' && (chars.get(i + 1) == Some(&'[') || (chars.get(i + 1) == Some(&'!') && chars.get(i + 2) == Some(&'['))) {
            let mut depth = 0usize;
            let mut k = i;
            while let Some(&ch) = chars.get(k) {
                if ch == '[' {
                    depth += 1;
                } else if ch == ']' {
                    depth = depth.saturating_sub(1);
                    if depth == 0 {
                        k += 1;
                        break;
                    }
                }
                k += 1;
            }
            out.push(Tok::Meta, &text(i, k.min(chars.len())));
            i = k.min(chars.len());
            line_start = false;
            continue;
        }

        // Rust lifetimes: `'a`, `'static`, `'_`
        if lang == Lang::Rust
            && c == '\''
            && chars.get(i + 1).is_some_and(|n| n.is_alphabetic() || *n == '_')
            && chars.get(i + 2) != Some(&'\'')
        {
            let end = (i + 1..chars.len())
                .find(|&k| !chars.get(k).is_some_and(|ch| ch.is_alphanumeric() || *ch == '_'))
                .unwrap_or(chars.len());
            if chars.get(end) != Some(&'\'') {
                out.push(Tok::Meta, &text(i, end));
                i = end;
                line_start = false;
                continue;
            }
        }

        // TOML `[section]` / `[[array]]` headers
        if lang == Lang::Toml && line_start && c == '[' {
            let end = chars
                .get(i..)
                .unwrap_or_default()
                .iter()
                .position(|&ch| ch == '\n')
                .map_or(chars.len(), |n| i + n);
            out.push(Tok::Meta, &text(i, end));
            i = end;
            line_start = false;
            continue;
        }

        // YAML document markers `---` / `...` and anchors `&name` / `*name`
        if lang == Lang::Yaml {
            if line_start && (starts(i, "---") || starts(i, "...")) {
                out.push(Tok::Meta, &text(i, i + 3));
                i += 3;
                line_start = false;
                continue;
            }
            if matches!(c, '&' | '*') && chars.get(i + 1).is_some_and(|ch| ch.is_alphanumeric() || *ch == '_') {
                let end = (i + 1..chars.len())
                    .find(|&k| !chars.get(k).is_some_and(|ch| ch.is_alphanumeric() || matches!(ch, '_' | '-')))
                    .unwrap_or(chars.len());
                out.push(Tok::Meta, &text(i, end));
                i = end;
                line_start = false;
                continue;
            }
        }

        // GraphQL directives `@dir` and variables `$var`
        if lang == Lang::GraphQl && matches!(c, '@' | '$') && chars.get(i + 1).is_some_and(|ch| ch.is_alphabetic() || *ch == '_') {
            let end = (i + 1..chars.len())
                .find(|&k| !chars.get(k).is_some_and(|ch| ch.is_alphanumeric() || *ch == '_'))
                .unwrap_or(chars.len());
            out.push(if c == '@' { Tok::Meta } else { Tok::Kind }, &text(i, end));
            i = end;
            line_start = false;
            continue;
        }

        // Ruby symbols `:sym` and instance/class vars `@var`
        if lang == Lang::Ruby {
            if c == ':'
                && chars.get(i + 1).is_some_and(|ch| ch.is_alphabetic() || *ch == '_')
                && !chars.get(i.wrapping_sub(1)).is_some_and(|p| p.is_alphanumeric() || *p == ':')
            {
                let end = (i + 1..chars.len())
                    .find(|&k| !chars.get(k).is_some_and(|ch| ch.is_alphanumeric() || *ch == '_'))
                    .unwrap_or(chars.len());
                out.push(Tok::Meta, &text(i, end));
                i = end;
                line_start = false;
                continue;
            }
            if c == '@' && chars.get(i + 1).is_some_and(|ch| ch.is_alphabetic() || matches!(ch, '_' | '@')) {
                let end = (i + 1..chars.len())
                    .find(|&k| !chars.get(k).is_some_and(|ch| ch.is_alphanumeric() || matches!(ch, '_' | '@')))
                    .unwrap_or(chars.len());
                out.push(Tok::Kind, &text(i, end));
                i = end;
                line_start = false;
                continue;
            }
        }

        // Regex literals `/pattern/flags` in JS / JSX / Ruby
        if matches!(lang, Lang::Js | Lang::Jsx | Lang::Ruby)
            && c == '/'
            && chars.get(i + 1).is_some_and(|&n| n != '/' && n != '*' && n != '\n')
            && prev_non_ws(&chars, i).is_none_or(|p| matches!(p, '(' | '[' | '{' | ',' | ';' | '=' | ':' | '!' | '&' | '|' | '?' | '~' | '\n'))
        {
            let mut k = i + 1;
            let mut in_class = false;
            let mut closed = false;
            while let Some(&d) = chars.get(k) {
                if d == '\\' {
                    k += 2;
                    continue;
                }
                if d == '[' {
                    in_class = true;
                } else if d == ']' {
                    in_class = false;
                } else if d == '/' && !in_class {
                    k += 1;
                    while chars.get(k).is_some_and(|f| f.is_ascii_alphabetic()) {
                        k += 1;
                    }
                    closed = true;
                    break;
                } else if d == '\n' {
                    break;
                }
                k += 1;
            }
            if closed {
                out.push(Tok::String, &text(i, k.min(chars.len())));
                i = k.min(chars.len());
                line_start = false;
                continue;
            }
        }

        // Strings.
        let quote = match c {
            '"' => true,
            '\'' => {
                lang != Lang::Rust
                    || chars.get(i + 2) == Some(&'\'')
                    || chars.get(i + 1) == Some(&'\\')
            }
            '`' => matches!(lang, Lang::Js | Lang::Jsx | Lang::Shell | Lang::Go),
            _ => false,
        };
        if quote && lang != Lang::Markup {
            let triple = matches!(lang, Lang::Python | Lang::Toml)
                && starts(i, &c.to_string().repeat(3));
            let mut k = i + if triple { 3 } else { 1 };
            while let Some(&d) = chars.get(k) {
                if d == '\\' {
                    k += 2;
                    continue;
                }
                if triple {
                    if starts(k, &c.to_string().repeat(3)) {
                        k += 3;
                        break;
                    }
                } else if d == c {
                    k += 1;
                    break;
                } else if d == '\n' && c != '`' {
                    break;
                }
                k += 1;
            }
            let end = k.min(chars.len());
            let is_key = matches!(lang, Lang::Json)
                && chars
                    .get(end..)
                    .unwrap_or_default()
                    .iter()
                    .find(|c| !c.is_whitespace())
                    == Some(&':');
            out.push(if is_key { Tok::Function } else { Tok::String }, &text(i, end));
            i = end;
            line_start = false;
            continue;
        }

        // Markup & JSX tags (`<div ...>`, `</Component>`, `<MyComp`)
        if lang == Lang::Markup && c == '<' {
            let end = chars
                .get(i..)
                .unwrap_or_default()
                .iter()
                .position(|&c| c == '>')
                .map_or(chars.len(), |n| i + n + 1);
            out.push(Tok::Keyword, &text(i, end));
            i = end;
            continue;
        }
        if lang == Lang::Jsx
            && c == '<'
            && chars
                .get(i + 1)
                .is_some_and(|n| n.is_alphabetic() || *n == '/' || *n == '>')
        {
            let mut k = i + 1;
            if chars.get(k) == Some(&'/') {
                k += 1;
            }
            let name_start = k;
            while chars
                .get(k)
                .is_some_and(|ch| ch.is_alphanumeric() || matches!(ch, '_' | '-' | '.'))
            {
                k += 1;
            }
            if k > name_start {
                out.push(Tok::Plain, &text(i, name_start));
                let tag_name = text(name_start, k);
                let is_comp = tag_name.chars().next().is_some_and(char::is_uppercase);
                out.push(if is_comp { Tok::Kind } else { Tok::Keyword }, &tag_name);
                i = k;
                line_start = false;
                continue;
            }
        }

        // Numbers.
        if c.is_ascii_digit()
            && !chars
                .get(i.wrapping_sub(1))
                .is_some_and(|p| p.is_alphanumeric() || *p == '_')
        {
            let end = (i..chars.len())
                .find(|&k| {
                    !chars
                        .get(k)
                        .is_some_and(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | '_'))
                })
                .unwrap_or(chars.len());
            out.push(Tok::Number, &text(i, end));
            i = end;
            line_start = false;
            continue;
        }

        // Shell variables.
        if lang == Lang::Shell && c == '$' {
            let end = if chars.get(i + 1) == Some(&'{') {
                chars
                    .get(i..)
                    .unwrap_or_default()
                    .iter()
                    .position(|&c| c == '}')
                    .map_or(chars.len(), |n| i + n + 1)
            } else {
                (i + 1..chars.len())
                    .find(|&k| !chars.get(k).is_some_and(|c| c.is_alphanumeric() || *c == '_'))
                    .unwrap_or(chars.len())
            };
            out.push(Tok::Kind, &text(i, end));
            i = end;
            continue;
        }

        // Words.
        if c.is_alphabetic() || c == '_' || (lang == Lang::Css && c == '-') {
            let end = (i..chars.len())
                .find(|&k| {
                    !chars.get(k).is_some_and(|c| {
                        c.is_alphanumeric()
                            || *c == '_'
                            || (matches!(lang, Lang::Css | Lang::Shell | Lang::Yaml | Lang::Toml)
                                && *c == '-')
                    })
                })
                .unwrap_or(chars.len());
            let word = text(i, end);
            let next = chars
                .get(end..)
                .unwrap_or_default()
                .iter()
                .find(|c| **c != ' ')
                .copied();
            let is_kw = if lang == Lang::Sql {
                words.contains(&word.to_lowercase().as_str())
            } else {
                words.contains(&word.as_str())
            };
            let is_name = (lang == Lang::Shell && line_start)
                || ((next == Some('(') || (lang == Lang::Rust && next == Some('!')))
                    && lang != Lang::Css)
                || (lang == Lang::Css && next == Some(':'))
                || (matches!(lang, Lang::Conf | Lang::Toml)
                    && line_start
                    && matches!(next, Some('=' | ':')))
                || (lang == Lang::Yaml && next == Some(':'));
            let kind = if is_kw {
                Tok::Keyword
            } else if is_name {
                Tok::Function
            } else if word.chars().next().is_some_and(char::is_uppercase)
                && matches!(
                    lang,
                    Lang::Rust | Lang::Js | Lang::Jsx | Lang::Go | Lang::CLike | Lang::GraphQl | Lang::Ruby
                )
            {
                Tok::Kind
            } else {
                Tok::Plain
            };
            out.push(kind, &word);
            i = end;
            line_start = false;
            continue;
        }

        if c == '\n' {
            line_start = true;
        } else if !c.is_whitespace() && (lang != Lang::Shell || !matches!(c, '|' | ';' | '&' | '(')) {
            line_start = false;
        }
        let mut buf = [0u8; 4];
        out.push(Tok::Plain, c.encode_utf8(&mut buf));
        i += 1;
    }
    out.0
}

/// Fenced code as escaped HTML with `<span class="tk-…">` pieces.
pub fn highlight_html(lang: &str, body: &str) -> String {
    if body.len() > MAX_HIGHLIGHT_BYTES {
        return escape(body);
    }
    let mut out = String::with_capacity(body.len() * 2);
    for (kind, text) in tokens(lang, body) {
        match kind {
            Tok::Plain => out.push_str(&escape(&text)),
            kind => {
                out.push_str(&format!("<span class=\"tk-{}\">", kind.class()));
                out.push_str(&escape(&text));
                out.push_str("</span>");
            }
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn internet_and_local_images_render_cleanly_and_unsafe_stay_inert() {
        let img = to_html("Mira: ![captura del login](https://example.com/a/login.png?x=1)");
        assert!(
            img.contains("<img src=\"https://example.com/a/login.png?x=1\" alt=\"captura del login\" loading=\"lazy\""),
            "{img}"
        );
        assert!(img.contains("referrerpolicy=\"no-referrer\""));
        assert!(img.contains("data-lightbox-src=\"https://example.com/a/login.png?x=1\""));

        let video = to_html("![demo](https://example.com/demo.mp4)");
        assert!(
            video.contains("<video class=\"cv-video\" src=\"https://example.com/demo.mp4\" controls preload=\"metadata\""),
            "{video}"
        );
        let pdf = to_html("El informe: https://example.com/docs/informe.pdf.");
        assert!(pdf.contains("<span class=\"cv-pdf\" data-src=\"https://example.com/docs/informe.pdf\">"), "{pdf}");
        assert!(pdf.contains("PDF · informe.pdf"));

        // Local absolute images route through authenticated /chat/media?path=...
        let local_img = to_html("![shot](/tmp/demo/shot.png)");
        assert!(local_img.contains("src=\"/chat/media?path=/tmp/demo/shot.png\""), "{local_img}");
        let local_file_img = to_html("![shot](file:///tmp/a.png)");
        assert!(local_file_img.contains("src=\"/chat/media?path=/tmp/a.png\""), "{local_file_img}");

        // Non-image / data: URLs never inject raw img and never emit emoji 🖼
        let data_img = to_html("![x](data:image/png;base64,AAA)");
        assert!(!data_img.contains("<img") && !data_img.contains('🖼') && data_img.contains("cv-img-ico"), "{data_img}");

        let evil = to_html("![x\" onerror=\"alert(1)](https://example.com/a.png)");
        assert!(!evil.contains("onerror=\"alert"), "{evil}");
    }

    #[test]
    fn inline_media_buttons_render_for_local_and_remote_image_audio_video() {
        let local_vid = to_html("Listo en /tmp/demo/clip.mp4");
        assert!(local_vid.contains("data-media-kind=\"video\""), "{local_vid}");
        assert!(local_vid.contains("data-media-src=\"/chat/media?path=/tmp/demo/clip.mp4\""), "{local_vid}");
        assert!(local_vid.contains("Reproducir video"), "{local_vid}");

        let home_aud = to_html("Audio guardado: ~/notas/voz.mp3");
        assert!(home_aud.contains("data-media-kind=\"audio\""), "{home_aud}");
        assert!(home_aud.contains("data-media-src=\"/chat/media?path=~/notas/voz.mp3\""), "{home_aud}");
        assert!(home_aud.contains("Escuchar audio"), "{home_aud}");

        let code_img = to_html("Captura en `/tmp/captura final.png`");
        assert!(code_img.contains("data-media-kind=\"image\""), "{code_img}");
        assert!(code_img.contains("data-media-src=\"/chat/media?path=/tmp/captura%20final.png\""), "{code_img}");
        assert!(code_img.contains("Ver imagen"), "{code_img}");

        let link_aud = to_html("[Escuchar](https://example.com/sample.wav)");
        assert!(link_aud.contains("data-media-kind=\"audio\""), "{link_aud}");
        assert!(link_aud.contains("data-media-src=\"https://example.com/sample.wav\""), "{link_aud}");

        // Non-media files and shell commands in backticks do NOT get media buttons
        let code_rs = to_html("Edité `/tmp/main.rs` y corrí `ffplay /tmp/a.mp4`");
        assert!(!code_rs.contains("cv-media-btn"), "{code_rs}");

        // Link wrapping code span does NOT duplicate or nest a button inside <a>
        let link_code = to_html("[`/tmp/clip.mp4`](/tmp/clip.mp4)");
        assert_eq!(link_code.matches("data-cv-media-toggle").count(), 1, "{link_code}");
    }

    #[test]
    fn a_mermaid_block_is_marked_for_drawing_and_keeps_its_code() {
        let h = to_html("```mermaid\ngraph TD\n  A-->B\n```");
        assert!(h.starts_with("<div class=\"cv-mermaid\" data-src=\"graph TD\n  A--&gt;B\"></div>"), "{h}");
        assert!(h.contains("<div class=\"cv-code\""));
    }

    #[test]
    fn paragraphs_inline_marks_and_breaks() {
        assert_eq!(
            to_html("<b>x</b> **ok** *em* ~~no~~ `a<b`\nfin  \nsigue"),
            "<p>&lt;b&gt;x&lt;/b&gt; <strong>ok</strong> <em>em</em> <del>no</del> <code>a&lt;b</code><br>fin<br>sigue</p>"
        );
        assert_eq!(to_html("2 * 3 * 4 snake_case_name"), "<p>2 * 3 * 4 snake_case_name</p>");
        assert_eq!(to_html("tarda ~5 min y ~10 MB"), "<p>tarda ~5 min y ~10 MB</p>");
    }

    #[test]
    fn all_six_heading_levels_and_math() {
        let html = to_html("# a\n## b\n### c\n#### d\n##### e\n###### f\n\nInline $E=mc^2$ y\n\n$$\\sum_{i=1}^n i$$");
        for n in 1..=6 {
            assert!(html.contains(&format!("<h{n} class=\"cv-h\">")), "{html}");
        }
        assert!(html.contains("cv-math-inline") && html.contains("data-tex=\"E=mc^2\""), "{html}");
        assert!(html.contains("cv-math-block") && html.contains("\\sum_{i=1}^n i"), "{html}");
    }

    #[test]
    fn nested_ordered_and_task_lists() {
        let html = to_html("3. uno\n   - a\n     - b\n4. dos\n\n- [x] hecho\n- [ ] falta");
        assert!(html.starts_with("<ol start=\"3\"><li>uno<ul><li>a<ul><li>b</li></ul></li></ul></li><li>dos</li></ol>"), "{html}");
        assert!(html.contains("cv-cb-done\" disabled checked> hecho</li>"), "{html}");
        assert!(html.contains("class=\"cv-cb\" disabled> falta</li>"), "{html}");
    }

    #[test]
    fn five_callouts_have_svg_and_data_alert() {
        for (kind, cls, lbl) in [
            ("NOTE", "note", "Nota"),
            ("TIP", "tip", "Consejo"),
            ("IMPORTANT", "important", "Importante"),
            ("WARNING", "warning", "Advertencia"),
            ("CAUTION", "caution", "Precaución"),
        ] {
            let html = to_html(&format!("> [!{kind}]\n> Texto"));
            assert!(html.contains(&format!("cv-alert-{cls}")), "{html}");
            assert!(html.contains(&format!("data-alert=\"{kind}\"")), "{html}");
            assert!(html.contains("<svg class=\"cv-alert-ico\""), "{html}");
            assert!(html.contains(lbl), "{html}");
        }
    }

    #[test]
    fn tables_emit_fixed_header_scroll_wrapper_and_alignment() {
        let html = to_html("| A | B | C |\n|:--|:-:|--:|\n| `a \\| b` | ~~x~~ | 3<br>4 |");
        assert!(html.starts_with("<div class=\"cv-table\" data-cv-blk=\"table\"><div class=\"cv-tbl-head\""), "{html}");
        assert!(html.contains("</div><div class=\"cv-tbl-scroll\"><table><thead><tr><th>A</th><th class=\"cv-c\">B</th><th class=\"cv-r\">C</th></tr></thead>"), "{html}");
        assert!(html.contains("<td><code>a | b</code></td><td class=\"cv-c\"><del>x</del></td><td class=\"cv-r\">3<br>4</td>"), "{html}");
    }

    #[test]
    fn multiline_code_keeps_balanced_spans_per_line() {
        let html = highlight_html_lines("rust", "/* line 1\nline 2 */\nfn main<'a>() {}");
        for line in html.split('\n') {
            assert!(line.starts_with("<span class=\"cv-ln\">") && line.ends_with("</span>"), "{line}");
            assert_eq!(line.matches("<span").count(), line.matches("</span>").count(), "{line}");
        }
        assert!(html.contains("<span class=\"tk-meta\">&#39;a</span>"), "{html}");
    }

    #[test]
    fn web_and_file_links_are_clean_clickable_anchors_without_inline_buttons() {
        let web = to_html("ver https://example.com/docs y [guía](https://x.io/g)");
        assert!(web.contains("<a href=\"https://example.com/docs\""), "{web}");
        assert!(web.contains("<a href=\"https://x.io/g\""), "{web}");
        assert!(!web.contains("cv-link-copy"), "{web}");
        assert!(!web.contains("<button"), "{web}");

        let file = to_html("Mira crates/comandos-core/src/chat_markdown.rs:42 y [notas](file:///tmp/notas.md#L12)");
        assert!(file.contains("class=\"cv-file-link\""), "{file}");
        assert!(file.contains("data-file-path=\"crates/comandos-core/src/chat_markdown.rs\""), "{file}");
        assert!(file.contains("data-file-line=\"42\""), "{file}");
        assert!(file.contains("data-file-path=\"/tmp/notas.md\""), "{file}");
        assert!(!file.contains("cv-link-copy"), "{file}");
        assert!(!file.contains("<button"), "{file}");

        let dirs = to_html("Revisa /home/user/Desktop/INE, ~/codebase/app y crates/comandos-app/src/ (no /api/health ni Web/GTK/APK)");
        assert!(dirs.contains("data-file-path=\"/home/user/Desktop/INE\""), "{dirs}");
        assert!(dirs.contains("data-file-path=\"~/codebase/app\""), "{dirs}");
        assert!(dirs.contains("data-file-path=\"crates/comandos-app/src/\""), "{dirs}");
        assert!(!dirs.contains("data-file-path=\"/api/health\""), "{dirs}");
        assert!(!dirs.contains("data-file-path=\"Web/GTK/APK\""), "{dirs}");
    }

    #[test]
    fn agent_html_and_hostile_links_stay_inert() {
        assert_eq!(to_html("<script>alert(1)</script>"), "<div class=\"cv-raw\">&lt;script&gt;alert(1)&lt;/script&gt;</div>");
        assert_eq!(to_html("[x](javascript:alert(1))"), "<p><span class=\"cv-link\" title=\"javascript:alert(1)\">x</span></p>");
        assert_eq!(to_html("[x](JaVaScRiPt:alert(1))"), "<p><span class=\"cv-link\" title=\"JaVaScRiPt:alert(1)\">x</span></p>");
        assert_eq!(to_html("[x](&#106;avascript:alert(1))"), "<p><span class=\"cv-link\" title=\"javascript:alert(1)\">x</span></p>");
    }

    #[test]
    fn extended_syntax_highlighting_covers_new_languages() {
        for (lang, body) in [
            ("yaml", "---\nname: &base app\nref: *base # comment"),
            ("toml", "[package]\nname = \"comandos\"\nversion = \"1.0\""),
            ("tsx", "const re = /foo+/gi;\nreturn <Card title=\"ok\" />;"),
            ("rust", "#[derive(Debug)]\nfn f<'a>(x: &'a str) {}"),
            ("graphql", "query Get($id: ID!) @cached { user(id: $id) { name } }"),
            ("ruby", "def hi; @x = :ok; end"),
            ("markdown", "# Title\n> quote"),
        ] {
            let toks = tokens(lang, body);
            let joined: String = toks.iter().map(|(_, t)| t.as_str()).collect();
            assert_eq!(joined, body, "{lang}");
            assert!(toks.iter().any(|(k, _)| *k != Tok::Plain), "{lang}: {toks:?}");
        }
    }

    #[test]
    fn plain_text_for_the_clipboard() {
        let md = "## Plan\n\nHaz **esto** y [mira](https://x.io).\n\n1. uno\n2. dos\n   - a\n\n- [x] hecho\n- [ ] falta\n\n> cita\n> sigue\n\n```rust\nfn main() {}\n```\n\n| A | B |\n|---|---|\n| 1 | 2 |";
        assert_eq!(
            to_plain(md),
            "Plan\n\nHaz esto y mira (https://x.io).\n\n1. uno\n2. dos\n  • a\n\n☑ hecho\n☐ falta\n\n> cita\n> sigue\n\nfn main() {}\n\nA\tB\n1\t2"
        );
    }
}
