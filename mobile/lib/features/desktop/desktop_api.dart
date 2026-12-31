import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../core/api/api_client.dart';
import '../../core/api/api_errors.dart';
import '../../core/models/json_read.dart';
import '../../core/models/usage_limits.dart';

// ============================================================================
// TYPED DTOs FOR DESKTOP API (Wave 1 + Wave 2)
// ============================================================================

@immutable
class OpenRouterCredits {
  const OpenRouterCredits({
    required this.connected,
    this.totalCredits = 0,
    this.totalUsage = 0,
    this.remaining = 0,
    this.updatedAt = 0,
    this.error = '',
  });

  final bool connected;
  final double totalCredits;
  final double totalUsage;
  final double remaining;
  final int updatedAt;
  final String error;

  factory OpenRouterCredits.fromJson(Map<String, Object?> m) => OpenRouterCredits(
        connected: m['connected'] == true,
        totalCredits: readDouble(m, 'total_credits'),
        totalUsage: readDouble(m, 'total_usage'),
        remaining: readDouble(m, 'remaining'),
        updatedAt: readInt(m, 'updated_at'),
        error: readString(m, 'error'),
      );
}

@immutable
class AnalyticsWeekData {
  const AnalyticsWeekData({
    required this.accounts,
    this.fetchedAtEpochSec = 0,
    this.limitsAgeSec = -1,
    this.limitsNextSec = 0,
    this.refreshing = false,
    this.limitsError = '',
    this.raw = const <String, Object?>{},
  });

  final List<UsageAccount> accounts;
  final int fetchedAtEpochSec;
  final int limitsAgeSec;
  final int limitsNextSec;
  final bool refreshing;
  final String limitsError;
  final Map<String, Object?> raw;
}

@immutable
class AccountEntry {
  const AccountEntry({
    required this.harness,
    required this.alias,
    this.identity = '',
    this.email = '',
    this.active = false,
    this.selectable = true,
    this.limits = const <(String, int)>[],
  });

  final String harness;
  final String alias;
  final String identity;
  final String email;
  final bool active;
  final bool selectable;
  final List<(String, int)> limits;
}

@immutable
class SshHostEntry {
  const SshHostEntry({
    required this.host,
    this.hostname = '',
    this.user = '',
    this.port = '',
    this.identityFile = '',
    this.live = false,
  });

  final String host;
  final String hostname;
  final String user;
  final String port;
  final String identityFile;
  final bool live;

  String get detail {
    if (user.isNotEmpty && hostname.isNotEmpty) return '$user@$hostname';
    if (hostname.isNotEmpty) return hostname;
    return '~/.ssh/config';
  }
}

@immutable
class SnippetItem {
  const SnippetItem({
    required this.id,
    required this.name,
    required this.body,
    this.tags = const <String>[],
    this.updatedAt = 0,
  });

  final String id;
  final String name;
  final String body;
  final List<String> tags;
  final int updatedAt;

  static SnippetItem? tryParse(Object? raw) {
    final Map<String, Object?>? m = asMap(raw);
    if (m == null) return null;
    final String id = readString(m, 'id');
    final String name = readString(m, 'name');
    final String body = readString(m, 'body');
    if (name.isEmpty && body.isEmpty) return null;
    final List<String> tags = <String>[
      if (m['tags'] is List)
        for (final Object? t in m['tags']! as List<Object?>)
          if (t is String && t.trim().isNotEmpty) t.trim(),
    ];
    return SnippetItem(
      id: id,
      name: name,
      body: body,
      tags: tags,
      updatedAt: readInt(m, 'updatedAt', readInt(m, 'updated_at')),
    );
  }
}

@immutable
class ModelOption {
  const ModelOption({
    required this.id,
    required this.label,
    this.provider = '',
    this.tier = '',
    this.efforts = const <String>[],
  });

  final String id;
  final String label;
  final String provider;
  final String tier;
  final List<String> efforts;
}

@immutable
class ChatSearchHit {
  const ChatSearchHit({
    required this.session,
    required this.pane,
    required this.role,
    required this.snippet,
    required this.count,
    this.tsMs,
  });

  final String session;
  final String pane;
  final String role;
  final String snippet;
  final int count;
  final int? tsMs;
}

@immutable
class ModelStatusInfo {
  const ModelStatusInfo({
    this.busy = false,
    this.model = '',
    this.effort = '',
    this.error = '',
    this.detail = '',
    this.state = '',
    this.operationId = '',
    this.ok,
    this.raw = const <String, Object?>{},
  });

  final bool busy;
  final String model;
  final String effort;
  final String error;
  final String detail;
  final String state;
  final String operationId;
  final bool? ok;
  final Map<String, Object?> raw;

  bool get isTerminal => const <String>{
        'confirmed',
        'failed',
        'rolled_back',
        'recovery_required',
        'cancelled',
      }.contains(state);

