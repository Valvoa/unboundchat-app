// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:drift/native.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:test/test.dart' as checks;
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_media.dart';
import 'package:unboundchat/features/hermes/hermes_transient_status.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/e2e/agent_profile.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_gateway_store.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_gateway.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_mailbox.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_runtime.dart';
import 'package:unboundchat/services/storage/secure_storage_read_cache.dart';
import 'package:unboundchat/services/hermes/hermes_agent_credentials_client.dart';

import 'package:flutter_test/flutter_test.dart' show isNot, contains;

const mailboxRoot = '11111111-1111-4111-8111-111111111111';
const mailboxGeneration = '22222222-2222-4222-8222-222222222222';
const mailboxScope = <String, dynamic>{
  'deviceId': mailboxRoot,
  'deviceGeneration': mailboxGeneration,
  'capabilityRevision': 1,
};

Map<String, dynamic> mailboxDescriptor(String conversation) => {
  'gatewayId': 'gw-vector',
  'channelId': mailboxRoot,
  'conversationId': conversation,
  'threadId': conversation == mailboxRoot ? null : conversation,
  'legacyChannelId': conversation == mailboxRoot ? mailboxRoot : null,
  'parentConversationId': null,
  'title': 'Agent chat',
  'origin': conversation == mailboxRoot ? 'legacy' : 'user',
  'jobId': null,
  'lifecycle': 'active',
  'createdAt': 1,
  'updatedAt': 1,
  'revision': 1,
};

class RuntimeTestMailbox implements HermesMailboxSession {
  String crashDiscardResult = 'unknown';
  RuntimeTestMailbox(this.connector, {this.binding = 'gw-vector'});
  final String binding;
  ProtocolClient connector;
  Object? heldFetchFailure;
  bool failClose = false;
  bool requireEraseBeforePublish = false;
  String? fetchErrorCode;
  String? eraseErrorCode;
  int erasedThrough = 0;
  int? firstRequestErasedThrough;
  final mailboxOperations = <String>[];
  bool removed = false;
  // Faults act at the untrusted mailbox boundary, after endpoint sealing.
  List<Map<String, dynamic>>? nextBatch, repeatBatch;
  Duration batchDelay = Duration.zero;
  List<Map<String, dynamic>> offeredLists = [];
  bool withhold = false;
  Future<List<int>?> Function(String, int)? fetchBlob;

  /// Runs before every piece request; a test throws here to refuse one.
  void Function(String method, int index)? beforeBlob;
  final _uploadRequests = <String, Map<String, dynamic>>{};
  final _uploadedChunks = <String, Map<int, List<int>>>{};
  bool publicationReceipts = false;
  final publicationErrors = <String, String>{};

  /// The frame a relay sends in place of the bare publication error.
  Map<String, dynamic> Function(String id, String hash)? namedRefusal;

  /// Frame types a test lets this relay take without modelling their answer.
  final unansweredFrames = <String>{};
  final publicationAttempts = <String>[];
  final publishedWires = <List<int>>[];
  final envelopes = <Map<String, dynamic>>[];
  final frames = <Map<String, dynamic>>[];
  final published = <String, String>{};
  bool? profileSupported;
  String profileErrorCode = 'unsupported_operation';
  int profileGets = 0;
  final profileScopes = <Object?>[];
  final acceptedExtensions = <String>[];
  final profileBody = const AgentProfile(
    engine: AgentEngineKind.openclaw,
    displayName: 'PRIVATE-PROFILE-LABEL',
    state: AgentProfileState.ready,
    capabilities: AgentCapabilities.openclaw,
  ).toJson();
  final credentialCommands = <String>[];
  AgentCredentialsRequest? credentialsRequest;
  final keyProposals = <Map<String, dynamic>>[];
  String? sentText;
  int conversationReads = 0;
  List<Map<String, dynamic>>? conversationDescriptors;
  int liveTail = 0;
  bool backlog = false;
  int descriptorRevision = 1;
  String? descriptorTitle;
  int emptyFetches = 0;
  bool failNextFetch = false;
  Completer<void>? holdFetch, fetchEntered;
  Completer<void>? holdProtocol, protocolEntered;
  bool echoActions = true;
  Future<String> Function(String mediaId, String requestId)? nextMediaStatusId;
  Future<void> Function(Map<String, dynamic>)? beforeActionsReply;
  Future<void> Function(Map<String, dynamic>)? beforeCursorAckReply;
  Future<void> Function(String)? beforeConversationReply;
  Future<void> Function()? afterFetchBatchBuilt;
  int? requestedAfter;
  final history = <Map<String, dynamic>>[];
  final fetchAfters = <int>[];
  Duration? cycle;
  Duration statusDelay = Duration.zero, writeDelay = Duration.zero;
  bool dropCredentials = false, rawTimeout = false;
  String? dropOperation;
  String? refusalOperation;
  String refusalCode = 'stale_epoch';
  final operationRefusals = <String, String>{};

