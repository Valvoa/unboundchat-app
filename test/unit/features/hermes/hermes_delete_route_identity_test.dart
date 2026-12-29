// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/e2e/data/e2e_gateway_providers.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_chat_lifecycle.dart';
import 'package:unboundchat/features/hermes/hermes_conversation_address.dart';
import 'package:unboundchat/features/hermes/hermes_conversation_gateway_mode_provider.dart';
import 'package:unboundchat/features/hermes/hermes_conversation_repository.dart';
import 'package:unboundchat/features/hermes/hermes_messenger_provider.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_gateway_store.dart';
import 'package:unboundchat/services/hermes/hermes_relay_providers.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

const _legacy = '33333333-3333-4333-8333-333333333333';
const _foreign = '44444444-4444-4444-8444-444444444444';
const _root = '22222222-2222-4222-8222-222222222222';
const _gateway = 'gw-deletion';

class _Identity extends LocalDataIdentityNotifier {
  _Identity(this.identity);

  final LocalDataIdentity identity;

  @override
  LocalDataIdentity build() => identity;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final state in [
    'foreign',
    'replacement',
    'legacy',
    'pinned',
    'admitted',
    'restored',
    'unknown_installation',
    'revoked_pin',
    'retired_pin',
  ]) {
    for (final availability in HermesGatewayAvailability.values) {
      test('delete route $state ignores connectivity $availability', () async {
        final pinned = ['pinned', 'revoked_pin', 'retired_pin'].contains(state);
        final identity = switch (state) {
          'legacy' || 'admitted' || 'restored' || 'unknown_installation' =>
            LocalDataIdentity.authenticated('route-owner'),
          _ => const LocalDataIdentity.guest(),
        };
        FlutterSecureStorage.setMockInitialValues({
          if (pinned || state == 'replacement')
            'unboundchat.guest.e2e_gateways_v1': jsonEncode({
              (state == 'replacement' ? 'gw-replacement' : _gateway): {
                'mode': 'e2e_v1',
                'url': 'wss://mailbox.example/e2e/v1',
                'routing': 'hosted',
              },
            }),
          if (state == 'revoked_pin' || state == 'retired_pin')
            'unboundchat.guest.e2e_v1.$_gateway.state': jsonEncode({
              'v': 1,
              if (state == 'revoked_pin') 'mailboxRemoved': true,
              if (state == 'retired_pin') 'retired': true,
            }),
        });
        final db = AppDatabase.forTesting(
          NativeDatabase.memory(),
          localDataIdentity: identity,
        );
        final repo = DriftHermesMessengerRepository(
          db,
          iconOwnerIsCurrent: () => false,
        );
        final chat = await repo.bindChannel(
          gatewayId: _gateway,
          localDeviceId: state == 'legacy' ? _legacy : _foreign,
          channelId: _root,
          displayName: 'Saved',
        );
        final id = chat.conversationId;
        await repo.queueText(conversationId: id, text: 'private-canary');
        await db
            .update(db.hermesChannelBindings)
            .write(
              const HermesChannelBindingsCompanion(
                remoteRevision: Value(1),
                rootChannelId: Value(_root),
                legacyChannelId: Value(_root),
                routeKind: Value(HermesConversationRouteKind.legacyRoot),
              ),
            );
        await db
            .update(db.hermesGatewayAccounts)
            .write(
              HermesGatewayAccountsCompanion(
                deviceGeneration: const Value(_foreign),
                availability: Value(availability),
                restoredAwaitingRecipient: Value(state == 'restored'),
              ),
            );
        const admission = HermesConversationGatewayAdmission(
          deviceGeneration: _foreign,
          capabilityRevision: 1,
          rootChannelIds: [_root],
        );
        if (state == 'admitted') {
          repo.setConversationAdmission(_gateway, admission);
        }
        final store = HermesE2eGatewayStore(
          identity: identity,
          requireCurrent: () {},
        );
        final container = ProviderContainer(
          overrides: [
            localDataIdentityProvider.overrideWith(() => _Identity(identity)),
            hermesE2eRepositoryProvider.overrideWithValue(repo),
            hermesE2eGatewayStoreProvider.overrideWithValue(store),
            hermesRelayLocalDeviceIdProvider.overrideWith(
              (_) async => state == 'unknown_installation' ? null : _legacy,
            ),
          ],
        );
        addTearDown(() async {
          container.dispose();
          await db.close();
        });
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        var remoteCalls = 0;
        final gone = [
          'foreign',
          'replacement',
          'revoked_pin',
          'retired_pin',
        ].contains(state);
        final deletion = deleteHermesChat(
          conversationId: id,
          repository: repo,
          remoteDeleteAvailable: container.read(
            hermesConversationDeleteRemoteAvailableProvider,
          ),
          usesE2e: (_) async => pinned,
          usesDurableDelete: (_) async => true,
          deleteChannel: (_, _) async =>
              throw StateError('unexpected_channel_delete'),
          deleteConversation: (_) async {
            remoteCalls++;
            return HermesConversationOutcome.rejected;
          },
          requireCurrent: () {},
        );
        if (gone) {
          await deletion;
        } else {
          await expectLater(
            deletion,
            throwsA(isA<HermesConversationDeleteException>()),
          );
        }
        expect(remoteCalls, gone ? 0 : 1);
        expect((await db.select(db.conversations).getSingle()).isDeleted, gone);
        expect(await db.select(db.messages).get(), hasLength(gone ? 0 : 1));
        expect(
          await db.select(db.hermesOutboxItems).get(),
          hasLength(gone ? 0 : 1),
        );
        if (gone) {
          expect(logs.join(), contains('reason=route_gone'));
          expect(logs.join(), contains('ui.hermes_chat_action.degraded'));
          expect(
            logs.join(),
            contains('errorCode=hermes_delete_binding_missing'),
          );
          expect(
            (await db.select(db.hermesChannelBindings).getSingle())
                .remoteDeletedAt,
            isNotNull,
          );
          repo.setConversationAdmission(_gateway, admission);
          await repo.applyConversationSnapshot(
            HermesConversationSnapshot(
              gatewayId: _gateway,
              deviceGeneration: _foreign,
              capabilityRevision: 1,
              topologyRevision: 2,
              conversations: [
                HermesConversationSnapshotEntry(
                  address: const HermesConversationAddress(
                    gatewayId: _gateway,
                    rootChannelId: _root,
                    remoteConversationId: _root,
                  ),
                  threadId: null,
                  legacyChannelId: _root,
                  parentConversationId: null,
                  title: 'Late private-canary',
                  origin: HermesConversationOrigin.user,
                  jobId: null,
                  deleted: false,
                  createdAt: DateTime.utc(2026),
                  updatedAt: DateTime.utc(2026),
                  revision: 2,
                ),
              ],
            ),
          );
          expect(
            (await db.select(db.conversations).getSingle()).isDeleted,
            isTrue,
          );
          expect(await db.select(db.messages).get(), isEmpty);
        }
        expect(logs.join(), isNot(contains('private-canary')));
      });
    }
  }
}
