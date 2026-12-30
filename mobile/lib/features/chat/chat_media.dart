import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data' show BytesBuilder;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:http/http.dart' as http;
import 'package:just_audio/just_audio.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../../core/config/paired_server.dart';
import '../../ui/palettes.dart';
import '../../ui/theme.dart';
import '../voice/audio_out.dart';

/// True on desktop OSes (Linux/macOS/Windows) where WebKit/WebView is strictly
/// forbidden (0% WebKit).
bool get _isDesktopNoWebView =>
    !kIsWeb && (Platform.isLinux || Platform.isMacOS || Platform.isWindows);

/// What an internet or local chat address can be drawn/played as
/// (`comandos_core::chat_markdown::Media`).
enum MediaKind { image, audio, video, pdf }

MediaKind? _mediaOfExt(String ext) => switch (ext) {
      'png' || 'jpg' || 'jpeg' || 'gif' || 'webp' || 'avif' || 'svg' || 'bmp' => MediaKind.image,
      'mp3' || 'wav' || 'ogg' || 'opus' || 'm4a' || 'aac' || 'flac' => MediaKind.audio,
      'mp4' || 'webm' || 'mov' || 'm4v' || 'ogv' => MediaKind.video,
      'pdf' => MediaKind.pdf,
      _ => null,
    };

String _extOf(String path) {
  final String clean = path.trim().toLowerCase().split(RegExp(r'[?#]')).first;
  final int dot = clean.lastIndexOf('.');
  return dot < 0 ? '' : clean.substring(dot + 1);
}

/// The media an http(s) or `/chat/media?path=` address points to, by extension.
MediaKind? mediaOf(String url) {
  final String trimmed = url.trim();
  final String lower = trimmed.toLowerCase();
  if (lower.startsWith('/chat/media?')) {
    final Uri? parsed = Uri.tryParse('http://local$trimmed');
    final String? p = parsed?.queryParameters['path'];
    if (p != null && p.isNotEmpty) {
      return _mediaOfExt(_extOf(p)) ?? MediaKind.image;
    }
    return MediaKind.image;
  }
  if (!(lower.startsWith('https://') || lower.startsWith('http://'))) {
    return null;
  }
  return _mediaOfExt(_extOf(lower));
}

/// The media a local path (`/abs/...`, `~/...`, `file:///...`) points to.
MediaKind? localMediaOf(String rawPath) {
  String p = rawPath.trim();
  if (p.startsWith('file://')) {
    p = p.substring(7);
    if (p.startsWith('localhost')) p = p.substring(9);
  } else if (p.contains('://')) {
    return null;
  }
  final bool okRoot = (p.startsWith('/') && p.length > 2) || (p.startsWith('~/') && p.length > 3);
  if (!okRoot) return null;
  return _mediaOfExt(_extOf(p));
}

/// Encodes a local path into the authenticated `/chat/media?path=...` route.
String localMediaUrl(String rawPath) {
  String p = rawPath.trim();
  if (p.startsWith('file://')) {
    p = p.substring(7);
    if (p.startsWith('localhost')) p = p.substring(9);
  }
  return '/chat/media?path=${Uri.encodeQueryComponent(p)}';
}

/// Resolved media URL plus optional authentication headers for the paired server.
class ResolvedMedia {
  const ResolvedMedia({
    required this.url,
    required this.headers,
    this.server,
    this.isLocal = false,
  });

  final String url;
  final Map<String, String> headers;
  final PairedServer? server;
  final bool isLocal;

  bool get isSvg {
    final Uri? u = Uri.tryParse(url);
    final String target = u != null && u.path == '/chat/media'
        ? (u.queryParameters['path'] ?? '')
        : url;
    return _extOf(target) == 'svg';
  }
}

/// Exposes the paired ComandOS server to chat media widgets so `/chat/media`
/// previews and players attach `X-Comandos-Token` without leaking tokens in URLs.
class ChatMediaScope extends InheritedWidget {
  const ChatMediaScope({super.key, required this.server, required super.child});

  final PairedServer? server;

  static PairedServer? serverOf(BuildContext context) =>
      context.getInheritedWidgetOfExactType<ChatMediaScope>()?.server;

  static ResolvedMedia resolve(BuildContext context, String rawUrl) =>
      resolveWith(serverOf(context), rawUrl);

  static ResolvedMedia resolveWith(PairedServer? server, String rawUrl) {
    final String trimmed = rawUrl.trim();
    if (trimmed.startsWith('http://') || trimmed.startsWith('https://')) {
      return ResolvedMedia(url: trimmed, headers: const <String, String>{});
    }
    String mediaPath = trimmed;
    if (!mediaPath.startsWith('/chat/media?')) {
      mediaPath = localMediaUrl(trimmed);
    }
    if (server == null) {
      return ResolvedMedia(url: mediaPath, headers: const <String, String>{}, isLocal: true);
    }
    final Uri parsed = Uri.parse('http://local$mediaPath');
    final Uri full = server.baseUri.replace(
      path: parsed.path,
      queryParameters: parsed.queryParameters,
    );
    return ResolvedMedia(
      url: full.toString(),
      headers: <String, String>{'X-Comandos-Token': server.token},
      server: server,
      isLocal: true,
    );
  }

  @override
  bool updateShouldNotify(ChatMediaScope oldWidget) => server != oldWidget.server;
}

/// Coordinates single active inline playback across audio/video widgets in chat.
class _ChatMediaBus {
  static VoidCallback? _activePause;

  static void claim(VoidCallback pauseMe) {
    if (_activePause != null && _activePause != pauseMe) {
      try {
        _activePause!();
      } catch (_) {}
    }
    _activePause = pauseMe;
  }

  static void release(VoidCallback pauseMe) {
    if (_activePause == pauseMe) _activePause = null;
  }
}

/// Media found in a block of text: what it is, where, and its alt/link text.
class MediaRef {
  const MediaRef(this.kind, this.url, this.alt, {this.inlineByDefault = true});
  final MediaKind kind;
  final String url;
  final String alt;

  /// When true (explicit `![alt](...)`), images render expanded right away.
  /// When false (path/link/code ref), images render as a compact button that
  /// toggles an inline preview on demand.
  final bool inlineByDefault;
}

String _fileName(String url) {
  final String trimmed = url.trim();
  if (trimmed.startsWith('/chat/media?')) {
    final String? p = Uri.tryParse('http://local$trimmed')?.queryParameters['path'];
    if (p != null && p.isNotEmpty) {
      final String last = p.split('/').last;
      if (last.isNotEmpty) return last;
    }
  }
  final String last = trimmed.split(RegExp(r'[?#]')).first.split('/').last;
  try {
    return last.isEmpty ? trimmed : Uri.decodeComponent(last.replaceAll('+', ' '));
  } catch (_) {
    return last.isEmpty ? trimmed : last;
  }
}

/// Pinned libraries (cdnjs, exact version, SRI), used ONLY on Android/iOS mobile.
const String _cdn = 'https://cdnjs.cloudflare.com/ajax/libs/';
const (String, String) _mermaid = (
  '${_cdn}mermaid/10.9.1/mermaid.min.js',
  'sha384-WmdflGW9aGfoBdHc4rRyWzYuAjEmDwMdGdiPNacbwfGKxBW/SO6guzuQ76qjnSlr',
);
const (String, String) _pdf = (
  '${_cdn}pdf.js/3.11.174/pdf.min.js',
  'sha384-/1qUCSGwTur9vjf/z9lmu/eCUYbpOTgSjmpbMQZ1/CtX2v/WcAIKqRv+U1DUCG6e',
);
const (String, String) _pdfWorker = (
  '${_cdn}pdf.js/3.11.174/pdf.worker.min.js',
  'sha384-SnzOobpRMLXZ52iJvZm/C0fYw0OQemTXzTjIsdsfMcrCtCEe9qgzxTd3RSklO5x2',
);

