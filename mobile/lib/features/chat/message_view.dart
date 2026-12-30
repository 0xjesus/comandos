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
/// reused across polls while their content is equal, and incremental settled
/// prefix blocks are carried across streaming chunks).
class _Rendered {
  _Rendered(this.cache);
  final IncrementalMdCache cache;
  List<MdBlock> get blocks => cache.blocks;
  String? plain;
}

_Rendered _render(ChatMessage m) {
  final Object? cached = m.renderCache;
  if (cached is _Rendered) {
    if (cached.cache.raw == m.text) return cached;
    final IncrementalMdCache next = parseMarkdownIncremental(m.text, previous: cached.cache);
    final _Rendered updated = _Rendered(next);
    m.renderCache = updated;
    return updated;
  }
  final _Rendered r = _Rendered(parseMarkdownIncremental(m.text));
  m.renderCache = r;
  return r;
}

/// Clean text of a message for the clipboard (no `**`, bullets as «•»).
String plainOf(ChatMessage m) {
  final _Rendered r = _render(m);
  return r.plain ??= markdownPlain(r.blocks);
}

/// Headings (`(level, plainTitle)`) extracted from cached Markdown blocks (for Documento TOC).
List<(int, String)> messageHeadings(ChatMessage m) {
  if (m.role != ChatRole.assistant) return const <(int, String)>[];
  final List<(int, String)> out = <(int, String)>[];
  for (final MdBlock b in _render(m).blocks) {
    if (b is MdParagraph && b.heading > 0) {
      final String title = inlinePlain(b.text).trim();
      if (title.isNotEmpty) out.add((b.heading, title));
    }
  }
  return out;
}

final RegExp _opsErrProbeRe = RegExp(
  r'(?:^|\s)(?:error|failed|fatal|exception|panic|exit(?:ed)?\s+(?:with\s+)?code\s+[1-9]|errno|traceback|✗|✘)(?:\b|:|\s|$)',
  caseSensitive: false,
);

/// True when a message contains tool/command error signals (for Terminal Ops filter).
bool messageHasError(ChatMessage m) => _opsErrProbeRe.hasMatch(m.text);

