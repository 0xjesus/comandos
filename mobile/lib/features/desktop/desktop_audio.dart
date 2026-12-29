import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../../core/api/api_client.dart';
import '../../core/connection.dart';
import '../../core/locator.dart';
import 'desktop_api.dart';

/// Native Linux/Desktop audio (TTS via `/tts` + `pw-play`/`paplay`, STT via
/// `pw-record`/`arecord` + `/stt`) and desktop file-picker / file-manager helpers.
/// Zero WebView, zero mobile-only plugins.
class DesktopAudio {
  DesktopAudio._();

  static final DesktopAudio instance = DesktopAudio._();

  final ValueNotifier<bool> speaking = ValueNotifier<bool>(false);
  final ValueNotifier<bool> recording = ValueNotifier<bool>(false);

  Process? _playProc;
  Process? _recProc;
  File? _recFile;

  /// Synthesizes [text] via `POST /tts` and plays via `pw-play` / `paplay` / `ffplay`.
  Future<String?> speak(String text) async {
    final String clean = text.trim();
    if (clean.isEmpty) return 'Nada que leer.';
    final ComandosApi? raw = sl.maybe<Connection>()?.api;
    if (raw == null) return 'Sin conexión al servidor.';

    await stopSpeaking();
    speaking.value = true;
    File? tmp;
    try {
      final Uint8List bytes = await DesktopApi(raw).tts(text: clean);
      final Directory dir = Directory.systemTemp;
      tmp = File('${dir.path}/comandos-tts-${DateTime.now().millisecondsSinceEpoch}.mp3');
      await tmp.writeAsBytes(bytes, flush: true);

      final Process? p = await _startPlayer(tmp.path);
      if (p == null) return 'Instala pw-play, paplay o ffplay para reproducir audio.';
      _playProc = p;
      await p.exitCode;
      return null;
    } catch (e) {
      return 'No se pudo leer en voz alta: $e';
    } finally {
      _playProc = null;
      speaking.value = false;
      if (tmp != null) unawaited(tmp.delete().catchError((Object _) => tmp!));
    }
  }

  Future<void> stopSpeaking() async {
    final Process? p = _playProc;
    _playProc = null;
    if (p != null) {
      try {
        p.kill();
      } catch (_) {}
    }
    speaking.value = false;
  }

  Future<Process?> _startPlayer(String path) async {
    final List<(String, List<String>)> players = Platform.isMacOS
        ? <(String, List<String>)>[
            ('/usr/bin/afplay', <String>[path]),
            ('afplay', <String>[path]),
            ('ffplay', <String>['-nodisp', '-autoexit', '-loglevel', 'quiet', path]),
          ]
        : <(String, List<String>)>[
            ('pw-play', <String>[path]),
            ('paplay', <String>[path]),
            ('ffplay', <String>['-nodisp', '-autoexit', '-loglevel', 'quiet', path]),
          ];
    for (final (String cmd, List<String> args) in players) {
      try {
        return await Process.start(cmd, args);
      } on ProcessException {
        continue;
      }
    }
    return null;
  }

  /// Begins recording WAV audio from the desktop microphone (`pw-record` / `arecord` / macOS `rec` / `ffmpeg`).
  Future<String?> startRecording() async {
    if (recording.value) return null;
    final File file = File('${Directory.systemTemp.path}/comandos-stt-${DateTime.now().millisecondsSinceEpoch}.wav');
    Process? proc;
    final List<(String, List<String>)> recorders = Platform.isMacOS
        ? <(String, List<String>)>[
            ('/opt/homebrew/bin/rec', <String>['-r', '16000', '-c', '1', '-b', '16', file.path]),
            ('/usr/local/bin/rec', <String>['-r', '16000', '-c', '1', '-b', '16', file.path]),
            ('rec', <String>['-r', '16000', '-c', '1', '-b', '16', file.path]),
            ('/opt/homebrew/bin/ffmpeg', <String>['-y', '-f', 'avfoundation', '-i', ':0', '-ar', '16000', '-ac', '1', file.path]),
            ('/usr/local/bin/ffmpeg', <String>['-y', '-f', 'avfoundation', '-i', ':0', '-ar', '16000', '-ac', '1', file.path]),
            ('ffmpeg', <String>['-y', '-f', 'avfoundation', '-i', ':0', '-ar', '16000', '-ac', '1', file.path]),
          ]
        : <(String, List<String>)>[
            ('pw-record', <String>['--rate', '16000', '--channels', '1', file.path]),
            ('arecord', <String>['-f', 'S16_LE', '-r', '16000', '-c', '1', file.path]),
          ];
    for (final (String cmd, List<String> args) in recorders) {
      try {
        proc = await Process.start(cmd, args);
        break;
      } on ProcessException {
        continue;
      }
    }
    if (proc == null) {
      return Platform.isMacOS
          ? 'Instala sox (brew install sox) o ffmpeg para dictar en macOS.'
          : 'Instala pw-record o arecord para dictar.';
    }
    _recProc = proc;
    _recFile = file;
    recording.value = true;
    return null;
  }

