// Unified Chat Markdown Enhancer (shared by Web and GTK desktop chat):
// - Per-block Copy (Copiar limpio + MD) on EVERY distinct block:
//   code (+ Wrap toggle), table (fixed header), blockquote/5 callouts (preserves [!KIND]),
//   top-level lists (ul/ol), and full AI/user replies.
// - Inline link copy ([data-cv-copy-href]) on every web & file link + file link open (.cv-file-link).
// - Collapsible tool steps (.cv-tool) kept in-place for exact prefix diffing.
// - Block-level streaming morpher (window.__cvMorphMessage) for zero-flicker live updates.
// Strictly zero emojis.
(function () {
  if (typeof window !== "undefined" && window.__cvEnhance) return;

  var COPY_SVG =
    '<svg width="11" height="11" viewBox="0 0 24 24" fill="none" stroke="currentColor" ' +
    'stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">' +
    '<rect x="9" y="9" width="13" height="13" rx="2"/>' +
    '<path d="M5 15H4a2 2 0 0 1-2-2V4a2 2 0 0 1 2-2h9a2 2 0 0 1 2 2v1"/></svg>';

  var CHECK_SVG =
    '<svg width="11" height="11" viewBox="0 0 24 24" fill="none" stroke="currentColor" ' +
    'stroke-width="2.5" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">' +
    '<polyline points="20 6 9 17 4 12"/></svg>';

  function isChrome(el) {
    if (!el || el.nodeType !== 1) return false;
    var cl = el.classList;
    return (
      cl.contains("cv-copy-bar") ||
      cl.contains("cv-code-head") ||
      cl.contains("cv-tbl-head") ||
      cl.contains("cv-list-head") ||
      cl.contains("cv-link-copy") ||
      cl.contains("cv-acts") ||
      cl.contains("cv-tsum")
    );
  }

  function inlineCode(text) {
    var max = 0;
    var cur = 0;
    for (var i = 0; i < text.length; i++) {
      if (text.charAt(i) === "`") {
        cur++;
        if (cur > max) max = cur;
      } else {
        cur = 0;
      }
    }
    var fence = "";
    for (var j = 0; j < max + 1; j++) fence += "`";
    var pad =
      text.length > 0 &&
      (text.charAt(0) === "`" ||
        text.charAt(text.length - 1) === "`" ||
        (text.charAt(0) === " " && text.charAt(text.length - 1) === " "))
        ? " "
        : "";
    return fence + pad + text + pad + fence;
  }

  function codeFence(text) {
    var max = 2;
    var matches = text.match(/`+/g);
    if (matches) {
      for (var i = 0; i < matches.length; i++) {
        if (matches[i].length > max) max = matches[i].length;
      }
    }
    var f = "";
    for (var j = 0; j < max + 1; j++) f += "`";
    return f;
  }

  function inlineChildren(node) {
    var out = "";
    var kids = node.childNodes;
    for (var i = 0; i < kids.length; i++) {
      out += serializeInline(kids[i]);
    }
    return out;
  }

  function serializeInline(node) {
    if (!node) return "";
    if (node.nodeType === 3) {
      return (node.nodeValue || "").replace(/\r\n/g, "\n");
    }
    if (node.nodeType !== 1 || isChrome(node)) return "";
    if (node.classList.contains("cv-math-inline")) {
      var tex = node.getAttribute("data-tex") || node.textContent || "";
      return "$" + tex + "$";
    }
    if (node.classList.contains("cv-link-wrap")) {
      var a = node.querySelector("a");
      return a ? serializeInline(a) : "";
    }
    var tag = node.tagName.toLowerCase();
    if (tag === "br") return "  \n";
    if (tag === "strong" || tag === "b") {
      var s = inlineChildren(node);
      return s ? "**" + s + "**" : "";
    }
    if (tag === "em" || tag === "i") {
      var e = inlineChildren(node);
      return e ? "*" + e + "*" : "";
    }
    if (tag === "del" || tag === "s") {
      var d = inlineChildren(node);
      return d ? "~~" + d + "~~" : "";
    }
    if (tag === "code") {
      return inlineCode(node.textContent || "");
    }
    if (tag === "a") {
      var label = inlineChildren(node).trim();
      var fp = node.getAttribute("data-file-path") || "";
      var fl = node.getAttribute("data-file-line") || "";
      var href = fp ? (fl ? fp + ":" + fl : fp) : node.getAttribute("href") || "";
      if (!href) return label;
      return "[" + (label || href) + "](" + href + ")";
    }
    if (tag === "img") {
      var alt = node.getAttribute("alt") || "";
      var src = node.getAttribute("src") || "";
      return src ? "![" + alt + "](" + src + ")" : "";
    }
    if (tag === "input" && node.getAttribute("type") === "checkbox") {
      return node.checked || node.hasAttribute("checked") ? "[x] " : "[ ] ";
    }
    return inlineChildren(node);
  }

  function codePlainText(el) {
    var pre = el.tagName && el.tagName.toLowerCase() === "pre" ? el : el.querySelector("pre");
    var raw = pre ? pre.textContent || "" : el.textContent || "";
    return raw.replace(/\r\n/g, "\n").replace(/\n$/, "");
  }

  function serializeCodeBlock(el) {
    var lang = "";
    var head = el.querySelector && el.querySelector(".cv-code-head");
    if (head) lang = (head.getAttribute("data-lang") || "").trim();
    if (lang === "código" || lang === "codigo") lang = "";
    var raw = codePlainText(el);
    var fence = codeFence(raw);
    return fence + lang + "\n" + raw + "\n" + fence;
  }

  function cellMd(td) {
    return inlineChildren(td)
      .replace(/  \n/g, "<br>")
      .replace(/\n+/g, "<br>")
      .replace(/\|/g, "\\|")
      .trim();
  }

  function serializeTable(el) {
    var table =
      el.tagName && el.tagName.toLowerCase() === "table"
        ? el
        : el.querySelector && el.querySelector("table");
    if (!table) return "";
    var rows = Array.prototype.slice.call(table.querySelectorAll("tr"));
    if (!rows.length) return "";
    var headCells = Array.prototype.slice.call(rows[0].children);
    var colCount = headCells.length;
    if (!colCount) return "";
    var aligns = [];
    var header = [];
    for (var c = 0; c < colCount; c++) {
      var cell = headCells[c];
      header.push(cellMd(cell));
      if (cell.classList.contains("cv-c")) aligns.push(":---:");
      else if (cell.classList.contains("cv-r")) aligns.push("---:");
      else aligns.push("---");
    }
    var lines = [
      "| " + header.join(" | ") + " |",
      "| " + aligns.join(" | ") + " |",
    ];
    for (var r = 1; r < rows.length; r++) {
      var tds = Array.prototype.slice.call(rows[r].children);
      var vals = [];
      for (var k = 0; k < colCount; k++) {
        vals.push(tds[k] ? cellMd(tds[k]) : "");
      }
      lines.push("| " + vals.join(" | ") + " |");
    }
    return lines.join("\n");
  }

  function tableToTsv(el) {
    var table =
      el.tagName && el.tagName.toLowerCase() === "table"
        ? el
        : el.querySelector && el.querySelector("table");
    if (!table) return "";
    var rows = Array.prototype.slice.call(table.querySelectorAll("tr"));
    return rows
      .map(function (tr) {
        return Array.prototype.slice
          .call(tr.children)
          .map(function (td) {
            var clone = td.cloneNode(true);
            var junk = clone.querySelectorAll(".cv-link-copy");
            for (var j = 0; j < junk.length; j++) junk[j].remove();
            return (clone.innerText || clone.textContent || "").replace(/\s+/g, " ").trim();
          })
          .join("\t");
      })
      .join("\n");
  }

  function serializeList(listEl, indent) {
    var ordered = listEl.tagName.toLowerCase() === "ol";
    var start = parseInt(listEl.getAttribute("start") || "1", 10) || 1;
    var items = [];
    var idx = 0;
    for (var i = 0; i < listEl.children.length; i++) {
      var li = listEl.children[i];
      if (!li || li.tagName.toLowerCase() !== "li") continue;
      var marker = ordered ? start + idx + ". " : "- ";
      idx++;
      var inlineParts = [];
      var nestedParts = [];
      for (var j = 0; j < li.childNodes.length; j++) {
        var ch = li.childNodes[j];
        if (ch.nodeType === 1 && isChrome(ch)) continue;
        var ctag = ch.nodeType === 1 ? ch.tagName.toLowerCase() : "";
        if (ctag === "ul" || ctag === "ol") {
          nestedParts.push(serializeList(ch, indent + "  "));
        } else if (ctag === "p") {
          inlineParts.push(inlineChildren(ch).trim());
        } else if (
          ctag === "blockquote" ||
          (ch.nodeType === 1 &&
            (ch.classList.contains("cv-code") || ch.classList.contains("cv-table")))
        ) {
          nestedParts.push(
            serializeBlock(ch)
              .split("\n")
              .map(function (l) {
                return indent + "  " + l;
              })
              .join("\n")
          );
        } else {
          inlineParts.push(serializeInline(ch));
        }
      }
      var line = indent + marker + inlineParts.join("").trim();
      if (nestedParts.length) {
        line += "\n" + nestedParts.join("\n");
      }
      items.push(line);
    }
    return items.join("\n");
  }

  function alertKind(bq) {
    var attr = bq.getAttribute("data-alert");
    if (attr) return attr.toUpperCase();
    var cl = bq.classList;
    if (cl.contains("cv-alert-note")) return "NOTE";
    if (cl.contains("cv-alert-tip")) return "TIP";
    if (cl.contains("cv-alert-important")) return "IMPORTANT";
    if (cl.contains("cv-alert-warning")) return "WARNING";
    if (cl.contains("cv-alert-caution")) return "CAUTION";
    return "";
  }

  function serializeBlockquote(bq) {
    var kind = alertKind(bq);
    var blocks = [];
    for (var i = 0; i < bq.childNodes.length; i++) {
      var ch = bq.childNodes[i];
      if (ch.nodeType === 1 && isChrome(ch)) continue;
      if (kind && ch.nodeType === 1 && ch.classList.contains("cv-alert-t")) continue;
      var s = serializeBlock(ch);
      if (s) blocks.push(s);
    }
    var inner = blocks.join("\n\n").trim();
    if (kind) {
      inner = "[!" + kind + "]" + (inner ? "\n" + inner : "");
    }
    if (!inner) return "";
    return inner
      .split("\n")
      .map(function (l) {
        return l ? "> " + l : ">";
      })
      .join("\n");
  }

  function serializeBlock(node) {
    if (!node) return "";
    if (node.nodeType === 3) {
      return (node.nodeValue || "").trim();
    }
    if (node.nodeType !== 1 || isChrome(node)) return "";
    if (node.classList.contains("cv-list-blk")) {
      var innerList = node.querySelector(":scope > ul, :scope > ol");
      return innerList ? serializeList(innerList, "") : "";
    }
    if (node.classList.contains("cv-math-block")) {
      var tex = node.getAttribute("data-tex") || node.textContent || "";
      return "$$\n" + tex + "\n$$";
    }
    var tag = node.tagName.toLowerCase();
    if (node.classList.contains("cv-code") || tag === "pre") {
      return serializeCodeBlock(node);
    }
    if (node.classList.contains("cv-table") || tag === "table") {
      return serializeTable(node);
    }
    if (tag === "blockquote") {
      return serializeBlockquote(node);
    }
    if (/^h[1-6]$/.test(tag)) {
      var lvl = parseInt(tag.charAt(1), 10);
      var hashes = "";
      for (var h = 0; h < lvl; h++) hashes += "#";
      return hashes + " " + inlineChildren(node).trim();
    }
    if (tag === "p") {
      return inlineChildren(node).trim();
    }
    if (tag === "ul" || tag === "ol") {
      return serializeList(node, "");
    }
    if (tag === "hr") {
      return "---";
    }
    if (node.classList.contains("cv-mermaid")) {
      return "";
    }
    var parts = [];
    for (var i = 0; i < node.childNodes.length; i++) {
      var part = serializeBlock(node.childNodes[i]);
      if (part) parts.push(part);
    }
    return parts.join("\n\n");
  }

  function toMarkdown(node) {
    if (!node) return "";
    return serializeBlock(node).replace(/\n{3,}/g, "\n\n").trim();
  }

  function fieldCopy(text) {
    try {
      var ta = document.createElement("textarea");
      ta.value = text;
      ta.setAttribute("readonly", "");
      ta.style.position = "fixed";
      ta.style.top = "0";
      ta.style.left = "-9999px";
      ta.style.opacity = "0";
      document.body.appendChild(ta);
      ta.select();
      ta.setSelectionRange(0, text.length);
      var ok = document.execCommand("copy");
      ta.remove();
      return !!ok;
    } catch (_) {
      return false;
    }
  }

  function writePlain(text) {
    if (typeof window.__cvCopyCallback === "function") {
      window.__cvCopyCallback({ mode: "markdown", plain: text, html: null });
      return Promise.resolve(true);
    }
    if (
      typeof navigator !== "undefined" &&
      navigator.clipboard &&
      window.isSecureContext &&
      typeof navigator.clipboard.writeText === "function"
    ) {
      return navigator.clipboard.writeText(text).then(
        function () {
          return true;
        },
        function () {
          return fieldCopy(text);
        }
      );
    }
    return Promise.resolve(fieldCopy(text));
  }

  function stripChrome(clone) {
    var chrome = clone.querySelectorAll(
      ".cv-copy-bar,.cv-code-head,.cv-tbl-head,.cv-list-head,.cv-link-copy,.cv-acts,.cv-tsum"
    );
    for (var i = 0; i < chrome.length; i++) chrome[i].remove();
    return clone;
  }

  function cleanCloneHtml(node) {
    var clone = stripChrome(node.cloneNode(true));
    clone.removeAttribute("contenteditable");
    return '<meta charset="utf-8"><div>' + clone.innerHTML + "</div>";
  }

  function cleanPlainText(node) {
    var clone = stripChrome(node.cloneNode(true));
    return (clone.innerText || clone.textContent || "").trim();
  }

  function writeRich(node, plainOverride) {
    var plain = typeof plainOverride === "string" ? plainOverride : cleanPlainText(node);
    var html = cleanCloneHtml(node);
    if (typeof window.__cvCopyCallback === "function") {
      window.__cvCopyCallback({ mode: "rendered", plain: plain, html: html });
      return Promise.resolve(true);
    }
    if (
      typeof navigator !== "undefined" &&
      navigator.clipboard &&
      window.isSecureContext &&
      typeof navigator.clipboard.write === "function" &&
      typeof window.ClipboardItem === "function"
    ) {
      try {
        var item = new window.ClipboardItem({
          "text/html": new Blob([html], { type: "text/html" }),
          "text/plain": new Blob([plain], { type: "text/plain" }),
        });
        return navigator.clipboard.write([item]).then(
          function () {
            return true;
          },
          function () {
            return writePlain(plain);
          }
        );
      } catch (_) {
        return writePlain(plain);
      }
    }
    return writePlain(plain);
  }

  function flashButton(btn, label, iconOnly) {
    if (!btn) return;
    if (btn.__cvResetTimer) {
      clearTimeout(btn.__cvResetTimer);
      btn.__cvResetTimer = null;
    }
    if (!btn.hasAttribute("data-cv-orig-html")) {
      btn.setAttribute("data-cv-orig-html", btn.innerHTML);
    }
    btn.classList.add("done");
    if (iconOnly) btn.innerHTML = CHECK_SVG;
    else btn.textContent = label;
    btn.__cvResetTimer = setTimeout(function () {
      btn.classList.remove("done");
      var orig = btn.getAttribute("data-cv-orig-html");
      if (orig !== null) btn.innerHTML = orig;
      btn.__cvResetTimer = null;
    }, 1400);
  }

  function copyBlock(btn) {
    var fmt = btn.getAttribute("data-cv-blk-copy") || "rendered";
    var scope = btn.getAttribute("data-cv-scope") || "";
    var target = null;
    if (scope === "full") {
      var msg = btn.closest(".cv-ai,.cv-me");
      target = msg && msg.querySelector(".cv-body");
    } else {
      target = btn.closest(".cv-code,.cv-table,.cv-list-blk,blockquote");
    }
    if (!target) return;

    var pending;
    var okLabel = fmt === "markdown" ? "MD copiado" : "Copiado";
    if (fmt === "markdown") {
      pending = writePlain(toMarkdown(target));
    } else if (target.classList.contains("cv-code")) {
      pending = writePlain(codePlainText(target));
    } else if (target.classList.contains("cv-table")) {
      pending = writeRich(target, tableToTsv(target));
    } else {
      pending = writeRich(target);
    }
    pending.then(function (ok) {
      if (ok) {
        flashButton(btn, okLabel, false);
      } else if (typeof window.toast === "function") {
        window.toast("No se pudo copiar; mantén presionado el texto para seleccionarlo", true);
      }
    });
  }

  function openFileLink(link) {
    var path = link.getAttribute("data-file-path") || "";
    var line = link.getAttribute("data-file-line") || "";
    if (!path) return;
    if (typeof window.__cvOpenFileCallback === "function") {
      window.__cvOpenFileCallback(path, line);
      return;
    }
    var copyStr = line ? path + ":" + line : path;
    var req =
      typeof window.api === "function"
        ? window.api("/chat/open-file", {
            method: "POST",
            headers: { "Content-Type": "application/json" },
            body: JSON.stringify({ path: path, line: line }),
          })
        : fetch("/chat/open-file", {
            method: "POST",
            headers: { "Content-Type": "application/json" },
            body: JSON.stringify({ path: path, line: line }),
          }).then(function (r) {
            return r.json();
          });
    Promise.resolve(req)
      .then(function (res) {
        if (!res || !res.ok) {
          return writePlain(copyStr).then(function () {
            if (typeof window.toast === "function") window.toast("Ruta copiada: " + copyStr);
          });
        }
      })
      .catch(function () {
        writePlain(copyStr).then(function () {
          if (typeof window.toast === "function") window.toast("Ruta copiada: " + copyStr);
        });
      });
  }

  function makeButtons(renderedTitle, mdTitle) {
    return (
      '<button type="button" class="cv-cp-btn" data-cv-blk-copy="rendered" title="' +
      renderedTitle +
      '">' +
      COPY_SVG +
      "<span>Copiar</span></button>" +
      '<button type="button" class="cv-cp-btn cv-cp-md" data-cv-blk-copy="markdown" title="' +
      mdTitle +
      '">MD</button>'
    );
  }

  function enhance(root) {
    var scope = root && root.querySelectorAll ? root : document;

    // 1. Blockquotes & 5 GFM callouts
    var quotes = scope.querySelectorAll(".cv-body blockquote:not([data-cv-blk])");
    for (var i = 0; i < quotes.length; i++) {
      var bq = quotes[i];
      if (bq.parentElement && bq.parentElement.closest("blockquote")) continue;
      bq.setAttribute("data-cv-blk", "quote");
      bq.classList.add("cv-blk-copy");
      var bar = document.createElement("div");
      bar.className = "cv-copy-bar";
      bar.setAttribute("contenteditable", "false");
      bar.innerHTML = makeButtons("Copiar cita limpia", "Copiar cita como Markdown");
      bq.insertBefore(bar, bq.firstChild);
    }

    // 2. Code blocks (.cv-code): keep Rust-emitted headers, upgrade legacy ones
    var codes = scope.querySelectorAll(".cv-body .cv-code:not([data-cv-blk])");
    for (var c = 0; c < codes.length; c++) {
      var code = codes[c];
      code.setAttribute("data-cv-blk", "code");
      var head = code.querySelector(".cv-code-head");
      if (!head) {
        head = document.createElement("div");
        head.className = "cv-code-head";
        head.setAttribute("contenteditable", "false");
        head.setAttribute("data-lang", "código");
        code.insertBefore(head, code.firstChild);
      }
      var oldCopy = head.querySelector(".cv-copy");
      if (oldCopy) oldCopy.remove();
      if (!head.querySelector(".cv-code-acts")) {
        var acts = document.createElement("div");
        acts.className = "cv-code-acts";
        acts.innerHTML =
          '<button type="button" class="cv-cp-btn cv-cp-wrap" data-cv-wrap="1" title="Alternar ajuste de línea" aria-pressed="false">Wrap</button>' +
          makeButtons("Copiar código", "Copiar bloque como Markdown");
        head.appendChild(acts);
      }
    }

    // 3. Tables (.cv-table): update row count in Rust-emitted header or wrap legacy tables
    var tables = scope.querySelectorAll(".cv-body .cv-table");
    for (var t = 0; t < tables.length; t++) {
      var tbl = tables[t];
      var bodyRows = tbl.querySelectorAll("tbody tr").length;
      if (!bodyRows) {
        var allRows = tbl.querySelectorAll("tr").length;
        bodyRows = allRows > 1 ? allRows - 1 : allRows;
      }
      var rowLbl = bodyRows === 1 ? "Tabla · 1 fila" : "Tabla · " + bodyRows + " filas";
      var lblEl = tbl.querySelector(".cv-tbl-lbl");
      if (lblEl) {
        lblEl.textContent = rowLbl;
      } else if (!tbl.querySelector(".cv-tbl-head")) {
        tbl.setAttribute("data-cv-blk", "table");
        var thd = document.createElement("div");
        thd.className = "cv-tbl-head";
        thd.setAttribute("contenteditable", "false");
        thd.innerHTML =
          '<span class="cv-tbl-lbl">' +
          rowLbl +
          '</span><div class="cv-tbl-acts">' +
          makeButtons("Copiar tabla limpia", "Copiar tabla como Markdown") +
          "</div>";
        var rawTbl = tbl.querySelector("table");
        if (rawTbl && !tbl.querySelector(".cv-tbl-scroll")) {
          var scr = document.createElement("div");
          scr.className = "cv-tbl-scroll";
          tbl.insertBefore(thd, rawTbl);
          tbl.insertBefore(scr, rawTbl);
          scr.appendChild(rawTbl);
        } else {
          tbl.insertBefore(thd, tbl.firstChild);
        }
      }
    }

    // 4. Distinct top-level Lists (ul/ol directly inside .cv-body): visible Copy + MD bar
    var lists = scope.querySelectorAll(".cv-body > ul:not([data-cv-blk]), .cv-body > ol:not([data-cv-blk])");
    for (var l = 0; l < lists.length; l++) {
      var lst = lists[l];
      lst.setAttribute("data-cv-blk", "list");
      var wrap = document.createElement("div");
      wrap.className = "cv-list-blk";
      wrap.setAttribute("data-cv-blk", "list-wrap");
      var lhd = document.createElement("div");
      lhd.className = "cv-list-head";
      lhd.setAttribute("contenteditable", "false");
      var liCount = lst.querySelectorAll(":scope > li").length;
      var lKind = lst.tagName.toLowerCase() === "ol" ? "Lista numerada" : "Lista";
      lhd.innerHTML =
        '<span class="cv-list-lbl">' +
        lKind +
        " · " +
        liCount +
        '</span><div class="cv-list-acts">' +
        makeButtons("Copiar lista limpia", "Copiar lista como Markdown") +
        "</div>";
      lst.parentNode.insertBefore(wrap, lst);
      wrap.appendChild(lhd);
      wrap.appendChild(lst);
    }

    // 5. Full AI & User bubbles: ensure MD button right beside Copiar
    var replies = scope.querySelectorAll(".cv-ai:not([data-cv-blk]), .cv-me:not([data-cv-blk])");
    for (var a = 0; a < replies.length; a++) {
      var msg = replies[a];
      msg.setAttribute("data-cv-blk", "reply");
      var actRow = msg.querySelector(":scope > .cv-acts");
      if (actRow && !actRow.querySelector('[data-cv-scope="full"]')) {
        var mdBtn = document.createElement("button");
        mdBtn.type = "button";
        mdBtn.className = "cv-act cv-act-md";
        mdBtn.setAttribute("data-cv-blk-copy", "markdown");
        mdBtn.setAttribute("data-cv-scope", "full");
        mdBtn.setAttribute("aria-label", "Copiar como Markdown");
        mdBtn.setAttribute("title", "Copiar como Markdown");
        mdBtn.textContent = "MD";
        var copyBtn = actRow.querySelector('[data-cv-act="copy"]');
        if (copyBtn && copyBtn.nextSibling) {
          actRow.insertBefore(mdBtn, copyBtn.nextSibling);
        } else {
          actRow.appendChild(mdBtn);
        }
      }
    }

    // 6. Task list completed items styling fallback for engines without :has()
    var doneCbs = scope.querySelectorAll("li input.cv-cb-done");
    for (var d = 0; d < doneCbs.length; d++) {
      var liDone = doneCbs[d].closest("li");
      if (liDone) liDone.classList.add("cv-task-done");
    }

    // 7. Collapsible tool steps (.cv-tool) kept in-place so list children count stays exact
    var tools = scope.querySelectorAll(".cv-tool:not([data-cv-blk])");
    for (var k = 0; k < tools.length; k++) {
      var tool = tools[k];
      if (tool.closest("details.tools")) continue;
      tool.setAttribute("data-cv-blk", "tool");
      var spans = Array.prototype.slice.call(tool.children);
      var count = spans.length;
      if (!count) continue;
      var tlist = document.createElement("div");
      tlist.className = "cv-tools-list";
      tlist.hidden = true;
      for (var s = 0; s < spans.length; s++) {
        tlist.appendChild(spans[s]);
      }
      var sum = document.createElement("button");
      sum.type = "button";
      sum.className = "cv-tsum";
      sum.setAttribute("data-cv-tools-toggle", "1");
      sum.setAttribute("aria-expanded", "false");
      sum.setAttribute("data-cv-count", String(count));
      sum.textContent =
        count === 1
          ? "1 paso de herramienta (mostrar)"
          : count + " pasos de herramientas (mostrar)";
      tool.appendChild(sum);
      tool.appendChild(tlist);
    }

    // Delegated click handler bound once per scope container
    if (scope.addEventListener && !scope.__cvEnhanceBound) {
      scope.__cvEnhanceBound = true;
      scope.addEventListener("click", function (e) {
        var target = e.target;
        if (!target || !target.closest) return;

        var copyHrefBtn = target.closest("[data-cv-copy-href]");
        if (copyHrefBtn) {
          e.preventDefault();
          e.stopPropagation();
          var val = copyHrefBtn.getAttribute("data-cv-copy-href") || "";
          if (val) {
            writePlain(val).then(function (ok) {
              if (ok) flashButton(copyHrefBtn, "✓", true);
            });
          }
          return;
        }

        var wrapBtn = target.closest("[data-cv-wrap]");
        if (wrapBtn) {
          e.preventDefault();
          e.stopPropagation();
          var box = wrapBtn.closest(".cv-code");
          if (box) {
            var on = box.classList.toggle("cv-wrap");
            wrapBtn.classList.toggle("on", on);
            wrapBtn.setAttribute("aria-pressed", on ? "true" : "false");
          }
          return;
        }

        var cpBtn = target.closest("[data-cv-blk-copy]");
        if (cpBtn) {
          e.preventDefault();
          e.stopPropagation();
          copyBlock(cpBtn);
          return;
        }

        var fileLink = target.closest("a.cv-file-link");
        if (fileLink) {
          e.preventDefault();
          e.stopPropagation();
          openFileLink(fileLink);
          return;
        }

        var tBtn = target.closest("[data-cv-tools-toggle]");
        if (tBtn) {
          e.preventDefault();
          var wrap = tBtn.closest(".cv-tool");
          var boxT = wrap && wrap.querySelector(".cv-tools-list");
          if (boxT) {
            var open = boxT.hidden;
            boxT.hidden = !open;
            tBtn.setAttribute("aria-expanded", open ? "true" : "false");
            var n = parseInt(tBtn.getAttribute("data-cv-count") || "1", 10) || 1;
            var base = n === 1 ? "1 paso de herramienta" : n + " pasos de herramientas";
            tBtn.textContent = base + (open ? " (ocultar)" : " (mostrar)");
          }
        }
      });
    }
  }

  // Block-level streaming morpher: updates an existing .cv-ai/.cv-me element in-place
  // when only trailing blocks changed, preserving Mermaid SVGs, KaTeX math, scrollLeft,
  // word-wrap toggles, text selection, and <details open> state with zero flicker.
  function blockSignature(node) {
    if (!node) return "";
    if (node.nodeType === 3) return "T:" + node.nodeValue;
    if (node.nodeType !== 1) return "";
    if (node.classList.contains("cv-mermaid")) return "M:" + (node.getAttribute("data-src") || "");
    if (node.classList.contains("cv-math")) return "K:" + (node.getAttribute("data-tex") || "");
    if (node.classList.contains("cv-list-blk")) {
      var ul = node.querySelector(":scope > ul, :scope > ol");
      return ul ? "L:" + ul.outerHTML : node.outerHTML;
    }
    var clone = stripChrome(node.cloneNode(true));
    clone.removeAttribute("data-cv-blk");
    clone.classList.remove("cv-blk-copy", "cv-wrap", "cv-under-diagram");
    return clone.outerHTML;
  }

  function morphMessage(existingEl, newHtml) {
    if (!existingEl || !newHtml) return false;
    var tpl = document.createElement("template");
    tpl.innerHTML = newHtml;
    var fresh = tpl.content.firstElementChild;
    if (!fresh) return false;
    var sameKind =
      (existingEl.classList.contains("cv-ai") && fresh.classList.contains("cv-ai")) ||
      (existingEl.classList.contains("cv-me") && fresh.classList.contains("cv-me"));
    if (!sameKind) return false;

    var curBody = existingEl.querySelector(":scope > .cv-body");
    var newBody = fresh.querySelector(":scope > .cv-body");
    if (!curBody || !newBody) return false;

    var curKids = Array.prototype.slice.call(curBody.children);
    var newKids = Array.prototype.slice.call(newBody.children);

    // Keep identical leading blocks completely untouched (preserves SVGs, KaTeX, selection, scrollLeft)
    var prefix = 0;
    while (
      prefix < curKids.length &&
      prefix < newKids.length &&
      blockSignature(curKids[prefix]) === blockSignature(newKids[prefix])
    ) {
      prefix++;
    }

    // Preserve horizontal scroll & wrap state of the block currently being streamed (at `prefix`)
    var savedScroll = 0;
    var savedWrap = false;
    if (prefix < curKids.length) {
      var prevBlk = curKids[prefix];
      var sc = prevBlk.querySelector("pre, .cv-tbl-scroll");
      if (sc) savedScroll = sc.scrollLeft || 0;
      if (prevBlk.classList.contains("cv-wrap")) savedWrap = true;
    }

    // Remove trailing changed blocks and append fresh ones
    for (var i = curKids.length - 1; i >= prefix; i--) {
      curKids[i].remove();
    }
    for (var j = prefix; j < newKids.length; j++) {
      var imported = newKids[j];
      if (j === prefix && savedWrap && imported.classList.contains("cv-code")) {
        imported.classList.add("cv-wrap");
        var wb = imported.querySelector("[data-cv-wrap]");
        if (wb) {
          wb.classList.add("on");
          wb.setAttribute("aria-pressed", "true");
        }
      }
      curBody.appendChild(imported);
      if (j === prefix && savedScroll > 0) {
        var newSc = imported.querySelector("pre, .cv-tbl-scroll");
        if (newSc) newSc.scrollLeft = savedScroll;
      }
    }

    enhance(existingEl);
    if (typeof window.__cvMedia === "function") window.__cvMedia(existingEl);
    return true;
  }

  if (typeof window !== "undefined") {
    window.__cvEnhance = enhance;
    window.__cvToMarkdown = toMarkdown;
    window.__cvCopyBlock = copyBlock;
    window.__cvMorphMessage = morphMessage;
    window.__cvCleanPlainText = cleanPlainText;
    window.__cvCleanCloneHtml = cleanCloneHtml;
  }
  if (typeof module !== "undefined" && module.exports) {
    module.exports = {
      enhance: enhance,
      toMarkdown: toMarkdown,
      tableToTsv: tableToTsv,
      morphMessage: morphMessage,
    };
  }
})();
