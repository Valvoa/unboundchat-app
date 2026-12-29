// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/interaction_budgets.dart';
import 'package:unboundchat/core/widgets/interactive.dart';
import 'package:unboundchat/features/support/data/repositories/developer_contact_repository.dart';
import 'package:unboundchat/features/support/presentation/widgets/contact_developer_sheet.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';

import '../../helpers/test_app.dart';

void main() {
  late List<String> logLines;

  setUp(() async {
    await initTestPreferences();
    logLines = [];
    AppLogger.instance.installSessionSink(logLines.add);
  });

  tearDown(AppLogger.instance.clearSessionSink);

  testWidgets('timeout blocks blind resend and late success is surfaced', (
    tester,
  ) async {
    var submitCalls = 0;
    final submission = Completer<void>();
    final repository = DeveloperContactRepository(
      analytics: _FakeAnalyticsService(),
      sendOverride: (_) {
        submitCalls++;
        return submission.future;
      },
    );

    await _pumpSheet(tester, repository);

    await tester.tap(find.text('Send'));
    await tester.pump();
    expect(find.text('Sending...'), findsOneWidget);

    await tester.pump(
      InteractionBudgets.network + const Duration(milliseconds: 1),
    );
    await tester.pump();

    expect(
      find.text(
        "Delivery couldn't be confirmed. Your message may still arrive — please wait before resending.",
      ),
      findsOneWidget,
    );
    expect(find.byType(SnackBar), findsOneWidget);
    expect(find.byType(MaterialBanner), findsNothing);
    expect(find.text('Sending...'), findsOneWidget);
    expect(submitCalls, 1);
    _expectSendDisabled(tester);
    expect(
      logLines.any(
        (line) => line.contains(
          'event=${LogEvents.uiContactDeveloperSubmitTimedOut.id}',
        ),
      ),
      isTrue,
    );
    expect(
      logLines.any(
        (line) => line.contains(
          'event=${LogEvents.uiContactDeveloperSubmitFailed.id}',
        ),
      ),
      isFalse,
    );

    submission.complete();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.text('Message sent'), findsOneWidget);
    expect(find.byType(SnackBar), findsOneWidget);
    expect(find.byType(MaterialBanner), findsNothing);
    expect(submitCalls, 1);
  });

  testWidgets(
    'confirmed failure after timeout re-enables Send without resubmitting',
    (tester) async {
      var submitCalls = 0;
      final submission = Completer<void>();
      final repository = DeveloperContactRepository(
        analytics: _FakeAnalyticsService(),
        sendOverride: (_) {
          submitCalls++;
          return submission.future;
        },
      );

      await _pumpSheet(tester, repository);
      await tester.tap(find.text('Send'));
      await tester.pump();
      await tester.pump(
        InteractionBudgets.network + const Duration(milliseconds: 1),
      );
      await tester.pump();

      _expectSendDisabled(tester);
      submission.completeError(
        const DeveloperContactSubmissionException('processor_rejected'),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      expect(find.text('Could not send message'), findsOneWidget);
      expect(find.byType(MaterialBanner), findsOneWidget);
      expect(find.byType(SnackBar), findsNothing);
      expect(find.text('Sending...'), findsNothing);
      expect(find.text('Send'), findsOneWidget);
      expect(submitCalls, 1);

      final sendControl = _sendControl(tester);
      expect(sendControl.enabled, isTrue);
      expect(sendControl.onTap, isNotNull);
    },
  );

  testWidgets('late success is surfaced after the sheet is closed', (
    tester,
  ) async {
    final submission = Completer<void>();
    final repository = DeveloperContactRepository(
      analytics: _FakeAnalyticsService(),
      sendOverride: (_) => submission.future,
    );

    final navigator = await _pumpSheet(tester, repository);
    await tester.tap(find.text('Send'));
    await tester.pump();
    await tester.pump(
      InteractionBudgets.network + const Duration(milliseconds: 1),
    );
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.byType(SnackBar), findsOneWidget);
    final sheetRoute = ModalRoute.of(
      tester.element(find.text('Contact developer')),
    )!;
    navigator.removeRoute(sheetRoute);
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('Contact developer'), findsNothing);
    expect(find.text('Open contact sheet'), findsOneWidget);

    submission.complete();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.text('Message sent'), findsOneWidget);
    expect(find.byType(SnackBar), findsOneWidget);
    expect(find.text('Open contact sheet'), findsOneWidget);
  });

  testWidgets('repository-wrapped Dio timeout stays blocked and logs timed out', (
    tester,
  ) async {
    final dio = Dio();
    dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (options, handler) {
          handler.reject(
            DioException(
              requestOptions: options,
              type: DioExceptionType.receiveTimeout,
            ),
          );
        },
      ),
    );
    final repository = DeveloperContactRepository(
      analytics: _FakeAnalyticsService(),
      dio: dio,
    );

    await _pumpSheet(tester, repository);
    await tester.tap(find.text('Send'));
    await _pumpUntilVisible(
      tester,
      find.text(
        "Delivery couldn't be confirmed. Your message may still arrive — please wait before resending.",
      ),
    );
    await tester.pump(const Duration(milliseconds: 300));

    expect(
      find.text(
        "Delivery couldn't be confirmed. Your message may still arrive — please wait before resending.",
      ),
      findsOneWidget,
    );
    expect(find.byType(SnackBar), findsOneWidget);
    expect(find.byType(MaterialBanner), findsNothing);
    expect(find.text('Sending...'), findsOneWidget);
    _expectSendDisabled(tester);
    expect(
      logLines.any(
        (line) => line.contains(
          'event=${LogEvents.uiContactDeveloperSubmitTimedOut.id}',
        ),
      ),
      isTrue,
    );
    expect(
      logLines.any(
        (line) => line.contains(
          'event=${LogEvents.uiContactDeveloperSubmitFailed.id}',
        ),
      ),
      isFalse,
    );
  });
}

Future<void> _pumpUntilVisible(WidgetTester tester, Finder finder) async {
  for (var attempt = 0; attempt < 20; attempt++) {
    await tester.pump(const Duration(milliseconds: 10));
    if (finder.evaluate().isNotEmpty) return;
  }
}

Future<NavigatorState> _pumpSheet(
  WidgetTester tester,
  DeveloperContactRepository repository,
) async {
  late NavigatorState navigator;
  await tester.pumpWidget(
    createTestApp(
      overrides: [
        syncUserEmailProvider.overrideWithValue(null),
        developerContactRepositoryProvider.overrideWithValue(repository),
      ],
      child: Scaffold(
        body: Builder(
          builder: (context) {
            navigator = Navigator.of(context);
            return TextButton(
              onPressed: () => showContactDeveloperSheet(context: context),
              child: const Text('Open contact sheet'),
            );
          },
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  await tester.tap(find.text('Open contact sheet'));
  await tester.pumpAndSettle();
  await tester.enterText(find.byType(TextFormField), 'sender@example.com');
  await tester.pumpAndSettle();
  await tester.ensureVisible(find.text('Send'));
  await tester.pump();
  return navigator;
}

Interactive _sendControl(WidgetTester tester) => tester.widget<Interactive>(
  find.byWidgetPredicate(
    (widget) => widget is Interactive && widget.semanticLabel == 'Send',
  ),
);

void _expectSendDisabled(WidgetTester tester) {
  final sendControl = _sendControl(tester);
  expect(sendControl.enabled, isFalse);
  expect(sendControl.onTap, isNull);
}

class _FakeAnalyticsService extends AnalyticsService {
  @override
  String? get appVersion => 'test';
}
