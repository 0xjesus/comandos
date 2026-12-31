import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:path_provider/path_provider.dart';

/// Supported UI language override (`null` = follow OS locale, falling back to
/// English for non-Spanish locales so global contributors and reviewers get
/// English out of the box).
enum AppLanguage {
  system,
  en,
  es,
}

class LocaleController extends ValueNotifier<AppLanguage> {
  LocaleController._() : super(AppLanguage.system);

  static final LocaleController instance = LocaleController._();

  static const List<Locale> supportedLocales = <Locale>[
    Locale('en'),
    Locale('es'),
  ];

  bool _loaded = false;

  Locale? get localeOverride => switch (value) {
        AppLanguage.system => null,
        AppLanguage.en => const Locale('en'),
        AppLanguage.es => const Locale('es'),
      };

  static Locale resolveLocale(
    Locale? deviceLocale,
    Iterable<Locale> supported,
  ) {
    if (deviceLocale != null &&
        deviceLocale.languageCode.toLowerCase() == 'es') {
      return const Locale('es');
    }
    return const Locale('en');
  }

  Future<void> load() async {
    if (_loaded) return;
    _loaded = true;
    try {
      final File f = await _prefsFile();
      if (!await f.exists()) return;
      final String raw = (await f.readAsString()).trim().toLowerCase();
      switch (raw) {
        case 'en':
          value = AppLanguage.en;
        case 'es':
          value = AppLanguage.es;
        default:
          value = AppLanguage.system;
      }
    } catch (_) {
      // Non-fatal: keep system default.
    }
  }

  Future<void> setLanguage(AppLanguage lang) async {
    if (value == lang) return;
    value = lang;
    try {
      final File f = await _prefsFile();
      await f.parent.create(recursive: true);
      await f.writeAsString(lang.name);
    } catch (_) {
      // Non-fatal: in-memory selection remains active.
    }
  }

  Future<File> _prefsFile() async {
    final Directory dir = await getApplicationSupportDirectory();
    return File('${dir.path}/comandos_locale.txt');
  }
}

/// Returns `true` when the active widget locale is Spanish.
bool isSpanishLocale(BuildContext context) {
  final Locale? locale = Localizations.maybeLocaleOf(context);
  if (locale != null) {
    return locale.languageCode.toLowerCase() == 'es';
  }
  final AppLanguage pref = LocaleController.instance.value;
  if (pref == AppLanguage.es) return true;
  if (pref == AppLanguage.en) return false;
  return PlatformDispatcher.instance.locale.languageCode.toLowerCase() == 'es';
}

/// Inline bilingual string selector (`en` / `es`) backed by [LocaleController].
String tr(BuildContext context, {required String en, required String es}) =>
    isSpanishLocale(context) ? es : en;