  /// Refuses the next request of an operation once, with a connector wait.
  final nextRefusals = <String, ({String code, int? retryAfterMs})>{};
  final requests = <Map<String, dynamic>>[];
  int closes = 0, readers = 0, peakReaders = 0;
  int deliveryAcks = 0;
  Future<void> _connectorTail = Future.value();
  final _phoneMail = <List<int>>[];
  Timer? _fetchTimer;

  // Before a session starts, keep the growing wire backlog in memory and
  // publish its durable receipt evidence once. Rewriting every prior wire for
  // every new envelope makes large backlog setup quadratic under host load.
  Future<void> seedReplies(
    String operation,
    Iterable<Map<String, dynamic>> bodies,
  ) async {
    checks.expect(publishedWires, checks.isEmpty);
    final outbox = <Object?>[];
    Future<void> collect() => connector.store.transaction((s) async {
      outbox.addAll(s['outbox'] as List);
      s['outbox'] = <Object?>[];
    });
    await collect();
    try {
      for (final body in bodies) {
        await reply(operation, body);
        await collect();
      }
    } finally {
      await connector.store.transaction((s) async {
        s['outbox'] = [...outbox, ...s['outbox'] as List];
      });
    }
  }

  Future<void> reply(
    String operation,
    Map<String, dynamic> body, {
    String? requestId,
    bool unsolicited = false,
  }) async {
    if (operation == 'event' &&
        !history.any((e) => e['sequence'] == body['sequence'])) {
      history.add(body);
    }
    final queuedRequestId = requestId ?? hex(randomBytes(16));
    final payload = <String, dynamic>{
      'kind': 'app_v3',
      'operation': operation,
      'request_id': queuedRequestId,
      'scope': null,
      'body': body,
      'preview': null,
    };
    var envelope = protocolMap(
      parseCanonical(await connector.queue(payload, now: 1)),
    );
    if (unsolicited) {
      final state = await connector.store.readSnapshot();
      envelope = await buildEnvelope(
        protocolMap(envelope['header']),
        {...payload, 'request_id': null},
        protocolMap(state['list']),
        connector.sign,
      );
      final wire = canonical(envelope);
      final hash = hex(await sha256(wire));
      // queue() requires a request ID. Resealing its test-only unsolicited
      // reply must also replace the durable receipt evidence before delivery;
      // otherwise an immediate or time-coalesced ACK rejects the old hash.
      await connector.store.transaction((s) async {
        final row = (s['outbox'] as List).singleWhere(
          (row) => row['id'] == envelope['header']['id'],
        );
        row['wire'] = hex(wire);
        row['hash'] = hash;
        row.remove('requestId');
        row.remove('requestHash');
        s['pendingRequests'].remove(queuedRequestId);
      });
    }
    envelopes.add(envelope);
    if (operation == 'actions_result' && liveTail > 0) {
      final count = liveTail;
      liveTail = 0;
      for (var i = 0; i < count; i++) {
        await reply('live', {
          'type': 'live',
          'event': {
            'version': 2,
            'type': 'transient_status',
            'channelId': mailboxRoot,
            'conversationId': mailboxRoot,
            'status': 'working',
            'expiresAt': DateTime.now()
                .add(const Duration(seconds: 30))
                .millisecondsSinceEpoch,
          },
        });
      }
    }
  }

