import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:markdown/markdown.dart' as md;

import '../../ui/palettes.dart';
import '../../ui/style_prefs.dart';
import '../../ui/theme.dart';
import 'chat_media.dart';
import 'code_tokens.dart';

DesktopPalette? _mdPal(BuildContext context) => Theme.of(context).extension<DesktopPalette>();

/// Full CommonMark + GFM + Math + File-link Markdown engine for ComandOS Mobile:
/// - Parsed with `package:markdown` (`ExtensionSet.gitHubWeb`): nested lists with
///   code/tables/quotes inside `<li>`, backslash escapes, `<br>` in tables,
///   footnotes `[^1]`, reference links, empty & checked task lists (strikethrough),
///   5 GitHub callouts (`NOTE|TIP|IMPORTANT|WARNING|CAUTION`), LaTeX math (`$...$`
///   and `$$...$$`), and clickable web (`http/https/mailto`) + file (`file://`,
///   `/path:line`) links (clean anchors like tmux, no extra inline buttons).
/// - Per-block Copy (`Copiar` + `MD`) on EVERY distinct block: code (+ Wrap toggle
///   + line numbers), table (bounded widths, zebra in `tarjetas`), quote/callout
///   (preserving `[!KIND]`), top-level list block, and full message.
/// - Zero `TapGestureRecognizer` leaks via `_RichMdText` lifecycle management and
///   per-message/style memoization.

sealed class MdBlock {
  const MdBlock();
}

class MdParagraph extends MdBlock {
  const MdParagraph(this.text, {this.heading = 0});
  final String text;
  final int heading;
}

class MdQuote extends MdBlock {
  const MdQuote(this.blocks, {this.alert, this.rawMarkdown = ''});
  final List<MdBlock> blocks;

  /// `note` | `tip` | `important` | `warning` | `caution`, or null.
  final String? alert;
  final String rawMarkdown;

  String get plainText => markdownPlain(blocks);

  String get markdownSource {
    if (rawMarkdown.isNotEmpty) return rawMarkdown;
    final List<String> lines = <String>[
      if (alert != null) '> [!${alert!.toUpperCase()}]',
      for (final String l in markdownPlain(blocks).split('\n')) '> $l',
    ];
    return lines.join('\n');
  }
}

class MdCode extends MdBlock {
  const MdCode(this.code, {this.lang = '', this.rawMarkdown = ''});
  final String code;
  final String lang;
  final String rawMarkdown;

  String get markdownSource => rawMarkdown.isNotEmpty ? rawMarkdown : '```$lang\n$code\n```';
}

class MdListItem extends MdBlock {
  const MdListItem(
    this.text, {
    required this.marker,
    this.indent = 0,
    this.checked,
    this.children = const <MdBlock>[],
  });
  final String text;
  final String marker;
  final int indent;
  final bool? checked;

  /// Nested block children inside this `<li>` (code blocks, tables, blockquotes, etc.).
  final List<MdBlock> children;
}

enum MdAlign { left, center, right }

class MdTable extends MdBlock {
  const MdTable(this.header, this.rows, this.align, {this.rawMarkdown = ''});
  final List<String> header;
  final List<List<String>> rows;
  final List<MdAlign> align;
  final String rawMarkdown;

  String get plainText => <List<String>>[header, ...rows]
      .map((List<String> r) => r.map(inlinePlain).join('\t'))
      .join('\n');

  String get markdownSource {
    if (rawMarkdown.isNotEmpty) return rawMarkdown;
    String rowLine(List<String> cells) => '| ${cells.join(' | ')} |';
    final List<String> sep = <String>[
      for (int c = 0; c < header.length; c++)
        switch (c < align.length ? align[c] : MdAlign.left) {
          MdAlign.center => ':---:',
          MdAlign.right => '---:',
          MdAlign.left => '---',
        },
    ];
    return <String>[
      rowLine(header),
      rowLine(sep),
      for (final List<String> r in rows) rowLine(r),
    ].join('\n');
  }
}

class MdMath extends MdBlock {
  const MdMath(this.tex, {this.rawMarkdown = ''});
  final String tex;
  final String rawMarkdown;

  String get markdownSource => rawMarkdown.isNotEmpty ? rawMarkdown : '\$\$\n$tex\n\$\$';
}

class MdRule extends MdBlock {
  const MdRule();
}

/// Language of a fence info string: «rust» from «Rust title="x"» (<=24 chars).
String codeLang(String info) {
  String first = info.split(RegExp(r'\s+')).first.split(',').first;
  first = first.replaceAll(RegExp(r'[{}.]'), '');
  final String clean = first.replaceAll(RegExp(r'[^A-Za-z0-9_+#-]'), '').toLowerCase();
  return clean.length > 24 ? clean.substring(0, 24) : clean;
}

final RegExp _alertRe = RegExp(r'^\[!(NOTE|TIP|IMPORTANT|WARNING|CAUTION)\]\s*', caseSensitive: false);
final RegExp _footnoteDefRe = RegExp(r'^\[\^([^\]]+)\]:\s*(.*)$');
final RegExp _displayMathBlockRe = RegExp(r'^\s*\$\$\s*$');
final RegExp _singleLineMathRe = RegExp(r'^\s*\$\$(.+?)\$\$\s*$');

String _preprocessSource(String raw, List<(String, String)> footnotes) {
  final List<String> lines = raw.replaceAll('\r\n', '\n').split('\n');
  final List<String> out = <String>[];
  bool inFence = false;
  String fenceMark = '';
  int i = 0;
  while (i < lines.length) {
    final String line = lines[i];
    final RegExpMatch? fm = RegExp(r'^\s{0,3}(```+|~~~+)').firstMatch(line);
    if (fm != null) {
      final String m = fm.group(1)!;
      if (!inFence) {
        inFence = true;
        fenceMark = m[0] * m.length;
      } else if (m[0] == fenceMark[0] && m.length >= fenceMark.length) {
        inFence = false;
        fenceMark = '';
      }
      out.add(line);
      i++;
      continue;
    }
    if (!inFence) {
      // Collect GFM footnote definitions `[^id]: text` so they render cleanly at the bottom.
      final RegExpMatch? fn = _footnoteDefRe.firstMatch(line);
      if (fn != null) {
        final String id = fn.group(1)!.trim();
        final StringBuffer body = StringBuffer(fn.group(2)!.trim());
        i++;
        while (i < lines.length && (lines[i].startsWith('    ') || lines[i].startsWith('\t'))) {
          body.write(' ${lines[i].trim()}');
          i++;
        }
        footnotes.add((id, body.toString().trim()));
        continue;
      }
      // Convert display math `$$ ... $$` into a fenced `math` code block for the AST parser.
      final RegExpMatch? slm = _singleLineMathRe.firstMatch(line);
      if (slm != null) {
        out.add('```__cv_math__');
        out.add(slm.group(1)!.trim());
        out.add('```');
        i++;
        continue;
      }
      if (_displayMathBlockRe.hasMatch(line)) {
        final List<String> texLines = <String>[];
        i++;
        while (i < lines.length && !_displayMathBlockRe.hasMatch(lines[i])) {
          texLines.add(lines[i]);
          i++;
        }
        if (i < lines.length) i++;
        out.add('```__cv_math__');
        out.addAll(texLines);
        out.add('```');
        continue;
      }
    }
    out.add(line);
    i++;
  }
  return out.join('\n');
}

String _unescapeHtml(String s) => s
    .replaceAll('&amp;', '&')
    .replaceAll('&lt;', '<')
    .replaceAll('&gt;', '>')
    .replaceAll('&quot;', '"')
    .replaceAll('&#39;', "'")
    .replaceAll('&#x27;', "'");

/// Reconstructs inline markdown text from `package:markdown` AST inline nodes so
/// escapes (`\*`), reference links, `<br>`, emphasis, strike, inline code, images
/// and task markers are faithfully preserved for rich span rendering.
String _inlineNodesToMd(List<md.Node>? nodes) {
  if (nodes == null || nodes.isEmpty) return '';
  final StringBuffer out = StringBuffer();
  for (final md.Node n in nodes) {
    if (n is md.Text) {
      out.write(_unescapeHtml(n.text));
    } else if (n is md.Element) {
      switch (n.tag) {
        case 'br':
          out.write('\n');
        case 'strong':
          out.write('**${_inlineNodesToMd(n.children)}**');
        case 'em':
          out.write('*${_inlineNodesToMd(n.children)}*');
        case 'del':
          out.write('~~${_inlineNodesToMd(n.children)}~~');
        case 'code':
          final String c = _unescapeHtml(n.textContent);
          final int ticks = RegExp(r'`+').allMatches(c).fold<int>(0, (int m, RegExpMatch x) => math.max(m, x.group(0)!.length));
          final String f = '`' * (ticks + 1);
          final bool needsPad = c.startsWith('`') ||
              c.endsWith('`') ||
              (c.startsWith(' ') && c.endsWith(' ') && c.trim().isNotEmpty);
          final String pad = needsPad ? ' ' : '';
          out.write('$f$pad$c$pad$f');
        case 'a':
          final String href = _unescapeHtml(n.attributes['href'] ?? '');
          final String label = _inlineNodesToMd(n.children);
          out.write(href.isNotEmpty ? '[$label]($href)' : label);
        case 'img':
          final String src = _unescapeHtml(n.attributes['src'] ?? '');
          final String alt = _unescapeHtml(n.attributes['alt'] ?? '');
          out.write('![$alt]($src)');
        case 'input':
          // Checkbox handled on the enclosing `<li>`.
          break;
        default:
          out.write(_inlineNodesToMd(n.children));
      }
    }
  }
  return out.toString();
}

