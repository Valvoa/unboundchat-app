// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:platform_api/platform_api.dart';
import 'package:unboundchat/services/hermes/hermes_platform_push.dart';
import 'package:unboundchat/services/hermes/hermes_webpush_credential.dart';
import 'package:unboundchat/services/hermes/hermes_relay_client.dart';
import 'package:unboundchat/services/hermes/hermes_preview_outcome_log.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

void main() {
  final credential = jsonEncode({
    'endpoint': 'https://push.example.org/private-target?up=1',
    'p256dh': 'B${'A' * 86}',
    'auth': 'A' * 22,
  });
  final lines = <String>[];
  setUp(() {
    lines.clear();
    AppLogger.instance.installSessionSink(lines.add);
  });
  tearDown(AppLogger.instance.clearSessionSink);

  test('endpoint and rotations enter the UnifiedPush namespace', () async {
    final port = _Push(
      PushRegistration(
        provider: PushProvider.unifiedPush,
        credential: credential,
      ),
    );
    addTearDown(port.controller.close);
    final source = HermesPlatformPushTokenSource(port);
    final token = await source.currentToken();
    expect(token?.provider, HermesPushProvider.unifiedPush);
    expect(token?.value, credential);
    final next = source.tokenChanges.first;
    port.controller.add(PlatformResult.ok(port.registration));
    expect((await next)?.value, credential);
    expect(lines.join(), contains('event=api.hermes_push.started'));
    expect(lines.join(), contains('event=api.hermes_push.ok'));
    expect(lines.join(), isNot(contains('private-target')));
  });

  test('stream faults log a stable code without private error text', () async {
    final port = _Push(
      PushRegistration(
        provider: PushProvider.unifiedPush,
        credential: credential,
      ),
    );
    addTearDown(port.controller.close);
    final next = HermesPlatformPushTokenSource(port).tokenChanges.first;
    port.controller.addError(StateError('sensitive-native-endpoint'));
    await expectLater(next, throwsStateError);
    expect(lines.join(), contains('event=api.hermes_push.failed'));
    expect(lines.join(), contains('hermes_push_unavailable'));
    expect(lines.join(), isNot(contains('sensitive-native-endpoint')));
  });

  test(
    'platform acquisition faults stay bounded and log a stable code',
    () async {
      final port = _Push(
        PushRegistration(
          provider: PushProvider.unifiedPush,
          credential: credential,
        ),
      )..error = StateError('sensitive-native-endpoint');
      addTearDown(port.controller.close);
      await expectLater(
        HermesPlatformPushTokenSource(port).currentToken(),
        throwsStateError,
      );
      expect(
        lines.join(),
        contains('event=performance.bounded_operation.failed'),
      );
      expect(lines.join(), contains('hermes_push_unavailable'));
      expect(lines.join(), isNot(contains('sensitive-native-endpoint')));
    },
  );

  test('unregistration removes the target and logs a stable code', () async {
    final port = _Push(
      PushRegistration(
        provider: PushProvider.unifiedPush,
        credential: credential,
      ),
    );
    addTearDown(port.controller.close);
    final next = HermesPlatformPushTokenSource(port).tokenChanges.first;
    port.controller.add(
      const PlatformResult.withStatus(PlatformStatus.unavailable),
    );
    expect(await next, isNull);
    expect(lines.join(), contains('event=api.hermes_push.degraded'));
    expect(lines.join(), contains('hermes_push_unavailable'));
  });

  test('bad endpoint fails and logs without leaking its URL', () async {
    final bad = credential.replaceFirst('https:', 'http:');
    final port = _Push(
      PushRegistration(provider: PushProvider.unifiedPush, credential: bad),
    );
    addTearDown(port.controller.close);
    await expectLater(
      HermesPlatformPushTokenSource(port).currentToken(),
      throwsArgumentError,
    );
    expect(lines.join(), contains('event=api.hermes_push.failed'));
    expect(lines.join(), contains('hermes_push_invalid'));
    expect(lines.join(), isNot(contains('private-target')));
  });

  test('native cold-start events drain into the exported log', () {
    const HermesPreviewOutcomeLog().record([
      for (final outcome in [
        'push_register_started',
        'push_rotate_ok',
        'push_receive_ok',
        'push_unregister_ok',
        'push_failed',
        'push_degraded',
      ])
        {
          'outcome': outcome,
          'reason': 'native_crypto_unavailable',
          'timestampMs': 10,
        },
    ]);
    expect(
      lines.where((l) => l.contains('event=api.hermes_push.')),
      hasLength(6),
    );
    expect(lines.join(), contains('hermes_push_unavailable'));
    expect(lines.join(), contains('push_receive_ok'));
    expect(lines.join(), contains('native_crypto_unavailable'));
  });

  test(
    'WebPush credential rejects extra keys, credentials and Apple context',
    () {
      for (final value in [
        credential.replaceFirst('https:', 'http:'),
        credential.replaceFirst(
          'push.example.org',
          'user:pass@push.example.org',
        ),
        jsonEncode({
          'endpoint': 'https://push.example.org',
          'p256dh': 'bad',
          'auth': 'bad',
        }),
      ]) {
        expect(
          () => validateHermesWebPushCredential(value),
          throwsArgumentError,
        );
      }
      expect(
        () => HermesPushToken(
          HermesPushProvider.unifiedPush,
          credential,
          environment: 'production',
          topic: 'topic',
        ).validate(),
        throwsArgumentError,
      );
    },
  );
}

final class _Push implements PushPort {
  _Push(this.registration);
  final PushRegistration registration;
  Object? error;
  final controller =
      StreamController<PlatformResult<PushRegistration>>.broadcast();
  @override
  bool get supported => true;
  @override
  Stream<PlatformResult<PushRegistration>> get changes => controller.stream;
  @override
  Future<PlatformResult<PushRegistration>> current() async {
    final failure = error;
    if (failure != null) throw failure;
    return PlatformResult.ok(registration);
  }
}