  @override
  Future<void> publish(List<int> wire) async {
    checks.expect(utf8.decode(wire), isNot(contains('private-runtime-canary')));
    mailboxOperations.add('publish');
    if (requireEraseBeforePublish && erasedThrough == 0) {
      frames.add({'type': 'error', 'code': 'quota_exceeded'});
      return;
    }
    publishedWires.add(List<int>.of(wire));
    final id = protocolMap(parseCanonical(wire))['header']['id'] as String;
    final hash = hex(await sha256(wire));
    publicationAttempts.add(id);
    if (publicationErrors[id] case final code?) {
      frames.add(
        namedRefusal?.call(id, hash) ?? {'type': 'error', 'code': code},
      );
      return;
    }
    if (publicationReceipts) {
      frames.add({
        'type': 'stored',
        'id': id,
        'hash': hash,
        'expires': 9999999999999,
      });
    }
    if (published.containsKey(id)) {
      checks.expect(published[id], hash);
      return;
    }
    published[id] = hash;
    if (cycle != null) {
      _phoneMail.add(wire);
      _fetchTimer ??= Timer.periodic(cycle!, (_) {
        final batch = List<List<int>>.of(_phoneMail);
        _phoneMail.clear();
        for (final item in batch) {
          _connectorTail = _connectorTail.then((_) => _handle(item));
        }
      });
      return;
    }
    await _handle(wire);
  }

