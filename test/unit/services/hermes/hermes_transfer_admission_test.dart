// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/hermes/hermes_transfer_admission.dart';
import 'package:unboundchat/services/hermes/hermes_relay_client.dart';
import 'package:unboundchat/services/hermes/hermes_relay_media.dart';
import 'package:unboundchat/services/hermes/hermes_relay_protocol.dart';
import 'package:unboundchat/features/hermes/hermes_messenger.dart';

void main() {
  RequestOptions request(String endpoint, {Object? body}) => RequestOptions(
    path: 'https://relay.example/v1/relay/gateways/gateway-1/$endpoint',
    method: 'POST',
    data: body ?? {'text': 'Local fixture'},
  );

  test(
    'metadata remains available but every content route requires its original owner',
    () async {
      final sink = _Sink();
      final adapter = HermesTransferHttpClientAdapter(
        delegate: sink,
        baseUri: Uri.parse('https://relay.example'),
      );
      for (final endpoint in ['messages', 'media', 'actions']) {
        await expectLater(
          adapter.fetch(request(endpoint), null, null),
          throwsA(isA<HermesMessengerException>()),
        );
      }
      expect(sink.calls, 0);
      await adapter.fetch(
        RequestOptions(
          path: 'https://relay.example/v1/relay/gateways/gateway-1/channels',
          method: 'GET',
        ),
        null,
        null,
      );
      expect(sink.calls, 1);
    },
  );

  test(
    'rechecks after asynchronous preparation and refuses changed/revoked owners before bytes',
    () async {
      final sink = _Sink();
      final adapter = HermesTransferHttpClientAdapter(
        delegate: sink,
        baseUri: Uri.parse('https://relay.example'),
      );
      var current = true;
      final attempt = HermesTransferAttempt(
        gatewayId: 'gateway-1',
        verify: () async {
          current = false;
        },
        verifyCurrent: () {
          if (!current) {
            throw const HermesMessengerException(
              HermesMessengerFailure.gatewayEpochMismatch,
            );
          }
        },
      );
      await expectLater(
        withHermesTransferAttempt(
          attempt,
          () => adapter.fetch(request('messages'), null, null),
        ),
        throwsA(isA<HermesMessengerException>()),
      );
      expect(sink.calls, 0);
    },
  );

  test(
    'the actual delegated attempt and every stream chunk retain the original binding',
    () async {
      final sink = _Sink();
      final adapter = HermesTransferHttpClientAdapter(
        delegate: sink,
        baseUri: Uri.parse('https://relay.example'),
      );
      var checks = 0;
      final attempt = HermesTransferAttempt(
        gatewayId: 'gateway-1',
        verify: () async {},
        verifyCurrent: () {
          checks++;
        },
      );
      final options = request('media');
      await withHermesTransferAttempt(
        attempt,
        () => adapter.fetch(
          options,
          Stream.fromIterable([
            Uint8List.fromList([1]),
            Uint8List.fromList([2]),
          ]),
          null,
        ),
      );
      expect(sink.bytes, [1, 2]);
      expect(checks, 3);
      expect(options.headers['x-unbound-transfer-binding'], isNull);
      expect(options.followRedirects, isFalse);
    },
  );

  test(
    'exact incoming recipient GET needs no AI grant and rejects departure rewrites',
    () async {
      final sink = _Sink();
      final adapter = HermesTransferHttpClientAdapter(
        delegate: sink,
        baseUri: Uri.parse('https://relay.example/prefix/'),
      );
      final uri = Uri.parse(
        'https://relay.example/prefix/v1/relay/gateways/gateway-1/media/media-1?eventId=event-1&deviceId=device-1',
      );
      RequestOptions read() => RequestOptions(
        path: uri.toString(),
        method: 'GET',
        extra: hermesTransferDispatchIntent('GET', uri, null),
      );
      final options = read();
      await adapter.fetch(options, null, null);
      expect(sink.calls, 1);
      expect(
        options.headers.containsKey('x-unbound-transfer-binding'),
        isFalse,
      );
      expect(options.followRedirects, isFalse);
      for (final changed in [
        read()..path = 'https://other.example/file',
        read()..path = uri.replace(query: 'eventId=foreign').toString(),
        read()
          ..path = uri
              .replace(
                path: '/prefix/v1/relay/gateways/gateway-1/media/foreign',
              )
              .toString(),
        read()..method = 'POST',
        read()
          ..path = uri
              .replace(path: '/v1/relay/gateways/gateway-1/media/media-1')
              .toString(),
      ]) {
        await expectLater(
          adapter.fetch(changed, null, null),
          throwsA(isA<HermesMessengerException>()),
        );
      }
      var pulls = 0;
      Stream<Uint8List> body() async* {
        pulls++;
        yield Uint8List.fromList([1, 2, 3]);
      }

      final post = RequestOptions(
        path: 'https://relay.example/prefix/v1/relay/gateways/gateway-1/media',
        method: 'POST',
        data: body(),
      );
      await expectLater(
        adapter.fetch(post, body(), null),
        throwsA(isA<HermesMessengerException>()),
      );
      await expectLater(
        adapter.fetch(read(), body(), null),
        throwsA(isA<HermesMessengerException>()),
      );
      await expectLater(
        adapter.fetch(
          RequestOptions(path: uri.toString(), method: 'GET'),
          null,
          null,
        ),
        throwsA(isA<HermesMessengerException>()),
      );
      expect(pulls, 0);
      expect(sink.calls, 1);
      await closeHermesIncomingMediaResponse(options.extra);
    },
  );

  for (final mode in ['identity', 'cancel']) {
    test(
      'real incoming HTTP stream fences $mode before a held next response chunk',
      () async {
        const id = '10000000-0000-4000-8000-000000000001';
        final first = Completer<void>();
        final release = Completer<void>();
        final cancelStarted = Completer<void>();
        final cancelRelease = Completer<void>();
        var responseRetired = false;
        addTearDown(() {
          if (!release.isCompleted) release.complete();
          if (!cancelRelease.isCompleted) cancelRelease.complete();
        });
        Stream<Uint8List> response() async* {
          try {
            yield Uint8List.fromList([1]);
            await release.future;
            yield Uint8List.fromList([2, 3]);
          } finally {
            if (!cancelStarted.isCompleted) cancelStarted.complete();
            await cancelRelease.future;
            responseRetired = true;
          }
        }

        final auth = _Auth();
        final sink = _Sink(responseStream: response());
        final dio = Dio()..httpClientAdapter = sink;
        addTearDown(() => dio.close());
        final client = HermesRelayClient(
          baseUri: Uri.parse('https://relay.example'),
          dio: dio,
          auth: auth,
        );
        final request = HermesRelayMediaRequest(
          gatewayId: 'gateway-1',
          deviceId: id,
          deviceGeneration: id,
          capabilityRevision: 1,
          protocol: HermesRelayProtocolDescriptor.fromJson(
            {
              'protocolVersion': 2,
              'capabilities': [
                'typed_text_actions',
                'typed_text_events',
                'history_gaps',
                'private_media',
              ],
              'actions': ['send_text', 'send_media'],
              'eventTypes': ['message_created', 'message_edited'],
            },
            acceptedCapabilities: {
              ...hermesRelaySupportedCapabilities,
              HermesRelayProtocolCapability.privateMedia,
            },
          ),
        );
        final received = <int>[];
        final reading = client.media.download(
          request,
          mediaId: id,
          eventId: id,
          consume: (bytes) async {
            await for (final chunk in bytes) {
              received.addAll(chunk);
              if (!first.isCompleted) first.complete();
            }
          },
        );
        var receiveSettled = false;
        final observed = reading.then<void>(
          (_) {
            receiveSettled = true;
          },
          onError: (Object error, StackTrace stack) {
            receiveSettled = true;
          },
        );
        final refused = expectLater(
          reading,
          throwsA(
            mode == 'identity'
                ? isA<StateError>().having(
                    (error) => error.message,
                    'original owner',
                    'Synthetic auth owner changed',
                  )
                : isA<DioException>().having(
                    (error) => error.type,
                    'cancellation',
                    DioExceptionType.cancel,
                  ),
          ),
        );
        await first.future.timeout(const Duration(seconds: 2));
        expect(received, [1]);
        if (mode == 'identity') {
          auth.current = false;
        } else {
          client.media.requestStop(gatewayId: 'gateway-1');
        }
        release.complete();
        await cancelStarted.future.timeout(const Duration(seconds: 2));
        expect(receiveSettled, isFalse);
        expect(responseRetired, isFalse);
        expect(received, [1]);
        cancelRelease.complete();
        await refused;
        await observed;
        expect(received, [1]);
        expect(responseRetired, isTrue);
        expect(sink.calls, 1);
      },
    );
  }

  test('closed incoming intent refuses later physical dispatch', () async {
    final uri = Uri.parse(
      'https://relay.example/v1/relay/gateways/gateway-1/media/media-1?eventId=event-1',
    );
    final intent = hermesTransferDispatchIntent('GET', uri, null);
    await closeHermesIncomingMediaResponse(intent);
    final sink = _Sink();
    final adapter = HermesTransferHttpClientAdapter(
      delegate: sink,
      baseUri: Uri.parse('https://relay.example'),
    );
    await expectLater(
      adapter.fetch(
        RequestOptions(path: uri.toString(), method: 'GET', extra: intent),
        null,
        null,
      ),
      throwsA(isA<HermesMessengerException>()),
    );
    expect(sink.calls, 0);
  });

  test(
    'incoming cancellation before headers joins original fetch and one raw close',
    () async {
      final entered = Completer<void>();
      final headers = Completer<void>();
      final cleanupEntered = Completer<void>();
      final cleanupRelease = Completer<void>();
      var nativeCloses = 0;
      final source = StreamController<Uint8List>(
        onCancel: () async {
          nativeCloses++;
          cleanupEntered.complete();
          await cleanupRelease.future;
        },
      );
      addTearDown(() {
        if (!headers.isCompleted) headers.complete();
        if (!cleanupRelease.isCompleted) cleanupRelease.complete();
      });
      final sink = _Sink(
        responseStream: source.stream,
        beforeResponse: () async {
          entered.complete();
          await headers.future;
        },
      );
      final token = CancelToken();
      final uri = Uri.parse(
        'https://relay.example/v1/relay/gateways/gateway-1/media/media-1?eventId=event-1',
      );
      final intent = hermesTransferDispatchIntent(
        'GET',
        uri,
        null,
        cancelToken: token,
      );
      final adapter = HermesTransferHttpClientAdapter(
        delegate: sink,
        baseUri: Uri.parse('https://relay.example'),
      );
      final fetching = adapter.fetch(
        RequestOptions(
          path: uri.toString(),
          method: 'GET',
          extra: intent,
          cancelToken: token,
        ),
        null,
        token.whenCancel,
      );
      final refused = expectLater(
        fetching,
        throwsA(isA<HermesMessengerException>()),
      );
      await entered.future.timeout(const Duration(seconds: 2));
      token.cancel('Synthetic cancel before headers');
      var joined = false;
      final closing = closeHermesIncomingMediaResponse(intent).then((_) {
        joined = true;
      });
      final sameClosing = closeHermesIncomingMediaResponse(intent);
      await Future<void>.delayed(Duration.zero);
      expect(joined, isFalse);
      headers.complete();
      await cleanupEntered.future.timeout(const Duration(seconds: 2));
      expect(joined, isFalse);
      expect(nativeCloses, 1);
      cleanupRelease.complete();
      await refused;
      await Future.wait([closing, sameClosing]);
      expect(joined, isTrue);
      expect(nativeCloses, 1);
      expect(sink.calls, 1);
      await source.close();
    },
  );

  test(
    'unknown incoming raw close retains gateway debt and fails actual settlement port',
    () async {
      var nativeCloses = 0;
      final source = StreamController<Uint8List>(
        onListen: () {},
        onCancel: () async {
          nativeCloses++;
          throw StateError('Synthetic native response close unknown');
        },
      );
      final sink = _Sink(responseStream: source.stream);
      final dio = Dio()..httpClientAdapter = sink;
      addTearDown(() => dio.close());
      final client = HermesRelayClient(
        baseUri: Uri.parse('https://relay.example'),
        dio: dio,
        auth: _Auth(),
      );
      final request = _incomingRequest();
      final reading = client.media.download(
        request,
        mediaId: request.deviceId,
        eventId: request.deviceId,
        consume: (_) async {
          throw const FormatException('Synthetic consumer refused');
        },
      );
      await expectLater(
        reading,
        throwsA(
          isA<StateError>().having(
            (error) => error.message,
            'retained native close',
            'Synthetic native response close unknown',
          ),
        ),
      );
      expect(nativeCloses, 1);
      expect(sink.calls, 1);
      await expectLater(
        client.media.download(
          request,
          mediaId: request.deviceId,
          eventId: request.deviceId,
          consume: (_) async => fail('unknown owner cannot admit bytes'),
        ),
        throwsA(
          isA<StateError>().having(
            (error) => error.message,
            'blocked gateway',
            'Incoming media response remains unsettled',
          ),
        ),
      );
      expect(sink.calls, 1);
      final settlement = client.media as HermesRelayMediaResponseSettlement;
      for (var n = 0; n < 2; n++) {
        await expectLater(
          settlement.joinIncomingResponses(),
          throwsA(
            isA<StateError>().having(
              (error) => error.message,
              'same original close debt',
              'Synthetic native response close unknown',
            ),
          ),
        );
      }
      expect(nativeCloses, 1);
      await source.close();
    },
  );

  test(
    'interceptor URI and method rewrites cannot retire content admission',
    () async {
      final sink = _Sink();
      final adapter = HermesTransferHttpClientAdapter(
        delegate: sink,
        baseUri: Uri.parse('https://relay.example/prefix/'),
      );
      final uri = Uri.parse(
        'https://relay.example/prefix/v1/relay/gateways/gateway-1/messages',
      );
      for (final rewritten in [
        RequestOptions(path: 'https://other.example/metadata', method: 'POST'),
        RequestOptions(path: uri.toString(), method: 'GET'),
      ]) {
        rewritten.extra.addAll(
          hermesTransferDispatchIntent('POST', uri, {'text': 'Local fixture'}),
        );
        await expectLater(
          adapter.fetch(rewritten, null, null),
          throwsA(isA<HermesMessengerException>()),
        );
      }
      expect(sink.calls, 0);
    },
  );

  test(
    'cancellation controls cannot disguise private content as a stop',
    () async {
      final sink = _Sink();
      final adapter = HermesTransferHttpClientAdapter(
        delegate: sink,
        baseUri: Uri.parse('https://relay.example'),
      );
      const id = '10000000-0000-4000-8000-000000000001';
      await adapter.fetch(
        request(
          'actions',
          body: {'type': 'stop_run', 'channelId': id, 'clientActionId': id},
        ),
        null,
        null,
      );
      expect(sink.calls, 1);
      await expectLater(
        adapter.fetch(
          request(
            'actions',
            body: {
              'type': 'stop_run',
              'channelId': id,
              'clientActionId': id,
              'text': 'Private fixture',
            },
          ),
          null,
          null,
        ),
        throwsA(isA<HermesMessengerException>()),
      );
      expect(sink.calls, 1);
    },
  );
}

