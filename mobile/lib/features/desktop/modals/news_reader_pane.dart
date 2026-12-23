import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../core/api/api_client.dart';
import '../../../core/connection.dart';
import '../../../core/locator.dart';
import '../../../core/models/json_read.dart';
import '../../../ui/palettes.dart';
import '../../../ui/theme.dart';
import '../desktop_api.dart';
import '../desktop_audio.dart';

/// M3 — Full Native Resúmenes / News Reader (100% Flutter, 0% WebKit).
///
/// Rendered inside [DesktopShell] either full-width or in a draggable split
/// (`40–70%`) alongside the terminal/chat workspace when `Ver terminal` is active.
class NewsReaderPane extends StatefulWidget {
  const NewsReaderPane({
    super.key,
    required this.showTerminalSplit,
    required this.onToggleTerminalSplit,
    required this.onClose,
  });

  final bool showTerminalSplit;
  final VoidCallback onToggleTerminalSplit;
  final VoidCallback onClose;

  @override
  State<NewsReaderPane> createState() => _NewsReaderPaneState();
}

enum _ReaderView { edition, saved, notes }

class _NewsReaderPaneState extends State<NewsReaderPane> {
  static const List<String> _slots = <String>['09:00', '15:00', '21:00'];

  _ReaderView _view = _ReaderView.edition;
  double _fontSize = 14.0;
  bool _provenanceExpanded = false;

  // Editions & date state
  List<Map<String, Object?>> _editions = const <Map<String, Object?>>[];
  String _selectedDate = _todayIso();
  String? _selectedEditionId;
  Map<String, Object?>? _edition;
  bool _loadingEdition = true;
  String? _error;

  // Saved & global notes state
  List<Map<String, Object?>> _savedStories = const <Map<String, Object?>>[];
  List<Map<String, Object?>> _globalNotes = const <Map<String, Object?>>[];
  bool _loadingSaved = false;
  bool _loadingNotes = false;
  String? _statusMsg;
  bool _statusIsError = false;
  final TextEditingController _globalNotesQueryCtrl = TextEditingController();

  // Story 4-tab side panel state
  Map<String, Object?>? _openStory;
  int _storyTab = 0; // 0: Resumen IA, 1: Fuentes, 2: Chat, 3: Notas

  // Tab 2 (Fuentes) state
  final Map<int, Map<String, Object?>> _sourcesCache = <int, Map<String, Object?>>{};
  final Set<int> _showTranslatedSource = <int>{};
  int? _translatingSourceId;
  final Map<int, Timer> _translatePollTimers = <int, Timer>{};

  // Tab 3 (Chat) state
  List<Map<String, Object?>> _chatMessages = const <Map<String, Object?>>[];
  final TextEditingController _chatCtrl = TextEditingController();
  bool _sendingChat = false;
  Timer? _chatPollTimer;

  // Tab 4 (Notas) state
  List<Map<String, Object?>> _storyNotes = const <Map<String, Object?>>[];
  final TextEditingController _noteCtrl = TextEditingController();
  int? _editingNoteId;
  int? _confirmDeleteNoteId;
  bool _savingNote = false;

  DesktopApi? get _api {
    final ComandosApi? raw = sl.maybe<Connection>()?.api;
    return raw == null ? null : DesktopApi(raw);
  }

  static String _todayIso() {
    final DateTime d = DateTime.now();
    return '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';
  }

  static String _shiftDate(String iso, int deltaDays) {
    final DateTime? parsed = DateTime.tryParse(iso);
    final DateTime next = (parsed ?? DateTime.now()).add(Duration(days: deltaDays));
    return '${next.year.toString().padLeft(4, '0')}-${next.month.toString().padLeft(2, '0')}-${next.day.toString().padLeft(2, '0')}';
  }

  @override
  void initState() {
    super.initState();
    unawaited(_loadEditionsAndLatest());
  }

  @override
  void dispose() {
    _chatPollTimer?.cancel();
    for (final Timer t in _translatePollTimers.values) {
      t.cancel();
    }
    _translatePollTimers.clear();
    _globalNotesQueryCtrl.dispose();
    _chatCtrl.dispose();
    _noteCtrl.dispose();
    super.dispose();
  }

  void _setNotice(String msg, {bool error = false}) {
    if (!mounted) return;
    setState(() {
      _statusMsg = msg;
      _statusIsError = error;
    });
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
      if (!mounted || ticks > 45 || _openStory == null || readInt(_openStory!, 'id') != storyId) {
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
          _sourcesCache[sourceId] = <String, Object?>{...?_sourcesCache[sourceId], ...fresh};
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

  Future<void> _loadEditionsAndLatest() async {
    final DesktopApi? api = _api;
    if (api == null) {
      setState(() {
        _loadingEdition = false;
        _error = 'Sin conexión al servidor.';
      });
      return;
    }
    setState(() {
      _loadingEdition = true;
      _error = null;
    });
    try {
      final Object? raw = await api.getNewsEditions();
      final Map<String, Object?> m = asMap(raw) ?? const <String, Object?>{};
      final List<Map<String, Object?>> eds = raw is List
          ? <Map<String, Object?>>[for (final Object? x in raw) if (asMap(x) != null) asMap(x)!]
          : readMapList(m, 'editions');
      String latestId = readString(m, 'latest');
      if (latestId.isEmpty && eds.isNotEmpty) {
        latestId = readString(eds.first, 'id');
      }
      if (!mounted) return;
      setState(() {
        _editions = eds;
        if (latestId.contains('@')) {
          _selectedDate = latestId.split('@').first;
        }
      });
      await _loadEdition(latestId.isEmpty ? 'latest' : latestId);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loadingEdition = false;
        _error = 'No se pudieron cargar las ediciones: $e';
      });
    }
  }

  Future<void> _loadEdition(String id) async {
    final DesktopApi? api = _api;
    if (api == null) return;
    setState(() {
      _loadingEdition = true;
      _error = null;
      _selectedEditionId = id;
    });
    try {
      final Map<String, Object?> ed = await api.getNewsEdition(id);
      if (!mounted) return;
      final Map<String, Object?> edMeta = asMap(ed['edition']) ?? ed;
      final String resolvedId = readString(edMeta, 'id', readString(ed, 'id', id));
      setState(() {
        _edition = ed;
        _selectedEditionId = resolvedId;
        if (resolvedId.contains('@')) _selectedDate = resolvedId.split('@').first;
        _loadingEdition = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loadingEdition = false;
        _error = 'Sin edición disponible para $id ($e)';
      });
    }
  }

