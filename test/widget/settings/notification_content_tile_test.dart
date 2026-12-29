// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sections/notifications_section.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/notifications/notification_content_settings.dart';

void main() {
  for (final brightness in Brightness.values) {
    testWidgets('details switch persists and has semantics in $brightness', (
      tester,
    ) async {
      SharedPreferences.setMockInitialValues({});
      final semantics = tester.ensureSemantics();

      final container = ProviderContainer();
      addTearDown(container.dispose);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            theme: brightness == Brightness.light
                ? AppTheme.buildLight()
                : AppTheme.buildDark(),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: const Scaffold(body: NotificationsSection()),
          ),
        ),
      );
      await tester.pumpAndSettle();
      const title = 'Show message details in notifications';
      expect(find.text(title), findsOneWidget);
      expect(find.bySemanticsLabel(RegExp(title)), findsWidgets);
      expect(
        container.read(notificationContentVisibilityProvider),
        NotificationContentVisibility.showContent,
      );
      await tester.tap(find.text(title));
      await tester.pumpAndSettle();
      expect(
        container.read(notificationContentVisibilityProvider),
        NotificationContentVisibility.anonymous,
      );
      expect(
        (await SharedPreferences.getInstance()).getString(
          'notification_content_visibility',
        ),
        'anonymous',
      );
      await tester.tap(find.text(title));
      await tester.pumpAndSettle();
      expect(
        container.read(notificationContentVisibilityProvider),
        NotificationContentVisibility.showContent,
      );
      semantics.dispose();
    });
  }
}
