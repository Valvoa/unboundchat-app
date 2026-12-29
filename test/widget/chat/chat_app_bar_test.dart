// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:unboundchat/features/e2e/presentation/widgets/agent_identity_scope.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/app_icons.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/scenario_keys.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_app_bar.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_empty_state.dart';
import 'package:unboundchat/features/chat/presentation/screens/chat_screen.dart';
import 'package:unboundchat/features/projects/presentation/providers/project_providers.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/shared/widgets/app_surface.dart';
import 'package:unboundchat/shared/widgets/open_rail/pixel_fx_anchor.dart';

import '../../helpers/test_app.dart';
import '../../helpers/design_golden_harness.dart';
import '../../helpers/test_data_builders.dart';
import '../../helpers/test_provider_overrides.dart';
import '../../helpers/test_models.dart';

void main() {
  late List<Override> overrides;

  setUpAll(loadDesignGoldenFonts);

  setUp(() async {
    await initTestPreferences();
    final result = createTestOverrides();
    overrides = [...result.overrides, ...streamOverrides()];
  });

  testWidgets('more menu opens agent run history for active conversation', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(412, 892);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    var opened = false;
    await tester.pumpWidget(
      createTestApp(
        overrides: overrides,
        child: Scaffold(
          body: ChatAppBar(
            onSearchPressed: () {},
            conversationId: 7,
            onAgentRunsPressed: () => opened = true,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byIcon(AppIcons.moreVert));
    await tester.pumpAndSettle();

    expect(find.text('Agent runs'), findsOneWidget);
    expect(find.text('Agent settings'), findsOneWidget);
    expect(find.text('Agent Mode settings'), findsNothing);
    expect(find.text('System Prompt'), findsOneWidget);
    expect(tester.getRect(find.byType(AppSurface)).right, 412 - 8);
    await expectLater(
      find.byType(MaterialApp),
      matchesGoldenFile('goldens/f2c_chat_header_menu_light_mobile.png'),
    );
    await tester.tap(find.text('Agent runs'));
    await tester.pumpAndSettle();

    expect(opened, isTrue);
  });

  for (final locale in [const Locale('en'), const Locale('de')]) {
    testWidgets('agent menu opens this chat settings in $locale', (
      tester,
    ) async {
      final l10n = lookupAppLocalizations(locale);
      final label = locale.languageCode == 'de'
          ? 'Agent-Einstellungen'
          : 'Agent settings';
      final semantics = tester.ensureSemantics();
      await tester.pumpWidget(
        createTestApp(
          locale: locale,
          overrides: overrides,
          child: const Scaffold(
            body: ChatAppBar(onSearchPressed: _noop, conversationId: 7),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byIcon(AppIcons.moreVert));
      await tester.pumpAndSettle();

      expect(find.text(label), findsOneWidget);
      expect(find.bySemanticsLabel(label), findsOneWidget);
      expect(find.text(l10n.agentMode), findsNothing);
      await tester.tap(find.text(label));
      await tester.pumpAndSettle();

      expect(find.text(l10n.runtimeSettingsThisChatTitle), findsOneWidget);
      expect(tester.takeException(), isNull);
      semantics.dispose();
    });
  }

  test('Spanish settings labels and paths keep their accents', () {
    final l10n = lookupAppLocalizations(const Locale('es'));
    expect(l10n.settings, 'Configuración');
    expect(l10n.analyticsLogsDesc, contains('configuración'));
    for (final text in [
      l10n.noCustomPromptsYet,
      l10n.logSettings,
      l10n.modelDefaults,
      l10n.runtimeHubMemoryOff,
      l10n.runtimeHubProfileOff,
    ]) {
      expect(text, contains('Configuración'));
      expect(text, isNot(contains('Configuracion')));
    }
  });

  test('French settings labels and API keys keep their accents', () {
    final l10n = lookupAppLocalizations(const Locale('fr'));
    expect(l10n.settings, 'Paramètres');
    expect(l10n.apiKeys, 'Clés API');
    expect(l10n.analyticsLogsDesc, contains('paramètres'));
    expect(l10n.modelDefaultsSubtitle, contains('paramètres'));
    for (final text in [
      l10n.noCustomPromptsYet,
      l10n.logSettings,
      l10n.modelDefaults,
    ]) {
      expect(text, contains('Paramètres'));
      expect(text, isNot(contains('Parametres')));
    }
  });

  test('Japanese document recipe explains the bounded read in Japanese', () {
    final l10n = lookupAppLocalizations(const Locale('ja'));
    expect(
      l10n.agentRecipeBuiltinSummarizeDocumentBody,
      contains('2. 文書から、量を制限してテキストを抽出または読み取ります。'),
    );
    expect(
      l10n.agentRecipeBuiltinSummarizeDocumentBody,
      isNot(contains('Extract or read bounded text from the document.')),
    );
  });

  testWidgets('more menu hides agent run history without conversation', (
    tester,
  ) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: overrides,
        child: Scaffold(
          body: ChatAppBar(onSearchPressed: () {}, conversationId: null),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byIcon(AppIcons.moreVert));
    await tester.pumpAndSettle();

    expect(find.text('Agent runs'), findsNothing);
    expect(find.text('Rename'), findsNothing, reason: 'nothing to rename yet');
  });

  // 1.5.157 phone check 4.2: the chat menu had no Rename, so renaming meant
  // going back to the list.
  testWidgets('more menu renames the chat with the list dialog', (
    tester,
  ) async {
    final setup = createTestOverrides();
    addTearDown(setup.db.close);
    final conversation = await insertTestConversation(
      setup.db,
      title: 'Zadar Weather Comparison',
    );
    await tester.pumpWidget(
      createTestApp(
        overrides: [...setup.overrides, ...streamOverrides()],
        child: Scaffold(
          body: ChatAppBar(
            onSearchPressed: () {},
            conversationId: conversation.id,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(AppIcons.moreVert));
    await tester.pumpAndSettle();

    // First, as in the Open Rail chat header menu.
    expect(
      tester.getTopLeft(find.text('Rename')).dy,
      lessThan(tester.getTopLeft(find.text('Attach to project')).dy),
    );
    await tester.tap(find.text('Rename'));
    await tester.pumpAndSettle();

    expect(find.text('Rename conversation'), findsOneWidget);
    expect(
      tester.widget<TextField>(find.byType(TextField)).controller!.text,
      'Zadar Weather Comparison',
    );
    await tester.enterText(find.byType(TextField), 'Zadar Weather Check');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();

    final saved = await (setup.db.select(
      setup.db.conversations,
    )..where((row) => row.id.equals(conversation.id))).getSingle();
    expect(saved.title, 'Zadar Weather Check');
    expect(find.text('Rename conversation'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('short mobile menu ends at the screen inset', (tester) async {
    PlatformUI.debugIsDesktopOverride = false;
    addTearDown(() => PlatformUI.debugIsDesktopOverride = null);
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      createTestApp(
        locale: const Locale('ja'),
        overrides: overrides,
        child: Scaffold(
          body: ChatAppBar(onSearchPressed: () {}, conversationId: null),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(AppIcons.moreVert));
    await tester.pumpAndSettle();
    expect(tester.getRect(find.byType(AppSurface)).right, 382);
  });

  testWidgets('more button shows the cross-chat active run count', (
    tester,
  ) async {
    // The shared helper owns the agentActiveRunsProvider override; feed it
    // active runs through the parameter instead of double-overriding.
    final result = createTestOverrides(activeAgentRuns: [_run(1), _run(2)]);
    await tester.pumpWidget(
      createTestApp(
        overrides: [...result.overrides, ...streamOverrides()],
        child: Scaffold(
          body: ChatAppBar(
            onSearchPressed: () {},
            conversationId: 7,
            onAgentRunsPressed: () {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(
      find.byKey(const ValueKey(ScenarioKeys.chatAgentRunInboxBadge)),
      findsOneWidget,
    );
    expect(find.text('2'), findsOneWidget);
  });

  testWidgets('new chat menu offers attachment without Projects navigation', (
    tester,
  ) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: overrides,
        child: Scaffold(
          body: ChatAppBar(onSearchPressed: () {}, conversationId: null),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byIcon(AppIcons.moreVert));
    await tester.pumpAndSettle();

    expect(find.text('Projects'), findsNothing);
    expect(find.text('Attach to project'), findsOneWidget);
  });

  testWidgets('pending project shows chip before conversation exists', (
    tester,
  ) async {
    final project = buildTestProject(id: 9, name: 'Client Launch');
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          ...overrides,
          projectByIdProvider.overrideWith((_, _) => Stream.value(project)),
        ],
        child: Scaffold(
          body: ChatAppBar(
            onSearchPressed: () {},
            conversationId: null,
            pendingProjectId: project.id,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Client Launch'), findsOneWidget);
  });

  testWidgets('model label has full height at 200% text', (tester) async {
    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      createTestApp(
        overrides: overrides,
        child: const MediaQuery(
          data: MediaQueryData(textScaler: TextScaler.linear(2)),
          child: Scaffold(body: ChatAppBar(onSearchPressed: _noop)),
        ),
      ),
    );
    await tester.pump();
    final painter = TextPainter(
      text: const TextSpan(
        text: 'Select Model',
        style: TextStyle(fontSize: 13),
      ),
      textDirection: TextDirection.ltr,
      textScaler: const TextScaler.linear(2),
    )..layout();
    expect(tester.getSize(find.byType(ChatAppBar)).height, greaterThan(56));
    expect(
      tester.getSize(find.byType(ChatAppBar)).height,
      greaterThanOrEqualTo(painter.height + 28),
    );
    painter.dispose();
  });

  for (final desktop in [false, true]) {
    testWidgets(
      'chat screen gives the 200% model label room desktop=$desktop',
      (tester) async {
        tester.view.physicalSize = desktop
            ? const Size(1264, 681)
            : const Size(320, 640);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        await tester.pumpWidget(
          createTestApp(
            overrides: [
              ...overrides,
              selectedModelKeyProvider.overrideWithBuild(
                (ref, notifier) => null,
              ),
            ],
            child: MediaQuery(
              data: const MediaQueryData(textScaler: TextScaler.linear(2)),
              child: Scaffold(body: ChatScreen(desktopEmbedded: desktop)),
            ),
          ),
        );
        for (var i = 0; i < 5; i++) {
          await tester.pump(const Duration(milliseconds: 1));
        }
        expect(tester.takeException(), isNull);
        expect(tester.getSize(find.byType(ChatAppBar)).height, greaterThan(56));
        await tester.pumpWidget(const SizedBox.shrink());
        for (var i = 0; i < 5; i++) {
          await tester.pump(const Duration(milliseconds: 1));
        }
      },
    );
  }

  testWidgets('project leaves a useful model label at 320px', (tester) async {
    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final project = buildTestProject(
      id: 9,
      name: 'A very long representative project name',
    );
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          ...overrides,
          projectByIdProvider.overrideWith((_, _) => Stream.value(project)),
        ],
        child: Scaffold(
          body: ChatAppBar(
            onSearchPressed: _noop,
            pendingProjectId: project.id,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(
      tester.getSize(find.byKey(const ValueKey('chat-model-label'))).width,
      greaterThanOrEqualTo(24),
    );
    expect(find.text(project.name), findsOneWidget);
  });

  testWidgets('no-model guidance offers a direct accessible picker action', (
    tester,
  ) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: overrides,
        child: const Scaffold(body: ChatEmptyState(hasModel: false)),
      ),
    );
    await tester.pump();

    expect(
      find.byKey(const ValueKey('chat-model-setup-action')),
      findsOneWidget,
    );
    final action = find.byKey(const ValueKey('chat-model-setup-action'));
    final l10n = AppLocalizations.of(tester.element(action))!;
    expect(
      find.descendant(of: action, matching: find.text(l10n.chooseModel)),
      findsOneWidget,
    );
    expect(find.text(l10n.selectModelToStart), findsOneWidget);
  });

  testWidgets('no-model pill uses the CPU tile and a separate spoken value', (
    tester,
  ) async {
    final handle = tester.ensureSemantics();
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          ...overrides,
          selectedModelKeyProvider.overrideWithBuild((_, notifier) => null),
        ],
        child: const Scaffold(body: ChatAppBar(onSearchPressed: _noop)),
      ),
    );
    await tester.pump();
    expect(find.byIcon(AppIcons.cpu), findsOneWidget);
    final semantics = tester.widgetList<Semantics>(
      find.descendant(
        of: find.byType(PixelFxAnchor),
        matching: find.byType(Semantics),
      ),
    );
    expect(
      semantics.any(
        (widget) =>
            widget.properties.label == 'Choose a model' &&
            widget.properties.value == 'Select Model',
      ),
      isTrue,
    );
    handle.dispose();
  });

  testWidgets('agent pill speaks agent-or-model with the agent display name', (
    tester,
  ) async {
    final handle = tester.ensureSemantics();
    await tester.pumpWidget(
      createTestApp(
        overrides: overrides,
        child: const AgentIdentityScope(
          profile: AgentProfile.hermesDefaults,
          name: 'Hermes · home server',
          child: Scaffold(body: ChatAppBar(onSearchPressed: _noop)),
        ),
      ),
    );
    await tester.pump();
    final labels = tester.widgetList<Semantics>(
      find.descendant(
        of: find.byType(PixelFxAnchor),
        matching: find.byType(Semantics),
      ),
    );
    expect(
      labels.any(
        (s) =>
            s.properties.label == 'Choose agent or model' &&
            s.properties.value == 'Hermes · home server',
      ),
      isTrue,
    );
    handle.dispose();
  });

  testWidgets('model pill wipes only after a picker transaction', (
    tester,
  ) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          ...overrides,
          selectedModelKeyProvider.overrideWithBuild(
            (_, notifier) => testModelClaude35.uniqueKey,
          ),
        ],
        child: const Scaffold(body: ChatAppBar(onSearchPressed: _noop)),
      ),
    );
    await tester.pump();
    final pill = find.byType(PixelFxAnchor);
    expect(pill, findsOneWidget);
    Rect clip() {
      final clipped = tester
          .widgetList<ClipRect>(
            find.descendant(of: pill, matching: find.byType(ClipRect)),
          )
          .firstWhere((widget) => widget.clipper != null);
      return clipped.clipper!.getClip(const Size(100, 20));
    }

    expect(clip().width, 100);
    final container = ProviderScope.containerOf(tester.element(pill));
    container.read(selectedModelKeyProvider.notifier).state =
        testModelOpenAI.uniqueKey;
    await tester.pump();
    expect(clip().width, 100);
    final widthBefore = tester.getSize(pill).width;
    container.read(modelPillMorphTickProvider.notifier).state++;
    await tester.pump();
    expect(clip().width, lessThan(100));
    expect(tester.getSize(pill).width, widthBefore);
    await tester.pump(const Duration(milliseconds: 500));
    expect(clip().width, 100);
  });
}

void _noop() {}

AgentRun _run(int id) {
  final now = DateTime(2026, 7, 11);
  return AgentRun(
    id: id,
    title: 'Run $id',
    query: 'Request',
    runType: 'agent_orchestrator',
    status: AgentRunStatus.running,
    createdAt: now,
    updatedAt: now,
    syncId: 'run-$id',
    localRevision: 0,
    pendingSync: false,
    isDeleted: false,
  );
}
