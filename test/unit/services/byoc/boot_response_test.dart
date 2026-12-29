// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/byoc/boot_pairing_coordinator.dart';
import 'package:unboundchat/services/byoc/boot_pairing_log.dart';
import 'package:unboundchat/services/byoc/byoc_models.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import 'provider_fixtures.dart';

void main() {
  for (final status in [200, 400, 401, 403, 409, 410, 429, 503]) {
    for (final bodyKind in [
      'text',
      'empty',
      'truncated',
      'oversized',
      'missing',
    ]) {
      test(
        '$status $bodyKind retains status and safe body diagnosis',
        () async {
          final logs = <String>[];
          AppLogger.instance.installSessionSink(logs.add);
          addTearDown(AppLogger.instance.clearSessionSink);
          final body = switch (bodyKind) {
            'empty' => '',
            'truncated' => '{"error":"pair_expired',
            'oversized' => 'x' * 1500001,
            _ => '<html>PRIVATE_RESPONSE_CANARY</html>',
          };
          final box = ByocBootMailbox(
            () async => 'PRIVATE_TOKEN',
            adapter: FixtureAdapter(
              (_) => ResponseBody.fromString(body, status),
            ),
          );
          if (bodyKind == 'missing') {
            box.dio.options.validateStatus = (_) => true;
            box.dio.interceptors.add(
              InterceptorsWrapper(
                onResponse: (response, handler) {
                  response.data = null;
                  handler.next(response);
                },
              ),
            );
          }
          addTearDown(box.retire);
          final code = switch (status) {
            401 || 403 => 'provider_authentication_failed',
            429 => 'byoc_rate_limited',
            >= 500 => 'provider_service_unavailable',
            >= 400 => 'provider_invalid_request',
            _ => 'boot_response_invalid',
          };
          final reason = switch (bodyKind) {
            'oversized' => 'response_limit_exceeded',
            'missing' => 'response_missing',
            _ => 'response_unparseable',
          };
          await expectLater(
            box
                .request('wss://mailbox.example/e2e/v1', 'gw-test', 'poll', {})
                .catchError((Object error) {
                  bootPairingLog('boot_wait', 'failed', error: error);
                  throw error;
                }),
            throwsA(
              isA<ByocException>()
                  .having((e) => e.errorCode, 'code', code)
                  .having((e) => e.reason, 'reason', reason)
                  .having((e) => e.httpStatus, 'status', status)
                  .having((e) => e.fromBootRelay, 'relay origin', isTrue),
            ),
          );
          expect(
            logs.where(
              (line) =>
                  line.contains('event=performance.bounded_operation.failed'),
            ),
            isEmpty,
          );
          expect(
            logs.where(
              (line) => line.contains('event=api.boot_mailbox.failed'),
            ),
            hasLength(1),
          );
          for (final event in [
            'api.boot_mailbox.failed',
            'api.provider.failed',
          ]) {
            expect(
              logs,
              contains(
                allOf(contains('event=$event'), contains('errorCode=$code')),
              ),
            );
          }
          expect(
            logs,
            contains(
              allOf(
                contains('event=api.boot_mailbox.failed'),
                contains('httpStatus=$status'),
                contains('reason=$reason'),
              ),
            ),
          );
          expect(logs.join(), isNot(contains('PRIVATE_')));
          expect(logs.join(), isNot(contains('<html>')));
        },
      );
    }
  }

  for (final status in [408, 504]) {
    for (final response in {
      'empty': '',
      'text': 'PRIVATE_TIMEOUT_CANARY',
      'json': '{"error":"unknown"}',
    }.entries) {
      test('$status ${response.key} HTTP deadline remains unknown', () async {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final box = ByocBootMailbox(
          () async => 'PRIVATE_TOKEN',
          adapter: FixtureAdapter(
            (_) => ResponseBody.fromString(response.value, status),
          ),
        );
        addTearDown(box.retire);
        await expectLater(
          box
              .request('wss://mailbox.example/e2e/v1', 'gw-test', 'poll', {})
              .catchError((Object error) {
                bootPairingLog('boot_wait', 'failed', error: error);
                throw error;
              }),
          throwsA(
            isA<ByocException>()
                .having((e) => e.timedOut, 'unknown deadline outcome', isTrue)
                .having((e) => e.errorCode, 'code', 'provider_timeout')
                .having((e) => e.httpStatus, 'status', status),
          ),
        );
        expect(logs, contains(contains('errorCode=provider_timeout')));
        expect(logs, contains(contains('httpStatus=$status')));
        expect(logs.join(), isNot(contains('.failed')));
        expect(logs.join(), isNot(contains('PRIVATE_')));
      });
    }
  }

  test('fragmented JSON and additional fields remain accepted', () async {
    final result = {
      'type': 'boot_state',
      'candidates': <Object>[],
      'receipt': null,
      'future_field': 'PRIVATE_RESPONSE_CANARY',
    };
    final encoded = utf8.encode(jsonEncode(result));
    final box = ByocBootMailbox(
      () async => 'PRIVATE_TOKEN',
      adapter: FixtureAdapter(
        (_) => ResponseBody(
          Stream.fromIterable(
            encoded.map((byte) => Uint8List.fromList([byte])),
          ),
          200,
        ),
      ),
    );
    addTearDown(box.retire);
    expect(
      await box.request('wss://mailbox.example/e2e/v1', 'gw-test', 'poll', {}),
      result,
    );
  });

  test(
    'an interrupted response stream retains its transport deadline',
    () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final box = ByocBootMailbox(
        () async => 'PRIVATE_TOKEN',
        adapter: FixtureAdapter(
          (options) => ResponseBody(
            (() async* {
              yield Uint8List.fromList(utf8.encode('{"type":"boot_state"'));
              throw DioException(
                requestOptions: options,
                type: DioExceptionType.receiveTimeout,
                message: 'PRIVATE_TRANSPORT_CANARY',
              );
            })(),
            200,
          ),
        ),
      );
      addTearDown(box.retire);
      await expectLater(
        box.request('wss://mailbox.example/e2e/v1', 'gw-test', 'poll', {}),
        throwsA(
          isA<ByocException>()
              .having((e) => e.timedOut, 'unknown deadline outcome', isTrue)
              .having((e) => e.errorCode, 'code', 'provider_timeout'),
        ),
      );
      expect(logs, contains(contains('errorCode=provider_timeout')));
      expect(logs.join(), isNot(contains('.failed')));
      expect(logs.join(), isNot(contains('PRIVATE_')));
    },
  );
}
