// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart' show Value;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/services.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/features/chat/presentation/screens/image_gallery_screen.dart';
import 'package:unboundchat/features/chat/presentation/screens/search_screen.dart';
import 'package:unboundchat/features/chat/presentation/widgets/search_highlighted_text.dart';
import 'package:unboundchat/features/models/presentation/screens/model_selection_screen.dart';
import 'package:unboundchat/features/subscription/presentation/screens/subscription_screen.dart';
import 'package:unboundchat/services/subscription/desktop_subscription_service.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';
import 'package:unboundchat/services/subscription/subscription_status.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/test_data_builders.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';

enum _LongTailSurface { search, models, gallery, subscription }

void main() {
  setUpAll(loadDesignGoldenFonts);

  for (final surface in _LongTailSurface.values) {
    for (final brightness in Brightness.values) {
      for (final formFactor in DesignGoldenFormFactor.values) {
        testWidgets(
          '${surface.name} ${brightness.name} ${formFactor.name} golden',
          (tester) async {
            prepareDesignGoldenViewport(tester, formFactor);
            await initTestPreferences(values: {'app_locale': 'en'});
            final (:overrides, :db) = createTestOverrides(
              subscriptionStatus: SubscriptionStatus.free(
                verification: EntitlementVerification.serverBilling,
              ),
              effectivePro: false,
            );
            addTearDown(db.close);

            final home = switch (surface) {
              _LongTailSurface.search => const SearchScreen(),
              _LongTailSurface.models => const ModelSelectionScreen(),
              _LongTailSurface.gallery => const ImageGalleryScreen(
                conversationId: 1,
              ),
              _LongTailSurface.subscription => const SubscriptionScreen(),
            };
            final root = switch (surface) {
              _LongTailSurface.search => find.byType(SearchScreen),
              _LongTailSurface.models => find.byType(ModelSelectionScreen),
              _LongTailSurface.gallery => find.byType(ImageGalleryScreen),
              _LongTailSurface.subscription => find.byType(SubscriptionScreen),
            };

            await pumpDesignGolden(
              tester,
              brightness: brightness,
              formFactor: formFactor,
              overrides: [
                ...overrides,
                ...streamOverrides(),
                conversationImagesProvider(
                  1,
                ).overrideWithValue(const AsyncData(<Attachment>[])),
                debugProHonoredProvider.overrideWithValue(false),
                monthlyPackageProvider.overrideWithValue(const AsyncData(null)),
                yearlyPackageProvider.overrideWithValue(const AsyncData(null)),
                // Desktop prices come from RevenueCat Web Billing; pin the
                // live catalog (EUR 19.99/year, no monthly product) so the
                // golden renders a real price instead of a network race.
                desktopPlanPricesProvider.overrideWithValue(
                  const AsyncData(
                    DesktopPlanPrices(
                      yearly: DesktopPlanPrice(
                        planId: 'pro_yearly',
                        amount: 19.99,
                        currencyCode: 'EUR',
                        trialPeriodDuration: 'P1M',
                      ),
                    ),
                  ),
                ),
              ],
              home: home,
            );

            expect(root, findsOneWidget);
            await expectLater(
              root,
              matchesGoldenFile(
                'goldens/${surface.name}_${brightness.name}_${formFactor.name}.png',
              ),
            );
          },
        );
      }
    }
  }

  for (final brightness in Brightness.values) {
    for (final surface in [_LongTailSurface.search, _LongTailSurface.models]) {
      testWidgets('${surface.name} dialog ${brightness.name} golden', (
        tester,
      ) async {
        prepareDesignGoldenViewport(tester, DesignGoldenFormFactor.desktop);
        await initTestPreferences(values: {'app_locale': 'en'});
        final (:overrides, :db) = createTestOverrides();
        addTearDown(db.close);
        await pumpDesignGolden(
          tester,
          brightness: brightness,
          formFactor: DesignGoldenFormFactor.desktop,
          overrides: overrides,
          home: _OverlayGoldenLaunch(
            child: surface == _LongTailSurface.search
                ? const SearchScreen()
                : const ModelSelectionScreen(),
          ),
        );
        await tester.pump(const Duration(milliseconds: 1));
        await expectLater(
          find.byType(MaterialApp),
          matchesGoldenFile(
            'goldens/${surface.name}_dialog_${brightness.name}.png',
          ),
        );
      });
    }
  }

  for (final brightness in Brightness.values) {
    for (final state in ['results', 'no_results', 'recent', 'palette_result']) {
      testWidgets('search $state ${brightness.name} golden', (tester) async {
        final palette = state == 'palette_result';
        prepareDesignGoldenViewport(
          tester,
          palette
              ? DesignGoldenFormFactor.desktop
              : DesignGoldenFormFactor.mobile,
        );
        await initTestPreferences(values: {'app_locale': 'en'});
        final (:overrides, :db) = createTestOverrides();
        addTearDown(db.close);
        if (state == 'results' || state == 'recent' || palette) {
          final conversation = await insertTestConversation(
            db,
            title: 'Ferry schedule for Split',
            updatedAt: DateTime(2024, 5, 1),
          );
          final message = await insertTestMessage(
            db,
            conversationId: conversation.id,
            content: 'The ferry leaves at nine.',
          );
          // Search now reads the real saved time; keep this fixture independent
          // of the wall clock so its screenshots stay stable.
          await (db.update(
            db.messages,
          )..where((row) => row.id.equals(message.id))).write(
            MessagesCompanion(createdAt: Value(DateTime(2024, 5, 1, 9, 42))),
          );
        }
        await pumpDesignGolden(
          tester,
          brightness: brightness,
          formFactor: palette
              ? DesignGoldenFormFactor.desktop
              : DesignGoldenFormFactor.mobile,
          overrides: overrides,
          home: palette
              ? const _OverlayGoldenLaunch(child: SearchScreen())
              : const SearchScreen(),
        );
        await tester.pump(const Duration(milliseconds: 1));
        await tester.enterText(
          find.byType(TextField),
          state == 'no_results' ? 'missing' : 'ferry',
        );
        await tester.pump(const Duration(milliseconds: 350));
        await tester.pumpAndSettle();
        if (state == 'recent') {
          await tester.testTextInput.receiveAction(TextInputAction.done);
          await tester.enterText(find.byType(TextField), '');
          await tester.pumpAndSettle();
        }
        if (palette) {
          await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
          await tester.pumpAndSettle();
        }
        if (state == 'results' || palette) {
          expect(find.byType(SearchHighlightedText), findsWidgets);
          expect(find.text('· 09:42'), findsOneWidget);
          expect(find.text('May 1'), findsOneWidget);
        }
        await expectLater(
          palette ? find.byType(MaterialApp) : find.byType(SearchScreen),
          matchesGoldenFile('goldens/search_${state}_${brightness.name}.png'),
        );
      });
    }
  }
}

class _OverlayGoldenLaunch extends StatefulWidget {
  const _OverlayGoldenLaunch({required this.child});
  final Widget child;

  @override
  State<_OverlayGoldenLaunch> createState() => _OverlayGoldenLaunchState();
}

class _OverlayGoldenLaunchState extends State<_OverlayGoldenLaunch> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      Navigator.of(context).push(
        PageRouteBuilder<void>(
          opaque: false,
          barrierColor: Theme.of(
            context,
          ).colorScheme.scrim.withValues(alpha: .55),
          pageBuilder: (_, _, _) => widget.child,
          transitionDuration: Duration.zero,
        ),
      );
    });
  }

  @override
  Widget build(BuildContext context) =>
      const Scaffold(body: Center(child: Text('Open Rail')));
}
