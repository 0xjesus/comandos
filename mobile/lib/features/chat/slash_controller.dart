import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../core/commands/slash_catalog.dart';

/// Where the composer writes: which agent's commands apply.
typedef SlashTarget = ({String session, String? pane, String agent, String account});

/// What the composer shows about the `/command` being written.
@immutable
class SlashState {
  const SlashState({
    this.open = false,
    this.loading = false,
    this.token = '',
    this.matches = const <SlashCommand>[],
    this.selected = 0,
    this.recognized,
    this.unknown = false,
  });

  static const SlashState closed = SlashState();

  /// The list of commands shows over the composer.
  final bool open;

  /// The catalogue of this agent is on its way (the list shows one row).
  final bool loading;

  /// The first word as written («/comp»).
  final String token;
  final List<SlashCommand> matches;
  final int selected;

  /// The first word is exactly this command (it stays while arguments are
  /// written after it).
  final SlashCommand? recognized;

  /// It starts with a slash, the catalogue is here, and no command is or
  /// starts like it: it will go as plain text.
  final bool unknown;

  SlashCommand? get current => selected >= 0 && selected < matches.length ? matches[selected] : null;

  /// The text is being read as a command (it starts with a slash, on one
  /// line, and this agent has commands): the strip keeps its line, shown or
  /// not, so the conversation does not jump as the word is written.
  bool get reserved => token.isNotEmpty;

  // Equal states do not notify: writing the arguments of a command changes
  // nothing the list or the strip show.
  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    if (other is! SlashState ||
        other.open != open ||
        other.loading != loading ||
        other.token != token ||
        other.selected != selected ||
        other.unknown != unknown ||
        !identical(other.recognized, recognized) ||
        other.matches.length != matches.length) {
      return false;
    }
    if (identical(other.matches, matches)) return true;
    for (int i = 0; i < matches.length; i++) {
      if (!identical(other.matches[i], matches[i])) return false;
    }
    return true;
  }

  @override
  int get hashCode => Object.hash(open, loading, token, selected, unknown, recognized, matches.length);
}

/// A [TextEditingController] that paints the recognised `/command` at the
/// start of the text in [accent]. With an IME composition under way it draws
/// as any text field does (the composing underline must not be lost).
class SlashTextController extends TextEditingController {
  SlashTextController({super.text});

  /// Characters at the start of the text that are a recognised command; 0:
  /// none. Set by [SlashController].
  int commandEnd = 0;

  /// The ink of the command (the theme's brand); null: not painted.
  Color? accent;

  /// Repaints after [commandEnd] changed without the text changing (the
  /// catalogue arrived).
  void repaint() => notifyListeners();

  @override
  TextSpan buildTextSpan({required BuildContext context, TextStyle? style, required bool withComposing}) {
    final int end = commandEnd;
    final Color? ink = accent;
    final String t = text;
    if (end <= 0 || end > t.length || ink == null || (withComposing && value.isComposingRangeValid)) {
      return super.buildTextSpan(context: context, style: style, withComposing: withComposing);
    }
    return TextSpan(
      style: style,
      children: <InlineSpan>[
        TextSpan(text: t.substring(0, end), style: TextStyle(color: ink)),
        if (end < t.length) TextSpan(text: t.substring(end)),
      ],
    );
  }
}

/// Follows the composer's text and says what to show for a `/command`: the
/// list over the box while its name is being written, and which command the
/// first word is. It asks the [SlashCatalog] for the agent's set the first
/// time a slash is typed, and from then on filters in memory.
///
/// Rules: the text starts with `/`, has a single line, and the list shows
/// only while the caret is inside that first word. Esc keeps it closed until
/// the word changes.
class SlashController extends ValueNotifier<SlashState> {
  SlashController({required this.text, required this.catalog, required this.target, this.focus})
      : super(SlashState.closed) {
    text.addListener(_onText);
    catalog.version.addListener(_onCatalog);
    focus?.addListener(_onFocus);
    _focusSeen = focus?.hasFocus ?? true;
  }

  /// The field's focus: the list shows only while the person is writing in
  /// it (a click elsewhere closes it; coming back shows it again). Null: not
  /// looked at.
  final FocusNode? focus;
  bool _focusSeen = true;

  void _onFocus() {
    if (_disposed) return;
    final bool has = focus?.hasFocus ?? true;
    if (has == _focusSeen) return;
    _focusSeen = has;
    if (!_slashy(text.text)) return;
    _seenCaret = -2;
    _onText();
  }

  final TextEditingController text;
  final SlashCatalog catalog;

  /// Read at every change: the pane and its agent may have changed.
  final SlashTarget Function() target;

