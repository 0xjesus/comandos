/// Web links in terminal text: where one is, and what exactly it opens.
///
/// Pure Dart (no Flutter, no xterm) so every rule here is a plain unit test.
/// The pane turns its buffer lines into [TerminalRowText] and asks
/// [terminalLinkAt] what sits under a cell.
library;

import 'dart:typed_data';

/// `http://` and `https://` up to the first character that cannot be part of
/// a link printed in a terminal: blanks, quotes, angle brackets, backticks,
/// the box and block glyphs TUIs frame text with (U+2500..U+259F) and the
/// private-use glyphs of prompt fonts (U+E000..U+F8FF).
final RegExp _urlRe = RegExp(
  r'https?://[^\s<>"\x27`\u2500-\u259F\uE000-\uF8FF]+',
  caseSensitive: false,
);

/// Punctuation that ends a sentence, not a link: `. , ; : ! ? ' " * …`.
const Set<int> _tailPunct = <int>{0x2E, 0x2C, 0x3B, 0x3A, 0x21, 0x3F, 0x27, 0x22, 0x2A, 0x2026};

/// [raw] without the punctuation that follows a link in running text.
///
/// A closing `)`, `]` or `}` stays only while it closes one opened inside the
/// link, so `https://es.wikipedia.org/wiki/A_(b)` is kept whole and
/// `(see https://x.dev/a).` loses `).`.
String trimUrlTail(String raw) {
  // Opening minus closing brackets over what is still kept.
  int round = 0;
  int square = 0;
  int curly = 0;
  for (int i = 0; i < raw.length; i++) {
    switch (raw.codeUnitAt(i)) {
      case 0x28:
        round++;
      case 0x29:
        round--;
      case 0x5B:
        square++;
      case 0x5D:
        square--;
      case 0x7B:
        curly++;
      case 0x7D:
        curly--;
    }
  }
  int end = raw.length;
  while (end > 0) {
    final int c = raw.codeUnitAt(end - 1);
    if (c == 0x29) {
      if (round >= 0) break;
      round++;
    } else if (c == 0x5D) {
      if (square >= 0) break;
      square++;
    } else if (c == 0x7D) {
      if (curly >= 0) break;
      curly++;
    } else if (!_tailPunct.contains(c)) {
      break;
    }
    end--;
  }
  return end == raw.length ? raw : raw.substring(0, end);
}

/// A link found in a run of terminal lines.
///
/// Positions are `(row, index)` into the lines given to [terminalLinkAt],
/// where `index` counts UTF-16 units of that line's text. The end is
/// exclusive and never sits at index 0 of a row: a link that ends with a row
/// ends at that row's length.
class TerminalLink {
  const TerminalLink({
    required this.url,
    required this.startRow,
    required this.startCol,
    required this.endRow,
    required this.endCol,
  });

  /// What opens: the text of the link without trailing punctuation.
  final String url;
  final int startRow;
  final int startCol;
  final int endRow;
  final int endCol;

  @override
  String toString() => 'TerminalLink($url, $startRow:$startCol..$endRow:$endCol)';
}

/// The raw match (trailing punctuation included) that covers `(row, col)` of
/// [lines] read as one unbroken text; null when there is none.
({int start, String raw, List<int> starts})? _rawAt(List<String> lines, int row, int col) {
  if (row < 0 || row >= lines.length) return null;
  if (col < 0 || col >= lines[row].length) return null;
  final List<int> starts = List<int>.filled(lines.length + 1, 0);
  for (int i = 0; i < lines.length; i++) {
    starts[i + 1] = starts[i] + lines[i].length;
  }
  final String joined = lines.length == 1 ? lines[0] : lines.join();
  final int pos = starts[row] + col;
  for (final RegExpMatch m in _urlRe.allMatches(joined)) {
    if (m.start > pos) break;
    if (pos < m.end) return (start: m.start, raw: m.group(0)!, starts: starts);
  }
  return null;
}

