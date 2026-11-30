import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:path_provider/path_provider.dart';

import '../../core/api/api_client.dart';
import '../../core/api/api_errors.dart';
import '../../core/locator.dart';
import '../../core/polling/poller.dart';

// Each session's project icon (crates/comandos-server/src/dash/native/project_icons.rs):
// `GET /project-icons` names, per tmux session, the key of the project's icon file
// (or null), its two letters, its `mono` color, its `tint` and whether the icon is
// `full` (fills its square) or a bare logo; `POST /project-icon
// {"k"}` hands the file as a `data:` URL. A key changes when the file does, so an
// image is fetched once per key and kept (in memory and on disk).

/// `#rrggbb` → [Color]; null for anything else.
Color? parseHexColor(Object? value) {
  if (value is! String || value.length != 7 || !value.startsWith('#')) return null;
  final int? rgb = int.tryParse(value.substring(1), radix: 16);
  return rgb == null ? null : Color(0xFF000000 | rgb);
}

/// How one session's project shows itself.
@immutable
class ProjectLook {
  const ProjectLook({
    this.key,
    this.project = '',
    this.letters = '',
    this.mono = fallbackMono,
    this.tint,
    this.full = true,
    this.dark = false,
  });

  /// Key of the icon file, or null when the project has none.
  final String? key;
  final String project;

  /// Two letters shown on [mono] without an icon («RE» for Relotto).
  final String letters;
  final Color mono;

  /// The icon's own color (rows and tabs take it when Ajustes asks); null when the
  /// server's was not a color.
  final Color? tint;

  /// «H · como Android»: the icon has its own background and fills its square
  /// edge to edge. False for a bare (transparent) logo, drawn smaller on a square
  /// of the project's color. An older server says nothing: full.
  final bool full;

  /// A bare logo drawn in dark ink: it goes on a light square, not a dark one.
  final bool dark;

  /// The web's fallback when `mono` is not a real color.
  static const Color fallbackMono = Color(0xFF3A4256);

  static ProjectLook? tryParse(Object? json) {
    if (json is! Map) return null;
    final Object? k = json['k'];
    final Object? project = json['project'];
    final Object? letters = json['letters'];
    return ProjectLook(
      key: k is String && k.isNotEmpty ? k : null,
      project: project is String ? project : '',
      letters: letters is String ? letters : '',
      mono: parseHexColor(json['mono']) ?? fallbackMono,
      tint: parseHexColor(json['tint']),
      full: json['full'] != false,
      dark: json['dark'] == true,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is ProjectLook &&
      other.key == key &&
      other.project == project &&
      other.letters == letters &&
      other.mono == mono &&
      other.tint == tint &&
      other.full == full &&
      other.dark == dark;

  @override
  int get hashCode => Object.hash(key, project, letters, mono, tint, full, dark);
}

/// One icon file: PNG and ICO go to `Image.memory`, SVG to `SvgPicture.memory`.
@immutable
class ProjectImage {
  const ProjectImage(this.bytes, {required this.svg});

  final Uint8List bytes;
  final bool svg;

  /// From the server's `data:image/…;base64,…`; null for anything else.
  static ProjectImage? fromDataUrl(Object? src) {
    if (src is! String || !src.startsWith('data:image/')) return null;
    try {
      final UriData data = UriData.parse(src);
      final Uint8List bytes = data.contentAsBytes();
      if (bytes.isEmpty) return null;
      return ProjectImage(bytes, svg: data.mimeType.startsWith('image/svg'));
    } on FormatException {
      return null;
    }
  }
}

/// Where fetched icons survive a cold start.
abstract interface class ProjectIconDisk {
  Future<ProjectImage?> read(String key);
  Future<void> write(String key, ProjectImage image);
}

/// `<app support>/project-icons/<key>.svg|.img`. Best effort: any failure is a miss.
class FileProjectIconDisk implements ProjectIconDisk {
  FileProjectIconDisk({Future<String> Function()? root}) : _root = root;

  final Future<String> Function()? _root;
  Future<String>? _dir;

  Future<String> _folder() => _dir ??= () async {
        final String base = _root != null ? await _root() : (await getApplicationSupportDirectory()).path;
        return '$base/project-icons';
      }();

  static String? _name(String key) {
    final String safe = key.replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '_');
    return safe.isEmpty ? null : safe;
  }

  @override
  Future<ProjectImage?> read(String key) async {
    final String? name = _name(key);
    if (name == null) return null;
    try {
      final String dir = await _folder();
      for (final bool svg in const <bool>[true, false]) {
        final File f = File('$dir/$name.${svg ? 'svg' : 'img'}');
        if (await f.exists()) {
          final Uint8List bytes = await f.readAsBytes();
          if (bytes.isNotEmpty) return ProjectImage(bytes, svg: svg);
        }
      }
    } catch (_) {
      // A miss: the image is fetched again.
    }
    return null;
  }

  @override
  Future<void> write(String key, ProjectImage image) async {
    final String? name = _name(key);
    if (name == null) return;
    try {
      final String dir = await _folder();
      await Directory(dir).create(recursive: true);
      final String path = '$dir/$name.${image.svg ? 'svg' : 'img'}';
      final File tmp = File('$path.tmp');
      await tmp.writeAsBytes(image.bytes, flush: true);
      await tmp.rename(path);
    } catch (_) {
      // Best effort: kept in memory anyway.
    }
  }
}

/// Polls `/project-icons` every 30 s while the app is visible and fetches each icon
/// key it does not have yet. Notifies only when something drawn changed. Registered
/// in `bootstrap.dart`; the shell turns it on and off with [setVisible].
class ProjectIcons extends ChangeNotifier {
  ProjectIcons(this._api, {ProjectIconDisk? disk}) : _disk = disk {
    _poller = Poller(interval: interval, task: _tick);
  }

