// SPDX-License-Identifier: MIT
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show User;
import 'package:unboundchat/core/config/supabase_providers.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/services/hermes/hermes_android_fcm.dart';
import 'package:unboundchat/services/hermes/hermes_preview_registration.dart';
import 'package:unboundchat/services/hermes/hermes_preview_veto.dart';
import 'package:unboundchat/services/hermes/hermes_relay_client.dart';
import 'package:unboundchat/services/hermes/hermes_relay_protocol.dart';
import 'package:unboundchat/services/hermes/hermes_relay_providers.dart';
import 'package:unboundchat/services/hermes/hermes_relay_session.dart';
import 'package:unboundchat/services/notifications/notification_content_settings.dart';
import 'package:unboundchat/services/sync/sync_identity_guard.dart';

import '../../../helpers/test_database.dart';

const _device = '11111111-1111-4111-8111-111111111111';
const _generation = '22222222-2222-4222-8222-222222222222';
const _origin = 'https://hermes.unboundchat.net';
const _credential = HermesPreviewCredential('opaque-test-key', 2000000000000);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));
  late _Platform platform;
  late HermesAndroidFcmBridge bridge;
  late HermesPreviewRegistration previews;
  late List<(String, String)> mints;
  late Future<HermesPreviewCredential> Function() reply;
  var encrypted = false;

  setUp(() {
    encrypted = false;
    platform = _Platform();
    bridge = HermesAndroidFcmBridge(platform: platform);
    mints = [];
    reply = () async => _credential;
    previews = HermesPreviewRegistration(
      bridge: bridge,
      relayOrigin: _origin,
      requireLegacy: (_) async {
        if (encrypted) throw const FormatException('downgrade_refused');
      },
      now: () => DateTime.fromMillisecondsSinceEpoch(1000),
      mint: (gateway, device) {
        mints.add((gateway, device));
        return reply();
      },
    );
    previews.setAccount('account-one');
  });
  tearDown(() async {
    previews.dispose();
    await previews.waitForIdle();
    await bridge.dispose();
  });

  for (final variant in [
    'same group',
    'preexisting retirement',
    'foreign close',
    'ungrouped close',
    'changed partition',
    'pending admission',
    'missing plugin',
    'disposed registration',
  ]) {
    test('group preview release respects $variant', () async {
      const account = 'account-one';
      const partition = 'retained partition';
      final group = Object();
      var revision = 0;
      Future<HermesPreviewOwner?> ordinaryAdmission() =>
          bridge.admitPreviewOwner(
            account: account,
            partition: partition,
            enabled: true,
            terminal: false,
            revision: ++revision,
            isCurrent: () => true,
          );
      final owner = (await ordinaryAdmission())!;
      final oldLifetime = platform.admissions.last['ownerLifetime'];
      final closeReply = Completer<void>();
      platform.departureReply = closeReply.future;
      Future<HermesPreviewOwner?>? pending;
      Map? pendingArgs;
      final admissionReply = Completer<Object?>();
      if (variant == 'pending admission') {
        platform.admit = (args) {
          pendingArgs = args;
          return admissionReply.future;
        };
        pending = ordinaryAdmission();
        expect(pendingArgs, isNotNull);
      }
      if (variant == 'missing plugin') {
        platform.missing = true;
        expect(await ordinaryAdmission(), isNull);
      }
      if (variant == 'preexisting retirement') previews.depart(account);
      final close = previews.depart(account, group: group);
      if (variant == 'foreign close') previews.depart(account, group: Object());
      if (variant == 'ungrouped close') previews.depart(account);
      previews.depart(account, group: group);
      if (variant == 'disposed registration') previews.dispose();

      final before = platform.calls.length;
      final allowed = variant == 'same group';
      expect(
        previews.rearmDeparture(
          account,
          group,
          variant == 'changed partition' ? 'successor partition' : partition,
          owner,
        ),
        allowed,
      );
      expect(
        previews.rearmDeparture(account, group, partition, owner),
        isFalse,
      );
      expect(platform.calls, hasLength(before));
      if (pending != null) {
        admissionReply.complete({
          'ownerLifetime': pendingArgs!['ownerLifetime'],
          'terminal': false,
          'enabled': true,
        });
        expect(await pending, isNull);
      }
      platform.missing = false;
      platform.admit = null;
      final previousRequests = platform.admissions.length;
      final fresh = await ordinaryAdmission();
      expect(platform.admissions.length - previousRequests, allowed ? 1 : 0);
      if (allowed) {
        expect(fresh, allOf(isNotNull, isNot(same(owner))));
        expect(platform.admissions.last['ownerLifetime'], isNot(oldLifetime));
      } else {
        expect(fresh, isNull);
      }
      closeReply.complete();
      await close.closed;
      expect(await ordinaryAdmission(), same(fresh));
    });
  }

  test('E2E preview registration never asks for a relay preview key', () async {
    encrypted = true;
    previews.setEnabled(true);
    previews.registrationCallback()('gateway', _device, () => true);
    await previews.waitForIdle();
    expect(mints, isEmpty);
    expect(platform.credentials, isEmpty);
  });

  test('pairing fences a legacy mint that was already in flight', () async {
    final held = Completer<HermesPreviewCredential>();
    reply = () => held.future;
    previews.setEnabled(true);
    previews.registrationCallback()('gateway', _device, () => true);
    while (mints.isEmpty) {
      await Future<void>.delayed(Duration.zero);
    }
    encrypted = true;
    held.complete(_credential);
    await previews.waitForIdle();
    expect(platform.credentials, isEmpty);
  });

  test(
    'startup keeps native credentials and transient failures retry',
    () async {
      expect(
        platform.calls.where((call) => call.$1 == 'clearPreviewCredential'),
        isEmpty,
      );
      var attempts = 0;
      reply = () async {
        if (++attempts < 3) {
          throw const HermesRelayTransportException(
            HermesRelayTransportFailure.networkUnavailable,
          );
        }
        return _credential;
      };
      previews.setEnabled(true);
      previews.registrationCallback()('gateway', _device, () => true);
      await previews.waitForIdle();
      expect(attempts, 3);
      expect(platform.credentials, hasLength(1));
      expect(
        platform.calls.where((call) => call.$1 == 'clearPreviewCredential'),
        isEmpty,
      );
    },
  );

  test(
    'persistent transient failure is bounded and keeps credential',
    () async {
      reply = () async => throw const HermesRelayTransportException(
        HermesRelayTransportFailure.timedOut,
      );
      previews.setEnabled(true);
      previews.registrationCallback()('gateway', _device, () => true);
      await previews.waitForIdle();
      expect(mints, hasLength(3));
      expect(
        platform.calls.where((call) => call.$1 == 'clearPreviewCredential'),
        isEmpty,
      );
    },
  );

  test('401 refusal clears credential without retry', () async {
    reply = () async => throw const HermesRelayTransportException(
      HermesRelayTransportFailure.unauthenticated,
      statusCode: 401,
    );
    previews.setEnabled(true);
    previews.registrationCallback()('gateway', _device, () => true);
    await previews.waitForIdle();
    expect(mints, hasLength(1));
    expect(platform.calls.last.$1, 'clearPreviewCredential');
    expect(platform.calls.last.$2, {'gatewayId': 'gateway'});
  });

  test(
    'native re-mint request drains into the registered gateway mint',
    () async {
      previews.setEnabled(true);
      previews.registrationCallback()('gateway', _device, () => true);
      await previews.waitForIdle();
      expect(mints, hasLength(1));
      platform.remintRequests = ['gateway'];
      await bridge.drainPreviewOutcomes();
      await previews.waitForIdle();
      expect(mints, hasLength(2));
    },
  );

  test('anonymous startup never mints; toggle on mints; off clears', () async {
    final callback = previews.registrationCallback();
    callback('gateway', _device, () => true);
    await previews.waitForIdle();
    expect(mints, isEmpty);
    expect(platform.enabled, isEmpty);
    previews.setEnabled(true);
    await previews.waitForIdle();
    expect(mints, [('gateway', _device)]);
    expect(platform.credentials.single['relayOrigin'], _origin);
    expect(platform.credentials.single['expiresAt'], _credential.expiresAt);
    previews.setEnabled(false);
    expect(platform.enabled.last, false);
    final (method, args) = platform.calls.last;
    expect(method, 'setPreviewEnabled');
    expect(args, {'enabled': false, 'devicePreviewsEnabled': false});
  });

  test(
    'late old-account reply is dropped, even after signing back in',
    () async {
      final pending = Completer<HermesPreviewCredential>();
      reply = () => pending.future;
      previews.setEnabled(true);
      final oldCallback = previews.registrationCallback();
      oldCallback('gateway', _device, () => true);
      await Future<void>.delayed(Duration.zero);
      expect(mints, hasLength(1));
      await previews.depart('account-one').closed;
      expect(previews.enabled, false);
      expect(platform.calls.last.$1, 'clearPreviewCredential');
      expect((platform.calls.last.$2 as Map)['departure'], true);
      previews.setAccount('account-two');
      previews.setAccount('account-one');
      oldCallback('gateway', _device, () => true);
      pending.complete(_credential);
      await previews.waitForIdle();
      expect(mints, hasLength(1));
      expect(platform.credentials, isEmpty);
    },
  );

  test(
    'gateway removal and stale generation drop an in-flight reply',
    () async {
      previews.setEnabled(true);
      for (final remove in [true, false]) {
        final pending = Completer<HermesPreviewCredential>();
        reply = () => pending.future;
        var current = true;
        final callback = previews.registrationCallback();
        callback('gateway', _device, () => current);
        if (remove) {
          callback('gateway', null, () => false);
          expect(platform.calls.last.$2, {'gatewayId': 'gateway'});
        } else {
          current = false;
        }
        pending.complete(_credential);
        await previews.waitForIdle();
        expect(platform.credentials, isEmpty);
      }
    },
  );

  test('privacy off fences a pending reply', () async {
    final pending = Completer<HermesPreviewCredential>();
    reply = () => pending.future;
    previews.setEnabled(true);
    previews.registrationCallback()('gateway', _device, () => true);
    previews.setEnabled(false);
    pending.complete(_credential);
    await previews.waitForIdle();
    expect(platform.credentials, isEmpty);
  });

  test('old push reply cannot overwrite the latest registration', () async {
    final pending = Completer<HermesPreviewCredential>();
    reply = () => pending.future;
    previews.setEnabled(true);
    final callback = previews.registrationCallback();
    var oldIsCurrent = true;
    callback('gateway', _device, () => oldIsCurrent);
    reply = () async => const HermesPreviewCredential('new-key', 2000000000000);
    oldIsCurrent = false;
    callback('gateway', _device, () => true);
    pending.complete(_credential);
    await previews.waitForIdle();
    expect(platform.credentials.single['credential'], 'new-key');
  });

  test(
    'same push revision starts only one mint, including while pending',
    () async {
      final pending = Completer<HermesPreviewCredential>();
      reply = () => pending.future;
      previews.setEnabled(true);
      final callback = previews.registrationCallback();
      var current = true;
      callback('gateway', _device, () => current);
      callback('gateway', _device, () => current);
      await Future<void>.delayed(Duration.zero);
      expect(mints, hasLength(1));
      pending.complete(_credential);
      await previews.waitForIdle();
      callback('gateway', _device, () => current);
      await previews.waitForIdle();
      expect(mints, hasLength(1));

      current = false;
      callback('gateway', _device, () => true);
      await previews.waitForIdle();
      expect(mints, hasLength(2));
    },
  );

  test('older native builds quietly tolerate all preview methods', () async {
    platform.missing = true;
    await bridge.setPreviewEnabled(true);
    await bridge.clearPreviewCredential();
    await bridge.setPreviewCredential(
      gatewayId: 'gateway',
      deviceId: _device,
      credential: _credential,
      relayOrigin: _origin,
    );
  });

  for (final v2 in [false, true]) {
    test(
      'v${v2 ? 2 : 1} mints only after push; failure never blocks live',
      () async {
        final db = createTestDatabase();
        final relay = _Relay(v2: v2);
        final source = _PushSource();
        var user = 'account-one';
        final session = HermesRelaySession(
          repository: DriftHermesMessengerRepository(db),
          relay: relay,
          identityGuard: SyncIdentityGuard(
            identity: LocalDataIdentity.authenticated('account-one'),
            currentSupabaseUserId: () => user,
          ),
          onRegistrationChanged: previews.registrationCallback(),
          reconnectDelays: const [Duration(hours: 1)],
        );
        addTearDown(() async {
          await session.dispose(cause: HermesSocketRetireCause.lifecycle);
          await source.changes.close();
          await db.close();
        });
        previews.setEnabled(true);
        final pending = Completer<HermesPreviewCredential>();
        reply = () => pending.future;
        await session.start(localDeviceId: _device, pushTokenSource: source);
        await relay.pushEntered.future;
        expect(relay.deviceRegistered, true);
        expect(relay.pushRegistered, false);
        expect(mints, isEmpty);
        expect(relay.opened, 1);
        relay.pushRelease.complete();
        // This drains registration but must NOT wait for the pending mint.
        await session.waitForIdle();
        expect(mints, [('gateway', _device)]);
        expect(session.lastFailure, isNull);
        pending.completeError(
          const HermesRelayTransportException(
            HermesRelayTransportFailure.remoteRejected,
            statusCode: 503,
          ),
        );
        await previews.waitForIdle();
        expect(
          platform.calls.where((call) => call.$1 == 'clearPreviewCredential'),
          isEmpty,
        );
        expect(mints, hasLength(3));
        expect(relay.opened, 1);
        expect(session.lastFailure, isNull);

        reply = () async => _credential;
        source.changes.add(
          const HermesPushToken(HermesPushProvider.fcm, 'new-fid'),
        );
        await session.waitForIdle();
        await previews.waitForIdle();
        expect(mints, hasLength(4));
        expect(platform.credentials, hasLength(1));

        relay.generation = '33333333-3333-4333-8333-333333333333';
        relay.createdAt++;
        await session.synchronizeNow();
        await session.waitForIdle();
        await previews.waitForIdle();
        expect(mints.length, greaterThan(2));

        final priorPuts = relay.putCalls;
        final priorMints = mints.length;
        previews.setEnabled(false);
        session.refreshPushRegistration();
        await session.waitForIdle();
        await previews.waitForIdle();
        expect(relay.putCalls, priorPuts + 1);
        expect(mints, hasLength(priorMints));

        source.changes.add(null);
        expect(platform.calls.last.$1, 'clearPreviewCredential');
        await session.waitForIdle();
        relay.gateways.clear();
        await session.synchronizeNow();
        expect(platform.calls.last.$2, {'gatewayId': 'gateway'});
        user = 'account-two';
      },
    );
  }

  test('Guest reconciles the raw choice with one call per change', () {
    final previews = HermesPreviewRegistration(
      bridge: bridge,
      relayOrigin: _origin,
      mint: (_, _) async => _credential,
    );
    addTearDown(previews.dispose);
    previews.setAccount(null);
    platform.calls.clear();
    previews.setEnabled(true);
    expect(platform.calls.single.$1, 'setPreviewEnabled');
    expect(platform.calls.single.$2, {
      'enabled': false,
      'devicePreviewsEnabled': true,
    });
    platform.calls.clear();
    previews.setEnabled(false);
    expect(platform.calls.single.$1, 'setPreviewEnabled');
    expect(platform.calls.single.$2, {
      'enabled': false,
      'devicePreviewsEnabled': false,
    });
  });

  test('saved anonymous choice reaches native before any mint', () async {
    SharedPreferences.setMockInitialValues({
      'notification_content_visibility': 'anonymous',
    });
    final root = await Directory.systemTemp.createTemp('preview-mint-');
    addTearDown(() => root.delete(recursive: true));
    final mintRelay = _PreviewRelay();
    final container = ProviderContainer(
      overrides: [
        hermesRelayClientProvider.overrideWithValue(mintRelay),
        hermesPreviewVetoProvider.overrideWithValue(
          HermesPreviewVeto(
            resolveRoot: () async => root.path,
            replace: (_, text) async {
              await File(
                '${root.path}/hermes_preview_veto',
              ).writeAsString(text);
            },
          ),
        ),
        hermesAndroidFcmBridgeProvider.overrideWithValue(bridge),
        hermesRelayBaseUriProvider.overrideWithValue(Uri.parse(_origin)),
        currentUserProvider.overrideWithValue(
          const User(
            id: 'account-one',
            appMetadata: {},
            userMetadata: {},
            aud: 'authenticated',
            createdAt: '',
          ),
        ),
      ],
    );
    addTearDown(container.dispose);
    container
        .read(localDataIdentityProvider.notifier)
        .setForTesting(LocalDataIdentity.authenticated('account-one'));
    final owner = container.read(hermesPreviewRegistrationProvider)!;
    owner.registrationCallback()('gateway', _device, () => true);
    await _awaitPreviewAdmission(container);
    await container
        .read(notificationContentVisibilityProvider.notifier)
        .current();
    await Future<void>.value();
    await owner.waitForIdle();
    expect(platform.credentials, isEmpty);
    expect(platform.admissions.map((call) => call['enabled']), [false]);
    expect(mintRelay.calls, 0);
    await container
        .read(notificationContentVisibilityProvider.notifier)
        .setVisibility(NotificationContentVisibility.showContent);
    // The saved choice is published after the write; drain its provider mirror.
    await _awaitPreviewAdmission(container, enabled: true, owner: owner);
    await owner.waitForIdle();
    expect(mintRelay.calls, 1);
    expect(platform.credentials, hasLength(1));
    await container
        .read(notificationContentVisibilityProvider.notifier)
        .setVisibility(NotificationContentVisibility.anonymous);
    await _awaitPreviewAdmission(container, owner: owner);
    expect(platform.enabled.last, false);
  });

  for (final (name, account, on, expected) in [
    ('off', 'account-one', false, 'clearPreviewCredential'),
    ('cold mismatch', 'account-two', true, 'setPreviewAccount'),
    ('cold Guest', null, true, 'clearPreviewCredential'),
    ('cold matching account', 'account-one', true, 'setPreviewAccount'),
  ]) {
    test(
      'legacy erasure dispatches even when admission never replies: $name',
      () async {
        SharedPreferences.setMockInitialValues({
          'notification_content_visibility': on ? 'showContent' : 'anonymous',
        });
        final root = await Directory.systemTemp.createTemp('preview-erasure-');
        addTearDown(() => root.delete(recursive: true));
        final entered = Completer<void>();
        final held = Completer<Object?>();
        addTearDown(() => held.complete(null));
        platform.calls.clear();
        platform.admit = (request) {
          if (!entered.isCompleted) entered.complete();
          return held.future;
        };
        final container = ProviderContainer(
          overrides: [
            hermesPreviewVetoProvider.overrideWithValue(
              HermesPreviewVeto(resolveRoot: () async => root.path),
            ),
            hermesAndroidFcmBridgeProvider.overrideWithValue(bridge),
            currentUserProvider.overrideWithValue(
              account == null
                  ? null
                  : User(
                      id: account,
                      appMetadata: const {},
                      userMetadata: const {},
                      aud: 'authenticated',
                      createdAt: '',
                    ),
            ),
          ],
        );
        addTearDown(container.dispose);
        if (account != null) {
          container
              .read(localDataIdentityProvider.notifier)
              .setForTesting(LocalDataIdentity.authenticated(account));
        }
        container.read(hermesPreviewRegistrationProvider);
        await entered.future.timeout(const Duration(seconds: 10));
        if (name != 'cold matching account') {
          expect(platform.calls.map((call) => call.$1), contains(expected));
        }
        if (expected == 'setPreviewAccount') {
          final mirrors = platform.calls.where((call) => call.$1 == expected);
          for (final mirror in mirrors) {
            expect(mirror.$2, {'account': account});
          }
          expect(
            platform.calls.where((call) => call.$1 == 'clearPreviewCredential'),
            isEmpty,
          );
        }
        expect(container.read(hermesAdmittedPreviewOwnerProvider), isNull);
      },
    );
  }

  test(
    'mint uses exact POST bearer contract and strict bounded reply',
    () async {
      final adapter = _Adapter();
      final client = HermesRelayClient(
        baseUri: Uri.parse(_origin),
        dio: Dio()..httpClientAdapter = adapter,
        auth: _Auth(),
        now: () => DateTime.fromMillisecondsSinceEpoch(1000),
      );
      final result = await client.mintPreviewCredential('gateway', _device);
      expect(result.credential, _credential.credential);
      expect(adapter.request!.method, 'POST');
      expect(
        adapter.request!.uri.toString(),
        '$_origin/v1/relay/gateways/gateway/devices/$_device/preview-credential',
      );
      expect(
        adapter.request!.headers['Authorization'],
        'Bearer foreground-bearer',
      );
      expect(adapter.request!.followRedirects, false);
      for (final body in [
        {'credential': 'x' * 513, 'expiresAt': 2000000000000},
        {'credential': 'key', 'expiresAt': 1000},
        {'credential': 'key', 'expiresAt': 2000000000000, 'extra': true},
      ]) {
        adapter.body = body;
        await expectLater(
          client.mintPreviewCredential('gateway', _device),
          throwsException,
        );
      }
      for (final status in [404, 503]) {
        adapter.status = status;
        await expectLater(
          client.mintPreviewCredential('gateway', _device),
          throwsA(isA<HermesRelayTransportException>()),
        );
      }
    },
  );
}

