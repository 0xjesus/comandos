import 'package:flutter/painting.dart';

import '../../ui/palettes.dart';
import '../../ui/theme.dart';

/// What a piece of highlighted code is (`comandos_core::chat_markdown::Tok`).
enum Tok { plain, keyword, string, number, comment, function, kind, added, removed, meta }

enum _Lang {
  rust,
  js,
  jsx,
  python,
  shell,
  json,
  yaml,
  toml,
  conf,
  go,
  clike,
  sql,
  css,
  markup,
  graphql,
  ruby,
  markdown,
  diff,
  plain,
}

_Lang _langOf(String name, String body) => switch (name) {
      'rust' || 'rs' => _Lang.rust,
      'jsx' || 'tsx' => _Lang.jsx,
      'js' || 'javascript' || 'ts' || 'typescript' || 'mjs' || 'cjs' => _Lang.js,
      'py' || 'python' || 'python3' => _Lang.python,
      'sh' || 'bash' || 'zsh' || 'shell' || 'console' || 'shellsession' || 'fish' => _Lang.shell,
      'json' || 'jsonc' || 'json5' || 'jsonl' => _Lang.json,
      'yaml' || 'yml' => _Lang.yaml,
      'toml' => _Lang.toml,
      'ini' || 'env' || 'dotenv' || 'conf' || 'nginx' || 'dockerfile' || 'make' || 'makefile' => _Lang.conf,
      'go' || 'golang' => _Lang.go,
      'c' || 'h' || 'cpp' || 'c++' || 'hpp' || 'java' || 'kotlin' || 'kt' || 'swift' || 'cs' || 'csharp' || 'dart' || 'php' || 'scala' =>
        _Lang.clike,
      'sql' || 'psql' || 'sqlite' || 'postgres' || 'postgresql' || 'mysql' => _Lang.sql,
      'css' || 'scss' || 'less' => _Lang.css,
      'html' || 'xml' || 'svg' || 'vue' || 'svelte' => _Lang.markup,
      'graphql' || 'gql' => _Lang.graphql,
      'rb' || 'ruby' => _Lang.ruby,
      'md' || 'markdown' => _Lang.markdown,
      'diff' || 'patch' => _Lang.diff,
      '' when _looksLikeDiff(body) => _Lang.diff,
      _ => _Lang.plain,
    };

bool _looksLikeDiff(String body) {
  final List<String> lines = body.split('\n').where((String l) => l.isNotEmpty).toList();
  return lines.any((String l) => l.startsWith('@@') || l.startsWith('+++ ') || l.startsWith('--- ')) &&
      lines.every((String l) =>
          l.startsWith('+') || l.startsWith('-') || l.startsWith(' ') || l.startsWith('@') || l.startsWith('diff ') || l.startsWith('index '));
}

