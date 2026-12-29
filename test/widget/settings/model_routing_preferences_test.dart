// SPDX-License-Identifier: MIT
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/settings/data/providers/model_routing_settings_provider.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sections/model_routing_section.dart';
import 'package:unboundchat/features/settings/presentation/widgets/settings_card.dart';
import 'package:unboundchat/features/settings/presentation/widgets/settings_toggle_row.dart';

import '../../helpers/open_rail_golden_harness.dart';
import '../../helpers/test_app.dart';

void main() {
  setUp(initTestPreferences);

  for (final form in [
    OpenRailFormFactor.foldableClosed,
    OpenRailFormFactor.tablet,
    OpenRailFormFactor.desktopHalf,
    OpenRailFormFactor.desktop,
  ]) {
    for (final brightness in Brightness.values) {
      testWidgets('routing controls ${form.name} ${brightness.name}', (
        tester,
      ) async {
        final renderKey = GlobalKey();
        await pumpOpenRailGolden(
          tester,
          formFactor: form,
          brightness: brightness,
          locale:
              brightness == Brightness.dark && form == OpenRailFormFactor.tablet
              ? const Locale('ar')
              : const Locale('en'),
          textDirection:
              brightness == Brightness.dark && form == OpenRailFormFactor.tablet
              ? TextDirection.rtl
              : TextDirection.ltr,
          textScale: form == OpenRailFormFactor.foldableClosed ? 2 : 1.3,
          reduceMotion: brightness == Brightness.dark,
          accent: brightness == Brightness.dark
              ? const Color(0xFFF59E0B)
              : const Color(0xFF173B64),
          home: RepaintBoundary(
            key: renderKey,
            child: const Scaffold(
              body: SingleChildScrollView(
                child: SettingsCard(children: [ModelRoutingPreferencesTiles()]),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        final rows = tester
            .widgetList<SettingsToggleRow>(find.byType(SettingsToggleRow))
            .toList();
        expect(rows, hasLength(2));
        expect(rows.map((row) => row.value), [true, false]);
        expect(rows.every((row) => row.onChanged != null), true);

        final boundary =
            renderKey.currentContext!.findRenderObject()!
                as RenderRepaintBoundary;
        await tester.runAsync(() async {
          final snapshot = await boundary.toImage();
          final bytes = await snapshot.toByteData(
            format: ui.ImageByteFormat.png,
          );
          snapshot.dispose();
          final output = File(
            'build/exacto-ui/${form.name}_${brightness.name}.png',
          );
          await output.parent.create(recursive: true);
          await output.writeAsBytes(bytes!.buffer.asUint8List());
        });

        for (final row in find.byType(SettingsToggleRow).evaluate()) {
          expect(
            tester.getSize(find.byWidget(row.widget)).height,
            greaterThanOrEqualTo(44),
          );
        }
        final first = find.byType(SettingsToggleRow).first;
        await tester.tap(first);
        await tester.pumpAndSettle();
        expect(tester.widget<SettingsToggleRow>(first).value, false);
        expect(
          tester
              .widget<SettingsToggleRow>(find.byType(SettingsToggleRow).last)
              .value,
          false,
        );
        final container = ProviderScope.containerOf(tester.element(first));
        expect(
          (await container.read(
            modelRoutingSettingsProvider.future,
          )).exactoEnabled,
          false,
        );

        final firstFocus = Focus.of(
          tester.element(
            find.descendant(of: first, matching: find.byType(Row)).first,
          ),
        );
        firstFocus.requestFocus();
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pump();
        final lastFocus = Focus.of(
          tester.element(
            find
                .descendant(
                  of: find.byType(SettingsToggleRow).last,
                  matching: find.byType(Row),
                )
                .first,
          ),
        );
        expect(lastFocus.hasFocus, true);
        await tester.sendKeyEvent(LogicalKeyboardKey.space);
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(
          tester
              .widget<SettingsToggleRow>(find.byType(SettingsToggleRow).last)
              .value,
          true,
        );
      });
    }
  }
}
