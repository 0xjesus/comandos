import 'package:flutter/material.dart';

import '../../core/outbox/outbox_item.dart';
import '../../ui/palettes.dart';
import '../../ui/style_prefs.dart';
import '../../ui/theme.dart';
import '../../ui/web_kit.dart';
import 'markdown.dart';
import 'message_view.dart';
import 'slash_popup.dart';

/// A message of ours still in the outbox, as the web draws a message on its
/// way (`.cv-me.pending`: the brand bubble at 60 % with the text as typed),
/// with its state under it and, when the person must decide, the actions:
/// Sí llegó / Reenviar (uncertain), Reintentar (failed), Editar, Descartar.
/// A message stuck waiting its turn (no signal, a prompt open, behind
/// another one) can be discarded too, so it does not go out later.
///
/// In the `Lectura` style it is the same «TÚ» surface the delivered message
/// has ([MeSurface]), so it stays where it is when it arrives.
class OutboxBubble extends StatefulWidget {
  const OutboxBubble({
    super.key,
    required this.item,
    required this.blocked,
    required this.onRetry,
    required this.onEdit,
    required this.onDiscard,
    required this.onArrived,
    this.palette,
    this.commandName,
  });

  final OutboxItem item;

  /// The slash command this text starts with («/compact»), when the pane's
  /// agent has one by that name: it is drawn as a pill. Null: plain text.
  final String? commandName;

  /// Desktop theme; null keeps the fixed Noche colours of the mobile chat.
  final DesktopPalette? palette;

  /// Waiting behind an earlier message of the same session.
  final bool blocked;
  final VoidCallback onRetry;
  final VoidCallback onEdit;
  final VoidCallback onDiscard;
  final VoidCallback onArrived;

  @override
  State<OutboxBubble> createState() => _OutboxBubbleState();
}

