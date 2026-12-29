// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/settings/presentation/widgets/budget_settings_sheet.dart';

void main() {
  test('spending warning honors the configured alert threshold', () {
    expect(
      isBudgetSpendingWarning(value: 60, limit: 100, alertThreshold: 0.5),
      isTrue,
    );
    expect(
      isBudgetSpendingWarning(value: 60, limit: 100, alertThreshold: 0.8),
      isFalse,
    );
  });
}