/// The largest PDF the viewer downloads.
const int kPdfLimit = 25 * 1024 * 1024;

String _attr(String s) =>
    s.replaceAll('&', '&amp;').replaceAll('"', '&quot;').replaceAll('<', '&lt;').replaceAll('>', '&gt;');

/// JSON for a `<script type="application/json">`: no `</script>` can close it.
String _json(Object v) => jsonEncode(v).replaceAll('<', r'\u003c');

String _script((String, String) lib) =>
    '<script src="${lib.$1}" integrity="${lib.$2}" crossorigin="anonymous" referrerpolicy="no-referrer"></script>';

const String _style = '''
<meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=6,user-scalable=yes">
<style>
html,body{margin:0;background:#0A0D13;color:#EAF0FB;font:14px/1.5 system-ui,sans-serif}
#out{padding:12px;display:flex;flex-direction:column;align-items:center;gap:12px}
#out svg{max-width:100%;height:auto}
canvas{max-width:100%;height:auto;background:#fff;border-radius:6px}
video{width:100%;max-height:92vh;background:#000}
.msg{color:#9AA6BF;padding:24px;text-align:center}
</style>''';

/// The page a mobile WebView shows (kept for Android/iOS tests; NEVER used on desktop).
@visibleForTesting
String viewerHtml(MediaKind? kind, {String url = '', String mermaid = '', bool autoplay = false}) {
  final String ap = autoplay ? ' autoplay' : '';
  if (kind == MediaKind.image) {
    return '<!doctype html><html><head>$_style</head><body><div id="out">'
        '<img src="${_attr(url)}" referrerpolicy="no-referrer" style="max-width:100%;height:auto"></div></body></html>';
  }
  if (kind == MediaKind.audio) {
    return '<!doctype html><html><head>$_style</head><body><div id="out">'
        '<audio src="${_attr(url)}" controls$ap preload="metadata" style="width:100%;max-width:520px"></audio></div></body></html>';
  }
  if (kind == MediaKind.video) {
    return '<!doctype html><html><head>$_style</head><body><div id="out">'
        '<video src="${_attr(url)}" controls$ap playsinline preload="metadata"></video></div></body></html>';
  }
  if (kind == MediaKind.pdf) {
    return '<!doctype html><html><head>$_style${_script(_pdf)}</head><body><div id="out"><div class="msg">Abriendo PDF…</div></div>'
        '<script>'
        'var W=${_json(<String>[_pdfWorker.$1, _pdfWorker.$2])};'
        'function fail(m){document.getElementById("out").innerHTML="";var d=document.createElement("div");d.className="msg";d.textContent=m;document.getElementById("out").appendChild(d);}'
        'window.showPdf=function(b64){'
        'var raw=atob(b64),bytes=new Uint8Array(raw.length);for(var i=0;i<raw.length;i++)bytes[i]=raw.charCodeAt(i);'
        'fetch(W[0],{integrity:W[1],mode:"cors",referrerPolicy:"no-referrer"}).then(function(r){if(!r.ok)throw 0;return r.text();})'
        '.then(function(code){pdfjsLib.GlobalWorkerOptions.workerSrc=URL.createObjectURL(new Blob([code],{type:"text/javascript"}));'
        'return pdfjsLib.getDocument({data:bytes,isEvalSupported:false}).promise;})'
        '.then(function(doc){var out=document.getElementById("out");out.innerHTML="";var w=Math.min(out.clientWidth-24,900)*(window.devicePixelRatio||1);'
        'var next=1;function page(){if(next>doc.numPages)return;var n=next++;doc.getPage(n).then(function(p){'
        'var s=Math.min(3,w/p.getViewport({scale:1}).width),vp=p.getViewport({scale:s}),c=document.createElement("canvas");'
        'c.width=Math.round(vp.width);c.height=Math.round(vp.height);out.appendChild(c);'
        'p.render({canvasContext:c.getContext("2d"),viewport:vp}).promise.then(page);});}page();})'
        '.catch(function(){fail("No pude abrir este PDF.");});};'
        'window.failPdf=fail;'
        '</script></body></html>';
  }
  return '<!doctype html><html><head>$_style${_script(_mermaid)}</head><body><div id="out"><div class="msg">Dibujando…</div></div>'
      '<script type="application/json" id="src">${_json(mermaid)}</script>'
      '<script>'
      'try{mermaid.initialize({startOnLoad:false,securityLevel:"strict",theme:"dark"});'
      'mermaid.render("d1",JSON.parse(document.getElementById("src").textContent)).then(function(r){document.getElementById("out").innerHTML=r.svg;})'
      '.catch(function(){document.getElementById("out").innerHTML="<div class=msg>Este diagrama tiene un error; el código está en el chat.</div>";});'
      '}catch(e){document.getElementById("out").innerHTML="<div class=msg>Sin conexión para dibujar el diagrama.</div>";}'
      '</script></body></html>';
}

/// Full screen media viewer:
/// - **On Desktop (Linux/macOS/Windows): 100% pure Flutter (ZERO WebView/WebKit!).**
///   * Mermaid: native structured graph/sequence diagram viewer + InteractiveViewer zoom.
///   * PDF: native `pdftoppm` page renderer into Flutter `Image.file` + system opener fallback.
///   * SVG: native `SvgPicture.network` inside `InteractiveViewer`.
///   * Video: native card with `xdg-open` system player + Copy URL.
/// - **On Android/iOS mobile:** keeps existing pinned WebView viewer.
class MediaViewerPage extends StatefulWidget {
  const MediaViewerPage({
    super.key,
    required this.title,
    this.kind,
    this.url = '',
    this.mermaid = '',
    this.server,
    this.headers = const <String, String>{},
  });

  final String title;

  /// Null: a Mermaid diagram ([mermaid] is its code).
  final MediaKind? kind;
  final String url;
  final String mermaid;
  final PairedServer? server;
  final Map<String, String> headers;

  static Future<void> open(
    BuildContext context, {
    required String title,
    MediaKind? kind,
    String url = '',
    String mermaid = '',
    PairedServer? server,
    Map<String, String> headers = const <String, String>{},
  }) =>
      Navigator.of(context).push(MaterialPageRoute<void>(
        builder: (_) => MediaViewerPage(
          title: title,
          kind: kind,
          url: url,
          mermaid: mermaid,
          server: server,
          headers: headers,
        ),
      ));

  @override
  State<MediaViewerPage> createState() => _MediaViewerPageState();
}

class _MediaViewerPageState extends State<MediaViewerPage> {
  WebViewController? _web;
  bool _loaded = false;

  @override
  void initState() {
    super.initState();
    // STRICTLY ZERO WebViewController instantiation on Desktop!
    if (!_isDesktopNoWebView) {
      _web = WebViewController(onPermissionRequest: (WebViewPermissionRequest r) => r.deny());
      unawaited(_startMobileWebView());
    }
  }

