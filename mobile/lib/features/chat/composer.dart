import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/locator.dart';
import '../../core/outbox/drafts.dart';
import '../../core/outbox/outbox.dart';
import '../../core/outbox/outbox_item.dart';
import '../../ui/palettes.dart';
import '../../ui/theme.dart';
import '../../ui/web_kit.dart';
import '../voice/chat_voice.dart';
import '../voice/dictation.dart';
import '../voice/voice.dart';
import '../voice/voice_services.dart';
import 'slash_controller.dart';
import 'slash_popup.dart';

/// Shown over the composer while a permission prompt is open.
const String kAnswerPromptFirst = 'Responde primero la pregunta de arriba';

/// The same while the card has no row to tap (the screen as it is, a question
/// answered with its keys): where the way out is.
const String kAnswerWithKeys = 'Responde con las teclas de arriba o en Terminal';

/// `#cv-dock .cv-compose`: the growing text box (up to about six lines) and the
/// round brand send button with the arrow; the mic (dictation) sits left of
/// the send button. The text is kept as this session's draft while typing;
/// sending puts it in the outbox and the box clears only once that is
/// durable. A failure keeps the text where it is.
///
/// An empty box makes the arrow a plain Enter ([onEmptySend]), as on the web:
/// it confirms what the agent's menu has highlighted.
class Composer extends StatefulWidget {
  const Composer({
    super.key,
    required this.session,
    required this.pane,
    required this.baselineFor,
    required this.onSent,
    required this.controller,
    this.sendBlockedReason,
    this.hint = 'Escribe a la sesión…',
    this.onEmptySend,
    this.focusNode,
    this.onSay,
    this.onVoiceAway,
    this.onIntercept,
    this.onToggleDockKeys,
    this.dockKeysOpen = false,
    this.onAttach,
    this.attaching = false,
    this.slash,
    this.slashAgent,
    this.onKey,
  });

  final String session;
  final String? Function() pane;
  final int? Function(String text) baselineFor;
  final VoidCallback onSent;

  /// Owned by the session view so "Editar" can put text back.
  final TextEditingController controller;

  /// When set, sending is refused (typing and the draft still work) and this
  /// one-line reason shows over the box.
  final String? sendBlockedReason;

  /// «Escribe a 1 · Claude · fable-5.2…» on a split.
  final String hint;

  /// The arrow with an empty box: Enter in the pane.
  final VoidCallback? onEmptySend;
  final FocusNode? focusNode;

  /// Shows a short message (defaults to a SnackBar).
  final void Function(String message)? onSay;

  /// Set in Ponerse al día: «Enviar» on a dictation does not wait for the
  /// transcription. It is sent in the background to this split and this is
  /// called at once (to move to the next one).
  final VoidCallback? onVoiceAway;

  /// Takes the text instead of the outbox (an open question's row or its
  /// «Type something»). True: it did, and the box clears. False: the text was
  /// for it and could not go; it stays in the box and is NOT sent as a
  /// message. Null: not for it, the send goes on as usual.
  final Future<bool?> Function(String text)? onIntercept;

  /// The `/command` being written: its list shows over the field and its
  /// strip over the row. Null: no slash help (the terminal's dock).
  final SlashController? slash;

  /// The pane's agent, for the marks of that list.
  final String Function()? slashAgent;

  /// Hardware keys offered before the field reads them (the slash list's
  /// ↑ ↓ Tab Esc Enter while it is open, Alt+digit for a question).
  final KeyEventResult Function(KeyEvent event)? onKey;

  /// Optional toggle for folding/unfolding the quick DockKeys row in Chat mode.
  final VoidCallback? onToggleDockKeys;
  final bool dockKeysOpen;

  /// Optional file-attachment callback (mobile R2 uploader).
  final VoidCallback? onAttach;

  /// True while a selected file is uploading to R2.
  final bool attaching;

  @override
  State<Composer> createState() => _ComposerState();
}

class _ComposerState extends State<Composer> {
  final DraftStore _drafts = sl.get<DraftStore>();
  final Outbox _outbox = sl.get<Outbox>();
  final VoiceInput? _voice = sl.maybe<VoiceInput>();
  bool _sending = false;

