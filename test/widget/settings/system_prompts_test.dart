// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart' show Value;
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart' show ProviderScope;
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:phosphor_flutter/phosphor_flutter.dart';
// ignore: depend_on_referenced_packages
import 'package:url_launcher_platform_interface/url_launcher_platform_interface.dart';
import 'package:unboundchat/core/config/backend_build_profile.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/database/built_in_prompts.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/features/agent/presentation/hub/runtime_assistant_hub.dart';
import 'package:unboundchat/features/agent/presentation/hub/runtime_hub_keys.dart';
import 'package:unboundchat/features/assistant_hub/presentation/screens/assistant_hub_screen.dart';
import 'package:unboundchat/features/chat/domain/ai_safety_policy.dart';
import 'package:unboundchat/features/chat/presentation/providers/ai_safety_policy_provider.dart';
import 'package:unboundchat/features/chat/presentation/widgets/system_prompt_selector.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';
import '../agent/hub/runtime_hub_test_support.dart';

SystemPrompt prompt({
  int id = 1,
  String name = 'Helpful Coder',
  String content = 'Original instructions.',
  String? icon = 'code',
  String? builtInKey,
  bool isDefault = false,
}) => SystemPrompt(
  id: id,
  localRevision: 0,
  pendingSync: false,
  isDeleted: false,
  name: name,
  content: content,
  icon: icon,
  isBuiltIn: builtInKey != null,
  builtInKey: builtInKey,
  isDefault: isDefault,
  createdAt: DateTime.utc(2026),
  updatedAt: DateTime.utc(2026),
);

class _RecordingLauncher extends UrlLauncherPlatform {
  final urls = <String>[];
  @override
  Null get linkDelegate => null;
  @override
  Future<bool> launchUrl(String url, LaunchOptions options) async {
    urls.add(url);
    return true;
  }
}

