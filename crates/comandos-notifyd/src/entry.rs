//! Binario `comandos-notifyd`: `POST 127.0.0.1:<puerto>/notify` y los popups.
use crate::actions::{self, Effects, Target, TmuxRunner};
use crate::dash::{CheckoutFiles, DashClient, PrefsCache, PrefsSource, resolve_repo_root};
use crate::http::{DismissRequest, HttpEvent, serve_events};
use crate::notice::{Lang, ui_lang};
use crate::popup::{self, Context};
use crate::position::load_anchor;
use crate::sweep;
use gtk::glib;
use std::net::TcpListener;
use std::path::PathBuf;
use std::process::ExitCode;
use std::sync::{Arc, Mutex, mpsc};

/// Opciones de línea de órdenes (N3 del sub-plan).
#[derive(Debug, PartialEq, Eq)]
pub struct Options {
    pub headless: bool,
    pub port: u16,
    pub hooks: PathBuf,
    pub dash: DashClient,
    pub repo_root: Option<PathBuf>,
    /// `--tmux-socket`: la caída a tmux usa `tmux -S <ruta>` (pruebas); sin
    /// él, `tmux` a secas como el Python.
    pub tmux_socket: Option<PathBuf>,
}

pub fn parse_options(args: &[std::ffi::OsString]) -> Result<Options, String> {
    // `~/.claude/hooks` por omisión; sin `HOME` no hay omisión posible (nunca
    // una ruta relativa al directorio de trabajo) y hace falta `--hooks-dir`.
    let mut hooks = std::env::var_os("HOME")
        .filter(|home| !home.is_empty())
        .map(|home| PathBuf::from(home).join(".claude/hooks"));
    let mut options = Options {
        headless: false,
        port: 4778,
        hooks: PathBuf::new(),
        dash: DashClient::parse("http://127.0.0.1:4777").ok_or("URL del tablero")?,
        repo_root: None,
        tmux_socket: None,
    };
    let mut args = args.iter().cloned();
    while let Some(arg) = args.next() {
        match arg.to_str() {
            Some("--headless") => options.headless = true,
            Some("--port") => {
                let value = args.next().ok_or("--port necesita un número")?;
                options.port = value
                    .to_str()
                    .and_then(|v| v.parse().ok())
                    .ok_or("--port necesita un número")?;
            }
            Some("--hooks-dir") => {
                hooks = Some(args.next().ok_or("--hooks-dir necesita una ruta")?.into());
            }
            Some("--dash-url") => {
                let value = args.next().ok_or("--dash-url necesita una URL")?;
                options.dash = value
                    .to_str()
                    .and_then(DashClient::parse)
                    .ok_or("--dash-url necesita http://<host>[:<puerto>]")?;
            }
            Some("--repo-root") => {
                options.repo_root =
                    Some(args.next().ok_or("--repo-root necesita una ruta")?.into());
            }
            Some("--tmux-socket") => {
                options.tmux_socket =
                    Some(args.next().ok_or("--tmux-socket necesita una ruta")?.into());
            }
            _ => return Err(format!("opción desconocida: {}", arg.to_string_lossy())),
        }
    }
    options.hooks = hooks.ok_or("HOME no está definido: hace falta --hooks-dir")?;
    Ok(options)
}

/// Archivos del checkout (`resolve_repo_root`); avisa si no se encontró o no
/// tiene `config/themes.json` (los popups saldrían con el tema base y la
/// viñeta `•` de icono).
fn checkout_files(options: &Options) -> CheckoutFiles {
    let env_repo = std::env::var(comandos_core::repo::REPO_ENV).ok();
    let exe = std::env::current_exe().ok();
    let repo = resolve_repo_root(
        options.repo_root.as_deref(),
        env_repo.as_deref(),
        &options.hooks,
        exe.as_deref(),
    );
    let files = CheckoutFiles::new(repo.as_deref());
    let missing = match &files.themes_file {
        None => Some("no se encontró el checkout".to_string()),
        Some(themes) if !themes.is_file() => Some(format!("no existe {}", themes.display())),
        Some(_) => None,
    };
    if let Some(missing) = missing {
        eprintln!(
            "comandos-notifyd: aviso: {missing} (tema base e iconos «•»); usa --repo-root o {}",
            comandos_core::repo::REPO_ENV
        );
    }
    files
}

