// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/app_icons.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/spacing.dart';
import 'package:unboundchat/shared/widgets/permission_request_card.dart';
import 'package:unboundchat/shared/widgets/open_rail/open_corner.dart';

import '../../helpers/test_app.dart';

Future<void> _pump(
  WidgetTester tester,
  double width,
  double scale, {
  int count = 2,
}) async {
  await tester.pumpWidget(
    createTestApp(
      overrides: const [],
      child: Scaffold(
        body: Align(
          alignment: Alignment.topLeft,
          child: SizedBox(
            width: width,
            child: MediaQuery(
              data: MediaQueryData(textScaler: TextScaler.linear(scale)),
              child: PermissionRequestCard(
                icon: AppIcons.lock,
                badge: 'Waiting',
                title: 'Permission',
                description: const Text('Review this action'),
                actions: List.generate(
                  count,
                  (i) => PermissionRequestAction(
                    key: ValueKey('action-$i'),
                    label: count > 2 ? 'A longer action $i' : 'Action $i',
                    onPressed: () {},
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    ),
  );
}

void main() {
  for (final heading in [false, true]) {
    testWidgets('description uses ${heading ? "supporting" : "lead"} text', (
      tester,
    ) async {
      await tester.pumpWidget(
        createTestApp(
          overrides: const [],
          child: Scaffold(
            body: PermissionRequestCard(
              icon: AppIcons.helpOutline,
              title: heading ? 'Permission' : null,
              description: const Text('Question'),
            ),
          ),
        ),
      );
      final context = tester.element(find.text('Question'));
      final style = DefaultTextStyle.of(context).style;
      expect(style.fontSize, heading ? 13 : 14);
      expect(style.height, 1.5);
      expect(
        style.color,
        heading ? context.chroma.textSecondary : context.chroma.textPrimary,
      );
    });
  }

  testWidgets('wide actions share a row aligned to the right', (tester) async {
    await _pump(tester, 700, 1);
    final a = tester.getRect(find.byKey(const ValueKey('action-0')));
    final b = tester.getRect(find.byKey(const ValueKey('action-1')));
    expect(a.top, b.top);
    expect(b.left - a.right, AppSpacing.s);
    expect(b.right, closeTo(700 - AppSpacing.m - 1, 1));
    expect(a.height, greaterThanOrEqualTo(44));
  });

  for (final (width, scale) in [(470.0, 1.0), (700.0, 1.3)]) {
    testWidgets('actions stack at width $width scale $scale', (tester) async {
      await _pump(tester, width, scale);
      final a = tester.getRect(find.byKey(const ValueKey('action-0')));
      final b = tester.getRect(find.byKey(const ValueKey('action-1')));
      expect(b.top - a.bottom, AppSpacing.s);
      expect(a.left, b.left);
      expect(a.width, b.width);
      expect(a.width, greaterThan(width - 2 * AppSpacing.m - 3));
    });
  }

  testWidgets('four actions wrap within 500 wide action area', (tester) async {
    await _pump(tester, 500 + 2 * AppSpacing.m + 2, 1, count: 4);
    expect(tester.takeException(), isNull);
    final wrap = tester.widget<Wrap>(find.byType(Wrap));
    expect(wrap.alignment, WrapAlignment.end);
    final first = tester.getRect(find.byKey(const ValueKey('action-0')));
    final last = tester.getRect(find.byKey(const ValueKey('action-3')));
    expect(last.top, greaterThan(first.top));
    for (var i = 0; i < 4; i++) {
      expect(
        tester.getRect(find.byKey(ValueKey('action-$i'))).right,
        lessThanOrEqualTo(500 + AppSpacing.m + 1),
      );
    }
  });

  testWidgets('four actions also fit a 500 wide card', (tester) async {
    await _pump(tester, 500, 1, count: 4);
    expect(tester.takeException(), isNull);
    for (var i = 0; i < 4; i++) {
      final rect = tester.getRect(find.byKey(ValueKey('action-$i')));
      expect(rect.left, greaterThanOrEqualTo(0));
      expect(rect.right, lessThanOrEqualTo(500));
    }
  });

  testWidgets('actions expose labels and tap semantics', (tester) async {
    final handle = tester.ensureSemantics();
    await _pump(tester, 700, 1);
    expect(
      tester.getSemantics(find.byKey(const ValueKey('action-0'))),
      matchesSemantics(
        label: 'Action 0',
        isButton: true,
        hasEnabledState: true,
        isEnabled: true,
        hasTapAction: true,
        hasFocusAction: true,
        isFocusable: true,
      ),
    );
    handle.dispose();
  });

  testWidgets('Open Rail corner closes after a decision', (tester) async {
    Future<void> show(PermissionRequestDecision? decision) async {
      await tester.pumpWidget(
        createTestApp(
          overrides: const [],
          child: Scaffold(
            body: PermissionRequestCard(
              icon: AppIcons.shieldAlert,
              title: 'Review',
              openRail: true,
              decision: decision,
            ),
          ),
        ),
      );
      await tester.pump();
    }

    await show(null);
    var corner = tester.widget<OpenCornerBox>(find.byType(OpenCornerBox));
    expect(corner.hot, isTrue);
    expect(
      corner.pixelColor,
      tester.element(find.byType(OpenCornerBox)).chroma.warning,
    );
    for (final decision in PermissionRequestDecision.values) {
      await show(decision);
      corner = tester.widget<OpenCornerBox>(find.byType(OpenCornerBox));
      expect(corner.hot, isFalse);
    }
  });
}
