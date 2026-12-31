export 'api_response.dart';

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';

import '../config/paired_server.dart';
import '../models/session_feed.dart';
import '../models/transcript.dart';
import 'api_errors.dart';
import 'api_response.dart';
import 'json_decode.dart';

/// `/chat/answer` typed the keys but the menu did not move (`settled: false`).
const String kAnswerNotSettled = 'No se confirmó, inténtalo de nuevo';

/// Per-request time budgets.
class ApiTimeouts {
  static const Duration connect = Duration(seconds: 6);
  static const Duration get = Duration(seconds: 10);
  static const Duration send = Duration(seconds: 20);
  static const Duration longPoll = Duration(seconds: 35);
}

/// The HTTP client for one paired desktop.
///
/// * one shared keep-alive connection pool;
/// * `X-Comandos-Token` on every request (never logged);
/// * every request has a hard deadline and is really aborted when it passes;
/// * HTTP statuses never throw from [request]; transport failures throw
///   [NetworkException] / [RequestTimeoutException].
class ComandosApi {
  ComandosApi(this.server, {http.Client? client})
      : _client = client ?? IOClient(_newHttpClient());

  final PairedServer server;
  final http.Client _client;
  bool _closed = false;

  static HttpClient _newHttpClient() => HttpClient()
    ..connectionTimeout = ApiTimeouts.connect
    ..idleTimeout = const Duration(seconds: 20)
    ..maxConnectionsPerHost = 6
    ..userAgent = 'ComandOS-Android';

  Uri _uri(String path, [Map<String, String>? query]) =>
      server.baseUri.replace(path: path, queryParameters: query);

  /// Sends one request and decodes the JSON answer. Completing [cancel]
  /// aborts it like a timeout (used to end a long-poll right away).
  Future<ApiResponse> request(
    String method,
    String path, {
    Map<String, String>? query,
    Map<String, Object?>? body,
    Duration timeout = ApiTimeouts.get,
    Future<void>? cancel,
  }) async {
    if (_closed) throw const NetworkException();
    final Completer<void> abort = Completer<void>();
    final Timer deadline = Timer(timeout, () {
      if (!abort.isCompleted) abort.complete();
    });
    cancel?.then((_) {
      if (!abort.isCompleted) abort.complete();
    });
    try {
      final http.AbortableRequest req =
          http.AbortableRequest(method, _uri(path, query), abortTrigger: abort.future)
            ..headers['X-Comandos-Token'] = server.token
            ..headers['Accept'] = 'application/json';
      if (body != null) {
        req.headers['Content-Type'] = 'application/json';
        req.bodyBytes = utf8.encode(jsonEncode(body));
      }
      final http.StreamedResponse streamed = await _client.send(req);
      final Uint8List bytes = await streamed.stream.toBytes();
      Object? json;
      bool malformed = false;
      try {
        json = await decodeJsonBody(bytes);
      } on FormatException {
        malformed = true;
      }
      return ApiResponse(streamed.statusCode, json, malformed: malformed);
    } on http.RequestAbortedException {
      throw const RequestTimeoutException();
    } on SocketException catch (e) {
      throw NetworkException(dns: e.message.contains('host lookup') ||
          (e.osError?.message.contains('No address') ?? false));
    } on HandshakeException {
      throw const NetworkException();
    } on TlsException {
      throw const NetworkException();
    } on HttpException {
      throw const NetworkException();
    } on http.ClientException catch (e) {
      if (abort.isCompleted) throw const RequestTimeoutException();
      throw NetworkException(dns: e.message.contains('host lookup'));
    } finally {
      deadline.cancel();
    }
  }

