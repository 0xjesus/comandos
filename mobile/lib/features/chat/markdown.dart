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
import 'latex_math.dart';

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

  String get csvText {
    String esc(String cell) {
      final String p = inlinePlain(cell);
      if (p.contains(',') || p.contains('"') || p.contains('\n')) {
        return '"${p.replaceAll('"', '""')}"';
      }
      return p;
    }
    return <List<String>>[header, ...rows].map((List<String> r) => r.map(esc).join(',')).join('\n');
  }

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

/// Collapsible `<details><summary>...</summary>...</details>` block.
class MdDetails extends MdBlock {
  const MdDetails({
    required this.summary,
    required this.blocks,
    this.initiallyOpen = false,
    this.rawMarkdown = '',
  });
  final String summary;
  final List<MdBlock> blocks;
  final bool initiallyOpen;
  final String rawMarkdown;

  String get plainText => <String>[
        if (summary.isNotEmpty) inlinePlain(summary),
        markdownPlain(blocks),
      ].where((String s) => s.isNotEmpty).join('\n');

  String get markdownSource => rawMarkdown.isNotEmpty
      ? rawMarkdown
      : '<details${initiallyOpen ? ' open' : ''}>\n<summary>$summary</summary>\n\n${_blocksToMarkdown(blocks)}\n</details>';
}

/// Language of a fence info string: «rust» from «Rust title="x"» (<=24 chars).
final RegExp _langSplitRe = RegExp(r'\s+');
final RegExp _langBraceRe = RegExp(r'[{}.]');
final RegExp _langCleanRe = RegExp(r'[^A-Za-z0-9_+#-]');

String codeLang(String info) {
  String first = info.split(_langSplitRe).first.split(',').first;
  first = first.replaceAll(_langBraceRe, '');
  final String clean = first.replaceAll(_langCleanRe, '').toLowerCase();
  return clean.length > 24 ? clean.substring(0, 24) : clean;
}

final RegExp _alertRe = RegExp(r'^\[!(NOTE|TIP|IMPORTANT|WARNING|CAUTION)\]\s*', caseSensitive: false);
final RegExp _footnoteDefRe = RegExp(r'^\[\^([^\]]+)\]:\s*(.*)$');
final RegExp _displayMathBlockRe = RegExp(r'^\s*\$\$\s*$');
final RegExp _singleLineMathRe = RegExp(r'^\s*\$\$(.+?)\$\$\s*$');
final RegExp _bracketMathOpenRe = RegExp(r'^\s*\\\[\s*$');
final RegExp _bracketMathCloseRe = RegExp(r'^\s*\\\]\s*$');
final RegExp _singleLineBracketMathRe = RegExp(r'^\s*\\\[(.+?)\\\]\s*$');
final RegExp _inlineParenMathRe = RegExp(r'\\\(([^\n]+?)\\\)');
final RegExp _refLinkDefRe = RegExp(r'^\s{0,3}\[[^\]]+\]:\s+\S', multiLine: true);
final RegExp _imgStripRe = RegExp(r'!\[[^\]]*\]\([^)\s]+\)');
final RegExp _fenceLineRe = RegExp(r'^\s{0,3}(```+|~~~+)');
final RegExp _backticksRe = RegExp(r'`+');
final RegExp _alertClassRe = RegExp(r'markdown-alert-(note|tip|important|warning|caution)');
final RegExp _detailsOpenRe = RegExp(r'^\s*<details(\s+open)?\s*>\s*$', caseSensitive: false);
final RegExp _detailsCloseRe = RegExp(r'^\s*</details>\s*$', caseSensitive: false);
final RegExp _summaryTagRe = RegExp(r'^\s*<summary>(.*?)</summary>\s*$', caseSensitive: false);
final RegExp _extAlnumRe = RegExp(r'^[A-Za-z0-9]+$');
final RegExp _hashLinePrefixRe = RegExp(r'^[Ll]+');
final RegExp _hashLineRangeRe = RegExp(r'^[0-9L l-]+$');
final RegExp _hashLineStripRe = RegExp(r'[Ll ]');
final RegExp _colonLineRangeRe = RegExp(r'^(.+?):(\d+(?:[:\-]\d+)?)$');
final RegExp _diffHunkRe = RegExp(r'^@@\s+-(\d+)(?:,\d+)?\s+\+(\d+)(?:,\d+)?\s+@@');