  Future<void> _startMobileWebView() async {
    final WebViewController? c = _web;
    if (c == null) return;
    await c.setJavaScriptMode(JavaScriptMode.unrestricted);
    await c.setBackgroundColor(Orbita.bg);
    await c.enableZoom(true);
    await c.setOnConsoleMessage((JavaScriptConsoleMessage _) {});
    final PairedServer? srv = widget.server;
    if (srv != null) {
      await WebViewCookieManager().setCookie(WebViewCookie(
        name: 'cc_token',
        value: srv.token,
        domain: srv.host,
        path: '/',
      ));
    }
    final String? baseUrl = srv?.baseUri.toString();
    await c.setNavigationDelegate(NavigationDelegate(
      onNavigationRequest: (NavigationRequest r) =>
          r.url == 'about:blank' ||
                  r.url.startsWith('data:') ||
                  (baseUrl != null && r.url.startsWith(baseUrl))
              ? NavigationDecision.navigate
              : NavigationDecision.prevent,
      onPageFinished: (String _) {
        if (!_loaded) {
          _loaded = true;
          if (widget.kind == MediaKind.pdf) unawaited(_sendPdfToMobileWebView());
        }
      },
      onSslAuthError: (SslAuthError e) => e.cancel(),
      onHttpAuthRequest: (HttpAuthRequest r) => r.onCancel(),
    ));
    await c.loadHtmlString(
      viewerHtml(
        widget.kind,
        url: widget.url,
        mermaid: widget.mermaid,
        autoplay: widget.kind == MediaKind.video || widget.kind == MediaKind.audio,
      ),
      baseUrl: baseUrl,
    );
  }

  Future<void> _sendPdfToMobileWebView() async {
    final WebViewController? c = _web;
    if (c == null) return;
    String? why;
    try {
      final http.Client client = http.Client();
      try {
        final http.Request req = http.Request('GET', Uri.parse(widget.url));
        if (widget.headers.isNotEmpty) req.headers.addAll(widget.headers);
        final http.StreamedResponse r = await client.send(req).timeout(const Duration(seconds: 30));
        if (r.statusCode != 200) {
          why = 'El servidor respondió ${r.statusCode}.';
        } else if ((r.contentLength ?? 0) > kPdfLimit) {
          why = 'El PDF pesa más de 25 MB.';
        } else {
          final BytesBuilder bytes = BytesBuilder(copy: false);
          await for (final List<int> chunk in r.stream.timeout(const Duration(seconds: 60))) {
            bytes.add(chunk);
            if (bytes.length > kPdfLimit) {
              why = 'El PDF pesa más de 25 MB.';
              break;
            }
          }
          if (why == null && mounted) {
            await c.runJavaScript('showPdf("${base64Encode(bytes.takeBytes())}")');
          }
        }
      } finally {
        client.close();
      }
    } on Object {
      why = 'No pude descargar el PDF.';
    }
    if (why != null && mounted) await c.runJavaScript('failPdf(${jsonEncode(why)})');
  }

  @override
  void dispose() {
    if (_web != null) {
      unawaited(_web!.loadHtmlString('<!doctype html><title></title>'));
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_isDesktopNoWebView) {
      return _DesktopNativeMediaViewer(
        title: widget.title,
        kind: widget.kind,
        url: widget.url,
        mermaid: widget.mermaid,
        headers: widget.headers,
      );
    }
    return Scaffold(
      backgroundColor: Orbita.bg,
      appBar: AppBar(
        backgroundColor: Orbita.bar,
        foregroundColor: Orbita.text,
        title: Text(widget.title, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 15)),
      ),
      body: WebViewWidget(
        controller: _web!,
        gestureRecognizers: <Factory<OneSequenceGestureRecognizer>>{
          Factory<OneSequenceGestureRecognizer>(EagerGestureRecognizer.new),
        },
      ),
    );
  }
}

// ============================================================================
// 100% PURE FLUTTER DESKTOP MEDIA VIEWER (ZERO WebView / ZERO WebKit)
// ============================================================================

class _DesktopNativeMediaViewer extends StatelessWidget {
  const _DesktopNativeMediaViewer({
    required this.title,
    required this.kind,
    required this.url,
    required this.mermaid,
    this.headers = const <String, String>{},
  });

  final String title;
  final MediaKind? kind;
  final String url;
  final String mermaid;
  final Map<String, String> headers;

  Future<void> _openSystem(String target) async {
    try {
      final String resolvedTarget = _localDiskPathOf(target) ?? target;
      final String cmd = Platform.isMacOS
          ? 'open'
          : Platform.isWindows
              ? 'cmd'
              : 'xdg-open';
      final List<String> args = Platform.isWindows ? <String>['/c', 'start', '', resolvedTarget] : <String>[resolvedTarget];
      await Process.start(cmd, args, mode: ProcessStartMode.detached);
    } catch (_) {
      // Best-effort system open.
    }
  }

  @override
  Widget build(BuildContext context) {
    final DesktopPalette pal = DesktopPalette.of(context);
    return Scaffold(
      key: const ValueKey<String>('desktop-native-media-viewer'),
      backgroundColor: pal.bg,
      appBar: AppBar(
        backgroundColor: pal.bar,
        foregroundColor: pal.text,
        title: Text(title, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 14)),
        actions: <Widget>[
          if (url.isNotEmpty) ...<Widget>[
            IconButton(
              tooltip: 'Copiar URL',
              icon: const Icon(Icons.content_copy_rounded, size: 17),
              onPressed: () {
                unawaited(Clipboard.setData(ClipboardData(text: url)));
                ScaffoldMessenger.maybeOf(context)
                  ?..hideCurrentSnackBar()
                  ..showSnackBar(const SnackBar(content: Text('URL copiada')));
              },
            ),
            IconButton(
              tooltip: 'Abrir en aplicación del sistema',
              icon: const Icon(Icons.open_in_new_rounded, size: 17),
              onPressed: () => unawaited(_openSystem(url)),
            ),
          ],
        ],
      ),
      body: switch (kind) {
        null => _NativeMermaidViewer(code: mermaid),
        MediaKind.pdf => _NativePdfViewer(url: url, onOpenExternal: () => unawaited(_openSystem(url))),
        MediaKind.image => InteractiveViewer(
            maxScale: 8,
            child: Center(
              child: _extOf(url) == 'svg'
                  ? SvgPicture.network(url, headers: headers.isEmpty ? null : headers, fit: BoxFit.contain)
                  : Image.network(
                      url,
                      headers: headers.isEmpty ? null : headers,
                      fit: BoxFit.contain,
                      errorBuilder: (_, _, _) => const _Broken('No se pudo cargar la imagen.'),
                    ),
            ),
          ),
        MediaKind.audio => Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 460),
              child: Padding(
                padding: const EdgeInsets.all(20),
                child: _InlineAudioPlayer(
                  resolved: ResolvedMedia(url: url, headers: headers),
                  name: title,
                ),
              ),
            ),
          ),
        MediaKind.video => Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 440),
              child: Container(
                padding: const EdgeInsets.all(20),
                decoration: BoxDecoration(
                  color: pal.panel,
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(color: pal.line),
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    Icon(Icons.play_circle_outline_rounded, size: 48, color: pal.brand),
                    const SizedBox(height: 12),
                    Text(title, style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700, color: pal.text)),
                    const SizedBox(height: 6),
                    Text(url, maxLines: 2, overflow: TextOverflow.ellipsis, style: TextStyle(fontFamily: Orbita.mono, fontSize: 11, color: pal.dim)),
                    const SizedBox(height: 16),
                    FilledButton.icon(
                      onPressed: () => unawaited(_openSystem(url)),
                      icon: const Icon(Icons.open_in_new_rounded, size: 16),
                      label: const Text('Reproducir en visor del sistema'),
                    ),
                  ],
                ),
              ),
            ),
          ),
      },
    );
  }
}

/// Pure-Flutter native PDF viewer on desktop using `pdftoppm` when available
/// (zero WebView/WebKit!), with clean fallback card if unavailable.
class _NativePdfViewer extends StatefulWidget {
  const _NativePdfViewer({required this.url, required this.onOpenExternal});

  final String url;
  final VoidCallback onOpenExternal;