class _OutboxBubbleState extends State<OutboxBubble> {
  /// «Descartar» asks once more, inline (no dialog on the web either).
  bool _confirm = false;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: Listenable.merge(<Listenable>[StylePrefs.instance.chatStyle, StylePrefs.instance.paneChatOverrides]),
        builder: (BuildContext context, Widget? _) {
          final ChatMarkdownStyle style = ChatStyleScope.of(context);
          return _body(style: style);
        },
      );

  Widget _body({required ChatMarkdownStyle style}) {
    final bool reading = style == ChatMarkdownStyle.lectura || style != ChatMarkdownStyle.tarjetas;
    final OutboxItem item = widget.item;
    final bool promptOpen = item.waitCode == WaitCode.promptOpen;
    // The status line sits straight on the feed background, so on desktop
    // it must come from the active theme (on Día the Noche hues drop to ~1.1:1).
    final DesktopPalette? pal = widget.palette;
    final Color cFaint = pal?.faint ?? Orbita.faint;
    final Color cDim = pal?.dim ?? Orbita.dim;
    final Color cWaiting = pal?.waiting ?? Orbita.waiting;
    final Color cDone = pal?.done ?? Orbita.done;
    final Color cErr = pal?.err ?? Orbita.err;
    final (Color color, String status) = switch (item.state) {
      OutboxState.queued when widget.blocked => (cFaint, 'En cola: espera al anterior'),
      OutboxState.queued || OutboxState.sending when promptOpen => (cWaiting, kWaitingForPrompt),
      OutboxState.queued => (cDim, item.lastError ?? 'En cola'),
      OutboxState.sending => (cDim, 'Enviando…'),
      OutboxState.delivered => (cDone, widget.commandName == null ? 'Entregado ✓' : 'Comando enviado ✓'),
      OutboxState.failed => (cErr, outboxFailureMessage(item.failCode)),
      OutboxState.uncertain => (cWaiting, outboxFailureMessage(FailCode.uncertain)),
    };
    final bool needsHuman = item.needsHuman;
    // Waiting, not just queued for the next instant: it already tried once
    // or waits behind another message. Never while a request is out.
    final bool stuck = item.state == OutboxState.queued && (item.attempts > 0 || widget.blocked);
    // Only a message still on its way is faded; a delivered one is a sent
    // message like any other (the agent may not show it until its turn ends).
    final bool faded = item.isPending;
    final Widget statusLine = Text(
      status,
      textAlign: reading ? TextAlign.start : TextAlign.end,
      style: TextStyle(fontFamily: Orbita.sans, fontSize: 12, fontWeight: FontWeight.w600, color: color),
    );
    final Widget? actions = needsHuman || stuck
        ? Wrap(
            alignment: reading ? WrapAlignment.start : WrapAlignment.end,
            spacing: 6,
            runSpacing: 6,
            children: _confirm
                ? <Widget>[
                    Padding(
                      padding: const EdgeInsets.only(top: 12),
                      child: Text(
                        item.state == OutboxState.uncertain || item.ambiguous
                            ? '¿Descartar? Puede que ya haya llegado.'
                            : '¿Descartar? No se enviará.',
                        style: TextStyle(fontFamily: Orbita.sans, fontSize: 13, color: cDim),
                      ),
                    ),
                    CvAct(label: 'No', onTap: () => setState(() => _confirm = false)),
                    _danger('Descartar', () {
                      setState(() => _confirm = false);
                      widget.onDiscard();
                    }),
                  ]
                : stuck
                    ? <Widget>[_danger('Descartar', () => setState(() => _confirm = true))]
                    : <Widget>[
                        if (item.state == OutboxState.uncertain) CvAct(label: 'Sí llegó', onTap: widget.onArrived),
                        CvAct(
                          label: item.state == OutboxState.uncertain ? 'Reenviar' : 'Reintentar',
                          onTap: widget.onRetry,
                        ),
                        CvAct(label: 'Editar', onTap: widget.onEdit),
                        _danger('Descartar', () => setState(() => _confirm = true)),
                      ],
          )
        : null;
    final Widget timeTag = MessageTimeTag(
      tsMs: item.createdAtMs,
      fontSize: 11,
      color: cFaint.withValues(alpha: 0.85),
    );
    if (reading) {
      return MeSurface(
        desktop: pal != null,
        palette: pal,
        timestamp: timeTag,
        edge: needsHuman ? color : null,
        faded: faded,
        footer: actions == null
            ? statusLine
            : Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[statusLine, const SizedBox(height: 6), actions],
              ),
        child: _text(MeSurface.textStyle(pal, faded: faded), onBrand: false),
      );
    }
    // In Tarjetas, match the right-aligned calm bubble of delivered `_MeBubble`.
    final Color brand = pal?.brand ?? Orbita.brand;
    return LayoutBuilder(
      builder: (BuildContext _, BoxConstraints box) {
        final double maxBubbleW = box.maxWidth.isFinite ? box.maxWidth * 0.78 : 560;
        return Align(
          alignment: Alignment.centerRight,
          child: ConstrainedBox(
            constraints: BoxConstraints(maxWidth: maxBubbleW),
            child: Opacity(
              opacity: faded ? 0.72 : 1.0,
              child: Container(
                padding: const EdgeInsets.fromLTRB(15, 10, 15, 10),
                decoration: BoxDecoration(
                  color: brand.withValues(alpha: pal?.isLight == true ? 0.13 : 0.22),
                  border: Border.all(
                    color: needsHuman ? color : brand.withValues(alpha: pal?.isLight == true ? 0.22 : 0.30),
                    width: needsHuman ? 1.5 : 1.0,
                  ),
                  borderRadius: const BorderRadius.only(
                    topLeft: Radius.circular(18),
                    topRight: Radius.circular(18),
                    bottomLeft: Radius.circular(18),
                    bottomRight: Radius.circular(5),
                  ),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    _text(
                      TextStyle(
                        fontFamily: Orbita.sans,
                        fontSize: 14.5,
                        height: 1.5,
                        color: pal?.text ?? Orbita.text,
                      ),
                      onBrand: false,
                    ),
                    const SizedBox(height: 5),
                    Wrap(
                      alignment: WrapAlignment.end,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      spacing: 6,
                      children: <Widget>[statusLine, timeTag],
                    ),
                    if (actions != null) ...<Widget>[const SizedBox(height: 6), actions],
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  /// The message as typed; a slash command with its name as a pill.
  Widget _text(TextStyle style, {required bool onBrand}) {
    final String text = widget.item.text;
    final String? command = widget.commandName;
    if (command == null || !text.startsWith(command)) return Text(text, style: style);
    return SlashPillText(
      name: command,
      args: text.substring(command.length),
      style: style,
      palette: widget.palette,
      onBrand: onBrand,
    );
  }

  Widget _danger(String label, VoidCallback onTap) => WebButton(
        onTap: onTap,
        palette: widget.palette,
        face: widget.palette?.panel ?? Orbita.bg,
        ink: widget.palette?.err ?? Orbita.err,
        radius: 12,
        lip: 2,
        padding: const EdgeInsets.symmetric(horizontal: 14),
        child: Text(label, style: const TextStyle(fontFamily: Orbita.sans, fontSize: 13.5, fontWeight: FontWeight.w600)),
      );
}

/// Over the composer while a failed message is being edited: the later
/// messages of the session wait for the edited text (or for "Descartar").
class EditHoldNote extends StatelessWidget {
  const EditHoldNote({super.key, required this.held, required this.onDiscard, this.palette});

  final int held;
  final VoidCallback onDiscard;

  /// Desktop theme; null keeps the fixed Noche colours of the mobile dock.
  final DesktopPalette? palette;

  @override
  Widget build(BuildContext context) {
    final String text = held == 0
        ? 'Editando un mensaje que no se envió'
        : held == 1
            ? '1 mensaje en espera hasta que envíes el texto editado'
            : '$held mensajes en espera hasta que envíes el texto editado';
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 6, 8, 2),
      child: Row(
        children: <Widget>[
          Expanded(
            child: Text(
              text,
              style: TextStyle(fontFamily: Orbita.sans, fontSize: 12.5, color: palette?.waiting ?? Orbita.waiting),
            ),
          ),
          WebButton(
            onTap: onDiscard,
            palette: palette,
            face: palette?.panel ?? Orbita.bg,
            ink: palette?.text ?? Orbita.text,
            radius: 10,
            lip: 2,
            minHeight: 36,
            child: const Text('Descartar edición', style: TextStyle(fontFamily: Orbita.sans, fontSize: 13, fontWeight: FontWeight.w600)),
          ),
        ],
      ),
    );
  }
}