/// Normalizes `\(...\)` inline LaTeX outside backtick code spans into `$...$`.
String _normalizeInlineParenMath(String line) {
  if (!line.contains(r'\(')) return line;
  final StringBuffer out = StringBuffer();
  int i = 0;
  bool inCode = false;
  while (i < line.length) {
    if (line[i] == '`') {
      inCode = !inCode;
      out.write('`');
      i++;
      continue;
    }
    if (!inCode && i + 1 < line.length && line[i] == r'\' && line[i + 1] == '(') {
      final Match? m = _inlineParenMathRe.matchAsPrefix(line, i);
      if (m != null) {
        final String inner = m.group(1)!.trim();
        if (inner.isNotEmpty) {
          out.write('\$$inner\$');
          i = m.end;
          continue;
        }
      }
    }
    out.write(line[i]);
    i++;
  }
  return out.toString();
}

String _preprocessSource(String raw, List<(String, String)> footnotes) {
  final List<String> lines = raw.replaceAll('\r\n', '\n').split('\n');
  final List<String> out = <String>[];
  bool inFence = false;
  String fenceMark = '';
  int i = 0;
  while (i < lines.length) {
    final String line = lines[i];
    final RegExpMatch? fm = _fenceLineRe.firstMatch(line);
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
      // Collect `<details><summary>...</summary>...</details>` blocks cleanly.
      final RegExpMatch? dm = _detailsOpenRe.firstMatch(line);
      if (dm != null) {
        final bool initiallyOpen = dm.group(1) != null;
        int depth = 1;
        final List<String> innerLines = <String>[];
        int j = i + 1;
        while (j < lines.length && depth > 0) {
          if (_detailsOpenRe.hasMatch(lines[j])) {
            depth++;
            innerLines.add(lines[j]);
          } else if (_detailsCloseRe.hasMatch(lines[j])) {
            depth--;
            if (depth > 0) innerLines.add(lines[j]);
          } else {
            innerLines.add(lines[j]);
          }
          j++;
        }
        if (depth == 0 || j >= lines.length) {
          // Soft auto-close unclosed `<details>` during live streaming so users
          // never see raw HTML flashing while tokens arrive.
          final bool streamingOpen = depth > 0;
          String summary = 'Detalles';
          int bodyStart = 0;
          while (bodyStart < innerLines.length && innerLines[bodyStart].trim().isEmpty) {
            bodyStart++;
          }
          if (bodyStart < innerLines.length) {
            final RegExpMatch? sm = _summaryTagRe.firstMatch(innerLines[bodyStart]);
            if (sm != null) {
              summary = sm.group(1)!.trim();
              bodyStart++;
            }
          }
          final String bodyText = innerLines.sublist(bodyStart).join('\n').trim();
          final String payload = '${(initiallyOpen || streamingOpen) ? '1' : '0'}|$summary\n$bodyText';
          final String fence = payload.contains('````') ? '`````' : (payload.contains('```') ? '````' : '```');
          out.add('$fence __cv_details__');
          out.add(payload);
          out.add(fence);
          i = j;
          continue;
        }
      }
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
      // Convert display math `$$ ... $$` and `\[ ... \]` into a fenced math block.
      final RegExpMatch? slm = _singleLineMathRe.firstMatch(line) ?? _singleLineBracketMathRe.firstMatch(line);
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
      if (_bracketMathOpenRe.hasMatch(line)) {
        final List<String> texLines = <String>[];
        i++;
        while (i < lines.length && !_bracketMathCloseRe.hasMatch(lines[i])) {
          texLines.add(lines[i]);
          i++;
        }
        if (i < lines.length) i++;
        out.add('```__cv_math__');
        out.addAll(texLines);
        out.add('```');
        continue;
      }
      out.add(_normalizeInlineParenMath(line));
      i++;
      continue;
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

/// Re-escapes literal markdown control markers (`*`, `~`, `` ` ``, `\`) in plain
/// AST text nodes so CommonMark backslash escapes like `\*foo\*` survive intact
/// instead of being re-formatted as emphasis by `_inline`.
String _escapeLiteralInline(String s) {
  if (!s.contains(r'\') && !s.contains('*') && !s.contains('~') && !s.contains('`')) {
    return s;
  }
  final StringBuffer out = StringBuffer();
  for (int i = 0; i < s.length; i++) {
    final String ch = s[i];
    if (ch == r'\' || ch == '*' || ch == '~' || ch == '`') {
      out.write(r'\');
    }
    out.write(ch);
  }
  return out.toString();
}

/// Reconstructs inline markdown text from `package:markdown` AST inline nodes so
/// escapes (`\*`), reference links, `<br>`, emphasis, strike, inline code, images
/// and task markers are faithfully preserved for rich span rendering.
String _inlineNodesToMd(List<md.Node>? nodes) {
  if (nodes == null || nodes.isEmpty) return '';
  final StringBuffer out = StringBuffer();
  for (final md.Node n in nodes) {
    if (n is md.Text) {
      out.write(_escapeLiteralInline(_unescapeHtml(n.text)));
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
          final int ticks = _backticksRe.allMatches(c).fold<int>(0, (int m, RegExpMatch x) => math.max(m, x.group(0)!.length));
          final String f = '`' * (ticks + 1);
          final bool needsPad = c.startsWith('`') ||
              c.endsWith('`') ||
              (c.startsWith(' ') && c.endsWith(' ') && c.trim().isNotEmpty);
          final String pad = needsPad ? ' ' : '';
          out.write('$f$pad$c$pad$f');
        case 'kbd' || 'mark' || 'sub' || 'sup':
          out.write('<${n.tag}>${_inlineNodesToMd(n.children)}</${n.tag}>');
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
      case MdDetails():
        out.add(b.markdownSource);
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
      final RegExpMatch? am = _alertClassRe.firstMatch(cls);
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
      } else if (lang == '__cv_details__') {
        final int nl = code.indexOf('\n');
        final String head = nl < 0 ? code : code.substring(0, nl);
        final String body = nl < 0 ? '' : code.substring(nl + 1);
        final bool initiallyOpen = head.startsWith('1|');
        final String summary = head.length > 2 ? head.substring(2).trim() : 'Detalles';
        out.add(MdDetails(
          summary: summary.isEmpty ? 'Detalles' : summary,
          blocks: parseMarkdown(body),
          initiallyOpen: initiallyOpen,
        ));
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

/// Snapshot of settled prefix markdown chunks for O(tail) streaming reparses.
class IncrementalMdCache {
  const IncrementalMdCache({
    required this.raw,
    required this.settledEnd,
    required this.settledBlocks,
    required this.blocks,
  });

  final String raw;
  final int settledEnd;
  final List<MdBlock> settledBlocks;
  final List<MdBlock> blocks;
}

/// Finds the byte offset of the last safe top-level blank-line boundary where
/// all preceding blocks (fences, `$$`, `\[`, `<details>`) are completely closed.
int _lastSafeBlockBoundary(String raw) {
  final List<String> lines = raw.split('\n');
  bool inFence = false;
  String fenceMark = '';
  bool inMath = false;
  bool inBracketMath = false;
  int detailsDepth = 0;
  int offset = 0;
  int lastSafe = 0;

  for (int i = 0; i < lines.length; i++) {
    final String line = lines[i];
    final int nextOffset = offset + line.length + (i < lines.length - 1 ? 1 : 0);
    final RegExpMatch? fm = _fenceLineRe.firstMatch(line);
    if (fm != null && !inMath && !inBracketMath) {
      final String m = fm.group(1)!;
      if (!inFence) {
        inFence = true;
        fenceMark = m[0] * m.length;
      } else if (m[0] == fenceMark[0] && m.length >= fenceMark.length) {
        inFence = false;
        fenceMark = '';
      }
    } else if (!inFence) {
      if (_displayMathBlockRe.hasMatch(line)) {
        inMath = !inMath;
      } else if (_bracketMathOpenRe.hasMatch(line)) {
        inBracketMath = true;
      } else if (inBracketMath && _bracketMathCloseRe.hasMatch(line)) {
        inBracketMath = false;
      } else if (_detailsOpenRe.hasMatch(line)) {
        detailsDepth++;
      } else if (detailsDepth > 0 && _detailsCloseRe.hasMatch(line)) {
        detailsDepth--;
      } else if (!inMath && !inBracketMath && detailsDepth == 0 && line.trim().isEmpty && i + 1 < lines.length) {
        // Keep a blank line only if the next line is not an indented continuation
        // (nested list item / blockquote continuation).
        final String next = lines[i + 1];
        if (!next.startsWith('  ') && !next.startsWith('\t') && !next.startsWith('>')) {
          lastSafe = nextOffset;
        }
      }
    }
    offset = nextOffset;
  }
  return lastSafe;
}

/// Incrementally parses streaming markdown by freezing already-settled prefix
/// blocks and reparsing only the live tail. Falls back to full parse when the
/// document contains footnotes or reference link definitions.
IncrementalMdCache parseMarkdownIncremental(String raw, {IncrementalMdCache? previous}) {
  if (previous != null && previous.raw == raw) return previous;
  final bool hasRefs = raw.contains('[^') || _refLinkDefRe.hasMatch(raw);
  if (hasRefs || raw.length < 240) {
    final List<MdBlock> all = parseMarkdown(raw);
    return IncrementalMdCache(raw: raw, settledEnd: 0, settledBlocks: const <MdBlock>[], blocks: all);
  }
  final String norm = raw.replaceAll('\r\n', '\n');
  final int safeEnd = _lastSafeBlockBoundary(norm);
  if (safeEnd <= 0) {
    final List<MdBlock> all = parseMarkdown(norm);
    return IncrementalMdCache(raw: raw, settledEnd: 0, settledBlocks: const <MdBlock>[], blocks: all);
  }
  List<MdBlock> settled;
  if (previous != null &&
      previous.settledEnd > 0 &&
      safeEnd >= previous.settledEnd &&
      norm.startsWith(previous.raw.replaceAll('\r\n', '\n').substring(0, previous.settledEnd))) {
    if (safeEnd == previous.settledEnd) {
      settled = previous.settledBlocks;
    } else {
      final String mid = norm.substring(previous.settledEnd, safeEnd);
      settled = <MdBlock>[...previous.settledBlocks, ...parseMarkdown(mid)];
    }
  } else {
    settled = parseMarkdown(norm.substring(0, safeEnd));
  }
  final String tail = norm.substring(safeEnd);
  final List<MdBlock> tailBlocks = tail.trim().isEmpty ? const <MdBlock>[] : parseMarkdown(tail);
  return IncrementalMdCache(
    raw: raw,
    settledEnd: safeEnd,
    settledBlocks: settled,
    blocks: <MdBlock>[...settled, ...tailBlocks],
  );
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
      case MdDetails():
        sep();
        out.write(b.plainText);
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
  return ext.length <= 10 && _extAlnumRe.hasMatch(ext);
}

(String, String) _splitPathLine(String raw) {
  final int hash = raw.indexOf('#');
  if (hash > 0) {
    final String frag = raw.substring(hash + 1).replaceFirst(_hashLinePrefixRe, '');
    if (frag.isNotEmpty && _hashLineRangeRe.hasMatch(frag)) {
      return (raw.substring(0, hash), frag.replaceAll(_hashLineStripRe, ''));
    }
  }
  final RegExpMatch? m = _colonLineRangeRe.firstMatch(raw);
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

/// Pretty-formats LaTeX math into clean Unicode plain text for the clipboard.
String formatMathText(String tex) => formatLatexPlain(tex);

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
  r'|(?<![\\0-9])\$(?!\s)(?!\d+(?:[.,]\d+)?(?:\s|$))([^\$\n]+?)(?<!\s)\$(?![0-9])' // 4: inline LaTeX math (skips "$10 to $20")
  r'|\*\*([^*\n]+?)\*\*|__([^_\n]+?)__' // 5,6: bold
  r'|~~([^~\n]+?)~~' // 7: strike
  r'|\*([^*\n]+?)\*|(?<![A-Za-z0-9_])_([^_\n]+?)_(?![A-Za-z0-9_])' // 8,9: italic
  r'|(!?)\[([^\]]*)\]\(([^)\s]+)\)' // 10,11,12: image or link
  r'|\[\^([^\]]+)\]' // 13: footnote ref
  r'|<((?:https?://|mailto:)[^>\s]+)>' // 14: autolink
  r'|(https?://[^\s<>`"]+)' // 15: bare URL
  r'|(file://[^\s<>`"]+)' // 16: bare file:// link
  r'|(?<![A-Za-z0-9_./:-])((?:/[A-Za-z0-9._-]+/[A-Za-z0-9._/\-]+\.[A-Za-z0-9]{1,10}|(?:[A-Za-z0-9._-]+/)+[A-Za-z0-9._-]+\.[A-Za-z0-9]{1,10}):\d+(?:[:\-]\d+)?|/(?:home|tmp|etc|var|usr|opt|srv)/[A-Za-z0-9._/\-]+(?::\d+(?:[:\-]\d+)?)?|~/[A-Za-z0-9._/\-]+(?::\d+(?:[:\-]\d+)?)?)' // 17: bare local path(:line)
  r'|<kbd>([^<\n]+)</kbd>' // 18: keyboard key cap
  r'|<mark>([^<\n]+)</mark>' // 19: highlighted text
  r'|<sup>([^<\n]+)</sup>' // 20: superscript
  r'|<sub>([^<\n]+)</sub>', // 21: subscript
  caseSensitive: false,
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
    } else if (m.group(18) != null) {
      out.write(m.group(18));
    } else if (m.group(19) != null) {
      out.write(m.group(19));
    } else if (m.group(20) != null) {
      out.write(m.group(20));
    } else if (m.group(21) != null) {
      out.write(m.group(21));
    }
    at = m.end;
  }
  if (at < text.length) out.write(text.substring(at));
  return out.toString();
}

/// Media (images, audio, videos, PDFs) named inside inline text — both internet
/// URLs and local paths (`/abs/...`, `~/...`, `file://...`, `/chat/media?path=`).
List<MediaRef> mediaIn(String text) {
  // Fast-path bailout for 95% of plain prose paragraphs (zero regex work).
  if (!text.contains('/') && !text.contains('http') && !text.contains('![')) {
    return const <MediaRef>[];
  }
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
  final bool onlyImages = text.replaceAll(_imgStripRe, '').trim().isEmpty;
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

/// Inherited active [ChatMarkdownStyle] for the enclosing pane (supports
/// per-pane overrides while defaulting to [StylePrefs.instance.chatStyle]).
class ChatStyleScope extends InheritedWidget {
  const ChatStyleScope({super.key, required this.style, required super.child});
  final ChatMarkdownStyle style;

  static ChatMarkdownStyle of(BuildContext context) {
    final ChatStyleScope? scope = context.dependOnInheritedWidgetOfExactType<ChatStyleScope>();
    return scope?.style ?? StylePrefs.instance.chatStyle.value;
  }

  @override
  bool updateShouldNotify(ChatStyleScope old) => old.style != style;
}

/// Inherited search query for in-chat `Ctrl+F` highlighting without reparsing
/// the Markdown AST. Carries the active occurrence index and [activeMatchKey]
/// so `Scrollable.ensureVisible(..., alignment: 0.45)` centers the exact
/// matched text inside long messages and code blocks.
class MarkdownSearchScope extends InheritedWidget {
  const MarkdownSearchScope({
    super.key,
    required this.query,
    this.activeMessageId,
    this.activeOccurrence = 0,
    this.activeMatchKey,
    this.generation = 0,
    required super.child,
  });

  final String query;
  final String? activeMessageId;
  final int activeOccurrence;
  final GlobalKey? activeMatchKey;
  final int generation;

  static MarkdownSearchScope? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<MarkdownSearchScope>();

  static String queryOf(BuildContext context) => maybeOf(context)?.query ?? '';

  @override
  bool updateShouldNotify(MarkdownSearchScope old) =>
      old.query != query ||
      old.activeMessageId != activeMessageId ||
      old.activeOccurrence != activeOccurrence ||
      old.activeMatchKey != activeMatchKey ||
      old.generation != generation;
}

/// Deterministic per-message occurrence tracker so every text/code widget inside
/// the active message claims stable occurrence indices even across partial child
/// rebuilds within the same search generation.
class SearchMatchTracker {
  final Map<Object, int> _starts = Map<Object, int>.identity();
  int _next = 0;

  int claimStart(Object slot, int count) {
    final int? existing = _starts[slot];
    if (existing != null) return existing;
    final int start = _next;
    _starts[slot] = start;
    _next += count;
    return start;
  }
}

/// Marks which [messageId] a subtree belongs to, so only the active matching
/// message attaches [MarkdownSearchScope.activeMatchKey] to its active hit.
class SearchMessageScope extends InheritedWidget {
  const SearchMessageScope({
    super.key,
    required this.messageId,
    this.tracker,
    required super.child,
  });

  final String messageId;
  final SearchMatchTracker? tracker;

  static SearchMessageScope? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<SearchMessageScope>();

  @override
  bool updateShouldNotify(SearchMessageScope old) =>
      old.messageId != messageId || !identical(old.tracker, tracker);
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
  const MarkdownLinkScope({super.key, required this.handler, this.onRunCommand, required super.child});

  final MarkdownLinkHandler handler;

  /// Optional callback allowing shell code blocks or command cards to prefill
  /// the composer with a command (`Re-ejecutar` / `Al input`).
  final void Function(String command)? onRunCommand;

  static MarkdownLinkHandler of(BuildContext context) =>
      context.getInheritedWidgetOfExactType<MarkdownLinkScope>()?.handler ?? MarkdownLinkHandler.clipboard;

  static void Function(String command)? runCommandOf(BuildContext context) =>
      context.getInheritedWidgetOfExactType<MarkdownLinkScope>()?.onRunCommand;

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
    this.dim = Orbita.dim,
    this.markBg = const Color(0x33FFAE1A),
    this.kbdBg = Orbita.panel2,
    this.kbdBorder = Orbita.line2,
  });
  final Color codeFg;
  final Color codeBg;
  final Color link;
  final Color fileLink;
  final Color marker;
  final Color dim;
  final Color markBg;
  final Color kbdBg;
  final Color kbdBorder;

  static const MdInk ai = MdInk(
    codeFg: Color(0xFFB7ADFF),
    codeBg: Color(0x218B7CFF),
    link: Orbita.brand,
    fileLink: Orbita.working,
    marker: Orbita.brand,
    dim: Orbita.dim,
    markBg: Color(0x33FFAE1A),
    kbdBg: Orbita.panel2,
    kbdBorder: Orbita.line2,
  );

  /// High-contrast user-bubble ink on `Orbita.brand` (`#8B7CFF`): `#080B11` = 6.03:1 AA.
  static const MdInk me = MdInk(
    codeFg: Orbita.onBrand,
    codeBg: Color(0x24080B11),
    link: Orbita.onBrand,
    fileLink: Orbita.onBrand,
    marker: Color(0xCC080B11),
    dim: Color(0xCC080B11),
    markBg: Color(0x33080B11),
    kbdBg: Color(0x24080B11),
    kbdBorder: Color(0x66080B11),
  );

  static MdInk aiFor(DesktopPalette? pal) {
    if (pal == null) return ai;
    return MdInk(
      codeFg: pal.isLight ? pal.code : Color.lerp(pal.brand, Colors.white, 0.35)!,
      codeBg: pal.brand.withValues(alpha: pal.isLight ? 0.11 : 0.14),
      link: pal.brand,
      fileLink: pal.working,
      marker: pal.brand,
      dim: pal.dim,
      markBg: pal.waiting.withValues(alpha: pal.isLight ? 0.24 : 0.22),
      kbdBg: pal.panel2,
      kbdBorder: pal.line2,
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
      dim: ink.withValues(alpha: 0.8),
      markBg: ink.withValues(alpha: 0.22),
      kbdBg: ink.withValues(alpha: 0.16),
      kbdBorder: ink.withValues(alpha: 0.45),
    );
  }

  @override
  bool operator ==(Object other) =>
      other is MdInk &&
      codeFg == other.codeFg &&
      codeBg == other.codeBg &&
      link == other.link &&
      fileLink == other.fileLink &&
      marker == other.marker &&
      dim == other.dim &&
      markBg == other.markBg &&
      kbdBg == other.kbdBg &&
      kbdBorder == other.kbdBorder;

  @override
  int get hashCode => Object.hash(codeFg, codeBg, link, fileLink, marker, dim, markBg, kbdBg, kbdBorder);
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
        disposables: disposables,
        linkInk: file != null ? ink.fileLink : (web != null ? ink.link : null),
        onTap: file != null
            ? (Offset? at) => handler().file(file, at)
            : (web != null ? (Offset? at) => handler().web(web, at) : null),
      ));
    } else if (m.group(4) != null) {
      spans.add(_mathChip(m.group(4)!, base, ink));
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
        style: base.copyWith(fontSize: (base.fontSize ?? 14) * 0.78, color: ink.dim, fontWeight: FontWeight.w600),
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
    } else if (m.group(18) != null) {
      spans.add(_kbdChip(m.group(18)!, base, ink));
    } else if (m.group(19) != null) {
      spans.add(TextSpan(
        text: m.group(19),
        style: base.copyWith(backgroundColor: ink.markBg, fontWeight: FontWeight.w500),
      ));
    } else if (m.group(20) != null) {
      spans.add(TextSpan(
        text: m.group(20),
        style: base.copyWith(fontSize: (base.fontSize ?? 14) * 0.76, fontFeatures: const <FontFeature>[FontFeature.superscripts()]),
      ));
    } else if (m.group(21) != null) {
      spans.add(TextSpan(
        text: m.group(21),
        style: base.copyWith(fontSize: (base.fontSize ?? 14) * 0.76, fontFeatures: const <FontFeature>[FontFeature.subscripts()]),
      ));
    }
    at = m.end;
  }
  if (at < text.length) spans.add(TextSpan(text: text.substring(at)));
  return spans;
}

/// A backtick span. Long code spans AND long/path clickable links use wrappable
/// [TextSpan] (with [TapGestureRecognizer] when clickable) so narrow viewports
/// and `SelectionArea` never clip or break multi-line text selection. Short
/// single-token spans render as crisp inline chips.
InlineSpan _codeChip(
  String text,
  TextStyle base,
  MdInk ink, {
  List<GestureRecognizer>? disposables,
  Color? linkInk,
  void Function(Offset? at)? onTap,
}) {
  final bool shouldWrap = text.length > 36 || text.contains('\n');
  if (shouldWrap) {
    TapGestureRecognizer? rec;
    if (onTap != null) {
      Offset? down;
      rec = TapGestureRecognizer()
        ..onTapDown = (TapDownDetails d) {
          down = d.globalPosition;
        }
        ..onTap = () => onTap(down);
      disposables?.add(rec);
    }
    return TextSpan(
      text: ' $text ',
      recognizer: rec,
      mouseCursor: onTap != null ? SystemMouseCursors.click : MouseCursor.defer,
      style: TextStyle(
        fontFamily: Orbita.mono,
        fontSize: (base.fontSize ?? 14) * .88,
        height: base.height,
        color: linkInk ?? ink.codeFg,
        backgroundColor: ink.codeBg,
        decoration: linkInk != null ? TextDecoration.underline : null,
        decorationColor: linkInk?.withValues(alpha: 0.65),
      ),
    );
  }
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
        : Semantics(
            link: true,
            label: text,
            child: Material(
              type: MaterialType.transparency,
              child: InkWell(
                borderRadius: BorderRadius.circular(5),
                onTapDown: (TapDownDetails d) => down = d.globalPosition,
                onTap: () => onTap(down),
                child: chip,
              ),
            ),
          ),
  );
}

WidgetSpan _kbdChip(String keyText, TextStyle base, MdInk ink) => WidgetSpan(
      alignment: PlaceholderAlignment.baseline,
      baseline: TextBaseline.alphabetic,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
        decoration: BoxDecoration(
          color: ink.kbdBg,
          borderRadius: BorderRadius.circular(4.5),
          border: Border.all(color: ink.kbdBorder),
          boxShadow: <BoxShadow>[
            BoxShadow(color: ink.kbdBorder.withValues(alpha: 0.55), offset: const Offset(0, 1)),
          ],
        ),
        child: Text(
          keyText,
          style: TextStyle(
            fontFamily: Orbita.mono,
            fontSize: (base.fontSize ?? 14) * .82,
            fontWeight: FontWeight.w700,
            height: 1.2,
            color: base.color ?? Orbita.text,
          ),
        ),
      ),
    );