const Map<_Lang, Set<String>> _keywords = <_Lang, Set<String>>{
  _Lang.rust: <String>{
    'as', 'async', 'await', 'break', 'const', 'continue', 'crate', 'dyn', 'else', 'enum', 'extern', 'false', 'fn', 'for', 'if',
    'impl', 'in', 'let', 'loop', 'match', 'mod', 'move', 'mut', 'pub', 'ref', 'return', 'self', 'Self', 'static', 'struct',
    'super', 'trait', 'true', 'type', 'unsafe', 'use', 'where', 'while', 'Some', 'None', 'Ok', 'Err',
  },
  _Lang.js: <String>{
    'async', 'await', 'break', 'case', 'catch', 'class', 'const', 'continue', 'default', 'delete', 'do', 'else', 'export',
    'extends', 'false', 'finally', 'for', 'from', 'function', 'if', 'import', 'in', 'instanceof', 'let', 'new', 'null', 'of',
    'return', 'static', 'super', 'switch', 'this', 'throw', 'true', 'try', 'typeof', 'undefined', 'var', 'void', 'while',
    'yield', 'interface', 'type', 'enum', 'implements', 'readonly', 'as', 'declare', 'namespace', 'private', 'public',
    'protected', 'satisfies',
  },
  _Lang.jsx: <String>{
    'async', 'await', 'break', 'case', 'catch', 'class', 'const', 'continue', 'default', 'delete', 'do', 'else', 'export',
    'extends', 'false', 'finally', 'for', 'from', 'function', 'if', 'import', 'in', 'instanceof', 'let', 'new', 'null', 'of',
    'return', 'static', 'super', 'switch', 'this', 'throw', 'true', 'try', 'typeof', 'undefined', 'var', 'void', 'while',
    'yield', 'interface', 'type', 'enum', 'implements', 'readonly', 'as', 'declare', 'namespace', 'private', 'public',
    'protected', 'satisfies',
  },
  _Lang.python: <String>{
    'and', 'as', 'assert', 'async', 'await', 'break', 'class', 'continue', 'def', 'del', 'elif', 'else', 'except', 'False',
    'finally', 'for', 'from', 'global', 'if', 'import', 'in', 'is', 'lambda', 'None', 'nonlocal', 'not', 'or', 'pass',
    'raise', 'return', 'True', 'try', 'while', 'with', 'yield', 'self', 'match', 'case',
  },
  _Lang.shell: <String>{
    'if', 'then', 'else', 'elif', 'fi', 'for', 'while', 'until', 'do', 'done', 'case', 'esac', 'in', 'function', 'return',
    'export', 'local', 'readonly', 'set', 'unset', 'exit', 'source', 'trap', 'shift',
  },
  _Lang.json: <String>{'true', 'false', 'null'},
  _Lang.yaml: <String>{'true', 'false', 'null', 'yes', 'no', 'on', 'off'},
  _Lang.toml: <String>{'true', 'false', 'null', 'yes', 'no', 'on', 'off'},
  _Lang.conf: <String>{'true', 'false', 'null', 'yes', 'no', 'on', 'off'},
  _Lang.go: <String>{
    'break', 'case', 'chan', 'const', 'continue', 'default', 'defer', 'else', 'fallthrough', 'for', 'func', 'go', 'goto', 'if',
    'import', 'interface', 'map', 'package', 'range', 'return', 'select', 'struct', 'switch', 'type', 'var', 'nil', 'true',
    'false',
  },
  _Lang.clike: <String>{
    'auto', 'break', 'case', 'catch', 'class', 'const', 'continue', 'default', 'delete', 'do', 'else', 'enum', 'extends',
    'extern', 'false', 'final', 'for', 'fun', 'func', 'if', 'implements', 'import', 'include', 'interface', 'let', 'namespace',
    'new', 'null', 'nullptr', 'override', 'package', 'private', 'protected', 'public', 'return', 'static', 'struct', 'switch',
    'template', 'this', 'throw', 'true', 'try', 'typedef', 'using', 'val', 'var', 'virtual', 'void', 'while', 'self',
  },
  _Lang.sql: <String>{
    'select', 'from', 'where', 'insert', 'into', 'values', 'update', 'set', 'delete', 'join', 'left', 'right', 'inner', 'outer',
    'on', 'group', 'by', 'order', 'limit', 'offset', 'having', 'create', 'table', 'index', 'view', 'drop', 'alter', 'add',
    'primary', 'key', 'foreign', 'references', 'not', 'null', 'and', 'or', 'as', 'distinct', 'union', 'all', 'case', 'when',
    'then', 'else', 'end', 'in', 'is', 'like', 'exists', 'default', 'begin', 'commit', 'with', 'returning', 'asc', 'desc',
  },
  _Lang.graphql: <String>{
    'query', 'mutation', 'subscription', 'fragment', 'on', 'type', 'interface', 'union', 'enum', 'input', 'scalar', 'extend',
    'implements', 'directive', 'schema', 'true', 'false', 'null', 'repeatable',
  },
  _Lang.ruby: <String>{
    'alias', 'and', 'begin', 'break', 'case', 'class', 'def', 'defined?', 'do', 'else', 'elsif', 'end', 'ensure', 'false',
    'for', 'if', 'in', 'module', 'next', 'nil', 'not', 'or', 'redo', 'rescue', 'retry', 'return', 'self', 'super', 'then',
    'true', 'undef', 'unless', 'until', 'when', 'while', 'yield', 'require', 'require_relative', 'attr_reader', 'attr_writer',
    'attr_accessor', 'private', 'protected', 'public',
  },
};

final RegExp _letter = RegExp(r'^\p{L}$', unicode: true);
final RegExp _alnum = RegExp(r'^[\p{L}\p{N}]$', unicode: true);
final RegExp _upper = RegExp(r'^\p{Lu}$', unicode: true);
final RegExp _space = RegExp(r'^\s$', unicode: true);

