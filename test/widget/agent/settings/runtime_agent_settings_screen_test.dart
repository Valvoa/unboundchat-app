// SPDX-License-Identifier: MIT
import 'package:unboundchat/features/agent/data/providers/agent_engagement_provider.dart';
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/scenario_keys.dart';
import 'package:unboundchat/features/agent/data/providers/agent_chat_settings_provider.dart';
import 'package:unboundchat/features/agent/data/providers/agent_runtime_settings_provider.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/agent/domain/runtime/runtime_settings.dart';
import 'package:unboundchat/features/agent/presentation/settings/runtime_agent_settings_screen.dart';
import 'package:unboundchat/features/agent/presentation/settings/runtime_signed_in_sites_card.dart';
import 'package:unboundchat/features/agent/presentation/settings/runtime_soul_editor_screen.dart';
import 'package:unboundchat/features/agent/presentation/widgets/agent_chat_settings_sheet.dart';
import 'package:unboundchat/features/chat/data/providers/web_search_settings_provider.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/settings/presentation/widgets/settings_search.dart';
import 'package:unboundchat/features/settings/presentation/widgets/settings_toggle_row.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';
import 'dart:convert';
import 'package:unboundchat/shared/widgets/open_rail/kit/pixel_meter.dart';

import '../../../helpers/test_app.dart';
import '../../../helpers/test_provider_overrides.dart';
import '../agent_browser_test_fakes.dart';
import 'runtime_settings_test_support.dart';
import '../../../helpers/service_failure_logs.dart';

class _DelayedRuntimeSettings extends AgentRuntimeSettingsNotifier {
  _DelayedRuntimeSettings({this.failFirst = false});
  final bool failFirst;
  final release = Completer<void>();
  final writes = <AgentRuntimeSettings>[];

  @override
  Future<void> update(AgentRuntimeSettings settings) async {
    writes.add(settings);
    if (writes.length == 1) {
      await release.future;
      if (failFirst) throw StateError('private-failure-content');
    }
    await super.update(settings);
  }
}