  @override
  State<_NativePdfViewer> createState() => _NativePdfViewerState();
}

class _NativePdfViewerState extends State<_NativePdfViewer> {
  Directory? _tmp;
  List<File> _pages = const <File>[];
  String? _error;
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    unawaited(_renderPdf());
  }

  @override
  void dispose() {
    final Directory? d = _tmp;
    _tmp = null;
    if (d != null) unawaited(d.delete(recursive: true).catchError((Object _) => d));
    super.dispose();
  }

  Future<void> _renderPdf() async {
    try {
      final Directory dir = await Directory.systemTemp.createTemp('comandos-pdf-');
      _tmp = dir;
      final File pdfFile = File('${dir.path}/doc.pdf');
      final http.Client client = http.Client();
      try {
        final http.StreamedResponse r =
            await client.send(http.Request('GET', Uri.parse(widget.url))).timeout(const Duration(seconds: 25));
        if (r.statusCode != 200) throw StateError('HTTP ${r.statusCode}');
        final BytesBuilder bytes = BytesBuilder(copy: false);
        await for (final List<int> chunk in r.stream.timeout(const Duration(seconds: 45))) {
          bytes.add(chunk);
          if (bytes.length > kPdfLimit) throw StateError('El PDF supera 25 MB.');
        }
        await pdfFile.writeAsBytes(bytes.takeBytes(), flush: true);
      } finally {
        client.close();
      }
      final ProcessResult pr = await Process.run(
        'pdftoppm',
        <String>['-png', '-r', '140', pdfFile.path, '${dir.path}/page'],
      );
      if (pr.exitCode != 0) throw StateError('pdftoppm no disponible (${pr.exitCode})');
      final List<File> pages = dir
          .listSync()
          .whereType<File>()
          .where((File f) => f.path.endsWith('.png'))
          .toList()
        ..sort((File a, File b) => a.path.compareTo(b.path));
      if (!mounted) return;
      setState(() {
        _pages = pages;
        _loading = false;
        if (pages.isEmpty) _error = 'El PDF no tiene páginas renderizables.';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = 'Vista previa nativa no disponible ($e).';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final DesktopPalette pal = DesktopPalette.of(context);
    if (_loading) {
      return Center(
        child: Text('Renderizando PDF nativo…', style: TextStyle(fontFamily: Orbita.mono, fontSize: 12.5, color: pal.dim)),
      );
    }
    if (_error != null || _pages.isEmpty) {
      return Center(
        child: Container(
          constraints: const BoxConstraints(maxWidth: 440),
          padding: const EdgeInsets.all(20),
          decoration: BoxDecoration(
            color: pal.panel,
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: pal.line),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Icon(Icons.picture_as_pdf_rounded, size: 42, color: pal.brand),
              const SizedBox(height: 10),
              Text(_error ?? 'No se pudo renderizar el PDF.', textAlign: TextAlign.center, style: TextStyle(color: pal.dim, fontSize: 13)),
              const SizedBox(height: 14),
              FilledButton.icon(
                onPressed: widget.onOpenExternal,
                icon: const Icon(Icons.open_in_new_rounded, size: 16),
                label: const Text('Abrir PDF en visor del sistema'),
              ),
            ],
          ),
        ),
      );
    }
    return InteractiveViewer(
      maxScale: 5,
      child: ListView.separated(
        padding: const EdgeInsets.all(20),
        itemCount: _pages.length,
        separatorBuilder: (_, _) => const SizedBox(height: 16),
        itemBuilder: (BuildContext _, int i) => Center(
          child: ClipRRect(
            borderRadius: BorderRadius.circular(8),
            child: Image.file(_pages[i], fit: BoxFit.contain),
          ),
        ),
      ),
    );
  }
}

/// Pure-Flutter structured Mermaid diagram viewer (ZERO WebView/WebKit!).
/// Parses flowchart/graph/sequence/state edges and renders crisp visual nodes
/// with zoom/pan + collapsible source code.
class _NativeMermaidViewer extends StatelessWidget {
  const _NativeMermaidViewer({required this.code});

  final String code;

  static final RegExp _edgeRe = RegExp(
    r'^\s*([A-Za-z0-9_.-]+)(?:\[([^\]]+)\]|\(([^)]+)\)|\{([^}]+)\})?\s*(-->|==>|-\.->|->>|-->>|-->\|([^|]+)\|)\s*(?:\|([^|]+)\|\s*)?([A-Za-z0-9_.-]+)(?:\[([^\]]+)\]|\(([^)]+)\)|\{([^}]+)\})?(?::\s*(.+))?$',
  );

  @override
  Widget build(BuildContext context) {
    final DesktopPalette pal = DesktopPalette.of(context);
    final List<String> lines = code.trim().split('\n').map((String l) => l.trim()).where((String l) => l.isNotEmpty).toList();
    final String header = lines.isNotEmpty ? lines.first : 'diagram';
    final List<(String, String, String)> edges = <(String, String, String)>[];
    final Map<String, String> labels = <String, String>{};

    for (final String l in lines.skip(1)) {
      if (l.startsWith('%%')) continue;
      final RegExpMatch? m = _edgeRe.firstMatch(l);
      if (m != null) {
        final String fromId = m.group(1)!;
        final String fromLabel = m.group(2) ?? m.group(3) ?? m.group(4) ?? labels[fromId] ?? fromId;
        labels[fromId] = fromLabel;
        final String toId = m.group(8)!;
        final String toLabel = m.group(9) ?? m.group(10) ?? m.group(11) ?? labels[toId] ?? toId;
        labels[toId] = toLabel;
        final String edgeLbl = (m.group(6) ?? m.group(7) ?? m.group(12) ?? '').trim();
        edges.add((fromLabel, edgeLbl, toLabel));
      }
    }

    return InteractiveViewer(
      maxScale: 4,
      child: ListView(
        padding: const EdgeInsets.all(20),
        children: <Widget>[
          Row(
            children: <Widget>[
              Icon(Icons.account_tree_rounded, size: 18, color: pal.brand),
              const SizedBox(width: 8),
              Text(
                'Diagrama Mermaid · $header',
                style: TextStyle(fontFamily: Orbita.mono, fontSize: 12.5, fontWeight: FontWeight.w700, color: pal.text),
              ),
              const Spacer(),
              OutlinedButton.icon(
                onPressed: () {
                  unawaited(Clipboard.setData(ClipboardData(text: code)));
                  ScaffoldMessenger.maybeOf(context)
                    ?..hideCurrentSnackBar()
                    ..showSnackBar(const SnackBar(content: Text('Código Mermaid copiado')));
                },
                icon: const Icon(Icons.content_copy_rounded, size: 14),
                label: const Text('Copiar código'),
              ),
            ],
          ),
          const SizedBox(height: 14),
          if (edges.isNotEmpty) ...<Widget>[
            Container(
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: pal.panel,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: pal.line),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  for (final (String from, String lbl, String to) in edges)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 5),
                      child: Wrap(
                        crossAxisAlignment: WrapCrossAlignment.center,
                        spacing: 8,
                        runSpacing: 6,
                        children: <Widget>[
                          _mermaidNode(pal, from),
                          Row(
                            mainAxisSize: MainAxisSize.min,
                            children: <Widget>[
                              Icon(Icons.arrow_forward_rounded, size: 15, color: pal.brand),
                              if (lbl.isNotEmpty) ...<Widget>[
                                const SizedBox(width: 4),
                                Text(lbl, style: TextStyle(fontFamily: Orbita.mono, fontSize: 11, color: pal.dim)),
                              ],
                            ],
                          ),
                          _mermaidNode(pal, to),
                        ],
                      ),
                    ),
                ],
              ),
            ),
            const SizedBox(height: 14),
          ],
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: pal.panel2,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: pal.line),
            ),
            child: SelectableText(
              code,
              style: TextStyle(fontFamily: Orbita.mono, fontSize: 12, height: 1.45, color: pal.text),
            ),
          ),
        ],
      ),
    );
  }

  Widget _mermaidNode(DesktopPalette pal, String text) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: pal.panel2,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: pal.brand.withValues(alpha: 0.55)),
        ),
        child: Text(
          text,
          style: TextStyle(fontFamily: Orbita.sans, fontSize: 12.5, fontWeight: FontWeight.w600, color: pal.text),
        ),
      );
}