  bool get isFailed =>
      state == 'failed' ||
      state == 'rolled_back' ||
      state == 'recovery_required' ||
      state == 'cancelled' ||
      ok == false;

  String get errorMessage {
    if (error.isNotEmpty) return error;
    if (detail.isNotEmpty) return detail;
    return state.isNotEmpty ? 'Operación terminada en estado «$state»' : 'No se pudo aplicar el cambio';
  }
}

/// Complete, typed Desktop API wrapper over [ComandosApi] covering ALL endpoints
/// in `PARITY_AUDIT.md` (Wave 1 M1/M5/M6 and Wave 2 M2/M3/M4).
class DesktopApi {
  DesktopApi(this._api);

  final ComandosApi _api;

  ComandosApi get raw => _api;

  // --------------------------------------------------------------------------
  // 1. Prefs / Conf / Tmux Mouse / Notices / Test
  // --------------------------------------------------------------------------

  Future<Map<String, Object?>> getPrefs() async {
    final ApiResponse r = await _api.requestOk('GET', '/prefs');
    return r.map;
  }

  Future<Map<String, Object?>> setPrefs(Map<String, Object?> patch) async {
    final ApiResponse r = await _api.requestOk('POST', '/prefs-set', body: patch);
    return r.map;
  }

  Future<Map<String, Object?>> getConf() async {
    final ApiResponse r = await _api.requestOk('GET', '/conf');
    return r.map;
  }

  Future<Map<String, Object?>> setConf(Map<String, Object?> patch) async {
    if (patch.containsKey('key') && patch.containsKey('value')) {
      final ApiResponse r = await _api.requestOk('POST', '/conf-set', body: patch);
      return r.map;
    }
    Map<String, Object?> last = const <String, Object?>{};
    for (final MapEntry<String, Object?> e in patch.entries) {
      final ApiResponse r = await _api.requestOk(
        'POST',
        '/conf-set',
        body: <String, Object?>{'key': e.key, 'value': '${e.value ?? ''}'},
      );
      last = r.map;
    }
    return last;
  }

  Future<bool> getTmuxMouse({String? session}) async {
    final ApiResponse r = await _api.requestOk(
      'GET',
      '/tmux-mouse',
      query: session != null && session.isNotEmpty ? <String, String>{'session': session} : null,
    );
    final Object? m = r.map['mouse'];
    return m == 'on' || m == true || r.map['on'] == true || r.map['enabled'] == true;
  }

  Future<Map<String, Object?>> setTmuxMouse(bool enabled, {String? session}) async {
    final ApiResponse r = await _api.requestOk(
      'POST',
      '/tmux-mouse',
      body: <String, Object?>{
        if (session != null && session.isNotEmpty) 'session': session,
        'enabled': enabled,
      },
    );
    return r.map;
  }

  Future<Map<String, Object?>> testNotice(String kind) async {
    final ApiResponse r = await _api.requestOk('POST', '/test', body: <String, Object?>{'kind': kind});
    return r.map;
  }

  Future<Map<String, Object?>> getNoticesPrefs() async {
    final ApiResponse r = await _api.requestOk('GET', '/notices/prefs');
    return r.map;
  }

  Future<Map<String, Object?>> setNoticesPrefs(Map<String, Object?> prefs) async {
    final ApiResponse r = await _api.requestOk('POST', '/notices/prefs', body: prefs);
    return r.map;
  }

  // --------------------------------------------------------------------------
  // 2. Project Icons & Colors
  // --------------------------------------------------------------------------

  Future<Map<String, Object?>> getProjectIcons() async {
    final ApiResponse r = await _api.requestOk('GET', '/project-icons');
    return r.map;
  }

  Future<String?> getProjectIconData(String key) async {
    final ApiResponse r = await _api.request('POST', '/project-icon', body: <String, Object?>{'k': key});
    if (!r.ok) return null;
    final Object? src = r.map['src'];
    return src is String && src.isNotEmpty ? src : null;
  }

  Future<Map<String, Object?>> getProjectIconCandidates({required String session, String? cwd}) async {
    final ApiResponse r = await _api.requestOk(
      'POST',
      '/project-icon-candidates',
      body: <String, Object?>{
        'session': session,
        if (cwd != null && cwd.isNotEmpty) 'cwd': cwd,
      },
    );
    return r.map;
  }

  Future<Map<String, Object?>> setProjectIcon(Map<String, Object?> payload) async {
    final ApiResponse r = await _api.requestOk('POST', '/project-icon-set', body: payload);
    return r.map;
  }

  // --------------------------------------------------------------------------
  // 3. Usage / Accounts / OpenRouter Credits (NEVER displays $USD totals)
  // --------------------------------------------------------------------------

