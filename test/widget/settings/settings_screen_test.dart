// SPDX-License-Identifier: MIT
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/services/analytics/sentry_service.dart';
import 'package:unboundchat/services/analytics/analytics_providers.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/core/config/app_icons.dart';
import 'package:unboundchat/features/assistant_hub/presentation/screens/assistant_hub_screen.dart';
import 'package:unboundchat/features/connectors/presentation/google_connector_settings_controller.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/settings/presentation/providers/app_version_provider.dart';
import 'package:unboundchat/features/settings/presentation/screens/advanced_settings_screen.dart';
import 'package:unboundchat/features/settings/presentation/screens/sync_settings_screen.dart';
import 'package:unboundchat/features/settings/presentation/screens/settings_screen.dart';
import 'package:unboundchat/features/settings/presentation/widgets/settings_profile_card.dart';
import 'package:unboundchat/features/settings/presentation/widgets/settings_toggle_row.dart';
import 'package:unboundchat/features/settings/presentation/widgets/settings_row.dart';
import 'package:unboundchat/features/settings/presentation/widgets/settings_search.dart';
import 'package:unboundchat/services/update/update_provider.dart';
import 'package:unboundchat/services/settings/dev_mode_provider.dart';
import 'package:unboundchat/services/subscription/debug_pro_service.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';
import 'package:unboundchat/services/subscription/subscription_status.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';

class _MockSentryService extends Mock implements SentryService {}

class _FakeAnalyticsService extends AnalyticsService {
  bool enabled = true;
  final List<bool> enabledValues = [];

  @override
  bool get isEnabled => enabled;

  @override
  Future<void> setEnabled(bool enabled) async {
    this.enabled = enabled;
    enabledValues.add(enabled);
  }
}

class _EnabledDevMode extends Notifier<bool> implements DevModeNotifier {
  @override
  bool build() => true;

  @override
  Future<void> setEnabled(bool enabled) async => state = enabled;
}

class _RecordingDebugProService extends DebugProService {
  _RecordingDebugProService() : super(enabled: true);

  int versionTaps = 0;

  @override
  Future<VersionTapResult> handleVersionTap() async {
    versionTaps++;
    return VersionTapResult.tapsRemaining(4);
  }
}