/// Full screen image with pinch/wheel zoom (100% native Flutter Lightbox).
class ImageViewerPage extends StatelessWidget {
  const ImageViewerPage({
    super.key,
    required this.url,
    required this.title,
    this.headers = const <String, String>{},
  });
  final String url;
  final String title;
  final Map<String, String> headers;

  @override
  Widget build(BuildContext context) {
    final bool isSvg = _extOf(Uri.tryParse(url)?.queryParameters['path'] ?? url) == 'svg';
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        title: Text(title, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 15)),
      ),
      body: InteractiveViewer(
        maxScale: 8,
        child: Center(
          child: isSvg
              ? SvgPicture.network(
                  url,
                  headers: headers.isEmpty ? null : headers,
                  fit: BoxFit.contain,
                )
              : Image.network(
                  url,
                  headers: headers.isEmpty ? null : headers,
                  fit: BoxFit.contain,
                  errorBuilder: (_, _, _) => const _Broken('No se pudo cargar la imagen.'),
                ),
        ),
      ),
    );
  }
}

class _Broken extends StatelessWidget {
  const _Broken(this.text);
  final String text;
  @override
  Widget build(BuildContext context) =>
      Padding(padding: const EdgeInsets.all(12), child: Text(text, style: const TextStyle(color: Orbita.dim, fontSize: 13)));
}

/// One piece of media inside the chat:
/// - Images (`![alt](...)`): inline preview (tap opens pinch-zoom lightbox);
///   file/link image refs render a sleek toggle button that expands inline.
/// - Audio: comfortable native `just_audio` inline player (play/pause, scrub, speed).
/// - Video: sleek button that expands an inline player right inside the chat
///   (with Expandir fullscreen + Ocultar controls) on mobile, or system player on desktop.
/// - PDF: card opening the PDF viewer.
class MediaPreview extends StatelessWidget {
  const MediaPreview(this.media, {super.key});
  final MediaRef media;

  @override
  Widget build(BuildContext context) {
    final MediaRef m = media;
    final ResolvedMedia resolved = ChatMediaScope.resolve(context, m.url);
    final String name = m.alt.isNotEmpty && m.alt != m.url ? m.alt : _fileName(m.url);

    switch (m.kind) {
      case MediaKind.image:
        if (m.inlineByDefault && !resolved.isSvg) {
          return _NetImage(resolved: resolved, name: name);
        }
        return _InlineImageSlot(resolved: resolved, name: name);
      case MediaKind.audio:
        return _InlineAudioPlayer(resolved: resolved, name: name);
      case MediaKind.video:
        return _InlineVideoSlot(resolved: resolved, name: name);
      case MediaKind.pdf:
        return _MediaCard(
          icon: Icons.picture_as_pdf_rounded,
          kind: 'PDF',
          name: name,
          action: 'Abrir',
          onTap: () => MediaViewerPage.open(
            context,
            title: name,
            kind: MediaKind.pdf,
            url: resolved.url,
            server: resolved.server,
            headers: resolved.headers,
          ),
        );
    }
  }
}

class _MediaTriggerPill extends StatelessWidget {
  const _MediaTriggerPill({
    required this.icon,
    required this.label,
    required this.name,
    required this.open,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final String name;
  final bool open;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: open ? Orbita.brand.withValues(alpha: 0.18) : Orbita.panel2,
      borderRadius: BorderRadius.circular(999),
      child: InkWell(
        borderRadius: BorderRadius.circular(999),
        onTap: onTap,
        child: Container(
          constraints: const BoxConstraints(minHeight: 36),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(999),
            border: Border.all(
              color: open ? Orbita.brand : Orbita.brand.withValues(alpha: 0.45),
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Icon(icon, size: 18, color: Orbita.brand),
              const SizedBox(width: 7),
              Flexible(
                child: Text(
                  open ? 'Ocultar · $name' : '$label · $name',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                    color: Orbita.text,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _InlineImageSlot extends StatefulWidget {
  const _InlineImageSlot({required this.resolved, required this.name});
  final ResolvedMedia resolved;
  final String name;

  @override
  State<_InlineImageSlot> createState() => _InlineImageSlotState();
}

class _InlineImageSlotState extends State<_InlineImageSlot> {
  bool _open = false;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        _MediaTriggerPill(
          icon: Icons.image_rounded,
          label: 'Ver imagen',
          name: widget.name,
          open: _open,
          onTap: () => setState(() => _open = !_open),
        ),
        if (_open) ...<Widget>[
          const SizedBox(height: 8),
          Container(
            decoration: BoxDecoration(
              color: Orbita.panel,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: Orbita.line),
            ),
            clipBehavior: Clip.antiAlias,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Container(
                  color: Orbita.panel2,
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                  child: Row(
                    children: <Widget>[
                      Expanded(
                        child: Text(
                          widget.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: Orbita.text),
                        ),
                      ),
                      TextButton(
                        style: TextButton.styleFrom(
                          minimumSize: const Size(44, 30),
                          padding: const EdgeInsets.symmetric(horizontal: 8),
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        ),
                        onPressed: () => Navigator.of(context).push(
                          MaterialPageRoute<void>(
                            builder: (_) => ImageViewerPage(
                              url: widget.resolved.url,
                              title: widget.name,
                              headers: widget.resolved.headers,
                            ),
                          ),
                        ),
                        child: const Text('Zoom', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600)),
                      ),
                      IconButton(
                        tooltip: 'Ocultar',
                        icon: const Icon(Icons.close_rounded, size: 18, color: Orbita.dim),
                        constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
                        padding: EdgeInsets.zero,
                        onPressed: () => setState(() => _open = false),
                      ),
                    ],
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.all(8),
                  child: widget.resolved.isSvg
                      ? SizedBox(
                          height: 220,
                          child: SvgPicture.network(
                            widget.resolved.url,
                            headers: widget.resolved.headers.isEmpty ? null : widget.resolved.headers,
                            fit: BoxFit.contain,
                          ),
                        )
                      : _NetImage(resolved: widget.resolved, name: widget.name),
                ),
              ],
            ),
          ),
        ],
      ],
    );
  }
}

/// Extracts an existing local filesystem path from a `/chat/media?path=...` URL
/// (expanding `~/`) so desktop playback/openers can read directly without HTTP overhead.
String? _localDiskPathOf(String rawUrl) {
  final Uri? uri = Uri.tryParse(rawUrl.startsWith('/') ? 'http://local$rawUrl' : rawUrl);
  if (uri == null || uri.path != '/chat/media') return null;
  String p = uri.queryParameters['path'] ?? '';
  if (p.isEmpty) return null;
  if (p.startsWith('~/')) {
    final String home = Platform.environment['HOME'] ?? '';
    if (home.isNotEmpty) p = '$home/${p.substring(2)}';
  }
  try {
    return File(p).existsSync() ? p : null;
  } catch (_) {
    return null;
  }
}

/// Native inline audio player:
/// - On Android/iOS: powered by `just_audio` with auth headers.
/// - On Linux/Desktop (where `just_audio` has no native plugin): powered by
///   `ffprobe` + `ffplay` (`-ss`, `-af atempo=...`) with `pw-play`/`paplay` fallback,
///   giving real Play/Pause, Seek, Speed (`1x–2x`), and duration with zero extra plugins.
class _InlineAudioPlayer extends StatefulWidget {
  const _InlineAudioPlayer({required this.resolved, required this.name});
  final ResolvedMedia resolved;
  final String name;

