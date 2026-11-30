//! The icon of each session's project, so a tab and the session list say at a glance
//! which project they are: the project's own favicon or logo, found the same way
//! every time from the session's folder (its git root).
//!
//! `GET /project-icons` → `{"tint": <Ajustes › teñido>, "icons": {"<session>": {"k":
//! "<key>" | null, "project": "Relotto", "letters": "RE", "mono": "#…", "tint": "#…"}}}`;
//! `POST /project-icon {"k": "<key>"}` → `{"src": "data:image/…;base64,…", "file": …}`.
//! The key changes when the file does, so clients keep each image until then. Without
//! an icon a project shows its two letters on `mono`, a color its name always gives;
//! `tint` is the icon's own color (or `mono` for a grey icon or none).
use super::{Answer, Entry, Key, Native, NativeRoute, Verb, reply};
use crate::Request;
use base64::Engine;
use http::StatusCode;
use serde_json::{Map, Value, json};
use std::{
    collections::HashMap,
    os::unix::fs::MetadataExt,
    path::{Path, PathBuf},
    sync::{Arc, Mutex, OnceLock},
    time::{Duration, Instant},
};

pub const ROUTES: &[Entry] = &[
    Entry { verb: Verb::Get, key: Key::Path("/project-icons"), route: NativeRoute::ProjectIcons },
    Entry { verb: Verb::Post, key: Key::Path("/project-icon"), route: NativeRoute::ProjectIcon },
    Entry { verb: Verb::Post, key: Key::Path("/project-icon-set"), route: NativeRoute::ProjectIconSet },
    Entry { verb: Verb::Post, key: Key::Path("/project-icon-candidates"), route: NativeRoute::ProjectIconCandidates },
];

/// Bigger files are not icons (or would weigh down every client).
const MAX_BYTES: u64 = 512 * 1024;
/// A folder's icon is looked up again after this.
const TTL: Duration = Duration::from_secs(60);

/// Where projects keep their icon, in the order they are tried: the favicon first,
/// then the app icon, then the logo; at the root, then in the usual web/app folders.
const SPOTS: &[&str] = &[
    "favicon.svg", "favicon.png", "favicon.ico",
    "public/favicon.svg", "public/favicon.png", "public/favicon.ico",
    "public/icon.svg", "public/icon.png", "public/icons/icon.svg", "public/apple-touch-icon.png",
    "app/icon.svg", "app/icon.png", "app/favicon.ico",
    "src/app/icon.svg", "src/app/icon.png", "src/app/favicon.ico",
    "static/favicon.svg", "static/favicon.png", "static/favicon.ico",
    "assets/icon.png", "assets/favicon.png", "assets/images/icon.png", "assets/images/favicon.png",
    "icon.svg", "icon.png",
    "public/logo.svg", "public/logo.png", "assets/logo.svg", "assets/logo.png", "logo.svg", "logo.png",
];
const SUBPROJECTS: &[&str] = &["web", "website", "frontend", "site", "client", "app", "apps/web", "apps/mobile", "www", "docs"];

/// The project's folder: the git root above `cwd` (not past the home), else `cwd`.
pub fn project_root(cwd: &Path, home: &Path) -> PathBuf {
    let mut at = cwd;
    loop {
        if at.join(".git").exists() {
            return at.to_path_buf();
        }
        match at.parent() {
            Some(up) if at != home && up.starts_with(home) => at = up,
            _ => return cwd.to_path_buf(),
        }
    }
}

/// The first icon of [`SPOTS`] in the project, then in its usual subprojects.
pub fn find_icon(root: &Path) -> Option<PathBuf> {
    let bases = std::iter::once(root.to_path_buf()).chain(SUBPROJECTS.iter().map(|s| root.join(s)));
    for base in bases {
        for spot in SPOTS {
            let path = base.join(spot);
            if let Ok(meta) = std::fs::metadata(&path)
                && meta.is_file()
                && meta.len() > 0
                && meta.len() <= MAX_BYTES
            {
                return Some(path);
            }
        }
    }
    None
}

