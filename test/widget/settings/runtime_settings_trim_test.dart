// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/settings/presentation/screens/helper_models_screen.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sections/chat_section.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sections/model_routing_section.dart';
import 'package:unboundchat/features/settings/presentation/widgets/settings_search.dart';
import 'package:unboundchat/features/agent/presentation/settings/runtime_agent_settings_screen.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';
import 'package:unboundchat/services/helpers/helper_model_notifier.dart';
import 'package:unboundchat/services/helpers/helper_model_settings.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';

class _LoadedHelperModels extends HelperModelNotifier {
  @override
  HelperModelSettings build() => const HelperModelSettings();

  @override
  Future<void> waitForLoad() async {}
}

/// Unmounts the tree so stream providers stop their timers.
Future<void> drain(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump(const Duration(milliseconds: 1));
}

void main() {
  setUp(() async => initTestPreferences());

  Future<void> pump(
    WidgetTester tester,
    Widget child, {
    required List<Override> extra,
  }) async {
    final (:overrides, :db) = createTestOverrides();
    addTearDown(db.close);
    await tester.pumpWidget(
      createTestApp(overrides: [...overrides, ...extra], child: child),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
  }

  group('Chat section', () {
    const section = Scaffold(body: SingleChildScrollView(child: ChatSection()));

    testWidgets('Agent row is shown without old web settings', (tester) async {
      await pump(tester, section, extra: streamOverrides());

      expect(find.text('Agent'), findsOneWidget);
      expect(
        find.text('Identity, memory, permissions and signed-in sites'),
        findsOneWidget,
      );
      expect(find.text('Agent Mode defaults'), findsNothing);
      expect(find.text('Web Search Settings'), findsNothing);
      expect(find.text('Folders'), findsNothing);
      await drain(tester);
    });
  });

  group('Helper models', () {
    List<Override> helpers() => [
      helperModelSettingsProvider.overrideWith(_LoadedHelperModels.new),
    ];

    testWidgets('flag on: titles and audio stay; worker and maintenance go', (
      tester,
    ) async {
      await pump(tester, const HelperModelsScreen(), extra: helpers());

      expect(find.text('Auto-generate Chat Titles'), findsOneWidget);
      expect(find.text('Agent Maintenance Model'), findsNothing);
      expect(find.text('Agent Worker Model'), findsNothing);
    });

    testWidgets('the entry row counts only the helpers on screen', (
      tester,
    ) async {
      const tile = Scaffold(body: HelperModelsTile());
      await pump(tester, tile, extra: helpers());
      expect(find.textContaining('/3'), findsOneWidget);
    });
  });

  group('Settings search', () {
    final l10n = AppLocalizationsEn();
    SettingsItem item(String id) =>
        searchableSettings.singleWhere((setting) => setting.id == id);

    test('Projects is the searchable destination', () {
      expect(
        searchableSettings.any((setting) => setting.id == 'folders'),
        isFalse,
      );
      expect(item('projects').title(l10n), 'Projects');
    });

    test('Personas read Personalities and Agent Mode reads Agent', () {
      expect(item('system_prompts').title(l10n), 'Personalities');
      expect(item('agentic_chats').title(l10n), 'Agent');
      expect(
        item('agentic_chats').keywords(l10n),
        containsAll(<String>['identity', 'soul', 'learning', 'sites']),
      );
      expect(item('agentic_chats').keywords(l10n), isNot(contains('effort')));
    });

    test('old names and web display controls find their current settings', () {
      expect(
        item('system_prompts').keywords(l10n),
        containsAll(<String>['persona', 'personalities', 'tone', 'style']),
      );
      expect(
        item('projects').keywords(l10n),
        containsAll(['folder', 'folders']),
      );
      expect(
        item('agentic_chats').keywords(l10n),
        containsAll(<String>['citations', 'sources', 'images', 'search']),
      );
      expect(item('web_search_sources').title(l10n), 'Show sources section');
      expect(item('web_search_images').title(l10n), 'Show search images');
      expect(
        item('web_search_sources').keywords(l10n),
        containsAll(<String>['citations', 'sources', 'web search']),
      );
      expect(
        item('web_search_images').keywords(l10n),
        containsAll(<String>['images', 'search images', 'web search']),
      );
      expect(
        item('agentic_chats').screenBuilder(),
        isA<RuntimeAgentSettingsScreen>(),
      );
      expect(
        item('web_search_sources').screenBuilder(),
        isA<RuntimeAgentSettingsScreen>(),
      );
      expect(
        item('web_search_images').screenBuilder(),
        isA<RuntimeAgentSettingsScreen>(),
      );
    });

    testWidgets('search suggestions show legacy names and web display rows', (
      tester,
    ) async {
      final delegate = SettingsSearchDelegate(l10n: l10n);
      for (final (query, title) in [
        ('persona', 'Personalities'),
        ('folder', 'Projects'),
        ('citations', 'Show sources section'),
        ('images', 'Show search images'),
      ]) {
        delegate.query = query;
        await pump(
          tester,
          Scaffold(
            body: Builder(
              builder: (context) => delegate.buildSuggestions(context),
            ),
          ),
          extra: const [],
        );
        expect(find.text(title), findsOneWidget);
      }
    });
  });
}
