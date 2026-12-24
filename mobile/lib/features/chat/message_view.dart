import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/models/transcript.dart';
import '../../ui/palettes.dart';
import '../../ui/stepped_ticker.dart';
import '../../ui/style_prefs.dart';
import '../../ui/theme.dart';
import '../../ui/web_kit.dart';
import '../desktop/desktop_audio.dart';
import '../voice/chat_voice.dart';
import 'markdown.dart';
import 'slash_popup.dart';

/// Parsed markdown per message, kept on the message object (messages are
/// reused across polls while their content is equal).
class _Rendered {
  _Rendered(this.blocks);
  final List<MdBlock> blocks;
  String? plain;
}

_Rendered _render(ChatMessage m) {
  final Object? cache = m.renderCache;
  if (cache is _Rendered) return cache;
  final _Rendered r = _Rendered(parseMarkdown(m.text));
  m.renderCache = r;
  return r;
}

/// Clean text of a message for the clipboard (no `**`, bullets as «•»).
String plainOf(ChatMessage m) {
  final _Rendered r = _render(m);
  return r.plain ??= markdownPlain(r.blocks);
}

/// «✎ Editar» on an answer: its text becomes editable right in its card, only
/// here (the agent never sees it), to fix it before copying (`Chat::edit`).
/// One card at a time; «Listo» keeps the change («Editado solo aquí», «Ver
/// original»), «Deshacer» goes back to the agent's text.
class BubbleEdits extends ChangeNotifier {
  ChatMessage? _editing;
  final Expando<String> _edited = Expando<String>('edited');

  /// Reads the open editor (set by the card while it edits).
  String Function()? _reader;

  ChatMessage? get editing => _editing;

  /// What the open editor holds now, else the kept edit, else the plain text.
  String currentText(ChatMessage m) =>
      (identical(_editing, m) ? _reader?.call() : null) ?? _edited[m] ?? plainOf(m);

  /// Closes an open editor keeping its changes («Listo»), if any is open.
  void finishOpen() {
    final ChatMessage? m = _editing;
    if (m != null) finish(m, currentText(m));
  }
  bool isEditing(ChatMessage m) => identical(_editing, m);
  String? editedText(ChatMessage m) => _edited[m];

  void start(ChatMessage m) {
    if (identical(_editing, m)) return;
    _editing = m;
    notifyListeners();
  }

  /// Leaves edit mode keeping [text] (when it differs from the original).
  void finish(ChatMessage m, String text) {
    if (text != plainOf(m)) _edited[m] = text;
    if (identical(_editing, m)) _editing = null;
    notifyListeners();
  }

  /// Back to the agent's text.
  void restore(ChatMessage m) {
    _edited[m] = null;
    if (identical(_editing, m)) _editing = null;
    notifyListeners();
  }
}

/// One transcript message as `chat.rs` `bubble()` + `.cv-*` CSS draw it:
/// the agent's answer card, the person's brand bubble, or slim tool lines.
class MessageView extends StatelessWidget {
  const MessageView(this.message, {super.key, required this.edits, this.desktop = false});

  final ChatMessage message;
  final BubbleEdits edits;
  final bool desktop;

  @override
  Widget build(BuildContext context) {
    switch (message.role) {
      case ChatRole.user:
        return _MeBubble(message, desktop: desktop);
      case ChatRole.assistant:
        return _AiCard(message, edits: edits, desktop: desktop);
      case ChatRole.tool:
        return _ToolLines(message, desktop: desktop);
    }
  }
}

/// `.cv-act`: 44 px raised button under a bubble (`--bg` face, radius 12,
/// 600 13.5 px). [me]: the translucent variant inside the brand bubble.
class CvAct extends StatelessWidget {
  const CvAct({
    super.key,
    required this.label,
    required this.onTap,
    this.me = false,
    this.primary = false,
    this.ok = false,
    this.icon,
    this.materialIcon,
  });

  final String label;
  final VoidCallback? onTap;
  final bool me;
  final bool primary;
  final bool ok;
  final WebIconData? icon;
  final IconData? materialIcon;

  @override
  Widget build(BuildContext context) {
    // Desktop follows the active theme; without it these keys were Noche
    // blocks on the light themes.
    final DesktopPalette? pal = Theme.of(context).extension<DesktopPalette>();
    final Color ink = ok
        ? (pal?.done ?? Orbita.done)
        : primary
            ? (pal?.onBrand ?? Orbita.onBrand)
            : me
                ? Colors.white
                : (pal?.text ?? Orbita.text);
    final Widget text = Text(label, style: TextStyle(fontFamily: Orbita.sans, fontSize: 12, fontWeight: FontWeight.w600, color: ink));
    final Widget? leading = icon != null
        ? WebIcon(icon!, size: 13.5, color: ink)
        : (materialIcon != null ? Icon(materialIcon!, size: 13.5, color: ink) : null);
    return SelectionContainer.disabled(
      child: WebButton(
        onTap: onTap,
        palette: pal,
        face: primary
            ? (pal?.brand ?? Orbita.brand)
            : (me ? Colors.black.withValues(alpha: .18) : (pal?.panel ?? Orbita.bg)),
        ink: ink,
        on: ok,
        radius: 8,
        lip: 1,
        minHeight: me ? 30 : 32,
        padding: const EdgeInsets.symmetric(horizontal: 10),
        child: leading == null
            ? text
            : Row(mainAxisSize: MainAxisSize.min, children: <Widget>[leading, const SizedBox(width: 4), text]),
      ),
    );
  }
}

