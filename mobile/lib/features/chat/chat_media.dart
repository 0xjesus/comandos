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
import 'package:webview_flutter/webview_flutter.dart';

import '../../ui/palettes.dart';
import '../../ui/theme.dart';

/// True on desktop OSes (Linux/macOS/Windows) where WebKit/WebView is strictly
/// forbidden (0% WebKit).
bool get _isDesktopNoWebView =>
    !kIsWeb && (Platform.isLinux || Platform.isMacOS || Platform.isWindows);

/// What an internet address can be drawn as in the chat
/// (`comandos_core::chat_markdown::Media`).
enum MediaKind { image, video, pdf }

/// The media an http(s) address points to, by its extension (query and
/// fragment aside), as the web and the desktop decide it. Files on the computer
/// are never drawn: only internet addresses (and local `/chat/media?path=` URLs).
MediaKind? mediaOf(String url) {
  final String lower = url.trim().toLowerCase();
  if (!(lower.startsWith('https://') ||
      lower.startsWith('http://') ||
      lower.startsWith('/chat/media?'))) {
    return null;
  }
  final String path = lower.split(RegExp(r'[?#]')).first;
  if (lower.startsWith('/chat/media?')) return MediaKind.image;
  final int dot = path.lastIndexOf('.');
  final String ext = dot < 0 ? '' : path.substring(dot + 1);
  return switch (ext) {
    'png' || 'jpg' || 'jpeg' || 'gif' || 'webp' || 'avif' || 'svg' || 'bmp' => MediaKind.image,
    'mp4' || 'webm' || 'mov' || 'm4v' || 'ogv' => MediaKind.video,
    'pdf' => MediaKind.pdf,
    _ => null,
  };
}

/// Media found in a block of text: what it is, where, and its alt/link text.
class MediaRef {
  const MediaRef(this.kind, this.url, this.alt);
  final MediaKind kind;
  final String url;
  final String alt;
}

String _fileName(String url) {
  final String last = url.split(RegExp(r'[?#]')).first.split('/').last;
  return last.isEmpty ? url : Uri.decodeComponent(last.replaceAll('+', ' '));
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
String viewerHtml(MediaKind? kind, {String url = '', String mermaid = ''}) {
  if (kind == MediaKind.image) {
    return '<!doctype html><html><head>$_style</head><body><div id="out">'
        '<img src="${_attr(url)}" referrerpolicy="no-referrer" style="max-width:100%;height:auto"></div></body></html>';
  }
  if (kind == MediaKind.video) {
    return '<!doctype html><html><head>$_style</head><body><div id="out">'
        '<video src="${_attr(url)}" controls playsinline preload="metadata"></video></div></body></html>';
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
  const MediaViewerPage({super.key, required this.title, this.kind, this.url = '', this.mermaid = ''});

  final String title;

  /// Null: a Mermaid diagram ([mermaid] is its code).
  final MediaKind? kind;
  final String url;
  final String mermaid;

  static Future<void> open(
    BuildContext context, {
    required String title,
    MediaKind? kind,
    String url = '',
    String mermaid = '',
  }) =>
      Navigator.of(context).push(MaterialPageRoute<void>(
        builder: (_) => MediaViewerPage(title: title, kind: kind, url: url, mermaid: mermaid),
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
    await c.setNavigationDelegate(NavigationDelegate(
      onNavigationRequest: (NavigationRequest r) =>
          r.url == 'about:blank' || r.url.startsWith('data:') ? NavigationDecision.navigate : NavigationDecision.prevent,
      onPageFinished: (String _) {
        if (!_loaded) {
          _loaded = true;
          if (widget.kind == MediaKind.pdf) unawaited(_sendPdfToMobileWebView());
        }
      },
      onSslAuthError: (SslAuthError e) => e.cancel(),
      onHttpAuthRequest: (HttpAuthRequest r) => r.onCancel(),
    ));
    await c.loadHtmlString(viewerHtml(widget.kind, url: widget.url, mermaid: widget.mermaid));
  }

  Future<void> _sendPdfToMobileWebView() async {
    final WebViewController? c = _web;
    if (c == null) return;
    String? why;
    try {
      final http.Client client = http.Client();
      try {
        final http.StreamedResponse r =
            await client.send(http.Request('GET', Uri.parse(widget.url))).timeout(const Duration(seconds: 30));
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
  });

  final String title;
  final MediaKind? kind;
  final String url;
  final String mermaid;

  Future<void> _openSystem(String target) async {
    try {
      final String cmd = Platform.isMacOS
          ? 'open'
          : Platform.isWindows
              ? 'cmd'
              : 'xdg-open';
      final List<String> args = Platform.isWindows ? <String>['/c', 'start', '', target] : <String>[target];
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
              child: url.toLowerCase().split(RegExp(r'[?#]')).first.endsWith('.svg')
                  ? SvgPicture.network(url, fit: BoxFit.contain)
                  : Image.network(url, fit: BoxFit.contain, errorBuilder: (_, _, _) => const _Broken('No se pudo cargar la imagen.')),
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
  const ImageViewerPage({super.key, required this.url, required this.title});
  final String url;
  final String title;

  @override
  Widget build(BuildContext context) => Scaffold(
        backgroundColor: Colors.black,
        appBar: AppBar(
          backgroundColor: Colors.black,
          foregroundColor: Colors.white,
          title: Text(title, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 15)),
        ),
        body: InteractiveViewer(
          maxScale: 8,
          child: Center(
            child: Image.network(url, fit: BoxFit.contain, errorBuilder: (_, _, _) => const _Broken('No se pudo cargar la imagen.')),
          ),
        ),
      );
}

class _Broken extends StatelessWidget {
  const _Broken(this.text);
  final String text;
  @override
  Widget build(BuildContext context) =>
      Padding(padding: const EdgeInsets.all(12), child: Text(text, style: const TextStyle(color: Orbita.dim, fontSize: 13)));
}

/// One piece of media under the text that names it: internet images (GIFs
/// move) drawn in place and decoded at the size they are shown; videos, PDFs
/// and SVGs as a card that opens them full screen.
class MediaPreview extends StatelessWidget {
  const MediaPreview(this.media, {super.key});
  final MediaRef media;

  @override
  Widget build(BuildContext context) {
    final MediaRef m = media;
    final String name = m.alt.isNotEmpty && m.alt != m.url ? m.alt : _fileName(m.url);
    if (m.kind == MediaKind.image && !m.url.toLowerCase().split(RegExp(r'[?#]')).first.endsWith('.svg')) {
      return _NetImage(url: m.url, name: name);
    }
    final (IconData icon, String label, String action) = switch (m.kind) {
      MediaKind.video => (Icons.play_circle_fill_rounded, 'Video', 'Reproducir'),
      MediaKind.pdf => (Icons.picture_as_pdf_rounded, 'PDF', 'Abrir'),
      MediaKind.image => (Icons.image_rounded, 'Imagen SVG', 'Ver'),
    };
    return _MediaCard(
      icon: icon,
      kind: label,
      name: name,
      action: action,
      onTap: () => MediaViewerPage.open(
        context,
        title: name,
        kind: m.kind,
        url: m.url,
      ),
    );
  }
}

class _NetImage extends StatelessWidget {
  const _NetImage({required this.url, required this.name});
  final String url;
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
          onTap: () => Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => ImageViewerPage(url: url, title: name))),
          child: Align(
            alignment: Alignment.centerLeft,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 360),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(12),
                child: Image.network(
                  url,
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