fn mime(path: &Path) -> &'static str {
    match path.extension().and_then(|e| e.to_str()).map(str::to_ascii_lowercase).as_deref() {
        Some("svg") => "image/svg+xml",
        Some("ico") => "image/x-icon",
        Some("jpg" | "jpeg") => "image/jpeg",
        _ => "image/png",
    }
}

/// A short key for a file as it is now: changes when it is edited.
fn key_of(path: &Path) -> Option<String> {
    let meta = std::fs::metadata(path).ok()?;
    let raw = format!("{}:{}:{}:{}", path.display(), meta.ino(), meta.len(), meta.mtime_nsec());
    let mut h: u64 = 0xcbf2_9ce4_8422_2325;
    for b in raw.bytes() {
        h ^= u64::from(b);
        h = h.wrapping_mul(0x0100_0000_01b3);
    }
    Some(format!("{h:016x}"))
}

/// What a session's tab and row draw for its project.
#[derive(Clone, Debug, PartialEq)]
pub struct Look {
    pub key: Option<String>,
    /// How the person set it by hand (`letters`, `emoji`, `file`), or empty: found alone.
    pub custom: String,
    pub project: String,
    pub letters: String,
    pub mono: String,
    pub tint: String,
}

impl Look {
    fn json(&self) -> Value {
        json!({"k": self.key, "project": self.project, "letters": self.letters, "mono": self.mono, "tint": self.tint, "custom": self.custom})
    }
}

/// A hue from the name, the same on every device: `(h·31 + c) mod 360` from 7.
pub fn name_hue(name: &str) -> u32 {
    name.chars().fold(7u32, |h, c| (h * 31 + c as u32) % 360)
}

/// «Relotto» → «RE», «merauto-pos» → «MP», «ExperimentoX» → «EX».
pub fn letters(name: &str) -> String {
    let mut words: Vec<String> = Vec::new();
    for part in name.split(|c: char| !c.is_alphanumeric()).filter(|p| !p.is_empty()) {
        let mut word = String::new();
        for c in part.chars() {
            if c.is_uppercase() && !word.is_empty() && word.chars().last().is_some_and(|l| l.is_lowercase()) {
                words.push(std::mem::take(&mut word));
            }
            word.push(c);
        }
        words.push(word);
    }
    let out: String = match words.as_slice() {
        [] => name.chars().take(2).collect(),
        [one] => one.chars().take(2).collect(),
        [a, b, ..] => a.chars().take(1).chain(b.chars().take(1)).collect(),
    };
    out.to_uppercase()
}

fn hex(r: f64, g: f64, b: f64) -> String {
    let c = |v: f64| (v.clamp(0.0, 1.0) * 255.0).round() as u8;
    format!("#{:02x}{:02x}{:02x}", c(r), c(g), c(b))
}

/// `hsl(h, s, l)` as `#rrggbb`.
pub fn hsl_hex(h: f64, s: f64, l: f64) -> String {
    let c = (1.0 - (2.0 * l - 1.0).abs()) * s;
    let x = c * (1.0 - ((h / 60.0) % 2.0 - 1.0).abs());
    let m = l - c / 2.0;
    let (r, g, b) = match (h / 60.0) as u32 {
        0 => (c, x, 0.0),
        1 => (x, c, 0.0),
        2 => (0.0, c, x),
        3 => (0.0, x, c),
        4 => (x, 0.0, c),
        _ => (c, 0.0, x),
    };
    hex(r + m, g + m, b + m)
}

/// Saturation and lightness of a color (0–1).
fn sat_light(r: f64, g: f64, b: f64) -> (f64, f64) {
    let (max, min) = (r.max(g).max(b), r.min(g).min(b));
    let l = (max + min) / 2.0;
    let s = if max == min { 0.0 } else { (max - min) / (1.0 - (2.0 * l - 1.0).abs()).max(1e-6) };
    (s.min(1.0), l)
}