void main() {
  setUp(() async => initTestPreferences());

  test('search uses the same sentence-case labels as the Agent screen', () {
    final l10n = AppLocalizationsEn();
    for (final entry in {
      'web_search_sources': l10n.agentSettingsShowSourcesSection,
      'web_search_images': l10n.agentSettingsShowSearchImages,
    }.entries) {
      final item = searchableSettings.singleWhere(
        (setting) => setting.id == entry.key,
      );
      expect(item.title(l10n), entry.value);
    }
  });

  Future<ProviderContainer> pumpScreen(
    WidgetTester tester, {
    FakeRuntimeSoulStore? store,
    FakeAgentBrowserControls? browser,
    ThemeData? theme,
    MediaQueryData? media,
    AgentRuntimeSettingsNotifier? runtime,
    List<Override> extra = const [],
  }) async {
    final (:overrides, :db) = createTestOverrides();
    addTearDown(db.close);
    final controls = browser ?? FakeAgentBrowserControls();
    final all = <Override>[
      ...overrides,
      ...controls.overrides,
      soulStore(store ?? FakeRuntimeSoulStore()),
      if (runtime != null)
        agentRuntimeSettingsProvider.overrideWith(() => runtime),
      ...extra,
    ];
    const screen = AgentChatSettingsScreen();
    await tester.pumpWidget(
      createTestApp(
        overrides: all,
        theme: theme,
        child: media == null ? screen : MediaQuery(data: media, child: screen),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    return ProviderScope.containerOf(
      tester.element(find.byType(AgentChatSettingsScreen)),
    );
  }

  Finder scrollable() => find
      .descendant(
        of: find.byType(RuntimeAgentSettingsBody),
        matching: find.byType(Scrollable),
      )
      .first;

  testWidgets('settings records presence on opening, not rebuilding', (
    tester,
  ) async {
    final features = <String>[];
    await pumpScreen(
      tester,
      extra: [agentEngagementProvider.overrideWithValue(features.add)],
    );
    await tester.pump();
    expect(features, ['agent_settings_opened']);
  });

  testWidgets('flag on: the defaults screen is Settings → Agent', (
    tester,
  ) async {
    await pumpScreen(tester);

    expect(find.byType(RuntimeAgentSettingsScreen), findsOneWidget);
    expect(find.text('Agent'), findsOneWidget);
    expect(find.text('IDENTITY'), findsOneWidget);
    expect(find.text('Agent identity'), findsOneWidget);
    expect(find.text('Built-in identity'), findsOneWidget);
    expect(find.text('PERMISSIONS'), findsOneWidget);
    expect(find.text('Default permission mode'), findsOneWidget);
    expect(find.text('Semi-autonomous'), findsOneWidget);

    await tester.scrollUntilVisible(
      find.byKey(RuntimeAgentSettingsBody.learningKey),
      300,
      scrollable: scrollable(),
    );
    expect(find.text('Memory'), findsOneWidget);
    expect(find.text('User profile'), findsOneWidget);
    expect(find.text('Background learning'), findsOneWidget);

    await tester.scrollUntilVisible(
      find.text(
        'No signed-in sites yet. Sites you sign in to while the agent browses show up here.',
      ),
      300,
      scrollable: scrollable(),
    );
    expect(find.text('SIGNED-IN SITES'), findsOneWidget);
  });

  testWidgets('flag on: every retired knob is gone', (tester) async {
    await pumpScreen(tester);
    await tester.scrollUntilVisible(
      find.byType(RuntimeSignedInSitesCard),
      300,
      scrollable: scrollable(),
    );

    // Effort presets, memory scope + write, chat skills, persona voice,
    // stay-signed-in and the reset button all belong to the old runtime.
    expect(
      find.byKey(const ValueKey(ScenarioKeys.agentRunBudgetControl)),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey('agent.chatSettings.memoryHydration')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey('agent.chatSettings.chatSkills')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey('agent.chatSettings.persona')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey(ScenarioKeys.agentBrowserStaySignedInSwitch)),
      findsNothing,
    );
    expect(find.text('Reset to Defaults'), findsNothing);
    expect(find.text('Current plus global'), findsNothing);
    expect(find.text('Chat skills'), findsNothing);
  });

  testWidgets('memory switches persist the runtime settings', (tester) async {
    final container = await pumpScreen(tester);
    await container.read(agentRuntimeSettingsProvider.notifier).waitForLoad();
    await tester.pump();

    for (final key in [
      RuntimeAgentSettingsBody.memoryKey,
      RuntimeAgentSettingsBody.userProfileKey,
      RuntimeAgentSettingsBody.learningKey,
    ]) {
      await tester.scrollUntilVisible(
        find.byKey(key),
        300,
        scrollable: scrollable(),
      );
      await tester.tap(find.byKey(key));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
    }

    final settings = container.read(agentRuntimeSettingsProvider);
    expect(settings.memoryEnabled, isFalse);
    expect(settings.userProfileEnabled, isFalse);
    expect(settings.backgroundLearningEnabled, isFalse);
    // The curator pass is not a Settings → Agent control and stays put.
    expect(settings.curatorLlmPassEnabled, isFalse);
  });

  testWidgets('overlapping memory edits preserve both stored choices', (
    tester,
  ) async {
    final runtime = _DelayedRuntimeSettings();
    final container = await pumpScreen(tester, runtime: runtime);
    await runtime.waitForLoad();
    await tester.pump();
    for (final key in [
      RuntimeAgentSettingsBody.memoryKey,
      RuntimeAgentSettingsBody.userProfileKey,
    ]) {
      await tester.scrollUntilVisible(
        find.byKey(key),
        300,
        scrollable: scrollable(),
      );
      await tester.tap(find.byKey(key));
      await tester.pump();
    }
    runtime.release.complete();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    final settings = container.read(agentRuntimeSettingsProvider);
    expect(settings.memoryEnabled, isFalse);
    expect(settings.userProfileEnabled, isFalse);
    expect(settings.backgroundLearningEnabled, isTrue);
    final prefs = await SharedPreferences.getInstance();
    final stored =
        jsonDecode(
              prefs.getString(
                localDataPreferenceKey(
                  const LocalDataIdentity.guest(),
                  AgentRuntimeSettingsNotifier.storageKey,
                ),
              )!,
            )
            as Map;
    expect(stored['memoryEnabled'], isFalse);
    expect(stored['userProfileEnabled'], isFalse);
  });

  testWidgets('simultaneous settings surfaces share write ordering', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(800, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final runtime = _DelayedRuntimeSettings();
    final (:overrides, :db) = createTestOverrides();
    addTearDown(db.close);
    final browser = FakeAgentBrowserControls();
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          ...overrides,
          ...browser.overrides,
          soulStore(FakeRuntimeSoulStore()),
          agentRuntimeSettingsProvider.overrideWith(() => runtime),
        ],
        child: const Scaffold(
          body: Column(
            children: [
              Expanded(child: RuntimeAgentSettingsBody()),
              Expanded(child: RuntimeAgentSettingsBody()),
            ],
          ),
        ),
      ),
    );
    await runtime.waitForLoad();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    tester
        .widget<SettingsToggleRow>(
          find.byKey(RuntimeAgentSettingsBody.memoryKey).first,
        )
        .onChanged!(false);
    await tester.pump();
    tester
        .widget<SettingsToggleRow>(
          find.byKey(RuntimeAgentSettingsBody.userProfileKey).last,
        )
        .onChanged!(false);
    await tester.pump();
    runtime.release.complete();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    final container = ProviderScope.containerOf(
      tester.element(find.byType(RuntimeAgentSettingsBody).first),
    );
    final settings = container.read(agentRuntimeSettingsProvider);
    expect(settings.memoryEnabled, isFalse);
    expect(settings.userProfileEnabled, isFalse);
  });

  testWidgets('a failed queued edit logs and does not discard the next edit', (
    tester,
  ) async {
    final logs = captureServiceFailureLogs();
    final runtime = _DelayedRuntimeSettings(failFirst: true);
    final container = await pumpScreen(tester, runtime: runtime);
    await runtime.waitForLoad();
    await tester.pump();
    for (final key in [
      RuntimeAgentSettingsBody.memoryKey,
      RuntimeAgentSettingsBody.userProfileKey,
    ]) {
      await tester.scrollUntilVisible(
        find.byKey(key),
        300,
        scrollable: scrollable(),
      );
      await tester.tap(find.byKey(key));
      await tester.pump();
    }
    runtime.release.complete();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    final settings = container.read(agentRuntimeSettingsProvider);
    expect(settings.memoryEnabled, isTrue);
    expect(settings.userProfileEnabled, isFalse);
    expect(
      logs,
      contains(
        allOf(
          contains('event=agent.runtime_settings_persist.failed'),
          contains('errorCode='),
          contains('errorRuntimeType='),
        ),
      ),
    );
    expect(logs.join(), isNot(contains('private-failure-content')));
  });

  testWidgets('queued transformations cannot cross an account transition', (
    tester,
  ) async {
    final logs = captureServiceFailureLogs();
    final prefs = await SharedPreferences.getInstance();
    final pending = Completer<SharedPreferences>();
    var blockGuest = false;
    const guest = LocalDataIdentity.guest();
    final container = await pumpScreen(
      tester,
      extra: [
        localDataSharedPreferencesProvider.overrideWith(
          (ref, identity) => identity.isGuest && blockGuest
              ? pending.future
              : Future.value(prefs),
        ),
      ],
    );
    await container.read(agentRuntimeSettingsProvider.notifier).waitForLoad();
    await tester.pump();
    blockGuest = true;
    container.invalidate(localDataSharedPreferencesProvider(guest));
    for (final key in [
      RuntimeAgentSettingsBody.memoryKey,
      RuntimeAgentSettingsBody.userProfileKey,
    ]) {
      await tester.scrollUntilVisible(
        find.byKey(key),
        300,
        scrollable: scrollable(),
      );
      await tester.tap(find.byKey(key));
      await tester.pump();
    }
    container
        .read(localDataIdentityProvider.notifier)
        .setForTesting(
          LocalDataIdentity.authenticated('account-after-queued-edit'),
        );
    await tester.pump();
    pending.complete(prefs);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    final settings = container.read(agentRuntimeSettingsProvider);
    expect(settings.memoryEnabled, isTrue);
    expect(settings.userProfileEnabled, isTrue);
    expect(
      logs,
      contains(
        allOf(
          contains('event=performance.bounded_operation.cancelled'),
          contains('errorCode=async_operation_cancelled'),
          contains('reason=runtime_settings_owner_retired'),
        ),
      ),
    );
  });

  testWidgets('web display switches save both choices', (tester) async {
    final container = await pumpScreen(tester);
    final source = find.byKey(RuntimeAgentSettingsBody.sourcesKey);
    final images = find.byKey(RuntimeAgentSettingsBody.searchImagesKey);
    await tester.scrollUntilVisible(source, 300, scrollable: scrollable());
    expect(tester.getSize(source).height, greaterThanOrEqualTo(44));
    expect(
      find.text('Display raw search results below responses'),
      findsOneWidget,
    );
    expect(container.read(webSearchSettingsProvider).showCitations, isFalse);
    expect(find.text('Show sources section'), findsOneWidget);
    await tester.tap(source);
    await tester.pump(const Duration(milliseconds: 100));
    await tester.scrollUntilVisible(images, 300, scrollable: scrollable());
    expect(tester.getSize(images).height, greaterThanOrEqualTo(44));
    expect(container.read(webSearchSettingsProvider).showSearchImages, isTrue);
    expect(find.text('Show search images'), findsOneWidget);
    await tester.tap(images);
    await tester.pump(const Duration(milliseconds: 100));

    final settings = container.read(webSearchSettingsProvider);
    expect(settings.showCitations, isTrue);
    expect(settings.showSearchImages, isFalse);
    final prefs = await SharedPreferences.getInstance();
    final key = localDataPreferenceKey(
      const LocalDataIdentity.guest(),
      'web_search_settings_v1',
    );
    final stored = jsonDecode(prefs.getString(key)!) as Map<String, dynamic>;
    expect(stored['showCitations'], isTrue);
    expect(stored['showSearchImages'], isFalse);
  });

  testWidgets('the default permission mode opens the mode cards and saves', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(800, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final container = await pumpScreen(tester);
    await container.read(agentChatSettingsProvider.notifier).waitForLoad();
    await tester.pump();

    await tester.tap(find.byKey(RuntimeAgentSettingsBody.permissionKey));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.byType(RuntimePermissionModeScreen), findsOneWidget);
    expect(tester.widget<SegmentMeter>(find.byType(SegmentMeter)).filled, 2);
    for (final mode in AgentAutonomyMode.values) {
      expect(
        find.byKey(ValueKey('agent.autonomy.${mode.jsonName}')),
        findsOneWidget,
      );
    }
    // A default has no "Use default" card of its own.
    expect(find.byKey(const ValueKey('agent.autonomy.default')), findsNothing);

    await tester.tap(
      find.byKey(const ValueKey('agent.autonomy.ask_every_time')),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(
      container.read(agentChatSettingsProvider).autonomy,
      AgentAutonomyMode.askEveryTime,
    );
    expect(tester.widget<SegmentMeter>(find.byType(SegmentMeter)).filled, 1);

    await tester.tap(
      find.byKey(const ValueKey('agent.autonomy.fully_autonomous')),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(tester.widget<SegmentMeter>(find.byType(SegmentMeter)).filled, 3);

    // Back on Settings → Agent the row shows the new mode.
    await tester.pageBack();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(
      find.descendant(
        of: find.byKey(RuntimeAgentSettingsBody.permissionKey),
        matching: find.text('Fully autonomous'),
      ),
      findsOneWidget,
    );
  });

  testWidgets('the identity row reflects a custom SOUL and opens the editor', (
    tester,
  ) async {
    final store = FakeRuntimeSoulStore(text: 'You are Ada.');
    await pumpScreen(tester, store: store);

    expect(find.text('Custom identity'), findsOneWidget);
    await tester.tap(find.byKey(RuntimeAgentSettingsBody.identityKey));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));

    expect(find.byType(RuntimeSoulEditorScreen), findsOneWidget);
    expect(find.text('You are Ada.'), findsOneWidget);
  });

  testWidgets('signed-in sites forget one and, after confirming, all', (
    tester,
  ) async {
    final browser = FakeAgentBrowserControls(
      sites: const ['accounts.example.com', 'shop.example.org'],
    );
    await pumpScreen(tester, browser: browser);
    final forgetOne = find.byKey(
      const ValueKey(
        '${RuntimeSignedInSitesCard.forgetKeyPrefix}.accounts.example.com',
      ),
    );
    await tester.scrollUntilVisible(forgetOne, 300, scrollable: scrollable());
    await tester.ensureVisible(forgetOne);
    await tester.pump();
    await tester.tap(forgetOne);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(browser.calls, ['forgetSite:accounts.example.com']);
    expect(find.text('accounts.example.com'), findsNothing);
    expect(find.text('Signed out of accounts.example.com'), findsOneWidget);
    // Let the confirmation snackbar go so it does not cover the last row.
    ScaffoldMessenger.of(
      tester.element(find.byType(RuntimeSignedInSitesCard)),
    ).clearSnackBars();
    await tester.pump(const Duration(milliseconds: 500));

    await tester.scrollUntilVisible(
      find.byKey(RuntimeSignedInSitesCard.forgetAllKey),
      300,
      scrollable: scrollable(),
    );
    await tester.ensureVisible(
      find.byKey(RuntimeSignedInSitesCard.forgetAllKey),
    );
    await tester.pump();
    await tester.tap(find.byKey(RuntimeSignedInSitesCard.forgetAllKey));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.text('Cancel'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(browser.calls, ['forgetSite:accounts.example.com']);

    await tester.tap(find.byKey(RuntimeSignedInSitesCard.forgetAllKey));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.text('Forget all'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(browser.calls, ['forgetSite:accounts.example.com', 'forgetAll']);
    expect(find.text('shop.example.org'), findsNothing);
  });

  for (final theme in [AppTheme.light, AppTheme.dark]) {
    testWidgets(
      'fits a phone at 2x text in ${theme.brightness.name} with 44px targets',
      (tester) async {
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        await pumpScreen(
          tester,
          theme: theme,
          browser: FakeAgentBrowserControls(sites: const ['example.com']),
          media: const MediaQueryData(
            size: Size(390, 844),
            textScaler: TextScaler.linear(2),
          ),
        );
        await tester.scrollUntilVisible(
          find.byKey(RuntimeSignedInSitesCard.forgetAllKey),
          300,
          scrollable: scrollable(),
        );
        expect(tester.takeException(), isNull);
        final forget = tester.getSize(
          find.byKey(
            const ValueKey(
              '${RuntimeSignedInSitesCard.forgetKeyPrefix}.example.com',
            ),
          ),
        );
        expect(forget.height, greaterThanOrEqualTo(44));
        expect(forget.width, greaterThanOrEqualTo(44));
      },
    );
  }
}