  TextEditingController get _ctl => widget.controller;

  @override
  void initState() {
    super.initState();
    _lastText = _ctl.text;
    _ctl.addListener(_onChanged);
    if (_voice != null) VoiceServices.instance.dictation.attachSender(widget.session, _send);
  }

  @override
  void didUpdateWidget(Composer old) {
    super.didUpdateWidget(old);
    if (!identical(old.controller, widget.controller)) {
      old.controller.removeListener(_onChanged);
      widget.controller.addListener(_onChanged);
      _lastText = widget.controller.text;
    }
    if (_voice != null && old.session != widget.session) {
      VoiceServices.instance.dictation
        ..detachSender(old.session, _send)
        ..attachSender(widget.session, _send);
    }
  }

  @override
  void dispose() {
    _ctl.removeListener(_onChanged);
    if (_voice != null) VoiceServices.existing?.dictation.detachSender(widget.session, _send);
    super.dispose();
  }

  String _lastText = '';

  void _onChanged() {
    final String t = _ctl.text;
    if (t == _lastText) return;
    final bool redraw = (t.length > Outbox.maxChars - 2000) != (_lastText.length > Outbox.maxChars - 2000) ||
        t.length > Outbox.maxChars - 2000;
    _lastText = t;
    _drafts.set(widget.session, t);
    if (redraw) setState(() {});
  }