  /// Stops recording, sends WAV bytes to `POST /stt`, and returns `(text, error)`.
  Future<({String text, String? error})> stopAndTranscribe({String language = 'es'}) async {
    final Process? proc = _recProc;
    final File? file = _recFile;
    _recProc = null;
    _recFile = null;
    recording.value = false;
    if (proc == null || file == null) return (text: '', error: null);
    try {
      proc.kill(ProcessSignal.sigint);
      await proc.exitCode.timeout(const Duration(seconds: 2), onTimeout: () {
        proc.kill(ProcessSignal.sigkill);
        return -1;
      });
      if (!await file.exists()) return (text: '', error: 'No se capturó audio.');
      final Uint8List wav = await file.readAsBytes();
      if (wav.length < 100) return (text: '', error: 'Grabación demasiado corta.');
      final ComandosApi? raw = sl.maybe<Connection>()?.api;
      if (raw == null) return (text: '', error: 'Sin conexión al servidor.');
      final String text = await DesktopApi(raw).stt(audio: wav, format: 'wav', language: language);
      return (text: text.trim(), error: null);
    } catch (e) {
      return (text: '', error: 'Error transcribiendo: $e');
    } finally {
      unawaited(file.delete().catchError((Object _) => file));
    }
  }

  /// Opens native desktop file picker (`osascript` on macOS, `zenity` / `kdialog` on Linux).
  static Future<String?> pickLocalFile() async {
    if (Platform.isMacOS) {
      try {
        final ProcessResult res = await Process.run('/usr/bin/osascript', const <String>[
          '-e',
          'POSIX path of (choose file with prompt "Adjuntar archivo a ComandOS")',
        ]);
        if (res.exitCode == 0) {
          final String out = (res.stdout as String).trim();
          if (out.isNotEmpty) return out;
        }
      } catch (_) {}
      return null;
    }
    for (final (String cmd, List<String> args) in <(String, List<String>)>[
      ('zenity', const <String>['--file-selection', '--title=Adjuntar archivo a ComandOS']),
      ('kdialog', const <String>['--getopenfilename', '.']),
    ]) {
      try {
        final ProcessResult res = await Process.run(cmd, args);
        if (res.exitCode == 0) {
          final String out = (res.stdout as String).trim();
          if (out.isNotEmpty) return out;
        }
        return null;
      } on ProcessException {
        continue;
      }
    }
    return null;
  }

