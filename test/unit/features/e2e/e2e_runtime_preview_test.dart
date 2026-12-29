// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/e2e/data/e2e_gateway_providers.dart';
import 'package:unboundchat/features/e2e/data/e2e_runtime_provider.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_messenger_provider.dart';
import 'package:unboundchat/services/e2e/e2e_push_registration.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/hermes/hermes_android_fcm.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_mailbox.dart';
import 'package:unboundchat/services/hermes/hermes_relay_providers.dart';
import 'package:unboundchat/services/hermes/hermes_preview_veto.dart';
import 'package:unboundchat/services/hermes/hermes_relay_session.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/notifications/notification_content_settings.dart';
import 'package:unboundchat/core/config/supabase_providers.dart';

const _route = {
  'mode': 'e2e_v1',
  'url': 'wss://mailbox.example/e2e/v1',
  'routing': 'hosted',
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'already resolved routes reach native and push without another change',
    () async {
      final f = await _Fixture.create({'gw-vector': _route});
      addTearDown(f.close);
      await _seedBinding();
      await f.container.read(hermesE2eGatewaysProvider.future);
      f.container.read(hermesE2eRuntimeOwnerProvider);
      await _until(() => f.platform.contexts.isNotEmpty);
      expect(f.platform.contexts, isNotEmpty);
      expect(f.platform.contexts.last['gateways'], ['gw-vector']);
      expect(f.push.retained, [
        {'gw-vector'},
      ]);
    },
  );

  test('failed native admission leaves the device veto pending', () async {
    final f = await _Fixture.create({});
    final receipt = Completer<Object?>();
    f.platform.nextAdmission = receipt;
    addTearDown(f.close);
    f.container.read(hermesPreviewRegistrationProvider);
    await _until(() => f.platform.admissions.isNotEmpty);
    expect(await f.marker.readAsString(), 'enablePending\nnone\n');
    receipt.completeError(
      PlatformException(code: 'preview_context_save_failed'),
    );
    await pumpEventQueue();
    expect(await f.marker.readAsString(), 'enablePending\nnone\n');
    expect(f.container.read(hermesAdmittedPreviewOwnerProvider), isNull);
  });

  test('late admission cannot reopen a newer off decision', () async {
    final f = await _Fixture.create({});
    final receipt = Completer<Object?>();
    f.platform.nextAdmission = receipt;
    addTearDown(f.close);
    f.container.read(hermesPreviewRegistrationProvider);
    await _until(() => f.platform.admissions.isNotEmpty);
    await f.container
        .read(notificationContentVisibilityProvider.notifier)
        .setVisibility(NotificationContentVisibility.anonymous);
    await _until(
      () => f.platform.admissions.any((call) => call['enabled'] == false),
    );
    receipt.complete(true);
    await pumpEventQueue();
    expect(await f.marker.readAsString(), 'off\nnone\n');
  });

  test('admission preserves a saved on marker without discovery', () async {
    final f = await _Fixture.create({});
    addTearDown(f.close);
    await f.marker.writeAsString('on\nnone\n');
    f.container.read(hermesPreviewRegistrationProvider);
    await _until(
      () => f.container.read(hermesAdmittedPreviewOwnerProvider) != null,
    );
    expect(f.platform.admissions.single['enabled'], true);
    expect(f.platform.contexts, isEmpty);
    expect(await f.marker.readAsString(), 'on\nnone\n');
  });

  test('native close proceeds while the choice writer is still held', () async {
    final f = await _Fixture.create({});
    addTearDown(f.close);
    await f.marker.writeAsString('on\nnone\n');
    f.container.read(hermesPreviewRegistrationProvider);
    await _until(
      () => f.container.read(hermesAdmittedPreviewOwnerProvider) != null,
    );
    final write = Completer<void>();
    f.holdVetoWrite = write;
    try {
      await f.container
          .read(notificationContentVisibilityProvider.notifier)
          .setVisibility(NotificationContentVisibility.anonymous);
      expect(await f.marker.readAsString(), 'on\nnone\n');
      expect(f.platform.choiceCalls.single, {
        'enabled': false,
        'devicePreviewsEnabled': false,
      });
    } finally {
      write.complete();
    }
  });

  test('push retention failure logs without delaying native context', () async {
    final f = await _Fixture.create({'gw-vector': _route});
    addTearDown(f.close);
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    f.push.failNext = true;
    await f.container.read(hermesE2eGatewaysProvider.future);
    f.container.read(hermesE2eRuntimeOwnerProvider);
    await _until(() => f.platform.contexts.isNotEmpty);
    expect(f.platform.contexts.last['gateways'], ['gw-vector']);
    expect(logs.join(), contains('stage=route_retain'));
    expect(logs.join(), contains('errorRuntimeType=StateError'));
    expect(logs.join(), contains('errorCode=async_read_failed'));
  });

  test(
    'route updates mirror before a stalled catch-up and dispose uses last routes',
    () async {
      final f = await _Fixture.create({});
      addTearDown(f.close);
      await f.container.read(hermesE2eGatewaysProvider.future);
      final runtime = f.container.read(hermesE2eRuntimeOwnerProvider);
      await pumpEventQueue();
      await _seedBinding();
      f.routes = {'gw-vector': _route};
      f.container.invalidate(hermesE2eGatewaysProvider);
      await f.container.read(hermesE2eGatewaysProvider.future);
      await f.connectStarted.future;
      await _until(
        () => f.platform.contexts.any(
          (context) => (context['gateways'] as List).isNotEmpty,
        ),
      );
      expect(f.platform.contexts.last['gateways'], ['gw-vector']);
      expect(f.push.retained.last, {'gw-vector'});
      f.container.dispose();
      f.disposed = true;
      await pumpEventQueue();
      expect(f.platform.contexts.last, {
        'account': null,
        'gateways': ['gw-vector'],
        'enabled': false,
        'ownerLifetime': f.platform.contexts.first['ownerLifetime'],
      });
      f.connect.complete(_ClosedMailbox());
      await runtime.close();
    },
  );
}

