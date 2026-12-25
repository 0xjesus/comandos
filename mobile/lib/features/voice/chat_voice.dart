import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/locator.dart';
import '../../core/outbox/drafts.dart';
import '../../ui/theme.dart';
import '../../ui/web_kit.dart';
import '../chat/chat_controller.dart';
import 'dictation.dart';
import 'openai_key_store.dart';
import 'reply_feed.dart';
import 'reply_watcher.dart';
import 'speech_owner.dart';
import 'text_prep.dart';
import 'voice.dart';
import 'voice_services.dart';
import 'voice_settings.dart';

// The voice controls of the chat, drawn like the web page's own controls
// (`#cv-dock .cv-compose` and `.cv-act`): the mic is a round 44 px key left of
// the send button, read-aloud is one more button next to «Copiar». The voice
// engine (dictation, speech, settings) is unchanged.

/// Composer mic: tap to record. While this session records it becomes the
/// «Revisar» pill (stop and leave the text in the box); the send key beside it
/// becomes «Enviar» ([DictationSendKey]). Hidden only when nothing can
/// transcribe (no paired desktop and no key).
class DictationMic extends StatelessWidget {
  const DictationMic({super.key, required this.owner});

  final String owner;

  @override
  Widget build(BuildContext context) {
    final VoiceServices v = VoiceServices.instance;
    unawaited(v.keys.load());
    return ValueListenableBuilder<KeyStatus>(
      valueListenable: v.keys.status,
      builder: (BuildContext context, KeyStatus k, Widget? _) {
        if (!v.canTranscribe) return const SizedBox.shrink();
        return ListenableBuilder(
          listenable: v.dictation,
          builder: (BuildContext context, Widget? _) {
            final DictationController d = v.dictation;
            final bool mine = d.activeOwner == owner;
            final Widget key;
            if (mine && d.phase != DictationPhase.idle) {
              final bool recording = d.phase == DictationPhase.recording;
              // The instant the recorder stops: a spinner, then the mic is free.
              final bool spinning = !recording;
              // Its own key: a new button, not the round one animating its size.
              key = WebButton(
                key: const ValueKey<String>('dictation-review'),
                tooltip: 'Terminar y revisar el texto',
                onTap: recording ? () => unawaited(d.stop()) : null,
                radius: 22,
                lip: 2,
                face: Orbita.bg,
                ink: Orbita.text,
                padding: const EdgeInsets.symmetric(horizontal: 14),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    if (spinning)
                      const SizedBox(
                        width: 12,
                        height: 12,
                        child: CircularProgressIndicator(strokeWidth: 2, color: Orbita.dim),
                      )
                    else
                      Container(
                        width: 12,
                        height: 12,
                        decoration: BoxDecoration(color: Orbita.err, borderRadius: BorderRadius.circular(3)),
                      ),
                    const SizedBox(width: 8),
                    const Text('Revisar', style: _pillText),
                  ],
                ),
              );
            } else {
              key = WebButton(
                tooltip: 'Dictar',
                onTap: d.busy ? null : () => unawaited(d.start(owner)),
                size: 44,
                radius: 22,
                lip: 2,
                face: Orbita.bg,
                ink: Orbita.dim,
                child: const WebIcon(WebIcons.mic, size: 20, semanticLabel: 'Dictar'),
              );
            }
            return Padding(padding: const EdgeInsets.only(right: 8), child: key);
          },
        );
      },
    );
  }
}

const TextStyle _pillText = TextStyle(fontFamily: Orbita.sans, fontSize: 14, fontWeight: FontWeight.w600);

/// The composer's send key. While [owner] records it is the «Enviar» pill:
/// stop, transcribe, put the text in the box and send it (the composer's own
/// send path). Otherwise [idle] (the round arrow) as always.
class DictationSendKey extends StatelessWidget {
  const DictationSendKey({super.key, required this.owner, required this.idle, this.onSend});

  final String owner;
  final Widget idle;

  /// Replaces the plain «stop and send» (Ponerse al día: send in the
  /// background and move on).
  final VoidCallback? onSend;

