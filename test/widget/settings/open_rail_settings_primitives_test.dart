// SPDX-License-Identifier: MIT
import 'dart:ui' show Tristate;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/widgets/interactive.dart';
import 'package:unboundchat/features/settings/presentation/widgets/settings_row.dart';
import 'package:unboundchat/features/settings/presentation/widgets/settings_toggle_row.dart';
import 'package:unboundchat/features/settings/presentation/widgets/settings_scaffold.dart';
import 'package:unboundchat/shared/widgets/open_rail/open_rail_switch.dart';
import 'package:unboundchat/shared/widgets/open_rail/pixel_field.dart';
import 'package:unboundchat/shared/utils/app_overlays.dart';

void main() {
  tearDown(() => PlatformUI.debugIsDesktopOverride = null);

  testWidgets(
    'settings row tile springs on hover and rests with reduced motion',
    (tester) async {
      PlatformUI.debugIsDesktopOverride = true;
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.light,
          home: const Scaffold(
            body: SettingsRow(
              icon: Icons.settings,
              title: 'Setting',
              onTap: _noop,
            ),
          ),
        ),
      );
      final tile = find.descendant(
        of: find.byType(SettingsRow),
        matching: find.byWidgetPredicate(
          (widget) => widget is Container && widget.constraints?.minWidth == 32,
        ),
      );
      final before = tester.getRect(tile.first);
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.moveTo(tester.getCenter(find.byType(SettingsRow)));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      expect(tester.getRect(tile.first).width, greaterThan(before.width));
      await mouse.removePointer();

      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.light,
          home: const MediaQuery(
            data: MediaQueryData(disableAnimations: true),
            child: Scaffold(
              body: SettingsRow(
                icon: Icons.settings,
                title: 'Setting',
                onTap: _noop,
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      final reducedBefore = tester.getRect(tile.first);
      final reducedMouse = await tester.createGesture(
        kind: PointerDeviceKind.mouse,
      );
      await reducedMouse.moveTo(tester.getCenter(find.byType(SettingsRow)));
      await tester.pump();
      expect(tester.getRect(tile.first), reducedBefore);
      await reducedMouse.removePointer();
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('whole toggle row changes value and announces toggled state', (
    tester,
  ) async {
    var value = false;
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        home: Scaffold(
          body: StatefulBuilder(
            builder: (context, setState) => SettingsToggleRow(
              icon: Icons.sync,
              title: 'Sync',
              value: value,
              onChanged: (next) => setState(() => value = next),
            ),
          ),
        ),
      ),
    );
    expect(find.byType(OpenRailSwitch), findsOneWidget);
    expect(
      tester
          .getSemantics(find.byType(SettingsToggleRow))
          .flagsCollection
          .isToggled,
      Tristate.isFalse,
    );
    await tester.tap(find.text('Sync'));
    await tester.pumpAndSettle();
    expect(value, isTrue);
    expect(
      tester
          .getSemantics(find.byType(SettingsToggleRow))
          .flagsCollection
          .isToggled,
      Tristate.isTrue,
    );
  });

  testWidgets('settings list scrolls to the viewport edge', (tester) async {
    tester.view.physicalSize = const Size(412, 700);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        home: SettingsScaffold(
          title: 'Settings',
          ambient: false,
          child: ListView.builder(
            itemCount: 40,
            itemBuilder: (_, i) => SizedBox(height: 48, child: Text('Item $i')),
          ),
        ),
      ),
    );
    final viewport = tester.getRect(find.byType(ListView));
    expect(viewport.bottom, 700);
    await tester.scrollUntilVisible(
      find.text('Item 39'),
      300,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    expect(
      tester.getRect(find.text('Item 39')).bottom,
      lessThanOrEqualTo(viewport.bottom - 40),
    );
  });

  testWidgets('settings sheet has no ambient pixels', (tester) async {
    PlatformUI.debugIsDesktopOverride = false;
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => showAppSheet<void>(
                context: context,
                builder: (_) => const SizedBox(
                  height: 300,
                  child: SettingsScaffold(
                    title: 'Settings',
                    child: Text('Body'),
                  ),
                ),
              ),
              child: const Text('Open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    expect(find.byType(PixelField), findsNothing);
  });

  testWidgets('danger and disabled settings rows keep their meaning', (
    tester,
  ) async {
    final danger = AppTheme.light.extension<AppChroma>()!.danger;
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        home: const Scaffold(
          body: SettingsRow(
            icon: Icons.delete,
            title: 'Delete',
            danger: true,
            enabled: false,
          ),
        ),
      ),
    );
    expect(
      tester.widget<Interactive>(find.byType(Interactive)).enabled,
      isFalse,
    );
    expect(tester.widget<Text>(find.text('Delete')).style!.color, danger);
  });

  testWidgets('settings tile tilts toward the inline start in RTL', (
    tester,
  ) async {
    PlatformUI.debugIsDesktopOverride = true;
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        home: const Directionality(
          textDirection: TextDirection.rtl,
          child: Scaffold(
            body: SettingsRow(
              icon: Icons.settings,
              title: 'Setting',
              onTap: _noop,
            ),
          ),
        ),
      ),
    );
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.moveTo(tester.getCenter(find.byType(SettingsRow)));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    final transforms = tester.widgetList<Transform>(
      find.descendant(
        of: find.byType(SettingsIconTile),
        matching: find.byType(Transform),
      ),
    );
    expect(
      transforms.any((transform) => transform.transform.entry(1, 0) > 0),
      isTrue,
    );
    await mouse.removePointer();
  });
}

void _noop() {}