  Future<AnalyticsWeekData> getAnalyticsWeek({
    int offset = 0,
    bool sidebar = true,
    bool live = true,
    bool fresh = false,
  }) async {
    final ApiResponse r = await _api.requestOk(
      'GET',
      '/analytics/week',
      query: <String, String>{
        'offset': '$offset',
        if (sidebar) 'sidebar': '1',
        if (live) 'live': '1',
        if (fresh) 'fresh': '1',
      },
      timeout: fresh ? ApiTimeouts.send : ApiTimeouts.get,
    );
    final Map<String, Object?> m = r.map;
    final int limitsAt = readInt(m, 'limitsAt', 0);
    final int limitsAge = readInt(m, 'limitsAge', -1);
    final int limitsNext = readInt(m, 'limitsNext', 0);
    final bool refreshing = m['refreshing'] == true;
    final String limitsError = readString(m, 'limitsError');
    final int fetchedAt = limitsAt > 0
        ? limitsAt
        : (limitsAge >= 0
            ? (DateTime.now().millisecondsSinceEpoch ~/ 1000) - limitsAge
            : readInt(m, 'updatedAt', readInt(m, 'updated_at', readInt(m, 'ts', 0))));
    return AnalyticsWeekData(
      accounts: parseUsageAccounts(r.json) ?? const <UsageAccount>[],
      fetchedAtEpochSec: fetchedAt,
      limitsAgeSec: limitsAge,
      limitsNextSec: limitsNext,
      refreshing: refreshing,
      limitsError: limitsError,
      raw: m,
    );
  }

  Future<OpenRouterCredits> getOpenRouterCredits() async {
    final ApiResponse r = await _api.request('GET', '/credits/openrouter');
    if (r.json is Map) {
      return OpenRouterCredits.fromJson((r.json! as Map).cast<String, Object?>());
    }
    return const OpenRouterCredits(connected: false, error: 'Sin respuesta');
  }

  Future<OpenRouterCredits> setOpenRouterKey(String key) async {
    final ApiResponse r = await _api.request(
      'POST',
      '/credits/openrouter',
      body: <String, Object?>{'key': key.trim()},
      timeout: ApiTimeouts.send,
    );
    if (r.json is Map) {
      return OpenRouterCredits.fromJson((r.json! as Map).cast<String, Object?>());
    }
    return OpenRouterCredits(connected: false, error: 'Error HTTP ${r.status}');
  }

  Future<Map<String, Object?>> getUsageBoard({int days = 14}) async {
    final ApiResponse r = await _api.requestOk(
      'GET',
      '/usage/board',
      query: <String, String>{'days': '$days'},
      timeout: ApiTimeouts.send,
    );
    return r.map;
  }

  Future<Map<String, Object?>> getUsageState({bool summary = false}) async {
    final ApiResponse r = await _api.requestOk(
      'GET',
      '/usage/state',
      query: summary ? const <String, String>{'summary': '1'} : null,
    );
    return r.map;
  }

  Future<List<AccountEntry>> getAccounts(String harness) async {
    final ApiResponse r = await _api.requestOk(
      'GET',
      '/accounts',
      query: <String, String>{'harness': harness},
    );
    final Map<String, Object?> m = r.map;
    final String h = readString(m, 'harness', harness);
    return <AccountEntry>[
      for (final Map<String, Object?> a in readMapList(m, 'accounts'))
        AccountEntry(
          harness: h,
          alias: readString(a, 'alias'),
          identity: readString(a, 'identity'),
          email: readString(a, 'email'),
          active: a['active'] == true || a['current'] == true,
          selectable: a['selectable'] != false,
          limits: <(String, int)>[
            for (final Map<String, Object?> l in readMapList(a, 'limits'))
              (readString(l, 'label'), readInt(l, 'percent').clamp(0, 100)),
          ],
        ),
    ];
  }

  Future<Map<String, Object?>> switchAccount({
    required String session,
    String? pane,
    required String alias,
    bool interrupt = true,
  }) async {
    final ApiResponse r = await _api.request(
      'POST',
      '/account/switch',
      body: <String, Object?>{
        'session': session,
        if (pane != null && pane.isNotEmpty) 'pane': pane,
        'alias': alias,
        if (interrupt) 'interrupt': true,
      },
      timeout: ApiTimeouts.send,
    );
    if (!r.ok) {
      final String err = readString(r.map, 'error', 'No se pudo cambiar de cuenta (${r.status})');
      throw ServerException(status: r.status, message: err);
    }
    return r.map;
  }

  Future<Map<String, Object?>> addAccount({
    required String harness,
    required String alias,
    Map<String, Object?> extra = const <String, Object?>{},
  }) async {
    final ApiResponse r = await _api.requestOk(
      'POST',
      '/account/add',
      body: <String, Object?>{'provider': harness, 'harness': harness, 'alias': alias, ...extra},
      timeout: ApiTimeouts.send,
    );
    return r.map;
  }

