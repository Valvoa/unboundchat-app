// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:drift/drift.dart' show Value;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/chat/data/providers/conversation_list_provider.dart'
    as data;
import 'package:unboundchat/features/chat/domain/conversation_list_item.dart';
import 'package:unboundchat/features/chat/presentation/providers/conversation_list_ports.dart';
import 'package:unboundchat/features/chat/presentation/providers/conversation_port_bindings.dart';
import 'package:unboundchat/features/chat/presentation/widgets/conversation_actions.dart';
import 'package:unboundchat/features/chat/presentation/widgets/projected_conversation_row.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_conversation_address.dart';
import 'package:unboundchat/features/hermes/hermes_conversation_gateway_mode_provider.dart';
import 'package:unboundchat/features/hermes/hermes_conversation_repository.dart';
import 'package:unboundchat/features/hermes/hermes_management_models.dart';
import 'package:unboundchat/features/hermes/hermes_management_repository.dart';
import 'package:unboundchat/features/hermes/hermes_messenger_provider.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/hermes/hermes_relay_client.dart';
import 'package:unboundchat/services/hermes/hermes_relay_providers.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';

const _gateway = 'delete-gateway';
const _channel = '22222222-2222-4222-8222-222222222222';
const _device = '33333333-3333-4333-8333-333333333333';

class _DeleteIdentity extends LocalDataIdentityNotifier {
  @override
  LocalDataIdentity build() =>
      LocalDataIdentity.authenticated('delete-test-owner');
}

class _Remote extends Fake
    implements
        HermesManagementRemoteRepository,
        HermesManagementRemoteOperation {
  _Remote(this.outcome);
  final String outcome;
  final release = Completer<void>();
  int calls = 0;
  @override
  HermesManagementRemoteOperation beginOperation() => this;
  @override
  Future<void> deleteChannel({
    required String gatewayId,
    required String channelId,
  }) async {
    calls++;
    expect(gatewayId, _gateway);
    expect(channelId, _channel);
    await release.future;
    if (outcome == 'rejected') {
      throw const HermesRelayTransportException(
        HermesRelayTransportFailure.remoteRejected,
        statusCode: 403,
      );
    }
    if (outcome == 'unknown') {
      throw const HermesRelayTransportException(
        HermesRelayTransportFailure.networkUnavailable,
      );
    }
    if (outcome == 'timeout') {
      throw const HermesRelayTransportException(
        HermesRelayTransportFailure.timedOut,
      );
    }
  }

  @override
  Future<HermesRemoteManagementTopology> refresh() async =>
      throw const HermesRelayTransportException(
        HermesRelayTransportFailure.networkUnavailable,
      );
  @override
  Future<bool> synchronizeRuntime() async => true;
  @override
  void close() {}
}

