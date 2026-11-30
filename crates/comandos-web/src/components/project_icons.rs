//! Each session's project icon for the tabs and the sessions list (`GET
//! /project-icons`, every image once per key from `POST /project-icon`), and the
//! Ajustes › Temas switch that tints them with the project's color.
#[cfg(not(target_arch = "wasm32"))]
pub fn mount() -> Result<(), wasm_bindgen::JsValue> {
    Ok(())
}
#[cfg(not(target_arch = "wasm32"))]
pub fn attach() -> Result<(), wasm_bindgen::JsValue> {
    Ok(())
}
#[cfg(target_arch = "wasm32")]
pub use web::{attach, looks, mount, project_color, tab_icon, tab_style};
#[cfg(target_arch = "wasm32")]
mod web {
    use crate::components::web_support::*;
    use comandos_web_dom::port::*;
    use comandos_web_view::session_feed::{Look, Looks, project_icon};
    use std::{
        cell::{Cell, RefCell},
        collections::{HashMap, HashSet},
    };
    use wasm_bindgen::JsValue;

    /// The list is cheap (≈40 ms); icons are fetched only when their key is new.
    const REFRESH_MS: f64 = 30_000.0;
    thread_local! {
        static LOOKS: RefCell<Option<Looks>> = const { RefCell::new(None) };
        static KEYS: RefCell<HashMap<String, String>> = RefCell::new(HashMap::new());
        static SRC: RefCell<HashMap<String, String>> = RefCell::new(HashMap::new());
        static ASKED: RefCell<HashSet<String>> = RefCell::new(HashSet::new());
        static LOADING: Cell<bool> = const { Cell::new(false) };
        /// What waits for the load in course (the desktop's «Cambiar ícono…»).
        static AFTER: RefCell<Vec<Box<dyn FnOnce()>>> = RefCell::new(Vec::new());
        /// The last `/project-icons` answer (projects, how each was set).
        static LIST: RefCell<serde_json::Value> = const { RefCell::new(serde_json::Value::Null) };
        /// The editor open now: (session, project, choice, text, colour, image data, file).
        static EDIT: RefCell<Option<Edit>> = const { RefCell::new(None) };
    }

    #[derive(Clone, Default)]
    struct Edit {
        session: String,
        project: String,
        kind: String,
        text: String,
        color: String,
        data: String,
        file: String,
        candidates: Vec<(String, String, String)>,
    }

    const COLORS: [&str; 8] = ["#8B7CFF", "#2F6FE0", "#1FA463", "#E5383B", "#F06A1D", "#D9468F", "#0FA3A3", "#5E6980"];

    /// Every session's look; `None` until the first answer.
    pub fn looks() -> Option<Looks> {
        LOOKS.with(|l| l.borrow().clone())
    }
    /// The project's colour (its icon's, or its letters'): the working ring and time.
    pub fn project_color(session: &str) -> String {
        LOOKS.with(|l| {
            l.borrow()
                .as_ref()
                .and_then(|l| l.by_session.get(session))
                .map(|look| if look.tint.len() == 7 { look.tint.clone() } else { look.mono.clone() })
                .filter(|c| c.len() == 7 && c.starts_with('#'))
                .unwrap_or_default()
        })
    }

    /// The tab's project icon (20 px), or nothing until it loads.
    pub fn tab_icon(session: &str) -> String {
        LOOKS.with(|l| l.borrow().as_ref().and_then(|l| l.by_session.get(session).map(|look| project_icon(look, 20)))).unwrap_or_default()
    }
    /// The tab's project colour (`--ptint`) when Ajustes asks for the tint; the CSS
    /// paints it only on the open tab and on working ones («Calma total»).
    pub fn tab_style(session: &str) -> String {
        LOOKS.with(|l| {
            let l = l.borrow();
            let Some(l) = l.as_ref().filter(|l| l.tint) else { return String::new() };
            match l.by_session.get(session) {
                Some(look) if look.tint.len() == 7 && look.tint.starts_with('#') => look.tint.clone(),
                _ => String::new(),
            }
        })
    }

