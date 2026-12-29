// SPDX-License-Identifier: MIT
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_messenger_provider.dart';
import 'package:unboundchat/features/hermes/hermes_send_provider.dart';
import '../../../helpers/hermes_send_fixture.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/hermes/hermes_media.dart';
import 'package:unboundchat/services/hermes/hermes_relay_client.dart';
import 'package:unboundchat/services/hermes/hermes_relay_media.dart';
import 'package:unboundchat/services/hermes/hermes_relay_protocol.dart';

const _gateway = 'gw-a3-synthetic-media-host';
const _id = '11111111-1111-4111-8111-111111111111';
final _hash = sha256.convert([1, 2, 3]).toString();
HermesRelayMediaUploadIntent _intent() =>
    HermesRelayMediaUploadIntent.fromJson({
      'accountGeneration': _id,
      'gatewayGeneration': _id,
      'deviceId': _id,
      'deviceGeneration': _id,
      'channelId': _id,
      'clientMessageId': _id,
      'direction': 'app_to_hermes',
      'mediaKind': 'document',
      'mime': 'text/plain',
      'filename': 'Čaj.txt',
      'size': 3,
      'declaredSha256': _hash,
    });
Map<String, Object?> _ready({HermesRelayMediaUploadIntent? intent}) => {
  'protocolVersion': 2,
  'type': 'media_action_status',
  'gatewayId': _gateway,
  'mediaActionId': _id,
  'mediaId': _id,
  'state': 'ready',
  'uploadIntent': (intent ?? _intent()).json,
  'sendIntent': null,
  'verifiedSha256': _hash,
  'acceptedResult': null,
};
HermesRelayMediaRequest _request() => HermesRelayMediaRequest(
  gatewayId: _gateway,
  deviceId: _id,
  deviceGeneration: _id,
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

Future<
  ({
    HermesForegroundSend owner,
    HermesRelayMediaRequest request,
    HermesRelayMediaUploadIntent intent,
  })
>
_reviewedUpload(_Adapter adapter) async {
  final identity = LocalDataIdentity.authenticated('synthetic-http-review');
  final db = AppDatabase.forTesting(
    NativeDatabase.memory(),
    localDataIdentity: identity,
  );
  addTearDown(db.close);
  final repository = DriftHermesMessengerRepository(db);
  final binding = await repository.bindChannel(
    gatewayId: _gateway,
    localDeviceId: hermesSendDeviceId,
    channelId: _id,
    displayName: 'Synthetic',
  );
  await adoptHermesRecipient(repository, _gateway);
  final review = HermesSendFixture();
  addTearDown(review.dispose);
  final container = ProviderContainer(
    overrides: [
      ...review.overrides,
      databaseProvider.overrideWithValue(db),
      hermesMessengerRepositoryProvider.overrideWithValue(repository),
      hermesRecoveryRepositoryProvider.overrideWithValue(repository),
    ],
  );
  addTearDown(container.dispose);
  container.read(localDataIdentityProvider.notifier).setForTesting(identity);
  final owner = await review.prepare(
    container,
    binding.conversationId,
    () => true,
  );
  expect(owner, isNotNull);
  adapter.review = review;
  final original = _request();
  final request = HermesRelayMediaRequest(
    gatewayId: _gateway,
    deviceId: hermesSendDeviceId,
    deviceGeneration: hermesSendDeviceGeneration,
    capabilityRevision: original.capabilityRevision,
    protocol: original.protocol,
  );
  final intent = HermesRelayMediaUploadIntent.fromJson({
    ..._intent().json,
    'deviceId': hermesSendDeviceId,
    'deviceGeneration': hermesSendDeviceGeneration,
  });
  return (owner: owner, request: request, intent: intent);
}

void main() {
  // Legacy fixtures have no paired gateways in the protected mode store.
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));
  HermesMediaAcknowledgement disposition() => HermesMediaAcknowledgement(
    id: 1,
    transferFence: 1,
    eventId: _id,
    sequence: 1,
    mediaId: _id,
    disposition: HermesMediaLocalDisposition.saved,
    identity: const HermesMediaRemoteIdentity(
      accountGeneration: _id,
      gatewayGeneration: _id,
      deviceId: _id,
      deviceGeneration: _id,
    ),
    asset: HermesStoredMedia(
      version: const HermesMediaAssetVersion(_id, 1),
      direction: HermesMessageDirection.inbound,
      kind: HermesMediaKind.document,
      mimeType: 'text/plain',
      displayName: 'Synthetic',
      state: HermesMediaAssetState.ready,
      size: 3,
      sha256: _hash,
      ciphertextSize: 163,
      ciphertextSha256: 'ab' * 32,
    ),
  );

  test(
    'file ACK sends exact receipt evidence and requires its exact response',
    () async {
      for (final mode in [
        'valid',
        'missing',
        'duplicate',
        'changed-media',
        'changed-disposition',
        'extra',
      ]) {
        final adapter = _Adapter((request, source) async {
          expect(request.method, 'POST');
          expect(
            request.uri.path,
            '/v1/relay/gateways/$_gateway/devices/$_id/ack',
          );
          expect(request.uri.queryParameters.containsKey('deviceId'), isFalse);
          expect(request.uri.queryParameters['capabilityRevision'], '1');
          final body = jsonDecode(
            utf8.decode(await source!.expand((chunk) => chunk).toList()),
          );
          expect(body, {
            'throughCursor': 1,
            'mediaDispositions': [disposition().toJson()],
          });
          final reply = <String, Object?>{
            'eventId': _id,
            'mediaId': _id,
            'disposition': 'saved',
          };
          if (mode == 'changed-media') {
            reply['mediaId'] = '22222222-2222-4222-8222-222222222222';
          }
          if (mode == 'changed-disposition') reply['disposition'] = 'failed';
          if (mode == 'extra') reply['consumed'] = true;
          return _json({
            'protocolVersion': 2,
            'deviceGeneration': _id,
            'throughCursor': 1,
            'mediaDispositions': [
              if (mode != 'missing') reply,
              if (mode == 'duplicate') reply,
            ],
          });
        });
        final call = _client(adapter).media.acknowledge(
          _request(),
          throughCursor: 1,
          dispositions: [disposition()],
        );
        if (mode == 'valid') {
          await call;
        } else {
          await expectLater(call, throwsA(anything));
        }
      }
    },
  );

  test(
    'media recovery retains only known error codes, never arbitrary remote text',
    () async {
      final adapter = _Adapter(
        (_, _) async => ResponseBody.fromString(
          jsonEncode({
            'error': 'device_generation_mismatch',
            'detail': 'Synthetic private text',
          }),
          409,
        ),
      );
      await expectLater(
        _client(adapter).media.acknowledge(
          _request(),
          throughCursor: 1,
          dispositions: [disposition()],
        ),
        throwsA(
          isA<HermesRelayMediaHttpFailure>().having(
            (error) => error.code,
            'bounded code',
            HermesRelayErrorCode.deviceGenerationMismatch,
          ),
        ),
      );
    },
  );

  test(
    'upload streams exact bytes and canonical headers through existing client',
    () async {
      late final ({
        HermesForegroundSend owner,
        HermesRelayMediaRequest request,
        HermesRelayMediaUploadIntent intent,
      })
      reviewed;
      final adapter = _Adapter((request, source) async {
        expect(request.method, 'POST');
        expect(request.uri.path, '/v1/relay/gateways/$_gateway/media');
        expect(
          request.headers['X-Media-Filename-Utf8'],
          base64Url.encode(utf8.encode('Čaj.txt')).replaceAll('=', ''),
        );
        expect(request.headers.containsKey('X-Media-Filename'), isFalse);
        expect(await source!.expand((chunk) => chunk).toList(), [1, 2, 3]);
        return _json(_ready(intent: reviewed.intent));
      });
      reviewed = await _reviewedUpload(adapter);
      final transport = _client(adapter).media;
      final lease = _Lease(
        Stream.fromIterable([
          [1],
          [2, 3],
        ]),
      );
      final result = await reviewed.owner.dispatch(
        () => transport.upload(
          reviewed.request,
          actionId: _id,
          intent: reviewed.intent,
          source: lease,
        ),
      );
      expect(result.state, HermesRelayMediaActionState.ready);
      expect(
        lease.closed,
        isFalse,
      ); // The session, not HTTP, owns the read lease.
      await lease.close();
    },
  );

  for (final (wireCode, expectedCode) in [
    ('stale_capability_profile', HermesRelayErrorCode.staleCapabilityProfile),
    (
      'inbound_queue_quota_exceeded',
      HermesRelayErrorCode.inboundQueueQuotaExceeded,
    ),
    ('channel_archived', HermesRelayErrorCode.channelArchived),
    ('reply_target_unavailable', HermesRelayErrorCode.replyTargetUnavailable),
    ('account_deleting', HermesRelayErrorCode.accountDeleting),
    ('account_deleted', HermesRelayErrorCode.accountDeleting),
    ('private unknown body', null),
    (
      'device_generation_mismatch',
      HermesRelayErrorCode.deviceGenerationMismatch,
    ),
  ]) {
    for (final operation in ['context', 'status', 'upload', 'send']) {
      test(
        '$operation preserves the structured $wireCode HTTP failure',
        () async {
          var requests = 0;
          final adapter = _Adapter((request, source) async {
            requests++;
            if (source != null) await source.drain<void>();
            return ResponseBody.fromString(
              jsonEncode({
                'error': wireCode,
                'detail': 'Synthetic private text',
              }),
              409,
            );
          });
          final reviewed = await _reviewedUpload(adapter);
          final transport = _client(adapter).media;
          final lease = _Lease(Stream.value([1, 2, 3]));
          addTearDown(lease.close);
          final Future<Object?> work = switch (operation) {
            'context' => transport.context(reviewed.request),
            'status' => transport.status(reviewed.request, _id),
            'upload' => reviewed.owner.dispatch(
              () => transport.upload(
                reviewed.request,
                actionId: _id,
                intent: reviewed.intent,
                source: lease,
              ),
            ),
            'send' => reviewed.owner.dispatch(
              () => transport.send(
                reviewed.request,
                HermesRelayMediaSendIntent.fromJson({
                  'type': 'send_media',
                  'channelId': _id,
                  'clientMessageId': _id,
                  'mediaActionId': _id,
                  'mediaId': _id,
                  'mediaKind': 'document',
                  'caption': '',
                }),
              ),
            ),
            _ => throw StateError('Unknown test operation'),
          };
          await expectLater(
            work,
            throwsA(
              isA<HermesRelayMediaHttpFailure>()
                  .having(
                    (error) => error.statusCode,
                    'original HTTP status',
                    409,
                  )
                  .having(
                    (error) => error.code,
                    'bounded recovery code',
                    expectedCode,
                  ),
            ),
          );
          expect(requests, 1);
        },
      );
    }
  }

  test('claimed source hash cannot hide changed streamed bytes', () async {
    late final ({
      HermesForegroundSend owner,
      HermesRelayMediaRequest request,
      HermesRelayMediaUploadIntent intent,
    })
    reviewed;
    final adapter = _Adapter((request, source) async {
      await source!.drain<void>();
      return _json(_ready(intent: reviewed.intent));
    });
    reviewed = await _reviewedUpload(adapter);
    final lease = _Lease(Stream.value([9, 9, 9]));
    await expectLater(
      reviewed.owner.dispatch(
        () => _client(adapter).media.upload(
          reviewed.request,
          actionId: _id,
          intent: reviewed.intent,
          source: lease,
        ),
      ),
      throwsA(anything),
    );
    await lease.close();
  });

  test(
    'early response retains operation until source cancellation settles',
    () async {
      final release = Completer<void>();
      final cancelStarted = Completer<void>();
      addTearDown(() {
        if (!release.isCompleted) release.complete();
      });
      final source = StreamController<List<int>>(
        onCancel: () async {
          cancelStarted.complete();
          await release.future;
        },
      );
      late final ({
        HermesForegroundSend owner,
        HermesRelayMediaRequest request,
        HermesRelayMediaUploadIntent intent,
      })
      reviewed;
      final adapter = _Adapter((request, stream) async {
        final gotChunk = Completer<void>();
        stream!.listen((_) {
          if (!gotChunk.isCompleted) gotChunk.complete();
        });
        source.add([1]);
        await gotChunk.future;
        return _json(_ready(intent: reviewed.intent));
      });
      reviewed = await _reviewedUpload(adapter);
      var completed = false;
      final work = reviewed.owner
          .dispatch(
            () => _client(adapter).media.upload(
              reviewed.request,
              actionId: _id,
              intent: reviewed.intent,
              source: _Lease(source.stream),
            ),
          )
          .then<void>(
            (_) {
              completed = true;
            },
            onError: (Object error) {
              completed = true;
            },
          );
      await cancelStarted.future;
      expect(completed, isFalse);
      release.complete();
      await work;
      expect(completed, isTrue);
      await source.close();
    },
  );

  test('status GET has no body and checks exact action identity', () async {
    final adapter = _Adapter((request, source) async {
      expect(request.method, 'GET');
      expect(request.data, isNull);
      expect(source, isNull);
      expect(request.uri.queryParameters['deviceGeneration'], _id);
      return _json({
        ..._ready(),
        'mediaActionId': '22222222-2222-4222-8222-222222222222',
      });
    });
    await expectLater(
      _client(adapter).media.status(_request(), _id),
      throwsA(anything),
    );
  });

  test(
    'cancel DELETE sends the action ID and exact bodyless v2 query',
    () async {
      final adapter = _Adapter((request, source) async {
        expect(request.method, 'DELETE');
        expect(
          request.uri.path,
          '/v1/relay/gateways/$_gateway/media-actions/$_id',
        );
        expect(request.data, isNull);
        expect(source, isNull);
        expect(request.uri.queryParameters, _request().query());
        expect(request.headers['Authorization'], 'Bearer synthetic-token');
        return ResponseBody.fromString('', 204);
      });
      expect(await _client(adapter).media.cancel(_request(), _id), isTrue);
    },
  );

  test('a 422 refusal keeps only a known relay reason code', () async {
    Future<HermesRelayMediaHttpFailure> refuse(String body) async {
      final adapter = _Adapter(
        (request, source) async => ResponseBody.fromString(
          body,
          422,
          headers: {
            'content-type': ['application/json'],
          },
        ),
      );
      try {
        await _client(adapter).media.cancel(_request(), _id);
      } on HermesRelayMediaHttpFailure catch (failure) {
        return failure;
      }
      fail('cancel did not refuse');
    }

    final known = await refuse('{"error":"invalid_media_action_id"}');
    expect(known.statusCode, 422);
    expect(known.refusalReason, 'invalid_media_action_id');
    final arbitrary = await refuse('{"error":"user text /home/secret"}');
    expect(arbitrary.refusalReason, isNull);
    final malformed = await refuse('not json');
    expect(malformed.refusalReason, isNull);
  });

  for (final preference in <bool?>[false, true, null]) {
    test('send_media carries the naming switch: $preference', () async {
      final requests = <RequestOptions>[];
      final adapter = _Adapter((request, source) async {
        requests.add(request);
        if (source != null) await source.drain<void>();
        return _json(
          request.method == 'POST' && request.uri.path.endsWith('/actions')
              ? {
                  'protocolVersion': 2,
                  'type': 'message_accepted',
                  'gatewayId': _gateway,
                  'channelId': _id,
                  'messageId': _id,
                  'bufferId': _id,
                  'eventId': _id,
                  'sequence': 1,
                }
              : _ready(),
        );
      });
      final reviewed = await _reviewedUpload(adapter);
      final asked = Completer<bool>();
      final media = HermesRelayClient(
        baseUri: Uri.parse('https://relay.example.test'),
        dio: Dio()..httpClientAdapter = adapter,
        auth: _Auth(),
        chatNamingEnabled: preference == null ? null : () => asked.future,
      ).media;
      // Only the send_media action may carry the header.
      await media.status(reviewed.request, _id);
      final sending = reviewed.owner.dispatch(
        () => media.send(
          reviewed.request,
          HermesRelayMediaSendIntent.fromJson({
            'type': 'send_media',
            'channelId': _id,
            'clientMessageId': _id,
            'mediaActionId': _id,
            'mediaId': _id,
            'mediaKind': 'document',
            'caption': '',
          }),
        ),
      );
      // The request waits for the switch, as the text send does; without a
      // switch the same pause is enough for the request to leave.
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(requests, hasLength(preference == null ? 2 : 1));
      if (preference != null) asked.complete(preference);
      await sending;
      expect(requests, hasLength(2));
      expect(
        requests.first.headers.keys,
        isNot(contains('X-Unbound-Chat-Naming-Enabled')),
      );
      expect(
        requests.last.headers['X-Unbound-Chat-Naming-Enabled'],
        preference == null ? isNull : '$preference',
      );
      expect(requests.last.headers['Content-Type'], 'application/json');
    });
  }

  test(
    'a changed owner during bearer refresh blocks upload and send before HTTP',
    () async {
      for (final upload in [false, true]) {
        final release = Completer<bool>();
        var requests = 0;
        var checked = false;
        final adapter = _Adapter((_, _) async {
          requests++;
          return _json(_ready());
        });
        final client = HermesRelayClient(
          baseUri: Uri.parse('https://relay.example.test'),
          dio: Dio()..httpClientAdapter = adapter,
          auth: _HeldAuth(release.future),
        );
        Future<void> reject() async {
          checked = true;
          throw StateError('Synthetic lost owner');
        }

        final Future<Object?> work = upload
            ? client.media.upload(
                _request(),
                actionId: _id,
                intent: _intent(),
                source: _Lease(Stream.value([1, 2, 3])),
                beforeDispatch: reject,
              )
            : client.media.send(
                _request(),
                HermesRelayMediaSendIntent.fromJson({
                  'type': 'send_media',
                  'channelId': _id,
                  'clientMessageId': _id,
                  'mediaActionId': _id,
                  'mediaId': _id,
                  'mediaKind': 'document',
                  'caption': '',
                }),
                beforeDispatch: reject,
              );
        final result = expectLater(work, throwsStateError);
        release.complete(true);
        await result;
        expect(checked, isTrue);
        expect(requests, 0);
      }
    },
  );

  test(
    'context binds exact requested revision before it can be used',
    () async {
      final adapter = _Adapter((request, source) async {
        expect(request.uri.queryParameters.containsKey('deviceId'), isFalse);
        return _json({
          'protocolVersion': 2,
          'type': 'media_context',
          'gatewayId': _gateway,
          'accountGeneration': _id,
          'gatewayGeneration': _id,
          'deviceId': _id,
          'deviceGeneration': _id,
          'capabilityRevision': 2,
        });
      });
      await expectLater(
        _client(adapter).media.context(_request()),
        throwsA(anything),
      );
    },
  );

  test(
    'scoped incoming join leaves other recipient and same-gateway upload/control alive',
    () async {
      final release = Completer<void>();
      final cancelStarted = Completer<void>();
      final targetListening = Completer<void>();
      final otherListening = Completer<void>();
      final controlEntered = Completer<void>();
      final uploadEntered = Completer<void>();
      final controlRelease = Completer<void>();
      final uploadRelease = Completer<void>();
      var nativeCloses = 0;
      final target = StreamController<Uint8List>(
        onListen: targetListening.complete,
        onCancel: () async {
          nativeCloses++;
          cancelStarted.complete();
          await release.future;
        },
      );
      final other = StreamController<Uint8List>(
        onListen: otherListening.complete,
      );
      addTearDown(() async {
        if (!release.isCompleted) release.complete();
        if (!controlRelease.isCompleted) controlRelease.complete();
        if (!uploadRelease.isCompleted) uploadRelease.complete();
        await target.close();
        await other.close();
      });
      const otherGateway = 'gw-synthetic-other-recipient';
      late RequestOptions controlRequest;
      late RequestOptions uploadRequest;
      late RequestOptions otherRequest;
      late final ({
        HermesForegroundSend owner,
        HermesRelayMediaRequest request,
        HermesRelayMediaUploadIntent intent,
      })
      reviewed;
      final adapter = _Adapter((request, body) async {
        if (request.method == 'POST' && request.uri.path.endsWith('/media')) {
          uploadRequest = request;
          await body!.drain<void>();
          uploadEntered.complete();
          await uploadRelease.future;
          return _json(_ready(intent: reviewed.intent));
        }
        if (request.uri.path.endsWith('/media-context')) {
          controlRequest = request;
          controlEntered.complete();
          await controlRelease.future;
          return _json({
            'protocolVersion': 2,
            'type': 'media_context',
            'gatewayId': _gateway,
            'accountGeneration': _id,
            'gatewayGeneration': _id,
            'deviceId': reviewed.request.deviceId,
            'deviceGeneration': reviewed.request.deviceGeneration,
            'capabilityRevision': 1,
          });
        }
        expect(request.method, 'GET');
        if (request.uri.path.contains(otherGateway)) {
          otherRequest = request;
          return ResponseBody(other.stream, 200);
        }
        return ResponseBody(target.stream, 200);
      });
      reviewed = await _reviewedUpload(adapter);
      final transport = _client(adapter).media;
      final settlement = transport as HermesRelayMediaResponseSettlement;
      final otherTuple = HermesRelayMediaRequest(
        gatewayId: otherGateway,
        deviceId: _id,
        deviceGeneration: _id,
        capabilityRevision: 1,
        protocol: reviewed.request.protocol,
      );
      final targeted = transport.download(
        reviewed.request,
        mediaId: _id,
        eventId: _id,
        consume: (bytes) async {
          await bytes.drain<void>();
        },
      );
      final targetRefused = expectLater(targeted, throwsA(anything));
      final otherRead = transport.download(
        otherTuple,
        mediaId: _id,
        eventId: _id,
        consume: (bytes) async {
          expect(await bytes.expand((chunk) => chunk).toList(), [1, 2, 3]);
        },
      );
      final control = transport.context(reviewed.request);
      final upload = reviewed.owner.dispatch(
        () => transport.upload(
          reviewed.request,
          actionId: _id,
          intent: reviewed.intent,
          source: _Lease(Stream.value([1, 2, 3])),
        ),
      );
      await Future.wait([
        targetListening.future,
        otherListening.future,
        controlEntered.future,
        uploadEntered.future,
      ]).timeout(const Duration(seconds: 2));
      var joined = false;
      final joining = settlement
          .joinIncomingResponses(gatewayId: _gateway)
          .then((_) {
            joined = true;
          });
      await cancelStarted.future.timeout(const Duration(seconds: 2));
      expect(joined, isFalse);
      expect(nativeCloses, 1);
      expect(otherRequest.cancelToken!.isCancelled, isFalse);
      expect(controlRequest.cancelToken!.isCancelled, isFalse);
      expect(uploadRequest.cancelToken!.isCancelled, isFalse);
      release.complete();
      await joining;
      await targetRefused;
      expect(joined, isTrue);
      expect(nativeCloses, 1);
      other.add(Uint8List.fromList([1, 2, 3]));
      await other.close();
      controlRelease.complete();
      uploadRelease.complete();
      await otherRead;
      final context = await control;
      expect(context.gatewayGeneration, _id);
      expect((await upload).state, HermesRelayMediaActionState.ready);
    },
  );

  test(
    'unknown scoped raw close retains exact debt and never admits another target read',
    () async {
      final failure = StateError('Synthetic native incoming close unknown');
      var nativeCloses = 0;
      var requests = 0;
      final source = StreamController<Uint8List>(
        onCancel: () async {
          nativeCloses++;
          throw failure;
        },
      );
      final adapter = _Adapter((request, body) async {
        requests++;
        return ResponseBody(source.stream, 200);
      });
      final transport = _client(adapter).media;
      await expectLater(
        transport.download(
          _request(),
          mediaId: _id,
          eventId: _id,
          consume: (_) async {
            throw const FormatException('Synthetic consumer failed');
          },
        ),
        throwsA(same(failure)),
      );
      final settlement = transport as HermesRelayMediaResponseSettlement;
      for (var retry = 0; retry < 2; retry++) {
        await expectLater(
          settlement.joinIncomingResponses(gatewayId: _gateway),
          throwsA(same(failure)),
        );
      }
      await expectLater(
        transport.download(
          _request(),
          mediaId: _id,
          eventId: _id,
          consume: (_) async => fail('unknown owner admitted new bytes'),
        ),
        throwsStateError,
      );
      expect(nativeCloses, 1);
      expect(requests, 1);
      await source.close();
    },
  );

  test(
    'download gives verified writer a stream and rejects non-200 success',
    () async {
      final adapter = _Adapter((request, source) async {
        expect(request.uri.queryParameters['eventId'], _id);
        expect(request.headers.containsKey('Range'), isFalse);
        return ResponseBody(Stream.value(Uint8List.fromList([1, 2, 3])), 200);
      });
      final bytes = <int>[];
      await _client(adapter).media.download(
        _request(),
        mediaId: _id,
        eventId: _id,
        consume: (stream) async {
          await for (final chunk in stream) {
            bytes.addAll(chunk);
          }
        },
      );
      expect(bytes, [1, 2, 3]);
      final partial = _Adapter(
        (_, _) async => ResponseBody.fromString('', 206),
      );
      await expectLater(
        _client(partial).media.download(
          _request(),
          mediaId: _id,
          eventId: _id,
          consume: (_) async => fail('partial response must not reach storage'),
        ),
        throwsA(anything),
      );
    },
  );
}