  Future<Map<String, Object?>> renameAccount({
    required String harness,
    required String oldAlias,
    required String newAlias,
  }) async {
    final ApiResponse r = await _api.requestOk(
      'POST',
      '/account/rename',
      body: <String, Object?>{
        'provider': harness,
        'harness': harness,
        'alias': oldAlias,
        'to': newAlias,
        'oldAlias': oldAlias,
        'newAlias': newAlias,
      },
      timeout: ApiTimeouts.send,
    );
    return r.map;
  }

  Future<Map<String, Object?>> removeAccount({
    required String harness,
    required String alias,
  }) async {
    final ApiResponse r = await _api.requestOk(
      'POST',
      '/account/remove',
      body: <String, Object?>{'provider': harness, 'harness': harness, 'alias': alias},
      timeout: ApiTimeouts.send,
    );
    return r.map;
  }

  // --------------------------------------------------------------------------
  // 4. System Health & Hub Approvals
  // --------------------------------------------------------------------------

  Future<Map<String, Object?>> getSystemHealth() async {
    final ApiResponse r = await _api.requestOk('GET', '/api/system-health', timeout: ApiTimeouts.send);
    return r.map;
  }

  Future<Map<String, Object?>> runSystemHealthDoctor() async {
    final ApiResponse r = await _api.requestOk(
      'POST',
      '/api/system-health/run-doctor',
      body: const <String, Object?>{},
      timeout: const Duration(seconds: 45),
    );
    return r.map;
  }

  Future<Map<String, Object?>> dismissSkillCandidate(String id) async {
    final ApiResponse r = await _api.requestOk(
      'POST',
      '/api/system-health/skill-candidate/dismiss',
      body: <String, Object?>{'id': id},
      timeout: ApiTimeouts.send,
    );
    return r.map;
  }

  Future<Map<String, Object?>> restoreSkillCandidate(String id) async {
    final ApiResponse r = await _api.requestOk(
      'POST',
      '/api/system-health/skill-candidate/restore',
      body: <String, Object?>{'id': id},
      timeout: ApiTimeouts.send,
    );
    return r.map;
  }

  Future<Map<String, Object?>> forgeSkillCandidate(String id) async {
    final ApiResponse r = await _api.requestOk(
      'POST',
      '/api/system-health/skill-candidate/forge',
      body: <String, Object?>{'id': id},
      timeout: const Duration(seconds: 25),
    );
    return r.map;
  }

  Future<String?> decideHubApproval({required String id, required bool approve}) =>
      _api.decideHubApproval(id: id, approve: approve);

  // --------------------------------------------------------------------------
  // 5. News / Resúmenes (Wave 2 M3)
  // --------------------------------------------------------------------------

  Future<Map<String, Object?>> getNewsLatest() async => (await _api.requestOk('GET', '/news/latest')).map;

  Future<Object?> getNewsEditions({String? date}) async {
    final ApiResponse r = await _api.requestOk(
      'GET',
      '/news/editions',
      query: date == null ? null : <String, String>{'date': date},
    );
    return r.json;
  }

  Future<Map<String, Object?>> getNewsEdition(String id) async =>
      (await _api.requestOk('GET', '/news/edition', query: <String, String>{'id': id})).map;

  Future<Map<String, Object?>> getNewsSource(String id) async =>
      (await _api.requestOk('GET', '/news/source', query: <String, String>{'id': id})).map;

  Future<Object?> getNewsSaved() async => (await _api.requestOk('GET', '/news/saved')).json;

  Future<Map<String, Object?>> setNewsSaved(Map<String, Object?> payload) async =>
      (await _api.requestOk('POST', '/news/saved', body: payload)).map;

  Future<Object?> getNewsNotes({String? storyId, String? query}) async {
    final Map<String, String> q = <String, String>{
      if (storyId != null && storyId.isNotEmpty) 'story': storyId,
      if (query != null && query.isNotEmpty) 'q': query,
    };
    return (await _api.requestOk('GET', '/news/notes', query: q.isEmpty ? null : q)).json;
  }

  Future<Map<String, Object?>> postNewsNotes(Map<String, Object?> payload) async =>
      (await _api.requestOk('POST', '/news/notes', body: payload)).map;

  Future<Map<String, Object?>> getNewsChat({required String storyId, String? editionId}) async =>
      (await _api.requestOk(
        'GET',
        '/news/chat',
        query: <String, String>{
          'story': storyId,
          if (editionId != null && editionId.isNotEmpty) 'edition': editionId,
        },
      ))
          .map;

  Future<Map<String, Object?>> postNewsChat(Map<String, Object?> payload) async =>
      (await _api.requestOk('POST', '/news/chat', body: payload, timeout: const Duration(seconds: 60))).map;

  Future<Map<String, Object?>> saveNewsChatNote(Map<String, Object?> payload) async =>
      (await _api.requestOk('POST', '/news/chat/note', body: payload)).map;

