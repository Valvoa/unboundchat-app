// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/presentation/widgets/research_progress_section.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sections/danger_zone_section.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';
import 'package:unboundchat/services/subscription/subscription_status.dart';
import 'package:unboundchat/services/sync/sync_auth_service.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';

import '../helpers/design_golden_harness.dart';
import '../helpers/test_app.dart';

void main() {
  setUpAll(loadDesignGoldenFonts);
  setUp(() async => initTestPreferences());

  for (final scale in [1.0, 1.5]) {
    for (final dialog in ['delete account', 'research refine']) {
      testWidgets('$dialog keeps field and action above keyboard at $scale', (
        tester,
      ) async {
        tester.view.physicalSize = const Size(320, 640);
        tester.view.devicePixelRatio = 1;
        tester.platformDispatcher.textScaleFactorTestValue = scale;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        addTearDown(tester.view.resetViewInsets);
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

        late final Finder action;
        if (dialog == 'delete account') {
          await tester.pumpWidget(
            createTestApp(
              overrides: [
                isSyncAuthenticatedProvider.overrideWithValue(true),
                syncAuthStateProvider.overrideWith(
                  (_) => Stream.value(SyncAuthState.authenticated),
                ),
                subscriptionStatusProvider.overrideWithValue(
                  AsyncData(SubscriptionStatus.free(userId: 'test')),
                ),
              ],
              child: Scaffold(
                body: ListView(children: dangerZoneSectionTiles()),
              ),
            ),
          );
          await tester.pumpAndSettle();
          final l10n = AppLocalizations.of(
            tester.element(find.byType(Scaffold)),
          )!;
          await tester.tap(find.text(l10n.deleteAccount));
          action = find.widgetWithText(FilledButton, l10n.deleteAccount);
        } else {
          await tester.pumpWidget(
            createTestApp(
              overrides: const [],
              child: const Scaffold(
                body: ResearchProgressSection(
                  researchLog: 'Research log',
                  onRefineResearch: _ignoreRefinement,
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();
          final l10n = AppLocalizations.of(
            tester.element(find.byType(ResearchProgressSection)),
          )!;
          await tester.tap(find.text(l10n.research));
          await tester.pumpAndSettle();
          await tester.tap(find.text(l10n.deepResearchRefineButton));
          action = find.widgetWithText(
            FilledButton,
            l10n.deepResearchRefineAction,
          );
        }

        await tester.pumpAndSettle();
        if (scale == 1.0 && dialog == 'delete account') {
          await expectLater(
            find.byType(MaterialApp),
            matchesGoldenFile('goldens/f2c_danger_dialog_light_mobile.png'),
          );
        }
        tester.view.viewInsets = const FakeViewPadding(bottom: 320);
        await tester.pumpAndSettle();
        final field = find.byType(TextField).last;
        expect(field, findsOneWidget);
        expect(action, findsOneWidget);
        await tester.ensureVisible(field);
        await tester.showKeyboard(field);
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        for (final target in [field, action]) {
          final rect = tester.getRect(target);
          expect(rect.left, greaterThanOrEqualTo(0));
          expect(rect.top, greaterThanOrEqualTo(0));
          expect(rect.right, lessThanOrEqualTo(320));
          expect(rect.bottom, lessThanOrEqualTo(320));
        }
      });
    }
  }
}

void _ignoreRefinement(String _) {}