  Future<void> _handle(List<int> wire) async {
    final p = await connector.receive(wire);
    if (p == null) return;
    if (p['kind'] == 'delivery_ack') {
      deliveryAcks++;
      return;
    }
    firstRequestErasedThrough ??= erasedThrough;
    requests.add(p);
    if (nextRefusals.remove(p['operation']) case final refusal?) {
      await reply('error', {
        'code': refusal.code,
        'retry_after_ms': refusal.retryAfterMs,
      }, requestId: p['request_id'] as String);
      return;
    }
    if (p['operation'] == refusalOperation ||
        operationRefusals.containsKey(p['operation'])) {
      await reply('error', {
        'code': operationRefusals[p['operation']] ?? refusalCode,
        'retry_after_ms': null,
      }, requestId: p['request_id'] as String);
      return;
    }
    if (p['operation'] == dropOperation) return;
    final b = protocolMap(p['body']);
    switch (p['operation']) {
      case 'recovery_discard':
        await reply('recovery_discard_result', {
          'requestId': b['requestId'],
          'state': crashDiscardResult,
        }, requestId: p['request_id'] as String);
      case 'patch_conversation':
        final beforeConversation = beforeConversationReply;
        if (beforeConversation != null) {
          await beforeConversation(p['request_id'] as String);
        }
        await reply('conversation_result', {
          ...mailboxDescriptor(b['conversationId'] as String),
          'title': b['request']['title'],
          'revision': (b['request']['expectedRevision'] as int) + 1,
        }, requestId: p['request_id'] as String);
      case 'agent_profile_v1':
        profileGets++;
        profileScopes.add(p['scope']);
        if (profileSupported == true) {
          await reply(
            'agent_profile_v1_result',
            profileBody,
            requestId: p['request_id'] as String,
          );
        } else if (profileSupported == false) {
          await reply('error', {
            'code': profileErrorCode,
            'retry_after_ms': null,
          }, requestId: p['request_id'] as String);
        }
      case 'agent_credentials_v1':
        final command = b['command'] as String;
        credentialCommands.add(command);
        if (dropCredentials) return;
        if (command == 'status') await Future<void>.delayed(statusDelay);
        if (command == 'set_api_key') await Future<void>.delayed(writeDelay);
        final request = credentialsRequest;
        if (request != null) {
          await reply(
            'agent_credentials_v1_result',
            await request(b, requestId: p['request_id'] as String),
            requestId: p['request_id'] as String,
          );
          return;
        }
        await reply('agent_credentials_v1_result', switch (command) {
          'status' => {
            'command': command,
            'providers': <Object?>[],
            'default_provider': null,
            'default_model': null,
          },
          'providers' => {
            'command': command,
            'providers': [
              {
                'provider': 'openrouter',
                'auth_types': ['api_key'],
                'remote_oauth': false,
                'oauth_unavailable_code': null,
              },
            ],
          },
          _ => {'command': command, 'state': 'ok'},
        }, requestId: p['request_id'] as String);
      case 'key_proposal':
        keyProposals.add(b);
      case 'protocol':
        protocolEntered?.complete();
        await holdProtocol?.future;
        acceptedExtensions.addAll((b['accept'] as List).cast<String>());
        await reply('protocol_result', {
          'protocolVersion': 3,
          'capabilities': [
            'typed_text_actions',
            'typed_text_events',
            'history_gaps',
            'conversation_threads',
          ],
          'actions': ['send_text'],
          'eventTypes': ['message_created', 'message_edited'],
        }, requestId: p['request_id'] as String);
      case 'media_intent':
      case 'media_status':
        final action = b['mediaActionId'] as String;
        final checking = p['operation'] == 'media_status';
        if (!checking) _uploadRequests[action] = b;
        final input = _uploadRequests[action]!;
        final manifest = protocolMap(input['manifest']);
        if (checking) {
          final chunks = _uploadedChunks[manifest['file_id']]!;
          await VerifiedMedia.open(manifest, [
            for (var index = 0; index < manifest['chunks']; index++)
              chunks[index]!,
          ]);
        }
        final requestId = p['request_id'] as String;
        final mediaId = manifest['file_id'] as String;
        final overrideMediaId = nextMediaStatusId;
        nextMediaStatusId = null;
        await reply('media_result', {
          'protocolVersion': 3,
          'type': 'media_action_status',
          'gatewayId': binding,
          'mediaActionId': action,
          'mediaId': overrideMediaId == null
              ? mediaId
              : await overrideMediaId(mediaId, requestId),
          'state': checking ? 'ready' : 'in_progress',
          'uploadIntent': input['intent'],
          'sendIntent': null,
          'verifiedSha256': checking ? manifest['sha256'] : null,
          'acceptedResult': null,
        }, requestId: requestId);
      case 'actions':
        await beforeActionsReply?.call(b);
        if (b['type'] == 'answer_prompt') {
          await reply('actions_result', {
            'protocolVersion': 3,
            'type': 'prompt_answer_accepted',
            'gatewayId': binding,
            'channelId': b['channelId'],
            'conversationId': b['conversationId'],
            'answerId': b['answerId'],
            'promptMessageId': b['promptMessageId'],
            'promptId': b['promptId'],
            'optionId': b['optionId'],
            'promptVersion': b['promptVersion'],
            'state': 'submitted',
            'bufferId': mailboxRoot,
            'eventId': '33333333-3333-4333-8333-333333333333',
            'sequence': 3,
          }, requestId: p['request_id'] as String);
          return;
        }
        sentText = (b['text'] ?? b['caption']) as String;
        final conversation = b['conversationId'] as String;
        for (final seq in echoActions ? [1, 2] : <int>[]) {
          await reply('event', {
            'eventId': seq == 1 ? mailboxRoot : mailboxGeneration,
            'sequence': seq,
            'createdAt': seq,
            'type': 'message_created',
            'gatewayId': binding,
            'channelId': mailboxRoot,
            'conversationId': conversation,
            'messageId': seq == 1 ? b['clientMessageId'] : mailboxGeneration,
            'direction': seq == 1 ? 'app_to_hermes' : 'hermes_to_app',
            'content': seq == 1 ? b['text'] : 'private reply',
            'metadata': {
              'version': 1,
              'contentKind': 'text',
              'textFormat': 'plain',
            },
            'conversation': {
              ...mailboxDescriptor(conversation),
              'gatewayId': binding,
            },
          });
        }
        await reply('actions_result', {
          'protocolVersion': 3,
          'type': 'message_accepted',
          'gatewayId': binding,
          'channelId': mailboxRoot,
          'conversationId': conversation,
          'messageId': b['clientMessageId'],
          'bufferId': mailboxRoot,
          'eventId':
              requests.where((p) => p['operation'] == 'actions').length == 1
              ? mailboxRoot
              : b['clientMessageId'],
          'sequence': echoActions
              ? 1
              : requests.where((p) => p['operation'] == 'actions').length,
        }, requestId: p['request_id'] as String);
      case 'conversations':
        conversationReads++;
        await reply('conversations_result', {
          'protocolVersion': 3,
          'deviceGeneration': mailboxGeneration,
          'capabilityRevision': 1,
          'topologyRevision': 1,
          'conversations':
              conversationDescriptors ??
              [
                {
                  ...mailboxDescriptor(mailboxRoot),
                  'gatewayId': binding,
                  'revision': descriptorRevision,
                  if (descriptorTitle != null) 'title': descriptorTitle,
                },
              ],
          'nextAfter': null,
        }, requestId: p['request_id'] as String);
      case 'events':
        requestedAfter = b['query']['after'] as int;
        final events = history
            .where((e) => (e['sequence'] as int) > requestedAfter!)
            .toList();
        await reply('events_result', {
          'protocolVersion': 3,
          'deviceGeneration': mailboxGeneration,
          'kind': events.isEmpty ? 'empty' : 'events',
          'events': events,
          'nextCursor': events.isEmpty
              ? requestedAfter
              : events.last['sequence'],
        }, requestId: p['request_id'] as String);
      case 'app_ack':
        final beforeAck = beforeCursorAckReply;
        if (beforeAck != null) await beforeAck(b);
        await reply('app_ack_result', {
          'protocolVersion': 3,
          'deviceGeneration': mailboxGeneration,
          'throughCursor': b['throughCursor'],
        }, requestId: p['request_id'] as String);
      default:
        throw StateError('Unexpected app operation');
    }
  }

