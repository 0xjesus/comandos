import 'dart:ui';

import 'package:comandos_mobile/core/l10n.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('resolveLocale selects Spanish for es locales and English otherwise', () {
    expect(
      LocaleController.resolveLocale(
        const Locale('es', 'MX'),
        LocaleController.supportedLocales,
      ),
      const Locale('es'),
    );
    expect(
      LocaleController.resolveLocale(
        const Locale('en', 'US'),
        LocaleController.supportedLocales,
      ),
      const Locale('en'),
    );
    expect(
      LocaleController.resolveLocale(
        const Locale('fr', 'FR'),
        LocaleController.supportedLocales,
      ),
      const Locale('en'),
    );
    expect(
      LocaleController.resolveLocale(
        null,
        LocaleController.supportedLocales,
      ),
      const Locale('en'),
    );
  });

  test('LocaleController tracks explicit language overrides', () async {
    final LocaleController ctrl = LocaleController.instance;
    ctrl.value = AppLanguage.system;
    expect(ctrl.localeOverride, isNull);
    ctrl.value = AppLanguage.en;
    expect(ctrl.localeOverride, const Locale('en'));
    ctrl.value = AppLanguage.es;
    expect(ctrl.localeOverride, const Locale('es'));
    ctrl.value = AppLanguage.system;
  });
}
