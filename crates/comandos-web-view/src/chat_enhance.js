// Enhances rendered chat HTML (1D Lectura):
// - Per-block Copiar (clean rendered HTML/text) and MD (Markdown) on every
//   blockquote, code block (.cv-code), table (.cv-table), and full AI reply (.cv-ai).
// - Collapsible tool steps (.cv-tool) kept in-place so incremental list diffing stays exact.
// Strictly zero emojis.
(function () {
  if (typeof window !== "undefined" && window.__cvEnhance) return;

  var COPY_SVG =
    '<svg width="11" height="11" viewBox="0 0 24 24" fill="none" stroke="currentColor" ' +
    'stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">' +
    '<rect x="9" y="9" width="13" height="13" rx="2"/>' +
    '<path d="M5 15H4a2 2 0 0 1-2-2V4a2 2 0 0 1 2-2h9a2 2 0 0 1 2 2v1"/></svg>';

  function isChrome(el) {
    if (!el || el.nodeType !== 1) return false;
    var cl = el.classList;
    return (
      cl.contains("cv-copy-bar") ||
      cl.contains("cv-code-head") ||
      cl.contains("cv-tbl-head") ||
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
      var href = node.getAttribute("href") || "";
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

  function serializeCodeBlock(el) {
    var lang = "";
    var head = el.querySelector && el.querySelector(".cv-code-head");
    if (head) lang = (head.getAttribute("data-lang") || "").trim();
    var pre = el.tagName && el.tagName.toLowerCase() === "pre" ? el : el.querySelector("pre");
    var raw = pre ? pre.textContent || "" : el.textContent || "";
    raw = raw.replace(/\r\n/g, "\n").replace(/\n$/, "");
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
            return (td.innerText || td.textContent || "").replace(/\s+/g, " ").trim();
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
        } else if (ctag === "blockquote" || (ch.nodeType === 1 && (ch.classList.contains("cv-code") || ch.classList.contains("cv-table")))) {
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

  function cleanCloneHtml(node) {
    var clone = node.cloneNode(true);
    var chrome = clone.querySelectorAll(".cv-copy-bar,.cv-code-head,.cv-tbl-head,.cv-acts,.cv-tsum");
    for (var i = 0; i < chrome.length; i++) chrome[i].remove();
    clone.removeAttribute("contenteditable");
    return '<meta charset="utf-8"><div>' + clone.innerHTML + "</div>";
  }

  function cleanPlainText(node) {
    var clone = node.cloneNode(true);
    var chrome = clone.querySelectorAll(".cv-copy-bar,.cv-code-head,.cv-tbl-head,.cv-acts,.cv-tsum");
    for (var i = 0; i < chrome.length; i++) chrome[i].remove();
    return (clone.innerText || clone.textContent || "").trim();
  }

  function writeRich(node, plainOverride) {
    var plain = typeof plainOverride === "string" ? plainOverride : cleanPlainText(node);
    var html = cleanCloneHtml(node);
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

  function flashButton(btn, label) {
    if (!btn) return;
    if (btn.__cvResetTimer) {
      clearTimeout(btn.__cvResetTimer);
      btn.__cvResetTimer = null;
    }
    if (!btn.hasAttribute("data-cv-orig-html")) {
      btn.setAttribute("data-cv-orig-html", btn.innerHTML);
    }
    btn.classList.add("done");
    btn.textContent = label;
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
      var ai = btn.closest(".cv-ai,.cv-me");
      target = ai && ai.querySelector(".cv-body");
    } else {
      target = btn.closest(".cv-code,.cv-table,blockquote");
    }
    if (!target) return;

    var pending;
    var okLabel = fmt === "markdown" ? "MD copiado" : "Copiado";
    if (fmt === "markdown") {
      pending = writePlain(toMarkdown(target));
    } else if (target.classList.contains("cv-code")) {
      var pre = target.querySelector("pre");
      pending = writePlain(pre ? pre.textContent || "" : target.textContent || "");
    } else if (target.classList.contains("cv-table")) {
      pending = writeRich(target, tableToTsv(target));
    } else {
      pending = writeRich(target);
    }
    pending.then(function (ok) {
      if (ok) {
        flashButton(btn, okLabel);
      } else if (typeof window.toast === "function") {
        window.toast("No se pudo copiar; mantén presionado el texto para seleccionarlo", true);
      }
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

    // 1. Blockquotes (citas)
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

    // 2. Code blocks (.cv-code)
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
        acts.innerHTML = makeButtons("Copiar código", "Copiar bloque como Markdown");
        head.appendChild(acts);
      }
    }

    // 3. Tables (.cv-table)
    var tables = scope.querySelectorAll(".cv-body .cv-table:not([data-cv-blk])");
    for (var t = 0; t < tables.length; t++) {
      var tbl = tables[t];
      tbl.setAttribute("data-cv-blk", "table");
      var bodyRows = tbl.querySelectorAll("tbody tr").length;
      if (!bodyRows) {
        var allRows = tbl.querySelectorAll("tr").length;
        bodyRows = allRows > 1 ? allRows - 1 : allRows;
      }
      var rowLbl = bodyRows === 1 ? "Tabla · 1 fila" : "Tabla · " + bodyRows + " filas";
      var thd = document.createElement("div");
      thd.className = "cv-tbl-head";
      thd.setAttribute("contenteditable", "false");
      thd.innerHTML =
        "<span>" +
        rowLbl +
        '</span><div class="cv-tbl-acts">' +
        makeButtons("Copiar tabla limpia", "Copiar tabla como Markdown") +
        "</div>";
      tbl.insertBefore(thd, tbl.firstChild);
    }

    // 4. Full AI answers (.cv-ai): add MD button alongside Copiar
    var replies = scope.querySelectorAll(".cv-ai:not([data-cv-blk])");
    for (var a = 0; a < replies.length; a++) {
      var ai = replies[a];
      ai.setAttribute("data-cv-blk", "reply");
      var actRow = ai.querySelector(".cv-acts");
      if (actRow && !actRow.querySelector('[data-cv-scope="full"]')) {
        var mdBtn = document.createElement("button");
        mdBtn.type = "button";
        mdBtn.className = "cv-act cv-act-md";
        mdBtn.setAttribute("data-cv-blk-copy", "markdown");
        mdBtn.setAttribute("data-cv-scope", "full");
        mdBtn.setAttribute("aria-label", "Copiar respuesta como Markdown");
        mdBtn.setAttribute("title", "Copiar respuesta como Markdown");
        mdBtn.textContent = "MD";
        var copyBtn = actRow.querySelector('[data-cv-act="copy"]');
        if (copyBtn && copyBtn.nextSibling) {
          actRow.insertBefore(mdBtn, copyBtn.nextSibling);
        } else {
          actRow.appendChild(mdBtn);
        }
      }
    }

    // 5. Collapsible tool steps (.cv-tool) kept in-place so list children count stays exact
    var tools = scope.querySelectorAll(".cv-tool:not([data-cv-blk])");
    for (var k = 0; k < tools.length; k++) {
      var tool = tools[k];
      tool.setAttribute("data-cv-blk", "tool");
      var spans = Array.prototype.slice.call(tool.children);
      var count = spans.length;
      if (!count) continue;
      var list = document.createElement("div");
      list.className = "cv-tools-list";
      list.hidden = true;
      for (var s = 0; s < spans.length; s++) {
        list.appendChild(spans[s]);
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
      tool.appendChild(list);
    }

    // Bind delegated click handler once per scope container
    if (scope.addEventListener && !scope.__cvEnhanceBound) {
      scope.__cvEnhanceBound = true;
      scope.addEventListener("click", function (e) {
        var target = e.target;
        if (!target || !target.closest) return;
        var cpBtn = target.closest("[data-cv-blk-copy]");
        if (cpBtn) {
          e.preventDefault();
          e.stopPropagation();
          copyBlock(cpBtn);
          return;
        }
        var tBtn = target.closest("[data-cv-tools-toggle]");
        if (tBtn) {
          e.preventDefault();
          var wrap = tBtn.closest(".cv-tool");
          var box = wrap && wrap.querySelector(".cv-tools-list");
          if (box) {
            var open = box.hidden;
            box.hidden = !open;
            tBtn.setAttribute("aria-expanded", open ? "true" : "false");
            var n = parseInt(tBtn.getAttribute("data-cv-count") || "1", 10) || 1;
            var base = n === 1 ? "1 paso de herramienta" : n + " pasos de herramientas";
            tBtn.textContent = base + (open ? " (ocultar)" : " (mostrar)");
          }
        }
      });
    }
  }

  if (typeof window !== "undefined") {
    window.__cvEnhance = enhance;
    window.__cvToMarkdown = toMarkdown;
    window.__cvCopyBlock = copyBlock;
  }
  if (typeof module !== "undefined" && module.exports) {
    module.exports = { enhance: enhance, toMarkdown: toMarkdown, tableToTsv: tableToTsv };
  }
})();
