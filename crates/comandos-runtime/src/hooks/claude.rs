//! `comandos hook claude`: transcripción de `hooks/cc-notify.sh` (el oráculo de
//! `tests/hook_claude_parity.rs`). Mismo estado, misma línea de timeline, mismo
//! evento N1, misma contabilidad de uso, mismo POST a cc-notifyd y mismo sonido.
use super::conf::Conf;
use super::events_jsonl;
use super::input::{
    Input, Place, adapter_input, agent_name, clock, env_bytes, hostname_device, locate, path,
    stdin_input,
};
use super::jq::{J, jq_compact};
use super::notify_http::{self, Desktop, Voice};
use super::state_file::{self, State};
use super::text::{contains_ci, cut, head_c, jq_lossy, mdclean, strip_nl, tr};
use super::transcript::{TURN_LINES, last_block, question, read_tail, turn_text};
use super::usage_hook::{self, Identity};
use crate::replies::Signal;
use serde_json::{Value, json};
use std::ffi::OsStr;
use std::os::unix::ffi::OsStrExt;
use std::path::PathBuf;

struct Hook {
    home: PathBuf,
    state_dir: PathBuf,
    events: PathBuf,
    conf: Conf,
    input: Input,
    agent_name: Vec<u8>,
    proj: Vec<u8>,
    now: i64,
    now_ms: i64,
    pane: String,
    session: Vec<u8>,
    pane_pid: Vec<u8>,
    state_key: Vec<u8>,
    state_file: PathBuf,
    notice_play: &'static str,
    /// Pasos de contabilidad para el proceso de entrega.
    usage: Vec<Value>,
    voice: Option<Voice>,
    desktop: Option<Desktop>,
    dismiss: Option<String>,
    context_prompt: Option<(String, String)>,
}

impl Hook {
    fn identity(&self) -> Identity {
        let s = |b: &[u8]| jq_lossy(b);
        Identity {
            agent: s(&self.input.agent),
            session: s(&self.session),
            pane: self.pane.clone(),
            cwd: s(&self.input.cwd),
            prompt_id: s(&self.input.prompt_id),
            agent_session_id: s(&self.input.agent_session_id),
            now: self.now,
            now_ms: self.now_ms,
            model: self.input.usage_model.clone(),
            effort: self.input.usage_effort.clone(),
        }
    }

    fn lifecycle(&mut self, status: &str, capture: bool) {
        let id = self.identity();
        let capture = capture
            .then(|| usage_hook::capture_payload(&id, status))
            .flatten();
        let life = usage_hook::lifecycle_payload(&id, status);
        self.usage.push(usage_hook::step(capture, life));
    }

    /// `write_state`: estado atómico, línea de timeline y contabilidad de uso.
    fn write_state(&mut self, status: &str, detail: &[u8], options: &[u8], last: &[u8]) {
        let state = State {
            project: &self.proj,
            status,
            detail,
            cwd: &self.input.cwd,
            ts: self.now,
            options,
            last,
            agent: &self.input.agent,
            session: &self.session,
            pane: &self.pane,
        };
        if !state_file::write_domain(
            &self.home,
            &self.state_dir,
            &self.state_key,
            &self.state_file,
            &state,
        ) {
            return;
        }
        let (project, detail) = (jq_lossy(&self.proj), jq_lossy(&cut(detail, 280)));
        let line = jq_compact(&[
            ("project", J::S(&project)),
            ("status", J::S(status)),
            ("detail", J::S(&detail)),
            ("ts", J::I(self.now)),
        ]);
        events_jsonl::append_domain(&self.home, &self.events, &line);
        self.lifecycle(status, true);
    }

