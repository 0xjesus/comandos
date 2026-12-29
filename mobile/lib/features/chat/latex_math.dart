import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../ui/theme.dart';

/// Pure-Dart recursive LaTeX math renderer (zero native plugins / zero WebView).
///
/// Supports nested `\frac{a}{b}`, `\sqrt[n]{x}`, superscripts `^{...}` and
/// subscripts `_{...}`, big operators with limits (`\sum`, `\prod`, `\int`,
/// `\lim`), matrices (`\begin{pmatrix|bmatrix|vmatrix|matrix}...\end{...}`),
/// `\text{...}`, `\mathbf{...}`, `\mathrm{...}`, `\left`/`\right` delimiters,
/// and common Greek / calculus / logic symbols. Degrades gracefully on partial
/// streaming LaTeX without ever throwing.

const Map<String, String> _kLatexSymbols = <String, String>{
  'alpha': 'α', 'beta': 'β', 'gamma': 'γ', 'delta': 'δ', 'epsilon': 'ε',
  'varepsilon': 'ε', 'zeta': 'ζ', 'eta': 'η', 'theta': 'θ', 'vartheta': 'ϑ',
  'iota': 'ι', 'kappa': 'κ', 'lambda': 'λ', 'mu': 'μ', 'nu': 'ν', 'xi': 'ξ',
  'pi': 'π', 'varpi': 'ϖ', 'rho': 'ρ', 'sigma': 'σ', 'tau': 'τ', 'upsilon': 'υ',
  'phi': 'φ', 'varphi': 'φ', 'chi': 'χ', 'psi': 'ψ', 'omega': 'ω',
  'Gamma': 'Γ', 'Delta': 'Δ', 'Theta': 'Θ', 'Lambda': 'Λ', 'Xi': 'Ξ',
  'Pi': 'Π', 'Sigma': 'Σ', 'Upsilon': 'Υ', 'Phi': 'Φ', 'Psi': 'Ψ', 'Omega': 'Ω',
  'infty': '∞', 'partial': '∂', 'nabla': '∇', 'forall': '∀', 'exists': '∃',
  'emptyset': '∅', 'varnothing': '∅', 'in': '∈', 'notin': '∉', 'ni': '∋',
  'subset': '⊂', 'subseteq': '⊆', 'supset': '⊃', 'supseteq': '⊇',
  'cup': '∪', 'cap': '∩', 'setminus': '∖',
  'le': '≤', 'leq': '≤', 'ge': '≥', 'geq': '≥', 'neq': '≠', 'ne': '≠',
  'approx': '≈', 'equiv': '≡', 'sim': '∼', 'simeq': '≃', 'cong': '≅', 'propto': '∝',
  'times': '×', 'cdot': '·', 'cdots': '⋯', 'ldots': '…', 'dots': '…',
  'pm': '±', 'mp': '∓', 'div': '÷', 'ast': '∗', 'star': '⋆', 'circ': '∘',
  'oplus': '⊕', 'otimes': '⊗', 'perp': '⊥', 'parallel': '∥', 'angle': '∠',
  'to': '→', 'rightarrow': '→', 'leftarrow': '←', 'leftrightarrow': '↔',
  'Rightarrow': '⇒', 'Leftarrow': '⇐', 'Leftrightarrow': '⇔', 'iff': '⇔',
  'mapsto': '↦', 'implies': '⇒',
  'land': '∧', 'lor': '∨', 'lnot': '¬', 'neg': '¬',
  'sum': '∑', 'prod': '∏', 'int': '∫', 'iint': '∬', 'oint': '∮',
  'bigcup': '⋃', 'bigcap': '⋂',
  'sin': 'sin', 'cos': 'cos', 'tan': 'tan', 'cot': 'cot', 'sec': 'sec', 'csc': 'csc',
  'log': 'log', 'ln': 'ln', 'exp': 'exp', 'lim': 'lim', 'max': 'max', 'min': 'min',
  'arg': 'arg', 'det': 'det', 'dim': 'dim', 'ker': 'ker', 'deg': 'deg', 'mod': 'mod',
  'quad': '  ', 'qquad': '    ', ',': ' ', ';': ' ', ':': ' ', '!': '',
  '{': '{', '}': '}', '%': '%', '&': '&', '_': '_', '#': '#', r'$': r'$',
  'mathbb{R}': 'ℝ', 'mathbb{N}': 'ℕ', 'mathbb{Z}': 'ℤ', 'mathbb{Q}': 'ℚ', 'mathbb{C}': 'ℂ',
};

