// SPDX-License-Identifier: MIT
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/app_icons.dart';
import 'package:unboundchat/core/config/paywall_copy.dart';
import 'package:unboundchat/core/config/spacing.dart';
import 'package:unboundchat/core/navigation/app_routes.dart';
import 'package:unboundchat/core/widgets/interactive.dart';
import 'package:unboundchat/features/chat/presentation/desktop/chat_sidebar.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/subscription/premium_features.dart';
import 'package:unboundchat/shared/providers/subscription_presentation_provider.dart';
import 'package:unboundchat/shared/widgets/open_rail/open_corner.dart';
import 'package:unboundchat/shared/widgets/upgrade_nudge_banner.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/open_rail_golden_harness.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';

const _sidebar = ValueKey('sidebar');

Future<void> _pumpSidebar(
  WidgetTester tester,
  Brightness brightness, {
  Locale locale = const Locale('en'),
  double scale = 1,
  bool trialAvailable = true,
  GoRouter? router,
}) async {
  final (:overrides, :db) = createTestOverrides();
  addTearDown(db.close);
  PaywallCopy.debugShowPaidFeatureRemindersOverride = true;
  addTearDown(() => PaywallCopy.debugShowPaidFeatureRemindersOverride = null);
  final sidebar = Scaffold(
    body: Row(
      children: [
        RepaintBoundary(
          key: _sidebar,
          child: SizedBox(
            width: AppLayout.sidebarDesktop,
            child: ChatSidebar(
              selectedConversationId: null,
              filter: const SidebarAllChats(),
              onSelectConversation: (_) {},
              onNewChat: () {},
              onOpenSearch: () {},
              onOpenSettings: () {},
              onOpenSyncSettings: () {},
              onFilterChanged: (_) {},
            ),
          ),
        ),
      ],
    ),
  );
  await pumpOpenRailGolden(
    tester,
    brightness: brightness,
    locale: locale,
    textScale: scale,
    textDirection: locale.languageCode == 'ar'
        ? TextDirection.rtl
        : TextDirection.ltr,
    formFactor: OpenRailFormFactor.desktopCompact,
    overrides: [
      ...overrides,
      ...streamOverrides(settled: true),
      sharedTrialAvailableProvider.overrideWithValue(trialAvailable),
      sharedShowNudgeBannerProvider.overrideWithValue(const AsyncData(true)),
      sharedHighlightFeatureProvider.overrideWithValue(
        const AsyncData(PremiumFeature.cloudSync),
      ),
    ],
    home: router == null
        ? sidebar
        : InheritedGoRouter(goRouter: router, child: sidebar),
  );
}

// Let Drift close the sidebar streams before the test binding checks timers.
Future<void> _unmountSidebar(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump(const Duration(milliseconds: 1));
}