/// True when a message is a tool call, slash command, or contains shell/code blocks.
bool messageHasCommand(ChatMessage m) {
  if (m.role == ChatRole.tool || m.cmdName != null || m.isCommandOutput) return true;
  for (final MdBlock b in _render(m).blocks) {
    if (b is MdCode) return true;
  }
  return false;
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
    final Color onBrand = pal?.onBrand ?? Orbita.onBrand;
    final Color ink = ok
        ? (pal?.done ?? Orbita.done)
        : primary
            ? onBrand
            : me
                ? onBrand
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
            : (me ? onBrand.withValues(alpha: .14) : (pal?.panel ?? Orbita.bg)),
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
      listenable: Listenable.merge(<Listenable>[StylePrefs.instance.chatStyle, StylePrefs.instance.paneChatOverrides]),
      builder: (BuildContext context, Widget? _) {
        final ChatMarkdownStyle style = ChatStyleScope.of(context);
        final void Function(String)? runCmd = MarkdownLinkScope.runCommandOf(context);
        // A slash command the person sent: its name as a pill, then what
        // followed it. Never markdown («/model *x*» is literal).
        if (message.cmdName case final String command) {
          final Widget cmdActions = Wrap(
            spacing: 6,
            children: <Widget>[
              if (desktop)
                _DesktopActPill(text: () => message.text, label: 'Copiar')
              else
                CopyAct(text: () => message.text, label: 'Copiar', me: false),
              if (runCmd != null && style != ChatMarkdownStyle.lectura)
                desktop
                    ? _DesktopPlainBtn(label: 'Re-ejecutar', onTap: () => runCmd(message.text))
                    : CvAct(
                        label: 'Re-ejecutar',
                        materialIcon: Icons.replay_rounded,
                        me: false,
                        onTap: () => runCmd(message.text),
                      ),
            ],
          );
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
          if (style == ChatMarkdownStyle.denso) {
            return LayoutBuilder(
              builder: (BuildContext _, BoxConstraints box) {
                final double railW = box.maxWidth < 420 ? 36 : 42;
                return Container(
                  padding: const EdgeInsets.symmetric(vertical: 4),
                  decoration: BoxDecoration(border: Border(bottom: BorderSide(color: line.withValues(alpha: 0.55)))),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      SizedBox(
                        width: railW,
                        child: Padding(
                          padding: const EdgeInsets.only(top: 2),
                          child: Text(
                            'TÚ',
                            style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, fontWeight: FontWeight.w700, color: brand),
                          ),
                        ),
                      ),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: <Widget>[
                            SlashPillText(
                              key: const ValueKey<String>('cv-me-command'),
                              name: command,
                              args: message.cmdArgs,
                              style: TextStyle(fontFamily: Orbita.mono, fontSize: 13, height: 1.42, color: dpal?.text ?? Orbita.text),
                              palette: dpal,
                            ),
                            const SizedBox(height: 3),
                            cmdActions,
                          ],
                        ),
                      ),
                    ],
                  ),
                );
              },
            );
          }
          if (style == ChatMarkdownStyle.documento || style == ChatMarkdownStyle.terminal) {
            return Container(
              padding: const EdgeInsets.fromLTRB(10, 6, 8, 6),
              decoration: BoxDecoration(
                color: style == ChatMarkdownStyle.terminal ? panel : panel.withValues(alpha: dpal?.isLight == true ? 1.0 : 0.65),
                borderRadius: BorderRadius.circular(style == ChatMarkdownStyle.terminal ? 6 : 8),
                border: Border.all(color: line),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Expanded(
                    child: SlashPillText(
                      key: const ValueKey<String>('cv-me-command'),
                      name: command,
                      args: message.cmdArgs,
                      style: TextStyle(
                        fontFamily: style == ChatMarkdownStyle.terminal ? Orbita.mono : Orbita.sans,
                        fontSize: style == ChatMarkdownStyle.terminal ? 13.5 : 14,
                        height: 1.45,
                        color: dpal?.text ?? Orbita.text,
                      ),
                      palette: dpal,
                    ),
                  ),
                  const SizedBox(width: 8),
                  cmdActions,
                ],
              ),
            );
          }
          // Tarjetas slash command: matches calm left-accented prompt band.
          return ClipRRect(
            borderRadius: BorderRadius.circular(10),
            child: Container(
              padding: const EdgeInsets.fromLTRB(10, 6, 8, 6),
              decoration: BoxDecoration(
                color: brand.withValues(alpha: dpal?.isLight == true ? 0.08 : 0.11),
                border: Border(left: BorderSide(color: brand, width: 2.5)),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Expanded(
                    child: SlashPillText(
                      key: const ValueKey<String>('cv-me-command'),
                      name: command,
                      args: message.cmdArgs,
                      style: TextStyle(
                        fontFamily: Orbita.sans,
                        fontSize: 14,
                        height: 1.45,
                        color: dpal?.text ?? Orbita.text,
                      ),
                      palette: dpal,
                    ),
                  ),
                  const SizedBox(width: 8),
                  cmdActions,
                ],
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

        if (style == ChatMarkdownStyle.documento) {
          return ClipRRect(
            borderRadius: BorderRadius.circular(8),
            child: Container(
              padding: const EdgeInsets.fromLTRB(12, 7, 10, 7),
              decoration: BoxDecoration(
                color: dpal?.isLight == true ? dpal!.panel2.withValues(alpha: 0.72) : panel.withValues(alpha: 0.72),
                border: Border(left: BorderSide(color: brand, width: 3)),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Wrap(
                    alignment: WrapAlignment.spaceBetween,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    spacing: 8,
                    runSpacing: 4,
                    children: <Widget>[
                      Text(
                        'TÚ',
                        style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, fontWeight: FontWeight.w700, letterSpacing: 0.7, color: dim),
                      ),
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
                  const SizedBox(height: 4),
                  MarkdownView(blocks, fontSize: 14.5, lineHeight: 1.52, me: true, style: style),
                ],
              ),
            ),
          );
        }

        if (style == ChatMarkdownStyle.terminal) {
          final Widget termActions = Wrap(
            spacing: 5,
            runSpacing: 4,
            children: <Widget>[
              if (desktop) ...<Widget>[
                _DesktopActPill(text: () => plainOf(message), label: 'Copiar'),
                _DesktopActPill(text: () => message.text, label: 'MD', copiedLabel: 'MD copiado'),
              ] else ...<Widget>[
                CopyAct(text: () => plainOf(message), label: 'Copiar'),
                CopyAct(text: () => message.text, label: 'MD', copiedLabel: 'MD copiado', iconData: Icons.code_rounded),
              ],
            ],
          );
          return Container(
            padding: const EdgeInsets.fromLTRB(10, 6, 8, 6),
            decoration: BoxDecoration(
              color: panel,
              borderRadius: BorderRadius.circular(6),
              border: Border.all(color: line),
            ),
            child: desktop
                ? Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Padding(
                        padding: const EdgeInsets.only(right: 7, top: 1),
                        child: Text(
                          '>',
                          style: TextStyle(fontFamily: Orbita.mono, fontSize: 13.5, fontWeight: FontWeight.w700, color: brand),
                        ),
                      ),
                      Expanded(child: MarkdownView(blocks, fontSize: 13.5, lineHeight: 1.44, me: true, style: style)),
                      const SizedBox(width: 8),
                      termActions,
                    ],
                  )
                : Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          Padding(
                            padding: const EdgeInsets.only(right: 7, top: 1),
                            child: Text(
                              '>',
                              style: TextStyle(fontFamily: Orbita.mono, fontSize: 13.5, fontWeight: FontWeight.w700, color: brand),
                            ),
                          ),
                          Expanded(child: MarkdownView(blocks, fontSize: 13.5, lineHeight: 1.44, me: true, style: style)),
                        ],
                      ),
                      const SizedBox(height: 5),
                      termActions,
                    ],
                  ),
          );
        }

        if (style == ChatMarkdownStyle.denso) {
          return LayoutBuilder(
            builder: (BuildContext _, BoxConstraints box) {
              final double railW = box.maxWidth < 420 ? 36 : 42;
              return Container(
                padding: const EdgeInsets.symmetric(vertical: 4),
                decoration: BoxDecoration(border: Border(bottom: BorderSide(color: line.withValues(alpha: 0.55)))),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    SizedBox(
                      width: railW,
                      child: Padding(
                        padding: const EdgeInsets.only(top: 2),
                        child: Text(
                          'TÚ',
                          style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, fontWeight: FontWeight.w700, color: brand),
                        ),
                      ),
                    ),
                    Expanded(
                      child: MarkdownView(blocks, fontSize: 13, lineHeight: 1.4, me: true, style: style),
                    ),
                    const SizedBox(width: 6),
                    if (desktop)
                      _DesktopActPill(text: () => plainOf(message), label: 'Copiar')
                    else
                      CopyAct(text: () => plainOf(message), label: 'Copiar'),
                  ],
                ),
              );
            },
          );
        }

        // `Tarjetas` (Mesa de Artefactos): compact left-accented tinted prompt band
        // subordinate to the AI deliverable card.
        return ClipRRect(
          borderRadius: BorderRadius.circular(10),
          child: Container(
            padding: const EdgeInsets.fromLTRB(10, 6, 8, 6),
            decoration: BoxDecoration(
              color: brand.withValues(alpha: dpal?.isLight == true ? 0.08 : 0.11),
              border: Border(left: BorderSide(color: brand, width: 2.5)),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Wrap(
                  alignment: WrapAlignment.spaceBetween,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  spacing: 8,
                  runSpacing: 4,
                  children: <Widget>[
                    Text(
                      'TÚ',
                      style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, fontWeight: FontWeight.w700, letterSpacing: 0.6, color: brand),
                    ),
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
                const SizedBox(height: 4),
                MarkdownView(blocks, fontSize: 14, lineHeight: 1.48, me: true, style: style),
              ],
            ),
          ),
        );
      },
    );
  }
}