/// «Abrir» (`open_session`): tablero y, si no responde, tmux + `wmctrl`, en
/// un hilo propio para no bloquear el de GTK.
fn open_action(effects: Effects) -> popup::OpenAction {
    Box::new(move |session: &str, pane: &str| {
        let effects = effects.clone();
        let target = Target {
            session: session.to_string(),
            pane: pane.to_string(),
        };
        actions::in_background("notifyd-open", move || {
            actions::open_session(&effects, &target);
        });
    })
}

/// La acción no se completó: el popup que la pidió ya se cerró, así que la causa
/// literal vuelve como aviso propio (antes solo iba a stderr y el handoff se daba
/// por hecho). Se pinta en el hilo de GTK; `idle_add_once` acepta otros hilos.
fn report_failure(
    target: &Target,
    action: actions::FailedAction,
    failure: &actions::ActionFailure,
    lang: Lang,
) {
    let notice = actions::failure_notice(target, action, failure, lang);
    glib::idle_add_once(move || popup::show(notice));
}

fn handoff_action(effects: Effects, lang: Lang) -> popup::HandoffAction {
    Box::new(move |session: &str, pane: &str, reopen: bool| {
        let effects = effects.clone();
        let target = Target {
            session: session.to_string(),
            pane: pane.to_string(),
        };
        actions::in_background("notifyd-handoff", move || {
            if let Err(failure) = actions::handoff_terminate(&effects, &target, reopen) {
                report_failure(&target, actions::FailedAction::Handoff, &failure, lang);
            }
        });
    })
}

fn exit_pane_action(effects: Effects, lang: Lang) -> popup::ExitPaneAction {
    Box::new(move |session: &str, pane: &str, close_terminal: bool| {
        let effects = effects.clone();
        let target = Target {
            session: session.to_string(),
            pane: pane.to_string(),
        };
        actions::in_background("notifyd-exit-pane", move || {
            if let Err(failure) = actions::exit_pane(&effects, &target, close_terminal) {
                report_failure(&target, actions::FailedAction::ExitPane, &failure, lang);
            }
        });
    })
}

fn snooze_action(effects: Effects) -> popup::SnoozeAction {
    Box::new(move |session: &str, pane: &str, delta_tokens: u64| {
        let effects = effects.clone();
        let target = Target {
            session: session.to_string(),
            pane: pane.to_string(),
        };
        actions::in_background("notifyd-snooze", move || {
            if !actions::context_snooze(&effects, &target, delta_tokens) {
                eprintln!(
                    "comandos-notifyd: on_snooze no pudo completarse para {}:{}",
                    target.session, target.pane
                );
            }
        });
    })
}

fn hub_approval_action(effects: Effects) -> popup::HubApprovalAction {
    Box::new(move |approval_id: &str, approve: bool| {
        let effects = effects.clone();
        let id = approval_id.to_string();
        actions::in_background("notifyd-hub-approval", move || {
            if !actions::hub_approval_decide(&effects, &id, approve) {
                eprintln!(
                    "comandos-notifyd: on_hub_approval no pudo completarse para id={id:?}"
                );
            }
        });
    })
}

fn skill_proposal_action(effects: Effects) -> popup::SkillProposalAction {
    Box::new(move |candidate_id: &str, forge: bool| {
        let effects = effects.clone();
        let id = candidate_id.to_string();
        actions::in_background("notifyd-skill-proposal", move || {
            if !actions::skill_proposal_decide(&effects, &id, forge) {
                eprintln!(
                    "comandos-notifyd: on_skill_proposal no pudo completarse para id={id:?}"
                );
            }
        });
    })
}

