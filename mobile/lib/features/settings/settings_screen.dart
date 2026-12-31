import '../webpanel/web_panel.dart';
import 'dart:io' show Platform;

import 'package:flutter/material.dart';

import '../../app_navigator.dart';
import '../../core/config/paired_server.dart';
import '../../core/connection.dart';
import '../../core/l10n.dart';
import '../../core/locator.dart';
import '../../core/outbox/outbox.dart';
import '../../ui/format.dart';
import '../../ui/palettes.dart';
import '../../ui/theme.dart';
import '../notifications/car_settings.dart';
import '../notifications/notifications_controller.dart';
import '../notifications/notifications_hook.dart';
import '../notifications/notifications_prompt.dart';
import '../pairing/pairing_screen.dart';
import '../voice/voice_settings_section.dart';
import 'build_status_bar.dart';

/// Pairing management and phone-local settings, as a standalone route
/// (used directly when token is rejected / unpaired).
class SettingsScreen extends StatelessWidget {
  const SettingsScreen({super.key});

  static const String routeName = '/settings';

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(tr(context, en: 'Settings', es: 'Ajustes'))),
      body: const PhoneSettingsBody(),
    );
  }
}

/// Phone-local settings body (pairing, Android notifications, Car mode,
/// outbox, voice, and live build status). Shared between [SettingsScreen]
/// and the «Este teléfono» tab of the unified native settings view.
class PhoneSettingsBody extends StatelessWidget {
  const PhoneSettingsBody({super.key});

  Future<void> _repair(BuildContext context) async {
    await Navigator.of(context).push<void>(MaterialPageRoute<void>(
      settings: const RouteSettings(name: PairingScreen.routeName),
      builder: (BuildContext c) => PairingScreen(onPaired: AppNavigator.showSessions),
    ));
  }