void _extractList(md.Element listEl, int indent, List<MdBlock> out) {
  final bool ordered = listEl.tag == 'ol';
  int num = int.tryParse(listEl.attributes['start'] ?? '1') ?? 1;
  for (final md.Node child in listEl.children ?? const <md.Node>[]) {
    if (child is! md.Element || child.tag != 'li') continue;
    final String marker = ordered ? '${num++}.' : '•';
    bool? checked;
    final List<md.Node> inlineBuf = <md.Node>[];
    final List<MdBlock> nestedBlocks = <MdBlock>[];
    final List<md.Element> nestedLists = <md.Element>[];

    void inspectCheckbox(md.Element el) {
      if (el.tag == 'input' && el.attributes['type'] == 'checkbox') {
        checked = el.attributes.containsKey('checked');
      }
    }

    for (final md.Node sub in child.children ?? const <md.Node>[]) {
      if (sub is md.Element) {
        if (sub.tag == 'input') {
          inspectCheckbox(sub);
          continue;
        }
        if (sub.tag == 'ul' || sub.tag == 'ol') {
          nestedLists.add(sub);
          continue;
        }
        if (sub.tag == 'p') {
          final List<md.Node> pKids = <md.Node>[];
          for (final md.Node pk in sub.children ?? const <md.Node>[]) {
            if (pk is md.Element && pk.tag == 'input') {
              inspectCheckbox(pk);
            } else {
              pKids.add(pk);
            }
          }
          if (inlineBuf.isEmpty) {
            inlineBuf.addAll(pKids);
          } else {
            nestedBlocks.add(MdParagraph(_inlineNodesToMd(pKids).trim()));
          }
          continue;
        }
        if (sub.tag == 'pre' || sub.tag == 'blockquote' || sub.tag == 'table' || sub.tag == 'hr') {
          _convertNode(sub, nestedBlocks);
          continue;
        }
      }
      inlineBuf.add(sub);
    }

    String itemText = _inlineNodesToMd(inlineBuf).trim();
    // Handle empty or inline task syntax `- [ ]` / `- [x]` if markdown package left it as text.
    if (checked == null) {
      final RegExpMatch? tm = RegExp(r'^\[([ xX])\](?:\s+(.*))?$').firstMatch(itemText);
      if (tm != null) {
        checked = tm.group(1)!.toLowerCase() == 'x';
        itemText = (tm.group(2) ?? '').trim();
      }
    }

    out.add(MdListItem(
      itemText,
      marker: marker,
      indent: indent.clamp(0, 5),
      checked: checked,
      children: nestedBlocks,
    ));
    for (final md.Element nl in nestedLists) {
      _extractList(nl, indent + 1, out);
    }
  }
}

MdAlign _alignFromAttr(String? align) => switch ((align ?? '').toLowerCase()) {
      'center' => MdAlign.center,
      'right' => MdAlign.right,
      _ => MdAlign.left,
    };