Future<void> _awaitPreviewAdmission(
  ProviderContainer container, {
  bool enabled = false,
  HermesPreviewRegistration? owner,
}) async {
  final watch = Stopwatch()..start();
  while (container.read(hermesAdmittedPreviewOwnerProvider) == null ||
      (owner != null && owner.enabled != enabled)) {
    if (watch.elapsed > const Duration(seconds: 3)) {
      fail('preview admission timed out');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

final class _Platform implements HermesAndroidFcmPlatform {
  final calls = <(String, Object?)>[];
  Future<Object?> Function(Map)? admit;
  Future<void>? departureReply;
  List<String> remintRequests = [];
  bool missing = false;
  Iterable<Map> get admissions => calls
      .where(
        (call) =>
            call.$1 == 'setE2ePreviewContext' &&
            (call.$2 as Map).containsKey('terminal'),
      )
      .map((call) => call.$2 as Map);
  List<bool> get enabled => calls
      .where((c) => c.$1 == 'setPreviewEnabled')
      .map((c) => (c.$2 as Map)['enabled'] as bool)
      .toList();
  List<Map> get credentials => calls
      .where((c) => c.$1 == 'setPreviewCredential')
      .map((c) => c.$2 as Map)
      .toList();
  @override
  Stream<Object?> get events => const Stream.empty();
  @override
  Future<Object?> invokeMethod(String method, [Object? arguments]) async {
    if (missing) throw MissingPluginException();
    calls.add((method, arguments));
    if (departureReply != null &&
        method == 'clearPreviewCredential' &&
        arguments is Map &&
        arguments['departure'] == true) {
      await departureReply;
    }
    if (method == 'setE2ePreviewContext' && arguments is Map) {
      final handler = admit;
      if (handler != null) return handler(arguments);
      return {
        'ownerLifetime': arguments['ownerLifetime'],
        'terminal': arguments['terminal'],
        'enabled': arguments['enabled'],
      };
    }
    if (method == 'drainPreviewRemintRequests') {
      final drained = remintRequests;
      remintRequests = [];
      return drained;
    }
    return null;
  }

  @override
  Future<void> dispose() async {}
}

final class _PushSource implements HermesPushTokenSource {
  final changes = StreamController<HermesPushToken?>.broadcast(sync: true);
  @override
  Future<HermesPushToken?> currentToken() async =>
      const HermesPushToken(HermesPushProvider.fcm, 'fid');
  @override
  Stream<HermesPushToken?> get tokenChanges => changes.stream;
}

final class _Relay
    implements HermesRelayTransport, HermesRelayVersionedTransport {
  _Relay({required this.v2});
  final bool v2;
  bool deviceRegistered = false;
  bool pushRegistered = false;
  int opened = 0;
  int putCalls = 0;
  int createdAt = 1;
  String generation = _generation;
  final pushRelease = Completer<void>();
  final pushEntered = Completer<void>();
  final gateways = [
    const HermesRelayGateway(gatewayId: 'gateway', active: true),
  ];
  @override
  Future<List<HermesRelayGateway>> listActiveGateways() async =>
      gateways.toList();
  @override
  Future<List<HermesRelayChannel>> listChannels(String gatewayId) async => [];
  @override
  Future<HermesRelayDevice> registerDevice(
    String gatewayId,
    String deviceId,
  ) async {
    deviceRegistered = true;
    return HermesRelayDevice(deviceId: deviceId, createdAt: createdAt);
  }

  @override
  Future<HermesRelayProtocolDescriptor> discoverProtocol({
    int maximumVersion = 2,
    Set<HermesRelayProtocolCapability> acceptedCapabilities =
        hermesRelaySupportedCapabilities,
  }) async => v2
      ? HermesRelayProtocolDescriptor.fromJson({
          'protocolVersion': 2,
          'capabilities': [
            'typed_text_actions',
            'typed_text_events',
            'history_gaps',
          ],
          'actions': ['send_text'],
          'eventTypes': ['message_created', 'message_edited'],
        })
      : HermesRelayProtocolDescriptor.legacyV1();
  @override
  Future<HermesRelayVersionedDevice> registerDeviceV2(
    String gatewayId,
    String deviceId, {
    required HermesRelayProtocolDescriptor protocol,
  }) async {
    deviceRegistered = true;
    return HermesRelayVersionedDevice.fromJson({
      'protocolVersion': 2,
      'deviceId': deviceId,
      'createdAt': createdAt,
      'deviceGeneration': generation,
    });
  }

  @override
  Future<void> putPushToken({
    required String gatewayId,
    required String deviceId,
    required HermesPushToken token,
  }) async {
    putCalls++;
    expect(deviceRegistered, true);
    if (!pushEntered.isCompleted) pushEntered.complete();
    await pushRelease.future;
    pushRegistered = true;
  }

  @override
  Future<void> deletePushToken({
    required String gatewayId,
    required String deviceId,
  }) async {}
  @override
  Future<HermesRelayEventPage> pageEvents({
    required String gatewayId,
    required String deviceId,
    required int afterCursor,
    int limit = 50,
  }) async => HermesRelayEventPage(events: [], nextCursor: afterCursor);
  @override
  Future<HermesRelayEventPageV2> pageEventsV2({
    required String gatewayId,
    required String deviceId,
    required String deviceGeneration,
    required int afterCursor,
    int limit = 50,
    required HermesRelayProtocolDescriptor protocol,
  }) async => HermesRelayEventPageV2.fromJson(
    {
      'protocolVersion': 2,
      'kind': 'empty',
      'deviceGeneration': deviceGeneration,
      'events': [],
      'nextCursor': afterCursor,
    },
    expectedGatewayId: gatewayId,
    expectedDeviceGeneration: deviceGeneration,
    afterCursor: afterCursor,
    limit: limit,
  );
  @override
  Future<HermesRelayLiveSocket> openLive({
    required String gatewayId,
    required String deviceId,
  }) async {
    opened++;
    return _Socket();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _Socket implements HermesRelayLiveSocket {
  // An immediately closed stream starts the real reconnect timer in this test.
  final _frames = StreamController<Object?>.broadcast();

  @override
  Future<void> get ready async {}
  @override
  Stream<Object?> get frames => _frames.stream;
  @override
  Future<void> close() => _frames.close();
}

final class _Auth implements HermesRelayAuthSession {
  @override
  String? currentAccessToken() => 'foreground-bearer';
  @override
  Future<bool> ensureValidToken() async => true;
  @override
  void verifyIdentity() {}
}

final class _Adapter implements HttpClientAdapter {
  RequestOptions? request;
  int status = 200;
  Map<String, Object> body = {
    'credential': _credential.credential,
    'expiresAt': _credential.expiresAt,
  };
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    request = options;
    return ResponseBody.fromString(
      jsonEncode(body),
      status,
      headers: {
        Headers.contentTypeHeader: ['application/json'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

final class _PreviewRelay
    implements HermesRelayTransport, HermesPreviewTransport {
  int calls = 0;
  @override
  Future<HermesPreviewCredential> mintPreviewCredential(
    String gatewayId,
    String deviceId,
  ) async {
    calls++;
    return _credential;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
