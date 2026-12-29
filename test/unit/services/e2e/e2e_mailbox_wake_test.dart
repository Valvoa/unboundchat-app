// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/services.dart';
import 'package:flutter/foundation.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/e2e/device_key_headless.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/hermes/hermes_android_fcm.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_gateway_store.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_mailbox.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

const _channel = MethodChannel('com.marko.unboundchat/hermes_e2e_preview');
const _uuid = '11111111-1111-4111-8111-111111111111';
const _content = 'PRIVATE_DECRYPTED_ANSWER';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late List<String> logs;
  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    final root = await Directory.systemTemp.createTemp('preview-headless-');
    final previousPaths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _PreviewDirectories(root.path);
    AppDirectories.clearCache();
    addTearDown(() async {
      AppDirectories.clearCache();
      debugDefaultTargetPlatformOverride = null;
      PathProviderPlatform.instance = previousPaths;
      await root.delete(recursive: true);
    });
    await File('${root.path}/hermes_preview_veto').writeAsString('on\nnone\n');
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
  });
  tearDown(() {
    AppLogger.instance.clearSessionSink();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, null);
  });

  for (final fault in [
    'none',
    'bad_signature',
    'timeout',
    'empty',
    'close',
    'handoff',
    'wrong_owner',
    'diagnostics',
    'device_choice_at_handoff',
    'cutover_at_handoff',
    'recovery_cutover_at_handoff',
  ]) {
    test(
      fault == 'recovery_cutover_at_handoff'
          ? 'closed recovery hands off an empty recovered list'
          : 'FCM mailbox wake headless fetch and local notification: $fault',
      () async {
        final f = await _fixture();
        // These are the exact FCM string data fields parsed by HermesE2eWake.
        final payload = {
          'v': '1',
          'binding': 'gw-vector',
          'device': f.device,
          'epoch': '1',
          'cursor': '1',
        };
        final localSignalId =
            'e2e:${payload['device']}:${payload['epoch']}:${payload['cursor']}';
        if (fault == 'bad_signature') f.envelope['signature'] = '00' * 64;
        final marker = File(
          '${(await AppDirectories.getAppDataDirectory()).path}/hermes_preview_veto',
        );
        final mailbox = _WakeMailbox(
          f.envelope,
          fault,
          beforeClose: () async {
            if (fault == 'device_choice_at_handoff') {
              await marker.writeAsString('off\nnone\n');
            } else if (fault.endsWith('cutover_at_handoff')) {
              await marker.writeAsString('on\nterminal\n');
            }
          },
        );
        final logDirectory = Directory('build/e2e-push-wake-logs')
          ..createSync(recursive: true);
        final logFile = File(
          '${logDirectory.createTempSync('preview-').path}/exported.log',
        );
        if (fault == 'diagnostics') {
          logFile.parent.deleteSync(recursive: true);
          File(logFile.parent.path).writeAsStringSync('blocked directory');
        }
        final logger = AppLogger.forTesting(
          logFile: logFile,
          initialized: false,
        )..installSessionSink(logs.add);
        String? exportedBeforeComplete;
        Map<Object?, Object?>? notification;
        Map<Object?, Object?>? completed;
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(_channel, (call) async {
              if (call.method == 'job') {
                return {
                  'account': fault == 'wrong_owner' ? 'other-owner' : null,
                  'gatewayId': payload['binding'],
                  'device': payload['device'],
                  'epoch': int.parse(payload['epoch']!),
                  'cursor': int.parse(payload['cursor']!),
                  'channelId': 'e2e',
                  'eventId': localSignalId,
                  if (fault == 'recovery_cutover_at_handoff') 'recover': true,
                };
              }
              expect(call.method, 'complete');
              exportedBeforeComplete = await logFile.exists()
                  ? await logFile.readAsString()
                  : null;
              if (fault == 'handoff') {
                throw PlatformException(code: 'PRIVATE_CHANNEL_ERROR');
              }
              final reply = call.arguments as Map<Object?, Object?>;
              completed = reply;
              if (fault == 'none' || fault.endsWith('_at_handoff')) {
                final shared = Directory('build/hermes-preview-handoff');
                await shared.create(recursive: true);
                await File(
                  '${shared.path}/$fault.json',
                ).writeAsString(jsonEncode(reply));
              }
              if (reply['outcome'] == 'shown') {
                notification = reply['preview'] as Map<Object?, Object?>;
              }
              return null;
            });
        final before = await const FlutterSecureStorage().readAll();
        await runHermesE2ePreview(
          logger: logger,
          connect:
              ({
                required url,
                required binding,
                required endpoint,
                required sign,
                required epoch,
                required routing,
                pairId,
                now,
              }) async {
                expect(binding, payload['binding']);
                expect(endpoint, payload['device']);
                expect(epoch, 1);
                return mailbox;
              },
        );
        if (fault == 'diagnostics') {
          expect(exportedBeforeComplete, isNull);
          expect(logs.join(), contains('operation=diagnostics'));
        } else {
          expect(exportedBeforeComplete, contains('api.e2e_wake.started'));
          expect(exportedBeforeComplete, isNot(contains(_content)));
          final exported = await logFile.readAsString();
          expect(exported, isNot(contains(_content)));
          expect(exported, isNot(contains('Private local title')));
          expect(exported, isNot(contains('PRIVATE_CHANNEL_ERROR')));
          if (fault == 'handoff') {
            expect(exported, contains('operation=notification_handoff'));
          }
        }
        if (fault.endsWith('_at_handoff')) {
          expect(mailbox.sent.single['type'], 'fetch');
          expect(completed, {
            'outcome': 'http_204',
            'preview': fault == 'recovery_cutover_at_handoff'
                ? {'recovered': <Object>[]}
                : null,
          });
          expect(notification, isNull, reason: 'fresh read at complete');
          return;
        }
        if (fault == 'none' || fault == 'close' || fault == 'diagnostics') {
          expect(notification?['text'], _content);
          expect(notification?['title'], 'Private local title');
          expect(mailbox.sent.single['type'], 'fetch');
          expect(logs.join(), contains('api.e2e_wake_fetched.ok'));
          // Confirm the real bridge drains the native publication receipt. The
          // headless handoff alone must never claim a displayed notification.
          final bridge = HermesAndroidFcmBridge(platform: _OutcomePlatform());
          await bridge.drainPreviewOutcomes();
          await bridge.dispose();
          expect(logs.join(), contains('api.hermes_preview_outcome.ok'));
        } else {
          expect(notification, isNull);
          expect(
            logs.join(),
            contains(
              fault == 'timeout'
                  ? 'api.e2e_wake.timed_out'
                  : fault == 'empty'
                  ? 'api.e2e_wake.degraded'
                  : 'api.e2e_wake.failed',
            ),
          );
        }
        if (fault == 'close') expect(logs.join(), contains('operation=close'));
        if (fault != 'none') {
          expect(logs.join(), contains('errorCode=e2e_wake_failed'));
        }
        expect(logs.join(), isNot(contains(_content)));
        expect(logs.join(), isNot(contains('Private local title')));
        expect(logs.join(), isNot(contains('PRIVATE_CHANNEL_ERROR')));
        expect(
          await const FlutterSecureStorage().readAll(),
          before,
          reason: 'Headless never advances durable state or creates keys',
        );
      },
    );
  }

  test(
    'native FCM path parses section 18 and schedules the same headless entrypoint',
    () {
      String source(String path) =>
          File('android/app/src/$path').readAsStringSync();
      final receive = source(
        'play/kotlin/com/marko/unboundchat/hermes/HermesFirebaseMessagingService.kt',
      );
      expect(receive, contains('HermesE2eWake.parse(message.data)'));
      expect(receive, contains('HermesPreviewScheduler.received(this, local'));
      final parser = source(
        'main/kotlin/com/marko/unboundchat/hermes/HermesE2eWake.kt',
      );
      expect(
        parser,
        contains('setOf("v", "binding", "device", "epoch", "cursor")'),
      );
      final worker = source(
        'main/kotlin/com/marko/unboundchat/hermes/HermesPreviewWorker.kt',
      );
      expect(worker, contains('runner.runE2e'));
      final engine = source(
        'main/kotlin/com/marko/unboundchat/hermes/HermesE2ePreviewEngine.kt',
      );
      expect(engine, contains('"hermesE2ePreviewMain"'));
      expect(
        engine,
        contains('put("device", it.device); put("epoch", it.epoch)'),
      );
    },
  );
}

