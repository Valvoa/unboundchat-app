// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/features/models/presentation/screens/model_selection_screen.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_models.dart';
import '../../helpers/test_provider_overrides.dart';

void main() {
  setUp(() async {
    await initTestPreferences();
    PlatformUI.debugIsDesktopOverride = false;
  });

  tearDown(() {
    PlatformUI.debugIsDesktopOverride = null;
  });

  testWidgets('model list clears the bottom view inset', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(400, 600);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);

    final (:overrides, :db) = createTestOverrides();
    addTearDown(db.close);

    Widget subject(double bottomInset) {
      return createTestApp(
        overrides: overrides,
        child: MediaQuery(
          data: MediaQueryData(
            viewPadding: EdgeInsets.only(bottom: bottomInset),
          ),
          child: const ModelSelectionScreen(),
        ),
      );
    }

    final catalogList = find.descendant(
      of: find.byType(RefreshIndicator),
      matching: find.byType(ListView),
    );

    double resolvedBottomPadding() {
      final padding =
          tester.widget<ListView>(catalogList).padding ?? EdgeInsets.zero;
      return padding.resolve(TextDirection.ltr).bottom;
    }

    await tester.pumpWidget(subject(0));
    await tester.pumpAndSettle();
    final withoutInset = resolvedBottomPadding();

    await tester.pumpWidget(subject(48));
    await tester.pumpAndSettle();
    final withInset = resolvedBottomPadding();

    expect(withoutInset, 0);
    expect(withInset, 48);
    expect(withInset - withoutInset, 48);

    final catalogScrollable = find.descendant(
      of: catalogList,
      matching: find.byType(Scrollable),
    );
    final scrollPosition = tester
        .state<ScrollableState>(catalogScrollable)
        .position;
    scrollPosition.jumpTo(scrollPosition.maxScrollExtent);
    await tester.pump();

    final finalRow = find.byKey(ValueKey(testModelReasoning.uniqueKey));
    expect(finalRow, findsOneWidget);
    expect(finalRow.hitTestable(), findsOneWidget);
    expect(
      tester.getBottomLeft(finalRow).dy,
      lessThanOrEqualTo(600 - 48),
      reason: 'the final model row must scroll fully above the system bar',
    );
  });
}