  @override
  void send(Map<String, dynamic> frame) {
    mailboxOperations.add(frame['type'] as String);
    if (frame['type'] == 'erase') {
      if (eraseErrorCode != null) {
        frames.add({'type': 'error', 'code': eraseErrorCode});
      } else {
        erasedThrough = frame['through'] as int;
        frames.add({'type': 'erased'});
      }
    } else if (frame['type'] == 'blob_reserve') {
      _uploadedChunks.putIfAbsent(frame['file_id'] as String, () => {});
      frames.add({'type': 'blob_reserved'});
    } else if (frame['type'] == 'lists') {
      frames.add({'type': 'list_batch', 'lists': offeredLists, 'more': false});
    } else if (frame['type'] == 'fetch') {
      fetchAfters.add(frame['after'] as int);
      if (fetchErrorCode != null) {
        frames.add({'type': 'error', 'code': fetchErrorCode});
      }
      if (failNextFetch) {
        failNextFetch = false;
        throw const FormatException('PRIVATE-WIRE-CANARY');
      }
      frames.add({
        'type': 'batch',
        'envelopes':
            nextBatch ??
            repeatBatch ??
            (withhold || emptyFetches-- > 0
                    ? <Map<String, dynamic>>[]
                    : envelopes)
                .where(
                  (e) => (e['header']['seq'] as int) > (frame['after'] as int),
                )
                .take(frame['limit'] as int)
                .toList(),
        'more':
            backlog ||
            requireEraseBeforePublish &&
                envelopes
                        .where(
                          (e) =>
                              (e['header']['seq'] as int) >
                              (frame['after'] as int),
                        )
                        .length >
                    (frame['limit'] as int),
      });
      nextBatch = null;
    } else if (!unansweredFrames.contains(frame['type'])) {
      throw StateError('Unexpected transport operation');
    }
  }

  @override
  Future<Map<String, dynamic>> next() async {
    if (removed) throw const WebSocketException('mailbox_deleted', 410);
    readers++;
    if (readers > peakReaders) peakReaders = readers;
    try {
      if (rawTimeout) throw TimeoutException('raw frame');
      final held = holdFetch;
      if (held != null) {
        fetchEntered!.complete();
        await held.future;
        holdFetch = null;
        final failure = heldFetchFailure;
        if (failure != null) throw failure;
      }
      if (frames.first['type'] == 'batch' && fetchAfters.length > 1) {
        await Future<void>.delayed(batchDelay);
      }
      final frame = frames.removeAt(0);
      final afterBatch = afterFetchBatchBuilt;
      if (frame['type'] == 'batch' && afterBatch != null) {
        await afterBatch();
      }
      return frame;
    } finally {
      readers--;
    }
  }

