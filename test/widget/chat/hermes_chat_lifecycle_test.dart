// SPDX-License-Identifier: MIT
import 'package:unboundchat/features/e2e/data/agent_profile_provider.dart';
import 'package:unboundchat/features/hermes/hermes_conversation_address.dart';
import 'dart:async';
import 'package:drift/drift.dart' show Value;
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/config/interaction_budgets.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/chat/presentation/providers/conversation_list_ports.dart';
import 'package:unboundchat/features/chat/presentation/providers/conversation_port_bindings.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/presentation/screens/chat_screen.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_chat_input.dart';
import 'package:unboundchat/features/hermes/hermes_management_models.dart';
import 'package:unboundchat/features/hermes/data/hermes_simple_mode_notice_store.dart';
import 'package:unboundchat/services/hermes/hermes_relay_providers.dart';
import 'package:unboundchat/features/hermes/hermes_management_repository.dart';
import 'package:unboundchat/features/hermes/hermes_messenger.dart';
import 'package:unboundchat/features/hermes/hermes_messenger_provider.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/shared/widgets/app_canvas.dart';

import '../../helpers/test_app.dart';
import 'helpers/hermes_rich_interaction_fixture.dart';
import 'helpers/hermes_rich_message_fixture.dart';

class _RestoreRemote extends Fake
    implements
        HermesManagementRemoteRepository,
        HermesManagementRemoteOperation {
  final release = Completer<void>();
  bool fail = false;
  int calls = 0;
  Future<void> Function()? onSynchronize;
  @override
  HermesManagementRemoteOperation beginOperation() => this;
  @override
  Future<HermesRemoteManagementChannel> setArchived({
    required String gatewayId,
    required String channelId,
    required bool archived,
  }) async {
    calls++;
    expect(gatewayId, 'rich-gateway');
    expect(channelId, 'rich-channel');
    expect(archived, isFalse);
    await release.future;
    if (fail) throw StateError('synthetic_restore_failure');
    return HermesRemoteManagementChannel(
      gatewayId: gatewayId,
      channelId: channelId,
      displayName: 'fixture',
      archived: false,
      home: false,
      createdAt: DateTime.utc(2026),
    );
  }

  @override
  Future<HermesRemoteManagementTopology> refresh() async =>
      HermesRemoteManagementTopology(const []);
  @override
  Future<bool> synchronizeRuntime() async {
    await onSynchronize?.call();
    return true;
  }

  @override
  void close() {}
}

class _LocalRestorePort extends Fake implements ConversationListPort {
  _LocalRestorePort(this.outcome);
  final String outcome;
  final release = Completer<ConversationMutationOutcome>();
  @override
  Future<ConversationMutationOutcome> setArchived(int id, bool archived) async {
    expect(archived, isFalse);
    if (outcome == 'failed') throw StateError('private_local_restore_detail');
    if (outcome == 'timed_out') return release.future;
    return ConversationMutationOutcome.values.byName(outcome);
  }
}

