// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/browser/browser_host_resolution.dart';
import 'package:unboundchat/services/agent/runtime/web/web_extractor.dart';
import 'package:unboundchat/services/tools/public_url_fetch_transport.dart';

void main() {
  late HttpServer server;

  setUp(() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  });

  tearDown(() async {
    await server.close(force: true);
  });

  test('connects only to the validated DNS address', () async {
    final publicAddress = InternetAddress('93.184.216.34');
    var lookupCount = 0;
    InternetAddress? connectedAddress;
    final requests = server.listen((request) async {
      request.response.headers.contentType = ContentType.text;
      request.response.write('pinned response');
      await request.response.close();
    });
    final transport = PublicUrlFetchTransport(
      lookup: (host) async {
        lookupCount += 1;
        expect(host, 'example.com');
        return [publicAddress];
      },
      socketConnector: (uri, address, port) async {
        connectedAddress = address;
        expect(uri.host, 'example.com');
        expect(port, server.port);
        return Socket.connect(server.address, server.port);
      },
    );

    final response = await transport.get(
      Uri.parse('http://example.com:${server.port}/article'),
    );
    final body = await utf8.decoder.bind(response.body).join();
    await response.close();
    await requests.cancel();

    expect(body, 'pinned response');
    expect(lookupCount, 1);
    expect(connectedAddress?.address, publicAddress.address);
  });

  test(
    'rejects a mixed public and private DNS answer before connecting',
    () async {
      var connected = false;
      final transport = PublicUrlFetchTransport(
        lookup: (_) async => [
          InternetAddress('93.184.216.34'),
          InternetAddress('10.0.0.7'),
        ],
        socketConnector: (uri, address, port) async {
          connected = true;
          return Socket.connect(server.address, server.port);
        },
      );

      await expectLater(
        transport.get(Uri.parse('http://mixed.example:${server.port}/')),
        throwsA(
          isA<BrowserHostResolutionException>().having(
            (error) => error.code,
            'code',
            'blocked_or_unresolved_host',
          ),
        ),
      );
      expect(connected, isFalse);
    },
  );

  test(
    're-resolves and blocks DNS rebinding on a same-host redirect',
    () async {
      final requestedHosts = <String>[];
      final connectedHosts = <String>[];
      final requests = server.listen((request) async {
        request.response.statusCode = HttpStatus.found;
        request.response.headers.set(
          HttpHeaders.locationHeader,
          'http://example.com:${server.port}/metadata',
        );
        await request.response.close();
      });
      final transport = PublicUrlFetchTransport(
        lookup: (host) async {
          requestedHosts.add(host);
          return requestedHosts.length == 1
              ? [InternetAddress('93.184.216.34')]
              : [InternetAddress('169.254.169.254')];
        },
        socketConnector: (uri, address, port) async {
          connectedHosts.add(uri.host);
          return Socket.connect(server.address, server.port);
        },
      );

      final result = (await WebExtractor(
        transport: transport,
      ).extract(['http://example.com:${server.port}/redirect'])).single;
      await requests.cancel();

      expect(result.status, WebExtractStatus.error);
      expect(requestedHosts, ['example.com', 'example.com']);
      expect(connectedHosts, ['example.com']);
    },
  );
  test('Stop while DNS is pending prevents any later connection', () async {
    final lookup = Completer<List<InternetAddress>>();
    final entered = Completer<void>();
    final cancelled = Completer<void>();
    var connections = 0;
    final transport = PublicUrlFetchTransport(
      lookup: (_) {
        entered.complete();
        return lookup.future;
      },
      socketConnector: (_, _, _) async {
        connections++;
        return Socket.connect(server.address, server.port);
      },
    );
    final run = transport.get(
      Uri.parse('http://example.com:${server.port}/'),
      cancellationSignal: cancelled.future,
    );
    await entered.future;
    cancelled.complete();
    await expectLater(
      run.timeout(const Duration(milliseconds: 200)),
      throwsA(isA<PublicUrlFetchCancelled>()),
    );
    lookup.complete([InternetAddress('93.184.216.34')]);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(connections, 0);
  });
  test('Stop during connect destroys the late native socket', () async {
    final connector = Completer<Socket>();
    final entered = Completer<void>();
    final cancelled = Completer<void>();
    final socketServer = await ServerSocket.bind(
      InternetAddress.loopbackIPv4,
      0,
    );
    addTearDown(socketServer.close);
    final accepted = socketServer.first;
    final transport = PublicUrlFetchTransport(
      lookup: (_) async => [InternetAddress('93.184.216.34')],
      socketConnector: (_, _, _) {
        entered.complete();
        return connector.future;
      },
    );
    final run = transport.get(
      Uri.parse('http://example.com:${server.port}/'),
      cancellationSignal: cancelled.future,
    );
    await entered.future;
    cancelled.complete();
    await expectLater(
      run.timeout(const Duration(milliseconds: 200)),
      throwsA(isA<PublicUrlFetchCancelled>()),
    );
    final socket = await Socket.connect(
      socketServer.address,
      socketServer.port,
    );
    final peer = await accepted;
    addTearDown(socket.destroy);
    addTearDown(peer.destroy);
    final peerClosed = Completer<void>();
    peer.listen((_) {}, onDone: peerClosed.complete);
    connector.complete(socket);
    await peerClosed.future.timeout(const Duration(milliseconds: 200));
  });
  test(
    'Stop while response headers stall closes the real HTTP socket',
    () async {
      final entered = Completer<void>();
      final cancelled = Completer<void>();
      final peerClosed = Completer<void>();
      final requests = server.listen((request) async {
        final peer = await request.response.detachSocket(writeHeaders: false);
        addTearDown(peer.destroy);
        peer.listen((_) {}, onDone: peerClosed.complete);
        entered.complete();
      });
      addTearDown(requests.cancel);
      late Socket socket;
      final transport = PublicUrlFetchTransport(
        lookup: (_) async => [InternetAddress('93.184.216.34')],
        socketConnector: (_, _, _) async {
          socket = await Socket.connect(server.address, server.port);
          return socket;
        },
      );
      final run = transport.get(
        Uri.parse('http://example.com:${server.port}/'),
        cancellationSignal: cancelled.future,
      );
      await entered.future;
      cancelled.complete();
      await expectLater(
        run.timeout(const Duration(milliseconds: 200)),
        throwsA(isA<PublicUrlFetchCancelled>()),
      );
      await peerClosed.future.timeout(const Duration(milliseconds: 200));
    },
  );
  test(
    'whole-page deadline retires a real socket despite continuous body chunks',
    () async {
      final peerClosed = Completer<void>();
      Timer? drip;
      final requests = server.listen((request) async {
        final peer = await request.response.detachSocket(writeHeaders: false);
        addTearDown(peer.destroy);
        peer.listen(
          (_) {},
          onDone: () {
            drip?.cancel();
            peerClosed.complete();
          },
        );
        peer.write(
          'HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nTransfer-Encoding: chunked\r\n\r\n',
        );
        drip = Timer.periodic(const Duration(milliseconds: 10), (_) {
          peer.write('9\r\nevidence\n\r\n');
        });
      });
      addTearDown(() => drip?.cancel());
      addTearDown(requests.cancel);
      final transport = PublicUrlFetchTransport(
        lookup: (_) async => [InternetAddress('93.184.216.34')],
        socketConnector: (_, _, _) =>
            Socket.connect(server.address, server.port),
      );
      final page = (await WebExtractor(
        transport: transport,
        totalTimeout: const Duration(milliseconds: 100),
      ).extract(['http://example.com:${server.port}/drip'])).single;
      expect(page.status, WebExtractStatus.timedOut);
      await peerClosed.future.timeout(const Duration(milliseconds: 200));
    },
  );
}
