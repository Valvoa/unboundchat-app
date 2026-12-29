// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter/foundation.dart';
import 'package:unboundchat/services/hermes/hermes_android_fcm.dart';
import 'package:unboundchat/services/hermes/hermes_preview_outcome_log.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => debugDefaultTargetPlatformOverride = TargetPlatform.android);
  tearDown(() => debugDefaultTargetPlatformOverride = null);

  test('start drains native outcomes into structured diagnostics', () async {
    final lines = <String>[];
    AppLogger.instance.installSessionSink(lines.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final platform = _OutcomePlatform([
      {'outcome': 'shown', 'reason': 'unknown', 'timestampMs': 100},
      {'outcome': 'http_204', 'reason': 'recipient_acked', 'timestampMs': 101},
      {'outcome': 'http_503', 'reason': 'internal_error', 'timestampMs': 102},
      {
        'outcome': 'http_other',
        'reason': 'invalid_request',
        'timestampMs': 105,
      },
      {'outcome': 'http_5xx', 'reason': 'unknown', 'timestampMs': 106},
      {'outcome': 'timeout', 'reason': 'unknown', 'timestampMs': 103},
      {
        'outcome': 'network_error',
        'reason': 'message text',
        'timestampMs': 104,
      },
    ]);
    final bridge = HermesAndroidFcmBridge(
      platform: platform,
      observePreviewOutcomesForTesting: true,
    );
    addTearDown(bridge.dispose);
    await bridge.outcomeDrain;

    expect(
      lines.where(
        (line) => line.contains('event=api.hermes_preview_outcome.ok'),
      ),
      hasLength(1),
    );
    expect(
      lines.where(
        (line) => line.contains('event=api.hermes_preview_outcome.degraded'),
      ),
      hasLength(2),
    );
    expect(
      lines.where(
        (line) => line.contains('event=api.hermes_preview_outcome.failed'),
      ),
      hasLength(3),
    );
    expect(
      lines.where(
        (line) => line.contains('event=api.hermes_preview_outcome.timed_out'),
      ),
      hasLength(1),
    );
    expect(lines.join(), contains('recipient_acked'));
    expect(lines.join(), isNot(contains('message text')));
  });

  test(
    'push failures retain their stable code and typed diagnostic fields',
    () {
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      const HermesPreviewOutcomeLog().record([
        {
          'outcome': 'push_failed',
          'reason': 'PRIVATE_CONTENT',
          'timestampMs': 1,
        },
        {
          'outcome': 'push_degraded',
          'reason': 'native_push_unavailable',
          'timestampMs': 2,
        },
      ]);
      expect(lines, hasLength(2));
      for (final line in lines) {
        expect(line, contains('reasonType=ApplicationError'));
        expect(line, contains('errorCode=hermes_push_unavailable'));
      }
      expect(lines.join(), isNot(contains('PRIVATE_CONTENT')));
    },
  );

  test('resume drains the next native batch', () async {
    final platform = _OutcomePlatform([]);
    final bridge = HermesAndroidFcmBridge(
      platform: platform,
      observePreviewOutcomesForTesting: true,
    );
    addTearDown(bridge.dispose);
    await bridge.outcomeDrain;
    platform.next = [
      {
        'outcome': 'http_401',
        'reason': 'generation_changed',
        'timestampMs': 200,
      },
    ];
    bridge.didChangeAppLifecycleState(AppLifecycleState.resumed);
    await bridge.outcomeDrain;
    expect(platform.reads, 2);
  });

  test('re-mint stays native until a registration handler is ready', () async {
    final platform = _OutcomePlatform([])..remintRequests = ['gateway'];
    final bridge = HermesAndroidFcmBridge(
      platform: platform,
      observePreviewOutcomesForTesting: true,
    );
    addTearDown(bridge.dispose);
    await bridge.outcomeDrain;
    expect(platform.remintRequests, ['gateway']);
    final received = <String>[];
    bridge.setPreviewRemintHandler(received.add);
    await bridge.outcomeDrain;
    expect(received, ['gateway']);
    expect(platform.remintRequests, isEmpty);
  });
}

final class _OutcomePlatform implements HermesAndroidFcmPlatform {
  _OutcomePlatform(this.next);
  List<Object?> next;
  List<String> remintRequests = [];
  int reads = 0;

  @override
  Stream<Object?> get events => const Stream<Object?>.empty();

  @override
  Future<Object?> invokeMethod(String method, [Object? arguments]) async {
    if (method == 'drainPreviewRemintRequests') {
      final result = remintRequests;
      remintRequests = [];
      return result;
    }
    if (method != 'drainPreviewOutcomes') throw StateError(method);
    reads++;
    final result = next;
    next = [];
    return result;
  }

  @override
  Future<void> dispose() async {}
}