  Future<void> _loadSaved() async {
    final DesktopApi? api = _api;
    if (api == null) return;
    setState(() {
      _view = _ReaderView.saved;
      _loadingSaved = true;
    });
    try {
      final Object? raw = await api.getNewsSaved();
      final List<Map<String, Object?>> list = raw is List
          ? <Map<String, Object?>>[for (final Object? x in raw) if (asMap(x) != null) asMap(x)!]
          : readMapList(asMap(raw) ?? const <String, Object?>{}, 'stories');
      if (mounted) {
        setState(() {
          _savedStories = list;
          _loadingSaved = false;
        });
      }
    } catch (e) {
      if (mounted) setState(() => _loadingSaved = false);
      _setNotice('No se pudieron cargar guardados: $e', error: true);
    }
  }

  Future<void> _loadGlobalNotes([String query = '']) async {
    final DesktopApi? api = _api;
    if (api == null) return;
    setState(() {
      _view = _ReaderView.notes;
      _loadingNotes = true;
    });
    try {
      final Object? raw = await api.getNewsNotes(query: query.trim().isEmpty ? null : query.trim());
      final List<Map<String, Object?>> list = raw is List
          ? <Map<String, Object?>>[for (final Object? x in raw) if (asMap(x) != null) asMap(x)!]
          : readMapList(asMap(raw) ?? const <String, Object?>{}, 'notes');
      if (mounted) {
        setState(() {
          _globalNotes = list;
          _loadingNotes = false;
        });
      }
    } catch (e) {
      if (mounted) setState(() => _loadingNotes = false);
      _setNotice('No se pudieron cargar notas: $e', error: true);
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
    final List<Map<String, Object?>> stories = readMapList(_edition ?? const <String, Object?>{}, 'stories');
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
      setState(() => _storyTab = 3);
    } else {
      _setNotice('Esta nota no está asociada a una noticia específica.', error: true);
    }
  }

