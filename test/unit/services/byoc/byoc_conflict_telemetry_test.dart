// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/async/bounded.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/services/byoc/boot_pairing_log.dart';
import 'package:unboundchat/services/byoc/byoc_models.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'every conflict survives failure telemetry and support exports',
    () async {
      SharedPreferences.setMockInitialValues({
        AnalyticsService.enabledPreferenceKey: true,
        'analytics_enabled_explicit': true,
      });
      var clock = DateTime(2026, 11, 2);
      final calls = <Map<String, dynamic>>[];
      final analytics = AnalyticsService(
        emitRemotely: true,
        clock: () => clock,
        rpc: (_, parameters) async {
          calls.add(Map<String, dynamic>.from(parameters));
          return 'recorded';
        },
      );
      await analytics.initialize();
      calls.clear();
      final logger = AppLogger.instance;
      final lines = <String>[];
      logger.clearEventTrailForTesting();
      logger.installRemoteSink(analytics);
      logger.installSessionSink(lines.add);
      addTearDown(logger.clearRemoteSink);
      addTearDown(logger.clearSessionSink);

      final codes = <String>{};
      for (final conflict in ByocConflict.values) {
        final error = ByocException.conflict(conflict);
        expect(error.errorCode, 'byoc_${conflict.token}');
        expect(codes.add(error.errorCode), isTrue);
        expect(error.errorCode, matches(r'^[a-z][a-z0-9_]{0,63}$'));
        await expectLater(
          bounded(
            Future<void>.sync(() {
              bootPairingLog('conflict_triage', 'failed', error: error);
              throw error;
            }),
            within: const Duration(seconds: 1),
            onTimeout: LogEvents.apiHermesPairingTimedOut,
          ),
          throwsA(same(error)),
        );
        await Future<void>.delayed(Duration.zero);
        clock = clock.add(const Duration(hours: 1));
      }
      await Future<void>.delayed(Duration.zero);
      final exported = AppLogger.projectSupportLogMetadata(lines.join('\n'));
      for (final code in codes) {
        expect(exported, contains('errorCode=$code'));
        expect(
          calls.where((call) => call['p_error_code'] == code),
          hasLength(2),
          reason: code,
        );
      }
      expect(
        const ByocException(ByocFailure.stateConflict).errorCode,
        AppErrorCode.byocStateConflict,
      );
      expect(calls.toString(), isNot(contains('https://')));
    },
  );
}