/// Lanza el barrido de «te espera» y `hub_approval`: pregunta a la pila por el
/// canal del hilo de GTK y cierra cualquier popup ya resuelto en el servidor.
fn start_sweep(dash: DashClient) {
    let spawned = std::thread::Builder::new()
        .name("notifyd-sweep".into())
        .spawn(move || {
            let dash_hub = dash.clone();
            sweep::run(
                &dash,
                |every| {
                    std::thread::sleep(every);
                    // Safety net: sweep hub_approval popups resolved externally
                    // (e.g. via chat, CLI `cc-approve`, or TTL expiration).
                    let (tx, rx) = mpsc::sync_channel(1);
                    glib::idle_add_once(move || {
                        let _ = tx.send(popup::pending_hub_approval_ids());
                    });
                    if let Ok(hub_ids) = rx.recv_timeout(sweep::SWEEP_EVERY) {
                        for aid in hub_ids {
                            let path = format!("/api/hub/approval-status?id={aid}");
                            let resolved = dash_hub
                                .get_json(&path, sweep::STATE_TIMEOUT)
                                .and_then(|v| {
                                    match v.get("status").and_then(|s| s.as_str()) {
                                        Some("pending") => Some(false),
                                        Some(_) => Some(true),
                                        None if v.get("ok").and_then(|b| b.as_bool()) == Some(false) => {
                                            Some(true)
                                        }
                                        None => None,
                                    }
                                })
                                .unwrap_or(false);
                            if resolved {
                                let req = DismissRequest {
                                    event_id: aid,
                                    session: String::new(),
                                    pane: String::new(),
                                    kind: "hub_approval".into(),
                                };
                                glib::idle_add_once(move || popup::dismiss(&req));
                            }
                        }
                    }
                    true
                },
                || {
                    let (tx, rx) = mpsc::sync_channel(1);
                    // Siempre como fuente del bucle de GTK (`invoke` podría
                    // ejecutarla en este hilo, que no tiene la pila).
                    glib::idle_add_once(move || {
                        let _ = tx.send(popup::has_waiting());
                    });
                    rx.recv_timeout(sweep::SWEEP_EVERY).unwrap_or(false)
                },
                |state| {
                    glib::idle_add_once(move || popup::close_stale(&state));
                },
            );
        });
    if let Err(err) = spawned {
        eprintln!("comandos-notifyd: no se pudo arrancar el barrido de esperas: {err}");
    }
}

fn listen(port: u16) -> Option<TcpListener> {
    match TcpListener::bind(("127.0.0.1", port)) {
        Ok(listener) => Some(listener),
        Err(err) => {
            eprintln!("comandos-notifyd: no se pudo escuchar en 127.0.0.1:{port}: {err}");
            None
        }
    }
}

/// Arranca el hilo del servidor; los eventos aceptados (`/notify`, `/dismiss`) salen por el canal.
fn start_server(listener: TcpListener, hooks: PathBuf) -> Option<mpsc::Receiver<HttpEvent>> {
    let (sink, events) = mpsc::channel::<HttpEvent>();
    let server = std::thread::Builder::new()
        .name("notifyd-accept".into())
        .spawn(move || serve_events(listener, sink, hooks));
    match server {
        Ok(_) => Some(events),
        Err(err) => {
            eprintln!("comandos-notifyd: no se pudo arrancar el servidor: {err}");
            None
        }
    }
}

fn run_headless(listener: TcpListener, port: u16, hooks: PathBuf) -> ExitCode {
    let Some(events) = start_server(listener, hooks) else {
        return ExitCode::FAILURE;
    };
    println!("comandos-notifyd listo en 127.0.0.1:{port} (popups propios v3)");
    // Sin pantalla (solo pruebas): cada aviso aceptado es una línea JSON.
    for ev in events {
        match ev {
            HttpEvent::Notify(notice) => match serde_json::to_string(&notice.fields()) {
                Ok(line) => println!("{line}"),
                Err(err) => eprintln!("comandos-notifyd: aviso sin serializar: {err}"),
            },
            HttpEvent::Dismiss(req) => {
                let line = serde_json::json!({
                    "dismiss": true,
                    "eventId": req.event_id,
                    "session": req.session,
                    "pane": req.pane,
                    "kind": req.kind,
                });
                println!("{line}");
            }
        }
    }
    // El canal solo se cierra si el hilo del servidor terminó: sin él no hay
    // servicio, así que se sale con error para que systemd lo reinicie.
    eprintln!("comandos-notifyd: el servidor HTTP terminó; se sale");
    ExitCode::FAILURE
}