enum _TarjetasFilter { all, code, tables }

class _AiCard extends StatefulWidget {
  const _AiCard(this.message, {required this.edits, this.desktop = false});
  final ChatMessage message;
  final BubbleEdits edits;
  final bool desktop;

  @override
  State<_AiCard> createState() => _AiCardState();
}

class _AiCardState extends State<_AiCard> {
  _TarjetasFilter _tab = _TarjetasFilter.all;
  bool _densoCollapsed = false;

  ChatMessage get message => widget.message;
  BubbleEdits get edits => widget.edits;
  bool get desktop => widget.desktop;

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
    final Color dim = dpal?.dim ?? Orbita.dim;
    final Color faint = dpal?.faint ?? Orbita.faint;

    return ListenableBuilder(
      listenable: Listenable.merge(<Listenable>[edits, StylePrefs.instance.chatStyle, StylePrefs.instance.paneChatOverrides]),
      builder: (BuildContext context, Widget? _) {
        final ChatMarkdownStyle style = ChatStyleScope.of(context);
        final bool editing = edits.isEditing(message);
        final String? edited = edits.editedText(message);
        final List<MdBlock> allBlocks = _render(message).blocks;
        final List<MdCode> codeBlocks = allBlocks.whereType<MdCode>().toList();
        final List<MdTable> tableBlocks = allBlocks.whereType<MdTable>().toList();
        final _TarjetasFilter effectiveTab = switch (_tab) {
          _TarjetasFilter.code when codeBlocks.isEmpty => _TarjetasFilter.all,
          _TarjetasFilter.tables when tableBlocks.isEmpty => _TarjetasFilter.all,
          _ => _tab,
        };
        final List<MdBlock> shownBlocks = style == ChatMarkdownStyle.tarjetas
            ? switch (effectiveTab) {
                _TarjetasFilter.all => allBlocks,
                _TarjetasFilter.code => codeBlocks,
                _TarjetasFilter.tables => tableBlocks,
              }
            : allBlocks;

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
                : (style == ChatMarkdownStyle.denso && _densoCollapsed)
                    ? Text(
                        plainOf(message),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: editTextStyle.copyWith(color: dim),
                      )
                    : MarkdownView(shownBlocks, style: style);

        final EdgeInsets pad = switch (style) {
          ChatMarkdownStyle.lectura => desktop ? EdgeInsets.zero : const EdgeInsets.fromLTRB(12, 10, 12, 8),
          ChatMarkdownStyle.documento => desktop ? const EdgeInsets.fromLTRB(0, 2, 0, 8) : const EdgeInsets.fromLTRB(2, 4, 2, 8),
          ChatMarkdownStyle.terminal => const EdgeInsets.fromLTRB(10, 6, 8, 6),
          ChatMarkdownStyle.tarjetas => desktop ? const EdgeInsets.fromLTRB(12, 9, 12, 8) : const EdgeInsets.fromLTRB(10, 8, 10, 7),
          ChatMarkdownStyle.denso => const EdgeInsets.fromLTRB(0, 3, 0, 3),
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

        Widget tabPill(String label, _TarjetasFilter f, {Key? key}) {
          final bool active = effectiveTab == f;
          return Material(
            color: active ? brand.withValues(alpha: dpal?.isLight == true ? 0.14 : 0.22) : Colors.transparent,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(6),
              side: BorderSide(color: active ? brand.withValues(alpha: 0.7) : line),
            ),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              key: key,
              onTap: () => setState(() => _tab = f),
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 24),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
                  child: Center(
                    widthFactor: 1,
                    heightFactor: 1,
                    child: Text(
                      label,
                      style: TextStyle(
                        fontFamily: Orbita.mono,
                        fontSize: 10.5,
                        fontWeight: active ? FontWeight.w700 : FontWeight.w500,
                        color: active ? textCol : dim,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          );
        }

        final bool tarjetasHasArtifacts = codeBlocks.isNotEmpty || tableBlocks.isNotEmpty;
        final Widget content = Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            if (style == ChatMarkdownStyle.tarjetas) ...<Widget>[
              // Tarjetas: show sleek 1-line artifact tabs ONLY when code/tables exist
              // (zero empty header on plain cards; actions stay cleanly at card footer so
              // mobile never wraps into a 90px header stack).
              if (tarjetasHasArtifacts)
                Container(
                  padding: const EdgeInsets.only(bottom: 6),
                  margin: const EdgeInsets.only(bottom: 8),
                  decoration: BoxDecoration(border: Border(bottom: BorderSide(color: line.withValues(alpha: 0.55)))),
                  child: Wrap(
                    spacing: 5,
                    runSpacing: 4,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: <Widget>[
                      Container(width: 6, height: 6, decoration: BoxDecoration(color: brand, shape: BoxShape.circle)),
                      tabPill('Todo', _TarjetasFilter.all, key: const ValueKey<String>('tarjetas-tab-all')),
                      if (codeBlocks.isNotEmpty)
                        tabPill('Código (${codeBlocks.length})', _TarjetasFilter.code, key: const ValueKey<String>('tarjetas-tab-code')),
                      if (tableBlocks.isNotEmpty)
                        tabPill('Tablas (${tableBlocks.length})', _TarjetasFilter.tables, key: const ValueKey<String>('tarjetas-tab-tables')),
                    ],
                  ),
                ),
              body,
              SizedBox(height: desktop ? 7 : 6),
              actions,
            ] else if (style == ChatMarkdownStyle.denso) ...<Widget>[
              body,
              const SizedBox(height: 3),
              actions,
            ] else if (style == ChatMarkdownStyle.terminal) ...<Widget>[
              body,
              const SizedBox(height: 5),
              actions,
            ] else if (style == ChatMarkdownStyle.documento) ...<Widget>[
              body,
              SizedBox(height: desktop ? 7 : 5),
              actions,
            ] else ...<Widget>[
              body,
              SizedBox(height: desktop ? 10 : 6),
              actions,
            ],
            if (edited != null && !editing)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Text('Editado solo aquí',
                    style: TextStyle(fontFamily: Orbita.sans, fontSize: 11, fontWeight: FontWeight.w600, color: faint)),
              ),
          ],
        );

        // Desktop Lectura: clean editorial prose directly on canvas (100% untouched)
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
              border: Border(bottom: BorderSide(color: editing ? brand : line.withValues(alpha: 0.45))),
            ),
            child: content,
          );
        }

        // Terminal (Consola Ops): flat CI-log stream with left status rail (no heavy boxes).
        if (style == ChatMarkdownStyle.terminal) {
          final bool hasErr = messageHasError(message);
          final Color railCol = editing ? brand : (hasErr ? (dpal?.err ?? Orbita.err) : done.withValues(alpha: 0.75));
          return Container(
            key: ValueKey<String>('ai-card-${style.id}'),
            padding: pad,
            decoration: BoxDecoration(
              color: bar.withValues(alpha: dpal?.isLight == true ? 0.55 : 0.42),
              border: Border(
                left: BorderSide(color: railCol, width: 2.5),
                bottom: BorderSide(color: line.withValues(alpha: 0.5)),
              ),
            ),
            child: content,
          );
        }

        // Denso: slim aligned left rail (`IA` clickable to collapse long answers) + hairline divider.
        if (style == ChatMarkdownStyle.denso) {
          final bool canCollapse = !editing && plainOf(message).length > 260;
          return LayoutBuilder(
            builder: (BuildContext _, BoxConstraints box) {
              final double railW = box.maxWidth < 420 ? 36 : 42;
              return Container(
                key: ValueKey<String>('ai-card-${style.id}'),
                padding: const EdgeInsets.symmetric(vertical: 4),
                decoration: BoxDecoration(
                  border: Border(bottom: BorderSide(color: editing ? brand : line.withValues(alpha: 0.55))),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    SizedBox(
                      width: railW,
                      child: canCollapse
                          ? InkWell(
                              key: const ValueKey<String>('denso-collapse-toggle'),
                              onTap: () => setState(() => _densoCollapsed = !_densoCollapsed),
                              borderRadius: BorderRadius.circular(4),
                              child: Padding(
                                padding: const EdgeInsets.symmetric(vertical: 2),
                                child: FittedBox(
                                  fit: BoxFit.scaleDown,
                                  alignment: Alignment.centerLeft,
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: <Widget>[
                                      Text(
                                        'IA',
                                        style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, fontWeight: FontWeight.w700, color: brand),
                                      ),
                                      const SizedBox(width: 1),
                                      Icon(
                                        _densoCollapsed ? Icons.chevron_right_rounded : Icons.expand_more_rounded,
                                        size: 11,
                                        color: brand,
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            )
                          : Padding(
                              padding: const EdgeInsets.only(top: 2),
                              child: Text(
                                'IA',
                                style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, fontWeight: FontWeight.w700, color: dim),
                              ),
                            ),
                    ),
                    Expanded(child: content),
                  ],
                ),
              );
            },
          );
        }

        final bool isTarjetas = style == ChatMarkdownStyle.tarjetas;
        final Color bg = isTarjetas
            ? (dpal?.isLight == true ? Color.lerp(panel, Colors.white, 0.88)! : panel)
            : panel;
        final Color border = editing ? brand : (isTarjetas ? line2 : line);
        final BorderRadius radius = isTarjetas
            ? BorderRadius.circular(12)
            : const BorderRadius.only(
                topLeft: Radius.circular(18),
                topRight: Radius.circular(18),
                bottomRight: Radius.circular(18),
                bottomLeft: Radius.circular(4),
              );
        return Container(
          key: ValueKey<String>('ai-card-${style.id}'),
          padding: pad,
          decoration: BoxDecoration(
            color: bg,
            border: Border.all(color: border),
            borderRadius: radius,
            boxShadow: isTarjetas
                ? <BoxShadow>[
                    BoxShadow(
                      color: Colors.black.withValues(alpha: dpal?.isLight == true ? 0.06 : 0.14),
                      blurRadius: 6,
                      offset: const Offset(0, 2),
                    ),
                  ]
                : null,
          ),
          child: content,
        );
      },
    );
  }

  static String _artifactSummary(ChatMessage m) {
    final List<MdBlock> blocks = _render(m).blocks;
    int code = 0;
    int tables = 0;
    for (final MdBlock b in blocks) {
      if (b is MdCode) code++;
      if (b is MdTable) tables++;
    }
    final List<String> parts = <String>['IA'];
    if (code > 0) parts.add(code == 1 ? '1 bloque' : '$code bloques');
    if (tables > 0) parts.add(tables == 1 ? '1 tabla' : '$tables tablas');
    return parts.join(' · ');
  }
}

