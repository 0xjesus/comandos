import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

/// Hardware-keyboard-only input for the terminal: key events, with no text
/// input connection.
///
/// Without a text input client the platform's input method never sees the
/// keys, so two things a terminal needs are done here by hand:
///
///  * **Dead keys.** On a Spanish/Latin American layout `´` then `a` must give
///    `á`. The GTK embedder reports the dead key as a key event with no
///    character and then a plain `a`, so the accent was lost (and `^` and
///    `` ` ``, which that layout only has as dead keys, could not be typed).
///    See [composeDeadKey].
///  * **Alt as Meta.** A character typed with Alt held is sent as `ESC` +
///    character (Alt+. , Alt+1...), and one typed with Ctrl held is not
///    inserted as text.
class CustomKeyboardListener extends StatefulWidget {
  final Widget child;

  final FocusNode focusNode;

  final bool autofocus;

  final void Function(String) onInsert;

  final void Function(String?) onComposing;

  final KeyEventResult Function(FocusNode, KeyEvent) onKeyEvent;

  const CustomKeyboardListener({
    super.key,
    required this.child,
    required this.focusNode,
    this.autofocus = false,
    required this.onInsert,
    required this.onComposing,
    required this.onKeyEvent,
  });

  /// The spacing accent of a dead key, or null if [key] is not a dead key
  /// this listener composes.
  ///
  /// The GTK embedder has no logical key for dead keys and reports them in
  /// its own plane with the X11 keysym as value (`dead_acute` is 0xfe51).
  static String? deadKeyAccent(LogicalKeyboardKey key) {
    final id = key.keyId;
    if (id & LogicalKeyboardKey.planeMask != LogicalKeyboardKey.gtkPlane) {
      return null;
    }
    switch (id & LogicalKeyboardKey.valueMask) {
      case 0xfe50: // dead_grave
        return '`';
      case 0xfe51: // dead_acute
        return '\u00b4';
      case 0xfe52: // dead_circumflex
        return '^';
      case 0xfe53: // dead_tilde
        return '~';
      case 0xfe57: // dead_diaeresis
        return '\u00a8';
    }
    return null;
  }

  static const _composed = <String, String>{
    '`': 'aàeèiìoòuùAÀEÈIÌOÒUÙ',
    '\u00b4': 'aáeéiíoóuúyýAÁEÉIÍOÓUÚYÝ',
    '^': 'aâeêiîoôuûAÂEÊIÎOÔUÛ',
    '~': 'aãnñoõAÃNÑOÕ',
    '\u00a8': 'aäeëiïoöuüyÿAÄEËIÏOÖUÜ',
  };

  /// What a dead key followed by a space types: the ASCII character
  /// programmers expect from the key (X11 compose rules).
  static const _spacing = <String, String>{
    '`': '`',
    '\u00b4': "'",
    '^': '^',
    '~': '~',
    '\u00a8': '"',
  };

  /// The C0 control code of Ctrl + [character] for the punctuation keys (the
  /// letters are handled as keys, not as characters), or null.
  static int? controlCode(String character) {
    switch (character) {
      case '@':
        return 0x00;
      case '[':
        return 0x1b;
      case '\\':
        return 0x1c;
      case ']':
        return 0x1d;
      case '^':
        return 0x1e;
      case '_':
      case '/':
        return 0x1f;
      case '?':
        return 0x7f;
    }
    return null;
  }

  /// The text typed by the dead key [accent] followed by [character].
  ///
  /// A vowel takes the accent (`´` + `a` is `á`), a space gives the ASCII
  /// form of the accent, and anything else gives that ASCII form followed by
  /// the character, so nothing typed is lost.
  static String composeDeadKey(String accent, String character) {
    final spacing = _spacing[accent] ?? accent;
    if (character == ' ') return spacing;

    final pairs = _composed[accent];
    if (pairs != null && character.length == 1) {
      for (var i = 0; i + 1 < pairs.length; i += 2) {
        if (pairs[i] == character) return pairs[i + 1];
      }
    }

    return '$spacing$character';
  }

  @override
  State<CustomKeyboardListener> createState() => _CustomKeyboardListenerState();
}

class _CustomKeyboardListenerState extends State<CustomKeyboardListener> {
  /// Accent of a dead key that was pressed and is waiting for its letter.
  String? _pendingAccent;

  KeyEventResult _onKeyEvent(FocusNode focusNode, KeyEvent keyEvent) {
    final accent = CustomKeyboardListener.deadKeyAccent(keyEvent.logicalKey);
    if (accent != null) {
      if (keyEvent is KeyDownEvent) {
        final pending = _pendingAccent;
        if (pending == null) {
          _pendingAccent = accent;
        } else {
          // Dead key twice: the accent itself.
          _pendingAccent = null;
          widget.onInsert(pending == accent ? accent : '$pending$accent');
        }
      }
      return KeyEventResult.handled;
    }

    final character = keyEvent.character;
    final hasCharacter = character != null && character != '';
    final keyboard = HardwareKeyboard.instance;
    // AltGr is a level shift, not a modifier: what it types is plain text.
    final altGraph =
        keyboard.logicalKeysPressed.contains(LogicalKeyboardKey.altGraph);
    // Ctrl+Alt together is how Windows reports AltGr: also plain text.
    final control = keyboard.isControlPressed && !keyboard.isAltPressed;
    final alt =
        keyboard.isAltPressed && !keyboard.isControlPressed && !altGraph;

    final pending = _pendingAccent;
    if (pending != null &&
        keyEvent is KeyDownEvent &&
        hasCharacter &&
        !control &&
        !alt) {
      _pendingAccent = null;
      widget.onInsert(
        CustomKeyboardListener.composeDeadKey(pending, character),
      );
      return KeyEventResult.handled;
    }

    // First try to handle the key event directly.
    final handled = widget.onKeyEvent(focusNode, keyEvent);
    if (handled != KeyEventResult.ignored) {
      // A key that did something else (Enter, an arrow, a shortcut) cancels
      // the pending accent.
      if (keyEvent is KeyDownEvent) _pendingAccent = null;
      return handled;
    }

    // If it was not handled, but the key corresponds to a character, insert
    // the character.
    if (hasCharacter) {
      if (control) {
        // Ctrl+[ is ESC, Ctrl+/ is ^_ ... Anything else typed with Ctrl
        // (Ctrl+Shift+letter and the like) is a shortcut, never text: leave
        // it to the app above the terminal.
        final code = CustomKeyboardListener.controlCode(character);
        if (code == null) return handled;
        _pendingAccent = null;
        widget.onInsert(String.fromCharCode(code));
        return KeyEventResult.handled;
      } else if (alt && defaultTargetPlatform != TargetPlatform.macOS) {
        // Alt is Meta: ESC, then the key. (On macOS Option types characters.)
        _pendingAccent = null;
        widget.onInsert('\x1b$character');
        return KeyEventResult.handled;
      }
      _pendingAccent = null;
      widget.onInsert(character);
      return KeyEventResult.handled;
    }

    return handled;
  }

  @override
  Widget build(BuildContext context) {
    return Focus(
      focusNode: widget.focusNode,
      autofocus: widget.autofocus,
      onKeyEvent: _onKeyEvent,
      child: widget.child,
    );
  }
}