/// A [CvAct] that copies and says «Copiado» (or [copiedLabel]) for 1.6 s + SnackBar.
class CopyAct extends StatefulWidget {
  const CopyAct({
    super.key,
    required this.text,
    this.label = 'Copiar',
    this.copiedLabel = 'Copiado',
    this.iconData = Icons.content_copy_rounded,
    this.me = false,
    this.primary = false,
  });

  final String Function() text;
  final String label;
  final String copiedLabel;
  final IconData? iconData;
  final bool me;
  final bool primary;

  @override
  State<CopyAct> createState() => _CopyActState();
}

class _CopyActState extends State<CopyAct> {
  bool _ok = false;
  Timer? _t;

  @override
  void dispose() {
    _t?.cancel();
    super.dispose();
  }

  Future<void> _copy() async {
    await Clipboard.setData(ClipboardData(text: widget.text()));
    if (!mounted) return;
    setState(() => _ok = true);
    _t?.cancel();
    _t = Timer(const Duration(milliseconds: 1600), () {
      if (mounted) setState(() => _ok = false);
    });
    ScaffoldMessenger.maybeOf(context)
      ?..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(
        content: Text(widget.copiedLabel),
        duration: const Duration(milliseconds: 1400),
      ));
  }

  @override
  Widget build(BuildContext context) => CvAct(
        label: _ok ? widget.copiedLabel : widget.label,
        materialIcon: _ok ? Icons.check_rounded : widget.iconData,
        onTap: _copy,
        me: widget.me,
        primary: widget.primary && !_ok,
        ok: _ok,
      );
}

/// The person's own message in `Lectura`: a quiet surface tinted with the
/// brand and marked «TÚ», in upright text. (A rule on the left with italics
/// is how a markdown quote looks; a prompt must not read as one.) The
/// delivered message and the one still in the outbox share it, so a message
/// keeps its place and shape when it arrives.
class MeSurface extends StatelessWidget {
  const MeSurface({
    super.key,
    required this.child,
    this.footer,
    this.desktop = false,
    this.palette,
    this.edge,
    this.faded = false,
  });

  final Widget child;

  /// Under the surface: the copy pills, or the state of a message on its way.
  final Widget? footer;
  final bool desktop;

  /// Desktop theme; null keeps the fixed Noche colours of the mobile chat.
  final DesktopPalette? palette;

  /// A message that needs the person: its border in that colour, thicker.
  final Color? edge;

  /// Still on its way: a fainter surface with its text in the dim ink (the
  /// caller passes [textStyle] with `faded`). No `Opacity`: it would take the
  /// text under 4.5:1 on the light themes and cost an offscreen layer.
  final bool faded;

  /// Height the footer keeps on desktop (a copy pill), so a state line
  /// turning into the pills moves nothing.
  static const double desktopFooter = 26;

  /// The text of the message on the surface.
  static TextStyle textStyle(DesktopPalette? pal, {bool faded = false}) => TextStyle(
        fontFamily: Orbita.sans,
        fontSize: 15,
        height: 1.55,
        color: faded ? (pal?.dim ?? Orbita.dim) : (pal?.text ?? Orbita.text),
      );

  /// The fill and the hairline of the surface for a theme.
  static Color fill(DesktopPalette? pal, {bool faded = false}) =>
      webMix(pal?.brand ?? Orbita.brand, faded ? .03 : .07, pal?.panel ?? Orbita.panel);
  static Color hairline(DesktopPalette? pal, {bool faded = false}) =>
      webMix(pal?.brand ?? Orbita.brand, faded ? .10 : .22, pal?.line ?? Orbita.line);

  /// «TÚ»: the brand, pulled towards the text until it reads on the fill.
  static Color labelInk(DesktopPalette? pal) => webMix(pal?.brand ?? Orbita.brand, .62, pal?.text ?? Orbita.text);

