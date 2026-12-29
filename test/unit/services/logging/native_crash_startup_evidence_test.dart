// SPDX-License-Identifier: MIT
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/analytics/process_exit_reasons.dart';
import 'package:unboundchat/services/analytics/unclean_shutdown_marker.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'U14 startup exports native SIGTRAP process and time once without content',
    () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final exitAt = DateTime.utc(2026, 10, 24, 8, 37, 8);
      final now = exitAt.add(const Duration(minutes: 11));
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      const channel = MethodChannel(
        MethodChannelProcessExitReasonSource.channelName,
      );
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'currentProcessFingerprint') return null;
        return {
          'supported': true,
          'records': [
            {
              'reason': 5,
              'importance': 100,
              'status': 5,
              'timestampMs': exitAt.millisecondsSinceEpoch,
              'pssKb': 0,
              'pid': 5843,
              'processName': 'private arbitrary process name',
              'description': 'private native description',
              'trace': 'private trace content',
            },
          ],
        };
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final storage = _Marker();
      for (var launch = 0; launch < 2; launch++) {
        await UncleanShutdownMarker(
          storage: storage,
          exitReasons: const MethodChannelProcessExitReasonSource(),
          clock: () => now,
        ).recordLaunch(
          appVersion: '1.5.178',
          buildNumber: '563',
          platform: 'android',
        );
      }
      final exported = AppLogger.projectSupportLogMetadata(logs.join('\n'));
      final exits = exported
          .split('\n')
          .where(
            (line) => line.contains('event=performance.process_exit.observed'),
          );
      expect(exits, hasLength(1));
      expect(exits.single, contains('reason=crash_native'));
      expect(exits.single, contains('status=5'));
      expect(exits.single, contains('signal=5'));
      expect(exits.single, contains('process=main'));
      expect(exits.single, contains('pid=5843'));
      expect(
        exits.single,
        contains('timestampMs=${exitAt.millisecondsSinceEpoch}'),
      );
      expect(exits.single, contains('importance=foreground'));
      expect(exits.single, contains('ageMs=660000'));
      expect(logs.join(), isNot(contains('private')));
    },
  );
}

final class _Marker implements UncleanShutdownMarkerStorage {
  UncleanShutdownMarkerState? state;
  @override
  Future<UncleanShutdownMarkerState?> read() async => state;
  @override
  Future<void> write(UncleanShutdownMarkerState next) async => state = next;
  @override
  Future<void> clear() async => state = null;
}