  @override
  Widget build(BuildContext context) {
    final DictationController d = VoiceServices.instance.dictation;
    return ListenableBuilder(
      listenable: d,
      builder: (BuildContext context, Widget? _) {
        if (d.activeOwner != owner || d.phase == DictationPhase.idle) return idle;
        final bool recording = d.phase == DictationPhase.recording;
        final bool spinning = !recording;
        return WebButton(
          key: const ValueKey<String>('dictation-send'),
          tooltip: 'Terminar y enviar',
          onTap: recording ? (onSend ?? () => unawaited(d.stop(send: true))) : null,
          brand: true,
          radius: 22,
          lip: 2,
          padding: const EdgeInsets.symmetric(horizontal: 14),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            // Icon first, like «Revisar» (and the web and desktop pills).
            children: <Widget>[
              if (spinning)
                const SizedBox(
                  width: 14,
                  height: 14,
                  child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white, backgroundColor: Colors.white30),
                )
              else
                const WebIcon(WebIcons.send, size: 18, color: Colors.white),
              const SizedBox(width: 6),
              const Text('Enviar', style: _pillText),
            ],
          ),
        );
      },
    );
  }
}

/// Strip above the composer: recording (time + level + Cancelar),
/// "Transcribiendo…", notices, and recordings waiting for a retry.
/// Also the sink that inserts dictated text at the cursor.
class DictationPanel extends StatefulWidget {
  const DictationPanel({super.key, required this.owner, required this.controller});

  final String owner;
  final TextEditingController controller;

  @override
  State<DictationPanel> createState() => _DictationPanelState();
}

class _DictationPanelState extends State<DictationPanel> {
  final VoiceServices _v = VoiceServices.instance;
  String? _confirmDiscard;

  @override
  void initState() {
    super.initState();
    _v.dictation.attach(widget.owner, _insert);
    _v.keys.status.addListener(_onKey);
    unawaited(_v.ready().then((_) => _onKey()));
  }

  void _onKey() {
    if (_v.canTranscribe) unawaited(_v.dictation.load());
  }

  @override
  void didUpdateWidget(DictationPanel old) {
    super.didUpdateWidget(old);
    if (old.owner != widget.owner) {
      _v.dictation.detach(old.owner, _insert);
      _v.dictation.attach(widget.owner, _insert);
    }
  }

  @override
  void dispose() {
    _v.keys.status.removeListener(_onKey);
    _v.dictation.detach(widget.owner, _insert);
    // Leaving mid-recording keeps what was said: it is transcribed and
    // lands in this session's draft.
    if (_v.dictation.activeOwner == widget.owner && _v.dictation.phase == DictationPhase.recording) {
      unawaited(_v.dictation.stop());
    }
    super.dispose();
  }