HermesRelayMediaRequest _incomingRequest() {
  const id = '10000000-0000-4000-8000-000000000001';
  return HermesRelayMediaRequest(
    gatewayId: 'gateway-1',
    deviceId: id,
    deviceGeneration: id,
    capabilityRevision: 1,
    protocol: HermesRelayProtocolDescriptor.fromJson(
      {
        'protocolVersion': 2,
        'capabilities': [
          'typed_text_actions',
          'typed_text_events',
          'history_gaps',
          'private_media',
        ],
        'actions': ['send_text', 'send_media'],
        'eventTypes': ['message_created', 'message_edited'],
      },
      acceptedCapabilities: {
        ...hermesRelaySupportedCapabilities,
        HermesRelayProtocolCapability.privateMedia,
      },
    ),
  );
}

final class _Sink implements HttpClientAdapter {
  _Sink({this.responseStream, this.beforeResponse});
  final Future<void> Function()? beforeResponse;
  final Stream<Uint8List>? responseStream;
  final String reply = '{}';
  final int status = 200;
  int calls = 0;
  final bytes = <int>[];
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    calls++;
    await beforeResponse?.call();
    if (requestStream != null) {
      await for (final chunk in requestStream) {
        bytes.addAll(chunk);
      }
    }
    if (responseStream != null) return ResponseBody(responseStream!, status);
    return ResponseBody.fromString(
      reply,
      status,
      headers: {
        Headers.contentTypeHeader: ['application/json'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

final class _Auth implements HermesRelayAuthSession {
  bool current = true;
  @override
  Future<bool> ensureValidToken() async => true;
  @override
  String? currentAccessToken() => 'local-fixture-bearer';
  @override
  void verifyIdentity() {
    if (!current) throw StateError('Synthetic auth owner changed');
  }
}
