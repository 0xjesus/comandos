import 'dart:async';

import 'package:flutter/material.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import '../../ui/theme.dart';
import 'call_engine.dart';
import 'car_auto_bridge.dart';

/// Full-screen phone-call interface for a single AI session/pane (Modo Auto v2).
///
/// Designed for zero-glare glanceability and large touch targets while driving
/// or walking:
/// - Top bar: session title, pane badge, live call timer, audio route toggle.
/// - Center: pulsing state orb, spoken draft / permission / reply preview.
/// - Bottom: giant Enviar (deterministic twin of saying "enviar"), Repetir /
///   Interrumpir, and Colgar buttons.
class CallScreen extends StatefulWidget {
  const CallScreen({
    super.key,
    required this.session,
    required this.sessionTitle,
    this.pane,
    this.engineOverride,
  });

  final String session;
  final String sessionTitle;
  final String? pane;
  final CallEngine? engineOverride;

  static Future<void> open(
    BuildContext context, {
    required String session,
    required String sessionTitle,
    String? pane,
  }) =>
      Navigator.of(context).push<void>(
        MaterialPageRoute<void>(
          fullscreenDialog: true,
          builder: (_) => CallScreen(
            session: session,
            sessionTitle: sessionTitle,
            pane: pane,
          ),
        ),
      );

  @override
  State<CallScreen> createState() => _CallScreenState();
}

class _CallScreenState extends State<CallScreen> {
  CallEngine? _engine;
  Timer? _clock;
  Duration _elapsed = Duration.zero;
  bool _closing = false;

  @override
  void initState() {
    super.initState();
    unawaited(_boot());
  }