Future<({String device, Map<String, dynamic> envelope})> _fixture() async {
  final v = protocolMap(
    jsonDecode(File('test/fixtures/protocol/e2e-v1.json').readAsStringSync()),
  );
  final list = protocolMap(v['list']), device = list['body']['devices'][0];
  SecureProtocolStore store(ProtocolRecord record) => SecureProtocolStore(
    identity: const LocalDataIdentity.guest(),
    binding: 'gw-vector',
    record: record,
    requireCurrent: () {},
  );
  await store(ProtocolRecord.authority).transaction(
    (s) async => s.addAll({
      'signing': base64Encode(unhex(v['keys']['devices'][0]['sign_seed'])),
      'encryption': base64Encode(unhex(v['keys']['devices'][0]['enc_seed'])),
      'endpoint': device['id'],
      'keyId': device['key_id'],
      'admin': device['admin'],
    }),
  );
  await store(ProtocolRecord.state).transaction(
    (s) => pinDeviceList(s, list, list['body']['owner_key'] as String),
  );
  await HermesE2eGatewayStore(
    identity: const LocalDataIdentity.guest(),
    requireCurrent: () {},
  ).paired(
    store(ProtocolRecord.state),
    url: 'wss://relay.example.com/e2e/v1',
    routing: 'hosted',
  );
  final pair = await Ed25519().newKeyPairFromSeed(
    unhex(v['keys']['connector_sign_seed']),
  );
  final envelope = await buildEnvelope(
    {
      'v': 1,
      'mode': 'e2e_v1',
      'binding': 'gw-vector',
      'epoch': 1,
      'sender': list['body']['connector']['id'],
      'seq': 1,
      'id': 'aa' * 16,
      'time': 1,
      'notify_class': 'answer',
      'bucket': 32768,
      'nonce': 'bb' * 12,
      'recipients': [
        for (final d in list['body']['devices'])
          {'id': d['id'], 'key_id': d['key_id']},
      ],
    },
    {
      'kind': 'app_v3',
      'operation': 'event',
      'request_id': 'cc' * 16,
      'scope': null,
      'preview': null,
      'body': {
        'eventId': _uuid,
        'sequence': 1,
        'createdAt': 1,
        'type': 'message_created',
        'gatewayId': 'gw-vector',
        'channelId': _uuid,
        'conversationId': _uuid,
        'messageId': 'message',
        'direction': 'hermes_to_app',
        'content': _content,
        'metadata': {
          'version': 2,
          'contentKind': 'text',
          'textFormat': 'plain',
        },
        'conversation': {
          'channelId': _uuid,
          'conversationId': _uuid,
          'gatewayId': 'gw-vector',
          'threadId': _uuid,
          'legacyChannelId': null,
          'parentConversationId': null,
          'title': 'Private local title',
          'origin': 'user',
          'jobId': null,
          'lifecycle': 'active',
          'createdAt': 1,
          'updatedAt': 1,
          'revision': 1,
        },
      },
    },
    list,
    (b) => Ed25519().sign(b, keyPair: pair),
  );
  pair.destroy();
  return (device: device['id'] as String, envelope: envelope);
}