  static const Duration interval = Duration(seconds: 30);

  /// The app-wide instance, if one is registered.
  static ProjectIcons? get current => sl.maybe<ProjectIcons>();

  final ComandosApi? Function() _api;
  final ProjectIconDisk? _disk;
  late final Poller _poller;

  bool _tint = false;
  Map<String, ProjectLook> _looks = const <String, ProjectLook>{};
  final Map<String, ProjectImage> _images = <String, ProjectImage>{};

  /// Keys the desktop no longer has (404): not asked again while listed.
  final Set<String> _gone = <String>{};
  bool _visible = false;
  bool _disposed = false;

  /// Ajustes › teñido: tabs and rows take their project's color.
  bool get tint => _tint;

  /// The look of [session], if the desktop named one.
  ProjectLook? look(String session) => _looks[session];

  /// The icon of [look], once fetched.
  ProjectImage? image(ProjectLook? look) => look?.key == null ? null : _images[look!.key];

  /// [look]'s tint when Ajustes turned tinting on, else null.
  Color? tintOf(ProjectLook? look) => _tint ? look?.tint : null;

  /// Starts/stops polling. Polling runs only while visible.
  void setVisible(bool visible) {
    if (_visible == visible) return;
    _visible = visible;
    if (visible) {
      _poller.start();
    } else {
      _poller.stop();
    }
  }

  /// Network came back.
  void poke() => _poller.poke();

  /// Test hook: what a poll would have loaded.
  @visibleForTesting
  void seed({
    bool tint = false,
    Map<String, ProjectLook> looks = const <String, ProjectLook>{},
    Map<String, ProjectImage> images = const <String, ProjectImage>{},
  }) {
    _tint = tint;
    _looks = Map<String, ProjectLook>.of(looks);
    _images
      ..clear()
      ..addAll(images);
    notifyListeners();
  }

  Future<Duration?> _tick() async {
    final ComandosApi? api = _api();
    if (api == null) return const Duration(seconds: 10);
    try {
      final ApiResponse r = await api.requestOk('GET', '/project-icons');
      final Map<String, Object?> m = r.map;
      final Map<String, ProjectLook> looks = <String, ProjectLook>{};
      final Object? icons = m['icons'];
      if (icons is Map) {
        for (final MapEntry<Object?, Object?> e in icons.entries) {
          final ProjectLook? look = ProjectLook.tryParse(e.value);
          if (e.key is String && look != null) looks[e.key! as String] = look;
        }
      }
      final bool tint = m['tint'] == true;
      bool changed = tint != _tint || !mapEquals(looks, _looks);
      _tint = tint;
      _looks = looks;
      final Set<String> keys = <String>{
        for (final ProjectLook l in looks.values)
          if (l.key != null) l.key!,
      };
      _images.removeWhere((String k, ProjectImage _) => !keys.contains(k));
      _gone.removeWhere((String k) => !keys.contains(k));
      if (changed && !_disposed) notifyListeners();
      changed = false;
      try {
        for (final String k in keys) {
          if (_disposed) break;
          if (_images.containsKey(k) || _gone.contains(k)) continue;
          final ProjectImage? img = await _load(api, k);
          if (img == null) continue;
          _images[k] = img;
          changed = true;
        }
      } finally {
        // What arrived before a failure shows anyway; the rest comes next round.
        if (changed && !_disposed) notifyListeners();
      }
      return null;
    } on NotFoundException {
      // A desktop without the route: ask again much later.
      return const Duration(minutes: 5);
    } catch (_) {
      // Offline or a bad answer: the last looks stay; next round as usual.
      return null;
    }
  }

  /// The image of key [k]: from disk, else `POST /project-icon`. Null when gone or
  /// not an image (the letters show instead).
  Future<ProjectImage?> _load(ComandosApi api, String k) async {
    final ProjectImage? kept = await _disk?.read(k);
    if (kept != null) return kept;
    final ApiResponse r = await api.request('POST', '/project-icon', body: <String, Object?>{'k': k});
    if (r.status == 404) {
      _gone.add(k);
      return null;
    }
    if (!r.ok) throw exceptionFor(r);
    final ProjectImage? img = ProjectImage.fromDataUrl(r.map['src']);
    if (img == null) {
      _gone.add(k);
      return null;
    }
    unawaited(_disk?.write(k, img));
    return img;
  }

  @override
  void dispose() {
    _disposed = true;
    _poller.stop();
    super.dispose();
  }
}

/// Builds [builder] with the app's [ProjectIcons], again whenever they change; once
/// with null when none is registered (tests, before boot).
class ProjectIconsBuilder extends StatelessWidget {
  const ProjectIconsBuilder({super.key, required this.builder});

  final Widget Function(BuildContext context, ProjectIcons? icons) builder;

  @override
  Widget build(BuildContext context) {
    final ProjectIcons? icons = ProjectIcons.current;
    if (icons == null) return builder(context, null);
    return ListenableBuilder(listenable: icons, builder: (BuildContext context, Widget? _) => builder(context, icons));
  }
}