void main() {
  late AppDatabase db;
  late List<Override> overrides;

  setUp(() async {
    await initTestPreferences();
    final fixture = createTestOverrides(effectivePro: false);
    db = fixture.db;
    overrides = fixture.overrides;
  });
  tearDown(() => db.close());

  Future<void> pumpHub(
    WidgetTester tester, {
    List<SystemPrompt> prompts = const [],
  }) async {
    tester.view.physicalSize = const Size(900, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      createTestApp(
        overrides: runtimeHubFixtureOverrides(overrides, prompts: prompts),
        child: const AssistantHubScreen(initialTab: AssistantHubTab.personas),
      ),
    );
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  Future<void> openEdit(WidgetTester tester, int id) async {
    await tester.tap(find.byKey(ValueKey(RuntimeHubKeys.personalityMenu(id))));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.text('Edit').last);
    await tester.pumpAndSettle();
  }

  testWidgets('personality hub renders None, New, custom prompt and icon', (
    tester,
  ) async {
    await pumpHub(tester, prompts: [prompt()]);
    expect(find.byType(RuntimeAssistantHubScreen), findsOneWidget);
    expect(
      find.byKey(const ValueKey(RuntimeHubKeys.personalityNone)),
      findsOneWidget,
    );
    expect(find.text('No personality'), findsOneWidget);
    expect(
      find.byKey(const ValueKey(RuntimeHubKeys.personalityNew)),
      findsOneWidget,
    );
    expect(find.text('Helpful Coder'), findsOneWidget);
    expect(find.byIcon(PhosphorIconsRegular.code), findsOneWidget);
    expect(find.text('code'), findsNothing);
  });

  group('store safety note', () {
    const address = 'unboundchat.net';
    late UrlLauncherPlatform previousLauncher;
    late _RecordingLauncher launcher;

    setUp(() {
      previousLauncher = UrlLauncherPlatform.instance;
      launcher = _RecordingLauncher();
      UrlLauncherPlatform.instance = launcher;
    });
    tearDown(() => UrlLauncherPlatform.instance = previousLauncher);

    Future<void> pumpWithPolicy(WidgetTester tester, bool included) {
      overrides = [
        ...overrides,
        includeAiSafetyPolicyProvider.overrideWithValue(included),
      ];
      return pumpHub(tester);
    }

    testWidgets('shows the whole note and opens the exact request text', (
      tester,
    ) async {
      await pumpWithPolicy(tester, true);
      expect(find.text('Store version safety instruction'), findsOneWidget);
      expect(
        find.text(
          'The store version adds a fixed safety instruction to every chat '
          'with an AI model because store rules require it. Your own '
          'instructions are still sent unchanged.',
        ),
        findsOneWidget,
      );
      expect(
        find.text(
          'A version without this instruction is available from our website.',
        ),
        findsOneWidget,
      );
      expect(find.text(address), findsOneWidget);
      expect(find.text('App safety instruction'), findsNothing);

      await tester.tap(
        find.byKey(const ValueKey(RuntimeHubKeys.safetyInstruction)),
      );
      await tester.pump(const Duration(milliseconds: 300));
      expect(
        find.text('Shown exactly as it is sent, in English.'),
        findsOneWidget,
      );
      expect(find.text(aiSafetySystemPrompt.trim()), findsOneWidget);
      expect(find.byType(SelectableText), findsOneWidget);
      expect(find.text('Close'), findsOneWidget);
    });

    testWidgets('an unconfigured build shows the card without an address', (
      tester,
    ) async {
      BackendBuildProfile.debugSelectedOverride =
          BackendBuildProfile.unconfigured;
      addTearDown(() => BackendBuildProfile.debugSelectedOverride = null);
      await pumpWithPolicy(tester, true);
      expect(tester.takeException(), isNull);
      expect(find.text('Store version safety instruction'), findsOneWidget);
      expect(find.textContaining('fixed safety instruction'), findsOneWidget);
      expect(find.text('Read the full text'), findsOneWidget);
      expect(find.textContaining('available from our website'), findsNothing);
      expect(find.text(address), findsNothing);
      expect(find.textContaining('unboundchat'), findsNothing);
    });

    testWidgets('the address is plain text: no launch, no link semantics', (
      tester,
    ) async {
      final semantics = tester.ensureSemantics();
      await pumpWithPolicy(tester, true);

      await tester.tap(find.text(address));
      await tester.pump(const Duration(milliseconds: 300));
      expect(launcher.urls, isEmpty);

      final addressNode = tester.getSemantics(find.text(address));
      expect(addressNode.flagsCollection.isLink, isFalse);
      expect(addressNode.flagsCollection.isButton, isFalse);
      expect(
        addressNode.getSemanticsData().hasAction(SemanticsAction.tap),
        isFalse,
      );
      expect(addressNode.linkUrl, isNull);
      expect(
        find.bySemanticsLabel(RegExp('opens in your browser')),
        findsNothing,
      );

      final titleNode = tester.getSemantics(
        find.text('Store version safety instruction'),
      );
      expect(titleNode.flagsCollection.isHeader, isTrue);
      final readNode = tester.getSemantics(find.text('Read the full text'));
      expect(readNode.flagsCollection.isButton, isTrue);
      semantics.dispose();
    });

    testWidgets('reads title, body, website sentence, address, then action', (
      tester,
    ) async {
      final semantics = tester.ensureSemantics();
      await pumpWithPolicy(tester, true);

      final title = tester.getSemantics(
        find.text('Store version safety instruction'),
      );
      final text = tester.getSemantics(find.text(address));
      final action = tester.getSemantics(find.text('Read the full text'));

      expect(title.label, 'Store version safety instruction');
      expect(title.flagsCollection.isHeader, isTrue);
      // Body, website sentence and address are one plain block, in this order.
      expect(
        text.label,
        'The store version adds a fixed safety instruction to every chat with '
        'an AI model because store rules require it. Your own instructions '
        'are still sent unchanged.\n'
        'A version without this instruction is available from our website.\n'
        '$address',
      );
      expect(action.flagsCollection.isButton, isTrue);
      // One column, so the node that sits higher is read first.
      double top(String label) => tester.getTopLeft(find.text(label)).dy;
      expect(top('Store version safety instruction'), lessThan(top(address)));
      expect(top(address), lessThan(top('Read the full text')));
      semantics.dispose();
    });

    testWidgets('shows nothing when the build does not include the policy', (
      tester,
    ) async {
      await pumpWithPolicy(tester, false);
      expect(find.text('Store version safety instruction'), findsNothing);
      expect(find.textContaining('fixed safety instruction'), findsNothing);
      expect(
        find.text(
          'A version without this instruction is available from our website.',
        ),
        findsNothing,
      );
      expect(find.text(address), findsNothing);
      expect(find.text('Read the full text'), findsNothing);
      expect(
        find.byKey(const ValueKey(RuntimeHubKeys.safetyInstruction)),
        findsNothing,
      );
    });
  });

  testWidgets('New opens the prompt editor', (tester) async {
    await pumpHub(tester);
    await tester.tap(find.byKey(const ValueKey(RuntimeHubKeys.personalityNew)));
    await tester.pumpAndSettle();
    expect(find.text('Create Prompt'), findsOneWidget);
    expect(find.byType(TextFormField), findsWidgets);
  });

  testWidgets(
    'editing a custom personality opens the editor without selecting it',
    (tester) async {
      await pumpHub(tester, prompts: [prompt()]);
      await openEdit(tester, 1);
      expect(find.text('Edit Prompt'), findsOneWidget);
      expect(find.text('Original instructions.'), findsOneWidget);
      expect(find.text('Helpful Coder set as default'), findsNothing);
      expect(find.text('AI SKILLS'), findsNothing);
      expect(find.text('Persistent Memory'), findsNothing);
      expect(find.byType(Switch), findsNothing);
    },
  );

  testWidgets('editing a built-in personality opens its instructions', (
    tester,
  ) async {
    await pumpHub(
      tester,
      prompts: [
        prompt(
          name: 'Assistant',
          content: 'Built-in instructions.',
          builtInKey: 'assistant',
        ),
      ],
    );
    await openEdit(tester, 1);
    expect(find.text('Edit Prompt'), findsOneWidget);
    expect(find.text('Built-in instructions.'), findsOneWidget);
  });

  testWidgets('save keeps the new personality instructions', (tester) async {
    final id = await db
        .into(db.systemPrompts)
        .insert(
          SystemPromptsCompanion.insert(
            name: 'Desktop Prompt',
            content: 'Original desktop instructions.',
            icon: const Value('robot'),
          ),
        );
    await pumpHub(
      tester,
      prompts: [
        prompt(
          id: id,
          name: 'Desktop Prompt',
          content: 'Original desktop instructions.',
          icon: 'robot',
        ),
      ],
    );
    await openEdit(tester, id);
    await tester.enterText(
      find.byType(TextFormField).at(1),
      'Updated desktop instructions.',
    );
    await tester.tap(find.text('Save').last);
    await tester.pump(const Duration(milliseconds: 300));
    final saved = await (db.select(
      db.systemPrompts,
    )..where((row) => row.id.equals(id))).getSingle();
    expect(saved.content, 'Updated desktop instructions.');
  });

  testWidgets('reset restores built-in personality name, text and icon', (
    tester,
  ) async {
    final canonical = builtInPromptsByKey['assistant']!;
    final id = await db
        .into(db.systemPrompts)
        .insert(
          SystemPromptsCompanion.insert(
            name: canonical.name,
            content: 'Customized built-in instructions.',
            icon: Value(canonical.icon),
            isBuiltIn: const Value(true),
            builtInKey: const Value('assistant'),
          ),
        );
    await pumpHub(
      tester,
      prompts: [
        prompt(
          id: id,
          name: canonical.name,
          content: 'Customized built-in instructions.',
          icon: canonical.icon,
          builtInKey: 'assistant',
        ),
      ],
    );
    await tester.tap(find.byKey(ValueKey(RuntimeHubKeys.personalityMenu(id))));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.text('Reset').last);
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.text('Reset').last);
    await tester.pump(const Duration(milliseconds: 300));
    final saved = await (db.select(
      db.systemPrompts,
    )..where((row) => row.id.equals(id))).getSingle();
    expect(saved.name, canonical.name);
    expect(saved.content, canonical.content);
    expect(saved.icon, canonical.icon);
  });

  testWidgets('editor save label fits inside its app bar', (tester) async {
    await pumpHub(tester, prompts: [prompt()]);
    await openEdit(tester, 1);
    final save = find.text('Save').last;
    final appBar = find
        .ancestor(of: find.text('Edit Prompt'), matching: find.byType(AppBar))
        .last;
    final saveRect = tester.getRect(save);
    final barRect = tester.getRect(appBar);
    expect(saveRect.left, greaterThanOrEqualTo(barRect.left));
    expect(saveRect.right, lessThanOrEqualTo(barRect.right));
    expect(saveRect.top, greaterThanOrEqualTo(barRect.top));
    expect(saveRect.bottom, lessThanOrEqualTo(barRect.bottom));
    expect(tester.widget<Text>(save).style?.color, Colors.white);
  });

  testWidgets('prompt picker Manage Prompts opens the runtime hub', (
    tester,
  ) async {
    final router = GoRouter(
      routes: [
        GoRoute(
          path: '/',
          builder: (_, _) => Scaffold(
            body: Center(
              child: Builder(
                builder: (context) => ElevatedButton(
                  onPressed: () => showSystemPromptSheet(
                    context: context,
                    conversationId: null,
                  ),
                  child: const Text('Open picker'),
                ),
              ),
            ),
          ),
          routes: [
            GoRoute(
              path: 'assistant',
              builder: (_, _) => const AssistantHubScreen(),
            ),
          ],
        ),
      ],
    );
    addTearDown(router.dispose);
    await tester.pumpWidget(
      ProviderScope(
        overrides: runtimeHubFixtureOverrides(overrides, prompts: [prompt()]),
        child: MaterialApp.router(
          routerConfig: router,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          theme: AppTheme.light,
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.text('Open picker'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Manage Prompts'));
    await tester.pumpAndSettle();
    expect(find.byType(AssistantHubScreen), findsOneWidget);
    expect(find.byType(RuntimeAssistantHubScreen), findsOneWidget);
  });
}