  /// `POST /stt`: [audio] (`m4a` or `wav`) transcribed for free by Whisper on
  /// the desktop. Returns the text ('' = nothing was said). Throws
  /// [ApiException]: [ServerException] 503 while the desktop prepares Whisper.
  Future<String> transcribe({
    required Uint8List audio,
    required String format,
    required String language,
    Duration timeout = const Duration(seconds: 60),
    Future<void>? cancel,
  }) async {
    final ApiResponse r = await request(
      'POST',
      '/stt',
      body: <String, Object?>{'audio': base64Encode(audio), 'format': format, 'language': language},
      timeout: timeout,
      cancel: cancel,
    );
    final Object? json = r.json;
    if (r.ok && json is Map && json['text'] is String) return json['text'] as String;
    if (r.status >= 500) throw ServerException(status: r.status);
    throw BadResponseException(status: r.status);
  }

  /// `POST /tts`: Edge's neural voice rendered on the desktop (mp3 bytes).
  /// Anything but audio (no edge-tts there, the service failed) throws.
  Future<Uint8List> speech({
    required String text,
    required String voice,
    required String rate,
    Duration timeout = const Duration(seconds: 8),
  }) async {
    if (_closed) throw const NetworkException();
    final Completer<void> abort = Completer<void>();
    final Timer deadline = Timer(timeout, () {
      if (!abort.isCompleted) abort.complete();
    });
    try {
      final http.AbortableRequest req = http.AbortableRequest('POST', _uri('/tts'), abortTrigger: abort.future)
        ..headers['X-Comandos-Token'] = server.token
        ..headers['Accept'] = 'audio/mpeg'
        ..headers['Content-Type'] = 'application/json'
        ..bodyBytes = utf8.encode(jsonEncode(<String, Object?>{'text': text, 'voice': voice, 'rate': rate}));
      final http.StreamedResponse streamed = await _client.send(req);
      final Uint8List bytes = await streamed.stream.toBytes();
      final String type = streamed.headers['content-type'] ?? '';
      if (streamed.statusCode != 200 || !type.startsWith('audio/') || bytes.isEmpty) {
        throw const BadResponseException();
      }
      return bytes;
    } on http.RequestAbortedException {
      throw const RequestTimeoutException();
    } on SocketException {
      throw const NetworkException();
    } on http.ClientException {
      if (abort.isCompleted) throw const RequestTimeoutException();
      throw const NetworkException();
    } finally {
      deadline.cancel();
    }
  }

  /// `GET` returning raw response bytes (used for `/remote-qr.png` and binary media).
  Future<Uint8List> getBytes(
    String path, {
    Map<String, String>? query,
    Duration timeout = ApiTimeouts.get,
  }) async {
    if (_closed) throw const NetworkException();
    final Completer<void> abort = Completer<void>();
    final Timer deadline = Timer(timeout, () {
      if (!abort.isCompleted) abort.complete();
    });
    try {
      final http.AbortableRequest req =
          http.AbortableRequest('GET', _uri(path, query), abortTrigger: abort.future)
            ..headers['X-Comandos-Token'] = server.token;
      final http.StreamedResponse streamed = await _client.send(req);
      final Uint8List bytes = await streamed.stream.toBytes();
      if (streamed.statusCode < 200 || streamed.statusCode >= 300 || bytes.isEmpty) {
        throw ServerException(status: streamed.statusCode);
      }
      return bytes;
    } on http.RequestAbortedException {
      throw const RequestTimeoutException();
    } on SocketException {
      throw const NetworkException();
    } on http.ClientException {
      if (abort.isCompleted) throw const RequestTimeoutException();
      throw const NetworkException();
    } finally {
      deadline.cancel();
    }
  }

  /// Like [request] but throws a typed [ApiException] for any non-2xx.
  Future<ApiResponse> requestOk(
    String method,
    String path, {
    Map<String, String>? query,
    Map<String, Object?>? body,
    Duration timeout = ApiTimeouts.get,
    Future<void>? cancel,
  }) async {
    final ApiResponse r =
        await request(method, path, query: query, body: body, timeout: timeout, cancel: cancel);
    if (!r.ok) throw exceptionFor(r);
    return r;
  }

