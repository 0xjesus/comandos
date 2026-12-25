/// Transforms raw AI markdown replies (code blocks, diffs, stack traces,
/// tables, file paths, hashes, URLs) into crisp spoken Spanish chunks.
///
/// First chunk is capped at <= 120 chars for low time-to-first-audio (~2 s on
/// `edge-tts`); subsequent chunks pack to 150–300 chars. Replies longer than
/// ~1,200 speakable chars are summarized unless [full] is true (`repetir
/// completo`).
class SpeakableReply {
  const SpeakableReply({required this.chunks, required this.summarized, required this.omittedSentences});

  final List<String> chunks;
  final bool summarized;
  final int omittedSentences;

  bool get isEmpty => chunks.isEmpty;
  String get fullText => chunks.join(' ');
}

final RegExp _ansiRe = RegExp(r'\x1B\[[0-?]*[ -/]*[@-~]');
final RegExp _fenceRe = RegExp(r'```([a-zA-Z0-9_+-]*)\n([\s\S]*?)```');
final RegExp _mdLinkRe = RegExp(r'\[([^\]]+)\]\((https?://[^)\s]+|file://[^)\s]+)\)');
final RegExp _bareUrlRe = RegExp(r'https?://([a-zA-Z0-9.-]+)(?:/[^\s)>,;]*)?');
final RegExp _inlineCodeRe = RegExp(r'`([^`\n]+)`');
final RegExp _uuidRe = RegExp(r'\b[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\b');
final RegExp _hexHashRe = RegExp(r'\b[0-9a-fA-F]{12,}\b');
final RegExp _base64Re = RegExp(r'\b[A-Za-z0-9+/]{36,}={0,2}\b');
final RegExp _filePathRe = RegExp(
  r'(?:[A-Za-z]:)?(?:~|\.{1,2})?(?:/[\w.@-]+)+/([\w@-]+)\.([a-zA-Z0-9]{1,8})(?::(\d+)(?:-\d+)?)?',
);
final RegExp _stackLineRe = RegExp(
  r'^\s*(?:at\s+\S+|File\s+"[^"]+",\s+line\s+\d+|#\d+\s+\S+|\d+:\s+0x[0-9a-f]+|caused by:)',
  caseSensitive: false,
);

const Map<String, String> _langNames = <String, String>{
  'rs': 'Rust',
  'rust': 'Rust',
  'dart': 'Dart',
  'kt': 'Kotlin',
  'kotlin': 'Kotlin',
  'py': 'Python',
  'python': 'Python',
  'ts': 'TypeScript',
  'typescript': 'TypeScript',
  'js': 'JavaScript',
  'javascript': 'JavaScript',
  'sh': 'shell',
  'bash': 'bash',
  'zsh': 'shell',
  'sql': 'SQL',
  'json': 'JSON',
  'yaml': 'YAML',
  'yml': 'YAML',
  'xml': 'XML',
  'html': 'HTML',
  'css': 'CSS',
};

String _humanizeIdentifier(String raw) {
  final String trimmed = raw.trim();
  // Short file path inside backticks.
  if (_filePathRe.hasMatch(trimmed)) return _replacePaths(trimmed);
  final String splitCamel = trimmed.replaceAllMapped(
    RegExp(r'([a-z0-9])([A-Z])'),
    (Match m) => '${m.group(1)} ${m.group(2)!.toLowerCase()}',
  );
  return splitCamel.replaceAll(RegExp(r'[_/]+'), ' ').replaceAll(RegExp(r'\s+'), ' ').trim();
}

String _replacePaths(String input) => input.replaceAllMapped(_filePathRe, (Match m) {
      final String base = _humanizeIdentifier(m.group(1)!);
      final String ext = m.group(2)!;
      final String? line = m.group(3);
      return line != null ? '$base punto $ext, línea $line' : '$base punto $ext';
    });

String _collapseTablesAndTraces(String input) {
  final List<String> lines = input.split('\n');
  final List<String> out = <String>[];
  int i = 0;
  while (i < lines.length) {
    final String line = lines[i].trim();
    // Markdown table block (at least 2 rows starting/ending with |).
    if (line.startsWith('|') && line.endsWith('|') && line.length > 2) {
      int rows = 0;
      while (i < lines.length && lines[i].trim().startsWith('|') && lines[i].trim().endsWith('|')) {
        final String cur = lines[i].trim();
        final bool isSep = RegExp(r'^\|[\s:|-]+\|$').hasMatch(cur);
        if (!isSep) rows++;
        i++;
      }
      final int dataRows = rows > 1 ? rows - 1 : rows;
      out.add(dataRows == 1 ? 'Tabla de 1 fila.' : 'Tabla de $dataRows filas.');
      continue;
    }

    // Stack trace run (3+ consecutive stack frames).
    if (_stackLineRe.hasMatch(lines[i])) {
      int start = i;
      while (i < lines.length && (_stackLineRe.hasMatch(lines[i]) || lines[i].trim().isEmpty)) {
        i++;
      }
      final int frameCount = lines.sublist(start, i).where((String l) => _stackLineRe.hasMatch(l)).length;
      if (frameCount >= 3) {
        out.add('Traza de $frameCount líneas.');
        continue;
      }
      for (int k = start; k < i; k++) {
        out.add(lines[k]);
      }
      continue;
    }

    out.add(lines[i]);
    i++;
  }
  return out.join('\n');
}