/// The icon's color: pixels weighted by how colorful they are (white, black and grey
/// count little). `None` for a grey icon.
fn dominant(pixels: impl Iterator<Item = (u8, u8, u8, u8)>) -> Option<String> {
    let (mut r, mut g, mut b, mut w) = (0.0, 0.0, 0.0, 0.0);
    for (pr, pg, pb, a) in pixels {
        if a < 128 {
            continue;
        }
        let (fr, fg, fb) = (f64::from(pr) / 255.0, f64::from(pg) / 255.0, f64::from(pb) / 255.0);
        let (s, l) = sat_light(fr, fg, fb);
        let weight = s * (1.0 - (2.0 * l - 1.0).abs());
        r += fr * weight;
        g += fg * weight;
        b += fb * weight;
        w += weight;
    }
    (w > 0.5).then(|| hex(r / w, g / w, b / w))
}

fn png_color(bytes: &[u8]) -> Option<String> {
    let mut decoder = png::Decoder::new(std::io::Cursor::new(bytes));
    decoder.set_transformations(png::Transformations::EXPAND | png::Transformations::STRIP_16);
    let mut reader = decoder.read_info().ok()?;
    let mut buf = vec![0; reader.output_buffer_size()?];
    let info = reader.next_frame(&mut buf).ok()?;
    let data = &buf[..info.buffer_size()];
    let step = match info.color_type {
        png::ColorType::Rgba => 4,
        png::ColorType::Rgb => 3,
        _ => return None,
    };
    let count = data.len() / step;
    let stride = (count / 4096).max(1);
    dominant(data.chunks_exact(step).step_by(stride).map(|p| (p[0], p[1], p[2], if step == 4 { p[3] } else { 255 })))
}

/// An `.ico`: its biggest image, PNG or 32-bit BMP.
fn ico_color(bytes: &[u8]) -> Option<String> {
    let count = u16::from_le_bytes([*bytes.get(4)?, *bytes.get(5)?]) as usize;
    let mut best: Option<(u32, usize, usize)> = None;
    for i in 0..count.min(32) {
        let e = bytes.get(6 + i * 16..6 + i * 16 + 16)?;
        let side = if e[0] == 0 { 256 } else { u32::from(e[0]) };
        let size = u32::from_le_bytes([e[8], e[9], e[10], e[11]]) as usize;
        let at = u32::from_le_bytes([e[12], e[13], e[14], e[15]]) as usize;
        if best.is_none_or(|(s, _, _)| side > s) {
            best = Some((side, at, size));
        }
    }
    let (_, at, size) = best?;
    let img = bytes.get(at..at.checked_add(size)?)?;
    if img.starts_with(b"\x89PNG") {
        return png_color(img);
    }
    // BITMAPINFOHEADER, 32 bits per pixel (BGRA), the colour part only.
    let header = u32::from_le_bytes(img.get(0..4)?.try_into().ok()?) as usize;
    let bpp = u16::from_le_bytes(img.get(14..16)?.try_into().ok()?);
    if bpp != 32 {
        return None;
    }
    let w = i32::from_le_bytes(img.get(4..8)?.try_into().ok()?).unsigned_abs() as usize;
    let pixels = img.get(header..header + w * w * 4)?;
    dominant(pixels.chunks_exact(4).map(|p| (p[2], p[1], p[0], p[3])))
}

/// An SVG's main colour: the most colourful of the colours it names.
fn svg_color(text: &str) -> Option<String> {
    let mut best: Option<(f64, String)> = None;
    let bytes = text.as_bytes();
    for (i, _) in text.match_indices('#') {
        let run: String = text[i + 1..].chars().take_while(char::is_ascii_hexdigit).collect();
        let full = match run.len() {
            6 => run,
            3 => run.chars().flat_map(|c| [c, c]).collect(),
            _ => continue,
        };
        // `href="#id"` and `url(#id)` name ids, not colours.
        if i > 0 && matches!(bytes[i - 1], b'(') {
            continue;
        }
        let v = |k: usize| u8::from_str_radix(&full[k..k + 2], 16).map(f64::from).unwrap_or(0.0) / 255.0;
        let (s, l) = sat_light(v(0), v(2), v(4));
        let score = s * (1.0 - (2.0 * l - 1.0).abs());
        if score > 0.15 && best.as_ref().is_none_or(|(b, _)| score > *b) {
            best = Some((score, format!("#{}", full.to_ascii_lowercase())));
        }
    }
    best.map(|(_, c)| c)
}