  Future<void> _toggleSaveStory(Map<String, Object?> story) async {
    final DesktopApi? api = _api;
    final int id = readInt(story, 'id');
    if (api == null || id <= 0) return;
    final Map<String, Object?> meta = asMap(story['meta']) ?? <String, Object?>{};
    final Map<String, Object?> counts = asMap(story['counts']) ?? <String, Object?>{};
    final bool currentlySaved = story['saved'] == true || meta['saved'] == true || counts['saved'] == true;
    final bool next = !currentlySaved;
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
      _setNotice('No se pudo guardar historia: $e', error: true);
    }
  }

  void _openStoryPanel(Map<String, Object?> story) {
    _chatPollTimer?.cancel();
    _chatPollTimer = null;
    final int id = readInt(story, 'id');
    setState(() {
      _openStory = story;
      _storyTab = 0;
      _chatMessages = const <Map<String, Object?>>[];
      _storyNotes = const <Map<String, Object?>>[];
      _editingNoteId = null;
      _confirmDeleteNoteId = null;
    });
    if (id > 0) {
      unawaited(_loadStoryChat(id));
      unawaited(_loadStoryNotes(id));
      _prefetchStorySources(story);
    }
  }

  void _prefetchStorySources(Map<String, Object?> story) {
    final DesktopApi? api = _api;
    if (api == null) return;
    final List<Map<String, Object?>> srcs = readMapList(story, 'sources');
    for (final Map<String, Object?> s in srcs) {
      final int sid = readInt(s, 'id', readInt(s, 'sourceId'));
      if (sid > 0 && !_sourcesCache.containsKey(sid)) {
        unawaited(api.getNewsSource('$sid').then((Map<String, Object?> full) {
          if (mounted) setState(() => _sourcesCache[sid] = full);
        }, onError: (Object _) {}));
      }
    }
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
        _sourcesCache[sourceId] = merged;
        if (!running) _translatingSourceId = null;
      });
      if (running) {
        _startTranslatePolling(sourceId);
      }
    } catch (e) {
      if (mounted) setState(() => _translatingSourceId = null);
      _setNotice('Error al traducir fuente: $e', error: true);
    }
  }

  Future<void> _loadStoryChat(int storyId) async {
    final DesktopApi? api = _api;
    if (api == null) return;
    try {
      final Map<String, Object?> res = await api.getNewsChat(storyId: '$storyId', editionId: _selectedEditionId);
      if (!mounted) return;
      final List<Map<String, Object?>> msgs = readMapList(res, 'messages');
      setState(() => _chatMessages = msgs);
      _syncChatPolling(storyId, msgs);
    } catch (_) {}
  }

  Future<void> _sendChat([String? preset]) async {
    final DesktopApi? api = _api;
    final Map<String, Object?>? story = _openStory;
    final int storyId = story == null ? 0 : readInt(story, 'id');
    final String msg = (preset ?? _chatCtrl.text).trim();
    if (api == null || storyId <= 0 || msg.isEmpty || _sendingChat) return;

    // `/nota <texto>` shortcut saves a note directly!
    if (msg.startsWith('/nota ')) {
      final String noteBody = msg.substring(6).trim();
      if (noteBody.isNotEmpty) {
        _chatCtrl.clear();
        try {
          await api.postNewsNotes(<String, Object?>{'action': 'add', 'storyId': storyId, 'text': noteBody});
          await _loadStoryNotes(storyId);
          if (mounted) {
            setState(() => _storyTab = 3);
            _setNotice('Nota guardada desde /nota.');
          }
        } catch (e) {
          _setNotice('No se pudo guardar nota: $e', error: true);
        }
      }
      return;
    }

    _chatCtrl.clear();
    setState(() => _sendingChat = true);
    try {
      final Map<String, Object?> res = await api.postNewsChat(<String, Object?>{
        'storyId': storyId,
        'message': msg,
      });
      if (!mounted) return;
      final List<Map<String, Object?>> msgs = readMapList(res, 'messages');
      setState(() {
        if (msgs.isNotEmpty) _chatMessages = msgs;
        _sendingChat = false;
      });
      if (msgs.isNotEmpty) {
        _syncChatPolling(storyId, msgs);
      }
    } catch (e) {
      if (mounted) setState(() => _sendingChat = false);
      _setNotice('Error enviando mensaje al chat: $e', error: true);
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
      final int storyId = readInt(_openStory ?? const <String, Object?>{}, 'id');
      if (storyId > 0) unawaited(_loadStoryNotes(storyId));
    } catch (_) {}
  }

  Future<void> _loadStoryNotes(int storyId) async {
    final DesktopApi? api = _api;
    if (api == null) return;
    try {
      final Object? raw = await api.getNewsNotes(storyId: '$storyId');
      final List<Map<String, Object?>> list = raw is List
          ? <Map<String, Object?>>[for (final Object? x in raw) if (asMap(x) != null) asMap(x)!]
          : readMapList(asMap(raw) ?? const <String, Object?>{}, 'notes');
      if (mounted) setState(() => _storyNotes = list);
    } catch (_) {}
  }

  Future<void> _submitNote() async {
    final DesktopApi? api = _api;
    final int storyId = readInt(_openStory ?? const <String, Object?>{}, 'id');
    final String text = _noteCtrl.text.trim();
    if (api == null || storyId <= 0 || text.isEmpty || _savingNote) return;
    setState(() => _savingNote = true);
    try {
      if (_editingNoteId != null) {
        await api.postNewsNotes(<String, Object?>{'action': 'update', 'noteId': _editingNoteId, 'text': text});
      } else {
        await api.postNewsNotes(<String, Object?>{'action': 'add', 'storyId': storyId, 'text': text});
      }
      _noteCtrl.clear();
      if (mounted) {
        setState(() {
          _editingNoteId = null;
          _savingNote = false;
        });
      }
      await _loadStoryNotes(storyId);
      _setNotice('Nota guardada.');
    } catch (e) {
      if (mounted) setState(() => _savingNote = false);
      _setNotice('No se pudo guardar nota: $e', error: true);
    }
  }

  Future<void> _deleteNote(int noteId) async {
    final DesktopApi? api = _api;
    if (api == null) return;
    if (_confirmDeleteNoteId != noteId) {
      setState(() => _confirmDeleteNoteId = noteId);
      return;
    }
    setState(() => _confirmDeleteNoteId = null);
    try {
      await api.postNewsNotes(<String, Object?>{'action': 'delete', 'noteId': noteId});
      final int storyId = readInt(_openStory ?? const <String, Object?>{}, 'id');
      if (storyId > 0) await _loadStoryNotes(storyId);
      if (_view == _ReaderView.notes) await _loadGlobalNotes(_globalNotesQueryCtrl.text);
      _setNotice('Nota eliminada.');
    } catch (e) {
      _setNotice('No se pudo eliminar nota: $e', error: true);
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
    final String iso =
        '${picked.year.toString().padLeft(4, '0')}-${picked.month.toString().padLeft(2, '0')}-${picked.day.toString().padLeft(2, '0')}';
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

  @override
  Widget build(BuildContext context) {
    final DesktopPalette pal = DesktopPalette.of(context);

    return Container(
      key: const ValueKey<String>('desktop-news-reader-pane'),
      color: pal.bg,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          _buildHeader(pal),
          if (_view == _ReaderView.edition) _buildDayAndSlotsBar(pal),
          if (_statusMsg != null)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
              color: (_statusIsError ? pal.err : pal.brand).withValues(alpha: 0.14),
              child: Row(
                children: <Widget>[
                  Expanded(
                    child: Text(
                      _statusMsg!,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 11.5, color: _statusIsError ? pal.err : pal.text),
                    ),
                  ),
                  InkWell(
                    onTap: () => setState(() => _statusMsg = null),
                    child: Icon(Icons.close_rounded, size: 14, color: pal.dim),
                  ),
                ],
              ),
            ),
          Expanded(
            child: LayoutBuilder(
              builder: (BuildContext _, BoxConstraints constraints) {
                final bool narrow = constraints.maxWidth < 760;
                if (narrow && _openStory != null) {
                  return _buildStorySidePanel(pal, _openStory!, compactBack: true);
                }
                return Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    Expanded(
                      flex: _openStory != null ? 46 : 100,
                      child: switch (_view) {
                        _ReaderView.edition => _buildEditionList(pal),
                        _ReaderView.saved => _buildSavedView(pal),
                        _ReaderView.notes => _buildGlobalNotesView(pal),
                      },
                    ),
                    if (_openStory != null) ...<Widget>[
                      Container(width: 1, color: pal.line),
                      Expanded(flex: 54, child: _buildStorySidePanel(pal, _openStory!)),
                    ],
                  ],
                );
              },
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildHeader(DesktopPalette pal) {
    return Container(
      height: 44,
      padding: const EdgeInsets.symmetric(horizontal: 10),
      decoration: BoxDecoration(
        color: pal.bar,
        border: Border(bottom: BorderSide(color: pal.line)),
      ),
      child: Row(
        children: <Widget>[
          Expanded(
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  InkWell(
                    key: const ValueKey<String>('news-close-btn'),
                    onTap: widget.onClose,
                    borderRadius: BorderRadius.circular(7),
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
                      decoration: BoxDecoration(
                        color: pal.panel,
                        borderRadius: BorderRadius.circular(7),
                        border: Border.all(color: pal.line),
                      ),
                      child: Text(
                        '← Volver',
                        style: TextStyle(fontFamily: Orbita.sans, fontSize: 11.5, fontWeight: FontWeight.w600, color: pal.text),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  _headerChip(
                    pal,
                    key: const ValueKey<String>('news-view-edition'),
                    label: 'Resúmenes',
                    active: _view == _ReaderView.edition,
                    onTap: () => setState(() => _view = _ReaderView.edition),
                  ),
                  _headerChip(
                    pal,
                    key: const ValueKey<String>('news-view-saved'),
                    label: 'Guardados',
                    active: _view == _ReaderView.saved,
                    onTap: () => unawaited(_loadSaved()),
                  ),
                  _headerChip(
                    pal,
                    key: const ValueKey<String>('news-view-notes'),
                    label: 'Mis notas',
                    active: _view == _ReaderView.notes,
                    onTap: () => unawaited(_loadGlobalNotes()),
                  ),
                  const SizedBox(width: 8),
                  FilledButton.tonalIcon(
                    key: const ValueKey<String>('news-toggle-terminal-btn'),
                    onPressed: widget.onToggleTerminalSplit,
                    icon: Icon(widget.showTerminalSplit ? Icons.fullscreen_rounded : Icons.vertical_split_rounded, size: 14),
                    label: Text(widget.showTerminalSplit ? 'Solo lector' : 'Ver terminal', style: const TextStyle(fontSize: 11)),
                  ),
                  const SizedBox(width: 6),
                  OutlinedButton(
                    key: const ValueKey<String>('news-font-minus'),
                    onPressed: () => setState(() => _fontSize = (_fontSize - 1).clamp(11.0, 22.0)),
                    style: OutlinedButton.styleFrom(minimumSize: const Size(32, 28), padding: const EdgeInsets.symmetric(horizontal: 7)),
                    child: const Text('A−', style: TextStyle(fontFamily: Orbita.mono, fontSize: 11)),
                  ),
                  const SizedBox(width: 4),
                  OutlinedButton(
                    key: const ValueKey<String>('news-font-plus'),
                    onPressed: () => setState(() => _fontSize = (_fontSize + 1).clamp(11.0, 22.0)),
                    style: OutlinedButton.styleFrom(minimumSize: const Size(32, 28), padding: const EdgeInsets.symmetric(horizontal: 7)),
                    child: const Text('A+', style: TextStyle(fontFamily: Orbita.mono, fontSize: 11)),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _headerChip(
    DesktopPalette pal, {
    required Key key,
    required String label,
    required bool active,
    required VoidCallback onTap,
  }) {
    return Padding(
      padding: const EdgeInsets.only(right: 6),
      child: InkWell(
        key: key,
        onTap: onTap,
        borderRadius: BorderRadius.circular(7),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
          decoration: BoxDecoration(
            color: active ? pal.brand : pal.panel,
            borderRadius: BorderRadius.circular(7),
            border: Border.all(color: active ? pal.brand : pal.line),
          ),
          child: Text(
            label,
            style: TextStyle(
              fontFamily: Orbita.sans,
              fontSize: 11.5,
              fontWeight: active ? FontWeight.w700 : FontWeight.w500,
              color: active ? pal.onBrand : pal.dim,
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildDayAndSlotsBar(DesktopPalette pal) {
    final Set<String> availableIds = <String>{for (final Map<String, Object?> e in _editions) readString(e, 'id')};
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: pal.panel,
        border: Border(bottom: BorderSide(color: pal.line)),
      ),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(
          children: <Widget>[
            IconButton(
              key: const ValueKey<String>('news-prev-day'),
              tooltip: 'Día anterior',
              icon: const Icon(Icons.chevron_left_rounded, size: 18),
              onPressed: () {
                final String next = _shiftDate(_selectedDate, -1);
                setState(() => _selectedDate = next);
                unawaited(_loadFirstSlotForDate(next));
              },
            ),
            OutlinedButton.icon(
              key: const ValueKey<String>('news-calendar-btn'),
              onPressed: () => unawaited(_pickCalendarDate()),
              icon: const Icon(Icons.calendar_today_rounded, size: 13),
              label: Text(_selectedDate, style: const TextStyle(fontFamily: Orbita.mono, fontSize: 11.5)),
            ),
            IconButton(
              key: const ValueKey<String>('news-next-day'),
              tooltip: 'Día siguiente',
              icon: const Icon(Icons.chevron_right_rounded, size: 18),
              onPressed: () {
                final String next = _shiftDate(_selectedDate, 1);
                setState(() => _selectedDate = next);
                unawaited(_loadFirstSlotForDate(next));
              },
            ),
            const SizedBox(width: 10),
            for (final String slot in _slots)
              Builder(builder: (BuildContext _) {
                final String id = '$_selectedDate@$slot';
                final bool selected = _selectedEditionId == id;
                final bool exists = availableIds.isEmpty || availableIds.contains(id);
                return Padding(
                  padding: const EdgeInsets.only(right: 6),
                  child: ChoiceChip(
                    key: ValueKey<String>('news-slot-$slot'),
                    label: Text(slot, style: const TextStyle(fontFamily: Orbita.mono, fontSize: 11.5)),
                    selected: selected,
                    onSelected: exists ? (_) => unawaited(_loadEdition(id)) : null,
                  ),
                );
              }),
          ],
        ),
      ),
    );
  }

  Widget _buildEditionList(DesktopPalette pal) {
    if (_loadingEdition) {
      return Center(child: Text('Cargando edición…', style: TextStyle(fontFamily: Orbita.mono, fontSize: 12, color: pal.dim)));
    }
    if (_error != null && _edition == null) {
      return Center(child: Text(_error!, style: TextStyle(color: pal.dim, fontSize: 12.5)));
    }
    final Map<String, Object?> ed = _edition ?? const <String, Object?>{};
    final Map<String, Object?> edMeta = asMap(ed['edition']) ?? ed;
    final List<Map<String, Object?>> stories = readMapList(ed, 'stories');
    final Map<String, Object?> prov =
        asMap(ed['provenance']) ?? asMap(ed['meta']) ?? edMeta;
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
    final List<Object?> edNotes =
        edMeta['notes'] is List ? edMeta['notes']! as List<Object?> : const <Object?>[];

    return ListView(
      padding: const EdgeInsets.all(14),
      children: <Widget>[
        // Provenance strip + collapsible details
        Container(
          key: const ValueKey<String>('news-provenance-strip'),
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          decoration: BoxDecoration(
            color: pal.panel2,
            borderRadius: BorderRadius.circular(9),
            border: Border.all(color: pal.line),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              InkWell(
                onTap: () => setState(() => _provenanceExpanded = !_provenanceExpanded),
                child: Row(
                  children: <Widget>[
                    Icon(Icons.verified_outlined, size: 14, color: pal.brand),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        '${stories.length} historias${sourcesCount > 0 ? ' · $sourcesCount fuentes' : ''}${models.isNotEmpty ? ' · $models' : ''}${duration.isNotEmpty ? ' · $duration' : ''}',
                        style: TextStyle(fontFamily: Orbita.mono, fontSize: 11, color: pal.dim),
                      ),
                    ),
                    Icon(
                      _provenanceExpanded ? Icons.expand_less_rounded : Icons.expand_more_rounded,
                      size: 16,
                      color: pal.faint,
                    ),
                  ],
                ),
              ),
              if (_provenanceExpanded) ...<Widget>[
                const SizedBox(height: 6),
                Text(
                  'Edición: ${_selectedEditionId ?? 'latest'} · Modelos: ${models.isEmpty ? 'automático' : models}',
                  style: TextStyle(fontFamily: Orbita.mono, fontSize: 10.5, color: pal.faint),
                ),
                for (final Object? note in edNotes.take(4))
                  Padding(
                    padding: const EdgeInsets.only(top: 3),
                    child: Text('• $note', style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: pal.waiting)),
                  ),
              ],
            ],
          ),
        ),
        const SizedBox(height: 12),
        if (stories.isEmpty)
          Padding(
            padding: const EdgeInsets.all(24),
            child: Center(child: Text('No hay historias en esta edición.', style: TextStyle(color: pal.faint))),
          )
        else
          for (final Map<String, Object?> st in stories) _buildStoryCard(pal, st),
      ],
    );
  }

  Widget _buildStoryCard(DesktopPalette pal, Map<String, Object?> story) {
    final int id = readInt(story, 'id');
    final String title = readString(story, 'headline', readString(story, 'title', 'Historia #$id'));
    final String summary = readString(story, 'summary', readString(story, 'lead'));
    final String topic = readString(story, 'topic', readString(story, 'category'));
    final Map<String, Object?> meta = asMap(story['meta']) ?? const <String, Object?>{};
    final Map<String, Object?> counts = asMap(story['counts']) ?? const <String, Object?>{};
    final bool saved = story['saved'] == true || meta['saved'] == true || counts['saved'] == true;
    final bool selected = _openStory != null && readInt(_openStory!, 'id') == id;

    return Container(
      key: ValueKey<String>('news-story-card-$id'),
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: selected ? pal.brand.withValues(alpha: 0.10) : pal.panel2,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: selected ? pal.brand : pal.line),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          if (topic.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(bottom: 4),
              child: Text(topic.toUpperCase(), style: TextStyle(fontFamily: Orbita.mono, fontSize: 9.5, fontWeight: FontWeight.w700, color: pal.brand)),
            ),
          Text(
            title,
            style: TextStyle(fontFamily: Orbita.sans, fontSize: _fontSize + 1, fontWeight: FontWeight.w700, color: pal.text),
          ),
          if (summary.isNotEmpty) ...<Widget>[
            const SizedBox(height: 6),
            Text(
              summary,
              maxLines: 3,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: _fontSize - 1, height: 1.45, color: pal.dim),
            ),
          ],
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            children: <Widget>[
              FilledButton(
                key: ValueKey<String>('news-open-story-$id'),
                onPressed: () => _openStoryPanel(story),
                child: const Text('Abrir'),
              ),
              OutlinedButton.icon(
                key: ValueKey<String>('news-save-story-$id'),
                onPressed: () => unawaited(_toggleSaveStory(story)),
                icon: Icon(saved ? Icons.bookmark_rounded : Icons.bookmark_border_rounded, size: 15),
                label: Text(saved ? 'Guardado' : 'Guardar'),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildSavedView(DesktopPalette pal) {
    if (_loadingSaved) {
      return Center(child: Text('Cargando guardados…', style: TextStyle(fontFamily: Orbita.mono, fontSize: 12, color: pal.dim)));
    }
    return ListView(
      key: const ValueKey<String>('news-saved-list'),
      padding: const EdgeInsets.all(14),
      children: <Widget>[
        Text('Historias guardadas (${_savedStories.length})', style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700, color: pal.text)),
        const SizedBox(height: 10),
        if (_savedStories.isEmpty)
          Text('Todavía no tienes historias guardadas.', style: TextStyle(color: pal.faint))
        else
          for (final Map<String, Object?> st in _savedStories) _buildStoryCard(pal, st),
      ],
    );
  }

  Widget _buildGlobalNotesView(DesktopPalette pal) {
    return Column(
      key: const ValueKey<String>('news-global-notes'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.all(14),
          child: Row(
            children: <Widget>[
              Expanded(
                child: TextField(
                  key: const ValueKey<String>('news-global-notes-search'),
                  controller: _globalNotesQueryCtrl,
                  decoration: const InputDecoration(
                    hintText: 'Buscar en todas tus notas…',
                    prefixIcon: Icon(Icons.search_rounded, size: 16),
                    isDense: true,
                  ),
                  onSubmitted: (String q) => unawaited(_loadGlobalNotes(q)),
                ),
              ),
              const SizedBox(width: 8),
              FilledButton(
                onPressed: () => unawaited(_loadGlobalNotes(_globalNotesQueryCtrl.text)),
                child: const Text('Buscar'),
              ),
            ],
          ),
        ),
        Expanded(
          child: _loadingNotes
              ? Center(child: Text('Buscando notas…', style: TextStyle(fontFamily: Orbita.mono, fontSize: 12, color: pal.dim)))
              : _globalNotes.isEmpty
                  ? Center(child: Text('No se encontraron notas.', style: TextStyle(color: pal.faint)))
                  : ListView.separated(
                      padding: const EdgeInsets.fromLTRB(14, 0, 14, 14),
                      itemCount: _globalNotes.length,
                      separatorBuilder: (_, _) => const SizedBox(height: 8),
                      itemBuilder: (BuildContext _, int i) {
                        final Map<String, Object?> n = _globalNotes[i];
                        final int noteId = readInt(n, 'id');
                        final int storyId = readInt(n, 'storyId');
                        final String editionId = readString(n, 'editionId');
                        final bool confirmDel = _confirmDeleteNoteId == noteId;
                        return Container(
                          padding: const EdgeInsets.all(10),
                          decoration: BoxDecoration(
                            color: pal.panel2,
                            borderRadius: BorderRadius.circular(9),
                            border: Border.all(color: pal.line),
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: <Widget>[
                              if (readString(n, 'storyTitle', readString(n, 'headline')).isNotEmpty)
                                Padding(
                                  padding: const EdgeInsets.only(bottom: 4),
                                  child: Text(
                                    readString(n, 'storyTitle', readString(n, 'headline')),
                                    style: TextStyle(fontFamily: Orbita.mono, fontSize: 10.5, fontWeight: FontWeight.w700, color: pal.brand),
                                  ),
                                ),
                              Text(readString(n, 'text'), style: TextStyle(fontSize: _fontSize - 1, color: pal.text)),
                              const SizedBox(height: 6),
                              Wrap(
                                spacing: 8,
                                runSpacing: 4,
                                crossAxisAlignment: WrapCrossAlignment.center,
                                children: <Widget>[
                                  if (storyId > 0 || editionId.isNotEmpty)
                                    OutlinedButton.icon(
                                      key: ValueKey<String>('news-note-goto-$noteId'),
                                      onPressed: () => unawaited(_jumpToNoteStory(n)),
                                      style: OutlinedButton.styleFrom(
                                        visualDensity: VisualDensity.compact,
                                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                                      ),
                                      icon: const Icon(Icons.open_in_new_rounded, size: 13),
                                      label: const Text('Ir a la noticia', style: TextStyle(fontSize: 11)),
                                    ),
                                  TextButton.icon(
                                    key: ValueKey<String>('news-global-note-del-$noteId'),
                                    onPressed: () => unawaited(_deleteNote(noteId)),
                                    style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                                    icon: Icon(Icons.delete_outline_rounded, size: 14, color: confirmDel ? pal.err : pal.dim),
                                    label: Text(
                                      confirmDel ? 'Confirmar borrar' : 'Borrar',
                                      style: TextStyle(fontSize: 11, color: confirmDel ? pal.err : pal.dim),
                                    ),
                                  ),
                                ],
                              ),
                            ],
                          ),
                        );
                      },
                    ),
        ),
      ],
    );
  }

  // --------------------------------------------------------------------------
  // 4-Tab Story Side Panel: Resumen IA | Fuentes | Chat | Notas
  // --------------------------------------------------------------------------

  Widget _buildStorySidePanel(DesktopPalette pal, Map<String, Object?> story, {bool compactBack = false}) {
    const List<String> tabNames = <String>['Resumen IA', 'Fuentes', 'Chat', 'Notas'];
    return Container(
      key: const ValueKey<String>('news-story-panel'),
      color: pal.panel,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.fromLTRB(10, 8, 6, 8),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                if (compactBack) ...<Widget>[
                  TextButton.icon(
                    onPressed: () => setState(() => _openStory = null),
                    style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                    icon: const Icon(Icons.arrow_back_rounded, size: 15),
                    label: const Text('Lista', style: TextStyle(fontSize: 11)),
                  ),
                  const SizedBox(width: 4),
                ],
                Expanded(
                  child: Wrap(
                    spacing: 5,
                    runSpacing: 5,
                    children: <Widget>[
                      for (int i = 0; i < tabNames.length; i++)
                        ChoiceChip(
                          key: ValueKey<String>('news-story-tab-$i'),
                          visualDensity: VisualDensity.compact,
                          label: Text(tabNames[i], style: const TextStyle(fontSize: 11)),
                          selected: _storyTab == i,
                          onSelected: (_) => setState(() => _storyTab = i),
                        ),
                    ],
                  ),
                ),
                IconButton(
                  onPressed: () {
                    _chatPollTimer?.cancel();
                    _chatPollTimer = null;
                    setState(() => _openStory = null);
                  },
                  icon: Icon(Icons.close_rounded, size: 17, color: pal.dim),
                ),
              ],
            ),
          ),
          Divider(height: 1, color: pal.line),
          Expanded(
            child: switch (_storyTab) {
              0 => _buildTabSummary(pal, story),
              1 => _buildTabSources(pal, story),
              2 => _buildTabChat(pal),
              _ => _buildTabNotes(pal),
            },
          ),
        ],
      ),
    );
  }

  Widget _buildTabSummary(DesktopPalette pal, Map<String, Object?> story) {
    final String headline = readString(story, 'headline', readString(story, 'title'));
    final String summary = readString(story, 'summary');
    final String body = readString(story, 'body', readString(story, 'analysis'));
    final List<Object?> facts = story['facts'] is List
        ? story['facts']! as List<Object?>
        : (story['opportunities'] is List ? story['opportunities']! as List<Object?> : const <Object?>[]);
    final String opportunity = story['opportunity'] is String
        ? (story['opportunity']! as String).trim()
        : (asMap(story['opportunity']) != null
            ? readString(asMap(story['opportunity'])!, 'text', readString(asMap(story['opportunity'])!, 'summary'))
            : '');

    return ListView(
      key: const ValueKey<String>('news-tab-summary'),
      padding: const EdgeInsets.all(14),
      children: <Widget>[
        SelectableText(
          headline,
          style: TextStyle(fontFamily: Orbita.sans, fontSize: _fontSize + 3, fontWeight: FontWeight.w700, color: pal.text),
        ),
        if (summary.isNotEmpty) ...<Widget>[
          const SizedBox(height: 10),
          SelectableText(summary, style: TextStyle(fontSize: _fontSize, height: 1.55, color: pal.text)),
        ],
        if (body.isNotEmpty) ...<Widget>[
          const SizedBox(height: 12),
          SelectableText(body, style: TextStyle(fontSize: _fontSize - 0.5, height: 1.6, color: pal.dim)),
        ],
        if (opportunity.isNotEmpty) ...<Widget>[
          const SizedBox(height: 14),
          Text('Oportunidad', style: TextStyle(fontFamily: Orbita.mono, fontSize: 11, fontWeight: FontWeight.w700, color: pal.done)),
          const SizedBox(height: 6),
          SelectableText(opportunity, style: TextStyle(fontSize: _fontSize - 0.5, height: 1.5, color: pal.text)),
        ],
        if (facts.isNotEmpty) ...<Widget>[
          const SizedBox(height: 14),
          Text('Hechos clave / Oportunidades', style: TextStyle(fontFamily: Orbita.mono, fontSize: 11, fontWeight: FontWeight.w700, color: pal.brand)),
          const SizedBox(height: 6),
          for (final Object? f in facts)
            Padding(
              padding: const EdgeInsets.only(bottom: 5),
              child: Text('• $f', style: TextStyle(fontSize: _fontSize - 1, height: 1.45, color: pal.text)),
            ),
        ],
      ],
    );
  }

  Widget _buildTabSources(DesktopPalette pal, Map<String, Object?> story) {
    final List<Map<String, Object?>> sources = readMapList(story, 'sources');
    if (sources.isEmpty) {
      return Center(child: Text('Sin fuentes capturadas para esta historia.', style: TextStyle(color: pal.faint)));
    }
    return ListView.separated(
      key: const ValueKey<String>('news-tab-sources'),
      padding: const EdgeInsets.all(14),
      itemCount: sources.length,
      separatorBuilder: (_, _) => const SizedBox(height: 12),
      itemBuilder: (BuildContext _, int i) {
        final Map<String, Object?> src = sources[i];
        final int sid = readInt(src, 'id', readInt(src, 'sourceId'));
        final Map<String, Object?> full = _sourcesCache[sid] ?? src;
        final String title = readString(full, 'title', readString(src, 'title', 'Fuente #$sid'));
        final String url = readString(full, 'url', readString(src, 'url'));
        final bool translatedView = _showTranslatedSource.contains(sid);
        final Map<String, Object?> capture = asMap(full['capture']) ?? const <String, Object?>{};
        final Map<String, Object?> trans = asMap(full['translation']) ?? const <String, Object?>{};
        final String translatedText = full['translation'] is String
            ? full['translation']! as String
            : readString(trans, 'text', readString(full, 'translated'));
        final List<Object?> transBlocks =
            trans['blocks'] is List ? trans['blocks']! as List<Object?> : const <Object?>[];
        final List<Object?> blocks = capture['blocks'] is List
            ? capture['blocks']! as List<Object?>
            : (full['blocks'] is List ? full['blocks']! as List<Object?> : const <Object?>[]);
        final String rawBody = readString(full, 'text', readString(full, 'content', readString(capture, 'text')));

        return Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: pal.panel2,
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: pal.line),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Row(
                children: <Widget>[
                  Expanded(
                    child: Text(title, style: TextStyle(fontSize: _fontSize, fontWeight: FontWeight.w700, color: pal.text)),
                  ),
                  if (url.isNotEmpty)
                    IconButton(
                      tooltip: 'Abrir enlace externo',
                      icon: Icon(Icons.open_in_new_rounded, size: 15, color: pal.dim),
                      onPressed: () => unawaited(DesktopAudio.openExternal(url)),
                    ),
                ],
              ),
              const SizedBox(height: 6),
              Wrap(
                spacing: 6,
                children: <Widget>[
                  ChoiceChip(
                    label: const Text('Original', style: TextStyle(fontSize: 11)),
                    selected: !translatedView,
                    onSelected: (_) => setState(() => _showTranslatedSource.remove(sid)),
                  ),
                  ChoiceChip(
                    key: ValueKey<String>('news-translate-src-$sid'),
                    label: Text(_translatingSourceId == sid ? 'Traduciendo…' : 'Traducción IA (ES)', style: const TextStyle(fontSize: 11)),
                    selected: translatedView,
                    onSelected: (_) {
                      if (translatedText.isEmpty && transBlocks.isEmpty) {
                        unawaited(_translateSource(sid));
                      } else {
                        setState(() => _showTranslatedSource.add(sid));
                      }
                    },
                  ),
                ],
              ),
              const SizedBox(height: 8),
              if (translatedView) ...<Widget>[
                if (transBlocks.isNotEmpty) ...<Widget>[
                  for (final Object? b in transBlocks)
                    if (b is Map ? readString(b.cast<String, Object?>(), 'text').isNotEmpty : '$b'.isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 6),
                        child: SelectableText(
                          b is Map ? readString(b.cast<String, Object?>(), 'text') : '$b',
                          style: TextStyle(fontSize: _fontSize - 1, height: 1.5, color: pal.text),
                        ),
                      ),
                ] else
                  SelectableText(
                    translatedText.isNotEmpty
                        ? translatedText
                        : (readString(trans, 'state', readString(trans, 'status')) == 'error'
                            ? readString(trans, 'error', 'Error al traducir la fuente.')
                            : 'Traducción en curso…'),
                    style: TextStyle(
                      fontSize: _fontSize - 1,
                      height: 1.5,
                      color: readString(trans, 'state', readString(trans, 'status')) == 'error' ? pal.err : pal.text,
                    ),
                  ),
              ] else if (blocks.isNotEmpty) ...<Widget>[
                for (final Object? b in blocks)
                  if (b is Map
                      ? readString(b.cast<String, Object?>(), 'text', readString(b.cast<String, Object?>(), 'alt')).isNotEmpty
                      : '$b'.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 6),
                      child: SelectableText(
                        b is Map
                            ? readString(
                                b.cast<String, Object?>(),
                                'text',
                                readString(b.cast<String, Object?>(), 'alt').isNotEmpty
                                    ? '[Imagen: ${readString(b.cast<String, Object?>(), 'alt')}]'
                                    : '',
                              )
                            : '$b',
                        style: TextStyle(fontSize: _fontSize - 1, height: 1.5, color: pal.dim),
                      ),
                    ),
              ] else
                SelectableText(
                  rawBody.isNotEmpty ? rawBody : 'Contenido offline capturado disponible.',
                  style: TextStyle(fontSize: _fontSize - 1, height: 1.5, color: pal.dim),
                ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildTabChat(DesktopPalette pal) {
    const List<String> chips = <String>[
      '¿Por qué importa esto hoy?',
      'Dame 3 oportunidades accionables',
      '¿Qué riesgos o sesgos tiene?',
    ];

    return Column(
      key: const ValueKey<String>('news-tab-chat'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 10, 12, 6),
          child: Wrap(
            spacing: 6,
            runSpacing: 6,
            children: <Widget>[
              for (final String c in chips)
                ActionChip(
                  label: Text(c, style: const TextStyle(fontSize: 11)),
                  onPressed: _sendingChat ? null : () => unawaited(_sendChat(c)),
                ),
            ],
          ),
        ),
        Expanded(
          child: _chatMessages.isEmpty
              ? Center(
                  child: Text(
                    'Pregunta sobre esta historia o escribe `/nota …` para guardar una nota.',
                    style: TextStyle(fontSize: 12, color: pal.faint),
                  ),
                )
              : ListView.separated(
                  padding: const EdgeInsets.all(12),
                  itemCount: _chatMessages.length,
                  separatorBuilder: (_, _) => const SizedBox(height: 8),
                  itemBuilder: (BuildContext _, int i) {
                    final Map<String, Object?> m = _chatMessages[i];
                    final int chatId = readInt(m, 'id');
                    final bool isUser = readString(m, 'role') == 'user';
                    final String state = readString(m, 'state', readString(m, 'status')).toLowerCase();
                    final bool isPending = state == 'pending' || state == 'running';
                    final bool isError = state == 'error' || state == 'failed';
                    final String text = readString(m, 'content', readString(m, 'text', readString(m, 'message')));
                    final bool starred = m['starred'] == true || m['saved'] == true || m['noted'] == true;
                    return Container(
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: isUser
                            ? pal.brand.withValues(alpha: 0.14)
                            : (isError ? pal.err.withValues(alpha: 0.12) : pal.panel2),
                        borderRadius: BorderRadius.circular(9),
                        border: Border.all(
                          color: isUser
                              ? pal.brand.withValues(alpha: 0.45)
                              : (isError ? pal.err.withValues(alpha: 0.5) : pal.line),
                        ),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          Row(
                            children: <Widget>[
                              Text(
                                isUser ? 'Tú' : (isPending ? 'IA · pensando…' : 'IA'),
                                style: TextStyle(
                                  fontFamily: Orbita.mono,
                                  fontSize: 10,
                                  fontWeight: FontWeight.w700,
                                  color: isError ? pal.err : pal.brand,
                                ),
                              ),
                              const Spacer(),
                              if (chatId > 0 && !isPending)
                                InkWell(
                                  key: ValueKey<String>('news-chat-star-$chatId'),
                                  onTap: () => unawaited(_toggleStarChat(m)),
                                  child: Padding(
                                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                    child: Text(
                                      starred ? '★' : '☆',
                                      style: TextStyle(fontSize: 15, color: starred ? pal.waiting : pal.dim),
                                    ),
                                  ),
                                ),
                              if (text.isNotEmpty)
                                InkWell(
                                  onTap: () {
                                    unawaited(Clipboard.setData(ClipboardData(text: text)));
                                    _setNotice('Copiado al portapapeles.');
                                  },
                                  child: Padding(
                                    padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                                    child: Icon(Icons.copy_rounded, size: 13, color: pal.dim),
                                  ),
                                ),
                            ],
                          ),
                          const SizedBox(height: 4),
                          SelectableText(
                            isPending && text.isEmpty ? 'Consultando fuentes y preparando respuesta…' : text,
                            style: TextStyle(
                              fontSize: _fontSize - 1,
                              height: 1.45,
                              color: isPending && text.isEmpty ? pal.dim : (isError ? pal.err : pal.text),
                            ),
                          ),
                        ],
                      ),
                    );
                  },
                ),
        ),
        Padding(
          padding: const EdgeInsets.all(10),
          child: Row(
            children: <Widget>[
              Expanded(
                child: TextField(
                  key: const ValueKey<String>('news-chat-input'),
                  controller: _chatCtrl,
                  decoration: const InputDecoration(
                    hintText: 'Escribe tu pregunta o /nota …',
                    isDense: true,
                  ),
                  onSubmitted: (_) => unawaited(_sendChat()),
                ),
              ),
              const SizedBox(width: 8),
              FilledButton(
                key: const ValueKey<String>('news-chat-send'),
                onPressed: _sendingChat ? null : () => unawaited(_sendChat()),
                child: Text(_sendingChat ? '…' : 'Enviar'),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildTabNotes(DesktopPalette pal) {
    return Column(
      key: const ValueKey<String>('news-tab-notes'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.all(12),
          child: Row(
            children: <Widget>[
              Expanded(
                child: TextField(
                  key: const ValueKey<String>('news-note-input'),
                  controller: _noteCtrl,
                  decoration: InputDecoration(
                    hintText: _editingNoteId != null ? 'Editar nota…' : 'Agregar nota a esta historia…',
                    isDense: true,
                  ),
                  onSubmitted: (_) => unawaited(_submitNote()),
                ),
              ),
              if (_editingNoteId != null) ...<Widget>[
                const SizedBox(width: 6),
                TextButton(
                  onPressed: () {
                    _noteCtrl.clear();
                    setState(() => _editingNoteId = null);
                  },
                  child: const Text('Cancelar'),
                ),
              ],
              const SizedBox(width: 8),
              FilledButton(
                key: const ValueKey<String>('news-note-save'),
                onPressed: _savingNote ? null : () => unawaited(_submitNote()),
                child: Text(_editingNoteId != null ? 'Actualizar' : 'Guardar'),
              ),
            ],
          ),
        ),
        Expanded(
          child: _storyNotes.isEmpty
              ? Center(child: Text('Sin notas en esta historia.', style: TextStyle(color: pal.faint)))
              : ListView.separated(
                  padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
                  itemCount: _storyNotes.length,
                  separatorBuilder: (_, _) => const SizedBox(height: 8),
                  itemBuilder: (BuildContext _, int i) {
                    final Map<String, Object?> n = _storyNotes[i];
                    final int noteId = readInt(n, 'id');
                    final String text = readString(n, 'text');
                    return Container(
                      key: ValueKey<String>('news-note-row-$noteId'),
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: pal.panel2,
                        borderRadius: BorderRadius.circular(9),
                        border: Border.all(color: pal.line),
                      ),
                      child: Row(
                        children: <Widget>[
                          Expanded(child: Text(text, style: TextStyle(fontSize: _fontSize - 1, color: pal.text))),
                          IconButton(
                            icon: Icon(Icons.edit_outlined, size: 15, color: pal.dim),
                            onPressed: () => setState(() {
                              _editingNoteId = noteId;
                              _noteCtrl.text = text;
                            }),
                          ),
                          IconButton(
                            key: ValueKey<String>('news-note-del-$noteId'),
                            icon: Icon(
                              Icons.delete_outline_rounded,
                              size: 15,
                              color: _confirmDeleteNoteId == noteId ? pal.err : pal.dim,
                            ),
                            onPressed: () => unawaited(_deleteNote(noteId)),
                          ),
                        ],
                      ),
                    );
                  },
                ),
        ),
      ],
    );
  }
}
