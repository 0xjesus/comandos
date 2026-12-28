import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../core/api/api_client.dart';
import '../../../core/api/api_errors.dart';
import '../../../core/connection.dart';
import '../../../core/locator.dart';
import '../../../core/models/json_read.dart';
import '../../../core/platform/native_channel.dart';
import '../../../ui/palettes.dart';
import '../../../ui/theme.dart';
import '../../../ui/widgets/async_view.dart';
import '../../../ui/widgets/busy_button.dart';
import '../../../ui/widgets/skeletons.dart';
import '../desktop_api.dart';
import '../desktop_audio.dart';

/// M3 — Full Native Resúmenes / News Reader (100% Flutter, 0% WebKit).
///
/// Rendered inside [DesktopShell] either full-width or in a draggable split
/// (`40–70%`) alongside the terminal/chat workspace when `Ver terminal` is active.
///
/// Estados de carga (auditoría ronda 3, flujo 8):
/// * la edición, los guardados, las notas, el chat y las fuentes distinguen
///   «cargando» (skeleton con forma), «error» (motivo completo + Reintentar) y
///   «vacío» (solo tras una respuesta correcta);
/// * refrescar nunca borra lo que ya está en pantalla;
/// * un envío de chat que falla conserva el texto escrito.
class NewsReaderPane extends StatefulWidget {
  const NewsReaderPane({
    super.key,
    required this.showTerminalSplit,
    this.onToggleTerminalSplit,
    required this.onClose,
  });

  final bool showTerminalSplit;
  final VoidCallback? onToggleTerminalSplit;
  final VoidCallback onClose;

  @override
  State<NewsReaderPane> createState() => _NewsReaderPaneState();
}

enum _ReaderView { edition, saved, notes }

// ----------------------------------------------------------------------------
// Modelos de vista: el JSON se interpreta UNA vez al llegar, nunca en `build`.
// ----------------------------------------------------------------------------

List<Map<String, Object?>> _mapList(Object? raw, String key) => raw is List
    ? <Map<String, Object?>>[for (final Object? x in raw) if (asMap(x) != null) asMap(x)!]
    : readMapList(asMap(raw) ?? const <String, Object?>{}, key);

bool _storyIsSaved(Map<String, Object?> story) {
  if (story['saved'] == true) return true;
  final Object? meta = story['meta'];
  if (meta is Map && meta['saved'] == true) return true;
  final Object? counts = story['counts'];
  return counts is Map && counts['saved'] == true;
}

/// Edición ya interpretada.
@immutable
class _EditionVm {
  const _EditionVm({
    required this.stories,
    required this.models,
    required this.summaryLine,
    required this.notes,
  });

  final List<Map<String, Object?>> stories;
  final String models;

  /// «6 historias · 12 fuentes · modelo · 1m 5s».
  final String summaryLine;
  final List<String> notes;

  static _EditionVm parse(Map<String, Object?> ed) {
    final Map<String, Object?> edMeta = asMap(ed['edition']) ?? ed;
    final List<Map<String, Object?>> stories = readMapList(ed, 'stories');
    final Map<String, Object?> prov = asMap(ed['provenance']) ?? asMap(ed['meta']) ?? edMeta;
    final Object? rawModels = prov['models'] ?? edMeta['models'];
    final String models = rawModels is Map
        ? rawModels.keys.map((Object? k) => '$k').join(', ')
        : readString(prov, 'models', readString(prov, 'model', readString(edMeta, 'model')));
    final int sourcesCount = readInt(
      prov,
      'sourceCount',
      readInt(prov, 'sources', readInt(ed, 'sourcesCount', readInt(edMeta, 'sourceCount'))),
    );
    String duration = readString(prov, 'duration', readString(prov, 'elapsed'));
    if (duration.isEmpty) {
      final Map<String, Object?>? job = asMap(edMeta['job']);
      final int sAt = job == null ? 0 : readInt(job, 'startedAt');
      final int fAt = job == null ? 0 : readInt(job, 'finishedAt');
      if (sAt > 0 && fAt > sAt) {
        final int secs = ((fAt - sAt) / 1000).round();
        duration = secs >= 60 ? '${secs ~/ 60}m ${secs % 60}s' : '${secs}s';
      }
    }
    final Object? rawNotes = edMeta['notes'];
    return _EditionVm(
      stories: stories,
      models: models,
      summaryLine: '${stories.length} historias'
          '${sourcesCount > 0 ? ' · $sourcesCount fuentes' : ''}'
          '${models.isNotEmpty ? ' · $models' : ''}'
          '${duration.isNotEmpty ? ' · $duration' : ''}',
      notes: rawNotes is List
          ? <String>[for (final Object? n in rawNotes.take(4)) '$n']
          : const <String>[],
    );
  }
}

/// Historia abierta en el panel lateral.
@immutable
class _StoryVm {
  const _StoryVm({
    required this.id,
    required this.headline,
    required this.summary,
    required this.body,
    required this.opportunity,
    required this.facts,
    required this.factsLabel,
    required this.sources,
  });

  final int id;
  final String headline;
  final String summary;
  final String body;
  final String opportunity;
  final List<String> facts;

  /// «Hechos clave» u «Oportunidades», según de qué lista salieron.
  final String factsLabel;
  final List<Map<String, Object?>> sources;

  static _StoryVm parse(Map<String, Object?> story) {
    final bool hasFacts = story['facts'] is List;
    final Object? rawFacts = hasFacts ? story['facts'] : story['opportunities'];
    final Object? rawOpp = story['opportunity'];
    final Map<String, Object?>? oppMap = asMap(rawOpp);
    return _StoryVm(
      id: readInt(story, 'id'),
      headline: readString(story, 'headline', readString(story, 'title')),
      summary: readString(story, 'summary'),
      body: readString(story, 'body', readString(story, 'analysis')),
      opportunity: rawOpp is String
          ? rawOpp.trim()
          : (oppMap != null ? readString(oppMap, 'text', readString(oppMap, 'summary')) : ''),
      facts: rawFacts is List ? <String>[for (final Object? f in rawFacts) '$f'] : const <String>[],
      factsLabel: hasFacts ? 'Hechos clave' : 'Oportunidades',
      sources: readMapList(story, 'sources'),
    );
  }
}

/// Fuente ya interpretada: los bloques se unen en un solo texto, de modo que
/// un artículo largo es UN widget seleccionable y no cientos.
@immutable
class _SourceVm {
  const _SourceVm({
    required this.raw,
    required this.title,
    required this.url,
    required this.original,
    required this.translated,
    required this.translationState,
    required this.translationError,
  });

  /// Mapa del que salió (por identidad: si cambia, se vuelve a interpretar).
  final Map<String, Object?> raw;
  final String title;
  final String url;
  final String original;
  final String translated;
  final String translationState;
  final String translationError;

  bool get hasTranslation => translated.isNotEmpty;
  bool get translationFailed => translationState == 'error' || translationState == 'failed';

  static String _joinBlocks(Object? rawBlocks, {required bool withAlt}) {
    if (rawBlocks is! List) return '';
    final StringBuffer sb = StringBuffer();
    for (final Object? b in rawBlocks) {
      String t;
      if (b is Map) {
        final Map<String, Object?> m = b.cast<String, Object?>();
        t = readString(m, 'text');
        if (t.isEmpty && withAlt) {
          final String alt = readString(m, 'alt');
          if (alt.isNotEmpty) t = '[Imagen: $alt]';
        }
      } else {
        t = b == null ? '' : '$b';
      }
      if (t.isEmpty) continue;
      if (sb.isNotEmpty) sb.write('\n\n');
      sb.write(t);
    }
    return sb.toString();
  }

  static _SourceVm parse(int sid, Map<String, Object?> full, Map<String, Object?> listed) {
    final Map<String, Object?> capture = asMap(full['capture']) ?? const <String, Object?>{};
    final Map<String, Object?> trans = asMap(full['translation']) ?? const <String, Object?>{};
    String original = _joinBlocks(capture['blocks'] ?? full['blocks'], withAlt: true);
    if (original.isEmpty) {
      original = readString(full, 'text', readString(full, 'content', readString(capture, 'text')));
    }
    String translated = _joinBlocks(trans['blocks'], withAlt: false);
    if (translated.isEmpty) {
      translated = full['translation'] is String
          ? full['translation']! as String
          : readString(trans, 'text', readString(full, 'translated'));
    }
    return _SourceVm(
      raw: full,
      title: readString(full, 'title', readString(listed, 'title', 'Fuente #$sid')),
      url: readString(full, 'url', readString(listed, 'url')),
      original: original,
      translated: translated,
      translationState: readString(trans, 'state', readString(trans, 'status')).toLowerCase(),
      translationError: readString(trans, 'error'),
    );
  }
}

/// Mensaje propio que aún no confirma el servidor (o que no se pudo enviar).
@immutable
class _OutgoingChat {
  const _OutgoingChat(this.text, {this.failed = false});

  final String text;
  final bool failed;
}

class _NewsReaderPaneState extends State<NewsReaderPane> {
  static const List<String> _slots = <String>['09:00', '15:00', '21:00'];

  /// Tamaños de lectura por paso (A− / A+), todos de la escala de la casa
  /// 10 · 11 · 12 · 13 · 14.5 · 16 · 20.
  static const List<double> _smallSizes = <double>[11, 12, 13, 14.5];
  static const List<double> _bodySizes = <double>[12, 13, 14.5, 16];
  static const List<double> _titleSizes = <double>[13, 14.5, 16, 20];
  static const List<double> _headSizes = <double>[14.5, 16, 20, 20];

  /// Máximo de fuentes completas en memoria (evicción de la más antigua).
  static const int _maxCachedSources = 24;

  _ReaderView _view = _ReaderView.edition;
  int _fontStep = 2;
  bool _provenanceExpanded = false;

  double get _fsSmall => _smallSizes[_fontStep];
  double get _fsBody => _bodySizes[_fontStep];
  double get _fsTitle => _titleSizes[_fontStep];
  double get _fsHead => _headSizes[_fontStep];

  /// Ancho de la columna de lectura: ~75–80 caracteres del cuerpo.
  double get _readingWidth => _fsBody * 38;

  // Editions & date state
  List<Map<String, Object?>> _editions = const <Map<String, Object?>>[];
  Set<String> _editionIds = const <String>{};
  bool _editionsLoaded = false;
  String _selectedDate = _todayIso();
  String? _selectedEditionId;
  _EditionVm? _edition;
  bool _loadingEdition = true;
  bool _editionSlow = false;
  String _editionErrorTitle = '';
  String? _editionError;

