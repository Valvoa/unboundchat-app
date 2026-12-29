// SPDX-License-Identifier: MIT
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/features/models/presentation/providers/picker_agent_prefs.dart';
import 'package:unboundchat/features/models/presentation/widgets/model_picker_agents.dart';
import 'package:unboundchat/features/chat/domain/conversation_list_item.dart';
import 'package:unboundchat/features/chat/domain/engine_ref.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_engine_ports.dart';
import 'package:unboundchat/features/hermes/hermes_interactive_messenger.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_chat_header.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_chat_input.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_prompt_card.dart';
import 'package:unboundchat/features/hermes/hermes_prompt.dart';
import 'package:unboundchat/features/e2e/presentation/widgets/agent_identity_scope.dart';
import 'package:unboundchat/features/e2e/presentation/widgets/openclaw_approval_note.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/test_app.dart';

class _Favorites extends PickerFavoriteAgents {
  @override
  Set<String> build() => {};
}

AgentProfile profile({
  AgentEngineKind engine = AgentEngineKind.openclaw,
  String? name = 'studio',
  AgentProfileState state = AgentProfileState.ready,
}) => AgentProfile(
  engine: engine,
  displayName: name,
  state: state,
  approvalRequestId: state == AgentProfileState.approvalRequired
      ? 'req_123'
      : null,
  capabilities: engine == AgentEngineKind.hermes
      ? AgentCapabilities.hermes
      : AgentCapabilities.openclaw,
);

Widget identity(AgentProfile profile, Widget child) =>
    AgentIdentityScope(profile: profile, name: profile.label, child: child);

