// SPDX-License-Identifier: MIT
import 'package:unboundchat/services/logging/app_logger.dart';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/hermes/hermes_android_fcm.dart';
import '../../../helpers/service_failure_logs.dart';
import 'hermes_fcm_platform_fixture.dart';

void main() {
  test(
    'maps current FID, refresh, and unregister to the existing seam',
    () async {
      final platform = FakeHermesFcmPlatform(
        currentInstallationId: 'c123456789012345678901',
      );
      final bridge = HermesAndroidFcmBridge(platform: platform);
      final source = HermesAndroidFcmPushTokenSource(bridge);
      addTearDown(bridge.dispose);

      final current = await source.currentToken();
      expect(current?.provider, HermesPushProvider.fcm);
      expect(current?.value, 'c123456789012345678901');

      final changes = <HermesPushToken?>[];
      final subscription = source.tokenChanges.listen(changes.add);
      platform.emit({
        'type': 'registered',
        'installation_id': 'd123456789012345678901',
      });
      platform.emit({'type': 'unregistered'});
      await Future<void>.delayed(Duration.zero);

      expect(changes.map((token) => token?.provider), [
        HermesPushProvider.fcm,
        null,
      ]);
      expect(changes.map((token) => token?.value), [
        'd123456789012345678901',
        null,
      ]);
      await subscription.cancel();
    },
  );

  test('a transient native FID read is not treated as revocation', () async {
    final failureLogs = captureServiceFailureLogs();

    final platform = FakeHermesFcmPlatform(
      currentInstallationId: null,
      currentInstallationIdError: PlatformException(
        code: 'fcm_registration_unavailable',
      ),
    );
    final bridge = HermesAndroidFcmBridge(platform: platform);
    final source = HermesAndroidFcmPushTokenSource(bridge);
    addTearDown(bridge.dispose);

    await expectLater(source.currentToken(), throwsA(isA<PlatformException>()));

    await Future<void>.delayed(Duration.zero);
    expectServiceFailureLog(
      failureLogs,
      event: 'sync.hermes_session.degraded',
      source: 'hermes_android_fcm',
    );
  });

  test('a native FCM failure keeps its push reason in the log', () async {
    final failureLogs = captureServiceFailureLogs();
    final platform = FakeHermesFcmPlatform(
      currentInstallationId: null,
      currentInstallationIdError: PlatformException(
        code: 'fcm_play_services_missing',
      ),
      pendingError: PlatformException(code: 'fcm_play_services_missing'),
    );
    final bridge = HermesAndroidFcmBridge(platform: platform);
    final source = HermesAndroidFcmPushTokenSource(bridge);
    addTearDown(bridge.dispose);

    await expectLater(source.currentToken(), throwsA(isA<PlatformException>()));
    expect(await bridge.pendingSignals(), isEmpty);

    await Future<void>.delayed(Duration.zero);
    for (final operation in ['current_installation_id', 'pending_signals']) {
      final line = failureLogs.singleWhere(
        (line) =>
            line.contains('event=sync.hermes_session.degraded ') &&
            line.contains('name=$operation '),
      );
      expect(line, contains('reason=push_play_services_missing'));
      expect(line, contains('errorCode=hermes_push_unavailable'));
      expect(line, isNot(contains('unknown_sync')));
    }
  });

  test('a printable value that is not a Firebase FID is rejected', () async {
    final platform = FakeHermesFcmPlatform(
      currentInstallationId: 'printable-but-not-a-real-fid',
    );
    final bridge = HermesAndroidFcmBridge(platform: platform);
    final source = HermesAndroidFcmPushTokenSource(bridge);
    addTearDown(bridge.dispose);

    expect(await source.currentToken(), isNull);
  });

  test('shares one native event subscription and disposes it', () async {
    final platform = FakeHermesFcmPlatform(currentInstallationId: null);
    final bridge = HermesAndroidFcmBridge(platform: platform);

    final first = bridge.events.listen((_) {});
    final second = bridge.events.listen((_) {});
    expect(platform.listenCount, 1);

    await first.cancel();
    await second.cancel();
    await bridge.dispose();
    expect(platform.cancelCount, 1);
    expect(platform.disposeCount, 1);
  });

  test(
    'reads pending generic signals and acknowledges the exact signal',
    () async {
      final platform = FakeHermesFcmPlatform(
        currentInstallationId: null,
        pending: [
          {
            'type': 'tap',
            'event_type': 'unbound_relay_event',
            'gateway_id': 'gateway-1',
            'channel_id': 'channel-1',
            'event_id': 'event-1',
            'cursor': '7',
          },
          {'type': 'resync'},
        ],
      );
      final bridge = HermesAndroidFcmBridge(platform: platform);
      addTearDown(bridge.dispose);

      final signals = await bridge.pendingSignals();
      expect(signals.map((signal) => signal.kind), [
        HermesAndroidFcmSignalKind.tap,
        HermesAndroidFcmSignalKind.resync,
      ]);
      expect(signals.first.cursor, 7);

      await bridge.acknowledge(signals.first);
      expect(platform.acknowledged.single, signals.first.toPlatformMap());
    },
  );

  test(
    'unparseable native signals stay queued and log a value-free reason',
    () async {
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final platform = FakeHermesFcmPlatform(
        currentInstallationId: null,
        pending: [
          {'type': 'private-invalid-canary'},
        ],
      );
      final bridge = HermesAndroidFcmBridge(platform: platform);
      addTearDown(bridge.dispose);
      expect(await bridge.pendingSignals(), isEmpty);
      expect(platform.acknowledged, isEmpty);
      expect(lines, contains(contains('reason=invalid_native_signal')));
      expect(lines, contains(contains('errorCode=target_unavailable')));
      expect(lines, isNot(contains(contains('private-invalid-canary'))));
    },
  );

  test(
    'E2E native navigation retains transport through parsing and ACK',
    () async {
      final native = <String, Object>{
        'type': 'tap',
        'event_type': 'unbound_relay_event',
        'gateway_id': 'gw-agent',
        'channel_id': 'e2e',
        'event_id': 'e2e:abababababababababababababababab:3:42',
        'cursor': '42',
        'transport': 'e2e_v1',
      };
      final platform = FakeHermesFcmPlatform(
        currentInstallationId: null,
        pending: [native],
      );
      final bridge = HermesAndroidFcmBridge(platform: platform);
      addTearDown(bridge.dispose);
      final pending = await bridge.pendingSignals();
      expect(pending, hasLength(1));
      expect(pending.single.toPlatformMap(), native);
      await bridge.acknowledge(pending.single);
      expect(platform.acknowledged.single, native);
      expect(
        HermesAndroidFcmSignal.fromPlatform({
          ...native,
          'transport': 'unknown',
        }),
        isNull,
      );
    },
  );

  test('rejects relay coordinates above the Hermes wire limit', () {
    expect(
      HermesAndroidFcmSignal.fromPlatform({
        'type': 'wake',
        'event_type': 'unbound_relay_event',
        'gateway_id': List.filled(201, 'x').join(),
        'channel_id': 'channel-1',
        'event_id': 'event-1',
        'cursor': '7',
      }),
      isNull,
    );
  });
}
