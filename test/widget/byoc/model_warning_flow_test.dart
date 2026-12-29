// SPDX-License-Identifier: MIT
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/byoc/data/model_access_evidence_provider.dart';
import 'package:unboundchat/features/byoc/domain/byoc_setup.dart';
import 'package:unboundchat/features/byoc/domain/model_access_choice.dart';
import 'package:unboundchat/features/chat/domain/conversation_list_item.dart';
import 'package:unboundchat/features/chat/domain/engine_ref.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_engine_ports.dart';
import 'package:unboundchat/features/chat/presentation/screens/new_agent_chat_screen.dart';
import 'package:unboundchat/features/chat/presentation/widgets/agent_model_access_notice.dart';
import 'package:unboundchat/features/e2e/data/agent_credentials_provider.dart';
import 'package:unboundchat/features/e2e/data/agent_profile_provider.dart';
import 'package:unboundchat/features/e2e/data/e2e_gateway_providers.dart';
import 'package:unboundchat/features/hermes/agent_display_name_provider.dart';
import 'package:unboundchat/features/hermes/presentation/screens/hermes_model_access_page.dart';
import 'package:unboundchat/features/settings/presentation/widgets/dialog_primitives.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/byoc/byoc_models.dart';
import 'package:unboundchat/services/byoc/provisioning_state.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import 'package:unboundchat/shared/providers/connectivity_provider.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/model_access_fake.dart';
import '../../helpers/test_app.dart' show initTestPreferences;
import '../../unit/features/byoc/fixtures.dart';
import 'byoc_setup_screen_test.dart' show pumpSetup, loadPreviewFonts;

const _gateway = 'gw-warning';
const _engine = HermesEngine(gatewayId: _gateway);

Future<void> _capture(WidgetTester tester, Finder finder, String name) async {
  if (Platform.environment['MODELSET_CAPTURE'] != '1') return;
  final boundary = tester.renderObject<RenderRepaintBoundary>(finder);
  await tester.runAsync(() async {
    final picture = await boundary.toImage(pixelRatio: 1);
    try {
      final bytes = await picture.toByteData(format: ui.ImageByteFormat.png);
      final file = File('build/modelset-shots/$name.png');
      await file.parent.create(recursive: true);
      await file.writeAsBytes(bytes!.buffer.asUint8List());
    } finally {
      picture.dispose();
    }
  });
}

ModelAccessChoice _evidence() =>
    ModelAccessChoice(
      kind: ModelAccessKind.openRouterKey,
      provider: 'openrouter',
      requestId: 'ab' * 16,
      defaultRequestId: 'cd' * 16,
      modelId: 'representative/model',
    ).complete(
      state: ModelAccessState.savedUnverified,
      reason: 'no_credit',
      at: DateTime.utc(2026, 10, 29),
    );