const Set<String> _kBigOps = <String>{'sum', 'prod', 'int', 'iint', 'oint', 'lim', 'bigcup', 'bigcap'};
const Set<String> _kRomanFns = <String>{'sin', 'cos', 'tan', 'cot', 'sec', 'csc', 'log', 'ln', 'exp', 'lim', 'max', 'min', 'arg', 'det', 'dim', 'ker', 'deg', 'mod'};

sealed class _MathNode {
  const _MathNode();
}

class _MathSeq extends _MathNode {
  const _MathSeq(this.items);
  final List<_MathNode> items;
}

class _MathText extends _MathNode {
  const _MathText(this.text, {this.italic = false, this.bold = false, this.bigOp = false});
  final String text;
  final bool italic;
  final bool bold;
  final bool bigOp;
}

class _MathFrac extends _MathNode {
  const _MathFrac(this.num, this.den);
  final _MathNode num;
  final _MathNode den;
}

class _MathSqrt extends _MathNode {
  const _MathSqrt(this.body, {this.index});
  final _MathNode body;
  final _MathNode? index;
}

class _MathScript extends _MathNode {
  const _MathScript(this.base, {this.sup, this.sub});
  final _MathNode base;
  final _MathNode? sup;
  final _MathNode? sub;
}

class _MathMatrix extends _MathNode {
  const _MathMatrix(this.rows, {required this.leftDelim, required this.rightDelim});
  final List<List<_MathNode>> rows;
  final String leftDelim;
  final String rightDelim;
}

class _LatexParser {
  _LatexParser(this.src);
  final String src;
  int _pos = 0;

  bool get _eof => _pos >= src.length;
  String get _cur => src[_pos];

  void _skipWs() {
    while (!_eof && (src[_pos] == ' ' || src[_pos] == '\t' || src[_pos] == '\n' || src[_pos] == '\r')) {
      _pos++;
    }
  }

  _MathNode parse({String? stopToken}) {
    final List<_MathNode> items = <_MathNode>[];
    while (!_eof) {
      if (stopToken != null && src.startsWith(stopToken, _pos)) {
        break;
      }
      final String ch = _cur;
      if (ch == '}') break;
      if (ch == ' ' || ch == '\t' || ch == '\n' || ch == '\r') {
        _pos++;
        continue;
      }
      final _MathNode atom = _parseAtom();
      final _MathNode full = _parseScripts(atom);
      items.add(full);
    }
    if (items.length == 1) return items.first;
    return _MathSeq(items);
  }

  _MathNode _parseGroupOrAtom() {
    _skipWs();
    if (_eof) return const _MathText('');
    if (_cur == '{') {
      _pos++;
      final _MathNode inner = parse();
      if (!_eof && _cur == '}') _pos++;
      return inner;
    }
    return _parseAtom();
  }

  _MathNode _parseScripts(_MathNode base) {
    _MathNode? sup;
    _MathNode? sub;
    while (true) {
      final int saved = _pos;
      _skipWs();
      if (!_eof && _cur == '^' && sup == null) {
        _pos++;
        sup = _parseGroupOrAtom();
      } else if (!_eof && _cur == '_' && sub == null) {
        _pos++;
        sub = _parseGroupOrAtom();
      } else {
        _pos = saved;
        break;
      }
    }
    if (sup == null && sub == null) return base;
    return _MathScript(base, sup: sup, sub: sub);
  }

  String _readCommand() {
    _pos++; // skip '\'
    if (_eof) return '';
    final int c = src.codeUnitAt(_pos);
    final bool isAlpha = (c >= 65 && c <= 90) || (c >= 97 && c <= 122);
    if (!isAlpha) {
      final String sym = src[_pos];
      _pos++;
      return sym;
    }
    final int start = _pos;
    while (!_eof) {
      final int u = src.codeUnitAt(_pos);
      if ((u >= 65 && u <= 90) || (u >= 97 && u <= 122)) {
        _pos++;
      } else {
        break;
      }
    }
    return src.substring(start, _pos);
  }

