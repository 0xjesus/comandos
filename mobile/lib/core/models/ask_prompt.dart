import 'json_read.dart';

/// What a row of an agent's menu does (server `kind`).
enum AskKind {
  /// A numbered option.
  option,

  /// «Type something»: the answer is text typed on it.
  free,

  /// The unnumbered row that ends a multiple choice («Submit»).
  submit,

  /// «Chat about this»: leave the menu and talk instead.
  chat;

  static AskKind named(String name) => switch (name) {
        'free' => AskKind.free,
        'submit' => AskKind.submit,
        'chat' => AskKind.chat,
        _ => AskKind.option,
      };
}

/// One row of an agent's menu
/// (`{"key":"1","label":"Yes","desc":[…],"on":true,"checked":null,"kind":"option"}`).
class AskOption {
  const AskOption({
    required this.key,
    required this.label,
    this.highlighted = false,
    this.desc = const <String>[],
    this.checked,
    this.kind = AskKind.option,
    this.row = -1,
    this.value = '',
  });

  /// «1», «2»…; empty for an unnumbered row.
  final String key;
  final String label;

  /// The terminal's cursor is on it.
  final bool highlighted;

  /// The lines under it (Claude's question menus).
  final List<String> desc;

  /// Multiple choice: ticked or not (null: not a checkbox).
  final bool? checked;
  final AskKind kind;

  /// Its position in the menu: what `/chat/answer` moves the cursor to.
  final int row;

  /// «Type something»: what is typed in it on the screen (empty: nothing yet).
  final String value;

  static final RegExp _numbered = RegExp(r'^[1-9][0-9]?$');

  static AskOption? tryParse(Map<String, Object?> m, {int row = -1}) {
    final String key = readString(m, 'key');
    final AskKind kind = AskKind.named(readString(m, 'kind'));
    final bool numbered = _numbered.hasMatch(key);
    if (!numbered && !(key.isEmpty && kind == AskKind.submit)) return null;
    final Object? d = m['desc'];
    final Object? c = m['checked'];
    return AskOption(
      key: key,
      label: readString(m, 'label'),
      highlighted: readBool(m, 'on'),
      desc: d is List ? <String>[for (final Object? s in d) if (s is String) s] : const <String>[],
      checked: c is bool ? c : null,
      kind: kind,
      row: row,
      value: readString(m, 'value'),
    );
  }
}

/// A permission prompt / question menu visible in the agent's pane.
class AskPrompt {
  const AskPrompt({
    required this.question,
    required this.options,
    this.detail = const <String>[],
    this.tabs = const <(String, bool)>[],
    this.activeTab,
    this.multi = false,
    this.sig = '',
    this.opened = false,
    this.panel = const <String>[],
    this.source = 'screen',
    this.answerable = true,
    this.questionFull = '',
    this.engine = '',
  });

  final String question;
  final List<String> detail;

  /// Every row, in order (numbered options, «Submit», «Chat about this»…).
  final List<AskOption> options;

  /// The question tabs of a multi-question menu: (label, answered).
  final List<(String, bool)> tabs;

  /// Active tab index (`0..tabs.length - 1`, or `tabs.length` on the final
  /// Submit review tab), when known by the server.
  final int? activeTab;

  /// A multiple choice (rows with checkboxes and a «Submit» row).
  final bool multi;

  /// The server's identity of this menu (ignores the cursor and the ticks).
  final String sig;

  /// A Claude Code panel the person opened (`/model`, `/theme`, `/effort`…),
  /// not a question from the agent.
  final bool opened;

  /// A panel no row reader fits (`/memory`, `/mcp`), as its screen shows it:
  /// the card draws it and the key row works it. Empty when there are rows.
  final List<String> panel;

  /// Where the server read it: `screen` (the pane as it shows), `scrollback`
  /// (the pane and what scrolled off above it), `transcript` (the agent's
  /// pending question, when the screen could not be read) or `raw` (the screen
  /// as it is, when nothing else read it).
  final String source;

  /// False when the rows cannot be answered from here (a `raw` cut, a
  /// several-question form read from the transcript): the card shows it and
  /// the key row works the terminal.
  final bool answerable;

  /// The whole question when the screen only kept its last line (empty: none).
  final String questionFull;