/// Converts raw markdown into clean spoken Spanish text.
String speakableText(String markdown) {
  String s = markdown.replaceAll(_ansiRe, '').replaceAll('\r\n', '\n').replaceAll('\r', '\n');

  // 1. Fenced code blocks.
  s = s.replaceAllMapped(_fenceRe, (Match m) {
    final String langRaw = (m.group(1) ?? '').trim().toLowerCase();
    final String body = (m.group(2) ?? '').trim();
    if (body.isEmpty) return '';
    final List<String> lines = body.split('\n').where((String l) => l.trim().isNotEmpty).toList();
    if (langRaw == 'diff' || langRaw == 'patch') {
      return lines.length == 1 ? 'Diff de 1 línea.' : 'Diff de ${lines.length} líneas.';
    }
    if (lines.length == 1 && lines.first.trim().length <= 60) {
      return 'Comando: ${lines.first.trim()}.';
    }
    final String lang = _langNames[langRaw] ?? '';
    final String where = lang.isEmpty ? '' : ' en $lang';
    return 'Bloque de código$where, ${lines.length} líneas.';
  });

  // 2. Tables and stack traces.
  s = _collapseTablesAndTraces(s);

  // 3. Links and bare URLs.
  s = s.replaceAllMapped(_mdLinkRe, (Match m) => m.group(1)!.trim());
  s = s.replaceAllMapped(_bareUrlRe, (Match m) => 'enlace a ${m.group(1)}');

  // 4. Inline code.
  s = s.replaceAllMapped(_inlineCodeRe, (Match m) => _humanizeIdentifier(m.group(1)!));

  // 5. File paths outside backticks.
  s = _replacePaths(s);

  // 6. Strip markdown formatting markers and turn headings/bullets into sentences.
  final List<String> cleanedLines = <String>[];
  for (String line in s.split('\n')) {
    line = line.trim();
    if (line.isEmpty) continue;
    if (RegExp(r'^[-*_]{3,}$').hasMatch(line)) continue;
    line = line.replaceFirst(RegExp(r'^#{1,6}\s+'), '');
    line = line.replaceFirst(RegExp(r'^>+\s*'), '');
    final bool bullet = RegExp(r'^(?:[-*+•]|\d+[.)])\s+').hasMatch(line);
    if (bullet) {
      line = line.replaceFirst(RegExp(r'^(?:[-*+•]|\d+[.)])\s+'), '');
    }
    line = line.replaceAll(RegExp(r'[*_~]+'), '');
    line = line.trim();
    if (line.isEmpty) continue;
    if (bullet && !RegExp(r'[.!?…:]$').hasMatch(line)) {
      line = '$line.';
    }
    cleanedLines.add(line);
  }
  s = cleanedLines.join(' ');

  // 7. Strip hashes, UUIDs, base64 noise.
  s = s.replaceAll(_uuidRe, '').replaceAll(_base64Re, '').replaceAll(_hexHashRe, '');

  // 8. Small symbol table.
  s = s
      .replaceAll('→', ' hacia ')
      .replaceAll('->', ' hacia ')
      .replaceAll('=>', ' da ')
      .replaceAll('&&', ' y ')
      .replaceAll('!=', ' distinto de ')
      .replaceAll('>=', ' mayor o igual a ')
      .replaceAll('<=', ' menor o igual a ')
      .replaceAll('✓', ' listo ')
      .replaceAll('✅', ' listo ')
      .replaceAll('✗', ' falló ')
      .replaceAll('❌', ' falló ');

  return s.replaceAll(RegExp(r'\s+'), ' ').replaceAll(RegExp(r'\s+([.,;:!?])'), r'$1').trim();
}

const Set<String> _abbrevs = <String>{'dr', 'dra', 'sr', 'sra', 'srta', 'ej', 'etc', 'vs', 'aprox', 'min', 'max', 'num'};