  String _readBracedRaw() {
    _skipWs();
    if (_eof || _cur != '{') return '';
    _pos++;
    final int start = _pos;
    int depth = 1;
    while (!_eof && depth > 0) {
      if (_cur == '{') {
        depth++;
      } else if (_cur == '}') {
        depth--;
        if (depth == 0) break;
      }
      _pos++;
    }
    final String inner = src.substring(start, _pos);
    if (!_eof && _cur == '}') _pos++;
    return inner;
  }

  _MathNode _parseAtom() {
    final String ch = _cur;
    if (ch == '{') {
      _pos++;
      final _MathNode inner = parse();
      if (!_eof && _cur == '}') _pos++;
      return inner;
    }
    if (ch == r'\') {
      final String cmd = _readCommand();
      if (cmd == 'frac' || cmd == 'dfrac' || cmd == 'tfrac') {
        final _MathNode num = _parseGroupOrAtom();
        final _MathNode den = _parseGroupOrAtom();
        return _MathFrac(num, den);
      }
      if (cmd == 'sqrt') {
        _skipWs();
        _MathNode? idx;
        if (!_eof && _cur == '[') {
          _pos++;
          final int start = _pos;
          while (!_eof && _cur != ']') {
            _pos++;
          }
          idx = _LatexParser(src.substring(start, _pos)).parse();
          if (!_eof && _cur == ']') _pos++;
        }
        final _MathNode body = _parseGroupOrAtom();
        return _MathSqrt(body, index: idx);
      }
      if (cmd == 'text' || cmd == 'textrm' || cmd == 'mathrm' || cmd == 'operatorname') {
        return _MathText(_readBracedRaw(), italic: false);
      }
      if (cmd == 'mathbf' || cmd == 'boldsymbol' || cmd == 'textbf') {
        return _MathText(_readBracedRaw(), italic: false, bold: true);
      }
      if (cmd == 'mathbb') {
        final String letter = _readBracedRaw().trim();
        final String mapped = _kLatexSymbols['mathbb{$letter}'] ?? letter;
        return _MathText(mapped, italic: false, bold: true);
      }
      if (cmd == 'left' || cmd == 'right') {
        _skipWs();
        if (_eof) return const _MathText('');
        if (_cur == '.') {
          _pos++;
          return const _MathText('');
        }
        if (_cur == r'\') {
          final String d = _readCommand();
          return _MathText(_kLatexSymbols[d] ?? d);
        }
        final String d = _cur;
        _pos++;
        return _MathText(d);
      }
      if (cmd == 'begin') {
        final String env = _readBracedRaw().trim();
        return _parseEnv(env);
      }
      if (cmd == r'\') {
        return const _MathText('  ');
      }
      if (_kBigOps.contains(cmd)) {
        return _MathText(_kLatexSymbols[cmd] ?? cmd, italic: false, bigOp: true);
      }
      final String? sym = _kLatexSymbols[cmd];
      if (sym != null) {
        return _MathText(sym, italic: false);
      }
      if (_kRomanFns.contains(cmd)) {
        return _MathText(cmd, italic: false);
      }
      return _MathText(cmd, italic: false);
    }
    // Numbers / operators / punctuation vs single italic variable letter.
    final int u = ch.codeUnitAt(0);
    if ((u >= 48 && u <= 57) || ch == '.') {
      final int start = _pos;
      while (!_eof) {
        final int k = src.codeUnitAt(_pos);
        if ((k >= 48 && k <= 57) || src[_pos] == '.') {
          _pos++;
        } else {
          break;
        }
      }
      return _MathText(src.substring(start, _pos), italic: false);
    }
    _pos++;
    if (ch == '+' || ch == '-' || ch == '=' || ch == '<' || ch == '>') {
      final String glyph = ch == '-' ? '−' : ch;
      return _MathText(' $glyph ', italic: false);
    }
    if (ch == ',') return const _MathText(', ', italic: false);
    final bool isLetter = (u >= 65 && u <= 90) || (u >= 97 && u <= 122);
    return _MathText(ch, italic: isLetter);
  }