String _blocksToMarkdown(List<MdBlock> blocks) {
  final List<String> out = <String>[];
  for (final MdBlock b in blocks) {
    switch (b) {
      case MdParagraph(:final String text, :final int heading):
        out.add(heading > 0 ? '${'#' * heading} $text' : text);
      case MdRule():
        out.add('---');
      case MdCode():
        out.add(b.markdownSource);
      case MdMath():
        out.add(b.markdownSource);
      case MdQuote():
        out.add(b.markdownSource);
      case MdTable():
        out.add(b.markdownSource);
      case MdListItem():
        out.add(_listItemsToMarkdown(<MdListItem>[b]));
    }
  }
  return out.join('\n\n');
}

void _convertNode(md.Node node, List<MdBlock> out) {
  if (node is md.Text) {
    final String t = _unescapeHtml(node.text).trim();
    if (t.isNotEmpty) out.add(MdParagraph(t));
    return;
  }
  if (node is! md.Element) return;
  switch (node.tag) {
    case 'div':
      final String cls = node.attributes['class'] ?? '';
      final RegExpMatch? am = RegExp(r'markdown-alert-(note|tip|important|warning|caution)').firstMatch(cls);
      if (am != null) {
        final String kind = am.group(1)!;
        final List<MdBlock> inner = <MdBlock>[];
        for (final md.Node ch in node.children ?? const <md.Node>[]) {
          if (ch is md.Element && (ch.attributes['class'] ?? '').contains('markdown-alert-title')) continue;
          _convertNode(ch, inner);
        }
        final List<String> mdLines = <String>[
          '> [!${kind.toUpperCase()}]',
          for (final String l in _blocksToMarkdown(inner).split('\n')) if (l.isNotEmpty) '> $l',
        ];
        out.add(MdQuote(inner, alert: kind, rawMarkdown: mdLines.join('\n')));
        return;
      }
      for (final md.Node ch in node.children ?? const <md.Node>[]) {
        _convertNode(ch, out);
      }
    case 'h1' || 'h2' || 'h3' || 'h4' || 'h5' || 'h6':
      final int lvl = int.parse(node.tag.substring(1));
      out.add(MdParagraph(_inlineNodesToMd(node.children).trim(), heading: lvl));
    case 'p':
      final String t = _inlineNodesToMd(node.children).trim();
      if (t.isNotEmpty) out.add(MdParagraph(t));
    case 'hr':
      out.add(const MdRule());
    case 'pre':
      String lang = '';
      String code = '';
      final md.Node? first = (node.children?.isNotEmpty ?? false) ? node.children!.first : null;
      if (first is md.Element && first.tag == 'code') {
        final String cls = first.attributes['class'] ?? '';
        if (cls.startsWith('language-')) {
          lang = cls.substring('language-'.length);
        }
        code = _unescapeHtml(first.textContent);
      } else {
        code = _unescapeHtml(node.textContent);
      }
      if (code.endsWith('\n')) code = code.substring(0, code.length - 1);
      if (lang == '__cv_math__') {
        out.add(MdMath(code.trim()));
      } else {
        final String cleanLang = codeLang(lang);
        final String fence = code.contains('```') ? '````' : '```';
        out.add(MdCode(code, lang: cleanLang, rawMarkdown: '$fence$cleanLang\n$code\n$fence'));
      }
    case 'blockquote':
      final List<MdBlock> inner = <MdBlock>[];
      for (final md.Node ch in node.children ?? const <md.Node>[]) {
        _convertNode(ch, inner);
      }
      String? alertKind;
      if (inner.isNotEmpty && inner.first is MdParagraph) {
        final MdParagraph p = inner.first as MdParagraph;
        final RegExpMatch? m = _alertRe.firstMatch(p.text);
        if (m != null) {
          alertKind = m.group(1)!.toLowerCase();
          final String rest = p.text.substring(m.end).trim();
          if (rest.isEmpty) {
            inner.removeAt(0);
          } else {
            inner[0] = MdParagraph(rest);
          }
        }
      }
      final List<String> mdLines = <String>[
        if (alertKind != null) '> [!${alertKind.toUpperCase()}]',
        for (final String l in _blocksToMarkdown(inner).split('\n')) if (l.isNotEmpty) '> $l',
      ];
      out.add(MdQuote(inner, alert: alertKind, rawMarkdown: mdLines.join('\n')));
    case 'ul' || 'ol':
      _extractList(node, 0, out);
    case 'table':
      final List<String> header = <String>[];
      final List<MdAlign> align = <MdAlign>[];
      final List<List<String>> rows = <List<String>>[];
      for (final md.Node sec in node.children ?? const <md.Node>[]) {
        if (sec is! md.Element) continue;
        if (sec.tag == 'thead') {
          for (final md.Node tr in sec.children ?? const <md.Node>[]) {
            if (tr is! md.Element) continue;
            for (final md.Node th in tr.children ?? const <md.Node>[]) {
              if (th is! md.Element) continue;
              header.add(_inlineNodesToMd(th.children).trim());
              align.add(_alignFromAttr(th.attributes['align']));
            }
          }
        } else if (sec.tag == 'tbody') {
          for (final md.Node tr in sec.children ?? const <md.Node>[]) {
            if (tr is! md.Element) continue;
            final List<String> row = <String>[];
            for (final md.Node td in tr.children ?? const <md.Node>[]) {
              if (td is! md.Element) continue;
              row.add(_inlineNodesToMd(td.children).trim());
            }
            if (row.isNotEmpty) {
              while (row.length < header.length) {
                row.add('');
              }
              rows.add(row.take(header.length).toList());
            }
          }
        }
      }
      if (header.isNotEmpty) {
        out.add(MdTable(header, rows, align));
      }
    default:
      for (final md.Node ch in node.children ?? const <md.Node>[]) {
        _convertNode(ch, out);
      }
  }
}

/// Parses CommonMark + GFM + Math + Footnotes into strongly typed [MdBlock]s.
List<MdBlock> parseMarkdown(String raw) {
  final List<(String, String)> footnotes = <(String, String)>[];
  final String source = _preprocessSource(raw, footnotes);
  final md.Document doc = md.Document(
    extensionSet: md.ExtensionSet.gitHubWeb,
    encodeHtml: false,
  );
  final List<md.Node> ast = doc.parse(source);
  final List<MdBlock> out = <MdBlock>[];
  for (final md.Node node in ast) {
    _convertNode(node, out);
  }
  if (footnotes.isNotEmpty) {
    out.add(const MdRule());
    for (final (String id, String body) in footnotes) {
      out.add(MdParagraph('[$id] $body'));
    }
  }
  return out;
}

/// Clean plain text for the clipboard (`comandos_core::chat_markdown::to_plain`).
String markdownPlain(List<MdBlock> blocks) {
  final StringBuffer out = StringBuffer();
  void sep() {
    if (out.isNotEmpty) out.write('\n\n');
  }

  for (int i = 0; i < blocks.length; i++) {
    final MdBlock b = blocks[i];
    switch (b) {
      case MdParagraph(:final String text):
        sep();
        out.write(inlinePlain(text));
      case MdRule():
        sep();
        out.write('---');
      case MdCode(:final String code):
        sep();
        out.write(code);
      case MdMath(:final String tex):
        sep();
        out.write(tex);
      case MdQuote(:final List<MdBlock> blocks, :final String? alert):
        sep();
        final List<String> lines = <String>[
          if (alert != null) _alertTitle(alert),
          ...markdownPlain(blocks).split('\n'),
        ];
        out.write(lines.map((String l) => l.isEmpty ? '>' : '> $l').join('\n'));
      case MdTable(:final List<String> header, :final List<List<String>> rows):
        sep();
        out.write(<List<String>>[header, ...rows].map((List<String> r) => r.map(inlinePlain).join('\t')).join('\n'));
      case MdListItem(:final String text, :final String marker, :final int indent, :final bool? checked, :final List<MdBlock> children):
        if (i > 0 && blocks[i - 1] is MdListItem) {
          out.write('\n');
        } else {
          sep();
        }
        final String m = checked != null ? (checked ? '☑' : '☐') : marker;
        out.write('${'  ' * indent}$m ${inlinePlain(text)}');
        if (children.isNotEmpty) {
          out.write('\n');
          out.write(markdownPlain(children));
        }
    }
  }
  return out.toString();
}

String _listItemsToMarkdown(List<MdListItem> items) {
  final List<String> lines = <String>[];
  for (final MdListItem item in items) {
    final String pad = '  ' * item.indent;
    final String prefix = item.checked != null
        ? (item.checked! ? '- [x] ' : '- [ ] ')
        : (item.marker == '•' ? '- ' : '${item.marker} ');
    lines.add('$pad$prefix${item.text}');
    for (final MdBlock ch in item.children) {
      final String sub = switch (ch) {
        MdCode c => c.markdownSource,
        MdTable t => t.markdownSource,
        MdQuote q => q.markdownSource,
        MdMath m => m.markdownSource,
        _ => markdownPlain(<MdBlock>[ch]),
      };
      for (final String l in sub.split('\n')) {
        lines.add('$pad  $l');
      }
    }
  }
  return lines.join('\n');
}

/// Safe external web/mail link (`http(s)://` or `mailto:`); null for hostile schemes.
String? safeHref(String url) {
  final String u = url.trim();
  final String low = u.toLowerCase();
  final bool ok = (low.startsWith('https://') && u.length > 8) ||
      (low.startsWith('http://') && u.length > 7) ||
      (low.startsWith('mailto:') && u.length > 7);
  if (!ok) return null;
  for (final int r in u.runes) {
    if (r < 0x20 || r == 0x7f) return null;
  }
  return u;
}

class FileRef {
  const FileRef({required this.path, required this.line, required this.copyTarget});
  final String path;
  final String line;
  final String copyTarget;
}

bool _hasFileExt(String path) {
  final String name = path.split('/').last;
  final int dot = name.lastIndexOf('.');
  if (dot <= 0 || dot >= name.length - 1) return false;
  final String ext = name.substring(dot + 1);
  return ext.length <= 10 && RegExp(r'^[A-Za-z0-9]+$').hasMatch(ext);
}

(String, String) _splitPathLine(String raw) {
  final int hash = raw.indexOf('#');
  if (hash > 0) {
    final String frag = raw.substring(hash + 1).replaceFirst(RegExp(r'^[Ll]+'), '');
    if (frag.isNotEmpty && RegExp(r'^[0-9L l-]+$').hasMatch(frag)) {
      return (raw.substring(0, hash), frag.replaceAll(RegExp(r'[Ll ]'), ''));
    }
  }
  final RegExpMatch? m = RegExp(r'^(.+?):(\d+(?:[:\-]\d+)?)$').firstMatch(raw);
  if (m != null) return (m.group(1)!, m.group(2)!);
  return (raw, '');
}

/// Parses `file://...`, `/abs/path/file.ext:line`, `~/...`, or `dir/file.ext:line`.
FileRef? parseFileRef(String raw) {
  final String s = raw.trim();
  if (s.isEmpty || s.contains(' ')) return null;
  final String low = s.toLowerCase();
  if (low.startsWith('javascript:') ||
      low.startsWith('vbscript:') ||
      low.startsWith('data:') ||
      low.startsWith('http://') ||
      low.startsWith('https://') ||
      low.startsWith('mailto:')) {
    return null;
  }
  if (s.startsWith('file://')) {
    String rest = s.substring(7);
    if (rest.startsWith('localhost')) rest = rest.substring(9);
    final (String p, String l) = _splitPathLine(rest);
    if (!p.startsWith('/') || p.length < 2) return null;
    return FileRef(path: p, line: l, copyTarget: l.isEmpty ? p : '$p:$l');
  }
  if (s.contains('://')) return null;
  final (String p, String l) = _splitPathLine(s);
  final bool isAbs = p.startsWith('/') && p.length > 2 && '/'.allMatches(p).length >= 2;
  final bool isHome = p.startsWith('~/') && p.length > 3;
  final bool isRel = (p.startsWith('./') || p.contains('/')) && !p.startsWith('//') && (_hasFileExt(p) || l.isNotEmpty);
  final bool isSimple = l.isNotEmpty && _hasFileExt(p);
  if (!(isAbs || isHome || isRel || isSimple)) return null;
  return FileRef(path: p, line: l, copyTarget: l.isEmpty ? p : '$p:$l');
}

/// Pretty-formats simple LaTeX math into clean Unicode for fast native display.
String formatMathText(String tex) {
  String s = tex.trim();
  const Map<String, String> sym = <String, String>{
    r'\alpha': 'α', r'\beta': 'β', r'\gamma': 'γ', r'\delta': 'δ', r'\epsilon': 'ε',
    r'\theta': 'θ', r'\lambda': 'λ', r'\mu': 'μ', r'\pi': 'π', r'\sigma': 'σ', r'\omega': 'ω',
    r'\Sigma': 'Σ', r'\Delta': 'Δ', r'\Omega': 'Ω', r'\sum': '∑', r'\prod': '∏', r'\int': '∫',
    r'\infty': '∞', r'\le': '≤', r'\leq': '≤', r'\ge': '≥', r'\geq': '≥', r'\neq': '≠',
    r'\approx': '≈', r'\times': '×', r'\cdot': '·', r'\pm': '±', r'\to': '→', r'\rightarrow': '→',
    r'\leftarrow': '←', r'\Rightarrow': '⇒', r'\sqrt': '√', r'\partial': '∂', r'\in': '∈',
  };
  sym.forEach((String k, String v) => s = s.replaceAll(k, v));
  s = s.replaceAllMapped(RegExp(r'\\frac\{([^}]+)\}\{([^}]+)\}'), (Match m) => '(${m[1]})/(${m[2]})');
  return s;
}

/// Strips one leading & one trailing space from a CommonMark §6.1 code span
/// when both ends are spaces and the span is not all spaces.
String _unwrapCodeSpan(String raw) {
  if (raw.length >= 2 &&
      raw.startsWith(' ') &&
      raw.endsWith(' ') &&
      raw.trim().isNotEmpty) {
    return raw.substring(1, raw.length - 1);
  }
  return raw;
}

final RegExp _inline = RegExp(
  r'\\([\\`*_{}\[\]()#+\-.!|])' // 1: backslash escape
  r'|(?<!`)(`+)(?!`)((?:(?!(?<!`)\2(?!`))[^\n])+?)(?<!`)\2(?!`)' // 2: code fence, 3: inline code body
  r'|\$([^\$\n]+)\$' // 4: inline LaTeX math
  r'|\*\*([^*\n]+?)\*\*|__([^_\n]+?)__' // 5,6: bold
  r'|~~([^~\n]+?)~~' // 7: strike
  r'|\*([^*\n]+?)\*|(?<![A-Za-z0-9_])_([^_\n]+?)_(?![A-Za-z0-9_])' // 8,9: italic
  r'|(!?)\[([^\]]*)\]\(([^)\s]+)\)' // 10,11,12: image or link
  r'|\[\^([^\]]+)\]' // 13: footnote ref
  r'|<((?:https?://|mailto:)[^>\s]+)>' // 14: autolink
  r'|(https?://[^\s<>`"]+)' // 15: bare URL
  r'|(file://[^\s<>`"]+)' // 16: bare file:// link
  r'|(?<![A-Za-z0-9_./:-])((?:/[A-Za-z0-9._-]+/[A-Za-z0-9._/\-]+\.[A-Za-z0-9]{1,10}|(?:[A-Za-z0-9._-]+/)+[A-Za-z0-9._-]+\.[A-Za-z0-9]{1,10}):\d+(?:[:\-]\d+)?|/(?:home|tmp|etc|var|usr|opt|srv)/[A-Za-z0-9._/\-]+(?::\d+(?:[:\-]\d+)?)?|~/[A-Za-z0-9._/\-]+(?::\d+(?:[:\-]\d+)?)?)', // 17: bare local path(:line)
);

/// Strips markdown markers from inline text for the clipboard.
String inlinePlain(String text) {
  final StringBuffer out = StringBuffer();
  int at = 0;
  for (final RegExpMatch m in _inline.allMatches(text)) {
    if (m.start > at) out.write(text.substring(at, m.start));
    if (m.group(1) != null) {
      out.write(m.group(1));
    } else if (m.group(3) != null) {
      out.write(_unwrapCodeSpan(m.group(3)!));
    } else if (m.group(4) != null) {
      out.write(m.group(4));
    } else if (m.group(5) != null || m.group(6) != null) {
      out.write(inlinePlain((m.group(5) ?? m.group(6))!));
    } else if (m.group(7) != null) {
      out.write(inlinePlain(m.group(7)!));
    } else if (m.group(8) != null || m.group(9) != null) {
      out.write(inlinePlain((m.group(8) ?? m.group(9))!));
    } else if (m.group(11) != null) {
      final String label = inlinePlain(m.group(11)!);
      final String target = m.group(12)!;
      final String? href = safeHref(target);
      final FileRef? fref = href == null ? parseFileRef(target) : null;
      final String? shown = href ?? fref?.copyTarget;
      out.write(shown != null && label.isNotEmpty && label != shown ? '$label ($shown)' : (label.isNotEmpty ? label : (shown ?? target)));
    } else if (m.group(13) != null) {
      out.write('[${m.group(13)}]');
    } else if (m.group(14) != null) {
      out.write(m.group(14));
    } else if (m.group(15) != null) {
      out.write(m.group(15));
    } else if (m.group(16) != null) {
      out.write(m.group(16));
    } else if (m.group(17) != null) {
      out.write(m.group(17));
    }
    at = m.end;
  }
  if (at < text.length) out.write(text.substring(at));
  return out.toString();
}

/// Media (images, audio, videos, PDFs) named inside inline text — both internet
/// URLs and local paths (`/abs/...`, `~/...`, `file://...`, `/chat/media?path=`).
List<MediaRef> mediaIn(String text) {
  final List<MediaRef> out = <MediaRef>[];
  final Set<String> seen = <String>{};

  void addWeb(String raw, String alt, {required bool inlineByDefault}) {
    final String trimmed = raw.trim();
    if (trimmed.startsWith('/chat/media?')) {
      final MediaKind? kind = mediaOf(trimmed);
      if (kind == null || !seen.add(trimmed)) return;
      out.add(MediaRef(kind, trimmed, alt, inlineByDefault: inlineByDefault));
      return;
    }
    final String? href = safeHref(trimmed);
    if (href == null) return;
    final MediaKind? kind = mediaOf(href);
    if (kind == null || !seen.add(href)) return;
    out.add(MediaRef(kind, href, alt, inlineByDefault: inlineByDefault));
  }

  void addLocal(String rawPath, String alt, {required bool inlineByDefault}) {
    final MediaKind? kind = localMediaOf(rawPath);
    if (kind == null || kind == MediaKind.pdf) return;
    final String url = localMediaUrl(rawPath);
    if (!seen.add(url)) return;
    out.add(MediaRef(kind, url, alt, inlineByDefault: inlineByDefault));
  }

  bool isSafeCodeMediaPath(String code) {
    final String s = code.trim();
    if (s.isEmpty ||
        s.contains('\n') ||
        s.contains('<') ||
        s.contains('>') ||
        s.contains('"') ||
        s.contains('&&') ||
        s.contains('||') ||
        s.contains(';') ||
        s.contains('|') ||
        s.contains(' -')) {
      return false;
    }
    return s.startsWith('/') || s.startsWith('~/') || s.startsWith('file://');
  }

  for (final RegExpMatch m in _inline.allMatches(text)) {
    if (m.group(3) != null) {
      final String code = _unwrapCodeSpan(m.group(3)!).trim();
      if (isSafeCodeMediaPath(code)) {
        addLocal(code, '', inlineByDefault: false);
      }
    } else if (m.group(12) != null) {
      final bool isBang = m.group(10) == '!';
      final String target = m.group(12)!;
      final String alt = m.group(11) ?? '';
      if (safeHref(target) != null || target.trim().startsWith('/chat/media?')) {
        addWeb(target, alt, inlineByDefault: isBang);
      } else {
        final FileRef? fref = parseFileRef(target);
        if (fref != null) {
          addLocal(fref.path, alt, inlineByDefault: isBang);
        }
      }
    } else if (m.group(14) != null) {
      addWeb(m.group(14)!, '', inlineByDefault: true);
    } else if (m.group(15) != null) {
      addWeb(_trimUrl(m.group(15)!).$1, '', inlineByDefault: true);
    } else if (m.group(16) != null) {
      final (String raw, _) = _trimUrl(m.group(16)!);
      final FileRef? fref = parseFileRef(raw);
      if (fref != null) addLocal(fref.path, '', inlineByDefault: false);
    } else if (m.group(17) != null) {
      final (String raw, _) = _trimUrl(m.group(17)!);
      final FileRef? fref = parseFileRef(raw);
      if (fref != null) addLocal(fref.path, '', inlineByDefault: false);
    }
  }
  return out;
}

Widget _withMedia(MdBlock b, String text, Widget child) {
  final List<MediaRef> refs = mediaIn(text);
  if (refs.isEmpty) return child;
  final bool onlyImages = text.replaceAll(RegExp(r'!\[[^\]]*\]\([^)\s]+\)'), '').trim().isEmpty;
  if (onlyImages) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        for (final (int i, MediaRef m) in refs.indexed) ...<Widget>[
          if (i > 0) const SizedBox(height: 8),
          MediaPreview(m),
        ],
      ],
    );
  }
  return Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    mainAxisSize: MainAxisSize.min,
    children: <Widget>[
      child,
      for (final MediaRef m in refs) ...<Widget>[const SizedBox(height: 8), MediaPreview(m)],
    ],
  );
}

