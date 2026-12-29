// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/services/subscription/debug_pro_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('DebugProService build gate', () {
    test('disabled service ignores a persisted grant', () async {
      final futureExpiration = DateTime.now().add(const Duration(days: 7));
      SharedPreferences.setMockInitialValues({
        'debug_pro_expires_at': futureExpiration.millisecondsSinceEpoch,
      });
      final service = DebugProService(enabled: false);

      expect(await service.hasDebugPro(), isFalse);
      expect(await service.getDebugProExpiration(), isNull);
      expect(await service.getRemainingDays(), isNull);
    });

    test('disabled service rejects grant and tap writes', () async {
      SharedPreferences.setMockInitialValues(const {});
      final service = DebugProService(enabled: false);

      await expectLater(service.grantDebugPro(), throwsStateError);
      await expectLater(service.handleVersionTap(), throwsStateError);

      final prefs = await SharedPreferences.getInstance();
      expect(prefs.containsKey('debug_pro_expires_at'), isFalse);
      expect(prefs.containsKey('debug_pro_tap_count'), isFalse);
      expect(prefs.containsKey('debug_pro_last_tap'), isFalse);
    });

    test('enabled service retains the five-tap debug workflow', () async {
      SharedPreferences.setMockInitialValues(const {});
      final service = DebugProService(enabled: true);

      for (var tap = 0; tap < 4; tap++) {
        expect(await service.handleVersionTap(), isA<TapsRemainingResult>());
      }
      expect(await service.handleVersionTap(), isA<ProGrantedResult>());
      expect(await service.hasDebugPro(), isTrue);
    });
  });
}
