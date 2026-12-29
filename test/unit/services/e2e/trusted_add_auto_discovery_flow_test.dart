// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/e2e/application/add_code_controller.dart';
import 'package:unboundchat/services/e2e/add_code_deadline.dart';
import 'package:unboundchat/services/e2e/protocol/trusted_add_code.dart';
import 'package:unboundchat/services/e2e/trusted_add_auto_dispatch.dart';
import 'package:unboundchat/services/e2e/trusted_add_auto_joiner.dart';
import 'package:unboundchat/services/e2e/trusted_add_auto_relay.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../../support/add_code_app_harness.dart';

class _DiscoveryHttp implements HttpClientAdapter {
  int status = 404, availabilityStatus = 200;
  String availabilityBody = '{"enabled":true}';
  String body = '{"error":"unavailable"}';
  bool transportFailure = false;
  void Function()? onFetch;
  final paths = <String>[];
  @override
  Future<ResponseBody> fetch(
    RequestOptions request,
    Stream<Uint8List>? stream,
    Future<void>? cancel,
  ) async {
    paths.add(request.uri.path);
    if (transportFailure && request.uri.path.endsWith('/fetch')) {
      throw DioException.connectionError(
        requestOptions: request,
        reason: 'synthetic_private_sentinel',
      );
    }
    if (request.uri.path.endsWith('/availability')) {
      return ResponseBody.fromString(availabilityBody, availabilityStatus);
    }
    onFetch?.call();
    return ResponseBody.fromString(body, status);
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late AddCodeAppHarness h;
  late _DiscoveryHttp http;
  late TrustedAddAutoRelay relay;
  late TrustedAddAutoDispatch joiner;
  late List<String> logs;
  setUp(() async {
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
    h = AddCodeAppHarness();
    await h.init();
    http = _DiscoveryHttp();
    relay = TrustedAddAutoRelay(
      origin: Uri.parse(h.relayOrigin),
      enabled: true,
      dio: Dio()..httpClientAdapter = http,
    );
    joiner = TrustedAddAutoDispatch(
      legacy: h.b,
      owner: false,
      savedAuto: () async =>
          (await h.local.readRecord()).snapshot?['r7Joining'] != null,
      savedLegacy: () async =>
          (await h.local.readRecord()).snapshot?['joining'] != null,
      available: relay.available,
      makeAuto: () => TrustedAddAutoJoiner(
        local: h.local,
        storeFor: (id) => h.store('b', id),
        keysFor: (id) => h.keys('b', id),
        relay: relay,
        connect: (_, _) async => fail('no selected r7 context'),
        install: (_, _, _) async => fail('no r7 commit'),
        removeRevokedBinding: (_) async => fail('no r7 installation'),
        now: () => h.now,
        automatic: false,
      ),
    );
  });
  tearDown(() async {
    await joiner.close();
    relay.close();
    await h.close();
    AddCodeDeadline.invalidateAll();
    AppLogger.instance.clearSessionSink();
  });

  test(
    'positive v7 availability then empty bucket completes old-owner r6 with both comparisons',
    () async {
      expect(trustedAddAutoEnabled, false);
      final ownerRelay = TrustedAddAutoRelay(
        origin: Uri.parse(h.relayOrigin),
        enabled: false,
        dio: Dio()..httpClientAdapter = http,
      );
      addTearDown(ownerRelay.close);
      final owner = TrustedAddAutoDispatch(
        legacy: h.a,
        owner: true,
        savedAuto: () async => false,
        savedLegacy: () async => false,
        available: ownerRelay.available, // Owner creation switch OFF.
        makeAuto: () => throw StateError('owner must offer only r6'),
      );
      await owner.start();
      expect(owner.view.automatic, false);
      expect((await h.ownerStore.readSnapshot())['addAuto'], isNull);
      await joiner.submit(owner.view.code);
      await joiner.presented();
      await h.settle();
      await owner.check();
      await joiner.check();
      expect(joiner.view.phase, AddCodePhase.comparing);
      expect(joiner.view.automatic, false);
      expect(joiner.view.sas, isNotEmpty);
      expect(h.installed, 0);
      await joiner.match();
      await h.settle();
      await owner.check();
      expect(owner.view.phase, AddCodePhase.comparing);
      expect(owner.view.sas, joiner.view.sas);
      expect(h.installed, 0);
      await owner.match();
      await h.settle();
      await joiner.check();
      expect(joiner.view.phase, AddCodePhase.added);
      expect(h.installed, 1);
      expect(http.paths, [
        '/e2e/v7/add-auto/availability',
        for (var attempt = 0; attempt < 4; attempt++) '/e2e/v7/add-auto/fetch',
      ]);
      expect(
        logs.where((line) => line.contains('state=discovery_retry')),
        hasLength(3),
      );
      expect(h.ticketPackets, hasLength(1));
      expect((await h.local.readRecord()).snapshot?['r7Joining'], isNull);
      expect(logs.join(), contains('event=add_auto.discover.degraded'));
      expect(logs.join(), contains('mode=r6'));
      expect(logs.join(), contains('errorCode=unavailable'));
    },
  );

  test(
    'checking after malformed availability cannot pin legacy mode',
    () async {
      await h.a.start();
      http.availabilityBody = '{"enabled":false}';
      await expectLater(joiner.submit(h.a.view.code), throwsFormatException);
      await joiner.check();
      await expectLater(joiner.submit(h.a.view.code), throwsFormatException);
      expect(h.ticketPackets, isEmpty);
      expect(http.paths, [
        '/e2e/v7/add-auto/availability',
        '/e2e/v7/add-auto/availability',
      ]);
      expect(logs.join(), contains('event=add_auto.discover.blocked'));
    },
  );

  test(
    'late empty discovery cannot renew the original local deadline',
    () async {
      await h.a.start();
      http.onFetch = () => h.now += 120000;
      await joiner.submit(h.a.view.code);
      expect(h.ticketPackets, isEmpty);
      expect((await h.local.readRecord()).snapshot?['joining'], isNull);
      expect(logs.join(), contains('event=add_auto.discover.timed_out'));
      expect(logs.join(), contains('errorCode=pair_expired'));
    },
  );

  test(
    'archived accepted r7 code cannot fall back after restart or bearer erasure',
    () async {
      await h.a.start();
      final input = h.a.view.code;
      final hash = await TrustedAddCode.hash(
        (await TrustedAddCode.parse(input))['canonical'],
      );
      await h.local.transaction((s) async {
        s['r7RejectedJoins'] = [
          {'codeHash': hash, 'terminal': true},
        ];
      });
      await joiner.submit(input);
      expect(h.ticketPackets, isEmpty);
      expect((await h.local.readRecord()).snapshot?['joining'], isNull);
      expect(logs.join(), contains('event=add_auto.discover.blocked'));
      expect(logs.join(), contains('errorCode=upgrade_required'));
    },
  );

  test(
    'deterministic preselection refusal is terminal without mutation',
    () async {
      await h.a.start();
      http.status = 409;
      http.body = '{"error":"pair_used"}';
      await joiner.submit(h.a.view.code);
      expect(joiner.view.phase, AddCodePhase.unavailable);
      expect(joiner.view.isTerminal, true);
      expect(joiner.view.outcome, AddCodeOutcome.refused);
      expect((await h.local.readRecord()).snapshot?['r7Joining'], isNull);
      expect(h.ticketPackets, isEmpty);
      expect(logs.join(), contains('errorCode=pair_used'));
    },
  );
  for (final failure in ['malformed', 'transport']) {
    test('$failure v7 fetch never starts r6 discovery', () async {
      await h.a.start();
      http.transportFailure = failure == 'transport';
      if (failure == 'malformed') {
        http.status = 200;
        http.body = '{"records":[],"private":"synthetic_private_sentinel"}';
      }
      await joiner.submit(h.a.view.code);
      expect((await h.local.readRecord()).snapshot?['joining'], isNull);
      expect(h.ticketPackets, isEmpty);
      if (failure == 'transport') {
        final locator = (await TrustedAddCode.parse(h.a.view.code))['locator'];
        final budget = (await h.local.readSnapshot())['addCodeBudget'];
        expect(
          budget['locators'][locator]?['failures'],
          isNull,
          reason: 'unknown transport does not prove an incorrect code',
        );
      }
      expect(h.installed, 0);
      expect(
        logs.join(),
        contains(
          'event=add_auto.discover.${failure == 'transport' ? 'degraded' : 'blocked'}',
        ),
      );
      expect(logs.join(), isNot(contains('synthetic_private_sentinel')));
    });
  }
}
