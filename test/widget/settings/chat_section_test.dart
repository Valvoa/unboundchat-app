// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/features/agent/data/providers/agent_chat_settings_provider.dart';
import 'package:unboundchat/features/agent/domain/agent_chat_settings.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sections/chat_section.dart';
import 'package:unboundchat/features/settings/presentation/widgets/settings_row.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';

void main() {
  for (final dark in [false, true]) {
    for (final width in [390.0, 800.0, 1280.0]) {
      testWidgets('Fewer updates and persists ($dark, $width)', (tester) async {
        tester.view.physicalSize = Size(width, 1100);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        await initTestPreferences();
        final (:overrides, :db) = createTestOverrides();
        addTearDown(db.close);
        await tester.pumpWidget(
          createTestApp(
            overrides: overrides,
            theme: AppTheme.fromSeed(
              width == 390 ? Colors.yellow : Colors.deepPurple,
              dark ? Brightness.dark : Brightness.light,
            ),
            child: MediaQuery(
              data: MediaQueryData(
                size: Size(width, 1100),
                textScaler: const TextScaler.linear(1.5),
                disableAnimations: width == 390,
              ),
              child: const Scaffold(
                body: SingleChildScrollView(child: ChatSection()),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final context = tester.element(find.byType(ChatSection));
        final container = ProviderScope.containerOf(context);
        final row = find.byWidgetPredicate(
          (widget) =>
              widget is SettingsRow && widget.title == 'Visuals in answers',
        );
        expect(
          tester.widget<SettingsRow>(row).semanticLabel,
          'Visuals in answers: Normal',
        );
        await tester.ensureVisible(row);
        await tester.tap(row);
        await tester.pumpAndSettle();
        expect(find.text('Off'), findsOneWidget);
        final fewer = find.text('Fewer');
        await tester.tap(fewer);
        await tester.pumpAndSettle();
        expect(
          container.read(agentChatSettingsProvider).visualsLevel,
          VisualsLevel.less,
        );
        expect(
          tester.widget<SettingsRow>(row).semanticLabel,
          'Visuals in answers: Fewer',
        );
        final prefs = await SharedPreferences.getInstance();
        expect(
          (jsonDecode(prefs.getString('agent_chat_settings_v1')!)
              as Map)['visualsLevel'],
          'less',
        );
        await tester.tap(row);
        await tester.pumpAndSettle();
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pumpAndSettle();
        expect(
          container.read(agentChatSettingsProvider).visualsLevel,
          VisualsLevel.off,
        );
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
      });
    }
  }
}