    fn repaint() {
        if let Ok(event) = js_sys::Reflect::construct(&global("Event").into(), &js_sys::Array::of1(&"comandos:looks".into())) {
            let _ = call(&js_sys::global(), "dispatchEvent", &[event]);
        }
        paint_list();
        let on = LOOKS.with(|l| l.borrow().as_ref().is_some_and(|l| l.tint));
        let sw = id("sw-project-tint");
        if truthy(&sw) {
            classes(&sw, "on", on);
            attr(&sw, "aria-checked", if on { "true" } else { "false" });
        }
    }

    /// Rebuilds the looks from the last list and the images already here.
    fn rebuild(list: &serde_json::Value) {
        let src = SRC.with(|s| s.borrow().clone());
        let mut keys = HashMap::new();
        let mut by_session = HashMap::new();
        if let Some(icons) = list.get("icons").and_then(serde_json::Value::as_object) {
            for (session, v) in icons {
                let s = |k: &str| v.get(k).and_then(serde_json::Value::as_str).unwrap_or("").to_owned();
                let key = s("k");
                if !key.is_empty() {
                    keys.insert(session.clone(), key.clone());
                }
                by_session.insert(session.clone(), Look { src: src.get(&key).cloned(), letters: s("letters"), mono: s("mono"), tint: s("tint"), full: v.get("full").and_then(serde_json::Value::as_bool).unwrap_or(true), dark: v.get("dark").and_then(serde_json::Value::as_bool).unwrap_or(false) });
            }
        }
        let tint = list.get("tint").and_then(serde_json::Value::as_bool).unwrap_or(false);
        LIST.with(|l| *l.borrow_mut() = list.clone());
        KEYS.with(|k| *k.borrow_mut() = keys);
        LOOKS.with(|l| *l.borrow_mut() = Some(Looks { tint, by_session }));
    }

    fn load() {
        load_then(|| {});
    }

    fn load_then(after: impl FnOnce() + 'static) {
        // A load already on its way runs it when it ends.
        AFTER.with(|a| a.borrow_mut().push(Box::new(after)));
        if LOADING.with(|l| l.replace(true)) {
            return;
        }
        let after = || {
            let waiting: Vec<Box<dyn FnOnce()>> = AFTER.with(|a| a.borrow_mut().drain(..).collect());
            for f in waiting {
                f();
            }
        };
        let fetched = invoke(&global("api"), &["/project-icons".into()]);
        let _ = promise(async move {
            let result = wait(fetched).await;
            LOADING.with(|l| l.set(false));
            let list = result.as_ref().map(to_json).unwrap_or_default();
            if list.get("icons").is_none() {
                after();
                return Ok(JsValue::UNDEFINED);
            }
            rebuild(&list);
            repaint();
            // The images not yet here, once each.
            let missing: Vec<String> = KEYS.with(|k| k.borrow().values().cloned().collect::<HashSet<_>>().into_iter().collect());
            for key in missing {
                if SRC.with(|s| s.borrow().contains_key(&key)) || !ASKED.with(|a| a.borrow_mut().insert(key.clone())) {
                    continue;
                }
                let body = js_sys::Object::new();
                let _ = js_sys::Reflect::set(&body, &"k".into(), &key.clone().into());
                let got = wait(invoke(&global("api"), &["/project-icon".into(), body.into()])).await;
                if let Some(src) = got.as_ref().map(to_json).ok().and_then(|v| v.get("src").and_then(serde_json::Value::as_str).map(str::to_owned)) {
                    SRC.with(|s| s.borrow_mut().insert(key, src));
                }
            }
            rebuild(&list);
            repaint();
            after();
            Ok(JsValue::UNDEFINED)
        });
    }

    pub fn mount() -> Result<(), JsValue> {
        load();
        call(
            &js_sys::global(),
            "setInterval",
            &[
                function(|_| {
                    load();
                    Ok(JsValue::UNDEFINED)
                }),
                REFRESH_MS.into(),
            ],
        )?;
        Ok(())
    }

