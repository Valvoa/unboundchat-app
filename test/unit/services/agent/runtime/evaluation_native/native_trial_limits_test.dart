// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';

import '../../../../../helpers/research_native/research_native_trial_limits.dart';

void main() {
  test('native trial defaults preserve prior pilot budgets', () {
    final limits = ResearchNativeTrialLimits.fromEnvironment({});
    expect(limits.perCall, const Duration(seconds: 90));
    expect(limits.total, const Duration(minutes: 5));
    expect(limits.testTimeout, const Duration(minutes: 6));
  });
  test('diagnostic budgets explicitly extend both bounded phases', () {
    final limits = ResearchNativeTrialLimits.fromEnvironment({
      'UNBOUND_RESEARCH_PER_CALL_SECONDS': '300',
      'UNBOUND_RESEARCH_TOTAL_SECONDS': '900',
    });
    expect(limits.perCall, const Duration(minutes: 5));
    expect(limits.total, const Duration(minutes: 15));
    expect(limits.testTimeout, const Duration(minutes: 16));
  });
  test('invalid per-call overrides fail before transport starts', () {
    for (final value in ['89', '301', '90.5', 'invalid', '']) {
      expect(
        () => ResearchNativeTrialLimits.fromEnvironment({
          'UNBOUND_RESEARCH_PER_CALL_SECONDS': value,
        }),
        throwsArgumentError,
      );
    }
  });
  test('invalid total overrides fail before workflow starts', () {
    for (final value in ['299', '901', '300.5', 'invalid', '']) {
      expect(
        () => ResearchNativeTrialLimits.fromEnvironment({
          'UNBOUND_RESEARCH_TOTAL_SECONDS': value,
        }),
        throwsArgumentError,
      );
    }
  });
}