WidgetSpan _mathChip(String tex, TextStyle base, MdInk ink) => WidgetSpan(
      alignment: PlaceholderAlignment.middle,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1.5),
        decoration: BoxDecoration(
          color: ink.codeBg,
          borderRadius: BorderRadius.circular(5),
          border: Border.all(color: ink.link.withValues(alpha: 0.25)),
        ),
        child: LatexMathView(
          tex,
          display: false,
          style: TextStyle(
            fontFamily: Orbita.serif,
            fontFamilyFallback: Orbita.serifFallback,
            fontSize: (base.fontSize ?? 14) * .94,
            height: 1.2,
            color: base.color ?? Orbita.text,
          ),
        ),
      ),
    );

/// Counts case-insensitive occurrences of [query] inside [input] spans.
int _countSearchMatchesInSpans(List<InlineSpan> input, String query) {
  final String q = query.trim().toLowerCase();
  if (q.isEmpty) return 0;
  int total = 0;
  for (final InlineSpan span in input) {
    if (span is TextSpan) {
      final String? t = span.text;
      if (t != null && t.isNotEmpty) {
        final String low = t.toLowerCase();
        int idx = low.indexOf(q);
        while (idx >= 0) {
          total++;
          idx = low.indexOf(q, idx + q.length);
        }
      }
      final List<InlineSpan>? children = span.children;
      if (children != null) {
        total += _countSearchMatchesInSpans(children, q);
      }
    }
  }
  return total;
}

class _ActiveMatchSlot {
  _ActiveMatchSlot({
    required this.cursor,
    required this.target,
    required this.key,
    required this.bg,
    required this.fg,
    required this.border,
  });

  int cursor;
  final int target;
  final GlobalKey key;
  final Color bg;
  final Color fg;
  final Color border;
}

/// Applies case-insensitive search highlighting over already-parsed [InlineSpan]s
/// without reparsing the Markdown AST or re-allocating gesture recognizers.
/// When [active] matches the current occurrence index, renders a high-contrast
/// inline badge carrying `active.key` so `Scrollable.ensureVisible` centers it.
List<InlineSpan> _highlightSearchSpans(
  List<InlineSpan> input,
  String query,
  TextStyle highlight, {
  TextStyle? baseStyle,
  _ActiveMatchSlot? active,
}) {
  final String q = query.trim().toLowerCase();
  if (q.isEmpty) return input;
  final List<InlineSpan> out = <InlineSpan>[];
  for (final InlineSpan span in input) {
    if (span is TextSpan) {
      final TextStyle? effectiveStyle =
          baseStyle == null ? span.style : (span.style == null ? baseStyle : baseStyle.merge(span.style));
      final String? t = span.text;
      final List<InlineSpan>? children = span.children;
      if (t != null && t.isNotEmpty) {
        final String low = t.toLowerCase();
        int idx = low.indexOf(q);
        if (idx < 0) {
          if (children != null) {
            out.add(TextSpan(
              text: t,
              style: span.style,
              recognizer: span.recognizer,
              mouseCursor: span.mouseCursor,
              children: _highlightSearchSpans(children, q, highlight, baseStyle: effectiveStyle, active: active),
            ));
          } else {
            out.add(span);
          }
          continue;
        }
        final List<InlineSpan> pieces = <InlineSpan>[];
        int at = 0;
        while (idx >= 0) {
          if (idx > at) {
            pieces.add(TextSpan(text: t.substring(at, idx), recognizer: span.recognizer, mouseCursor: span.mouseCursor));
          }
          final String matchedText = t.substring(idx, idx + q.length);
          final bool isActiveHit = active != null && active.cursor == active.target;
          if (active != null) active.cursor++;
          if (isActiveHit) {
            final TextStyle pillStyle = (effectiveStyle ?? highlight).copyWith(
              color: active.fg,
              fontWeight: FontWeight.w700,
              backgroundColor: Colors.transparent,
            );
            pieces.add(WidgetSpan(
              alignment: PlaceholderAlignment.baseline,
              baseline: TextBaseline.alphabetic,
              child: Container(
                key: active.key,
                padding: const EdgeInsets.symmetric(horizontal: 3, vertical: 0.5),
                decoration: BoxDecoration(
                  color: active.bg,
                  borderRadius: BorderRadius.circular(4),
                  border: Border.all(color: active.border, width: 1),
                  boxShadow: <BoxShadow>[
                    BoxShadow(
                      color: active.bg.withValues(alpha: 0.45),
                      blurRadius: 6,
                      spreadRadius: 0.5,
                    ),
                  ],
                ),
                child: Text(matchedText, style: pillStyle),
              ),
            ));
          } else {
            pieces.add(TextSpan(
              text: matchedText,
              style: highlight,
              recognizer: span.recognizer,
              mouseCursor: span.mouseCursor,
            ));
          }
          at = idx + q.length;
          idx = low.indexOf(q, at);
        }
        if (at < t.length) {
          pieces.add(TextSpan(text: t.substring(at), recognizer: span.recognizer, mouseCursor: span.mouseCursor));
        }
        if (children != null) {
          pieces.addAll(_highlightSearchSpans(children, q, highlight, baseStyle: effectiveStyle, active: active));
        }
        out.add(TextSpan(style: span.style, children: pieces));
      } else if (children != null) {
        out.add(TextSpan(
          style: span.style,
          recognizer: span.recognizer,
          mouseCursor: span.mouseCursor,
          children: _highlightSearchSpans(children, q, highlight, baseStyle: effectiveStyle, active: active),
        ));
      } else {
        out.add(span);
      }
    } else {
      out.add(span);
    }
  }
  return out;
}

/// Applies [MarkdownSearchScope] highlighting to [spans] for the widget at
/// [slotKey], marking the active occurrence with [MarkdownSearchScope.activeMatchKey].
List<InlineSpan> highlightSearchSpansForContext(
  BuildContext context,
  List<InlineSpan> spans,
  TextStyle baseStyle, {
  required Object slotKey,
}) {
  final MarkdownSearchScope? scope = MarkdownSearchScope.maybeOf(context);
  final String query = scope?.query.trim() ?? '';
  if (query.isEmpty || scope == null) return spans;
  final int count = _countSearchMatchesInSpans(spans, query);
  if (count == 0) return spans;

  final DesktopPalette? pal = _mdPal(context);
  final Color waitCol = pal?.waiting ?? Orbita.waiting;
  final bool isLight = pal?.isLight ?? false;
  final TextStyle passiveStyle = TextStyle(
    backgroundColor: waitCol.withValues(alpha: isLight ? 0.34 : 0.28),
    fontWeight: FontWeight.w700,
    color: pal?.text ?? Orbita.text,
  );

  _ActiveMatchSlot? active;
  final SearchMessageScope? msgScope = SearchMessageScope.maybeOf(context);
  if (msgScope != null &&
      msgScope.tracker != null &&
      scope.activeMatchKey != null &&
      scope.activeMessageId != null &&
      msgScope.messageId == scope.activeMessageId) {
    final int start = msgScope.tracker!.claimStart(slotKey, count);
    if (scope.activeOccurrence >= start && scope.activeOccurrence < start + count) {
      active = _ActiveMatchSlot(
        cursor: start,
        target: scope.activeOccurrence,
        key: scope.activeMatchKey!,
        bg: isLight ? const Color(0xFFFFB703) : const Color(0xFFF59E0B),
        fg: const Color(0xFF0B0E14),
        border: isLight ? const Color(0xFFB45309) : const Color(0xFFFEF08A),
      );
    }
  }

  return _highlightSearchSpans(
    spans,
    query,
    passiveStyle,
    baseStyle: baseStyle,
    active: active,
  );
}

/// Plain text widget that participates in in-chat `Ctrl+F` search highlighting
/// and active-match centering (used by desktop user bubbles and edited text).
class SearchablePlainText extends StatelessWidget {
  const SearchablePlainText(this.text, {super.key, this.style, this.textAlign});

  final String text;
  final TextStyle? style;
  final TextAlign? textAlign;

  @override
  Widget build(BuildContext context) {
    final TextStyle effective = style ?? DefaultTextStyle.of(context).style;
    final String query = MarkdownSearchScope.queryOf(context);
    if (query.trim().isEmpty) {
      return Text(text, style: effective, textAlign: textAlign);
    }
    final List<InlineSpan> spans = highlightSearchSpansForContext(
      context,
      <InlineSpan>[TextSpan(text: text)],
      effective,
      slotKey: this,
    );
    return Text.rich(
      TextSpan(style: effective, children: spans),
      textAlign: textAlign,
    );
  }
}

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
    final List<InlineSpan> shown = highlightSearchSpansForContext(
      context,
      _spans,
      widget.style,
      slotKey: this,
    );
    return Text.rich(
      TextSpan(style: widget.style, children: shown),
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
    final ChatMarkdownStyle s = style ?? ChatStyleScope.of(context);
    final Color textCol = pal?.text ?? Orbita.text;
    // All styles (Lectura `MeSurface`, Documento, Terminal, Denso, and Tarjetas)
    // render user prompts on a tinted panel surface, never on solid `brand`.
    // Always use `textCol` + `MdInk.aiFor(pal)` so mobile dark user messages
    // stay high-contrast (`#EAF0FB` on `#1A1E31` ≈ 14.3:1 AAA).
    final TextStyle base = TextStyle(
      fontFamily: me ? (s == ChatMarkdownStyle.terminal ? Orbita.mono : Orbita.sans) : s.fontFamily,
      fontFamilyFallback: me ? null : s.fontFamilyFallback,
      fontSize: fontSize ?? s.fontSize,
      height: lineHeight ?? s.lineHeight,
      color: textCol,
    );
    final MdInk ink = MdInk.aiFor(pal);
    return _blockColumn(context, blocks, base, ink, gap: me ? 8 : s.blockGap, me: me, style: s);
  }
}

const List<double> _headingSize = <double>[21, 18.5, 16, 15, 14.2, 13.4];
const List<double> _docHeadingSize = <double>[25, 20.5, 17.5, 16, 15, 14];
const List<double> _termHeadingSize = <double>[16.5, 15, 14.2, 13.8, 13.5, 13];

double _numberWidth(int chars, double scaledFontSize) =>
    (chars * scaledFontSize * .64 + 14).clamp(26, 84);

Widget _blockColumn(
  BuildContext context,
  List<MdBlock> blocks,
  TextStyle base,
  MdInk ink, {
  double gap = 10,
  bool me = false,
  required ChatMarkdownStyle style,
}) {
  // Real editorial breakout: when a view separates `proseMaxWidth` from
  // `wideMaxWidth` (e.g. Documento 760 vs 1120), keep prose blocks comfortable
  // (~72 ch) while letting code, diffs, tables, math, and Mermaid expand wide.
  // Lectura has `proseMaxWidth == wideMaxWidth` (730) so it stays untouched.
  final bool breakout = !me && style.proseMaxWidth < style.wideMaxWidth;
  Widget wrapIfProse(Widget w, {required bool isWideArtifact}) {
    if (!breakout || isWideArtifact) return w;
    return Align(
      alignment: Alignment.centerLeft,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: style.proseMaxWidth),
        child: w,
      ),
    );
  }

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
      children.add(wrapIfProse(
        _ListBlockView(items: group, base: base, ink: ink, showCopy: !me, style: style),
        isWideArtifact: false,
      ));
      continue;
    }
    final bool isWide = b is MdCode || b is MdTable || b is MdMath;
    children.add(wrapIfProse(_block(context, b, base, ink, me: me, style: style), isWideArtifact: isWide));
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
      final bool isDoc = style == ChatMarkdownStyle.documento;
      final double sz = isTerminal
          ? _termHeadingSize[heading - 1]
          : isDoc
              ? _docHeadingSize[heading - 1]
              : (isDenso ? (_headingSize[heading - 1] * 0.86) : _headingSize[heading - 1]);
      final TextStyle hs = base.copyWith(
        fontFamily: isTerminal ? Orbita.mono : Orbita.sans,
        fontSize: sz,
        fontWeight: FontWeight.w700,
        height: 1.32,
        letterSpacing: isTerminal ? -0.1 : -0.25,
        color: heading == 6 ? dim : base.color,
      );
      final Widget title = isTerminal
          ? Row(
              crossAxisAlignment: CrossAxisAlignment.baseline,
              textBaseline: TextBaseline.alphabetic,
              children: <Widget>[
                Text(
                  '${'#' * heading} ',
                  style: hs.copyWith(color: dim.withValues(alpha: 0.55), fontWeight: FontWeight.w500),
                ),
                Expanded(child: _RichMdText(text, style: hs, ink: ink)),
              ],
            )
          : _RichMdText(text, style: hs, ink: ink);
      return Semantics(
        header: true,
        child: Container(
          padding: EdgeInsets.only(top: isDenso ? 4 : 6, bottom: (isDoc && heading == 2) ? 5 : 0),
          decoration: (isDoc && heading == 2)
              ? BoxDecoration(border: Border(bottom: BorderSide(color: line.withValues(alpha: 0.45))))
              : null,
          child: title,
        ),
      );
    case MdListItem():
      return _ListBlockView(items: <MdListItem>[b], base: base, ink: ink, showCopy: !me, style: style);
    case MdQuote():
      if (b.alert != null) return _Alert(quote: b, base: base, ink: ink, showCopy: !me, style: style);
      return _QuoteView(quote: b, base: base, ink: ink, showCopy: !me, style: style);
    case MdCode():
      final bool isLectura = style == ChatMarkdownStyle.lectura;
      final bool lineNums =
          style == ChatMarkdownStyle.tarjetas || style == ChatMarkdownStyle.denso || style == ChatMarkdownStyle.terminal;
      // In Denso, collapse multi-line code blocks (>=2 lines) to a 1-line summary
      // chip (`</> dart · 4 lín. · Ver código`) so multiple turns fit at a glance.
      final int? foldAt = isLectura ? null : (style == ChatMarkdownStyle.denso ? 0 : 22);
      if (b.lang == 'mermaid') {
        if (isLectura) {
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
        return _MermaidWithToggle(code: b.code, rawMarkdown: b.markdownSource, showLineNumbers: lineNums);
      }
      return CodeBlockView(
        code: b.code,
        lang: b.lang,
        rawMarkdown: b.markdownSource,
        showLineNumbers: lineNums,
        foldLines: foldAt,
        compactHeader: style == ChatMarkdownStyle.denso,
        flatSurface: style == ChatMarkdownStyle.tarjetas || style == ChatMarkdownStyle.documento,
        softBorder: !isLectura,
        framelessHeader: style == ChatMarkdownStyle.documento,
        cliStyle: style == ChatMarkdownStyle.terminal,
        chipWhenFolded: style == ChatMarkdownStyle.denso,
        radius: style == ChatMarkdownStyle.terminal ? 4 : (isLectura ? 10 : 8),
      );
    case MdTable():
      return _TableView(
        b,
        base,
        ink,
        showCopy: !me,
        zebra: style == ChatMarkdownStyle.tarjetas,
        compact: style == ChatMarkdownStyle.denso,
        mono: style == ChatMarkdownStyle.terminal,
        foldRows: style == ChatMarkdownStyle.lectura ? null : (style == ChatMarkdownStyle.denso ? 5 : 12),
        flatSurface: style == ChatMarkdownStyle.tarjetas,
        softBorder: style != ChatMarkdownStyle.lectura,
        bookStyle: style == ChatMarkdownStyle.documento,
        cliStyle: style == ChatMarkdownStyle.terminal,
        chipCollapsed: style == ChatMarkdownStyle.denso,
        radius: style == ChatMarkdownStyle.terminal ? 4 : (style == ChatMarkdownStyle.lectura ? 10 : 8),
      );
    case MdMath(:final String tex):
      return _MathBlockView(mathBlock: b, tex: tex, showCopy: !me);
    case MdDetails():
      return _DetailsView(details: b, base: base, ink: ink, style: style);
    case MdRule():
      return Container(height: 1, color: line);
  }
}

