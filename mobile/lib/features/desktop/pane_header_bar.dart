import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';

import '../../core/api/api_client.dart';
import '../../core/connection.dart';
import '../../core/locator.dart';
import '../../core/models/session_feed.dart';
import '../../ui/palettes.dart';
import '../../ui/style_prefs.dart';
import '../../ui/theme.dart';
import '../../ui/widgets/guard_health_pill.dart';
import '../chat/pane_extensions.dart';
import '../chat/pane_rows.dart';
import '../usage/usage_logos.dart';
import 'desktop_api.dart';
import 'pane_chip_popover.dart';

const String _kHeaderShieldSvg =
    '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" '
    'stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round">'
    '<path d="M12 22s8-4 8-10V5l-8-3-8 3v7c0 6 8 10 8 10z"/>'
    '</svg>';

/// Brand hue of each agent motor; shared by the pane header and the sub-tabs.
Color motorColor(DesktopPalette pal, String agent) => switch (agent) {
      'claude' => const Color(0xFFD97757),
      'codex' => const Color(0xFF10A37F),
      'opencode' => const Color(0xFF7AA5FF),
      'agy' => const Color(0xFF8B7CFF),
      'grok' => const Color(0xFFE5C68F),
      'omp' || 'muse' => const Color(0xFF53F2A7),
      _ => pal.dim,
    };

/// Letter color of the motor badge. On light themes the brand hue over its own
/// tint drops to ~1.1:1, so the letters blend toward the text color there.
Color motorInk(DesktopPalette pal, Color motor) =>
    pal.isLight ? Color.lerp(pal.text, motor, 0.35)! : motor;

String motorLetters(String agent) => switch (agent) {
      'claude' => 'A',
      'codex' => 'O',
      'agy' => 'AG',
      'grok' => 'G',
      'opencode' => 'OC',
      'omp' => 'π',
      'muse' => 'M',
      _ => 'SH',
    };

/// Crisp provider badge shared by [PaneHeaderBar] and split sub-tabs: renders
/// the real vector [UsageLogo] for known agents (`claude`, `codex`, `agy`,
/// `grok`, `opencode`, `omp`, `muse`), falling back to [motorLetters] for
/// bare shells or unknown engines.
class MotorIconBadge extends StatelessWidget {
  const MotorIconBadge({
    super.key,
    required this.agent,
    this.size = 18,
    this.iconSize = 12,
  });

  final String agent;
  final double size;
  final double iconSize;

  @override
  Widget build(BuildContext context) {
    final DesktopPalette pal = DesktopPalette.of(context);
    final Color mc = motorColor(pal, agent);
    final bool hasLogo = hasUsageLogo(agent);
    return Container(
      width: size,
      height: size,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: mc.withValues(alpha: hasLogo ? (pal.isLight ? 0.14 : 0.16) : 0.22),
        borderRadius: BorderRadius.circular(4.5),
        border: Border.all(color: mc.withValues(alpha: hasLogo ? 0.45 : 0.6)),
      ),
      child: hasLogo
          ? UsageLogo(
              agent,
              key: ValueKey<String>('motor-logo-$agent'),
              size: iconSize,
              ink: pal.text,
            )
          : Text(
              motorLetters(agent),
              style: TextStyle(
                fontFamily: Orbita.mono,
                fontSize: pal.isLight ? 10 : 8.5,
                fontWeight: FontWeight.w800,
                color: motorInk(pal, mc),
                height: 1,
              ),
            ),
    );
  }
}

/// Zone C — Single Clean Workspace Context Header (`minHeight: 34`, `padding: 5px 14px`, `bg: panel`):
/// - Left: Session title (`13px/700`) + `|` + `[14×14` colored motor badge `AG`/`A`/`O`/`G]`
///   + clickable `model effort ✓` (`11px mono bold`) (or `Iniciar IA aquí` pill on bare shell).
/// - Right: chat style pill (`Aa Lectura ▾`, chat mode only) + Unified 2B Chip
///   (`[🛡 145k | ✨ · 1/1 MCP · 77 sk]`, `radius: 999px`) + the split pair
///   (one segmented control: right | down) + split close `×` (only if `panes > 1`).
/// Maps a shortened display model name from `/feed` (e.g. `opus-5.6`, `fable-5.2`,
/// `sonnet-5.5`, or AGY `gemini-4-neon`) back to its canonical `/providers` ID
/// (`claude-opus-5-6`, `claude-fable-5-2`, `gemini-4-neon-high`) so the picker
/// highlights the active model AND `POST /model/switch` never fails with
/// `model_unavailable`.
String resolveCanonicalModelId(
  String displayed,
  List<String> candidates, {
  String agent = '',
  String effort = '',
}) {
  final String raw = displayed.trim();
  if (raw.isEmpty || candidates.isEmpty) return raw;
  // 1. Exact or case-insensitive match.
  for (final String c in candidates) {
    if (c == raw) return c;
  }
  final String lower = raw.toLowerCase();
  for (final String c in candidates) {
    if (c.toLowerCase() == lower) return c;
  }
  // 2. AGY: displayed model may have its `-<effort>` suffix stripped (`gemini-4-neon` + `xhigh`).
  final String eff = effort.trim().toLowerCase();
  if (agent == 'agy' && eff.isNotEmpty) {
    final String withEff = '$lower-$eff';
    for (final String c in candidates) {
      if (c.toLowerCase() == withEff) return c;
    }
  }
  // 3. Normalized dash/dot & `claude-` prefix match (`opus-5.6` -> `claude-opus-5-6`).
  String norm(String s) => s
      .toLowerCase()
      .replaceAll(RegExp(r'\[[^\]]*\]'), '')
      .replaceAll('.', '-')
      .replaceAll(RegExp(r'^claude-'), '')
      .trim();
  final String want = norm(raw);
  if (want.isNotEmpty) {
    for (final String c in candidates) {
      if (norm(c) == want) return c;
    }
    // 4. Prefix/suffix match if date tag or variant is present.
    for (final String c in candidates) {
      final String nc = norm(c);
      if (nc.startsWith('$want-') || want.startsWith('$nc-')) return c;
    }
  }
  return raw;
}

/// Resolves the initial reasoning effort for [_ModelPickerDialog] so it never
/// disagrees with the live AppBar badge.
///
/// `/model/status` returns the last persisted `/model/switch` operation from the
/// operation journal, which can be hours or months stale if the user later
/// changed model/effort directly in the CLI (`/effort xhigh`, `/model`, reopen).
/// Only an active in-flight switch (`status.busy`) may override a live observed
/// effort; otherwise live [observedEffort] always wins.
String resolvePickerEffort({
  required String observedEffort,
  required String observedModel,
  ModelStatusInfo? status,
}) {
  final String live = observedEffort.trim().toLowerCase();
  final String stEff = status?.effort.trim().toLowerCase() ?? '';
  if (status != null && status.busy && stEff.isNotEmpty) {
    return stEff;
  }
  if (live.isNotEmpty) {
    return live;
  }
  if (status != null && stEff.isNotEmpty) {
    final String stModel = status.model.trim();
    final String obsModel = observedModel.trim();
    if (stModel.isEmpty || obsModel.isEmpty || stModel == obsModel) {
      return stEff;
    }
  }
  return '';
}

class PaneHeaderBar extends StatefulWidget {
  const PaneHeaderBar({
    super.key,
    required this.session,
    this.sessionTitle,
    required this.row,
    required this.guardHealth,
    this.extSummary,
    this.canCloseSplit = false,
    this.showChatStyle = false,
    this.splitIndex,
    this.splitTotal = 1,
    this.splitFocused = false,
    this.onSplitHorizontal,
    this.onSplitVertical,
    this.onCloseSplit,
    this.onStartAiHere,
    this.onOpenExtensions,
    this.onRenameTab,
    this.onActionDone,
  });