fn icon_color(path: &Path) -> Option<String> {
    let bytes = std::fs::read(path).ok()?;
    match path.extension().and_then(|e| e.to_str()).map(str::to_ascii_lowercase).as_deref() {
        Some("svg") => svg_color(&String::from_utf8_lossy(&bytes)),
        Some("ico") => ico_color(&bytes),
        _ => png_color(&bytes),
    }
}

fn color_ok(c: &str) -> bool {
    c.len() == 7 && c.starts_with('#') && c[1..].bytes().all(|b| b.is_ascii_hexdigit())
}

/// The icons set by hand, by project folder (`<hooks>/project-icons.json`).
fn overrides(hooks: &Path) -> Map<String, Value> {
    std::fs::read_to_string(hooks.join("project-icons.json"))
        .ok()
        .and_then(|t| serde_json::from_str::<Value>(&t).ok())
        .and_then(|v| v.as_object().cloned())
        .unwrap_or_default()
}

fn save_overrides(hooks: &Path, map: &Map<String, Value>) -> std::io::Result<()> {
    let path = hooks.join("project-icons.json");
    let tmp = hooks.join(format!(".project-icons.json.{}", std::process::id()));
    std::fs::write(&tmp, serde_json::to_vec_pretty(&Value::Object(map.clone())).unwrap_or_default())?;
    std::fs::rename(tmp, path)
}

/// The look of the project in `cwd`: what was set by hand (`custom`), else what the
/// folder has.
pub fn look(cwd: &Path, home: &Path, custom: Option<&Value>) -> (Look, Option<PathBuf>) {
    let root = project_root(cwd, home);
    let project = root.file_name().and_then(|n| n.to_str()).unwrap_or("").to_owned();
    let mono = hsl_hex(f64::from(name_hue(&project)), 0.45, 0.38);
    let text = |k: &str| custom.and_then(|c| c.get(k)).and_then(Value::as_str).unwrap_or("").to_owned();
    let color = Some(text("color")).filter(|c| color_ok(c));
    match text("kind").as_str() {
        kind @ ("letters" | "emoji") if !text("text").trim().is_empty() => {
            let shown: String = text("text").trim().chars().take(if kind == "emoji" { 8 } else { 2 }).collect();
            let shown = if kind == "letters" { shown.to_uppercase() } else { shown };
            let c = color.unwrap_or_else(|| mono.clone());
            return (Look { key: None, custom: kind.into(), letters: shown, project, mono: c.clone(), tint: c }, None);
        }
        "file" => {
            let path = PathBuf::from(text("file"));
            if std::fs::metadata(&path).is_ok_and(|m| m.is_file() && m.len() > 0 && m.len() <= MAX_BYTES) {
                let key = key_of(&path);
                let tint = color.clone().or_else(|| icon_color(&path)).unwrap_or_else(|| mono.clone());
                return (Look { key, custom: "file".into(), letters: letters(&project), project, mono: color.unwrap_or(mono), tint }, Some(path));
            }
        }
        _ => {}
    }
    let icon = find_icon(&root);
    let key = icon.as_deref().and_then(key_of);
    let tint = icon.as_deref().and_then(icon_color).unwrap_or_else(|| mono.clone());
    (Look { key, custom: String::new(), letters: letters(&project), project, mono, tint }, icon)
}

#[derive(Default)]
struct Cache {
    /// cwd → (when, look).
    folders: HashMap<String, (Instant, Look)>,
    /// key → file.
    files: HashMap<String, PathBuf>,
}

fn cache() -> &'static Mutex<Cache> {
    static CACHE: OnceLock<Mutex<Cache>> = OnceLock::new();
    CACHE.get_or_init(Default::default)
}

