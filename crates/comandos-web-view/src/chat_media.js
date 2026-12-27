// Draws what the chat's HTML marks (comandos_core::chat_markdown):
// - LaTeX math (`.cv-math[data-tex]`) via local offline KaTeX
// - Mermaid diagrams (`.cv-mermaid[data-src]`) via local offline Mermaid
// - PDF first-page previews (`.cv-pdf[data-src]`) via local offline PDF.js
// - Image lightbox zoom on clicking any `.cv-img[data-lightbox-src]`
// Shared by the Web chat and the GTK desktop chat page.
// Loads offline assets from `/assets/chat-vendor/...` first (zero CDN needed),
// falling back to pinned cdnjs with SHA-384 SRI if local assets are unavailable.
(function () {
  if (window.__cvMedia) return;

  var CDN = "https://cdnjs.cloudflare.com/ajax/libs/";
  var REMOTE_LIBS = {
    katex: [
      CDN + "KaTeX/0.16.11/katex.min.js",
      "sha384-7zkQWkzuo3B5mTepMUcHkMB5jZaolc2xDwL6VFqjFALcbeS9Ggm/Yr2r3Dy4lfFg",
    ],
    mermaid: [
      CDN + "mermaid/10.9.1/mermaid.min.js",
      "sha384-WmdflGW9aGfoBdHc4rRyWzYuAjEmDwMdGdiPNacbwfGKxBW/SO6guzuQ76qjnSlr",
    ],
    pdf: [
      CDN + "pdf.js/3.11.174/pdf.min.js",
      "sha384-/1qUCSGwTur9vjf/z9lmu/eCUYbpOTgSjmpbMQZ1/CtX2v/WcAIKqRv+U1DUCG6e",
    ],
  };
  var REMOTE_WORKER = [
    CDN + "pdf.js/3.11.174/pdf.worker.min.js",
    "sha384-SnzOobpRMLXZ52iJvZm/C0fYw0OQemTXzTjIsdsfMcrCtCEe9qgzxTd3RSklO5x2",
  ];
  var LOCAL_PATHS = {
    katex: "/assets/chat-vendor/katex.min.js",
    katexCss: "/assets/chat-vendor/katex.min.css",
    mermaid: "/assets/chat-vendor/mermaid.min.js",
    pdf: "/assets/chat-vendor/pdf.min.js",
    pdfWorker: "/assets/chat-vendor/pdf.worker.min.js",
  };

  function assetBase() {
    if (typeof window.__cvAssetBase === "string" && window.__cvAssetBase) {
      return window.__cvAssetBase.replace(/\/+$/, "");
    }
    if (typeof location !== "undefined" && /^https?:$/i.test(location.protocol)) {
      return "";
    }
    return "";
  }

  function localUrl(key) {
    var base = assetBase();
    if (!base && typeof location !== "undefined" && !/^https?:$/i.test(location.protocol)) {
      return "";
    }
    return base + LOCAL_PATHS[key];
  }

  var loading = {};
  var katexCssLoaded = false;

  function ensureKatexCss() {
    if (katexCssLoaded) return;
    katexCssLoaded = true;
    var href = localUrl("katexCss") || CDN + "KaTeX/0.16.11/katex.min.css";
    var link = document.createElement("link");
    link.rel = "stylesheet";
    link.href = href;
    document.head.appendChild(link);
  }

  function loadScript(src, integrity) {
    return new Promise(function (ok, fail) {
      var s = document.createElement("script");
      s.src = src;
      if (integrity) {
        s.integrity = integrity;
        s.crossOrigin = "anonymous";
        s.referrerPolicy = "no-referrer";
      }
      s.onload = ok;
      s.onerror = function () {
        s.remove();
        fail(new Error("load:" + src));
      };
      document.head.appendChild(s);
    });
  }

  function lib(name) {
    if (name === "katex" && window.katex) return Promise.resolve();
    if (name === "mermaid" && window.mermaid) return Promise.resolve();
    if (name === "pdf" && window.pdfjsLib) return Promise.resolve();
    if (!loading[name]) {
      var loc = localUrl(name);
      var rem = REMOTE_LIBS[name];
      loading[name] = (loc ? loadScript(loc, "") : Promise.reject(new Error("no-local")))
        .catch(function () {
          return loadScript(rem[0], rem[1]);
        })
        .catch(function (err) {
          delete loading[name];
          throw err;
        });
    }
    return loading[name];
  }

  function dark() {
    var c = (getComputedStyle(document.body).backgroundColor.match(/\d+/g) || [0, 0, 0]).map(Number);
    return (c[0] + c[1] + c[2]) / 3 < 128;
  }

  function drawMath(el) {
    var tex = el.getAttribute("data-tex") || "";
    if (!tex) return;
    el.setAttribute("data-cv-done", "1");
    ensureKatexCss();
    var displayMode = el.classList.contains("cv-math-block");
    lib("katex")
      .then(function () {
        if (!window.katex || typeof window.katex.render !== "function") return;
        window.katex.render(tex, el, {
          displayMode: displayMode,
          throwOnError: false,
          strict: false,
          trust: false,
        });
        el.classList.add("drawn");
      })
      .catch(function () {
        /* Keeps clean <code> fallback */
      });
  }

  var n = 0;
  var mermaidTheme = "";
  function drawMermaid(el) {
    el.setAttribute("data-cv-done", "1");
    lib("mermaid")
      .then(function () {
        var theme = dark() ? "dark" : "default";
        if (theme !== mermaidTheme) {
          mermaidTheme = theme;
          window.mermaid.initialize({ startOnLoad: false, securityLevel: "strict", theme: theme });
        }
        return window.mermaid.render("cv-mermaid-" + ++n, el.getAttribute("data-src") || "");
      })
      .then(function (r) {
        el.innerHTML = r.svg;
        el.classList.add("drawn");
        var code = el.nextElementSibling;
        if (code && code.classList.contains("cv-code")) code.classList.add("cv-under-diagram");
      })
      .catch(function () {
        el.remove();
      });
  }

  var worker = null;
  function pdfWorker() {
    if (!worker) {
      var loc = localUrl("pdfWorker");
      var sameOrigin = loc && loc.charAt(0) === "/";
      if (sameOrigin) {
        window.pdfjsLib.GlobalWorkerOptions.workerSrc = loc;
        worker = Promise.resolve();
      } else {
        worker = (loc ? fetch(loc) : Promise.reject(new Error("no-local")))
          .then(function (r) {
            if (!r.ok) throw new Error("local-worker");
            return r.text();
          })
          .catch(function () {
            return fetch(REMOTE_WORKER[0], {
              integrity: REMOTE_WORKER[1],
              mode: "cors",
              referrerPolicy: "no-referrer",
            }).then(function (r) {
              if (!r.ok) throw new Error("remote-worker");
              return r.text();
            });
          })
          .then(function (code) {
            window.pdfjsLib.GlobalWorkerOptions.workerSrc = URL.createObjectURL(
              new Blob([code], { type: "text/javascript" })
            );
          })
          .catch(function (e) {
            worker = null;
            throw e;
          });
      }
    }
    return worker;
  }

  function drawPdf(el) {
    el.setAttribute("data-cv-done", "1");
    var url = el.getAttribute("data-src") || "";
    lib("pdf")
      .then(pdfWorker)
      .then(function () {
        return window.pdfjsLib.getDocument({ url: url, isEvalSupported: false, disableAutoFetch: true }).promise;
      })
      .then(function (doc) {
        return doc.getPage(1).then(function (page) {
          var width = Math.min(el.parentElement ? el.parentElement.clientWidth : 360, 460) || 360;
          var base = page.getViewport({ scale: 1 });
          var scale = Math.min(3, (width * (window.devicePixelRatio || 1)) / base.width);
          var vp = page.getViewport({ scale: scale });
          var canvas = document.createElement("canvas");
          canvas.width = Math.round(vp.width);
          canvas.height = Math.round(vp.height);
          canvas.className = "cv-pdf-page";
          return page.render({ canvasContext: canvas.getContext("2d"), viewport: vp }).promise.then(function () {
            el.insertBefore(canvas, el.firstChild);
            el.classList.add("drawn");
            if (doc.numPages > 1) {
              var more = document.createElement("small");
              more.textContent = doc.numPages + " páginas";
              el.appendChild(more);
            }
          });
        });
      })
      .catch(function () {
        /* Keeps link fallback */
      });
  }

  function rewriteLocalMedia(scope) {
    var base = assetBase();
    if (!base) return;
    var imgs = scope.querySelectorAll('img[src^="/chat/media?"]');
    for (var i = 0; i < imgs.length; i++) {
      var img = imgs[i];
      var src = img.getAttribute("src");
      if (src && src.charAt(0) === "/") {
        var full = base + src;
        img.setAttribute("src", full);
        var a = img.closest("a.cv-img-local");
        if (a) {
          a.setAttribute("href", full);
          a.setAttribute("data-lightbox-src", full);
        }
      }
    }
    var slots = scope.querySelectorAll('[data-media-src^="/chat/media?"]');
    for (var j = 0; j < slots.length; j++) {
      var slot = slots[j];
      var msrc = slot.getAttribute("data-media-src");
      if (msrc && msrc.charAt(0) === "/") {
        slot.setAttribute("data-media-src", base + msrc);
      }
    }
  }

  // Pause every other playing audio/video in the chat so two clips never clash.
  var playGuardBound = false;
  function bindPlayGuard() {
    if (playGuardBound) return;
    playGuardBound = true;
    document.addEventListener(
      "play",
      function (ev) {
        var active = ev.target;
        if (!active || (active.tagName !== "AUDIO" && active.tagName !== "VIDEO")) return;
        var all = document.querySelectorAll("audio, video");
        for (var i = 0; i < all.length; i++) {
          if (all[i] !== active && !all[i].paused) {
            try {
              all[i].pause();
            } catch (_) {}
          }
        }
      },
      true
    );
  }

  var SPEEDS = [1, 1.25, 1.5, 2];
  function nextSpeed(cur) {
    for (var i = 0; i < SPEEDS.length; i++) {
      if (Math.abs(SPEEDS[i] - cur) < 0.05) return SPEEDS[(i + 1) % SPEEDS.length];
    }
    return 1.25;
  }
  function fmtSpeed(rate) {
    return (rate % 1 === 0 ? rate.toFixed(0) : String(rate)) + "x";
  }

  // Unified lightbox modal for Image (with Zoom) and Video (with speed + seek)
  var lbEl = null;
  function closeLightbox() {
    if (!lbEl) return;
    var vid = lbEl.querySelector(".cv-lb-video");
    if (vid) {
      try {
        vid.pause();
      } catch (_) {}
      vid.removeAttribute("src");
      vid.load();
      vid.hidden = true;
    }
    lbEl.classList.remove("open");
    setTimeout(function () {
      if (lbEl && !lbEl.classList.contains("open")) lbEl.hidden = true;
    }, 140);
  }
  function ensureLightbox() {
    if (lbEl) return lbEl;
    lbEl = document.createElement("div");
    lbEl.className = "cv-lightbox";
    lbEl.hidden = true;
    lbEl.innerHTML =
      '<div class="cv-lb-bar">' +
      '<span class="cv-lb-cap"></span>' +
      '<div class="cv-lb-acts">' +
      '<button type="button" class="cv-lb-btn" data-lb-speed="1" hidden>1x</button>' +
      '<button type="button" class="cv-lb-btn" data-lb-zoom="1">Zoom</button>' +
      '<a class="cv-lb-btn cv-lb-dl" data-lb-open="1" target="_blank" rel="noopener noreferrer" download>Abrir</a>' +
      '<button type="button" class="cv-lb-btn" data-lb-close="1" aria-label="Cerrar">×</button>' +
      "</div></div>" +
      '<div class="cv-lb-stage">' +
      '<img class="cv-lb-img" alt="">' +
      '<video class="cv-lb-video" controls playsinline preload="metadata" hidden></video>' +
      "</div>";
    lbEl.addEventListener("click", function (ev) {
      if (ev.target.closest("[data-lb-close]") || ev.target === lbEl || ev.target.classList.contains("cv-lb-stage")) {
        closeLightbox();
        return;
      }
      var spdBtn = ev.target.closest("[data-lb-speed]");
      if (spdBtn) {
        var v = lbEl.querySelector(".cv-lb-video");
        if (v) {
          var next = nextSpeed(v.playbackRate || 1);
          v.playbackRate = next;
          spdBtn.textContent = fmtSpeed(next);
        }
        return;
      }
      if (ev.target.closest("[data-lb-zoom]") || ev.target.classList.contains("cv-lb-img")) {
        lbEl.classList.toggle("zoomed");
      }
    });
    document.addEventListener("keydown", function (ev) {
      if (ev.key === "Escape" && lbEl && !lbEl.hidden) closeLightbox();
    });
    document.body.appendChild(lbEl);
    return lbEl;
  }
  function openLightbox(src, alt) {
    if (!src) return;
    ensureLightbox();
    lbEl.classList.remove("zoomed");
    var img = lbEl.querySelector(".cv-lb-img");
    var vid = lbEl.querySelector(".cv-lb-video");
    var zoomBtn = lbEl.querySelector("[data-lb-zoom]");
    var spdBtn = lbEl.querySelector("[data-lb-speed]");
    var openA = lbEl.querySelector("[data-lb-open]");
    var cap = lbEl.querySelector(".cv-lb-cap");
    if (vid) {
      try { vid.pause(); } catch (_) {}
      vid.hidden = true;
    }
    img.hidden = false;
    img.src = src;
    img.alt = alt || "";
    zoomBtn.hidden = false;
    spdBtn.hidden = true;
    openA.href = src;
    cap.textContent = alt || "";
    lbEl.hidden = false;
    requestAnimationFrame(function () {
      lbEl.classList.add("open");
    });
  }
  function openVideoLightbox(src, name, startTime, rate) {
    if (!src) return;
    ensureLightbox();
    lbEl.classList.remove("zoomed");
    var img = lbEl.querySelector(".cv-lb-img");
    var vid = lbEl.querySelector(".cv-lb-video");
    var zoomBtn = lbEl.querySelector("[data-lb-zoom]");
    var spdBtn = lbEl.querySelector("[data-lb-speed]");
    var openA = lbEl.querySelector("[data-lb-open]");
    var cap = lbEl.querySelector(".cv-lb-cap");
    img.hidden = true;
    zoomBtn.hidden = true;
    spdBtn.hidden = false;
    openA.href = src;
    cap.textContent = name || "Video";
    vid.hidden = false;
    vid.src = src;
    var targetRate = rate || 1;
    spdBtn.textContent = fmtSpeed(targetRate);
    vid.onloadedmetadata = function () {
      if (startTime && startTime > 0 && isFinite(startTime)) {
        try { vid.currentTime = startTime; } catch (_) {}
      }
      vid.playbackRate = targetRate;
    };
    lbEl.hidden = false;
    requestAnimationFrame(function () {
      lbEl.classList.add("open");
      var p = vid.play();
      if (p && p.catch) p.catch(function () {});
    });
  }

  function closeMediaSlot(slot) {
    if (!slot) return;
    var drawer = slot.querySelector(":scope > .cv-media-drawer");
    if (drawer) {
      var av = drawer.querySelector("audio, video");
      if (av) {
        try { av.pause(); } catch (_) {}
        av.removeAttribute("src");
        av.load();
      }
      drawer.remove();
    }
    slot.classList.remove("open");
    var btn = slot.querySelector(":scope > [data-cv-media-toggle]");
    if (btn) btn.setAttribute("aria-expanded", "false");
  }

  function openMediaSlot(slot) {
    if (!slot) return;
    var kind = slot.getAttribute("data-media-kind") || "";
    var src = slot.getAttribute("data-media-src") || "";
    var name = slot.getAttribute("data-media-name") || "archivo";
    if (!src) return;

    var drawer = document.createElement("span");
    drawer.className = "cv-media-drawer cv-md-" + kind;

    var head = document.createElement("span");
    head.className = "cv-md-head";

    var badge = document.createElement("span");
    badge.className = "cv-md-badge";
    badge.textContent = kind === "audio" ? "AUDIO" : kind === "video" ? "VIDEO" : "IMAGEN";

    var title = document.createElement("span");
    title.className = "cv-md-name";
    title.textContent = name;
    title.title = slot.getAttribute("data-file-path") || name;

    var acts = document.createElement("span");
    acts.className = "cv-md-acts";

    var body = document.createElement("span");
    body.className = "cv-md-body";

    var mediaEl = null;
    if (kind === "audio" || kind === "video") {
      mediaEl = document.createElement(kind === "audio" ? "audio" : "video");
      mediaEl.className = kind === "audio" ? "cv-audio" : "cv-video-in";
      mediaEl.controls = true;
      mediaEl.preload = "metadata";
      if (kind === "video") mediaEl.playsInline = true;
      if (/^https?:/i.test(src)) mediaEl.setAttribute("referrerpolicy", "no-referrer");
      mediaEl.src = src;
      mediaEl.addEventListener("error", function () {
        if (body.querySelector(".cv-md-err")) return;
        var err = document.createElement("span");
        err.className = "cv-md-err";
        err.textContent = "No se pudo cargar este archivo (puede haberse movido o no ser compatible con el navegador).";
        body.appendChild(err);
      });
      body.appendChild(mediaEl);

      var spdBtn = document.createElement("button");
      spdBtn.type = "button";
      spdBtn.className = "cv-md-act";
      spdBtn.textContent = "1x";
      spdBtn.title = "Velocidad de reproducción";
      spdBtn.addEventListener("click", function (ev) {
        ev.preventDefault();
        ev.stopPropagation();
        var next = nextSpeed(mediaEl.playbackRate || 1);
        mediaEl.playbackRate = next;
        spdBtn.textContent = fmtSpeed(next);
      });
      acts.appendChild(spdBtn);

      if (kind === "video") {
        var expBtn = document.createElement("button");
        expBtn.type = "button";
        expBtn.className = "cv-md-act";
        expBtn.textContent = "Expandir";
        expBtn.addEventListener("click", function (ev) {
          ev.preventDefault();
          ev.stopPropagation();
          var t = mediaEl.currentTime || 0;
          var r = mediaEl.playbackRate || 1;
          try { mediaEl.pause(); } catch (_) {}
          openVideoLightbox(src, name, t, r);
        });
        acts.appendChild(expBtn);
      }
    } else if (kind === "image") {
      var img = document.createElement("img");
      img.className = "cv-img-in";
      img.alt = name;
      img.decoding = "async";
      if (/^https?:/i.test(src)) img.setAttribute("referrerpolicy", "no-referrer");
      img.src = src;
      img.addEventListener("click", function (ev) {
        ev.preventDefault();
        ev.stopPropagation();
        openLightbox(src, name);
      });
      img.addEventListener("error", function () {
        if (body.querySelector(".cv-md-err")) return;
        var err = document.createElement("span");
        err.className = "cv-md-err";
        err.textContent = "No se pudo cargar esta imagen.";
        body.appendChild(err);
      });
      body.appendChild(img);

      var zoomBtn = document.createElement("button");
      zoomBtn.type = "button";
      zoomBtn.className = "cv-md-act";
      zoomBtn.textContent = "Zoom";
      zoomBtn.addEventListener("click", function (ev) {
        ev.preventDefault();
        ev.stopPropagation();
        openLightbox(src, name);
      });
      acts.appendChild(zoomBtn);
    }

    var dl = document.createElement("a");
    dl.className = "cv-md-act";
    dl.href = src;
    dl.target = "_blank";
    dl.rel = "noopener noreferrer";
    dl.setAttribute("download", name);
    dl.textContent = "Abrir";
    acts.appendChild(dl);

    var closeBtn = document.createElement("button");
    closeBtn.type = "button";
    closeBtn.className = "cv-md-act cv-md-close";
    closeBtn.setAttribute("aria-label", "Ocultar reproductor");
    closeBtn.textContent = "×";
    closeBtn.addEventListener("click", function (ev) {
      ev.preventDefault();
      ev.stopPropagation();
      closeMediaSlot(slot);
    });
    acts.appendChild(closeBtn);

    head.appendChild(badge);
    head.appendChild(title);
    head.appendChild(acts);
    drawer.appendChild(head);
    drawer.appendChild(body);

    slot.appendChild(drawer);
    slot.classList.add("open");
    var toggleBtn = slot.querySelector(":scope > [data-cv-media-toggle]");
    if (toggleBtn) toggleBtn.setAttribute("aria-expanded", "true");

    if (mediaEl) {
      var playPromise = mediaEl.play();
      if (playPromise && playPromise.catch) playPromise.catch(function () {});
    }
  }

  function enhanceInlineVideos(scope) {
    var vids = scope.querySelectorAll("video.cv-video:not([data-cv-vid-done])");
    for (var i = 0; i < vids.length; i++) {
      var v = vids[i];
      v.setAttribute("data-cv-vid-done", "1");
      var src = v.getAttribute("src") || "";
      if (!src) continue;
      var bar = document.createElement("span");
      bar.className = "cv-video-bar";
      var spd = document.createElement("button");
      spd.type = "button";
      spd.className = "cv-md-act";
      spd.textContent = "1x";
      spd.addEventListener(
        "click",
        (function (vid, btn) {
          return function (ev) {
            ev.preventDefault();
            var next = nextSpeed(vid.playbackRate || 1);
            vid.playbackRate = next;
            btn.textContent = fmtSpeed(next);
          };
        })(v, spd)
      );
      var exp = document.createElement("button");
      exp.type = "button";
      exp.className = "cv-md-act";
      exp.textContent = "Expandir";
      exp.addEventListener(
        "click",
        (function (vid, s) {
          return function (ev) {
            ev.preventDefault();
            var t = vid.currentTime || 0;
            var r = vid.playbackRate || 1;
            try { vid.pause(); } catch (_) {}
            var name = (s.split(/[?#]/)[0].split("/").pop() || "Video");
            openVideoLightbox(s, name, t, r);
          };
        })(v, src)
      );
      bar.appendChild(spd);
      bar.appendChild(exp);
      v.insertAdjacentElement("afterend", bar);
    }
  }

  function bindMediaClicks(scope) {
    if (!scope || !scope.addEventListener || scope.__cvLightboxBound) return;
    scope.__cvLightboxBound = true;
    scope.addEventListener("click", function (e) {
      var mBtn = e.target && e.target.closest ? e.target.closest("[data-cv-media-toggle]") : null;
      if (mBtn) {
        e.preventDefault();
        e.stopPropagation();
        var slot = mBtn.closest("[data-cv-media-slot]");
        if (!slot) return;
        if (slot.classList.contains("open")) {
          closeMediaSlot(slot);
        } else {
          openMediaSlot(slot);
        }
        return;
      }
      var a = e.target && e.target.closest ? e.target.closest("a.cv-img[data-lightbox-src]") : null;
      if (!a || e.metaKey || e.ctrlKey || e.shiftKey) return;
      e.preventDefault();
      e.stopPropagation();
      var img = a.querySelector("img");
      openLightbox(a.getAttribute("data-lightbox-src"), img ? img.getAttribute("alt") : "");
    });
  }

  window.__cvOpenLightbox = openLightbox;
  window.__cvOpenVideoLightbox = openVideoLightbox;
  window.__cvMedia = function (root) {
    var scope = root && root.querySelectorAll ? root : document;
    bindPlayGuard();
    rewriteLocalMedia(scope);
    bindMediaClicks(scope);
    enhanceInlineVideos(scope);
    Array.prototype.forEach.call(scope.querySelectorAll(".cv-math:not([data-cv-done])"), drawMath);
    Array.prototype.forEach.call(scope.querySelectorAll(".cv-mermaid:not([data-cv-done])"), drawMermaid);
    Array.prototype.forEach.call(scope.querySelectorAll(".cv-pdf:not([data-cv-done])"), drawPdf);
  };
})();