  Future<void> _boot() async {
    unawaited(WakelockPlus.enable().catchError((_) {}));
    final CallEngine eng;
    if (widget.engineOverride != null) {
      eng = widget.engineOverride!;
      if (!mounted) {
        eng.dispose();
        return;
      }
      _engine = eng;
      eng.addListener(_onEngine);
      await eng.start();
    } else {
      eng = await CarAutoBridge.instance.attachOrStart(
        session: widget.session,
        sessionTitle: widget.sessionTitle,
        pane: widget.pane,
      );
      if (!mounted) {
        CarAutoBridge.instance.detachPhoneUi(eng);
        return;
      }
      _engine = eng;
      eng.addListener(_onEngine);
    }
    _clock = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) return;
      final DateTime? started = _engine?.startedAt;
      if (started != null) {
        setState(() => _elapsed = DateTime.now().difference(started));
      }
    });
    if (mounted) setState(() {});
  }

  void _onEngine() {
    if (!mounted) return;
    setState(() {});
    if (_engine?.state == CallState.ended && !_closing) {
      _closing = true;
      Future<void>.delayed(const Duration(milliseconds: 600), () {
        if (mounted) Navigator.of(context).maybePop();
      });
    }
  }

  @override
  void dispose() {
    _clock?.cancel();
    final CallEngine? eng = _engine;
    eng?.removeListener(_onEngine);
    if (widget.engineOverride == null && eng != null) {
      CarAutoBridge.instance.detachPhoneUi(eng);
    }
    unawaited(WakelockPlus.disable().catchError((_) {}));
    super.dispose();
  }

  String _formatElapsed(Duration d) {
    final int mins = d.inMinutes;
    final int secs = d.inSeconds % 60;
    return '${mins.toString().padLeft(2, '0')}:${secs.toString().padLeft(2, '0')}';
  }

  IconData _routeIcon(String route) => switch (route) {
        'bluetooth' => Icons.bluetooth_audio_rounded,
        'wired' => Icons.headset_mic_rounded,
        'earpiece' => Icons.phone_in_talk_rounded,
        _ => Icons.volume_up_rounded,
      };

  String _routeLabel(String route) => switch (route) {
        'bluetooth' => 'Bluetooth',
        'wired' => 'Audífonos',
        'earpiece' => 'Auricular',
        'speaker' => 'Altavoz',
        _ => 'Audio',
      };

  Color _stateColor(CallState s) => switch (s) {
        CallState.speaking => Orbita.brand,
        CallState.listening => const Color(0xFF34D399),
        CallState.committing => const Color(0xFF60A5FA),
        CallState.askPending => const Color(0xFFF59E0B),
        CallState.held => const Color(0xFFF97316),
        CallState.ended => Orbita.err,
        _ => Orbita.dim,
      };

  @override
  Widget build(BuildContext context) {
    final CallEngine? eng = _engine;
    final CallState st = eng?.state ?? CallState.connecting;
    final Color accent = _stateColor(st);
    final double level = eng?.micLevel ?? 0.0;

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (bool didPop, Object? _) async {
        if (didPop) return;
        await eng?.hangUp();
        if (context.mounted) Navigator.of(context).pop();
      },
      child: Scaffold(
        backgroundColor: const Color(0xFF0A0D12),
        body: SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 14, 20, 20),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                // Top call header: session + pane + timer + audio route toggle
                Row(
                  children: <Widget>[
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          Row(
                            children: <Widget>[
                              Flexible(
                                child: Text(
                                  widget.sessionTitle,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    fontFamily: Orbita.sans,
                                    fontSize: 19,
                                    fontWeight: FontWeight.w700,
                                    color: Colors.white,
                                  ),
                                ),
                              ),
                              if (widget.pane != null && widget.pane!.isNotEmpty) ...<Widget>[
                                const SizedBox(width: 8),
                                Container(
                                  padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                                  decoration: BoxDecoration(
                                    color: Colors.white.withValues(alpha: 0.08),
                                    borderRadius: BorderRadius.circular(6),
                                  ),
                                  child: Text(
                                    widget.pane!,
                                    style: const TextStyle(
                                      fontFamily: Orbita.mono,
                                      fontSize: 11,
                                      color: Orbita.dim,
                                    ),
                                  ),
                                ),
                              ],
                            ],
                          ),
                          const SizedBox(height: 3),
                          Text(
                            'Modo auto · ${_formatElapsed(_elapsed)}',
                            style: const TextStyle(
                              fontFamily: Orbita.mono,
                              fontSize: 13,
                              color: Orbita.dim,
                            ),
                          ),
                        ],
                      ),
                    ),
                    Material(
                      color: Colors.white.withValues(alpha: 0.08),
                      borderRadius: BorderRadius.circular(999),
                      child: InkWell(
                        borderRadius: BorderRadius.circular(999),
                        onTap: eng == null ? null : () => unawaited(eng.toggleSpeaker()),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: <Widget>[
                              Icon(_routeIcon(eng?.route ?? 'none'), size: 18, color: Colors.white),
                              const SizedBox(width: 6),
                              Text(
                                _routeLabel(eng?.route ?? 'none'),
                                style: const TextStyle(
                                  fontFamily: Orbita.sans,
                                  fontSize: 13,
                                  fontWeight: FontWeight.w600,
                                  color: Colors.white,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ],
                ),

                if (eng?.errorBanner != null) ...<Widget>[
                  const SizedBox(height: 12),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                    decoration: BoxDecoration(
                      color: Orbita.err.withValues(alpha: 0.16),
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: Orbita.err.withValues(alpha: 0.5)),
                    ),
                    child: Text(
                      eng!.errorBanner!,
                      style: const TextStyle(fontFamily: Orbita.sans, fontSize: 13, color: Colors.white),
                    ),
                  ),
                ],

                const SizedBox(height: 18),

                // Center orb + live status
                Center(
                  child: Column(
                    children: <Widget>[
                      GestureDetector(
                        onTap: eng == null ? null : eng.forceCutSpeech,
                        child: AnimatedContainer(
                          duration: const Duration(milliseconds: 110),
                          width: 112 + level * 26,
                          height: 112 + level * 26,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: accent.withValues(alpha: 0.16),
                            border: Border.all(color: accent, width: 2.5),
                            boxShadow: <BoxShadow>[
                              BoxShadow(
                                color: accent.withValues(alpha: 0.25 + level * 0.25),
                                blurRadius: 28,
                                spreadRadius: 2,
                              ),
                            ],
                          ),
                          child: Icon(
                            switch (st) {
                              CallState.speaking => Icons.graphic_eq_rounded,
                              CallState.askPending => Icons.shield_outlined,
                              CallState.held => Icons.phone_paused_rounded,
                              CallState.committing => Icons.send_rounded,
                              _ => Icons.mic_rounded,
                            },
                            size: 46,
                            color: accent,
                          ),
                        ),
                      ),
                      const SizedBox(height: 16),
                      Text(
                        eng?.statusDetail ?? 'Conectando audio…',
                        textAlign: TextAlign.center,
                        style: const TextStyle(
                          fontFamily: Orbita.sans,
                          fontSize: 18,
                          fontWeight: FontWeight.w700,
                          color: Colors.white,
                        ),
                      ),
                      if (eng?.telemetry != null) ...<Widget>[
                        const SizedBox(height: 4),
                        Text(
                          eng!.telemetry!,
                          textAlign: TextAlign.center,
                          style: const TextStyle(
                            fontFamily: Orbita.mono,
                            fontSize: 11.5,
                            color: Color(0xFF34D399),
                          ),
                        ),
                      ],
                      const SizedBox(height: 6),
                      Text(
                        st == CallState.askPending
                            ? 'Di «aprobar» o «rechazar» · «repeat» para volver a oír'
                            : 'Pausa para pensar · di «enviar» para mandar · «repeat» para releer',
                        textAlign: TextAlign.center,
                        style: const TextStyle(
                          fontFamily: Orbita.sans,
                          fontSize: 12.5,
                          color: Orbita.dim,
                        ),
                      ),
                    ],
                  ),
                ),

                const SizedBox(height: 20),

                // Live Draft / Permission / Last Reply Card
                Expanded(
                  child: _CenterCard(engine: eng),
                ),

                const SizedBox(height: 18),

                // Permission quick buttons when askPending
                if (st == CallState.askPending && eng != null) ...<Widget>[
                  Row(
                    children: <Widget>[
                      Expanded(
                        child: _CallActionButton(
                          label: 'Rechazar',
                          icon: Icons.close_rounded,
                          color: const Color(0xFF374151),
                          onTap: () => unawaited(eng.answerActiveAsk(approve: false)),
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: _CallActionButton(
                          label: 'Aprobar',
                          icon: Icons.check_rounded,
                          color: const Color(0xFF059669),
                          onTap: () => unawaited(eng.answerActiveAsk(approve: true)),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                ],

                // Giant thumb-reachable primary call buttons
                Row(
                  children: <Widget>[
                    Expanded(
                      child: _CallActionButton(
                        key: const ValueKey<String>('call-repeat-btn'),
                        label: st == CallState.speaking ? 'Interrumpir' : 'Repetir',
                        icon: st == CallState.speaking ? Icons.stop_rounded : Icons.replay_rounded,
                        color: const Color(0xFF1F2937),
                        enabled: eng != null && (st == CallState.speaking || eng.hasLastReply),
                        onTap: () => unawaited(eng!.interruptOrRepeat()),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: _CallActionButton(
                        key: const ValueKey<String>('call-send-btn'),
                        label: 'Enviar',
                        icon: Icons.send_rounded,
                        color: const Color(0xFF10B981),
                        enabled: eng != null && eng.hasDraft && st == CallState.listening,
                        onTap: () => unawaited(eng!.sendDraftNow()),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                _CallActionButton(
                  key: const ValueKey<String>('call-hangup-btn'),
                  label: 'Colgar',
                  icon: Icons.call_end_rounded,
                  color: const Color(0xFFDC2626),
                  onTap: () async {
                    await eng?.hangUp();
                    if (context.mounted) Navigator.of(context).maybePop();
                  },
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _CenterCard extends StatelessWidget {
  const _CenterCard({required this.engine});

  final CallEngine? engine;

  @override
  Widget build(BuildContext context) {
    final CallEngine? eng = engine;
    if (eng == null) return const SizedBox.shrink();

    if (eng.state == CallState.askPending && eng.activeAsk != null) {
      return _box(
        title: 'PERMISO SOLICITADO',
        titleColor: const Color(0xFFF59E0B),
        body: eng.activeAsk!.question.isNotEmpty
            ? eng.activeAsk!.question
            : eng.activeAsk!.detail.join('\n'),
      );
    }

    if (eng.hasDraft) {
      return _box(
        title: eng.sttBusy ? 'BORRADOR (transcribiendo…)' : 'BORRADOR LISTO',
        titleColor: const Color(0xFF34D399),
        body: eng.draftText,
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            TextButton(
              onPressed: eng.popLastDraftChunk,
              child: const Text('Deshacer', style: TextStyle(color: Orbita.dim, fontSize: 12)),
            ),
            TextButton(
              onPressed: eng.clearDraft,
              child: const Text('Limpiar', style: TextStyle(color: Orbita.err, fontSize: 12)),
            ),
          ],
        ),
      );
    }

    if (eng.lastSpokenPreview != null && eng.lastSpokenPreview!.isNotEmpty) {
      return _box(
        title: eng.state == CallState.speaking ? 'LEYENDO RESPUESTA' : 'ÚLTIMA RESPUESTA',
        titleColor: Orbita.brand,
        body: eng.lastSpokenPreview!,
      );
    }

    return Container(
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.04),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: Colors.white.withValues(alpha: 0.08)),
      ),
      child: const Center(
        child: Text(
          'Habla con naturalidad.\nTus pausas para pensar nunca envían por accidente.\n\n'
          'Comandos de voz:\n'
          '• «enviar» / «enviar mensaje» → manda el borrador\n'
          '• «repeat» / «repetir» → relee la última respuesta\n'
          '• «borrar» / «cancelar» → deshace o limpia',
          textAlign: TextAlign.center,
          style: TextStyle(fontFamily: Orbita.sans, fontSize: 14, height: 1.5, color: Orbita.dim),
        ),
      ),
    );
  }

  Widget _box({
    required String title,
    required Color titleColor,
    required String body,
    Widget? trailing,
  }) =>
      Container(
        padding: const EdgeInsets.all(16),
        decoration: BoxDecoration(
          color: Colors.white.withValues(alpha: 0.05),
          borderRadius: BorderRadius.circular(18),
          border: Border.all(color: titleColor.withValues(alpha: 0.35)),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Row(
              children: <Widget>[
                Expanded(
                  child: Text(
                    title,
                    style: TextStyle(
                      fontFamily: Orbita.mono,
                      fontSize: 11,
                      fontWeight: FontWeight.w700,
                      letterSpacing: 0.6,
                      color: titleColor,
                    ),
                  ),
                ),
                ?trailing,
              ],
            ),
            const SizedBox(height: 8),
            Expanded(
              child: SingleChildScrollView(
                child: Text(
                  body,
                  style: const TextStyle(
                    fontFamily: Orbita.sans,
                    fontSize: 16,
                    height: 1.45,
                    color: Colors.white,
                  ),
                ),
              ),
            ),
          ],
        ),
      );
}

class _CallActionButton extends StatelessWidget {
  const _CallActionButton({
    super.key,
    required this.label,
    required this.icon,
    required this.color,
    required this.onTap,
    this.enabled = true,
  });

  final String label;
  final IconData icon;
  final Color color;
  final VoidCallback onTap;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final Color bg = enabled ? color : color.withValues(alpha: 0.25);
    final Color fg = enabled ? Colors.white : Colors.white.withValues(alpha: 0.45);
    return Material(
      color: bg,
      borderRadius: BorderRadius.circular(16),
      child: InkWell(
        borderRadius: BorderRadius.circular(16),
        onTap: enabled ? onTap : null,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 16, horizontal: 14),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: <Widget>[
              Icon(icon, size: 22, color: fg),
              const SizedBox(width: 8),
              Text(
                label,
                style: TextStyle(
                  fontFamily: Orbita.sans,
                  fontSize: 16,
                  fontWeight: FontWeight.w700,
                  color: fg,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
