// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:dio/dio.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/cloud/cloud_grant_client.dart';
import 'package:unboundchat/services/cloud/cloud_grant_failure.dart';
import 'package:unboundchat/services/cloud/service_grant.dart';
import 'package:unboundchat/services/e2e/device_key_store.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

final class _Transport implements CloudGrantTransport {
  _Transport(this.respond);
  final Future<Map<String, dynamic>> Function(String, Map<String, dynamic>)
  respond;
  @override
  Future<Map<String, dynamic>> post(String route, Map<String, dynamic> body) =>
      respond(route, body);
}

final class _FastSigner implements CloudDeviceSigner {
  _FastSigner(this.key);
  final String key;
  @override
  Future<String> publicKey() async => key;
  @override
  Future<List<int>> sign(List<int> message) async => List.filled(64, 0);
}

final class _Adapter implements HttpClientAdapter {
  _Adapter(this.respond);
  final ResponseBody Function(RequestOptions) respond;
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async => respond(options);
  @override
  void close({bool force = false}) {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late CloudDeviceSigner signer;
  late List<String> logs;
  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    final store = DeviceKeyStore(identity: const LocalDataIdentity.guest());
    await store.loadOrCreate();
    signer = E2eCloudDeviceSigner(store);
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
  });
  tearDown(AppLogger.instance.clearSessionSink);

  String challenge(Map<String, dynamic> body, Map<String, dynamic> data) =>
      'unbound-cloud.challenge.v1\n11111111-1111-4111-8111-111111111111\n${cloudBase64(List.filled(32, 7))}\n${body['action']}\n${body['device_key']}\n${cloudBase64(utf8.encode(jsonEncode(data)))}';

  test(
    'no login: every action signs its scoped challenge with the E2E key',
    () async {
      for (final action in CloudOperation.values.where(
        (o) => o != CloudOperation.purchase,
      )) {
        var calls = 0;
        String? message;
        final client = CloudGrantClient(
          signer: signer,
          transport: _Transport((route, body) async {
            calls++;
            if (route == 'challenge') {
              message = challenge(body, {});
              return {
                'challenge_id': '11111111-1111-4111-8111-111111111111',
                'message': message,
              };
            }
            final key = SimplePublicKey(
              cloudDecode64(await signer.publicKey()),
              type: KeyPairType.ed25519,
            );
            expect(
              await Ed25519().verify(
                utf8.encode(message!),
                signature: Signature(
                  cloudDecode64(body['signature'] as String),
                  publicKey: key,
                ),
              ),
              isTrue,
            );
            expect(body.containsKey('receipt'), isFalse);
            return {'status': 'ok'};
          }),
        );
        expect(await client.execute(action), {'status': 'ok'});
        expect(calls, 2);
        expect(logs.join(), contains('subscription.cloud_operation.ok'));
      }
    },
  );

  test(
    'purchase signs a receipt hash; only proof request carries receipt',
    () async {
      const receipt = 'test-private-receipt-canary';
      final digest = (await Sha256().hash(
        utf8.encode(receipt),
      )).bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
      final client = CloudGrantClient(
        signer: signer,
        transport: _Transport((route, body) async {
          if (route == 'challenge') {
            final data = body['data'] as Map<String, dynamic>;
            expect(data, {'receipt_hash': digest});
            expect(jsonEncode(body), isNot(contains(receipt)));
            return {
              'challenge_id': '11111111-1111-4111-8111-111111111111',
              'message': challenge(body, data),
            };
          }
          expect(body['receipt'], receipt);
          return {'status': 'pending'};
        }),
      );
      expect(await client.execute(CloudOperation.purchase, receipt: receipt), {
        'status': 'pending',
      });
      expect(logs.join(), isNot(contains(receipt)));
    },
  );

  test('invite proof checks hashed token scope', () async {
    final token = cloudBase64(List.filled(32, 9));
    final digest = (await Sha256().hash(
      utf8.encode(token),
    )).bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    final client = CloudGrantClient(
      signer: signer,
      transport: _Transport((route, body) async {
        if (route == 'challenge') {
          return {
            'challenge_id': '11111111-1111-4111-8111-111111111111',
            'message': challenge(body, {'token_hash': digest}),
          };
        }
        return {'status': 'ok'};
      }),
    );
    await client.execute(CloudOperation.join, data: {'token': token});
    expect(logs.join(), isNot(contains(token)));
  });

  test(
    'bad scope, changed data, provider failure and missing proof each log failure',
    () async {
      for (final bad in ['scope', 'data', 'provider', 'missing', 'rejected']) {
        var proofs = 0;
        final client = CloudGrantClient(
          signer: signer,
          transport: _Transport((route, body) async {
            if (bad == 'provider') {
              throw StateError('private-error-body-canary');
            }
            if (route == 'challenge') {
              final message = challenge(
                body,
                bad == 'data' ? {'member_id': 'other'} : {},
              );
              return {
                'challenge_id': '11111111-1111-4111-8111-111111111111',
                'message': bad == 'scope'
                    ? message.replaceFirst('unbound-cloud', 'other')
                    : message,
              };
            }
            proofs++;
            return {'error_code': 'cloud_member_revoked'};
          }),
        );
        logs.clear();
        await expectLater(
          client.execute(
            bad == 'missing' ? CloudOperation.purchase : CloudOperation.grant,
          ),
          throwsStateError,
        );
        expect(proofs, bad == 'rejected' ? 1 : 0);
        expect(logs.join(), contains('subscription.cloud_operation.failed'));
        expect(logs.join(), contains('errorCode'));
        expect(logs.join(), isNot(contains('private-error-body-canary')));
      }
    },
  );

  test(
    'Dio sends no login and sanitizes rejected, malformed and timed-out responses',
    () async {
      for (final mode in ['ok', 'rejected', 'malformed', 'timeout']) {
        final transport = DioCloudGrantTransport(
          endpoint: Uri.parse('https://cloud.test/cloud-grants'),
          adapter: _Adapter((request) {
            expect(request.headers.containsKey('Authorization'), isFalse);
            if (mode == 'timeout') {
              throw DioException(
                requestOptions: request,
                type: DioExceptionType.receiveTimeout,
                message: 'private-transport-canary',
              );
            }
            if (mode == 'rejected') {
              return ResponseBody.fromString('private-transport-canary', 503);
            }
            if (mode == 'malformed') {
              return ResponseBody.fromString(
                '"private-transport-canary"',
                200,
                headers: {
                  Headers.contentTypeHeader: ['application/json'],
                },
              );
            }
            final body = request.data as Map<String, dynamic>;
            return ResponseBody.fromString(
              jsonEncode(
                request.path.endsWith('/challenge')
                    ? {
                        'challenge_id': '11111111-1111-4111-8111-111111111111',
                        'message': challenge(body, {}),
                      }
                    : {'status': 'ok'},
              ),
              200,
              headers: {
                Headers.contentTypeHeader: ['application/json'],
              },
            );
          }),
        );
        final client = CloudGrantClient(signer: signer, transport: transport);
        logs.clear();
        try {
          if (mode == 'ok') {
            expect(await client.execute(CloudOperation.grant), {
              'status': 'ok',
            });
          } else {
            await expectLater(
              client.execute(CloudOperation.grant),
              mode == 'timeout'
                  ? throwsA(isA<TimeoutException>())
                  : throwsStateError,
            );
            expect(
              logs.join(),
              contains(
                mode == 'timeout'
                    ? 'subscription.cloud_operation.timed_out'
                    : 'subscription.cloud_operation.failed',
              ),
            );
            expect(logs.join(), contains('errorCode'));
          }
          expect(logs.join(), isNot(contains('private-transport-canary')));
        } finally {
          transport.close();
        }
      }
      for (final bad in [
        'http://cloud.test',
        'https://user:pass@cloud.test',
        'https://cloud.test?x=y',
      ]) {
        expect(
          () => DioCloudGrantTransport(endpoint: Uri.parse(bad)),
          throwsArgumentError,
        );
      }
    },
  );

  test(
    'account token is read per request and confirmed deletion is typed',
    () async {
      var token = 'private-jwt-one';
      var requests = 0;
      final transport = DioCloudGrantTransport(
        endpoint: Uri.parse('https://cloud.test/cloud-grants'),
        accessToken: () => token,
        adapter: _Adapter((request) {
          expect(request.headers['Authorization'], 'Bearer $token');
          requests++;
          if (request.path.endsWith('/challenge')) {
            token = 'private-jwt-two';
            return ResponseBody.fromString(
              jsonEncode({
                'challenge_id': '11111111-1111-4111-8111-111111111111',
                'message': challenge(request.data as Map<String, dynamic>, {}),
              }),
              200,
              headers: {
                Headers.contentTypeHeader: ['application/json'],
              },
            );
          }
          return ResponseBody.fromString(
            '{"error_code":"cloud_account_retired"}',
            400,
            headers: {
              Headers.contentTypeHeader: ['application/json'],
            },
          );
        }),
      );
      addTearDown(transport.close);
      await expectLater(
        CloudGrantClient(
          transport: transport,
          signer: signer,
        ).execute(CloudOperation.enroll),
        throwsA(isA<CloudGrantRevoked>()),
      );
      expect(requests, 2);
      expect(logs.join(), contains('subscription.cloud_operation.failed'));
      expect(logs.join(), contains('cloud_grant_revoked'));
      expect(logs.join(), isNot(contains('private-jwt')));
    },
  );

  test(
    'a confirmed revoked response differs from unknown transport failure',
    () async {
      final client = CloudGrantClient(
        signer: signer,
        transport: _Transport((route, body) async {
          if (route == 'challenge') {
            return {
              'challenge_id': '11111111-1111-4111-8111-111111111111',
              'message': challenge(body, {}),
            };
          }
          return {'status': 'revoked'};
        }),
      );
      await expectLater(
        client.execute(CloudOperation.enroll),
        throwsA(isA<CloudGrantRevoked>()),
      );
      expect(logs.join(), contains('subscription.cloud_operation.failed'));
      expect(logs.join(), contains('cloud_grant_revoked'));
    },
  );

  test(
    'deadline is unknown and late challenge cannot start a mutation',
    () async {
      final response = Completer<Map<String, dynamic>>();
      var proofs = 0;
      Map<String, dynamic>? request;
      final client = CloudGrantClient(
        signer: _FastSigner(await signer.publicKey()),
        budget: const Duration(milliseconds: 20),
        transport: _Transport((route, body) {
          if (route == 'prove') proofs++;
          request = body;
          return response.future;
        }),
      );
      await expectLater(
        client.execute(CloudOperation.grant),
        throwsA(isA<TimeoutException>()),
      );
      expect(logs.join(), contains('subscription.cloud_operation.timed_out'));
      response.complete({
        'challenge_id': '11111111-1111-4111-8111-111111111111',
        'message': challenge(request!, {}),
      });
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(proofs, 0);
      expect(logs.join(), isNot(contains('subscription.cloud_operation.ok')));
    },
  );
}
