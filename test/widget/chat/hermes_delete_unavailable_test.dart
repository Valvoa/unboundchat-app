// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:drift/drift.dart'
    show ApplyInterceptor, QueryExecutor, QueryInterceptor, Value;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/features/chat/data/providers/conversation_list_provider.dart'
    as data;
import 'package:unboundchat/features/chat/domain/conversation_list_item.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/chat/presentation/providers/conversation_list_ports.dart';
import 'package:unboundchat/features/chat/presentation/providers/conversation_port_bindings.dart';
import 'package:unboundchat/features/chat/presentation/widgets/conversation_actions.dart';
import 'package:unboundchat/features/chat/presentation/widgets/projected_conversation_row.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_conversation_address.dart';
import 'package:unboundchat/features/hermes/hermes_conversation_repository.dart';
import 'package:unboundchat/features/hermes/hermes_conversation_gateway_mode_provider.dart';
import 'package:unboundchat/features/hermes/hermes_messenger_provider.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/hermes/hermes_relay_providers.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';

const _gateway = 'gw-offline';
const _privateTitle = 'private-delete-fixture-title';
const _recipient = '33333333-3333-4333-8333-333333333333';
const _root = '22222222-2222-4222-8222-222222222222';

class _Identity extends LocalDataIdentityNotifier {
  @override
  LocalDataIdentity build() =>
      LocalDataIdentity.authenticated('delete-offline');
}

Future<void> _settleDelete(
  WidgetTester tester,
  ProviderContainer scope,
  int id,
) async {
  for (
    var i = 0;
    i < 100 && scope.read(conversationDeletePhasesProvider).containsKey(id);
    i++
  ) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 1)),
    );
    await tester.pump(const Duration(milliseconds: 2));
  }
  expect(scope.read(conversationDeletePhasesProvider)[id], isNull);
  await tester.pumpAndSettle();
}

class _PauseSecondDeleteDetails extends QueryInterceptor {
  final release = Completer<void>();
  var reads = 0;

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    final rows = await executor.runSelect(statement, args);
    if (statement.contains('AS chat_count') && ++reads == 2) {
      await release.future;
    }
    return rows;
  }
}