  void _say(String msg) {
    final void Function(String)? say = widget.onSay;
    if (say != null) return say(msg);
    ScaffoldMessenger.maybeOf(context)
      ?..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(msg)));
  }

  Future<void> _send() async {
    if (_sending) return;
    final String text = _ctl.text;
    final Future<bool?> Function(String text)? intercept = widget.onIntercept;
    if (intercept != null && text.trim().isNotEmpty) {
      setState(() => _sending = true);
      bool? taken;
      try {
        taken = await intercept(text);
        if (taken == true) {
          if (_ctl.text == text) _ctl.clear();
          await _drafts.setNow(widget.session, _ctl.text);
        }
      } finally {
        if (mounted) setState(() => _sending = false);
      }
      // Taken, or meant for the question and refused: either way this text
      // does not go to the outbox as a message.
      if (taken != null || !mounted) return;
    }
    if (widget.sendBlockedReason != null) {
      _say(widget.sendBlockedReason!);
      return;
    }
    if (text.trim().isEmpty) {
      widget.onEmptySend?.call();
      return;
    }
    if (text.length > Outbox.maxChars) {
      _say('El mensaje tiene ${text.length} caracteres; el máximo es ${Outbox.maxChars}. '
          'Divídelo en partes.');
      return;
    }
    setState(() => _sending = true);
    try {
      // After "Editar" on a failed message, the edited text takes its place
      // in the queue (ahead of the messages it held).
      final OutboxItem? editing = _outbox.editingFor(widget.session);
      await _outbox.enqueue(
        session: widget.session,
        pane: widget.pane(),
        text: text,
        transcriptBaseline: widget.baselineFor(text),
        replaces: editing?.id,
      );
      // Durable in the outbox: now the box may clear. Keep anything typed
      // during the (millisecond) wait.
      final String now = _ctl.text;
      _ctl.text = now.startsWith(text) ? now.substring(text.length).trimLeft() : now;
      await _drafts.setNow(widget.session, _ctl.text);
      widget.onSent();
    } on OutboxRejection catch (e) {
      _say(e.message);
    } catch (_) {
      _say('No pude guardar el mensaje. Sigue en el cuadro; inténtalo de nuevo.');
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  /// «Enviar» while dictating: captures the current session, pane and any
  /// typed text, frees the microphone immediately, and transcribes + enqueues
  /// to the outbox in the background — so it finishes and sends even if the
  /// user switches tabs, panes, or locks the phone. A prompt or an edit in
  /// progress needs this screen: then it waits here as usual.
  void _voiceAway() {
    final DictationController d = VoiceServices.instance.dictation;
    final VoidCallback? away = widget.onVoiceAway;
    if (widget.sendBlockedReason != null ||
        _outbox.editingFor(widget.session) != null ||
        widget.onIntercept != null) {
      unawaited(d.stop(send: true));
      return;
    }
    final String session = widget.session;
    final String? pane = widget.pane();
    final int? Function(String) baselineFor = widget.baselineFor;
    final Outbox outbox = _outbox;
    final String typed = _ctl.text;
    if (typed.isNotEmpty) {
      _ctl.clear();
      unawaited(_drafts.setNow(session, ''));
    }
    unawaited(d.stopAway((String heard) async {
      final String text = appendToDraft(typed, heard);
      await outbox.enqueue(session: session, pane: pane, text: text, transcriptBaseline: baselineFor(text));
      if (mounted) widget.onSent();
    }, restoreOnFail: typed));
    _say('Tu dictado se transcribe y se envía solo');
    away?.call();
  }

  @override
  Widget build(BuildContext context) {
    final int len = _ctl.text.length;
    final bool tooLong = len > Outbox.maxChars;
    final String? blocked = widget.sendBlockedReason;
    final double maxBox = (MediaQuery.sizeOf(context).height * .30).clamp(44, 7.8 * 16 + 24).toDouble();
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        if (_voice != null) DictationPanel(owner: widget.session, controller: _ctl),
        if (widget.slash case final SlashController slash)
          SlashStrip(
            key: _stripKey,
            controller: slash,
            agent: widget.slashAgent ?? _noAgent,
            padding: const EdgeInsets.fromLTRB(12, 4, 12, 0),
          ),
        if (blocked != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 4, 12, 2),
            child: Text(
              blocked,
              maxLines: 2,
              softWrap: true,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontFamily: Orbita.sans,
                color: Theme.of(context).extension<DesktopPalette>()?.waiting ?? Orbita.waiting,
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        if (len > Outbox.maxChars - 2000)
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 2, 12, 0),
            child: Text(
              tooLong ? '$len / ${Outbox.maxChars}: demasiado largo, divídelo' : '$len / ${Outbox.maxChars}',
              textAlign: TextAlign.right,
              style: TextStyle(
                fontFamily: Orbita.sans,
                color: tooLong
                    ? (Theme.of(context).extension<DesktopPalette>()?.err ?? Orbita.err)
                    : (Theme.of(context).extension<DesktopPalette>()?.faint ?? Orbita.faint),
                fontSize: 12,
              ),
            ),
          ),
        Builder(builder: (BuildContext context) {
          final DesktopPalette? p = Theme.of(context).extension<DesktopPalette>();
          final Color cPanel = p?.panel ?? Orbita.panel;
          final Color cBg = p?.bg ?? Orbita.bg;
          final Color cText = p?.text ?? Orbita.text;
          final Color cDim = p?.dim ?? Orbita.dim;
          final Color cBrand = p?.brand ?? Orbita.brand;
          final Color cLine2 = p?.line2 ?? Orbita.line2;
          return Padding(
            padding: const EdgeInsets.fromLTRB(8, 4, 8, 6),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: <Widget>[
                if (widget.onToggleDockKeys != null) ...<Widget>[
                  WebButton(
                    key: const ValueKey<String>('dock-keys-toggle'),
                    palette: p,
                    size: 42,
                    radius: 12,
                    lip: 2,
                    face: cPanel,
                    ink: widget.dockKeysOpen ? cBrand : cDim,
                    on: widget.dockKeysOpen,
                    tooltip: widget.dockKeysOpen ? 'Ocultar teclas rápidas' : 'Teclas rápidas (Esc, Ctrl+C, Paneles…)',
                    onTap: widget.onToggleDockKeys,
                    child: Icon(
                      Icons.keyboard_alt_outlined,
                      size: 19,
                      color: widget.dockKeysOpen ? cBrand : cDim,
                    ),
                  ),
                  const SizedBox(width: 6),
                ],
                if (widget.onAttach != null) ...<Widget>[
                  WebButton(
                    key: const ValueKey<String>('mobile-chat-attach'),
                    palette: p,
                    size: 42,
                    radius: 12,
                    lip: 2,
                    face: cPanel,
                    ink: widget.attaching ? cBrand : cDim,
                    on: widget.attaching,
                    tooltip: widget.attaching ? 'Subiendo archivo a R2…' : 'Adjuntar archivo (R2)',
                    onTap: widget.attaching ? null : widget.onAttach,
                    child: widget.attaching
                        ? SizedBox(
                            width: 17,
                            height: 17,
                            child: CircularProgressIndicator(strokeWidth: 2, color: cBrand),
                          )
                        : Icon(Icons.attach_file_rounded, size: 19, color: cDim),
                  ),
                  const SizedBox(width: 6),
                ],
                Expanded(
                  child: ConstrainedBox(
                    constraints: BoxConstraints(minHeight: 44, maxHeight: maxBox),
                    child: _field(
                      TextField(
                        controller: _ctl,
                        focusNode: widget.focusNode,
                        minLines: 1,
                        maxLines: 6,
                        keyboardType: TextInputType.multiline,
                        textInputAction: TextInputAction.newline,
                        textCapitalization: TextCapitalization.sentences,
                        cursorColor: cBrand,
                        style: TextStyle(fontFamily: Orbita.sans, fontSize: 16, height: 1.3, color: cText),
                        decoration: InputDecoration(
                          hintText: widget.hint,
                          hintMaxLines: 1,
                          hintStyle: TextStyle(fontFamily: Orbita.sans, fontSize: 16, height: 1.3, color: cText.withValues(alpha: .5)),
                          isDense: true,
                          filled: true,
                          fillColor: cBg,
                          contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
                          border: _border(cLine2),
                          enabledBorder: _border(cLine2),
                          focusedBorder: _border(cBrand),
                        ),
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                if (_voice != null) DictationMic(owner: widget.session),
                if (_voice != null)
                  DictationSendKey(
                    owner: widget.session,
                    idle: _sendKey(p),
                    onSend: _voiceAway,
                  )
                else
                  _sendKey(p),
              ],
            ),
          );
        }),
      ],
    );
  }

  static String _noAgent() => '';

  /// The strip over the row: the command list opens above it.
  final GlobalKey _stripKey = GlobalKey(debugLabel: 'slash-strip');

  /// The field under what the slash help needs: the keys it takes first (a
  /// hardware keyboard) and the anchor its list hangs from. Without slash
  /// help it is the field alone, as before.
  Widget _field(Widget field) {
    final SlashController? slash = widget.slash;
    final KeyEventResult Function(KeyEvent event)? onKey = widget.onKey;
    Widget out = field;
    if (slash != null) {
      out = SlashAnchor(controller: slash, agent: widget.slashAgent ?? _noAgent, stripKey: _stripKey, child: out);
    }
    if (onKey != null) {
      out = Focus(
        canRequestFocus: false,
        skipTraversal: true,
        onKeyEvent: (FocusNode _, KeyEvent ev) => onKey(ev),
        child: out,
      );
    }
    return out;
  }

  /// The round brand arrow (`.cv-send`).
  Widget _sendKey(DesktopPalette? p) {
    final Color onBrand = p?.onBrand ?? Orbita.onBrand;
    return WebButton(
      palette: p,
      tooltip: 'Enviar; vacío envía Enter',
      onTap: _send,
      brand: true,
      size: 44,
      radius: 22,
      lip: 2,
      child: _sending
          ? SizedBox(
              width: 18,
              height: 18,
              child: CircularProgressIndicator(
                strokeWidth: 2.5,
                color: onBrand,
                backgroundColor: onBrand.withValues(alpha: 0.30),
              ),
            )
          : WebIcon(WebIcons.send, size: 20, color: onBrand, semanticLabel: 'Enviar'),
    );
  }

  static OutlineInputBorder _border(Color c) =>
      OutlineInputBorder(borderRadius: BorderRadius.circular(14), borderSide: BorderSide(color: c));
}