bool _opens(String url) {
  final Uri? uri = Uri.tryParse(url);
  return uri != null && uri.host.isNotEmpty;
}

final RegExp _schemeRe = RegExp('https?://', caseSensitive: false);

/// Whether the UTF-16 unit [c] can stand inside a link: every unit but the
/// ones [_urlRe] stops at. Kept equal to that class by a test.
bool _linkUnit(int c) {
  if (c <= 0x20) return c < 0x09 || (c > 0x0D && c != 0x20);
  if (c < 0x80) return c != 0x22 && c != 0x27 && c != 0x3C && c != 0x3E && c != 0x60;
  if (c >= 0x2500 && c <= 0x259F) return false;
  if (c >= 0xE000 && c <= 0xF8FF) return false;
  // The blanks of `\s` past ASCII.
  if (c >= 0x2000 && c <= 0x200A) return false;
  return c != 0xA0 &&
      c != 0x1680 &&
      c != 0x2028 &&
      c != 0x2029 &&
      c != 0x202F &&
      c != 0x205F &&
      c != 0x3000 &&
      c != 0xFEFF;
}

/// Whether rows [from]..[to] of [lines], read as one text, end inside a link:
/// from a `http(s)://` to their very end there is nothing a link cannot hold.
bool _endsInLink(List<String> lines, int from, int to) {
  String tail = '';
  for (int i = to; i >= from; i--) {
    final String line = lines[i];
    int cut = line.length;
    while (cut > 0 && _linkUnit(line.codeUnitAt(cut - 1))) {
      cut--;
    }
    tail = cut == 0 ? line + tail : line.substring(cut) + tail;
    if (cut > 0) break;
  }
  return _schemeRe.hasMatch(tail);
}

/// The rows of [lines] that are one line with row [row], when some of them
/// were taken for a continuation by a guess.
///
/// [guessed] has an entry per row but the last: true when the row below was
/// joined to it because this one is written up to the last column and the
/// next starts at the first (rows placed with cursor moves, as tmux does,
/// carry no wrap flag), false when the terminal itself wrapped it. A guess
/// stands only where a link is being cut by the edge: the rows so far end
/// inside a link and the next one starts with a character a link can hold.
/// Anywhere else the two rows are told apart, so text that merely fills the
/// width is never glued to its neighbour.
///
/// What a guess cannot tell: a link that ends exactly on the last column
/// with text right under it at the first reads the same as a link cut there
/// (`https://x.dev/abc` over `Done.` → `https://x.dev/abcDone`). The caller
/// tints exactly the cells of what would open before any click.
({int first, int last}) terminalLinkRun(List<String> lines, List<bool> guessed, int row) {
  int first = 0;
  for (int i = 0; i + 1 < lines.length; i++) {
    if (!guessed[i]) continue;
    final String next = lines[i + 1];
    if (next.isNotEmpty && _linkUnit(next.codeUnitAt(0)) && _endsInLink(lines, first, i)) continue;
    if (i >= row) return (first: first, last: i);
    first = i + 1;
  }
  return (first: first, last: lines.length - 1);
}

/// The link under `(row, col)`.
///
/// [lines] are the rows of one soft-wrapped line, top to bottom (a single
/// row when nothing wraps): a link cut by the right edge is read whole.
/// Null on blank cells, outside every link, on a bare `https://`, and on the
/// punctuation that only follows a link.
///
/// [moreBelow]: the line goes on below [lines]. A link that runs to the very
/// end of them is then cut short, and is not reported: half a link opens the
/// wrong page.
TerminalLink? terminalLinkAt(List<String> lines, int row, int col, {bool moreBelow = false}) {
  final ({int start, String raw, List<int> starts})? hit = _rawAt(lines, row, col);
  if (hit == null) return null;
  if (moreBelow && hit.start + hit.raw.length == hit.starts[lines.length]) return null;
  final String url = trimUrlTail(hit.raw);
  final int end = hit.start + url.length;
  if (hit.starts[row] + col >= end || !_opens(url)) return null;
  int startRow = 0;
  while (hit.starts[startRow + 1] <= hit.start) {
    startRow++;
  }
  // The row of the last character, so the end never lands on index 0.
  int endRow = startRow;
  while (hit.starts[endRow + 1] < end) {
    endRow++;
  }
  return TerminalLink(
    url: url,
    startRow: startRow,
    startCol: hit.start - hit.starts[startRow],
    endRow: endRow,
    endCol: end - hit.starts[endRow],
  );
}

