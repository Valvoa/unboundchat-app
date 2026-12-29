// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/services/cloud/cloud_grant_session.dart';
import 'package:unboundchat/services/cloud/cloud_grant_failure.dart';
import 'package:unboundchat/services/cloud/cloud_grant_runtime.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/cloud/service_grant.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

final class _Storage extends Mock implements FlutterSecureStorage {}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final fixture =
      jsonDecode(File('test/fixtures/cloud_grant_v1.json').readAsStringSync())
          as Map<String, dynamic>;
  final key = fixture['publicKey'] as String;
  final vectors = (fixture['vectors'] as List).cast<Map<String, dynamic>>();
  final paid =
      vectors.firstWhere(
            (v) =>
                v['claims']['plan'] == 'personal' &&
                v['claims']['phase'] == 'active',
          )['token']
          as String;
  final start = DateTime.fromMillisecondsSinceEpoch(
    (fixture['now'] as int) * 1000,
    isUtc: true,
  );
  final logs = <String>[];
  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
    logs.clear();
    AppLogger.instance.installSessionSink(logs.add);
  });
  tearDown(AppLogger.instance.clearSessionSink);

  CloudGrantSession session({
    required Future<String> Function() fetch,
    DateTime Function()? now,
  }) => CloudGrantSession(
    fetch: fetch,
    deviceKey: () async => key,
    verifier: CloudGrantVerifier(keys: {'test-v1': key}),
    cache: CloudGrantCache(key: 'test-cloud'),
    now: now ?? () => start,
  );

  testWidgets('refreshes one minute before expiry; pauses while not in use', (
    tester,
  ) async {
    var calls = 0;
    var now = start;
    final value = session(
      fetch: () async {
        calls++;
        return paid;
      },
      now: () => now,
    );
    await value.refresh();
    expect(value.current.plan, CloudCurrentPlan.paid);
    now = start.add(const Duration(minutes: 13, seconds: 59));
    await tester.pump(const Duration(minutes: 13, seconds: 59));
    expect(calls, 1);
    now = start.add(const Duration(minutes: 14));
    await tester.pump(const Duration(seconds: 1));
    expect(calls, 2);
    value.setActive(false);
    now = start.add(const Duration(minutes: 16));
    await tester.pump(const Duration(minutes: 2));
    expect(calls, 2);
    expect(value.current.plan, CloudCurrentPlan.free);
    expect(value.headers(), isEmpty);
    value.dispose();
  });

  test(
    'a transient refresh retains unexpired authority and never leaks values',
    () async {
      var fail = false;
      final value = session(
        fetch: () async {
          if (fail) throw StateError('private-token-and-id-canary');
          return paid;
        },
      );
      addTearDown(value.dispose);
      await value.refresh();
      expect(value.headers()['X-Unbound-Service-Grant'], paid);
      fail = true;
      await value.refresh();
      expect(value.current.plan, CloudCurrentPlan.paid);
      expect(value.current.limits['devices'], 10);
      expect(value.headers()['X-Unbound-Service-Grant'], paid);
      expect(await CloudGrantCache(key: 'test-cloud').read(), paid);
      expect(logs.join(), contains('subscription.cloud_refresh.degraded'));
      for (final secret in [
        paid,
        key,
        'private-token-and-id-canary',
        '11111111-1111-4111-8111-111111111111',
      ]) {
        expect(logs.join(), isNot(contains(secret)));
      }
    },
  );

  test('confirmed revocation clears authority and cache', () async {
    var revoked = false;
    final value = session(
      fetch: () async {
        if (revoked) throw CloudGrantRevoked();
        return paid;
      },
    );
    addTearDown(value.dispose);
    await value.refresh();
    revoked = true;
    await value.refresh();
    expect(value.headers(), isEmpty);
    expect(await CloudGrantCache(key: 'test-cloud').read(), isNull);
    expect(logs.join(), contains('reason=revoked'));
    expect(logs.join(), contains('cloud_grant_revoked'));
  });

  test('timeout retains authority only until its signed expiry', () async {
    var now = start;
    var fail = false;
    final value = session(
      fetch: () async {
        if (fail) throw TimeoutException('PRIVATE_TIMEOUT');
        return paid;
      },
      now: () => now,
    );
    addTearDown(value.dispose);
    await value.refresh();
    fail = true;
    await value.refresh();
    expect(value.headers()['X-Unbound-Service-Grant'], paid);
    expect(logs.join(), contains('subscription.cloud_refresh.timed_out'));
    now = start.add(const Duration(minutes: 15));
    await value.refresh();
    expect(value.headers(), isEmpty);
    expect(await CloudGrantCache(key: 'test-cloud').read(), isNull);
  });

  test(
    'missing verification keys give Free access without refresh warnings',
    () async {
      final runtime = CloudGrantRuntime(
        identity: const LocalDataIdentity.guest(),
        requireCurrent: () {},
        keys: const {},
      );
      addTearDown(runtime.dispose);
      await runtime.session.refresh();
      expect(runtime.session.current.plan, CloudCurrentPlan.free);
      expect(
        logs.join(),
        isNot(contains('subscription.cloud_refresh.degraded')),
      );

      final signedIn = LocalDataIdentity.authenticated(
        'synthetic-signed-in-user',
      );
      var transports = 0;
      Never throwingTransport(Uri _) {
        transports++;
        throw StateError('transport must not be constructed');
      }

      var ownerChecks = 0;
      final withoutKeys = CloudGrantRuntime(
        identity: signedIn,
        requireCurrent: () => ownerChecks++,
        keys: const {},
        transportFactory: throwingTransport,
      );
      addTearDown(withoutKeys.dispose);
      await withoutKeys.session.refresh();
      expect(withoutKeys.session.current.plan, CloudCurrentPlan.free);
      expect(withoutKeys.session.headers(), isEmpty);
      expect(
        logs.join(),
        isNot(contains('subscription.cloud_refresh.started')),
      );
      expect(
        logs.join(),
        isNot(contains('subscription.cloud_refresh.degraded')),
      );
      expect(ownerChecks, 0);
      expect(transports, 0);

      var controlOwnerChecks = 0;
      final withKeys = CloudGrantRuntime(
        identity: signedIn,
        requireCurrent: () => controlOwnerChecks++,
        keys: {'test-v1': key},
        transportFactory: throwingTransport,
      );
      addTearDown(withKeys.dispose);
      await withKeys.session.refresh();
      expect(logs.join(), contains('subscription.cloud_refresh.started'));
      expect(controlOwnerChecks, greaterThanOrEqualTo(1));
      expect(withKeys.session.current.plan, CloudCurrentPlan.free);
      expect(withKeys.session.headers(), isEmpty);
    },
  );

  test('an old refresh cannot republish after its owner is disposed', () async {
    final pending = Completer<String>();
    var calls = 0;
    final published = <CloudCurrentPlan>[];
    final value = CloudGrantSession(
      fetch: () {
        calls++;
        return pending.future;
      },
      deviceKey: () async => key,
      verifier: CloudGrantVerifier(keys: {'test-v1': key}),
      cache: CloudGrantCache(key: 'test-cloud'),
      now: () => start,
      onPlanChanged: (state) async => published.add(state.plan),
    );
    final refresh = value.refresh();
    expect(calls, 1);
    expect(logs.join(), contains('subscription.cloud_refresh.started'));
    value.dispose();
    pending.complete(paid);
    await refresh;
    expect(published, isEmpty);
    expect(await CloudGrantCache(key: 'test-cloud').read(), isNull);
    expect(logs.join(), isNot(contains('subscription.cloud_refresh.ok')));
    expect(value.headers(), isEmpty);

    final answered = Completer<String>();
    final published2 = <CloudCurrentPlan>[];
    final control = CloudGrantSession(
      fetch: () => answered.future,
      deviceKey: () async => key,
      verifier: CloudGrantVerifier(keys: {'test-v1': key}),
      cache: CloudGrantCache(key: 'test-cloud'),
      now: () => start,
      onPlanChanged: (state) async => published2.add(state.plan),
    );
    addTearDown(control.dispose);
    final controlRefresh = control.refresh();
    answered.complete(paid);
    await controlRefresh;
    expect(published2, [CloudCurrentPlan.paid]);
    expect(await CloudGrantCache(key: 'test-cloud').read(), paid);
    expect(control.headers()['X-Unbound-Service-Grant'], paid);
    expect(logs.join(), contains('subscription.cloud_refresh.ok'));
  });

  test('unknown grant outcome stays Free and logs a timeout', () async {
    final value = session(
      fetch: () async => throw TimeoutException('private-timeout-canary'),
    );
    addTearDown(value.dispose);
    await value.refresh();
    expect(value.current.plan, CloudCurrentPlan.free);
    expect(logs.join(), contains('subscription.cloud_refresh.timed_out'));
    expect(logs.join(), isNot(contains('private-timeout-canary')));
  });

  test(
    'failed secure writes and deletion remain Free and are both logged',
    () async {
      final storage = _Storage();
      when(
        () => storage.write(key: 'fault-cache', value: paid),
      ).thenAnswer((_) async => throw StateError('private-write-canary'));
      when(
        () => storage.delete(key: 'fault-cache'),
      ).thenAnswer((_) async => throw StateError('private-delete-canary'));
      final value = CloudGrantSession(
        fetch: () async => paid,
        deviceKey: () async => key,
        verifier: CloudGrantVerifier(keys: {'test-v1': key}),
        cache: CloudGrantCache(key: 'fault-cache', storage: storage),
        now: () => start,
      );
      addTearDown(value.dispose);
      await value.refresh();
      expect(value.current.plan, CloudCurrentPlan.free);
      expect(logs.join(), contains('reason=unavailable'));
      expect(logs.join(), contains('reason=cache_clear'));
      expect(logs.join(), isNot(contains('canary')));
    },
  );

  test(
    'corrupt secure cache is logged and replaced by a fresh signed grant',
    () async {
      await CloudGrantCache(
        key: 'test-cloud',
      ).write('private-corrupt-cache-canary');
      final value = session(fetch: () async => paid);
      addTearDown(value.dispose);
      await value.initialize();
      expect(value.current.plan, CloudCurrentPlan.paid);
      expect(logs.join(), contains('reason=cache_read'));
      expect(logs.join(), isNot(contains('private-corrupt-cache-canary')));
    },
  );

  test(
    'store refresh waits for an older request, then fetches new rights',
    () async {
      final pending = Completer<String>();
      var calls = 0;
      final value = session(
        fetch: () {
          calls++;
          return calls == 1 ? pending.future : Future.value(paid);
        },
      );
      addTearDown(value.dispose);
      final old = value.refresh();
      final purchase = value.refreshAfterStoreChange();
      pending.complete(vectors.first['token'] as String);
      await old;
      await purchase;
      expect(calls, 2);
      expect(value.current.plan, CloudCurrentPlan.paid);
    },
  );

  testWidgets('plan listeners see expiry even while refresh is paused', (
    tester,
  ) async {
    var now = start;
    final value = session(fetch: () async => paid, now: () => now);
    final plans = <CloudCurrentPlan>[];
    final subscription = value.changes.listen((state) => plans.add(state.plan));
    addTearDown(value.dispose);
    addTearDown(subscription.cancel);
    await value.refresh();
    value.setActive(false);
    now = start.add(const Duration(minutes: 15));
    await tester.pump(const Duration(minutes: 15));
    expect(plans.last, CloudCurrentPlan.free);
  });
  testWidgets(
    'stalled cache write releases refresh and late write stays revoked',
    (tester) async {
      final storage = _Storage();
      final write = Completer<void>();
      String? stored;
      when(() => storage.write(key: 'race', value: paid)).thenAnswer((_) async {
        await write.future;
        stored = paid;
      });
      when(() => storage.delete(key: 'race')).thenAnswer((_) async {
        stored = null;
      });
      var calls = 0;
      final value = CloudGrantSession(
        fetch: () async {
          calls++;
          if (calls > 1) throw CloudGrantRevoked();
          return paid;
        },
        deviceKey: () async => key,
        verifier: CloudGrantVerifier(keys: {'test-v1': key}),
        cache: CloudGrantCache(key: 'race', storage: storage),
        now: () => start,
        budget: const Duration(seconds: 1),
      );
      addTearDown(value.dispose);
      var settled = false;
      unawaited(value.refresh().then((_) => settled = true));
      await tester.pump();
      await tester.pump(const Duration(seconds: 3));
      await tester.pump(const Duration(seconds: 3));
      expect(settled, isTrue);
      expect(logs.join(), contains('subscription.cloud_refresh.timed_out'));
      final revoked = value.refresh();
      await tester.pump();
      await tester.pump(const Duration(seconds: 3));
      await revoked;
      expect(calls, 2);
      write.complete();
      await tester.pump();
      expect(stored, isNull);
      expect(value.headers(), isEmpty);
      expect(await value.cache.read(), isNull);
      value.dispose();
    },
  );

  test('initial cache read cannot restore a grant after revocation', () async {
    final storage = _Storage();
    final read = Completer<String?>();
    when(() => storage.read(key: 'race')).thenAnswer((_) => read.future);
    when(() => storage.delete(key: 'race')).thenAnswer((_) async {});
    var calls = 0;
    final value = CloudGrantSession(
      fetch: () async {
        calls++;
        throw CloudGrantRevoked();
      },
      deviceKey: () async => key,
      verifier: CloudGrantVerifier(keys: {'test-v1': key}),
      cache: CloudGrantCache(key: 'race', storage: storage),
      now: () => start,
    );
    addTearDown(value.dispose);
    final plans = <CloudCurrentPlan>[];
    final subscription = value.changes.listen((state) => plans.add(state.plan));
    addTearDown(subscription.cancel);
    final initializing = value.initialize();
    await value.refresh();
    read.complete(paid);
    await initializing;
    expect(calls, 1);
    expect(plans, isNot(contains(CloudCurrentPlan.paid)));
    expect(value.headers(), isEmpty);
  });
  testWidgets('stalled deletion cannot block a later refresh', (tester) async {
    final storage = _Storage();
    final deletion = Completer<void>();
    String? stored;
    when(() => storage.delete(key: 'race')).thenAnswer((_) async {
      await deletion.future;
      stored = null;
    });
    when(() => storage.write(key: 'race', value: paid)).thenAnswer((_) async {
      stored = paid;
    });
    var revoked = true;
    final value = CloudGrantSession(
      fetch: () async {
        if (revoked) throw CloudGrantRevoked();
        return paid;
      },
      deviceKey: () async => key,
      verifier: CloudGrantVerifier(keys: {'test-v1': key}),
      cache: CloudGrantCache(key: 'race', storage: storage),
      now: () => start,
      budget: const Duration(seconds: 1),
    );
    addTearDown(value.dispose);
    var settled = false;
    unawaited(value.refresh().then((_) => settled = true));
    await tester.pump();
    await tester.pump(const Duration(seconds: 2));
    expect(settled, isTrue);
    expect(logs.join(), contains('reason=cache_clear'));
    expect(logs.join(), contains('subscription.cloud_refresh.timed_out'));
    revoked = false;
    final refresh = value.refresh();
    await tester.pump();
    deletion.complete();
    await tester.pump();
    await refresh;
    expect(stored, paid);
    expect(value.current.plan, CloudCurrentPlan.paid);
    value.dispose();
  });

  testWidgets('stalled initial read cannot block fresh authority', (
    tester,
  ) async {
    final storage = _Storage();
    final read = Completer<String?>();
    when(() => storage.read(key: 'race')).thenAnswer((_) => read.future);
    when(
      () => storage.write(key: 'race', value: paid),
    ).thenAnswer((_) async {});
    final value = CloudGrantSession(
      fetch: () async => paid,
      deviceKey: () async => key,
      verifier: CloudGrantVerifier(keys: {'test-v1': key}),
      cache: CloudGrantCache(key: 'race', storage: storage),
      now: () => start,
      budget: const Duration(seconds: 1),
    );
    addTearDown(value.dispose);
    final initializing = value.initialize();
    await tester.pump(const Duration(seconds: 2));
    await tester.pump();
    await initializing;
    expect(value.current.plan, CloudCurrentPlan.paid);
    expect(logs.join(), contains('reason=cache_read'));
    expect(logs.join(), contains('subscription.cloud_refresh.timed_out'));
    read.complete(null);
    await tester.pump();
    expect(value.current.plan, CloudCurrentPlan.paid);
    value.dispose();
  });

  test('cache verification cannot publish over a newer revocation', () async {
    await CloudGrantCache(key: 'test-cloud').write(paid);
    final device = Completer<String>();
    final verifying = Completer<void>();
    final value = CloudGrantSession(
      fetch: () async => throw CloudGrantRevoked(),
      deviceKey: () {
        if (!verifying.isCompleted) verifying.complete();
        return device.future;
      },
      verifier: CloudGrantVerifier(keys: {'test-v1': key}),
      cache: CloudGrantCache(key: 'test-cloud'),
      now: () => start,
    );
    addTearDown(value.dispose);
    final plans = <CloudCurrentPlan>[];
    final subscription = value.changes.listen((state) => plans.add(state.plan));
    addTearDown(subscription.cancel);
    final initializing = value.initialize();
    await verifying.future;
    await value.refresh();
    device.complete(key);
    await initializing;
    expect(plans, isNot(contains(CloudCurrentPlan.paid)));
    expect(value.headers(), isEmpty);
  });
  test(
    'initialization begun during refresh cannot undo its revocation',
    () async {
      final storage = _Storage();
      final read = Completer<String?>();
      final fetched = Completer<String>();
      when(() => storage.read(key: 'race')).thenAnswer((_) => read.future);
      when(() => storage.delete(key: 'race')).thenAnswer((_) async {});
      final value = CloudGrantSession(
        fetch: () => fetched.future,
        deviceKey: () async => key,
        verifier: CloudGrantVerifier(keys: {'test-v1': key}),
        cache: CloudGrantCache(key: 'race', storage: storage),
        now: () => start,
      );
      addTearDown(value.dispose);
      final plans = <CloudCurrentPlan>[];
      final subscription = value.changes.listen(
        (state) => plans.add(state.plan),
      );
      addTearDown(subscription.cancel);
      final refresh = value.refresh();
      final initializing = value.initialize();
      fetched.completeError(CloudGrantRevoked());
      await refresh;
      read.complete(paid);
      await initializing;
      expect(plans, isNot(contains(CloudCurrentPlan.paid)));
      expect(value.headers(), isEmpty);
    },
  );
}
