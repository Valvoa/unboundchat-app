// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/presentation/widgets/agent_failure_report_action.dart';
import 'package:unboundchat/features/chat/presentation/widgets/message_bubble.dart';
import 'package:unboundchat/features/support/domain/developer_contact.dart';
import 'package:unboundchat/features/support/presentation/widgets/contact_developer_sheet.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';
import '../../helpers/test_provider_overrides.dart';
import 'message_bubble_report_test_support.dart';

void main() {
  setUpAll(loadDesignGoldenFonts);
  setUp(initTestPreferences);

  for (final brightness in Brightness.values) {
    for (final formFactor in DesignGoldenFormFactor.values) {
      testWidgets(
        'failed v2 Report problem ${brightness.name} ${formFactor.name}',
        (tester) async {
          tester.view.physicalSize = Size(
            formFactor.isDesktop ? 1280 : 320,
            900,
          );
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.reset);
          final setup = createTestOverrides();
          addTearDown(() => tester.runAsync(setup.db.close));
          const boundary = ValueKey('failed-runtime-message');
          var retries = 0;
          await pumpDesignGolden(
            tester,
            brightness: brightness,
            formFactor: formFactor,
            textScale: formFactor.isDesktop ? 1 : 1.3,
            tickerModeEnabled: true,
            overrides: [...setup.overrides, ...failedRuntimeMessageOverrides()],
            home: Scaffold(
              body: Column(
                children: [
                  RepaintBoundary(
                    key: boundary,
                    child: Builder(
                      builder: (context) => ColoredBox(
                        color: context.chroma.canvas,
                        child: MessageBubble(
                          message: failedRuntimeMessage(),
                          onRetry: () => retries++,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          );
          final l = AppLocalizations.of(
            tester.element(find.byType(MessageBubble)),
          )!;
          expect(find.text(l.retry), findsOneWidget);
          expect(find.text(l.reportProblem), findsOneWidget);
          expect(find.text(l.agentFailureCategoryNetwork), findsOneWidget);
          expect(find.text(l.failedToSend), findsNothing);
          final retrySurface = find.descendant(
            of: find.widgetWithText(TextButton, l.retry),
            matching: find.byType(Material),
          );
          // Beside a text-only Retry the report action is quiet text: no
          // outline, never louder than Retry, on the same line and centre.
          final reportOutline = find.descendant(
            of: find.byType(AgentFailureReportAction),
            matching: find.byWidgetPredicate(
              (widget) =>
                  widget is Container &&
                  widget.decoration is BoxDecoration &&
                  (widget.decoration! as BoxDecoration).border != null,
            ),
          );
          expect(reportOutline, findsNothing);
          final reportLabel = find.text(l.reportProblem);
          expect(
            tester.getCenter(reportLabel).dy,
            moreOrLessEquals(tester.getCenter(retrySurface).dy, epsilon: 1),
          );
          expect(
            tester.getTopLeft(reportLabel).dx,
            greaterThan(tester.getTopRight(retrySurface).dx),
          );
          expect(
            tester.getSize(find.byType(AgentFailureReportAction)).height,
            greaterThanOrEqualTo(44),
          );
          await expectLater(
            find.byKey(boundary),
            matchesGoldenFile(
              'goldens/message_bubble_report_${formFactor.isDesktop ? 'desktop' : '320'}_${brightness.name}.png',
            ),
          );
          await tester.tap(find.text(l.retry));
          expect(retries, 1);
          final report = find.bySemanticsLabel(l.reportProblem);
          expect(tester.getSemantics(report).flagsCollection.isButton, isTrue);
          await tester.tap(report);
          await tester.pumpAndSettle();
          expect(retries, 1);
          final sheet = tester.widget<ContactDeveloperSheet>(
            find.byType(ContactDeveloperSheet),
          );
          expect(sheet.initialReason, ContactReason.bug);
          expect(sheet.initialAttachDiagnostics, isTrue);
          // Diagnostics preset on; the log text switch below it stays off.
          final toggles = tester.widgetList<Checkbox>(find.byType(Checkbox));
          expect(toggles.map((toggle) => toggle.value), [true, false]);
          expect(tester.takeException(), isNull);
        },
      );
    }
  }

  for (final locale in ['ru', 'ar']) {
    testWidgets('failed v2 actions fit 320 at 1.3 in $locale', (tester) async {
      tester.view.physicalSize = const Size(320, 900);
      tester.view.devicePixelRatio = 1;
      tester.platformDispatcher.textScaleFactorTestValue = 1.3;
      addTearDown(tester.view.reset);
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      final setup = createTestOverrides();
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.runAsync(setup.db.close);
      });
      await tester.pumpWidget(
        createTestApp(
          locale: Locale(locale),
          overrides: [...setup.overrides, ...failedRuntimeMessageOverrides()],
          child: Scaffold(
            body: MessageBubble(
              message: failedRuntimeMessage(),
              onRetry: () {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final l = AppLocalizations.of(
        tester.element(find.byType(MessageBubble)),
      )!;
      expect(find.text(l.retry), findsOneWidget);
      expect(find.text(l.reportProblem), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  for (final kind in ['ordinary', 'interrupted', 'cancelled', 'no retry']) {
    testWidgets('Report problem absent for $kind message', (tester) async {
      final setup = createTestOverrides();
      await tester.pumpWidget(
        createTestApp(
          overrides: [...setup.overrides, ...failedRuntimeMessageOverrides()],
          child: Scaffold(
            body: MessageBubble(
              message: kind == 'ordinary'
                  ? buildTestMessage(status: MessageStatus.failed)
                  : failedRuntimeMessage(
                      status: switch (kind) {
                        'interrupted' => MessageStatus.interrupted,
                        'cancelled' => MessageStatus.cancelled,
                        _ => MessageStatus.failed,
                      },
                    ),
              onRetry: kind == 'no retry' ? null : () {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(AgentFailureReportAction), findsNothing);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(setup.db.close);
    });
  }
}
