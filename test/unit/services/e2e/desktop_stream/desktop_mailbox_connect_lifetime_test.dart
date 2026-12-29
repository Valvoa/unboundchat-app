// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/services/e2e/desktop_stream/desktop_mailbox_socket.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

class _Client extends Mock implements HttpClient {}

class _Request extends Mock implements HttpClientRequest {}

class _Response extends Mock implements HttpClientResponse {}

class _Headers extends Mock implements HttpHeaders {}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => registerFallbackValue(Uri()));
  test(
    'timed out upgrade cancels its client and closes a late socket',
    () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      final accepted = server.first;
      final raw = await Socket.connect(
        InternetAddress.loopbackIPv4,
        server.port,
      );
      addTearDown(raw.destroy);
      final peer = WebSocket.fromUpgradedSocket(
        await accepted,
        serverSide: true,
      );
      addTearDown(() {
        raw.destroy();
        unawaited(peer.close());
      });
      final closed = Completer<void>();
      peer.listen((_) {}, onDone: closed.complete);

      final http = _Client();
      final request = _Request();
      final response = _Response();
      final requestHeaders = _Headers();
      final responseHeaders = _Headers();
      final lateSocket = Completer<Socket>();
      final upgradeStarted = Completer<void>();
      String? nonce;
      when(() => request.headers).thenReturn(requestHeaders);
      when(() => requestHeaders.set(any(), any())).thenAnswer((call) {
        if (call.positionalArguments.first == 'Sec-WebSocket-Key') {
          nonce = call.positionalArguments[1] as String;
        }
      });
      when(() => http.openUrl(any(), any())).thenAnswer((_) async => request);
      when(() => request.close()).thenAnswer((_) async {
        final digest = await Sha1().hash(
          utf8.encode('${nonce!}258EAFA5-E914-47DA-95CA-C5AB0DC85B11'),
        );
        when(
          () => responseHeaders.value('Sec-WebSocket-Accept'),
        ).thenReturn(base64Encode(digest.bytes));
        return response;
      });
      when(() => response.statusCode).thenReturn(HttpStatus.switchingProtocols);
      when(() => response.headers).thenReturn(responseHeaders);
      when(
        () => responseHeaders[HttpHeaders.connectionHeader],
      ).thenReturn(['Upgrade']);
      when(
        () => responseHeaders.value(HttpHeaders.upgradeHeader),
      ).thenReturn('websocket');
      when(() => response.detachSocket()).thenAnswer((_) {
        upgradeStarted.complete();
        return lateSocket.future;
      });
      // The response already detached the raw connection. Even force-closing the
      // HTTP client cannot reclaim it now; the late WebSocket needs an owner.
      final connecting = HttpOverrides.runZoned(
        () => runZoned(
          () => DesktopMailboxSocket.connect(
            url: 'wss://mail.test/e2e/v1',
            binding: 'gw-socket',
            endpoint: '11' * 16,
            sign: (_) async =>
                throw StateError('No authentication after timeout'),
            epoch: 1,
            routing: 'embedded',
          ),
          zoneSpecification: ZoneSpecification(
            createTimer: (self, parent, zone, duration, callback) =>
                parent.createTimer(
                  zone,
                  duration == const Duration(seconds: 15)
                      ? const Duration(milliseconds: 100)
                      : duration,
                  callback,
                ),
          ),
        ),
        createHttpClient: (_) => http,
      );
      final timedOut = expectLater(
        connecting,
        throwsA(isA<TimeoutException>()),
      );
      await upgradeStarted.future.timeout(const Duration(seconds: 2));
      await timedOut;
      lateSocket.complete(raw);
      await closed.future.timeout(const Duration(seconds: 2));
      verify(() => http.close(force: true)).called(1);
      expect(logs.join(), contains('agent.desktop_operation.timed_out'));
      expect(logs.join(), contains('errorType=TimeoutException'));
      expect(logs.join(), contains('errorCode='));
    },
  );
}