/// Subtle desktop `.cv-acts` button (`minHeight: 26`, `radius: 7`, real `Material` + `InkWell`
/// so hover/focus/ripple are never masked by an opaque child `Container`).
class _DesktopPlainBtn extends StatelessWidget {
  const _DesktopPlainBtn({super.key, required this.label, required this.onTap, this.active = false});

  final String label;
  final VoidCallback onTap;
  final bool active;

  @override
  Widget build(BuildContext context) {
    final DesktopPalette pal = DesktopPalette.of(context);
    final BorderRadius r = BorderRadius.circular(7);
    return SelectionContainer.disabled(
      child: Semantics(
        button: true,
        toggled: active ? true : null,
        label: label,
        child: Material(
          color: active ? pal.brand.withValues(alpha: pal.isLight ? 0.16 : 0.20) : pal.panel,
          shape: RoundedRectangleBorder(
            borderRadius: r,
            side: BorderSide(color: active ? pal.brand : pal.line),
          ),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: onTap,
            hoverColor: pal.text.withValues(alpha: 0.08),
            focusColor: pal.brand.withValues(alpha: 0.20),
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 26),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                child: Center(
                  widthFactor: 1,
                  heightFactor: 1,
                  child: Text(
                    label,
                    style: TextStyle(
                      fontFamily: Orbita.sans,
                      fontSize: 11.5,
                      fontWeight: active ? FontWeight.w600 : FontWeight.w500,
                      color: active ? pal.text : pal.dim,
                    ),
                  ),
                ),
              ),
            ),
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
/// Tool steps & command output card:
/// - Keyboard-focusable (`Material` + `InkWell`) with `Semantics(expanded)` and
///   reduced-motion-aware chevron/size transitions.
/// - Adapts to the active view (`Terminal` auto-expands, `Denso` aligns on the
///   48 px `CMD` rail, `Lectura` preserves its quiet docked disclosure look).
/// - Includes `Copiar`, optional `Re-ejecutar` (`Al input`), semantic error/ok
///   line cues, clickable file paths, and a 12-line height cap with «Ver todo».
class _ToolLines extends StatefulWidget {
  const _ToolLines(this.message, {this.desktop = false});
  final ChatMessage message;
  final bool desktop;

  @override
  State<_ToolLines> createState() => _ToolLinesState();
}

class _ToolLinesState extends State<_ToolLines> {
  static const int _kFoldLines = 12;

  bool? _userToggledOpen;
  bool _showAllLines = false;
  bool _copied = false;
  Timer? _copyTimer;

  @override
  void dispose() {
    _copyTimer?.cancel();
    super.dispose();
  }

  static final RegExp _errLineRe = RegExp(r'\b(error|failed|fatal|exception|exit code [1-9]|command not found)\b', caseSensitive: false);
  static final RegExp _okLineRe = RegExp(r'(✓|passed|ok\b|exit 0|built )', caseSensitive: false);

  String? _extractFirstShellCmd(List<String> lines) {
    for (final String l in lines) {
      final String t = l.trim();
      if (t.startsWith(r'$ ') && t.length > 2) return t.substring(2).trim();
      if (t.startsWith('Bash(') && t.endsWith(')') && t.length > 6) {
        return t.substring(5, t.length - 1).trim();
      }
    }
    return null;
  }

  Future<void> _copyText() async {
    await Clipboard.setData(ClipboardData(text: widget.message.text));
    if (!mounted) return;
    setState(() => _copied = true);
    _copyTimer?.cancel();
    _copyTimer = Timer(const Duration(milliseconds: 1400), () {
      if (mounted) setState(() => _copied = false);
    });
  }

  @override
  Widget build(BuildContext context) {
    final DesktopPalette? dpal = widget.desktop ? DesktopPalette.of(context) : null;
    final Color panelBg = dpal?.isLight == true
        ? dpal!.panel2.withValues(alpha: 0.7)
        : (dpal?.panel ?? Orbita.panel2.withValues(alpha: 0.45));
    final Color lineCol = dpal?.line ?? Orbita.line;
    final Color faintCol = dpal?.faint ?? Orbita.faint;
    final Color dimCol = dpal?.dim ?? Orbita.dim;
    final Color textCol = dpal?.text ?? Orbita.text;
    final Color doneCol = dpal?.done ?? Orbita.done;
    final Color errCol = dpal?.err ?? Orbita.err;
    final Color brandCol = dpal?.brand ?? Orbita.brand;
    final List<String> lines = widget.message.text
        .split('\n')
        .where((String l) => l.trim().isNotEmpty)
        .toList();
    if (lines.isEmpty) return const SizedBox.shrink();
    final int count = lines.length;
    final bool hasErr = lines.any(_errLineRe.hasMatch);
    final String? firstCmd = _extractFirstShellCmd(lines);
    final void Function(String)? runCmd = firstCmd != null ? MarkdownLinkScope.runCommandOf(context) : null;
    final bool reducedMotion = MediaQuery.disableAnimationsOf(context);
    final Duration dur = reducedMotion ? Duration.zero : const Duration(milliseconds: 150);

    return ListenableBuilder(
      listenable: Listenable.merge(<Listenable>[StylePrefs.instance.chatStyle, StylePrefs.instance.paneChatOverrides]),
      builder: (BuildContext context, Widget? _) {
        final ChatMarkdownStyle style = ChatStyleScope.of(context);
        final bool isLectura = style == ChatMarkdownStyle.lectura;
        final bool open = _userToggledOpen ?? (style == ChatMarkdownStyle.terminal);
        final String summary = widget.message.isCommandOutput
            ? 'Salida del comando'
            : widget.desktop
                ? (count == 1 ? '1 paso de herramienta' : '$count pasos de herramientas')
                : (count == 1 ? '1 paso' : '$count pasos');
        final String preview = lines.last;
        final int foldLimit = style == ChatMarkdownStyle.terminal ? 24 : _kFoldLines;
        final bool canFold = count > foldLimit;
        final int visibleCount = (canFold && !_showAllLines) ? foldLimit : count;

        final Widget card = Container(
          key: const ValueKey<String>('tool-steps-disclosure'),
          clipBehavior: Clip.antiAlias,
          decoration: BoxDecoration(
            color: panelBg,
            borderRadius: BorderRadius.circular(style == ChatMarkdownStyle.terminal ? 6 : (widget.desktop ? 8 : 10)),
            border: Border.all(color: (!isLectura && hasErr) ? errCol.withValues(alpha: 0.55) : lineCol),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              SelectionContainer.disabled(
                child: Semantics(
                  button: true,
                  expanded: open,
                  label: '$summary${hasErr ? ', contiene error' : ''}',
                  child: Material(
                    type: MaterialType.transparency,
                    child: InkWell(
                      key: const ValueKey<String>('tool-steps-toggle'),
                      onTap: () => setState(() => _userToggledOpen = !open),
                      hoverColor: textCol.withValues(alpha: 0.06),
                      focusColor: brandCol.withValues(alpha: 0.16),
                      child: Padding(
                        padding: EdgeInsets.symmetric(horizontal: 10, vertical: widget.desktop ? 5 : 7),
                        child: Row(
                          children: <Widget>[
                            AnimatedRotation(
                              turns: open ? 0.25 : 0.0,
                              duration: dur,
                              child: Icon(Icons.chevron_right_rounded, size: 15, color: hasErr && !isLectura ? errCol : faintCol),
                            ),
                            const SizedBox(width: 6),
                            Text(
                              summary,
                              style: TextStyle(
                                fontFamily: Orbita.mono,
                                fontSize: 11,
                                fontWeight: widget.desktop ? FontWeight.w600 : FontWeight.w700,
                                color: hasErr && !isLectura ? errCol : dimCol,
                              ),
                            ),
                            if (!open) ...<Widget>[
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
                            ] else ...<Widget>[
                              const Spacer(),
                              if (runCmd != null && firstCmd != null) ...<Widget>[
                                Tooltip(
                                  message: 'Cargar comando en la caja de texto',
                                  child: Material(
                                    type: MaterialType.transparency,
                                    child: InkWell(
                                      key: const ValueKey<String>('tool-steps-rerun'),
                                      onTap: () => runCmd(firstCmd),
                                      borderRadius: BorderRadius.circular(5),
                                      child: Padding(
                                        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
                                        child: Text(
                                          'Al input',
                                          style: TextStyle(fontFamily: Orbita.mono, fontSize: 10.5, fontWeight: FontWeight.w600, color: dimCol),
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 4),
                              ],
                              Tooltip(
                                message: 'Copiar salida completa',
                                child: Material(
                                  type: MaterialType.transparency,
                                  child: InkWell(
                                    key: const ValueKey<String>('tool-steps-copy'),
                                    onTap: () => unawaited(_copyText()),
                                    borderRadius: BorderRadius.circular(5),
                                    child: Padding(
                                      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
                                      child: Row(
                                        mainAxisSize: MainAxisSize.min,
                                        children: <Widget>[
                                          Icon(_copied ? Icons.check_rounded : Icons.content_copy_rounded, size: 12, color: _copied ? doneCol : dimCol),
                                          const SizedBox(width: 4),
                                          Text(
                                            _copied ? 'Listo' : 'Copiar',
                                            style: TextStyle(fontFamily: Orbita.mono, fontSize: 10.5, fontWeight: FontWeight.w600, color: _copied ? doneCol : dimCol),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
              AnimatedSize(
                duration: dur,
                curve: Curves.easeOutCubic,
                alignment: Alignment.topCenter,
                child: open
                    ? Container(
                        padding: const EdgeInsets.fromLTRB(10, 6, 10, 8),
                        decoration: BoxDecoration(border: Border(top: BorderSide(color: lineCol))),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          mainAxisSize: MainAxisSize.min,
                          children: <Widget>[
                            for (int i = 0; i < visibleCount; i++) ...<Widget>[
                              if (i > 0) const SizedBox(height: 4),
                              _toolLineRow(lines[i], dimCol, errCol, doneCol, brandCol, isLectura: isLectura),
                            ],
                            if (canFold) ...<Widget>[
                              const SizedBox(height: 6),
                              SelectionContainer.disabled(
                                child: Align(
                                  alignment: Alignment.centerLeft,
                                  child: Material(
                                    type: MaterialType.transparency,
                                    child: InkWell(
                                      key: const ValueKey<String>('tool-steps-more'),
                                      onTap: () => setState(() => _showAllLines = !_showAllLines),
                                      borderRadius: BorderRadius.circular(5),
                                      child: Padding(
                                        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                                        child: Text(
                                          _showAllLines
                                              ? 'Mostrar menos'
                                              : 'Ver todo ($count líneas · +${count - visibleCount})',
                                          style: TextStyle(fontFamily: Orbita.mono, fontSize: 11, fontWeight: FontWeight.w600, color: brandCol),
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ],
                          ],
                        ),
                      )
                    : const SizedBox.shrink(),
              ),
            ],
          ),
        );

        if (style == ChatMarkdownStyle.denso) {
          return LayoutBuilder(
            builder: (BuildContext _, BoxConstraints box) {
              final double railW = box.maxWidth < 420 ? 36 : 42;
              return Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  SizedBox(
                    width: railW,
                    child: Padding(
                      padding: const EdgeInsets.only(top: 6),
                      child: Text(
                        'CMD',
                        style: TextStyle(fontFamily: Orbita.mono, fontSize: 9.5, fontWeight: FontWeight.w700, color: hasErr ? errCol : faintCol),
                      ),
                    ),
                  ),
                  Expanded(child: card),
                ],
              );
            },
          );
        }
        return Align(alignment: Alignment.centerLeft, child: card);
      },
    );
  }

  Widget _toolLineRow(String line, Color dimCol, Color errCol, Color doneCol, Color brandCol, {required bool isLectura}) {
    final bool isErr = !isLectura && _errLineRe.hasMatch(line);
    final bool isOk = !isLectura && !isErr && _okLineRe.hasMatch(line);
    final bool isCmd = !isLectura && (line.trimLeft().startsWith(r'$ ') || line.trimLeft().startsWith('Bash('));
    final Color ink = isErr ? errCol : (isOk ? doneCol : (isCmd ? brandCol : dimCol));
    return Text(
      line,
      softWrap: true,
      style: TextStyle(
        fontFamily: Orbita.mono,
        fontSize: 11.5,
        fontWeight: isCmd ? FontWeight.w600 : FontWeight.w400,
        color: ink,
        height: 1.4,
      ),
    );
  }
}

/// `.cv-typing`: the agent is on it (three bouncing dots in a card; inline on desktop).
/// Uses [SteppedPulseClock] and color alpha (zero `Opacity` saveLayers) + `liveRegion`.
class TypingBubble extends StatelessWidget {
  const TypingBubble({super.key, this.desktop = false});

  final bool desktop;

  @override
  Widget build(BuildContext context) {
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
          liveRegion: true,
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
        liveRegion: true,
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

  /// `@keyframes cv-dot`: uses direct color alpha (zero `Opacity` saveLayer).
  Widget _dot(double t, Color color) {
    final double k = t < .4 ? t / .4 : (t < .8 ? (.8 - t) / .4 : 0);
    final double e = Curves.easeInOut.transform(k.clamp(0, 1));
    return Transform.translate(
      offset: Offset(0, -4 * e),
      child: Container(
        width: 6.5,
        height: 6.5,
        decoration: BoxDecoration(color: color.withValues(alpha: .35 + .65 * e), shape: BoxShape.circle),
      ),
    );
  }
}

/// `.cv-skel`: three pulsing placeholders while the first answer loads.
/// Uses [SteppedPulseClock] with direct color alpha (zero `Opacity` saveLayers).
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
      Widget box(double a) => Container(
            height: height,
            decoration: BoxDecoration(
              color: panel.withValues(alpha: a),
              border: Border.all(color: line.withValues(alpha: a)),
              borderRadius: BorderRadius.circular(18),
            ),
          );
      return Align(
        alignment: align,
        child: FractionallySizedBox(
          widthFactor: factor,
          child: still
              ? box(0.55)
              : ListenableBuilder(
                  listenable: SteppedPulseClock.instance,
                  builder: (BuildContext context, Widget? _) =>
                      box(.35 + .45 * ((SteppedPulseClock.instance.skeletonPhase + delay) % 1.0)),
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