fn cached_look(cwd: &str, home: &Path, custom: &Map<String, Value>) -> Look {
    if let Some((at, look)) = cache().lock().unwrap_or_else(|e| e.into_inner()).folders.get(cwd)
        && at.elapsed() < TTL
    {
        return look.clone();
    }
    let root = project_root(Path::new(cwd), home);
    let (found, icon) = look(Path::new(cwd), home, custom.get(&root.to_string_lossy().into_owned()));
    let mut c = cache().lock().unwrap_or_else(|e| e.into_inner());
    if let (Some(k), Some(path)) = (&found.key, icon) {
        c.files.insert(k.clone(), path);
    }
    c.folders.insert(cwd.to_owned(), (Instant::now(), found.clone()));
    found
}

pub async fn list(native: &Arc<Native>) -> Answer {
    // The first pane of each session names its folder.
    let rows = match native.options().tmux.run(&["list-panes", "-a", "-F", "#{session_name}\t#{pane_current_path}"]).await {
        Ok(v) if v.ok => v.stdout,
        _ => return reply(StatusCode::OK, &json!({"icons": {}})),
    };
    let home = native.options().home.clone();
    let hooks = native.options().hooks.clone();
    let (icons, tint) = tokio::task::spawn_blocking(move || {
        let mut out = Map::new();
        let custom = overrides(&hooks);
        for row in rows.lines() {
            let Some((session, cwd)) = row.split_once('\t') else { continue };
            if out.contains_key(session) || cwd.is_empty() {
                continue;
            }
            out.insert(session.to_owned(), cached_look(cwd, &home, &custom).json());
        }
        let tint = super::light::read_prefs_domain(&home, &hooks)
            .ok()
            .and_then(|p| p.get("project_tint").and_then(Value::as_bool))
            .unwrap_or(false);
        (out, tint)
    })
    .await
    .unwrap_or_default();
    reply(StatusCode::OK, &json!({"tint": tint, "icons": icons}))
}

pub async fn one(request: &Request) -> Answer {
    let key = request.data.as_ref().and_then(|d| d.get("k")).and_then(Value::as_str).unwrap_or("").to_owned();
    let path = cache().lock().unwrap_or_else(|e| e.into_inner()).files.get(&key).cloned();
    let Some(path) = path else {
        return reply(StatusCode::NOT_FOUND, &json!({"error": "Unknown icon"}));
    };
    let read = tokio::task::spawn_blocking(move || std::fs::read(&path).ok().map(|b| (path, b))).await.ok().flatten();
    match read {
        Some((path, bytes)) if bytes.len() as u64 <= MAX_BYTES => {
            let src = format!("data:{};base64,{}", mime(&path), base64::engine::general_purpose::STANDARD.encode(&bytes));
            reply(StatusCode::OK, &json!({"src": src, "file": path.file_name().and_then(|n| n.to_str()).unwrap_or("")}))
        }
        _ => reply(StatusCode::NOT_FOUND, &json!({"error": "Icon gone"})),
    }
}

/// The folder of a session's first pane.
async fn session_cwd(native: &Arc<Native>, session: &str) -> Option<String> {
    let out = native.options().tmux.run(&["list-panes", "-a", "-F", "#{session_name}\t#{pane_current_path}"]).await.ok()?;
    out.stdout.lines().find_map(|r| r.split_once('\t').filter(|(s, c)| *s == session && !c.is_empty()).map(|(_, c)| c.to_owned()))
}

fn session_of(request: &Request) -> String {
    request.data.as_ref().and_then(|d| d.get("session")).and_then(Value::as_str).unwrap_or("").to_owned()
}

