// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/settings/presentation/widgets/settings_row.dart';

import '../../helpers/test_app.dart';

const _title = 'Lock after leaving the application';
const _subtitle = 'Choose how long the app stays unlocked in the background';

void main() {
  testWidgets(
    'unlimited disclosure preserves the whole narrow large-text subtitle',
    (tester) async {
      tester.view.physicalSize = const Size(360, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        createTestApp(
          overrides: const [],
          child: const MediaQuery(
            data: MediaQueryData(textScaler: TextScaler.linear(2)),
            child: Scaffold(
              body: SettingsRow(
                icon: Icons.cloud,
                title: 'Простой',
                subtitle:
                    'Ничего не нужно устанавливать. Наш сервер технически может читать сообщения.',
                subtitleMaxLines: null,
                showChevron: false,
              ),
            ),
          ),
        ),
      );
      final subtitle = tester.widget<Text>(find.textContaining('Ничего'));
      expect(subtitle.maxLines, isNull);
      expect(subtitle.overflow, TextOverflow.visible);
      expect(tester.takeException(), isNull);
    },
  );

  for (final scale in [1.5, 2.0]) {
    for (final variant in ['switch', 'chevron', 'value']) {
      testWidgets('$variant fits a 320 px phone at ${scale}x text', (
        tester,
      ) async {
        await _pumpRow(tester, width: 320, scale: scale, variant: variant);

        expect(tester.takeException(), isNull);
        final row = tester.getRect(find.byType(SettingsRow));
        expect(row.height, greaterThanOrEqualTo(44));
        expect(row.width, 320);
        expect(find.text(_title), findsOneWidget);
        expect(find.text(_subtitle), findsOneWidget);
        if (variant == 'switch') {
          expect(tester.getSize(find.byType(Switch)).width, greaterThan(40));
        }
      });
    }
  }

  for (final variant in ['switch', 'chevron', 'value']) {
    testWidgets('$variant keeps a single-line desktop row', (tester) async {
      await _pumpRow(tester, width: 900, scale: 1, variant: variant);

      expect(tester.takeException(), isNull);
      expect(tester.getRect(find.byType(SettingsRow)).width, 900);
      final title = tester.getRect(find.text(_title));
      final subtitle = tester.getRect(find.text('Choose lock delay'));
      expect(title.height, lessThan(25));
      expect(subtitle.height, lessThan(25));
      expect(
        tester.getRect(find.byType(SettingsRow)).height,
        greaterThanOrEqualTo(44),
      );
    });
  }
}

Future<void> _pumpRow(
  WidgetTester tester, {
  required double width,
  required double scale,
  required String variant,
}) async {
  tester.view.physicalSize = Size(width, 640);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);

  await tester.pumpWidget(
    createTestApp(
      overrides: const [],
      child: Builder(
        builder: (context) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(textScaler: TextScaler.linear(scale)),
          child: Scaffold(
            body: SettingsRow(
              icon: Icons.lock_outline,
              title: _title,
              subtitle: width == 900 ? 'Choose lock delay' : _subtitle,
              trailing: variant == 'switch'
                  ? const Switch(value: true, onChanged: null)
                  : null,
              rightText: variant == 'value' ? 'After 10 minutes' : null,
              showChevron: variant != 'switch',
              onTap: () {},
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}
