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

  function rewriteLocalImages(scope) {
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
  }

  // Lightbox zoom for clicking any image in Web or GTK
  var lbEl = null;
  function closeLightbox() {
    if (!lbEl) return;
    lbEl.classList.remove("open");
    setTimeout(function () {
      if (lbEl && !lbEl.classList.contains("open")) lbEl.hidden = true;
    }, 140);
  }
  function openLightbox(src, alt) {
    if (!src) return;
    if (!lbEl) {
      lbEl = document.createElement("div");
      lbEl.className = "cv-lightbox";
      lbEl.hidden = true;
      lbEl.innerHTML =
        '<div class="cv-lb-bar">' +
        '<span class="cv-lb-cap"></span>' +
        '<div class="cv-lb-acts">' +
        '<button type="button" class="cv-lb-btn" data-lb-zoom="1">Zoom</button>' +
        '<button type="button" class="cv-lb-btn" data-lb-close="1" aria-label="Cerrar">×</button>' +
        "</div></div>" +
        '<div class="cv-lb-stage"><img class="cv-lb-img" alt=""></div>';
      lbEl.addEventListener("click", function (ev) {
        if (ev.target.closest("[data-lb-close]") || ev.target === lbEl || ev.target.classList.contains("cv-lb-stage")) {
          closeLightbox();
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
    }
    lbEl.classList.remove("zoomed");
    var img = lbEl.querySelector(".cv-lb-img");
    var cap = lbEl.querySelector(".cv-lb-cap");
    img.src = src;
    img.alt = alt || "";
    cap.textContent = alt || "";
    lbEl.hidden = false;
    requestAnimationFrame(function () {
      lbEl.classList.add("open");
    });
  }

  function bindLightbox(scope) {
    if (!scope || !scope.addEventListener || scope.__cvLightboxBound) return;
    scope.__cvLightboxBound = true;
    scope.addEventListener("click", function (e) {
      var a = e.target && e.target.closest ? e.target.closest("a.cv-img[data-lightbox-src]") : null;
      if (!a || e.metaKey || e.ctrlKey || e.shiftKey) return;
      e.preventDefault();
      e.stopPropagation();
      var img = a.querySelector("img");
      openLightbox(a.getAttribute("data-lightbox-src"), img ? img.getAttribute("alt") : "");
    });
  }

  window.__cvOpenLightbox = openLightbox;
  window.__cvMedia = function (root) {
    var scope = root && root.querySelectorAll ? root : document;
    rewriteLocalImages(scope);
    bindLightbox(scope);
    Array.prototype.forEach.call(scope.querySelectorAll(".cv-math:not([data-cv-done])"), drawMath);
    Array.prototype.forEach.call(scope.querySelectorAll(".cv-mermaid:not([data-cv-done])"), drawMermaid);
    Array.prototype.forEach.call(scope.querySelectorAll(".cv-pdf:not([data-cv-done])"), drawPdf);
  };
})();