    fn esc(text: &str) -> String {
        comandos_web_view::escape::text(text)
    }

    /// Ajustes › Temas › Íconos de proyecto: one line per project, its icon and «Cambiar».
    fn paint_list() {
        let host = id("pi-list");
        if !truthy(&host) {
            return;
        }
        let list = LIST.with(|l| l.borrow().clone());
        let looks = looks().unwrap_or_default();
        let mut seen = HashSet::new();
        let mut rows: Vec<(String, String, String)> = Vec::new();
        if let Some(icons) = list.get("icons").and_then(serde_json::Value::as_object) {
            for (session, v) in icons {
                let project = v.get("project").and_then(serde_json::Value::as_str).unwrap_or("").to_owned();
                if project.is_empty() || !seen.insert(project.clone()) {
                    continue;
                }
                let how = match v.get("custom").and_then(serde_json::Value::as_str).unwrap_or("") {
                    "letters" => "Letras",
                    "emoji" => "Emoji",
                    "file" => "Imagen elegida",
                    _ if v.get("k").is_some_and(|k| k.is_string()) => "Automático · de la carpeta",
                    _ => "Automático · sus letras",
                };
                rows.push((session.clone(), project, how.to_owned()));
            }
        }
        rows.sort_by_key(|r| r.1.to_lowercase());
        let html: String = rows
            .iter()
            .map(|(session, project, how)| {
                let icon = looks.by_session.get(session).map(|l| project_icon(l, 28)).unwrap_or_default();
                format!(
                    "<div class=\"pi-row\">{icon}<div class=\"pi-name\"><b>{}</b><small>{}</small></div><button type=\"button\" class=\"test\" data-pi-edit=\"{}\">Cambiar</button></div>",
                    esc(project), esc(how), esc(session)
                )
            })
            .collect();
        let html = if html.is_empty() { "<div class=\"desc\">Abre una sesión para ver sus proyectos.</div>".to_owned() } else { html };
        if text(&get(&host, "__html")) != html {
            let _ = set(&host, "innerHTML", &html.clone().into());
            let _ = set(&host, "__html", &html.into());
        }
    }

    fn text(v: &JsValue) -> String {
        v.as_string().unwrap_or_default()
    }