  Future<Map<String, Object?>> translateNewsSource(Map<String, Object?> payload) async =>
      (await _api.requestOk('POST', '/news/translate', body: payload, timeout: const Duration(seconds: 60))).map;

  // --------------------------------------------------------------------------
  // 6. Wizard / Providers / Models / FS / Profiles / Model Switching
  // --------------------------------------------------------------------------

  Future<Object?> getProviders() async => (await _api.requestOk('GET', '/providers')).json;

  Future<Map<String, Object?>> getModelTiers() async => (await _api.requestOk('GET', '/model-tiers')).map;

  Future<Object?> getOpencodeModels({bool refresh = false}) async =>
      (await _api.requestOk(
        'GET',
        '/opencode/models',
        query: refresh ? const <String, String>{'refresh': '1'} : null,
      ))
          .json;

  Future<Object?> fsFind(String query, {int limit = 30}) async =>
      (await _api.requestOk('GET', '/fs/find', query: <String, String>{'q': query, 'limit': '$limit'})).json;

  Future<Map<String, Object?>> fsDirs({String? path}) async =>
      (await _api.requestOk(
        'GET',
        '/fs/dirs',
        query: path != null && path.isNotEmpty ? <String, String>{'path': path} : null,
      ))
          .map;

  Future<Map<String, Object?>> fsMkdir(String path) async =>
      (await _api.requestOk('POST', '/fs/mkdir', body: <String, Object?>{'path': path})).map;

  Future<Object?> getSessionProfiles() async => (await _api.requestOk('GET', '/session-profiles')).json;

  Future<Map<String, Object?>> saveSessionProfile(Map<String, Object?> payload) async =>
      (await _api.requestOk('POST', '/session-profiles', body: payload)).map;

  Future<Map<String, Object?>> applySessionProfile(Map<String, Object?> payload) async =>
      (await _api.requestOk('POST', '/session-profile-apply', body: payload, timeout: ApiTimeouts.send)).map;

  Future<Map<String, Object?>> createSession(Map<String, Object?> payload) async =>
      (await _api.requestOk('POST', '/session-new', body: payload, timeout: ApiTimeouts.send)).map;

  Future<Map<String, Object?>> configureSession(Map<String, Object?> payload) async =>
      (await _api.requestOk('POST', '/session/configure', body: payload, timeout: ApiTimeouts.send)).map;

  Future<Map<String, Object?>> switchModel({
    required String session,
    String? pane,
    required String model,
    String? effort,
  }) async {
    final ApiResponse r = await _api.requestOk(
      'POST',
      '/model/switch',
      body: <String, Object?>{
        'session': session,
        if (pane != null && pane.isNotEmpty) 'pane': pane,
        'model': model,
        if (effort != null && effort.isNotEmpty) 'effort': effort,
      },
      timeout: ApiTimeouts.send,
    );
    return r.map;
  }

  Future<Map<String, Object?>> cancelModelSwitch({required String session, String? pane}) async =>
      (await _api.requestOk(
        'POST',
        '/model/switch-cancel',
        body: <String, Object?>{
          'session': session,
          if (pane != null && pane.isNotEmpty) 'pane': pane,
        },
      ))
          .map;

  Future<ModelStatusInfo> getModelStatus({
    required String session,
    String? pane,
    String? operationKey,
    String? operationId,
  }) async {
    final String opKey = operationKey ?? (pane != null && pane.isNotEmpty ? '$session|$pane' : session);
    final ApiResponse r = await _api.request(
      'GET',
      '/model/status',
      query: <String, String>{
        'operationKey': opKey,
        if (operationId != null && operationId.isNotEmpty) 'operationId': operationId,
      },
    );
    return parseModelStatus(r.map);
  }

  static ModelStatusInfo parseModelStatus(Map<String, Object?> m) {
    final Map<String, Object?> op = asMap(m['operation']) ?? m;
    final String state = readString(op, 'state');
    final bool? okVal = op['ok'] is bool ? op['ok']! as bool : null;
    final bool terminal = const <String>{
      'confirmed',
      'failed',
      'rolled_back',
      'recovery_required',
      'cancelled',
    }.contains(state);
    final bool active = !terminal &&
        (op['busy'] == true ||
            op['switching'] == true ||
            op['pending'] == true ||
            op['active'] == true ||
            state == 'queued' ||
            state == 'claimed' ||
            state == 'running' ||
            state == 'applying' ||
            state == 'verifying' ||
            state == 'recovering');
    return ModelStatusInfo(
      busy: active,
      model: readString(op, 'model'),
      effort: readString(op, 'effort'),
      error: readString(op, 'error'),
      detail: readString(op, 'detail'),
      state: state,
      operationId: readString(op, 'operationId'),
      ok: okVal,
      raw: m,
    );
  }