  @override
  Widget build(BuildContext context) {
    final DesktopPalette? pal = palette;
    final Color? attention = edge;
    final Widget surface = Container(
      key: const ValueKey<String>('cv-me-surface'),
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
      decoration: BoxDecoration(
        color: fill(pal, faded: faded),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          color: attention ?? hairline(pal, faded: faded),
          width: attention != null ? 2 : ((pal?.isContrast ?? false) ? 1.5 : 1),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          SelectionContainer.disabled(
            child: Text(
              'TÚ',
              style: TextStyle(
                fontFamily: Orbita.mono,
                fontSize: 10,
                height: 1.3,
                fontWeight: FontWeight.w700,
                letterSpacing: .6,
                color: faded ? (pal?.dim ?? Orbita.dim) : labelInk(pal),
              ),
            ),
          ),
          const SizedBox(height: 3),
          child,
        ],
      ),
    );
    final Widget? foot = footer;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        surface,
        if (foot != null) ...<Widget>[
          const SizedBox(height: 6),
          ConstrainedBox(
            constraints: BoxConstraints(minHeight: desktop ? desktopFooter : 0),
            child: Align(alignment: Alignment.centerLeft, heightFactor: 1, child: foot),
          ),
        ],
      ],
    );
  }
}

class _MeBubble extends StatelessWidget {
  const _MeBubble(this.message, {this.desktop = false});
  final ChatMessage message;
  final bool desktop;

