// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_preview.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_mailbox.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const identity = LocalDataIdentity.guest();
  SecureProtocolStore store(ProtocolRecord record) => SecureProtocolStore(
    identity: identity,
    binding: 'gw-preview',
    record: record,
    requireCurrent: () {},
  );
  test(
    'reboot reader opens after first unlock and matches relay preview cases',
    () async {
      FlutterSecureStorage.setMockInitialValues({});
      final keys = BindingKeys(store(ProtocolRecord.authority));
      final device = await keys.create(owner: true, admin: true);
      final connectorKeys = BindingKeys(
        SecureProtocolStore(
          identity: LocalDataIdentity.authenticated('connector'),
          binding: 'gw-preview',
          record: ProtocolRecord.authority,
          requireCurrent: () {},
        ),
      );
      final connector = await connectorKeys.create();
      final body = <String, dynamic>{
        'v': 1,
        'binding': 'gw-preview',
        'epoch': 1,
        'previous': '00' * 32,
        'owner_key': await keys.ownerPublicKey(),
        'connector': connector,
        'devices': [device],
      };
      final unsigned = {'body': body, 'signer': 'owner'};
      final list = {
        ...unsigned,
        'signature': hex(
          (await keys.sign([
            ...domain('device-list'),
            ...canonical(unsigned),
          ], owner: true)).bytes,
        ),
      };
      await store(
        ProtocolRecord.state,
      ).transaction((s) => pinDeviceList(s, list, body['owner_key'] as String));
      // New objects model a fresh engine after reboot. The platform keeps the
      // record unavailable until first unlock; no in-memory key is carried over.
      var unlocked = false;
      final readerStore = SecureProtocolStore(
        identity: identity,
        binding: 'gw-preview',
        requireCurrent: () {
          if (!unlocked) throw StateError('Locked before first unlock');
        },
      );
      final reader = HermesE2ePreviewReader(
        state: readerStore,
        keys: BindingKeys(store(ProtocolRecord.authority), readOnly: true),
      );
      final cases =
          jsonDecode(
                File(
                  'test/fixtures/hermes_preview_cases.json',
                ).readAsStringSync(),
              )
              as List;
      final before = await const FlutterSecureStorage().readAll();
      for (final c in cases) {
        final id = hex(randomBytes(16));
        final kind = c['kind'];
        final metadata = <String, dynamic>{
          'version': 2,
          'contentKind': 'text',
          'textFormat': 'markdown',
        };
        if (kind == 'prompt') {
          metadata.addAll(
            protocolMap(
              jsonDecode(
                File(
                  'relay/test/fixtures/app-contract/event-metadata-prompt.json',
                ).readAsStringSync(),
              )['sample'],
            ),
          );
          metadata['prompt']['body'] = c['content'];
          metadata['prompt']['promptVersion'] = '10' * 32;
        } else if (kind == 'media') {
          metadata.addAll(
            protocolMap(
              jsonDecode(
                File(
                  'relay/test/fixtures/app-contract/v3-durable-event-metadata-media.json',
                ).readAsStringSync(),
              )['sample']['metadata'],
            ),
          );
          metadata['media']['mediaId'] = '12' * 16;
        }
        final event = <String, dynamic>{
          'eventId': '11111111-1111-4111-8111-111111111111',
          // Mailbox envelope cursors and the app's event ledger are distinct.
          'sequence': 7,
          'createdAt': 1,
          'type': 'message_created',
          'gatewayId': 'gw-preview',
          'channelId': '11111111-1111-4111-8111-111111111111',
          'conversationId': '22222222-2222-4222-8222-222222222222',
          'messageId': 'message',
          'direction': 'hermes_to_app',
          'content': c['content'],
          'metadata': metadata,
          'conversation': {
            'channelId': '11111111-1111-4111-8111-111111111111',
            'conversationId': '22222222-2222-4222-8222-222222222222',
            'gatewayId': 'gw-preview',
            'threadId': '22222222-2222-4222-8222-222222222222',
            'legacyChannelId': null,
            'parentConversationId': null,
            'title': 'Agent chat',
            'origin': 'user',
            'jobId': null,
            'lifecycle': 'active',
            'createdAt': 1,
            'updatedAt': 1,
            'revision': 1,
          },
        };
        final envelope = await buildEnvelope(
          {
            'v': 1,
            'mode': 'e2e_v1',
            'binding': 'gw-preview',
            'epoch': 1,
            'sender': connector['id'],
            'seq': 1,
            'id': id,
            'time': 1,
            'notify_class': 'answer',
            'bucket': 32768,
            'nonce': hex(randomBytes(12)),
            'recipients': [
              {'id': device['id'], 'key_id': device['key_id']},
            ],
          },
          {
            'kind': 'app_v3',
            'operation': 'event',
            'request_id': 'ab' * 16,
            'scope': null,
            'body': event,
            'preview': 'ignore server preview',
          },
          list,
          connectorKeys.sign,
        );
        final wire = canonical(envelope);
        if (!unlocked) {
          await expectLater(
            reader.open(
              wire,
              envelopeId: id,
              title: 'Agent chat',
              mayShowContent: () => true,
            ),
            throwsStateError,
          );
          unlocked = true;
        }
        final preview = await reader.open(
          wire,
          envelopeId: id,
          title: 'Agent chat',
          mayShowContent: () => true,
        );
        expect(preview?.text, c['expectedText'], reason: c['name'] as String);
        expect(preview?.eventClass ?? 'silent', c['expectedClass']);
        expect(preview?.text?.length ?? 0, lessThanOrEqualTo(160));
        final mailbox = _PreviewMailbox(envelope);
        final fetched = await reader.fetch(
          mailbox,
          eventId: event['eventId'] as String,
          channelId: event['conversationId'] as String,
          mayShowContent: () => true,
        );
        expect(fetched?.text, c['expectedText'], reason: c['name'] as String);
        expect(mailbox.sent.single['type'], 'fetch');
        final pending = <String>[];
        await reader.fetch(
          _PreviewMailbox(envelope),
          pending: (candidate, sequence, preview) {
            expect(sequence, 1);
            expect(candidate['eventId'], event['eventId']);
            pending.add(preview.text ?? '');
          },
          mayShowContent: () => true,
        );
        expect(pending, fetched == null ? isEmpty : [fetched.text ?? '']);
        if (c['name'] == 'block-only news') {
          await expectLater(
            reader.fetch(
              _PreviewMailbox(envelope, more: true),
              pending: (_, _, _) {},
              mayShowContent: () => true,
            ),
            throwsFormatException,
            reason:
                'A full bounded prefix is unknown, never proof of no pending replies',
          );
        }
        final neutral = await reader.fetch(
          _PreviewMailbox(envelope),
          cursor: 1,
          epoch: 1,
          endpoint: device['id'] as String,
          mayShowContent: () => true,
        );
        expect(neutral?.text, c['expectedText'], reason: c['name'] as String);
        if (c['name'] == 'block-only news') {
          // The foreground rejects this old connector's origin-changing
          // reaction. The headless reader has no database projection and must
          // still traverse its authenticated envelope to reach the answer.
          final badEdit = protocolMap(parseCanonical(canonical(event)));
          badEdit['type'] = 'message_edited';
          badEdit['content'] = 'private-user-message';
          final prefix = await buildEnvelope(
            {
              ...protocolMap(envelope['header']),
              'id': hex(randomBytes(16)),
              'notify_class': 'silent',
            },
            {
              'kind': 'app_v3',
              'operation': 'event',
              'request_id': 'ab' * 16,
              'scope': null,
              'body': badEdit,
              'preview': null,
            },
            list,
            connectorKeys.sign,
          );
          final following = await buildEnvelope(
            {
              ...protocolMap(envelope['header']),
              'id': hex(randomBytes(16)),
              'seq': 2,
            },
            {
              'kind': 'app_v3',
              'operation': 'event',
              'request_id': 'ab' * 16,
              'scope': null,
              'body': event,
              'preview': null,
            },
            list,
            connectorKeys.sign,
          );
          final afterRefusal = await reader.fetch(
            _PreviewMailbox(following, prefix: [prefix]),
            cursor: 2,
            epoch: 1,
            endpoint: device['id'] as String,
            mayShowContent: () => true,
          );
          expect(afterRefusal!.text, c['expectedText']);
          final untitled = protocolMap(parseCanonical(canonical(event)));
          untitled['conversation']['title'] = null;
          final sealed = await buildEnvelope(
            {...protocolMap(envelope['header']), 'id': hex(randomBytes(16))},
            {
              'kind': 'app_v3',
              'operation': 'event',
              'request_id': 'ab' * 16,
              'scope': null,
              'body': untitled,
              'preview': null,
            },
            list,
            connectorKeys.sign,
          );
          final shown = await reader.fetch(
            _PreviewMailbox(sealed),
            eventId: event['eventId'] as String,
            channelId: event['conversationId'] as String,
            mayShowContent: () => true,
          );
          expect(shown!.title, 'Hermes');
          expect(shown.text, c['expectedText']);
        }

        expect(
          await reader.fetch(
            _PreviewMailbox(envelope),
            cursor: 1,
            epoch: 2,
            endpoint: device['id'] as String,
            mayShowContent: () => true,
          ),
          isNull,
          reason: 'Wake hints cannot change a pinned epoch',
        );
        expect(
          await reader.fetch(
            _PreviewMailbox(envelope),
            cursor: 1,
            epoch: 1,
            endpoint: 'ff' * 16,
            mayShowContent: () => true,
          ),
          isNull,
          reason: 'Wake hints cannot change the local endpoint',
        );

        final skippedPrefix = await buildEnvelope(
          {...protocolMap(envelope['header']), 'seq': 3},
          {
            'kind': 'app_v3',
            'operation': 'event',
            'request_id': 'ab' * 16,
            'scope': null,
            'body': event,
            'preview': null,
          },
          list,
          connectorKeys.sign,
        );
        expect(
          await reader.open(
            canonical(skippedPrefix),
            envelopeId: id,
            title: 'Agent chat',
            mayShowContent: () => true,
          ),
          isNull,
          reason: 'Headless preview cannot skip a foreground stream prefix',
        );
        expect(
          await reader.open(
            wire,
            envelopeId: id,
            title: 'Agent chat',
            mayShowContent: () => false,
          ),
          isNull,
        );
      }
      expect(
        await const FlutterSecureStorage().readAll(),
        before,
        reason: 'Headless readers never write keys, receipts, pins or cursors',
      );
    },
  );
}

class _PreviewMailbox implements HermesMailboxSession {
  _PreviewMailbox(this.envelope, {this.prefix = const [], this.more = false});
  final List<Map<String, dynamic>> prefix;
  final bool more;
  final Map<String, dynamic> envelope;
  final sent = <Map<String, dynamic>>[];
  @override
  void send(Map<String, dynamic> frame) => sent.add(frame);
  @override
  Future<Map<String, dynamic>> next() async => {
    'type': 'batch',
    'envelopes': [...prefix, envelope],
    'more': more,
  };
  @override
  Future<void> publish(List<int> wire) async =>
      throw StateError('Reader must not publish');
  @override
  Future<List<int>?> blob(
    String method,
    String file,
    int index, {
    List<int>? sealed,
  }) async => throw StateError('Reader must not fetch media');
  @override
  Future<void> close() async {}
}
