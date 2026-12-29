// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/e2e/device_profiles.dart';

void main() {
  test('the shipped validator accepts the existing enrollment timestamp', () {
    final profile = DeviceProfile.fromJson({
      'id': 'ab' * 16,
      'added_at': 1800000000000,
    });
    expect(profile.addedAt?.millisecondsSinceEpoch, 1800000000000);
  });

  test('the shipped validator rejects additive added_by metadata', () {
    expect(
      () => DeviceProfile.fromJson({
        'id': 'ab' * 16,
        'added_by': 'cd' * 16,
        'added_at': 1800000000000,
      }),
      throwsA(isA<Exception>()),
    );
  });
}