    /// `event_v2`: evento N1 en SQLite y reclamo del sonido para esta máquina.
    fn event_v2(&mut self, title: &[u8], excerpt: &[u8]) {
        let i = &self.input;
        let hook = if i.hook_event_arg.is_empty() {
            &i.event
        } else {
            &i.hook_event_arg
        };
        let session: &[u8] = if self.pane.is_empty() {
            b""
        } else {
            &self.session
        };
        let s = |b: &[u8]| Value::String(jq_lossy(b));
        let payload = json!({
            "hookEvent": s(hook), "agent": s(&i.agent), "cwd": s(&i.cwd), "project": s(&self.proj),
            "session": s(session), "pane": self.pane, "panePid": s(&self.pane_pid),
            "conversationId": s(&i.agent_session_id), "turnId": s(&i.turn_id), "promptId": s(&i.prompt_id),
            "requestId": s(&i.request_id), "notificationType": s(&i.notification_type),
            "title": s(title), "excerpt": s(&cut(excerpt, 500)), "occurredAtMs": self.now_ms,
        });
        self.notice_play = match crate::events_cli::record_event(&payload, Some(&hostname_device()))
        {
            Ok(true) => "play",
            Ok(false) => "",
            Err(_) => "legacy",
        };
    }

    /// Feed de `/replies` del teléfono (`crate::replies`): mismo `session`/`pane`
    /// que el estado del pane.
    fn reply(&self, signal: crate::replies::Signal) {
        let (agent, session, conversation) = (
            jq_lossy(&self.input.agent),
            jq_lossy(&self.session),
            jq_lossy(&self.input.agent_session_id),
        );
        let place = crate::replies::Place {
            session: &session,
            pane: &self.pane,
            agent: &agent,
            conversation: &conversation,
        };
        crate::replies::record(&self.home.join(".claude/hooks"), &place, signal, self.now_ms);
    }

    /// Schedules a best-effort `POST /dismiss` to `cc-notifyd` for this pane.
    fn schedule_dismiss(&mut self, kind: Option<&str>) {
        let session = jq_lossy(&self.session);
        if session.is_empty() && self.pane.is_empty() {
            return;
        }
        let mut fields = vec![("session", J::S(&session))];
        if !self.pane.is_empty() {
            fields.push(("pane", J::S(&self.pane)));
        }
        if let Some(k) = kind {
            fields.push(("kind", J::S(k)));
        }
        self.dismiss = Some(jq_compact(&fields));
    }

    /// Lanza el proceso de entrega (uso, voz, popup) y sale sin esperarlo.
    fn finish(self) -> i32 {
        notify_http::spawn(notify_http::Job {
            home: self.home,
            usage: self.usage,
            volume: self.conf.volume,
            voice: self.voice,
            desktop: self.desktop,
            dismiss: self.dismiss,
            context_prompt: self.context_prompt,
        });
        0
    }
}

pub fn run(args: &[String]) -> i32 {
    if std::env::var_os("COMANDOS_SILENT_AGENT").is_some_and(|v| v == "1") {
        return 0;
    }
    let home = path(&env_bytes("HOME"));
    let hooks_dir = home.join(".claude/hooks");
    let state_dir = hooks_dir.join("state");
    // Sellado no vuelve a crear la colección de archivos retirada.
    match comandos_store::domains::caller::CallerAccess::open(&home, "session-status") {
        Ok(access) if access.mode() != comandos_store::unified::Mode::Sealed => {
            let _ = std::fs::create_dir_all(&state_dir);
        }
        Ok(_) => {}
        Err(error) => {
            eprintln!("comandos hook: {error}");
            return 0;
        }
    }
    let conf = Conf::load(&hooks_dir, &env_bytes("LANG"));
    let adapter = matches!(
        args.first().map(String::as_str),
        Some("--agent" | "--event")
    );
    let Some(input) = (if adapter {
        Some(adapter_input(args))
    } else {
        stdin_input()
    }) else {
        return 0;
    };
    let place = locate(&input);
    let (now, now_ms) = clock();
    let Place {
        proj,
        pane,
        session,
        pane_pid,
        state_key,
    } = place;
    // Evento Grok vigente del pane (solo IDs de correlación): un `Stop` tardío del
    // prompt A no puede pisar el `working` del prompt B.
    let mut grok_name = b".".to_vec();
    grok_name.extend_from_slice(&state_key);
    grok_name.extend_from_slice(b".grok");
    let grok_current = state_dir.join(OsStr::from_bytes(&grok_name));
    if let Some(normalized) = &input.grok
        && matches!(
            super::grok::accept_and_record(&grok_current, normalized),
            Ok(false)
        )
    {
        return 0;
    }
    let mut file_name = state_key.clone();
    file_name.extend_from_slice(b".json");
    let mut hook = Hook {
        state_file: state_dir.join(OsStr::from_bytes(&file_name)),
        home,
        events: hooks_dir.join("events.jsonl"),
        state_dir,
        conf,
        agent_name: agent_name(&input.agent),
        input,
        proj,
        now,
        now_ms,
        pane,
        session,
        pane_pid,
        state_key,
        notice_play: "legacy",
        usage: Vec::new(),
        voice: None,
        desktop: None,
        dismiss: None,
        context_prompt: None,
    };
    dispatch(&mut hook);
    hook.finish()
}