void main() {
  setUpAll(loadDesignGoldenFonts);
  setUp(initTestPreferences);

  for (final engine in AgentEngineKind.values) {
    testWidgets(
      '$engine picker row preserves the name and engine availability',
      (tester) async {
        final agent = ChatAgentEngine(
          engine: HermesEngine(gatewayId: 'studio', kind: engine),
          label: 'studio',
          availability: ConversationListAvailability.available,
          canCreateDraft: true,
        );
        Object? selected;
        await tester.pumpWidget(
          createTestApp(
            overrides: [
              pickerFavoriteAgentsProvider.overrideWith(_Favorites.new),
            ],
            child: Scaffold(
              body: ModelPickerAgentRow(
                agent: agent,
                enabled: true,
                onSelected: (engine) => selected = engine,
              ),
            ),
          ),
        );
        final engineName = engine == AgentEngineKind.openclaw
            ? 'OpenClaw'
            : 'Hermes';
        expect(find.text('$engineName · Available'), findsOneWidget);
        expect(
          find.byKey(const ValueKey('engine-agent-rename-studio')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('engine-agent-favorite-studio')),
          findsOneWidget,
        );
        await tester.tap(find.text('studio'));
        expect(selected, agent.engine);
      },
    );

    testWidgets(
      '$engine header keeps conversation title and engine capabilities',
      (tester) async {
        final p = profile(engine: engine);
        await tester.pumpWidget(
          createTestApp(
            overrides: const [],
            child: Scaffold(
              body: identity(
                p,
                HermesChatHeader(
                  title: 'Conversation',
                  engineLabel: 'Catalog agent name',
                  onControlSelected: (_) {},
                ),
              ),
            ),
          ),
        );
        expect(find.text('Conversation'), findsOneWidget);
        expect(find.text('${p.engineName} · studio'), findsNothing);
        expect(find.text('${p.engineName} · Catalog agent name'), findsNothing);
        expect(find.text(p.engineName[0]), findsOneWidget);
        await tester.tap(find.byKey(const ValueKey('hermes-actions-button')));
        await tester.pumpAndSettle();
        final l10n = AppLocalizations.of(
          tester.element(find.byType(HermesChatHeader)),
        )!;
        expect(find.text(l10n.rename), findsOneWidget);
        for (final text in [
          l10n.hermesControlBranchHere,
          l10n.hermesControlCheckpoints,
          l10n.hermesControlModel,
        ]) {
          expect(
            find.text(text),
            engine == AgentEngineKind.hermes ? findsOneWidget : findsNothing,
          );
        }
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets('$engine header tap obeys model-switch capability', (
      tester,
    ) async {
      await tester.pumpWidget(
        createTestApp(
          overrides: const [],
          child: Scaffold(
            body: Builder(
              builder: (context) => identity(
                profile(engine: engine),
                HermesChatHeader(
                  title: 'Conversation',
                  onEnginePicker: () => showDialog<void>(
                    context: context,
                    builder: (_) => const AlertDialog(content: Text('Chooser')),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Conversation'));
      await tester.pumpAndSettle();
      expect(
        find.text('Chooser'),
        engine == AgentEngineKind.hermes ? findsOneWidget : findsNothing,
      );
    });

    for (final name in ['studio', null, '']) {
      testWidgets('$engine approval uses name $name and offered choices only', (
        tester,
      ) async {
        final p = profile(engine: engine, name: name);
        final answered = <String>[];
        await tester.pumpWidget(
          createTestApp(
            overrides: const [],
            child: Scaffold(
              body: identity(
                p,
                HermesPromptCard(
                  promptLocalMessageId: 1,
                  promptOwner: Object(),
                  prompt: HermesPrompt(
                    body: 'Server request',
                    promptId: 'abcdef.12345678',
                    kind: HermesPromptKind.approval,
                    options: const [
                      HermesPromptOption(
                        id: 'deny',
                        label: 'Deny',
                        style: HermesPromptOptionStyle.danger,
                      ),
                      HermesPromptOption(
                        id: 'once',
                        label: 'Allow once',
                        style: HermesPromptOptionStyle.primary,
                      ),
                    ],
                    state: HermesPromptState.open,
                    ownerEvidence: HermesPromptOwnerEvidence.matching,
                    selectedOptionId: null,
                  ),
                  onAnswer: (_, option) async {
                    answered.add(option);
                    return const HermesPromptAnswerActionResult(
                      state: HermesPromptAnswerActionState.submitted,
                    );
                  },
                ),
              ),
            ),
          ),
        );
        expect(find.text('${p.label} needs your approval'), findsOneWidget);
        expect(
          find.byKey(const ValueKey('hermes-prompt-option-always')),
          findsNothing,
        );
        expect(
          tester.getTopLeft(find.text('Deny')).dx,
          lessThan(tester.getTopLeft(find.text('Allow once')).dx),
        );
        await tester.tap(find.text('Deny'));
        await tester.pumpAndSettle();
        expect(answered, ['deny']);
      });
    }

    testWidgets('$engine slash help and autocomplete follow policy', (
      tester,
    ) async {
      await tester.pumpWidget(
        createTestApp(
          overrides: const [],
          child: Scaffold(
            body: identity(
              profile(engine: engine),
              HermesChatInput(onSend: (_) async {}),
            ),
          ),
        ),
      );
      final hermes = engine == AgentEngineKind.hermes;
      expect(
        find.byKey(const ValueKey('hermes-command-help-button')),
        hermes ? findsOneWidget : findsNothing,
      );
      await tester.tap(find.byType(TextField));
      await tester.enterText(find.byType(TextField), '/');
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('hermes-command-autocomplete')),
        hermes ? findsOneWidget : findsNothing,
      );
    });
  }

  testWidgets('old connector keeps Hermes controls and logs defaults', (
    tester,
  ) async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    await tester.pumpWidget(
      createTestApp(
        overrides: [cachedAgentProfilesProvider.overrideWithValue(const {})],
        child: const Scaffold(
          body: AgentIdentityHost(
            gatewayId: 'old',
            child: HermesChatHeader(title: 'Old connector'),
          ),
        ),
      ),
    );
    expect(find.text('Old connector'), findsOneWidget);
    expect(find.text('Hermes · Hermes'), findsNothing);
    expect(
      logs.any(
        (line) =>
            line.contains('agent_presentation_policy') &&
            line.contains('branch=true') &&
            line.contains('slashCommands=true'),
      ),
      isTrue,
    );
  });

  testWidgets('approval status is amber and header opens its agent', (
    tester,
  ) async {
    var taps = 0;
    final p = profile(state: AgentProfileState.approvalRequired);
    final semantics = tester.ensureSemantics();

    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: Scaffold(
          body: identity(
            p,
            HermesChatHeader(title: 'Conversation', onOpenAgent: () => taps++),
          ),
        ),
      ),
    );
    expect(find.text('Waiting for your approval'), findsOneWidget);
    final status = tester.widget<Text>(find.text('Waiting for your approval'));
    expect(
      status.style!.color,
      tester.element(find.byType(HermesChatHeader)).chroma.warning,
    );
    expect(find.bySemanticsLabel(RegExp('Agents')), findsOneWidget);
    expect(find.text('Conversation'), findsOneWidget);
    expect(find.text('OpenClaw · studio'), findsNothing);
    await tester.tap(find.text('Conversation'));
    expect(taps, 1);
    semantics.dispose();
  });

  for (final failure in [false, true]) {
    testWidgets('approval Copy failure=$failure is accessible and logged', (
      tester,
    ) async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      String? copied;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            if (failure) throw PlatformException(code: 'clipboard_unavailable');
            copied = (call.arguments as Map)['text'] as String;
          }
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );
      final semantics = tester.ensureSemantics();

      await tester.pumpWidget(
        createTestApp(
          overrides: const [],
          child: const Scaffold(
            body: OpenClawApprovalNote(requestId: 'req_123'),
          ),
        ),
      );
      expect(find.bySemanticsLabel('Copy approval command'), findsOneWidget);
      await tester.tap(find.text('Copy'));
      await tester.pumpAndSettle();
      if (failure) {
        expect(
          logs.any(
            (line) =>
                line.contains('clipboard_write_failed') &&
                line.contains('errorType='),
          ),
          isTrue,
        );
      } else {
        expect(copied, 'openclaw devices approve req_123');
        expect(
          logs.any((line) => line.contains('ui.manual_pair_copy.ok')),
          isTrue,
        );
      }
      semantics.dispose();
    });
  }

  for (final brightness in Brightness.values) {
    testWidgets('OpenClaw approval header ${brightness.name} phone golden', (
      tester,
    ) async {
      prepareDesignGoldenViewport(tester, DesignGoldenFormFactor.mobile);
      await pumpDesignGolden(
        tester,
        brightness: brightness,
        formFactor: DesignGoldenFormFactor.mobile,
        home: Scaffold(
          body: Column(
            children: [
              identity(
                profile(state: AgentProfileState.approvalRequired),
                RepaintBoundary(
                  key: const ValueKey('openclaw-header-golden'),
                  child: HermesChatHeader(
                    title: 'Conversation',
                    onOpenAgent: () {},
                  ),
                ),
              ),
            ],
          ),
        ),
      );
      await tester.pumpAndSettle();
      await expectLater(
        find.byKey(const ValueKey('openclaw-header-golden')),
        matchesGoldenFile(
          'goldens/openclaw_header_${brightness.name}_mobile.png',
        ),
      );
    });
  }
}