/// What a tap on a link of rendered markdown does, for the chat it is in.
/// [at] is where the pointer went down, so a menu can open at the link.
@immutable
class MarkdownLinkHandler {
  const MarkdownLinkHandler({required this.web, required this.file});

  /// An `http(s)://` or `mailto:` link.
  final void Function(String url, Offset? at) web;

  /// A local file (`file://`, `/path:line`, `~/...`).
  final void Function(String path, Offset? at) file;

  static void _copy(String target, Offset? _) => unawaited(Clipboard.setData(ClipboardData(text: target)));

  /// Markdown shown outside any chat: a tap copies the target.
  static const MarkdownLinkHandler clipboard = MarkdownLinkHandler(web: _copy, file: _copy);
}

/// Gives the markdown below it its [MarkdownLinkHandler]. Each chat wraps its
/// own feed: with several chats mounted (a split, the ones the desktop keeps
/// alive) a link reports to the chat it is drawn in, not to whichever chat
/// came into view last.
///
/// The handler is looked up when a link is tapped, never while building, so
/// no message depends on the scope and a new handler rebuilds nothing.
class MarkdownLinkScope extends InheritedWidget {
  const MarkdownLinkScope({super.key, required this.handler, required super.child});

  final MarkdownLinkHandler handler;

  static MarkdownLinkHandler of(BuildContext context) =>
      context.getInheritedWidgetOfExactType<MarkdownLinkScope>()?.handler ?? MarkdownLinkHandler.clipboard;

  @override
  bool updateShouldNotify(MarkdownLinkScope old) => false;
}

/// A backtick span that is nothing but a web or mail address (`http://x.localhost`):
/// the address to open, else null. A template (`http://<nombre>.localhost`,
/// `https://api/{id}`), a command (`curl http://x`) or a cut one (`http://x…`)
/// stays plain code.
String? codeSpanUrl(String code) {
  if (code.length < 8 || code.length > 2048) return null;
  // The brackets of an IPv6 host (`http://[::1]:8080`) are the only ones an address has.
  if (_codeUrlNot.hasMatch(code.replaceFirstMapped(_codeUrlV6, (Match m) => '${m[1]}v6'))) return null;
  final String? href = safeHref(code);
  if (href == null || href != code) return null;
  final Uri? uri = Uri.tryParse(href);
  if (uri == null) return null;
  if (uri.scheme.toLowerCase() == 'mailto') {
    final int at = uri.path.indexOf('@');
    return at > 0 && at < uri.path.length - 1 ? href : null;
  }
  return uri.host.isEmpty ? null : href;
}

final RegExp _codeUrlV6 = RegExp(r'^(https?://)\[[0-9a-fA-F:.]+\]');
final RegExp _codeUrlNot = RegExp(r'[\s<>{}\[\]*…"`|\\^$]');

(String, String) _trimUrl(String raw) {
  int end = raw.length;
  while (end > 0) {
    final String c = raw[end - 1];
    if (!const <String>{'.', ',', ';', ':', '!', '?', ')', ']', "'", '*', '_'}.contains(c)) break;
    if (c == ')' && '('.allMatches(raw.substring(0, end)).length >= ')'.allMatches(raw.substring(0, end)).length) break;
    end--;
  }
  return (raw.substring(0, end), raw.substring(end));
}

class MdInk {
  const MdInk({
    required this.codeFg,
    required this.codeBg,
    required this.link,
    required this.fileLink,
    required this.marker,
  });
  final Color codeFg;
  final Color codeBg;
  final Color link;
  final Color fileLink;
  final Color marker;

  static const MdInk ai = MdInk(
    codeFg: Color(0xFFB7ADFF),
    codeBg: Color(0x218B7CFF),
    link: Orbita.brand,
    fileLink: Orbita.working,
    marker: Orbita.brand,
  );
  static const MdInk me = MdInk(
    codeFg: Colors.white,
    codeBg: Color(0x33FFFFFF),
    link: Colors.white,
    fileLink: Colors.white,
    marker: Color(0xCCFFFFFF),
  );

  static MdInk aiFor(DesktopPalette? pal) {
    if (pal == null) return ai;
    return MdInk(
      codeFg: pal.isLight ? pal.code : Color.lerp(pal.brand, Colors.white, 0.35)!,
      codeBg: pal.brand.withValues(alpha: pal.isLight ? 0.11 : 0.14),
      link: pal.brand,
      fileLink: pal.working,
      marker: pal.brand,
    );
  }

  static MdInk meFor(DesktopPalette? pal) {
    if (pal == null) return me;
    final Color ink = pal.onBrand;
    return MdInk(
      codeFg: ink,
      codeBg: ink.withValues(alpha: 0.18),
      link: ink,
      fileLink: ink,
      marker: ink.withValues(alpha: 0.8),
    );
  }

  @override
  bool operator ==(Object other) =>
      other is MdInk &&
      codeFg == other.codeFg &&
      codeBg == other.codeBg &&
      link == other.link &&
      fileLink == other.fileLink &&
      marker == other.marker;

  @override
  int get hashCode => Object.hash(codeFg, codeBg, link, fileLink, marker);
}