  Future<void> _insert(String text) async {
    final TextEditingController c = widget.controller;
    final (String next, int cursor) = insertDictation(c.text, c.selection.start, c.selection.end, text);
    c.value = TextEditingValue(text: next, selection: TextSelection.collapsed(offset: cursor));
    await sl.maybe<DraftStore>()?.setNow(widget.owner, next);
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: _v.dictation,
      builder: (BuildContext context, Widget? _) {
        final DictationController d = _v.dictation;
        final bool mine = d.activeOwner == widget.owner;
        final List<PendingTake> pending = d.pendingFor(widget.owner);
        final String? notice = d.noticeFor(widget.owner);
        final List<Widget> rows = <Widget>[
          if (mine && d.phase == DictationPhase.recording)
            _row(<Widget>[
              Container(
                width: 9,
                height: 9,
                decoration: const BoxDecoration(color: Orbita.err, shape: BoxShape.circle),
              ),
              const SizedBox(width: 8),
              Text('Escuchando ${clockText(d.elapsed)}', style: _text),
              const SizedBox(width: 10),
              Expanded(child: _Level(level: d.level)),
              const SizedBox(width: 8),
              _key('Cancelar', d.cancel),
            ]),
          if (d.transcribingFor(widget.owner) > 0)
            _row(<Widget>[
              const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2, color: Orbita.dim)),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                    '${d.sendingFor(widget.owner) ? 'Transcribiendo y enviando' : 'Transcribiendo'}'
                    '${d.transcribingFor(widget.owner) > 1 ? ' ${d.transcribingFor(widget.owner)} dictados' : ''}…'
                    '${d.attemptFor(widget.owner) > 1 ? ' (intento ${d.attemptFor(widget.owner)} de 3)' : ''}',
                    style: _text),
              ),
              _key('Cancelar', () => d.cancelTranscribing(widget.owner)),
            ]),
          if (d.awayFor(widget.owner) > 0)
            _row(<Widget>[
              const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2, color: Orbita.dim)),
              const SizedBox(width: 10),
              Expanded(child: Text('Transcribiendo y enviando tu dictado…', style: _text)),
            ]),
          if (notice != null)
            _row(<Widget>[
              Expanded(child: Text(notice, style: _text.copyWith(color: Orbita.waiting))),
              _key('Cerrar', () => d.clearNotice(widget.owner)),
            ]),
          if (pending.isNotEmpty)
            _row(<Widget>[
              Expanded(
                child: Text(
                  _confirmDiscard == pending.first.id
                      ? '¿Descartar la grabación? Se borra el audio y no se transcribe.'
                      : 'No se pudo transcribir${pending.length > 1 ? ' (${pending.length} grabaciones)' : ''}: '
                          '${pending.first.message ?? ''}',
                  style: _text.copyWith(color: Orbita.err),
                ),
              ),
              if (_confirmDiscard == pending.first.id) ...<Widget>[
                _key('No', () => setState(() => _confirmDiscard = null)),
                const SizedBox(width: 6),
                _key('Descartar', () {
                  final String id = pending.first.id;
                  setState(() => _confirmDiscard = null);
                  unawaited(d.discard(id));
                }, danger: true),
              ] else ...<Widget>[
                _key('Reintentar', () => unawaited(d.retry(pending.first.id))),
                const SizedBox(width: 6),
                _key('Descartar', () => setState(() => _confirmDiscard = pending.first.id), danger: true),
              ],
            ]),
        ];
        if (rows.isEmpty) return const SizedBox.shrink();
        return Padding(
          padding: const EdgeInsets.fromLTRB(8, 6, 8, 0),
          child: Column(mainAxisSize: MainAxisSize.min, children: rows),
        );
      },
    );
  }

  static const TextStyle _text = TextStyle(fontFamily: Orbita.sans, fontSize: 13, color: Orbita.text);

  Widget _key(String label, VoidCallback? onTap, {bool danger = false}) => WebButton(
        onTap: onTap,
        face: Orbita.bg,
        ink: danger ? Orbita.err : Orbita.text,
        radius: 10,
        lip: 2,
        minHeight: 36,
        child: Text(label, style: const TextStyle(fontFamily: Orbita.sans, fontSize: 13, fontWeight: FontWeight.w600)),
      );

  Widget _row(List<Widget> children) => Container(
        margin: const EdgeInsets.only(bottom: 6),
        padding: const EdgeInsets.fromLTRB(12, 4, 4, 4),
        decoration: BoxDecoration(
          color: Orbita.bg,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: Orbita.line2),
        ),
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 44),
          child: Row(children: children),
        ),
      );
}

/// Microphone level: a 6 px bar in `--done` over `--line`.
class _Level extends StatelessWidget {
  const _Level({required this.level});
  final double level;

  @override
  Widget build(BuildContext context) => Container(
        key: const ValueKey<String>('dictation-level'),
        height: 6,
        decoration: BoxDecoration(color: Orbita.line, borderRadius: BorderRadius.circular(3)),
        alignment: Alignment.centerLeft,
        child: FractionallySizedBox(
          widthFactor: level.clamp(0.0, 1.0),
          child: Container(decoration: BoxDecoration(color: Orbita.done, borderRadius: BorderRadius.circular(3))),
        ),
      );
}

/// "0:07", "1:23".
String clockText(Duration d) => '${d.inMinutes}:${(d.inSeconds % 60).toString().padLeft(2, '0')}';