bool _isDigit(int c) => c >= 0x30 && c <= 0x39;
bool _isAsciiAlpha(int c) => (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A);
bool _isAsciiAlnum(int c) => _isDigit(c) || _isAsciiAlpha(c);
bool _isAlpha(int c) => _isAsciiAlpha(c) || (c > 127 && _letter.hasMatch(String.fromCharCode(c)));
bool _isAlnum(int c) => _isAsciiAlnum(c) || (c > 127 && _alnum.hasMatch(String.fromCharCode(c)));
bool _isSpace(int c) => c == 32 || c == 9 || c == 10 || c == 13 || (c > 127 && _space.hasMatch(String.fromCharCode(c)));

int? _prevNonWs(List<int> chars, int i) {
  for (int k = i - 1; k >= 0; k--) {
    if (!_isSpace(chars[k])) return chars[k];
  }
  return null;
}

/// Fenced code split into highlighted pieces (`comandos_core::chat_markdown::tokens` parity);
/// concatenated, they are exactly [body].
List<(Tok, String)> codeTokens(String langName, String body) {
  final _Lang lang = _langOf(langName.toLowerCase(), body);
  final List<(Tok, String)> out = <(Tok, String)>[];
  Tok? curKind;
  final StringBuffer curBuf = StringBuffer();
  void flush() {
    if (curKind != null && curBuf.isNotEmpty) {
      out.add((curKind!, curBuf.toString()));
      curBuf.clear();
    }
  }

  void push(Tok kind, String text) {
    if (text.isEmpty) return;
    if (curKind == kind) {
      curBuf.write(text);
    } else {
      flush();
      curKind = kind;
      curBuf.write(text);
    }
  }

  if (lang == _Lang.plain) {
    if (body.isNotEmpty) out.add((Tok.plain, body));
    return out;
  }
  if (lang == _Lang.diff) {
    for (final (int i, String line) in body.split('\n').indexed) {
      if (i > 0) push(Tok.plain, '\n');
      final Tok kind = line.startsWith('+++') || line.startsWith('---') || line.startsWith('@@') || line.startsWith('diff ')
          ? Tok.meta
          : line.startsWith('+')
              ? Tok.added
              : line.startsWith('-')
                  ? Tok.removed
                  : Tok.plain;
      push(kind, line);
    }
    flush();
    return out;
  }
  if (lang == _Lang.markdown) {
    for (final (int i, String line) in body.split('\n').indexed) {
      if (i > 0) push(Tok.plain, '\n');
      final String t = line.trimLeft();
      if (t.startsWith('#')) {
        push(Tok.keyword, line);
      } else if (t.startsWith('>')) {
        push(Tok.comment, line);
      } else if (t.startsWith('```') || t.startsWith('~~~')) {
        push(Tok.meta, line);
      } else {
        push(Tok.plain, line);
      }
    }
    flush();
    return out;
  }

  final Set<String> words = _keywords[lang] ?? const <String>{};
  final List<int> chars = body.runes.toList(growable: false);
  final int n = chars.length;
  String text(int from, int to) => String.fromCharCodes(chars, from, to > n ? n : to);
  bool starts(int i, String s) {
    final int len = s.length;
    if (i + len > n) return false;
    for (int k = 0; k < len; k++) {
      if (chars[i + k] != s.codeUnitAt(k)) return false;
    }
    return true;
  }

  int find(int from, int c) {
    for (int k = from; k < n; k++) {
      if (chars[k] == c) return k;
    }
    return -1;
  }

  final List<String> lineComment = switch (lang) {
    _Lang.python || _Lang.shell || _Lang.yaml || _Lang.toml || _Lang.conf || _Lang.graphql || _Lang.ruby => const <String>['#'],
    _Lang.sql => const <String>['--'],
    _Lang.json || _Lang.css || _Lang.markup => const <String>[],
    _ => const <String>['//'],
  };
  final bool blockComment =
      lang == _Lang.rust || lang == _Lang.js || lang == _Lang.jsx || lang == _Lang.go || lang == _Lang.clike || lang == _Lang.css || lang == _Lang.sql;
  bool lineStart = true;
  int i = 0;

  while (i < n) {
    final int c = chars[i];
    // Comments.
    String? mark;
    for (final String m in lineComment) {
      if (starts(i, m)) {
        mark = m;
        break;
      }
    }
    if (mark != null && (mark != '#' || i == 0 || _isSpace(chars[i - 1]))) {
      final int nl = find(i, 10);
      final int end = nl < 0 ? n : nl;
      push(Tok.comment, text(i, end));
      i = end;
      continue;
    }
    if (blockComment && starts(i, '/*')) {
      int end = n;
      for (int k = i + 2; k < n; k++) {
        if (starts(k, '*/')) {
          end = k + 2;
          break;
        }
      }
      push(Tok.comment, text(i, end));
      i = end;
      continue;
    }
    if (lang == _Lang.markup && starts(i, '<!--')) {
      int end = n;
      for (int k = i + 4; k < n; k++) {
        if (starts(k, '-->')) {
          end = k + 3;
          break;
        }
      }
      push(Tok.comment, text(i, end));
      i = end;
      continue;
    }

    // Rust attributes #[...] / #![...]
    if (lang == _Lang.rust && c == 35 && ((i + 1 < n && chars[i + 1] == 91) || (i + 2 < n && chars[i + 1] == 33 && chars[i + 2] == 91))) {
      int depth = 0;
      int k = i;
      while (k < n) {
        if (chars[k] == 91) {
          depth++;
        } else if (chars[k] == 93) {
          depth--;
          if (depth == 0) {
            k++;
            break;
          }
        }
        k++;
      }
      push(Tok.meta, text(i, k));
      i = k;
      lineStart = false;
      continue;
    }

    // Rust lifetimes 'a / 'static / '_
    if (lang == _Lang.rust && c == 39 && i + 1 < n && (_isAlpha(chars[i + 1]) || chars[i + 1] == 95) && (i + 2 >= n || chars[i + 2] != 39)) {
      int k = i + 1;
      while (k < n && (_isAlnum(chars[k]) || chars[k] == 95)) {
        k++;
      }
      if (k >= n || chars[k] != 39) {
        push(Tok.meta, text(i, k));
        i = k;
        lineStart = false;
        continue;
      }
    }

    // TOML [section] headers
    if (lang == _Lang.toml && lineStart && c == 91) {
      final int nl = find(i, 10);
      final int end = nl < 0 ? n : nl;
      push(Tok.meta, text(i, end));
      i = end;
      lineStart = false;
      continue;
    }

    // YAML markers --- / ... and anchors &name / *name
    if (lang == _Lang.yaml) {
      if (lineStart && (starts(i, '---') || starts(i, '...'))) {
        push(Tok.meta, text(i, i + 3));
        i += 3;
        lineStart = false;
        continue;
      }
      if ((c == 38 || c == 42) && i + 1 < n && (_isAlnum(chars[i + 1]) || chars[i + 1] == 95)) {
        int k = i + 1;
        while (k < n && (_isAlnum(chars[k]) || chars[k] == 95 || chars[k] == 45)) {
          k++;
        }
        push(Tok.meta, text(i, k));
        i = k;
        lineStart = false;
        continue;
      }
    }

    // GraphQL @directives and $variables
    if (lang == _Lang.graphql && (c == 64 || c == 36) && i + 1 < n && (_isAlpha(chars[i + 1]) || chars[i + 1] == 95)) {
      int k = i + 1;
      while (k < n && (_isAlnum(chars[k]) || chars[k] == 95)) {
        k++;
      }
      push(c == 64 ? Tok.meta : Tok.kind, text(i, k));
      i = k;
      lineStart = false;
      continue;
    }

    // Ruby :symbols and @ivars
    if (lang == _Lang.ruby) {
      if (c == 58 && i + 1 < n && (_isAlpha(chars[i + 1]) || chars[i + 1] == 95) && (i == 0 || (!_isAlnum(chars[i - 1]) && chars[i - 1] != 58))) {
        int k = i + 1;
        while (k < n && (_isAlnum(chars[k]) || chars[k] == 95)) {
          k++;
        }
        push(Tok.meta, text(i, k));
        i = k;
        lineStart = false;
        continue;
      }
      if (c == 64 && i + 1 < n && (_isAlpha(chars[i + 1]) || chars[i + 1] == 95 || chars[i + 1] == 64)) {
        int k = i + 1;
        while (k < n && (_isAlnum(chars[k]) || chars[k] == 95 || chars[k] == 64)) {
          k++;
        }
        push(Tok.kind, text(i, k));
        i = k;
        lineStart = false;
        continue;
      }
    }

    // Regex literals /pattern/flags in JS / JSX / Ruby
    if ((lang == _Lang.js || lang == _Lang.jsx || lang == _Lang.ruby) &&
        c == 47 &&
        i + 1 < n &&
        chars[i + 1] != 47 &&
        chars[i + 1] != 42 &&
        chars[i + 1] != 10) {
      final int? prev = _prevNonWs(chars, i);
      if (prev == null || const <int>{40, 91, 123, 44, 59, 61, 58, 33, 38, 124, 63, 126, 10}.contains(prev)) {
        int k = i + 1;
        bool inClass = false;
        bool closed = false;
        while (k < n) {
          final int d = chars[k];
          if (d == 92) {
            k += 2;
            continue;
          }
          if (d == 91) {
            inClass = true;
          } else if (d == 93) {
            inClass = false;
          } else if (d == 47 && !inClass) {
            k++;
            while (k < n && _isAsciiAlpha(chars[k])) {
              k++;
            }
            closed = true;
            break;
          } else if (d == 10) {
            break;
          }
          k++;
        }
        if (closed) {
          push(Tok.string, text(i, k));
          i = k;
          lineStart = false;
          continue;
        }
      }
    }

    // Strings.
    final bool quote = c == 34 ||
        (c == 39 && (lang != _Lang.rust || (i + 2 < n && chars[i + 2] == 39) || (i + 1 < n && chars[i + 1] == 92))) ||
        (c == 96 && (lang == _Lang.js || lang == _Lang.jsx || lang == _Lang.shell || lang == _Lang.go));
    if (quote && lang != _Lang.markup) {
      final String q3 = String.fromCharCode(c) * 3;
      final bool triple = (lang == _Lang.python || lang == _Lang.toml) && starts(i, q3);
      int k = i + (triple ? 3 : 1);
      while (k < n) {
        final int d = chars[k];
        if (d == 92) {
          k += 2;
          continue;
        }
        if (triple) {
          if (starts(k, q3)) {
            k += 3;
            break;
          }
        } else if (d == c) {
          k += 1;
          break;
        } else if (d == 10 && c != 96) {
          break;
        }
        k++;
      }
      final int end = k > n ? n : k;
      int next = end;
      while (next < n && _isSpace(chars[next])) {
        next++;
      }
      final bool isKey = lang == _Lang.json && next < n && chars[next] == 58;
      push(isKey ? Tok.function : Tok.string, text(i, end));
      i = end;
      lineStart = false;
      continue;
    }

    // Markup & JSX tags.
    if (lang == _Lang.markup && c == 60) {
      final int gt = find(i, 62);
      final int end = gt < 0 ? n : gt + 1;
      push(Tok.keyword, text(i, end));
      i = end;
      continue;
    }
    if (lang == _Lang.jsx && c == 60 && i + 1 < n && (_isAlpha(chars[i + 1]) || chars[i + 1] == 47 || chars[i + 1] == 62)) {
      int k = i + 1;
      if (k < n && chars[k] == 47) k++;
      final int nameStart = k;
      while (k < n && (_isAlnum(chars[k]) || chars[k] == 95 || chars[k] == 45 || chars[k] == 46)) {
        k++;
      }
      if (k > nameStart) {
        push(Tok.plain, text(i, nameStart));
        final String tagName = text(nameStart, k);
        final bool isComp = tagName.isNotEmpty && _upper.hasMatch(tagName[0]);
        push(isComp ? Tok.kind : Tok.keyword, tagName);
        i = k;
        lineStart = false;
        continue;
      }
    }

    // Numbers.
    if (_isDigit(c) && (i == 0 || (!_isAlnum(chars[i - 1]) && chars[i - 1] != 95))) {
      int end = i;
      while (end < n && (_isAsciiAlnum(chars[end]) || chars[end] == 46 || chars[end] == 95)) {
        end++;
      }
      push(Tok.number, text(i, end));
      i = end;
      lineStart = false;
      continue;
    }

    // Shell variables.
    if (lang == _Lang.shell && c == 36) {
      int end;
      if (i + 1 < n && chars[i + 1] == 123) {
        final int close = find(i, 125);
        end = close < 0 ? n : close + 1;
      } else {
        end = i + 1;
        while (end < n && (_isAlnum(chars[end]) || chars[end] == 95)) {
          end++;
        }
      }
      push(Tok.kind, text(i, end));
      i = end;
      continue;
    }

    // Words.
    if (_isAlpha(c) || c == 95 || (lang == _Lang.css && c == 45)) {
      int end = i;
      while (end < n &&
          (_isAlnum(chars[end]) ||
              chars[end] == 95 ||
              ((lang == _Lang.css || lang == _Lang.shell || lang == _Lang.yaml || lang == _Lang.toml) && chars[end] == 45))) {
        end++;
      }
      final String word = text(i, end);
      int nextIdx = end;
      while (nextIdx < n && chars[nextIdx] == 32) {
        nextIdx++;
      }
      final int? next = nextIdx < n ? chars[nextIdx] : null;
      final bool isKw = lang == _Lang.sql ? words.contains(word.toLowerCase()) : words.contains(word);
      final bool isName = (lang == _Lang.shell && lineStart) ||
          ((next == 40 || (lang == _Lang.rust && next == 33)) && lang != _Lang.css) ||
          (lang == _Lang.css && next == 58) ||
          ((lang == _Lang.conf || lang == _Lang.toml) && lineStart && (next == 61 || next == 58)) ||
          (lang == _Lang.yaml && next == 58);
      final Tok kind = isKw
          ? Tok.keyword
          : isName
              ? Tok.function
              : word.isNotEmpty &&
                      _upper.hasMatch(String.fromCharCode(word.runes.first)) &&
                      (lang == _Lang.rust ||
                          lang == _Lang.js ||
                          lang == _Lang.jsx ||
                          lang == _Lang.go ||
                          lang == _Lang.clike ||
                          lang == _Lang.graphql ||
                          lang == _Lang.ruby)
                  ? Tok.kind
                  : Tok.plain;
      push(kind, word);
      i = end;
      lineStart = false;
      continue;
    }

    if (c == 10) {
      lineStart = true;
    } else if (!_isSpace(c) && (lang != _Lang.shell || (c != 124 && c != 59 && c != 38 && c != 40))) {
      lineStart = false;
    }
    push(Tok.plain, String.fromCharCode(c));
    i++;
  }
  flush();
  return out;
}