/// Builds inline `InlineSpan`s (bold, italic, strike, code chip, math, footnote ref,
/// clickable web/file links — clean clickable spans like tmux, no inline buttons).
/// Collects any created `TapGestureRecognizer`s into [disposables] so callers can
/// dispose them cleanly.
List<InlineSpan> inlineSpans(
  String text,
  TextStyle base,
  MdInk ink, {
  List<GestureRecognizer>? disposables,
  MarkdownLinkHandler Function()? links,
}) {
  final List<InlineSpan> spans = <InlineSpan>[];
  int at = 0;
  MarkdownLinkHandler handler() => links?.call() ?? MarkdownLinkHandler.clipboard;

  void addWebLink(String label, String url) {
    Offset? down;
    final TapGestureRecognizer rec = TapGestureRecognizer()
      ..onTapDown = (TapDownDetails d) {
        down = d.globalPosition;
      }
      ..onTap = () => handler().web(url, down);
    disposables?.add(rec);
    spans.add(TextSpan(
      text: label,
      recognizer: rec,
      mouseCursor: SystemMouseCursors.click,
      style: base.copyWith(color: ink.link, decoration: TextDecoration.underline, decorationColor: ink.link),
    ));
  }

  void addFileLink(String label, String pathTarget) {
    Offset? down;
    final TapGestureRecognizer rec = TapGestureRecognizer()
      ..onTapDown = (TapDownDetails d) {
        down = d.globalPosition;
      }
      ..onTap = () => handler().file(pathTarget, down);
    disposables?.add(rec);
    spans.add(TextSpan(
      text: label,
      recognizer: rec,
      mouseCursor: SystemMouseCursors.click,
      style: base.copyWith(
        color: ink.fileLink,
        decoration: TextDecoration.underline,
        decorationColor: ink.fileLink.withValues(alpha: 0.7),
      ),
    ));
  }

  for (final RegExpMatch m in _inline.allMatches(text)) {
    if (m.start > at) spans.add(TextSpan(text: text.substring(at, m.start)));
    if (m.group(1) != null) {
      spans.add(TextSpan(text: m.group(1)));
    } else if (m.group(3) != null) {
      final String code = _unwrapCodeSpan(m.group(3)!);
      final FileRef? codeFile = (code.startsWith('/') || code.startsWith('~/') || code.startsWith('file://'))
          ? parseFileRef(code)
          : null;
      final String? file = codeFile?.copyTarget;
      // A whole backtick span that is an address opens like any link.
      final String? web = file == null ? codeSpanUrl(code) : null;
      spans.add(_codeChip(
        code,
        base,
        ink,
        linkInk: file != null ? ink.fileLink : (web != null ? ink.link : null),
        onTap: file != null
            ? (Offset? at) => handler().file(file, at)
            : (web != null ? (Offset? at) => handler().web(web, at) : null),
      ));
    } else if (m.group(4) != null) {
      spans.add(_mathChip(formatMathText(m.group(4)!), base, ink));
    } else if (m.group(5) != null || m.group(6) != null) {
      final TextStyle bold = base.copyWith(fontWeight: FontWeight.w700);
      spans.add(TextSpan(style: bold, children: inlineSpans((m.group(5) ?? m.group(6))!, bold, ink, disposables: disposables, links: links)));
    } else if (m.group(7) != null) {
      final TextStyle del = base.copyWith(decoration: TextDecoration.lineThrough);
      spans.add(TextSpan(style: del, children: inlineSpans(m.group(7)!, del, ink, disposables: disposables, links: links)));
    } else if (m.group(8) != null || m.group(9) != null) {
      final TextStyle it = base.copyWith(fontStyle: FontStyle.italic);
      spans.add(TextSpan(style: it, children: inlineSpans((m.group(8) ?? m.group(9))!, it, ink, disposables: disposables, links: links)));
    } else if (m.group(11) != null) {
      final bool img = m.group(10) == '!';
      final String label = m.group(11)!.isEmpty ? m.group(12)! : m.group(11)!;
      final String target = m.group(12)!;
      final String? href = safeHref(target);
      final FileRef? fref = href == null ? parseFileRef(target) : null;
      if (img &&
          ((href != null && mediaOf(href) != null) ||
              (target.trim().startsWith('/chat/media?') && mediaOf(target) != null) ||
              (fref != null && localMediaOf(fref.path) != null))) {
        // Rendered by `_withMedia` below.
      } else if (href != null) {
        addWebLink(label, href);
      } else if (fref != null) {
        addFileLink(label, fref.copyTarget);
      } else {
        spans.add(TextSpan(text: label));
      }
    } else if (m.group(13) != null) {
      spans.add(TextSpan(
        text: '[${m.group(13)}]',
        style: base.copyWith(fontSize: (base.fontSize ?? 14) * 0.78, color: Orbita.dim, fontWeight: FontWeight.w600),
      ));
    } else if (m.group(14) != null) {
      final String? href = safeHref(m.group(14)!);
      if (href != null) {
        addWebLink(m.group(14)!, href);
      } else {
        spans.add(TextSpan(text: m.group(0)));
      }
    } else if (m.group(15) != null) {
      final (String url, String tail) = _trimUrl(m.group(15)!);
      final String? href = safeHref(url);
      if (href != null) {
        addWebLink(url, href);
      } else {
        spans.add(TextSpan(text: url));
      }
      if (tail.isNotEmpty) spans.add(TextSpan(text: tail));
    } else if (m.group(16) != null || m.group(17) != null) {
      final (String rawPath, String tail) = _trimUrl((m.group(16) ?? m.group(17))!);
      final FileRef? fref = parseFileRef(rawPath);
      if (fref != null) {
        addFileLink(rawPath, fref.copyTarget);
      } else {
        spans.add(TextSpan(text: rawPath));
      }
      if (tail.isNotEmpty) spans.add(TextSpan(text: tail));
    }
    at = m.end;
  }
  if (at < text.length) spans.add(TextSpan(text: text.substring(at)));
  return spans;
}

/// A backtick span. With [onTap] it is a link (a file or an address) in
/// [linkInk]: underlined, with the hand cursor, reporting where it was pressed.
WidgetSpan _codeChip(String text, TextStyle base, MdInk ink, {Color? linkInk, void Function(Offset? at)? onTap}) {
  final Widget chip = Container(
    padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
    decoration: BoxDecoration(
      color: ink.codeBg,
      borderRadius: BorderRadius.circular(5),
      border: linkInk != null ? Border.all(color: linkInk.withValues(alpha: 0.35), width: 0.8) : null,
    ),
    child: Text(
      text,
      style: TextStyle(
        fontFamily: Orbita.mono,
        fontSize: (base.fontSize ?? 14) * .88,
        height: 1.25,
        color: linkInk ?? ink.codeFg,
        decoration: linkInk != null ? TextDecoration.underline : null,
        decorationColor: linkInk?.withValues(alpha: 0.65),
      ),
    ),
  );
  Offset? down;
  return WidgetSpan(
    alignment: PlaceholderAlignment.baseline,
    baseline: TextBaseline.alphabetic,
    child: onTap == null
        ? chip
        : MouseRegion(
            cursor: SystemMouseCursors.click,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTapDown: (TapDownDetails d) {
                down = d.globalPosition;
              },
              onTap: () => onTap(down),
              child: chip,
            ),
          ),
  );
}

WidgetSpan _mathChip(String text, TextStyle base, MdInk ink) => WidgetSpan(
      alignment: PlaceholderAlignment.baseline,
      baseline: TextBaseline.alphabetic,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
        decoration: BoxDecoration(
          color: ink.codeBg,
          borderRadius: BorderRadius.circular(5),
          border: Border.all(color: ink.link.withValues(alpha: 0.25)),
        ),
        child: Text(
          text,
          style: TextStyle(
            fontFamily: Orbita.serif,
            fontFamilyFallback: Orbita.serifFallback,
            fontStyle: FontStyle.italic,
            fontSize: (base.fontSize ?? 14) * .96,
            height: 1.25,
            color: base.color ?? Orbita.text,
          ),
        ),
      ),
    );

/// Stateful rich text widget that memoizes `InlineSpan`s and properly disposes
/// every `TapGestureRecognizer` on rebuild and widget disposal (zero memory leaks).
class _RichMdText extends StatefulWidget {
  const _RichMdText(this.text, {required this.style, required this.ink, this.textAlign});
  final String text;
  final TextStyle style;
  final MdInk ink;
  final TextAlign? textAlign;

  @override
  State<_RichMdText> createState() => _RichMdTextState();
}

class _RichMdTextState extends State<_RichMdText> {
  final List<GestureRecognizer> _recs = <GestureRecognizer>[];
  late List<InlineSpan> _spans;

  /// Asked when a link is tapped: the spans are built once and kept.
  MarkdownLinkHandler _links() => mounted ? MarkdownLinkScope.of(context) : MarkdownLinkHandler.clipboard;

  void _rebuild() {
    for (final GestureRecognizer r in _recs) {
      r.dispose();
    }
    _recs.clear();
    _spans = inlineSpans(widget.text, widget.style, widget.ink, disposables: _recs, links: _links);
  }

  @override
  void initState() {
    super.initState();
    _rebuild();
  }

  @override
  void didUpdateWidget(_RichMdText old) {
    super.didUpdateWidget(old);
    if (old.text != widget.text || old.style != widget.style || old.ink != widget.ink) {
      _rebuild();
    }
  }

  @override
  void dispose() {
    for (final GestureRecognizer r in _recs) {
      r.dispose();
    }
    _recs.clear();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Text.rich(
      TextSpan(style: widget.style, children: _spans),
      textAlign: widget.textAlign,
    );
  }
}

/// Renders parsed [MdBlock]s using the active [ChatMarkdownStyle] (1D Lectura default).
class MarkdownView extends StatelessWidget {
  const MarkdownView(
    this.blocks, {
    super.key,
    this.fontSize,
    this.lineHeight,
    this.me = false,
    this.style,
  });
  final List<MdBlock> blocks;
  final double? fontSize;
  final double? lineHeight;
  final bool me;
  final ChatMarkdownStyle? style;

  @override
  Widget build(BuildContext context) {
    final DesktopPalette? pal = _mdPal(context);
    final ChatMarkdownStyle s = style ?? StylePrefs.instance.chatStyle.value;
    final Color textCol = pal?.text ?? Orbita.text;
    final Color onBrand = pal?.onBrand ?? Colors.white;
    final bool onBrandSurface = me && (s == ChatMarkdownStyle.tarjetas || s == ChatMarkdownStyle.documento);
    final TextStyle base = TextStyle(
      fontFamily: me ? (s == ChatMarkdownStyle.terminal ? Orbita.mono : Orbita.sans) : s.fontFamily,
      fontFamilyFallback: me ? null : s.fontFamilyFallback,
      fontSize: fontSize ?? s.fontSize,
      height: lineHeight ?? s.lineHeight,
      // In `Lectura` the prompt sits on its «TÚ» surface in the text colour,
      // the same on its way and delivered.
      color: onBrandSurface ? onBrand : textCol,
    );
    final MdInk ink = onBrandSurface ? MdInk.meFor(pal) : MdInk.aiFor(pal);
    return _blockColumn(context, blocks, base, ink, gap: me ? 8 : s.blockGap, me: me, style: s);
  }
}

