// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/e2e/trusted_add_auto_relay.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/e2e/protocol/trusted_add_auto_discovery.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

final class _Http implements HttpClientAdapter {
  _Http(this.status, this.body, {this.failure});
  final String? failure;
  final int status;
  final String body;
  final requests = <RequestOptions>[];
  @override
  Future<ResponseBody> fetch(
    RequestOptions request,
    Stream<Uint8List>? stream,
    Future<void>? cancel,
  ) async {
    requests.add(request);
    if (failure == 'timeout') {
      throw DioException.receiveTimeout(
        timeout: const Duration(seconds: 1),
        requestOptions: request,
      );
    }
    if (failure == 'transport') {
      throw DioException.connectionError(
        requestOptions: request,
        reason: 'synthetic_private_sentinel',
      );
    }
    return ResponseBody.fromString(body, status);
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late List<String> logs;
  setUp(() {
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
  });
  tearDown(AppLogger.instance.clearSessionSink);
  TrustedAddAutoRelay client(_Http http, {bool enabled = true}) =>
      TrustedAddAutoRelay(
        origin: Uri.parse('https://mailbox.example'),
        enabled: enabled,
        dio: Dio()..httpClientAdapter = http,
      );
  final v = protocolMap(
    jsonDecode(
      File('protocol/vectors/trusted-add-auto-v1-r7.json').readAsStringSync(),
    ),
  );
  final d = protocolMap(
    jsonDecode(
      File(
        'protocol/vectors/trusted-add-auto-v1-r7-adapter.json',
      ).readAsStringSync(),
    ),
  )['discovery'];
  for (final vector in d['responses']) {
    test('discovery response diagnostics ${vector['id']}', () async {
      final r = vector['response']['value'];
      final relay = client(_Http(r['status'], canonicalString(r['body'])));
      addTearDown(relay.close);
      if (r['stage'] == 'availability') {
        try {
          await relay.available();
        } on AddAutoDiscoveryFallback catch (observation) {
          expect(observation.code, vector['expected']['code']);
        } on FormatException catch (error) {
          expect(error.message, vector['expected']['code']);
        }
      } else {
        final observation = await relay.discover(v['code'], () => v['now']);
        expect(observation.kind, vector['expected']['kind']);
        expect(observation.code, vector['expected']['code']);
      }
      final kind = vector['expected']['kind'];
      final outcome = kind == 'available'
          ? 'ok'
          : kind == 'malformed'
          ? 'blocked'
          : 'degraded';
      expect(logs.join(), contains('event=add_auto.discover.started'));
      expect(logs.last, contains('event=add_auto.discover.$outcome'));
      if (vector['expected']['code'] != null) {
        expect(logs.last, contains('errorCode=${vector['expected']['code']}'));
      }
      expect(logs.join(), isNot(contains('synthetic_private_sentinel')));
    });
  }
  for (final failure in ['timeout', 'transport']) {
    test('discovery $failure is unknown and diagnosed without content', () async {
      final relay = client(_Http(0, '', failure: failure));
      addTearDown(relay.close);
      final observation = await relay.discover(v['code'], () => v['now']);
      expect(observation.permitsLegacy, false);
      expect(
        observation.code,
        failure == 'timeout' ? 'delivery_unknown' : 'temporarily_unavailable',
      );
      expect(
        logs.last,
        contains(
          'event=add_auto.discover.${failure == 'timeout' ? 'timed_out' : 'degraded'}',
        ),
      );
      expect(logs.last, contains('errorCode=${observation.code}'));
      expect(logs.join(), isNot(contains('synthetic_private_sentinel')));
    });
  }
  test(
    'creation off makes no discovery; only exact absent/unsupported permits r6',
    () async {
      final http = _Http(200, '{"enabled":true}');
      expect(await client(http, enabled: false).available(), isFalse);
      expect(http.requests, isEmpty);
      expect(await client(http).available(), isTrue);
      expect(http.requests.single.uri.path, '/e2e/v7/add-auto/availability');
      expect(http.requests.single.followRedirects, isFalse);
      for (final code in [
        'not_found',
        'unknown_operation',
        'unsupported_operation',
      ]) {
        await expectLater(
          client(
            _Http(code == 'not_found' ? 404 : 400, '{"error":"$code"}'),
          ).available(),
          throwsA(isA<AddAutoDiscoveryFallback>()),
        );
      }
    },
  );
  test(
    'authentication or malformed discovery is never absent; content-free errors',
    () async {
      for (final answer in [
        (401, '{"error":"unauthenticated"}'),
        (200, '{"enabled":true,"sentinel":"private-name-code"}'),
        (302, '{"enabled":true}'),
        (200, '{"enabled":true,"enabled":true}'),
      ]) {
        await expectLater(
          client(_Http(answer.$1, answer.$2)).available(),
          throwsFormatException,
        );
        expect(logs.last, contains('errorCode='));
        expect(logs.join(), isNot(contains('private-name-code')));
      }
    },
  );
}