  // ---- Typed routes -------------------------------------------------------

  /// `GET /session-feed`.
  Future<SessionFeed> sessionFeed() async {
    final ApiResponse r = await requestOk('GET', '/session-feed');
    final SessionFeed? feed = SessionFeed.tryParse(r.json);
    if (feed == null) throw const BadResponseException();
    return feed;
  }

  /// `POST /chat/transcript`. [since] is the previous `token` ('' at first).
  Future<TranscriptResponse> transcript({
    required String session,
    String? pane,
    String since = '',
  }) async {
    final ApiResponse r = await requestOk('POST', '/chat/transcript', body: <String, Object?>{
      'session': session,
      'pane': ?pane,
      'since': since,
      // This app draws `t`; the server's HTML (`h`) is most of the body.
      'html': false,
    });
    final TranscriptResponse? t = TranscriptResponse.tryParse(r.json);
    if (t == null) throw const BadResponseException();
    return t;
  }

  /// `POST /chat/transcript` with `before`: up to [limit] messages right above
  /// the cursor [before] (a message's `id`, or an `oldestCursor`). Reads
  /// nothing of the live chat. A desktop that knows no pages answers its
  /// window without ids, which gives an empty page here.
  Future<TranscriptPage> transcriptBefore({
    required String session,
    String? pane,
    required String before,
    int limit = 80,
  }) async {
    final ApiResponse r = await requestOk('POST', '/chat/transcript', body: <String, Object?>{
      'session': session,
      'pane': ?pane,
      'before': before,
      'limit': limit,
    });
    final TranscriptPage? t = TranscriptPage.tryParse(r.json);
    if (t == null) throw const BadResponseException();
    return t;
  }

  /// `POST /session-seen`.
  /// Truly a `Future<void>` (not the response's future seen as one), so a
  /// caller's `catchError((_) {})` works when the desktop is unreachable.
  Future<void> sessionSeen(String session) async {
    await requestOk('POST', '/session-seen', body: <String, Object?>{'session': session});
  }

  /// `POST /key`. Allowed keys: Enter Escape Up Down Tab y n 1-9.
  Future<void> key({required String session, String? pane, required String key}) =>
      requestOk('POST', '/key', body: <String, Object?>{
        'session': session,
        'pane': ?pane,
        'key': key,
      });

  /// `POST /chat/answer`: the desktop reads the pane again and, only if the
  /// menu is still [sig], moves the cursor to [row] with ↑/↓ (typing [text] for
  /// «Type something») and presses Enter. Null when answered, else the reason
  /// in Spanish. Throws [NotFoundException] when the desktop predates the route.
  /// With [fill] the text only fills «Type something» (no Enter; empty clears
  /// it): the terminal shows it as it is written.
  Future<String?> answerRow({
    required String session,
    String? pane,
    required String sig,
    required int row,
    String? text,
    bool fill = false,
    bool? checked,
  }) async {
    final ApiResponse r = await request('POST', '/chat/answer', body: <String, Object?>{
      'session': session,
      'pane': ?pane,
      'sig': sig,
      'row': row,
      // A tick box: what the person saw when they tapped it, so two devices
      // do not undo each other (the desktop refuses when it no longer holds).
      'checked': ?checked,
      if (fill) ...<String, Object?>{'text': text ?? '', 'fill': true}
      else if (text != null && text.trim().isNotEmpty) 'text': text.trim(),
    });
    // `settled: false`: the keys went, but the menu is still as it was.
    if (r.ok) return r.map['settled'] == false ? kAnswerNotSettled : null;
    final Object? why = r.map['error'];
    if (r.status == 401) throw const UnauthorizedException();
    if (r.status == 404 && !(why is String && why.contains('pane'))) throw NotFoundException(code: r.code);
    return why is String && why.isNotEmpty ? why : 'No se pudo responder.';
  }