  /// Set by the list's anchor: false while not one row fits over the field.
  /// The list then stays closed, so no key is taken for a list nobody sees.
  bool Function()? hasRoom;

  bool get _room => hasRoom?.call() ?? true;

  /// The room over the field changed (the window, the keyboard): the list
  /// opens or closes for the text as it is.
  void reflow() {
    if (_disposed) return;
    _seenCaret = -2;
    _onText();
  }

  String _seenText = '';
  int _seenCaret = -2;
  String _seenKey = '';
  String? _dismissed;
  String _queryOfSelection = '';
  bool _disposed = false;

  /// The pane, its agent or its account changed: what shows is for another one.
  void retarget() {
    final SlashTarget t = target();
    final String key = SlashCatalog.keyOf(t.session, t.pane, t.agent, t.account);
    if (key == _seenKey) return;
    _seenCaret = -2;
    _onText();
  }

  void _onCatalog() {
    if (_disposed) return;
    // Only a text that is a command cares that a set arrived.
    if (!_slashy(text.text)) return;
    _seenCaret = -2;
    _onText();
    final TextEditingController c = text;
    if (c is SlashTextController) c.repaint();
  }

  static bool _slashy(String t) => t.isNotEmpty && t.codeUnitAt(0) == 0x2F;

  /// «/word» made of what a command name may hold (letters, digits, `_ : . -`):
  /// a path like «/home/x» is not one, and is never called an unknown command.
  static bool _nameShaped(String token) {
    if (token.length < 2 || token.length > 65) return false;
    for (int i = 1; i < token.length; i++) {
      final int u = token.codeUnitAt(i);
      final bool ok = (u >= 0x30 && u <= 0x39) ||
          (u >= 0x41 && u <= 0x5A) ||
          (u >= 0x61 && u <= 0x7A) ||
          u == 0x5F ||
          u == 0x3A ||
          u == 0x2E ||
          u == 0x2D;
      if (!ok) return false;
    }
    return true;
  }

  void _set(SlashState next, {int commandEnd = 0}) {
    final TextEditingController c = text;
    if (c is SlashTextController) c.commandEnd = commandEnd;
    value = next; // an equal state does not notify
  }

  void _onText() {
    if (_disposed) return;
    final TextEditingValue v = text.value;
    final String t = v.text;
    if (!_slashy(t)) {
      // The usual case, every key of a plain message: two comparisons.
      _seenText = t;
      _dismissed = null;
      _set(SlashState.closed);
      return;
    }
    final int caret = v.selection.isValid && v.selection.isCollapsed ? v.selection.baseOffset : -1;
    final SlashTarget where = target();
    final String key = SlashCatalog.keyOf(where.session, where.pane, where.agent, where.account);
    if (t == _seenText && caret == _seenCaret && key == _seenKey) return;
    _seenText = t;
    _seenCaret = caret;
    _seenKey = key;

    // Several lines: a message that happens to start with a slash.
    if (where.agent.isEmpty || t.contains('\n')) {
      _set(SlashState.closed);
      return;
    }
    int end = 0;
    while (end < t.length) {
      final int u = t.codeUnitAt(end);
      if (u == 0x20 || u == 0x09) break;
      end++;
    }
    final String token = t.substring(0, end);
    if (_dismissed != null && _dismissed != token) _dismissed = null;
    final bool inToken = caret >= 1 && caret <= end && (focus?.hasFocus ?? true);

    final SlashSet? set = catalog.peek(where.session, where.pane, where.agent, where.account);
    if (set == null) {
      unawaited(catalog.ensure(session: where.session, pane: where.pane, agent: where.agent, account: where.account).then(
        (SlashSet? got) {
          // An answer with no set (no link, an older desktop): stop «loading».
          if (got == null && !_disposed && value.loading) {
            _seenCaret = -2;
            _set(SlashState.closed);
          }
        },
      ));
      final bool flying = catalog.loading(where.session, where.pane, where.agent, where.account);
      // On its way: the line is kept from now. Not coming (an older desktop,
      // no link): nothing changes in the composer.
      _set(!flying
          ? SlashState.closed
          : SlashState(open: inToken && _dismissed != token && _room, loading: true, token: token));
      return;
    }
    // Kept fresh behind (an etag revalidation at most every few minutes).
    unawaited(catalog.ensure(session: where.session, pane: where.pane, agent: where.agent, account: where.account));
    if (set.isEmpty) {
      _set(SlashState.closed);
      return;
    }
    final SlashCommand? exact = set.exact(token);
    if (!inToken) {
      _set(
        exact != null
            ? SlashState(token: token, recognized: exact)
            : SlashState(token: token, unknown: _nameShaped(token)),
        commandEnd: exact == null ? 0 : end,
      );
      return;
    }
    final List<SlashCommand> matches = set.match(token);
    if (matches.isEmpty) {
      _set(SlashState(token: token, unknown: _nameShaped(token)));
      return;
    }
    // The row under the cursor: the exact one when there is one, else the
    // first; kept while the word does not change (arrows moved it).
    int selected = exact == null ? 0 : matches.indexOf(exact);
    if (selected < 0) selected = 0;
    final SlashState before = value;
    if (_queryOfSelection == token && before.open && !before.loading) {
      final SlashCommand? was = before.current;
      final int kept = was == null ? -1 : matches.indexOf(was);
      if (kept >= 0) selected = kept;
    }
    _queryOfSelection = token;
    _set(
      SlashState(
        open: _dismissed != token && _room,
        token: token,
        matches: matches,
        selected: selected,
        recognized: exact,
      ),
      commandEnd: exact == null ? 0 : end,
    );
  }