void main() {
  for (final projected in [false, true]) {
    for (final scenario in [
      'qualified attach',
      if (projected) 'reduced motion',
      'deadline',
      'second retire',
      'navigation success',
      'navigation failure',
      'navigation remote rejection',
      if (projected) 'uncertain response',
      if (!projected) 'navigation just after confirmation',
      'owner invalidation',
      'already deleting',
      'earlier change',
      'pinned',
    ]) {
      final pinned = scenario == 'pinned';
      final immediate =
          pinned ||
          scenario == 'already deleting' ||
          scenario == 'earlier change';
      final remoteRejected = scenario == 'navigation remote rejection';
      final remoteUncertain = scenario == 'uncertain response';
      final heals =
          remoteRejected ||
          remoteUncertain ||
          scenario == 'qualified attach' ||
          scenario == 'navigation success' ||
          scenario == 'reduced motion';
      testWidgets('confirmed delete: $scenario projected=$projected', (
        tester,
      ) async {
        final identity = LocalDataIdentity.authenticated('delete-offline');
        final prefix = 'unboundchat.${identity.namespace}';
        FlutterSecureStorage.setMockInitialValues({
          if (pinned)
            '$prefix.e2e_gateways_v1': jsonEncode({
              'gw-offline': {
                'mode': 'e2e_v1',
                'url': 'wss://mailbox.example/e2e/v1',
                'routing': 'hosted',
              },
            }),
        });
        final semantics = tester.ensureSemantics();
        await initTestPreferences();
        final setup = createTestOverrides();
        final menu = scenario == 'navigation just after confirmation';
        final details = _PauseSecondDeleteDetails();
        final db = menu
            ? AppDatabase.forTesting(
                NativeDatabase.memory().interceptWith(details),
              )
            : setup.db;
        final repo = DriftHermesMessengerRepository(
          db,
          iconOwnerIsCurrent: () => false,
        );
        final bound = await repo.bindChannel(
          gatewayId: _gateway,
          localDeviceId: pinned
              ? '44444444-4444-4444-8444-444444444444'
              : _recipient,
          channelId: _root,
          displayName: _privateTitle,
        );
        await db
            .update(db.hermesChannelBindings)
            .write(
              const HermesChannelBindingsCompanion(
                rootChannelId: Value(_root),
                legacyChannelId: Value(_root),
                routeKind: Value(HermesConversationRouteKind.legacyRoot),
                remoteRevision: Value(1),
              ),
            );
        await db
            .update(db.hermesGatewayAccounts)
            .write(
              const HermesGatewayAccountsCompanion(
                deviceGeneration: Value(_recipient),
              ),
            );
        if (scenario == 'already deleting') {
          await db
              .update(db.hermesChannelBindings)
              .write(
                HermesChannelBindingsCompanion(
                  remoteDeletedAt: Value(DateTime.utc(2026)),
                ),
              );
        }
        if (scenario == 'earlier change') {
          await db
              .into(db.hermesConversationMutations)
              .insert(
                HermesConversationMutationsCompanion.insert(
                  clientActionId: '99999999-9999-4999-8999-999999999999',
                  conversationId: bound.conversationId,
                  kind: 'delete',
                  expectedRevision: 1,
                  payload: '{"title":"private-earlier-title"}',
                ),
              );
        }
        final row = await db.select(db.conversations).getSingle();
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(() async {
          AppLogger.instance.clearSessionSink();
          if (menu) await setup.db.close();
          await db.close();
        });
        Future<void> unmount() async {
          semantics.dispose();
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pumpAndSettle();
        }

        final navigator = GlobalKey<NavigatorState>();
        var flushes = 0;
        void applySnapshot() {
          repo.setConversationAdmission(
            _gateway,
            const HermesConversationGatewayAdmission(
              deviceGeneration: _recipient,
              capabilityRevision: 1,
              rootChannelIds: [_root],
            ),
          );
        }

        void attach() {
          applySnapshot();
          repo.deleteAdmissions.publish(
            _gateway,
            HermesDeleteAdmission(
              deviceGeneration: _recipient,
              capabilityRevision: 1,
              isCurrent: () => true,
            ),
          );
        }

        Future<void> flush(String gatewayId) async {
          flushes++;
          final work = (await repo.pendingConversationMutations(
            gatewayId,
          )).single;
          final attempt = (await repo.claimConversationMutation(
            work.clientActionId,
            dispatchesGuardedDelete: true,
          ))!;
          await repo.finishConversationMutation(
            attempt,
            outcome: remoteRejected
                ? HermesConversationOutcome.rejected
                : remoteUncertain
                ? HermesConversationOutcome.unknown
                : HermesConversationOutcome.accepted,
            descriptor: HermesConversationSnapshotEntry(
              address: const HermesConversationAddress(
                gatewayId: _gateway,
                rootChannelId: _root,
                remoteConversationId: _root,
              ),
              threadId: null,
              legacyChannelId: _root,
              parentConversationId: null,
              title: null,
              origin: HermesConversationOrigin.legacy,
              jobId: null,
              deleted: true,
              createdAt: row.createdAt,
              updatedAt: row.updatedAt,
              revision: 2,
            ),
          );
        }

        await tester.pumpWidget(
          createTestApp(
            overrides: [
              ...setup.overrides.where(
                (override) => !menu || override.origin != databaseProvider,
              ),
              if (menu) databaseProvider.overrideWithValue(db),
              localDataIdentityProvider.overrideWith(_Identity.new),
              conversationListPortProvider.overrideWith(
                (ref) => BoundConversationListPort(ref),
              ),
              hermesMessengerRepositoryProvider.overrideWithValue(repo),
              hermesE2eRepositoryProvider.overrideWithValue(repo),
              hermesConversationUsesE2eProvider.overrideWithValue(
                (_) async => pinned,
              ),
              hermesRelayLocalDeviceIdProvider.overrideWith(
                (_) async => _recipient,
              ),
              hermesRelaySessionProvider.overrideWith((_) async => null),
              data.conversationListActionsProvider.overrideWith(
                (ref) => data.ConversationListActions(
                  ref.read(data.conversationListProjectionProvider),
                  repo,
                  flush,
                  canWaitForDeleteAdmission: () => true,
                  now: tester.binding.clock.now,
                ),
              ),
            ],
            child: Builder(
              builder: (context) => MediaQuery(
                data: MediaQuery.of(
                  context,
                ).copyWith(disableAnimations: scenario == 'reduced motion'),
                child: Navigator(
                  key: navigator,
                  onGenerateRoute: (_) => MaterialPageRoute<void>(
                    builder: (_) => Scaffold(
                      body: Consumer(
                        builder: (context, ref, _) {
                          if (menu) {
                            return TextButton(
                              onPressed: () => showConversationContextMenu(
                                context,
                                ref,
                                const Offset(80, 80),
                                row,
                                AppLocalizations.of(context)!,
                              ),
                              child: const Text('Chat menu'),
                            );
                          }
                          if (!projected) {
                            return TextButton(
                              onPressed: () => deleteConversation(
                                context,
                                ref,
                                row,
                                AppLocalizations.of(context)!,
                              ),
                              child: const Text('Delete'),
                            );
                          }
                          return ProjectedConversationRow(
                            item: ConversationListItem(
                              localConversationId: bound.conversationId,
                              kind: ConversationKind.hermesRelay,
                              title: row.title,
                              engineLabel: 'Hermes',
                              activityAt: row.updatedAt,
                              createdAt: row.updatedAt,
                              preview: null,
                              unread: false,
                              archived: false,
                              availability:
                                  ConversationListAvailability.unknown,
                              origin: ConversationListOrigin.user,
                              pendingMutation: null,
                            ),
                            metadata: row,
                            now: DateTime.now(),
                            onTap: () {},
                          );
                        },
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        if (projected) {
          await tester.longPress(find.text(row.title));
          await tester.pumpAndSettle();
        }
        if (menu) {
          await tester.tap(find.text('Chat menu'));
          await tester.pumpAndSettle();
        }
        await tester.tap(find.text('Delete'));
        await tester.pumpAndSettle();
        if (projected || menu) {
          await tester.tap(find.text('Delete').last);
          await tester.pump();
          if (menu) {
            unawaited(
              navigator.currentState!.pushReplacement(
                MaterialPageRoute<void>(
                  builder: (_) => const Scaffold(body: Text('Destination')),
                ),
              ),
            );
            await tester.pumpAndSettle();
            details.release.complete();
            await tester.pumpAndSettle();
          } else {
            await tester.pumpAndSettle();
          }
        }
        final scope = ProviderScope.containerOf(
          navigator.currentContext!,
          listen: false,
        );
        final unreachable = find.textContaining(
          "Check that it's online, then try again.",
        );
        Iterable<String> waitEvents() => logs.where(
          (line) =>
              line.contains('operation=wait_delete_conversation_admission'),
        );
        Iterable<String> failures() => logs.where(
          (line) =>
              line.contains('event=chat.conversation_delete.failed') ||
              line.contains('ui.hermes_chat_action.failed'),
        );
        final arriving = scenario.startsWith('navigation');

        if (immediate) {
          expect(waitEvents(), isEmpty);
          expect(flushes, 0);
          expect(
            (await db.select(db.conversations).getSingle()).isDeleted,
            isFalse,
          );
          expect(find.text('Retry'), pinned ? findsOneWidget : findsNothing);
          expect(switch (scenario) {
            'already deleting' => find.text(
              'This chat is already being deleted.',
            ),
            'earlier change' => find.text(
              "An earlier change to this chat is still finishing. Try again when it's done.",
            ),
            _ => unreachable,
          }, findsOneWidget);
          expect(
            find.byType(pinned ? MaterialBanner : SnackBar),
            findsOneWidget,
          );
          expect(failures().join(), isNot(contains('private-')));
          await unmount();
          return;
        }

        expect(
          scope.read(conversationDeletePhasesProvider)[row.id],
          ConversationDeletePhase.waitingForAdmission,
        );
        expect(scope.read(conversationListSendBlockedProvider(row.id)), isTrue);
        final deleting = find.bySemanticsLabel(RegExp('Deleting…'));
        if (scenario == 'reduced motion') {
          expect(
            MediaQuery.disableAnimationsOf(tester.element(deleting)),
            isTrue,
          );
        }
        if (projected) expect(deleting, findsOneWidget);
        expect(failures(), isEmpty);
        expect(unreachable, findsNothing);
        expect(flushes, 0);
        expect(await db.select(db.hermesConversationMutations).get(), isEmpty);
        if (arriving && !menu) {
          unawaited(
            navigator.currentState!.pushReplacement(
              MaterialPageRoute<void>(
                builder: (_) => const Scaffold(body: Text('Destination')),
              ),
            ),
          );
          await tester.pumpAndSettle();
          expect(find.text('Destination'), findsOneWidget);
          expect(find.text(row.title), findsNothing);
        }
        if (scenario == 'owner invalidation') {
          final closed = scope
              .read(localDataWorkAdmissionBarrierProvider)
              .closeAndWait();
          await _settleDelete(tester, scope, row.id);
          await closed;
          attach();
          await tester.pumpAndSettle();
          expect(waitEvents().join(), contains('waitOutcome=cancelled'));
          expect(failures(), isEmpty);
          expect(unreachable, findsNothing);
          expect(flushes, 0);
          expect(scope.read(conversationDeletePhasesProvider)[row.id], isNull);
          expect(
            await db.select(db.hermesConversationMutations).get(),
            isEmpty,
          );
          await unmount();
          return;
        }
        Future<void>? secondTap;
        if (scenario == 'qualified attach') {
          secondTap = scope
              .read(conversationCommandsProvider)
              .delete(row.id, kind: ConversationKind.hermesRelay);
          expect(
            waitEvents().where((line) => line.contains('.started')),
            hasLength(1),
          );
        }
        await tester.pump(const Duration(seconds: 3));
        if (heals) {
          applySnapshot();
          await tester.pumpAndSettle();
          expect(flushes, 0);
          expect(
            await db.select(db.hermesConversationMutations).get(),
            isEmpty,
          );
          attach();
          await _settleDelete(tester, scope, row.id);
          await secondTap;
          expect(waitEvents().join(), contains('waitOutcome=ready'));
          expect(
            waitEvents().where((line) => line.contains('waitOutcome=')),
            hasLength(1),
          );
          expect(scope.read(conversationDeletePhasesProvider)[row.id], isNull);
          expect(flushes, 1);
          final mutation = await db
              .select(db.hermesConversationMutations)
              .getSingle();
          if (remoteRejected || remoteUncertain) {
            expect(
              mutation.lastOutcome,
              remoteRejected ? 'rejected' : 'unknown',
            );
            expect(
              (await db.select(db.conversations).getSingle()).isDeleted,
              isFalse,
            );
            if (remoteRejected) {
              expect(find.text('Destination'), findsOneWidget);
              expect(find.byType(MaterialBanner), findsOneWidget);
              expect(find.text('Retry'), findsNothing);
              expect(failures(), isNotEmpty);
            } else {
              expect(
                find.text('Not confirmed. Check the chat before trying again.'),
                findsAtLeastNWidgets(1),
              );
              expect(
                logs.join(),
                contains(
                  'event=ui.hermes_chat_action.degraded operation=delete_relay_conversation',
                ),
              );
            }
            await unmount();
            return;
          }
          expect(mutation.lastOutcome, 'accepted');
          expect(
            (await db.select(db.conversations).getSingle()).isDeleted,
            isTrue,
          );
          expect(
            (await db.select(db.hermesChannelBindings).getSingle())
                .remoteDeletedAt,
            isNotNull,
          );
          expect(await db.select(db.hermesGatewayAccounts).get(), hasLength(1));
          expect(failures(), isEmpty);
          expect(find.byType(MaterialBanner), findsNothing);
          if (arriving) expect(find.byType(SnackBar), findsNothing);
          await unmount();
          return;
        }
        if (scenario == 'second retire') {
          attach();
          repo.setConversationAdmission(_gateway, null);
          repo.deleteAdmissions.publish(_gateway, null);
          await tester.pumpAndSettle();
          expect(flushes, 0);
        }
        await tester.pump(const Duration(seconds: 3));
        expect(unreachable, findsNothing);
        await tester.pump(const Duration(seconds: 2));
        await _settleDelete(tester, scope, row.id);
        expect(waitEvents().join(), contains('waitOutcome=timed_out'));
        expect(
          waitEvents().where((line) => line.contains('waitOutcome=')),
          hasLength(1),
        );
        expect(failures().join(), contains('stage=conversation_admission'));
        expect(
          failures().join(),
          contains('reason=conversation_threads_unavailable'),
        );
        expect(failures().join(), isNot(contains(_privateTitle)));
        expect(unreachable, findsOneWidget);
        expect(deleting, findsNothing);
        expect(scope.read(conversationDeletePhasesProvider)[row.id], isNull);
        expect(
          scope.read(conversationListSendBlockedProvider(row.id)),
          isFalse,
        );
        expect(
          (await db.select(db.conversations).getSingle()).isDeleted,
          isFalse,
        );
        expect(await db.select(db.hermesConversationMutations).get(), isEmpty);
        attach();
        await tester.pumpAndSettle();
        expect(flushes, 0);
        final retry = find.widgetWithText(TextButton, 'Retry');
        expect(tester.getSize(retry).height, greaterThanOrEqualTo(44));
        await tester.tap(retry);
        await tester.pump();
        await _settleDelete(tester, scope, row.id);
        expect(flushes, 1);
        expect(
          (await db.select(db.conversations).getSingle()).isDeleted,
          isTrue,
        );
        await unmount();
      });
    }
  }
}
