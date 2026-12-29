// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/shared/widgets/unbound_logo.dart';

void main() {
  testWidgets('Open mark remains legible at header and onboarding sizes', (
    tester,
  ) async {
    const logicalSize = Size(720, 340);
    tester.view.physicalSize = logicalSize * 2;
    tester.view.devicePixelRatio = 2;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    await tester.pumpWidget(
      const MaterialApp(
        debugShowCheckedModeBanner: false,
        home: RepaintBoundary(
          key: Key('logo-render-board'),
          child: Row(
            children: [
              Expanded(child: _LogoPanel(background: Color(0xfff7f9fc))),
              Expanded(child: _LogoPanel(background: Color(0xff11151b))),
            ],
          ),
        ),
      ),
    );
    await tester.pump();

    await expectLater(
      find.byKey(const Key('logo-render-board')),
      matchesGoldenFile('goldens/unbound_logo_light_dark.png'),
    );
  });
}

class _LogoPanel extends StatelessWidget {
  const _LogoPanel({required this.background});

  final Color background;

  @override
  Widget build(BuildContext context) {
    return ColoredBox(
      color: background,
      child: const Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            UnboundLogo(dimension: 48),
            SizedBox(height: 28),
            UnboundLogo(dimension: 190),
          ],
        ),
      ),
    );
  }
}
