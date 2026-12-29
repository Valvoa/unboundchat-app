// SPDX-License-Identifier: MIT
/// Builds that sell no subscription must show no subscription copy — and not
/// only in Settings (PR #801). A TestFlight 1.5.136 build still greeted first
/// launch with "Your subscription unlocks the app's features…" under the model
/// selector, because the chat screen's no-API-key banner was never gated.
///
/// Every paid-copy surface outside Settings now rides the same single switch,
/// [PaywallCopy.showPaidFeatureReminders] (backed by
/// `AppConfig.kSubscriptionsEnabled`). Nothing is deleted: each surface is
/// pumped in three configurations —
///   * Apple build            -> no paywall copy at all;
///   * non-Apple build        -> the existing copy, unchanged;
///   * Apple + reminders on   -> the existing copy returns (the restore path).
library;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart' show AsyncData;
import 'package:flutter_riverpod/misc.dart' show Override;

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/app_config.dart';
import 'package:unboundchat/core/config/paywall_copy.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/features/assistant_hub/presentation/screens/assistant_hub_screen.dart';
import 'package:unboundchat/features/chat/presentation/screens/chat_screen.dart';
import 'package:unboundchat/features/desktop_takeover/presentation/desktop_viewer_screen.dart';
import 'package:unboundchat/features/desktop_takeover/domain/desktop_viewer.dart';
import 'package:unboundchat/features/desktop_takeover/application/desktop_viewer_providers.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_input.dart';
import 'package:unboundchat/features/chat/presentation/screens/conversations_list_screen.dart';
import 'package:unboundchat/features/chat/presentation/screens/search_screen.dart';
import 'package:unboundchat/features/chat/presentation/widgets/system_prompt_selector.dart';
import 'package:unboundchat/features/hermes/presentation/screens/hermes_management_screen.dart';
import 'package:unboundchat/features/onboarding/presentation/screens/onboarding_screen.dart';
import 'package:unboundchat/features/projects/presentation/screens/projects_screen.dart';
import 'package:unboundchat/features/settings/presentation/screens/settings_screen.dart';
import 'package:unboundchat/features/settings/presentation/screens/stats_screen.dart';
import 'package:unboundchat/features/tasks/presentation/screens/tasks_screen.dart';
import 'package:unboundchat/features/settings/presentation/screens/system_prompts_screen_body.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sections/about_section.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sections/chat_section.dart';
import 'package:unboundchat/features/subscription/presentation/screens/subscription_screen.dart';
import 'package:unboundchat/features/subscription/presentation/screens/device_management_screen.dart';
import 'package:unboundchat/features/subscription/data/providers/device_management_provider.dart';
import 'package:unboundchat/features/support/presentation/widgets/contact_developer_sheet.dart';
import 'package:unboundchat/features/models/presentation/screens/model_selection_screen.dart';
import 'package:unboundchat/features/subscription/presentation/widgets/subscription_api_key_required_sheet.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/features/settings/data/stats_repository.dart';
import 'package:unboundchat/features/settings/presentation/providers/stats_provider.dart';
import 'package:unboundchat/services/api/openrouter/openrouter_client.dart';
import 'package:unboundchat/services/subscription/premium_features.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';
import 'package:unboundchat/shared/providers/subscription_presentation_provider.dart';
import 'package:unboundchat/shared/widgets/pro_badge.dart';
import 'package:unboundchat/shared/widgets/upgrade_gate.dart';
import 'package:unboundchat/shared/widgets/upgrade_nudge_banner.dart';

import '../helpers/test_app.dart';
import '../helpers/test_data_builders.dart';
import '../helpers/test_provider_overrides.dart';
import 'tasks/tasks_test_support.dart';

/// The words a build that sells nothing must never render, matched
/// case-insensitively and on word boundaries so "provider", "process" and
/// "planning" are not false positives. Recurring-money shapes count too: a
/// plan price is paid-tier copy even with no keyword beside it. A *bare*
/// amount is not — on the usage screen it is the user's own OpenRouter spend
/// on their own key, which a BYOK build must keep showing — so a currency
/// amount only offends when a billing period follows it.
final _forbiddenCopy = RegExp(
  r'\b(subscription|subscriptions|subscribe|subscribed|upgrade|upgraded|'
  r'upgrades|pro|trial|trials|paywall|unlock|unlocks|unlocked|plan|plans|'
  r'premium|billing|pricing|price|tier|tiers)\b'
  r'|per\s+month|per\s+year|/\s?month|/\s?year'
  r'|[\u0024\u20AC\u00A3]\s?[\d.,]+\s*(?:/|per\b)',
  caseSensitive: false,
);

