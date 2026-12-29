import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../ui/palettes.dart';
import '../../ui/theme.dart';
import '../pairing/qr_scan_screen.dart';
import 'openai_client.dart';
import 'openai_key_store.dart';
import 'speech.dart';
import 'voice_services.dart';
import 'edge_voice.dart';
import 'voice_settings.dart';

/// Ajustes › Voz, as a standalone screen (opened when the key is missing).
class VoiceSettingsScreen extends StatelessWidget {
  const VoiceSettingsScreen({super.key});

  static const String routeName = '/settings/voice';

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('Voz')),
        body: Scrollbar(
          child: ListView(
            keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
            padding: EdgeInsets.only(bottom: 24 + MediaQuery.paddingOf(context).bottom),
            children: const <Widget>[VoiceSettingsSection()],
          ),
        ),
      );
}

/// The "Voz" block embedded in the settings screen: OpenAI key and voice
/// preferences.
class VoiceSettingsSection extends StatefulWidget {
  const VoiceSettingsSection({super.key});

  @override
  State<VoiceSettingsSection> createState() => _VoiceSettingsSectionState();
}

class _VoiceSettingsSectionState extends State<VoiceSettingsSection> {
  final VoiceServices _v = VoiceServices.instance;
  String? _testResult;
  bool _testOk = false;
  bool _testing = false;
  double? _dragSpeed;

  @override
  void initState() {
    super.initState();
    unawaited(_v.ready());
  }

