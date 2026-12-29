// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'dart:ui' show Tristate;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/config/backend_build_profile.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_delivery_status.dart';
import 'package:unboundchat/features/hermes/hermes_messenger.dart';
import 'package:unboundchat/features/support/data/repositories/developer_contact_repository.dart';
import 'package:unboundchat/features/support/presentation/widgets/contact_developer_sheet.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../helpers/deployment_fixtures.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';

void main() {
  final l = AppLocalizationsEn();
  final logs = <String>[];
  setUp(() async {
    await initTestPreferences();
    BackendBuildProfile.debugSelectedOverride = DeploymentFixtures.production;
    AppLogger.instance.installSessionSink(logs.add);
    logs.clear();
  });
  tearDown(() {
    BackendBuildProfile.debugSelectedOverride = null;
    AppLogger.instance.clearSessionSink();
  });

  for (final entry in ['Hermes notSent', 'Hermes stoppedRetrying']) {
    for (final optOut in [false, true]) {
      testWidgets('$entry opens Bug with diagnostics on, log text off; '
          'opt out=$optOut', (tester) async {
        final sent = <Map<String, dynamic>>[];
        var logReads = 0;
        final semantics = tester.ensureSemantics();
        await tester.pumpWidget(
          createTestApp(
            overrides: [
              messagesProvider(1).overrideWithValue(
                AsyncData([
                  buildTestMessage(
                    status: MessageStatus.failed,
                    content: 'PRIVATE_CHAT_SENTINEL',
                  ),
                ]),
              ),
              developerContactRepositoryProvider.overrideWithValue(
                DeveloperContactRepository(
                  analytics: AnalyticsService(),
                  logReader: () async {
                    logReads++;
                    return '[2026-07-19 12:00:00.000] ERROR   [API] request failed '
                        'LOG_TEXT_SENTINEL (errorType=StateError)';
                  },
                  sendOverride: (fields) async => sent.add(fields),
                ),
              ),
            ],
            child: Scaffold(
              body: HermesDeliveryStatus(
                delivery: HermesMessageDelivery(
                  localMessageId: 1,
                  status: entry == 'Hermes notSent'
                      ? HermesMessageDeliveryStatus.notSent
                      : HermesMessageDeliveryStatus.stoppedRetrying,
                  canRetry: true,
                  canCancel: false,
                ),
                onRetry: (_) {},
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final action = find.bySemanticsLabel(l.reportProblem);
        expect(action, findsOneWidget);
        expect(tester.getSize(action).height, greaterThanOrEqualTo(44));
        expect(tester.getSemantics(action).flagsCollection.isButton, isTrue);
        await tester.tap(find.text(l.reportProblem));
        await tester.pumpAndSettle();
        expect(find.byType(ContactDeveloperSheet), findsOneWidget);
        expect(
          tester
              .getSemantics(find.bySemanticsLabel(l.contactReasonBug))
              .flagsCollection
              .isSelected,
          Tristate.isTrue,
        );
        // First switch: metadata-only diagnostics. Second: the log text.
        final toggle = find.byType(Checkbox).first;
        expect(tester.widget<Checkbox>(toggle).value, isTrue);
        expect(sent, isEmpty);
        expect(logReads, 0);
        await tester.enterText(
          find.byType(TextFormField),
          'reader@example.com',
        );
        await tester.enterText(
          find.byType(TextField).last,
          'PRIVATE_NOTE_SENTINEL',
        );
        await tester.ensureVisible(toggle);
        if (optOut) {
          await tester.tap(toggle);
          await tester.pump();
          expect(tester.widget<Checkbox>(toggle).value, isFalse);
        }
        expect(sent, isEmpty);
        await tester.tap(find.text(l.contactDeveloperSubmit));
        await tester.pumpAndSettle();
        expect(sent, hasLength(1));
        expect((sent.single['context'] as Map)['reason'], 'bug');
        // The preset attaches only the metadata projection; the log text
        // never leaves without its own switch.
        final message = sent.single['message'] as String;
        expect(message, isNot(contains('LOG_TEXT_SENTINEL')));
        expect(message, isNot(contains('--- LOGS')));
        expect(
          message,
          optOut
              ? isNot(contains('--- DIAGNOSTICS ---'))
              : contains('--- DIAGNOSTICS ---'),
        );
        expect(logReads, optOut ? 0 : 1);
        expect(logs.join(), isNot(contains('PRIVATE_CHAT_SENTINEL')));
        expect(logs.join(), isNot(contains('PRIVATE_NOTE_SENTINEL')));
        expect(tester.takeException(), isNull);
        semantics.dispose();
      });
    }
  }

  for (final status in HermesMessageDeliveryStatus.values) {
    testWidgets('Hermes report visibility $status', (tester) async {
      await tester.pumpWidget(
        createTestApp(
          overrides: [],
          child: Scaffold(
            body: HermesDeliveryStatus(
              delivery: HermesMessageDelivery(
                localMessageId: 1,
                status: status,
                canRetry: false,
                canCancel: false,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        find.text(l.reportProblem),
        status == HermesMessageDeliveryStatus.notSent ||
                status == HermesMessageDeliveryStatus.stoppedRetrying
            ? findsOneWidget
            : findsNothing,
      );
    });
  }
  testWidgets('unconfigured support retains visible feedback', (tester) async {
    BackendBuildProfile.debugSelectedOverride =
        BackendBuildProfile.unconfigured;
    await tester.pumpWidget(
      createTestApp(
        overrides: [],
        child: const Scaffold(
          body: HermesDeliveryStatus(
            delivery: HermesMessageDelivery(
              localMessageId: 1,
              status: HermesMessageDeliveryStatus.notSent,
              canRetry: false,
              canCancel: false,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text(l.reportProblem));
    await tester.pump();
    expect(find.byType(ContactDeveloperSheet), findsNothing);
    expect(find.text(l.notConfigured), findsOneWidget);
    await tester.pump(const Duration(seconds: 6));
  });

  for (final width in [320.0, 412.0]) {
    for (final dark in [false, true]) {
      testWidgets(
        'report surfaces fit $width dark=$dark at 1.3 reduced motion',
        (tester) async {
          tester.view.physicalSize = Size(width, 640);
          tester.view.devicePixelRatio = 1;
          tester.platformDispatcher.textScaleFactorTestValue = 1.3;
          tester.platformDispatcher.accessibilityFeaturesTestValue =
              const FakeAccessibilityFeatures(disableAnimations: true);
          addTearDown(tester.view.reset);
          addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
          addTearDown(
            tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
          );
          await tester.pumpWidget(
            createTestApp(
              theme: dark ? AppTheme.dark : AppTheme.light,
              overrides: [],
              child: Scaffold(
                body: HermesDeliveryStatus(
                  delivery: const HermesMessageDelivery(
                    localMessageId: 1,
                    status: HermesMessageDeliveryStatus.notSent,
                    canRetry: true,
                    canCancel: false,
                  ),
                  onRetry: (_) {},
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();
          expect(find.text(l.reportProblem), findsOneWidget);
          expect(find.text(l.retry), findsOneWidget);
          expect(tester.takeException(), isNull);
        },
      );
    }
  }
}
