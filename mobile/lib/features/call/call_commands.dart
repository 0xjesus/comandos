/// Voice command classification for Modo Auto v2.
///
/// Core invariants (verified against live Whisper spikes):
/// - Silence NEVER sends.
/// - `enviar` is ONLY a send command when spoken as its own isolated chunk
///   after a pause (`0.25 s <= speechDur <= 2.0 s`), NEVER as the tail of a
///   longer sentence (e.g. "hay que enviar" + pause stays in draft).
/// - `enviar mensaje` is unidiomatic without an article, so it is accepted both
///   isolated AND as a stripped trailing suffix.
/// - `repeat` / `repetir` re-reads the last AI message; `repetir completo`
///   reads the entire unsummarized last message.
/// - For permissions (`askPending`), bare "sí" is NEVER accepted (Whisper noise
///   hallucination); only explicit `aprobar`/`permitir`/`rechazar`/`denegar` or
///   `opción N`.
enum CallCommandKind {
  content,
  send,
  sendWithSuffixText,
  popLast,
  clearDraft,
  readDraft,
  repeat,
  repeatFull,
  approve,
  reject,
  chooseOption,
}

class CallCommand {
  const CallCommand(this.kind, {this.text = '', this.optionNumber});

  final CallCommandKind kind;

  /// Leading content kept when [kind] is [CallCommandKind.content] or
  /// [CallCommandKind.sendWithSuffixText].
  final String text;

  /// 1-based option index when [kind] is [CallCommandKind.chooseOption].
  final int? optionNumber;
}

/// Normalizes Spanish/English utterance text for exact command lookup:
/// lowercase, strips diacritics and punctuation, collapses spaces.
String normalizeCommandText(String raw) {
  final StringBuffer out = StringBuffer();
  for (final int rune in raw.toLowerCase().runes) {
    final String ch = String.fromCharCode(rune);
    switch (ch) {
      case 'á' || 'à' || 'ä' || 'â':
        out.write('a');
      case 'é' || 'è' || 'ë' || 'ê':
        out.write('e');
      case 'í' || 'ì' || 'ï' || 'î':
        out.write('i');
      case 'ó' || 'ò' || 'ö' || 'ô':
        out.write('o');
      case 'ú' || 'ù' || 'ü' || 'û':
        out.write('u');
      case 'ñ':
        out.write('n');
      default:
        if ((rune >= 0x61 && rune <= 0x7a) || (rune >= 0x30 && rune <= 0x39)) {
          out.write(ch);
        } else {
          out.write(' ');
        }
    }
  }
  return out.toString().trim().replaceAll(RegExp(r'\s+'), ' ');
}

const Set<String> kSendAliases = <String>{
  'enviar',
  'envia',
  'envialo',
  'mandalo',
  'enviar mensaje',
};

const Set<String> kRepeatAliases = <String>{
  'repeat',
  'ripit',
  'repetir',
  'repite',
  'repitelo',
  'otra vez',
  'de nuevo',
};

const Set<String> kRepeatFullAliases = <String>{
  'repetir completo',
  'repeat full',
  'leer completo',
  'lee completo',
  'repitelo completo',
};

const Set<String> kPopLastAliases = <String>{
  'borrar',
  'borra',
  'deshacer',
  'quitar ultimo',
  'borrar ultimo',
};

const Set<String> kClearDraftAliases = <String>{
  'cancelar',
  'cancela',
  'borrar todo',
  'limpiar',
  'limpiar borrador',
};

const Set<String> kReadDraftAliases = <String>{
  'leer borrador',
  'lee borrador',
  'que llevo',
  'leer mensaje',
};

const Set<String> kApproveAliases = <String>{
  'aprobar',
  'aprueba',
  'apruebalo',
  'permitir',
  'permite',
  'autorizar',
};

const Set<String> kRejectAliases = <String>{
  'rechazar',
  'rechaza',
  'rechazalo',
  'denegar',
  'deniega',
  'no aprobar',
  'cancelar',
};