/// Security copy that legitimately says "unlock": the app lock, the sync
/// recovery banner and the desktop keyring prompt have nothing to do with a
/// paid tier. Matched as whole strings so no paywall sentence can hide here.
const _neutralUnlockCopy = <String>{
  'Unlock',
  'Unlock with Biometrics',
  'Unlock with Windows Hello',
  'Use Windows Hello to unlock',
  'Use biometrics to unlock',
  'Unlock to restore your synced data and settings.',
  'Enter your passphrase to unlock your synced data.',
  'Unable to unlock. Try again.',
  "Biometric unlock didn't succeed. Try again.",
};

/// The two configurations in which the paid copy must still render: today's
/// non-Apple builds, and a future Apple build where subscriptions are switched
/// back on without any code change.
const _remindersOnModes = <String, ({bool apple, bool? reminders})>{
  'non-Apple build': (apple: false, reminders: null),
  'Apple build with subscriptions switched back on': (
    apple: true,
    reminders: true,
  ),
};

/// The system-prompt picker is a private sheet; this opens it the way the
/// composer does so its locked rows are actually rendered.
class _OpensPromptSheet extends StatefulWidget {
  const _OpensPromptSheet();

  @override
  State<_OpensPromptSheet> createState() => _OpensPromptSheetState();
}

class _OpensPromptSheetState extends State<_OpensPromptSheet> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      showSystemPromptSheet(context: context, conversationId: null);
    });
  }

  @override
  Widget build(BuildContext context) => const Scaffold(body: SizedBox.shrink());
}