fn joined(parts: &[&[u8]]) -> Vec<u8> {
    parts.concat()
}

/// El `case "$event"` del bash y todo lo que sigue.
fn dispatch(h: &mut Hook) {
    let lang = h.conf.lang;
    let event = h.input.event.clone();
    let name = h.agent_name.clone();
    let last = env_bytes("LAST");
    let transcript = path(&h.input.transcript);
    let has_transcript = !h.input.transcript.is_empty() && transcript.is_file();
    // Una sola lectura (desde el final) del transcript por invocación.
    let tail = || read_tail(&transcript, TURN_LINES);
    let (title, body, full, options, sound, kind);
    match event.as_slice() {
        b"UserPromptSubmit" => {
            let last = state_file::previous_answer_domain(&h.home, &h.state_file);
            h.write_state("working", b"", b"", &last);
            h.event_v2(&name, b"");
            h.reply(Signal::Prompt);
            h.schedule_dismiss(Some("waiting"));
            if !h.session.is_empty() && h.pane.starts_with('%') {
                h.context_prompt = Some((jq_lossy(&h.session), h.pane.clone()));
            }
            return;
        }
        b"GrokIdle" => {
            let last = state_file::detail_or_last_domain(&h.home, &h.state_file);
            let msg = h.input.msg.clone();
            h.write_state("idle", &msg, b"", &last);
            h.schedule_dismiss(Some("waiting"));
            if h.input.hook_event_arg == b"GrokCancelled" {
                h.event_v2(&name, &msg);
            }
            return;
        }
        b"SessionEnd" => {
            h.event_v2(&name, b"");
            h.reply(Signal::Cleared);
            h.schedule_dismiss(None);
            h.lifecycle("end", false);
            let _ = std::fs::remove_file(&h.state_file);
            let mut grok = b".".to_vec();
            grok.extend_from_slice(&h.state_key);
            grok.extend_from_slice(b".grok");
            let _ = std::fs::remove_file(h.state_dir.join(OsStr::from_bytes(&grok)));
            return;
        }
        b"Notification" => {
            let (prev_s, prev_t) = state_file::previous_status_domain(&h.home, &h.state_file);
            title = joined(&[
                "🟡 [".as_bytes(),
                &h.proj,
                b"] ",
                &name,
                b" ",
                lang.attn.as_bytes(),
            ]);
            let mut b = if h.input.msg.is_empty() {
                lang.wait_body.as_bytes().to_vec()
            } else {
                h.input.msg.clone()
            };
            let mut opts = h.input.options_arg.clone();
            let mut f = h.input.full_arg.clone();
            if has_transcript {
                let tail = tail();
                match last_block(&tail).as_ref().and_then(question) {
                    Some(q) => {
                        let qtext = cut(&q.full, 260);
                        opts = q.options;
                        if !qtext.is_empty() {
                            b = qtext;
                        }
                        f = q.full.clone();
                        if !q.list.is_empty() {
                            f = joined(&[&q.full, b"\n\n", lang.opts.as_bytes(), b"\n", &q.list]);
                        }
                    }
                    None => {
                        let raw = turn_text(&tail);
                        let preview = head_c(&tr(&raw, b'\n', b' '), 260).to_vec();
                        if !preview.is_empty() {
                            b = joined(&[&b, b"\n", &preview]);
                        }
                        if !raw.is_empty() {
                            f = cut(&raw, 60000);
                        }
                    }
                }
            }
            if opts.is_empty() && contains_ci(&h.input.msg, b"permi") {
                opts = lang.yes_always.as_bytes().to_vec();
            }
            // Respaldo del `PermissionRequest` (versiones sin él): no sustituye
            // la pregunta que ese hook ya abrió.
            let permission = match h.input.notification_type.as_slice() {
                b"" => contains_ci(&h.input.msg, b"permi"),
                kind => kind == b"permission_prompt",
            };
            if permission {
                let text = jq_lossy(&b);
                let material = jq_lossy(&h.input.msg);
                h.reply(Signal::Ask {
                    text: &text,
                    material: &material,
                    fallback: true,
                });
            }
            let detail = cut(if f.is_empty() { &b } else { &f }, 60000);
            h.write_state("waiting", &detail, &opts, &last);
            h.event_v2(&joined(&[&name, b" ", lang.attn.as_bytes()]), &b);
            // Anti-spam: ya estaba esperando hace menos de 10 minutos.
            let prev_t = if prev_t.is_empty() {
                Some(0)
            } else {
                prev_t.parse::<i64>().ok()
            };
            if prev_s == "waiting" && prev_t.is_some_and(|t| h.now - t < 600) {
                return;
            }
            (body, full, options, sound, kind) =
                (b, f, opts, h.conf.sound_attention.clone(), "waiting");
        }
        // El permiso a la vista, solo para el feed: el `Notification` que le sigue
        // hace el estado, el aviso y la voz.
        b"PermissionRequest" => {
            let text = crate::replies::ask_summary(&h.input.tool_name, &h.input.tool_input);
            let material = format!("{}{}", h.input.tool_name, h.input.tool_input);
            h.reply(Signal::Ask {
                text: &text,
                material: &material,
                fallback: false,
            });
            return;
        }
        b"GrokError" => {
            title = joined(&["🔴 [".as_bytes(), &h.proj, b"] ", &name, b" error"]);
            let b = if h.input.msg.is_empty() {
                b"Error del motor".to_vec()
            } else {
                h.input.msg.clone()
            };
            h.write_state("error", &cut(&b, 60000), b"", &last);
            h.event_v2(&joined(&[&name, b" error"]), &b);
            h.schedule_dismiss(Some("waiting"));
            // `urgency=critical` del bash no viaja en ningún payload; el `kind`
            // sigue siendo `done` (solo `Notification` es `waiting`).
            (body, full, options, sound, kind) = (
                b.clone(),
                b,
                Vec::new(),
                h.conf.sound_attention.clone(),
                "done",
            );
        }
        _ => {
            title = joined(&[
                "✅ [".as_bytes(),
                &h.proj,
                b"] ",
                &name,
                b" ",
                lang.done.as_bytes(),
            ]);
            let mut f = h.input.full_arg.clone();
            let mut preview = if f.is_empty() {
                Vec::new()
            } else {
                head_c(&tr(&f, b'\n', b' '), 180).to_vec()
            };
            if has_transcript {
                let raw = turn_text(&tail());
                preview = head_c(&tr(&raw, b'\n', b' '), 180).to_vec();
                if !raw.is_empty() {
                    f = cut(&raw, 60000);
                }
            }
            let b = if preview.is_empty() {
                lang.done_body.as_bytes().to_vec()
            } else {
                preview
            };
            let detail = cut(if f.is_empty() { &b } else { &f }, 60000);
            if event == b"Stop" {
                // El texto del hook (el transcript puede ir atrás del turno).
                let text = if !h.input.last_message.is_empty() {
                    h.input.last_message.clone()
                } else if !h.input.full_arg.is_empty() {
                    jq_lossy(&h.input.full_arg)
                } else {
                    jq_lossy(&f)
                };
                let id = jq_lossy(if h.input.turn_id.is_empty() {
                    &h.input.prompt_id
                } else {
                    &h.input.turn_id
                });
                h.reply(Signal::Done { text: &text, id: &id });
            }
            h.write_state("done", &detail, b"", &last);
            h.event_v2(&joined(&[&name, b" ", lang.done.as_bytes()]), &b);
            h.schedule_dismiss(Some("waiting"));
            (body, full, options, sound, kind) =
                (b, f, Vec::new(), h.conf.sound_done.clone(), "done");
        }
    }
    let body = mdclean(&body);
    if (kind == "done" && !h.conf.notify_on_done)
        || (kind == "waiting" && !h.conf.notify_on_attention)
    {
        return;
    }
    h.voice = voice(h, kind, sound);
    h.desktop = desktop(h, &title, &body, kind, &options, &full);
}

