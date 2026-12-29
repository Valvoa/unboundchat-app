// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/services/analytics/settings_snapshot.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('snapshot reads System from the canonical theme value', () async {
    SharedPreferences.setMockInitialValues({'theme_mode_v3': 'system'});
    final preferences = await SharedPreferences.getInstance();

    expect(readSnapshotThemeMode(preferences).name, 'system');
  });

  test('snapshot reports Dark for a malformed theme value', () async {
    SharedPreferences.setMockInitialValues({'theme_mode_v3': 'bogus'});
    final preferences = await SharedPreferences.getInstance();

    expect(readSnapshotThemeMode(preferences).name, 'dark');
  });
}
