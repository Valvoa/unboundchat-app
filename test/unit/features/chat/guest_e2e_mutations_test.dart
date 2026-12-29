// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/chat/presentation/providers/conversation_list_ports.dart';
import 'package:unboundchat/features/e2e/data/e2e_runtime_provider.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_messenger_provider.dart';
import 'package:unboundchat/features/hermes/hermes_conversation_repository.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_gateway_store.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_mailbox.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_runtime.dart';
import 'package:unboundchat/services/hermes/hermes_relay_providers.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_payload.dart';

import '../../../helpers/test_app.dart';
import '../../../helpers/test_provider_overrides.dart';

const _gateway = 'gw-vector';
const _root = '11111111-1111-4111-8111-111111111111';
const _generation = '22222222-2222-4222-8222-222222222222';
const _route = {
  'mode': 'e2e_v1',
  'url': 'wss://mailbox.example/e2e/v1',
  'routing': 'embedded',
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final authenticated in [false, true]) {
    for (final encrypted in [true, false]) {
      for (final deleting in [false, true]) {
        test(
          '${authenticated ? 'signed-in' : 'guest'} '
          '${encrypted ? 'E2E' : 'legacy'} '
          '${deleting ? 'delete' : 'rename'} uses its own auth and transport',
          () async {
            FlutterSecureStorage.setMockInitialValues({});
            await initTestPreferences();
            final identity = authenticated
                ? LocalDataIdentity.authenticated('mutation-test')
                : const LocalDataIdentity.guest();
            final setup = createTestOverrides();
            final db = setup.db;
            final repo = DriftHermesMessengerRepository(db);
            // An unrelated E2E pairing must never unlock a legacy gateway.
            final mailbox = await _pairedMailbox(identity);
            final gateway = encrypted ? _gateway : 'gw-legacy';
            final runtime = HermesE2eRuntime(
              identity: identity,
              repository: repo,
              requireCurrent: () {},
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
                  }) async => mailbox,
            );
            final scope = ProviderContainer(
              overrides: [
                ...setup.overrides,
                hermesMessengerRepositoryProvider.overrideWithValue(repo),
                hermesE2eRepositoryProvider.overrideWithValue(repo),
                hermesE2eRuntimeProvider.overrideWith((_) async => runtime),
                hermesRelaySessionProvider.overrideWith((_) async => null),
              ],
            );
            scope
                .read(localDataIdentityProvider.notifier)
                .setForTesting(identity);
            addTearDown(() async {
              scope.dispose();
              await runtime.close();
              await db.close();
            });
            if (encrypted) {
              await runtime.start({_gateway: _route});
              await runtime.gateway(_gateway);
            } else {
              await repo.bindChannel(
                gatewayId: gateway,
                localDeviceId: _root,
                channelId: _root,
                displayName: 'Agent chat',
              );
              await db
                  .update(db.hermesGatewayAccounts)
                  .write(
                    const HermesGatewayAccountsCompanion(
                      deviceGeneration: Value(_generation),
                      availability: Value(HermesGatewayAvailability.available),
                    ),
                  );
              await db
                  .update(db.hermesChannelBindings)
                  .write(
                    const HermesChannelBindingsCompanion(
                      remoteRevision: Value(1),
                      rootChannelId: Value(_root),
                      routeKind: Value(HermesConversationRouteKind.legacyRoot),
                    ),
                  );
              repo.setConversationAdmission(
                gateway,
                const HermesConversationGatewayAdmission(
                  deviceGeneration: _generation,
                  capabilityRevision: 1,
                  rootChannelIds: [_root],
                ),
              );
              if (authenticated && deleting) {
                repo.deleteAdmissions.publish(
                  gateway,
                  HermesDeleteAdmission(
                    deviceGeneration: _generation,
                    capabilityRevision: 1,
                    isCurrent: () => true,
                  ),
                );
              }
            }
            final id = (await db.select(db.conversations).getSingle()).id;
            final port = scope.read(conversationListPortProvider)!;
            final lines = <String>[];
            AppLogger.instance.installSessionSink(lines.add);
            addTearDown(AppLogger.instance.clearSessionSink);
            final result = deleting
                ? await port.delete(id)
                : await port.rename(id, 'private-title-canary');
            if (!encrypted && !authenticated && deleting) {
              // A Guest's legacy route needs an account to delete remotely,
              // so only the Guest's own saved copy is erased (chatapp-gk29b).
              expect(result, ConversationMutationOutcome.confirmed);
              expect(
                (await db.select(db.conversations).getSingle()).isDeleted,
                isTrue,
              );
              expect(mailbox.mutations, isEmpty);
              expect(
                await db.select(db.hermesConversationMutations).get(),
                isEmpty,
              );
              expect(lines.join(), contains('reason=legacy_sign_in_required'));
              expect(
                lines.join(),
                contains('errorCode=sync_authenticated_session_missing'),
              );
              expect(
                lines.join(),
                isNot(contains('operation=delete_relay_conversation')),
              );
              return;
            }
            if (!encrypted && !authenticated && !deleting) {
              expect(result, ConversationMutationOutcome.rejected);
              final blocked = lines.singleWhere(
                (line) => line.contains('state=blocked'),
              );
              expect(
                blocked,
                contains(
                  deleting
                      ? 'event=chat.conversation_delete.failed'
                      : 'event=chat.conversation_rename.failed',
                ),
              );
              expect(blocked, contains('mode=legacy'));
              expect(
                blocked,
                contains('errorCode=sync_authenticated_session_missing'),
              );
              expect(blocked, contains('errorType=StateError'));
              expect(lines.join('\n'), isNot(contains('private-title-canary')));
              expect(mailbox.mutations, isEmpty);
              expect(
                await db.select(db.hermesConversationMutations).get(),
                isEmpty,
              );
              return;
            }
            expect(
              result,
              encrypted
                  ? ConversationMutationOutcome.confirmed
                  : ConversationMutationOutcome.pending,
            );
            expect(lines.any((line) => line.contains('state=started')), isTrue);
            expect(
              lines.any(
                (line) => line.contains(
                  deleting
                      ? encrypted
                            ? 'state=ok mode=hermes'
                            : 'state=pending mode=hermes'
                      : encrypted
                      ? 'state=ok mode=e2e_v1'
                      : 'state=pending mode=legacy',
                ),
              ),
              isTrue,
            );
            expect(lines.join('\n'), isNot(contains('private-title-canary')));
            final mutation = await db
                .select(db.hermesConversationMutations)
                .getSingle();
            expect(mutation.lastOutcome, encrypted ? 'accepted' : 'pending');
            if (!encrypted) {
              expect(mailbox.mutations, isEmpty);
              expect(
                (await db.select(db.conversations).getSingle()).isDeleted,
                isFalse,
              );
              expect(
                lines.join('\n'),
                isNot(contains('operation=delete_relay_channel')),
              );
            }
            if (encrypted) {
              expect(mailbox.mutations, [
                deleting ? 'delete_conversation' : 'patch_conversation',
              ]);
              final row = await db.select(db.conversations).getSingle();
              expect(row.isDeleted, deleting);
              if (!deleting) {
                expect(row.title, 'private-title-canary');
                if (!authenticated) {
                  expect(
                    await port.delete(9999),
                    ConversationMutationOutcome.rejected,
                  );
                  expect(
                    lines.any(
                      (line) =>
                          line.contains('state=blocked') &&
                          line.contains('reason=conversation_unavailable') &&
                          line.contains(
                            'errorCode=conversation_list_row_invalid',
                          ) &&
                          line.contains('errorType=StateError'),
                    ),
                    isTrue,
                  );
                  expect(
                    await port.rename(id, ''),
                    ConversationMutationOutcome.rejected,
                  );
                  expect(
                    lines.any(
                      (line) =>
                          line.contains('state=blocked') &&
                          line.contains('reason=conversation_title_invalid'),
                    ),
                    isTrue,
                  );
                  await runtime.close();
                  // Corrupt the route through the plugin so existing readers
                  // receive the same invalidation as a real storage mutation.
                  await const FlutterSecureStorage().write(
                    key: 'unboundchat.guest.e2e_gateways_v1',
                    value: '{',
                  );
                  await expectLater(port.delete(id), throwsFormatException);
                  expect(
                    (await db.select(db.conversations).getSingle()).isDeleted,
                    isFalse,
                  );
                  expect(
                    lines.any(
                      (line) =>
                          line.contains('operation=delete_chat') &&
                          line.contains(
                            'errorCode=hermes_delete_remote_unavailable',
                          ),
                    ),
                    isTrue,
                  );
                  expect(
                    await db.select(db.hermesMessageBindings).get(),
                    hasLength(1),
                  );
                  expect(mailbox.mutations, ['patch_conversation']);
                }
                if (authenticated) {
                  expect(
                    (await db.select(db.hermesMessageBindings).getSingle())
                        .clientMessageId,
                    mutation.clientActionId,
                  );
                }
              }
            }
          },
        );
      }
    }
  }
}