  _MathNode _parseEnv(String env) {
    final String endMarker = '\\end{$env}';
    final int endIdx = src.indexOf(endMarker, _pos);
    final String body = endIdx >= 0 ? src.substring(_pos, endIdx) : src.substring(_pos);
    _pos = endIdx >= 0 ? endIdx + endMarker.length : src.length;

    final List<List<_MathNode>> rows = <List<_MathNode>>[];
    for (final String rawRow in body.split(r'\\')) {
      final String trimmed = rawRow.trim();
      if (trimmed.isEmpty) continue;
      final List<_MathNode> cols = < _MathNode>[
        for (final String cell in trimmed.split('&')) _LatexParser(cell.trim()).parse(),
      ];
      rows.add(cols);
    }
    final (String l, String r) = switch (env) {
      'pmatrix' => ('(', ')'),
      'bmatrix' => ('[', ']'),
      'Bmatrix' => ('{', '}'),
      'vmatrix' => ('|', '|'),
      'Vmatrix' => ('‖', '‖'),
      'cases' => ('{', ''),
      _ => ('', ''),
    };
    return _MathMatrix(rows, leftDelim: l, rightDelim: r);
  }
}

/// Renders a LaTeX expression using native Flutter box layout (`\frac`, `\sqrt`,
/// superscripts/subscripts, big operators with limits, and matrices).
class LatexMathView extends StatelessWidget {
  const LatexMathView(
    this.tex, {
    super.key,
    required this.style,
    this.display = false,
  });

  final String tex;
  final TextStyle style;
  final bool display;

  @override
  Widget build(BuildContext context) {
    final _MathNode root = _LatexParser(tex.trim()).parse();
    final Color ink = style.color ?? Orbita.text;
    final double baseSize = style.fontSize ?? (display ? 16.5 : 14.0);
    return DefaultTextStyle.merge(
      style: style.copyWith(fontFamily: Orbita.serif, fontFamilyFallback: Orbita.serifFallback),
      child: _buildNode(root, baseSize, ink, display: display),
    );
  }