  /// Waits for an async session-configuration operation (`POST /model/switch`,
  /// `POST /account/switch`, `POST /pane-extensions/apply`) to reach a terminal
  /// state via `GET /model/status`, throwing [ServerException] if it fails.
  Future<ModelStatusInfo> waitForOperation({
    required String session,
    String? pane,
    Map<String, Object?>? initialResponse,
    String? operationId,
    String? operationKey,
    Duration timeout = const Duration(seconds: 45),
    Duration pollInterval = const Duration(milliseconds: 350),
  }) async {
    final Map<String, Object?> init = initialResponse ?? const <String, Object?>{};
    final ModelStatusInfo first = parseModelStatus(init);
    final String opId = operationId?.isNotEmpty == true ? operationId! : first.operationId;
    final String opKey = operationKey?.isNotEmpty == true
        ? operationKey!
        : (readString(init, 'operationKey').isNotEmpty
            ? readString(init, 'operationKey')
            : (pane != null && pane.isNotEmpty ? '$session|$pane' : session));

    if (init.isNotEmpty && !first.busy && (first.isTerminal || first.isFailed || init['pending'] == false)) {
      if (first.isFailed) {
        throw ServerException(status: 422, message: first.errorMessage);
      }
      return first;
    }

    final DateTime deadline = DateTime.now().add(timeout);
    ModelStatusInfo latest = first;
    while (DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(pollInterval);
      latest = await getModelStatus(
        session: session,
        pane: pane,
        operationKey: opKey,
        operationId: opId.isEmpty ? null : opId,
      );
      if (opId.isNotEmpty && latest.operationId.isNotEmpty && latest.operationId != opId) {
        continue;
      }
      if (latest.isFailed) {
        throw ServerException(status: 422, message: latest.errorMessage);
      }
      if (latest.state == 'confirmed' || latest.state == 'awaiting_confirmation' || (!latest.busy && latest.ok == true)) {
        if (latest.isFailed) {
      throw ServerException(status: 422, message: latest.errorMessage);
    }
    if (latest.busy || (latest.state != 'confirmed' && latest.state != 'awaiting_confirmation' && latest.ok != true)) {
      throw const ServerException(
        status: 504,
        message: 'El cambio tardó demasiado en confirmarse; revisa la terminal.',
      );
    }
    return latest;
      }
    }
    if (latest.isFailed) {
      throw ServerException(status: 422, message: latest.errorMessage);
    }
    if (latest.busy || (latest.state != 'confirmed' && latest.state != 'awaiting_confirmation' && latest.ok != true)) {
      throw const ServerException(
        status: 504,
        message: 'El cambio tardó demasiado en confirmarse; revisa la terminal.',
      );
    }
    return latest;
  }

  // --------------------------------------------------------------------------
  // 7. Pane Extensions (MCPs & Skills)
  // --------------------------------------------------------------------------

  Future<Map<String, Object?>> getPaneExtensions({
    required String session,
    required String pane,
    required String harness,
    String account = '',
    bool summaryOnly = false,
  }) async {
    final ApiResponse r = await _api.requestOk(
      'GET',
      '/pane-extensions',
      query: <String, String>{
        'session': session,
        'pane': pane,
        'harness': harness,
        'account': account,
        if (summaryOnly) 'summary': '1',
      },
      timeout: ApiTimeouts.send,
    );
    return r.map;
  }

  Future<Map<String, Object?>> savePaneExtensions(Map<String, Object?> payload) async =>
      (await _api.requestOk('POST', '/pane-extensions', body: payload, timeout: ApiTimeouts.send)).map;

  Future<Map<String, Object?>> applyPaneExtensions(Map<String, Object?> payload) async =>
      (await _api.requestOk('POST', '/pane-extensions/apply', body: payload, timeout: ApiTimeouts.send)).map;

  Future<Map<String, Object?>> applyPaneExtensionsTemplate(Map<String, Object?> payload) async =>
      (await _api.requestOk('POST', '/pane-extensions/template', body: payload, timeout: ApiTimeouts.send)).map;

  Future<Map<String, Object?>> cancelPaneExtensions(Map<String, Object?> payload) async =>
      (await _api.requestOk('POST', '/pane-extensions/cancel', body: payload)).map;

  Future<Map<String, Object?>> recoverPaneExtensions(Map<String, Object?> payload) async =>
      (await _api.requestOk('POST', '/pane-extensions/recover', body: payload, timeout: ApiTimeouts.send)).map;

  // --------------------------------------------------------------------------
  // 8. Remote & SSH
  // --------------------------------------------------------------------------

  Future<Map<String, Object?>> getRemoteState() async => (await _api.requestOk('GET', '/remote-state')).map;

  /// Fetches raw PNG bytes for `GET /remote-qr.png` with auth token header.
  Future<Uint8List> getRemoteQrPng() => _api.getBytes('/remote-qr.png');