HermesRelayClient _client(_Adapter adapter) => HermesRelayClient(
  baseUri: Uri.parse('https://relay.example.test'),
  dio: Dio()..httpClientAdapter = adapter,
  auth: _Auth(),
);
ResponseBody _json(Map<String, Object?> value) =>
    ResponseBody.fromString(jsonEncode(value), 200);

final class _Adapter implements HttpClientAdapter {
  _Adapter(this.respond);
  HermesSendFixture? review;
  final Future<ResponseBody> Function(RequestOptions, Stream<Uint8List>?)
  respond;
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    expect(
      options.headers.keys.map((k) => k.toLowerCase()),
      isNot(contains('x-unbound-transfer-binding')),
    );
    return respond(options, requestStream);
  }

  @override
  void close({bool force = false}) {}
}

final class _Auth implements HermesRelayAuthSession {
  @override
  String? currentAccessToken() => 'synthetic-token';
  @override
  Future<bool> ensureValidToken() async => true;
  @override
  void verifyIdentity() {}
}

final class _Lease implements HermesMediaReadLease {
  _Lease(this.plaintext);
  bool closed = false;
  @override
  final Stream<List<int>> plaintext;
  @override
  HermesMediaAssetVersion get version => const HermesMediaAssetVersion(_id, 1);
  @override
  int get size => 3;
  @override
  String get sha256 => _hash;
  @override
  void requestCancel() {}
  @override
  Future<void> get settled async {}
  @override
  Future<void> close() async {
    closed = true;
  }
}

final class _HeldAuth implements HermesRelayAuthSession {
  _HeldAuth(this.ready);
  final Future<bool> ready;
  @override
  String? currentAccessToken() => 'synthetic-token';
  @override
  Future<bool> ensureValidToken() => ready;
  @override
  void verifyIdentity() {}
}