  void _say(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(msg)));
  }

  Future<void> _store(String raw, {bool fromClipboard = false}) async {
    final String? key = extractOpenAiKey(raw);
    if (key == null) {
      _say('Eso no parece una llave de OpenAI (empieza con «sk-»).');
      return;
    }
    try {
      await _v.keys.save(key);
    } catch (_) {
      _say('No pude guardar la llave en el almacén seguro.');
      return;
    }
    if (fromClipboard) await Clipboard.setData(const ClipboardData(text: ''));
    setState(() => _testResult = null);
    _say(fromClipboard ? 'Llave guardada. Borré el portapapeles.' : 'Llave guardada.');
  }

  Future<void> _scan() async {
    final String? v = await Navigator.of(context).push<String>(MaterialPageRoute<String>(
      builder: (_) => const QrScanScreen(
        title: 'Escanea el código de tu llave',
        fallback: 'No pude abrir la cámara. Vuelve y pega la llave.',
      ),
    ));
    if (v != null) await _store(v);
  }

  Future<void> _paste() async {
    String? clip;
    try {
      clip = (await Clipboard.getData(Clipboard.kTextPlain))?.text;
    } catch (_) {}
    if (clip != null && extractOpenAiKey(clip) != null) {
      await _store(clip, fromClipboard: true);
      return;
    }
    if (!mounted) return;
    final DesktopPalette? pal = Theme.of(context).extension<DesktopPalette>();
    final TextEditingController t = TextEditingController();
    final String? typed = await showDialog<String>(
      context: context,
      builder: (BuildContext c) => AlertDialog(
        backgroundColor: pal?.panel ?? Orbita.panel,
        title: const Text('Pegar llave de OpenAI'),
        content: TextField(
          controller: t,
          obscureText: true,
          autocorrect: false,
          decoration: const InputDecoration(hintText: 'sk-…'),
        ),
        actions: <Widget>[
          TextButton(onPressed: () => Navigator.of(c).pop(), child: const Text('Cancelar')),
          TextButton(onPressed: () => Navigator.of(c).pop(t.text), child: const Text('Guardar')),
        ],
      ),
    );
    t.dispose();
    if (typed != null && typed.trim().isNotEmpty) await _store(typed);
  }

  Future<void> _test() async {
    setState(() {
      _testing = true;
      _testResult = null;
    });
    String result;
    bool ok = false;
    try {
      await _v.openai.check(_v.settings.value.sttModel);
      final SpeakResult r = await _v.speech.say('Listo. La voz funciona.');
      if (r == SpeakResult.failed) {
        result = 'La llave funciona, pero la voz falló: ${_v.speech.lastError?.userMessage ?? 'error desconocido'}';
      } else {
        ok = true;
        result = 'La llave funciona: dictado y voz listos.';
      }
    } on OpenAiException catch (e) {
      result = e.kind == OpenAiErrorKind.notFound
          ? 'La llave funciona, pero tu cuenta no tiene acceso a ${_v.settings.value.sttModel}. '
              'Elige otro modelo de dictado.'
          : e.userMessage;
    }
    if (!mounted) return;
    setState(() {
      _testing = false;
      _testOk = ok;
      _testResult = result;
    });
  }

  Future<void> _remove() async {
    final DesktopPalette? pal = Theme.of(context).extension<DesktopPalette>();
    final bool? ok = await showDialog<bool>(
      context: context,
      builder: (BuildContext c) => AlertDialog(
        backgroundColor: pal?.panel ?? Orbita.panel,
        title: const Text('¿Quitar la llave de OpenAI?'),
        content: const Text('El dictado y «Leer» siguen funcionando gratis con tu equipo '
            '(Whisper y la voz de Edge).'),
        actions: <Widget>[
          TextButton(onPressed: () => Navigator.of(c).pop(false), child: const Text('Cancelar')),
          TextButton(
            onPressed: () => Navigator.of(c).pop(true),
            style: TextButton.styleFrom(foregroundColor: pal?.err ?? Orbita.err),
            child: const Text('Quitar'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    await _v.speech.stop();
    await _v.keys.clear();
    setState(() => _testResult = null);
  }

  Future<void> _set(VoiceSettings Function(VoiceSettings s) f) => _v.settings.update(f);

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge(<Listenable>[_v.keys.status, _v.settings]),
      builder: (BuildContext context, Widget? _) {
        final DesktopPalette? pal = Theme.of(context).extension<DesktopPalette>();
        final Color panelCol = pal?.panel2 ?? Orbita.panel;
        final Color brandCol = pal?.brand ?? Orbita.brand;
        final Color doneCol = pal?.done ?? Orbita.done;
        final Color waitingCol = pal?.waiting ?? Orbita.waiting;
        final Color errCol = pal?.err ?? Orbita.err;
        final Color dimCol = pal?.dim ?? Orbita.dim;
        final KeyStatus k = _v.keys.status.value;
        final VoiceSettings s = _v.settings.value;
        final double shownSpeed = _dragSpeed ?? s.speed;
        final bool usingPaidOpenAi = s.transcribeWithOpenAi || s.readWithOpenAi;
        final String activeStt = s.transcribeWithOpenAi
            ? 'OpenAI (${s.sttModel})'
            : 'Whisper local (gratis)';
        final String activeTts = s.readWithOpenAi
            ? 'OpenAI (${s.effectiveVoice})'
            : 'Edge / Kokoro (gratis)';
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 20, 16, 6),
              child: Semantics(
                header: true,
                child: Text('Voz', style: TextStyle(color: brandCol, fontWeight: FontWeight.w600)),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                decoration: BoxDecoration(
                  color: panelCol,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(
                    color: (usingPaidOpenAi ? waitingCol : doneCol).withValues(alpha: 0.45),
                  ),
                ),
                child: Row(
                  children: <Widget>[
                    Container(
                      width: 8,
                      height: 8,
                      decoration: BoxDecoration(
                        color: usingPaidOpenAi ? waitingCol : doneCol,
                        shape: BoxShape.circle,
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          Text(
                            usingPaidOpenAi ? 'Motor activo: OpenAI (de pago)' : 'Motor activo: gratis en tu equipo',
                            style: TextStyle(
                              color: usingPaidOpenAi ? waitingCol : doneCol,
                              fontSize: 12.5,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            'Dictado: $activeStt · Lectura: $activeTts',
                            style: TextStyle(color: dimCol, fontSize: 12),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 4),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
              child: DropdownButtonFormField<SttLanguage>(
                value: s.language == SttLanguage.en ? SttLanguage.en : SttLanguage.es,
                dropdownColor: pal?.panel ?? Orbita.panel,
                decoration: const InputDecoration(
                  labelText: 'Idioma de transcripción (dictado y Modo auto)',
                  helperText: 'Por defecto solo español (Whisper GPU + Silero VAD). Cámbialo a inglés si vas a dictar en inglés.',
                  helperMaxLines: 2,
                  border: OutlineInputBorder(),
                ),
                items: const <DropdownMenuItem<SttLanguage>>[
                  DropdownMenuItem<SttLanguage>(
                    value: SttLanguage.es,
                    child: Text('Español (solo español)'),
                  ),
                  DropdownMenuItem<SttLanguage>(
                    value: SttLanguage.en,
                    child: Text('Inglés (solo inglés)'),
                  ),
                ],
                onChanged: (SttLanguage? l) {
                  if (l != null) _set((VoiceSettings x) => x.copyWith(language: l));
                },
              ),
            ),
            SwitchListTile(
              title: const Text('Transcribir con OpenAI'),
              subtitle: Text(s.transcribeWithOpenAi
                  ? 'Usa tu llave (de pago). Si OpenAI falla, transcribe tu equipo con Whisper.'
                  : 'Apagado: transcribe tu equipo con Whisper, gratis.'),
              value: s.transcribeWithOpenAi,
              onChanged: (bool on) => _set((VoiceSettings x) => x.copyWith(transcribeWithOpenAi: on)),
            ),
            if (s.transcribeWithOpenAi)
              _choice<String>(
                'Modelo de dictado (OpenAI)',
                s.sttModel,
                kSttModels,
                (String m) => m == kDefaultSttModel ? '$m (recomendado)' : m,
                (String m) => _set((VoiceSettings x) => x.copyWith(sttModel: m)),
              ),
            SwitchListTile(
              title: const Text('Leer con la voz de OpenAI'),
              subtitle: Text(s.readWithOpenAi
                  ? 'Usa tu llave (de pago). Si OpenAI falla, lee la voz gratuita.'
                  : 'Apagado: lee la voz gratuita de Edge, la del Modo auto.'),
              value: s.readWithOpenAi,
              onChanged: (bool on) => _set((VoiceSettings x) => x.copyWith(readWithOpenAi: on)),
            ),
            if (s.readWithOpenAi) ...<Widget>[
              _choice<String>(
                'Voz (OpenAI)',
                s.effectiveVoice,
                s.ttsModel.startsWith('tts-1') ? kTts1Voices : kVoices,
                (String v) => v,
                (String v) => _set((VoiceSettings x) => x.copyWith(voice: v)),
              ),
              _choice<String>(
                'Modelo de voz (OpenAI)',
                s.ttsModel,
                kTtsModels,
                (String m) => m,
                (String m) => _set((VoiceSettings x) => x.copyWith(ttsModel: m)),
              ),
            ],
            Theme(
              data: Theme.of(context).copyWith(dividerColor: Colors.transparent),
              child: ExpansionTile(
                initiallyExpanded: usingPaidOpenAi,
                leading: Icon(Icons.key_outlined, color: k.present ? doneCol : dimCol),
                title: const Text('Llave de OpenAI (opcional, de pago)', style: TextStyle(fontSize: 14)),
                subtitle: Text(
                  !k.loaded
                      ? 'Revisando llave…'
                      : k.present
                          ? 'Guardada · ••••${k.suffix}${usingPaidOpenAi ? '' : ' (en espera, no se usa)'}'
                          : 'Sin llave · solo necesaria si activas OpenAI arriba',
                  style: TextStyle(fontSize: 12, color: dimCol),
                ),
                children: <Widget>[
                  Padding(
                    padding: const EdgeInsets.fromLTRB(12, 0, 12, 10),
                    child: Wrap(
                      spacing: 8,
                      runSpacing: 4,
                      children: <Widget>[
                        OutlinedButton.icon(
                            onPressed: _scan,
                            icon: const Icon(Icons.qr_code_scanner),
                            label: const Text('Escanear llave')),
                        OutlinedButton.icon(
                            onPressed: _paste,
                            icon: const Icon(Icons.content_paste),
                            label: const Text('Pegar llave')),
                        if (k.present)
                          OutlinedButton.icon(
                            onPressed: _testing ? null : _test,
                            icon: _testing
                                ? const SizedBox(
                                    width: 16,
                                    height: 16,
                                    child: CircularProgressIndicator(strokeWidth: 2),
                                  )
                                : const Icon(Icons.play_arrow),
                            label: const Text('Probar'),
                          ),
                        if (k.present)
                          OutlinedButton.icon(
                            onPressed: _remove,
                            style: OutlinedButton.styleFrom(foregroundColor: errCol),
                            icon: const Icon(Icons.delete_outline),
                            label: const Text('Quitar llave'),
                          ),
                      ],
                    ),
                  ),
                  if (_testResult != null)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
                      child: Text(_testResult!, style: TextStyle(color: _testOk ? doneCol : errCol)),
                    ),
                ],
              ),
            ),
            ListTile(
              title: Text(
                'Velocidad de lectura · ${shownSpeed.toStringAsFixed(1)}×',
                style: const TextStyle(fontFeatures: <FontFeature>[FontFeature.tabularFigures()]),
              ),
              subtitle: Slider(
                value: shownSpeed.clamp(VoiceSettings.minSpeed, VoiceSettings.maxSpeed),
                min: VoiceSettings.minSpeed,
                max: VoiceSettings.maxSpeed,
                divisions: 7,
                label: '${shownSpeed.toStringAsFixed(1)}×',
                onChanged: (double v) => setState(() => _dragSpeed = v),
                onChangeEnd: (double v) {
                  setState(() => _dragSpeed = null);
                  unawaited(_set((VoiceSettings x) => x.copyWith(speed: v)));
                },
              ),
            ),
            _choice<ReadMode>(
              'Al leer respuestas automáticamente',
              s.autoReadMode,
              ReadMode.values,
              (ReadMode m) => m.label,
              (ReadMode m) => _set((VoiceSettings x) => x.copyWith(autoReadMode: m)),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
              child: Semantics(
                header: true,
                child: Text('Modo auto (llamada por sesión)',
                    style: TextStyle(color: brandCol, fontWeight: FontWeight.w600)),
              ),
            ),
            SwitchListTile(
              title: const Text('Sonidos de la llamada'),
              subtitle: const Text('Tonos breves al registrar pausa, al enviar y cuando la IA responde.'),
              value: s.earcons,
              onChanged: (bool on) => _set((VoiceSettings x) => x.copyWith(earcons: on)),
            ),
            _choice<String>(
              'Voz del Modo auto',
              s.carVoice,
              <String>[for (final (String v, String _) in kCarVoices) v],
              (String v) => kCarVoices.firstWhere(((String, String) x) => x.$1 == v).$2,
              (String v) => _set((VoiceSettings x) => x.copyWith(carVoice: v)),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: Text(
                'Gratis. Entra con el botón Auto dentro de cualquier sesión de IA: funciona como una '
                'llamada telefónica (Bluetooth del auto, audífonos o altavoz). Puedes pausar para pensar '
                'sin enviar; solo envía al pausar y decir «enviar» (o «enviar mensaje»). Di «repeat» o '
                '«repetir» para volver a escuchar la última respuesta. Las voces de Edge pasan por Microsoft; '
                'si fallan, habla la voz local del teléfono.',
                style: TextStyle(color: dimCol, fontSize: 12.5, height: 1.35),
              ),
            ),
          ],
        );
      },
    );
  }

  Widget _choice<T>(String title, T value, List<T> options, String Function(T) label, void Function(T) onPick) {
    return ListTile(
      title: Text(title),
      subtitle: Padding(
        padding: const EdgeInsets.only(top: 6),
        child: Wrap(
          spacing: 6,
          runSpacing: 4,
          children: <Widget>[
            for (final T o in options)
              ChoiceChip(
                label: Text(label(o)),
                selected: o == value,
                onSelected: (_) => onPick(o),
              ),
          ],
        ),
      ),
    );
  }
}