  /// The agent of the pane (`claude`, `agy`…), when the server says.
  final String engine;

  /// The screen as it is, with nothing to tap: worked with the key row.
  bool get raw => source == 'raw';

  /// Read from the agent's transcript: its numbered rows are answered from
  /// here, but «Other» and any typed answer only in the terminal (the
  /// desktop refuses `text` and `fill` for this card).
  bool get freeInTerminal => source == 'transcript';

  /// Something to show without rows to tap.
  bool get onlyPanel => options.isEmpty && panel.isNotEmpty;

  /// The question to read: whole when the server has it.
  String get questionShown => questionFull.trim().isNotEmpty ? questionFull.trim() : question;

  /// The rows a voice can name: numbered, and not free text.
  List<AskOption> get choices =>
      <AskOption>[for (final AskOption o in options) if (o.key.isNotEmpty && o.kind != AskKind.free) o];

  /// Stable identity used to tell "the same menu" from a new one.
  String get signature => sig.isNotEmpty
      ? sig
      : '$question\u0001${detail.join('\n')}\u0001${options.map((AskOption o) => '${o.key}:${o.label}').join('|')}';

  /// What the card shows: the menu, where its cursor is, every tick of a
  /// multiple choice and what «Type something» holds (a panel worked with the
  /// key row redraws as its cursor moves). The server's [sig] ignores the
  /// cursor and the ticks, so those are added here: a tick on the row the
  /// cursor already is on must repaint the card.
  String get look {
    final StringBuffer b = StringBuffer(signature)
      ..write(':')
      ..write(options.indexWhere((AskOption o) => o.highlighted))
      ..write(answerable ? '' : '!')
      ..write('@')
      ..write(activeTab ?? -1)
      // What is being approved (the command, the plan): two permissions with
      // the same question and rows are not the same card.
      ..write('|')
      ..write(Object.hashAll(detail))
      ..write('|')
      ..write(questionFull.hashCode);
    for (final AskOption o in options) {
      final bool? c = o.checked;
      if (c != null) b.write(c ? '+' : '-');
      if (o.kind == AskKind.free) {
        b
          ..write('~')
          ..write(o.value)
          ..write('~');
      }
    }
    if (options.isEmpty && panel.isNotEmpty) {
      b
        ..write('#')
        ..write(Object.hashAll(panel));
    }
    return b.toString();
  }

  static AskPrompt? tryParse(Object? json) {
    final Map<String, Object?>? m = asMap(json);
    if (m == null) return null;
    final List<Map<String, Object?>> raw = readMapList(m, 'options');
    final List<AskOption> options = <AskOption>[
      for (final (int i, Map<String, Object?> o) in raw.indexed)
        if (AskOption.tryParse(o, row: i) case final AskOption opt) opt,
    ];
    final Object? p = m['panel'];
    final List<String> panel = p is List ? <String>[for (final Object? s in p) if (s is String) s] : const <String>[];
    final String question = readString(m, 'question');
    final String questionFull = readString(m, 'questionFull');
    final bool answerable = readBool(m, 'answerable', true);
    if (options.where((AskOption o) => o.key.isNotEmpty).isEmpty) {
      // Nothing to tap: worth a card only with a panel to show, or when the
      // server says it cannot be answered here and still has the question.
      final bool readOnly = !answerable && (question.trim().isNotEmpty || questionFull.trim().isNotEmpty);
      if (panel.isEmpty && !readOnly) return null;
      options.clear();
    }
    final Object? rawActiveTab = m['activeTab'];
    final int? activeTab = rawActiveTab is num ? rawActiveTab.toInt() : null;
    final Object? d = m['detail'];
    return AskPrompt(
      question: question,
      detail: d is List ? <String>[for (final Object? s in d) if (s is String) s] : const <String>[],
      options: options,
      tabs: <(String, bool)>[
        for (final Map<String, Object?> t in readMapList(m, 'tabs')) (readString(t, 'label'), readBool(t, 'done')),
      ],
      activeTab: activeTab,
      multi: readBool(m, 'multi'),
      sig: readString(m, 'sig'),
      opened: readBool(m, 'opened'),
      panel: panel,
      source: readString(m, 'source', 'screen'),
      answerable: answerable,
      questionFull: questionFull,
      engine: readString(m, 'engine'),
    );
  }
}