const List<double> _headingSize = <double>[21, 18.5, 16, 15, 14.2, 13.4];

double _numberWidth(int chars, double fontSize) => (chars * fontSize * .62 + 12).clamp(26, 56);

Widget _blockColumn(
  BuildContext context,
  List<MdBlock> blocks,
  TextStyle base,
  MdInk ink, {
  double gap = 10,
  bool me = false,
  required ChatMarkdownStyle style,
}) {
  final List<Widget> children = <Widget>[];
  int i = 0;
  while (i < blocks.length) {
    if (children.isNotEmpty) children.add(SizedBox(height: gap));
    final MdBlock b = blocks[i];
    if (b is MdListItem) {
      // Group consecutive list items into a distinct list block with visible Copy/MD buttons!
      final List<MdListItem> group = <MdListItem>[];
      while (i < blocks.length && blocks[i] is MdListItem) {
        group.add(blocks[i] as MdListItem);
        i++;
      }
      children.add(_ListBlockView(items: group, base: base, ink: ink, showCopy: !me, style: style));
      continue;
    }
    children.add(_block(context, b, base, ink, me: me, style: style));
    i++;
  }
  return Column(crossAxisAlignment: CrossAxisAlignment.stretch, mainAxisSize: MainAxisSize.min, children: children);
}

Widget _block(
  BuildContext context,
  MdBlock b,
  TextStyle base,
  MdInk ink, {
  bool me = false,
  required ChatMarkdownStyle style,
}) {
  final DesktopPalette? pal = _mdPal(context);
  final Color brand = pal?.brand ?? Orbita.brand;
  final Color dim = pal?.dim ?? Orbita.dim;
  final Color line = pal?.line ?? Orbita.line;
  switch (b) {
    case MdParagraph(:final String text, :final int heading):
      if (heading == 0) {
        return _withMedia(b, text, _RichMdText(text, style: base, ink: ink));
      }
      final bool isTerminal = style == ChatMarkdownStyle.terminal;
      final bool isDenso = style == ChatMarkdownStyle.denso;
      final double sz = isTerminal
          ? 14.5
          : (isDenso ? (_headingSize[heading - 1] * 0.86) : _headingSize[heading - 1]);
      final TextStyle hs = base.copyWith(
        fontFamily: isTerminal ? Orbita.mono : Orbita.sans,
        fontSize: sz,
        fontWeight: FontWeight.w700,
        height: 1.3,
        letterSpacing: isTerminal ? 0.5 : -0.2,
        color: isTerminal ? brand : (heading == 6 ? dim : base.color),
      );
      final Widget title = _RichMdText(isTerminal ? text.toUpperCase() : text, style: hs, ink: ink);
      return Container(
        padding: EdgeInsets.only(top: isDenso ? 4 : 6, bottom: (style == ChatMarkdownStyle.documento && heading == 2) ? 6 : 0),
        decoration: (style == ChatMarkdownStyle.documento && heading == 2)
            ? BoxDecoration(border: Border(bottom: BorderSide(color: line)))
            : null,
        child: title,
      );
    case MdListItem():
      return _ListBlockView(items: <MdListItem>[b], base: base, ink: ink, showCopy: !me, style: style);
    case MdQuote():
      if (b.alert != null) return _Alert(quote: b, base: base, ink: ink, showCopy: !me, style: style);
      return _QuoteView(quote: b, base: base, ink: ink, showCopy: !me, style: style);
    case MdCode():
      final bool lineNums = style == ChatMarkdownStyle.tarjetas || style == ChatMarkdownStyle.denso;
      if (b.lang == 'mermaid') {
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            MermaidCard(b.code),
            const SizedBox(height: 8),
            CodeBlockView(code: b.code, lang: b.lang, rawMarkdown: b.markdownSource, showLineNumbers: lineNums),
          ],
        );
      }
      return CodeBlockView(code: b.code, lang: b.lang, rawMarkdown: b.markdownSource, showLineNumbers: lineNums);
    case MdTable():
      return _TableView(
        b,
        base,
        ink,
        showCopy: !me,
        zebra: style == ChatMarkdownStyle.tarjetas,
        compact: style == ChatMarkdownStyle.denso,
      );
    case MdMath(:final String tex):
      return _MathBlockView(mathBlock: b, tex: tex, showCopy: !me);
    case MdRule():
      return Container(height: 1, color: line);
  }
}

/// Distinct top-level list block with visible `Copiar` + `MD` buttons + nested block support
/// + real strikethrough on completed task items.
class _ListBlockView extends StatelessWidget {
  const _ListBlockView({
    required this.items,
    required this.base,
    required this.ink,
    required this.showCopy,
    required this.style,
  });

  final List<MdListItem> items;
  final TextStyle base;
  final MdInk ink;
  final bool showCopy;
  final ChatMarkdownStyle style;

