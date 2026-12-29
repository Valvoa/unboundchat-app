// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/scenario_keys.dart';
import 'package:unboundchat/features/agent/data/providers/agent_runtime_provider.dart';
import 'package:unboundchat/features/agent/data/runtime/agent_runtime_api.dart';
import 'package:unboundchat/features/agent/domain/runtime/runtime_route.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_input.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_input/runtime_composer_controls.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_input/runtime_composer_intent.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_input/send_slot.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/composer_card_frame.dart';

import '../../helpers/fake_agent_runtime_facade.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';
import '../../helpers/test_models.dart';
import '../../helpers/test_provider_overrides.dart';

final _l10n = AppLocalizationsEn();

Finder _key(String key) => find.byKey(ValueKey(key));
Finder get _field => find.byKey(const ValueKey(ScenarioKeys.chatInput));

void main() {
  late AppDatabase db;
  late FakeAgentRuntimeFacade facade;
  late List<Override> overrides;
  late List<String> sent;

  Future<void> setUpOverrides() async {
    await initTestPreferences(values: {'helper_transcription_enabled': false});
    final result = createTestOverrides(
      models: [testModelClaude35, testModelOpenAI, testModelReasoning],
    );
    db = result.db;
    facade = FakeAgentRuntimeFacade();
    sent = [];
    overrides = [
      ...result.overrides,
      ...streamOverrides(),
      selectedModelKeyProvider.overrideWithBuild(
        (_, notifier) => testModelClaude35.uniqueKey,
      ),
      agentRuntimeFacadeProvider.overrideWithValue(facade),
      runtimeComposerSkillsProvider.overrideWith(
        (ref) => Stream.value(const [
          RuntimeComposerSkill(
            name: 'tracker',
            description: 'Track habits and spending in CSV files',
          ),
        ]),
      ),
    ];
  }

  tearDown(() async {
    PlatformUI.debugIsDesktopOverride = null;
    await facade.dispose();
    await db.close();
  });

  Future<void> pumpComposer(
    WidgetTester tester, {
    int? conversationId,
    ThemeData? theme,
    double textScale = 1,
  }) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: overrides,
        theme: theme,
        child: MediaQuery.withClampedTextScaling(
          minScaleFactor: textScale,
          maxScaleFactor: textScale,
          child: Scaffold(
            body: Align(
              alignment: Alignment.bottomCenter,
              child: ChatInput(
                conversationId: conversationId,
                onSend: (text, _, {onAccepted}) {
                  sent.add(text);
                  return true;
                },
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
  }

  group('runtime composer', () {
    setUp(setUpOverrides);

    testWidgets('a tool model shows no mode pills, only the permission chip', (
      tester,
    ) async {
      await pumpComposer(tester);

      expect(
        find.byKey(const ValueKey(ScenarioKeys.chatComposerModeResearch)),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey(ScenarioKeys.chatAgentModeToggle)),
        findsNothing,
      );
      expect(find.bySemanticsLabel(_l10n.webSearch), findsNothing);
      expect(_key('agent.autonomy.chip'), findsOneWidget);
      expect(_key('runtime-composer-web-toggle'), findsNothing);
    });

    testWidgets('a tool-less model gets the web toggle instead', (
      tester,
    ) async {
      PlatformUI.debugIsDesktopOverride = false;
      facade.route = RuntimeRoute.v2Plain;
      await pumpComposer(tester);

      final toggle = _key('runtime-composer-web-toggle');
      expect(toggle, findsOneWidget);
      expect(_key('agent.autonomy.chip'), findsNothing);
      expect(tester.getSize(toggle).width, greaterThanOrEqualTo(44));
      expect(tester.getSize(toggle).height, greaterThanOrEqualTo(44));
      final container = ProviderScope.containerOf(tester.element(toggle));
      expect(container.read(runtimePlainWebSearchProvider), isFalse);

      final semantics = tester.ensureSemantics();
      await tester.tap(toggle);
      await tester.pump();
      expect(container.read(runtimePlainWebSearchProvider), isTrue);
      expect(
        tester.getSemantics(find.bySemanticsLabel(_l10n.webSearch)),
        matchesSemantics(
          label: _l10n.webSearch,
          isButton: true,
          hasEnabledState: true,
          isEnabled: true,
          hasToggledState: true,
          isToggled: true,
          isFocusable: true,
          hasTapAction: true,
          hasFocusAction: true,
        ),
      );
      semantics.dispose();
    });

    testWidgets('v2 tools and intent share the Open Rail composer frame', (
      tester,
    ) async {
      facade.route = RuntimeRoute.v2Plain;
      await pumpComposer(tester);

      final card = find.byType(ComposerCardFrame);
      expect(card, findsOneWidget);
      expect(find.byType(ChatComposerSendSlot), findsOneWidget);
      expect(
        find.ancestor(of: find.byType(RuntimePlainWebToggle), matching: card),
        findsOneWidget,
      );
      expect(
        find.ancestor(
          of: find.byType(RuntimeComposerIntentChip),
          matching: card,
        ),
        findsOneWidget,
      );

      await tester.tap(_key('runtime-composer-web-toggle'));
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.text(_l10n.webSearch), findsOneWidget);
    });

    testWidgets('slash suggestions list commands and skills; Deep research '
        'becomes a removable chip with its expectation line', (tester) async {
      await pumpComposer(tester);
      await tester.tap(_field);
      await tester.enterText(_field, '/');
      await tester.pump();

      expect(_key('runtime-composer-autocomplete'), findsOneWidget);
      for (final name in [
        'deep-research',
        'learn',
        'refine',
        'personality',
        'tracker',
      ]) {
        expect(_key('runtime-composer-suggestion-$name'), findsOneWidget);
      }
      expect(
        tester.getSize(_key('runtime-composer-suggestion-tracker')).height,
        greaterThanOrEqualTo(44),
      );

      await tester.tap(_key('runtime-composer-suggestion-deep-research'));
      await tester.pumpAndSettle();

      expect(_key('runtime-composer-autocomplete'), findsNothing);
      expect(tester.widget<TextField>(_field).controller!.text, isEmpty);
      expect(_key('runtime-intent-deep-research'), findsOneWidget);
      expect(
        find.text(_l10n.runtimeComposerDeepResearchExpectation),
        findsOneWidget,
      );
      final remove = _key('runtime-intent-remove');
      expect(tester.getSize(remove).height, greaterThanOrEqualTo(44));
      expect(
        find.bySemanticsLabel(
          _l10n.runtimeComposerRemoveIntent(_l10n.runtimeComposerDeepResearch),
        ),
        findsOneWidget,
      );

      await tester.tap(remove);
      await tester.pumpAndSettle();
      expect(_key('runtime-intent-deep-research'), findsNothing);
    });

    testWidgets('slash suggestions expose one actionable semantic button', (
      tester,
    ) async {
      final semantics = tester.ensureSemantics();
      try {
        await pumpComposer(tester);
        await tester.tap(_field);
        await tester.enterText(_field, '/tr');
        await tester.pump();

        final suggestion = find.bySemanticsLabel(
          '/tracker, Track habits and spending in CSV files',
        );
        expect(suggestion, findsOneWidget);
        final node = tester.getSemantics(suggestion);
        expect(node.getSemanticsData().flagsCollection.isButton, isTrue);
        expect(node.getSemanticsData().hasAction(SemanticsAction.tap), isTrue);
        node.owner!.performAction(node.id, SemanticsAction.tap);
        await tester.pumpAndSettle();

        expect(_key('runtime-composer-autocomplete'), findsNothing);
        expect(_key('runtime-intent-skill-tracker'), findsOneWidget);
        expect(tester.widget<TextField>(_field).controller!.text, isEmpty);
      } finally {
        semantics.dispose();
      }
    });

    testWidgets('a command with arguments is written into the draft', (
      tester,
    ) async {
      await pumpComposer(tester);
      await tester.tap(_field);
      await tester.enterText(_field, '/le');
      await tester.pump();

      // Keyboard: arrow to the first match and accept it with Enter.
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();

      expect(tester.widget<TextField>(_field).controller!.text, '/learn ');
      expect(_key('runtime-composer-autocomplete'), findsNothing);
    });

    testWidgets('a picked skill becomes a chip and is cleared once sent', (
      tester,
    ) async {
      await pumpComposer(tester);
      await tester.tap(_field);
      await tester.enterText(_field, '/tr');
      await tester.pump();
      await tester.tap(_key('runtime-composer-suggestion-tracker'));
      await tester.pumpAndSettle();
      expect(_key('runtime-intent-skill-tracker'), findsOneWidget);
      expect(
        find.bySemanticsLabel(_l10n.runtimeComposerSkillLabel('tracker')),
        findsOneWidget,
      );

      await tester.enterText(_field, 'two coffees');
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey(ScenarioKeys.chatSendButton)));
      await tester.pumpAndSettle();

      expect(sent, ['two coffees']);
      expect(_key('runtime-intent-skill-tracker'), findsNothing);
    });

    testWidgets('a running turn keeps the composer open: typing steers, an '
        'empty composer stops', (tester) async {
      final conversation = await tester.runAsync(
        () => insertTestConversation(db),
      );
      await pumpComposer(tester, conversationId: conversation!.id);
      facade.emit(
        RuntimeTurnState(
          conversationId: conversation.id,
          active: true,
          runSyncId: 'run-1',
        ),
      );
      await tester.pump();
      await tester.pump();

      expect(tester.widget<TextField>(_field).enabled, isNot(false));
      expect(find.text(_l10n.runtimeComposerSteerHint), findsOneWidget);
      expect(find.bySemanticsLabel(_l10n.stopGenerating), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey(ScenarioKeys.chatSendButton)));
      await tester.pump();
      expect(facade.stops, [conversation.id]);

      await tester.enterText(_field, 'use metric units');
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.bySemanticsLabel(_l10n.sendMessage), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey(ScenarioKeys.chatSendButton)));
      // The stop ring keeps spinning while the runtime turn is active.
      await tester.pump(const Duration(milliseconds: 300));
      expect(sent, ['use metric units']);

      facade.emit(
        RuntimeTurnState(conversationId: conversation.id, active: false),
      );
      await tester.pump();
      await tester.pump();
      expect(find.text(_l10n.runtimeComposerSteerHint), findsNothing);
    });

    testWidgets('the + sheet offers Deep research and Private chat', (
      tester,
    ) async {
      await pumpComposer(tester);
      await tester.tap(
        find.byKey(const ValueKey(ScenarioKeys.chatAddToChatButton)),
      );
      await tester.pumpAndSettle();

      expect(_key('runtime-sheet-deep-research'), findsOneWidget);
      expect(
        find.text(_l10n.runtimeComposerDeepResearchExpectation),
        findsOneWidget,
      );
      final privateRow = _key('runtime-sheet-private-chat');
      expect(privateRow, findsOneWidget);
      expect(tester.getSize(privateRow).height, greaterThanOrEqualTo(44));

      await tester.tap(privateRow);
      await tester.pumpAndSettle();
      final container = ProviderScope.containerOf(tester.element(privateRow));
      expect(container.read(runtimePendingPrivateChatProvider), isTrue);

      await tester.tap(_key('runtime-sheet-deep-research'));
      await tester.pumpAndSettle();
      expect(_key('runtime-sheet-deep-research'), findsNothing);
      expect(_key('runtime-intent-deep-research'), findsOneWidget);
      // Private stays visible in the composer while it is on.
      expect(_key('runtime-composer-private-indicator'), findsOneWidget);
    });

    testWidgets('tool-less models do not offer Deep research', (tester) async {
      facade.route = RuntimeRoute.v2Plain;
      await pumpComposer(tester);
      await tester.tap(
        find.byKey(const ValueKey(ScenarioKeys.chatAddToChatButton)),
      );
      await tester.pumpAndSettle();

      expect(_key('runtime-sheet-deep-research'), findsNothing);
      expect(_key('runtime-sheet-private-chat'), findsOneWidget);
    });

    for (final (label, theme, desktop, scale, width) in [
      ('light mobile', AppTheme.light, false, 1.0, 412.0),
      ('dark desktop', AppTheme.buildDark(), true, 1.0, 1280.0),
      ('dark mobile large text', AppTheme.buildDark(), false, 2.0, 320.0),
    ]) {
      testWidgets('lays out without overflow: $label', (tester) async {
        PlatformUI.debugIsDesktopOverride = desktop;
        tester.view.physicalSize = Size(width, 900);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        facade.route = RuntimeRoute.v2Plain;
        final conversation = await tester.runAsync(
          () => insertTestConversation(db),
        );
        await pumpComposer(
          tester,
          conversationId: conversation!.id,
          theme: theme,
          textScale: scale,
        );
        final container = ProviderScope.containerOf(tester.element(_field));
        container.read(runtimeComposerIntentProvider.notifier).state =
            const RuntimeDeepResearchIntent();
        container.read(runtimePendingPrivateChatProvider.notifier).state = true;
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        expect(_key('runtime-composer-web-toggle'), findsOneWidget);
        expect(_key('runtime-intent-deep-research'), findsOneWidget);
      });
    }

    testWidgets('keyboard focus reaches the web toggle and Space flips it', (
      tester,
    ) async {
      facade.route = RuntimeRoute.v2Plain;
      await pumpComposer(tester);
      final toggle = _key('runtime-composer-web-toggle');
      final container = ProviderScope.containerOf(tester.element(toggle));

      final focus = Focus.of(
        tester.element(
          find.descendant(of: toggle, matching: find.byType(GestureDetector)),
        ),
      );
      focus.requestFocus();
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pump();

      expect(container.read(runtimePlainWebSearchProvider), isTrue);
    });
  });
}