  @override
  State<_InlineAudioPlayer> createState() => _InlineAudioPlayerState();
}

class _InlineAudioPlayerState extends State<_InlineAudioPlayer> {
  static const List<double> _speeds = <double>[1.0, 1.25, 1.5, 2.0];

  // Mobile (`just_audio`) state
  AudioPlayer? _player;
  StreamSubscription<PlayerState>? _stateSub;
  StreamSubscription<Duration>? _posSub;
  StreamSubscription<Duration?>? _durSub;

  // Desktop (`ffplay` / `pw-play` / `paplay`) state
  Process? _desktopProc;
  Timer? _desktopTick;
  DateTime? _desktopTickAt;
  String? _desktopFilePath;
  File? _desktopTempFile;
  int _desktopGen = 0;

  bool _loading = false;
  bool _playing = false;
  Duration _position = Duration.zero;
  Duration _duration = Duration.zero;
  double _speed = 1.0;
  String? _error;

  void _pauseFromBus() {
    if (_isDesktopNoWebView) {
      if (_playing) _pauseDesktop();
      return;
    }
    final AudioPlayer? p = _player;
    if (p != null && p.playing) {
      unawaited(p.pause());
    }
  }

  // ---- Desktop native process backend (ffprobe + ffplay / pw-play / paplay) ----

  Future<String?> _ensureDesktopAudioFile() async {
    if (_desktopFilePath != null && File(_desktopFilePath!).existsSync()) {
      return _desktopFilePath;
    }
    final String? direct = _localDiskPathOf(widget.resolved.url);
    if (direct != null) {
      _desktopFilePath = direct;
      return direct;
    }
    // Remote URL or paired remote server `/chat/media`: download once to temp file.
    final http.Client client = http.Client();
    try {
      final http.Request req = http.Request('GET', Uri.parse(widget.resolved.url));
      if (widget.resolved.headers.isNotEmpty) req.headers.addAll(widget.resolved.headers);
      final http.StreamedResponse res = await client.send(req).timeout(const Duration(seconds: 30));
      if (res.statusCode < 200 || res.statusCode >= 300) return null;
      final String ext = _extOf(widget.name);
      final String suffix = ext.isEmpty ? 'audio' : ext;
      final File tmp = File(
        '${Directory.systemTemp.path}/comandos-audio-${DateTime.now().microsecondsSinceEpoch}.$suffix',
      );
      final IOSink sink = tmp.openWrite();
      await res.stream.pipe(sink);
      await sink.close();
      _desktopTempFile = tmp;
      _desktopFilePath = tmp.path;
      return tmp.path;
    } catch (_) {
      return null;
    } finally {
      client.close();
    }
  }

  Future<Duration?> _probeDesktopDuration(String path) async {
    try {
      final ProcessResult r = await Process.run(
        'ffprobe',
        <String>[
          '-v',
          'error',
          '-show_entries',
          'format=duration',
          '-of',
          'default=noprint_wrappers=1:nokey=1',
          path,
        ],
      ).timeout(const Duration(seconds: 5));
      if (r.exitCode == 0) {
        final double? secs = double.tryParse((r.stdout as String).trim());
        if (secs != null && secs.isFinite && secs > 0) {
          return Duration(milliseconds: (secs * 1000).round());
        }
      }
    } catch (_) {
      // Optional: duration stays unknown and playback still works.
    }
    return null;
  }

  void _killDesktopProc() {
    _desktopGen++;
    _desktopTick?.cancel();
    _desktopTick = null;
    _desktopTickAt = null;
    final Process? proc = _desktopProc;
    _desktopProc = null;
    if (proc != null) {
      try {
        proc.kill(ProcessSignal.sigterm);
      } catch (_) {}
    }
  }

  void _pauseDesktop() {
    _killDesktopProc();
    _ChatMediaBus.release(_pauseFromBus);
    if (mounted) {
      setState(() {
        _playing = false;
        _loading = false;
      });
    }
  }

  Future<void> _startDesktopFrom(Duration offset) async {
    _ChatMediaBus.claim(_pauseFromBus);
    _killDesktopProc();
    final int myGen = _desktopGen;

    setState(() {
      _loading = true;
      _error = null;
    });

    final String? path = await _ensureDesktopAudioFile();
    if (!mounted || myGen != _desktopGen) return;
    if (path == null) {
      setState(() {
        _loading = false;
        _playing = false;
        _error = 'No se encontró o no se pudo cargar el archivo de audio.';
      });
      return;
    }

    if (_duration == Duration.zero) {
      final Duration? probed = await _probeDesktopDuration(path);
      if (!mounted || myGen != _desktopGen) return;
      if (probed != null) setState(() => _duration = probed);
    }

    final double startSecs = offset.inMilliseconds / 1000.0;
    final String startStr = startSecs.toStringAsFixed(2);
    final List<String> ffplayArgs = <String>[
      '-nodisp',
      '-autoexit',
      '-loglevel',
      'error',
      if (startSecs > 0.05) ...<String>['-ss', startStr],
      if ((_speed - 1.0).abs() > 0.01) ...<String>['-af', 'atempo=$_speed'],
      path,
    ];

    Process? proc;
    for (final (String cmd, List<String> args) in <(String, List<String>)>[
      ('ffplay', ffplayArgs),
      ('pw-play', <String>[path]),
      ('paplay', <String>[path]),
    ]) {
      try {
        proc = await Process.start(cmd, args);
        break;
      } on ProcessException {
        continue;
      }
    }

    if (!mounted || myGen != _desktopGen) {
      proc?.kill(ProcessSignal.sigterm);
      return;
    }
    if (proc == null) {
      setState(() {
        _loading = false;
        _playing = false;
        _error = 'Instala ffplay, pw-play o paplay para reproducir audio.';
      });
      return;
    }

    _desktopProc = proc;
    _desktopTickAt = DateTime.now();
    setState(() {
      _position = offset;
      _loading = false;
      _playing = true;
    });

    _desktopTick = Timer.periodic(const Duration(milliseconds: 120), (_) {
      if (!mounted || myGen != _desktopGen || !_playing) return;
      final DateTime now = DateTime.now();
      final DateTime prev = _desktopTickAt ?? now;
      _desktopTickAt = now;
      final int deltaMs = ((now.difference(prev).inMilliseconds) * _speed).round();
      Duration nextPos = _position + Duration(milliseconds: deltaMs);
      if (_duration > Duration.zero && nextPos > _duration) nextPos = _duration;
      setState(() => _position = nextPos);
    });

    unawaited(proc.exitCode.then((int code) {
      if (!mounted || myGen != _desktopGen) return;
      _desktopTick?.cancel();
      _desktopTick = null;
      _desktopProc = null;
      _ChatMediaBus.release(_pauseFromBus);
      if (code == 0) {
        setState(() {
          _playing = false;
          _loading = false;
          _position = Duration.zero;
        });
      } else {
        setState(() {
          _playing = false;
          _loading = false;
          _error = 'No se pudo reproducir este audio (código $code).';
        });
      }
    }));
  }

  // ---- Unified controls (Desktop + Mobile) ----