  Future<Map<String, Object?>> remoteOn() async =>
      (await _api.requestOk('POST', '/remote-on', body: const <String, Object?>{}, timeout: ApiTimeouts.send)).map;

  Future<Map<String, Object?>> remoteOff() async =>
      (await _api.requestOk('POST', '/remote-off', body: const <String, Object?>{}, timeout: ApiTimeouts.send)).map;

  Future<Map<String, Object?>> remoteWebtermOn() async =>
      (await _api.requestOk('POST', '/remote-webterm-on', body: const <String, Object?>{}, timeout: ApiTimeouts.send))
          .map;

  Future<Map<String, Object?>> remoteWebtermOff() async =>
      (await _api.requestOk('POST', '/remote-webterm-off', body: const <String, Object?>{}, timeout: ApiTimeouts.send))
          .map;

  Future<List<SshHostEntry>> getSshHosts() async {
    final ApiResponse r = await _api.requestOk('GET', '/ssh');
    if (r.json is! List) return const <SshHostEntry>[];
    final List<SshHostEntry> out = <SshHostEntry>[];
    for (final Object? raw in r.json! as List<Object?>) {
      final Map<String, Object?>? m = asMap(raw);
      if (m == null) continue;
      final String host = readString(m, 'host');
      if (host.isEmpty) continue;
      final Object? rawPort = m['port'];
      final String port = rawPort is num ? '${rawPort.toInt()}' : readString(m, 'port');
      out.add(SshHostEntry(
        host: host,
        hostname: readString(m, 'hostname'),
        user: readString(m, 'user'),
        port: port,
        identityFile: readString(m, 'identityFile', readString(m, 'identity_file', readString(m, 'identity'))),
        live: m['live'] == true,
      ));
    }
    return out;
  }

  Future<Map<String, Object?>> addSshHost(Map<String, Object?> payload) async =>
      (await _api.requestOk('POST', '/ssh-add', body: payload)).map;

  Future<Map<String, Object?>> updateSshHost(Map<String, Object?> payload) async =>
      (await _api.requestOk('POST', '/ssh-update', body: payload)).map;

  Future<Map<String, Object?>> deleteSshHost(String host) async =>
      (await _api.requestOk('POST', '/ssh-del', body: <String, Object?>{'host': host})).map;

  Future<Map<String, Object?>> setupSshKey(Map<String, Object?> payload) async =>
      (await _api.requestOk('POST', '/ssh-key-setup', body: payload, timeout: ApiTimeouts.send)).map;

  Future<Map<String, Object?>> connectSsh(String host) async =>
      (await _api.requestOk('POST', '/ssh-connect', body: <String, Object?>{'host': host}, timeout: ApiTimeouts.send))
          .map;

  Future<Map<String, Object?>> newTabSsh(String host) async =>
      (await _api.requestOk('POST', '/ssh-new-tab', body: <String, Object?>{'host': host}, timeout: ApiTimeouts.send))
          .map;

  // --------------------------------------------------------------------------
  // 9. Context Guard / Snippets / Seen / Input / Audio / Splits
  // --------------------------------------------------------------------------

  /// Returns the raw [ApiResponse] so callers can inspect HTTP 409 conflict
  /// for the double-click force Handoff v2 flow.
  Future<ApiResponse> handoffTerminateRaw({
    required String session,
    required String pane,
    bool reopen = true,
    bool force = false,
    String? goal,
  }) =>
      _api.request(
        'POST',
        '/api/session/handoff-terminate',
        body: <String, Object?>{
          'session': session,
          'pane': pane,
          'reopen': reopen,
          if (force) 'force': true,
          if (goal != null && goal.trim().isNotEmpty) 'goal': goal.trim(),
        },
        timeout: const Duration(seconds: 45),
      );

  Future<Map<String, Object?>> exitPane({
    required String session,
    required String pane,
    required bool closeTerminal,
  }) =>
      _api.exitPane(session: session, pane: pane, closeTerminal: closeTerminal);

  Future<List<SnippetItem>> getSnippets() async {
    final ApiResponse r = await _api.requestOk('GET', '/snippets');
    final List<Object?> rows = r.json is List
        ? r.json! as List<Object?>
        : (r.map['snippets'] is List ? r.map['snippets']! as List<Object?> : const <Object?>[]);
    return <SnippetItem>[
      for (final Object? item in rows)
        if (SnippetItem.tryParse(item) case final SnippetItem s) s,
    ];
  }

  Future<Map<String, Object?>> createSnippet({
    required String name,
    required String body,
    List<String> tags = const <String>[],
  }) async =>
      (await _api.requestOk(
        'POST',
        '/snippets',
        body: <String, Object?>{'name': name, 'body': body, 'tags': tags},
      ))
          .map;

  Future<Map<String, Object?>> updateSnippet({
    required String id,
    required String name,
    required String body,
    List<String> tags = const <String>[],
  }) async =>
      (await _api.requestOk(
        'POST',
        '/snippets/update',
        body: <String, Object?>{'id': id, 'name': name, 'body': body, 'tags': tags},
      ))
          .map;