  /// `GET /commands/slash`: the slash commands of the agent in [pane] (its
  /// built-ins and the person's skills), or null fields with `unchanged` when
  /// [etag] is still current. The raw map: `SlashCatalog` reads it.
  Future<Map<String, Object?>> slashCommands({
    required String session,
    String? pane,
    String etag = '',
    bool refresh = false,
  }) async {
    final ApiResponse r = await requestOk('GET', '/commands/slash', query: <String, String>{
      'session': session,
      if (pane != null && pane.isNotEmpty) 'pane': pane,
      if (etag.isNotEmpty) 'etag': etag,
      if (refresh) 'refresh': '1',
    });
    return r.map;
  }

  /// Answers a permission menu like the web client: the digit, then Enter
  /// 250 ms later.
  Future<void> answerAsk({required String session, String? pane, required String option}) async {
    await key(session: session, pane: pane, key: option);
    await Future<void>.delayed(const Duration(milliseconds: 250));
    await key(session: session, pane: pane, key: 'Enter');
  }

  /// `POST /api/hub/approval-decide`: approves or cancels a pending 1-use MCP
  /// hub tool call directly from the chat feed. Null on success, else Spanish error.
  Future<String?> decideHubApproval({required String id, required bool approve}) async {
    final ApiResponse r = await request('POST', '/api/hub/approval-decide', body: <String, Object?>{
      'id': id,
      'decision': approve ? 'approve' : 'deny',
    });
    if (r.ok) return null;
    if (r.status == 401) throw const UnauthorizedException();
    final Object? why = r.map['error'];
    return why is String && why.isNotEmpty ? why : 'No se pudo confirmar.';
  }

  /// `POST /api/session/handoff-terminate`: saves handoff (0600), terminates
  /// the agent cleanly, and optionally reopens a fresh 0k session with handoff.
  Future<Map<String, Object?>> handoffTerminate({
    required String session,
    required String pane,
    required bool reopen,
    bool force = false,
    String? goal,
  }) async {
    final Map<String, Object?> body = <String, Object?>{
      'session': session,
      'pane': pane,
      'reopen': reopen,
      if (force) 'force': true,
      if (goal != null && goal.trim().isNotEmpty) 'goal': goal.trim(),
    };
    final ApiResponse r = await requestOk(
      'POST',
      '/api/session/handoff-terminate',
      body: body,
      timeout: const Duration(seconds: 45),
    );
    return r.map;
  }

  /// `POST /api/session/context-snooze`: ignores the context-limit popup for
  /// THIS prompt only (`mode: 'this_prompt'`). The popup returns on the next prompt.
  Future<Map<String, Object?>> contextSnooze({
    required String session,
    required String pane,
    String mode = 'this_prompt',
  }) async {
    final ApiResponse r = await requestOk(
      'POST',
      '/api/session/context-snooze',
      body: <String, Object?>{'session': session, 'pane': pane, 'mode': mode},
    );
    return r.map;
  }

  /// `POST /api/session/exit-pane`: sends clean `/exit` to the agent in [pane]
  /// (verified SIGTERM fallback) and, when [closeTerminal] is true, closes
  /// the split pane (or the sole pane and its tab).
  Future<Map<String, Object?>> exitPane({
    required String session,
    required String pane,
    required bool closeTerminal,
  }) async {
    final ApiResponse r = await requestOk(
      'POST',
      '/api/session/exit-pane',
      body: <String, Object?>{
        'session': session,
        'pane': pane,
        'closeTerminal': closeTerminal,
      },
      timeout: ApiTimeouts.send,
    );
    return r.map;
  }

