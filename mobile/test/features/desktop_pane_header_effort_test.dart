import 'package:comandos_mobile/features/desktop/desktop_api.dart';
import 'package:comandos_mobile/features/desktop/pane_header_bar.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('resolvePickerEffort keeps live observed effort over stale /model/status journal entry', () {
    // Regression: SAVA live pane was on claude-opus-5-6 / xhigh in /state, while
    // /model/status still returned an old completed switch to claude-fable-5[1m] / high.
    const ModelStatusInfo staleStatus = ModelStatusInfo(
      busy: false,
      model: 'claude-fable-5[1m]',
      effort: 'high',
    );
    expect(
      resolvePickerEffort(
        observedEffort: 'xhigh',
        observedModel: 'claude-opus-5-6',
        status: staleStatus,
      ),
      'xhigh',
    );
  });

  test('resolvePickerEffort prefers active in-flight switch effort when status.busy is true', () {
    const ModelStatusInfo inFlight = ModelStatusInfo(
      busy: true,
      model: 'claude-opus-5-6',
      effort: 'max',
    );
    expect(
      resolvePickerEffort(
        observedEffort: 'xhigh',
        observedModel: 'claude-opus-5-6',
        status: inFlight,
      ),
      'max',
    );
  });

  test('resolvePickerEffort falls back to non-busy status only when observed effort is empty and model matches', () {
    const ModelStatusInfo matching = ModelStatusInfo(
      busy: false,
      model: 'claude-opus-5-6',
      effort: 'xhigh',
    );
    const ModelStatusInfo mismatchedModel = ModelStatusInfo(
      busy: false,
      model: 'claude-fable-5[1m]',
      effort: 'high',
    );

    expect(
      resolvePickerEffort(observedEffort: '', observedModel: 'claude-opus-5-6', status: matching),
      'xhigh',
    );
    expect(
      resolvePickerEffort(observedEffort: '', observedModel: 'claude-opus-5-6', status: mismatchedModel),
      '',
    );
  });

  test('resolveCanonicalModelId maps shortened /feed display names back to canonical /providers IDs', () {
    const List<String> claudeModels = <String>[
      'claude-fable-5-2',
      'claude-fable-5-1',
      'claude-opus-5-6',
      'claude-opus-5-5',
      'claude-sonnet-5-5',
      'claude-haiku-5-5',
    ];
    expect(resolveCanonicalModelId('opus-5.6', claudeModels, agent: 'claude'), 'claude-opus-5-6');
    expect(resolveCanonicalModelId('fable-5.2', claudeModels, agent: 'claude'), 'claude-fable-5-2');
    expect(resolveCanonicalModelId('sonnet-5.5', claudeModels, agent: 'claude'), 'claude-sonnet-5-5');
    expect(resolveCanonicalModelId('claude-opus-5-6', claudeModels, agent: 'claude'), 'claude-opus-5-6');

    const List<String> agyModels = <String>[
      'gemini-4-neon-high',
      'gemini-4-neon-xhigh',
      'gemini-4-neon-medium',
    ];
    expect(
      resolveCanonicalModelId('gemini-4-neon', agyModels, agent: 'agy', effort: 'xhigh'),
      'gemini-4-neon-xhigh',
    );
  });

  test('DesktopApi.parseModelStatus detects failed vs confirmed vs running operations', () {
    final ModelStatusInfo failed = DesktopApi.parseModelStatus(<String, Object?>{
      'operationId': 'op-1',
      'state': 'failed',
      'ok': false,
      'error': 'model_unavailable',
    });
    expect(failed.isTerminal, isTrue);
    expect(failed.isFailed, isTrue);
    expect(failed.busy, isFalse);
    expect(failed.errorMessage, 'model_unavailable');

    final ModelStatusInfo confirmed = DesktopApi.parseModelStatus(<String, Object?>{
      'operationId': 'op-2',
      'state': 'confirmed',
      'ok': true,
      'model': 'claude-opus-5-6',
      'effort': 'high',
    });
    expect(confirmed.isTerminal, isTrue);
    expect(confirmed.isFailed, isFalse);
    expect(confirmed.busy, isFalse);

    final ModelStatusInfo pending = DesktopApi.parseModelStatus(<String, Object?>{
      'operationId': 'op-3',
      'pending': true,
      'state': 'running',
    });
    expect(pending.isTerminal, isFalse);
    expect(pending.isFailed, isFalse);
    expect(pending.busy, isTrue);
  });
}