/// Surface a fenced code block paints on: `panel2` in a light desktop theme
/// (distinct recessed well over `panel`), `bg` in a dark one, or the phone's
/// fixed `Orbita.bg` without a palette.
Color codeBlockSurface(DesktopPalette? palette) =>
    palette == null ? Orbita.bg : (palette.isLight ? palette.panel2 : palette.bg);

/// Syntax inks of one dark desktop palette, each legible on its code surface
/// (and diff added/removed inks verified against their tinted line bands).
class _CodeInk {
  _CodeInk(DesktopPalette p)
      : keyword = _legible(p.brand, codeBlockSurface(p), p.text),
        string = _legible(p.done, codeBlockSurface(p), p.text),
        number = _legible(p.waiting, codeBlockSurface(p), p.text),
        comment = _legible(p.faint, codeBlockSurface(p), p.text),
        function = _legible(p.working, codeBlockSurface(p), p.text),
        kind = _legible(p.code, codeBlockSurface(p), p.text),
        added = _legible(p.done, Color.alphaBlend(p.done.withValues(alpha: 0.14), codeBlockSurface(p)), p.text),
        removed = _legible(p.err, Color.alphaBlend(p.err.withValues(alpha: 0.14), codeBlockSurface(p)), p.text);

  final Color keyword;
  final Color string;
  final Color number;
  final Color comment;
  final Color function;
  final Color kind;
  final Color added;
  final Color removed;

