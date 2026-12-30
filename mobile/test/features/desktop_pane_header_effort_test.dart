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
}