/// Top-level list block.
/// - In `Lectura`: keeps the exact original card + header layout untouched.
/// - In non-`Lectura` views: renders frameless without box-in-box clutter,
///   with tabular ordered numerals and locally interactive task checkboxes
///   showing a compact `done/total` pill when ≥3 task items exist.
class _ListBlockView extends StatefulWidget {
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
  State<_ListBlockView> createState() => _ListBlockViewState();
}

class _ListBlockViewState extends State<_ListBlockView> {
  final Map<int, bool> _localChecked = <int, bool>{};

  bool _isChecked(int idx, MdListItem item) => _localChecked[idx] ?? (item.checked == true);

  @override
  Widget build(BuildContext context) {
    final DesktopPalette? pal = _mdPal(context);
    final Color panel = pal?.panel ?? Orbita.panel;
    final Color panel2 = pal?.panel2 ?? Orbita.panel2;
    final Color line = pal?.line ?? Orbita.line;
    final Color dim = pal?.dim ?? Orbita.dim;
    final Color brand = pal?.brand ?? Orbita.brand;
    final bool isLectura = widget.style == ChatMarkdownStyle.lectura;
    final Map<int, int> widest = <int, int>{};
    int taskTotal = 0;
    int taskDone = 0;
    for (final (int idx, MdListItem l) in widget.items.indexed) {
      if (l.marker != '•' && l.marker.length > (widest[l.indent] ?? 0)) {
        widest[l.indent] = l.marker.length;
      }
      if (l.checked != null) {
        taskTotal++;
        if (_isChecked(idx, l)) taskDone++;
      }
    }
    final bool ordered = widget.items.isNotEmpty && widget.items.first.marker != '•';
    final String title = '${ordered ? 'Lista numerada' : 'Lista'} · ${widget.items.length}';

    final Widget rows = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        if (!isLectura && taskTotal >= 3)
          Padding(
            padding: const EdgeInsets.only(bottom: 6),
            child: Row(
              children: <Widget>[
                Container(
                  key: const ValueKey<String>('checklist-progress-pill'),
                  padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                  decoration: BoxDecoration(
                    color: brand.withValues(alpha: pal?.isLight == true ? 0.12 : 0.16),
                    borderRadius: BorderRadius.circular(999),
                    border: Border.all(color: brand.withValues(alpha: 0.45)),
                  ),
                  child: Text(
                    '$taskDone/$taskTotal completados',
                    style: TextStyle(
                      fontFamily: Orbita.mono,
                      fontSize: 10.5,
                      fontWeight: FontWeight.w700,
                      color: pal?.isLight == true ? pal!.text : brand,
                      fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
                    ),
                  ),
                ),
              ],
            ),
          ),
        for (final (int idx, MdListItem item) in widget.items.indexed) ...<Widget>[
          if (idx > 0) SizedBox(height: widget.style == ChatMarkdownStyle.denso ? 4 : 6),
          _buildItem(context, idx, item, widest[item.indent] ?? 0, dim, interactive: !isLectura),
        ],
      ],
    );

    if (!widget.showCopy || !isLectura) return rows;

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
                  plainText: () => markdownPlain(widget.items),
                  markdownText: () => _listItemsToMarkdown(widget.items),
                ),
              ],
            ),
          ),
          Padding(
            padding: EdgeInsets.fromLTRB(8, widget.style == ChatMarkdownStyle.denso ? 6 : 8, 10, widget.style == ChatMarkdownStyle.denso ? 6 : 8),
            child: rows,
          ),
        ],
      ),
    );
  }

  Widget _buildItem(BuildContext context, int idx, MdListItem item, int numberChars, Color dim, {required bool interactive}) {
    final bool bullet = item.marker == '•';
    final bool hasTask = item.checked != null;
    final bool done = hasTask && _isChecked(idx, item);
    final TextStyle itemStyle = done
        ? widget.base.copyWith(color: dim, decoration: TextDecoration.lineThrough, decorationColor: dim)
        : widget.base;
    final TextScaler scaler = MediaQuery.textScalerOf(context);
    final double scaledFont = scaler.scale(widget.base.fontSize ?? 14);
    final double lineBoxH = scaledFont * (widget.base.height ?? 1.5);
    final Widget mark = hasTask
        ? Padding(
            padding: EdgeInsets.only(top: ((lineBoxH - 24) / 2).clamp(0, 18)),
            child: _CheckBox(
              key: ValueKey<String>('md-task-$idx'),
              checked: done,
              onToggle: interactive
                  ? () => setState(() => _localChecked[idx] = !done)
                  : null,
            ),
          )
        : bullet
            ? SizedBox(
                height: lineBoxH,
                child: Center(
                  child: Container(
                    width: 6,
                    height: 6,
                    decoration: BoxDecoration(color: widget.ink.marker, shape: BoxShape.circle),
                  ),
                ),
              )
            : Text(
                item.marker,
                style: widget.base.copyWith(
                  fontFamily: Orbita.sans,
                  color: widget.ink.marker,
                  fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
                ),
                textAlign: TextAlign.right,
                maxLines: 1,
                softWrap: false,
              );
    return Padding(
      padding: EdgeInsets.only(left: item.indent * 18.0),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          SizedBox(
            width: hasTask ? 28 : (bullet ? 24 : _numberWidth(numberChars, scaledFont)),
            child: Align(
              alignment: Alignment.topRight,
              child: Padding(padding: EdgeInsets.only(right: hasTask ? 4 : 8), child: mark),
            ),
          ),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                if (item.text.isNotEmpty) _withMedia(item, item.text, _RichMdText(item.text, style: itemStyle, ink: widget.ink)),
                if (item.children.isNotEmpty) ...<Widget>[
                  const SizedBox(height: 6),
                  _blockColumn(context, item.children, widget.base, widget.ink, gap: 6, style: widget.style),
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
    final Color bg = pal?.isLight == true ? pal!.panel2 : (pal?.panel2 ?? Orbita.panel2);
    final Color line = pal?.line ?? Orbita.line;
    final Color dim = pal?.dim ?? Orbita.dim;
    final Color textCol = pal?.text ?? Orbita.text;
    return Container(
      clipBehavior: Clip.antiAlias,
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
          _EdgeFadeScroller(
            fadeColor: bg,
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
            child: LatexMathView(
              tex,
              display: true,
              style: TextStyle(
                fontFamily: Orbita.serif,
                fontFamilyFallback: Orbita.serifFallback,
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

/// Accessible native `<details><summary>` disclosure block with lazy body build
/// and reduced-motion-aware transition.
class _DetailsView extends StatefulWidget {
  const _DetailsView({
    required this.details,
    required this.base,
    required this.ink,
    required this.style,
  });

  final MdDetails details;
  final TextStyle base;
  final MdInk ink;
  final ChatMarkdownStyle style;

  @override
  State<_DetailsView> createState() => _DetailsViewState();
}

class _DetailsViewState extends State<_DetailsView> {
  late bool _open = widget.details.initiallyOpen;

  @override
  Widget build(BuildContext context) {
    final DesktopPalette? pal = _mdPal(context);
    final Color bg = pal?.isLight == true ? pal!.panel2 : (pal?.panel2 ?? Orbita.panel2).withValues(alpha: 0.45);
    final Color line = pal?.line ?? Orbita.line;
    final Color textCol = pal?.text ?? Orbita.text;
    final Color dim = pal?.dim ?? Orbita.dim;
    final bool reducedMotion = MediaQuery.disableAnimationsOf(context);
    final Duration dur = reducedMotion ? Duration.zero : const Duration(milliseconds: 150);

    return Container(
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: line),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Semantics(
            button: true,
            expanded: _open,
            label: inlinePlain(widget.details.summary),
            child: Material(
              type: MaterialType.transparency,
              child: InkWell(
                key: const ValueKey<String>('md-details-toggle'),
                onTap: () => setState(() => _open = !_open),
                hoverColor: textCol.withValues(alpha: 0.06),
                focusColor: (pal?.brand ?? Orbita.brand).withValues(alpha: 0.16),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 8),
                  child: Row(
                    children: <Widget>[
                      AnimatedRotation(
                        turns: _open ? 0.25 : 0.0,
                        duration: dur,
                        child: Icon(Icons.chevron_right_rounded, size: 17, color: dim),
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: _RichMdText(
                          widget.details.summary,
                          style: widget.base.copyWith(fontFamily: Orbita.sans, fontSize: 13.5, fontWeight: FontWeight.w600, height: 1.35, color: textCol),
                          ink: widget.ink,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
          AnimatedSize(
            duration: dur,
            curve: Curves.easeOutCubic,
            alignment: Alignment.topCenter,
            child: _open
                ? Container(
                    padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
                    decoration: BoxDecoration(border: Border(top: BorderSide(color: line.withValues(alpha: 0.7)))),
                    child: _blockColumn(context, widget.details.blocks, widget.base, widget.ink, gap: 8, style: widget.style),
                  )
                : const SizedBox.shrink(),
          ),
        ],
      ),
    );
  }
}

/// Horizontal scroller with subtle 18 px edge-fade cues and desktop scrollbar
/// when content exceeds the viewport width.
class _EdgeFadeScroller extends StatefulWidget {
  const _EdgeFadeScroller({
    required this.fadeColor,
    required this.child,
    this.padding = EdgeInsets.zero,
    this.showScrollbar = false,
  });

  final Color fadeColor;
  final Widget child;
  final EdgeInsetsGeometry padding;
  final bool showScrollbar;

  @override
  State<_EdgeFadeScroller> createState() => _EdgeFadeScrollerState();
}

class _EdgeFadeScrollerState extends State<_EdgeFadeScroller> {
  final ScrollController _ctrl = ScrollController();
  bool _fadeLeft = false;
  bool _fadeRight = false;
  bool _syncScheduled = false;

  void _sync() {
    if (!_ctrl.hasClients) return;
    final ScrollPosition p = _ctrl.position;
    final bool l = p.extentBefore > 1.5;
    final bool r = p.extentAfter > 1.5;
    if (l != _fadeLeft || r != _fadeRight) {
      setState(() {
        _fadeLeft = l;
        _fadeRight = r;
      });
    }
  }

  void _scheduleSync() {
    if (_syncScheduled) return;
    _syncScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _syncScheduled = false;
      if (mounted) _sync();
    });
  }

  @override
  void initState() {
    super.initState();
    _ctrl.addListener(_sync);
    _scheduleSync();
  }

  @override
  void dispose() {
    _ctrl.removeListener(_sync);
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final bool hasOverflow = _fadeLeft || _fadeRight;
    final bool showBar = widget.showScrollbar && hasOverflow;
    final EdgeInsetsGeometry effectivePadding = showBar
        ? widget.padding.add(const EdgeInsets.only(bottom: 11))
        : widget.padding;

    Widget scroller = NotificationListener<ScrollMetricsNotification>(
      onNotification: (ScrollMetricsNotification _) {
        _scheduleSync();
        return false;
      },
      child: SingleChildScrollView(
        controller: _ctrl,
        scrollDirection: Axis.horizontal,
        padding: effectivePadding,
        child: widget.child,
      ),
    );
    if (widget.showScrollbar) {
      final DesktopPalette? pal = _mdPal(context);
      final bool isLight = pal?.isLight == true;
      final Color thumbCol = (pal?.dim ?? Orbita.dim).withValues(alpha: isLight ? 0.38 : 0.45);
      // Explicit RawScrollbar padding avoids inheriting MediaQuery.padding.bottom
      // (Android 3-button / gesture nav inset would otherwise lift the horizontal
      // scrollbar ~48dp up into the middle of the table).
      scroller = RawScrollbar(
        controller: _ctrl,
        thumbVisibility: hasOverflow,
        interactive: true,
        thickness: 4,
        radius: const Radius.circular(999),
        padding: const EdgeInsets.fromLTRB(8, 0, 8, 3),
        thumbColor: thumbCol,
        child: scroller,
      );
    }
    return Stack(
      children: <Widget>[
        scroller,
        if (_fadeLeft)
          Positioned(
            left: 0,
            top: 0,
            bottom: showBar ? 11 : 0,
            width: 18,
            child: IgnorePointer(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    colors: <Color>[widget.fadeColor, widget.fadeColor.withValues(alpha: 0)],
                  ),
                ),
              ),
            ),
          ),
        if (_fadeRight)
          Positioned(
            right: 0,
            top: 0,
            bottom: showBar ? 11 : 0,
            width: 18,
            child: IgnorePointer(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    colors: <Color>[widget.fadeColor.withValues(alpha: 0), widget.fadeColor],
                  ),
                ),
              ),
            ),
          ),
      ],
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
    required double minWidth,
    required IconData icon,
    required bool active,
    required String tooltip,
    required VoidCallback onTap,
  }) {
    final DesktopPalette? pal = _mdPal(context);
    final Color done = pal?.done ?? Orbita.done;
    final Color dim = pal?.dim ?? Orbita.dim;
    final Color textCol = pal?.text ?? Orbita.text;
    final Color bg = pal?.isLight == true ? pal!.panel : (pal?.bg ?? Orbita.bg).withValues(alpha: 0.55);
    final Color line2 = pal?.line2 ?? Orbita.line2;
    final Color ink = active ? (pal?.isLight == true ? textCol : done) : dim;
    final BorderRadius r = BorderRadius.circular(6);
    return Semantics(
      button: true,
      label: tooltip,
      child: Tooltip(
        message: tooltip,
        child: Material(
          color: active ? done.withValues(alpha: pal?.isLight == true ? 0.18 : 0.16) : bg,
          shape: RoundedRectangleBorder(
            borderRadius: r,
            side: BorderSide(color: active ? done.withValues(alpha: 0.65) : line2),
          ),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            key: key,
            onTap: onTap,
            hoverColor: textCol.withValues(alpha: 0.08),
            focusColor: (pal?.brand ?? Orbita.brand).withValues(alpha: 0.20),
            child: ConstrainedBox(
              constraints: BoxConstraints(minHeight: 28, minWidth: minWidth),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                child: Center(
                  widthFactor: 1,
                  heightFactor: 1,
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
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return SelectionContainer.disabled(
      child: Wrap(
        spacing: 5,
        runSpacing: 4,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: <Widget>[
          _btn(
            context,
            key: ValueKey<String>('copy-plain-${widget.kind}'),
            label: _copied == 'plain' ? 'Listo' : 'Copiar',
            minWidth: 66,
            icon: Icons.content_copy_rounded,
            active: _copied == 'plain',
            tooltip: 'Copiar texto limpio',
            onTap: () => unawaited(_copy(markdown: false)),
          ),
          _btn(
            context,
            key: ValueKey<String>('copy-md-${widget.kind}'),
            label: _copied == 'md' ? 'OK' : 'MD',
            minWidth: 46,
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
    final bool isLectura = style == ChatMarkdownStyle.lectura;
    final TextStyle qStyle = base.copyWith(
      color: dim,
      fontStyle: isLectura || style == ChatMarkdownStyle.tarjetas ? FontStyle.italic : FontStyle.normal,
    );
    if (!isLectura) {
      return Container(
        padding: const EdgeInsets.fromLTRB(12, 4, 8, 4),
        decoration: BoxDecoration(
          color: pal?.isLight == true ? panel2.withValues(alpha: 0.55) : Colors.transparent,
          border: Border(left: BorderSide(color: brand.withValues(alpha: 0.75), width: 3)),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            _blockColumn(context, quote.blocks, qStyle, ink, gap: 6, style: style),
            if (showCopy)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Align(
                  alignment: Alignment.centerRight,
                  child: BlockCopyActions(
                    kind: 'quote',
                    plainText: () => quote.plainText,
                    markdownText: () => quote.markdownSource,
                  ),
                ),
              ),
          ],
        ),
      );
    }
    return ClipRRect(
      borderRadius: const BorderRadius.only(topRight: Radius.circular(10), bottomRight: Radius.circular(10)),
      child: Container(
        padding: const EdgeInsets.fromLTRB(12, 8, 10, 10),
        decoration: BoxDecoration(
          color: pal?.isLight == true ? pal!.panel2 : panel2.withValues(alpha: 0.45),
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
      ),
    );
  }
}

class _CheckBox extends StatelessWidget {
  const _CheckBox({super.key, required this.checked, this.onToggle});
  final bool checked;
  final VoidCallback? onToggle;

  @override
  Widget build(BuildContext context) {
    final DesktopPalette? pal = _mdPal(context);
    final Color brand = pal?.brand ?? Orbita.brand;
    final Color onBrand = pal?.onBrand ?? Orbita.onBrand;
    final Color line2 = pal?.line2 ?? Orbita.line2;
    final Widget box = Container(
      width: 17,
      height: 17,
      decoration: BoxDecoration(
        color: checked ? brand : Colors.transparent,
        border: Border.all(color: checked ? brand : line2, width: 1.5),
        borderRadius: BorderRadius.circular(4.5),
      ),
      child: checked ? Icon(Icons.check_rounded, size: 13, color: onBrand) : null,
    );
    if (onToggle == null) {
      return Semantics(checked: checked, child: Padding(padding: const EdgeInsets.all(3.5), child: box));
    }
    return Semantics(
      checked: checked,
      button: true,
      label: checked ? 'Tarea completada, activar para desmarcar' : 'Tarea pendiente, activar para marcar',
      child: Material(
        type: MaterialType.transparency,
        child: InkWell(
          onTap: onToggle,
          borderRadius: BorderRadius.circular(6),
          child: Padding(padding: const EdgeInsets.all(3.5), child: box),
        ),
      ),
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
    final String bodyFont = style == ChatMarkdownStyle.terminal ? Orbita.mono : Orbita.sans;
    return Container(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(11),
        border: Border.all(color: bar.withValues(alpha: 0.30)),
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(10),
        child: Container(
          padding: const EdgeInsets.fromLTRB(12, 9, 10, 11),
          decoration: BoxDecoration(
            color: bar.withValues(alpha: pal?.isLight == true ? 0.12 : 0.09),
            border: Border(left: BorderSide(color: bar, width: 3.5)),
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
                      style: base.copyWith(fontFamily: bodyFont, fontWeight: FontWeight.w700, color: bar),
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
                _blockColumn(context, quote.blocks, base.copyWith(fontFamily: bodyFont), ink, gap: 6, style: style),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// Mermaid diagram card with raw source code collapsed behind a keyboard-accessible
/// «Código» toggle (used in non-`lectura` views to eliminate raw-source clutter).
class _MermaidWithToggle extends StatefulWidget {
  const _MermaidWithToggle({
    required this.code,
    required this.rawMarkdown,
    required this.showLineNumbers,
  });

  final String code;
  final String rawMarkdown;
  final bool showLineNumbers;

  @override
  State<_MermaidWithToggle> createState() => _MermaidWithToggleState();
}

class _MermaidWithToggleState extends State<_MermaidWithToggle> {
  bool _showSource = false;

  @override
  Widget build(BuildContext context) {
    final DesktopPalette? pal = _mdPal(context);
    final Color dim = pal?.dim ?? Orbita.dim;
    final Color line2 = pal?.line2 ?? Orbita.line2;
    final Color textCol = pal?.text ?? Orbita.text;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        MermaidCard(widget.code),
        const SizedBox(height: 6),
        Align(
          alignment: Alignment.centerLeft,
          child: Semantics(
            button: true,
            expanded: _showSource,
            label: _showSource ? 'Ocultar código Mermaid' : 'Ver código Mermaid',
            child: Material(
              color: Colors.transparent,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(6), side: BorderSide(color: line2)),
              clipBehavior: Clip.antiAlias,
              child: InkWell(
                key: const ValueKey<String>('mermaid-source-toggle'),
                onTap: () => setState(() => _showSource = !_showSource),
                hoverColor: textCol.withValues(alpha: 0.08),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      Icon(_showSource ? Icons.code_off_rounded : Icons.code_rounded, size: 13, color: dim),
                      const SizedBox(width: 5),
                      Text(
                        _showSource ? 'Ocultar código Mermaid' : 'Ver código Mermaid',
                        style: TextStyle(fontFamily: Orbita.mono, fontSize: 11, fontWeight: FontWeight.w600, color: dim),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
        if (_showSource) ...<Widget>[
          const SizedBox(height: 6),
          CodeBlockView(
            code: widget.code,
            lang: 'mermaid',
            rawMarkdown: widget.rawMarkdown,
            showLineNumbers: widget.showLineNumbers,
          ),
        ],
      ],
    );
  }
}

bool _isShellLang(String lang) => const <String>{'sh', 'bash', 'zsh', 'shell', 'console', 'shellsession', 'fish'}.contains(lang.toLowerCase());

bool _isDiffBlock(String lang, String code) {
  final String l = lang.toLowerCase();
  if (l == 'diff' || l == 'patch') return true;
  if (l.isNotEmpty) return false;
  final List<String> lines = code.split('\n').where((String s) => s.isNotEmpty).toList();
  return lines.any((String s) => s.startsWith('@@') || s.startsWith('+++ ') || s.startsWith('--- ')) &&
      lines.every((String s) =>
          s.startsWith('+') || s.startsWith('-') || s.startsWith(' ') || s.startsWith('@') || s.startsWith('diff ') || s.startsWith('index '));
}

String _cleanShellForCopy(String code) {
  final List<String> lines = code.split('\n');
  final bool hasPrompt = lines.any((String l) => l.startsWith(r'$ '));
  if (!hasPrompt) return code;
  return lines.map((String l) => l.startsWith(r'$ ') ? l.substring(2) : l).join('\n');
}

/// Fenced code block: fixed header with language/diff summary (`+N −M`), Wrap toggle
/// (WCAG-AA contrast globally), Copiar & MD buttons, optional shell «Al input» action,
/// memoized syntax highlighting (never double-run), optional line numbers, and
/// collapsible height cap on long blocks in non-`lectura` views.
class CodeBlockView extends StatefulWidget {
  const CodeBlockView({
    super.key,
    required this.code,
    this.lang = '',
    this.rawMarkdown = '',
    this.showLineNumbers = false,
    this.foldLines,
    this.compactHeader = false,
    this.flatSurface = false,
    this.softBorder = false,
    this.framelessHeader = false,
    this.cliStyle = false,
    this.chipWhenFolded = false,
    this.radius = 10,
  });
  final String code;
  final String lang;
  final String rawMarkdown;
  final bool showLineNumbers;
  final int? foldLines;
  final bool compactHeader;
  final bool flatSurface;
  final bool softBorder;
  final bool framelessHeader;
  final bool cliStyle;
  final bool chipWhenFolded;
  final double radius;

  @override
  State<CodeBlockView> createState() => _CodeBlockViewState();
}

class _CodeBlockViewState extends State<CodeBlockView> {
  bool _wrap = false;
  bool _expanded = false;

  // Cached tokenization & line split so Wrap/Expand toggles never re-run
  // codeTokens() or split('\n') repeatedly per build.
  String? _cacheLang;
  String? _cacheCode;
  List<(Tok, String)>? _cacheTokens;
  List<String>? _cacheLines;

  List<String> _lines() {
    if (_cacheLines != null && _cacheCode == widget.code) return _cacheLines!;
    _cacheCode = widget.code;
    _cacheLines = widget.code.split('\n');
    return _cacheLines!;
  }

  List<(Tok, String)> _tokens() {
    if (_cacheTokens != null && _cacheLang == widget.lang && _cacheCode == widget.code) {
      return _cacheTokens!;
    }
    _cacheLang = widget.lang;
    _cacheCode = widget.code;
    _cacheLines = widget.code.split('\n');
    _cacheTokens = widget.code.length > kHighlightLimit
        ? <(Tok, String)>[(Tok.plain, widget.code)]
        : codeTokens(widget.lang, widget.code);
    return _cacheTokens!;
  }

  ({String file, int added, int removed}) _diffStats(List<String> lines) {
    String file = '';
    int added = 0;
    int removed = 0;
    for (final String l in lines) {
      if (l.startsWith('+++ ')) {
        final String p = l.substring(4).trim();
        if (p != '/dev/null') file = p.startsWith('b/') ? p.substring(2) : p;
      } else if (l.startsWith('+') && !l.startsWith('+++')) {
        added++;
      } else if (l.startsWith('-') && !l.startsWith('---')) {
        removed++;
      }
    }
    return (file: file, added: added, removed: removed);
  }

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
    final Color done = pal?.done ?? Orbita.done;
    final Color err = pal?.err ?? Orbita.err;

    final List<String> allLines = _lines();
    final int totalLines = allLines.length;
    final bool isDiff = _isDiffBlock(widget.lang, widget.code);
    final bool isShell = _isShellLang(widget.lang);
    final String searchQ = MarkdownSearchScope.queryOf(context).trim().toLowerCase();
    final bool searchMatchesHere = searchQ.isNotEmpty && widget.code.toLowerCase().contains(searchQ);
    final bool canFold = widget.foldLines != null &&
        (widget.foldLines == 0
            ? (widget.chipWhenFolded ? totalLines >= 2 : totalLines > 2)
            : totalLines > widget.foldLines!);
    final bool folded = canFold && !_expanded && !searchMatchesHere;
    final bool hideBody = folded && widget.foldLines == 0;
    final int visibleLines = folded ? widget.foldLines! : totalLines;
    final ({String file, int added, int removed}) diffStats =
        isDiff ? _diffStats(allLines) : (file: '', added: 0, removed: 0);

    final String label = isDiff
        ? (diffStats.file.isNotEmpty ? diffStats.file : 'diff')
        : (widget.lang.isEmpty ? 'código' : widget.lang);
    final String mdSource =
        widget.rawMarkdown.isNotEmpty ? widget.rawMarkdown : '```${widget.lang}\n${widget.code}\n```';
    final void Function(String)? runCmd = isShell ? MarkdownLinkScope.runCommandOf(context) : null;
    final TextStyle mono = TextStyle(fontFamily: Orbita.mono, fontSize: 13, height: 1.55, color: textCol);

    final Widget codeWidget = isDiff
        ? _diffCode(context, allLines, visibleLines, mono, pal, isLight)
        : (widget.showLineNumbers || isShell || folded)
            ? _numberedOrFoldedCode(
                context,
                allLines,
                mono,
                faint,
                isLight,
                pal,
                visibleLines,
                showNumbers: widget.showLineNumbers,
                stripShellDollar: isShell,
              )
            : Text.rich(
                TextSpan(
                  style: mono,
                  children: highlightSearchSpansForContext(
                    context,
                    <InlineSpan>[
                      for (final (Tok kind, String piece) in _tokens())
                        TextSpan(text: piece, style: codeTokenStyle(kind, mono, light: isLight, palette: pal)),
                    ],
                    mono,
                    slotKey: this,
                  ),
                ),
                softWrap: _wrap,
              );

    // Denso 1-line collapsed chip: replaces heavy code box with a sleek single
    // expandable strip (with 1-click Copy/MD right on the chip!).
    if (widget.chipWhenFolded && hideBody) {
      return Container(
        clipBehavior: Clip.antiAlias,
        decoration: BoxDecoration(
          color: headBg.withValues(alpha: isLight ? 0.65 : 0.45),
          border: Border.all(color: line.withValues(alpha: 0.45)),
          borderRadius: BorderRadius.circular(7),
        ),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(8, 3, 6, 3),
          child: Wrap(
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 8,
            runSpacing: 4,
            children: <Widget>[
              Material(
                color: Colors.transparent,
                borderRadius: BorderRadius.circular(5),
                clipBehavior: Clip.antiAlias,
                child: InkWell(
                  key: const ValueKey<String>('code-fold-toggle'),
                  onTap: () => setState(() => _expanded = true),
                  hoverColor: textCol.withValues(alpha: 0.06),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 3),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        Icon(Icons.code_rounded, size: 14, color: brand),
                        const SizedBox(width: 6),
                        Flexible(
                          child: Text(
                            '$label · $totalLines lín.',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontFamily: Orbita.mono,
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                              color: textCol,
                              fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
                            ),
                          ),
                        ),
                        const SizedBox(width: 6),
                        Text('Ver', style: TextStyle(fontFamily: Orbita.sans, fontSize: 11.5, color: dim)),
                        Icon(Icons.chevron_right_rounded, size: 14, color: dim),
                      ],
                    ),
                  ),
                ),
              ),
              SelectionContainer.disabled(
                child: BlockCopyActions(
                  kind: 'code',
                  plainText: () => isShell ? _cleanShellForCopy(widget.code) : widget.code,
                  markdownText: () => mdSource,
                ),
              ),
            ],
          ),
        ),
      );
    }

    final Color borderCol = widget.framelessHeader
        ? line.withValues(alpha: 0.28)
        : widget.flatSurface
            ? line.withValues(alpha: 0.35)
            : (widget.softBorder ? line.withValues(alpha: 0.65) : line);
    final Color headerCol = widget.framelessHeader
        ? Colors.transparent
        : (widget.flatSurface ? headBg.withValues(alpha: isLight ? 0.55 : 0.45) : headBg);

    return Container(
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        color: widget.framelessHeader ? codeBg.withValues(alpha: isLight ? 0.72 : 0.75) : codeBg,
        border: widget.cliStyle
            ? Border(
                left: BorderSide(color: brand.withValues(alpha: 0.55), width: 2),
                top: BorderSide(color: borderCol),
                right: BorderSide(color: borderCol),
                bottom: BorderSide(color: borderCol),
              )
            : Border.all(color: borderCol),
        borderRadius: widget.cliStyle ? null : BorderRadius.circular(widget.radius),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Container(
            padding: widget.framelessHeader
                ? const EdgeInsets.fromLTRB(12, 6, 8, 2)
                : const EdgeInsets.fromLTRB(12, 5, 6, 5),
            decoration: BoxDecoration(
              color: headerCol,
              border: widget.framelessHeader ? null : Border(bottom: BorderSide(color: borderCol)),
            ),
            child: Wrap(
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 6,
              runSpacing: 4,
              children: <Widget>[
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    Flexible(
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 260),
                        child: Text(
                          label,
                          style: TextStyle(fontFamily: Orbita.mono, fontSize: 11.5, fontWeight: FontWeight.w600, color: dim),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ),
                    if (isDiff && (diffStats.added > 0 || diffStats.removed > 0)) ...<Widget>[
                      const SizedBox(width: 6),
                      if (diffStats.added > 0)
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                          decoration: BoxDecoration(
                            color: done.withValues(alpha: isLight ? 0.16 : 0.14),
                            borderRadius: BorderRadius.circular(4),
                          ),
                          child: Text(
                            '+${diffStats.added}',
                            style: TextStyle(
                              fontFamily: Orbita.mono,
                              fontSize: 10,
                              fontWeight: FontWeight.w700,
                              color: isLight ? const Color(0xFF0B4F32) : done,
                              fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
                            ),
                          ),
                        ),
                      if (diffStats.removed > 0) ...<Widget>[
                        const SizedBox(width: 4),
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                          decoration: BoxDecoration(
                            color: err.withValues(alpha: isLight ? 0.16 : 0.14),
                            borderRadius: BorderRadius.circular(4),
                          ),
                          child: Text(
                            '−${diffStats.removed}',
                            style: TextStyle(
                              fontFamily: Orbita.mono,
                              fontSize: 10,
                              fontWeight: FontWeight.w700,
                              color: isLight ? const Color(0xFF93182A) : err,
                              fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
                            ),
                          ),
                        ),
                      ],
                    ] else if (!widget.compactHeader && totalLines > 1) ...<Widget>[
                      const SizedBox(width: 6),
                      Text(
                        '$totalLines lín.',
                        style: TextStyle(
                          fontFamily: Orbita.mono,
                          fontSize: 10,
                          color: faint,
                          fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
                        ),
                      ),
                    ],
                  ],
                ),
                SelectionContainer.disabled(
                  child: Wrap(
                    spacing: 5,
                    runSpacing: 4,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: <Widget>[
                      if (runCmd != null)
                        Semantics(
                          button: true,
                          label: 'Cargar comando en la caja de texto',
                          child: Tooltip(
                            message: 'Poner comando en el input (sin enviarlo)',
                            child: Material(
                              color: brand.withValues(alpha: isLight ? 0.14 : 0.18),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(6),
                                side: BorderSide(color: brand.withValues(alpha: 0.55)),
                              ),
                              clipBehavior: Clip.antiAlias,
                              child: InkWell(
                                key: const ValueKey<String>('code-run-cmd'),
                                onTap: () => runCmd(_cleanShellForCopy(widget.code).trim()),
                                child: ConstrainedBox(
                                  constraints: const BoxConstraints(minHeight: 28),
                                  child: Padding(
                                    padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 4),
                                    child: Center(
                                      widthFactor: 1,
                                      heightFactor: 1,
                                      child: Row(
                                        mainAxisSize: MainAxisSize.min,
                                        children: <Widget>[
                                          Icon(Icons.terminal_rounded, size: 12.5, color: textCol),
                                          const SizedBox(width: 4),
                                          Text(
                                            'Al input',
                                            style: TextStyle(fontFamily: Orbita.mono, fontSize: 10.5, fontWeight: FontWeight.w600, color: textCol),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      Semantics(
                        button: true,
                        toggled: _wrap,
                        label: _wrap ? 'Desactivar ajuste de línea' : 'Activar ajuste de línea',
                        child: Tooltip(
                          message: _wrap ? 'Desactivar ajuste de línea' : 'Ajustar líneas largas',
                          child: Material(
                            color: _wrap ? brand.withValues(alpha: isLight ? 0.18 : 0.24) : codeBg.withValues(alpha: isLight ? 1.0 : 0.55),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(6),
                              side: BorderSide(color: _wrap ? brand : line2),
                            ),
                            clipBehavior: Clip.antiAlias,
                            child: InkWell(
                              key: const ValueKey<String>('code-wrap-toggle'),
                              onTap: () => setState(() => _wrap = !_wrap),
                              hoverColor: textCol.withValues(alpha: 0.08),
                              focusColor: brand.withValues(alpha: 0.22),
                              child: ConstrainedBox(
                                constraints: const BoxConstraints(minHeight: 28),
                                child: Padding(
                                  padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 4),
                                  child: Center(
                                    widthFactor: 1,
                                    heightFactor: 1,
                                    child: Text(
                                      'Wrap',
                                      style: TextStyle(
                                        fontFamily: Orbita.mono,
                                        fontSize: 10.5,
                                        fontWeight: FontWeight.w600,
                                        // Global WCAG >=4.5:1 AA fix on active Wrap pill across all 9 themes.
                                        color: _wrap ? textCol : dim,
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                      BlockCopyActions(
                        kind: 'code',
                        plainText: () => isShell ? _cleanShellForCopy(widget.code) : widget.code,
                        markdownText: () => mdSource,
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          if (!hideBody) ...<Widget>[
            if (_wrap)
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 10, 12, 11),
                child: codeWidget,
              )
            else
              _EdgeFadeScroller(
                fadeColor: codeBg,
                padding: const EdgeInsets.fromLTRB(12, 10, 12, 11),
                child: codeWidget,
              ),
          ],
          if (canFold)
            SelectionContainer.disabled(
              child: Semantics(
                button: true,
                expanded: _expanded,
                label: _expanded ? 'Colapsar bloque de código' : 'Mostrar las $totalLines líneas completas',
                child: Material(
                  color: headBg.withValues(alpha: 0.75),
                  child: InkWell(
                    key: const ValueKey<String>('code-fold-toggle'),
                    onTap: () => setState(() => _expanded = !_expanded),
                    hoverColor: textCol.withValues(alpha: 0.06),
                    child: Container(
                      constraints: const BoxConstraints(minHeight: 30),
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
                      decoration: BoxDecoration(border: Border(top: BorderSide(color: line))),
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: <Widget>[
                          Icon(_expanded ? Icons.unfold_less_rounded : Icons.unfold_more_rounded, size: 14, color: dim),
                          const SizedBox(width: 5),
                          Flexible(
                            child: Text(
                              _expanded
                                  ? 'Colapsar'
                                  : (hideBody
                                      ? 'Ver código ($totalLines lín.)'
                                      : 'Ver todo ($totalLines líneas · +${totalLines - visibleLines})'),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontFamily: Orbita.mono, fontSize: 11, fontWeight: FontWeight.w600, color: dim),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  /// Computes changed `(start, end)` substring range inside [a] vs [b] for
  /// word-level intraline diff emphasis (GitHub/Zed style).
  static (int, int)? _intralineChangedRange(String a, String b) {
    if (a.isEmpty || b.isEmpty || a == b) return null;
    int prefix = 0;
    final int minLen = math.min(a.length, b.length);
    while (prefix < minLen && a.codeUnitAt(prefix) == b.codeUnitAt(prefix)) {
      prefix++;
    }
    int suffix = 0;
    while (suffix < minLen - prefix &&
        a.codeUnitAt(a.length - 1 - suffix) == b.codeUnitAt(b.length - 1 - suffix)) {
      suffix++;
    }
    final int end = a.length - suffix;
    if (prefix == 0 && end == a.length) return null;
    if (end <= prefix) return null;
    return (prefix, end);
  }

  /// Renders a diff using ONE single `Text.rich` (flawless continuous multi-line
  /// `SelectionArea` copy) over a full-width edge-to-edge `CustomPainter`, with
  /// dual `old/new` line numbers parsed from `@@` hunks and intraline diff tints.
  Widget _diffCode(
    BuildContext context,
    List<String> lines,
    int count,
    TextStyle mono,
    DesktopPalette? pal,
    bool isLight,
  ) {
    final Color done = pal?.done ?? Orbita.done;
    final Color err = pal?.err ?? Orbita.err;
    final Color working = pal?.working ?? Orbita.working;
    final Color faint = pal?.faint ?? Orbita.faint;
    final Color addFg = isLight ? const Color(0xFF0B4F32) : codeTokenStyle(Tok.added, mono, light: false, palette: pal).color!;
    final Color delFg = isLight ? const Color(0xFF93182A) : codeTokenStyle(Tok.removed, mono, light: false, palette: pal).color!;
    final Color metaFg = isLight ? const Color(0xFF1749B3) : working;
    final Color addBand = done.withValues(alpha: isLight ? 0.14 : 0.12);
    final Color delBand = err.withValues(alpha: isLight ? 0.13 : 0.12);
    final Color hunkBand = working.withValues(alpha: isLight ? 0.13 : 0.12);
    final Color addWordBg = done.withValues(alpha: isLight ? 0.28 : 0.28);
    final Color delWordBg = err.withValues(alpha: isLight ? 0.26 : 0.28);

    final int n = math.min(count, lines.length);
    final List<_DiffBand> bands = <_DiffBand>[];
    final List<InlineSpan> codeSpansList = <InlineSpan>[];
    final StringBuffer gutterBuf = StringBuffer();

    int? oldNo;
    int? newNo;
    bool hasAnyNumbers = false;
    int maxDigits = 1;

    // Pre-pass: compute line numbers from @@ hunks + intraline change pairs.
    final List<(int?, int?)> nums = List<(int?, int?)>.filled(n, (null, null));
    final List<bool> isMetaArr = List<bool>.filled(n, false);
    final List<bool> isAddArr = List<bool>.filled(n, false);
    final List<bool> isDelArr = List<bool>.filled(n, false);
    final List<bool> isHunkArr = List<bool>.filled(n, false);

    for (int i = 0; i < n; i++) {
      final String l = lines[i];
      final bool isHunk = l.startsWith('@@');
      final bool isMeta = isHunk || l.startsWith('+++') || l.startsWith('---') || l.startsWith('diff ');
      final bool isAdd = !isMeta && l.startsWith('+');
      final bool isDel = !isMeta && l.startsWith('-');
      isHunkArr[i] = isHunk;
      isMetaArr[i] = isMeta;
      isAddArr[i] = isAdd;
      isDelArr[i] = isDel;

      if (isHunk) {
        final RegExpMatch? hm = _diffHunkRe.firstMatch(l);
        if (hm != null) {
          oldNo = int.tryParse(hm.group(1)!);
          newNo = int.tryParse(hm.group(2)!);
          hasAnyNumbers = true;
        }
      } else if (!isMeta && (oldNo != null || newNo != null)) {
        if (isDel) {
          nums[i] = (oldNo, null);
          if (oldNo != null) {
            maxDigits = math.max(maxDigits, oldNo.toString().length);
            oldNo = oldNo + 1;
          }
        } else if (isAdd) {
          nums[i] = (null, newNo);
          if (newNo != null) {
            maxDigits = math.max(maxDigits, newNo.toString().length);
            newNo = newNo + 1;
          }
        } else {
          nums[i] = (oldNo, newNo);
          if (oldNo != null) {
            maxDigits = math.max(maxDigits, oldNo.toString().length);
            oldNo = oldNo + 1;
          }
          if (newNo != null) {
            maxDigits = math.max(maxDigits, newNo.toString().length);
            newNo = newNo + 1;
          }
        }
      }
    }

    // Build intraline ranges for 1-to-1 adjacent `-` / `+` pairs.
    final Map<int, (int, int)> intraline = <int, (int, int)>{};
    for (int i = 0; i + 1 < n; i++) {
      if (isDelArr[i] && isAddArr[i + 1] && (i == 0 || !isDelArr[i - 1]) && (i + 2 >= n || !isAddArr[i + 2])) {
        final String delBody = lines[i].substring(1);
        final String addBody = lines[i + 1].substring(1);
        final (int, int)? dRange = _intralineChangedRange(delBody, addBody);
        final (int, int)? aRange = _intralineChangedRange(addBody, delBody);
        if (dRange != null) intraline[i] = (dRange.$1 + 1, dRange.$2 + 1);
        if (aRange != null) intraline[i + 1] = (aRange.$1 + 1, aRange.$2 + 1);
      }
    }

    for (int i = 0; i < n; i++) {
      if (i > 0) {
        codeSpansList.add(const TextSpan(text: '\n'));
        gutterBuf.write('\n');
      }
      final String l = lines[i];
      final bool isHunk = isHunkArr[i];
      final bool isMeta = isMetaArr[i];
      final bool isAdd = isAddArr[i];
      final bool isDel = isDelArr[i];
      bands.add(_DiffBand(
        bg: isHunk ? hunkBand : (isAdd ? addBand : (isDel ? delBand : null)),
        gutter: isHunk ? metaFg : (isAdd ? done : (isDel ? err : null)),
      ));
      if (hasAnyNumbers) {
        final (int? o, int? nw) = nums[i];
        final String oStr = (o?.toString() ?? '').padLeft(maxDigits);
        final String nStr = (nw?.toString() ?? '').padLeft(maxDigits);
        gutterBuf.write('$oStr $nStr');
      }
      final TextStyle st = isMeta
          ? mono.copyWith(color: metaFg, fontWeight: isHunk ? FontWeight.w700 : FontWeight.w600)
          : isAdd
              ? mono.copyWith(color: addFg)
              : isDel
                  ? mono.copyWith(color: delFg)
                  : mono;
      final (int, int)? intra = intraline[i];
      if (intra != null && intra.$2 <= l.length) {
        final Color wBg = isAdd ? addWordBg : delWordBg;
        codeSpansList.add(TextSpan(text: l.substring(0, intra.$1), style: st));
        codeSpansList.add(TextSpan(text: l.substring(intra.$1, intra.$2), style: st.copyWith(backgroundColor: wBg, fontWeight: FontWeight.w700)));
        if (intra.$2 < l.length) {
          codeSpansList.add(TextSpan(text: l.substring(intra.$2), style: st));
        }
      } else {
        codeSpansList.add(TextSpan(text: l.isEmpty ? ' ' : l, style: st));
      }
    }

    final double scaledFont = MediaQuery.textScalerOf(context).scale(mono.fontSize ?? 13);
    final double lineH = scaledFont * (mono.height ?? 1.55);
    final double gutterColW = hasAnyNumbers ? ((maxDigits * 2 + 1) * scaledFont * 0.62 + 14).clamp(44, 120) : 0;

    final Widget textWidget = Text.rich(
      TextSpan(
        style: mono,
        children: highlightSearchSpansForContext(context, codeSpansList, mono, slotKey: this),
      ),
      softWrap: _wrap,
    );

    if (_wrap) {
      // In wrap mode lines can span >1 visual row, so fall back to per-line bands
      // cleanly without misaligning custom-painted fixed-height stripes.
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          for (int i = 0; i < n; i++)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 0.5),
              decoration: BoxDecoration(
                color: bands[i].bg,
                border: bands[i].gutter != null ? Border(left: BorderSide(color: bands[i].gutter!, width: 2.5)) : null,
              ),
              child: Text(
                lines[i].isEmpty ? ' ' : lines[i],
                style: isMetaArr[i]
                    ? mono.copyWith(color: metaFg, fontWeight: isHunkArr[i] ? FontWeight.w700 : FontWeight.w600)
                    : isAddArr[i]
                        ? mono.copyWith(color: addFg)
                        : isDelArr[i]
                            ? mono.copyWith(color: delFg)
                            : mono,
                softWrap: true,
              ),
            ),
        ],
      );
    }

    return LayoutBuilder(
      builder: (BuildContext _, BoxConstraints box) {
        final double minW = box.hasBoundedWidth && box.maxWidth.isFinite ? box.maxWidth : 0;
        return ConstrainedBox(
          constraints: BoxConstraints(minWidth: minW),
          child: CustomPaint(
            painter: _DiffBandsPainter(bands: bands, lineHeight: lineH),
            child: Padding(
              padding: const EdgeInsets.only(left: 8, right: 8),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  if (hasAnyNumbers)
                    SelectionContainer.disabled(
                      child: SizedBox(
                        width: gutterColW,
                        child: Padding(
                          padding: const EdgeInsets.only(right: 10),
                          child: Text(
                            gutterBuf.toString(),
                            style: mono.copyWith(
                              color: faint,
                              fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
                            ),
                            softWrap: false,
                          ),
                        ),
                      ),
                    ),
                  textWidget,
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  /// Renders syntax-highlighted code with optional line numbers / shell `$`
  /// gutter. In unwrapped mode, emits a SINGLE `Text.rich` + a SINGLE
  /// non-selectable gutter `Text` (~10× fewer widgets & seamless multi-line
  /// `SelectionArea` drag copy).
  Widget _numberedOrFoldedCode(
    BuildContext context,
    List<String> rawLines,
    TextStyle mono,
    Color faint,
    bool isLight,
    DesktopPalette? pal,
    int maxLines, {
    required bool showNumbers,
    required bool stripShellDollar,
  }) {
    final List<List<InlineSpan>> perLine = <List<InlineSpan>>[<InlineSpan>[]];
    bool hitLimit = false;
    for (final (Tok kind, String piece) in _tokens()) {
      final TextStyle st = codeTokenStyle(kind, mono, light: isLight, palette: pal);
      final List<String> parts = piece.split('\n');
      for (int p = 0; p < parts.length; p++) {
        if (p > 0) {
          if (perLine.length >= maxLines) {
            hitLimit = true;
            break;
          }
          perLine.add(<InlineSpan>[]);
        }
        if (parts[p].isNotEmpty) perLine.last.add(TextSpan(text: parts[p], style: st));
      }
      if (hitLimit) break;
    }
    final int shown = math.min(maxLines, perLine.length);
    final double scaledFont = MediaQuery.textScalerOf(context).scale(mono.fontSize ?? 13);
    final int digits = shown.toString().length;
    final double gutterW = (digits * scaledFont * 0.64 + 14).clamp(26, 96);

    if (!_wrap) {
      final List<InlineSpan> flat = <InlineSpan>[];
      final StringBuffer numBuf = StringBuffer();
      final StringBuffer dollarBuf = StringBuffer();
      bool anyDollar = false;
      for (int i = 0; i < shown; i++) {
        if (i > 0) {
          flat.add(const TextSpan(text: '\n'));
          if (showNumbers) numBuf.write('\n');
          if (stripShellDollar) dollarBuf.write('\n');
        }
        if (showNumbers) numBuf.write('${i + 1}');
        final bool hasDollar = stripShellDollar && i < rawLines.length && rawLines[i].startsWith(r'$ ');
        if (hasDollar) {
          anyDollar = true;
          dollarBuf.write(r'$');
          flat.addAll(_stripLeadingDollar(perLine[i]));
        } else {
          if (stripShellDollar) dollarBuf.write(' ');
          flat.addAll(perLine[i]);
        }
      }
      final Widget body = Text.rich(
        TextSpan(
          style: mono,
          children: highlightSearchSpansForContext(context, flat, mono, slotKey: this),
        ),
        softWrap: false,
      );
      if (!showNumbers && !anyDollar) return body;
      return Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          if (showNumbers)
            SelectionContainer.disabled(
              child: SizedBox(
                width: gutterW,
                child: Padding(
                  padding: const EdgeInsets.only(right: 10),
                  child: Text(
                    numBuf.toString(),
                    textAlign: TextAlign.right,
                    softWrap: false,
                    style: mono.copyWith(
                      color: faint,
                      fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
                    ),
                  ),
                ),
              ),
            ),
          if (anyDollar)
            SelectionContainer.disabled(
              child: Padding(
                padding: const EdgeInsets.only(right: 6),
                child: Text(
                  dollarBuf.toString(),
                  softWrap: false,
                  style: mono.copyWith(color: faint, fontWeight: FontWeight.w700),
                ),
              ),
            ),
          body,
        ],
      );
    }

    if (!showNumbers && !stripShellDollar) {
      final List<InlineSpan> flat = <InlineSpan>[];
      for (int i = 0; i < shown; i++) {
        if (i > 0) flat.add(const TextSpan(text: '\n'));
        flat.addAll(perLine[i]);
      }
      return Text.rich(
        TextSpan(
          style: mono,
          children: highlightSearchSpansForContext(context, flat, mono, slotKey: this),
        ),
        softWrap: true,
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        for (int i = 0; i < shown; i++)
          Builder(builder: (BuildContext _) {
            final bool hasDollar = stripShellDollar && i < rawLines.length && rawLines[i].startsWith(r'$ ');
            final List<InlineSpan> lineSpans = hasDollar ? _stripLeadingDollar(perLine[i]) : perLine[i];
            return Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.max,
              children: <Widget>[
                if (showNumbers)
                  SelectionContainer.disabled(
                    child: SizedBox(
                      width: gutterW,
                      child: Padding(
                        padding: const EdgeInsets.only(right: 10),
                        child: Text(
                          '${i + 1}',
                          textAlign: TextAlign.right,
                          style: mono.copyWith(
                            color: faint,
                            fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
                          ),
                        ),
                      ),
                    ),
                  ),
                if (hasDollar)
                  SelectionContainer.disabled(
                    child: Padding(
                      padding: const EdgeInsets.only(right: 6),
                      child: Text(r'$', style: mono.copyWith(color: faint, fontWeight: FontWeight.w700)),
                    ),
                  ),
                Expanded(
                  child: Text.rich(
                    TextSpan(
                      style: mono,
                      children: highlightSearchSpansForContext(
                        context,
                        lineSpans,
                        mono,
                        slotKey: (this, i),
                      ),
                    ),
                    softWrap: true,
                  ),
                ),
              ],
            );
          }),
      ],
    );
  }

  List<InlineSpan> _stripLeadingDollar(List<InlineSpan> spans) {
    if (spans.isEmpty) return spans;
    final InlineSpan first = spans.first;
    if (first is TextSpan && (first.text ?? '').startsWith(r'$ ')) {
      return <InlineSpan>[
        TextSpan(text: first.text!.substring(2), style: first.style),
        ...spans.skip(1),
      ];
    }
    return spans;
  }
}

class _DiffBand {
  const _DiffBand({this.bg, this.gutter});
  final Color? bg;
  final Color? gutter;
}

class _DiffBandsPainter extends CustomPainter {
  const _DiffBandsPainter({required this.bands, required this.lineHeight});
  final List<_DiffBand> bands;
  final double lineHeight;

  @override
  void paint(Canvas canvas, Size size) {
    if (bands.isEmpty || lineHeight <= 0) return;
    final Paint bgPaint = Paint()..style = PaintingStyle.fill;
    final Paint gutterPaint = Paint()..style = PaintingStyle.fill;
    for (int i = 0; i < bands.length; i++) {
      final _DiffBand b = bands[i];
      if (b.bg == null && b.gutter == null) continue;
      final double top = i * lineHeight;
      final double h = math.min(lineHeight, math.max(0.0, size.height - top));
      if (h <= 0) break;
      if (b.bg != null) {
        bgPaint.color = b.bg!;
        canvas.drawRect(Rect.fromLTWH(0, top, size.width, h), bgPaint);
      }
      if (b.gutter != null) {
        gutterPaint.color = b.gutter!;
        canvas.drawRect(Rect.fromLTWH(0, top, 2.5, h), gutterPaint);
      }
    }
  }

  @override
  bool shouldRepaint(_DiffBandsPainter old) =>
      old.lineHeight != lineHeight || old.bands.length != bands.length;
}

/// Pipe table with fixed header, textScaler-aware bounded O(R*C) column widths,
/// scrollbar + edge fade cues, tabular right-aligned numerals, optional row
/// folding in non-`lectura` views, and fullscreen expand modal for wide tables.
class _TableView extends StatefulWidget {
  const _TableView(
    this.table,
    this.base,
    this.ink, {
    this.showCopy = true,
    this.zebra = false,
    this.compact = false,
    this.mono = false,
    this.foldRows,
    this.flatSurface = false,
    this.softBorder = false,
    this.bookStyle = false,
    this.cliStyle = false,
    this.chipCollapsed = false,
    this.radius = 10,
  });
  final MdTable table;
  final TextStyle base;
  final MdInk ink;
  final bool showCopy;
  final bool zebra;
  final bool compact;
  final bool mono;
  final int? foldRows;
  final bool flatSurface;
  final bool softBorder;
  final bool bookStyle;
  final bool cliStyle;
  final bool chipCollapsed;
  final double radius;

  @override
  State<_TableView> createState() => _TableViewState();
}

class _TableViewState extends State<_TableView> {
  bool _expanded = false;
  bool _chipOpen = false;
  late List<int> _maxChars;

  @override
  void initState() {
    super.initState();
    _computeChars();
  }

  @override
  void didUpdateWidget(_TableView old) {
    super.didUpdateWidget(old);
    if (!identical(old.table, widget.table)) _computeChars();
  }

  void _computeChars() {
    final int cols = widget.table.header.length;
    final List<int> maxChars = List<int>.filled(cols, 4);
    for (int c = 0; c < cols; c++) {
      maxChars[c] = math.max(maxChars[c], inlinePlain(widget.table.header[c]).length);
    }
    for (final List<String> r in widget.table.rows) {
      for (int c = 0; c < cols && c < r.length; c++) {
        final String longestLine =
            inlinePlain(r[c]).split('\n').fold<String>('', (String a, String b) => b.length > a.length ? b : a);
        maxChars[c] = math.max(maxChars[c], longestLine.length);
      }
    }
    _maxChars = maxChars;
  }

  Map<int, TableColumnWidth> _columnWidths(double availableWidth, double scaledFontSize) {
    final int cols = widget.table.header.length;
    if (cols == 0) return const <int, TableColumnWidth>{};
    final double charW = scaledFontSize * 0.62;
    final List<double> widths = <double>[
      for (int c = 0; c < cols; c++) (_maxChars[c] * charW + 24).clamp(52.0, 260.0),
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

  void _openFullscreen(BuildContext context, DesktopPalette? pal) {
    unawaited(showDialog<void>(
      context: context,
      builder: (BuildContext ctx) => Dialog(
        backgroundColor: pal?.panel ?? Orbita.panel,
        insetPadding: const EdgeInsets.all(20),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: BorderSide(color: pal?.line2 ?? Orbita.line2),
        ),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 1120, maxHeight: 720),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Padding(
                padding: const EdgeInsets.fromLTRB(14, 10, 8, 8),
                child: Row(
                  children: <Widget>[
                    Expanded(
                      child: Text(
                        'Tabla · ${widget.table.rows.length} filas',
                        style: TextStyle(fontFamily: Orbita.sans, fontSize: 13.5, fontWeight: FontWeight.w700, color: pal?.text ?? Orbita.text),
                      ),
                    ),
                    IconButton(
                      tooltip: 'Cerrar tabla',
                      icon: Icon(Icons.close_rounded, size: 18, color: pal?.dim ?? Orbita.dim),
                      onPressed: () => Navigator.of(ctx).pop(),
                    ),
                  ],
                ),
              ),
              Flexible(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
                  child: _TableView(
                    widget.table,
                    widget.base,
                    widget.ink,
                    showCopy: true,
                    zebra: widget.zebra,
                    compact: widget.compact,
                    mono: widget.mono,
                    foldRows: null,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    ));
  }

  @override
  Widget build(BuildContext context) {
    final DesktopPalette? pal = _mdPal(context);
    final bool isLight = pal?.isLight == true;
    final Color tableBg = isLight ? pal!.panel2 : (pal?.bg ?? Orbita.bg);
    final Color headBarBg = isLight ? pal!.bg : (pal?.panel2 ?? Orbita.panel2);
    final Color theadBg = isLight ? pal!.bg.withValues(alpha: 0.72) : (pal?.panel ?? Orbita.panel);
    final Color line = pal?.line ?? Orbita.line;
    final Color dim = pal?.dim ?? Orbita.dim;
    final Color textCol = pal?.text ?? Orbita.text;
    final double cellSize = widget.compact ? 12.5 : 13.5;
    final double scaledSize = MediaQuery.textScalerOf(context).scale(cellSize);
    final TextStyle cellStyle = widget.base.copyWith(
      fontFamily: widget.mono ? Orbita.mono : Orbita.sans,
      fontSize: cellSize,
      height: 1.4,
    );
    final TextStyle headStyle = cellStyle.copyWith(fontWeight: FontWeight.w700);
    final EdgeInsets cellPad = widget.compact
        ? const EdgeInsets.symmetric(horizontal: 8, vertical: 6)
        : const EdgeInsets.symmetric(horizontal: 11, vertical: 8);
    final int totalRows = widget.table.rows.length;
    final bool canFold = widget.foldRows != null && totalRows > widget.foldRows!;
    final bool folded = canFold && !_expanded;
    final int visibleRows = folded ? widget.foldRows! : totalRows;
    final String rowLabel = totalRows == 1 ? 'Tabla · 1 fila' : 'Tabla · $totalRows filas';

    Widget cell(String text, int col, TextStyle style) {
      final MdAlign align = col < widget.table.align.length ? widget.table.align[col] : MdAlign.left;
      final TextAlign ta = switch (align) {
        MdAlign.center => TextAlign.center,
        MdAlign.right => TextAlign.right,
        MdAlign.left => TextAlign.left,
      };
      final TextStyle resolved = align == MdAlign.right
          ? style.copyWith(fontFeatures: const <FontFeature>[FontFeature.tabularFigures()])
          : style;
      return Padding(
        padding: cellPad,
        child: Align(
          alignment: switch (align) {
            MdAlign.center => Alignment.topCenter,
            MdAlign.right => Alignment.topRight,
            MdAlign.left => Alignment.topLeft,
          },
          child: _RichMdText(text, style: resolved, ink: widget.ink, textAlign: ta),
        ),
      );
    }

    // Denso 1-line collapsed table chip: keeps the timeline ultra-scannable
    // while keeping 1-click Copy/MD and inline expansion right on the chip.
    if (widget.chipCollapsed && !_chipOpen) {
      final int cols = widget.table.header.length;
      return Container(
        clipBehavior: Clip.antiAlias,
        decoration: BoxDecoration(
          color: headBarBg.withValues(alpha: isLight ? 0.65 : 0.45),
          border: Border.all(color: line.withValues(alpha: 0.45)),
          borderRadius: BorderRadius.circular(7),
        ),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(8, 3, 6, 3),
          child: Wrap(
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 8,
            runSpacing: 4,
            children: <Widget>[
              Material(
                color: Colors.transparent,
                borderRadius: BorderRadius.circular(5),
                clipBehavior: Clip.antiAlias,
                child: InkWell(
                  key: const ValueKey<String>('table-chip-toggle'),
                  onTap: () => setState(() => _chipOpen = true),
                  hoverColor: textCol.withValues(alpha: 0.06),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 3),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        Icon(Icons.table_chart_outlined, size: 14, color: pal?.brand ?? Orbita.brand),
                        const SizedBox(width: 6),
                        Flexible(
                          child: Text(
                            '$rowLabel × $cols cols',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontFamily: Orbita.mono,
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                              color: textCol,
                              fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
                            ),
                          ),
                        ),
                        const SizedBox(width: 6),
                        Text('Ver', style: TextStyle(fontFamily: Orbita.sans, fontSize: 11.5, color: dim)),
                        Icon(Icons.chevron_right_rounded, size: 14, color: dim),
                      ],
                    ),
                  ),
                ),
              ),
              if (widget.showCopy)
                SelectionContainer.disabled(
                  child: BlockCopyActions(
                    kind: 'table',
                    plainText: () => widget.table.plainText,
                    markdownText: () => widget.table.markdownSource,
                  ),
                ),
            ],
          ),
        ),
      );
    }

    final Color borderCol = widget.bookStyle
        ? line.withValues(alpha: 0.45)
        : widget.flatSurface
            ? line.withValues(alpha: 0.35)
            : (widget.softBorder ? line.withValues(alpha: 0.65) : line);
    final Color barBg = (widget.bookStyle || widget.cliStyle)
        ? Colors.transparent
        : (widget.flatSurface ? headBarBg.withValues(alpha: isLight ? 0.55 : 0.45) : headBarBg);

    return Container(
      clipBehavior: Clip.antiAlias,
      decoration: widget.bookStyle
          ? BoxDecoration(
              color: Colors.transparent,
              border: Border(
                top: BorderSide(color: borderCol),
                bottom: BorderSide(color: borderCol),
              ),
            )
          : BoxDecoration(
              color: widget.cliStyle ? Colors.transparent : tableBg,
              border: widget.cliStyle
                  ? Border(
                      top: BorderSide(color: borderCol),
                      bottom: BorderSide(color: borderCol),
                    )
                  : Border.all(color: borderCol),
              borderRadius: widget.cliStyle ? BorderRadius.zero : BorderRadius.circular(widget.radius),
            ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          if (widget.showCopy)
            Container(
              padding: (widget.bookStyle || widget.cliStyle)
                  ? const EdgeInsets.fromLTRB(4, 4, 2, 4)
                  : const EdgeInsets.fromLTRB(12, 5, 6, 5),
              decoration: BoxDecoration(
                color: barBg,
                border: Border(bottom: BorderSide(color: borderCol.withValues(alpha: widget.bookStyle ? 0.5 : 1.0))),
              ),
              child: Wrap(
                alignment: WrapAlignment.spaceBetween,
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: 6,
                runSpacing: 4,
                children: <Widget>[
                  Text(
                    rowLabel,
                    style: TextStyle(fontFamily: Orbita.sans, fontSize: 11.5, fontWeight: FontWeight.w600, color: dim),
                  ),
                  SelectionContainer.disabled(
                    child: Wrap(
                      spacing: 5,
                      runSpacing: 4,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: <Widget>[
                        if (widget.table.header.length >= 4 || totalRows >= 8)
                          Semantics(
                            button: true,
                            label: 'Abrir tabla en vista ampliada',
                            child: Tooltip(
                              message: 'Ver tabla ampliada',
                              child: Material(
                                color: Colors.transparent,
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(6),
                                  side: BorderSide(color: pal?.line2 ?? Orbita.line2),
                                ),
                                clipBehavior: Clip.antiAlias,
                                child: InkWell(
                                  key: const ValueKey<String>('table-expand-modal'),
                                  onTap: () => _openFullscreen(context, pal),
                                  child: ConstrainedBox(
                                    constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                                    child: Padding(
                                      padding: const EdgeInsets.symmetric(horizontal: 6),
                                      child: Center(
                                        widthFactor: 1,
                                        heightFactor: 1,
                                        child: Icon(Icons.open_in_full_rounded, size: 13, color: dim),
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        _CsvCopyChip(csvText: () => widget.table.csvText),
                        BlockCopyActions(
                          kind: 'table',
                          plainText: () => widget.table.plainText,
                          markdownText: () => widget.table.markdownSource,
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          LayoutBuilder(
            builder: (_, BoxConstraints box) => _EdgeFadeScroller(
              fadeColor: tableBg,
              showScrollbar: true,
              child: Table(
                columnWidths: _columnWidths(box.maxWidth, scaledSize),
                border: (widget.bookStyle || widget.cliStyle)
                    ? TableBorder(
                        horizontalInside: BorderSide(color: line.withValues(alpha: isLight ? 0.38 : 0.42)),
                      )
                    : TableBorder(
                        horizontalInside: BorderSide(color: line.withValues(alpha: isLight ? 0.55 : 1.0)),
                        verticalInside: BorderSide(color: line.withValues(alpha: isLight ? 0.55 : 1.0)),
                      ),
                children: <TableRow>[
                  TableRow(
                    decoration: (widget.bookStyle || widget.cliStyle)
                        ? BoxDecoration(
                            border: Border(bottom: BorderSide(color: line.withValues(alpha: 0.85))),
                          )
                        : BoxDecoration(color: theadBg),
                    children: <Widget>[
                      for (int c = 0; c < widget.table.header.length; c++) cell(widget.table.header[c], c, headStyle),
                    ],
                  ),
                  for (int rIdx = 0; rIdx < visibleRows; rIdx++)
                    TableRow(
                      decoration: (widget.zebra && rIdx.isOdd) ? BoxDecoration(color: headBarBg.withValues(alpha: 0.45)) : null,
                      children: <Widget>[
                        for (int c = 0; c < widget.table.header.length; c++)
                          cell(c < widget.table.rows[rIdx].length ? widget.table.rows[rIdx][c] : '', c, cellStyle),
                      ],
                    ),
                ],
              ),
            ),
          ),
          if (canFold)
            SelectionContainer.disabled(
              child: Semantics(
                button: true,
                expanded: _expanded,
                label: _expanded ? 'Colapsar filas de tabla' : 'Mostrar todas las $totalRows filas',
                child: Material(
                  color: headBarBg.withValues(alpha: 0.75),
                  child: InkWell(
                    key: const ValueKey<String>('table-fold-toggle'),
                    onTap: () => setState(() => _expanded = !_expanded),
                    hoverColor: textCol.withValues(alpha: 0.06),
                    child: Container(
                      constraints: const BoxConstraints(minHeight: 30),
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
                      decoration: BoxDecoration(border: Border(top: BorderSide(color: line))),
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: <Widget>[
                          Icon(_expanded ? Icons.unfold_less_rounded : Icons.unfold_more_rounded, size: 14, color: dim),
                          const SizedBox(width: 5),
                          Flexible(
                            child: Text(
                              _expanded ? 'Colapsar' : 'Ver todas ($totalRows filas · +${totalRows - visibleRows})',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontFamily: Orbita.mono, fontSize: 11, fontWeight: FontWeight.w600, color: dim),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _CsvCopyChip extends StatefulWidget {
  const _CsvCopyChip({required this.csvText});
  final String Function() csvText;

  @override
  State<_CsvCopyChip> createState() => _CsvCopyChipState();
}

class _CsvCopyChipState extends State<_CsvCopyChip> {
  bool _ok = false;
  Timer? _t;

  @override
  void dispose() {
    _t?.cancel();
    super.dispose();
  }

  Future<void> _copy() async {
    await Clipboard.setData(ClipboardData(text: widget.csvText()));
    if (!mounted) return;
    setState(() => _ok = true);
    _t?.cancel();
    _t = Timer(const Duration(milliseconds: 1400), () {
      if (mounted) setState(() => _ok = false);
    });
  }

  @override
  Widget build(BuildContext context) {
    final DesktopPalette? pal = _mdPal(context);
    final Color done = pal?.done ?? Orbita.done;
    final Color dim = pal?.dim ?? Orbita.dim;
    final Color textCol = pal?.text ?? Orbita.text;
    final Color line2 = pal?.line2 ?? Orbita.line2;
    final Color bg = pal?.isLight == true ? pal!.panel : (pal?.bg ?? Orbita.bg).withValues(alpha: 0.55);
    final Color ink = _ok ? (pal?.isLight == true ? textCol : done) : dim;
    return Semantics(
      button: true,
      label: 'Copiar tabla como CSV',
      child: Tooltip(
        message: 'Copiar tabla en formato CSV',
        child: Material(
          color: _ok ? done.withValues(alpha: pal?.isLight == true ? 0.18 : 0.16) : bg,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(6),
            side: BorderSide(color: _ok ? done.withValues(alpha: 0.65) : line2),
          ),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            key: const ValueKey<String>('table-copy-csv'),
            onTap: () => unawaited(_copy()),
            child: ConstrainedBox(
              constraints: const BoxConstraints(minWidth: 44, minHeight: 28),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 4),
                child: Center(
                  widthFactor: 1,
                  heightFactor: 1,
                  child: Text(
                    _ok ? 'OK' : 'CSV',
                    style: TextStyle(fontFamily: Orbita.mono, fontSize: 10.5, fontWeight: FontWeight.w600, color: ink),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
