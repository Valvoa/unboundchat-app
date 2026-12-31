// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/settings/presentation/widgets/settings_card.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sync_sections/device_management_section.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';

import '../../helpers/test_app.dart';

void main() {
  setUp(initTestPreferences);

  for (final language in ['en', 'de', 'ar']) {
    testWidgets('attachment warning at 360 px and 200% ($language)', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(360, 640);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final platform = tester.platformDispatcher;
      platform.textScaleFactorTestValue = 2;
      addTearDown(platform.clearTextScaleFactorTestValue);

      final locale = Locale(language);
      final strings = lookupAppLocalizations(locale);
      final overrides = [
        attachmentSyncEnabledProvider.overrideWithBuild(
          (ref, notifier) => true,
        ),
      ];
      await tester.pumpWidget(
        createTestApp(
          locale: locale,
          overrides: overrides,
          child: Scaffold(
            // Keep the separate account card at normal size. The dialog and
            // the attachment card below use the platform text scale.
            body: MediaQuery.withNoTextScaling(
              child: DeviceManagementSection(
                userEmail: 'a@example.test',
                onSignOut: () {},
                showAttachmentToggle: true,
              ),
            ),
          ),
        ),
      );
      final toggle = find.text(strings.syncAttachments);
      await tester.ensureVisible(toggle);
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      final warning = find.text(strings.deleteAttachmentsWarning);
      expect(warning, findsOneWidget);
      if (language == 'en') {
        expect(
          strings.deleteAttachmentsWarning,
          'Turning this off deletes the images and files attached to your messages from the cloud. '
          'Everything in chat and project workspaces stays there, including copies of those attachments. '
          'While Cloud Sync is on, new workspace files and copies still upload with their contents encrypted. '
          'Your messages stay synced too. This cannot be undone.',
        );
      }
      expect(MediaQuery.textScalerOf(tester.element(warning)).scale(16), 32);
      final scroll = Scrollable.of(tester.element(warning)).position;
      expect(scroll.maxScrollExtent, greaterThan(0));
      await tester.drag(
        find.byType(SingleChildScrollView),
        Offset(0, -scroll.maxScrollExtent - 50),
      );
      await tester.pumpAndSettle();
      expect(scroll.extentAfter, 0);
      expect(
        find.widgetWithText(FilledButton, strings.delete).hitTestable(),
        findsOneWidget,
      );
      await tester.tap(find.widgetWithText(TextButton, strings.cancel));
      await tester.pumpAndSettle();
      expect(warning, findsNothing);

      // Exercise the real card with its original margins and toggle.
      final card = tester.widget<SettingsCard>(
        find.ancestor(of: toggle, matching: find.byType(SettingsCard)),
      );
      await tester.pumpWidget(
        createTestApp(
          locale: locale,
          overrides: overrides,
          child: Scaffold(body: ListView(children: [card])),
        ),
      );
      await tester.pumpAndSettle();
      final subtitle = find.text(strings.syncAttachmentsDescription);
      expect(MediaQuery.textScalerOf(tester.element(subtitle)).scale(12), 24);
      final paragraph = tester.renderObject<RenderParagraph>(subtitle);
      expect(paragraph.didExceedMaxLines, isFalse);
    });
  }
}