/// Every image of the usual places in the project, to pick one by hand.
pub fn candidates(root: &Path) -> Vec<PathBuf> {
    let mut out = Vec::new();
    let bases = std::iter::once(root.to_path_buf()).chain(SUBPROJECTS.iter().map(|s| root.join(s)));
    for base in bases {
        for spot in SPOTS {
            let path = base.join(spot);
            if std::fs::metadata(&path).is_ok_and(|m| m.is_file() && m.len() > 0 && m.len() <= MAX_BYTES) && !out.contains(&path) {
                out.push(path);
            }
        }
        // Other images in `public/`, `assets/` and `static/`.
        for dir in ["public", "assets", "assets/images", "static"] {
            let Ok(entries) = std::fs::read_dir(base.join(dir)) else { continue };
            let mut found: Vec<PathBuf> = entries
                .flatten()
                .map(|e| e.path())
                .filter(|p| {
                    let ext = p.extension().and_then(|e| e.to_str()).map(str::to_ascii_lowercase).unwrap_or_default();
                    matches!(ext.as_str(), "svg" | "png" | "ico" | "jpg" | "jpeg")
                        && std::fs::metadata(p).is_ok_and(|m| m.is_file() && m.len() > 0 && m.len() <= MAX_BYTES)
                })
                .collect();
            found.sort();
            for p in found {
                if !out.contains(&p) {
                    out.push(p);
                }
            }
        }
        if out.len() >= 24 {
            break;
        }
    }
    out.truncate(24);
    out
}

/// `POST /project-icon-candidates {"session"}` → the project and the images it has.
pub async fn list_candidates(native: &Arc<Native>, request: &Request) -> Answer {
    let session = session_of(request);
    let Some(cwd) = session_cwd(native, &session).await else {
        return reply(StatusCode::NOT_FOUND, &json!({"error": "Session not found"}));
    };
    let home = native.options().home.clone();
    let found = tokio::task::spawn_blocking(move || {
        let root = project_root(Path::new(&cwd), &home);
        let mut c = cache().lock().unwrap_or_else(|e| e.into_inner());
        let items: Vec<Value> = candidates(&root)
            .into_iter()
            .filter_map(|p| {
                let k = key_of(&p)?;
                let rel = p.strip_prefix(&root).map(|r| r.display().to_string()).unwrap_or_default();
                c.files.insert(k.clone(), p.clone());
                Some(json!({"k": k, "file": rel, "path": p.display().to_string()}))
            })
            .collect();
        json!({"project": root.file_name().and_then(|n| n.to_str()).unwrap_or(""), "candidates": items})
    })
    .await
    .unwrap_or(Value::Null);
    reply(StatusCode::OK, &found)
}