  @override
  Widget build(BuildContext context) {
    final DesktopPalette? dpal = desktop ? DesktopPalette.of(context) : null;
    final Color brand = dpal?.brand ?? Orbita.brand;
    final Color dim = dpal?.dim ?? Orbita.dim;
    final Color panel = dpal?.panel ?? Orbita.panel;
    final Color line = dpal?.line ?? Orbita.line;
    return ListenableBuilder(
      listenable: StylePrefs.instance.chatStyle,
      builder: (BuildContext context, Widget? _) {
        final ChatMarkdownStyle style = StylePrefs.instance.chatStyle.value;
        // A slash command the person sent: its name as a pill, then what
        // followed it. Never markdown («/model *x*» is literal).
        if (message.cmdName case final String command) {
          if (style == ChatMarkdownStyle.lectura) {
            return MeSurface(
              desktop: desktop,
              palette: dpal,
              footer: desktop
                  ? _DesktopActPill(text: () => message.text, label: 'Copiar')
                  : CopyAct(text: () => message.text, label: 'Copiar'),
              child: SlashPillText(
                key: const ValueKey<String>('cv-me-command'),
                name: command,
                args: message.cmdArgs,
                style: MeSurface.textStyle(dpal),
                palette: dpal,
              ),
            );
          }
          return Align(
            alignment: Alignment.centerRight,
            child: Container(
              padding: const EdgeInsets.fromLTRB(14, 9, 14, 9),
              decoration: BoxDecoration(
                color: brand,
                borderRadius: const BorderRadius.only(
                  topLeft: Radius.circular(18),
                  topRight: Radius.circular(18),
                  bottomLeft: Radius.circular(18),
                  bottomRight: Radius.circular(4),
                ),
              ),
              child: SlashPillText(
                key: const ValueKey<String>('cv-me-command'),
                name: command,
                args: message.cmdArgs,
                style: TextStyle(
                  fontFamily: Orbita.sans,
                  fontSize: 14,
                  height: 1.5,
                  color: dpal?.onBrand ?? Colors.white,
                ),
                palette: dpal,
                onBrand: true,
              ),
            ),
          );
        }
        final List<MdBlock> blocks = _render(message).blocks;

        if (style == ChatMarkdownStyle.lectura) {
          return MeSurface(
            desktop: desktop,
            palette: dpal,
            footer: Wrap(
              spacing: 6,
              children: <Widget>[
                if (desktop) ...<Widget>[
                  _DesktopActPill(text: () => plainOf(message), label: 'Copiar'),
                  _DesktopActPill(text: () => message.text, label: 'MD', copiedLabel: 'MD copiado'),
                ] else ...<Widget>[
                  CopyAct(text: () => plainOf(message), label: 'Copiar'),
                  CopyAct(text: () => message.text, label: 'MD', copiedLabel: 'MD copiado', iconData: Icons.code_rounded),
                ],
              ],
            ),
            child: desktop
                ? Text(plainOf(message), style: MeSurface.textStyle(dpal))
                : MarkdownView(blocks, fontSize: 15, lineHeight: 1.55, me: true, style: style),
          );
        }

        if (style == ChatMarkdownStyle.terminal) {
          return Container(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 6),
            decoration: BoxDecoration(
              color: panel,
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: line),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                MarkdownView(blocks, fontSize: 13.5, lineHeight: 1.5, me: true, style: style),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 6,
                  children: <Widget>[
                    if (desktop) ...<Widget>[
                      _DesktopActPill(text: () => plainOf(message), label: 'Copiar'),
                      _DesktopActPill(text: () => message.text, label: 'MD', copiedLabel: 'MD copiado'),
                    ] else ...<Widget>[
                      CopyAct(text: () => plainOf(message), label: 'Copiar'),
                      CopyAct(text: () => message.text, label: 'MD', copiedLabel: 'MD copiado', iconData: Icons.code_rounded),
                    ],
                  ],
                ),
              ],
            ),
          );
        }

        if (style == ChatMarkdownStyle.denso) {
          return Container(
            padding: const EdgeInsets.symmetric(vertical: 4),
            decoration: BoxDecoration(border: Border(bottom: BorderSide(color: line))),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                SizedBox(
                  width: 50,
                  child: Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Text(
                      'TÚ',
                      style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, fontWeight: FontWeight.w700, color: dim),
                    ),
                  ),
                ),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      MarkdownView(blocks, fontSize: 13, lineHeight: 1.45, me: true, style: style),
                      const SizedBox(height: 4),
                      Wrap(
                        spacing: 6,
                        children: <Widget>[
                          if (desktop) ...<Widget>[
                            _DesktopActPill(text: () => plainOf(message), label: 'Copiar'),
                            _DesktopActPill(text: () => message.text, label: 'MD', copiedLabel: 'MD copiado'),
                          ] else ...<Widget>[
                            CopyAct(text: () => plainOf(message), label: 'Copiar'),
                            CopyAct(text: () => message.text, label: 'MD', copiedLabel: 'MD copiado', iconData: Icons.code_rounded),
                          ],
                        ],
                      ),
                    ],
                  ),
                ),
              ],
            ),
          );
        }

        return Align(
          alignment: Alignment.centerRight,
          child: FractionallySizedBox(
            widthFactor: .85,
            alignment: Alignment.centerRight,
            child: Align(
              alignment: Alignment.centerRight,
              child: IntrinsicWidth(
                child: Container(
                  padding: const EdgeInsets.fromLTRB(14, 10, 14, 6),
                  decoration: BoxDecoration(
                    color: brand,
                    borderRadius: const BorderRadius.only(
                      topLeft: Radius.circular(18),
                      topRight: Radius.circular(18),
                      bottomLeft: Radius.circular(18),
                      bottomRight: Radius.circular(4),
                    ),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.end,
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      MarkdownView(blocks, fontSize: 14, lineHeight: 1.5, me: true, style: style),
                      const SizedBox(height: 8),
                      Wrap(
                        spacing: 6,
                        children: <Widget>[
                          CopyAct(text: () => plainOf(message), me: true),
                          CopyAct(text: () => message.text, label: 'MD', copiedLabel: 'MD copiado', iconData: Icons.code_rounded, me: true),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

class _AiCard extends StatelessWidget {
  const _AiCard(this.message, {required this.edits, this.desktop = false});
  final ChatMessage message;
  final BubbleEdits edits;
  final bool desktop;

  @override
  Widget build(BuildContext context) {
    final DesktopPalette? dpal = desktop ? DesktopPalette.of(context) : null;
    final Color brand = dpal?.brand ?? Orbita.brand;
    final Color line = dpal?.line ?? Orbita.line;
    final Color line2 = dpal?.line2 ?? Orbita.line2;
    final Color panel = dpal?.panel ?? Orbita.panel;
    final Color panel2 = dpal?.panel2 ?? Orbita.panel2;
    final Color bar = dpal?.bar ?? Orbita.bar;
    final Color done = dpal?.done ?? Orbita.done;
    final Color textCol = dpal?.text ?? Orbita.text;
    final Color faint = dpal?.faint ?? Orbita.faint;

    return ListenableBuilder(
      listenable: Listenable.merge(<Listenable>[edits, StylePrefs.instance.chatStyle]),
      builder: (BuildContext context, Widget? _) {
        final ChatMarkdownStyle style = StylePrefs.instance.chatStyle.value;
        final bool editing = edits.isEditing(message);
        final String? edited = edits.editedText(message);
        final TextStyle editTextStyle = TextStyle(
          fontFamily: style.fontFamily,
          fontFamilyFallback: style.fontFamilyFallback,
          fontSize: style.fontSize,
          height: style.lineHeight,
          color: textCol,
        );
        final Widget body = editing
            ? _EditBody(message: message, edits: edits, initial: edited ?? plainOf(message), textStyle: editTextStyle)
            : edited != null
                ? Text(edited, style: editTextStyle)
                : MarkdownView(_render(message).blocks, style: style);

        final EdgeInsets pad = switch (style) {
          ChatMarkdownStyle.lectura => desktop ? EdgeInsets.zero : const EdgeInsets.fromLTRB(12, 10, 12, 8),
          ChatMarkdownStyle.documento => const EdgeInsets.fromLTRB(9, 9, 9, 8),
          ChatMarkdownStyle.terminal => const EdgeInsets.fromLTRB(11, 8, 11, 6),
          ChatMarkdownStyle.tarjetas => const EdgeInsets.fromLTRB(12, 10, 12, 8),
          ChatMarkdownStyle.denso => const EdgeInsets.fromLTRB(9, 6, 9, 5),
        };

        final Widget actions = desktop
            ? Wrap(
                spacing: 6,
                runSpacing: 6,
                children: <Widget>[
                  if (editing)
                    _DesktopActPill(
                      key: const ValueKey<String>('ai-copy-plain'),
                      text: () => edits.currentText(message),
                      label: 'Copiar editado',
                    )
                  else
                    _DesktopActPill(
                      key: const ValueKey<String>('ai-copy-plain'),
                      text: () => edited ?? plainOf(message),
                      label: 'Copiar',
                      copiedLabel: 'Copiado',
                    ),
                  if (!editing)
                    _DesktopActPill(
                      key: const ValueKey<String>('ai-copy-md'),
                      text: () => message.text,
                      label: 'MD',
                      copiedLabel: 'MD copiado',
                    ),
                  if (!editing)
                    _DesktopSpeakPill(text: message.text),
                  if (!editing)
                    _DesktopPlainBtn(
                      key: const ValueKey<String>('ai-edit'),
                      label: 'Editar',
                      onTap: () => edits.start(message),
                    ),
                  if (editing)
                    _DesktopPlainBtn(label: 'Listo', onTap: () => edits.finish(message, edits.currentText(message))),
                  if (editing || edited != null)
                    _DesktopPlainBtn(label: editing ? 'Deshacer' : 'Ver original', onTap: () => edits.restore(message)),
                ],
              )
            : Wrap(
                spacing: 6,
                runSpacing: 6,
                children: <Widget>[
                  if (editing)
                    CopyAct(
                      key: const ValueKey<String>('ai-copy-plain'),
                      text: () => edits.currentText(message),
                      label: 'Copiar editado',
                      primary: true,
                    )
                  else
                    CopyAct(
                      key: const ValueKey<String>('ai-copy-plain'),
                      text: () => edited ?? plainOf(message),
                      label: 'Copiar',
                      copiedLabel: 'Copiado',
                    ),
                  if (!editing)
                    CopyAct(
                      key: const ValueKey<String>('ai-copy-md'),
                      text: () => message.text,
                      label: 'MD',
                      copiedLabel: 'MD copiado',
                      iconData: Icons.code_rounded,
                    ),
                  if (!editing)
                    CvAct(
                      key: const ValueKey<String>('ai-edit'),
                      label: 'Editar',
                      materialIcon: Icons.edit_outlined,
                      onTap: () => edits.start(message),
                    ),
                  if (editing)
                    CvAct(label: 'Listo', onTap: () => edits.finish(message, edits.currentText(message))),
                  if (editing || edited != null)
                    CvAct(label: editing ? 'Deshacer' : 'Ver original', onTap: () => edits.restore(message)),
                  ReadAloudAct(text: message.text),
                ],
              );

        final Widget content = Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            if (style == ChatMarkdownStyle.tarjetas)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Row(
                  children: <Widget>[
                    Container(width: 6, height: 6, decoration: BoxDecoration(color: brand, shape: BoxShape.circle)),
                    const SizedBox(width: 6),
                    Text(
                      'RESPUESTA',
                      style: TextStyle(
                        fontFamily: Orbita.mono,
                        fontSize: 10,
                        fontWeight: FontWeight.w700,
                        letterSpacing: 0.8,
                        color: faint,
                      ),
                    ),
                  ],
                ),
              ),
            body,
            SizedBox(height: desktop ? 10 : 6),
            actions,
            if (edited != null && !editing)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text('Editado solo aquí',
                    style: TextStyle(fontFamily: Orbita.sans, fontSize: 11, fontWeight: FontWeight.w600, color: faint)),
              ),
          ],
        );

        // Desktop Lectura: clean editorial prose directly on canvas (no boxy card border)
        if (desktop && style == ChatMarkdownStyle.lectura) {
          return Container(
            key: ValueKey<String>('ai-card-${style.id}'),
            padding: pad,
            child: content,
          );
        }

        if (style == ChatMarkdownStyle.documento) {
          return Container(
            key: ValueKey<String>('ai-card-${style.id}'),
            padding: pad,
            decoration: BoxDecoration(
              color: Colors.transparent,
              border: Border(bottom: BorderSide(color: editing ? brand : line)),
            ),
            child: content,
          );
        }

        if (style == ChatMarkdownStyle.terminal) {
          return ClipRRect(
            key: ValueKey<String>('ai-card-${style.id}'),
            borderRadius: BorderRadius.circular(8),
            child: Container(
              padding: pad,
              decoration: BoxDecoration(
                color: bar,
                border: Border(left: BorderSide(color: editing ? brand : done.withValues(alpha: 0.7), width: 2.5)),
              ),
              child: content,
            ),
          );
        }

        final Color bg = style == ChatMarkdownStyle.tarjetas ? panel2 : panel;
        final Color border = editing
            ? brand
            : (style == ChatMarkdownStyle.tarjetas ? line2 : line);
        final BorderRadius radius = switch (style) {
          ChatMarkdownStyle.tarjetas => BorderRadius.circular(16),
          ChatMarkdownStyle.denso => BorderRadius.circular(12),
          _ => const BorderRadius.only(
              topLeft: Radius.circular(18),
              topRight: Radius.circular(18),
              bottomRight: Radius.circular(18),
              bottomLeft: Radius.circular(4),
            ),
        };
        return Container(
          key: ValueKey<String>('ai-card-${style.id}'),
          padding: pad,
          decoration: BoxDecoration(
            color: bg,
            border: Border.all(color: border),
            borderRadius: radius,
            boxShadow: style == ChatMarkdownStyle.tarjetas
                ? <BoxShadow>[
                    BoxShadow(
                      color: Colors.black.withValues(alpha: dpal?.isLight == true ? 0.10 : 0.20),
                      blurRadius: 14,
                      offset: const Offset(0, 6),
                    ),
                  ]
                : null,
          ),
          child: content,
        );
      },
    );
  }
}

/// Subtle desktop `.cv-acts` button (`height: 26`, `radius: 7`, `bg: panel`, `border: line`).
class _DesktopPlainBtn extends StatelessWidget {
  const _DesktopPlainBtn({super.key, required this.label, required this.onTap, this.active = false});

  final String label;
  final VoidCallback onTap;
  final bool active;

  @override
  Widget build(BuildContext context) {
    final DesktopPalette pal = DesktopPalette.of(context);
    return SelectionContainer.disabled(
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(7),
        child: Container(
          height: 26,
          padding: const EdgeInsets.symmetric(horizontal: 10),
          decoration: BoxDecoration(
            color: active ? pal.brand.withValues(alpha: 0.14) : pal.panel,
            borderRadius: BorderRadius.circular(7),
            border: Border.all(color: active ? pal.brand : pal.line),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Text(
                label,
                style: TextStyle(
                  fontFamily: Orbita.sans,
                  fontSize: 11.5,
                  fontWeight: FontWeight.w500,
                  color: active ? pal.brand : pal.dim,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _DesktopActPill extends StatefulWidget {
  const _DesktopActPill({
    super.key,
    required this.text,
    required this.label,
    this.copiedLabel = 'Copiado',
  });

  final String Function() text;
  final String label;
  final String copiedLabel;

  @override
  State<_DesktopActPill> createState() => _DesktopActPillState();
}

class _DesktopActPillState extends State<_DesktopActPill> {
  bool _ok = false;
  Timer? _t;

  @override
  void dispose() {
    _t?.cancel();
    super.dispose();
  }

  Future<void> _copy() async {
    await Clipboard.setData(ClipboardData(text: widget.text()));
    if (!mounted) return;
    setState(() => _ok = true);
    _t?.cancel();
    _t = Timer(const Duration(milliseconds: 1600), () {
      if (mounted) setState(() => _ok = false);
    });
  }

  @override
  Widget build(BuildContext context) => _DesktopPlainBtn(
        label: _ok ? widget.copiedLabel : widget.label,
        active: _ok,
        onTap: () => unawaited(_copy()),
      );
}

class _DesktopSpeakPill extends StatelessWidget {
  const _DesktopSpeakPill({required this.text});

  final String text;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<bool>(
      valueListenable: DesktopAudio.instance.speaking,
      builder: (BuildContext _, bool speaking, Widget? _) => _DesktopPlainBtn(
        label: speaking ? 'Detener' : 'Leer',
        active: speaking,
        onTap: () {
          if (speaking) {
            unawaited(DesktopAudio.instance.stopSpeaking());
          } else {
            unawaited(DesktopAudio.instance.speak(text));
          }
        },
      ),
    );
  }
}

/// The answer's text, editable in place (dashed brand outline on the web).
class _EditBody extends StatefulWidget {
  const _EditBody({required this.message, required this.edits, required this.initial, required this.textStyle});
  final ChatMessage message;
  final BubbleEdits edits;
  final String initial;
  final TextStyle textStyle;

  @override
  State<_EditBody> createState() => _EditBodyState();
}

class _EditBodyState extends State<_EditBody> {
  late final TextEditingController _c = TextEditingController(text: widget.initial);

  String _read() => _c.text;

  @override
  void initState() {
    super.initState();
    widget.edits._reader = _read;
  }

  @override
  void dispose() {
    if (widget.edits._reader == _read) widget.edits._reader = null;
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final DesktopPalette? pal = Theme.of(context).extension<DesktopPalette>();
    final Color brand = pal?.brand ?? Orbita.brand;
    return Container(
      padding: const EdgeInsets.all(5),
      decoration: BoxDecoration(
        border: Border.all(color: brand.withValues(alpha: .7), width: 2),
        borderRadius: BorderRadius.circular(4),
      ),
      child: TextField(
        controller: _c,
        autofocus: true,
        maxLines: null,
        keyboardType: TextInputType.multiline,
        cursorColor: brand,
        style: widget.textStyle,
        decoration: const InputDecoration(
          isCollapsed: true,
          filled: false,
          border: InputBorder.none,
          enabledBorder: InputBorder.none,
          focusedBorder: InputBorder.none,
        ),
      ),
    );
  }
}

/// `1D · Lectura` collapsed tool steps at the bottom of a response:
/// starts collapsed showing the step count + latest step preview; tapping
/// expands every mono tool line cleanly. Strictly emoji-free.
class _ToolLines extends StatefulWidget {
  const _ToolLines(this.message, {this.desktop = false});
  final ChatMessage message;
  final bool desktop;

  @override
  State<_ToolLines> createState() => _ToolLinesState();
}

class _ToolLinesState extends State<_ToolLines> {
  bool _open = false;

  @override
  Widget build(BuildContext context) {
    final DesktopPalette? dpal = widget.desktop ? DesktopPalette.of(context) : null;
    final Color panelBg = dpal?.panel ?? Orbita.panel2.withValues(alpha: 0.45);
    final Color lineCol = dpal?.line ?? Orbita.line;
    final Color faintCol = dpal?.faint ?? Orbita.faint;
    final Color dimCol = dpal?.dim ?? Orbita.dim;
    final List<String> lines = widget.message.text
        .split('\n')
        .where((String l) => l.trim().isNotEmpty)
        .toList();
    if (lines.isEmpty) return const SizedBox.shrink();
    final int count = lines.length;
    // What a slash command printed is not a tool step.
    final String summary = widget.message.isCommandOutput
        ? 'Salida del comando'
        : widget.desktop
            ? (count == 1 ? '1 paso de herramienta' : '$count pasos de herramientas')
            : (count == 1 ? '1 paso' : '$count pasos');
    final String preview = lines.last;
    return Align(
      alignment: Alignment.centerLeft,
      child: Container(
        key: const ValueKey<String>('tool-steps-disclosure'),
        decoration: BoxDecoration(
          color: panelBg,
          borderRadius: BorderRadius.circular(widget.desktop ? 8 : 10),
          border: Border.all(color: lineCol),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            SelectionContainer.disabled(
              child: GestureDetector(
                key: const ValueKey<String>('tool-steps-toggle'),
                onTap: () => setState(() => _open = !_open),
                behavior: HitTestBehavior.opaque,
                child: Padding(
                  padding: EdgeInsets.symmetric(horizontal: 10, vertical: widget.desktop ? 5 : 7),
                  child: Row(
                    children: <Widget>[
                      Icon(
                        widget.desktop
                            ? (_open ? Icons.keyboard_arrow_down_rounded : Icons.chevron_right_rounded)
                            : Icons.terminal_rounded,
                        size: widget.desktop ? 15 : 13,
                        color: faintCol,
                      ),
                      const SizedBox(width: 6),
                      Text(
                        summary,
                        style: TextStyle(
                          fontFamily: Orbita.mono,
                          fontSize: 11,
                          fontWeight: widget.desktop ? FontWeight.w500 : FontWeight.w700,
                          color: dimCol,
                        ),
                      ),
                      if (!_open) ...<Widget>[
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            preview,
                            maxLines: 1,
                            softWrap: false,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontFamily: Orbita.mono,
                              fontSize: 11,
                              color: faintCol,
                              height: 1.3,
                            ),
                          ),
                        ),
                      ] else
                        const Spacer(),
                      if (!widget.desktop) ...<Widget>[
                        const SizedBox(width: 4),
                        Icon(
                          _open ? Icons.expand_less_rounded : Icons.expand_more_rounded,
                          size: 16,
                          color: faintCol,
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ),
            if (_open)
              Container(
                padding: const EdgeInsets.fromLTRB(10, 6, 10, 8),
                decoration: BoxDecoration(
                  border: Border(top: BorderSide(color: lineCol)),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    for (final (int i, String l) in lines.indexed) ...<Widget>[
                      if (i > 0) const SizedBox(height: 4),
                      Text(
                        l,
                        softWrap: true,
                        style: TextStyle(
                          fontFamily: Orbita.mono,
                          fontSize: 11.5,
                          color: dimCol,
                          height: 1.4,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// `.cv-typing`: the agent is on it (three bouncing dots in a card; inline on desktop).
/// Uses [SteppedPulseClock] so active typing never drives a 60fps ticker.
class TypingBubble extends StatelessWidget {
  const TypingBubble({super.key, this.desktop = false});

  final bool desktop;

  @override
  Widget build(BuildContext context) {
    // Still too when hidden (a chat the desktop keeps mounted off screen, a
    // covered route): the shared clock is a timer, TickerMode alone does not
    // stop it, so nothing may listen to it from there.
    final bool still = (MediaQuery.maybeDisableAnimationsOf(context) ?? false) || !TickerMode.of(context);
    final DesktopPalette? dpal = desktop ? DesktopPalette.of(context) : null;
    final Color dotColor = dpal?.brand ?? Orbita.dim;
    final Widget dots = still
        ? _dots(0.0, dotColor)
        : ListenableBuilder(
            listenable: SteppedPulseClock.instance,
            builder: (BuildContext context, Widget? _) => _dots(SteppedPulseClock.instance.typingPhase, dotColor),
          );
    if (desktop) {
      return Align(
        alignment: Alignment.centerLeft,
        child: Semantics(
          label: 'El agente está trabajando',
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              dots,
              const SizedBox(width: 10),
              Text(
                'Trabajando…',
                style: TextStyle(
                  fontFamily: Orbita.sans,
                  fontSize: 13.5,
                  color: dpal?.dim ?? Orbita.dim,
                ),
              ),
            ],
          ),
        ),
      );
    }
    return Align(
      alignment: Alignment.centerLeft,
      child: Semantics(
        label: 'El agente está trabajando',
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 15, vertical: 13),
          decoration: BoxDecoration(
            color: Orbita.panel,
            border: Border.all(color: Orbita.line),
            borderRadius: const BorderRadius.only(
              topLeft: Radius.circular(18),
              topRight: Radius.circular(18),
              bottomRight: Radius.circular(18),
              bottomLeft: Radius.circular(4),
            ),
          ),
          child: dots,
        ),
      ),
    );
  }

  Widget _dots(double phase, Color color) => Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          for (int i = 0; i < 3; i++) ...<Widget>[
            if (i > 0) const SizedBox(width: 5),
            _dot((phase - i * .16) % 1.0, color),
          ],
        ],
      );

  /// `@keyframes cv-dot`: 0/80/100 % rest at .35, 40 % up 4 px at full.
  Widget _dot(double t, Color color) {
    final double k = t < .4 ? t / .4 : (t < .8 ? (.8 - t) / .4 : 0);
    final double e = Curves.easeInOut.transform(k.clamp(0, 1));
    return Transform.translate(
      offset: Offset(0, -4 * e),
      child: Opacity(
        opacity: .35 + .65 * e,
        child: Container(width: 6.5, height: 6.5, decoration: BoxDecoration(color: color, shape: BoxShape.circle)),
      ),
    );
  }
}

/// `.cv-skel`: three pulsing placeholders while the first answer loads.
/// Uses [SteppedPulseClock] (zero 60fps tickers).
class ChatSkeleton extends StatelessWidget {
  const ChatSkeleton({super.key});

  @override
  Widget build(BuildContext context) {
    final bool still = (MediaQuery.maybeDisableAnimationsOf(context) ?? false) || !TickerMode.of(context);
    final DesktopPalette? pal = Theme.of(context).extension<DesktopPalette>();
    final Color panel = pal?.panel ?? Orbita.panel;
    final Color line = pal?.line ?? Orbita.line;
    final Color brand = pal?.brand ?? Orbita.brand;
    Widget bar(double factor, double height, Alignment align, double delay) {
      final Widget box = Container(
        height: height,
        decoration: BoxDecoration(
          color: panel,
          border: Border.all(color: line),
          borderRadius: BorderRadius.circular(18),
        ),
      );
      return Align(
        alignment: align,
        child: FractionallySizedBox(
          widthFactor: factor,
          child: still
              ? Opacity(opacity: 0.55, child: box)
              : ListenableBuilder(
                  listenable: SteppedPulseClock.instance,
                  child: box,
                  builder: (BuildContext context, Widget? child) => Opacity(
                    opacity: .35 + .45 * ((SteppedPulseClock.instance.skeletonPhase + delay) % 1.0),
                    child: child,
                  ),
                ),
        ),
      );
    }
    return RepaintBoundary(
      child: Semantics(
        label: 'Cargando conversación',
        child: Column(
          children: <Widget>[
            ClipRRect(
              borderRadius: BorderRadius.circular(2),
              child: SizedBox(
                height: 2,
                width: double.infinity,
                child: still
                    ? const SizedBox.shrink()
                    : ListenableBuilder(
                        listenable: SteppedPulseClock.instance,
                        builder: (BuildContext context, Widget? child) => FractionalTranslation(
                          translation: Offset(-0.6 + 1.8 * SteppedPulseClock.instance.skeletonPhase, 0),
                          child: child,
                        ),
                        child: FractionallySizedBox(
                          widthFactor: 0.38,
                          alignment: Alignment.centerLeft,
                          child: DecoratedBox(
                            decoration: BoxDecoration(
                              gradient: LinearGradient(
                                colors: <Color>[
                                  brand.withValues(alpha: 0),
                                  brand,
                                  brand.withValues(alpha: 0),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
              ),
            ),
            const SizedBox(height: 10),
            bar(.62, 40, Alignment.centerRight, 0),
            const SizedBox(height: 12),
            bar(.88, 96, Alignment.centerLeft, .22),
            const SizedBox(height: 12),
            bar(.54, 56, Alignment.centerLeft, .44),
          ],
        ),
      ),
    );
  }
}