  final String session;
  final String? sessionTitle;
  final PaneRow row;
  final GuardHealth guardHealth;
  final Map<String, Object?>? extSummary;
  final bool canCloseSplit;

  /// Chat mode: the reading style is chosen here (it had a bar of its own
  /// above the feed). The terminal has no use for it.
  final bool showChatStyle;

  /// 1-based position of this pane when the session has multiple splits.
  final int? splitIndex;
  final int splitTotal;

  /// True when this split pane currently has keyboard/active focus.
  final bool splitFocused;
  final VoidCallback? onSplitHorizontal;
  final VoidCallback? onSplitVertical;
  final VoidCallback? onCloseSplit;
  final VoidCallback? onStartAiHere;
  final VoidCallback? onOpenExtensions;
  final VoidCallback? onRenameTab;
  final VoidCallback? onActionDone;

  @override
  State<PaneHeaderBar> createState() => _PaneHeaderBarState();
}

class _PaneHeaderBarState extends State<PaneHeaderBar> {
  bool _switchingModel = false;
  // True while the model list is being fetched: the chip dims, says so in its
  // tooltip and ignores further clicks (a second click opened a second dialog).
  bool _loadingModels = false;
  Map<String, Object?>? _loadedSummary;
  String _summaryKey = '';

  @override
  void initState() {
    super.initState();
    _maybeLoadSummary();
  }

  @override
  void didUpdateWidget(PaneHeaderBar old) {
    super.didUpdateWidget(old);
    if (old.session != widget.session ||
        old.row.pane != widget.row.pane ||
        old.row.agent != widget.row.agent ||
        old.row.account != widget.row.account) {
      _loadedSummary = null;
      _summaryKey = '';
      _maybeLoadSummary();
    }
  }

  void _maybeLoadSummary() {
    if (widget.extSummary != null || !extHarness(widget.row.agent) || widget.row.pane.isEmpty) {
      return;
    }
    final String key = '${widget.session}|${widget.row.pane}|${widget.row.agent}|${widget.row.account}';
    if (_summaryKey == key) return;
    _summaryKey = key;
    final ComandosApi? raw = sl.maybe<Connection>()?.api;
    if (raw == null) return;
    final DesktopApi api = DesktopApi(raw);
    unawaited(() async {
      try {
        Map<String, Object?> m;
        try {
          m = await api.getPaneExtensions(
            session: widget.session,
            pane: widget.row.pane,
            harness: widget.row.agent,
            account: widget.row.account,
            summaryOnly: true,
          );
        } catch (_) {
          // Fallback when `&summary=1` returns 409 (e.g. agy panes).
          final Map<String, Object?> full = await api.getPaneExtensions(
            session: widget.session,
            pane: widget.row.pane,
            harness: widget.row.agent,
            account: widget.row.account,
            summaryOnly: false,
          );
          m = PaneChipPopover.deriveSummaryFromFull(full);
        }
        if (mounted && _summaryKey == key) {
          setState(() => _loadedSummary = m);
        }
      } catch (_) {
        // Best-effort badge summary.
      }
    }());
  }


