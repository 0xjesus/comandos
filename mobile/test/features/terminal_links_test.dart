// Web links in terminal text (`lib/features/desktop/terminal_links.dart`):
// where a link is and what exactly opens. Pure Dart, no PTY and no widgets.

import 'package:comandos_mobile/features/desktop/terminal_links.dart';
import 'package:flutter_test/flutter_test.dart';

/// A row as the buffer holds it: one entry per cell, 0 for an empty cell and
/// for the second half of a wide glyph.
TerminalRowText rowOf(List<(int codePoint, int width)> cells) =>
    TerminalRowText.fromCells(cells.length, (int i) => cells[i].$1, (int i) => cells[i].$2);

/// Cells for [text]: [wide] code points take two cells.
List<(int, int)> cellsOf(String text, {Set<int> wide = const <int>{}, int pad = 0}) {
  final List<(int, int)> cells = <(int, int)>[];
  for (final int rune in text.runes) {
    if (wide.contains(rune)) {
      cells.add((rune, 2));
      cells.add((0, 0));
    } else {
      cells.add((rune, 1));
    }
  }
  for (int i = 0; i < pad; i++) {
    cells.add((0, 0));
  }
  return cells;
}

void main() {
  group('trimUrlTail', () {
    test('drops the punctuation that ends a sentence', () {
      expect(trimUrlTail('https://x.dev/a.'), 'https://x.dev/a');
      expect(trimUrlTail('https://x.dev/a,'), 'https://x.dev/a');
      expect(trimUrlTail('https://x.dev/a;'), 'https://x.dev/a');
      expect(trimUrlTail('https://x.dev/a:'), 'https://x.dev/a');
      expect(trimUrlTail('https://x.dev/a!?'), 'https://x.dev/a');
      expect(trimUrlTail('https://x.dev/a…'), 'https://x.dev/a');
      expect(trimUrlTail('https://x.dev/a**'), 'https://x.dev/a');
    });

    test('drops a bracket that closes one opened outside the link', () {
      expect(trimUrlTail('https://x.dev/a)'), 'https://x.dev/a');
      expect(trimUrlTail('https://x.dev/a).'), 'https://x.dev/a');
      expect(trimUrlTail('https://x.dev/a]'), 'https://x.dev/a');
      expect(trimUrlTail('https://x.dev/a}.'), 'https://x.dev/a');
    });

    test('keeps balanced brackets', () {
      expect(trimUrlTail('https://es.wikipedia.org/wiki/A_(b)'), 'https://es.wikipedia.org/wiki/A_(b)');
      expect(trimUrlTail('https://es.wikipedia.org/wiki/A_(b).'), 'https://es.wikipedia.org/wiki/A_(b)');
      expect(trimUrlTail('https://es.wikipedia.org/wiki/A_(b))'), 'https://es.wikipedia.org/wiki/A_(b)');
      expect(trimUrlTail('https://x.dev/a[0]'), 'https://x.dev/a[0]');
    });

    test('leaves the rest alone', () {
      expect(trimUrlTail('http://puebla-three.localhost'), 'http://puebla-three.localhost');
      expect(trimUrlTail('https://x.dev/a_b_'), 'https://x.dev/a_b_');
      expect(trimUrlTail('https://x.dev/?q=1&r=2#f'), 'https://x.dev/?q=1&r=2#f');
      expect(trimUrlTail(''), '');
      expect(trimUrlTail('...'), '');
    });
  });

  group('terminalLinkAt on one row', () {
    const String line = 'ver http://puebla-three.localhost. y luego (https://x.dev/a), fin';
    final int first = line.indexOf('http://');
    final int second = line.indexOf('https://');

    test('every column of the link reports it, without the dot that follows', () {
      const String url = 'http://puebla-three.localhost';
      for (int col = first; col < first + url.length; col++) {
        final TerminalLink? link = terminalLinkAt(<String>[line], 0, col);
        expect(link?.url, url, reason: 'col $col');
        expect(link!.startRow, 0);
        expect(link.startCol, first);
        expect(link.endRow, 0);
        expect(link.endCol, first + url.length);
      }
    });

    test('the punctuation after a link is not the link, but is known to follow one', () {
      final int dot = first + 'http://puebla-three.localhost'.length;
      expect(line[dot], '.');
      expect(terminalLinkAt(<String>[line], 0, dot), isNull);
      expect(terminalUrlCovers(<String>[line], 0, dot), isTrue);
    });

    test('a link in parentheses loses the closing one and the comma', () {
      expect(terminalLinkAt(<String>[line], 0, second + 3)?.url, 'https://x.dev/a');
      expect(terminalLinkAt(<String>[line], 0, second - 1), isNull, reason: 'the opening parenthesis');
    });

    test('a column outside every link, an empty line and positions off the text give nothing', () {
      expect(terminalLinkAt(<String>[line], 0, 0), isNull);
      expect(terminalUrlCovers(<String>[line], 0, 0), isFalse);
      expect(terminalLinkAt(<String>[line], 0, line.length - 1), isNull);
      expect(terminalLinkAt(<String>[line], 0, line.length), isNull);
      expect(terminalLinkAt(<String>[line], 0, -1), isNull);
      expect(terminalLinkAt(<String>[line], 1, 0), isNull);
      expect(terminalLinkAt(<String>[line], -1, 0), isNull);
      expect(terminalLinkAt(<String>[''], 0, 0), isNull);
      expect(terminalLinkAt(<String>[], 0, 0), isNull);
    });

    test('balanced parentheses stay', () {
      const String wiki = 'lee https://es.wikipedia.org/wiki/A_(b) hoy';
      expect(terminalLinkAt(<String>[wiki], 0, 10)?.url, 'https://es.wikipedia.org/wiki/A_(b)');
    });

    test('a bare scheme and a scheme followed only by punctuation are not links', () {
      expect(terminalLinkAt(<String>['usa https:// aqui'], 0, 6), isNull);
      expect(terminalLinkAt(<String>['usa https://... aqui'], 0, 6), isNull);
    });

    test('quotes, backticks, angle brackets and frame glyphs end a link', () {
      expect(terminalLinkAt(<String>['"https://x.dev/a" b'], 0, 3)?.url, 'https://x.dev/a');
      expect(terminalLinkAt(<String>["'https://x.dev/a' b"], 0, 3)?.url, 'https://x.dev/a');
      expect(terminalLinkAt(<String>['`https://x.dev/a` b'], 0, 3)?.url, 'https://x.dev/a');
      expect(terminalLinkAt(<String>['<https://x.dev/a> b'], 0, 3)?.url, 'https://x.dev/a');
      // A TUI frame right after the link: │ (U+2502) and a block (U+2588).
      expect(terminalLinkAt(<String>['│ https://x.dev/a│'], 0, 4)?.url, 'https://x.dev/a');
      expect(terminalLinkAt(<String>['https://x.dev/a█'], 0, 4)?.url, 'https://x.dev/a');
      // A prompt-font separator (private use, U+E0B0).
      expect(terminalLinkAt(<String>['https://x.dev/a\uE0B0 main'], 0, 4)?.url, 'https://x.dev/a');
    });

    test('two links on a row are told apart', () {
      const String two = 'https://a.dev/1 https://b.dev/2';
      expect(terminalLinkAt(<String>[two], 0, 2)?.url, 'https://a.dev/1');
      expect(terminalLinkAt(<String>[two], 0, 15), isNull, reason: 'the blank between them');
      expect(terminalLinkAt(<String>[two], 0, 20)?.url, 'https://b.dev/2');
    });
  });

  group('terminalLinkAt on a soft-wrapped line', () {
    test('a link cut by the right edge is read whole, from either row', () {
      const List<String> rows = <String>['abre https://x.dev/una/ruta/l', 'arga/final.html. Listo'];
      const String url = 'https://x.dev/una/ruta/larga/final.html';
      final TerminalLink? top = terminalLinkAt(rows, 0, 8);
      final TerminalLink? bottom = terminalLinkAt(rows, 1, 3);
      for (final TerminalLink? link in <TerminalLink?>[top, bottom]) {
        expect(link?.url, url);
        expect(link!.startRow, 0);
        expect(link.startCol, 5);
        expect(link.endRow, 1);
        expect(link.endCol, 'arga/final.html'.length);
      }
      expect(terminalLinkAt(rows, 1, 'arga/final.html'.length), isNull, reason: 'the dot after it');
      expect(terminalLinkAt(rows, 1, 18), isNull);
    });

    test('a link that ends with a row ends at that row, not at index 0 of the next', () {
      const List<String> rows = <String>['ve a https://x.dev/abc', ' y ya'];
      final TerminalLink link = terminalLinkAt(rows, 0, 8)!;
      expect(link.url, 'https://x.dev/abc');
      expect(link.endRow, 0);
      expect(link.endCol, rows[0].length);
      expect(terminalLinkAt(rows, 1, 0), isNull);
    });

    test('three rows', () {
      const List<String> rows = <String>['https://x.dev/', 'aaaaaaaaaaaaaa', 'bbb fin'];
      final TerminalLink link = terminalLinkAt(rows, 1, 4)!;
      expect(link.url, 'https://x.dev/aaaaaaaaaaaaaabbb');
      expect((link.startRow, link.startCol, link.endRow, link.endCol), (0, 0, 2, 3));
    });

    test('a link that runs to the end of what was read, with more of the line below, is not reported', () {
      const List<String> rows = <String>['https://x.dev/', 'aaaaaaaaaaaaaa'];
      expect(terminalLinkAt(rows, 0, 3)?.url, 'https://x.dev/aaaaaaaaaaaaaa');
      expect(terminalLinkAt(rows, 0, 3, moreBelow: true), isNull);
      expect(terminalUrlCovers(rows, 0, 3), isTrue, reason: 'still not a file path');
      // One that ends before the end is whole whatever follows.
      expect(terminalLinkAt(<String>['https://x.dev/', 'aaa bbbbbbbbbb'], 0, 3, moreBelow: true)?.url,
          'https://x.dev/aaa');
    });
  });

  group('terminalLinkRun: rows joined by a guess (no wrap flag, as tmux draws them)', () {
    test('a link cut by the right edge keeps its rows, whichever row is asked', () {
      const List<String> lines = <String>['ir https://x.dev/aaaa', 'bbbb/fin. listo'];
      for (final int row in <int>[0, 1]) {
        expect(terminalLinkRun(lines, const <bool>[true], row), (first: 0, last: 1), reason: 'row $row');
      }
      final ({int first, int last}) run = terminalLinkRun(lines, const <bool>[true], 1);
      expect(terminalLinkAt(lines.sublist(run.first, run.last + 1), 1, 2)!.url, 'https://x.dev/aaaabbbb/fin');
    });

    test('three rows: the middle one has no scheme of its own and still belongs to the link', () {
      const List<String> lines = <String>['ir https://x.dev/aaaa', 'bbbbbbbbbbbbbbbbbbbbb', 'cc fin'];
      for (final int row in <int>[0, 1, 2]) {
        expect(terminalLinkRun(lines, const <bool>[true, true], row), (first: 0, last: 2), reason: 'row $row');
      }
      // A scheme cut by the edge is still a link being written.
      expect(terminalLinkRun(const <String>['ver https://', 'x.dev/a fin'], const <bool>[true], 1), (first: 0, last: 1));
      expect(terminalLinkRun(const <String>['ver HTTPS://X.DEV/', 'a fin'], const <bool>[true], 0), (first: 0, last: 1));
    });

    test('text that only fills the width is told apart from the row under it', () {
      const List<String> lines = <String>['palabras hasta el mismo borde', 'https://x.dev/a sigue'];
      expect(terminalLinkRun(lines, const <bool>[true], 0), (first: 0, last: 0));
      expect(terminalLinkRun(lines, const <bool>[true], 1), (first: 1, last: 1));
      // A link earlier on the row that ended before the edge does not count.
      const List<String> ended = <String>['ver https://x.dev/a y mas texto', 'abajo'];
      expect(terminalLinkRun(ended, const <bool>[true], 0), (first: 0, last: 0));
      expect(terminalLinkRun(ended, const <bool>[true], 1), (first: 1, last: 1));
    });

    test('a link that reaches the edge is not glued to what cannot go on a link', () {
      for (final String below in <String>['"cita"', "'x'", '<b>', '`x`', ' sangrado', '│ marco', '\uE0B0 prompt', '']) {
        final List<String> lines = <String>['ir https://x.dev/aaaa', below];
        expect(terminalLinkRun(lines, const <bool>[true], 0), (first: 0, last: 0), reason: '«$below»');
        expect(terminalLinkAt(lines.sublist(0, 1), 0, 5)!.url, 'https://x.dev/aaaa', reason: '«$below»');
      }
    });

    test('rows the terminal wrapped itself are never cut apart', () {
      const List<String> lines = <String>['palabras hasta el mismo borde', 'y siguen aqui', 'tercera'];
      expect(terminalLinkRun(lines, const <bool>[false, false], 1), (first: 0, last: 2));
      // Wrapped by the terminal, then a guess that does not hold, then a wrap.
      const List<String> mixed = <String>['uno', 'dos hasta el borde', 'tres', 'cuatro'];
      expect(terminalLinkRun(mixed, const <bool>[false, true, false], 0), (first: 0, last: 1));
      expect(terminalLinkRun(mixed, const <bool>[false, true, false], 1), (first: 0, last: 1));
      expect(terminalLinkRun(mixed, const <bool>[false, true, false], 3), (first: 2, last: 3));
      // The link starts on a row the terminal wrapped and is cut by a guess.
      const List<String> link = <String>['ver https://x.', 'dev/aaaaaaaaaa', 'bbb fin'];
      expect(terminalLinkRun(link, const <bool>[false, true], 2), (first: 0, last: 2));
    });

    test('one row, and a row asked below a cut', () {
      expect(terminalLinkRun(const <String>['solo'], const <bool>[], 0), (first: 0, last: 0));
      const List<String> lines = <String>['a', 'b', 'ir https://x.dev/aa', 'bb fin'];
      expect(terminalLinkRun(lines, const <bool>[true, true, true], 3), (first: 2, last: 3));
      expect(terminalLinkRun(lines, const <bool>[true, true, true], 0), (first: 0, last: 0));
    });

    test('known limit: a link that ends exactly at the edge with text right under it reads as one link', () {
      // Nothing on the screen tells this apart from a link cut by the edge.
      // The pane tints these very cells before any click.
      const List<String> lines = <String>['ir https://x.dev/abc', 'Done. sigue'];
      expect(terminalLinkRun(lines, const <bool>[true], 0), (first: 0, last: 1));
      final TerminalLink link = terminalLinkAt(lines, 0, 5)!;
      expect(link.url, 'https://x.dev/abcDone');
      expect((link.endRow, link.endCol), (1, 4));
    });

    test('what can go on a link is exactly what the link pattern accepts', () {
      const String head = 'https://x.dev/a';
      for (int c = 0; c <= 0xFFFF; c++) {
        final String ch = String.fromCharCode(c);
        final bool inPattern = terminalUrlCovers(<String>['$head${ch}b'], 0, head.length + 1);
        final bool joined = terminalLinkRun(<String>[head, '${ch}b'], const <bool>[true], 0).last == 1;
        if (joined != inPattern) fail('U+${c.toRadixString(16)}: pattern $inPattern, run $joined');
      }
    });

    test('terminalLinkGoesOn: an empty cell, blanks, quotes and frames do not continue a link', () {
      for (final int c in <int>[0, 0x20, 0xA0, 0x22, 0x27, 0x3C, 0x3E, 0x60, 0x2502, 0xE0B0, 0x3000]) {
        expect(terminalLinkGoesOn(c), isFalse, reason: 'U+${c.toRadixString(16)}');
      }
      for (final int c in <int>[0x61, 0x2F, 0x25, 0x3F, 0xF1, 0x65E5, 0x1F680]) {
        expect(terminalLinkGoesOn(c), isTrue, reason: 'U+${c.toRadixString(16)}');
      }
    });
  });

  test('firstTerminalUrl: the first link of a text, trimmed', () {
    expect(firstTerminalUrl('mira (https://x.dev/a). y https://y.dev'), 'https://x.dev/a');
    expect(firstTerminalUrl('https:// y luego http://b.localhost,'), 'http://b.localhost');
    expect(firstTerminalUrl('sin enlaces /home/u/a.txt'), isNull);
    expect(firstTerminalUrl(''), isNull);
  });

  test('terminalLinkInk: blanks, frames and prompt glyphs are not part of a link', () {
    expect(terminalLinkInk(0), isFalse);
    expect(terminalLinkInk(0x20), isFalse);
    expect(terminalLinkInk(0xA0), isFalse);
    expect(terminalLinkInk(0x2502), isFalse);
    expect(terminalLinkInk(0x2588), isFalse);
    expect(terminalLinkInk(0xE0B0), isFalse);
    expect(terminalLinkInk(0x61), isTrue);
    expect(terminalLinkInk(0x2F), isTrue);
  });

  group('TerminalRowText: cells and string positions', () {
    test('plain text: one cell, one position; empty cells read as spaces', () {
      final TerminalRowText row = rowOf(cellsOf('ab', pad: 2) + cellsOf('cd'));
      expect(row.text, 'ab  cd');
      for (int i = 0; i < 6; i++) {
        expect(row.indexOfCell(i), i);
        expect(row.cellOfIndex(i), i);
      }
      expect(row.indexOfCell(6), 6, reason: 'past the row');
      expect(row.cellOfIndex(6), 6, reason: 'the end of the text');
      expect(row.indexOfCell(-3), 0);
    });

    test('text placed with cursor moves is not glued to the link before it', () {
      // «https://x.dev/a», two cells never written, then «next».
      final TerminalRowText row = rowOf(cellsOf('https://x.dev/a', pad: 2) + cellsOf('next'));
      expect(terminalLinkAt(<String>[row.text], 0, row.indexOfCell(3))?.url, 'https://x.dev/a');
    });

    test('wide glyphs before a link: the column still lands on it', () {
      const Set<int> wide = <int>{0x65E5, 0x672C}; // 日 本
      final TerminalRowText row = rowOf(cellsOf('日本 https://x.dev/a.', wide: wide, pad: 3));
      expect(row.text, '日本 https://x.dev/a.   ');
      // 日 takes cells 0-1, 本 cells 2-3, the blank cell 4, the link starts at 5.
      expect(row.indexOfCell(0), 0);
      expect(row.indexOfCell(1), 0, reason: 'second half of 日');
      expect(row.indexOfCell(3), 1, reason: 'second half of 本');
      expect(row.indexOfCell(5), 3);
      expect(row.cellOfIndex(3), 5);

      final TerminalLink link = terminalLinkAt(<String>[row.text], 0, row.indexOfCell(9))!;
      expect(link.url, 'https://x.dev/a');
      expect(row.cellOfIndex(link.startCol), 5);
      expect(row.cellOfIndex(link.endCol), 5 + 'https://x.dev/a'.length);
      // The cell before the link is the blank, and it reports nothing.
      expect(terminalLinkAt(<String>[row.text], 0, row.indexOfCell(4)), isNull);
    });

    test('an emoji (two UTF-16 units, two cells) before a link', () {
      const int rocket = 0x1F680;
      final TerminalRowText row = rowOf(cellsOf('🚀 https://x.dev/a', wide: const <int>{rocket}));
      expect(row.text.length, 2 + 1 + 'https://x.dev/a'.length);
      expect(row.indexOfCell(0), 0);
      expect(row.indexOfCell(1), 0, reason: 'second half of the emoji');
      expect(row.indexOfCell(3), 3, reason: 'the h of https');
      final TerminalLink link = terminalLinkAt(<String>[row.text], 0, row.indexOfCell(3))!;
      expect(link.url, 'https://x.dev/a');
      expect(row.cellOfIndex(link.startCol), 3);
      expect(row.cellOfIndex(link.endCol), 3 + 'https://x.dev/a'.length);
    });

    test('an empty row', () {
      final TerminalRowText row = rowOf(const <(int, int)>[]);
      expect(row.text, '');
      expect(row.indexOfCell(0), 0);
      expect(row.cellOfIndex(0), 0);
    });
  });
}
