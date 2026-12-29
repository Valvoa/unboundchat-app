// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/settings/presentation/screens/design_token_gallery_screen.dart';

import '../../helpers/design_golden_harness.dart';

void main() {
  setUpAll(loadDesignGoldenFonts);

  for (final brightness in Brightness.values) {
    for (final formFactor in DesignGoldenFormFactor.values) {
      testWidgets('${brightness.name} ${formFactor.name} golden', (
        tester,
      ) async {
        prepareDesignGoldenViewport(tester, formFactor);
        await pumpDesignGolden(
          tester,
          brightness: brightness,
          formFactor: formFactor,
          home: const DesignTokenGalleryScreen(),
        );

        await expectLater(
          find.byType(DesignTokenGalleryScreen),
          matchesGoldenFile(
            'goldens/token_gallery_${brightness.name}_${formFactor.name}.png',
          ),
        );
      });

      testWidgets('${brightness.name} ${formFactor.name} full gallery golden', (
        tester,
      ) async {
        prepareDesignGoldenViewport(tester, formFactor);
        await pumpDesignGolden(
          tester,
          brightness: brightness,
          formFactor: formFactor,
          home: const DesignTokenGalleryScreen(),
        );

        final scrollable = tester.state<ScrollableState>(
          find.descendant(
            of: find.byKey(const ValueKey('design_token_gallery_scroll')),
            matching: find.byType(Scrollable),
          ),
        );
        final logicalHeight =
            tester.view.physicalSize.height / tester.view.devicePixelRatio;
        final fullLogicalHeight =
            (logicalHeight + scrollable.position.maxScrollExtent + 8).ceil();
        tester.view.physicalSize = Size(
          tester.view.physicalSize.width,
          fullLogicalHeight * tester.view.devicePixelRatio,
        );
        await tester.pump();

        expect(scrollable.position.maxScrollExtent, 0);
        await expectLater(
          find.byType(DesignTokenGalleryScreen),
          matchesGoldenFile(
            'goldens/token_gallery_${brightness.name}_${formFactor.name}_full.png',
          ),
        );
      });
    }
  }

  testWidgets('mobile gallery scrolls through the final motion tokens', (
    tester,
  ) async {
    prepareDesignGoldenViewport(tester, DesignGoldenFormFactor.mobile);
    await pumpDesignGolden(
      tester,
      brightness: Brightness.dark,
      formFactor: DesignGoldenFormFactor.mobile,
      home: const DesignTokenGalleryScreen(),
    );

    await tester.scrollUntilVisible(
      find.byKey(const ValueKey('design_token_gallery_motion')),
      500,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pump();

    expect(
      find.byKey(const ValueKey('design_token_gallery_motion')),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('tapping a swatch copies its CSS token name', (tester) async {
    prepareDesignGoldenViewport(tester, DesignGoldenFormFactor.mobile);
    await pumpDesignGolden(
      tester,
      brightness: Brightness.light,
      formFactor: DesignGoldenFormFactor.mobile,
      home: const DesignTokenGalleryScreen(),
    );

    String? copied;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
          if (call.method == 'Clipboard.setData') {
            copied =
                (call.arguments as Map<Object?, Object?>)['text'] as String?;
          }
          return null;
        });
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, null);
    });

    await tester.tap(find.text('canvas'));
    await tester.pump();
    expect(copied, 'var(--ub-canvas)');
    expect(find.text('✓ canvas'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 1400));
    expect(find.text('canvas'), findsOneWidget);
  });
}
