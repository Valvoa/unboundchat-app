// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/shared/widgets/app_feedback.dart';

import '../../helpers/design_golden_harness.dart';

/// Shows one Settings notice with the real error banner.
class _NoticeHost extends StatelessWidget {
  const _NoticeHost({required this.message});
  final String Function(AppLocalizations l10n) message;

  @override
  Widget build(BuildContext context) => Scaffold(
    body: Center(
      child: Builder(
        builder: (context) => TextButton(
          onPressed: () => AppFeedback.ownedError(
            context,
            message(AppLocalizations.of(context)!),
          ),
          child: const Text('Show'),
        ),
      ),
    ),
  );
}

void main() {
  setUpAll(loadDesignGoldenFonts);

  final notices = <String, String Function(AppLocalizations)>{
    'on unconfirmed': (l10n) => l10n.helpImproveAppOnUnconfirmed,
    'off incomplete': (l10n) => l10n.helpImproveAppOffIncomplete,
  };

  for (final locale in AppLocalizations.supportedLocales) {
    final l10n = lookupAppLocalizations(locale);
    for (final theme in [AppTheme.light, AppTheme.dark]) {
      for (final MapEntry(key: name, value: message) in notices.entries) {
        testWidgets('the $name notice fits 320x480 at text scale 2 / $locale / '
            '${theme.brightness.name}', (tester) async {
          tester.view.devicePixelRatio = 1;
          tester.view.physicalSize = const Size(320, 480);
          tester.view.padding = const FakeViewPadding(top: 24, bottom: 24);
          addTearDown(tester.view.reset);
          final semantics = tester.ensureSemantics();
          await tester.pumpWidget(
            ProviderScope(
              child: MaterialApp(
                locale: locale,
                theme: theme,
                builder: (context, child) => MediaQuery(
                  data: MediaQuery.of(
                    context,
                  ).copyWith(textScaler: const TextScaler.linear(2)),
                  child: child!,
                ),
                localizationsDelegates: AppLocalizations.localizationsDelegates,
                supportedLocales: AppLocalizations.supportedLocales,
                home: _NoticeHost(message: message),
              ),
            ),
          );
          await tester.tap(find.text('Show'));
          await tester.pumpAndSettle();

          final text = message(l10n);
          // The full message at the real text scale, in one live region.
          expect(find.text(text), findsOneWidget);
          expect(
            MediaQuery.textScalerOf(tester.element(find.text(text))).scale(14),
            closeTo(28, .01),
          );
          expect(
            find.byWidgetPredicate(
              (widget) =>
                  widget is Semantics &&
                  widget.properties.liveRegion == true &&
                  widget.properties.label == text,
            ),
            findsOneWidget,
          );
          final dismiss = find.widgetWithText(TextButton, l10n.dismiss);
          final rect = tester.getRect(dismiss);
          expect(rect.height, greaterThanOrEqualTo(44));
          expect(rect.top, greaterThanOrEqualTo(24));
          expect(rect.bottom, lessThanOrEqualTo(480 - 24));
          expect(rect.left, greaterThanOrEqualTo(0));
          expect(rect.right, lessThanOrEqualTo(320));
          expect(tester.takeException(), isNull);

          await tester.tap(dismiss);
          await tester.pumpAndSettle();
          expect(find.text(text), findsNothing);
          semantics.dispose();
        });
      }
    }
  }
}
