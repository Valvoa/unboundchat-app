// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/tools/public_url_fetch_transport.dart';

void main() {
  test(
    'POST pins DNS, sends bounded JSON, and never forwards redirects or credentials',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final captured = Completer<Map<String, Object?>>();
      final subscription = server.listen((request) async {
        captured.complete({
          'method': request.method,
          'accept': request.headers.value('accept'),
          'content_type': request.headers.contentType?.mimeType,
          'authorization': request.headers.value('authorization'),
          'cookie': request.headers.value('cookie'),
          'body': await utf8.decoder.bind(request).join(),
        });
        request.response.statusCode = 302;
        request.response.headers.set('location', 'http://127.0.0.1/private');
        await request.response.close();
      });
      var connections = 0;
      final transport = PublicUrlFetchTransport(
        lookup: (_) async => [InternetAddress('93.184.216.34')],
        socketConnector: (uri, address, port) async {
          connections++;
          expect(address.address, '93.184.216.34');
          return Socket.connect(server.address, server.port);
        },
      );
      try {
        final payload = {'query': 'a" & café 雪'};
        final response = await transport.postJson(
          Uri.parse('http://public.example:${server.port}/mcp'),
          payload: payload,
        );
        expect(response.statusCode, 302);
        final request = await captured.future;
        expect(request['method'], 'POST');
        expect(request['content_type'], 'application/json');
        expect(request['accept'], 'application/json, text/event-stream');
        expect(request['authorization'], isNull);
        expect(request['cookie'], isNull);
        expect(jsonDecode(request['body']! as String), payload);
        expect(connections, 1);
        await response.close();
      } finally {
        await subscription.cancel();
        await server.close(force: true);
      }
    },
  );

  test('oversized POST rejects before DNS and connecting', () {
    var lookups = 0;
    final transport = PublicUrlFetchTransport(
      lookup: (_) async {
        lookups++;
        return [InternetAddress('93.184.216.34')];
      },
    );
    expect(
      () => transport.postJson(
        Uri.parse('https://public.example/mcp'),
        payload: {'query': '雪' * 6000},
      ),
      throwsA(isA<PublicUrlFetchTransportException>()),
    );
    expect(lookups, 0);
  });

  test(
    'POST rejects URL credentials and private DNS before connecting',
    () async {
      var connections = 0;
      final transport = PublicUrlFetchTransport(
        lookup: (_) async => [InternetAddress('127.0.0.1')],
        socketConnector: (uri, address, port) async {
          connections++;
          throw StateError('must not connect');
        },
      );
      await expectLater(
        transport.postJson(
          Uri.parse('https://user:secret@public.example/mcp'),
          payload: {},
        ),
        throwsA(isA<PublicUrlFetchTransportException>()),
      );
      await expectLater(
        transport.postJson(
          Uri.parse('https://public.example/mcp'),
          payload: {},
        ),
        throwsException,
      );
      expect(connections, 0);
    },
  );
}