/// Whether `(row, col)` is inside a link or on the punctuation trimmed from
/// its end. Lets the caller keep `//host/path.` from being read as a file
/// path when the pointer rests on that last dot.
bool terminalUrlCovers(List<String> lines, int row, int col) => _rawAt(lines, row, col) != null;

/// The first link in [text] (a selection, for instance), trimmed; null
/// without one.
String? firstTerminalUrl(String text) {
  for (final RegExpMatch m in _urlRe.allMatches(text)) {
    final String url = trimUrlTail(m.group(0)!);
    if (_opens(url)) return url;
  }
  return null;
}

/// Whether the glyph [codePoint] can be part of a link: not blank, not a
/// frame or block glyph, not a private-use prompt glyph.
bool terminalLinkInk(int codePoint) {
  if (codePoint <= 0x20 || codePoint == 0x7F || codePoint == 0xA0) return false;
  if (codePoint >= 0x2500 && codePoint <= 0x259F) return false;
  if (codePoint >= 0xE000 && codePoint <= 0xF8FF) return false;
  return true;
}

/// Whether a link cut by the right edge can go on with the glyph
/// [codePoint] at the first column of the next row.
bool terminalLinkGoesOn(int codePoint) => terminalLinkInk(codePoint) && _linkUnit(codePoint);

/// The text of one terminal row and the cell each of its characters is
/// drawn in.
///
/// An empty cell reads as a space, so text placed with cursor moves is never
/// glued to its neighbour. A wide glyph takes two cells and an astral one two
/// UTF-16 units, so neither the column nor the string index can stand in for
/// the other: [indexOfCell] and [cellOfIndex] translate.
class TerminalRowText {
  TerminalRowText._(this.text, this._cells);

  /// Reads [length] cells. [codePointAt] is 0 for an empty cell and
  /// [widthAt] is 2 for a glyph that also takes the next cell.
  factory TerminalRowText.fromCells(
    int length,
    int Function(int cell) codePointAt,
    int Function(int cell) widthAt,
  ) {
    final StringBuffer text = StringBuffer();
    final List<int> cells = <int>[];
    int i = 0;
    while (i < length) {
      final int codePoint = codePointAt(i);
      if (codePoint == 0) {
        text.writeCharCode(0x20);
        cells.add(i);
        i++;
        continue;
      }
      text.writeCharCode(codePoint);
      cells.add(i);
      if (codePoint > 0xFFFF) cells.add(i);
      i += widthAt(i) == 2 ? 2 : 1;
    }
    // One past the last character: the cell where the text ends.
    cells.add(length);
    return TerminalRowText._(text.toString(), Int32List.fromList(cells));
  }

  final String text;
  final Int32List _cells;

  /// Index in [text] of the character drawn at [cell] (either half of a wide
  /// glyph, the first unit of an astral one); `text.length` past the row.
  int indexOfCell(int cell) {
    final int n = text.length;
    if (cell < 0) return 0;
    if (cell >= _cells[n]) return n;
    int at = 0;
    for (int i = 0; i < n; i++) {
      if (_cells[i] > cell) break;
      if (i == 0 || _cells[i] != _cells[i - 1]) at = i;
    }
    return at;
  }

  /// The cell where the character at [index] starts; for `text.length`, the
  /// cell right after the last character.
  int cellOfIndex(int index) => _cells[index.clamp(0, text.length)];
}