  /// Counts the moves made with the keys: the list follows the row then (a
  /// pointer over a row never scrolls it).
  int keyMoves = 0;

  /// Moves the row under the cursor (wraps at both ends).
  void move(int step) {
    final SlashState s = value;
    if (!s.open || s.matches.isEmpty) return;
    keyMoves++;
    final int n = s.matches.length;
    select(((s.selected + step) % n + n) % n);
  }

  /// Puts the cursor on row [index] (the pointer is over it).
  void select(int index) {
    final SlashState s = value;
    if (!s.open || index < 0 || index >= s.matches.length || index == s.selected) return;
    value = SlashState(
      open: true,
      token: s.token,
      matches: s.matches,
      selected: index,
      recognized: s.recognized,
    );
  }

  /// Closes the list until the word changes.
  void dismiss() {
    final SlashState s = value;
    if (!s.open) return;
    _dismissed = s.token;
    value = SlashState(token: s.token, recognized: s.recognized, matches: s.matches, selected: s.selected);
  }

  /// Writes [command] in place of the first word, the caret after it (and
  /// after its space when it takes an argument). Nothing is sent.
  void accept(SlashCommand command) {
    final String t = text.text;
    int end = 0;
    while (end < t.length) {
      final int u = t.codeUnitAt(end);
      if (u == 0x20 || u == 0x09) break;
      end++;
    }
    final String rest = t.substring(end).trimLeft();
    final String head = command.insert;
    final String next = rest.isEmpty ? head : '${head.trimRight()} $rest';
    final int caret = rest.isEmpty ? head.length : head.trimRight().length + 1;
    text.value = TextEditingValue(text: next, selection: TextSelection.collapsed(offset: caret.clamp(0, next.length)));
  }

  /// The composer's key handler while the list is open: ↑ ↓ move, Tab
  /// completes, Esc closes. Enter completes a partial word and is left alone
  /// (so the composer sends) when the word already is the row's command.
  KeyEventResult handleKey(KeyEvent ev) {
    final SlashState s = value;
    if (!s.open || s.loading || s.matches.isEmpty) return KeyEventResult.ignored;
    if (ev is! KeyDownEvent && ev is! KeyRepeatEvent) return KeyEventResult.ignored;
    final LogicalKeyboardKey k = ev.logicalKey;
    if (k == LogicalKeyboardKey.arrowDown) {
      move(1);
      return KeyEventResult.handled;
    }
    if (k == LogicalKeyboardKey.arrowUp) {
      move(-1);
      return KeyEventResult.handled;
    }
    if (k == LogicalKeyboardKey.escape) {
      dismiss();
      return KeyEventResult.handled;
    }
    final SlashCommand? row = s.current;
    if (row == null) return KeyEventResult.ignored;
    if (k == LogicalKeyboardKey.tab) {
      if (row.lower != s.token.toLowerCase() || row.takesArgs) accept(row);
      return KeyEventResult.handled;
    }
    if ((k == LogicalKeyboardKey.enter || k == LogicalKeyboardKey.numpadEnter) &&
        !HardwareKeyboard.instance.isShiftPressed) {
      // Already this command, whole: Enter is the composer's (it sends).
      final String word = s.token.toLowerCase();
      if (row.lower == word) return KeyEventResult.ignored;
      // Enter completes what the word starts; a row that only holds its
      // letters («/dev» in a loose path) is not what was written, and the
      // text goes as it is. Tab still completes it.
      if (!row.lower.startsWith(word)) return KeyEventResult.ignored;
      if (ev is KeyDownEvent) accept(row);
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  void dispose() {
    _disposed = true;
    text.removeListener(_onText);
    catalog.version.removeListener(_onCatalog);
    focus?.removeListener(_onFocus);
    super.dispose();
  }
}
