// SPDX-License-Identifier: MIT
import 'package:unboundchat/services/free_tier/free_tier_providers.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:phosphor_flutter/phosphor_flutter.dart';
import 'package:unboundchat/core/config/app_icons.dart';
import 'package:unboundchat/core/config/accent_presets.dart';
import 'package:unboundchat/core/config/layout_class.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/models/presentation/screens/model_selection_screen.dart';
import 'package:unboundchat/features/models/presentation/widgets/model_row.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/shared/widgets/open_rail/pixel_fx_anchor.dart';
import 'package:unboundchat/shared/widgets/open_rail/pixel_fx_host.dart';
import 'package:unboundchat/shared/widgets/open_rail/rail_indicator.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/pill_chip.dart';
import 'package:unboundchat/services/free_tier/free_tier_service.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';

import '../../helpers/test_app.dart';
import '../../helpers/design_golden_harness.dart' show loadDesignGoldenFonts;
import '../../helpers/test_models.dart';
import '../../helpers/test_provider_overrides.dart';

void main() {
  late List<String> errorLogs;
  setUp(() {
    errorLogs = [];
    AppLogger.instance.installSessionSink(errorLogs.add);
  });
  tearDown(AppLogger.instance.clearSessionSink);

  setUpAll(loadDesignGoldenFonts);
  group('ModelSelectionScreen', () {
    late List<Override> overrides;

    setUp(() async {
      await initTestPreferences();
      final result = createTestOverrides();
      overrides = result.overrides;
    });

    Widget buildSubject({String? selectedModelKey}) {
      return createTestApp(
        overrides: overrides,
        child: ModelSelectionScreen(selectedModelKey: selectedModelKey),
      );
    }

    testWidgets('quota notice failure writes a safe event', (tester) async {
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            ...overrides,
            freeTierQuotaPresentationProvider.overrideWithValue(
              AsyncError(
                StateError('private quota details'),
                StackTrace.current,
              ),
            ),
          ],
          child: const ModelSelectionScreen(),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        errorLogs,
        contains(
          allOf(
            contains('event=model.quota_notice_load.failed'),
            contains('errorType=StateError'),
            contains('errorCode=async_read_failed'),
          ),
        ),
      );
      expect(errorLogs.join(), isNot(contains('private quota details')));
    });

    testWidgets('displays all test models', (tester) async {
      await tester.pumpWidget(buildSubject());
      await tester.pumpAndSettle();

      expect(find.text('GPT-4o'), findsWidgets);
      expect(find.text('Claude 3.5 Sonnet'), findsOneWidget);
    });

    testWidgets('ZDR filter is free and has no Pro badge', (tester) async {
      await tester.pumpWidget(buildSubject());
      await tester.pumpAndSettle();
      final zdr = tester.widget<PillChip>(
        find.byWidgetPredicate(
          (widget) => widget is PillChip && widget.label == 'ZDR',
        ),
      );
      expect(zdr.badge, isNull);
    });

    testWidgets('search hint and icon share one center line on touch', (
      tester,
    ) async {
      PlatformUI.debugIsDesktopOverride = false;
      addTearDown(() => PlatformUI.debugIsDesktopOverride = null);
      await tester.pumpWidget(
        createTestApp(
          overrides: overrides,
          theme: AppTheme.fromSeed(AccentPresets.defaultSeed, Brightness.light),
          child: const ModelSelectionScreen(),
        ),
      );
      await tester.pumpAndSettle();
      final field = find.byType(TextField);
      final row = find.ancestor(of: field, matching: find.byType(Row)).first;
      final icon = find
          .descendant(of: row, matching: find.byIcon(AppIcons.search))
          .first;
      expect(tester.getSize(field).height, 44);
      expect(
        (tester.getCenter(find.text('Search 6 models')).dy -
                tester.getCenter(icon).dy)
            .abs(),
        lessThan(1),
      );
    });

    testWidgets('search field is 40 high on desktop', (tester) async {
      PlatformUI.debugIsDesktopOverride = true;
      addTearDown(() => PlatformUI.debugIsDesktopOverride = null);
      await tester.pumpWidget(buildSubject());
      await tester.pumpAndSettle();
      expect(tester.getSize(find.byType(TextField)).height, 40);
      final field = find.byType(TextField);
      final row = find.ancestor(of: field, matching: find.byType(Row)).first;
      final icon = find
          .descendant(of: row, matching: find.byIcon(AppIcons.search))
          .first;
      for (final line in [
        find.text('Search 6 models'),
        find.byType(EditableText),
      ]) {
        expect(
          (tester.getCenter(line).dy - tester.getCenter(icon).dy).abs(),
          lessThan(1),
        );
      }
    });

    testWidgets('search filters models by name', (tester) async {
      await tester.pumpWidget(buildSubject());
      await tester.pumpAndSettle();

      final searchField = find.byType(TextField);
      expect(searchField, findsOneWidget);

      await tester.enterText(searchField, 'Claude');
      await tester.pumpAndSettle();

      expect(find.text('Claude 3.5 Sonnet'), findsOneWidget);
      expect(find.text('o3-mini'), findsNothing);
    });

    testWidgets('tapping model pops with selection', (tester) async {
      UnifiedModel? selectedModel;

      await tester.pumpWidget(
        createTestApp(
          overrides: overrides,
          child: Builder(
            builder: (context) => ElevatedButton(
              onPressed: () async {
                final result = await Navigator.push<UnifiedModel>(
                  context,
                  MaterialPageRoute(
                    builder: (_) => const ModelSelectionScreen(),
                  ),
                );
                selectedModel = result;
              },
              child: const Text('Open'),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();

      await tester.tap(find.text('Claude 3.5 Sonnet'));
      await tester.pumpAndSettle();

      expect(selectedModel?.name, 'Claude 3.5 Sonnet');
    });

    testWidgets('search field clears with X button', (tester) async {
      await tester.pumpWidget(buildSubject());
      await tester.pumpAndSettle();

      final searchField = find.byType(TextField);
      await tester.enterText(searchField, 'GPT');
      await tester.pumpAndSettle();

      // The clear (X) button appears once the search has content. Tap it
      // and verify all models are visible again.
      final clearButton = find.byIcon(AppIcons.close);
      if (clearButton.evaluate().isNotEmpty) {
        await tester.tap(clearButton.first);
        await tester.pumpAndSettle();
      }

      expect(find.text('Claude 3.5 Sonnet'), findsOneWidget);
    });

    testWidgets('renders selected model row', (tester) async {
      // Selection is conveyed via the Interactive(modelRow) `active` prop —
      // the navy left rail lights up. The legacy check-circle leading icon
      // is gone; assert the row still renders by its ValueKey.
      await tester.pumpWidget(
        buildSubject(selectedModelKey: testModelClaude35.uniqueKey),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(ValueKey(testModelClaude35.uniqueKey)), findsOneWidget);
      expect(find.byIcon(AppIcons.checkCircle), findsNothing);
      final rail = tester.widget<RailIndicator>(
        find.descendant(
          of: find.byKey(ValueKey(testModelClaude35.uniqueKey)),
          matching: find.byType(RailIndicator),
        ),
      );
      expect(rail.active, isTrue);
    });

    testWidgets('selection trails to the model pill', (tester) async {
      AppLayoutClass.debugOverride = AppLayoutClass.phone;
      addTearDown(() => AppLayoutClass.debugOverride = null);
      final hostKey = GlobalKey<PixelFxHostState>();
      await tester.pumpWidget(
        ProviderScope(
          overrides: overrides,
          child: MaterialApp(
            theme: AppTheme.light,
            locale: const Locale('en'),
            supportedLocales: AppLocalizations.supportedLocales,
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            builder: (_, child) => PixelFxHost(key: hostKey, child: child!),
            home: Scaffold(
              body: Column(
                children: [
                  const PixelFxAnchor(
                    id: PixelFxAnchorId.modelPill,
                    child: SizedBox(width: 100, height: 44),
                  ),
                  Builder(
                    builder: (context) => TextButton(
                      onPressed: () => Navigator.push(
                        context,
                        MaterialPageRoute<UnifiedModel>(
                          builder: (_) => const ModelSelectionScreen(),
                        ),
                      ),
                      child: const Text('Open picker'),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Open picker'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Claude 3.5 Sonnet'));
      await tester.pump(const Duration(milliseconds: 300));
      expect(hostKey.currentState!.debugParticleCount, 18);
    });

    testWidgets('reduced motion selects without a trail', (tester) async {
      AppLayoutClass.debugOverride = AppLayoutClass.phone;
      addTearDown(() => AppLayoutClass.debugOverride = null);
      final hostKey = GlobalKey<PixelFxHostState>();
      await tester.pumpWidget(
        ProviderScope(
          overrides: overrides,
          child: MaterialApp(
            theme: AppTheme.light,
            locale: const Locale('en'),
            supportedLocales: AppLocalizations.supportedLocales,
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(context).copyWith(disableAnimations: true),
              child: PixelFxHost(key: hostKey, child: child!),
            ),
            home: Scaffold(
              body: Column(
                children: [
                  const PixelFxAnchor(
                    id: PixelFxAnchorId.modelPill,
                    child: SizedBox(width: 100, height: 44),
                  ),
                  Builder(
                    builder: (context) => TextButton(
                      onPressed: () => Navigator.push(
                        context,
                        MaterialPageRoute<UnifiedModel>(
                          builder: (_) => const ModelSelectionScreen(),
                        ),
                      ),
                      child: const Text('Open picker'),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Open picker'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Claude 3.5 Sonnet'));
      await tester.pump(const Duration(milliseconds: 300));
      expect(hostKey.currentState!.debugParticleCount, 0);
    });

    testWidgets('favorite toggle flips the star icon', (tester) async {
      await tester.pumpWidget(buildSubject());
      await tester.pumpAndSettle();

      // Outline (Phosphor regular) stars exist for unpinned models.
      final outlineStars = find.byIcon(PhosphorIconsRegular.star);
      expect(outlineStars, findsWidgets);

      await tester.tap(outlineStars.first);
      await tester.pumpAndSettle();

      // After tapping, at least one filled (Phosphor fill) star should
      // appear — the model is now favorited.
      expect(find.byIcon(PhosphorIconsFill.star), findsWidgets);
    });

    testWidgets('screen renders without crash', (tester) async {
      await tester.pumpWidget(buildSubject());
      await tester.pumpAndSettle();

      expect(find.byType(ModelSelectionScreen), findsOneWidget);
    });

    testWidgets('Free filter excludes the paid auto router', (tester) async {
      const autoRouter = UnifiedModel(
        id: 'openrouter/auto',
        name: 'Auto router',
        provider: ApiProviderType.openRouter,
        promptPricing: -1,
        completionPricing: -1,
      );
      final result = createTestOverrides(
        models: [autoRouter, testModelGeminiFree],
      );
      addTearDown(result.db.close);
      await tester.pumpWidget(
        createTestApp(
          overrides: result.overrides,
          child: const ModelSelectionScreen(),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Auto router'), findsOneWidget);
      await tester.tap(
        find.byWidgetPredicate(
          (widget) => widget is PillChip && widget.label == 'Free',
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Auto router'), findsNothing);
      expect(find.text('Gemini 2.0 Flash (Free)'), findsOneWidget);
    });

    testWidgets('priced model without context does not say pending', (
      tester,
    ) async {
      const priced = UnifiedModel(
        id: 'priced/no-context',
        name: 'Priced without context',
        provider: ApiProviderType.openRouter,
        promptPricing: .000001,
      );
      await tester.pumpWidget(
        createTestApp(
          overrides: overrides,
          child: ModelRow(
            model: priced,
            isSelected: false,
            isFavorite: false,
            hasCustomSettings: false,
            onTap: (_) {},
            onToggleFavorite: () {},
            onOpenSettings: () {},
          ),
        ),
      );
      expect(find.text('OpenRouter'), findsOneWidget);
      expect(find.textContaining('pending'), findsNothing);
      expect(find.text('FREE'), findsNothing);
    });

    testWidgets('favorite star pops when turned on', (tester) async {
      await tester.pumpWidget(
        createTestApp(
          overrides: overrides,
          child: Scaffold(
            body: ModelRow(
              model: testModelClaude35,
              isSelected: false,
              isFavorite: false,
              hasCustomSettings: false,
              onTap: (_) {},
              onToggleFavorite: () {},
              onOpenSettings: () {},
            ),
          ),
        ),
      );
      await tester.tap(find.byIcon(PhosphorIconsRegular.star));
      await tester.pump(const Duration(milliseconds: 1));
      await tester.pump(const Duration(milliseconds: 220));
      final transforms = tester.widgetList<Transform>(
        find.ancestor(
          of: find.byIcon(PhosphorIconsRegular.star),
          matching: find.byType(Transform),
        ),
      );
      expect(
        transforms.any((transform) => transform.transform.entry(0, 0) > 1.2),
        isTrue,
      );
      await tester.pump(const Duration(milliseconds: 600));
    });

    testWidgets('hides free-tier notice for granted Pro access', (
      tester,
    ) async {
      final result = createTestOverrides(
        hasApiKey: false,
        isFreeTierMode: true,
        freeTierStatus: FreeTierStatus.zero(),
      );
      addTearDown(result.db.close);

      await tester.pumpWidget(
        createTestApp(
          overrides: <Override>[
            ...result.overrides,
            entitlementAccessProvider.overrideWithValue(
              const EntitlementAccessState(
                pro: EntitlementDecision.granted,
                sync: EntitlementDecision.granted,
              ),
            ),
          ],
          child: const ModelSelectionScreen(),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text(AppLocalizationsEn().freeTierModelsInfo), findsNothing);
    });
  });
}