void main() {
  group('SettingsScreen', () {
    late List<Override> overrides;

    setUp(() async {
      await initTestPreferences();
      final result = createTestOverrides(
        subscriptionStatus: SubscriptionStatus.free(
          verification: EntitlementVerification.serverBilling,
        ),
        effectivePro: false,
      );
      overrides = <Override>[
        ...result.overrides,
        ...streamOverrides(),
        // Avoid PackageInfo.fromPlatform() in tests
        appVersionProvider.overrideWith((_) => Future.value('1.0.0+1')),
        // Avoid 5-second Future.delayed timer in tests
        autoUpdateCheckProvider.overrideWith((_) => Future.value()),
        // The Connectors section tile watches the Google connector snapshot;
        // keep it a plain value stream so no repository timers leak.
        googleConnectorSettingsSnapshotProvider.overrideWith(
          (_) => Stream.value(GoogleConnectorSettingsSnapshot.empty),
        ),
        // Advanced Settings mounts the budget tile, which otherwise resolves
        // the fielded OpenRouter service and calls its balance endpoint.
        asyncOpenRouterServiceProvider.overrideWith((_) => Future.value()),
      ];
    });

    Widget buildSubject() {
      return createTestApp(overrides: overrides, child: const SettingsScreen());
    }

    Future<void> openAdvancedSettings(WidgetTester tester) async {
      // The section header has the same text; scroll to the tappable tile.
      final target = find.widgetWithText(SettingsRow, 'Advanced Settings');
      await tester.scrollUntilVisible(
        target,
        350,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      await tester.tap(target);
      await tester.pumpAndSettle();
      expect(find.byType(AdvancedSettingsScreen), findsOneWidget);
    }

    testWidgets('renders without crash', (tester) async {
      await tester.pumpWidget(buildSubject());
      await tester.pumpAndSettle();

      expect(find.byType(SettingsScreen), findsOneWidget);
    });

    testWidgets('guest profile opens sync setup', (tester) async {
      await tester.pumpWidget(buildSubject());
      await tester.pumpAndSettle();

      await tester.tap(find.byType(SettingsProfileCard));
      await tester.pumpAndSettle();

      expect(find.byType(SyncSettingsScreen), findsOneWidget);
    });

    testWidgets('release Dev Mode cannot reach the Debug Pro gesture', (
      tester,
    ) async {
      final debugPro = _RecordingDebugProService();
      overrides.addAll([
        isDebugBuildProvider.overrideWithValue(false),
        devModeProvider.overrideWith(_EnabledDevMode.new),
        debugProServiceProvider.overrideWithValue(debugPro),
      ]);

      await tester.pumpWidget(buildSubject());
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        find.text('1.0.0+1 (Dev)'),
        350,
        scrollable: find.byType(Scrollable).first,
      );

      for (var tap = 0; tap < 5; tap++) {
        await tester.tap(find.text('1.0.0+1 (Dev)'));
        await tester.pump();
      }

      expect(debugPro.versionTaps, 0);
      expect(find.textContaining('Pro:'), findsNothing);
    });

    testWidgets('shows API keys section', (tester) async {
      await tester.pumpWidget(buildSubject());
      await tester.pumpAndSettle();

      // Provider credentials stay visible in the top-level BYOK settings.
      expect(find.text('OpenRouter'), findsOneWidget);
    });

    testWidgets('shows provider icons', (tester) async {
      await tester.pumpWidget(buildSubject());
      await tester.pumpAndSettle();

      // Each API provider has its own icon
      expect(find.byIcon(AppIcons.router), findsOneWidget);
    });

    testWidgets('advanced settings does not duplicate API keys', (
      tester,
    ) async {
      await tester.pumpWidget(buildSubject());
      await tester.pumpAndSettle();
      await openAdvancedSettings(tester);

      expect(find.text('OpenRouter'), findsNothing);
      expect(find.textContaining('API keys'), findsNothing);
    });

    testWidgets('scrollable content', (tester) async {
      await tester.pumpWidget(buildSubject());
      await tester.pumpAndSettle();

      final scrollable = find.byType(Scrollable);
      expect(scrollable, findsWidgets);
    });

    testWidgets('Russian search accepts English and localized setting titles', (
      tester,
    ) async {
      const locale = Locale('ru');
      final l10n = await AppLocalizations.delegate.load(locale);
      await tester.pumpWidget(
        createTestApp(
          overrides: overrides,
          locale: locale,
          child: const SettingsScreen(),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byIcon(AppIcons.search));
      await tester.pumpAndSettle();
      for (final query in ['theme', l10n.themeMode]) {
        await tester.enterText(find.byType(TextField), query);
        await tester.pumpAndSettle();
        expect(find.text(l10n.themeMode), findsWidgets);
        expect(find.text(l10n.noResultsFound), findsNothing);
      }
      await tester.tap(find.widgetWithText(ListTile, l10n.themeMode));
      await tester.pumpAndSettle();
      expect(find.text(l10n.accentColor), findsOneWidget);
      expect(find.text(l10n.language), findsOneWidget);
    });

    testWidgets('search icon in app bar', (tester) async {
      await tester.pumpWidget(buildSubject());
      await tester.pumpAndSettle();

      expect(find.byIcon(AppIcons.search), findsOneWidget);
    });

    testWidgets('includes Assistant hub and searchable memory entry', (
      tester,
    ) async {
      await tester.pumpWidget(buildSubject());
      await tester.pumpAndSettle();

      // Hermes now renders in the API keys section above Chat, pushing
      // Assistant Hub's tile below the default test viewport.
      await tester.scrollUntilVisible(
        find.text('Assistant'),
        250,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();

      expect(find.text('Assistant'), findsOneWidget);
      expect(
        searchableSettings.any((item) => item.id == 'agent_memories'),
        isTrue,
      );
      expect(
        searchableSettings
            .singleWhere((item) => item.id == 'agent_memories')
            .screenBuilder(),
        isA<AssistantHubScreen>(),
      );
    });

    testWidgets('shows Agents as the tile directly after Self-Hosted Models', (
      tester,
    ) async {
      await tester.pumpWidget(buildSubject());
      await tester.pumpAndSettle();

      final scrollable = find.byType(Scrollable).first;
      await tester.scrollUntilVisible(
        find.text('Agents'),
        250,
        scrollable: scrollable,
      );
      await tester.pumpAndSettle();

      // Agents must render exactly once, immediately after Self-Hosted
      // Models (both now live in apiKeysSectionTiles()) and before the
      // Chat section's first tile — proving chatSectionTiles() no longer
      // carries it.
      expect(find.text('Agents'), findsOneWidget);
      final selfHostedTop = tester
          .getTopLeft(find.text('Self-Hosted Models'))
          .dy;
      final agentsTop = tester.getTopLeft(find.text('Agents')).dy;
      final assistantTop = tester.getTopLeft(find.text('Assistant')).dy;
      expect(selfHostedTop, lessThan(agentsTop));
      expect(agentsTop, lessThan(assistantTop));
    });

    testWidgets('free users can opt out of telemetry', (tester) async {
      final analytics = _FakeAnalyticsService();
      final sentry = _MockSentryService();
      when(() => sentry.saveTelemetryChoice(false)).thenAnswer((_) {
        final done = analytics.setEnabled(false);
        return (acknowledged: done, completion: done);
      });
      final result = createTestOverrides(
        subscriptionStatus: SubscriptionStatus.free(
          verification: EntitlementVerification.serverBilling,
        ),
        effectivePro: false,
      );
      final freeOverrides = <Override>[
        ...result.overrides,
        ...streamOverrides(),
        appVersionProvider.overrideWith((_) => Future.value('1.0.0+1')),
        autoUpdateCheckProvider.overrideWith((_) => Future.value()),
        googleConnectorSettingsSnapshotProvider.overrideWith(
          (_) => Stream.value(GoogleConnectorSettingsSnapshot.empty),
        ),
        asyncOpenRouterServiceProvider.overrideWith((_) => Future.value()),
        analyticsServiceProvider.overrideWithValue(analytics),
        sentryServiceProvider.overrideWithValue(sentry),
      ];

      await tester.pumpWidget(
        createTestApp(overrides: freeOverrides, child: const SettingsScreen()),
      );
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        find.text('Help Improve UnboundChat'),
        350,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.drag(find.byType(Scrollable).first, const Offset(0, -80));
      await tester.pumpAndSettle();

      final setting = find.ancestor(
        of: find.text('Help Improve UnboundChat'),
        matching: find.byType(SettingsToggleRow),
      );
      await tester.tap(setting);
      await tester.pumpAndSettle();

      verify(() => sentry.saveTelemetryChoice(false)).called(1);
      expect(analytics.enabledValues, [false]);
      expect(analytics.enabled, isFalse);
    });
  });
}