  @override
  Future<List<int>?> blob(
    String method,
    String file,
    int index, {
    List<int>? sealed,
  }) async {
    beforeBlob?.call(method, index);
    if (method == 'GET' && fetchBlob != null) return fetchBlob!(file, index);
    if (method == 'PUT' &&
        sealed != null &&
        _uploadedChunks.containsKey(file)) {
      _uploadedChunks[file]![index] = List.of(sealed);
      return null;
    }
    throw StateError('No media in this test');
  }

  @override
  Future<void> close() async {
    if (failClose) throw StateError('close_failure');
    closes++;
    if (publicationReceipts) frames.clear();
    _fetchTimer?.cancel();
    if (holdFetch?.isCompleted == false) holdFetch!.complete();
  }
}

const runtimeTestRoutes = <String, dynamic>{
  'gw-vector': {
    'mode': 'e2e_v1',
    'url': 'wss://mailbox.example/e2e/v1',
    'routing': 'hosted',
  },
};

// Real crypto and stores; only elapsed time and the connector pump are fake.
Future<
  ({
    HermesE2eRuntime runtime,
    RuntimeTestMailbox mailbox,
    AppDatabase db,
    int Function() connections,
  })
>
runtimeTestFixture({
  void Function()? requireOwner,
  NativeDatabase? database,
  String binding = 'gw-vector',
  bool reset = true,
  bool publicationReceipts = false,
  int deviceIndex = 0,
  void Function()? onAccepted,
  DateTime Function()? now,
  Duration Function()? outboxElapsed,
  HermesMediaVaultPort? mediaVault,
  HermesMediaVaultPort Function(DriftHermesMessengerRepository)?
  createMediaVault,
  LocalDataIdentity identity = const LocalDataIdentity.guest(),
  HermesTransientStatusSink? transientStatus,
  Duration Function()? mailboxBackoffElapsed,
  void Function(String binding, bool? reachable)? onConnectivity,
}) async {
  if (reset) {
    SecureStorageReadCache.clearAll();
    FlutterSecureStorage.setMockInitialValues({});
  }
  final fixture = protocolMap(
    jsonDecode(File('test/fixtures/protocol/e2e-v1.json').readAsStringSync()),
  );
  final list = protocolMap(fixture['list']);
  if (binding != 'gw-vector') {
    list['body']['binding'] = binding;
    final unsigned = {'body': list['body'], 'signer': list['signer']};
    final owner = await Ed25519().newKeyPairFromSeed(
      unhex(fixture['keys']['owner_seed']),
    );
    list['signature'] = hex(
      (await Ed25519().sign([
        ...domain('device-list'),
        ...canonical(unsigned),
      ], keyPair: owner)).bytes,
    );
  }

  SecureProtocolStore store(ProtocolRecord record) => SecureProtocolStore(
    identity: identity,
    binding: binding,
    record: record,
    requireCurrent: () {},
  );
  final device = list['body']['devices'][deviceIndex];
  await store(ProtocolRecord.authority).transaction((s) async {
    s.addAll({
      'signing': base64Encode(
        unhex(fixture['keys']['devices'][deviceIndex]['sign_seed']),
      ),
      'encryption': base64Encode(
        unhex(fixture['keys']['devices'][deviceIndex]['enc_seed']),
      ),
      'endpoint': device['id'],
      'keyId': device['key_id'],
      'admin': device['admin'],
    });
  });
  await store(ProtocolRecord.state).transaction(
    (s) => pinDeviceList(s, list, list['body']['owner_key'] as String),
  );
  final signing = await Ed25519().newKeyPairFromSeed(
    unhex(fixture['keys']['connector_sign_seed']),
  );
  final connector = ProtocolClient(
    store: SecureProtocolStore(
      identity: LocalDataIdentity.authenticated('fake'),
      binding: binding,
      requireCurrent: () {},
    ),
    endpoint: list['body']['connector']['id'] as String,
    recipientKey: await HpkeRecipient.fromSeed(
      unhex(fixture['keys']['connector_enc_seed']),
    ),
    sign: (b) => Ed25519().sign(b, keyPair: signing),
    validatePayload: (_, _) {},
  );
  await connector.installList(list, list['body']['owner_key'] as String);
  await HermesE2eGatewayStore(identity: identity, requireCurrent: () {}).paired(
    store(ProtocolRecord.state),
    url: 'wss://mailbox.example/e2e/v1',
    routing: 'embedded',
  );
  final mailbox = RuntimeTestMailbox(connector, binding: binding)
    ..publicationReceipts = publicationReceipts;
  await mailbox.reply('device_scope', {
    'endpoint': device['id'],
    'scope': mailboxScope,
  });
  final db = AppDatabase.forTesting(
    database ?? NativeDatabase.memory(),
    localDataIdentity: identity,
  );
  await db.customSelect('SELECT 1').get();
  var connections = 0;
  final repository = DriftHermesMessengerRepository(
    db,
    now: now,
    onLocalSendAccepted: onAccepted,
  );
  if (outboxElapsed != null) {
    repository.setOutboxElapsedForTesting(outboxElapsed);
  }
  final runtime = HermesE2eRuntime(
    identity: identity,
    mediaVault: mediaVault ?? createMediaVault?.call(repository),
    repository: repository,
    transientStatus: transientStatus,
    mailboxBackoffElapsed: mailboxBackoffElapsed,
    onConnectivity: onConnectivity,
    requireCurrent: requireOwner ?? () {},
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
          connections++;
          return mailbox;
        },
  );
  return (
    runtime: runtime,
    mailbox: mailbox,
    db: db,
    connections: () => connections,
  );
}

