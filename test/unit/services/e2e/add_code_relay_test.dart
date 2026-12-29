// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:unboundchat/features/e2e/data/e2e_devices_provider.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/e2e/data/add_code_availability_provider.dart';
import 'package:unboundchat/features/e2e/data/e2e_gateway_providers.dart';
import 'package:unboundchat/services/api/api_logging_interceptor.dart';
import 'package:unboundchat/services/e2e/add_code_relay.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/hermes/hermes_relay_providers.dart';
import 'package:unboundchat/services/hermes/hermes_relay_protocol_v3.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';

final class _Adapter implements HttpClientAdapter {
  _Adapter(this.reply);
  final Future<ResponseBody> Function(RequestOptions) reply;
  final requests = <RequestOptions>[];
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) {
    requests.add(options);
    return reply(options);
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
  final origin = Uri.parse('https://mailbox.example');
  AddCodeRelay relay(_Adapter adapter) =>
      AddCodeRelay(origin: origin, dio: Dio()..httpClientAdapter = adapter);
  test(
    'availability requires exact 200 enabled true and follows no redirects',
    () async {
      for (final answer in [
        (200, '{"enabled":true}', true),
        (200, '{"enabled":false}', false),
        (404, '{"error":"not_found"}', false),
        (302, '{"enabled":true}', false),
        (500, '{"enabled":true}', false),
        (200, '{"enabled":"true"}', false),
        (200, '{"enabled":true,"extra":1}', false),
        (200, 'broken', false),
      ]) {
        final adapter = _Adapter(
          (_) async => ResponseBody.fromString(
            answer.$2,
            answer.$1,
            headers: {
              'content-type': ['application/json'],
            },
          ),
        );
        expect(await relay(adapter).available(), answer.$3);
        expect(
          adapter.requests.single.uri.path,
          '/e2e/v6/add-code/availability',
        );
        expect(adapter.requests.single.followRedirects, isFalse);
        if (!answer.$3) {
          expect(
            logs.last,
            allOf(
              contains('errorRuntimeType='),
              contains('errorCode='),
              contains('state=unavailable'),
            ),
          );
        }
      }
    },
  );
  test(
    'availability network errors and timeouts log and disable the flow',
    () async {
      for (final failure in [
        const FormatException('SECRET-CONTENT'),
        TimeoutException('SECRET-TICKET'),
      ]) {
        final adapter = _Adapter((_) async => throw failure);
        expect(await relay(adapter).available(), isFalse);
        expect(logs.join(), isNot(contains('SECRET-')));
        expect(logs.last, contains('enabled=false'));
      }
    },
  );
  test('transport classification survives sanitization', () async {
    for (final type in [
      DioExceptionType.connectionError,
      DioExceptionType.badResponse,
      DioExceptionType.receiveTimeout,
    ]) {
      logs.clear();
      final client = relay(
        _Adapter(
          (options) async => throw DioException(
            requestOptions: options,
            type: type,
            message: 'SECRET_MESSAGE',
            response: Response<dynamic>(
              requestOptions: options,
              statusCode: 503,
              data: 'SECRET_BODY',
            ),
          ),
        ),
      );
      addTearDown(client.close);
      expect(await client.available(), isFalse);
      expect(logs.last, contains('transportPhase=request'));
      expect(
        logs.last,
        contains(switch (type) {
          DioExceptionType.connectionError => 'dioType=connection_error',
          DioExceptionType.badResponse => 'dioType=bad_response',
          _ => 'dioType=receive_timeout',
        }),
      );
      expect(logs.last, contains('statusCode=503'));
      expect(logs.join(), isNot(contains('SECRET_')));
    }
    logs.clear();
    expect(
      await relay(
        _Adapter((_) async => ResponseBody.fromString('SECRET_MALFORMED', 502)),
      ).available(),
      isFalse,
    );
    expect(logs.last, contains('transportPhase=decode'));
    expect(logs.last, contains('statusCode=502'));
    expect(logs.join(), isNot(contains('SECRET_')));
  });

  test('truncated response retains response phase without content', () async {
    final client = relay(
      _Adapter(
        (_) async => ResponseBody(
          Stream<Uint8List>.error(const FormatException('SECRET_TRUNCATION')),
          200,
        ),
      ),
    );
    addTearDown(client.close);
    expect(await client.available(), isFalse);
    expect(logs.last, contains('transportPhase=response'));
    expect(logs.last, contains('statusCode=200'));
    expect(logs.join(), isNot(contains('SECRET_')));
  });

  test('bad checksum and non-ASCII code never reach the relay', () async {
    final adapter = _Adapter((_) async => throw StateError('must_not_fetch'));
    for (final input in [
      'K7F2-9QXD-M4PA-7RHA',
      'Ｋ7F2-9QXD-M4PA-7RHT',
      'K7F2\n9QXD-M4PA-7RHT',
    ]) {
      await expectLater(relay(adapter).fetch(input), throwsFormatException);
    }
    expect(adapter.requests, isEmpty);
  });
  test(
    'release transport failure diagnostics never expose add-code data',
    () async {
      final previous = ApiLoggingInterceptor.debugForceAttach;
      ApiLoggingInterceptor.debugForceAttach = true;
      addTearDown(() => ApiLoggingInterceptor.debugForceAttach = previous);
      const binding = 'gw-SECRET_BINDING';
      final adapter = _Adapter((options) async {
        throw DioException(
          requestOptions: options,
          type: DioExceptionType.badResponse,
          response: Response<dynamic>(
            requestOptions: options,
            statusCode: 503,
            data: {'error': 'SECRET_RESPONSE_BODY'},
          ),
          error: StateError('SECRET_TICKET_KEY'),
          message: 'SECRET_EXCEPTION_MESSAGE',
        );
      });
      final dio = Dio()..httpClientAdapter = adapter;
      dio.options.headers['Authorization'] = 'SECRET_AUTH_HEADER';
      final client = AddCodeRelay(
        origin: Uri.parse('https://private-relay.example'),
        dio: dio,
      );
      addTearDown(client.close);

      await expectLater(
        client.status(binding, {
          'code': 'SECRET_ADD_CODE',
          'ticket': 'SECRET_TICKET',
          'key': 'SECRET_KEY',
          'body': {'request_id': 'SECRET_REQUEST_ID'},
        }),
        throwsFormatException,
      );

      final failures = logs.where(
        (line) => line.contains('event=${LogEvents.apiProviderFailed.id}'),
      );
      expect(failures, hasLength(1));
      expect(
        failures.single,
        allOf(
          contains('method=post'),
          contains('host=user_configured'),
          contains('path=endpoint_other'),
          contains('statusCode=503'),
          matches(RegExp(r'elapsedMs=\d+')),
          contains('errorCode=provider_service_unavailable'),
        ),
      );
      expect(adapter.requests.single.uri.queryParameters['binding'], binding);
      expect(adapter.requests.single.data, contains('SECRET_ADD_CODE'));
      expect(
        logs.join(),
        allOf(
          isNot(contains('SECRET_')),
          isNot(contains(binding)),
          isNot(contains('private-relay.example')),
          isNot(contains('/e2e/v6/add-code/status')),
        ),
      );
    },
  );
  final vectors = protocolMap(
    jsonDecode(
      File('protocol/vectors/trusted-add-code-v1.json').readAsStringSync(),
    ),
  );
  final vectorOrigin = Uri.parse(vectors['ticket']['origin'] as String);
  final vectorCode = vectors['code']['canonical'] as String;
  final vectorRecord = protocolMap(vectors['record']);

  for (final status in [500, 503]) {
    test(
      'one transient fetch refusal recovers with bounded retry: $status',
      () async {
        var calls = 0;
        final adapter = _Adapter(
          (_) async => ++calls == 1
              ? ResponseBody.fromString(
                  status == 500
                      ? 'SECRET_PROXY_BODY'
                      : '{"error":"unavailable"}',
                  status,
                )
              : ResponseBody.fromString(
                  jsonEncode({
                    'records': [vectorRecord],
                  }),
                  200,
                ),
        );
        final client = AddCodeRelay(
          origin: vectorOrigin,
          dio: Dio()..httpClientAdapter = adapter,
        );
        addTearDown(client.close);
        final elapsed = Stopwatch()..start();
        expect(await client.fetch(vectorCode), [vectorRecord]);
        expect(adapter.requests, hasLength(2));
        expect(
          elapsed.elapsed,
          greaterThanOrEqualTo(const Duration(seconds: 2)),
        );
        expect(adapter.requests[0].data, adapter.requests[1].data);
        expect(logs.join(), contains('state=fetch_retry_scheduled'));
        expect(logs.join(), contains('errorCode=e2e_code_unavailable'));
        expect(logs.join(), contains('statusCode=$status'));
        expect(logs.join(), isNot(contains('SECRET_PROXY_BODY')));
      },
    );
  }

  test('HTTP refusals retain status codes without response content', () async {
    for (final status in [429, 503]) {
      final adapter = _Adapter(
        (_) async =>
            ResponseBody.fromString('{"error":"SECRET_RESPONSE_BODY"}', status),
      );
      final client = relay(adapter);
      addTearDown(client.close);
      await expectLater(client.fetch(vectorCode), throwsFormatException);
      expect(adapter.requests, hasLength(status == 503 ? 2 : 1));
      expect(
        logs,
        contains(
          allOf(
            contains('state=http_refused'),
            contains('count=$status'),
            contains('errorRuntimeType=FormatException'),
            contains('errorCode=e2e_code_unavailable'),
          ),
        ),
      );
    }
    expect(logs.join(), isNot(contains('SECRET_RESPONSE_BODY')));
    expect(logs.join(), isNot(contains(vectorCode)));
  });

  test(
    'fetch validates complete buckets before sequential isolate opening',
    () async {
      final adapter = _Adapter(
        (_) async => ResponseBody.fromString(
          jsonEncode({
            'records': [vectorRecord],
          }),
          200,
        ),
      );
      final client = AddCodeRelay(
        origin: vectorOrigin,
        dio: Dio()..httpClientAdapter = adapter,
      );
      final records = await client.fetch(vectorCode);
      expect(records, [vectorRecord]);
      expect(jsonDecode(adapter.requests.single.data as String), {
        'locator': vectors['ticket']['locator'],
      });
      expect(
        await openAddCodeRecords(
          vectorCode,
          records,
          vectorOrigin.origin,
          vectors['now'] as int,
        ),
        vectors['ticket'],
      );
      expect(
        logs.last,
        allOf(contains('operation=open'), contains('state=ok')),
      );
      expect(logs.join(), isNot(contains(vectorCode)));
      expect(logs.join(), isNot(contains(vectors['ticket']['ticket_key'])));
    },
  );
  test('malformed, duplicate and oversized buckets are diagnosed', () async {
    for (final records in [
      [],
      [vectorRecord, vectorRecord],
      List.filled(5, vectorRecord),
      [
        {...vectorRecord, 'nonce': '00'},
      ],
      [
        {...vectorRecord, 'ciphertext': 'SECRET-CONTENT'},
      ],
    ]) {
      final adapter = _Adapter(
        (_) async =>
            ResponseBody.fromString(jsonEncode({'records': records}), 200),
      );
      final client = AddCodeRelay(
        origin: vectorOrigin,
        dio: Dio()..httpClientAdapter = adapter,
      );
      await expectLater(client.fetch(vectorCode), throwsFormatException);
      expect(
        logs.last,
        allOf(
          contains('operation=fetch'),
          contains('state=unavailable'),
          contains('errorCode='),
        ),
      );
    }
    expect(logs.join(), isNot(contains('SECRET-CONTENT')));
  });
  test(
    'zero/multiple authenticated records never select by array order',
    () async {
      final bad = {...vectorRecord, 'ciphertext': '00' * 16400};
      await expectLater(
        openAddCodeRecords(
          vectorCode,
          [bad],
          vectorOrigin.origin,
          vectors['now'] as int,
        ),
        throwsFormatException,
      );
      expect(
        logs.last,
        allOf(
          contains('operation=open'),
          contains('state=unavailable'),
          contains('errorCode='),
        ),
      );
      await expectLater(
        openAddCodeRecords(
          vectorCode,
          [vectorRecord, vectorRecord],
          vectorOrigin.origin,
          vectors['now'] as int,
        ),
        throwsFormatException,
      );
      for (final records in [
        [bad, vectorRecord],
        [vectorRecord, bad],
      ]) {
        expect(
          await openAddCodeRecords(
            vectorCode,
            records,
            vectorOrigin.origin,
            vectors['now'] as int,
          ),
          vectors['ticket'],
        );
      }
      expect(
        logs,
        contains(
          allOf(
            contains('candidate_unavailable'),
            contains('count=1'),
            contains('errorCode='),
          ),
        ),
      );
    },
  );
  test(
    'streaming cap cancels an oversized response without waiting for EOF',
    () async {
      final cancelled = Completer<void>();
      late StreamController<Uint8List> stream;
      stream = StreamController<Uint8List>(
        onListen: () => stream.add(Uint8List(129)),
        onCancel: cancelled.complete,
      );
      final adapter = _Adapter((_) async => ResponseBody(stream.stream, 200));
      expect(
        await relay(adapter).available().timeout(const Duration(seconds: 2)),
        isFalse,
      );
      await cancelled.future.timeout(const Duration(seconds: 2));
      expect(
        logs.last,
        allOf(contains('state=unavailable'), contains('errorCode=')),
      );
      await stream.close();
    },
  );
  test(
    'ticket pending remains unknown and exact saved bytes are retried',
    () async {
      final adapter = _Adapter(
        (_) async => ResponseBody.fromString('{"pending":true}', 200),
      );
      final fixture = (vectors['hpke'] as List).firstWhere(
        (v) => v['id'] == 'ticket_request',
      );
      final packet = <String, dynamic>{
        for (final key in ['header', 'enc', 'ciphertext']) key: fixture[key],
      };
      final client = relay(adapter);
      expect(await client.ticket(packet), {'pending': true});
      expect(await client.ticket(packet), {'pending': true});
      expect(adapter.requests[0].data, adapter.requests[1].data);
    },
  );
  test(
    'protocol discovery accepts r6 but capability profiles cannot enable it',
    () {
      final descriptor = {
        'protocolVersion': 3,
        'capabilities': [
          'typed_text_actions',
          'typed_text_events',
          'history_gaps',
          'conversation_threads',
          addCodeCapability,
        ],
        'actions': ['send_text'],
        'eventTypes': ['message_created', 'message_edited'],
      };
      expect(
        HermesRelayV3ProtocolDescriptor.fromJson(descriptor).capabilities,
        contains(addCodeCapability),
      );
      expect(
        () => HermesRelayV3CapabilityProfileRequest.fromJson({
          'deviceGeneration': '00000000-0000-4000-8000-000000000001',
          'expectedRevision': 0,
          'capabilities': [addCodeCapability],
        }),
        throwsException,
      );
    },
  );
  for (final connector in [
    <String>{},
    {'trusted_add_code_v1'},
    {'trusted_add_code_v1_r5'},
    {addCodeCapability},
  ]) {
    test(
      'A availability requires encrypted exact r6 token $connector',
      () async {
        final adapter = _Adapter(
          (_) async =>
              ResponseBody.fromString(jsonEncode({'enabled': true}), 200),
        );
        final container = ProviderContainer(
          overrides: [
            hermesRelayBaseUriProvider.overrideWithValue(origin),
            hermesE2eGatewaysProvider.overrideWith(
              (_) async => {
                'gw-a': {'url': 'wss://mailbox.example/e2e/v1'},
              },
            ),
            addCodeRelayProvider(origin).overrideWithValue(relay(adapter)),
            addCodeConnectorCapabilitiesProvider(
              'gw-a',
            ).overrideWith((_) async => connector),
          ],
        );
        addTearDown(container.dispose);
        final a = container.listen(
          addCodeAvailabilityProvider('gw-a'),
          (_, _) {},
        );
        final b = container.listen(
          addCodeAvailabilityProvider(null),
          (_, _) {},
        );
        addTearDown(a.close);
        addTearDown(b.close);
        expect(
          await container.read(addCodeAvailabilityProvider('gw-a').future),
          connector.contains(addCodeCapability),
        );
        // B has no connector identity; relay availability alone shows B0.
        expect(
          await container.read(addCodeAvailabilityProvider(null).future),
          isTrue,
        );
      },
    );
  }
  test(
    'relay-off gate never contacts encrypted connector negotiation',
    () async {
      var negotiated = false;
      final adapter = _Adapter(
        (_) async => ResponseBody.fromString('{"enabled":false}', 200),
      );
      final container = ProviderContainer(
        overrides: [
          hermesRelayBaseUriProvider.overrideWithValue(origin),
          hermesE2eGatewaysProvider.overrideWith(
            (_) async => {
              'gw-a': {'url': 'wss://mailbox.example/e2e/v1'},
            },
          ),
          addCodeRelayProvider(origin).overrideWithValue(relay(adapter)),
          addCodeConnectorCapabilitiesProvider('gw-a').overrideWith((_) async {
            negotiated = true;
            return {addCodeCapability};
          }),
        ],
      );
      addTearDown(container.dispose);
      final listen = container.listen(
        addCodeAvailabilityProvider('gw-a'),
        (_, _) {},
      );
      addTearDown(listen.close);
      expect(
        await container.read(addCodeAvailabilityProvider('gw-a').future),
        isFalse,
      );
      expect(negotiated, isFalse);
      expect(
        logs,
        contains(allOf(contains('enabled=false'), contains('errorCode='))),
      );
    },
  );
  test(
    'Devices refresh retries a timed-out encrypted availability probe',
    () async {
      final fixture = protocolMap(
        jsonDecode(
          File('test/fixtures/protocol/e2e-v1.json').readAsStringSync(),
        ),
      );
      final device = fixture['list']['body']['devices'][0];
      FlutterSecureStorage.setMockInitialValues({
        'unboundchat.guest.e2e_v1.gw-vector.state': jsonEncode({
          'v': 1,
          'mode': 'e2e_v1',
          'list': fixture['list'],
          'owner': fixture['list']['body']['owner_key'],
          'listHash': hex(await sha256(canonical(fixture['list']))),
        }),
        'unboundchat.guest.e2e_v1.gw-vector.authority': jsonEncode({
          'v': 1,
          'signing': base64Encode(
            unhex(fixture['keys']['devices'][0]['sign_seed']),
          ),
          'encryption': base64Encode(
            unhex(fixture['keys']['devices'][0]['enc_seed']),
          ),
          'ownerSeed': base64Encode(unhex(fixture['keys']['owner_seed'])),
          'endpoint': device['id'],
          'keyId': device['key_id'],
          'admin': device['admin'],
        }),
      });
      var probes = 0;
      final container = ProviderContainer(
        overrides: [
          hermesRelayBaseUriProvider.overrideWithValue(origin),
          hermesE2eGatewaysProvider.overrideWith(
            (_) async => {
              'gw-vector': {'url': 'wss://mailbox.example/e2e/v1'},
            },
          ),
          addCodeRelayProvider(origin).overrideWithValue(
            relay(
              _Adapter(
                (_) async => ResponseBody.fromString('{"enabled":true}', 200),
              ),
            ),
          ),
          addCodeConnectorCapabilitiesProvider('gw-vector').overrideWith((
            _,
          ) async {
            if (++probes == 1) throw TimeoutException('private-timeout-canary');
            return {addCodeCapability};
          }),
        ],
      );
      addTearDown(container.dispose);
      final discovery = container.listen(
        addCodeAvailabilityProvider('gw-vector'),
        (_, _) {},
      );
      final devices = container.listen(
        e2eDevicesControllerProvider('gw-vector').notifier,
        (_, _) {},
      );
      addTearDown(discovery.close);
      addTearDown(devices.close);
      expect(
        await container.read(addCodeAvailabilityProvider('gw-vector').future),
        isFalse,
      );
      await devices.read().refresh();
      expect(
        await container.read(addCodeAvailabilityProvider('gw-vector').future),
        isTrue,
      );
      expect(probes, 2);
      expect(logs.join(), contains('event=api.add_code.timed_out'));
      expect(logs.join(), contains('errorCode=e2e_probe_timeout'));
      expect(logs.join(), isNot(contains('private-timeout-canary')));
    },
  );
  test(
    'connector negotiation failure is logged, disables A and leaves B relay-only',
    () async {
      final adapter = _Adapter(
        (_) async => ResponseBody.fromString('{"enabled":true}', 200),
      );
      final container = ProviderContainer(
        overrides: [
          hermesRelayBaseUriProvider.overrideWithValue(origin),
          hermesE2eGatewaysProvider.overrideWith(
            (_) async => {
              'gw-a': {'url': 'wss://mailbox.example/e2e/v1'},
            },
          ),
          addCodeRelayProvider(origin).overrideWithValue(relay(adapter)),
          addCodeConnectorCapabilitiesProvider('gw-a').overrideWith((_) async {
            throw TimeoutException('SECRET-CONNECTOR');
          }),
        ],
      );
      addTearDown(container.dispose);
      final a = container.listen(
        addCodeAvailabilityProvider('gw-a'),
        (_, _) {},
      );
      final b = container.listen(addCodeAvailabilityProvider(null), (_, _) {});
      addTearDown(a.close);
      addTearDown(b.close);
      expect(
        await container.read(addCodeAvailabilityProvider('gw-a').future),
        isFalse,
      );
      expect(
        await container.read(addCodeAvailabilityProvider(null).future),
        isTrue,
      );
      expect(
        logs,
        contains(
          allOf(
            contains('state=unavailable'),
            contains('enabled=false'),
            contains('errorRuntimeType='),
            contains('errorCode='),
          ),
        ),
      );
      expect(logs.join(), isNot(contains('SECRET-CONNECTOR')));
    },
  );
  testWidgets(
    'availability bounds a stalled connector owner and logs the outcome',
    (tester) async {
      final stalled = Completer<Set<String>>();
      var negotiating = false;
      final container = ProviderContainer(
        overrides: [
          hermesRelayBaseUriProvider.overrideWithValue(origin),
          hermesE2eGatewaysProvider.overrideWith(
            (_) async => {
              'gw-a': {'url': 'wss://mailbox.example/e2e/v1'},
            },
          ),
          addCodeRelayProvider(origin).overrideWithValue(
            relay(
              _Adapter(
                (_) async => ResponseBody.fromString('{"enabled":true}', 200),
              ),
            ),
          ),
          addCodeConnectorCapabilitiesProvider('gw-a').overrideWith((_) {
            negotiating = true;
            return stalled.future;
          }),
        ],
      );
      final subscription = container.listen(
        addCodeAvailabilityProvider('gw-a'),
        (_, _) {},
      );
      try {
        final result = container.read(
          addCodeAvailabilityProvider('gw-a').future,
        );
        for (var i = 0; i < 20 && !negotiating; i++) {
          await tester.pump(const Duration(milliseconds: 1));
        }
        expect(negotiating, isTrue, reason: logs.join('\n'));
        await tester.pump(const Duration(seconds: 61));
        expect(await result, isFalse);
        expect(
          logs,
          contains(
            allOf(
              contains('event=api.add_code.timed_out'),
              contains('state=negotiation_unavailable'),
              contains('errorCode=e2e_probe_timeout'),
            ),
          ),
        );
        stalled.complete({addCodeCapability});
        await tester.pump();
        expect(subscription.read().asData?.value, isFalse);
      } finally {
        subscription.close();
        container.dispose();
      }
    },
  );
}