  /// Generación de la carga de edición vigente: descarta respuestas tardías.
  int _editionGen = 0;
  Timer? _editionSlowTimer;

  // Saved & global notes state
  List<Map<String, Object?>> _savedStories = const <Map<String, Object?>>[];
  bool _savedLoaded = false;
  bool _loadingSaved = false;
  String? _savedError;
  int _savedGen = 0;

  List<Map<String, Object?>> _globalNotes = const <Map<String, Object?>>[];
  bool _notesLoaded = false;
  bool _loadingNotes = false;
  String? _notesError;
  String _notesQuery = '';
  int _notesGen = 0;
  final TextEditingController _globalNotesQueryCtrl = TextEditingController();

  String? _statusMsg;
  bool _statusIsError = false;
  Timer? _statusTimer;

  // Story 4-tab side panel state
  Map<String, Object?>? _openStory;
  _StoryVm? _storyVm;
  int _storyTab = 0; // 0: Resumen IA, 1: Fuentes, 2: Chat, 3: Notas

  int get _openStoryId => _storyVm?.id ?? 0;

  // Tab 2 (Fuentes) state
  final LinkedHashMap<int, Map<String, Object?>> _sourcesCache = LinkedHashMap<int, Map<String, Object?>>();
  final Map<int, _SourceVm> _sourceVms = <int, _SourceVm>{};
  final Set<int> _sourceLoading = <int>{};
  final Map<int, String> _sourceErrors = <int, String>{};
  final Set<int> _showTranslatedSource = <int>{};
  int? _translatingSourceId;
  final Map<int, Timer> _translatePollTimers = <int, Timer>{};

  // Tab 3 (Chat) state
  List<Map<String, Object?>> _chatMessages = const <Map<String, Object?>>[];
  bool _chatLoaded = false;
  String? _chatLoadError;
  String? _chatError;
  _OutgoingChat? _outgoingChat;
  final TextEditingController _chatCtrl = TextEditingController();
  final ScrollController _chatScroll = ScrollController();
  bool _sendingChat = false;
  int _chatCount = 0;
  Timer? _chatPollTimer;

  // Tab 4 (Notas) state
  List<Map<String, Object?>> _storyNotes = const <Map<String, Object?>>[];
  bool _storyNotesLoaded = false;
  String? _storyNotesError;
  String? _noteError;
  final TextEditingController _noteCtrl = TextEditingController();
  int? _editingNoteId;
  int? _confirmDeleteNoteId;
  int? _deletingNoteId;
  bool _savingNote = false;

  DesktopApi? get _api {
    final ComandosApi? raw = sl.maybe<Connection>()?.api;
    return raw == null ? null : DesktopApi(raw);
  }

  static String _isoDate(DateTime d) =>
      '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

  static String _todayIso() => _isoDate(DateTime.now());

  static String _shiftDate(String iso, int deltaDays) =>
      _isoDate((DateTime.tryParse(iso) ?? DateTime.now()).add(Duration(days: deltaDays)));

  static const String _noConnection = 'No hay conexión con tu equipo.';

  @override
  void initState() {
    super.initState();
    unawaited(_loadEditionsAndLatest());
  }

  @override
  void dispose() {
    _editionGen++;
    _savedGen++;
    _notesGen++;
    _editionSlowTimer?.cancel();
    _statusTimer?.cancel();
    _chatPollTimer?.cancel();
    for (final Timer t in _translatePollTimers.values) {
      t.cancel();
    }
    _translatePollTimers.clear();
    _globalNotesQueryCtrl.dispose();
    _chatCtrl.dispose();
    _chatScroll.dispose();
    _noteCtrl.dispose();
    super.dispose();
  }

  /// Aviso de la franja superior. Los de éxito se retiran solos; los de error
  /// se quedan hasta que se cierran.
  void _setNotice(String msg, {bool error = false}) {
    if (!mounted) return;
    _statusTimer?.cancel();
    _statusTimer = null;
    setState(() {
      _statusMsg = msg;
      _statusIsError = error;
    });
    if (!error) {
      _statusTimer = Timer(const Duration(seconds: 4), () {
        _statusTimer = null;
        if (mounted && _statusMsg == msg) setState(() => _statusMsg = null);
      });
    }
  }

  void _clearNotice() {
    _statusTimer?.cancel();
    _statusTimer = null;
    setState(() => _statusMsg = null);
  }

  static bool _isMessagePending(Map<String, Object?> m) {
    final String st = readString(m, 'state', readString(m, 'status')).toLowerCase();
    return st == 'pending' || st == 'running';
  }

  void _syncChatPolling(int storyId, List<Map<String, Object?>> messages) {
    final bool hasPending = messages.any(_isMessagePending);
    if (!hasPending) {
      _chatPollTimer?.cancel();
      _chatPollTimer = null;
      return;
    }
    if (_chatPollTimer != null && _chatPollTimer!.isActive) return;
    int ticks = 0;
    _chatPollTimer = Timer.periodic(const Duration(seconds: 2), (Timer t) {
      ticks++;
      if (!mounted || ticks > 45 || _openStoryId != storyId) {
        t.cancel();
        if (_chatPollTimer == t) _chatPollTimer = null;
        return;
      }
      unawaited(_loadStoryChat(storyId));
    });
  }

  void _startTranslatePolling(int sourceId) {
    _translatePollTimers[sourceId]?.cancel();
    int ticks = 0;
    _translatePollTimers[sourceId] = Timer.periodic(const Duration(seconds: 2), (Timer t) {
      ticks++;
      if (!mounted || ticks > 30) {
        t.cancel();
        _translatePollTimers.remove(sourceId);
        if (mounted && _translatingSourceId == sourceId) {
          setState(() => _translatingSourceId = null);
        }
        return;
      }
      final DesktopApi? api = _api;
      if (api == null) return;
      unawaited(api.getNewsSource('$sourceId').then((Map<String, Object?> fresh) {
        if (!mounted) return;
        final Map<String, Object?> trans = asMap(fresh['translation']) ?? const <String, Object?>{};
        final String state = readString(trans, 'state', readString(trans, 'status')).toLowerCase();
        final bool hasBody = (fresh['translation'] is String && (fresh['translation']! as String).isNotEmpty) ||
            readString(trans, 'text').isNotEmpty ||
            (trans['blocks'] is List && (trans['blocks']! as List<Object?>).isNotEmpty);
        final bool stillRunning = (state == 'running' || state == 'pending') && !hasBody;
        setState(() {
          _cacheSource(sourceId, <String, Object?>{...?_sourcesCache[sourceId], ...fresh});
          if (!stillRunning && _translatingSourceId == sourceId) {
            _translatingSourceId = null;
          }
        });
        if (!stillRunning) {
          t.cancel();
          _translatePollTimers.remove(sourceId);
        }
      }, onError: (Object _) {}));
    });
  }

  // --------------------------------------------------------------------------
  // Edición
  // --------------------------------------------------------------------------

  /// Marca el inicio de una carga de edición y devuelve su generación.
  int _beginEditionLoad({String? id}) {
    final int gen = ++_editionGen;
    _editionSlowTimer?.cancel();
    _editionSlowTimer = Timer(const Duration(seconds: 5), () {
      if (!mounted || gen != _editionGen) return;
      setState(() => _editionSlow = true);
    });
    setState(() {
      _loadingEdition = true;
      _editionSlow = false;
      _editionError = null;
      if (id != null) _selectedEditionId = id;
    });
    return gen;
  }

  void _failEdition(int gen, String title, String message) {
    if (!mounted || gen != _editionGen) return;
    _editionSlowTimer?.cancel();
    _editionSlowTimer = null;
    setState(() {
      // La edición anterior no corresponde a la fecha/turno pedido: no se
      // deja en pantalla como si fuera la seleccionada.
      _edition = null;
      _loadingEdition = false;
      _editionSlow = false;
      _editionErrorTitle = title;
      _editionError = message;
    });
  }

  Future<void> _loadEditionsAndLatest() async {
    final DesktopApi? api = _api;
    final int gen = _beginEditionLoad();
    if (api == null) {
      _failEdition(gen, 'No se pudieron cargar las ediciones', _noConnection);
      return;
    }
    try {
      final Object? raw = await api.getNewsEditions();
      if (!mounted || gen != _editionGen) return;
      final Map<String, Object?> m = asMap(raw) ?? const <String, Object?>{};
      final List<Map<String, Object?>> eds = _mapList(raw, 'editions');
      String latestId = readString(m, 'latest');
      if (latestId.isEmpty && eds.isNotEmpty) {
        latestId = readString(eds.first, 'id');
      }
      setState(() {
        _editions = eds;
        _editionIds = <String>{for (final Map<String, Object?> e in eds) readString(e, 'id')};
        _editionsLoaded = true;
        if (latestId.contains('@')) {
          _selectedDate = latestId.split('@').first;
        }
      });
      await _loadEdition(latestId.isEmpty ? 'latest' : latestId);
    } catch (e) {
      _failEdition(gen, 'No se pudieron cargar las ediciones', asyncErrorText(e));
    }
  }

  Future<void> _loadEdition(String id) async {
    final DesktopApi? api = _api;
    final int gen = _beginEditionLoad(id: id);
    if (api == null) {
      _failEdition(gen, 'No se pudo cargar la edición $id', _noConnection);
      return;
    }
    try {
      final Map<String, Object?> ed = await api.getNewsEdition(id);
      if (!mounted || gen != _editionGen) return;
      final Map<String, Object?> edMeta = asMap(ed['edition']) ?? ed;
      final String resolvedId = readString(edMeta, 'id', readString(ed, 'id', id));
      final _EditionVm vm = _EditionVm.parse(ed);
      _editionSlowTimer?.cancel();
      _editionSlowTimer = null;
      setState(() {
        _edition = vm;
        _selectedEditionId = resolvedId;
        if (resolvedId.contains('@')) _selectedDate = resolvedId.split('@').first;
        _loadingEdition = false;
        _editionSlow = false;
        _editionError = null;
      });
    } catch (e) {
      if (e is NotFoundException) {
        _failEdition(gen, 'No hay edición para $id', 'Todavía no se generó esa edición en tu equipo.');
      } else {
        _failEdition(gen, 'No se pudo cargar la edición $id', asyncErrorText(e));
      }
    }
  }