void main() {
  late AppDatabase db;
  late List<Override> baseOverrides;

  setUp(() async {
    await initTestPreferences();
    final fixture = createTestOverrides(hasApiKey: false);
    baseOverrides = fixture.overrides;
    db = fixture.db;
  });

  tearDown(() async {
    await db.close();
    AppConfig.debugApplePureByokOverride = null;
    PaywallCopy.debugShowPaidFeatureRemindersOverride = null;
  });

  AppLocalizations l10n() => lookupAppLocalizations(const Locale('en'));

  void configure({required bool apple, bool? reminders}) {
    AppConfig.debugApplePureByokOverride = apple;
    PaywallCopy.debugShowPaidFeatureRemindersOverride = reminders;
  }

  bool offends(String? value) {
    if (value == null) return false;
    if (_neutralUnlockCopy.contains(value.trim())) return false;
    return _forbiddenCopy.hasMatch(value);
  }

  void expectNoPaywallCopy(WidgetTester tester, {String surface = ''}) {
    final offenders = <String>[];
    for (final text in tester.widgetList<Text>(find.byType(Text))) {
      if (offends(text.data)) offenders.add(text.data!);
      final span = text.textSpan?.toPlainText();
      if (text.data == null && offends(span)) offenders.add(span!);
    }
    for (final rich in tester.widgetList<RichText>(find.byType(RichText))) {
      final plain = rich.text.toPlainText();
      if (offends(plain)) offenders.add(plain);
    }
    for (final semantics in tester.widgetList<Semantics>(
      find.byType(Semantics),
    )) {
      if (offends(semantics.properties.label)) {
        offenders.add(semantics.properties.label!);
      }
      if (offends(semantics.properties.tooltip)) {
        offenders.add(semantics.properties.tooltip!);
      }
    }
    for (final tooltip in tester.widgetList<Tooltip>(find.byType(Tooltip))) {
      if (offends(tooltip.message)) offenders.add(tooltip.message!);
    }
    expect(
      offenders,
      isEmpty,
      reason:
          'This build sells nothing; $surface rendered paywall copy: '
          '$offenders',
    );
  }

  /// Entitlement is granted on Apple by construction; pin it in every mode so
  /// the comparison isolates the copy switch, not the entitlement.
  List<Override> withGrantedPro(List<Override> extra) => [
    ...baseOverrides,
    entitlementAccessProvider.overrideWithValue(
      const EntitlementAccessState(
        pro: EntitlementDecision.granted,
        sync: EntitlementDecision.granted,
      ),
    ),
    ...extra,
  ];

  Future<void> pumpFive(WidgetTester tester) async {
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  Future<void> drain(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  }

  group('chat screen, first launch with no API key', () {
    Future<void> pumpChat(WidgetTester tester) async {
      await tester.pumpWidget(
        createTestApp(
          overrides: withGrantedPro(streamOverrides()),
          child: const ChatScreen(),
        ),
      );
      await pumpFive(tester);
    }

    testWidgets('Apple: the key banner reads as a plain API-key instruction', (
      tester,
    ) async {
      configure(apple: true);
      await pumpChat(tester);

      expect(find.text(l10n().apiKeyRequiredDescription), findsOneWidget);
      expect(
        find.text(l10n().subscriptionRequiresApiKeyDescription),
        findsNothing,
      );
      expectNoPaywallCopy(tester);
      await drain(tester);
    });

    _remindersOnModes.forEach((name, mode) {
      testWidgets('$name: the key banner keeps its subscription copy', (
        tester,
      ) async {
        configure(apple: mode.apple, reminders: mode.reminders);
        await pumpChat(tester);

        expect(
          find.text(l10n().subscriptionRequiresApiKeyDescription),
          findsOneWidget,
        );
        await drain(tester);
      });
    });
  });

  group('model selector', () {
    Future<void> pumpSelector(WidgetTester tester) async {
      await tester.pumpWidget(
        createTestApp(
          overrides: withGrantedPro(const []),
          child: const ModelSelectionScreen(),
        ),
      );
      await pumpFive(tester);
    }

    testWidgets('Apple: the model list carries no tier or upgrade copy', (
      tester,
    ) async {
      configure(apple: true);
      await pumpSelector(tester);

      expect(find.text('PRO'), findsNothing);
      expectNoPaywallCopy(tester);
      await drain(tester);
    });
  });

  group('app shell upgrade nudge', () {
    Future<void> pumpBanner(WidgetTester tester) async {
      await tester.pumpWidget(
        createTestApp(
          overrides: withGrantedPro([
            sharedShowNudgeBannerProvider.overrideWith((_) async => true),
            sharedTrialAvailableProvider.overrideWithValue(true),
            sharedHighlightFeatureProvider.overrideWith(
              (_) async => PremiumFeature.cloudSync,
            ),
          ]),
          child: const Scaffold(body: UpgradeNudgeBanner()),
        ),
      );
      await pumpFive(tester);
    }

    testWidgets('Apple: the nudge banner renders nothing at all', (
      tester,
    ) async {
      configure(apple: true);
      await pumpBanner(tester);

      expect(find.byType(Text), findsNothing);
      expectNoPaywallCopy(tester);
      await drain(tester);
    });

    _remindersOnModes.forEach((name, mode) {
      testWidgets('$name: the nudge banner keeps its trial pitch', (
        tester,
      ) async {
        configure(apple: mode.apple, reminders: mode.reminders);
        await pumpBanner(tester);

        expect(find.text(l10n().tryProFreeFor30Days), findsOneWidget);
        await drain(tester);
      });
    });
  });

  group('subscription API-key-required sheet', () {
    Future<void> pumpSheet(WidgetTester tester) async {
      await tester.pumpWidget(
        createTestApp(
          overrides: withGrantedPro(const []),
          child: const Scaffold(body: SubscriptionApiKeyRequiredSheet()),
        ),
      );
      await pumpFive(tester);
    }

    testWidgets('Apple: the sheet reads as "add your API key"', (tester) async {
      configure(apple: true);
      await pumpSheet(tester);

      expect(find.text(l10n().apiKeyRequired), findsOneWidget);
      expect(find.text(l10n().apiKeyRequiredDescription), findsOneWidget);
      expectNoPaywallCopy(tester);
      await drain(tester);
    });

    _remindersOnModes.forEach((name, mode) {
      testWidgets('$name: the sheet keeps its subscription explanation', (
        tester,
      ) async {
        configure(apple: mode.apple, reminders: mode.reminders);
        await pumpSheet(tester);

        expect(
          find.text(l10n().subscriptionRequiresApiKeyDescription),
          findsOneWidget,
        );
        await drain(tester);
      });
    });
  });

  /// Every destination the router can reach, plus the Settings leaves the
  /// paid-copy sweep must cover. Keyed by the widget class the router
  /// constructs so [_routerScreens] can prove none escapes the sweep.
  /// Overrides that push a destination into the state where its paid-tier
  /// signal would appear; without them the sweep pumps an empty shell.
  final destinationOverrides = <String, List<Override>>{
    'DesktopViewerScreen': [
      desktopViewerFactoryProvider.overrideWithValue(null),
    ],
    'TasksScreen': taskOverrides(
      repository: FakeTasksRepository(),
      now: DateTime(2026, 10, 16),
    ),
    'DeviceManagementScreen': [
      userDevicesProvider.overrideWithValue(
        const AsyncData([
          DeviceInfo(
            id: 'one',
            deviceId: 'phone',
            deviceName: 'Samsung S24 Ultra',
            platform: 'android',
            isCurrentDevice: true,
            canSignOut: false,
          ),
        ]),
      ),
    ],
    'StatsScreen': [
      openRouterBalanceProvider.overrideWith(
        (_) async => const OpenRouterBalance(
          usage: 0,
          usageDaily: 0,
          usageWeekly: 0,
          usageMonthly: 0,
          isFreeTier: true,
        ),
      ),
      usageStatsProvider.overrideWith(
        (_) async => const UsageStats(
          totalConversations: 3,
          totalMessages: 12,
          messagesByRole: {},
          messagesByModel: {},
          conversationsByDate: {},
          totalTokens: 900,
          tokensByProvider: {},
          bookmarkedCount: 1,
        ),
      ),
    ],
  };

  final destinations = <String, Widget Function()>{
    'ConversationsListScreen': () => const ConversationsListScreen(),
    'ChatScreen': () => const ChatScreen(),
    'DesktopViewerScreen': () => const DesktopViewerScreen(
      target: DesktopHelpTarget('synthetic-binding', 'synthetic-help'),
    ),
    'SearchScreen': () => const SearchScreen(),
    'SettingsScreen': () => const SettingsScreen(),
    'HermesManagementScreen': () => const HermesManagementScreen(),
    'ModelSelectionScreen': () => const ModelSelectionScreen(),
    'SubscriptionScreen': () => const SubscriptionScreen(),
    'DeviceManagementScreen': () => const DeviceManagementScreen(),
    'ProjectsScreen': () => const ProjectsScreen(),
    'TasksScreen': () => const TasksScreen(),
    'AssistantHubScreen': () => const AssistantHubScreen(),
    'StatsScreen': () => const StatsScreen(),
    'SystemPromptsBody': () =>
        const Scaffold(body: SystemPromptsBody(embedded: true)),
    'SystemPromptSelector': () => const _OpensPromptSheet(),
    'ContactDeveloperSheet': () =>
        const Scaffold(body: ContactDeveloperSheet()),
    'OnboardingScreen': () => OnboardingScreen(onComplete: () {}),
    'AboutSection': () =>
        Scaffold(body: ListView(children: aboutSectionTiles())),
    'ChatSection': () => Scaffold(body: ListView(children: chatSectionTiles())),
  };

  /// Destinations whose whole point is to render nothing where nothing is
  /// sold: asserting they carry text would contradict the fix.
  const blankOnApple = <String>{'SubscriptionScreen'};

  group('route sweep: no paid copy on any reachable destination', () {
    destinations.forEach((name, build) {
      testWidgets('Apple: $name shows no paid-tier copy', (tester) async {
        configure(apple: true);
        await tester.pumpWidget(
          createTestApp(
            overrides: withGrantedPro([
              ...streamOverrides(),
              ...?destinationOverrides[name],
            ]),
            child: build(),
          ),
        );
        await pumpFive(tester);

        // A blank surface would pass the copy assertion vacuously, so every
        // destination must render something — except the ones defanged to
        // nothing on purpose.
        expect(
          find.byType(Text),
          blankOnApple.contains(name) ? findsNothing : findsWidgets,
          reason: '$name rendered no text at all; the sweep proved nothing',
        );
        expectNoPaywallCopy(tester, surface: name);
        await drain(tester);
      });
    });
  });

  group('leaf gates hold when the entitlement says denied', () {
    // The audit's point: `entitlementAccessProvider` hard-grants Pro on Apple,
    // so every ENT-gated paid signal is invisible only by accident. An
    // AgentTestConfig override or an entitlement refactor re-exposes them.
    // These pump the denied entitlement on an Apple build: the leaves
    // themselves must stay silent.
    late AppDatabase deniedDb;
    late List<Override> deniedOverrides;
    late SystemPrompt customPrompt;

    setUp(() async {
      final fixture = createTestOverrides(
        hasApiKey: false,
        effectivePro: false,
      );
      deniedOverrides = fixture.overrides;
      deniedDb = fixture.db;
      // Custom personas stay available with a denied Pro entitlement.
      customPrompt = await insertTestSystemPrompt(deniedDb, name: 'My persona');
    });

    tearDown(() async => deniedDb.close());

    final leaves = <String, Widget Function()>{
      'composer pills (ProBadge + ProLockIcon)': () => Scaffold(
        body: ChatInput(onSend: (_, _, {onAccepted}) async => false),
      ),
      'premium settings rows (StatusPill PRO)': () =>
          Scaffold(body: ListView(children: chatSectionTiles())),
      'create-persona button (proFeature + ProLockIcon)': () =>
          const Scaffold(body: SystemPromptsBody(embedded: true)),
      'free custom persona rows': () => const _OpensPromptSheet(),
      'ProBadge itself': () => const Scaffold(body: ProBadge.standard()),
      'ProLockIcon itself': () => const Scaffold(body: ProLockIcon()),
    };

    leaves.forEach((name, build) {
      testWidgets('Apple + denied: $name shows nothing paid', (tester) async {
        configure(apple: true);
        await tester.pumpWidget(
          createTestApp(
            overrides: [
              ...deniedOverrides,
              ...streamOverrides(systemPrompts: [customPrompt]),
            ],
            child: build(),
          ),
        );
        await pumpFive(tester);

        // The leaves stay mounted (nothing is deleted) but must paint
        // nothing: no "Pro" label, no padlock, no PRO pill.
        for (final leaf in [find.byType(ProBadge), find.byType(ProLockIcon)]) {
          expect(
            find.descendant(of: leaf, matching: find.byType(Text)),
            findsNothing,
          );
          expect(
            find.descendant(of: leaf, matching: find.byType(Icon)),
            findsNothing,
          );
        }
        expect(find.text('Pro'), findsNothing);
        expect(find.text('PRO'), findsNothing);
        expectNoPaywallCopy(tester, surface: name);
        await drain(tester);
      });
    });

    testWidgets('non-Apple + denied: agent settings have no Pro row', (
      tester,
    ) async {
      configure(apple: false);
      await tester.pumpWidget(
        createTestApp(
          overrides: deniedOverrides,
          child: Scaffold(body: ListView(children: chatSectionTiles())),
        ),
      );
      await pumpFive(tester);

      expect(find.text('PRO'), findsNothing);
      await drain(tester);
    });

    testWidgets('non-Apple: ProBadge and ProLockIcon still render', (
      tester,
    ) async {
      configure(apple: false);
      await tester.pumpWidget(
        createTestApp(
          overrides: deniedOverrides,
          child: const Scaffold(
            body: Column(children: [ProBadge.standard(), ProLockIcon()]),
          ),
        ),
      );
      await pumpFive(tester);

      expect(find.text('PRO'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byType(ProLockIcon),
          matching: find.byType(Icon),
        ),
        findsOneWidget,
      );
      await drain(tester);
    });
  });

  group('contact developer, reason picker opened', () {
    // The reason chips are visible in the sheet without opening a menu.
    Future<void> openReasons(WidgetTester tester) async {
      await tester.pumpWidget(
        createTestApp(
          overrides: withGrantedPro(const []),
          child: const Scaffold(body: ContactDeveloperSheet()),
        ),
      );
      await pumpFive(tester);
    }

    testWidgets('Apple: no billing reason in the list', (tester) async {
      configure(apple: true);
      await openReasons(tester);

      expect(find.text(l10n().contactReasonBug), findsWidgets);
      expect(find.text(l10n().contactReasonBilling), findsNothing);
      expectNoPaywallCopy(tester, surface: 'contact reason picker');
      await drain(tester);
    });

    _remindersOnModes.forEach((name, mode) {
      testWidgets('$name: the billing reason is still offered', (tester) async {
        configure(apple: mode.apple, reminders: mode.reminders);
        await openReasons(tester);

        expect(find.text(l10n().contactReasonBilling), findsWidgets);
        await drain(tester);
      });
    });
  });

  group('the one paywall entry point', () {
    Future<void> pumpGateButton(WidgetTester tester) async {
      await tester.pumpWidget(
        createTestApp(
          overrides: withGrantedPro(const []),
          child: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () => UpgradeGate.show(context),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      );
      await pumpFive(tester);
      await tester.tap(find.text('open'));
      await pumpFive(tester);
    }

    testWidgets('Apple: UpgradeGate.show opens nothing', (tester) async {
      configure(apple: true);
      await pumpGateButton(tester);

      expect(find.text(l10n().proHeroHeadlineLine1), findsNothing);
      expectNoPaywallCopy(tester);
      await drain(tester);
    });
  });
}