fn run_gtk(options: Options, lang: Lang, listener: TcpListener, port: u16) -> ExitCode {
    if let Err(err) = gtk::init() {
        eprintln!("comandos-notifyd: GTK no pudo arrancar (¿sin pantalla?): {err}");
        return ExitCode::FAILURE;
    }
    let files = checkout_files(&options);
    let cache = Arc::new(Mutex::new(PrefsCache::default()));
    let source = PrefsSource {
        dash: options.dash.clone(),
        themes_file: files.themes_file,
    };
    // Como `apply_theme_css()` al principio de `main()`: el tema antes del bucle.
    source.refresh(&cache);
    let pos_file = options.hooks.join("notifyd-pos.json");
    let fx = Effects {
        dash: options.dash.clone(),
        tmux: options
            .tmux_socket
            .clone()
            .map_or_else(TmuxRunner::system, TmuxRunner::with_socket),
        wmctrl: "wmctrl".into(),
    };
    popup::install(
        Context {
            lang,
            icons_dir: files.icons_dir,
            pos_file: pos_file.clone(),
            prefs: Arc::clone(&cache),
            prefs_source: source.clone(),
            on_open: open_action(fx.clone()),
            on_handoff: handoff_action(fx.clone(), lang),
            on_exit_pane: exit_pane_action(fx.clone(), lang),
            on_snooze: snooze_action(fx.clone()),
            on_hub_approval: hub_approval_action(fx.clone()),
            on_skill_proposal: skill_proposal_action(fx),
        },
        load_anchor(&pos_file),
    );
    let Some(events) = start_server(listener, options.hooks.clone()) else {
        return ExitCode::FAILURE;
    };
    // Puente al hilo de GTK: `/prefs` se refresca aquí (bloquea) y el popup se
    // crea con `idle_add`, como el `GLib.idle_add(native_notify, …)` del Python.
    let forwarder = std::thread::Builder::new()
        .name("notifyd-forward".into())
        .spawn(move || {
            for ev in events {
                match ev {
                    HttpEvent::Dismiss(req) => {
                        glib::idle_add_once(move || popup::dismiss(&req));
                    }
                    HttpEvent::Notify(notice) => {
                        source.refresh(&cache);
                        // La consulta a X11 solo corre para los avisos que el foco
                        // puede suprimir; para el resto vale «sin foco» y se pintan.
                        let comandos_focused =
                            actions::focus_suppressible_notice(&notice.kind, &notice.session)
                                && actions::focus_for(
                                    &notice.kind,
                                    actions::is_comandos_desktop_focused,
                                );
                        if actions::should_suppress_popup(&notice.kind, comandos_focused) {
                            // Solo se omite el popup: el aviso ya quedó registrado por
                            // quien lo mandó y la app enfocada lo lleva por dentro.
                            eprintln!(
                                "comandos-notifyd: popup `{}` suprimido para {}:{} (ComandOS enfocado)",
                                notice.kind, notice.session, notice.pane
                            );
                            continue;
                        }
                        glib::idle_add_once(move || popup::show_with_focus(notice, comandos_focused));
                    }
                }
            }
            eprintln!("comandos-notifyd: el servidor HTTP terminó; se sale");
            glib::idle_add_once(gtk::main_quit);
        });
    if let Err(err) = forwarder {
        eprintln!("comandos-notifyd: no se pudo arrancar el puente a GTK: {err}");
        return ExitCode::FAILURE;
    }
    start_sweep(options.dash.clone());
    println!("comandos-notifyd listo en 127.0.0.1:{port} (popups propios v3)");
    gtk::main();
    // Solo se llega aquí si el servidor terminó.
    ExitCode::FAILURE
}

pub fn run(args: &[std::ffi::OsString]) -> ExitCode {
    let options = match parse_options(args) {
        Ok(options) => options,
        Err(err) => {
            eprintln!("comandos-notifyd: {err}");
            return ExitCode::from(2);
        }
    };
    // `UI_LANG` se fija una vez al arrancar, como en el Python.
    let lang = ui_lang(
        &options.hooks.join("cc-notify.conf"),
        std::env::var("LANG").ok().as_deref(),
    );
    let Some(listener) = listen(options.port) else {
        return ExitCode::FAILURE;
    };
    let port = listener.local_addr().map_or(options.port, |a| a.port());
    if options.headless {
        return run_headless(listener, port, options.hooks);
    }
    run_gtk(options, lang, listener, port)
}
