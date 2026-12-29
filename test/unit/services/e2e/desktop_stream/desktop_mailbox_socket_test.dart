// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';
import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/e2e/desktop_stream/desktop_mailbox_socket.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final malformed in [true, false]) {
    test(
      'live socket rejects ${malformed ? 'malformed data' : 'a second queued reply'} and logs the cause',
      () async {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final root = Directory('build').createTempSync('desktop-socket-');
        addTearDown(() => root.deleteSync(recursive: true));
        final generated = await Process.run('openssl', [
          'req',
          '-new',
          '-x509',
          '-newkey',
          'rsa:2048',
          '-nodes',
          '-config',
          '/dev/null',
          '-keyout',
          '${root.path}/tls.key',
          '-out',
          '${root.path}/tls.crt',
          '-days',
          '1',
          '-subj',
          '/CN=desktop-${malformed ? 'invalid' : 'overflow'}',
          '-addext',
          'subjectAltName=IP:127.0.0.1',
        ]);
        expect(generated.exitCode, 0);
        final context = SecurityContext()
          ..useCertificateChain('${root.path}/tls.crt')
          ..usePrivateKey('${root.path}/tls.key');
        SecurityContext.defaultContext.setTrustedCertificates(
          '${root.path}/tls.crt',
        );
        final overrides = HttpOverrides.current;
        HttpOverrides.global = null;
        addTearDown(() => HttpOverrides.global = overrides);
        final server = await HttpServer.bindSecure(
          InternetAddress.loopbackIPv4,
          0,
          context,
        );
        addTearDown(() => server.close(force: true));
        final peer = Completer<WebSocket>();
        final subscription = server.listen((request) async {
          final ws = await WebSocketTransformer.upgrade(request);
          peer.complete(ws);
          final now = DateTime.now().millisecondsSinceEpoch;
          ws.add(
            canonicalString({
              'type': 'challenge',
              'body': {
                'v': 1,
                'origin': 'https://127.0.0.1:${server.port}',
                'binding': 'gw-socket',
                'endpoint': '11' * 16,
                'nonce': '22' * 32,
                'issued': now,
                'expires': now + 60000,
              },
            }),
          );
          ws.listen((_) {
            ws.add(
              canonicalString({
                'type': 'authenticated',
                'session': '33' * 32,
                'expires': DateTime.now().millisecondsSinceEpoch + 600000,
              }),
            );
          });
        });
        addTearDown(subscription.cancel);
        final pair = await Ed25519().newKeyPair();
        addTearDown(pair.destroy);
        final client = await DesktopMailboxSocket.connect(
          url: 'wss://127.0.0.1:${server.port}/e2e/v1',
          binding: 'gw-socket',
          endpoint: '11' * 16,
          sign: (bytes) => Ed25519().sign(bytes, keyPair: pair),
          epoch: 1,
          routing: 'embedded',
        );
        addTearDown(client.close);
        final socket = await peer.future;
        if (malformed) {
          socket.add('private-invalid-server-data');
        } else {
          socket.add(canonicalString({'type': 'live_packet', 'packet': null}));
          socket.add(canonicalString({'type': 'live_packet', 'packet': null}));
        }
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(() => client.send({'type': 'live_pull'}), throwsStateError);
        expect(logs.join(), contains('agent.desktop_operation.failed'));
        expect(logs.join(), contains('errorCode=desktop_operation_failed'));
        expect(logs.join(), contains('errorType=FormatException'));
        expect(logs.join(), isNot(contains('private-invalid-server-data')));
      },
    );
  }
}