  void _retryEdition() {
    final String? id = _selectedEditionId;
    if (!_editionsLoaded || id == null) {
      unawaited(_loadEditionsAndLatest());
    } else {
      unawaited(_loadEdition(id));
    }
  }

  // --------------------------------------------------------------------------
  // Guardados y notas globales
  // --------------------------------------------------------------------------

  Future<void> _loadSaved() async {
    final DesktopApi? api = _api;
    final int gen = ++_savedGen;
    setState(() {
      _view = _ReaderView.saved;
      _loadingSaved = true;
      if (!_savedLoaded) _savedError = null;
    });
    try {
      if (api == null) throw const NetworkException();
      final Object? raw = await api.getNewsSaved();
      if (!mounted || gen != _savedGen) return;
      final List<Map<String, Object?>> list = _mapList(raw, 'stories');
      setState(() {
        _savedStories = list;
        _savedLoaded = true;
        _loadingSaved = false;
        _savedError = null;
      });
    } catch (e) {
      if (!mounted || gen != _savedGen) return;
      // Un fallo no es «no tienes guardadas»: se muestra como error.
      setState(() {
        _loadingSaved = false;
        _savedError = api == null ? _noConnection : asyncErrorText(e);
      });
    }
  }

  Future<void> _loadGlobalNotes([String query = '']) async {
    final DesktopApi? api = _api;
    final int gen = ++_notesGen;
    final String q = query.trim();
    setState(() {
      _view = _ReaderView.notes;
      _loadingNotes = true;
      if (!_notesLoaded) _notesError = null;
    });
    try {
      if (api == null) throw const NetworkException();
      final Object? raw = await api.getNewsNotes(query: q.isEmpty ? null : q);
      if (!mounted || gen != _notesGen) return;
      final List<Map<String, Object?>> list = _mapList(raw, 'notes');
      setState(() {
        _globalNotes = list;
        _notesQuery = q;
        _notesLoaded = true;
        _loadingNotes = false;
        _notesError = null;
      });
    } catch (e) {
      if (!mounted || gen != _notesGen) return;
      setState(() {
        _loadingNotes = false;
        _notesError = api == null ? _noConnection : asyncErrorText(e);
      });
    }
  }

  Future<void> _jumpToNoteStory(Map<String, Object?> note) async {
    final int storyId = readInt(note, 'storyId');
    final String editionId = readString(note, 'editionId');
    final String storyTitle = readString(note, 'storyTitle', readString(note, 'headline'));
    setState(() => _view = _ReaderView.edition);
    if (editionId.isNotEmpty && editionId != _selectedEditionId) {
      await _loadEdition(editionId);
    }
    if (!mounted) return;
    final List<Map<String, Object?>> stories = _edition?.stories ?? const <Map<String, Object?>>[];
    Map<String, Object?>? match;
    for (final Map<String, Object?> s in stories) {
      if (readInt(s, 'id') == storyId && storyId > 0) {
        match = s;
        break;
      }
    }
    if (match != null) {
      _openStoryPanel(match);
    } else if (storyId > 0) {
      _openStoryPanel(<String, Object?>{
        'id': storyId,
        'title': storyTitle.isNotEmpty ? storyTitle : 'Historia #$storyId',
      });
      _selectStoryTab(3);
    } else {
      _setNotice('Esta nota no está asociada a una noticia específica.', error: true);
    }
  }

  Future<void> _toggleSaveStory(Map<String, Object?> story) async {
    final DesktopApi? api = _api;
    final int id = readInt(story, 'id');
    if (api == null || id <= 0) return;
    final bool next = !_storyIsSaved(story);
    try {
      await api.setNewsSaved(<String, Object?>{'storyId': id, 'saved': next});
      if (!mounted) return;
      setState(() {
        story['saved'] = next;
        if (story['meta'] is Map) {
          (story['meta']! as Map)['saved'] = next;
        }
        if (story['counts'] is Map) {
          (story['counts']! as Map)['saved'] = next;
        }
      });
      if (_view == _ReaderView.saved) unawaited(_loadSaved());
      _setNotice(next ? 'Historia guardada.' : 'Quitada de guardados.');
    } catch (e) {
      _setNotice(
        '${next ? 'No se pudo guardar la historia' : 'No se pudo quitar de guardados'}: ${asyncErrorText(e)}',
        error: true,
      );
    }
  }

  // --------------------------------------------------------------------------
  // Panel de historia
  // --------------------------------------------------------------------------

  void _openStoryPanel(Map<String, Object?> story) {
    _chatPollTimer?.cancel();
    _chatPollTimer = null;
    final _StoryVm vm = _StoryVm.parse(story);
    // Sin id no hay nada que pedir: los paneles quedan en su vacío real.
    final bool hasId = vm.id > 0;
    setState(() {
      _openStory = story;
      _storyVm = vm;
      _storyTab = 0;
      _chatMessages = const <Map<String, Object?>>[];
      _chatLoaded = !hasId;
      _chatLoadError = null;
      _chatError = null;
      _outgoingChat = null;
      _chatCount = 0;
      _storyNotes = const <Map<String, Object?>>[];
      _storyNotesLoaded = !hasId;
      _storyNotesError = null;
      _noteError = null;
      _editingNoteId = null;
      _confirmDeleteNoteId = null;
    });
    if (hasId) {
      unawaited(_loadStoryChat(vm.id));
      unawaited(_loadStoryNotes(vm.id));
    }
  }

  void _closeStoryPanel() {
    _chatPollTimer?.cancel();
    _chatPollTimer = null;
    setState(() {
      _openStory = null;
      _storyVm = null;
    });
  }

  void _selectStoryTab(int tab) {
    if (!mounted) return;
    setState(() => _storyTab = tab);
    // Las fuentes completas se piden al abrir su pestaña (no una ráfaga por
    // cada historia que se abre).
    if (tab == 1) _fetchStorySources();
  }

  void _cacheSource(int sid, Map<String, Object?> full) {
    _sourcesCache.remove(sid);
    _sourcesCache[sid] = full;
    final Set<int> open = <int>{
      for (final Map<String, Object?> s in _storyVm?.sources ?? const <Map<String, Object?>>[])
        readInt(s, 'id', readInt(s, 'sourceId')),
    };
    while (_sourcesCache.length > _maxCachedSources) {
      final int oldest = _sourcesCache.keys.firstWhere((int k) => !open.contains(k), orElse: () => -1);
      if (oldest < 0) break;
      _sourcesCache.remove(oldest);
      _sourceVms.remove(oldest);
      _showTranslatedSource.remove(oldest);
    }
  }

  void _fetchStorySources() {
    for (final Map<String, Object?> s in _storyVm?.sources ?? const <Map<String, Object?>>[]) {
      final int sid = readInt(s, 'id', readInt(s, 'sourceId'));
      if (sid > 0 && !_sourcesCache.containsKey(sid)) unawaited(_fetchSource(sid));
    }
  }

  Future<void> _fetchSource(int sid) async {
    final DesktopApi? api = _api;
    if (_sourceLoading.contains(sid)) return;
    if (api == null) {
      setState(() => _sourceErrors[sid] = _noConnection);
      return;
    }
    setState(() {
      _sourceLoading.add(sid);
      _sourceErrors.remove(sid);
    });
    try {
      final Map<String, Object?> full = await api.getNewsSource('$sid');
      if (!mounted) return;
      setState(() {
        _sourceLoading.remove(sid);
        // Una traducción recién pedida puede haber llegado antes: no se pisa.
        _cacheSource(sid, <String, Object?>{...full, ...?_sourcesCache[sid]});
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _sourceLoading.remove(sid);
        _sourceErrors[sid] = asyncErrorText(e);
      });
    }
  }

  _SourceVm _sourceVm(int sid, Map<String, Object?> listed) {
    final Map<String, Object?> full = _sourcesCache[sid] ?? listed;
    final _SourceVm? cached = _sourceVms[sid];
    if (cached != null && identical(cached.raw, full)) return cached;
    return _sourceVms[sid] = _SourceVm.parse(sid, full, listed);
  }

