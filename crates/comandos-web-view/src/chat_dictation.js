// Dictation in the chat box, shared by the web chat and the desktop chat page (the
// phone app does the same in Flutter). Nothing runs until the mic is pressed.
//
// Tap the mic and speak. While it listens the mic turns into «Revisar» (the text
// lands in the box to read and edit) and the send button into «Enviar» (the text
// lands in the box and is sent right away, through the box's own send). Enter
// also sends, Esc or «Cancelar» throws the recording away. The person's own
// computer transcribes it with Whisper (POST /stt): nothing is paid for and the
// audio does not leave home. A transcription that fails keeps the recording for
// «Reintentar».
//
// The audio is taken as plain samples (Web Audio) and sent as a 16 kHz mono WAV,
// which every browser and the desktop's WebKit can make; MediaRecorder formats
// differ between them.
(() => {
  if (window.__cvDictation) return;
  const RATE = 16000;
  const MAX_SECONDS = 300;
  const MIC = '<svg viewBox="0 0 24 24" width="20" height="20" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><rect x="9" y="2" width="6" height="12" rx="3"/><path d="M5 10a7 7 0 0 0 14 0M12 17v5"/></svg>';
  const SQUARE = '<i class="cv-dict-sq" aria-hidden="true"></i>';
  const ARROW = '<svg viewBox="0 0 24 24" width="18" height="18" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M5 12h14M13 6l6 6-6 6"/></svg>';

  let ui = null; // {box, send, mic, strip, submit, sendHtml, sendTitle}
  let phase = "idle"; // idle | starting | recording | transcribing
  let rec = null; // {stream, ctx, node, source, chunks, rate, started, level, tick}
  let mode = "review";
  let job = 0;
  let take = null; // the last recording that failed: {wav, seconds}
  let note = null; // {text, kind: "info"|"error"}
  let noteTimer = 0;

  const can = () => !!(navigator.mediaDevices && navigator.mediaDevices.getUserMedia)
    && !!(window.AudioContext || window.webkitAudioContext);

  function attach(opts) {
    ui = Object.assign({}, opts);
    if (!can()) return false;
    const mic = document.createElement("button");
    mic.type = "button";
    mic.className = opts.micClass || "cv-mic";
    if (opts.micId) mic.id = opts.micId;
    mic.innerHTML = MIC;
    mic.title = "Dictar";
    mic.setAttribute("aria-label", "Dictar");
    opts.send.parentNode.insertBefore(mic, opts.send);
    ui.mic = mic;
    const strip = document.createElement("div");
    strip.className = "cv-dict";
    strip.hidden = true;
    strip.setAttribute("role", "status");
    opts.anchor.parentNode.insertBefore(strip, opts.anchor);
    ui.strip = strip;
    ui.sendHtml = opts.send.innerHTML;
    ui.sendTitle = opts.send.title;
    mic.addEventListener("click", () => {
      if (phase === "idle") start();
      else if (phase === "recording") finish("review");
    });
    // While it listens the send button ends the dictation and sends.
    opts.send.addEventListener("click", (e) => {
      if (phase === "idle") return;
      e.preventDefault();
      e.stopImmediatePropagation();
      if (phase === "recording") finish("send");
    }, true);
    opts.box.addEventListener("keydown", (e) => {
      if (phase === "idle") return;
      if (e.key === "Escape") { e.preventDefault(); e.stopImmediatePropagation(); cancel(); }
      else if (e.key === "Enter" && !e.shiftKey && !e.isComposing) {
        e.preventDefault();
        e.stopImmediatePropagation();
        if (phase === "recording") finish("send");
      }
    }, true);
    strip.addEventListener("click", (e) => {
      const b = e.target.closest("button[data-dict]");
      if (!b) return;
      const act = b.dataset.dict;
      if (act === "cancel") cancel();
      else if (act === "retry") retry();
      else if (act === "discard") { take = null; note = null; draw(); }
      else if (act === "close") { note = null; draw(); }
    });
    document.addEventListener("keydown", (e) => {
      if (e.key === "Escape" && phase !== "idle" && !e.defaultPrevented) cancel();
    });
    draw();
    return true;
  }

  function clock(s) { s = Math.max(0, Math.floor(s)); return Math.floor(s / 60) + ":" + String(s % 60).padStart(2, "0"); }
  function esc(s) { const d = document.createElement("div"); d.textContent = s; return d.innerHTML; }
  function key(act, label, extra) { return '<button type="button" data-dict="' + act + '"' + (extra ? ' class="' + extra + '"' : "") + ">" + label + "</button>"; }
  function say(text, kind, ms) {
    note = { text, kind: kind || "info" };
    clearTimeout(noteTimer);
    if (ms) noteTimer = setTimeout(() => { note = null; draw(); }, ms);
  }

  function draw() {
    if (!ui || !ui.mic) return;
    const { mic, send, strip } = ui;
    const busy = phase !== "idle";
    mic.classList.toggle("rec", busy);
    send.classList.toggle("dict", busy);
    mic.classList.toggle("busy", phase === "transcribing" && mode === "review");
    send.classList.toggle("busy", phase === "transcribing" && mode === "send");
    if (busy) {
      mic.innerHTML = SQUARE + "<span>Revisar</span>";
      mic.title = "Terminar y revisar el texto";
      mic.setAttribute("aria-label", "Terminar y revisar el texto");
      ui.morphed = true;
      send.innerHTML = ARROW + "<span>Enviar</span>";
      send.title = "Terminar y enviar";
      send.disabled = phase !== "recording";
      mic.disabled = phase !== "recording";
    } else {
      mic.innerHTML = MIC;
      mic.title = "Dictar";
      mic.setAttribute("aria-label", "Dictar");
      mic.disabled = false;
      if (ui.morphed) {
        ui.morphed = false;
        send.innerHTML = ui.sendHtml;
        send.title = ui.sendTitle;
        send.disabled = false;
        // The box's own rules for its send button (the desktop's is off when empty).
        if (ui.changed) ui.changed();
      }
    }
    let html = "";
    if (phase === "starting") {
      html = '<span class="cv-dict-t">Abriendo el micrófono…</span>' + key("cancel", "Cancelar");
    } else if (phase === "recording") {
      const lvl = Math.round(Math.min(1, rec ? rec.level : 0) * 100);
      html = '<i class="cv-dict-dot" aria-hidden="true"></i><span class="cv-dict-t">Escuchando ' + clock(rec ? (performance.now() - rec.started) / 1000 : 0)
        + '</span><span class="cv-dict-lvl" aria-hidden="true"><b style="width:' + lvl + '%"></b></span>' + key("cancel", "Cancelar");
    } else if (phase === "transcribing") {
      html = '<i class="cv-dict-spin" aria-hidden="true"></i><span class="cv-dict-t">'
        + (mode === "send" ? "Transcribiendo y enviando…" : "Transcribiendo…") + "</span>" + key("cancel", "Cancelar");
    } else if (take) {
      html = '<span class="cv-dict-t err">' + esc(note ? note.text : "No se pudo transcribir.") + "</span>"
        + key("retry", "Reintentar") + key("discard", "Descartar", "danger");
    } else if (note) {
      html = '<span class="cv-dict-t' + (note.kind === "error" ? " err" : "") + '">' + esc(note.text) + "</span>" + key("close", "Cerrar");
    }
    strip.hidden = !html;
    if (strip.innerHTML !== html) strip.innerHTML = html;
  }

  async function start() {
    if (phase !== "idle") return;
    take = null;
    note = null;
    mode = "review";
    phase = "starting";
    const mine = ++job;
    draw();
    let stream;
    try {
      stream = await navigator.mediaDevices.getUserMedia({ audio: { channelCount: 1, echoCancellation: true, noiseSuppression: true, autoGainControl: true } });
    } catch (e) {
      if (mine !== job) return;
      phase = "idle";
      say(e && e.name === "NotAllowedError"
        ? "Sin permiso de micrófono. Permítelo para esta página y vuelve a intentarlo."
        : "No encontré un micrófono que pueda usar.", "error");
      draw();
      return;
    }
    if (mine !== job) { stream.getTracks().forEach((t) => t.stop()); return; }
    const Ctx = window.AudioContext || window.webkitAudioContext;
    const ctx = new Ctx();
    if (ctx.state === "suspended") ctx.resume().catch(() => {});
    const source = ctx.createMediaStreamSource(stream);
    const node = ctx.createScriptProcessor(4096, 1, 1);
    const mute = ctx.createGain();
    mute.gain.value = 0;
    rec = { stream, ctx, node, source, mute, chunks: [], rate: ctx.sampleRate, started: performance.now(), level: 0, tick: 0 };
    node.onaudioprocess = (ev) => {
      if (!rec) return;
      const data = ev.inputBuffer.getChannelData(0);
      rec.chunks.push(new Float32Array(data));
      let sum = 0;
      for (let i = 0; i < data.length; i++) sum += data[i] * data[i];
      // Speech sits around 0.02–0.2 RMS: map it onto the bar.
      rec.level = Math.min(1, Math.sqrt(sum / data.length) * 6);
    };
    source.connect(node);
    node.connect(mute).connect(ctx.destination);
    phase = "recording";
    rec.tick = setInterval(() => {
      if (phase !== "recording") return;
      if ((performance.now() - rec.started) / 1000 >= MAX_SECONDS) { finish("review"); return; }
      draw();
    }, 250);
    draw();
  }

  function release() {
    if (!rec) return null;
    const r = rec;
    rec = null;
    clearInterval(r.tick);
    try { r.node.disconnect(); r.source.disconnect(); r.mute.disconnect(); } catch (_) {}
    r.stream.getTracks().forEach((t) => t.stop());
    r.ctx.close().catch(() => {});
    return r;
  }

  function cancel() {
    job++;
    release();
    phase = "idle";
    note = null;
    draw();
  }

  // Float samples at `rate` → 16 kHz mono 16-bit WAV, base64.
  function wav(chunks, rate) {
    let length = 0;
    for (const c of chunks) length += c.length;
    const all = new Float32Array(length);
    let at = 0;
    for (const c of chunks) { all.set(c, at); at += c.length; }
    const step = rate / RATE;
    const out = new Int16Array(Math.floor(length / step));
    for (let i = 0; i < out.length; i++) {
      const from = Math.floor(i * step);
      const to = Math.min(length, Math.floor((i + 1) * step));
      let sum = 0;
      for (let j = from; j < to; j++) sum += all[j];
      const v = to > from ? sum / (to - from) : 0;
      out[i] = Math.max(-1, Math.min(1, v)) * 0x7fff;
    }
    const bytes = new Uint8Array(44 + out.length * 2);
    const view = new DataView(bytes.buffer);
    const text = (o, s) => { for (let i = 0; i < s.length; i++) bytes[o + i] = s.charCodeAt(i); };
    text(0, "RIFF"); view.setUint32(4, 36 + out.length * 2, true); text(8, "WAVE");
    text(12, "fmt "); view.setUint32(16, 16, true); view.setUint16(20, 1, true); view.setUint16(22, 1, true);
    view.setUint32(24, RATE, true); view.setUint32(28, RATE * 2, true); view.setUint16(32, 2, true); view.setUint16(34, 16, true);
    text(36, "data"); view.setUint32(40, out.length * 2, true);
    new Int16Array(bytes.buffer, 44).set(out);
    let bin = "";
    for (let i = 0; i < bytes.length; i += 0x8000) bin += String.fromCharCode.apply(null, bytes.subarray(i, i + 0x8000));
    return { wav: btoa(bin), seconds: out.length / RATE };
  }

  function finish(how) {
    if (phase !== "recording") return;
    const r = release();
    mode = how;
    const audio = wav(r.chunks, r.rate);
    if (audio.seconds < 0.3) { phase = "idle"; say("No se oyó nada.", "info", 4000); draw(); return; }
    transcribe(audio, how);
  }

  async function transcribe(audio, how) {
    phase = "transcribing";
    mode = how;
    const mine = ++job;
    draw();
    let text = "";
    try {
      text = ((await api.stt(audio.wav, 30000 + audio.seconds * 1000)) || "").trim();
    } catch (e) {
      if (mine !== job) return;
      phase = "idle";
      take = audio;
      say((e && e.message) || "No se pudo transcribir.", "error");
      draw();
      return;
    }
    if (mine !== job) return;
    phase = "idle";
    if (!text) { say("No se oyó nada.", "info", 4000); draw(); return; }
    insert(text);
    draw();
    if (how === "send" && ui.submit) ui.submit();
  }

  function retry() {
    if (!take || phase !== "idle") return;
    const audio = take;
    take = null;
    note = null;
    // A retry only fills the box: it is not the moment the person chose to send.
    transcribe(audio, "review");
  }

  // At the cursor, with a space on each side where the text needs one.
  function insert(text) {
    const box = ui.box;
    const v = box.value;
    let a = box.selectionStart, b = box.selectionEnd;
    if (a == null || b == null || document.activeElement !== box) a = b = v.length;
    const before = v.slice(0, a), after = v.slice(b);
    const left = before && !/\s$/.test(before) ? " " : "";
    const right = after && !/^\s/.test(after) ? " " : "";
    box.value = before + left + text + right + after;
    const cursor = (before + left + text).length;
    try { box.setSelectionRange(cursor, cursor); } catch (_) {}
    box.dispatchEvent(new Event("input", { bubbles: true }));
    box.focus();
  }

  const api = { attach, can, state: () => phase, cancel, stt: null, wav, insert: (t) => insert(t) };
  const bridge = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.chat;
  if (bridge) {
    // Desktop: the app asks the server and answers with `CV.dictated({id, text, error})`.
    const waiting = new Map();
    let seq = 0;
    api.stt = (audio, ms) => new Promise((ok, fail) => {
      const id = ++seq;
      waiting.set(id, { ok, fail });
      bridge.postMessage(JSON.stringify({ type: "stt", id, audio }));
      setTimeout(() => { if (waiting.delete(id)) fail(new Error("Tu computadora tardó demasiado en transcribir.")); }, ms + 5000);
    });
    api.dictated = (a) => {
      const w = waiting.get(a && a.id);
      if (!w) return;
      waiting.delete(a.id);
      if (a.error) w.fail(new Error(a.error)); else w.ok(a.text || "");
    };
  } else {
    // Web: straight to the server, with the dashboard's token.
    api.stt = async (audio, ms) => {
      const headers = { "Content-Type": "application/json" };
      const token = typeof window.authToken === "function" ? window.authToken() : "";
      if (token) headers["X-Comandos-Token"] = token;
      const ctl = window.AbortController ? new AbortController() : null;
      const timer = ctl ? setTimeout(() => ctl.abort(), ms) : 0;
      let r;
      try {
        r = await fetch("/stt", { method: "POST", headers, body: JSON.stringify({ audio, format: "wav" }), signal: ctl ? ctl.signal : undefined });
      } catch (_) {
        throw new Error("No pude llegar a tu computadora para transcribir.");
      } finally {
        clearTimeout(timer);
      }
      let body = {};
      try { body = await r.json(); } catch (_) {}
      if (!r.ok) throw new Error(body.error || "Tu computadora no pudo transcribir (" + r.status + ").");
      return body.text || "";
    };
  }
  window.__cvDictation = api;
  // The desktop page names its box before this script arrives.
  if (window.__cvDictationHost) attach(window.__cvDictationHost);
})();
