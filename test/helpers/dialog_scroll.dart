// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'test_app.dart';

/// Exercise the open dialog with a short viewport and keep its actions pinned.
Future<void> expectDialogScroll(
  WidgetTester tester, {
  double keyboard = 0,
  double scale = 2,
  Future<void> Function()? onResized,
}) async {
  final view = tester.view;
  final oldSize = view.physicalSize;
  final oldScale = tester.platformDispatcher.textScaleFactor;
  view.physicalSize = const Size(360, 640) * view.devicePixelRatio;
  tester.platformDispatcher.textScaleFactorTestValue = scale;
  view.viewInsets = FakeViewPadding(bottom: keyboard * view.devicePixelRatio);
  addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
  addTearDown(view.resetViewInsets);
  addTearDown(view.resetPhysicalSize);
  await pumpFrames(tester);
  await onResized?.call();
  final dialog = find.byType(AlertDialog);
  final action = find.byWidget(
    tester.widget<AlertDialog>(dialog).actions!.last,
  );
  final before = tester.getRect(action);
  expect(action.hitTestable(), findsOneWidget);
  expect(before.bottom, lessThanOrEqualTo(640 - keyboard));
  final scroll = find
      .descendant(of: dialog, matching: find.byType(Scrollable))
      .first;
  final position = tester.state<ScrollableState>(scroll).position;
  expect(position.maxScrollExtent, greaterThan(0));
  await tester.dragFrom(
    tester.getTopLeft(scroll) + const Offset(4, 4),
    const Offset(0, -3000),
  );
  await pumpFrames(tester);
  expect(position.extentAfter, 0);
  expect(tester.getRect(action), before);
  view.physicalSize = oldSize;
  view.resetViewInsets();
  tester.platformDispatcher.textScaleFactorTestValue = oldScale;
  await pumpFrames(tester);
}
