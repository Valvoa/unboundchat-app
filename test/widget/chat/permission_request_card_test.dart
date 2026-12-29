// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/shared/widgets/permission_request_card.dart';

import '../../helpers/test_app.dart';

void main() {
  setUp(initTestPreferences);

  testWidgets('primary and outlined permission actions use the same shape', (
    tester,
  ) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: [],
        child: Scaffold(
          body: PermissionRequestCard(
            icon: Icons.lock,
            actions: [
              PermissionRequestAction(
                label: 'Allow',
                style: PermissionRequestActionStyle.primary,
                onPressed: () {},
              ),
              PermissionRequestAction(label: 'Deny', onPressed: () {}),
            ],
          ),
        ),
      ),
    );

    final primary = tester.widget<FilledButton>(find.byType(FilledButton));
    final outlined = tester.widget<OutlinedButton>(find.byType(OutlinedButton));
    final primaryShape = primary.style!.shape!.resolve(<WidgetState>{});
    final outlinedShape =
        outlined.style?.shape?.resolve(<WidgetState>{}) ??
        Theme.of(
          tester.element(find.byType(OutlinedButton)),
        ).outlinedButtonTheme.style!.shape!.resolve(<WidgetState>{});
    expect(primaryShape, outlinedShape);
    expect(
      primaryShape,
      RoundedRectangleBorder(borderRadius: PlatformUI.buttonBorderRadius),
    );
  });

  testWidgets('live and busy approval actions retain their styles', (
    tester,
  ) async {
    final taps = <PermissionRequestActionStyle>[];
    for (final busy in [false, true]) {
      await tester.pumpWidget(
        createTestApp(
          overrides: const [],
          child: Scaffold(
            body: PermissionRequestCard(
              icon: Icons.lock,
              actions: [
                for (final style in PermissionRequestActionStyle.values)
                  PermissionRequestAction(
                    key: ValueKey(style),
                    label: style.name,
                    icon: Icons.check,
                    style: style,
                    onPressed: busy ? null : () => taps.add(style),
                    busy: busy,
                  ),
              ],
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      for (final style in PermissionRequestActionStyle.values) {
        final action = find.byKey(ValueKey(style));
        final chroma = tester.element(action).chroma;
        final button = tester.widget<ButtonStyleButton>(action);
        final material = tester.widget<Material>(
          find.descendant(of: action, matching: find.byType(Material)),
        );
        final side = (material.shape! as OutlinedBorder).side;
        switch (style) {
          case PermissionRequestActionStyle.primary:
            expect(button, isA<FilledButton>());
            expect(material.textStyle!.color, chroma.onAccent);
            final gradient = find.descendant(
              of: action,
              matching: find.byWidgetPredicate(
                (widget) =>
                    widget is DecoratedBox &&
                    widget.decoration is BoxDecoration &&
                    (widget.decoration as BoxDecoration).gradient ==
                        chroma.accentGradient,
              ),
            );
            expect(gradient, findsOneWidget);
            final opacity = tester.widget<Opacity>(
              find.ancestor(of: gradient, matching: find.byType(Opacity)),
            );
            expect(opacity.opacity, busy ? 0.5 : 1);
          case PermissionRequestActionStyle.danger:
            expect(button, isA<OutlinedButton>());
            expect(side.color, chroma.danger.withValues(alpha: 0.45));
            expect(
              material.textStyle!.color,
              busy ? chroma.textDisabled : chroma.danger,
            );
          case PermissionRequestActionStyle.neutral:
            expect(button, isA<OutlinedButton>());
            expect(
              side.color,
              busy ? chroma.borderSubtle : chroma.borderStrong,
            );
            expect(
              material.textStyle!.color,
              busy ? chroma.textDisabled : chroma.textPrimary,
            );
        }
        expect(button.onPressed, busy ? isNull : isNotNull);
        expect(
          find.descendant(
            of: action,
            matching: find.byType(CircularProgressIndicator),
          ),
          busy ? findsOneWidget : findsNothing,
        );
        await tester.tap(action);
      }
    }
    expect(taps, PermissionRequestActionStyle.values);
  });
}