  Future<void> _togglePlay() async {
    if (_loading) return;
    if (_isDesktopNoWebView) {
      if (_playing) {
        _pauseDesktop();
      } else {
        await _startDesktopFrom(_position);
      }
      return;
    }
    if (_playing && _player != null) {
      await _player!.pause();
      return;
    }
    _ChatMediaBus.claim(_pauseFromBus);
    if (_player == null) {
      setState(() {
        _loading = true;
        _error = null;
      });
      await ensureMediaAudioSession();
      final AudioPlayer p = AudioPlayer(
        handleInterruptions: true,
        androidApplyAudioAttributes: false,
        handleAudioSessionActivation: false,
      );
      await p.setAndroidAudioAttributes(kMediaAudioAttributes);
      _player = p;
      _stateSub = p.playerStateStream.listen((PlayerState s) {
        if (!mounted) return;
        if (s.processingState == ProcessingState.completed) {
          unawaited(p.seek(Duration.zero));
          unawaited(p.pause());
          setState(() {
            _playing = false;
            _loading = false;
          });
          return;
        }
        setState(() {
          _playing = s.playing;
          _loading = s.processingState == ProcessingState.loading ||
              s.processingState == ProcessingState.buffering;
        });
      });
      _posSub = p.positionStream.listen((Duration pos) {
        if (mounted) setState(() => _position = pos);
      });
      _durSub = p.durationStream.listen((Duration? d) {
        if (mounted && d != null) setState(() => _duration = d);
      });
      try {
        final AudioSource src = AudioSource.uri(
          Uri.parse(widget.resolved.url),
          headers: widget.resolved.headers.isEmpty ? null : widget.resolved.headers,
        );
        final Duration? d = await p.setAudioSource(src);
        if (!mounted) return;
        if (d != null) setState(() => _duration = d);
        await p.setSpeed(_speed);
        unawaited(p.play());
      } on Object {
        if (!mounted) return;
        await _disposePlayer();
        setState(() {
          _loading = false;
          _playing = false;
          _error = 'No se pudo reproducir este audio.';
        });
      }
      return;
    }
    try {
      unawaited(_player!.play());
    } on Object {
      if (mounted) setState(() => _error = 'Error al reanudar el audio.');
    }
  }

  Future<void> _seekTo(Duration target) async {
    setState(() => _position = target);
    if (_isDesktopNoWebView) {
      if (_playing) await _startDesktopFrom(target);
      return;
    }
    final AudioPlayer? p = _player;
    if (p != null) unawaited(p.seek(target));
  }

  Future<void> _cycleSpeed() async {
    final int idx = _speeds.indexOf(_speed);
    final double next = _speeds[(idx + 1) % _speeds.length];
    setState(() => _speed = next);
    if (_isDesktopNoWebView) {
      if (_playing) await _startDesktopFrom(_position);
      return;
    }
    if (_player != null) {
      try {
        await _player!.setSpeed(next);
      } catch (_) {}
    }
  }

  Future<void> _disposePlayer() async {
    _ChatMediaBus.release(_pauseFromBus);
    _killDesktopProc();
    final File? tmp = _desktopTempFile;
    _desktopTempFile = null;
    if (tmp != null) {
      unawaited(tmp.delete().catchError((Object _) => tmp));
    }
    await _stateSub?.cancel();
    await _posSub?.cancel();
    await _durSub?.cancel();
    _stateSub = null;
    _posSub = null;
    _durSub = null;
    final AudioPlayer? p = _player;
    _player = null;
    if (p != null) {
      try {
        await p.dispose();
      } catch (_) {}
    }
  }

  @override
  void dispose() {
    unawaited(_disposePlayer());
    super.dispose();
  }

  String _fmt(Duration d) {
    final int totalSec = d.inSeconds;
    final int m = totalSec ~/ 60;
    final int s = totalSec % 60;
    return '$m:${s.toString().padLeft(2, '0')}';
  }

  String _fmtSpeed(double s) => '${s == s.roundToDouble() ? s.toInt() : s}x';

  @override
  Widget build(BuildContext context) {
    final double maxMs = _duration.inMilliseconds > 0 ? _duration.inMilliseconds.toDouble() : 1.0;
    final double curMs = _position.inMilliseconds.clamp(0, maxMs.toInt()).toDouble();
    return Container(
      padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
      decoration: BoxDecoration(
        color: Orbita.panel2,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: _playing ? Orbita.brand.withValues(alpha: 0.6) : Orbita.line),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Row(
            children: <Widget>[
              SizedBox(
                width: 42,
                height: 42,
                child: Material(
                  color: Orbita.brand.withValues(alpha: 0.16),
                  shape: const CircleBorder(),
                  child: InkWell(
                    customBorder: const CircleBorder(),
                    onTap: _togglePlay,
                    child: Center(
                      child: _loading
                          ? const SizedBox(
                              width: 18,
                              height: 18,
                              child: CircularProgressIndicator(strokeWidth: 2, color: Orbita.brand),
                            )
                          : Icon(
                              _playing ? Icons.pause_rounded : Icons.play_arrow_rounded,
                              color: Orbita.brand,
                              size: 24,
                            ),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    Text(
                      widget.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600, color: Orbita.text),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      _duration > Duration.zero
                          ? '${_fmt(_position)} / ${_fmt(_duration)}'
                          : (_playing ? 'Reproduciendo · ${_fmt(_position)}' : 'Audio · toca para escuchar'),
                      style: const TextStyle(
                        fontSize: 11.5,
                        color: Orbita.dim,
                        fontFeatures: <FontFeature>[FontFeature.tabularFigures()],
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 6),
              InkWell(
                borderRadius: BorderRadius.circular(6),
                onTap: _cycleSpeed,
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                  decoration: BoxDecoration(
                    color: Orbita.panel,
                    borderRadius: BorderRadius.circular(6),
                    border: Border.all(color: Orbita.line),
                  ),
                  child: Text(
                    _fmtSpeed(_speed),
                    style: const TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600, color: Orbita.dim),
                  ),
                ),
              ),
            ],
          ),
          if (_duration > Duration.zero) ...<Widget>[
            SliderTheme(
              data: SliderTheme.of(context).copyWith(
                trackHeight: 3,
                thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
                overlayShape: const RoundSliderOverlayShape(overlayRadius: 14),
                activeTrackColor: Orbita.brand,
                inactiveTrackColor: Orbita.line,
                thumbColor: Orbita.brand,
              ),
              child: Slider(
                value: curMs,
                max: maxMs,
                onChanged: (double v) {
                  setState(() => _position = Duration(milliseconds: v.round()));
                },
                onChangeEnd: (double v) {
                  unawaited(_seekTo(Duration(milliseconds: v.round())));
                },
              ),
            ),
          ],
          if (_error != null)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(_error!, style: const TextStyle(fontSize: 12, color: Orbita.dim)),
            ),
        ],
      ),
    );
  }
}

/// Inline video button + comfortable expandable player right inside the chat.
/// On mobile: expands an inline authenticated HTML5 `<video>` player with
/// Expandir (fullscreen) and Ocultar controls.
/// On desktop (0% WebView): opens the native desktop viewer/system player.
class _InlineVideoSlot extends StatefulWidget {
  const _InlineVideoSlot({required this.resolved, required this.name});
  final ResolvedMedia resolved;
  final String name;

  @override
  State<_InlineVideoSlot> createState() => _InlineVideoSlotState();
}

class _InlineVideoSlotState extends State<_InlineVideoSlot> {
  bool _open = false;
  WebViewController? _web;

  void _closeInline() {
    _ChatMediaBus.release(_closeInline);
    final WebViewController? c = _web;
    _web = null;
    if (c != null) {
      unawaited(c.loadHtmlString('<!doctype html><title></title>'));
    }
    if (mounted) setState(() => _open = false);
  }

