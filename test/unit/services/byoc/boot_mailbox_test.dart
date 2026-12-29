// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:dio/dio.dart';
import 'package:unboundchat/services/byoc/byoc_models.dart';
import 'package:unboundchat/services/byoc/boot_pairing_coordinator.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'provider_fixtures.dart';
import 'package:unboundchat/services/byoc/boot_pairing_log.dart';

void main() {
  test(
    'poll leaves no idle connection for select and select is never replayed',
    () async {
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      var calls = 0;
      final adapter = FixtureAdapter((request) {
        if (++calls == 1) {
          return reply({'candidates': []});
        }
        throw DioException(
          requestOptions: request,
          type: DioExceptionType.connectionError,
        );
      });
      final box = ByocBootMailbox(() async => null, adapter: adapter);
      addTearDown(box.retire);
      const url = 'wss://mailbox.example/e2e/v1';
      await box.request(url, 'gw-test', 'poll', {});
      await expectLater(
        box.request(url, 'gw-test', 'select', {}),
        throwsA(isA<ByocException>()),
      );
      expect(adapter.requests, hasLength(2));
      expect(
        lines,
        contains(
          allOf(
            contains('event=api.boot_mailbox.failed'),
            contains('reason=transport_error'),
            contains('mailboxOperation=select'),
          ),
        ),
      );
      expect(
        adapter.requests.map((r) => r.persistentConnection),
        everyElement(isFalse),
      );
    },
  );

  for (final refusal in ['quota_exceeded', 'cloud_binding_quota_exceeded']) {
    for (final operation in ['grant', 'reserve', 'poll', 'reject']) {
      test('$refusal refusal is scoped to admission $operation', () async {
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final box = ByocBootMailbox(
          () async => 'fake-admission',
          adapter: FixtureAdapter(
            (_) => ResponseBody.fromString(
              '{"error":"$refusal","message":"PRIVATE_BODY_CANARY"}',
              429,
            ),
          ),
        );
        addTearDown(box.retire);
        final code = refusal == 'quota_exceeded'
            ? 'boot_quota_exceeded'
            : 'boot_cloud_binding_quota_exceeded';
        await expectLater(
          box.request('wss://mailbox.example/e2e/v1', 'gw-test', operation, {}),
          throwsA(
            isA<ByocException>()
                .having((e) => e.errorCode, 'code', code)
                .having(
                  (e) => e.failure,
                  'failure',
                  ['grant', 'reserve'].contains(operation)
                      ? ByocFailure.agentLimitReached
                      : ByocFailure.unknown,
                )
                .having((e) => e.httpStatus, 'status', 429)
                .having((e) => e.fromBootRelay, 'boot relay origin', isTrue)
                .having(
                  (e) => e.relayError,
                  'relay token',
                  BootRelayError.fromCode(refusal),
                ),
          ),
        );
        expect(
          lines.where(
            (line) =>
                line.contains('event=performance.bounded_operation.failed'),
          ),
          isEmpty,
        );
        expect(
          lines.where((line) => line.contains('event=api.boot_mailbox.failed')),
          hasLength(1),
        );
        for (final event in ['api.boot_mailbox.failed']) {
          expect(
            lines,
            contains(allOf(contains(event), contains('errorCode=$code'))),
          );
        }
        expect(lines.join(), isNot(contains('PRIVATE_BODY_CANARY')));
      });
    }
  }
  for (final entry in {
    '{"error":"pair_expired","message":"PRIVATE_BODY_CANARY"}': 'pair_expired',
    '{"error":"PRIVATE_BODY_CANARY"}': 'other',
    'PRIVATE_BODY_CANARY': 'unparseable',
  }.entries) {
    test('boot refusal logs only relay token ${entry.value}', () async {
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final box = ByocBootMailbox(
        () async => 'fake-admission',
        adapter: FixtureAdapter((_) => ResponseBody.fromString(entry.key, 400)),
      );
      addTearDown(() => box.retire());
      Object? failure;
      try {
        await box.request(
          'wss://mailbox.example/e2e/v1',
          'gw-test',
          'select',
          {},
        );
      } on Object catch (error) {
        failure = error;
      }
      expect(failure, isNotNull);
      bootPairingLog('boot_wait', 'failed', error: failure);
      final logged = lines.join('\n');
      expect(
        lines.where((line) => line.contains('api.boot_mailbox.failed')),
        contains(contains('relayError=${entry.value}')),
      );
      expect(
        lines.where((line) => line.contains('api.provider.failed')),
        contains(contains('relayError=${entry.value}')),
      );
      if (entry.value == 'pair_expired') {
        expect(logged, contains('reason=pair_expired'));
      }
      expect(logged, isNot(contains('PRIVATE_BODY_CANARY')));
    });
  }
  test(
    'local admission failures keep their type and log their cause',
    () async {
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final box = ByocBootMailbox(
        () async => throw StateError('PRIVATE_ADMISSION_CANARY'),
        adapter: FixtureAdapter((_) => reply({'type': 'reserved'})),
      );
      addTearDown(box.retire);
      await expectLater(
        box.request('wss://mailbox.example/e2e/v1', 'gw-test', 'reserve', {}),
        throwsA(isA<StateError>()),
      );
      expect(lines.join(), contains('event=api.boot_mailbox.failed'));
      expect(lines.join(), contains('errorCode='));
      expect(lines.join(), isNot(contains('PRIVATE_ADMISSION_CANARY')));
    },
  );

  test(
    'boot mailbox sends UCJ-1 and uses account admission on grant and reserve',
    () async {
      var tokenReads = 0;
      final adapter = FixtureAdapter((_) => reply({'type': 'reserved'}));
      final box = ByocBootMailbox(() async {
        tokenReads++;
        return 'fake-admission';
      }, adapter: adapter);
      addTearDown(() => box.dio.close(force: true));
      await box.request('wss://mailbox.example/e2e/v1', 'gw-test', 'reserve', {
        'z': 1,
        'a': 2,
      });
      await box.request('wss://mailbox.example/e2e/v1', 'gw-test', 'poll', {});
      await box.request('wss://mailbox.example/e2e/v1', 'gw-test', 'grant', {});
      expect(
        adapter.requests.first.data,
        '{"body":{"a":2,"z":1},"extension":"boot_pairing_v1","operation":"reserve"}',
      );
      expect(
        adapter.requests.first.headers['authorization'],
        'Bearer fake-admission',
      );
      expect(adapter.requests[1].headers.containsKey('authorization'), isFalse);
      expect(
        adapter.requests.last.headers['authorization'],
        'Bearer fake-admission',
      );
      expect(tokenReads, 2);
      expect(adapter.requests.first.followRedirects, isFalse);
    },
  );
  test('mailbox deadline stays an unknown outcome', () async {
    final box = ByocBootMailbox(
      () async => 'fake-admission',
      adapter: FixtureAdapter(
        (request) => throw DioException(
          requestOptions: request,
          type: DioExceptionType.receiveTimeout,
        ),
      ),
    );
    addTearDown(() => box.dio.close(force: true));
    await expectLater(
      box.request('wss://mailbox.example/e2e/v1', 'gw-test', 'poll', {}),
      throwsA(
        isA<ByocException>()
            .having((e) => e.timedOut, 'timedOut', isTrue)
            .having((e) => e.fromBootRelay, 'boot relay origin', isTrue),
      ),
    );
  });
  test('total deadline cancels a stalled request and logs unknown', () async {
    final response = Completer<ResponseBody>();
    final adapter = FixtureAdapter((_) => response.future);
    final lines = <String>[];
    AppLogger.instance.installSessionSink(lines.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final box = ByocBootMailbox(
      () async => 'fake-admission',
      adapter: adapter,
      deadline: const Duration(milliseconds: 20),
    );
    addTearDown(() => box.dio.close(force: true));
    try {
      await expectLater(
        box.request('wss://mailbox.example/e2e/v1', 'gw-test', 'poll', {}),
        throwsA(
          isA<ByocException>()
              .having((e) => e.timedOut, 'timedOut', isTrue)
              .having((e) => e.fromBootRelay, 'boot relay origin', isTrue),
        ),
      );
      expect(adapter.requests.single.cancelToken?.isCancelled, isTrue);
      expect(
        lines.any(
          (line) =>
              line.contains('boot_mailbox') &&
              line.contains('timed_out') &&
              line.contains('provider_timeout'),
        ),
        isTrue,
      );
    } finally {
      response.complete(reply({'type': 'boot_state'}));
    }
  });
}