/// `notify_voice` decidido aquí; lo ejecuta el proceso de entrega.
fn voice(h: &Hook, kind: &str, sound: Vec<u8>) -> Option<Voice> {
    if !matches!(h.notice_play, "play" | "legacy") {
        return None;
    }
    // Silencio maestro: si SOUND_ENABLED=0 o VOLUME=0, no suena NADA (ni voz ni chime).
    if !h.conf.sound_enabled || h.conf.volume == 0 {
        return None;
    }
    let lang = &h.conf.lang;
    let speak = match kind {
        "waiting" if h.conf.speak_attention => {
            Some(joined(&[&h.proj, b" ", lang.speak_wait.as_bytes()]))
        }
        "done" if h.conf.speak_done => Some(joined(&[&h.proj, b" ", lang.speak_done.as_bytes()])),
        _ => None,
    };
    let mut model = b".local/share/piper-voices/".to_vec();
    model.extend_from_slice(&h.conf.piper_voice);
    model.extend_from_slice(b".onnx");
    Some(Voice {
        sound: speak.is_none().then_some(sound),
        speak,
        piper_model: h.home.join(OsStr::from_bytes(&model)),
        spd_lang: lang.spd_lang,
    })
}

/// `notify_desktop`: el cuerpo de `jq -cn` para cc-notifyd y el respaldo de macOS.
fn desktop(
    h: &Hook,
    title: &[u8],
    body: &[u8],
    kind: &str,
    options: &[u8],
    full: &[u8],
) -> Option<Desktop> {
    if !h.conf.desktop_notify {
        return None;
    }
    let texts = [title, body, &h.session, &h.proj, options, full].map(jq_lossy);
    let mut fields = vec![
        ("title", J::S(&texts[0])),
        ("body", J::S(&texts[1])),
        ("session", J::S(&texts[2])),
        ("kind", J::S(kind)),
        ("project", J::S(&texts[3])),
        ("options", J::S(&texts[4])),
        ("full", J::S(&texts[5])),
    ];
    if !h.pane.is_empty() {
        fields.push(("pane", J::S(&h.pane)));
    }
    let osa_script = joined(&[
        b"display notification \"",
        strip_nl(&tr(head_c(body, 200), b'"', b'\'')),
        b"\" with title \"",
        strip_nl(&tr(title, b'"', b'\'')),
        b"\"",
    ]);
    Some(Desktop {
        payload: jq_compact(&fields),
        osa_script,
    })
}