  /// [ink] as is when it reaches 4.5:1 on [surface]; otherwise the smallest
  /// 5 % step towards [fallbackText] that does.
  static Color _legible(Color ink, Color surface, Color fallbackText) {
    for (int step = 0; step < 20; step++) {
      final Color c = step == 0 ? ink : Color.lerp(ink, fallbackText, step / 20)!;
      if (wcagContrastRatio(c, surface) >= 4.5) return c;
    }
    return fallbackText;
  }
}

DesktopPalette? _inkPalette;
_CodeInk? _ink;

/// One palette is live at a time: its inks are worked out once, not per token.
_CodeInk _codeInk(DesktopPalette palette) {
  final _CodeInk? cached = _ink;
  if (cached != null && identical(_inkPalette, palette)) return cached;
  _inkPalette = palette;
  return _ink = _CodeInk(palette);
}

/// Token styles matching `.tk-*` in `index_page.css` and `chat_page.html`.
/// When [light] is true or [palette] is a light desktop theme (e.g. `Día
/// Mineral`), uses high-contrast light-surface syntax colors. A dark desktop
/// [palette] gives its own colours (comment from `faint`, keyword `brand`,
/// string `done`, number `waiting`, function and meta `working`, type `code`,
/// removed `err`), each raised to 4.5:1 on the code surface when it falls
/// short. Without a palette: the phone's fixed Noche colours.
TextStyle codeTokenStyle(Tok kind, TextStyle base, {bool light = false, DesktopPalette? palette}) {
  if (!light && palette != null && !palette.isLight) {
    final _CodeInk ink = _codeInk(palette);
    return switch (kind) {
      Tok.plain => base,
      Tok.keyword => base.copyWith(color: ink.keyword, fontWeight: FontWeight.w600),
      Tok.string => base.copyWith(color: ink.string),
      Tok.number => base.copyWith(color: ink.number),
      Tok.comment => base.copyWith(color: ink.comment, fontStyle: FontStyle.italic),
      Tok.function => base.copyWith(color: ink.function),
      Tok.kind => base.copyWith(color: ink.kind),
      Tok.meta => base.copyWith(color: ink.function),
      Tok.added => base.copyWith(color: ink.added, backgroundColor: palette.done.withValues(alpha: 0.14)),
      Tok.removed => base.copyWith(color: ink.removed, backgroundColor: palette.err.withValues(alpha: 0.14)),
    };
  }
  if (light || palette?.isLight == true) {
    return switch (kind) {
      Tok.plain => base,
      Tok.keyword => base.copyWith(color: const Color(0xFF5B21B6), fontWeight: FontWeight.w600),
      Tok.string => base.copyWith(color: const Color(0xFF0E5A3A)),
      Tok.number => base.copyWith(color: const Color(0xFF824500)),
      Tok.comment => base.copyWith(color: const Color(0xFF4B5C72), fontStyle: FontStyle.italic),
      Tok.function => base.copyWith(color: const Color(0xFF1749B3)),
      Tok.kind => base.copyWith(color: const Color(0xFF0B5F6B)),
      Tok.meta => base.copyWith(color: const Color(0xFF1749B3)),
      Tok.added => base.copyWith(color: const Color(0xFF0B4F32), backgroundColor: const Color(0x26126642)),
      Tok.removed => base.copyWith(color: const Color(0xFF93182A), backgroundColor: const Color(0x22A81E32)),
    };
  }
  return switch (kind) {
    Tok.plain => base,
    Tok.keyword => base.copyWith(color: Orbita.brand, fontWeight: FontWeight.w600),
    Tok.string => base.copyWith(color: Orbita.done),
    Tok.number => base.copyWith(color: Orbita.waiting),
    Tok.comment => base.copyWith(color: Orbita.faint, fontStyle: FontStyle.italic),
    Tok.function => base.copyWith(color: Orbita.working),
    Tok.kind => base.copyWith(color: const Color(0xFF56C3CC)),
    Tok.meta => base.copyWith(color: Orbita.working),
    Tok.added => base.copyWith(color: Orbita.done, backgroundColor: const Color(0x202EE59D)),
    Tok.removed => base.copyWith(color: Orbita.err, backgroundColor: const Color(0x20FF7580)),
  };
}

/// Above this length a block is shown plain (same 64 KB cap as the web/server).
const int kHighlightLimit = 65536;

/// Highlighted `TextSpan`s for a code block.
List<InlineSpan> codeSpans(String lang, String body, TextStyle base, {bool light = false, DesktopPalette? palette}) {
  if (body.length > kHighlightLimit) return <InlineSpan>[TextSpan(text: body, style: base)];
  return <InlineSpan>[
    for (final (Tok kind, String piece) in codeTokens(lang, body))
      TextSpan(text: piece, style: codeTokenStyle(kind, base, light: light, palette: palette)),
  ];
}
