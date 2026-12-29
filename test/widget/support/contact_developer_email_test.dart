// SPDX-License-Identifier: MIT
import 'dart:ui' show SemanticsRole;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import '../../helpers/test_data_builders.dart';
import 'package:unboundchat/core/config/accent_presets.dart';
import 'package:unboundchat/core/config/paywall_copy.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/widgets/interactive.dart';
import 'package:unboundchat/features/support/data/repositories/developer_contact_repository.dart';
import 'package:unboundchat/features/support/domain/developer_contact.dart';
import 'package:unboundchat/features/support/presentation/widgets/contact_developer_sheet.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';

import '../../helpers/test_app.dart';

void main() {
  setUp(initTestPreferences);

  testWidgets('normal report sends readable assistant visual text', (
    tester,
  ) async {
    const source =
        '```ui\n{"type":"stats","items":[{"label":"https://example.com/image.png","value":"12"}]}\n```';
    final sent = <Map<String, dynamic>>[];
    await _pumpSheet(
      tester,
      sent,
      initialReason: ContactReason.reportAiContent,
      message: buildTestMessage(role: MessageRole.assistant, content: source),
    );
    expect(find.text('https://example.com/image.png: 12'), findsOneWidget);
    await tester.enterText(find.byType(TextFormField), 'reader@example.com');
    await _send(tester);
    expect(
      sent.single['message'],
      contains('https://example.com/image.png: 12'),
    );
    expect(sent.single['message'], isNot(contains('```ui')));
    expect(sent.single['message'], isNot(contains('"type"')));
  });

  testWidgets('an empty passed text never falls back to the raw message', (
    tester,
  ) async {
    final sent = <Map<String, dynamic>>[];
    await _pumpSheet(
      tester,
      sent,
      initialReason: ContactReason.reportAiContent,
      contentOverride: '',
      message: buildTestMessage(
        role: MessageRole.assistant,
        content: 'RAW-SECRET',
      ),
    );
    expect(find.textContaining('RAW-SECRET'), findsNothing);
    await tester.enterText(find.byType(TextFormField), 'reader@example.com');
    await _send(tester);
    expect(sent.single.toString(), isNot(contains('RAW-SECRET')));
  });

  testWidgets('email is required and invalid email never submits', (
    tester,
  ) async {
    final sent = <Map<String, dynamic>>[];
    await _pumpSheet(tester, sent);
    final email = find.byType(TextFormField);
    expect(find.text('Email (required)'), findsOneWidget);

    await _send(tester);
    expect(find.text('Email is required'), findsOneWidget);
    expect(
      tester
          .widget<TextField>(
            find.descendant(of: email, matching: find.byType(TextField)),
          )
          .focusNode!
          .hasFocus,
      isTrue,
    );
    expect(sent, isEmpty);

    for (final value in ['not-an-email', '${'a' * 243}@example.com']) {
      await tester.enterText(email, value);
      await _send(tester);
      expect(find.text('Please enter a valid email'), findsOneWidget);
      expect(sent, isEmpty);
    }

    await tester.enterText(email, '  sender+help@example.com  ');
    await _send(tester);
    expect(sent, hasLength(1));
    expect(sent.single['replyEmail'], 'sender+help@example.com');
    expect(
      sent.single['message'],
      contains('Reply email: sender+help@example.com'),
    );
    expect(find.text('Message sent'), findsOneWidget);
    expect(find.text('Close'), findsOneWidget);
  });

  testWidgets('account email prefills the reply field', (tester) async {
    await _pumpSheet(tester, [], initialEmail: 'reader@example.com');
    expect(
      tester.widget<TextFormField>(find.byType(TextFormField)).controller!.text,
      'reader@example.com',
    );
  });

  testWidgets('reasons come before email and every shipped choice remains', (
    tester,
  ) async {
    await _pumpSheet(tester, []);
    expect(
      tester.getTopLeft(find.text('Reason')).dy,
      lessThan(tester.getTopLeft(find.byType(TextFormField)).dy),
    );
    for (final label in [
      'Bug or something broken',
      'Feature request',
      'Question / how do I',
      'Feedback or suggestion',
      'Report AI content',
      'Other',
    ]) {
      expect(find.text(label, skipOffstage: false), findsOneWidget);
    }
    expect(
      find.text('Billing or subscription', skipOffstage: false),
      PaywallCopy.showPaidFeatureReminders ? findsOneWidget : findsNothing,
    );
    for (final label in ['Attach diagnostics', 'Also attach log text']) {
      expect(find.text(label, skipOffstage: false), findsOneWidget);
    }
    expect(find.text('Cancel'), findsOneWidget);
    expect(find.text('Send'), findsOneWidget);
  });

  testWidgets('reason chips wrap at 2x text scale without shrinking', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(480, 892);
    tester.view.devicePixelRatio = 1;
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

    final semantics = tester.ensureSemantics();
    await _pumpSheet(tester, []);

    final reasonGroup = find.byWidgetPredicate(
      (widget) =>
          widget is Semantics &&
          widget.properties.role == SemanticsRole.radioGroup,
    );
    expect(reasonGroup, findsOneWidget);
    expect(
      tester.getSemantics(reasonGroup).getSemanticsData().role,
      SemanticsRole.radioGroup,
    );
    expect(find.text('Bug or something broken'), findsOneWidget);
    expect(find.text('Feature request'), findsOneWidget);
    expect(
      find.descendant(of: reasonGroup, matching: find.byType(FittedBox)),
      findsNothing,
    );
    expect(
      tester.getTopLeft(find.text('Feature request')).dy,
      greaterThan(tester.getTopLeft(find.text('Bug or something broken')).dy),
    );
    expect(tester.takeException(), isNull);
    semantics.dispose();
  });

  for (final brightness in Brightness.values) {
    for (final size in [const Size(412, 892), const Size(1280, 800)]) {
      testWidgets('email stays usable at $size in $brightness', (tester) async {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        tester.platformDispatcher.textScaleFactorTestValue = 1.5;
        tester.platformDispatcher.accessibilityFeaturesTestValue =
            const FakeAccessibilityFeatures(disableAnimations: true);
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
        addTearDown(
          tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
        );

        final sent = <Map<String, dynamic>>[];
        final semantics = tester.ensureSemantics();
        try {
          await _pumpSheet(
            tester,
            sent,
            theme: AppTheme.fromSeed(
              AccentPresets.all[brightness == Brightness.light ? 5 : 0].color,
              brightness,
            ),
            initialReason: ContactReason.reportAiContent,
          );
          final email = find.byType(TextFormField);
          final field = tester.widget<TextField>(
            find.descendant(of: email, matching: find.byType(TextField)),
          );
          expect(find.text('Email (required)'), findsOneWidget);
          expect(field.decoration?.labelText, isNull);
          await tester.ensureVisible(email);
          await tester.enterText(email, 'sender@example.com');
          await tester.sendKeyEvent(LogicalKeyboardKey.tab);
          await tester.pumpAndSettle();
          expect(field.focusNode!.hasFocus, isFalse);
          expect(tester.takeException(), isNull);
          await _send(tester);
          expect(sent.single['replyEmail'], 'sender@example.com');
          expect(sent.single['message'], contains('Reason: report_ai_content'));
          expect(tester.takeException(), isNull);
        } finally {
          semantics.dispose();
        }
      });
    }
  }

  testWidgets('report preselects its reason and sends report_ai_content', (
    tester,
  ) async {
    final sent = <Map<String, dynamic>>[];
    await _pumpSheet(
      tester,
      sent,
      initialReason: ContactReason.reportAiContent,
    );
    final send = find.text('Send');
    expect(send, findsOneWidget);
    await tester.enterText(find.byType(TextFormField), 'user@example.com');
    final sendControl = find
        .ancestor(of: send, matching: find.byType(Interactive))
        .first;
    expect(tester.widget<Interactive>(sendControl).enabled, isTrue);
    expect(find.text('Report AI content'), findsOneWidget);
    await _send(tester);
    expect(sent, hasLength(1));
    expect(sent.single['message'], contains('Reason: report_ai_content'));
  });

  testWidgets('report starts with its reason and keeps the reply preview', (
    tester,
  ) async {
    await _pumpSheet(
      tester,
      [],
      initialReason: ContactReason.reportAiContent,
      contentOverride: 'Reply text to review.',
    );
    expect(
      find.text(
        "Send this response to the developer along with your note. Include only what's needed to look into it.",
      ),
      findsOneWidget,
    );
    expect(find.text('Reply text to review.'), findsOneWidget);
    expect(
      tester.getTopLeft(find.text('Report AI content')).dy,
      lessThan(tester.getTopLeft(find.text('Bug or something broken')).dy),
    );
  });
}

Future<void> _send(WidgetTester tester) async {
  await tester.ensureVisible(find.text('Send'));
  await tester.tap(find.text('Send'));
  await tester.pumpAndSettle();
}

Future<void> _pumpSheet(
  WidgetTester tester,
  List<Map<String, dynamic>> sent, {
  ThemeData? theme,
  ContactReason? initialReason,
  String? initialEmail,
  String? contentOverride,
  Message? message,
}) async {
  await tester.pumpWidget(
    createTestApp(
      theme: theme,
      overrides: [
        syncUserEmailProvider.overrideWithValue(null),
        developerContactRepositoryProvider.overrideWithValue(
          DeveloperContactRepository(
            analytics: AnalyticsService(),
            sendOverride: (fields) async => sent.add(fields),
          ),
        ),
      ],
      child: Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () => showContactDeveloperSheet(
              context: context,
              initialReason: initialReason,
              initialEmail: initialEmail,
              contentOverride: contentOverride,
              message: message,
            ),
            child: const Text('Open contact sheet'),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  await tester.tap(find.text('Open contact sheet'));
  await tester.pumpAndSettle();
}
