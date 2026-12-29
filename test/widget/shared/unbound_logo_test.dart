// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/shared/widgets/unbound_logo.dart';

void main() {
  testWidgets('loads the exact canonical SVG through Flutter rendering', (
    tester,
  ) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(body: Center(child: UnboundLogo(dimension: 48))),
      ),
    );
    await tester.pump();

    expect(find.byType(SvgPicture), findsOneWidget);
    expect(tester.getSize(find.byType(UnboundLogo)), const Size.square(48));
    expect(tester.takeException(), isNull);
  });

  testWidgets('is decorative by default and exposes one optional image label', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();

    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: Column(
            children: [
              UnboundLogo(dimension: 48),
              UnboundLogo(dimension: 86, semanticLabel: 'UnboundChat logo'),
            ],
          ),
        ),
      ),
    );
    await tester.pump();

    expect(find.bySemanticsLabel('UnboundChat logo'), findsOneWidget);
    expect(find.byType(SvgPicture), findsNWidgets(2));
    semantics.dispose();
  });
}