  @override
  Widget build(BuildContext context) {
    final DesktopPalette? pal = _mdPal(context);
    final Color panel = pal?.panel ?? Orbita.panel;
    final Color panel2 = pal?.panel2 ?? Orbita.panel2;
    final Color line = pal?.line ?? Orbita.line;
    final Color dim = pal?.dim ?? Orbita.dim;
    final Map<int, int> widest = <int, int>{};
    for (final MdListItem l in items) {
      if (l.marker != '•' && l.marker.length > (widest[l.indent] ?? 0)) {
        widest[l.indent] = l.marker.length;
      }
    }
    final bool ordered = items.isNotEmpty && items.first.marker != '•';
    final String title = '${ordered ? 'Lista numerada' : 'Lista'} · ${items.length}';

    final Widget rows = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        for (final (int idx, MdListItem item) in items.indexed) ...<Widget>[
          if (idx > 0) SizedBox(height: style == ChatMarkdownStyle.denso ? 4 : 6),
          _buildItem(context, item, widest[item.indent] ?? 0, dim),
        ],
      ],
    );

    if (!showCopy) return rows;

    return Container(
      decoration: BoxDecoration(
        color: pal?.isLight == true ? panel : panel.withValues(alpha: 0.35),
        border: Border.all(color: line.withValues(alpha: 0.8)),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Container(
            padding: const EdgeInsets.fromLTRB(10, 4, 6, 4),
            decoration: BoxDecoration(
              color: pal?.isLight == true ? panel2 : panel2.withValues(alpha: 0.6),
              borderRadius: const BorderRadius.vertical(top: Radius.circular(9)),
              border: Border(bottom: BorderSide(color: line)),
            ),
            child: Row(
              children: <Widget>[
                Expanded(
                  child: Text(
                    title,
                    style: TextStyle(fontFamily: Orbita.sans, fontSize: 11, fontWeight: FontWeight.w600, color: dim),
                  ),
                ),
                BlockCopyActions(
                  kind: 'list',
                  plainText: () => markdownPlain(items),
                  markdownText: () => _listItemsToMarkdown(items),
                ),
              ],
            ),
          ),
          Padding(
            padding: EdgeInsets.fromLTRB(8, style == ChatMarkdownStyle.denso ? 6 : 8, 10, style == ChatMarkdownStyle.denso ? 6 : 8),
            child: rows,
          ),
        ],
      ),
    );
  }

  Widget _buildItem(BuildContext context, MdListItem item, int numberChars, Color dim) {
    final bool bullet = item.marker == '•';
    final bool done = item.checked == true;
    final TextStyle itemStyle = done
        ? base.copyWith(color: dim, decoration: TextDecoration.lineThrough, decorationColor: dim)
        : base;
    final Widget mark = item.checked != null
        ? Padding(
            padding: EdgeInsets.only(top: ((base.fontSize ?? 14) * (base.height ?? 1.5) - 17) / 2),
            child: _CheckBox(checked: item.checked!),
          )
        : bullet
            ? SizedBox(
                height: (base.fontSize ?? 14) * (base.height ?? 1.5),
                child: Center(
                  child: Container(
                    width: 6,
                    height: 6,
                    decoration: BoxDecoration(color: ink.marker, shape: BoxShape.circle),
                  ),
                ),
              )
            : Text(
                item.marker,
                style: base.copyWith(fontFamily: Orbita.sans, color: ink.marker),
                textAlign: TextAlign.right,
                maxLines: 1,
                softWrap: false,
              );
    return Padding(
      padding: EdgeInsets.only(left: item.indent * 20.0),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          SizedBox(
            width: item.checked != null || bullet ? 24 : _numberWidth(numberChars, base.fontSize ?? 14),
            child: Align(
              alignment: Alignment.topRight,
              child: Padding(padding: const EdgeInsets.only(right: 8), child: mark),
            ),
          ),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                if (item.text.isNotEmpty) _withMedia(item, item.text, _RichMdText(item.text, style: itemStyle, ink: ink)),
                if (item.children.isNotEmpty) ...<Widget>[
                  const SizedBox(height: 6),
                  _blockColumn(context, item.children, base, ink, gap: 6, style: style),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _MathBlockView extends StatelessWidget {
  const _MathBlockView({required this.mathBlock, required this.tex, required this.showCopy});
  final MdMath mathBlock;
  final String tex;
  final bool showCopy;

  @override
  Widget build(BuildContext context) {
    final DesktopPalette? pal = _mdPal(context);
    final Color bg = pal?.isLight == true ? pal!.panel : (pal?.panel2 ?? Orbita.panel2);
    final Color line = pal?.line ?? Orbita.line;
    final Color dim = pal?.dim ?? Orbita.dim;
    final Color textCol = pal?.text ?? Orbita.text;
    return Container(
      decoration: BoxDecoration(
        color: bg,
        border: Border.all(color: line),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          if (showCopy)
            Container(
              padding: const EdgeInsets.fromLTRB(10, 4, 6, 4),
              decoration: BoxDecoration(border: Border(bottom: BorderSide(color: line))),
              child: Row(
                children: <Widget>[
                  Expanded(
                    child: Text('Fórmula', style: TextStyle(fontFamily: Orbita.mono, fontSize: 11, fontWeight: FontWeight.w600, color: dim)),
                  ),
                  BlockCopyActions(
                    kind: 'math',
                    plainText: () => formatMathText(tex),
                    markdownText: () => mathBlock.markdownSource,
                  ),
                ],
              ),
            ),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
            child: Text(
              formatMathText(tex),
              style: TextStyle(
                fontFamily: Orbita.serif,
                fontFamilyFallback: Orbita.serifFallback,
                fontStyle: FontStyle.italic,
                fontSize: 16.5,
                color: textCol,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Subtle per-block «Copiar» (clean plain/rendered text) and «MD» (raw Markdown)
/// buttons shared by blockquotes, code blocks, tables, lists, and math blocks.
class BlockCopyActions extends StatefulWidget {
  const BlockCopyActions({
    super.key,
    required this.plainText,
    required this.markdownText,
    this.kind = 'block',
  });

  final String Function() plainText;
  final String Function() markdownText;
  final String kind;

  @override
  State<BlockCopyActions> createState() => _BlockCopyActionsState();
}

class _BlockCopyActionsState extends State<BlockCopyActions> {
  String? _copied; // 'plain' | 'md'
  Timer? _timer;

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _copy({required bool markdown}) async {
    final String value = markdown ? widget.markdownText() : widget.plainText();
    await Clipboard.setData(ClipboardData(text: value));
    if (!mounted) return;
    final String msg = markdown ? 'MD copiado' : 'Copiado';
    setState(() => _copied = markdown ? 'md' : 'plain');
    _timer?.cancel();
    _timer = Timer(const Duration(milliseconds: 1600), () {
      if (mounted) setState(() => _copied = null);
    });
    ScaffoldMessenger.maybeOf(context)
      ?..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(
        content: Text(msg),
        duration: const Duration(milliseconds: 1400),
      ));
  }

  Widget _btn(
    BuildContext context, {
    required Key key,
    required String label,
    required IconData icon,
    required bool active,
    required String tooltip,
    required VoidCallback onTap,
  }) {
    final DesktopPalette? pal = _mdPal(context);
    final Color done = pal?.done ?? Orbita.done;
    final Color dim = pal?.dim ?? Orbita.dim;
    final Color bg = pal?.isLight == true ? pal!.panel : (pal?.bg ?? Orbita.bg).withValues(alpha: 0.55);
    final Color line2 = pal?.line2 ?? Orbita.line2;
    final Color ink = active ? done : dim;
    return Tooltip(
      message: tooltip,
      child: GestureDetector(
        key: key,
        onTap: onTap,
        behavior: HitTestBehavior.opaque,
        child: Container(
          constraints: const BoxConstraints(minHeight: 28),
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
          decoration: BoxDecoration(
            color: active ? done.withValues(alpha: 0.14) : bg,
            border: Border.all(color: active ? done.withValues(alpha: 0.55) : line2),
            borderRadius: BorderRadius.circular(6),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Icon(active ? Icons.check_rounded : icon, size: 13, color: ink),
              const SizedBox(width: 4),
              Text(
                label,
                style: TextStyle(
                  fontFamily: Orbita.sans,
                  fontSize: 11,
                  fontWeight: FontWeight.w600,
                  color: ink,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return SelectionContainer.disabled(
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          _btn(
            context,
            key: ValueKey<String>('copy-plain-${widget.kind}'),
            label: _copied == 'plain' ? 'Copiado' : 'Copiar',
            icon: Icons.content_copy_rounded,
            active: _copied == 'plain',
            tooltip: 'Copiar texto limpio',
            onTap: () => unawaited(_copy(markdown: false)),
          ),
          const SizedBox(width: 5),
          _btn(
            context,
            key: ValueKey<String>('copy-md-${widget.kind}'),
            label: _copied == 'md' ? 'MD listo' : 'MD',
            icon: Icons.code_rounded,
            active: _copied == 'md',
            tooltip: 'Copiar como Markdown',
            onTap: () => unawaited(_copy(markdown: true)),
          ),
        ],
      ),
    );
  }
}

class _QuoteView extends StatelessWidget {
  const _QuoteView({
    required this.quote,
    required this.base,
    required this.ink,
    required this.showCopy,
    required this.style,
  });
  final MdQuote quote;
  final TextStyle base;
  final MdInk ink;
  final bool showCopy;
  final ChatMarkdownStyle style;

  @override
  Widget build(BuildContext context) {
    final DesktopPalette? pal = _mdPal(context);
    final Color dim = pal?.dim ?? Orbita.dim;
    final Color faint = pal?.faint ?? Orbita.faint;
    final Color brand = pal?.brand ?? Orbita.brand;
    final Color panel2 = pal?.panel2 ?? Orbita.panel2;
    final TextStyle qStyle = base.copyWith(
      color: dim,
      fontStyle: style == ChatMarkdownStyle.lectura || style == ChatMarkdownStyle.tarjetas ? FontStyle.italic : FontStyle.normal,
    );
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 8, 10, 10),
      decoration: BoxDecoration(
        color: pal?.isLight == true ? pal!.panel : panel2.withValues(alpha: 0.45),
        borderRadius: const BorderRadius.only(topRight: Radius.circular(10), bottomRight: Radius.circular(10)),
        border: Border(left: BorderSide(color: brand, width: 3)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          if (showCopy)
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: Row(
                children: <Widget>[
                  Expanded(
                    child: Text(
                      'Cita',
                      style: TextStyle(fontFamily: Orbita.sans, fontSize: 11, fontWeight: FontWeight.w600, color: faint),
                    ),
                  ),
                  BlockCopyActions(
                    kind: 'quote',
                    plainText: () => quote.plainText,
                    markdownText: () => quote.markdownSource,
                  ),
                ],
              ),
            ),
          _blockColumn(context, quote.blocks, qStyle, ink, gap: 6, style: style),
        ],
      ),
    );
  }
}

class _CheckBox extends StatelessWidget {
  const _CheckBox({required this.checked});
  final bool checked;

  @override
  Widget build(BuildContext context) {
    final DesktopPalette? pal = _mdPal(context);
    final Color brand = pal?.brand ?? Orbita.brand;
    final Color onBrand = pal?.onBrand ?? Orbita.onBrand;
    final Color line2 = pal?.line2 ?? Orbita.line2;
    return Container(
      width: 17,
      height: 17,
      decoration: BoxDecoration(
        color: checked ? brand : Colors.transparent,
        border: Border.all(color: checked ? brand : line2, width: 1.5),
        borderRadius: BorderRadius.circular(4),
      ),
      child: checked ? Icon(Icons.check_rounded, size: 13, color: onBrand) : null,
    );
  }
}

String _alertTitle(String kind) => switch (kind) {
      'tip' => 'Consejo',
      'important' => 'Importante',
      'warning' => 'Advertencia',
      'caution' => 'Precaución',
      _ => 'Nota',
    };

IconData _alertIcon(String kind) => switch (kind) {
      'tip' => Icons.lightbulb_outline_rounded,
      'important' => Icons.priority_high_rounded,
      'warning' => Icons.warning_amber_rounded,
      'caution' => Icons.report_outlined,
      _ => Icons.info_outline_rounded,
    };

Color _alertColor(String kind, DesktopPalette? pal) => switch (kind) {
      'tip' => pal?.done ?? Orbita.done,
      'important' => pal?.brand ?? Orbita.brand,
      'warning' => pal?.waiting ?? Orbita.waiting,
      'caution' => pal?.err ?? Orbita.err,
      _ => pal?.working ?? Orbita.working,
    };

class _Alert extends StatelessWidget {
  const _Alert({
    required this.quote,
    required this.base,
    required this.ink,
    required this.showCopy,
    required this.style,
  });
  final MdQuote quote;
  final TextStyle base;
  final MdInk ink;
  final bool showCopy;
  final ChatMarkdownStyle style;

  @override
  Widget build(BuildContext context) {
    final DesktopPalette? pal = _mdPal(context);
    final Color line = pal?.line ?? Orbita.line;
    final String kind = quote.alert ?? 'note';
    final Color bar = _alertColor(kind, pal);
    return Container(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(11),
        border: Border.all(color: line),
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(10),
        child: Container(
          padding: const EdgeInsets.fromLTRB(12, 9, 10, 11),
          decoration: BoxDecoration(
            color: bar.withValues(alpha: pal?.isLight == true ? 0.12 : 0.09),
            border: Border(left: BorderSide(color: bar, width: 4)),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Row(
                children: <Widget>[
                  Icon(_alertIcon(kind), size: 15, color: bar),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      _alertTitle(kind),
                      style: base.copyWith(fontFamily: Orbita.sans, fontWeight: FontWeight.w700, color: bar),
                    ),
                  ),
                  if (showCopy)
                    BlockCopyActions(
                      kind: 'quote',
                      plainText: () => quote.plainText,
                      markdownText: () => quote.markdownSource,
                    ),
                ],
              ),
              if (quote.blocks.isNotEmpty) ...<Widget>[
                const SizedBox(height: 6),
                _blockColumn(context, quote.blocks, base.copyWith(fontFamily: Orbita.sans), ink, gap: 6, style: style),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// Fenced code block: fixed header with language, Wrap toggle, Copiar & MD buttons,
/// optional line numbers (`tarjetas`/`denso`), and horizontally scrollable highlighted code.
class CodeBlockView extends StatefulWidget {
  const CodeBlockView({
    super.key,
    required this.code,
    this.lang = '',
    this.rawMarkdown = '',
    this.showLineNumbers = false,
  });
  final String code;
  final String lang;
  final String rawMarkdown;
  final bool showLineNumbers;

  @override
  State<CodeBlockView> createState() => _CodeBlockViewState();
}

class _CodeBlockViewState extends State<CodeBlockView> {
  bool _wrap = false;

  @override
  Widget build(BuildContext context) {
    final DesktopPalette? pal = _mdPal(context);
    final bool isLight = pal?.isLight == true;
    final Color codeBg = codeBlockSurface(pal);
    final Color headBg = pal?.panel2 ?? Orbita.panel2;
    final Color line = pal?.line ?? Orbita.line;
    final Color line2 = pal?.line2 ?? Orbita.line2;
    final Color textCol = pal?.text ?? Orbita.text;
    final Color dim = pal?.dim ?? Orbita.dim;
    final Color faint = pal?.faint ?? Orbita.faint;
    final Color brand = pal?.brand ?? Orbita.brand;

    final String label = widget.lang.isEmpty ? 'código' : widget.lang;
    final String mdSource =
        widget.rawMarkdown.isNotEmpty ? widget.rawMarkdown : '```${widget.lang}\n${widget.code}\n```';
    final TextStyle mono = TextStyle(fontFamily: Orbita.mono, fontSize: 13, height: 1.55, color: textCol);
    final List<InlineSpan> spans = codeSpans(widget.lang, widget.code, mono, light: isLight, palette: pal);
    final Widget codeWidget = widget.showLineNumbers
        ? _numberedCode(mono, faint, isLight, pal)
        : Text.rich(TextSpan(style: mono, children: spans), softWrap: _wrap);

    return Container(
      decoration: BoxDecoration(
        color: codeBg,
        border: Border.all(color: line),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Container(
            padding: const EdgeInsets.fromLTRB(12, 5, 6, 5),
            decoration: BoxDecoration(
              color: headBg,
              borderRadius: const BorderRadius.vertical(top: Radius.circular(9)),
              border: Border(bottom: BorderSide(color: line)),
            ),
            child: Row(
              children: <Widget>[
                Expanded(
                  child: Text(
                    label,
                    style: TextStyle(fontFamily: Orbita.mono, fontSize: 11.5, fontWeight: FontWeight.w600, color: dim),
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                SelectionContainer.disabled(
                  child: GestureDetector(
                    key: const ValueKey<String>('code-wrap-toggle'),
                    onTap: () => setState(() => _wrap = !_wrap),
                    behavior: HitTestBehavior.opaque,
                    child: Container(
                      constraints: const BoxConstraints(minHeight: 28),
                      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 4),
                      margin: const EdgeInsets.only(right: 5),
                      decoration: BoxDecoration(
                        color: _wrap ? brand.withValues(alpha: 0.2) : codeBg.withValues(alpha: isLight ? 1.0 : 0.55),
                        border: Border.all(color: _wrap ? brand : line2),
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: Text(
                        'Wrap',
                        style: TextStyle(
                          fontFamily: Orbita.mono,
                          fontSize: 10.5,
                          fontWeight: FontWeight.w600,
                          color: _wrap ? brand : dim,
                        ),
                      ),
                    ),
                  ),
                ),
                BlockCopyActions(
                  kind: 'code',
                  plainText: () => widget.code,
                  markdownText: () => mdSource,
                ),
              ],
            ),
          ),
          if (_wrap)
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 10, 12, 11),
              child: codeWidget,
            )
          else
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.fromLTRB(12, 10, 12, 11),
              child: codeWidget,
            ),
        ],
      ),
    );
  }

  Widget _numberedCode(TextStyle mono, Color faint, bool isLight, DesktopPalette? pal) {
    final List<String> lines = widget.code.split('\n');
    final int digits = lines.length.toString().length;
    final double gutterW = (digits * 8.5 + 14).clamp(24, 52);
    final List<List<InlineSpan>> perLine = <List<InlineSpan>>[<InlineSpan>[]];
    if (widget.code.length > kHighlightLimit) {
      for (final (int idx, String l) in lines.indexed) {
        if (idx > 0) perLine.add(<InlineSpan>[]);
        perLine.last.add(TextSpan(text: l, style: mono));
      }
    } else {
      for (final (Tok kind, String piece) in codeTokens(widget.lang, widget.code)) {
        final TextStyle st = codeTokenStyle(kind, mono, light: isLight, palette: pal);
        final List<String> parts = piece.split('\n');
        for (int p = 0; p < parts.length; p++) {
          if (p > 0) perLine.add(<InlineSpan>[]);
          if (parts[p].isNotEmpty) perLine.last.add(TextSpan(text: parts[p], style: st));
        }
      }
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        for (int i = 0; i < perLine.length; i++)
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: _wrap ? MainAxisSize.max : MainAxisSize.min,
            children: <Widget>[
              SelectionContainer.disabled(
                child: SizedBox(
                  width: gutterW,
                  child: Padding(
                    padding: const EdgeInsets.only(right: 10),
                    child: Text(
                      '${i + 1}',
                      textAlign: TextAlign.right,
                      style: mono.copyWith(color: faint),
                    ),
                  ),
                ),
              ),
              if (_wrap)
                Expanded(child: Text.rich(TextSpan(style: mono, children: perLine[i]), softWrap: true))
              else
                Text.rich(TextSpan(style: mono, children: perLine[i]), softWrap: false),
            ],
          ),
      ],
    );
  }
}

/// Pipe table with fixed header (Copiar + MD never disappear on horizontal scroll),
/// bounded O(R*C) column widths (no `IntrinsicColumnWidth` jank!), and zebra stripes in `tarjetas`.
class _TableView extends StatelessWidget {
  const _TableView(
    this.table,
    this.base,
    this.ink, {
    this.showCopy = true,
    this.zebra = false,
    this.compact = false,
  });
  final MdTable table;
  final TextStyle base;
  final MdInk ink;
  final bool showCopy;
  final bool zebra;
  final bool compact;

  Map<int, TableColumnWidth> _columnWidths(double availableWidth) {
    final int cols = table.header.length;
    if (cols == 0) return const <int, TableColumnWidth>{};
    final List<int> maxChars = List<int>.filled(cols, 6);
    for (int c = 0; c < cols; c++) {
      maxChars[c] = math.max(maxChars[c], inlinePlain(table.header[c]).length);
    }
    for (final List<String> r in table.rows) {
      for (int c = 0; c < cols && c < r.length; c++) {
        final String longestLine = inlinePlain(r[c]).split('\n').fold<String>('', (String a, String b) => b.length > a.length ? b : a);
        maxChars[c] = math.max(maxChars[c], longestLine.length);
      }
    }
    final List<double> widths = <double>[
      for (int c = 0; c < cols; c++) (maxChars[c] * 8.2 + 28).clamp(88.0, 240.0),
    ];
    final double sum = widths.fold<double>(0, (double a, double b) => a + b);
    if (sum < availableWidth && availableWidth.isFinite && availableWidth > 0) {
      final double scale = availableWidth / sum;
      for (int c = 0; c < cols; c++) {
        widths[c] = widths[c] * scale;
      }
    }
    return <int, TableColumnWidth>{
      for (int c = 0; c < cols; c++) c: FixedColumnWidth(widths[c]),
    };
  }

  @override
  Widget build(BuildContext context) {
    final DesktopPalette? pal = _mdPal(context);
    final bool isLight = pal?.isLight == true;
    final Color tableBg = isLight ? pal!.panel : (pal?.bg ?? Orbita.bg);
    final Color headBarBg = pal?.panel2 ?? Orbita.panel2;
    final Color theadBg = isLight ? pal!.panel2.withValues(alpha: 0.7) : (pal?.panel ?? Orbita.panel);
    final Color line = pal?.line ?? Orbita.line;
    final Color dim = pal?.dim ?? Orbita.dim;
    final TextStyle cellStyle = base.copyWith(fontFamily: Orbita.sans, fontSize: compact ? 12.5 : 13.5, height: 1.4);
    final TextStyle headStyle = cellStyle.copyWith(fontWeight: FontWeight.w700);
    final EdgeInsets cellPad = compact ? const EdgeInsets.symmetric(horizontal: 8, vertical: 6) : const EdgeInsets.symmetric(horizontal: 11, vertical: 8);
    final String rowLabel = table.rows.length == 1 ? 'Tabla · 1 fila' : 'Tabla · ${table.rows.length} filas';

    Widget cell(String text, int col, TextStyle style) {
      final MdAlign align = col < table.align.length ? table.align[col] : MdAlign.left;
      final TextAlign ta = switch (align) {
        MdAlign.center => TextAlign.center,
        MdAlign.right => TextAlign.right,
        MdAlign.left => TextAlign.left,
      };
      return Padding(
        padding: cellPad,
        child: Align(
          alignment: switch (align) {
            MdAlign.center => Alignment.topCenter,
            MdAlign.right => Alignment.topRight,
            MdAlign.left => Alignment.topLeft,
          },
          child: _RichMdText(text, style: style, ink: ink, textAlign: ta),
        ),
      );
    }

    return Container(
      decoration: BoxDecoration(
        color: tableBg,
        border: Border.all(color: line),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          if (showCopy)
            Container(
              padding: const EdgeInsets.fromLTRB(12, 5, 6, 5),
              decoration: BoxDecoration(
                color: headBarBg,
                borderRadius: const BorderRadius.vertical(top: Radius.circular(9)),
                border: Border(bottom: BorderSide(color: line)),
              ),
              child: Row(
                children: <Widget>[
                  Expanded(
                    child: Text(
                      rowLabel,
                      style: TextStyle(fontFamily: Orbita.sans, fontSize: 11.5, fontWeight: FontWeight.w600, color: dim),
                    ),
                  ),
                  BlockCopyActions(
                    kind: 'table',
                    plainText: () => table.plainText,
                    markdownText: () => table.markdownSource,
                  ),
                ],
              ),
            ),
          ClipRRect(
            borderRadius: BorderRadius.vertical(
              top: showCopy ? Radius.zero : const Radius.circular(9),
              bottom: const Radius.circular(9),
            ),
            child: LayoutBuilder(
              builder: (_, BoxConstraints box) => SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Table(
                  columnWidths: _columnWidths(box.maxWidth),
                  border: TableBorder(
                    horizontalInside: BorderSide(color: line),
                    verticalInside: BorderSide(color: line),
                  ),
                  children: <TableRow>[
                    TableRow(
                      decoration: BoxDecoration(color: theadBg),
                      children: <Widget>[
                        for (int c = 0; c < table.header.length; c++) cell(table.header[c], c, headStyle),
                      ],
                    ),
                    for (final (int rIdx, List<String> r) in table.rows.indexed)
                      TableRow(
                        decoration: (zebra && rIdx.isOdd) ? BoxDecoration(color: headBarBg.withValues(alpha: 0.55)) : null,
                        children: <Widget>[
                          for (int c = 0; c < table.header.length; c++) cell(c < r.length ? r[c] : '', c, cellStyle),
                        ],
                      ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
