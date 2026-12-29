// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/hermes/hermes_media.dart';
import 'package:unboundchat/services/hermes/hermes_relay_client.dart';
import 'package:unboundchat/services/hermes/hermes_relay_connector.dart';
import 'package:unboundchat/services/hermes/hermes_relay_media.dart';
import 'package:unboundchat/services/hermes/hermes_relay_protocol.dart';
import 'package:unboundchat/services/hermes/hermes_transfer_admission.dart';

import 'hermes_relay_connector_test.dart' show TestSocket;

const id = '11111111-1111-4111-8111-111111111111';
final testHash = crypto.sha256.convert([1, 2, 3]).toString();
final origin = Uri.parse('https://hermes.unboundchat.net');

void main() {
  for (final status in [401, 403, 429, 500, 503]) {
    test(
      'HTTP $status never falls back; HTTP, live and media share the factory',
      () async {
        final clients = <RecordingClient>[];
        final lookups = <String>[];
        final tlsHosts = <String>[];
        final connector = HermesRelayConnector(
          origin: origin,
          lookup: (host) async {
            lookups.add(host);
            return [InternetAddress('192.0.2.1')];
          },
          startConnect: (address, port) async =>
              ConnectionTask.fromSocket(Future.value(TestSocket()), () {}),
          secure: (socket, host) async {
            tlsHosts.add(host);
            return socket;
          },
        );
        addTearDown(connector.dispose);
        await HttpOverrides.runZoned(
          () async {
            final dio = Dio();
            addTearDown(() => dio.close(force: true));
            final relay = HermesRelayClient(
              baseUri: origin,
              dio: dio,
              auth: TestAuth(),
              connector: connector,
            );
            await expectLater(
              relay.listActiveGateways(),
              throwsA(
                isA<HermesRelayTransportException>().having(
                  (e) => e.statusCode,
                  'status',
                  status,
                ),
              ),
            );
            await expectLater(
              relay.openLive(gatewayId: 'gw-a3-synthetic', deviceId: id),
              throwsA(
                isA<HermesRelayTransportException>().having(
                  (e) => e.statusCode,
                  'status',
                  status,
                ),
              ),
            );
            final media = relay.media;
            final request = HermesRelayMediaRequest(
              gatewayId: 'gw-a3-synthetic',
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
            await expectLater(
              media.context(request),
              throwsA(isA<HermesRelayMediaHttpFailure>()),
            );
            await expectLater(
              media.download(
                request,
                mediaId: id,
                eventId: id,
                consume: (bytes) async => bytes.drain<void>(),
              ),
              throwsA(isA<HermesRelayMediaHttpFailure>()),
            );
            await expectLater(
              withHermesTransferAttempt(
                HermesTransferAttempt(
                  gatewayId: 'gw-a3-synthetic',
                  verify: () async {},
                  verifyCurrent: () {},
                ),
                () => media.upload(
                  request,
                  actionId: id,
                  intent: HermesRelayMediaUploadIntent.fromJson({
                    'accountGeneration': id,
                    'gatewayGeneration': id,
                    'deviceId': id,
                    'deviceGeneration': id,
                    'channelId': id,
                    'clientMessageId': id,
                    'direction': 'app_to_hermes',
                    'mediaKind': 'document',
                    'mime': 'text/plain',
                    'filename': 'test.txt',
                    'size': 3,
                    'declaredSha256': testHash,
                  }),
                  source: TestLease(),
                ),
              ),
              throwsA(isA<HermesRelayMediaHttpFailure>()),
            );
            expect(clients, hasLength(2));
            for (final client in clients) {
              expect(client.factory, connector.connectionFactory);
              expect(
                client.uris.every((uri) => uri.host == origin.host),
                isTrue,
              );
            }
            expect(lookups, List.filled(5, origin.host));
            expect(tlsHosts, List.filled(5, origin.host));
          },
          createHttpClient: (_) {
            final client = RecordingClient(status);
            clients.add(client);
            return client;
          },
        );
      },
    );
  }
}

class TestAuth implements HermesRelayAuthSession {
  @override
  Future<bool> ensureValidToken() async => true;
  @override
  String currentAccessToken() => 'synthetic-test-bearer';
  @override
  void verifyIdentity() {}
}

class TestLease implements HermesMediaReadLease {
  @override
  int get size => 3;
  @override
  String get sha256 => testHash;
  @override
  Stream<List<int>> get plaintext => Stream.fromIterable([
    [1, 2, 3],
  ]);
  @override
  dynamic noSuchMethod(Invocation invocation) {
    return super.noSuchMethod(invocation);
  }
}

class RecordingClient implements HttpClient {
  RecordingClient(this.status);
  final int status;
  Future<ConnectionTask<Socket>> Function(Uri, String?, int?)? factory;
  final uris = <Uri>[];
  @override
  set connectionFactory(
    Future<ConnectionTask<Socket>> Function(Uri, String?, int?)? value,
  ) => factory = value;
  @override
  set findProxy(String Function(Uri)? value) {}
  @override
  set connectionTimeout(Duration? value) {}
  @override
  Future<HttpClientRequest> openUrl(String method, Uri uri) async {
    expect(factory, isNotNull, reason: 'every client needs the relay factory');
    uris.add(uri);
    await (await factory!(uri, null, null)).socket;
    return TestRequest(status);
  }

  @override
  void close({bool force = false}) {}
  @override
  dynamic noSuchMethod(Invocation invocation) {
    return super.noSuchMethod(invocation);
  }
}

class TestHeaders implements HttpHeaders {
  String get protocolVersion => '1.1';
  @override
  List<String>? operator [](String name) => null;
  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {}
  @override
  void add(String name, Object value, {bool preserveHeaderCase = false}) {}
  @override
  void forEach(void Function(String, List<String>) action) {}
  @override
  dynamic noSuchMethod(Invocation invocation) {
    return super.noSuchMethod(invocation);
  }
}

class TestRequest implements HttpClientRequest {
  TestRequest(this.status);
  final int status;
  @override
  final headers = TestHeaders();
  @override
  set followRedirects(bool value) {}
  @override
  set maxRedirects(int value) {}
  @override
  set persistentConnection(bool value) {}
  @override
  Future<void> addStream(Stream<List<int>> stream) => stream.drain<void>();
  @override
  Future<HttpClientResponse> close() async => TestResponse(status);
  @override
  void abort([Object? exception, StackTrace? stackTrace]) {}
  @override
  dynamic noSuchMethod(Invocation invocation) {
    return super.noSuchMethod(invocation);
  }
}

class TestResponse extends Stream<List<int>> implements HttpClientResponse {
  TestResponse(this.statusCode);
  @override
  final int statusCode;
  @override
  final headers = TestHeaders();
  @override
  bool get isRedirect => false;
  @override
  List<RedirectInfo> get redirects => [];
  @override
  String get reasonPhrase => 'synthetic status';
  @override
  Future<Socket> detachSocket() async => TestSocket();
  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int>)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => const Stream<List<int>>.empty().listen(
    onData,
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );
  @override
  dynamic noSuchMethod(Invocation invocation) {
    return super.noSuchMethod(invocation);
  }
}