  Future<void> _unpair(BuildContext context) async {
    final DesktopPalette? pal = Theme.of(context).extension<DesktopPalette>();
    final Outbox outbox = sl.get<Outbox>();
    final int unsettled = outbox.pendingCount + outbox.attentionCount;
    final bool? ok = await showDialog<bool>(
      context: context,
      builder: (BuildContext c) => AlertDialog(
        backgroundColor: pal?.panel ?? Orbita.panel,
        title: const Text('¿Desvincular este teléfono?'),
        content: Text(
          'Se borra el token de este teléfono. Para volver a usarlo tendrás que '
          'escanear el código de «Remoto» otra vez.'
          '${unsettled > 0 ? '\n\nTienes ${plural(unsettled, 'mensaje sin entregar', 'mensajes sin entregar')}: '
              'se guardan y se enviarán cuando vuelvas a vincular este mismo equipo.' : ''}',
        ),
        actions: <Widget>[
          TextButton(onPressed: () => Navigator.of(c).pop(false), child: const Text('Cancelar')),
          TextButton(
            onPressed: () => Navigator.of(c).pop(true),
            style: TextButton.styleFrom(foregroundColor: pal?.err ?? Orbita.err),
            child: const Text('Desvincular'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    await sl.get<NotificationsHook>().onUnpaired();
    await sl.get<Connection>().unpair();
    await clearWebData();
    AppNavigator.showPairing();
  }

  @override
  Widget build(BuildContext context) {
    final DesktopPalette? pal = Theme.of(context).extension<DesktopPalette>();
    final Color brandCol = pal?.brand ?? Orbita.brand;
    final Color errCol = pal?.err ?? Orbita.err;
    final Color faintCol = pal?.faint ?? Orbita.faint;
    final Connection connection = sl.get<Connection>();
    final PairedServer? server = connection.server;
    final NotificationsController? notices = sl.maybe<NotificationsController>();
    return Scrollbar(
      child: ListView(
        keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
        padding: EdgeInsets.only(bottom: 24 + MediaQuery.paddingOf(context).bottom),
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 14, 16, 4),
            child: Semantics(
              header: true,
              child: Text(
                tr(context, en: 'LANGUAGE', es: 'IDIOMA'),
                style: TextStyle(
                  fontFamily: Orbita.mono,
                  fontSize: 10.5,
                  fontWeight: FontWeight.w700,
                  letterSpacing: 1.1,
                  color: brandCol,
                ),
              ),
            ),
          ),
          ValueListenableBuilder<AppLanguage>(
            valueListenable: LocaleController.instance,
            builder: (BuildContext context, AppLanguage lang, Widget? _) {
              return ListTile(
                leading: const Icon(Icons.language_outlined),
                title: Text(tr(context, en: 'App language', es: 'Idioma de la app')),
                subtitle: Text(switch (lang) {
                  AppLanguage.system => tr(context, en: 'System default', es: 'Predeterminado del sistema'),
                  AppLanguage.en => 'English',
                  AppLanguage.es => 'Español',
                }),
                trailing: SegmentedButton<AppLanguage>(
                  showSelectedIcon: false,
                  segments: const <ButtonSegment<AppLanguage>>[
                    ButtonSegment<AppLanguage>(value: AppLanguage.system, label: Text('Auto')),
                    ButtonSegment<AppLanguage>(value: AppLanguage.en, label: Text('EN')),
                    ButtonSegment<AppLanguage>(value: AppLanguage.es, label: Text('ES')),
                  ],
                  selected: <AppLanguage>{lang},
                  onSelectionChanged: (Set<AppLanguage> next) {
                    if (next.isNotEmpty) {
                      LocaleController.instance.setLanguage(next.first);
                    }
                  },
                ),
              );
            },
          ),
          const Divider(),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 14, 16, 4),
            child: Semantics(
              header: true,
              child: Text(
                tr(context, en: 'CONNECTION ON THIS DEVICE', es: 'CONEXIÓN EN ESTE TELÉFONO'),
                style: TextStyle(
                  fontFamily: Orbita.mono,
                  fontSize: 10.5,
                  fontWeight: FontWeight.w700,
                  letterSpacing: 1.1,
                  color: brandCol,
                ),
              ),
            ),
          ),
          ListTile(
            leading: const Icon(Icons.computer_outlined),
            title: Text(tr(context, en: 'Paired computer', es: 'Equipo vinculado')),
            subtitle: Text(server?.displayHost ?? tr(context, en: 'None', es: 'Ninguno')),
          ),
          ListTile(
            leading: const Icon(Icons.qr_code_scanner),
            title: Text(tr(context, en: 'Pair again', es: 'Volver a vincular')),
            subtitle: Text(tr(
              context,
              en: 'Scan a new QR code (for example, if the token changed).',
              es: 'Escanea un código nuevo (por ejemplo, si cambió el token).',
            )),
            onTap: () => _repair(context),
          ),
          if (server != null)
            ListTile(
              leading: Icon(Icons.link_off, color: errCol),
              title: Text(tr(context, en: 'Unpair', es: 'Desvincular')),
              subtitle: Text(tr(
                context,
                en: 'Deletes the access token stored on this device.',
                es: 'Borra el token de este teléfono.',
              )),
              onTap: () => _unpair(context),
            ),
          const Divider(),
          if (notices != null && server != null) ...<Widget>[
            NotificationSettings(controller: notices),
            // The car hears the same notices: only while they are on.
            ListenableBuilder(
              listenable: notices,
              builder: (BuildContext context, Widget? _) =>
                  notices.enabled ? CarSettings(controller: notices) : const SizedBox.shrink(),
            ),
            const Divider(),
          ],
          ListenableBuilder(
            listenable: sl.get<Outbox>(),
            builder: (BuildContext context, Widget? _) {
              final Outbox o = sl.get<Outbox>();
              final int n = o.pendingCount + o.attentionCount;
              return ListTile(
                leading: const Icon(Icons.outbox_outlined),
                title: const Text('Mensajes sin entregar'),
                subtitle: Text(n == 0 ? 'Ninguno' : plural(n, 'mensaje', 'mensajes')),
                onTap: n == 0 || o.firstUnsettledSession == null
                    ? null
                    : () => AppNavigator.openChat(o.firstUnsettledSession!),
              );
            },
          ),
          const VoiceSettingsSection(),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 24, 16, 8),
            child: Text(
              Platform.isIOS
                  ? 'El token se guarda cifrado en el Keychain de iOS y solo '
                      'viaja a tu equipo por Tailscale.'
                  : 'El token se guarda cifrado en el almacén seguro de Android y solo '
                      'viaja a tu equipo por Tailscale.',
              style: TextStyle(color: faintCol, fontSize: 13),
            ),
          ),
          const MobileBuildStatusTile(),
        ],
      ),
    );
  }
}