void main() {
  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    await initTestPreferences(
      values: {HermesSimpleModeNoticeStore.storageKey: true},
    );
  });
  testWidgets('unavailable OpenClaw native action uses its name and logs', (
    tester,
  ) async {
    final fixture = await HermesRichTestFixture.create(tester: tester);
    addTearDown(fixture.dispose);
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          ...hermesRichOverrides(
            fixture,
            fixture.repository,
            fixture.repository,
          ),
          cachedAgentProfilesProvider.overrideWithValue(const {
            'rich-gateway': AgentProfile(
              engine: AgentEngineKind.openclaw,
              displayName: 'studio',
              state: AgentProfileState.ready,
              capabilities: AgentCapabilities.openclaw,
            ),
          }),
          hermesNativeControlsRepositoryProvider.overrideWithValue(null),
          hermesNativeConversationAddressProvider.overrideWith(
            (ref, id) async => const HermesConversationAddress(
              gatewayId: 'rich-gateway',
              rootChannelId: 'rich-channel',
              remoteConversationId: 'thread',
            ),
          ),
        ],
        child: withoutMotion(
          AppCanvas(child: ChatScreen(conversationId: fixture.conversation.id)),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('hermes-actions-button')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Rename'));
    await tester.pumpAndSettle();
    expect(
      find.text('studio could not complete this action right now.'),
      findsOneWidget,
    );
    expect(logs.join(), contains('operation=agent_native_control'));
    expect(logs.join(), contains('errorCode=agent_selection_unavailable'));
    expect(logs.join(), contains('errorRuntimeType=StateError'));
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
  });

  for (final locallyArchived in [false, true]) {
    for (final fail in [false, true]) {
      testWidgets(
        'server archive restores fail=$fail locallyArchived=$locallyArchived',
        (tester) async {
          final fixture = await HermesRichTestFixture.create(tester: tester);
          addTearDown(fixture.dispose);
          await fixture.repository.applyTopologySnapshot(
            const HermesTopologySnapshot(
              localDeviceId: '11111111-1111-4111-8111-111111111111',
              gateways: [
                HermesTopologyGateway(
                  gatewayId: 'rich-gateway',
                  channels: [
                    HermesTopologyChannel(
                      channelId: 'rich-channel',
                      displayName: 'fixture',
                      archived: true,
                    ),
                  ],
                ),
              ],
            ),
          );
          if (locallyArchived) {
            await fixture.db
                .into(fixture.db.conversationListStates)
                .insert(
                  ConversationListStatesCompanion.insert(
                    conversationId: Value(fixture.conversation.id),
                    archivedAt: Value(DateTime.utc(2026)),
                  ),
                );
          }
          final remote = _RestoreRemote()
            ..fail = fail
            ..onSynchronize = () async {
              if (fail) return;
              await fixture.repository.applyTopologySnapshot(
                const HermesTopologySnapshot(
                  localDeviceId: '11111111-1111-4111-8111-111111111111',
                  gateways: [
                    HermesTopologyGateway(
                      gatewayId: 'rich-gateway',
                      channels: [
                        HermesTopologyChannel(
                          channelId: 'rich-channel',
                          displayName: 'fixture',
                          archived: false,
                        ),
                      ],
                    ),
                  ],
                ),
              );
            };
          final logs = <String>[];
          AppLogger.instance.installSessionSink(logs.add);
          addTearDown(AppLogger.instance.clearSessionSink);
          await tester.pumpWidget(
            createTestApp(
              overrides: [
                ...hermesRichOverrides(
                  fixture,
                  fixture.repository,
                  fixture.repository,
                ),
                conversationListPortProvider.overrideWith(
                  (ref) => BoundConversationListPort(ref),
                ),
                hermesManagementAccessProvider.overrideWithValue(
                  HermesManagementAccess.ready,
                ),
                hermesManagementRemoteRepositoryProvider.overrideWithValue(
                  remote,
                ),
              ],
              child: withoutMotion(
                AppCanvas(
                  child: ChatScreen(conversationId: fixture.conversation.id),
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();
          expect(find.text('This chat is archived.'), findsOneWidget);
          final button = find.byKey(
            const ValueKey('hermes-availability-action'),
          );
          expect(find.text('Restore'), findsOneWidget);
          await tester.tap(button);
          await tester.pumpAndSettle();
          expect(remote.calls, 1);
          expect(tester.widget<TextButton>(button).onPressed, isNull);
          remote.release.complete();
          await tester.pumpAndSettle();
          expect(
            tester
                .widget<HermesChatInput>(find.byType(HermesChatInput))
                .disabledActionBusy,
            isFalse,
          );
          expect(logs.join(), contains('ui.hermes_chat_action.started'));
          expect(
            logs.join(),
            contains(
              fail
                  ? 'ui.hermes_chat_action.degraded'
                  : 'ui.hermes_chat_action.ok',
            ),
          );
          if (!fail) {
            expect(find.text('This chat is archived.'), findsNothing);
            expect(find.text('Restore'), findsNothing);
            expect(
              tester
                  .widget<HermesChatInput>(find.byType(HermesChatInput))
                  .enabled,
              isTrue,
            );
          }
          if (locallyArchived) {
            expect(
              (await fixture.db
                          .select(fixture.db.conversationListStates)
                          .getSingle())
                      .archivedAt !=
                  null,
              fail,
            );
          }
          if (fail) {
            expect(
              find.text(
                'The result is uncertain. Refresh agents before trying the action again.',
              ),
              findsOneWidget,
            );
            expect(logs.join(), contains('errorCode'));
          }
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pumpAndSettle();
        },
      );
    }
  }

  for (final outcome in [
    'confirmed',
    'missing_port',
    'failed',
    'timed_out',
    'pending',
    'unknown',
    'rejected',
  ]) {
    testWidgets('local archive Restore $outcome does not call the relay', (
      tester,
    ) async {
      final fixture = await HermesRichTestFixture.create(tester: tester);
      addTearDown(fixture.dispose);
      await fixture.db
          .into(fixture.db.conversationListStates)
          .insert(
            ConversationListStatesCompanion.insert(
              conversationId: Value(fixture.conversation.id),
              archivedAt: Value(DateTime.utc(2026)),
            ),
          );
      final remote = _RestoreRemote()..release.complete();
      final localPort = _LocalRestorePort(outcome);
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            ...hermesRichOverrides(
              fixture,
              fixture.repository,
              fixture.repository,
            ),
            if (outcome == 'failed')
              cachedAgentProfilesProvider.overrideWithValue(const {
                'rich-gateway': AgentProfile(
                  engine: AgentEngineKind.openclaw,
                  displayName: 'studio',
                  state: AgentProfileState.ready,
                  capabilities: AgentCapabilities.openclaw,
                ),
              }),
            if (outcome == 'confirmed')
              conversationListPortProvider.overrideWith(
                (ref) => BoundConversationListPort(ref),
              )
            else
              conversationListPortProvider.overrideWithValue(
                outcome == 'missing_port' ? null : localPort,
              ),
            hermesManagementAccessProvider.overrideWithValue(
              HermesManagementAccess.ready,
            ),
            hermesManagementRemoteRepositoryProvider.overrideWithValue(remote),
          ],
          child: withoutMotion(
            AppCanvas(
              child: ChatScreen(conversationId: fixture.conversation.id),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final l10n = AppLocalizations.of(
        tester.element(find.byType(HermesChatInput)),
      )!;
      expect(find.text(l10n.hermesArchivedMessage), findsOneWidget);
      expect(
        tester.widget<HermesChatInput>(find.byType(HermesChatInput)).enabled,
        isFalse,
      );
      await tester.tap(
        find.byKey(const ValueKey('hermes-availability-action')),
      );
      if (outcome == 'timed_out') {
        await tester.pump(
          InteractionBudgets.storage + const Duration(milliseconds: 1),
        );
      }
      await tester.pumpAndSettle();
      expect(remote.calls, 0);
      final state = await fixture.db
          .select(fixture.db.conversationListStates)
          .getSingle();
      expect(state.archivedAt == null, outcome == 'confirmed');
      expect(logs.join(), contains('operation=restore_local_chat'));
      if (outcome == 'confirmed') {
        expect(find.text(l10n.hermesArchivedMessage), findsNothing);
        expect(
          tester.widget<HermesChatInput>(find.byType(HermesChatInput)).enabled,
          isTrue,
        );
        expect(logs.join(), contains('ui.hermes_chat_action.ok'));
      } else {
        final uncertain =
            outcome == 'pending' ||
            outcome == 'unknown' ||
            outcome == 'timed_out';
        expect(
          find.text(
            uncertain
                ? l10n.hermesActionUncertain
                : l10n.agentProblemUnavailable(
                    outcome == 'failed' ? 'studio' : 'Agents',
                  ),
          ),
          findsOneWidget,
        );
        expect(
          logs.join(),
          contains(
            outcome == 'timed_out'
                ? 'ui.hermes_chat_action.timed_out'
                : uncertain
                ? 'ui.hermes_chat_action.degraded'
                : 'ui.hermes_chat_action.failed',
          ),
        );
        expect(logs.join(), contains('errorCode='));
      }
      expect(logs.join(), isNot(contains('private_local_restore_detail')));
      if (outcome == 'timed_out') {
        localPort.release.complete(ConversationMutationOutcome.confirmed);
        await tester.pumpAndSettle();
        expect(
          logs.join(),
          isNot(
            contains('ui.hermes_chat_action.ok operation=restore_local_chat'),
          ),
        );
      }
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    });
  }

  for (final timedOut in [false, true]) {
    testWidgets(
      'local archive read error is visible and logged timedOut=$timedOut',
      (tester) async {
        final fixture = await HermesRichTestFixture.create(tester: tester);
        addTearDown(fixture.dispose);
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        await tester.pumpWidget(
          createTestApp(
            overrides: [
              ...hermesRichOverrides(
                fixture,
                fixture.repository,
                fixture.repository,
              ),
              hermesChatLocallyArchivedProvider.overrideWith(
                (ref, id) => Stream<bool>.error(
                  timedOut
                      ? TimeoutException('private_archive_flag_detail')
                      : StateError('private_archive_flag_detail'),
                ),
              ),
            ],
            child: withoutMotion(
              AppCanvas(
                child: ChatScreen(conversationId: fixture.conversation.id),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final input = tester.widget<HermesChatInput>(
          find.byType(HermesChatInput),
        );
        final l10n = AppLocalizations.of(
          tester.element(find.byType(HermesChatInput)),
        )!;
        expect(input.enabled, isFalse);
        expect(
          find.text(l10n.agentUnavailableMessage('Hermes')),
          findsOneWidget,
        );
        expect(logs.join(), contains('operation=load_local_archive'));
        expect(
          logs.join(),
          contains(
            timedOut
                ? 'errorCode=remote_operation_outcome_unknown_unclassified'
                : 'errorCode=async_read_failed',
          ),
        );
        expect(
          logs.join(),
          contains(
            timedOut
                ? 'ui.hermes_chat_action.timed_out'
                : 'ui.hermes_chat_action.failed',
          ),
        );
        expect(logs.join(), contains('errorRuntimeType='));
        expect(logs.join(), isNot(contains('private_archive_flag_detail')));
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
      },
    );
  }
  testWidgets('archive-state timeout stays unknown and never calls the relay', (
    tester,
  ) async {
    final fixture = await HermesRichTestFixture.create(tester: tester);
    addTearDown(fixture.dispose);
    await fixture.repository.applyTopologySnapshot(
      const HermesTopologySnapshot(
        localDeviceId: '11111111-1111-4111-8111-111111111111',
        gateways: [
          HermesTopologyGateway(
            gatewayId: 'rich-gateway',
            channels: [
              HermesTopologyChannel(
                channelId: 'rich-channel',
                displayName: 'fixture',
                archived: true,
              ),
            ],
          ),
        ],
      ),
    );
    final states = StreamController<bool>();
    final remote = _RestoreRemote()..release.complete();
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          ...hermesRichOverrides(
            fixture,
            fixture.repository,
            fixture.repository,
          ),
          hermesChatLocallyArchivedProvider.overrideWith(
            (ref, id) => states.stream,
          ),
          hermesManagementAccessProvider.overrideWithValue(
            HermesManagementAccess.ready,
          ),
          hermesManagementRemoteRepositoryProvider.overrideWithValue(remote),
        ],
        child: withoutMotion(
          AppCanvas(child: ChatScreen(conversationId: fixture.conversation.id)),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final l10n = AppLocalizations.of(
      tester.element(find.byType(HermesChatInput)),
    )!;
    await tester.tap(find.byKey(const ValueKey('hermes-availability-action')));
    await tester.pump(
      InteractionBudgets.storage + const Duration(milliseconds: 1),
    );
    await tester.pumpAndSettle();
    expect(remote.calls, 0);
    expect(find.text(l10n.hermesActionUncertain), findsOneWidget);
    expect(logs.join(), contains('ui.hermes_chat_action.timed_out'));
    expect(logs.join(), contains('errorCode='));
    expect(
      tester
          .widget<HermesChatInput>(find.byType(HermesChatInput))
          .disabledActionBusy,
      isFalse,
    );
    states.add(true);
    await tester.pumpAndSettle();
    expect(remote.calls, 0);
    await states.close();
    await tester.pumpAndSettle();
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
  });
}