  Widget _buildNode(_MathNode node, double size, Color ink, {required bool display}) {
    switch (node) {
      case _MathSeq(:final List<_MathNode> items):
        if (items.isEmpty) return const SizedBox.shrink();
        return Row(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.center,
          children: <Widget>[
            for (final _MathNode item in items) _buildNode(item, size, ink, display: display),
          ],
        );
      case _MathText(:final String text, :final bool italic, :final bool bold, :final bool bigOp):
        return Text(
          text,
          style: style.copyWith(
            fontFamily: Orbita.serif,
            fontFamilyFallback: Orbita.serifFallback,
            fontSize: bigOp ? size * (display ? 1.45 : 1.18) : size,
            fontStyle: italic ? FontStyle.italic : FontStyle.normal,
            fontWeight: bold ? FontWeight.w700 : FontWeight.w400,
            height: 1.15,
            color: ink,
          ),
        );
      case _MathFrac(:final _MathNode num, :final _MathNode den):
        final double childSize = math.max(9.5, size * (display ? 0.84 : 0.78));
        return Padding(
          padding: const EdgeInsets.symmetric(horizontal: 2.5),
          child: IntrinsicWidth(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                Padding(
                  padding: const EdgeInsets.only(bottom: 1.5, left: 2, right: 2),
                  child: Center(child: _buildNode(num, childSize, ink, display: false)),
                ),
                Container(height: 1.1, color: ink.withValues(alpha: 0.85)),
                Padding(
                  padding: const EdgeInsets.only(top: 1.5, left: 2, right: 2),
                  child: Center(child: _buildNode(den, childSize, ink, display: false)),
                ),
              ],
            ),
          ),
        );
      case _MathSqrt(:final _MathNode body, :final _MathNode? index):
        return Row(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.center,
          children: <Widget>[
            if (index != null)
              Transform.translate(
                offset: Offset(2, -size * 0.34),
                child: _buildNode(index, math.max(8.5, size * 0.58), ink, display: false),
              ),
            Text(
              '√',
              style: style.copyWith(
                fontFamily: Orbita.serif,
                fontFamilyFallback: Orbita.serifFallback,
                fontSize: size * 1.14,
                height: 1.05,
                color: ink,
              ),
            ),
            Container(
              padding: const EdgeInsets.fromLTRB(2, 1.5, 2, 0),
              decoration: BoxDecoration(border: Border(top: BorderSide(color: ink.withValues(alpha: 0.85), width: 1.05))),
              child: _buildNode(body, size * 0.96, ink, display: false),
            ),
          ],
        );
      case _MathScript(:final _MathNode base, :final _MathNode? sup, :final _MathNode? sub):
        final double scriptSize = math.max(8.5, size * 0.68);
        final bool stackLimits = display && base is _MathText && base.bigOp;
        if (stackLimits) {
          return Padding(
            padding: const EdgeInsets.symmetric(horizontal: 2),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                if (sup != null) _buildNode(sup, scriptSize, ink, display: false),
                _buildNode(base, size, ink, display: true),
                if (sub != null) _buildNode(sub, scriptSize, ink, display: false),
              ],
            ),
          );
        }
        return Row(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.center,
          children: <Widget>[
            _buildNode(base, size, ink, display: display),
            Padding(
              padding: const EdgeInsets.only(left: 1),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  if (sup != null)
                    Transform.translate(
                      offset: Offset(0, sub == null ? -size * 0.28 : -size * 0.08),
                      child: _buildNode(sup, scriptSize, ink, display: false),
                    ),
                  if (sub != null)
                    Transform.translate(
                      offset: Offset(0, sup == null ? size * 0.24 : size * 0.08),
                      child: _buildNode(sub, scriptSize, ink, display: false),
                    ),
                ],
              ),
            ),
          ],
        );
      case _MathMatrix(:final List<List<_MathNode>> rows, :final String leftDelim, :final String rightDelim):
        final double cellSize = math.max(10, size * 0.88);
        final double delimSize = size * math.max(1.25, rows.length * 0.85);
        return Row(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.center,
          children: <Widget>[
            if (leftDelim.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(right: 3),
                child: Text(leftDelim, style: style.copyWith(fontSize: delimSize, height: 1.0, fontWeight: FontWeight.w300, color: ink)),
              ),
            Column(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                for (final (int r, List<_MathNode> cols) in rows.indexed) ...<Widget>[
                  if (r > 0) const SizedBox(height: 4),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      for (final (int c, _MathNode cell) in cols.indexed) ...<Widget>[
                        if (c > 0) const SizedBox(width: 10),
                        _buildNode(cell, cellSize, ink, display: false),
                      ],
                    ],
                  ),
                ],
              ],
            ),
            if (rightDelim.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(left: 3),
                child: Text(rightDelim, style: style.copyWith(fontSize: delimSize, height: 1.0, fontWeight: FontWeight.w300, color: ink)),
              ),
          ],
        );
    }
  }
}

/// Clean plain-text rendering of a LaTeX expression for clipboard copying.
String formatLatexPlain(String tex) {
  final _MathNode root = _LatexParser(tex.trim()).parse();
  return _plainOf(root).replaceAll(RegExp(r'\s+'), ' ').trim();
}

String _plainOf(_MathNode node) => switch (node) {
      _MathSeq(:final List<_MathNode> items) => items.map(_plainOf).join(),
      _MathText(:final String text) => text,
      _MathFrac(:final _MathNode num, :final _MathNode den) => '(${_plainOf(num)})/(${_plainOf(den)})',
      _MathSqrt(:final _MathNode body, :final _MathNode? index) =>
        index != null ? '${_plainOf(index)}√(${_plainOf(body)})' : '√(${_plainOf(body)})',
      _MathScript(:final _MathNode base, :final _MathNode? sup, :final _MathNode? sub) =>
        '${_plainOf(base)}${sub != null ? '_${_plainOf(sub)}' : ''}${sup != null ? '^${_plainOf(sup)}' : ''}',
      _MathMatrix(:final List<List<_MathNode>> rows, :final String leftDelim, :final String rightDelim) =>
        '$leftDelim${rows.map((List<_MathNode> r) => r.map(_plainOf).join(', ')).join('; ')}$rightDelim',
    };