void main() {
  setUpAll(loadDesignGoldenFonts);
  setUp(initTestPreferences);
  for (final brightness in Brightness.values) {
    testWidgets('sidebar upgrade card ${brightness.name}', (tester) async {
      await _pumpSidebar(tester, brightness);
      final card = find.descendant(
        of: find.byType(UpgradeNudgeBanner),
        matching: find.byType(OpenCornerBox),
      );
      final bounds = tester.getRect(card);
      expect(bounds.height, lessThanOrEqualTo(120));
      final close = find.descendant(
        of: card,
        matching: find.byIcon(AppIcons.close),
      );
      expect(tester.getCenter(close).dy, bounds.center.dy);
      final target = find
          .ancestor(of: close, matching: find.byType(Interactive))
          .first;
      expect(
        tester.getSize(target),
        Size(44, bounds.height - 2 * AppSpacing.m),
      );
      final row = find.ancestor(of: card, matching: find.byType(Interactive));
      // The row paints its one-pixel divider inside its bottom edge.
      expect(tester.getRect(row).bottom - 1 - bounds.bottom, AppSpacing.s);
      for (final style in [InteractiveStyle.newChat, InteractiveStyle.search]) {
        final control = tester.getRect(
          find.byWidgetPredicate((w) => w is Interactive && w.style == style),
        );
        expect(bounds.left, control.left);
        expect(bounds.right, control.right);
      }
      await expectLater(
        find.byKey(_sidebar),
        matchesGoldenFile('goldens/upgrade_sidebar_${brightness.name}.png'),
      );
      await _unmountSidebar(tester);
    });
  }
  for (final language in ['en', 'de', 'ru', 'ar', 'ja', 'fr', 'pl']) {
    for (final scale in [1.0, 2.0]) {
      testWidgets('sidebar copy fits $language at ${scale}x', (tester) async {
        final locale = Locale(language);
        await _pumpSidebar(
          tester,
          Brightness.light,
          locale: locale,
          scale: scale,
        );
        final l = lookupAppLocalizations(locale);
        final title = find.text(l.premiumFeatureCloudSync);
        final body = find.text(l.tryProFreeFor30Days);
        final action = find.text(l.learnMore);
        for (final text in [title, body]) {
          final paragraph = tester.renderObject<RenderParagraph>(text);
          expect(paragraph.didExceedMaxLines, isFalse);
          expect(paragraph.maxLines, isNull);
          final column = find
              .ancestor(of: text, matching: find.byType(Column))
              .first;
          expect(tester.getSize(column).width, greaterThanOrEqualTo(120));
          if (language == 'en' && scale == 1) {
            expect(
              paragraph.getMinIntrinsicWidth(double.infinity),
              lessThanOrEqualTo(paragraph.size.width),
            );
          }
        }
        final bounds = tester.getRect(title);
        final link = tester.getRect(action);
        expect(link.top, greaterThan(tester.getRect(body).bottom));
        if (language == 'ar') {
          expect(link.right, bounds.right);
        } else {
          expect(link.left, bounds.left);
        }
        expect(tester.takeException(), isNull);
        await _unmountSidebar(tester);
      });
    }
  }
  testWidgets('Hungarian non-trial copy is complete at 280 px', (tester) async {
    const locale = Locale('hu');
    await _pumpSidebar(
      tester,
      Brightness.light,
      locale: locale,
      trialAvailable: false,
    );
    final copy = find.text(lookupAppLocalizations(locale).unlockAllFeatures);
    final paragraph = tester.renderObject<RenderParagraph>(copy);
    expect(paragraph.didExceedMaxLines, isFalse);
    expect(paragraph.maxLines, isNull);
    await _unmountSidebar(tester);
  });

  testWidgets('344 px phone keeps a 44 px dismiss target', (tester) async {
    PaywallCopy.debugShowPaidFeatureRemindersOverride = true;
    addTearDown(() => PaywallCopy.debugShowPaidFeatureRemindersOverride = null);
    await pumpOpenRailGolden(
      tester,
      brightness: Brightness.light,
      formFactor: OpenRailFormFactor.foldableClosed,
      home: const Scaffold(body: UpgradeNudgeBanner()),
      overrides: [
        sharedTrialAvailableProvider.overrideWithValue(true),
        sharedShowNudgeBannerProvider.overrideWithValue(const AsyncData(true)),
        sharedHighlightFeatureProvider.overrideWithValue(
          const AsyncData(PremiumFeature.cloudSync),
        ),
      ],
    );
    final target = find.byWidgetPredicate(
      (w) => w is Interactive && w.style == InteractiveStyle.iconGhost,
    );
    expect(
      tester.getSize(target),
      Size(
        44,
        tester.getSize(find.byType(OpenCornerBox)).height - 2 * AppSpacing.m,
      ),
    );
    expect(
      tester.getRect(target).right,
      tester.getRect(find.byType(OpenCornerBox)).right,
    );
  });

  for (final language in ['en', 'ar']) {
    for (final side in ['left', 'right']) {
      testWidgets(
        'tap 6 px to the $side of the close glyph dismisses in $language',
        (tester) async {
          await _pumpSidebar(
            tester,
            Brightness.light,
            locale: Locale(language),
          );
          final card = find.descendant(
            of: find.byType(UpgradeNudgeBanner),
            matching: find.byType(OpenCornerBox),
          );
          final glyph = tester.getRect(
            find.descendant(of: card, matching: find.byIcon(AppIcons.close)),
          );

          await tester.tapAt(
            side == 'left'
                ? glyph.centerLeft - const Offset(6, 0)
                : glyph.centerRight + const Offset(6, 0),
          );
          await tester.pump();
          expect(card, findsNothing);
          await _unmountSidebar(tester);
        },
      );
    }
  }
  testWidgets('Learn More shows the accent ring for keyboard focus only', (
    tester,
  ) async {
    await _pumpSidebar(tester, Brightness.light);
    final link = find.text(
      lookupAppLocalizations(const Locale('en')).learnMore,
    );
    final context = tester.element(link);
    final focus = Focus.of(context);
    final chroma = context.chroma;
    BoxDecoration decoration() =>
        tester
                .widget<DecoratedBox>(
                  find
                      .ancestor(of: link, matching: find.byType(DecoratedBox))
                      .first,
                )
                .decoration
            as BoxDecoration;

    final mouse = await tester.createGesture(kind: ui.PointerDeviceKind.mouse);
    await mouse.addPointer();
    await mouse.moveTo(tester.getCenter(link));
    await tester.pumpAndSettle();
    expect(decoration().color, chroma.surfaceRaised);
    expect(decoration().boxShadow, isNull);
    await mouse.removePointer();
    await tester.pumpAndSettle();

    for (var i = 0; i < 12 && !focus.hasPrimaryFocus; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pumpAndSettle();
    }
    expect(focus.hasPrimaryFocus, isTrue);
    expect(
      decoration().boxShadow,
      contains(BoxShadow(color: chroma.accentBorder, spreadRadius: 3)),
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pumpAndSettle();
    expect(decoration().boxShadow, isNull);
    await _unmountSidebar(tester);
  });

  testWidgets('both sidebar actions support keyboard and screen readers', (
    tester,
  ) async {
    final router = GoRouter(
      routes: [
        for (final path in ['/', SubscriptionRoute.path])
          GoRoute(path: path, builder: (_, _) => const SizedBox.shrink()),
      ],
    );
    addTearDown(router.dispose);
    await _pumpSidebar(tester, Brightness.light, router: router);
    final l = lookupAppLocalizations(const Locale('en'));
    for (final label in [l.learnMore, l.dismiss]) {
      final target = find.bySemanticsLabel(label);
      expect(target, findsOneWidget);
      final data = tester.getSemantics(target).getSemanticsData();
      expect(data.flagsCollection.isButton, isTrue);
      expect(data.flagsCollection.isFocused, isNot(ui.Tristate.none));
      expect(data.hasAction(ui.SemanticsAction.tap), isTrue);
      final child = label == l.learnMore
          ? find.text(label)
          : find.descendant(
              of: find.byType(UpgradeNudgeBanner),
              matching: find.byIcon(AppIcons.close),
            );
      Focus.of(tester.element(child)).requestFocus();
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      if (label == l.learnMore) {
        expect(
          router.routeInformationProvider.value.uri.path,
          SubscriptionRoute.path,
        );
      } else {
        expect(find.text(l.premiumFeatureCloudSync), findsNothing);
      }
    }
    await _unmountSidebar(tester);
  });
}
