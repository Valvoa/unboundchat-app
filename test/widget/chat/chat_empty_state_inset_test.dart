// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_empty_state.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';

void main() {
  setUp(() async {
    await initTestPreferences();
    PlatformUI.debugIsDesktopOverride = false;
  });

  tearDown(() {
    PlatformUI.debugIsDesktopOverride = null;
  });

  testWidgets('empty chat scroll padding includes the bottom view inset', (
    tester,
  ) async {
    final (:overrides, :db) = createTestOverrides();
    addTearDown(db.close);

    Widget subject(double bottomInset) {
      return createTestApp(
        overrides: overrides,
        child: MediaQuery(
          data: MediaQueryData(
            viewPadding: EdgeInsets.only(bottom: bottomInset),
          ),
          child: const Scaffold(body: ChatEmptyState(hasModel: true)),
        ),
      );
    }

    await tester.pumpWidget(subject(0));
    await tester.pumpAndSettle();
    final withoutInset = tester
        .widget<SingleChildScrollView>(find.byType(SingleChildScrollView))
        .padding!
        .resolve(TextDirection.ltr)
        .bottom;

    await tester.pumpWidget(subject(48));
    await tester.pumpAndSettle();
    final withInset = tester
        .widget<SingleChildScrollView>(find.byType(SingleChildScrollView))
        .padding!
        .resolve(TextDirection.ltr)
        .bottom;

    expect(withoutInset, 164);
    expect(withInset, 212);
    expect(withInset - withoutInset, 48);
  });
}