final RegExp _optionPattern = RegExp(r'^(?:opcion|numero)\s+([1-9]|uno|dos|tres|cuatro|cinco|seis|siete|ocho|nueve)$');
final RegExp _sendSuffixPattern = RegExp(r'(?:^|[\s,;:.!?-]+)enviar\s+mensaje[\s.!?,;:]*$', caseSensitive: false);

int? _parseOptionWord(String token) => switch (token) {
      '1' || 'uno' => 1,
      '2' || 'dos' => 2,
      '3' || 'tres' => 3,
      '4' || 'cuatro' => 4,
      '5' || 'cinco' => 5,
      '6' || 'seis' => 6,
      '7' || 'siete' => 7,
      '8' || 'ocho' => 8,
      '9' || 'nueve' => 9,
      _ => null,
    };

/// Classifies one transcribed chunk according to the active call context.
///
/// [speechDur] enforces the `0.25 s <= dur <= 2.0 s` guard for isolated
/// voice commands (so long phrases or sub-250ms noise glitches never trigger).
/// When [overlappedTts] is true, NO command is ever accepted (echo safety).
CallCommand classifyUtterance(
  String rawText, {
  required Duration speechDur,
  required bool askPending,
  required bool askPromptSpoken,
  bool overlappedTts = false,
}) {
  final String trimmed = rawText.trim();
  if (trimmed.isEmpty) return const CallCommand(CallCommandKind.content, text: '');
  if (overlappedTts) return CallCommand(CallCommandKind.content, text: trimmed);

  final String norm = normalizeCommandText(trimmed);
  final bool validCommandWindow = speechDur.inMilliseconds >= 250 && speechDur.inMilliseconds <= 2400;
  final bool validSendWindow = speechDur.inMilliseconds >= 250 && speechDur.inMilliseconds <= 2000;

  if (askPending && validCommandWindow) {
    if (kRejectAliases.contains(norm)) return const CallCommand(CallCommandKind.reject);
    if (askPromptSpoken && kApproveAliases.contains(norm)) {
      return const CallCommand(CallCommandKind.approve);
    }
    final RegExpMatch? opt = _optionPattern.firstMatch(norm);
    if (opt != null && askPromptSpoken) {
      final int? idx = _parseOptionWord(opt.group(1)!);
      if (idx != null) return CallCommand(CallCommandKind.chooseOption, optionNumber: idx);
    }
    // Repeat works even while an ask is pending (re-reads the permission/message).
    if (kRepeatAliases.contains(norm)) return const CallCommand(CallCommandKind.repeat);
    return CallCommand(CallCommandKind.content, text: trimmed);
  }

  if (validSendWindow && kSendAliases.contains(norm)) {
    return const CallCommand(CallCommandKind.send);
  }

  if (validCommandWindow) {
    if (kRepeatFullAliases.contains(norm)) return const CallCommand(CallCommandKind.repeatFull);
    if (kRepeatAliases.contains(norm)) return const CallCommand(CallCommandKind.repeat);
    if (kPopLastAliases.contains(norm)) return const CallCommand(CallCommandKind.popLast);
    if (kClearDraftAliases.contains(norm)) return const CallCommand(CallCommandKind.clearDraft);
    if (kReadDraftAliases.contains(norm)) return const CallCommand(CallCommandKind.readDraft);
  }

  // Only the explicit multi-word phrase "enviar mensaje" is allowed as a
  // stripped trailing suffix; bare "enviar" at the end of a sentence NEVER sends.
  if (!askPending && _sendSuffixPattern.hasMatch(trimmed)) {
    final String leading = trimmed.replaceFirst(_sendSuffixPattern, '').trim();
    if (leading.isNotEmpty) {
      return CallCommand(CallCommandKind.sendWithSuffixText, text: leading);
    }
    return const CallCommand(CallCommandKind.send);
  }

  return CallCommand(CallCommandKind.content, text: trimmed);
}