final class _WakeMailbox implements HermesMailboxSession {
  _WakeMailbox(this.envelope, this.fault, {required this.beforeClose});
  final Future<void> Function() beforeClose;
  final Map<String, dynamic> envelope;
  final String fault;
  final sent = <Map<String, dynamic>>[];
  @override
  void send(Map<String, dynamic> frame) => sent.add(frame);
  @override
  Future<Map<String, dynamic>> next() async {
    if (fault == 'timeout') throw TimeoutException('PRIVATE_CHANNEL_ERROR');
    return {
      'type': 'batch',
      'envelopes': fault == 'empty' ? <Object?>[] : [envelope],
      'more': false,
    };
  }

  @override
  Future<void> close() async {
    await beforeClose();
    if (fault == 'close') throw StateError('PRIVATE_CHANNEL_ERROR');
  }

  @override
  Future<void> publish(List<int> envelope) async =>
      throw StateError('headless_no_publish');
  @override
  Future<List<int>?> blob(
    String method,
    String file,
    int index, {
    List<int>? sealed,
  }) async => throw StateError('headless_no_media');
}

final class _OutcomePlatform implements HermesAndroidFcmPlatform {
  @override
  Stream<Object?> get events => const Stream.empty();
  @override
  Future<Object?> invokeMethod(String method, [Object? arguments]) async =>
      method == 'drainPreviewOutcomes'
      ? [
          {'outcome': 'shown', 'timestampMs': 1},
        ]
      : <Object?>[];
  @override
  Future<void> dispose() async {}
}

class _PreviewDirectories extends PathProviderPlatform {
  _PreviewDirectories(this.path);

  final String path;

  @override
  Future<String?> getApplicationSupportPath() async => path;

  @override
  Future<String?> getApplicationDocumentsPath() async => path;
}