  /// Checks if the system clipboard currently holds an image (`osascript` on
  /// macOS, `wl-paste` / `xclip` on Linux), saves it to a temporary file, and
  /// returns its absolute path — or `null` if the clipboard does not hold an
  /// image (so normal text paste proceeds).
  static Future<String?> pasteClipboardImage() async {
    if (Platform.isMacOS) {
      final String outPath =
          '${Directory.systemTemp.path}/comandos-clip-${DateTime.now().millisecondsSinceEpoch}.png';
      try {
        final ProcessResult res = await Process.run('/usr/bin/osascript', <String>[
          '-e',
          'try\n'
              'set pngData to the clipboard as «class PNGf»\n'
              'set f to open for access POSIX file "$outPath" with write permission\n'
              'set eof f to 0\n'
              'write pngData to f\n'
              'close access f\n'
              'return "OK"\n'
              'on error\n'
              'return ""\n'
              'end try',
        ]).timeout(const Duration(seconds: 2));
        if (res.exitCode == 0 && (res.stdout as String).trim() == 'OK') {
          final File f = File(outPath);
          if (await f.exists() && await f.length() >= 16) return outPath;
        }
      } catch (_) {}
      return null;
    }
    if (!Platform.isLinux) return null;
    final bool isWayland = (Platform.environment['WAYLAND_DISPLAY'] ?? '').isNotEmpty;
    final List<String> mimes = const <String>['image/png', 'image/jpeg', 'image/webp'];

    Future<String?> tryWayland() async {
      try {
        final ProcessResult list = await Process.run('wl-paste', const <String>['--list-types'])
            .timeout(const Duration(milliseconds: 800));
        if (list.exitCode != 0) return null;
        final String types = (list.stdout as String?) ?? '';
        String? mime;
        for (final String m in mimes) {
          if (types.contains(m)) {
            mime = m;
            break;
          }
        }
        if (mime == null) return null;
        final ProcessResult raw = await Process.run(
          'wl-paste',
          <String>['--no-newline', '--type', mime],
          stdoutEncoding: null,
        ).timeout(const Duration(seconds: 2));
        if (raw.exitCode != 0 || raw.stdout is! List<int>) return null;
        final List<int> bytes = raw.stdout as List<int>;
        if (bytes.length < 16) return null;
        final String ext = mime == 'image/jpeg' ? 'jpg' : (mime == 'image/webp' ? 'webp' : 'png');
        final File out = File('${Directory.systemTemp.path}/comandos-clip-${DateTime.now().millisecondsSinceEpoch}.$ext');
        await out.writeAsBytes(bytes, flush: true);
        return out.path;
      } catch (_) {
        return null;
      }
    }

    Future<String?> tryX11() async {
      try {
        final ProcessResult list = await Process.run(
          'xclip',
          const <String>['-selection', 'clipboard', '-t', 'TARGETS', '-o'],
        ).timeout(const Duration(milliseconds: 800));
        if (list.exitCode != 0) return null;
        final String types = (list.stdout as String?) ?? '';
        String? mime;
        for (final String m in mimes) {
          if (types.contains(m)) {
            mime = m;
            break;
          }
        }
        if (mime == null) return null;
        final ProcessResult raw = await Process.run(
          'xclip',
          <String>['-selection', 'clipboard', '-t', mime, '-o'],
          stdoutEncoding: null,
        ).timeout(const Duration(seconds: 2));
        if (raw.exitCode != 0 || raw.stdout is! List<int>) return null;
        final List<int> bytes = raw.stdout as List<int>;
        if (bytes.length < 16) return null;
        final String ext = mime == 'image/jpeg' ? 'jpg' : (mime == 'image/webp' ? 'webp' : 'png');
        final File out = File('${Directory.systemTemp.path}/comandos-clip-${DateTime.now().millisecondsSinceEpoch}.$ext');
        await out.writeAsBytes(bytes, flush: true);
        return out.path;
      } catch (_) {
        return null;
      }
    }

    if (isWayland) {
      final String? w = await tryWayland();
      if (w != null) return w;
    }
    return tryX11();
  }

  /// Resolves `file://`, `~/`, and strips `#L..` / `:line[:col|-end]` suffixes.
  static String resolveLocalPath(String target) {
    String resolved = target.trim();
    if (resolved.startsWith('file://')) {
      final int hash = resolved.indexOf('#');
      final String withoutFrag = hash > 0 ? resolved.substring(0, hash) : resolved;
      try {
        resolved = Uri.parse(withoutFrag).toFilePath();
      } catch (_) {
        resolved = withoutFrag.substring(7);
      }
    }
    final int hash = resolved.indexOf('#');
    if (hash > 0 && !resolved.startsWith('http://') && !resolved.startsWith('https://')) {
      resolved = resolved.substring(0, hash);
    }
    final RegExpMatch? m = RegExp(r'^((?:/|~/)[^:\s]+):\d+(?:[:\-]\d+)?$').firstMatch(resolved);
    if (m != null) resolved = m.group(1)!;
    if (resolved == '~' || resolved.startsWith('~/')) {
      final String home = Platform.environment['HOME'] ?? '';
      if (home.isNotEmpty) {
        resolved = resolved == '~' ? home : '$home${resolved.substring(1)}';
      }
    }
    return resolved;
  }

  /// Opens a URL or local file/directory in the desktop's default handler (`xdg-open`).
  static Future<bool> openExternal(String target) async {
    try {
      final String trimmed = target.trim();
      final bool isWeb = trimmed.startsWith('http://') ||
          trimmed.startsWith('https://') ||
          trimmed.startsWith('mailto:');
      final String resolved = isWeb ? trimmed : resolveLocalPath(trimmed);
      final String cmd = Platform.isMacOS
          ? 'open'
          : Platform.isWindows
              ? 'cmd'
              : 'xdg-open';
      final List<String> args = Platform.isWindows ? <String>['/c', 'start', '', resolved] : <String>[resolved];
      await Process.start(cmd, args, mode: ProcessStartMode.detached);
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Opens the containing folder of [target] (or [target] itself if it is already a directory).
  static Future<bool> openParentFolder(String target) async {
    final String resolved = resolveLocalPath(target);
    if (resolved.isEmpty) return false;
    try {
      final FileSystemEntityType kind = FileSystemEntity.typeSync(resolved);
      if (kind == FileSystemEntityType.directory) {
        return openExternal(resolved);
      }
      final String parent = File(resolved).parent.path;
      return openExternal(parent.isNotEmpty ? parent : resolved);
    } catch (_) {
      return openExternal(resolved);
    }
  }
}