  Future<Map<String, Object?>> deleteSnippet(String id) async =>
      (await _api.requestOk('POST', '/snippets/delete', body: <String, Object?>{'id': id})).map;

  Future<void> sessionSeen(String session) => _api.sessionSeen(session);

  Future<void> sendKey({required String session, String? pane, required String key}) =>
      _api.key(session: session, pane: pane, key: key);

  Future<void> answerAsk({required String session, String? pane, required String option}) =>
      _api.answerAsk(session: session, pane: pane, option: option);

  Future<void> sendPaste({required String session, String? pane, required String text}) async {
    await _api.requestOk(
      'POST',
      '/paste',
      body: <String, Object?>{'session': session, if (pane != null && pane.isNotEmpty) 'pane': pane, 'text': text},
    );
  }

  Future<void> sendText({required String session, String? pane, required String text, bool enter = true}) async {
    await _api.requestOk(
      'POST',
      '/send',
      body: <String, Object?>{
        'session': session,
        if (pane != null && pane.isNotEmpty) 'pane': pane,
        'text': text,
        'enter': enter,
      },
      timeout: ApiTimeouts.send,
    );
  }

  Future<String?> _resolvePaneIdentity(String session, String? pane) async {
    if (pane == null || pane.isEmpty) return null;
    try {
      final ApiResponse list = await _api.request(
        'POST',
        '/terminal-panes',
        body: <String, Object?>{'session': session, 'action': 'list'},
      );
      if (!list.ok || list.map['panes'] is! List) return null;
      for (final Object? item in list.map['panes']! as List<Object?>) {
        if (item is Map && item['id'] == pane && item['identity'] is String) {
          return item['identity']! as String;
        }
      }
    } catch (_) {}
    return null;
  }

  Future<Map<String, Object?>> splitPane({
    required String session,
    String? pane,
    required bool horizontal,
  }) async {
    final String? identity = await _resolvePaneIdentity(session, pane);
    return (await _api.requestOk(
      'POST',
      '/terminal-panes',
      body: <String, Object?>{
        'session': session,
        'action': 'split',
        'direction': horizontal ? 'right' : 'down',
        if (pane != null && pane.isNotEmpty) 'pane': pane,
        if (identity != null && identity.isNotEmpty) 'identity': identity,
      },
      timeout: ApiTimeouts.send,
    ))
        .map;
  }

  Future<Map<String, Object?>> closeSplitPane({
    required String session,
    required String pane,
  }) async {
    final String? identity = await _resolvePaneIdentity(session, pane);
    return (await _api.requestOk(
      'POST',
      '/terminal-panes',
      body: <String, Object?>{
        'session': session,
        'action': 'close',
        'pane': pane,
        if (identity != null && identity.isNotEmpty) 'identity': identity,
      },
      timeout: ApiTimeouts.send,
    ))
        .map;
  }

  Future<Map<String, Object?>> renameTab({
    required String session,
    required String label,
    String? pane,
  }) async =>
      (await _api.requestOk(
        'POST',
        '/tab-rename',
        body: <String, Object?>{
          'session': session,
          'label': label,
          if (pane != null && pane.isNotEmpty) 'pane': pane,
        },
      ))
          .map;

  /// Full-text search across all live sessions' transcripts (`POST /chat/search`).
  Future<List<ChatSearchHit>> searchChats(String query, {int limit = 40}) async {
    final String q = query.trim();
    if (q.length < 2) return const <ChatSearchHit>[];
    final ApiResponse r = await _api.request(
      'POST',
      '/chat/search',
      body: <String, Object?>{'q': q, 'limit': limit},
      timeout: const Duration(seconds: 6),
    );
    if (!r.ok) return const <ChatSearchHit>[];
    final List<ChatSearchHit> out = <ChatSearchHit>[];
    for (final Map<String, Object?> m in readMapList(r.map, 'matches')) {
      final String sess = readString(m, 'session');
      if (sess.isEmpty) continue;
      final Object? rawTs = m['ts'];
      out.add(ChatSearchHit(
        session: sess,
        pane: readString(m, 'pane'),
        role: readString(m, 'role'),
        snippet: readString(m, 'snippet'),
        count: readInt(m, 'count', 1),
        tsMs: rawTs is num ? rawTs.toInt() : null,
      ));
    }
    return out;
  }

  Future<String> stt({
    required Uint8List audio,
    String format = 'wav',
    String language = 'es',
  }) =>
      _api.transcribe(audio: audio, format: format, language: language);

  Future<Uint8List> tts({
    required String text,
    String voice = 'es-MX-DaliaNeural',
    String rate = '+0%',
  }) =>
      _api.speech(text: text, voice: voice, rate: rate);
}