void main() {
  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    await initTestPreferences();
  });
  for (final projected in [false, true]) {
    for (final mode in [
      'simple_channel',
      'simple_thread',
      'legacy_conversation',
      'encrypted',
    ]) {
      final encrypted = mode == 'encrypted';
      final threaded = mode == 'simple_thread';
      final conversationDelete = encrypted || mode != 'simple_channel';
      final root = threaded ? '44444444-4444-4444-8444-444444444444' : _channel;
      for (final outcome
          in conversationDelete
              ? ['accepted', 'pending', 'rejected', 'unknown']
              : ['accepted', 'rejected', 'unknown', 'timeout', 'late']) {
        testWidgets('Delete projected=$projected mode=$mode $outcome', (
          tester,
        ) async {
          final setup = createTestOverrides();
          final db = setup.db;
          final repo = DriftHermesMessengerRepository(
            db,
            iconOwnerIsCurrent: () => false,
          );
          final bound = await repo.bindChannel(
            gatewayId: _gateway,
            localDeviceId: _device,
            channelId: _channel,
            displayName: 'Private fixture title',
          );
          final id = bound.conversationId;
          await (db.update(db.hermesGatewayAccounts)).write(
            const HermesGatewayAccountsCompanion(
              deviceGeneration: Value(_device),
            ),
          );
          repo.setConversationAdmission(
            _gateway,
            HermesConversationGatewayAdmission(
              deviceGeneration: _device,
              capabilityRevision: 1,
              rootChannelIds: [root],
            ),
          );
          if (conversationDelete && !encrypted) {
            repo.deleteAdmissions.publish(
              _gateway,
              HermesDeleteAdmission(
                deviceGeneration: _device,
                capabilityRevision: 1,
                isCurrent: () => true,
              ),
            );
          }
          await (db.update(db.hermesChannelBindings)).write(
            HermesChannelBindingsCompanion(
              rootChannelId: Value(root),
              threadId: Value(threaded ? _channel : null),
              legacyChannelId: Value(threaded ? null : _channel),
              routeKind: Value(
                threaded
                    ? HermesConversationRouteKind.thread
                    : HermesConversationRouteKind.legacyRoot,
              ),
              // A channel-only relay has no v3 descriptor revision. Legacy
              // routes with a saved revision must use durable mutations too.
              remoteRevision: Value(mode == 'simple_channel' ? 0 : 1),
            ),
          );
          await db
              .into(db.messages)
              .insert(
                MessagesCompanion.insert(
                  conversationId: id,
                  content: 'Private fixture message',
                  role: MessageRole.user,
                  status: MessageStatus.sent,
                ),
              );
          final row = await db.select(db.conversations).getSingle();
          final remote = _Remote(outcome);
          final e2eRelease = Completer<void>();
          addTearDown(() async {
            if (!remote.release.isCompleted) remote.release.complete();
            if (!e2eRelease.isCompleted) e2eRelease.complete();
            await tester.pumpAndSettle();
            await tester.pumpWidget(const SizedBox.shrink());
            await tester.pumpAndSettle();
            await db.close();
          });
          var encryptedCalls = 0;
          final logs = <String>[];
          AppLogger.instance.installSessionSink(logs.add);
          addTearDown(AppLogger.instance.clearSessionSink);
          await tester.pumpWidget(
            createTestApp(
              overrides: [
                ...setup.overrides,
                localDataIdentityProvider.overrideWith(_DeleteIdentity.new),
                // Use the production command and list-port adapters.
                conversationListPortProvider.overrideWith(
                  (ref) => BoundConversationListPort(ref),
                ),
                hermesMessengerRepositoryProvider.overrideWithValue(repo),
                hermesE2eRepositoryProvider.overrideWithValue(repo),
                hermesConversationUsesE2eProvider.overrideWithValue(
                  (_) async => encrypted,
                ),
                hermesManagementAccessProvider.overrideWithValue(
                  HermesManagementAccess.ready,
                ),
                hermesManagementRemoteRepositoryProvider.overrideWithValue(
                  remote,
                ),
                hermesRelaySessionProvider.overrideWith((_) async => null),
                data.conversationListActionsProvider.overrideWith(
                  (ref) => data.ConversationListActions(
                    ref.read(data.conversationListProjectionProvider),
                    repo,
                    (gateway) async {
                      encryptedCalls++;
                      await e2eRelease.future;
                      if (outcome == 'pending') return;
                      final mutation = (await repo.pendingConversationMutations(
                        gateway,
                      )).single;
                      final attempt = (await repo.claimConversationMutation(
                        mutation.clientActionId,
                        dispatchesGuardedDelete: !encrypted,
                      ))!;
                      await repo.finishConversationMutation(
                        attempt,
                        outcome: HermesConversationOutcome.values.byName(
                          outcome,
                        ),
                        descriptor: outcome != 'accepted'
                            ? null
                            : HermesConversationSnapshotEntry(
                                address: HermesConversationAddress(
                                  gatewayId: _gateway,
                                  rootChannelId: root,
                                  remoteConversationId: _channel,
                                ),
                                threadId: threaded ? _channel : null,
                                legacyChannelId: threaded ? null : _channel,
                                parentConversationId: null,
                                title: null,
                                origin: HermesConversationOrigin.user,
                                jobId: null,
                                deleted: true,
                                createdAt: row.createdAt,
                                updatedAt: DateTime.now(),
                                revision: 2,
                              ),
                      );
                    },
                  ),
                ),
              ],
              child: Scaffold(
                body: Consumer(
                  builder: (context, ref, _) {
                    if (projected) {
                      return ProjectedConversationRow(
                        item: ConversationListItem(
                          localConversationId: id,
                          kind: ConversationKind.hermesRelay,
                          title: row.title,
                          engineLabel: 'Hermes',
                          activityAt: row.updatedAt,
                          createdAt: row.updatedAt,
                          preview: null,
                          unread: false,
                          archived: false,
                          availability: ConversationListAvailability.available,
                          origin: ConversationListOrigin.user,
                          pendingMutation: null,
                        ),
                        metadata: row,
                        now: DateTime.now(),
                        onTap: () {},
                      );
                    }
                    return TextButton(
                      onPressed: () => showConversationContextMenu(
                        context,
                        ref,
                        const Offset(20, 20),
                        row,
                        AppLocalizations.of(context)!,
                      ),
                      child: const Text('Open menu'),
                    );
                  },
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();
          if (projected) {
            await tester.longPress(find.text(row.title));
          } else {
            await tester.tap(find.text('Open menu'));
          }
          await tester.pumpAndSettle();
          expect(find.text('Archive'), findsNothing);
          expect(find.text('Unarchive'), findsNothing);
          await tester.tap(find.text('Delete'));
          await tester.pumpAndSettle();
          expect(find.text('Delete this chat?'), findsOneWidget);
          await tester.tap(find.text('Delete').last);
          await tester.pumpAndSettle();
          expect(
            (await db.select(db.conversations).getSingle()).isDeleted,
            isFalse,
          );
          expect(await db.select(db.messages).get(), hasLength(1));
          expect(remote.calls, conversationDelete ? 0 : 1);
          expect(encryptedCalls, conversationDelete ? 1 : 0);
          // A relay wait must outlive the old six-second file-I/O budget.
          await tester.pump(const Duration(seconds: 7));
          await tester.pumpAndSettle();
          expect(find.text('Failed to delete conversations'), findsNothing);
          expect(logs.join(), isNot(contains('timedOut=true')));
          if (outcome == 'late') {
            await tester.pump(const Duration(seconds: 14));
            await tester.pumpAndSettle();
            expect(
              (await db.select(db.conversations).getSingle()).isDeleted,
              isFalse,
            );
          }
          remote.release.complete();
          e2eRelease.complete();
          await tester.pumpAndSettle();
          expect(
            (await db.select(db.conversations).getSingle()).isDeleted,
            outcome == 'accepted',
          );
          expect(
            await db.select(db.messages).get(),
            outcome == 'accepted' ? isEmpty : hasLength(1),
          );
          if (outcome != 'accepted') {
            expect(find.text('Conversation deleted'), findsNothing);
            final l10n = AppLocalizations.of(
              tester.element(find.byType(Scaffold)),
            )!;
            final feedback = !projected
                ? l10n.failedToDeleteConversations
                : outcome == 'rejected'
                ? l10n.failedToSave(l10n.unknownError)
                : l10n.conversationListNotConfirmed;
            expect(find.text(feedback), findsWidgets);
            expect(logs.join(), contains('errorCode='));
            expect(
              logs.join(),
              contains(
                (outcome == 'timeout' || outcome == 'late')
                    ? 'ui.hermes_chat_action.timed_out'
                    : outcome == 'rejected'
                    ? 'ui.hermes_chat_action.failed'
                    : 'ui.hermes_chat_action.degraded',
              ),
            );
          }
          expect(logs.join(), contains('operation=delete_chat'));
          expect(
            logs.join(),
            contains(
              encrypted
                  ? 'operation=delete_encrypted_conversation'
                  : conversationDelete
                  ? 'operation=delete_relay_conversation'
                  : 'operation=delete_relay_channel',
            ),
          );
          if (!conversationDelete && outcome == 'accepted') {
            expect(
              logs.join().indexOf('operation=delete_relay_channel'),
              lessThan(logs.join().indexOf('operation=delete_local_copy')),
            );
          }
          expect(logs.join(), isNot(contains('Private fixture')));
          expect(await db.select(db.syncQueue).get(), isEmpty);
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pumpAndSettle();
        });
      }
    }
  }
}