/// Splits [text] into sentences without breaking decimals (`1.5`), versions
/// (`0.10.6`), or common abbreviations (`ej.`, `etc.`).
List<String> splitSentences(String text) {
  final String clean = text.trim();
  if (clean.isEmpty) return const <String>[];
  final List<String> out = <String>[];
  int start = 0;
  for (int i = 0; i < clean.length; i++) {
    final String ch = clean[i];
    if (ch != '.' && ch != '!' && ch != '?' && ch != '…') continue;
    final bool atEnd = i == clean.length - 1;
    final bool followedBySpace = !atEnd && clean[i + 1] == ' ';
    if (!atEnd && !followedBySpace) continue;

    if (ch == '.') {
      // Guard decimals / versions: digit before and digit after, or token like v0.10.
      if (i > 0 && i + 2 < clean.length && RegExp(r'\d').hasMatch(clean[i - 1]) && RegExp(r'\d').hasMatch(clean[i + 1])) {
        continue;
      }
      // Guard abbreviations.
      final String before = clean.substring(start, i).trim();
      final String lastWord = before.split(RegExp(r'\s+')).last.toLowerCase().replaceAll(RegExp(r'[^a-z]'), '');
      if (_abbrevs.contains(lastWord)) continue;
    }

    final String sentence = clean.substring(start, i + 1).trim();
    if (sentence.isNotEmpty) out.add(sentence);
    start = i + 1;
    while (start < clean.length && clean[start] == ' ') {
      start++;
    }
  }
  if (start < clean.length) {
    final String tail = clean.substring(start).trim();
    if (tail.isNotEmpty) out.add(tail);
  }
  return out;
}

/// Prepares chunked spoken output ready for low-latency prefetch TTS.
SpeakableReply buildSpeakableReply(
  String markdown, {
  bool full = false,
  int maxSummaryChars = 1200,
  int firstChunkMaxChars = 120,
  int chunkMaxChars = 280,
}) {
  final String text = speakableText(markdown);
  if (text.isEmpty) {
    return const SpeakableReply(chunks: <String>[], summarized: false, omittedSentences: 0);
  }

  List<String> sentences = splitSentences(text);
  bool summarized = false;
  int omitted = 0;

  if (!full && text.length > maxSummaryChars && sentences.length > 4) {
    final List<String> head = <String>[];
    int headLen = 0;
    int idx = 0;
    while (idx < sentences.length - 1 && (head.isEmpty || headLen + sentences[idx].length <= 600)) {
      head.add(sentences[idx]);
      headLen += sentences[idx].length + 1;
      idx++;
    }
    final String tail = sentences.last;
    omitted = (sentences.length - 1) - idx;
    if (omitted > 0) {
      summarized = true;
      sentences = <String>[
        ...head,
        omitted == 1
            ? 'Omito 1 oración. Di repetir completo para oírlo todo.'
            : 'Omito $omitted oraciones. Di repetir completo para oírlo todo.',
        tail,
      ];
    }
  }

  final List<String> chunks = <String>[];
  StringBuffer buf = StringBuffer();
  for (final String s in sentences) {
    final int limit = chunks.isEmpty ? firstChunkMaxChars : chunkMaxChars;
    if (buf.isEmpty) {
      if (s.length <= limit) {
        buf.write(s);
      } else {
        // Split very long first sentence at comma/clause boundary for fast TTFA.
        for (final String piece in _splitLongSentence(s, limit)) {
          chunks.add(piece);
        }
      }
    } else if (buf.length + 1 + s.length <= limit) {
      buf.write(' ');
      buf.write(s);
    } else {
      chunks.add(buf.toString().trim());
      buf = StringBuffer();
      if (s.length <= chunkMaxChars) {
        buf.write(s);
      } else {
        for (final String piece in _splitLongSentence(s, chunkMaxChars)) {
          chunks.add(piece);
        }
      }
    }
  }
  if (buf.isNotEmpty) chunks.add(buf.toString().trim());
  return SpeakableReply(chunks: chunks, summarized: summarized, omittedSentences: omitted);
}

List<String> _splitLongSentence(String sentence, int maxChars) {
  final List<String> out = <String>[];
  String rest = sentence.trim();
  while (rest.length > maxChars) {
    int cut = rest.lastIndexOf(RegExp(r'[,;:]\s'), maxChars);
    if (cut < maxChars ~/ 3) {
      cut = rest.lastIndexOf(' ', maxChars);
    }
    if (cut <= 0) cut = maxChars;
    out.add(rest.substring(0, cut).trim());
    rest = rest.substring(cut).replaceFirst(RegExp(r'^[,;:\s]+'), '').trim();
  }
  if (rest.isNotEmpty) out.add(rest);
  return out;
}
