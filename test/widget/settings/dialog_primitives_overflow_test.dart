// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/features/settings/presentation/widgets/dialog_primitives.dart';
import 'package:unboundchat/shared/utils/app_overlays.dart';

import '../../helpers/test_app.dart';

/// A small phone with the keyboard up, at the largest text scale, in Arabic:
/// the tightest configuration a three-action dialog has to survive
/// (chatapp-5u4e).
const _size = Size(320, 640);
const _keyboardInset = 240.0;
const _visibleHeight = 640.0 - _keyboardInset;

Widget _keyboardUp(BuildContext context, Widget child) {
  return MediaQuery(
    data: MediaQuery.of(context).copyWith(
      size: _size,
      textScaler: const TextScaler.linear(2),
      viewInsets: const EdgeInsets.only(bottom: _keyboardInset),
    ),
    child: child,
  );
}

AppDialog _threeActionDialog(BuildContext context) {
  return AppDialog(
    icon: Icons.warning_amber_rounded,
    title: 'حذف النسخة الاحتياطية المشفرة نهائياً',
    body: TextField(
      decoration: appDialogInputDecoration(
        context,
        hint: 'أدخل عبارة المرور الخاصة بك للمتابعة',
        label: 'عبارة المرور',
      ),
    ),
    actions: [
      AppDialogButton(
        label: 'إلغاء',
        onPressed: () {},
        variant: AppDialogButtonVariant.ghost,
      ),
      AppDialogButton(
        label: 'حفظ نسخة احتياطية أولاً',
        onPressed: () {},
        variant: AppDialogButtonVariant.primary,
      ),
      AppDialogButton(
        label: 'حذف نهائي',
        onPressed: () {},
        variant: AppDialogButtonVariant.destructive,
      ),
    ],
  );
}

void main() {
  testWidgets('dialog action accepts keyboard Enter and Space', (tester) async {
    var taps = 0;
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        home: Scaffold(
          body: AppDialogButton(label: 'Confirm', onPressed: () => taps++),
        ),
      ),
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    expect(taps, 2);
  });
  testWidgets('three-action dialog survives a keyboard inset at text scale 2', (
    tester,
  ) async {
    tester.view.physicalSize = _size;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final anchor = GlobalKey();
    await tester.pumpWidget(
      createTestApp(
        locale: const Locale('ar'),
        overrides: const [],
        child: Scaffold(body: SizedBox.shrink(key: anchor)),
      ),
    );

    unawaited(
      showAppDialog<void>(
        context: anchor.currentContext!,
        builder: (dialogContext) =>
            _keyboardUp(dialogContext, _threeActionDialog(dialogContext)),
      ),
    );
    await tester.pumpAndSettle();

    // 1. Nothing overflows: the content region scrolls instead.
    expect(tester.takeException(), isNull);
    expect(find.byType(AppDialog), findsOneWidget);

    // 2. The dialog claims no more height than the keyboard leaves free.
    // (Where the route centres that box is `showAppDialog`'s business.)
    final dialogRect = tester.getRect(find.byType(AppDialog));
    expect(dialogRect.height, lessThanOrEqualTo(_visibleHeight));

    // 3. Every action keeps a 44px touch target and its button semantics.
    final buttons = find.byType(AppDialogButton);
    expect(buttons, findsNWidgets(3));
    for (var i = 0; i < 3; i++) {
      final size = tester.getSize(buttons.at(i));
      expect(size.height, greaterThanOrEqualTo(44));
      expect(size.width, greaterThanOrEqualTo(44));
      expect(
        find.descendant(
          of: buttons.at(i),
          matching: find.byWidgetPredicate(
            (widget) => widget is Semantics && widget.properties.button == true,
          ),
        ),
        findsOneWidget,
      );
    }
  });

  testWidgets('content scrolls instead of overflowing a keyboard-sized host', (
    tester,
  ) async {
    // Hosts that respect the keyboard (Material `Dialog`, the Hermes dialog
    // viewport) hand AppDialog only the height above it. With a fixed-height
    // header and action row around a `Flexible` body, three wrapped actions
    // at text scale 2 overflowed that box by ~34 px.
    tester.view.physicalSize = _size;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      createTestApp(
        locale: const Locale('ar'),
        overrides: const [],
        child: Builder(
          builder: (context) => _keyboardUp(
            context,
            const Scaffold(
              resizeToAvoidBottomInset: false,
              body: Padding(
                padding: EdgeInsets.only(bottom: _keyboardInset),
                child: Center(child: Builder(builder: _threeActionDialog)),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(
      tester.getRect(find.byType(AppDialog)).bottom,
      lessThanOrEqualTo(_visibleHeight),
    );
    // The actions stay on screen; the header and body scroll behind them.
    for (final button in tester.widgetList(find.byType(AppDialogButton))) {
      final rect = tester.getRect(find.byWidget(button));
      expect(rect.bottom, lessThanOrEqualTo(_visibleHeight));
      expect(rect.height, greaterThanOrEqualTo(44));
    }
    expect(
      find.descendant(
        of: find.byType(AppDialog),
        matching: find.byType(SingleChildScrollView),
      ),
      findsOneWidget,
    );
  });
}