/// «Leer» next to «Copiar» on an answer; «Callar» while it is being read.
/// Hidden when no [Speaker] is registered. Without a key it reads with Edge's
/// free voice, then the phone's own.
class ReadAloudAct extends StatelessWidget {
  const ReadAloudAct({super.key, required this.text});

  final String text;

  /// The text being read by a tap here (so only its card says «Callar»).
  static String? _reading;

  @override
  Widget build(BuildContext context) {
    final Speaker? speaker = sl.maybe<Speaker>();
    if (speaker == null) return const SizedBox.shrink();
    Widget button(bool speaking) => SelectionContainer.disabled(
          child: WebButton(
            tooltip: speaking ? 'Callar' : 'Leer en voz alta',
            onTap: () {
              if (speaking) {
                _reading = null;
                unawaited(speaker.stop());
              } else {
                _reading = text;
                unawaited(speaker.speak(text));
              }
            },
            face: Orbita.bg,
            ink: Orbita.text,
            radius: 8,
            lip: 1,
            minHeight: 32,
            padding: const EdgeInsets.symmetric(horizontal: 10),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                WebIcon(speaking ? WebIcons.volumeOff : WebIcons.volumeOn, size: 13.5, color: Orbita.text),
                const SizedBox(width: 4),
                Text(speaking ? 'Callar' : 'Leer',
                    style: const TextStyle(fontFamily: Orbita.sans, fontSize: 12, fontWeight: FontWeight.w600)),
              ],
            ),
          ),
        );
    final VoiceServices? v = VoiceServices.existing;
    final List<Listenable> sources = <Listenable>[
      readAloudActive,
      phoneReading,
      if (v != null) v.speech,
    ];
    return ListenableBuilder(
      listenable: Listenable.merge(sources),
      builder: (BuildContext context, Widget? _) {
        final VoiceServices? live = VoiceServices.existing;
        final bool active = readAloudActive.value == text ||
            (((live?.speech.speaking ?? false) || phoneReading.value) && _reading == text);
        return button(active);
      },
    );
  }
}

/// «Leer nuevas» at the end of the dock's key row: reads each new answer of
/// this session aloud (on = pressed). Hidden when no [Speaker] is registered.
class AutoReadKey extends StatelessWidget {
  const AutoReadKey({super.key, required this.session, required this.builder});

  final String session;

  /// Draws the key like its neighbours: (label, pressed, onTap).
  final Widget Function(String label, bool on, VoidCallback onTap) builder;

  @override
  Widget build(BuildContext context) {
    if (sl.maybe<Speaker>() == null) return const SizedBox.shrink();
    final VoiceServices? v = VoiceServices.existing;
    bool on() => v != null && v.settings.autoReads(session);
    Widget key() => builder('Leer nuevas', on(), () => unawaited(toggleAutoRead(context, session)));
    if (v == null) return key();
    return ListenableBuilder(listenable: v.settings, builder: (BuildContext context, Widget? _) => key());
  }
}

Future<void> toggleAutoRead(BuildContext context, String session) async {
  final VoiceServices v = VoiceServices.instance;
  await v.ready();
  final bool on = !v.settings.autoReads(session);
  await v.settings.setAutoRead(session, on);
  if (!on) await v.speech.stop();
  if (!context.mounted) return;
  ScaffoldMessenger.maybeOf(context)
    ?..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(
      content: Text(on
          ? 'Leeré en voz alta cada respuesta nueva de esta sesión (${v.settings.value.autoReadMode.label.toLowerCase()}).'
          : 'Ya no leeré las respuestas de esta sesión.'),
    ));
}

/// Invisible: while the chat is open and "Leer respuestas nuevas" is on,
/// reads each new assistant reply once it completes. Never re-reads.
///
/// With the desktop's reply feed (`GET /replies`, [ReplyFeed]) a reply is
/// read when the desktop says the turn is done: nothing is missed between
/// polls. The transcript ([ReplyWatcher]) still catches up on what was not
/// heard when the chat opens, and is the whole path on an older desktop
/// (404) or while the feed is down. A reply is never read twice by both.
class ChatAutoReader extends StatefulWidget {
  const ChatAutoReader({
    super.key,
    required this.chat,
    required this.session,
    this.feed,
    this.watcherSettle = const Duration(seconds: 4),
    this.onRead,
  });