Future<_MutationMailbox> _pairedMailbox(LocalDataIdentity identity) async {
  final fixture = protocolMap(
    jsonDecode(File('test/fixtures/protocol/e2e-v1.json').readAsStringSync()),
  );
  final list = protocolMap(fixture['list']);
  SecureProtocolStore store(ProtocolRecord record) => SecureProtocolStore(
    identity: identity,
    binding: _gateway,
    record: record,
    requireCurrent: () {},
  );
  final device = list['body']['devices'][0];
  await store(ProtocolRecord.authority).transaction((s) async {
    s.addAll({
      'signing': base64Encode(
        unhex(fixture['keys']['devices'][0]['sign_seed']),
      ),
      'encryption': base64Encode(
        unhex(fixture['keys']['devices'][0]['enc_seed']),
      ),
      'endpoint': device['id'],
      'keyId': device['key_id'],
      'admin': device['admin'],
    });
  });
  await store(ProtocolRecord.state).transaction(
    (s) => pinDeviceList(s, list, list['body']['owner_key'] as String),
  );
  await HermesE2eGatewayStore(identity: identity, requireCurrent: () {}).paired(
    store(ProtocolRecord.state),
    url: _route['url']!,
    routing: _route['routing']!,
  );
  final signing = await Ed25519().newKeyPairFromSeed(
    unhex(fixture['keys']['connector_sign_seed']),
  );
  final connector = ProtocolClient(
    store: SecureProtocolStore(
      identity: LocalDataIdentity.authenticated('fake-connector'),
      binding: _gateway,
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
  final mailbox = _MutationMailbox(connector);
  await mailbox.reply('device_scope', {
    'endpoint': device['id'],
    'scope': {
      'deviceId': _root,
      'deviceGeneration': _generation,
      'capabilityRevision': 1,
    },
  });
  return mailbox;
}

Map<String, dynamic> _descriptor() => {
  'gatewayId': _gateway,
  'channelId': _root,
  'conversationId': _root,
  'threadId': null,
  'legacyChannelId': _root,
  'parentConversationId': null,
  'title': 'Agent chat',
  'origin': 'legacy',
  'jobId': null,
  'lifecycle': 'active',
  'createdAt': 1,
  'updatedAt': 1,
  'revision': 1,
};

class _MutationMailbox implements HermesMailboxSession {
  _MutationMailbox(this.connector);
  final ProtocolClient connector;
  final envelopes = <Map<String, dynamic>>[];
  final frames = <Map<String, dynamic>>[];
  final mutations = <String>[];
  final published = <String>{};

  Future<void> reply(
    String operation,
    Map<String, dynamic> body, {
    String? requestId,
  }) async {
    validateHermesE2ePayload(
      {
        'kind': 'app_v3',
        'operation': operation,
        'request_id': requestId ?? 'aa' * 16,
        'scope': null,
        'body': body,
        'preview': null,
      },
      sender: connector.endpoint,
      endpoint: 'bb' * 16,
      connector: connector.endpoint,
      binding: _gateway,
    );
    envelopes.add(
      protocolMap(
        parseCanonical(
          await connector.queue({
            'kind': 'app_v3',
            'operation': operation,
            'request_id': requestId ?? hex(randomBytes(16)),
            'scope': null,
            'body': body,
            'preview': null,
          }, now: 1),
        ),
      ),
    );
  }

  @override
  Future<void> publish(List<int> wire) async {
    expect(utf8.decode(wire), isNot(contains('private-title-canary')));
    final id = protocolMap(parseCanonical(wire))['header']['id'] as String;
    if (!published.add(id)) return;
    final p = await connector.receive(wire);
    if (p == null || p['kind'] == 'delivery_ack') return;
    final b = protocolMap(p['body']);
    final requestId = p['request_id'] as String;
    switch (p['operation']) {
      case 'agent_profile_v1':
        await reply('error', {
          'code': 'unsupported_operation',
          'retry_after_ms': null,
        }, requestId: requestId);
      case 'protocol':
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
        }, requestId: requestId);
      case 'conversations':
        await reply('conversations_result', {
          'protocolVersion': 3,
          'deviceGeneration': _generation,
          'capabilityRevision': 1,
          'topologyRevision': 1,
          'conversations': [_descriptor()],
          'nextAfter': null,
        }, requestId: requestId);
      case 'events':
        await reply('events_result', {
          'protocolVersion': 3,
          'deviceGeneration': _generation,
          'kind': 'empty',
          'events': <Object?>[],
          'nextCursor': b['query']['after'],
        }, requestId: requestId);
      case 'patch_conversation':
      case 'delete_conversation':
        mutations.add(p['operation'] as String);
        expect(b['conversationId'], _root);
        expect(b['request']['channelId'], _root);
        expect(b['request']['expectedRevision'], 1);
        await reply('conversation_result', {
          ..._descriptor(),
          'title': p['operation'] == 'delete_conversation'
              ? null
              : b['request']['title'],
          'lifecycle': p['operation'] == 'delete_conversation'
              ? 'deleted'
              : 'active',
          'revision': 2,
        }, requestId: requestId);
      default:
        throw StateError('unexpected_mutation_fixture_operation');
    }
  }

  @override
  void send(Map<String, dynamic> frame) {
    switch (frame['type']) {
      case 'erase':
        frames.add({'type': 'erased'});
      case 'lists':
        frames.add({'type': 'list_batch', 'lists': <Object?>[], 'more': false});
      case 'fetch':
        frames.add({
          'type': 'batch',
          'envelopes': envelopes
              .where(
                (e) => (e['header']['seq'] as int) > (frame['after'] as int),
              )
              .toList(),
          'more': false,
        });
      default:
        throw StateError('unexpected_mutation_fixture_frame');
    }
  }

  @override
  Future<Map<String, dynamic>> next() async => frames.removeAt(0);
  @override
  Future<void> close() async {}
  @override
  Future<List<int>?> blob(
    String method,
    String file,
    int index, {
    List<int>? sealed,
  }) async => throw StateError('no_media_in_mutation_test');
}