Map<String, dynamic> mailboxApprovalEvent(int sequence, String version) => {
  'eventId': sequence == 1
      ? mailboxRoot
      : '33333333-3333-4333-8333-333333333333',
  'sequence': sequence,
  'createdAt': sequence,
  'type': sequence == 1 ? 'message_created' : 'message_edited',
  'gatewayId': 'gw-vector',
  'channelId': mailboxRoot,
  'conversationId': mailboxRoot,
  'messageId': mailboxGeneration,
  'direction': 'hermes_to_app',
  'content': 'PRIVATE-APPROVAL-BODY',
  'conversation': mailboxDescriptor(mailboxRoot),
  'metadata': {
    'version': 2,
    'contentKind': 'prompt',
    'textFormat': 'plain',
    'prompt': {
      'version': 1,
      'body': 'PRIVATE-APPROVAL-BODY',
      'promptId': 'abcdef.12345678',
      'promptVersion': version * 64,
      'kind': 'approval',
      'options': [
        {'id': 'once', 'label': 'Allow Once', 'style': 'primary'},
        {'id': 'session', 'label': 'Allow Session'},
        {'id': 'deny', 'label': 'Deny', 'style': 'danger'},
      ],
      'state': 'open',
      'ownerEvidence': 'matching',
      'selectedOptionId': null,
    },
  },
};

Map<String, dynamic> mailboxTextEvent(
  int sequence, {
  String binding = 'gw-vector',
}) => {
  'eventId': '00000000-0000-4000-8000-${sequence.toString().padLeft(12, '0')}',
  'sequence': sequence,
  'createdAt': sequence,
  'type': 'message_created',
  'gatewayId': binding,
  'channelId': mailboxRoot,
  'conversationId': mailboxRoot,
  'messageId':
      '00000000-0000-4000-8001-${sequence.toString().padLeft(12, '0')}',
  'direction': 'hermes_to_app',
  'content': 'PRIVATE-MATRIX-$sequence',
  'metadata': {'version': 1, 'contentKind': 'text', 'textFormat': 'plain'},
  'conversation': {...mailboxDescriptor(mailboxRoot), 'gatewayId': binding},
};

Future<void> mailboxCatchUp(HermesE2eGateway actor, {int after = 0}) async {
  await actor.request('events', {
    'query': {
      'protocolVersion': 3,
      'accept':
          'typed_text_actions,typed_text_events,history_gaps,conversation_threads,interactive_prompts,private_media',
      ...mailboxScope,
      'after': after,
      'limit': 100,
    },
  });
}