  final ChatController chat;
  final String session;

  /// The reply feed (default: the app's [ReplyFeed.shared], used only while on).
  final ReplyFeed? feed;

  /// How long a transcript reply must stay unchanged before being read.
  final Duration watcherSettle;

  /// Optional reader hook (defaults to [readAloud]; overridable in tests).
  final Future<void> Function(String text, {required ReadMode mode})? onRead;

  @override
  State<ChatAutoReader> createState() => _ChatAutoReaderState();
}

class _ChatAutoReaderState extends State<ChatAutoReader> {
  VoiceServices? _v;
  ReplyWatcher? _watcher;
  Timer? _recheck;
  bool _on = false;
  bool _attached = false;
  bool _waitingDictation = false;

  /// The pane the watcher was built for: each pane of a split remembers its
  /// own last read reply.
  String? _pane;

  ReplyFeed? _feed;
  StreamSubscription<ReplyEvent>? _feedSub;

  /// Feed replies that arrived during a dictation: read after it.
  final List<ReplyEvent> _held = <ReplyEvent>[];

  /// The transcript had its look at what was unread when the chat opened;
  /// from now on, with the feed live, the feed reads.
  bool _caughtUp = false;

  /// An empty-text `ReplyKind.done` arrived on the live feed (e.g. from a
  /// provider hook that omits inline text): keep the transcript watcher armed
  /// until the poked transcript delivers the real reply.
  bool _awaitingTranscriptFallback = false;

  /// What was read (speakable text digests), by either path.
  final Set<String> _spoken = <String>{};

  @override
  void initState() {
    super.initState();
    if (sl.maybe<Speaker>() == null) return;
    final VoiceServices v = _v = VoiceServices.instance;
    unawaited(v.ready().then((_) {
      if (!mounted) return;
      _attached = true;
      v.settings.addListener(_onSettings);
      widget.chat.addListener(_onChat);
      _onSettings();
    }));
  }

  @override
  void dispose() {
    _recheck?.cancel();
    if (_attached) {
      _v?.settings.removeListener(_onSettings);
      widget.chat.removeListener(_onChat);
    }
    if (_waitingDictation) _v?.dictation.removeListener(_onDictation);
    _stopFeed();
    super.dispose();
  }

  String _key(String? pane) => pane == null || pane.isEmpty ? widget.session : '${widget.session} $pane';

  /// The latest reply of this pane is read unless it was already heard
  /// (opening a session, moving to another split): «lo nuevo» is what the
  /// person has not heard yet, not what arrives after the screen opened.
  void _build() {
    final VoiceServices v = _v!;
    final String? pane = _pane = widget.chat.pane;
    final Map<String, String> read = v.settings.value.lastRead;
    final String? last = read[_key(pane)] ?? read[widget.session];
    _watcher = ReplyWatcher(
      alreadyRead: <String>{?last},
      baselineFirst: false,
      settle: widget.watcherSettle,
    );
    _caughtUp = false;
    _awaitingTranscriptFallback = false;
  }

  void _onSettings() {
    final bool on = _v!.settings.autoReads(widget.session);
    if (on == _on) return;
    _on = on;
    if (on) {
      _build();
      _startFeed();
      _onChat();
    } else {
      _watcher = null;
      _recheck?.cancel();
      _held.clear();
      _awaitingTranscriptFallback = false;
      _stopFeed();
    }
  }

  void _startFeed() {
    if (_feed != null) return;
    final ReplyFeed f = _feed = widget.feed ?? ReplyFeed.shared;
    _feedSub = f.events.listen(_onFeed);
    f.acquire();
  }

  void _stopFeed() {
    final ReplyFeed? f = _feed;
    _feed = null;
    unawaited(_feedSub?.cancel());
    _feedSub = null;
    f?.release();
  }