  /// Uploads a local file from the phone to Cloudflare R2 (via
  /// `POST /chat/upload/presign` → direct HTTPS `PUT` to R2 →
  /// `POST /chat/upload/complete` so the paired host downloads it locally for
  /// the coding agent and `/chat/media` preview). Falls back to
  /// `POST /chat/upload/direct` when the paired host has no R2 credentials.
  Future<UploadedFile> uploadFile({
    required File file,
    required String name,
    String contentType = 'application/octet-stream',
    Duration timeout = const Duration(minutes: 3),
  }) async {
    final int size = await file.length();
    final ApiResponse presign = await requestOk(
      'POST',
      '/chat/upload/presign',
      body: <String, Object?>{
        'name': name,
        'contentType': contentType,
        'size': size,
      },
      timeout: ApiTimeouts.send,
    );
    final Map<String, Object?> data = presign.map;
    final String mode = (data['mode'] as String? ?? '').trim();

    if (mode == 'r2') {
      final String putUrl = (data['putUrl'] as String? ?? '').trim();
      final String key = (data['key'] as String? ?? '').trim();
      if (putUrl.isEmpty || key.isEmpty) {
        throw const BadResponseException();
      }
      final HttpClient r2Client = HttpClient()
        ..connectionTimeout = ApiTimeouts.connect
        ..userAgent = 'ComandOS-Android';
      try {
        final HttpClientRequest req = await r2Client.putUrl(Uri.parse(putUrl)).timeout(timeout);
        req.headers.set(HttpHeaders.contentTypeHeader, contentType);
        req.contentLength = size;
        await req.addStream(file.openRead()).timeout(timeout);
        final HttpClientResponse res = await req.close().timeout(timeout);
        await res.drain<void>().timeout(const Duration(seconds: 15));
        if (res.statusCode < 200 || res.statusCode >= 300) {
          throw ServerException(status: res.statusCode);
        }
      } on TimeoutException {
        throw const RequestTimeoutException();
      } on SocketException {
        throw const NetworkException();
      } on HandshakeException {
        throw const NetworkException();
      } on TlsException {
        throw const NetworkException();
      } on HttpException {
        throw const NetworkException();
      } finally {
        r2Client.close(force: true);
      }

      final ApiResponse complete = await requestOk(
        'POST',
        '/chat/upload/complete',
        body: <String, Object?>{
          'key': key,
          'name': name,
        },
        timeout: timeout,
      );
      final Map<String, Object?> done = complete.map;
      final String path = (done['path'] as String? ?? '').trim();
      if (path.isEmpty) throw const BadResponseException();
      return UploadedFile(
        path: path,
        name: (done['name'] as String?)?.trim().isNotEmpty == true ? (done['name'] as String).trim() : name,
        size: (done['size'] as num?)?.toInt() ?? size,
        storage: (done['storage'] as String?) ?? 'r2',
        url: done['url'] as String?,
      );
    }

    // Fallback when the paired host does not have R2 configured.
    final Uint8List raw = await file.readAsBytes();
    final ApiResponse direct = await requestOk(
      'POST',
      '/chat/upload/direct',
      body: <String, Object?>{
        'name': name,
        'dataBase64': base64Encode(raw),
      },
      timeout: timeout,
    );
    final Map<String, Object?> done = direct.map;
    final String path = (done['path'] as String? ?? '').trim();
    if (path.isEmpty) throw const BadResponseException();
    return UploadedFile(
      path: path,
      name: (done['name'] as String?)?.trim().isNotEmpty == true ? (done['name'] as String).trim() : name,
      size: (done['size'] as num?)?.toInt() ?? size,
      storage: (done['storage'] as String?) ?? 'direct',
    );
  }

  /// Releases the connection pool. The instance is unusable afterwards.
  void close() {
    _closed = true;
    _client.close();
  }
}

/// Result of uploading a file from mobile to R2 + paired host.
class UploadedFile {
  const UploadedFile({
    required this.path,
    required this.name,
    required this.size,
    required this.storage,
    this.url,
  });

  final String path;
  final String name;
  final int size;
  final String storage;
  final String? url;
}
