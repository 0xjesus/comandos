// «Leer»: reads an answer aloud with a free voice. Shared by the web chat and the
// desktop chat page. Nothing loads or runs until the button is pressed.
//
// The audio comes from `synth(text) → Promise<ArrayBuffer>` (an mp3 of Edge's voice,
// rendered by the person's own computer at POST /tts) and plays through Web Audio:
// the desktop's WebKit decodes it there, while its <audio> element loads nothing.
// When Edge fails and the browser has its own voice, that one reads. One answer at
// a time: pressing «Leer» again stops it.
(() => {
  if (window.__cvSpeech) return;
  // The first piece is short so the voice starts in a couple of seconds; the next
  // ones render while it speaks.
  const FIRST = 200;
  const MAX = 700;
  let gen = 0;
  let now = null; // {button, source, from}
  let ctx = null;

  // The answer as text to say: no code, tables, diagrams or buttons; if stripping
  // tables leaves nothing, fall back to reading the table text cleanly.
  function textOf(body) {
    const extract = (stripTables) => {
      const clone = body.cloneNode(true);
      const skip = stripTables
        ? ".cv-code,pre,table,.cv-table,svg,img,button,.cv-acts,.cv-pdf,.mermaid,.cv-media-slot,.cv-media-drawer,.cv-video,.cv-video-bar,.cv-audio"
        : ".cv-code,pre,svg,img,button,.cv-acts,.cv-pdf,.mermaid,.cv-media-slot,.cv-media-drawer,.cv-video,.cv-video-bar,.cv-audio";
      clone.querySelectorAll(skip).forEach((n) => n.remove());
      if (!stripTables) {
        clone.querySelectorAll("th,td").forEach((n) => n.append(", "));
        clone.querySelectorAll("tr").forEach((n) => n.append(".\n"));
      }
      clone.querySelectorAll("p,li,h1,h2,h3,h4,h5,h6,blockquote,br,div").forEach((n) => n.append(" \n"));
      return (clone.textContent || "").replace(/[ \t]+/g, " ").replace(/,\s*\./g, ".").replace(/\s*\n\s*/g, "\n").trim();
    };
    return extract(true) || extract(false);
  }
  // Pieces of at most MAX characters, cut at the end of a sentence or a line.
  function chunks(text) {
    const out = [];
    let cur = "";
    const push = (piece) => {
      if (cur && cur.length + piece.length + 1 > (out.length ? MAX : FIRST)) { out.push(cur); cur = ""; }
      cur = cur ? cur + " " + piece : piece;
    };
    for (const line of text.split("\n")) {
      for (let s of line.match(/[^.!?…]+[.!?…]*\s*/g) || []) {
        s = s.trim();
        while (s.length > MAX) {
          const cut = s.lastIndexOf(" ", MAX) > MAX / 2 ? s.lastIndexOf(" ", MAX) : MAX;
          push(s.slice(0, cut));
          s = s.slice(cut).trim();
        }
        if (s) push(s);
      }
    }
    if (cur) out.push(cur);
    return out;
  }
  function mark(button, state) {
    button.classList.toggle("reading", state === "reading");
    button.classList.toggle("fail", state === "fail");
    if (state === "fail") setTimeout(() => button.classList.remove("fail"), 2400);
  }
  function stop() {
    gen++;
    if (!now) return;
    try { now.source && now.source.stop(); } catch (_) {}
    if (window.speechSynthesis) try { speechSynthesis.cancel(); } catch (_) {}
    mark(now.button, "");
    now = null;
  }
  async function play(mp3) {
    const sound = await ctx.decodeAudioData(mp3);
    if (!now) return;
    await new Promise((done) => {
      const source = ctx.createBufferSource();
      const gain = ctx.createGain();
      gain.gain.value = api.volume;
      source.buffer = sound;
      source.connect(gain).connect(ctx.destination);
      source.onended = () => done();
      now.source = source;
      now.from = ctx.currentTime;
      source.start();
    });
  }
  // The browser's own voice, when there is one (never on the desktop's WebKit).
  function local(text) {
    return new Promise((done, fail) => {
      if (!window.speechSynthesis || !window.SpeechSynthesisUtterance) return fail(new Error("no voice"));
      const u = new SpeechSynthesisUtterance(text);
      u.lang = "es-MX";
      u.volume = api.volume;
      u.onend = () => done();
      u.onerror = () => fail(new Error("voice"));
      speechSynthesis.speak(u);
    });
  }
  async function toggle(button, body) {
    const same = now && now.button === button;
    stop();
    if (same) return;
    const parts = chunks(textOf(body));
    if (!parts.length) return;
    const mine = ++gen;
    now = { button, source: null, from: 0 };
    mark(button, "reading");
    // Inside the click, so the browser lets it sound when the audio arrives.
    const Ctx = window.AudioContext || window.webkitAudioContext;
    if (Ctx && !ctx) ctx = new Ctx();
    if (ctx && ctx.state === "suspended") ctx.resume().catch(() => {});
    let edge = !!api.synth && !!ctx;
    let next = edge ? api.synth(parts[0]) : null;
    try {
      for (let i = 0; i < parts.length; i++) {
        if (edge) {
          let mp3 = null;
          try { mp3 = await next; } catch (_) { edge = false; }
          if (mine !== gen) return;
          if (mp3) {
            next = i + 1 < parts.length ? api.synth(parts[i + 1]) : null;
            if (next) next.catch(() => {});
            await play(mp3);
            if (mine !== gen) return;
            continue;
          }
        }
        await local(parts[i]);
        if (mine !== gen) return;
      }
      if (mine === gen) { mark(button, ""); now = null; }
    } catch (_) {
      if (mine === gen) { mark(button, "fail"); now = null; }
    }
  }
  // Where the audio is, for checks: seconds into the piece that sounds, or null.
  const state = () => now && now.source ? { at: +(ctx.currentTime - now.from).toFixed(2), audio: ctx.state } : null;
  const api = { toggle, stop, synth: null, volume: 1, textOf, chunks, state };
  const bridge = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.chat;
  if (bridge) {
    // Desktop: the app asks the server and answers with `CV.audio({id, url})`,
    // the mp3 as a `data:` address.
    const waiting = new Map();
    let seq = 0;
    api.synth = (text) => new Promise((ok, fail) => {
      const id = ++seq;
      waiting.set(id, { ok, fail });
      bridge.postMessage(JSON.stringify({ type: "speak", id, text }));
      setTimeout(() => { if (waiting.delete(id)) fail(new Error("timeout")); }, 25000);
    });
    api.audio = (a) => {
      const w = waiting.get(a && a.id);
      if (!w) return;
      waiting.delete(a.id);
      if (a.url) fetch(a.url).then((r) => r.arrayBuffer()).then(w.ok, w.fail); else w.fail(new Error("tts"));
    };
  } else {
    // Web: straight to the server, with the dashboard's token.
    api.synth = async (text) => {
      const headers = { "Content-Type": "application/json" };
      const token = typeof window.authToken === "function" ? window.authToken() : "";
      if (token) headers["X-Comandos-Token"] = token;
      const r = await fetch("/tts", { method: "POST", headers, body: JSON.stringify({ text }) });
      if (!r.ok) throw new Error("tts " + r.status);
      return r.arrayBuffer();
    };
  }
  window.__cvSpeech = api;
})();
