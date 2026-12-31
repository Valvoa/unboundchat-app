// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:unboundchat/services/sync/sync_loopback_auth_callback.dart';

import '../../../helpers/service_failure_logs.dart';

void main() {
  test(
    'redirect is the exact narrow allow-list shape with hexadecimal state',
    () async {
      final listener = await SyncLoopbackAuthCallback.bind(
        operationId: 6,
        callbackScheme: 'unboundchat',
        lifetime: const Duration(seconds: 10),
        onCallback: (_) async {},
        onExpired: () {},
        onFailure: (error) => fail('$error'),
      );
      addTearDown(listener.close);
      expect(
        listener.redirect.toString(),
        matches(
          RegExp(
            r'^http://127\.0\.0\.1:[0-9]+/auth-callback\?state=[a-f0-9]{64}$',
          ),
        ),
      );
    },
  );

  for (final attack in [
    'admission',
    'headers',
    'header_bytes',
    'request_line',
  ]) {
    test('raw socket $attack is bounded before HTTP parsing', () async {
      final logs = captureServiceFailureLogs();
      final listener = await SyncLoopbackAuthCallback.bind(
        operationId: 7,
        callbackScheme: 'unboundchat',
        lifetime: const Duration(seconds: 15),
        onCallback: (_) async {},
        onExpired: () => fail('Unexpected expiry'),
        onFailure: (error) => fail('Unexpected failure'),
      );
      addTearDown(listener.close);
      final sockets = <Socket>[];
      Future<Completer<void>> connect(String partial) async {
        final socket = await Socket.connect(
          '127.0.0.1',
          listener.redirect.port,
        );
        sockets.add(socket);
        final closed = Completer<void>();
        socket.listen(
          (_) {},
          onDone: () {
            if (!closed.isCompleted) closed.complete();
          },
          onError: (Object error) {
            if (!closed.isCompleted) closed.complete();
          },
        );
        socket.write(partial);
        return closed;
      }

      addTearDown(() {
        for (final socket in sockets) {
          socket.destroy();
        }
      });
      if (attack == 'admission') {
        for (var i = 0; i < 8; i++) {
          await connect('GET /');
        }
        // The listener may reset the extra connection before connect returns.
        var refusal = Future<void>.value();
        try {
          refusal = (await connect('GET /')).future;
        } on SocketException {
          // Refused already.
        }
        await expectLater(
          refusal.timeout(const Duration(milliseconds: 800)),
          completes,
        );
      } else if (attack == 'headers') {
        final closed = await connect('GET / HTTP/1.1\r\nHost: ');
        await Future<void>.delayed(const Duration(seconds: 1));
        sockets.last.write('127.0.0.1');
        await expectLater(
          closed.future.timeout(const Duration(milliseconds: 1800)),
          completes,
        );
      } else if (attack == 'header_bytes') {
        final closed = await connect(
          'GET / HTTP/1.1\r\nX-Fill: ${'x' * 16384}',
        );
        await expectLater(
          closed.future.timeout(const Duration(milliseconds: 800)),
          completes,
        );
      } else {
        final closed = await connect('GET /${'x' * 8192}');
        await expectLater(
          closed.future.timeout(const Duration(milliseconds: 800)),
          completes,
        );
      }
      expect(
        logs,
        contains(
          allOf(
            contains(
              'stage=listener_${attack == 'header_bytes' ? 'headers' : attack}',
            ),
            contains('errorCode='),
          ),
        ),
      );
      for (final socket in sockets) {
        socket.destroy();
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final client = http.Client();
      addTearDown(client.close);
      expect(
        (await client.get(
          listener.redirect.replace(
            query: '${listener.redirect.query}&code=legitimate',
          ),
        )).statusCode,
        200,
      );
    });
  }

  test('malformed raw headers refuse without spending the callback', () async {
    final logs = captureServiceFailureLogs();
    final delivered = <Uri>[];
    final listener = await SyncLoopbackAuthCallback.bind(
      operationId: 8,
      callbackScheme: 'unboundchat',
      lifetime: const Duration(seconds: 10),
      onCallback: (uri) async => delivered.add(uri),
      onExpired: () => fail('Unexpected expiry'),
      onFailure: (error) => fail('Unexpected failure'),
    );
    addTearDown(listener.close);
    for (final extra in [
      'Host: duplicate',
      'Transfer-Encoding: chunked',
      'Content-Length: 1',
      'bad header: value',
      'X-Test: one\r\nX-Test: two',
      'MissingColon',
      'X-Test: value\x01',
    ]) {
      final socket = await Socket.connect('127.0.0.1', listener.redirect.port);
      socket.write(
        'GET ${listener.redirect.path}?${listener.redirect.query}&code=legitimate HTTP/1.1\r\nHost: ${listener.redirect.authority}\r\n$extra\r\n\r\n',
      );
      final response = await socket
          .cast<List<int>>()
          .transform(utf8.decoder)
          .join();
      expect(response, startsWith('HTTP/1.1 400'));
      socket.destroy();
    }
    expect(delivered, isEmpty);
    expect(
      logs.where(
        (line) =>
            line.contains('stage=listener_request') &&
            line.contains('event=sync.authentication.blocked'),
      ),
      hasLength(7),
    );
    final client = http.Client();
    addTearDown(client.close);
    expect(
      (await client.get(
        listener.redirect.replace(
          query: '${listener.redirect.query}&code=legitimate',
        ),
      )).statusCode,
      200,
    );
    expect(delivered, hasLength(1));
  });

  test(
    'path, host, method, state and duplicate parameters cannot spend listener',
    () async {
      final logs = captureServiceFailureLogs();
      final delivered = <Uri>[];
      final listener = await SyncLoopbackAuthCallback.bind(
        operationId: 1,
        callbackScheme: 'unboundchat',
        lifetime: const Duration(seconds: 5),
        onCallback: (uri) async => delivered.add(uri),
        onExpired: () => fail('Unexpected expiry'),
        onFailure: (error) => fail('Unexpected listener failure'),
      );
      addTearDown(listener.close);
      final client = http.Client();
      addTearDown(client.close);
      final callback = listener.redirect.replace(
        queryParameters: {
          ...listener.redirect.queryParameters,
          'code': 'private-canary',
        },
      );
      for (final request in [
        http.Request('GET', callback.replace(path: '/unrelated')),
        http.Request('GET', callback.replace(path: '/auth-callback/')),
        http.Request('POST', callback),
        http.Request('GET', callback)
          ..headers['host'] = 'localhost:${callback.port}',
        http.Request(
          'GET',
          callback.replace(
            queryParameters: {'state': 'wrong', 'code': 'private-canary'},
          ),
        ),
        http.Request(
          'GET',
          callback.replace(query: '${callback.query}&code=other'),
        ),
        http.Request(
          'GET',
          callback.replace(query: '${callback.query}&state=other'),
        ),
        http.Request(
          'GET',
          callback.replace(query: '${callback.query}&extra=other'),
        ),
        http.Request(
          'GET',
          callback.replace(query: 'state=%FF&code=private-canary'),
        ),
        http.Request(
          'GET',
          callback.replace(
            queryParameters: {
              ...listener.redirect.queryParameters,
              'code': 'malformed code',
            },
          ),
        ),
      ]) {
        final response = await client.send(request);
        expect(response.statusCode, 400);
        await response.stream.drain<void>();
      }
      expect(delivered, isEmpty);
      expect(
        logs,
        contains(
          allOf(
            contains('event=sync.authentication.failed'),
            contains('stage=listener_request'),
            contains('errorRuntimeType=FormatException'),
            contains('errorCode=sync_auth_listener_failed'),
          ),
        ),
      );
      final response = await client.get(callback);
      expect(response.statusCode, 200);
      expect(response.body, 'Continue in UnboundChat');
      expect(response.headers['referrer-policy'], 'no-referrer');
      expect(delivered, hasLength(1));
      expect(delivered.single.scheme, 'unboundchat');
      expect(delivered.single.queryParameters, {'code': 'private-canary'});
      await listener.close();
      await expectLater(
        client.get(callback),
        throwsA(isA<http.ClientException>()),
      );
      expect(
        logs.where((line) => line.contains('stage=listener_request')),
        hasLength(10),
      );
      expect(logs.join(), isNot(contains('private-canary')));
      expect(
        logs.join(),
        isNot(contains(listener.redirect.queryParameters['state']!)),
      );
    },
  );

  test(
    'expiry closes the socket and reports a timeout with stable code',
    () async {
      final logs = captureServiceFailureLogs();
      final expired = Completer<void>();
      final listener = await SyncLoopbackAuthCallback.bind(
        operationId: 2,
        callbackScheme: 'unboundchat',
        lifetime: const Duration(milliseconds: 20),
        onCallback: (_) async => fail('Expired callback must not dispatch'),
        onExpired: expired.complete,
        onFailure: (error) => fail('Unexpected listener failure'),
      );
      addTearDown(listener.close);
      await expired.future;
      await listener.close();
      final client = http.Client();
      addTearDown(client.close);
      await expectLater(
        client.get(listener.redirect),
        throwsA(isA<http.ClientException>()),
      );
      expect(
        logs,
        contains(
          allOf(
            contains('event=sync.authentication.timed_out'),
            contains('stage=listener_wait'),
            contains('errorCode=sync_auth_callback_timed_out'),
            contains('elapsedMs='),
          ),
        ),
      );
    },
  );

  test(
    'bind failure is diagnostic without retaining OS exception content',
    () async {
      final logs = captureServiceFailureLogs();
      await expectLater(
        SyncLoopbackAuthCallback.bind(
          operationId: 3,
          callbackScheme: 'unboundchat',
          lifetime: const Duration(seconds: 1),
          onCallback: (_) async {},
          onExpired: () {},
          onFailure: (error) => fail('Unexpected listener failure'),
          bindServer: () async => throw const SocketException('private-canary'),
        ),
        throwsA(isA<SocketException>()),
      );
      expect(
        logs,
        contains(
          allOf(
            contains('stage=listener_bind'),
            contains('errorCode=sync_auth_listener_failed'),
            contains('errorRuntimeType=SocketException'),
            contains('elapsedMs='),
          ),
        ),
      );
      expect(logs.join(), isNot(contains('private-canary')));
    },
  );

  test(
    'provider cancellation is delivered once without retaining description',
    () async {
      final logs = captureServiceFailureLogs();
      final delivered = Completer<Uri>();
      final listener = await SyncLoopbackAuthCallback.bind(
        operationId: 4,
        callbackScheme: 'unboundchat',
        lifetime: const Duration(seconds: 1),
        onCallback: (uri) async => delivered.complete(uri),
        onExpired: () => fail('Unexpected expiry'),
        onFailure: (error) => fail('Unexpected listener failure'),
      );
      addTearDown(listener.close);
      final client = http.Client();
      addTearDown(client.close);
      final response = await client.get(
        listener.redirect.replace(
          queryParameters: {
            ...listener.redirect.queryParameters,
            'error': 'access_denied',
            'error_description': 'private-canary',
          },
        ),
      );
      expect(response.statusCode, 200);
      expect(
        (await delivered.future).queryParameters['error'],
        'access_denied',
      );
      expect(logs.join(), isNot(contains('private-canary')));
    },
  );

  test('delivery failure logs a stable code and closes the listener', () async {
    final logs = captureServiceFailureLogs();
    final failed = Completer<void>();
    final listener = await SyncLoopbackAuthCallback.bind(
      operationId: 5,
      callbackScheme: 'unboundchat',
      lifetime: const Duration(seconds: 1),
      onCallback: (_) async => throw StateError('private-canary'),
      onExpired: () => fail('Failure is not expiry'),
      onFailure: (error) => failed.complete(),
    );
    addTearDown(listener.close);
    final client = http.Client();
    addTearDown(client.close);
    await client.get(
      listener.redirect.replace(
        queryParameters: {
          ...listener.redirect.queryParameters,
          'code': 'private-canary',
        },
      ),
    );
    await failed.future;
    await listener.close();
    expect(
      logs,
      contains(
        allOf(
          contains('stage=listener_delivery'),
          contains('errorCode=sync_auth_listener_failed'),
          contains('errorRuntimeType=StateError'),
        ),
      ),
    );
    expect(logs.join(), isNot(contains('private-canary')));
  });
}