Future<void> _until(bool Function() done) async {
  final watch = Stopwatch()..start();
  while (!done()) {
    if (watch.elapsed > const Duration(seconds: 3)) {
      fail('preview condition timed out');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

Future<void> _seedBinding() async {
  final fixture = protocolMap(
    jsonDecode(File('test/fixtures/protocol/e2e-v1.json').readAsStringSync()),
  );
  final list = protocolMap(fixture['list']);
  final device = list['body']['devices'][0];
  SecureProtocolStore store(ProtocolRecord record) => SecureProtocolStore(
    identity: const LocalDataIdentity.guest(),
    binding: 'gw-vector',
    record: record,
    requireCurrent: () {},
  );
  await store(ProtocolRecord.authority).transaction(
    (s) async => s.addAll({
      'signing': base64Encode(
        unhex(fixture['keys']['devices'][0]['sign_seed']),
      ),
      'encryption': base64Encode(
        unhex(fixture['keys']['devices'][0]['enc_seed']),
      ),
      'endpoint': device['id'],
      'keyId': device['key_id'],
      'admin': device['admin'],
    }),
  );
  await store(ProtocolRecord.state).transaction(
    (s) => pinDeviceList(s, list, list['body']['owner_key'] as String),
  );
}

class _Fixture {
  _Fixture(this.routes);
  Map<String, dynamic> routes;
  final platform = _Platform();
  final push = _Push();
  final connect = Completer<HermesMailboxSession>();
  final connectStarted = Completer<void>();
  bool disposed = false;
  late final ProviderContainer container;
  late final AppDatabase db;
  late final DriftHermesMessengerRepository repository;
  late final HermesAndroidFcmBridge bridge;
  late final File marker;
  Completer<void>? holdVetoWrite;

  static Future<_Fixture> create(Map<String, dynamic> routes) async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    final f = _Fixture(routes);
    final root = await Directory.systemTemp.createTemp('preview-admission-');
    addTearDown(() => root.delete(recursive: true));
    f.marker = File('${root.path}/hermes_preview_veto');
    f.db = AppDatabase.forTesting(
      NativeDatabase.memory(),
      localDataIdentity: const LocalDataIdentity.guest(),
    );
    await f.db.customSelect('SELECT 1').get();
    f.repository = DriftHermesMessengerRepository(f.db);
    f.bridge = HermesAndroidFcmBridge(platform: f.platform);
    f.container = ProviderContainer(
      overrides: [
        databaseProvider.overrideWithValue(f.db),
        currentUserProvider.overrideWithValue(null),
        hermesPreviewVetoProvider.overrideWithValue(
          HermesPreviewVeto(
            resolveRoot: () async => root.path,
            replace: (_, text) async {
              await f.holdVetoWrite?.future;
              await f.marker.writeAsString(text, flush: true);
            },
          ),
        ),
        hermesE2eGatewaysProvider.overrideWith((_) async => f.routes),
        hermesE2eRepositoryProvider.overrideWithValue(f.repository),
        hermesAndroidFcmBridgeProvider.overrideWithValue(f.bridge),
        e2ePushRegistrationProvider.overrideWithValue(f.push),
        hermesE2eMailboxConnectorProvider.overrideWithValue(({
          required url,
          required binding,
          required endpoint,
          required sign,
          required epoch,
          required routing,
          pairId,
          now,
        }) {
          if (!f.connectStarted.isCompleted) f.connectStarted.complete();
          return f.connect.future;
        }),
      ],
    );
    return f;
  }

  Future<void> close() async {
    if (connectStarted.isCompleted && !connect.isCompleted) {
      connect.complete(_ClosedMailbox());
    }
    if (!disposed) {
      final runtime = container.read(hermesE2eRuntimeOwnerProvider);
      container.dispose();
      await runtime.close();
    }
    await push.close();
    await bridge.dispose();
    await repository.settleIconAssignments();
    await db.close();
  }
}

class _Platform implements HermesAndroidFcmPlatform {
  final contexts = <Map<Object?, Object?>>[];
  final admissions = <Map<Object?, Object?>>[];
  final choiceCalls = <Object?>[];
  Completer<Object?>? nextAdmission;
  @override
  Stream<Object?> get events => const Stream.empty();
  @override
  Future<Object?> invokeMethod(String method, [Object? arguments]) async {
    if (method == 'setPreviewEnabled') choiceCalls.add(arguments);
    if (method == 'setE2ePreviewContext') {
      final context = arguments! as Map<Object?, Object?>;
      if (context.containsKey('terminal')) {
        admissions.add(context);
        final pending = nextAdmission;
        nextAdmission = null;
        if (pending != null && await pending.future != true) return null;
        return {
          'ownerLifetime': context['ownerLifetime'],
          'terminal': context['terminal'],
          'enabled': context['enabled'],
        };
      }
      contexts.add(context);
    }
    return null;
  }

  @override
  Future<void> dispose() async {}
}

class _Source implements HermesPushTokenSource {
  @override
  Stream<HermesPushToken?> get tokenChanges => const Stream.empty();
  @override
  Future<HermesPushToken?> currentToken() async => null;
}

class _Push extends E2ePushRegistration {
  _Push() : super(source: _Source());
  final retained = <Set<String>>[];
  bool failNext = false;
  @override
  Future<void> retainBindings(Set<String> bindings) async {
    retained.add(Set.of(bindings));
    if (failNext) {
      failNext = false;
      throw StateError('retention_unavailable');
    }
    await super.retainBindings(bindings);
  }
}

class _ClosedMailbox implements HermesMailboxSession {
  @override
  Future<void> close() async {}
  @override
  void send(Map<String, dynamic> frame) => throw StateError('closed');
  @override
  Future<Map<String, dynamic>> next() async => throw StateError('closed');
  @override
  Future<void> publish(List<int> envelope) async => throw StateError('closed');
  @override
  Future<List<int>?> blob(
    String method,
    String file,
    int index, {
    List<int>? sealed,
  }) async => throw StateError('closed');
}