    /// Opens the editor for a session's project.
    fn open_editor(session: &str) {
        let list = LIST.with(|l| l.borrow().clone());
        let v = list.get("icons").and_then(|i| i.get(session)).cloned().unwrap_or(serde_json::Value::Null);
        let s = |k: &str| v.get(k).and_then(serde_json::Value::as_str).unwrap_or("").to_owned();
        let custom = s("custom");
        let edit = Edit {
            session: session.to_owned(),
            project: s("project"),
            kind: if custom.is_empty() { "auto".into() } else if custom == "file" { "folder".into() } else { custom },
            text: s("letters"),
            color: s("mono"),
            ..Default::default()
        };
        EDIT.with(|e| *e.borrow_mut() = Some(edit));
        paint_editor();
        let host = id("pi-editor");
        if truthy(&host) {
            let _ = call(&host, "scrollIntoView", &[js_sys::JSON::parse(r#"{"block":"nearest","behavior":"smooth"}"#).unwrap_or(JsValue::UNDEFINED)]);
        }
        // The images the project has, to pick one.
        let body = js_sys::Object::new();
        let _ = js_sys::Reflect::set(&body, &"session".into(), &session.into());
        let asked = invoke(&global("api"), &["/project-icon-candidates".into(), body.into()]);
        let session = session.to_owned();
        let _ = promise(async move {
            let got = wait(asked).await.as_ref().map(to_json).unwrap_or_default();
            let mut found = Vec::new();
            for c in got.get("candidates").and_then(serde_json::Value::as_array).into_iter().flatten() {
                let g = |k: &str| c.get(k).and_then(serde_json::Value::as_str).unwrap_or("").to_owned();
                let key = g("k");
                let src = match SRC.with(|s| s.borrow().get(&key).cloned()) {
                    Some(src) => src,
                    None => {
                        let body = js_sys::Object::new();
                        let _ = js_sys::Reflect::set(&body, &"k".into(), &key.clone().into());
                        let one = wait(invoke(&global("api"), &["/project-icon".into(), body.into()])).await;
                        let src = one.as_ref().map(to_json).ok().and_then(|v| v.get("src").and_then(serde_json::Value::as_str).map(str::to_owned)).unwrap_or_default();
                        if !src.is_empty() {
                            SRC.with(|s| s.borrow_mut().insert(key.clone(), src.clone()));
                        }
                        src
                    }
                };
                if !src.is_empty() {
                    found.push((g("path"), g("file"), src));
                }
            }
            EDIT.with(|e| {
                if let Some(e) = e.borrow_mut().as_mut().filter(|e| e.session == session) {
                    e.candidates = found;
                }
            });
            paint_editor();
            Ok(JsValue::UNDEFINED)
        });
    }

    fn paint_editor() {
        let host = id("pi-editor");
        if !truthy(&host) {
            return;
        }
        let Some(e) = EDIT.with(|e| e.borrow().clone()) else {
            let _ = set(&host, "hidden", &true.into());
            let _ = set(&host, "innerHTML", &"".into());
            return;
        };
        let preview = match e.kind.as_str() {
            "letters" | "emoji" => project_icon(&Look { src: None, letters: e.text.clone(), mono: e.color.clone(), tint: e.color.clone(), full: true, dark: false }, 40),
            "image" if !e.data.is_empty() => project_icon(&Look { src: Some(e.data.clone()), ..Default::default() }, 40),
            "folder" => e.candidates.iter().find(|c| c.0 == e.file).map(|c| project_icon(&Look { src: Some(c.2.clone()), ..Default::default() }, 40)).unwrap_or_else(|| "<span class=\"pi-empty\">?</span>".into()),
            _ => looks().and_then(|l| l.by_session.get(&e.session).cloned()).map(|l| project_icon(&l, 40)).unwrap_or_default(),
        };
        let tab = |k: &str, label: &str| format!("<button type=\"button\" class=\"test{}\" data-pi-kind=\"{k}\">{label}</button>", if e.kind == k { " on" } else { "" });
        let body = match e.kind.as_str() {
            "letters" => format!("<input class=\"pi-in\" data-pi-text maxlength=\"2\" value=\"{}\" aria-label=\"Dos letras\">", esc(&e.text)),
            "emoji" => format!("<input class=\"pi-in\" data-pi-text maxlength=\"8\" value=\"{}\" placeholder=\"🧾\" aria-label=\"Emoji\">", esc(&e.text)),
            "image" => "<input class=\"pi-in\" type=\"file\" data-pi-file accept=\"image/png,image/svg+xml,image/x-icon,image/jpeg\" aria-label=\"Imagen\"><div class=\"desc\">PNG, SVG, ICO o JPG de hasta 512 KB. Se guarda en tu equipo.</div>".to_owned(),
            "folder" if e.candidates.is_empty() => "<div class=\"desc\">Buscando imágenes en la carpeta del proyecto… Si no aparece ninguna, no tiene.</div>".to_owned(),
            "folder" => format!(
                "<div class=\"pi-cands\">{}</div>",
                e.candidates
                    .iter()
                    .map(|(path, file, src)| format!(
                        "<button type=\"button\" class=\"pi-cand{}\" data-pi-pick=\"{}\" title=\"{}\"><img src=\"{}\" alt=\"\"><span>{}</span></button>",
                        if *path == e.file { " on" } else { "" }, esc(path), esc(file), esc(src), esc(file)
                    ))
                    .collect::<String>()
            ),
            _ => "<div class=\"desc\">Usa el favicon o logo que encuentre en la carpeta; si no hay, sus letras.</div>".to_owned(),
        };
        let colors: String = COLORS
            .iter()
            .map(|c| format!("<button type=\"button\" class=\"pi-sw{}\" data-pi-color=\"{c}\" style=\"background:{c}\" aria-label=\"Color {c}\"></button>", if e.color.eq_ignore_ascii_case(c) { " on" } else { "" }))
            .collect();
        let html = format!(
            "<div class=\"pi-head\">{preview}<div><b>Ícono de {}</b><div class=\"desc\">Se ve igual en el escritorio, la web y el teléfono.</div></div></div>\
<div class=\"pi-kinds\">{}{}{}{}{}</div><div class=\"pi-body\">{body}</div>\
<div class=\"pi-colors\"><span class=\"desc\">Color de las letras y del tinte</span><div>{colors}</div></div>\
<div class=\"pi-acts\"><button type=\"button\" class=\"test\" data-pi-cancel>Cancelar</button><button type=\"button\" class=\"test pi-save\" data-pi-save>Guardar</button></div>",
            esc(&e.project),
            tab("letters", "Letras"),
            tab("emoji", "Emoji"),
            tab("image", "Subir imagen"),
            tab("folder", "De la carpeta"),
            tab("auto", "Automático"),
        );
        let _ = set(&host, "innerHTML", &html.into());
        let _ = set(&host, "hidden", &false.into());
    }

    fn change(f: impl FnOnce(&mut Edit)) {
        EDIT.with(|e| {
            if let Some(e) = e.borrow_mut().as_mut() {
                f(e);
            }
        });
    }

    fn save() {
        let Some(e) = EDIT.with(|e| e.borrow().clone()) else { return };
        let body = js_sys::Object::new();
        let put = |k: &str, v: &str| {
            let _ = js_sys::Reflect::set(&body, &k.into(), &v.into());
        };
        put("session", &e.session);
        match e.kind.as_str() {
            "letters" | "emoji" => {
                put("kind", &e.kind);
                put("text", &e.text);
            }
            "image" => {
                if e.data.is_empty() {
                    toast("Elige una imagen primero");
                    return;
                }
                put("kind", "image");
                put("data", &e.data);
            }
            "folder" => {
                if e.file.is_empty() {
                    toast("Elige una de las imágenes");
                    return;
                }
                put("kind", "file");
                put("file", &e.file);
            }
            _ => put("kind", "auto"),
        }
        if !e.color.is_empty() && e.kind != "auto" {
            put("color", &e.color);
        }
        let sent = invoke(&global("api"), &["/project-icon-set".into(), body.into()]);
        let _ = promise(async move {
            match wait(sent).await {
                Ok(_) => {
                    EDIT.with(|x| *x.borrow_mut() = None);
                    paint_editor();
                    toast(&format!("Ícono de {} guardado", e.project));
                    load_then(|| {});
                }
                Err(err) => {
                    let why = js_sys::Reflect::get(&err, &"message".into()).ok().and_then(|m| m.as_string()).unwrap_or_else(|| "no se pudo guardar".into());
                    toast(&format!("Ícono: {why}"));
                }
            }
            Ok(JsValue::UNDEFINED)
        });
    }

    fn wire_editor() {
        let host = id("pi-set");
        if !truthy(&host) || truthy(&get(&host, "_wired")) {
            return;
        }
        let _ = set(&host, "_wired", &true.into());
        listen(
            &host,
            "click",
            function(|a| {
                let target = get(&a.get(0), "target");
                let button = call(&target, "closest", &["button".into()]).unwrap_or(JsValue::NULL);
                if !truthy(&button) {
                    return Ok(JsValue::UNDEFINED);
                }
                let data = get(&button, "dataset");
                let field = |k: &str| get(&data, k).as_string();
                if let Some(session) = field("piEdit") {
                    open_editor(&session);
                } else if let Some(kind) = field("piKind") {
                    change(|e| {
                        if (kind == "letters" || kind == "emoji") && e.kind != kind {
                            e.text = if kind == "emoji" { String::new() } else { comandos_web_view::session_feed::Look::default().letters };
                            if kind == "letters" {
                                e.text = e.project.chars().filter(|c| c.is_alphanumeric()).take(2).collect::<String>().to_uppercase();
                            }
                        }
                        e.kind = kind;
                    });
                    paint_editor();
                } else if let Some(path) = field("piPick") {
                    change(|e| e.file = path);
                    paint_editor();
                } else if let Some(color) = field("piColor") {
                    change(|e| e.color = color);
                    paint_editor();
                } else if field("piCancel").is_some() {
                    EDIT.with(|x| *x.borrow_mut() = None);
                    paint_editor();
                } else if field("piSave").is_some() {
                    save();
                }
                Ok(JsValue::UNDEFINED)
            }),
        );
        listen(
            &host,
            "input",
            function(|a| {
                let target = get(&a.get(0), "target");
                if truthy(&call(&target, "hasAttribute", &["data-pi-text".into()]).unwrap_or(JsValue::FALSE)) {
                    let value = text(&get(&target, "value"));
                    change(|e| e.text = value);
                    // Only the preview: redrawing the field would lose the cursor.
                    let Some(e) = EDIT.with(|e| e.borrow().clone()) else { return Ok(JsValue::UNDEFINED) };
                    let head = query(&id("pi-editor"), ".pi-head .proj-ic");
                    if truthy(&head) {
                        let html = project_icon(&Look { src: None, letters: e.text.clone(), mono: e.color.clone(), tint: String::new(), full: true, dark: false }, 40);
                        let _ = set(&head, "outerHTML", &html.into());
                    }
                }
                Ok(JsValue::UNDEFINED)
            }),
        );
        listen(
            &host,
            "change",
            function(|a| {
                let target = get(&a.get(0), "target");
                if !truthy(&call(&target, "hasAttribute", &["data-pi-file".into()]).unwrap_or(JsValue::FALSE)) {
                    return Ok(JsValue::UNDEFINED);
                }
                let file = get(&get(&target, "files"), "0");
                if !truthy(&file) {
                    return Ok(JsValue::UNDEFINED);
                }
                if number(&get(&file, "size")) > 512.0 * 1024.0 {
                    toast("La imagen pasa de 512 KB");
                    return Ok(JsValue::UNDEFINED);
                }
                let reader = js_sys::Reflect::construct(&global("FileReader").into(), &js_sys::Array::new())?;
                let r = reader.clone();
                listen(
                    &reader,
                    "load",
                    function(move |_| {
                        let data = text(&get(&r, "result"));
                        change(|e| e.data = data);
                        paint_editor();
                        Ok(JsValue::UNDEFINED)
                    }),
                );
                call(&reader, "readAsDataURL", &[file])?;
                Ok(JsValue::UNDEFINED)
            }),
        );
    }

    /// Ajustes › Temas: «Teñir con el color del proyecto».
    pub fn attach() -> Result<(), JsValue> {
        wire_editor();
        // The desktop's «Cambiar ícono…» opens Ajustes › Temas with `?icon=<session>`.
        let wanted = js_sys::Reflect::construct(&global("URLSearchParams").into(), &js_sys::Array::of1(&get(&global("location"), "search")))
            .ok()
            .and_then(|p| call(&p, "get", &["icon".into()]).ok())
            .and_then(|v| v.as_string())
            .unwrap_or_default();
        if !wanted.is_empty() {
            load_then(move || open_editor(&wanted));
        }
        let sw = id("sw-project-tint");
        if !truthy(&sw) {
            return Ok(());
        }
        listen(
            &sw,
            "click",
            function(|_| {
                let on = !LOOKS.with(|l| l.borrow().as_ref().is_some_and(|l| l.tint));
                LOOKS.with(|l| {
                    if let Some(l) = l.borrow_mut().as_mut() {
                        l.tint = on;
                    }
                });
                repaint();
                let body = js_sys::Object::new();
                let _ = js_sys::Reflect::set(&body, &"project_tint".into(), &on.into());
                // The desktop window and the phone read it on their next look (≤ 30 s).
                let _ = invoke(&global("api"), &["/prefs-set".into(), body.into()]);
                Ok(JsValue::UNDEFINED)
            }),
        );
        Ok(())
    }
}