void main() {
  setUpAll(loadPreviewFonts);
  // The new agent chat reads the shared new-chat draft from preferences.
  setUp(initTestPreferences);
  for (final diagnostic in {
    AgentCredentialsFailure.unreachable: (
      'degraded',
      'agent_credentials_unreachable',
    ),
    AgentCredentialsFailure.timedOut: ('timed_out', 'provider_timeout'),
    AgentCredentialsFailure.keyRejected: (
      'failed',
      'provider_authentication_failed',
    ),
  }.entries) {
    testWidgets('chat warning preserves ${diagnostic.key} diagnosis', (
      tester,
    ) async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final store = MemoryModelStore()..choices[_gateway] = _evidence();
      final fake = FakeModelCredentials()..failure = diagnostic.key;
      await pumpDesignGolden(
        tester,
        tickerModeEnabled: true,
        home: const Scaffold(body: AgentModelAccessNotice(gatewayId: _gateway)),
        brightness: Brightness.light,
        formFactor: DesignGoldenFormFactor.mobile,
        overrides: [
          modelAccessEvidenceStoreProvider.overrideWithValue(store),
          agentCredentialsClientProvider(
            _gateway,
          ).overrideWithValue(fake.client),
        ],
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('agent-model-warning')), findsOneWidget);
      final terminal = logs.where(
        (line) => line.contains('operation=model_warning_verify '),
      );
      expect(terminal, hasLength(1));
      expect(
        terminal.single,
        allOf(
          contains('event=api.agent_credentials.${diagnostic.value.$1}'),
          contains('errorCode=${diagnostic.value.$2}'),
          contains('errorRuntimeType='),
        ),
      );
    });
  }
  for (final brightness in Brightness.values) {
    testWidgets('completion NoCredit warning ${brightness.name}', (
      tester,
    ) async {
      final fixture = SetupFixture();
      const operationId = '1234567890abcdef1234567890abcdef';
      fixture.store.state = ProvisioningState(
        plan: ProvisioningPlan(
          operationId: operationId,
          provider: ByocProvider.hetzner,
          location: 'fsn1',
          serverType: 'cx23',
          image: 'ubuntu-24.04',
        ),
      );
      fixture.modelStore.choices[operationId] = ModelAccessChoice(
        kind: ModelAccessKind.openRouterKey,
        provider: 'openrouter',
        modelId: 'representative/model',
        requestId: 'ab' * 16,
        defaultRequestId: 'cd' * 16,
      );
      fixture.modelStore.keys[operationId] = 'fixture-key';
      final fake = FakeModelCredentials();
      final controller = fixture.controller(modelClient: fake.client);
      addTearDown(controller.dispose);
      await controller.initialize();
      await controller.validateToken('fixture-cloud', remember: false);
      await controller.confirmCreate(confirmed: true);
      expect(controller.stage, SetupStage.done);
      var chats = 0;
      await pumpSetup(
        tester,
        controller,
        brightness: brightness,
        reducedMotion: true,
        onConversations: () => chats++,
      );
      final root = find.byKey(const ValueKey('byoc-preview'));
      await _capture(tester, root, 'completion_${brightness.name}_before');
      final operation = controller.operationId!;
      fixture.modelStore.choices[operation] = controller.modelChoice!.complete(
        state: ModelAccessState.savedUnverified,
        reason: 'no_credit',
      );
      await controller.initialize();
      await tester.pumpAndSettle();
      final l = AppLocalizations.of(tester.element(find.byType(AppCallout)))!;
      expect(find.text(l.modelVerifyNoCredit), findsOneWidget);
      expect(find.text(l.modelVerifyFixAction), findsOneWidget);
      expect(
        tester.widget<AppCallout>(find.byType(AppCallout)).tone,
        CalloutTone.warning,
      );
      await expectLater(
        root,
        matchesGoldenFile(
          'goldens/model_warning_completion_${brightness.name}_mobile.png',
        ),
      );
      await _capture(tester, root, 'completion_${brightness.name}_after');
      await tester.tap(find.byKey(const ValueKey('byoc-start-chatting')));
      expect(chats, 1);
      expect(fixture.cloud.serverCreates, 1);
    });

    for (final surface in ['chat', 'management']) {
      testWidgets('$surface NoCredit warning ${brightness.name}', (
        tester,
      ) async {
        final store = MemoryModelStore();
        final fake = FakeModelCredentials()
          ..verificationState = AgentVerificationState.noCredit;
        prepareDesignGoldenViewport(tester, DesignGoldenFormFactor.mobile);
        final home = surface == 'chat'
            ? const NewAgentChatScreen(engine: _engine)
            : const HermesModelAccessPage(gatewayId: _gateway);
        await pumpDesignGolden(
          tester,
          tickerModeEnabled: true,
          home: RepaintBoundary(
            key: const ValueKey('warning-shot'),
            child: home,
          ),
          brightness: brightness,
          formFactor: DesignGoldenFormFactor.mobile,
          overrides: [
            // Offline re-probing is a platform integration, independent of the
            // model-access warning and its visual contract.
            connectivityStreamProvider.overrideWith(
              (_) => Stream.value(NetworkStatus.online),
            ),
            isOnlineProvider.overrideWithValue(true),
            agentProfilesProvider.overrideWith((_) => Stream.value({})),
            hermesE2eGatewaysProvider.overrideWith((_) async => {}),
            agentDisplayNamesProvider.overrideWithValue({}),
            modelAccessEvidenceStoreProvider.overrideWithValue(store),
            agentCredentialsClientProvider(
              _gateway,
            ).overrideWithValue(fake.client),
            chatEngineCatalogProvider.overrideWith(
              (_) => Stream.value(
                const ChatEngineCatalog(
                  agents: [
                    ChatAgentEngine(
                      engine: _engine,
                      label: 'My agent',
                      availability: ConversationListAvailability.available,
                      canCreateDraft: true,
                    ),
                  ],
                ),
              ),
            ),
          ],
        );
        await tester.pumpAndSettle();
        final root = find.byKey(const ValueKey('warning-shot'));
        final container = ProviderScope.containerOf(tester.element(root));
        await _capture(tester, root, '${surface}_${brightness.name}_before');
        await container
            .read(modelAccessEvidenceWriterProvider(_gateway))
            .save(_evidence());
        await tester.pumpAndSettle();
        final l = AppLocalizations.of(
          tester.element(
            surface == 'chat'
                ? find.byType(NewAgentChatScreen)
                : find.byType(HermesModelAccessPage),
          ),
        )!;
        expect(find.text(l.modelVerifyNoCredit), findsOneWidget);
        await expectLater(
          root,
          matchesGoldenFile(
            'goldens/model_warning_${surface}_${brightness.name}_mobile.png',
          ),
        );
        await _capture(tester, root, '${surface}_${brightness.name}_after');
        if (surface == 'chat') {
          await tester.tap(find.text(l.modelVerifyFixAction));
          await tester.pumpAndSettle();
          expect(find.byType(HermesModelAccessPage), findsOneWidget);
          Navigator.of(
            tester.element(find.byType(HermesModelAccessPage)),
          ).pop();
          await tester.pumpAndSettle();
          fake.verificationState = AgentVerificationState.verified;
          await container
              .read(modelAccessEvidenceWriterProvider(_gateway))
              .verifyOnChatOpen(
                fake.client,
                at: DateTime.now().toUtc().add(const Duration(minutes: 11)),
              );
          await tester.pumpAndSettle();
          expect(
            find.byKey(const ValueKey('agent-model-warning')),
            findsNothing,
          );
          expect(
            store.choices[_gateway]!.deliveryState,
            ModelAccessState.verified,
          );
        }
      });
    }
  }

  testWidgets('ordinary command replies never clear model access warnings', (
    tester,
  ) async {
    final store = MemoryModelStore()..choices[_gateway] = _evidence();
    await pumpDesignGolden(
      tester,
      tickerModeEnabled: true,
      home: const Scaffold(body: AgentModelAccessNotice(gatewayId: _gateway)),
      brightness: Brightness.light,
      formFactor: DesignGoldenFormFactor.mobile,
      overrides: [
        modelAccessEvidenceStoreProvider.overrideWithValue(store),
        agentCredentialsClientProvider(_gateway).overrideWithValue(
          (FakeModelCredentials()
                ..verificationState = AgentVerificationState.noCredit)
              .client,
        ),
      ],
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('agent-model-warning')), findsOneWidget);
    expect(store.choices[_gateway]!.verificationReason, 'no_credit');
  });
}