  bool get _feedLive => _feed?.live ?? false;

  static String _digest(String text) =>
      fnv64(prepareForSpeech(text).replaceAll(RegExp(r'\s+'), ' ').trim().toLowerCase());

  /// Reads [text] unless it was already read or muted by an active phone call.
  bool _read(String text) {
    final VoiceServices v = _v!;
    final String dig = _digest(text);
    if (SpeechOwner.instance.callActive || SpeechOwner.instance.wasSpokenDigest(dig)) {
      _spoken.add(dig);
      return false;
    }
    if (!_spoken.add(dig)) return false;
    final reader = widget.onRead ?? readAloud;
    unawaited(reader(text, mode: v.settings.value.autoReadMode));
    return true;
  }

  void _onFeed(ReplyEvent e) {
    final VoiceServices? v = _v;
    if (!_on || v == null || e.kind != ReplyKind.done) return;
    if (!e.isFor(widget.session, widget.chat.pane)) return;
    if (e.text.trim().isEmpty) {
      _caughtUp = false;
      _awaitingTranscriptFallback = true;
      widget.chat.poke();
      _onChat();
      return;
    }
    // Never talk over a dictation in progress: the reply waits for it.
    if (v.dictation.busy) {
      _held.add(e);
      _waitDictation();
      return;
    }
    _readEvent(e);
  }

  void _readEvent(ReplyEvent e) {
    if (!_read(e.text)) return;
    _awaitingTranscriptFallback = false;
    // The transcript's reply is this one: never read again by the watcher.
    final ReplyRef? r = currentReply(widget.chat.messages);
    if (r != null && !widget.chat.working) {
      _watcher?.markRead(r.id);
      unawaited(_v!.settings.markRead(_key(_pane), r.id));
    }
  }

  void _waitDictation() {
    if (_waitingDictation) return;
    _waitingDictation = true;
    _v!.dictation.addListener(_onDictation);
  }

  void _onDictation() {
    if (_v?.dictation.busy ?? true) return;
    _v?.dictation.removeListener(_onDictation);
    _waitingDictation = false;
    final List<ReplyEvent> held = List<ReplyEvent>.of(_held);
    _held.clear();
    if (_on) held.forEach(_readEvent);
    _onChat();
  }

  void _onChat() {
    final VoiceServices? v = _v;
    if (!_on || _watcher == null || v == null || !widget.chat.loaded) return;
    if (widget.chat.pane != _pane) _build();
    // Never talk over a dictation in progress: the reply waits for it.
    if (v.dictation.busy) {
      _waitDictation();
      return;
    }
    final ReplyWatcher w = _watcher!;
    final ReplyRef? r = w.observe(widget.chat.messages, working: widget.chat.working);
    if (r != null) {
      unawaited(v.settings.markRead(_key(_pane), r.id));
      // With the feed live the feed reads; the transcript only caught up,
      // unless an empty-text `done` event armed the transcript fallback.
      if (!(_caughtUp && _feedLive) || _awaitingTranscriptFallback) _read(r.text);
      _caughtUp = true;
      _awaitingTranscriptFallback = false;
    } else if (_awaitingTranscriptFallback && !widget.chat.working && !w.pending) {
      // Handle the race where the transcript polled and marked the reply read
      // while `_caughtUp && _feedLive` was still true, right before the
      // empty-text `done` event arrived. `_read` dedupes against `_spoken`, so
      // an already-heard previous turn returns false and keeps the fallback armed.
      final ReplyRef? cur = currentReply(widget.chat.messages);
      if (cur != null && _read(cur.text)) {
        w.markRead(cur.id);
        unawaited(v.settings.markRead(_key(_pane), cur.id));
        _caughtUp = true;
        _awaitingTranscriptFallback = false;
      }
    } else if (w.pending) {
      _recheck?.cancel();
      _recheck = Timer(w.settle + const Duration(milliseconds: 100), _onChat);
    } else if (w.baselined) {
      if (!_awaitingTranscriptFallback) _caughtUp = true;
    }
  }

  @override
  Widget build(BuildContext context) => const SizedBox.shrink();
}