/// `POST /project-icon-set {"session", "kind": "auto"|"letters"|"emoji"|"file"|"image",
/// "text"?, "color"?, "file"? (a candidate's path), "data"? (an uploaded `data:` image)}`.
pub async fn set_icon(native: &Arc<Native>, request: &Request) -> Answer {
    let data = request.data.clone().unwrap_or(Value::Null);
    let session = session_of(request);
    let Some(cwd) = session_cwd(native, &session).await else {
        return reply(StatusCode::NOT_FOUND, &json!({"error": "Session not found"}));
    };
    let (home, hooks) = (native.options().home.clone(), native.options().hooks.clone());
    let done = tokio::task::spawn_blocking(move || -> Result<(), &'static str> {
        let root = project_root(Path::new(&cwd), &home);
        let text = |k: &str| data.get(k).and_then(Value::as_str).unwrap_or("").to_owned();
        let color = Some(text("color")).filter(|c| color_ok(c));
        let mut entry = Map::new();
        match text("kind").as_str() {
            "auto" => {}
            kind @ ("letters" | "emoji") => {
                if text("text").trim().is_empty() {
                    return Err("Falta el texto");
                }
                entry.insert("kind".into(), json!(kind));
                entry.insert("text".into(), json!(text("text").trim().chars().take(8).collect::<String>()));
            }
            "file" => {
                let path = PathBuf::from(text("file"));
                // Only an image the project has: nothing outside its folder.
                if !path.starts_with(&root) || !candidates(&root).contains(&path) {
                    return Err("Esa imagen no es del proyecto");
                }
                entry.insert("kind".into(), json!("file"));
                entry.insert("file".into(), json!(path.display().to_string()));
            }
            "image" => {
                let src = text("data");
                let (head, body) = src.strip_prefix("data:").and_then(|r| r.split_once(";base64,")).ok_or("Imagen inválida")?;
                let ext = match head {
                    "image/png" => "png",
                    "image/svg+xml" => "svg",
                    "image/x-icon" | "image/vnd.microsoft.icon" => "ico",
                    "image/jpeg" => "jpg",
                    _ => return Err("Usa PNG, SVG, ICO o JPG"),
                };
                let bytes = base64::engine::general_purpose::STANDARD.decode(body).map_err(|_| "Imagen inválida")?;
                if bytes.is_empty() || bytes.len() as u64 > MAX_BYTES {
                    return Err("La imagen pasa de 512 KB");
                }
                let dir = home.join(".local/share/comandos/project-icons");
                std::fs::create_dir_all(&dir).map_err(|_| "No pude guardar la imagen")?;
                let name = key_of_bytes(&bytes);
                let path = dir.join(format!("{name}.{ext}"));
                std::fs::write(&path, &bytes).map_err(|_| "No pude guardar la imagen")?;
                entry.insert("kind".into(), json!("file"));
                entry.insert("file".into(), json!(path.display().to_string()));
            }
            _ => return Err("Tipo de ícono desconocido"),
        }
        if let Some(c) = color {
            entry.insert("color".into(), json!(c));
        }
        let mut all = overrides(&hooks);
        let key = root.display().to_string();
        if entry.is_empty() {
            all.remove(&key);
        } else {
            all.insert(key, Value::Object(entry));
        }
        save_overrides(&hooks, &all).map_err(|_| "No pude guardar el cambio")?;
        // Every folder looks again now.
        cache().lock().unwrap_or_else(|e| e.into_inner()).folders.clear();
        Ok(())
    })
    .await
    .unwrap_or(Err("Falló"));
    match done {
        Ok(()) => reply(StatusCode::OK, &json!({"ok": true})),
        Err(why) => reply(StatusCode::BAD_REQUEST, &json!({"error": why})),
    }
}