  Future<void> _openInline() async {
    if (_isDesktopNoWebView) {
      unawaited(MediaViewerPage.open(
        context,
        title: widget.name,
        kind: MediaKind.video,
        url: widget.resolved.url,
        server: widget.resolved.server,
        headers: widget.resolved.headers,
      ));
      return;
    }
    _ChatMediaBus.claim(_closeInline);
    final WebViewController c = WebViewController(
      onPermissionRequest: (WebViewPermissionRequest r) => r.deny(),
    );
    await c.setJavaScriptMode(JavaScriptMode.unrestricted);
    await c.setBackgroundColor(Colors.black);
    await c.setOnConsoleMessage((JavaScriptConsoleMessage _) {});
    final PairedServer? srv = widget.resolved.server;
    if (srv != null) {
      await WebViewCookieManager().setCookie(WebViewCookie(
        name: 'cc_token',
        value: srv.token,
        domain: srv.host,
        path: '/',
      ));
    }
    final String? baseUrl = srv?.baseUri.toString();
    await c.setNavigationDelegate(NavigationDelegate(
      onNavigationRequest: (NavigationRequest r) =>
          r.url == 'about:blank' ||
                  r.url.startsWith('data:') ||
                  (baseUrl != null && r.url.startsWith(baseUrl))
              ? NavigationDecision.navigate
              : NavigationDecision.prevent,
      onSslAuthError: (SslAuthError e) => e.cancel(),
      onHttpAuthRequest: (HttpAuthRequest r) => r.onCancel(),
    ));
    final String html = '<!doctype html><html><head>'
        '<meta name="viewport" content="width=device-width,initial-scale=1">'
        '<style>html,body{margin:0;width:100%;height:100%;background:#000;display:flex;align-items:center;justify-content:center;overflow:hidden}'
        'video{width:100%;height:100%;object-fit:contain;background:#000}</style>'
        '</head><body>'
        '<video src="${_attr(widget.resolved.url)}" controls autoplay playsinline preload="metadata"></video>'
        '</body></html>';
    await c.loadHtmlString(html, baseUrl: baseUrl);
    if (!mounted) {
      unawaited(c.loadHtmlString('<!doctype html><title></title>'));
      return;
    }
    setState(() {
      _web = c;
      _open = true;
    });
  }

  @override
  void dispose() {
    _ChatMediaBus.release(_closeInline);
    if (_web != null) {
      unawaited(_web!.loadHtmlString('<!doctype html><title></title>'));
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        _MediaTriggerPill(
          icon: Icons.play_circle_fill_rounded,
          label: 'Reproducir video',
          name: widget.name,
          open: _open,
          onTap: () {
            if (_open) {
              _closeInline();
            } else {
              unawaited(_openInline());
            }
          },
        ),
        if (_open && _web != null) ...<Widget>[
          const SizedBox(height: 8),
          Container(
            decoration: BoxDecoration(
              color: Colors.black,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: Orbita.line),
            ),
            clipBehavior: Clip.antiAlias,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Container(
                  color: Orbita.panel2,
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                  child: Row(
                    children: <Widget>[
                      Expanded(
                        child: Text(
                          widget.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: Orbita.text),
                        ),
                      ),
                      TextButton(
                        style: TextButton.styleFrom(
                          minimumSize: const Size(44, 30),
                          padding: const EdgeInsets.symmetric(horizontal: 8),
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        ),
                        onPressed: () {
                          _closeInline();
                          unawaited(MediaViewerPage.open(
                            context,
                            title: widget.name,
                            kind: MediaKind.video,
                            url: widget.resolved.url,
                            server: widget.resolved.server,
                            headers: widget.resolved.headers,
                          ));
                        },
                        child: const Text('Expandir', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600)),
                      ),
                      IconButton(
                        tooltip: 'Ocultar',
                        icon: const Icon(Icons.close_rounded, size: 18, color: Orbita.dim),
                        constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
                        padding: EdgeInsets.zero,
                        onPressed: _closeInline,
                      ),
                    ],
                  ),
                ),
                AspectRatio(
                  aspectRatio: 16 / 9,
                  child: WebViewWidget(
                    controller: _web!,
                    gestureRecognizers: <Factory<OneSequenceGestureRecognizer>>{
                      Factory<OneSequenceGestureRecognizer>(EagerGestureRecognizer.new),
                    },
                  ),
                ),
              ],
            ),
          ),
        ],
      ],
    );
  }
}

class _NetImage extends StatelessWidget {
  const _NetImage({required this.resolved, required this.name});
  final ResolvedMedia resolved;
  final String name;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(builder: (BuildContext context, BoxConstraints c) {
      final double w = c.maxWidth.isFinite ? c.maxWidth : 320;
      final double dpr = MediaQuery.devicePixelRatioOf(context);
      return Semantics(
        image: true,
        label: name,
        button: true,
        child: GestureDetector(
          onTap: () => Navigator.of(context).push(
            MaterialPageRoute<void>(
              builder: (_) => ImageViewerPage(
                url: resolved.url,
                title: name,
                headers: resolved.headers,
              ),
            ),
          ),
          child: Align(
            alignment: Alignment.centerLeft,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 360),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(12),
                child: Image.network(
                  resolved.url,
                  headers: resolved.headers.isEmpty ? null : resolved.headers,
                  cacheWidth: (w * dpr).round(),
                  fit: BoxFit.contain,
                  gaplessPlayback: true,
                  semanticLabel: name,
                  loadingBuilder: (BuildContext _, Widget child, ImageChunkEvent? p) => p == null
                      ? child
                      : Container(
                          width: w,
                          height: 140,
                          color: Orbita.panel2,
                          alignment: Alignment.center,
                          child: const Text('Cargando imagen…', style: TextStyle(fontSize: 11.5, color: Orbita.faint)),
                        ),
                  errorBuilder: (_, _, _) => _MediaCard(
                    icon: Icons.broken_image_outlined,
                    kind: 'Imagen',
                    name: 'No se pudo cargar · $name',
                    action: '',
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    });
  }
}

class _MediaCard extends StatelessWidget {
  const _MediaCard({required this.icon, required this.kind, required this.name, required this.action, this.onTap});
  final IconData icon;
  final String kind;
  final String name;
  final String action;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: Orbita.panel2,
      borderRadius: BorderRadius.circular(12),
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
          decoration: BoxDecoration(borderRadius: BorderRadius.circular(12), border: Border.all(color: Orbita.line)),
          child: Row(
            children: <Widget>[
              Icon(icon, size: 30, color: onTap == null ? Orbita.faint : Orbita.brand),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    Text(kind, style: const TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600, color: Orbita.faint, letterSpacing: .3)),
                    Text(name, maxLines: 2, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 14, color: Orbita.text)),
                  ],
                ),
              ),
              if (action.isNotEmpty) ...<Widget>[
                const SizedBox(width: 8),
                Text(action, style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600, color: Orbita.brand)),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// A Mermaid block: a card that opens the drawn diagram full screen (zoom and
/// pan, 100% native on desktop without WebView); the code stays under it.
class MermaidCard extends StatelessWidget {
  const MermaidCard(this.code, {super.key});
  final String code;

  @override
  Widget build(BuildContext context) {
    final String first = code.trimLeft().split('\n').first.trim();
    final String type = first.split(RegExp(r'\s+')).first;
    return _MediaCard(
      icon: Icons.account_tree_rounded,
      kind: 'Diagrama Mermaid',
      name: type.isEmpty ? 'diagrama' : type,
      action: 'Ver diagrama',
      onTap: () => MediaViewerPage.open(context, title: 'Diagrama', mermaid: code),
    );
  }
}