  Future<void> _openModelSwitcher() async {
    if (_loadingModels || _switchingModel) return;
    // What the dialog will act on. This header may still be mounted (hidden)
    // when the list arrives, with the person already on another tab.
    final String askedSession = widget.session;
    final String askedPane = widget.row.pane;
    final ComandosApi? raw = sl.maybe<Connection>()?.api;
    if (raw == null) return;
    final DesktopApi api = DesktopApi(raw);
    final List<String> candidates = <String>[];
    String currentEffort = effectivePaneEffort(widget.row.agent, widget.row.model, widget.row.effort);
    setState(() => _loadingModels = true);
    try {
      // Bounded: a server that never answers falls back to the presets below
      // instead of leaving the chip stuck.
      final List<Object?> res = await Future.wait<Object?>(<Future<Object?>>[
        api.getProviders().catchError((Object _) => null),
        if (widget.row.agent == 'opencode')
          api.getOpencodeModels().then<Object?>((Object? v) => v).catchError((Object _) => null)
        else
          Future<Object?>.value(null),
        api
            .getModelStatus(session: widget.session, pane: widget.row.pane)
            .then<Object?>((ModelStatusInfo s) => s)
            .catchError((Object _) => null),
      ]).timeout(const Duration(seconds: 8));
      // Live `/providers` exposes canonical models under `motors[agent].models[]`.
      if (res[0] case final Map<dynamic, dynamic> provRaw) {
        final Object? motorsRaw = provRaw['motors'];
        if (motorsRaw is Map) {
          final Object? motorObj = motorsRaw[widget.row.agent] ?? motorsRaw['claude'];
          if (motorObj is Map && motorObj['models'] is List) {
            for (final Object? item in motorObj['models']! as List<Object?>) {
              if (item is String && item.isNotEmpty) candidates.add(item);
              if (item is Map && item['id'] is String && (item['id']! as String).isNotEmpty) {
                candidates.add(item['id']! as String);
              }
            }
          }
        }
      }
      // Live `/opencode/models` returns `{providers: [{provider, models: [{id, name}]}]}`.
      if (res[1] case final List<Object?> ocList) {
        for (final Object? item in ocList) {
          if (item is String && item.isNotEmpty) candidates.add(item);
          if (item is Map && item['id'] is String) candidates.add(item['id']! as String);
        }
      } else if (res[1] case final Map<dynamic, dynamic> ocMap) {
        if (ocMap['providers'] is List) {
          for (final Object? p in ocMap['providers']! as List<Object?>) {
            if (p is Map && p['models'] is List) {
              for (final Object? item in p['models']! as List<Object?>) {
                if (item is String && item.isNotEmpty) candidates.add(item);
                if (item is Map && item['id'] is String) candidates.add(item['id']! as String);
              }
            }
          }
        }
        if (ocMap['models'] is List) {
          for (final Object? item in ocMap['models']! as List<Object?>) {
            if (item is String && item.isNotEmpty) candidates.add(item);
            if (item is Map && item['id'] is String) candidates.add(item['id']! as String);
          }
        }
      }
      if (res[2] case final ModelStatusInfo st) {
        currentEffort = resolvePickerEffort(
          observedEffort: currentEffort,
          observedModel: widget.row.model,
          status: st,
        );
      }
    } catch (_) {
      // Fallback presets below.
    } finally {
      if (mounted) setState(() => _loadingModels = false);
    }
    if (candidates.isEmpty) {
      candidates.addAll(switch (widget.row.agent) {
        'codex' => const <String>['gpt-5.4', 'gpt-5.3-codex', 'o3'],
        'agy' => const <String>['gemini-2.5-pro', 'claude-opus-4-6', 'claude-sonnet-4-6'],
        _ => const <String>['claude-opus-4-6', 'claude-sonnet-4-6', 'claude-haiku-4-5'],
      });
    }
    final List<String> unique = candidates.toSet().toList();
    final String canonicalCurrentModel = resolveCanonicalModelId(
      widget.row.model,
      unique,
      agent: widget.row.agent,
      effort: currentEffort,
    );
    if (!mounted) return;
    if (!TickerMode.of(context) || widget.session != askedSession || widget.row.pane != askedPane) return;

    final ({String model, String effort})? picked = await showDialog<({String model, String effort})>(
      context: context,
      builder: (BuildContext ctx) => _ModelPickerDialog(
        models: unique,
        currentModel: canonicalCurrentModel,
        currentEffort: currentEffort,
      ),
    );
    if (picked == null || !mounted) return;
    setState(() => _switchingModel = true);
    try {
      final bool sameModel = picked.model == canonicalCurrentModel;
      final bool effortChanged = picked.effort.trim().toLowerCase() != currentEffort.trim().toLowerCase();
      // Claude Code supports live in-place `/effort <level>` without killing/restarting the session.
      if (widget.row.agent == 'claude' && sameModel && effortChanged && picked.effort.isNotEmpty) {
        await api.sendText(
          session: widget.session,
          pane: widget.row.pane,
          text: '/effort ${picked.effort}',
          enter: true,
        );
        if (!mounted) return;
        ScaffoldMessenger.maybeOf(context)
          ?..hideCurrentSnackBar()
          ..showSnackBar(SnackBar(content: Text('Comando enviado: /effort ${picked.effort}')));
        widget.onActionDone?.call();
      } else {
        final Map<String, Object?> init = await api.switchModel(
          session: widget.session,
          pane: widget.row.pane,
          model: picked.model,
          effort: picked.effort.isEmpty ? null : picked.effort,
        );
        final ModelStatusInfo done = await api.waitForOperation(
          session: widget.session,
          pane: widget.row.pane,
          initialResponse: init,
        );
        if (!mounted) return;
        final String label = done.effort.isNotEmpty
            ? '${done.model.isNotEmpty ? done.model : picked.model} · ${done.effort}'
            : (done.model.isNotEmpty ? done.model : picked.model);
        ScaffoldMessenger.maybeOf(context)
          ?..hideCurrentSnackBar()
          ..showSnackBar(SnackBar(content: Text('Modelo cambiado a $label')));
        widget.onActionDone?.call();
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.maybeOf(context)
          ?..hideCurrentSnackBar()
          ..showSnackBar(SnackBar(content: Text('No se pudo cambiar de modelo: $e')));
      }
    } finally {
      if (mounted) setState(() => _switchingModel = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final DesktopPalette pal = DesktopPalette.of(context);
    final PaneRow r = widget.row;
    final bool isShell = r.agent.isEmpty;
    final Color mc = motorColor(pal, r.agent);
    final GuardVisual gv = GuardVisual.of(widget.guardHealth);
    final Color guardColor = (widget.guardHealth.sleepActive || widget.guardHealth.isDanger)
        ? pal.err
        : widget.guardHealth.isWarn
            ? pal.waiting
            : pal.done;
    final Map<String, Object?>? summary = widget.extSummary ?? _loadedSummary;
    final (String mcpTxt, String skillTxt) = acctChipText(summary);
    final String shortSkillTxt = skillTxt.replaceFirst(' skills', ' sk');
    final int tokK = widget.guardHealth.tokens ~/ 1000;
    final String guardShort = widget.guardHealth.sleepActive
        ? 'sleep'
        : (tokK > 0 ? '${tokK}k' : gv.label);
    final String titleText = (widget.sessionTitle != null && widget.sessionTitle!.isNotEmpty)
        ? widget.sessionTitle!
        : widget.session;

    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints box) {
        // Narrow split panes: the chip drops to shield + tokens under 420 px
        // and the side padding tightens under 300 px, so the row never
        // overflows however many splits share the window.
        final double paneW = box.maxWidth.isFinite ? box.maxWidth : 1200;
        // Both chat style pill and terminal 4-click zoom pill live in this slot.
        final bool showTermZoom = !widget.showChatStyle && paneW >= 320;
        final bool fullTermZoom = showTermZoom && paneW >= 580;
        final bool compactChip = paneW < (widget.showChatStyle ? 500 : (fullTermZoom ? 640 : 460));
        final bool tight = paneW < 300;
        final bool splits = paneW >= 360 && (widget.onSplitHorizontal != null || widget.onSplitVertical != null);
        final Color headerBg = (widget.splitTotal > 1 && widget.splitFocused)
            ? Color.lerp(pal.panel, pal.brand, pal.isLight ? 0.08 : 0.11)!
            : pal.panel;
        return Container(
          key: ValueKey<String>('pane-header-${widget.session}-${r.pane}'),
          // 35 px in every pane (34 + the hairline), with the 26 px split
          // pair or without it: side by side splits keep one header line.
          constraints: BoxConstraints(minHeight: pal.isContrast ? 35.5 : 35),
          padding: EdgeInsets.symmetric(horizontal: tight ? 8 : 14, vertical: 4),
          decoration: BoxDecoration(
            color: headerBg,
            border: Border(
              bottom: BorderSide(
                color: (widget.splitTotal > 1 && widget.splitFocused)
                    ? pal.brand.withValues(alpha: 0.45)
                    : pal.line,
                width: pal.isContrast ? 1.5 : 1,
              ),
            ),
          ),
          // A Material of its own: without it the ink of every key below
          // painted under this opaque header and hover/focus were invisible.
          child: Material(
            type: MaterialType.transparency,
            child: Row(
            children: <Widget>[
              Expanded(
                child: LayoutBuilder(
                  builder: (BuildContext context, BoxConstraints left) =>
                      _buildIdentity(pal, r, isShell: isShell, mc: mc, titleText: titleText, width: left.maxWidth),
                ),
              ),
              const SizedBox(width: 8),
              // The style of the chat: named when the pane is wide, «Aa ▾»
              // in a split. Always there in chat: it is the one place on the
              // desktop where the style is chosen.
              if (widget.showChatStyle) ...<Widget>[
                _ChatStylePill(pane: r.pane, paneKey: '${widget.session}:${r.pane}', labelled: paneW >= 700),
                const SizedBox(width: 6),
              ] else if (showTermZoom) ...<Widget>[
                _TerminalZoomControl(pane: r.pane, full: fullTermZoom),
                const SizedBox(width: 6),
              ],
              // Unified 2B Chip: [🛡 145k | ✨ · 1/1 MCP · 77 sk]
              Tooltip(
                message: compactChip
                    ? (isShell
                        ? 'Guard · ${r.account.isNotEmpty ? r.account : 'sin cuenta'}'
                        : 'Guard · $mcpTxt · $skillTxt')
                    : 'Guard · Cuenta · MCPs · Skills',
                child: InkWell(
                  key: ValueKey<String>('pane-2b-chip-${r.pane}'),
                  onTap: () => unawaited(showPaneChipPopover(
                    context,
                    session: widget.session,
                    row: r,
                    guardHealth: widget.guardHealth,
                    extSummary: summary,
                    onActionDone: widget.onActionDone,
                    onOpenExtensions: widget.onOpenExtensions,
                  )),
                  borderRadius: BorderRadius.circular(999),
                  hoverColor: guardColor.withValues(alpha: 0.14),
                  focusColor: guardColor.withValues(alpha: 0.22),
                  child: Ink(
                    height: 24,
                    padding: EdgeInsets.symmetric(horizontal: compactChip ? 8 : 12, vertical: 2),
                    decoration: BoxDecoration(
                      color: pal.isLight ? pal.panel2 : pal.bg.withValues(alpha: 0.65),
                      borderRadius: BorderRadius.circular(999),
                      border: Border.all(color: guardColor.withValues(alpha: 0.55)),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        SvgPicture.string(
                          _kHeaderShieldSvg,
                          width: 11.5,
                          height: 11.5,
                          colorFilter: ColorFilter.mode(guardColor, BlendMode.srcIn),
                          excludeFromSemantics: true,
                        ),
                        const SizedBox(width: 4),
                        Text(
                          guardShort,
                          style: TextStyle(
                            fontFamily: Orbita.mono,
                            fontSize: 10,
                            fontWeight: FontWeight.w700,
                            color: guardColor,
                          ),
                        ),
                        if (!compactChip) ...<Widget>[
                          Container(
                            width: 1,
                            height: 11,
                            margin: const EdgeInsets.symmetric(horizontal: 8),
                            color: pal.line2,
                          ),
                          Icon(Icons.auto_awesome_rounded, size: 10.5, color: pal.dim),
                          const SizedBox(width: 4),
                          ConstrainedBox(
                            constraints: BoxConstraints(maxWidth: paneW < 500 ? 160 : 200),
                            child: Text(
                              isShell
                                  ? (r.account.isNotEmpty ? r.account : 'Guard')
                                  : '· $mcpTxt · $shortSkillTxt',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontFamily: Orbita.mono,
                                fontSize: 10,
                                color: pal.dim,
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
              ),
              // Splitting was only reachable from the terminal's context
              // menu; panes too narrow to split again keep just the chip.
              if (splits) ...<Widget>[
                const SizedBox(width: 6),
                _SplitPair(pane: r.pane, onRight: widget.onSplitHorizontal, onDown: widget.onSplitVertical),
              ],
              if (widget.canCloseSplit && widget.onCloseSplit != null) ...<Widget>[
                const SizedBox(width: 6),
                _PaneBtn(
                  tooltip: 'Cerrar split',
                  icon: Icons.close_rounded,
                  color: pal.dim,
                  onTap: widget.onCloseSplit!,
                ),
              ],
            ],
            ),
          ),
        );
      },
    );
  }

  /// Left side of the header: session title, divider and the motor badge with
  /// the model switcher (or the "Iniciar IA aquí" pill on a bare shell).
  /// [width] is what the row really has left. Title and control share it 2:3
  /// and both ellipsize, so no font or label length can overflow the row; under
  /// the thresholds the title goes away, then the control keeps only its icon.
  Widget _buildIdentity(
    DesktopPalette pal,
    PaneRow r, {
    required bool isShell,
    required Color mc,
    required String titleText,
    required double width,
  }) {
    const double dividerW = 21; // 1 px rule + 10 px margin on each side
    const double modelChromeW = 50; // badge 18 + gaps 10 + check 12 + padding 8 + safety 2
    const double startAiW = 140;
    final String eff = isShell ? '' : effectivePaneEffort(r.agent, r.model, r.effort);
    final double effortChromeW = (!_switchingModel && eff.isNotEmpty) ? 54 : 0;
    final double w = width.isFinite ? width : 600;
    final double controlMin = isShell ? startAiW : modelChromeW + 56 + effortChromeW;
    final bool showTitle = w >= controlMin + dividerW + 48;
    final double controlW = showTitle ? (w - dividerW) * 0.6 : w;
    final bool showModelText = showTitle || controlW - modelChromeW >= 28;
    final bool showEffortPill = !_switchingModel && showModelText && eff.isNotEmpty && controlW >= modelChromeW + effortChromeW + 32;
    final bool showAccountPill = !isShell && r.account.isNotEmpty && showModelText && controlW >= modelChromeW + effortChromeW + 148;
    final bool startAiIconOnly = isShell && !showTitle && w < startAiW;

    final Widget control;
    if (isShell) {
      control = Tooltip(
        message: startAiIconOnly ? 'Iniciar IA aquí' : '',
        child: InkWell(
          key: ValueKey<String>('pane-start-ai-${r.pane}'),
          onTap: widget.onStartAiHere,
          borderRadius: BorderRadius.circular(6),
          hoverColor: pal.brand.withValues(alpha: 0.16),
          focusColor: pal.brand.withValues(alpha: 0.24),
          child: Ink(
            padding: EdgeInsets.symmetric(horizontal: startAiIconOnly ? 4 : 8, vertical: 4),
            decoration: BoxDecoration(
              color: pal.brand.withValues(alpha: 0.14),
              borderRadius: BorderRadius.circular(6),
              border: Border.all(color: pal.brand.withValues(alpha: 0.55)),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Icon(Icons.auto_awesome_rounded, size: 12, color: pal.brand),
                if (!startAiIconOnly) ...<Widget>[
                  const SizedBox(width: 4),
                  Flexible(
                    child: Text(
                      'Iniciar IA aquí',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontFamily: Orbita.mono,
                        fontSize: 11,
                        fontWeight: FontWeight.w700,
                        color: pal.brand,
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      );
    } else {
      // [18x18 vector provider badge] + clickable `model [effort] ✓`
      final String rawModel = r.model.isNotEmpty ? r.model : r.agent;
      final String modelText = _switchingModel ? 'Cambiando…' : modelDisplayWithoutEffort(r.agent, rawModel, eff);
      final String tooltipModel = eff.isNotEmpty && !modelText.toLowerCase().contains(eff.toLowerCase())
          ? '$modelText · $eff'
          : modelText;
      control = Tooltip(
        message: _loadingModels
            ? 'Cargando modelos…'
            : showModelText
                ? 'Cambiar modelo / esfuerzo${eff.isNotEmpty ? ' ($eff)' : ''}'
                : '$tooltipModel · cambiar modelo / esfuerzo',
        child: InkWell(
          key: ValueKey<String>('pane-model-switcher-${r.pane}'),
          onTap: _switchingModel || _loadingModels ? null : () => unawaited(_openModelSwitcher()),
          borderRadius: BorderRadius.circular(6),
          hoverColor: pal.text.withValues(alpha: 0.08),
          focusColor: pal.text.withValues(alpha: 0.14),
          child: Opacity(
            // Busy without changing width: the chip dims in place.
            opacity: _loadingModels || _switchingModel ? 0.55 : 1,
            child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                MotorIconBadge(agent: r.agent, size: 18, iconSize: 12),
                if (showModelText) ...<Widget>[
                  const SizedBox(width: 6),
                  Flexible(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 220),
                      child: Text(
                        modelText,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontFamily: Orbita.mono,
                          fontSize: 11,
                          fontWeight: FontWeight.w700,
                          color: pal.text,
                        ),
                      ),
                    ),
                  ),
                  if (showEffortPill) ...<Widget>[
                    const SizedBox(width: 5),
                    Container(
                      key: ValueKey<String>('pane-effort-pill-${r.pane}'),
                      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1.5),
                      decoration: BoxDecoration(
                        color: mc.withValues(alpha: pal.isLight ? 0.12 : 0.16),
                        borderRadius: BorderRadius.circular(4),
                        border: Border.all(color: mc.withValues(alpha: 0.45)),
                      ),
                      child: Text(
                        eff,
                        maxLines: 1,
                        style: TextStyle(
                          fontFamily: Orbita.mono,
                          fontSize: 9.5,
                          fontWeight: FontWeight.w700,
                          color: motorInk(pal, mc),
                          height: 1.05,
                        ),
                      ),
                    ),
                  ],
                  const SizedBox(width: 4),
                  Icon(Icons.check_rounded, size: 12, color: pal.done),
                ],
              ],
            ),
            ),
          ),
        ),
      );
    }

    Widget? accountPill;
    if (showAccountPill) {
      final bool isNamed = r.account.toLowerCase() != 'main';
      final Color accent = isNamed ? pal.brand : pal.dim;
      final Color pillBg = isNamed
          ? accent.withValues(alpha: pal.isLight ? 0.11 : 0.15)
          : (pal.isLight ? pal.panel2 : pal.bg.withValues(alpha: 0.55));
      final Color pillBorder = isNamed ? accent.withValues(alpha: 0.42) : pal.line2;
      final Color pillInk = isNamed ? (pal.isLight ? Color.lerp(pal.text, accent, 0.45)! : pal.text) : pal.dim;
      accountPill = Tooltip(
        message: 'Cuenta activa: ${r.account} · clic para cambiar',
        child: Material(
          type: MaterialType.transparency,
          child: InkWell(
            key: ValueKey<String>('pane-account-pill-${r.pane}'),
            onTap: () => unawaited(showPaneChipPopover(
              context,
              session: widget.session,
              row: r,
              guardHealth: widget.guardHealth,
              extSummary: widget.extSummary ?? _loadedSummary,
              initialTab: 1,
              onActionDone: widget.onActionDone,
              onOpenExtensions: widget.onOpenExtensions,
            )),
            borderRadius: BorderRadius.circular(6),
            hoverColor: accent.withValues(alpha: 0.14),
            focusColor: accent.withValues(alpha: 0.22),
            child: Ink(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
              decoration: BoxDecoration(
                color: pillBg,
                borderRadius: BorderRadius.circular(6),
                border: Border.all(color: pillBorder),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Icon(Icons.person_outline_rounded, size: 11.5, color: isNamed ? accent : pal.faint),
                  const SizedBox(width: 4),
                  Flexible(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 96),
                      child: Text(
                        r.account,
                        maxLines: 1,
                        softWrap: false,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontFamily: Orbita.mono,
                          fontSize: 10.5,
                          fontWeight: isNamed ? FontWeight.w700 : FontWeight.w600,
                          color: pillInk,
                          height: 1.15,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    }

    if (w < 24) return const SizedBox.shrink();
    final Widget? splitBadge = (widget.splitTotal > 1 && widget.splitIndex != null)
        ? Container(
            key: ValueKey<String>('pane-split-badge-${r.pane}'),
            margin: const EdgeInsets.only(right: 7),
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
            decoration: BoxDecoration(
              color: widget.splitFocused ? pal.brand : pal.panel2,
              borderRadius: BorderRadius.circular(5),
              border: Border.all(color: widget.splitFocused ? pal.brand : pal.line2),
            ),
            child: Text(
              '${widget.splitIndex}/${widget.splitTotal}',
              style: TextStyle(
                fontFamily: Orbita.mono,
                fontSize: 10,
                height: 1.1,
                fontWeight: FontWeight.w800,
                color: widget.splitFocused ? pal.onBrand : pal.dim,
                fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
              ),
            ),
          )
        : null;
    final Widget titleWidget = Text(
      titleText,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: TextStyle(
        fontFamily: Orbita.sans,
        fontSize: 13,
        fontWeight: FontWeight.w700,
        color: pal.text,
      ),
    );
    return Row(
      children: <Widget>[
        if (splitBadge != null) splitBadge,
        if (showTitle) ...<Widget>[
          Flexible(
            flex: 2,
            child: widget.onRenameTab == null
                ? titleWidget
                : Tooltip(
                    message: 'Renombrar pestaña',
                    child: Material(
                      type: MaterialType.transparency,
                      child: InkWell(
                        key: ValueKey<String>('pane-rename-title-${r.pane}'),
                        onTap: widget.onRenameTab,
                        borderRadius: BorderRadius.circular(5),
                        hoverColor: pal.text.withValues(alpha: 0.08),
                        focusColor: pal.text.withValues(alpha: 0.14),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                          child: titleWidget,
                        ),
                      ),
                    ),
                  ),
          ),
          Container(
            width: 1,
            height: 14,
            margin: const EdgeInsets.symmetric(horizontal: 10),
            color: pal.line2,
          ),
        ],
        Flexible(
          flex: 3,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Flexible(flex: 2, child: control),
              if (accountPill != null) ...<Widget>[
                const SizedBox(width: 6),
                Flexible(child: accountPill),
              ],
            ],
          ),
        ),
      ],
    );
  }
}

class _PaneBtn extends StatelessWidget {
  const _PaneBtn({required this.tooltip, required this.icon, required this.onTap, this.color});

  final String tooltip;
  final IconData icon;
  final VoidCallback onTap;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final DesktopPalette pal = DesktopPalette.of(context);
    return Tooltip(
      message: tooltip,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(5),
        hoverColor: pal.text.withValues(alpha: 0.10),
        focusColor: pal.text.withValues(alpha: 0.16),
        child: Padding(
          padding: const EdgeInsets.all(5),
          child: Icon(icon, size: 14, color: color ?? pal.dim),
        ),
      ),
    );
  }
}

class _ModelPickerDialog extends StatefulWidget {
  const _ModelPickerDialog({
    required this.models,
    required this.currentModel,
    required this.currentEffort,
  });

  final List<String> models;
  final String currentModel;
  final String currentEffort;

  @override
  State<_ModelPickerDialog> createState() => _ModelPickerDialogState();
}

class _ModelPickerDialogState extends State<_ModelPickerDialog> {
  String _query = '';
  late String _effort = widget.currentEffort.trim().toLowerCase();

  @override
  Widget build(BuildContext context) {
    final DesktopPalette pal = DesktopPalette.of(context);
    final List<String> filtered = _query.isEmpty
        ? widget.models
        : widget.models.where((String m) => m.toLowerCase().contains(_query)).toList();
    final List<String> effortChoices = <String>[
      '',
      'low',
      'medium',
      'high',
      'xhigh',
      'max',
      if (_effort.isNotEmpty &&
          !const <String>['low', 'medium', 'high', 'xhigh', 'max'].contains(_effort))
        _effort,
    ];

    return AlertDialog(
      backgroundColor: pal.panel,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12), side: BorderSide(color: pal.line2)),
      title: Text('Cambiar modelo / esfuerzo', style: TextStyle(fontFamily: Orbita.sans, fontSize: 14.5, color: pal.text)),
      content: SizedBox(
        width: 380,
        height: 320,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            TextField(
              autofocus: true,
              onChanged: (String v) => setState(() => _query = v.trim().toLowerCase()),
              onSubmitted: (_) {
                if (filtered.isNotEmpty) {
                  Navigator.of(context).pop((model: filtered.first, effort: _effort));
                }
              },
              style: TextStyle(fontFamily: Orbita.mono, fontSize: 12, color: pal.text),
              decoration: const InputDecoration(hintText: 'Filtrar modelo…', isDense: true),
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: <Widget>[
                for (final String eff in effortChoices)
                  ChoiceChip(
                    label: Text(eff.isEmpty ? 'Auto' : eff, style: const TextStyle(fontFamily: Orbita.mono, fontSize: 11)),
                    selected: _effort == eff,
                    onSelected: (_) => setState(() => _effort = eff),
                  ),
              ],
            ),
            const SizedBox(height: 8),
            Expanded(
              child: filtered.isEmpty
                  ? Center(
                      child: Text(
                        'Sin modelos que coincidan.',
                        style: TextStyle(fontFamily: Orbita.sans, fontSize: 12, color: pal.faint),
                      ),
                    )
                  : ListView.builder(
                      itemCount: filtered.length,
                      itemBuilder: (BuildContext _, int i) {
                        final String m = filtered[i];
                        final bool cur = m == widget.currentModel;
                        return ListTile(
                          dense: true,
                          selected: cur,
                          title: Text(m, style: TextStyle(fontFamily: Orbita.mono, fontSize: 12, color: cur ? pal.brand : pal.text)),
                          trailing: cur ? Icon(Icons.check_rounded, size: 15, color: pal.brand) : null,
                          onTap: () => Navigator.of(context).pop((model: m, effort: _effort)),
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
      actions: <Widget>[
        TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Cancelar')),
        if (widget.currentModel.isNotEmpty && _effort != widget.currentEffort.trim().toLowerCase())
          FilledButton(
            onPressed: () => Navigator.of(context).pop((model: widget.currentModel, effort: _effort)),
            child: const Text('Aplicar esfuerzo'),
          ),
      ],
    );
  }
}

/// The two ways to split a pane as one segmented control: a raised 26 px
/// box, a half each. They were two bare 14 px icons in the dimmest ink, easy
/// to miss at the far end of the header.
class _SplitPair extends StatelessWidget {
  const _SplitPair({required this.pane, required this.onRight, required this.onDown});

  final String pane;
  final VoidCallback? onRight;
  final VoidCallback? onDown;

  @override
  Widget build(BuildContext context) {
    final DesktopPalette pal = DesktopPalette.of(context);
    final BorderRadius radius = BorderRadius.circular(7);
    final VoidCallback? right = onRight;
    final VoidCallback? down = onDown;
    // A Material of its own, so hover and focus ink show over the fill; the
    // border is painted over it and takes no room from the halves.
    return Container(
      height: 26,
      foregroundDecoration: BoxDecoration(
        borderRadius: radius,
        border: Border.all(color: pal.line2, width: pal.isContrast ? 1.5 : 1),
      ),
      child: Material(
        color: pal.panel2,
        borderRadius: radius,
        clipBehavior: Clip.antiAlias,
        child: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          if (right != null)
            _SplitHalf(
              key: ValueKey<String>('pane-split-h-$pane'),
              tooltip: 'Dividir a la derecha',
              axis: Axis.horizontal,
              onTap: right,
            ),
          if (right != null && down != null) Container(width: 1, height: 26, color: pal.line2),
          if (down != null)
            _SplitHalf(
              key: ValueKey<String>('pane-split-v-$pane'),
              tooltip: 'Dividir abajo',
              axis: Axis.vertical,
              onTap: down,
            ),
        ],
        ),
      ),
    );
  }
}

class _SplitHalf extends StatelessWidget {
  const _SplitHalf({super.key, required this.tooltip, required this.axis, required this.onTap});

  final String tooltip;
  final Axis axis;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final DesktopPalette pal = DesktopPalette.of(context);
    return Tooltip(
      message: tooltip,
      child: InkWell(
        onTap: onTap,
        hoverColor: pal.text.withValues(alpha: 0.10),
        focusColor: pal.text.withValues(alpha: 0.16),
        child: SizedBox(
          width: 28,
          height: 26,
          child: Center(
            child: CustomPaint(
              size: const Size(15, 15),
              painter: _SplitGlyphPainter(axis: axis, color: splitGlyphInk(pal)),
            ),
          ),
        ),
      ),
    );
  }
}

/// Ink of the split glyphs: the text colour, a step back.
Color splitGlyphInk(DesktopPalette pal) => Color.lerp(pal.panel2, pal.text, 0.82)!;

/// A window with the pane a split adds filled in: on the right for a split
/// to the right, at the bottom for a split below.
class _SplitGlyphPainter extends CustomPainter {
  const _SplitGlyphPainter({required this.axis, required this.color});

  final Axis axis;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final Rect box = (Offset.zero & size).deflate(0.7);
    final RRect frame = RRect.fromRectAndRadius(box, const Radius.circular(2.5));
    final Rect added = axis == Axis.horizontal
        ? Rect.fromLTRB(box.center.dx, box.top, box.right, box.bottom)
        : Rect.fromLTRB(box.left, box.center.dy, box.right, box.bottom);
    canvas.save();
    canvas.clipRRect(frame);
    canvas.drawRect(added, Paint()..color = color.withValues(alpha: 0.34));
    canvas.restore();
    final Paint stroke = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.4;
    canvas.drawRRect(frame, stroke);
    if (axis == Axis.horizontal) {
      canvas.drawLine(Offset(box.center.dx, box.top), Offset(box.center.dx, box.bottom), stroke);
    } else {
      canvas.drawLine(Offset(box.left, box.center.dy), Offset(box.right, box.center.dy), stroke);
    }
  }

  @override
  bool shouldRepaint(_SplitGlyphPainter old) => old.axis != axis || old.color != color;
}

/// `Aa Lectura ▾`: the reading style of the chat, in the pane header.
/// Supports global default (`Lectura`) AND optional per-pane override so a
/// secondary split can run `Terminal` or `Denso` without affecting the main pane.
class _ChatStylePill extends StatelessWidget {
  const _ChatStylePill({required this.pane, required this.paneKey, required this.labelled});

  final String pane;
  final String paneKey;

  /// With the name of the style; `Aa ▾` alone when the pane is tight.
  final bool labelled;

  static Widget _styleGlyph(ChatMarkdownStyle s, Color fg, Color accent) {
    Widget bar(double w, Color c) => Container(
          width: w,
          height: 2,
          decoration: BoxDecoration(color: c, borderRadius: BorderRadius.circular(1)),
        );
    return Container(
      width: 18,
      height: 16,
      padding: const EdgeInsets.all(2.5),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(4),
        border: Border.all(color: fg.withValues(alpha: 0.35)),
      ),
      child: switch (s) {
        ChatMarkdownStyle.lectura => Column(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[bar(11, fg), bar(9, fg.withValues(alpha: 0.6)), bar(10, fg.withValues(alpha: 0.6))],
          ),
        ChatMarkdownStyle.documento => Column(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[bar(7, accent), bar(11, fg.withValues(alpha: 0.85)), bar(7, fg.withValues(alpha: 0.5))],
          ),
        ChatMarkdownStyle.terminal => Column(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[bar(5, accent), bar(10, fg.withValues(alpha: 0.75)), bar(8, accent.withValues(alpha: 0.7))],
          ),
        ChatMarkdownStyle.tarjetas => Column(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: <Widget>[
              Container(height: 4, decoration: BoxDecoration(color: accent.withValues(alpha: 0.45), borderRadius: BorderRadius.circular(1.5))),
              Container(height: 4, decoration: BoxDecoration(color: fg.withValues(alpha: 0.4), borderRadius: BorderRadius.circular(1.5))),
            ],
          ),
        ChatMarkdownStyle.denso => Column(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: <Widget>[
              Row(children: <Widget>[bar(3, accent), const SizedBox(width: 1.5), Expanded(child: bar(6, fg.withValues(alpha: 0.7)))]),
              Row(children: <Widget>[bar(3, fg.withValues(alpha: 0.5)), const SizedBox(width: 1.5), Expanded(child: bar(6, fg.withValues(alpha: 0.7)))]),
              Row(children: <Widget>[bar(3, accent), const SizedBox(width: 1.5), Expanded(child: bar(5, fg.withValues(alpha: 0.5)))]),
            ],
          ),
      },
    );
  }

  Future<void> _open(BuildContext context, DesktopPalette pal) async {
    final RenderBox? box = context.findRenderObject() as RenderBox?;
    final RenderBox? overlay = Overlay.maybeOf(context)?.context.findRenderObject() as RenderBox?;
    if (box == null || overlay == null || !box.hasSize) return;
    final Offset at = box.localToGlobal(Offset(0, box.size.height + 4), ancestor: overlay);
    final bool isOverridden = StylePrefs.instance.hasPaneOverride(paneKey);
    final ChatMarkdownStyle current = StylePrefs.instance.chatStyleForPane(paneKey);
    bool perPaneMode = isOverridden;

    final String? picked = await showMenu<String>(
      context: context,
      color: pal.panel2,
      elevation: 8,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10), side: BorderSide(color: pal.line2)),
      position: RelativeRect.fromLTRB(
        at.dx,
        at.dy,
        (overlay.size.width - at.dx - box.size.width).clamp(0.0, overlay.size.width),
        (overlay.size.height - at.dy).clamp(0.0, overlay.size.height),
      ),
      items: <PopupMenuEntry<String>>[
        PopupMenuItem<String>(
          enabled: false,
          height: 36,
          padding: const EdgeInsets.symmetric(horizontal: 10),
          child: StatefulBuilder(
            builder: (BuildContext _, StateSetter setLocal) => Row(
              children: <Widget>[
                Expanded(
                  child: Text(
                    'Aplicar a:',
                    style: TextStyle(fontFamily: Orbita.sans, fontSize: 11, fontWeight: FontWeight.w600, color: pal.dim),
                  ),
                ),
                _ZoomMiniBtn(
                  key: const ValueKey<String>('chat-style-scope-global'),
                  label: 'Global',
                  tooltip: 'Cambiar estilo en todos los panes',
                  enabled: true,
                  highlighted: !perPaneMode,
                  onTap: () => setLocal(() => perPaneMode = false),
                ),
                const SizedBox(width: 4),
                _ZoomMiniBtn(
                  key: const ValueKey<String>('chat-style-scope-pane'),
                  label: 'Solo pane',
                  tooltip: 'Aplicar solo en este pane (mantiene default global)',
                  enabled: true,
                  highlighted: perPaneMode,
                  onTap: () => setLocal(() => perPaneMode = true),
                ),
              ],
            ),
          ),
        ),
        const PopupMenuDivider(height: 6),
        for (final (int idx, ChatMarkdownStyle s) in ChatMarkdownStyle.values.indexed)
          PopupMenuItem<String>(
            key: ValueKey<String>('desktop-chat-style-${s.id}'),
            value: s.id,
            height: 46,
            child: Row(
              children: <Widget>[
                SizedBox(
                  width: 20,
                  child: s == current ? Icon(Icons.check_rounded, size: 15, color: pal.brand) : null,
                ),
                _styleGlyph(s, pal.text, pal.brand),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      Text(
                        s.label,
                        style: TextStyle(
                          fontFamily: Orbita.sans,
                          fontSize: 13,
                          fontWeight: s == current ? FontWeight.w700 : FontWeight.w500,
                          color: pal.text,
                        ),
                      ),
                      Text(
                        s.subtitle,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontFamily: Orbita.sans, fontSize: 11, color: pal.dim),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 6),
                Text(
                  '⌥⇧${idx + 1}',
                  style: TextStyle(
                    fontFamily: Orbita.mono,
                    fontSize: 9.5,
                    color: pal.faint,
                    fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
                  ),
                ),
              ],
            ),
          ),
        if (isOverridden)
          PopupMenuItem<String>(
            key: const ValueKey<String>('desktop-chat-style-clear-override'),
            value: '__clear__',
            height: 36,
            child: Row(
              children: <Widget>[
                Icon(Icons.restart_alt_rounded, size: 14, color: pal.brand),
                const SizedBox(width: 8),
                Text(
                  'Volver al global (${StylePrefs.instance.chatStyle.value.label})',
                  style: TextStyle(fontFamily: Orbita.sans, fontSize: 12, fontWeight: FontWeight.w600, color: pal.brand),
                ),
              ],
            ),
          ),
        const PopupMenuDivider(height: 8),
        PopupMenuItem<String>(
          enabled: false,
          height: 42,
          padding: const EdgeInsets.symmetric(horizontal: 12),
          child: ValueListenableBuilder<int>(
            valueListenable: StylePrefs.instance.chatFontStep,
            builder: (BuildContext _, int step, Widget? _) {
              final int pct = (StylePrefs.chatScaleFactors[step.clamp(0, StylePrefs.maxZoomSteps)] * 100).round();
              return Row(
                children: <Widget>[
                  Expanded(
                    child: Text(
                      'Texto ($pct%)',
                      style: TextStyle(
                        fontFamily: Orbita.sans,
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: pal.text,
                        fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
                      ),
                    ),
                  ),
                  _ZoomMiniBtn(
                    key: const ValueKey<String>('chat-zoom-dec'),
                    label: 'A−',
                    tooltip: 'Reducir tamaño de texto del chat',
                    enabled: step > 0,
                    onTap: StylePrefs.instance.stepChatFontDown,
                  ),
                  const SizedBox(width: 4),
                  _ZoomMiniBtn(
                    key: const ValueKey<String>('chat-zoom-reset'),
                    label: step == 0 ? '100%' : '↺',
                    tooltip: 'Tamaño normal del chat (100%)',
                    enabled: step > 0,
                    highlighted: step > 0,
                    onTap: StylePrefs.instance.resetChatFontStep,
                  ),
                  const SizedBox(width: 4),
                  _ZoomMiniBtn(
                    key: const ValueKey<String>('chat-zoom-inc'),
                    label: 'A+',
                    tooltip: step >= StylePrefs.maxZoomSteps
                        ? 'Regresar al tamaño normal (100%)'
                        : 'Agrandar texto del chat (${step + 1}/${StylePrefs.maxZoomSteps})',
                    enabled: true,
                    onTap: StylePrefs.instance.stepChatFontUp,
                  ),
                ],
              );
            },
          ),
        ),
      ],
    );
    if (picked == null) return;
    if (picked == '__clear__') {
      StylePrefs.instance.setPaneChatStyle(paneKey, null);
      return;
    }
    final ChatMarkdownStyle chosen = ChatMarkdownStyle.parse(picked);
    if (perPaneMode) {
      StylePrefs.instance.setPaneChatStyle(paneKey, chosen);
    } else {
      StylePrefs.instance.setPaneChatStyle(paneKey, null);
      StylePrefs.instance.setChatStyle(chosen);
    }
  }

  @override
  Widget build(BuildContext context) {
    final DesktopPalette pal = DesktopPalette.of(context);
    return ListenableBuilder(
      listenable: Listenable.merge(<Listenable>[StylePrefs.instance.chatStyle, StylePrefs.instance.paneChatOverrides]),
      builder: (BuildContext context, Widget? _) {
        final ChatMarkdownStyle style = StylePrefs.instance.chatStyleForPane(paneKey);
        final bool overridden = StylePrefs.instance.hasPaneOverride(paneKey);
        return Tooltip(
          message: overridden
              ? 'Estilo solo en este pane: ${style.label} (global: ${StylePrefs.instance.chatStyle.value.label})'
              : 'Estilo del chat: ${style.label} (Alt+Shift+1..5)',
          child: InkWell(
            key: ValueKey<String>('pane-chat-style-$pane'),
            onTap: () => unawaited(_open(context, pal)),
            borderRadius: BorderRadius.circular(999),
            hoverColor: pal.text.withValues(alpha: 0.10),
            focusColor: pal.text.withValues(alpha: 0.16),
            child: Ink(
              height: 24,
              padding: const EdgeInsets.only(left: 9, right: 5),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(999),
                border: Border.all(
                  color: overridden ? pal.brand : pal.line2,
                  width: (pal.isContrast || overridden) ? 1.5 : 1,
                ),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  if (overridden) ...<Widget>[
                    Container(width: 5, height: 5, decoration: BoxDecoration(color: pal.brand, shape: BoxShape.circle)),
                    const SizedBox(width: 4),
                  ],
                  Text(
                    'Aa',
                    style: TextStyle(fontFamily: Orbita.sans, fontSize: 11.5, fontWeight: FontWeight.w700, color: pal.text),
                  ),
                  if (labelled) ...<Widget>[
                    const SizedBox(width: 6),
                    Text(
                      style.label,
                      style: TextStyle(fontFamily: Orbita.sans, fontSize: 11.5, fontWeight: FontWeight.w500, color: pal.dim),
                    ),
                  ],
                  const SizedBox(width: 2),
                  Icon(Icons.expand_more_rounded, size: 14, color: pal.dim),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

/// Global accessible 4-click terminal font-size control in [PaneHeaderBar].
///
/// Steps `13.5 → 15.5 → 17.5 → 19.5 → 21.5` (`+2 px` per click, 4 clicks);
/// a 5th click on `A+` (or clicking the center reset label at any step) returns
/// immediately to the default `13.5 px`. Synced globally across all terminals
/// via [DesktopPaletteController.terminalPrefs].
class _TerminalZoomControl extends StatelessWidget {
  const _TerminalZoomControl({required this.pane, required this.full});

  final String pane;
  final bool full;

  static String _fmtSize(double px) =>
      px == px.roundToDouble() ? '${px.round()}' : px.toStringAsFixed(1);

  @override
  Widget build(BuildContext context) {
    final DesktopPalette pal = DesktopPalette.of(context);
    final DesktopPaletteController ctrl = DesktopPaletteController.instance;
    return ValueListenableBuilder<DesktopTerminalPrefs>(
      valueListenable: ctrl.terminalPrefs,
      builder: (BuildContext _, DesktopTerminalPrefs prefs, Widget? _) {
        final int level = prefs.zoomLevel;
        final bool isDefault = (prefs.fontSize - DesktopTerminalPrefs.defaultFontSize).abs() < 0.25;
        final String sz = _fmtSize(prefs.fontSize);
        final String nextTip = level >= DesktopTerminalPrefs.maxZoomSteps
            ? 'Tamaño de letra terminal: $sz px (4/4) · clic para regresar al default (13.5 px)'
            : 'Agrandar letra de la terminal (${level + 1}/4 · ${_fmtSize(prefs.nextZoomUp())} px)';
        final BorderRadius radius = BorderRadius.circular(7);

        if (!full) {
          return Semantics(
            button: true,
            label: 'Tamaño de letra terminal $sz px, nivel $level de 4. Activar para ${level >= 4 ? 'regresar al tamaño default' : 'agrandar'}.',
            child: Tooltip(
              message: nextTip,
              child: Container(
                height: 26,
                foregroundDecoration: BoxDecoration(
                  borderRadius: radius,
                  border: Border.all(
                    color: isDefault ? pal.line2 : pal.brand.withValues(alpha: 0.65),
                    width: pal.isContrast ? 1.5 : 1,
                  ),
                ),
                child: Material(
                  color: isDefault ? pal.panel2 : pal.brand.withValues(alpha: pal.isLight ? 0.14 : 0.18),
                  borderRadius: radius,
                  clipBehavior: Clip.antiAlias,
                  child: InkWell(
                    key: ValueKey<String>('pane-term-zoom-inc-$pane'),
                    onTap: ctrl.stepTerminalFontUp,
                    onLongPress: isDefault ? null : ctrl.resetTerminalFontSize,
                    hoverColor: pal.text.withValues(alpha: 0.10),
                    focusColor: pal.brand.withValues(alpha: 0.22),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 7),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          Text(
                            level >= DesktopTerminalPrefs.maxZoomSteps ? 'A↺' : 'A+',
                            style: TextStyle(
                              fontFamily: Orbita.mono,
                              fontSize: 10.5,
                              fontWeight: FontWeight.w700,
                              color: pal.text,
                            ),
                          ),
                          if (level > 0) ...<Widget>[
                            const SizedBox(width: 4),
                            Text(
                              '$level/4',
                              style: TextStyle(
                                fontFamily: Orbita.mono,
                                fontSize: 9.5,
                                fontWeight: FontWeight.w700,
                                color: pal.isLight ? pal.text : pal.brand,
                                fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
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
          );
        }

        return Semantics(
          container: true,
          label: 'Zoom de letra terminal: $sz px, nivel $level de 4',
          child: Container(
            height: 26,
            foregroundDecoration: BoxDecoration(
              borderRadius: radius,
              border: Border.all(
                color: isDefault ? pal.line2 : pal.brand.withValues(alpha: 0.6),
                width: pal.isContrast ? 1.5 : 1,
              ),
            ),
            child: Material(
              color: pal.panel2,
              borderRadius: radius,
              clipBehavior: Clip.antiAlias,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Tooltip(
                    message: 'Reducir letra de la terminal',
                    child: InkWell(
                      key: ValueKey<String>('pane-term-zoom-dec-$pane'),
                      onTap: prefs.fontSize > 8.0 ? ctrl.stepTerminalFontDown : null,
                      hoverColor: pal.text.withValues(alpha: 0.10),
                      focusColor: pal.brand.withValues(alpha: 0.20),
                      child: SizedBox(
                        width: 26,
                        height: 26,
                        child: Center(
                          child: Text(
                            'A−',
                            style: TextStyle(
                              fontFamily: Orbita.mono,
                              fontSize: 10,
                              fontWeight: FontWeight.w700,
                              color: prefs.fontSize > 8.0 ? pal.text : pal.faint,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                  Container(width: 1, height: 26, color: pal.line2),
                  Tooltip(
                    message: isDefault
                        ? 'Tamaño default de terminal (13.5 px)'
                        : 'Regresar letra de terminal al default (13.5 px)',
                    child: InkWell(
                      key: ValueKey<String>('pane-term-zoom-reset-$pane'),
                      onTap: isDefault ? null : ctrl.resetTerminalFontSize,
                      hoverColor: pal.text.withValues(alpha: 0.10),
                      focusColor: pal.brand.withValues(alpha: 0.20),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 6),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: <Widget>[
                            Text(
                              level > 0 ? '$sz·$level/4' : sz,
                              style: TextStyle(
                                fontFamily: Orbita.mono,
                                fontSize: 10,
                                fontWeight: isDefault ? FontWeight.w500 : FontWeight.w700,
                                color: isDefault ? pal.dim : pal.text,
                                fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
                              ),
                            ),
                            if (!isDefault) ...<Widget>[
                              const SizedBox(width: 3),
                              Icon(Icons.restart_alt_rounded, size: 11.5, color: pal.isLight ? pal.text : pal.brand),
                            ],
                          ],
                        ),
                      ),
                    ),
                  ),
                  Container(width: 1, height: 26, color: pal.line2),
                  Tooltip(
                    message: nextTip,
                    child: InkWell(
                      key: ValueKey<String>('pane-term-zoom-inc-$pane'),
                      onTap: ctrl.stepTerminalFontUp,
                      hoverColor: pal.text.withValues(alpha: 0.10),
                      focusColor: pal.brand.withValues(alpha: 0.20),
                      child: Container(
                        width: 28,
                        height: 26,
                        alignment: Alignment.center,
                        color: level >= DesktopTerminalPrefs.maxZoomSteps
                            ? pal.brand.withValues(alpha: pal.isLight ? 0.14 : 0.20)
                            : Colors.transparent,
                        child: Text(
                          level >= DesktopTerminalPrefs.maxZoomSteps ? '↺' : 'A+',
                          style: TextStyle(
                            fontFamily: Orbita.mono,
                            fontSize: 10.5,
                            fontWeight: FontWeight.w700,
                            color: pal.text,
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

class _ZoomMiniBtn extends StatelessWidget {
  const _ZoomMiniBtn({
    super.key,
    required this.label,
    required this.tooltip,
    required this.enabled,
    required this.onTap,
    this.highlighted = false,
  });

  final String label;
  final String tooltip;
  final bool enabled;
  final VoidCallback onTap;
  final bool highlighted;

  @override
  Widget build(BuildContext context) {
    final DesktopPalette pal = DesktopPalette.of(context);
    final BorderRadius r = BorderRadius.circular(6);
    return Tooltip(
      message: tooltip,
      child: Material(
        color: highlighted ? pal.brand.withValues(alpha: pal.isLight ? 0.14 : 0.20) : pal.panel,
        shape: RoundedRectangleBorder(
          borderRadius: r,
          side: BorderSide(color: highlighted ? pal.brand.withValues(alpha: 0.6) : pal.line2),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: enabled ? onTap : null,
          child: ConstrainedBox(
            constraints: const BoxConstraints(minWidth: 28, minHeight: 26),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 6),
              child: Center(
                widthFactor: 1,
                heightFactor: 1,
                child: Text(
                  label,
                  style: TextStyle(
                    fontFamily: Orbita.mono,
                    fontSize: 10.5,
                    fontWeight: FontWeight.w700,
                    color: enabled ? pal.text : pal.faint,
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