fn key_of_bytes(bytes: &[u8]) -> String {
    let mut h: u64 = 0xcbf2_9ce4_8422_2325;
    for b in bytes {
        h ^= u64::from(*b);
        h = h.wrapping_mul(0x0100_0000_01b3);
    }
    format!("{h:016x}")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_hand_set_icon_wins_and_auto_goes_back() {
        let home = std::env::temp_dir().join(format!("comandos-icons-set-{}", std::process::id()));
        let project = home.join("codebase/demo");
        std::fs::create_dir_all(project.join(".git")).unwrap();
        std::fs::create_dir_all(project.join("public")).unwrap();
        std::fs::write(project.join("public/favicon.svg"), r##"<svg><rect fill="#2f6fe0"/></svg>"##).unwrap();
        std::fs::write(project.join("public/hero.png"), b"png").unwrap();
        let (auto, icon) = look(&project, &home, None);
        assert_eq!((auto.custom.as_str(), icon), ("", Some(project.join("public/favicon.svg"))));
        assert_eq!(auto.tint, "#2f6fe0");
        let emoji = json!({"kind": "emoji", "text": "🧾", "color": "#1fa463"});
        let (l, icon) = look(&project, &home, Some(&emoji));
        assert_eq!((l.key, l.letters.as_str(), l.mono.as_str(), l.tint.as_str(), icon), (None, "🧾", "#1fa463", "#1fa463", None));
        let letters_set = json!({"kind": "letters", "text": "cmd"});
        assert_eq!(look(&project, &home, Some(&letters_set)).0.letters, "CM");
        let file = json!({"kind": "file", "file": project.join("public/hero.png").display().to_string()});
        let (l, icon) = look(&project, &home, Some(&file));
        assert_eq!((l.custom.as_str(), icon), ("file", Some(project.join("public/hero.png"))));
        // The candidates: the favicon first, then the other images of public/.
        assert_eq!(candidates(&project), vec![project.join("public/favicon.svg"), project.join("public/hero.png")]);
        std::fs::remove_dir_all(&home).unwrap();
    }

    #[test]
    fn names_give_two_letters_and_a_steady_color() {
        assert_eq!(letters("Relotto"), "RE");
        assert_eq!(letters("merauto-pos"), "MP");
        assert_eq!(letters("ExperimentoX"), "EX");
        assert_eq!(letters("signara-app-v1"), "SA");
        assert_eq!(name_hue("Relotto"), name_hue("Relotto"));
        assert_eq!(hsl_hex(0.0, 1.0, 0.5), "#ff0000");
        assert_eq!(hsl_hex(120.0, 1.0, 0.25), "#008000");
    }

    #[test]
    fn an_icon_gives_its_own_color_and_grey_gives_none() {
        // A green SVG square with white arrows: green, not white; `url(#id)` is no colour.
        assert_eq!(svg_color(r##"<svg><rect fill="#1FA463"/><path stroke="#fff" fill="url(#abc)"/></svg>"##).as_deref(), Some("#1fa463"));
        assert_eq!(svg_color(r##"<svg><rect fill="#111"/><path fill="#fff"/></svg>"##), None);
        assert_eq!(dominant([(31, 164, 99, 255), (255, 255, 255, 255), (0, 0, 0, 0)].into_iter()).as_deref(), Some("#1fa463"));
        assert_eq!(dominant([(128, 128, 128, 255), (255, 255, 255, 255)].into_iter()), None);
        // A real PNG: 2×1, one blue pixel and one transparent.
        let mut png_bytes = Vec::new();
        {
            let mut e = png::Encoder::new(&mut png_bytes, 2, 1);
            e.set_color(png::ColorType::Rgba);
            e.set_depth(png::BitDepth::Eight);
            let mut w = e.write_header().unwrap();
            w.write_image_data(&[47, 111, 224, 255, 0, 0, 0, 0]).unwrap();
        }
        assert_eq!(png_color(&png_bytes).as_deref(), Some("#2f6fe0"));
    }

    #[test]
    fn the_icon_is_found_the_same_way_every_time() {
        let home = std::env::temp_dir().join(format!("comandos-icons-{}", std::process::id()));
        let project = home.join("codebase/demo");
        let deep = project.join("src/lib");
        std::fs::create_dir_all(&deep).unwrap();
        std::fs::create_dir_all(project.join(".git")).unwrap();
        // Nothing yet.
        assert_eq!(find_icon(&project_root(&deep, &home)), None);
        // A logo at the root, then a favicon in public/: the favicon wins.
        std::fs::write(project.join("logo.png"), b"png").unwrap();
        assert_eq!(find_icon(&project_root(&deep, &home)), Some(project.join("logo.png")));
        std::fs::create_dir_all(project.join("public")).unwrap();
        std::fs::write(project.join("public/favicon.svg"), b"<svg/>").unwrap();
        assert_eq!(find_icon(&project_root(&deep, &home)), Some(project.join("public/favicon.svg")));
        // A subproject (`web/src/app/favicon.ico`) counts when the root has none.
        let other = home.join("codebase/clon");
        std::fs::create_dir_all(other.join("web/src/app")).unwrap();
        std::fs::write(other.join("web/src/app/favicon.ico"), b"ico").unwrap();
        assert_eq!(find_icon(&other), Some(other.join("web/src/app/favicon.ico")));
        assert_eq!(mime(&other.join("web/src/app/favicon.ico")), "image/x-icon");
        // Empty files are not icons; the key follows the file.
        std::fs::write(project.join("favicon.png"), b"").unwrap();
        assert_eq!(find_icon(&project), Some(project.join("public/favicon.svg")));
        let k1 = key_of(&project.join("public/favicon.svg")).unwrap();
        std::fs::write(project.join("public/favicon.svg"), b"<svg></svg>").unwrap();
        assert_ne!(key_of(&project.join("public/favicon.svg")).unwrap(), k1);
        std::fs::remove_dir_all(&home).unwrap();
    }
}