  Future<void> _translateSource(int sourceId) async {
    final DesktopApi? api = _api;
    if (api == null || _translatingSourceId == sourceId) return;
    setState(() {
      _translatingSourceId = sourceId;
      _showTranslatedSource.add(sourceId);
    });
    try {
      final Map<String, Object?> res = await api.translateNewsSource(<String, Object?>{'sourceId': sourceId});
      final Map<String, Object?> fresh = await api.getNewsSource('$sourceId').catchError((Object _) => res);
      if (!mounted) return;
      final Map<String, Object?> merged = <String, Object?>{
        ...?_sourcesCache[sourceId],
        ...fresh,
        if (res['translation'] != null && fresh['translation'] == null) 'translation': res['translation'],
      };
      final Map<String, Object?> trans = asMap(merged['translation']) ?? const <String, Object?>{};
      final String state = readString(trans, 'state', readString(trans, 'status')).toLowerCase();
      final bool hasBody = (merged['translation'] is String && (merged['translation']! as String).isNotEmpty) ||
          readString(trans, 'text').isNotEmpty ||
          (trans['blocks'] is List && (trans['blocks']! as List<Object?>).isNotEmpty);
      final bool running = (state == 'running' || state == 'pending') && !hasBody;
      setState(() {
        _cacheSource(sourceId, merged);
        _sourceErrors.remove(sourceId);
        if (!running) _translatingSourceId = null;
      });
      if (running) {
        _startTranslatePolling(sourceId);
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _translatingSourceId = null;
          _showTranslatedSource.remove(sourceId);
        });
      }
      _setNotice('No se pudo traducir la fuente: ${asyncErrorText(e)}', error: true);
    }
  }

  // --------------------------------------------------------------------------
  // Chat de la historia
  // --------------------------------------------------------------------------

  void _scrollChatToEnd() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_chatScroll.hasClients) return;
      _chatScroll.jumpTo(_chatScroll.position.maxScrollExtent);
    });
  }

  Future<void> _loadStoryChat(int storyId) async {
    final DesktopApi? api = _api;
    if (api == null) {
      if (mounted && !_chatLoaded) setState(() => _chatLoadError = _noConnection);
      return;
    }
    try {
      final Map<String, Object?> res = await api.getNewsChat(storyId: '$storyId', editionId: _selectedEditionId);
      // La respuesta de otra historia (ya cerrada o cambiada) se descarta.
      if (!mounted || _openStoryId != storyId) return;
      final List<Map<String, Object?>> msgs = readMapList(res, 'messages');
      final bool grew = msgs.length != _chatCount;
      setState(() {
        _chatMessages = msgs;
        _chatCount = msgs.length;
        _chatLoaded = true;
        _chatLoadError = null;
      });
      _syncChatPolling(storyId, msgs);
      if (grew) _scrollChatToEnd();
    } catch (e) {
      if (!mounted || _openStoryId != storyId) return;
      // Con la conversación ya en pantalla, un sondeo fallido no la borra.
      if (!_chatLoaded) setState(() => _chatLoadError = asyncErrorText(e));
    }
  }

  void _retryStoryChat() {
    final int id = _openStoryId;
    if (id <= 0) return;
    setState(() => _chatLoadError = null);
    unawaited(_loadStoryChat(id));
  }

  /// Envía [preset] (sugerencia o reenvío) o, sin él, lo escrito en el campo.
  ///
  /// El texto escrito nunca se pierde: si el envío falla vuelve al campo (o se
  /// queda como burbuja «no enviado» si mientras tanto se escribió otra cosa).
  Future<void> _sendChat([String? preset]) async {
    final DesktopApi? api = _api;
    final int storyId = _openStoryId;
    final bool typed = preset == null;
    final String msg = (preset ?? _chatCtrl.text).trim();
    if (storyId <= 0 || msg.isEmpty || _sendingChat) return;
    if (api == null) {
      setState(() => _chatError = 'No se envió el mensaje: $_noConnection');
      return;
    }

    // `/nota <texto>` shortcut saves a note directly!
    if (msg.startsWith('/nota ')) {
      final String noteBody = msg.substring(6).trim();
      if (noteBody.isEmpty) return;
      setState(() {
        _sendingChat = true;
        _chatError = null;
      });
      try {
        await api.postNewsNotes(<String, Object?>{'action': 'add', 'storyId': storyId, 'text': noteBody});
        // Solo se limpia tras guardar, y solo si no se escribió otra cosa.
        if (typed && _chatCtrl.text.trim() == msg) _chatCtrl.clear();
        await _loadStoryNotes(storyId);
        if (mounted) {
          setState(() {
            _sendingChat = false;
            if (_openStoryId == storyId) _storyTab = 3;
          });
          _setNotice('Nota guardada desde /nota.');
        }
      } catch (e) {
        if (!mounted) return;
        setState(() {
          _sendingChat = false;
          _chatError = 'No se pudo guardar la nota: ${asyncErrorText(e)} Tu texto sigue en el campo.';
        });
      }
      return;
    }

    setState(() {
      _sendingChat = true;
      _chatError = null;
      _outgoingChat = _OutgoingChat(msg);
    });
    if (typed) _chatCtrl.clear();
    _scrollChatToEnd();
    try {
      final Map<String, Object?> res = await api.postNewsChat(<String, Object?>{
        'storyId': storyId,
        'message': msg,
      });
      if (!mounted) return;
      if (_openStoryId != storyId) {
        setState(() => _sendingChat = false);
        return;
      }
      final List<Map<String, Object?>> msgs = readMapList(res, 'messages');
      setState(() {
        if (msgs.isNotEmpty) {
          _chatMessages = msgs;
          _chatCount = msgs.length;
        }
        _chatLoaded = true;
        _chatLoadError = null;
        _sendingChat = false;
        _outgoingChat = null;
      });
      if (msgs.isNotEmpty) {
        _syncChatPolling(storyId, msgs);
      } else {
        unawaited(_loadStoryChat(storyId));
      }
      _scrollChatToEnd();
    } catch (e) {
      if (!mounted) return;
      final String reason = asyncErrorText(e);
      final bool sameStory = _openStoryId == storyId;
      // Devuelve el texto al campo, salvo que ya haya otro borrador en él.
      final bool restored = typed && _chatCtrl.text.trim().isEmpty;
      if (restored) {
        _chatCtrl.value = TextEditingValue(text: msg, selection: TextSelection.collapsed(offset: msg.length));
      }
      setState(() {
        _sendingChat = false;
        if (sameStory) {
          _outgoingChat = restored ? null : _OutgoingChat(msg, failed: true);
          _chatError = restored
              ? 'No se envió el mensaje: $reason Tu texto sigue en el campo: pulsa Enviar para reintentar.'
              : 'No se envió el mensaje: $reason';
        }
      });
      if (!sameStory) {
        _setNotice(
          restored
              ? 'No se envió tu mensaje sobre la historia anterior: $reason Tu texto sigue en el campo del chat.'
              : 'No se envió tu mensaje «$msg» sobre la historia anterior: $reason',
          error: true,
        );
      }
    }
  }

  Future<void> _toggleStarChat(Map<String, Object?> msg) async {
    final DesktopApi? api = _api;
    final int chatId = readInt(msg, 'id');
    if (api == null || chatId <= 0) return;
    try {
      final Map<String, Object?> res = await api.saveNewsChatNote(<String, Object?>{'chatId': chatId});
      if (!mounted) return;
      setState(() {
        msg['starred'] = res['noted'] == true || res['saved'] == true || res['starred'] == true || msg['starred'] != true;
      });
      final int storyId = _openStoryId;
      if (storyId > 0) unawaited(_loadStoryNotes(storyId));
    } catch (e) {
      _setNotice('No se pudo marcar el mensaje como nota: ${asyncErrorText(e)}', error: true);
    }
  }

  // --------------------------------------------------------------------------
  // Notas de la historia
  // --------------------------------------------------------------------------

  Future<void> _loadStoryNotes(int storyId) async {
    final DesktopApi? api = _api;
    if (api == null) {
      if (mounted) setState(() => _storyNotesError = _noConnection);
      return;
    }
    try {
      final Object? raw = await api.getNewsNotes(storyId: '$storyId');
      if (!mounted || _openStoryId != storyId) return;
      final List<Map<String, Object?>> list = _mapList(raw, 'notes');
      setState(() {
        _storyNotes = list;
        _storyNotesLoaded = true;
        _storyNotesError = null;
      });
    } catch (e) {
      if (!mounted || _openStoryId != storyId) return;
      setState(() => _storyNotesError = asyncErrorText(e));
    }
  }

  void _retryStoryNotes() {
    final int id = _openStoryId;
    if (id <= 0) return;
    setState(() => _storyNotesError = null);
    unawaited(_loadStoryNotes(id));
  }

  Future<void> _submitNote() async {
    final DesktopApi? api = _api;
    final int storyId = _openStoryId;
    final String text = _noteCtrl.text.trim();
    if (api == null || storyId <= 0 || text.isEmpty || _savingNote) return;
    setState(() {
      _savingNote = true;
      _noteError = null;
    });
    try {
      if (_editingNoteId != null) {
        await api.postNewsNotes(<String, Object?>{'action': 'update', 'noteId': _editingNoteId, 'text': text});
      } else {
        await api.postNewsNotes(<String, Object?>{'action': 'add', 'storyId': storyId, 'text': text});
      }
      if (!mounted) return;
      // El campo se limpia solo con la respuesta correcta.
      if (_noteCtrl.text.trim() == text) _noteCtrl.clear();
      setState(() {
        _editingNoteId = null;
        _savingNote = false;
      });
      await _loadStoryNotes(storyId);
      _setNotice('Nota guardada.');
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _savingNote = false;
        _noteError = 'No se pudo guardar la nota: ${asyncErrorText(e)} Tu texto sigue en el campo.';
      });
    }
  }

  Future<void> _deleteNote(int noteId) async {
    final DesktopApi? api = _api;
    if (api == null || _deletingNoteId != null) return;
    if (_confirmDeleteNoteId != noteId) {
      setState(() => _confirmDeleteNoteId = noteId);
      return;
    }
    setState(() {
      _confirmDeleteNoteId = null;
      _deletingNoteId = noteId;
    });
    try {
      await api.postNewsNotes(<String, Object?>{'action': 'delete', 'noteId': noteId});
      final int storyId = _openStoryId;
      if (storyId > 0) await _loadStoryNotes(storyId);
      if (mounted && _view == _ReaderView.notes) await _loadGlobalNotes(_globalNotesQueryCtrl.text);
      _setNotice('Nota eliminada.');
    } catch (e) {
      _setNotice('No se pudo eliminar la nota: ${asyncErrorText(e)}', error: true);
    } finally {
      if (mounted) setState(() => _deletingNoteId = null);
    }
  }

  Future<void> _pickCalendarDate() async {
    final DateTime initial = DateTime.tryParse(_selectedDate) ?? DateTime.now();
    final DateTime? picked = await showDatePicker(
      context: context,
      initialDate: initial,
      firstDate: DateTime(2024),
      lastDate: DateTime.now().add(const Duration(days: 1)),
    );
    if (picked == null || !mounted) return;
    final String iso = _isoDate(picked);
    setState(() => _selectedDate = iso);
    unawaited(_loadFirstSlotForDate(iso));
  }

  Future<void> _loadFirstSlotForDate(String date) async {
    for (final Map<String, Object?> ed in _editions) {
      final String id = readString(ed, 'id');
      if (id.startsWith('$date@')) {
        await _loadEdition(id);
        return;
      }
    }
    await _loadEdition('$date@09:00');
  }

  void _goToDay(int delta) {
    final String next = _shiftDate(_selectedDate, delta);
    setState(() => _selectedDate = next);
    unawaited(_loadFirstSlotForDate(next));
  }

  // --------------------------------------------------------------------------
  // Build
  // --------------------------------------------------------------------------

  /// Márgenes que centran una columna de lectura de [maxWidth] en [width].
  EdgeInsets _readingInsets(double width, {double? maxWidth, double vertical = 16}) {
    final double column = maxWidth ?? _readingWidth;
    final double side = math.max(16, (width - column) / 2);
    return EdgeInsets.fromLTRB(side, vertical, side, vertical);
  }

  TextStyle _bodyStyle(DesktopPalette pal, {Color? color}) => TextStyle(
        fontFamily: Orbita.sans,
        fontSize: _fsBody,
        height: 1.6,
        color: color ?? pal.text,
      );

  TextStyle _smallStyle(DesktopPalette pal, {Color? color}) => TextStyle(
        fontFamily: Orbita.sans,
        fontSize: _fsSmall,
        height: 1.5,
        color: color ?? pal.dim,
      );

  TextStyle _labelStyle(DesktopPalette pal, Color color) => TextStyle(
        fontFamily: Orbita.mono,
        fontSize: 11,
        fontWeight: FontWeight.w700,
        letterSpacing: 0.4,
        height: 1.4,
        color: color,
      );

  @override
  Widget build(BuildContext context) {
    final DesktopPalette pal = DesktopPalette.of(context);
    final Map<String, Object?>? story = _openStory;

    return PopScope(
      canPop: story == null,
      onPopInvokedWithResult: (bool didPop, Object? _) {
        if (!didPop && _openStory != null) {
          setState(() => _openStory = null);
        }
      },
      child: Container(
        key: const ValueKey<String>('desktop-news-reader-pane'),
        color: pal.bg,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            _buildHeader(pal),
            if (_view == _ReaderView.edition) _buildDayAndSlotsBar(pal),
            if (_statusMsg != null) _buildNotice(pal),
            Expanded(
              child: LayoutBuilder(
                builder: (BuildContext _, BoxConstraints constraints) {
                  final bool narrow = constraints.maxWidth < 760;
                  if (narrow && story != null) {
                    return _buildStorySidePanel(pal, compactBack: true);
                  }
                  return Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: <Widget>[
                      Expanded(
                        flex: story != null ? 46 : 100,
                        child: switch (_view) {
                          _ReaderView.edition => _buildEditionList(pal),
                          _ReaderView.saved => _buildSavedView(pal),
                          _ReaderView.notes => _buildGlobalNotesView(pal),
                        },
                      ),
                      if (story != null) ...<Widget>[
                        Container(width: 1, color: pal.line),
                        Expanded(flex: 54, child: _buildStorySidePanel(pal)),
                      ],
                    ],
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// Franja de aviso: texto completo (sin recortar) y cierre.
  Widget _buildNotice(DesktopPalette pal) {
    final Color tone = _statusIsError ? pal.err : pal.done;
    return Semantics(
      liveRegion: true,
      child: Container(
        key: const ValueKey<String>('news-notice'),
        padding: const EdgeInsets.fromLTRB(12, 4, 4, 4),
        decoration: BoxDecoration(
          color: tone.withValues(alpha: 0.12),
          border: Border(bottom: BorderSide(color: tone.withValues(alpha: 0.4))),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.only(top: 7),
              child: Icon(
                _statusIsError ? Icons.error_outline_rounded : Icons.check_circle_outline_rounded,
                size: 14,
                color: tone,
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 6),
                child: Text(
                  _statusMsg!,
                  style: TextStyle(fontFamily: Orbita.sans, fontSize: 12, height: 1.4, color: pal.text),
                ),
              ),
            ),
            IconButton(
              tooltip: 'Cerrar aviso',
              onPressed: _clearNotice,
              visualDensity: VisualDensity.compact,
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints.tightFor(width: 28, height: 28),
              icon: Icon(Icons.close_rounded, size: 14, color: pal.dim),
            ),
          ],
        ),
      ),
    );
  }

  /// Botón/chip compacto de las barras: `Material` + `InkWell` (hover y foco
  /// visibles), ancho estable entre activo e inactivo.
  Widget _barButton(
    DesktopPalette pal, {
    required Key? key,
    required String label,
    IconData? icon,
    bool active = false,
    bool mono = false,
    String? tooltip,
    required VoidCallback? onTap,
  }) {
    final bool enabled = onTap != null;
    final Color fg = active ? pal.onBrand : (enabled ? pal.text : pal.faint);
    Widget button = Material(
      key: key,
      color: active ? pal.brand : pal.panel,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(8),
        side: BorderSide(color: active ? pal.brand : pal.line),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        mouseCursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
        hoverColor: fg.withValues(alpha: 0.08),
        focusColor: fg.withValues(alpha: 0.18),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              if (icon != null) ...<Widget>[
                Icon(icon, size: 14, color: fg),
                const SizedBox(width: 4),
              ],
              Flexible(
                child: Text(
                  label,
                  style: TextStyle(
                    fontFamily: mono ? Orbita.mono : Orbita.sans,
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                    height: 1.2,
                    color: fg,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
    button = Semantics(button: true, selected: active, enabled: enabled, child: button);
    if (tooltip != null) {
      button = Tooltip(message: tooltip, waitDuration: const Duration(milliseconds: 500), child: button);
    }
    return button;
  }

  Widget _buildHeader(DesktopPalette pal) {
    return Container(
      height: 44,
      padding: const EdgeInsets.symmetric(horizontal: 12),
      decoration: BoxDecoration(
        color: pal.bar,
        border: Border(bottom: BorderSide(color: pal.line)),
      ),
      child: Align(
        alignment: Alignment.centerLeft,
        child: SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              _barButton(
                pal,
                key: const ValueKey<String>('news-close-btn'),
                label: 'Volver',
                icon: Icons.arrow_back_rounded,
                onTap: widget.onClose,
              ),
              const SizedBox(width: 12),
              _barButton(
                pal,
                key: const ValueKey<String>('news-view-edition'),
                label: 'Resúmenes',
                active: _view == _ReaderView.edition,
                onTap: () => setState(() => _view = _ReaderView.edition),
              ),
              const SizedBox(width: 4),
              _barButton(
                pal,
                key: const ValueKey<String>('news-view-saved'),
                label: 'Guardados',
                active: _view == _ReaderView.saved,
                onTap: () => unawaited(_loadSaved()),
              ),
              const SizedBox(width: 4),
              _barButton(
                pal,
                key: const ValueKey<String>('news-view-notes'),
                label: 'Mis notas',
                active: _view == _ReaderView.notes,
                onTap: () => unawaited(_loadGlobalNotes(_globalNotesQueryCtrl.text)),
              ),
              if (widget.onToggleTerminalSplit != null) ...<Widget>[
                const SizedBox(width: 12),
                _barButton(
                  pal,
                  key: const ValueKey<String>('news-toggle-terminal-btn'),
                  label: widget.showTerminalSplit ? 'Solo lector' : 'Ver terminal',
                  icon: widget.showTerminalSplit ? Icons.fullscreen_rounded : Icons.vertical_split_rounded,
                  onTap: widget.onToggleTerminalSplit,
                ),
              ],
              const SizedBox(width: 12),
              _barButton(
                pal,
                key: const ValueKey<String>('news-font-minus'),
                label: 'A−',
                mono: true,
                tooltip: 'Texto más pequeño',
                onTap: _fontStep > 0 ? () => setState(() => _fontStep--) : null,
              ),
              const SizedBox(width: 4),
              _barButton(
                pal,
                key: const ValueKey<String>('news-font-plus'),
                label: 'A+',
                mono: true,
                tooltip: 'Texto más grande',
                onTap: _fontStep < _bodySizes.length - 1 ? () => setState(() => _fontStep++) : null,
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _barIconButton(DesktopPalette pal, {required Key key, required String tooltip, required IconData icon, required VoidCallback onPressed}) {
    return IconButton(
      key: key,
      tooltip: tooltip,
      onPressed: onPressed,
      visualDensity: VisualDensity.compact,
      padding: EdgeInsets.zero,
      constraints: const BoxConstraints.tightFor(width: 28, height: 28),
      icon: Icon(icon, size: 16, color: pal.dim),
    );
  }

  Widget _buildDayAndSlotsBar(DesktopPalette pal) {
    return Container(
      height: 40,
      padding: const EdgeInsets.symmetric(horizontal: 12),
      decoration: BoxDecoration(
        color: pal.panel,
        border: Border(bottom: BorderSide(color: pal.line)),
      ),
      child: Align(
        alignment: Alignment.centerLeft,
        child: SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              _barIconButton(
                pal,
                key: const ValueKey<String>('news-prev-day'),
                tooltip: 'Día anterior',
                icon: Icons.chevron_left_rounded,
                onPressed: () => _goToDay(-1),
              ),
              const SizedBox(width: 4),
              _barButton(
                pal,
                key: const ValueKey<String>('news-calendar-btn'),
                label: _selectedDate,
                icon: Icons.calendar_today_rounded,
                mono: true,
                tooltip: 'Elegir fecha',
                onTap: () => unawaited(_pickCalendarDate()),
              ),
              const SizedBox(width: 4),
              _barIconButton(
                pal,
                key: const ValueKey<String>('news-next-day'),
                tooltip: 'Día siguiente',
                icon: Icons.chevron_right_rounded,
                onPressed: () => _goToDay(1),
              ),
              const SizedBox(width: 12),
              for (final String slot in _slots) ...<Widget>[
                _buildSlotChip(pal, slot),
                const SizedBox(width: 4),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildSlotChip(DesktopPalette pal, String slot) {
    final String id = '$_selectedDate@$slot';
    final bool exists = _editionIds.isEmpty || _editionIds.contains(id);
    return _barButton(
      pal,
      key: ValueKey<String>('news-slot-$slot'),
      label: slot,
      mono: true,
      active: _selectedEditionId == id,
      tooltip: exists ? 'Edición de las $slot' : 'No hay edición de las $slot para este día',
      onTap: exists ? () => unawaited(_loadEdition(id)) : null,
    );
  }

  /// Skeleton con la forma de la lista de historias (franja + tarjetas).
  Widget _cardsSkeleton({bool strip = true}) {
    return SingleChildScrollView(
      physics: const NeverScrollableScrollPhysics(),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          if (strip) ...const <Widget>[SkeletonBox(height: 32), SizedBox(height: 12)],
          const SkeletonCard(lines: 3),
          const SizedBox(height: 12),
          const SkeletonCard(lines: 3),
          const SizedBox(height: 12),
          const SkeletonCard(lines: 2),
        ],
      ),
    );
  }

  /// Contenido ya cargado + línea de refresco superpuesta (sin salto de layout).
  Widget _withRefreshLine(Widget content, {required bool refreshing}) {
    return Stack(
      fit: StackFit.passthrough,
      children: <Widget>[
        content,
        if (refreshing) const Positioned(left: 0, right: 0, top: 0, child: SkeletonProgressLine()),
      ],
    );
  }

  Widget _buildEditionList(DesktopPalette pal) {
    final _EditionVm? vm = _edition;
    if (vm == null) {
      return LayoutBuilder(
        builder: (BuildContext _, BoxConstraints c) {
          final EdgeInsets insets = _readingInsets(c.maxWidth, maxWidth: _readingWidth + 24);
          if (_loadingEdition || _editionError == null) {
            final String? id = _selectedEditionId;
            return AsyncLoadingView(
              key: const ValueKey<String>('news-edition-loading'),
              label: id == null ? 'Buscando la última edición…' : 'Leyendo la edición $id…',
              skeleton: _cardsSkeleton(),
              slow: _editionSlow,
              onRetry: _editionSlow ? _retryEdition : null,
              padding: insets,
            );
          }
          return AsyncErrorView(
            key: const ValueKey<String>('news-edition-error'),
            title: _editionErrorTitle,
            message: _editionError!,
            onRetry: _retryEdition,
          );
        },
      );
    }

    final List<Map<String, Object?>> stories = vm.stories;
    return _withRefreshLine(
      refreshing: _loadingEdition,
      LayoutBuilder(
        builder: (BuildContext _, BoxConstraints c) {
          return ListView.builder(
            key: const ValueKey<String>('news-edition-list'),
            padding: _readingInsets(c.maxWidth, maxWidth: _readingWidth + 24),
            itemCount: 1 + math.max(1, stories.length),
            itemBuilder: (BuildContext _, int i) {
              if (i == 0) return _buildProvenance(pal, vm);
              if (stories.isEmpty) {
                return const Padding(
                  padding: EdgeInsets.symmetric(vertical: 24),
                  child: AsyncEmptyView(message: 'No hay historias en esta edición.'),
                );
              }
              return _buildStoryCard(pal, stories[i - 1]);
            },
          );
        },
      ),
    );
  }

  /// Franja de procedencia + detalles plegables.
  Widget _buildProvenance(DesktopPalette pal, _EditionVm vm) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Material(
        key: const ValueKey<String>('news-provenance-strip'),
        color: pal.panel2,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(8),
          side: BorderSide(color: pal.line),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: () => setState(() => _provenanceExpanded = !_provenanceExpanded),
          hoverColor: pal.text.withValues(alpha: 0.04),
          focusColor: pal.brand.withValues(alpha: 0.14),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Padding(
                      padding: const EdgeInsets.only(top: 1),
                      child: Icon(Icons.verified_outlined, size: 14, color: pal.brand),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        vm.summaryLine,
                        style: TextStyle(fontFamily: Orbita.mono, fontSize: 11, height: 1.4, color: pal.dim),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Icon(
                      _provenanceExpanded ? Icons.expand_less_rounded : Icons.expand_more_rounded,
                      size: 16,
                      color: pal.faint,
                    ),
                  ],
                ),
                if (_provenanceExpanded) ...<Widget>[
                  const SizedBox(height: 8),
                  Text(
                    'Edición: ${_selectedEditionId ?? 'latest'} · Modelos: ${vm.models.isEmpty ? 'automático' : vm.models}',
                    style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, height: 1.4, color: pal.faint),
                  ),
                  for (final String note in vm.notes)
                    Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: Text(
                        '• $note',
                        style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, height: 1.4, color: pal.waiting),
                      ),
                    ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildStoryCard(DesktopPalette pal, Map<String, Object?> story) {
    final int id = readInt(story, 'id');
    final String title = readString(story, 'headline', readString(story, 'title', 'Historia #$id'));
    final String summary = readString(story, 'summary', readString(story, 'lead'));
    final String topic = readString(story, 'topic', readString(story, 'category'));
    final bool saved = _storyIsSaved(story);
    final bool selected = _openStory != null && _openStoryId == id;

    return Container(
      key: ValueKey<String>('news-story-card-$id'),
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: selected ? pal.brand.withValues(alpha: 0.10) : pal.panel2,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: selected ? pal.brand : pal.line),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          if (topic.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(bottom: 4),
              child: Text(topic.toUpperCase(), style: _labelStyle(pal, pal.brand).copyWith(fontSize: 10)),
            ),
          Text(
            title,
            style: TextStyle(
              fontFamily: Orbita.sans,
              fontSize: _fsTitle,
              fontWeight: FontWeight.w700,
              height: 1.3,
              color: pal.text,
            ),
          ),
          if (summary.isNotEmpty) ...<Widget>[
            const SizedBox(height: 8),
            Text(summary, maxLines: 3, overflow: TextOverflow.ellipsis, style: _smallStyle(pal)),
          ],
          const SizedBox(height: 12),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: <Widget>[
              BusyButton(
                key: ValueKey<String>('news-open-story-$id'),
                label: 'Abrir',
                onPressed: () async => _openStoryPanel(story),
              ),
              BusyButton(
                key: ValueKey<String>('news-save-story-$id'),
                label: saved ? 'Guardado' : 'Guardar',
                icon: saved ? Icons.bookmark_rounded : Icons.bookmark_border_rounded,
                variant: BusyButtonVariant.neutral,
                tooltip: saved ? 'Quitar de guardados' : 'Guardar para leer después',
                onPressed: () => _toggleSaveStory(story),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildSavedView(DesktopPalette pal) {
    if (!_savedLoaded) {
      return LayoutBuilder(
        builder: (BuildContext _, BoxConstraints c) {
          final String? error = _savedError;
          if (error != null && !_loadingSaved) {
            return AsyncErrorView(
              key: const ValueKey<String>('news-saved-error'),
              title: 'No se pudieron cargar tus historias guardadas',
              message: error,
              onRetry: () => unawaited(_loadSaved()),
            );
          }
          return AsyncLoadingView(
            label: 'Leyendo tus historias guardadas…',
            skeleton: _cardsSkeleton(strip: false),
            padding: _readingInsets(c.maxWidth, maxWidth: _readingWidth + 24),
          );
        },
      );
    }
    final String? error = _savedError;
    final int head = error == null ? 1 : 2;
    return _withRefreshLine(
      refreshing: _loadingSaved,
      LayoutBuilder(
        builder: (BuildContext _, BoxConstraints c) {
          return ListView.builder(
            key: const ValueKey<String>('news-saved-list'),
            padding: _readingInsets(c.maxWidth, maxWidth: _readingWidth + 24),
            itemCount: head + math.max(1, _savedStories.length),
            itemBuilder: (BuildContext _, int i) {
              if (i == 0) {
                return Padding(
                  padding: const EdgeInsets.only(bottom: 12),
                  child: Text(
                    'Historias guardadas (${_savedStories.length})',
                    style: TextStyle(
                      fontFamily: Orbita.sans,
                      fontSize: 13,
                      fontWeight: FontWeight.w700,
                      height: 1.4,
                      color: pal.text,
                    ),
                  ),
                );
              }
              if (error != null && i == 1) {
                return AsyncErrorStrip(
                  message: 'No se pudo actualizar la lista: $error',
                  onRetry: _loadingSaved ? null : () => unawaited(_loadSaved()),
                  margin: const EdgeInsets.only(bottom: 12),
                );
              }
              if (_savedStories.isEmpty) {
                return const Padding(
                  padding: EdgeInsets.symmetric(vertical: 24),
                  child: AsyncEmptyView(
                    message: 'Todavía no tienes historias guardadas.',
                    icon: Icons.bookmark_border_rounded,
                  ),
                );
              }
              return _buildStoryCard(pal, _savedStories[i - head]);
            },
          );
        },
      ),
    );
  }

  Widget _buildGlobalNotesView(DesktopPalette pal) {
    return LayoutBuilder(
      builder: (BuildContext _, BoxConstraints c) {
        final EdgeInsets insets = _readingInsets(c.maxWidth, maxWidth: _readingWidth + 24, vertical: 0);
        return Column(
          key: const ValueKey<String>('news-global-notes'),
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Padding(
              padding: insets.copyWith(top: 16, bottom: 12),
              child: Row(
                children: <Widget>[
                  Expanded(
                    child: TextField(
                      key: const ValueKey<String>('news-global-notes-search'),
                      controller: _globalNotesQueryCtrl,
                      style: TextStyle(fontFamily: Orbita.sans, fontSize: 13, color: pal.text),
                      textInputAction: TextInputAction.search,
                      decoration: const InputDecoration(
                        hintText: 'Buscar en todas tus notas…',
                        prefixIcon: Icon(Icons.search_rounded, size: 16),
                        isDense: true,
                      ),
                      onSubmitted: (String q) => unawaited(_loadGlobalNotes(q)),
                    ),
                  ),
                  const SizedBox(width: 8),
                  BusyButton(
                    key: const ValueKey<String>('news-global-notes-search-btn'),
                    label: 'Buscar',
                    onPressed: () => _loadGlobalNotes(_globalNotesQueryCtrl.text),
                  ),
                ],
              ),
            ),
            Expanded(child: _buildGlobalNotesBody(pal, insets)),
          ],
        );
      },
    );
  }

  Widget _buildGlobalNotesBody(DesktopPalette pal, EdgeInsets insets) {
    final String? error = _notesError;
    if (!_notesLoaded) {
      if (error != null && !_loadingNotes) {
        return AsyncErrorView(
          key: const ValueKey<String>('news-notes-error'),
          title: 'No se pudieron cargar tus notas',
          message: error,
          onRetry: () => unawaited(_loadGlobalNotes(_globalNotesQueryCtrl.text)),
        );
      }
      return AsyncLoadingView(
        label: 'Leyendo tus notas…',
        skeleton: const SkeletonList(rows: 5, leading: false, rowHeight: 56, spacing: 12),
        padding: insets.copyWith(top: 0, bottom: 16),
      );
    }
    final int head = error == null ? 0 : 1;
    return _withRefreshLine(
      refreshing: _loadingNotes,
      ListView.builder(
        padding: insets.copyWith(top: 0, bottom: 16),
        itemCount: head + math.max(1, _globalNotes.length),
        itemBuilder: (BuildContext _, int i) {
          if (error != null && i == 0) {
            return AsyncErrorStrip(
              message: 'No se pudo actualizar la búsqueda: $error',
              onRetry: _loadingNotes ? null : () => unawaited(_loadGlobalNotes(_globalNotesQueryCtrl.text)),
              margin: const EdgeInsets.only(bottom: 8),
            );
          }
          if (_globalNotes.isEmpty) {
            return Padding(
              padding: const EdgeInsets.symmetric(vertical: 24),
              child: AsyncEmptyView(
                message: _notesQuery.isEmpty
                    ? 'Todavía no tienes notas.'
                    : 'Ninguna nota coincide con «$_notesQuery».',
              ),
            );
          }
          return _buildGlobalNoteCard(pal, _globalNotes[i - head]);
        },
      ),
    );
  }

  Widget _buildGlobalNoteCard(DesktopPalette pal, Map<String, Object?> n) {
    final int noteId = readInt(n, 'id');
    final int storyId = readInt(n, 'storyId');
    final String editionId = readString(n, 'editionId');
    final String storyTitle = readString(n, 'storyTitle', readString(n, 'headline'));
    final bool confirmDel = _confirmDeleteNoteId == noteId;
    final bool deleting = _deletingNoteId == noteId;
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: pal.panel2,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: pal.line),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          if (storyTitle.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(bottom: 4),
              child: Text(storyTitle, style: _labelStyle(pal, pal.brand).copyWith(fontSize: 10, letterSpacing: 0)),
            ),
          Text(readString(n, 'text'), style: _smallStyle(pal, color: pal.text)),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: <Widget>[
              if (storyId > 0 || editionId.isNotEmpty)
                _barButton(
                  pal,
                  key: ValueKey<String>('news-note-goto-$noteId'),
                  label: 'Ir a la noticia',
                  icon: Icons.open_in_new_rounded,
                  onTap: () => unawaited(_jumpToNoteStory(n)),
                ),
              _barButton(
                pal,
                key: ValueKey<String>('news-global-note-del-$noteId'),
                label: deleting ? 'Borrando…' : (confirmDel ? 'Confirmar borrado' : 'Borrar'),
                icon: Icons.delete_outline_rounded,
                onTap: _deletingNoteId != null ? null : () => unawaited(_deleteNote(noteId)),
              ),
            ],
          ),
        ],
      ),
    );
  }

  // --------------------------------------------------------------------------
  // 4-Tab Story Side Panel: Resumen IA | Fuentes | Chat | Notas
  // --------------------------------------------------------------------------

  Widget _buildStorySidePanel(DesktopPalette pal, {bool compactBack = false}) {
    const List<String> tabNames = <String>['Resumen IA', 'Fuentes', 'Chat', 'Notas'];
    final _StoryVm vm = _storyVm ?? _StoryVm.parse(_openStory ?? const <String, Object?>{});
    return Container(
      key: const ValueKey<String>('news-story-panel'),
      color: pal.panel,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 8, 8),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                if (compactBack) ...<Widget>[
                  _barButton(
                    pal,
                    key: const ValueKey<String>('news-story-back'),
                    label: 'Lista',
                    icon: Icons.arrow_back_rounded,
                    onTap: _closeStoryPanel,
                  ),
                  const SizedBox(width: 8),
                ],
                Expanded(
                  child: Wrap(
                    spacing: 4,
                    runSpacing: 4,
                    children: <Widget>[
                      for (int i = 0; i < tabNames.length; i++)
                        _barButton(
                          pal,
                          key: ValueKey<String>('news-story-tab-$i'),
                          label: tabNames[i],
                          active: _storyTab == i,
                          onTap: () => _selectStoryTab(i),
                        ),
                    ],
                  ),
                ),
                if (!compactBack) ...<Widget>[
                  const SizedBox(width: 8),
                  IconButton(
                    tooltip: 'Cerrar historia',
                    onPressed: _closeStoryPanel,
                    visualDensity: VisualDensity.compact,
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints.tightFor(width: 28, height: 28),
                    icon: Icon(Icons.close_rounded, size: 16, color: pal.dim),
                  ),
                ],
              ],
            ),
          ),
          Divider(height: 1, color: pal.line),
          Expanded(
            child: LayoutBuilder(
              builder: (BuildContext _, BoxConstraints c) {
                final EdgeInsets insets = _readingInsets(c.maxWidth);
                return switch (_storyTab) {
                  0 => _buildTabSummary(pal, vm, insets),
                  1 => _buildTabSources(pal, vm, insets),
                  2 => _buildTabChat(pal, insets),
                  _ => _buildTabNotes(pal, insets),
                };
              },
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildTabSummary(DesktopPalette pal, _StoryVm vm, EdgeInsets insets) {
    return ListView(
      key: const ValueKey<String>('news-tab-summary'),
      padding: insets,
      children: <Widget>[
        SelectableText(
          vm.headline,
          style: TextStyle(
            fontFamily: Orbita.sans,
            fontSize: _fsHead,
            fontWeight: FontWeight.w700,
            height: 1.3,
            color: pal.text,
          ),
        ),
        if (vm.summary.isNotEmpty) ...<Widget>[
          const SizedBox(height: 12),
          SelectableText(vm.summary, style: _bodyStyle(pal)),
        ],
        if (vm.body.isNotEmpty) ...<Widget>[
          const SizedBox(height: 12),
          SelectableText(vm.body, style: _bodyStyle(pal, color: pal.dim)),
        ],
        if (vm.opportunity.isNotEmpty) ...<Widget>[
          const SizedBox(height: 20),
          Text('Oportunidad', style: _labelStyle(pal, pal.done)),
          const SizedBox(height: 8),
          SelectableText(vm.opportunity, style: _bodyStyle(pal)),
        ],
        if (vm.facts.isNotEmpty) ...<Widget>[
          const SizedBox(height: 20),
          Text(vm.factsLabel, style: _labelStyle(pal, pal.brand)),
          const SizedBox(height: 8),
          for (final String f in vm.facts)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text('•  ', style: _bodyStyle(pal, color: pal.faint)),
                  Expanded(child: Text(f, style: _bodyStyle(pal))),
                ],
              ),
            ),
        ],
      ],
    );
  }

  Widget _buildTabSources(DesktopPalette pal, _StoryVm vm, EdgeInsets insets) {
    final List<Map<String, Object?>> sources = vm.sources;
    if (sources.isEmpty) {
      return const AsyncEmptyView(message: 'Sin fuentes capturadas para esta historia.');
    }
    return ListView.separated(
      key: const ValueKey<String>('news-tab-sources'),
      padding: insets.copyWith(
        left: math.max(16, insets.left - 12),
        right: math.max(16, insets.right - 12),
      ),
      itemCount: sources.length,
      separatorBuilder: (_, _) => const SizedBox(height: 12),
      itemBuilder: (BuildContext _, int i) => _buildSourceCard(pal, sources[i]),
    );
  }

  Widget _buildSourceCard(DesktopPalette pal, Map<String, Object?> listed) {
    final int sid = readInt(listed, 'id', readInt(listed, 'sourceId'));
    final _SourceVm src = _sourceVm(sid, listed);
    final bool translatedView = _showTranslatedSource.contains(sid);
    final bool translating = _translatingSourceId == sid;
    final bool loading = _sourceLoading.contains(sid);
    final String? loadError = _sourceErrors[sid];

    final Widget body;
    if (translatedView) {
      if (src.hasTranslation) {
        body = SelectableText(src.translated, style: _bodyStyle(pal));
      } else if (src.translationFailed && !translating) {
        body = AsyncErrorStrip(
          message: src.translationError.isNotEmpty ? src.translationError : 'No se pudo traducir la fuente.',
          onRetry: () => unawaited(_translateSource(sid)),
        );
      } else {
        body = Text('Traducción en curso…', style: _smallStyle(pal));
      }
    } else if (src.original.isNotEmpty) {
      body = SelectableText(src.original, style: _bodyStyle(pal, color: pal.dim));
    } else if (loadError != null) {
      body = AsyncErrorStrip(
        message: 'No se pudo leer el texto de la fuente: $loadError',
        onRetry: () => unawaited(_fetchSource(sid)),
      );
    } else if (loading || (sid > 0 && !_sourcesCache.containsKey(sid))) {
      body = const SkeletonParagraph(lines: 4, spacing: 10);
    } else {
      body = Text('Esta fuente no tiene texto capturado.', style: _smallStyle(pal, color: pal.faint));
    }

    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: pal.panel2,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: pal.line),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Expanded(
                child: Text(
                  src.title,
                  style: TextStyle(
                    fontFamily: Orbita.sans,
                    fontSize: _fsBody,
                    fontWeight: FontWeight.w700,
                    height: 1.4,
                    color: pal.text,
                  ),
                ),
              ),
              if (src.url.isNotEmpty) ...<Widget>[
                const SizedBox(width: 8),
                IconButton(
                  tooltip: 'Abrir enlace externo',
                  visualDensity: VisualDensity.compact,
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints.tightFor(width: 28, height: 28),
                  icon: Icon(Icons.open_in_new_rounded, size: 14, color: pal.dim),
                  onPressed: () => unawaited(
                    (Platform.isAndroid || Platform.isIOS)
                        ? NativeChannel.instance.openUrl(src.url)
                        : DesktopAudio.openExternal(src.url),
                  ),
                ),
              ],
            ],
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 4,
            runSpacing: 4,
            children: <Widget>[
              _barButton(
                pal,
                key: ValueKey<String>('news-original-src-$sid'),
                label: 'Original',
                active: !translatedView,
                onTap: () => setState(() => _showTranslatedSource.remove(sid)),
              ),
              _barButton(
                pal,
                key: ValueKey<String>('news-translate-src-$sid'),
                label: translating ? 'Traduciendo…' : 'Traducción IA (ES)',
                active: translatedView,
                onTap: () {
                  if (src.hasTranslation) {
                    setState(() => _showTranslatedSource.add(sid));
                  } else {
                    unawaited(_translateSource(sid));
                  }
                },
              ),
            ],
          ),
          const SizedBox(height: 12),
          body,
        ],
      ),
    );
  }

  static const List<String> _chatSuggestions = <String>[
    '¿Por qué importa esto hoy?',
    'Dame 3 oportunidades accionables',
    '¿Qué riesgos o sesgos tiene?',
  ];

  Widget _buildTabChat(DesktopPalette pal, EdgeInsets insets) {
    final _OutgoingChat? outgoing = _outgoingChat;
    final String? chatError = _chatError;
    final int count = _chatMessages.length + (outgoing == null ? 0 : 1);

    final Widget messages;
    if (count > 0) {
      messages = ListView.separated(
        controller: _chatScroll,
        padding: insets.copyWith(top: 8, bottom: 8),
        itemCount: count,
        separatorBuilder: (_, _) => const SizedBox(height: 8),
        itemBuilder: (BuildContext _, int i) => i < _chatMessages.length
            ? _buildChatBubble(pal, _chatMessages[i])
            : _buildOutgoingBubble(pal, outgoing!),
      );
    } else if (_chatLoadError != null) {
      messages = AsyncErrorView(
        key: const ValueKey<String>('news-chat-load-error'),
        title: 'No se pudo leer la conversación',
        message: _chatLoadError!,
        onRetry: _retryStoryChat,
      );
    } else if (!_chatLoaded) {
      messages = AsyncLoadingView(
        label: 'Leyendo la conversación…',
        skeleton: const SkeletonList(rows: 3, leading: false, rowHeight: 48, spacing: 12),
        padding: insets.copyWith(top: 8, bottom: 8),
      );
    } else {
      messages = Padding(
        padding: insets.copyWith(top: 8, bottom: 8),
        child: const AsyncEmptyView(
          message: 'Pregunta sobre esta historia o escribe `/nota …` para guardar una nota.',
        ),
      );
    }

    return Column(
      key: const ValueKey<String>('news-tab-chat'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Padding(
          padding: insets.copyWith(top: 12, bottom: 4),
          child: Wrap(
            spacing: 4,
            runSpacing: 4,
            children: <Widget>[
              for (final String c in _chatSuggestions)
                _barButton(
                  pal,
                  key: null,
                  label: c,
                  onTap: _sendingChat ? null : () => unawaited(_sendChat(c)),
                ),
            ],
          ),
        ),
        Expanded(child: messages),
        if (chatError != null)
          AsyncErrorStrip(
            key: const ValueKey<String>('news-chat-error'),
            message: chatError,
            margin: insets.copyWith(top: 0, bottom: 0),
          ),
        Padding(
          padding: insets.copyWith(top: 8, bottom: 12),
          child: Row(
            children: <Widget>[
              Expanded(
                child: TextField(
                  key: const ValueKey<String>('news-chat-input'),
                  controller: _chatCtrl,
                  style: TextStyle(fontFamily: Orbita.sans, fontSize: 13, color: pal.text),
                  textInputAction: TextInputAction.send,
                  decoration: const InputDecoration(
                    hintText: 'Escribe tu pregunta o /nota …',
                    isDense: true,
                  ),
                  // Enter envía y el foco se queda en el campo.
                  onEditingComplete: () => unawaited(_sendChat()),
                ),
              ),
              const SizedBox(width: 8),
              BusyButton(
                key: const ValueKey<String>('news-chat-send'),
                label: 'Enviar',
                busy: _sendingChat,
                onPressed: () => _sendChat(),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildChatBubble(DesktopPalette pal, Map<String, Object?> m) {
    final int chatId = readInt(m, 'id');
    final bool isUser = readString(m, 'role') == 'user';
    final String state = readString(m, 'state', readString(m, 'status')).toLowerCase();
    final bool isPending = state == 'pending' || state == 'running';
    final bool isError = state == 'error' || state == 'failed';
    final String text = readString(m, 'content', readString(m, 'text', readString(m, 'message')));
    final bool starred = m['starred'] == true || m['saved'] == true || m['noted'] == true;
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 8, 8, 12),
      decoration: BoxDecoration(
        color: isUser ? pal.brand.withValues(alpha: 0.14) : (isError ? pal.err.withValues(alpha: 0.12) : pal.panel2),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(
          color: isUser ? pal.brand.withValues(alpha: 0.45) : (isError ? pal.err.withValues(alpha: 0.5) : pal.line),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Expanded(
                child: Text(
                  isUser ? 'Tú' : (isPending ? 'IA · pensando…' : 'IA'),
                  style: _labelStyle(pal, isError ? pal.err : pal.brand).copyWith(fontSize: 10),
                ),
              ),
              if (chatId > 0 && !isPending)
                IconButton(
                  key: ValueKey<String>('news-chat-star-$chatId'),
                  tooltip: starred ? 'Guardado como nota' : 'Guardar como nota',
                  visualDensity: VisualDensity.compact,
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints.tightFor(width: 24, height: 24),
                  onPressed: () => unawaited(_toggleStarChat(m)),
                  icon: Icon(
                    starred ? Icons.star_rounded : Icons.star_border_rounded,
                    size: 16,
                    color: starred ? pal.waiting : pal.dim,
                  ),
                ),
              if (text.isNotEmpty)
                IconButton(
                  tooltip: 'Copiar',
                  visualDensity: VisualDensity.compact,
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints.tightFor(width: 24, height: 24),
                  onPressed: () {
                    unawaited(Clipboard.setData(ClipboardData(text: text)));
                    _setNotice('Copiado al portapapeles.');
                  },
                  icon: Icon(Icons.copy_rounded, size: 14, color: pal.dim),
                ),
            ],
          ),
          const SizedBox(height: 4),
          Padding(
            padding: const EdgeInsets.only(right: 4),
            child: SelectableText(
              isPending && text.isEmpty ? 'Consultando fuentes y preparando respuesta…' : text,
              style: _smallStyle(
                pal,
                color: isPending && text.isEmpty ? pal.dim : (isError ? pal.err : pal.text),
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// Burbuja local: mensaje en vuelo o que no se pudo enviar.
  Widget _buildOutgoingBubble(DesktopPalette pal, _OutgoingChat out) {
    final Color tone = out.failed ? pal.err : pal.brand;
    return Container(
      key: const ValueKey<String>('news-chat-outgoing'),
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
      decoration: BoxDecoration(
        color: tone.withValues(alpha: out.failed ? 0.10 : 0.08),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: tone.withValues(alpha: out.failed ? 0.5 : 0.3)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            out.failed ? 'Tú · no enviado' : 'Tú · enviando…',
            style: _labelStyle(pal, tone).copyWith(fontSize: 10),
          ),
          const SizedBox(height: 4),
          SelectableText(out.text, style: _smallStyle(pal, color: out.failed ? pal.text : pal.dim)),
          if (out.failed) ...<Widget>[
            const SizedBox(height: 8),
            AsyncRetryButton(
              key: const ValueKey<String>('news-chat-resend'),
              label: 'Reenviar',
              onPressed: () => unawaited(_sendChat(out.text)),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildTabNotes(DesktopPalette pal, EdgeInsets insets) {
    final String? loadError = _storyNotesError;
    final String? noteError = _noteError;

    final Widget list;
    if (!_storyNotesLoaded) {
      list = loadError != null
          ? AsyncErrorView(
              key: const ValueKey<String>('news-story-notes-error'),
              title: 'No se pudieron leer las notas de esta historia',
              message: loadError,
              onRetry: _retryStoryNotes,
            )
          : AsyncLoadingView(
              label: 'Leyendo notas…',
              skeleton: const SkeletonList(rows: 3, leading: false, trailing: true),
              padding: insets.copyWith(top: 0, bottom: 12),
            );
    } else if (_storyNotes.isEmpty && loadError == null) {
      list = const AsyncEmptyView(message: 'Sin notas en esta historia.');
    } else {
      final int head = loadError == null ? 0 : 1;
      list = ListView.builder(
        padding: insets.copyWith(top: 0, bottom: 12),
        itemCount: head + _storyNotes.length,
        itemBuilder: (BuildContext _, int i) {
          if (loadError != null && i == 0) {
            return AsyncErrorStrip(
              message: 'No se pudieron actualizar las notas: $loadError',
              onRetry: _retryStoryNotes,
              margin: const EdgeInsets.only(bottom: 8),
            );
          }
          return _buildStoryNoteRow(pal, _storyNotes[i - head]);
        },
      );
    }

    return Column(
      key: const ValueKey<String>('news-tab-notes'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Padding(
          padding: insets.copyWith(top: 12, bottom: 12),
          child: Row(
            children: <Widget>[
              Expanded(
                child: TextField(
                  key: const ValueKey<String>('news-note-input'),
                  controller: _noteCtrl,
                  style: TextStyle(fontFamily: Orbita.sans, fontSize: 13, color: pal.text),
                  decoration: InputDecoration(
                    hintText: _editingNoteId != null ? 'Editar nota…' : 'Agregar nota a esta historia…',
                    isDense: true,
                  ),
                  onEditingComplete: () => unawaited(_submitNote()),
                ),
              ),
              if (_editingNoteId != null) ...<Widget>[
                const SizedBox(width: 8),
                _barButton(
                  pal,
                  key: const ValueKey<String>('news-note-cancel'),
                  label: 'Cancelar',
                  onTap: () {
                    _noteCtrl.clear();
                    setState(() {
                      _editingNoteId = null;
                      _noteError = null;
                    });
                  },
                ),
              ],
              const SizedBox(width: 8),
              BusyButton(
                key: const ValueKey<String>('news-note-save'),
                label: _editingNoteId != null ? 'Actualizar' : 'Guardar',
                busy: _savingNote,
                onPressed: _submitNote,
              ),
            ],
          ),
        ),
        if (noteError != null)
          AsyncErrorStrip(
            key: const ValueKey<String>('news-note-error'),
            message: noteError,
            margin: insets.copyWith(top: 0, bottom: 12),
          ),
        Expanded(child: list),
      ],
    );
  }

  Widget _buildStoryNoteRow(DesktopPalette pal, Map<String, Object?> n) {
    final int noteId = readInt(n, 'id');
    final String text = readString(n, 'text');
    final bool confirmDel = _confirmDeleteNoteId == noteId;
    return Container(
      key: ValueKey<String>('news-note-row-$noteId'),
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.fromLTRB(12, 8, 4, 8),
      decoration: BoxDecoration(
        color: pal.panel2,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: pal.line),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Expanded(
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: Text(text, style: _smallStyle(pal, color: pal.text)),
            ),
          ),
          IconButton(
            tooltip: 'Editar nota',
            visualDensity: VisualDensity.compact,
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints.tightFor(width: 28, height: 28),
            icon: Icon(Icons.edit_outlined, size: 14, color: pal.dim),
            onPressed: () => setState(() {
              _editingNoteId = noteId;
              _noteError = null;
              _noteCtrl.text = text;
            }),
          ),
          IconButton(
            key: ValueKey<String>('news-note-del-$noteId'),
            tooltip: confirmDel ? 'Pulsa otra vez para borrar' : 'Borrar nota',
            visualDensity: VisualDensity.compact,
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints.tightFor(width: 28, height: 28),
            icon: Icon(
              confirmDel ? Icons.delete_forever_rounded : Icons.delete_outline_rounded,
              size: 14,
              color: confirmDel ? pal.err : pal.dim,
            ),
            onPressed: _deletingNoteId != null ? null : () => unawaited(_deleteNote(noteId)),
          ),
        ],
      ),
    );
  }
}
