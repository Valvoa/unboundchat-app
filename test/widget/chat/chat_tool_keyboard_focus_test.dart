// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/config/layout_class.dart';
import 'package:unboundchat/core/config/accent_presets.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/chat/presentation/screens/search_screen.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_input/composer_pills.dart';

import '../../helpers/mock_services.dart';
import '../../helpers/reduced_motion_test_app.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';

bool _focusWithin(Key key) {
  final context = FocusManager.instance.primaryFocus?.context;
  if (context == null) return false;
  var found = context.widget.key == key;
  context.visitAncestorElements((element) {
    found |= element.widget.key == key;
    return !found;
  });
  return found;
}

void main() {
  setUp(() async => initTestPreferences());
  final scenarios = [
    (
      name: 'light navy phone',
      theme: AppTheme.fromSeed(AccentPresets.defaultSeed, Brightness.light),
      size: const Size(320, 892),
      scale: 1.0,
    ),
    (
      name: 'dark amber phone scaled',
      theme: AppTheme.fromSeed(AccentPresets.all[5].color, Brightness.dark),
      size: const Size(320, 892),
      scale: 2.0,
    ),
    (
      name: 'light amber tablet scaled',
      theme: AppTheme.fromSeed(AccentPresets.all[5].color, Brightness.light),
      size: const Size(800, 892),
      scale: 2.0,
    ),
    (
      name: 'dark navy desktop',
      theme: AppTheme.fromSeed(AccentPresets.defaultSeed, Brightness.dark),
      size: const Size(1280, 800),
      scale: 1.0,
    ),
  ];
  for (final scenario in scenarios) {
    for (final reduced in [false, true]) {
      for (final direction in [TextDirection.ltr, TextDirection.rtl]) {
        testWidgets(
          'composer keyboard controls ${scenario.name} $direction reduced=$reduced',
          (tester) async {
            _viewport(tester, scenario.size);
            final anchor = FocusNode();
            addTearDown(anchor.dispose);
            var attachments = 0;
            var starts = 0;
            var stops = 0;
            var cancels = 0;
            const attachKey = ValueKey('test-attachments');
            const micKey = ValueKey('test-microphone');
            await tester.pumpWidget(
              createTestApp(
                theme: scenario.theme,
                overrides: const [],
                child: Builder(
                  builder: (context) => MediaQuery(
                    data: MediaQuery.of(context).copyWith(
                      disableAnimations: reduced,
                      textScaler: TextScaler.linear(scenario.scale),
                    ),
                    child: Directionality(
                      textDirection: direction,
                      child: Scaffold(
                        body: FocusTraversalGroup(
                          policy: WidgetOrderTraversalPolicy(),
                          child: Row(
                            children: [
                              TextButton(
                                focusNode: anchor,
                                onPressed: () {},
                                child: const Text('anchor'),
                              ),
                              PillIconButton(
                                key: attachKey,
                                icon: Icons.add,
                                tooltip: 'Attachments',
                                onPressed: () => attachments++,
                              ),
                              const PillIconButton(
                                icon: Icons.block,
                                tooltip: 'Disabled tool',
                              ),
                              PillIconButton(
                                key: micKey,
                                icon: Icons.mic,
                                tooltip: 'Hold to record',
                                onTap: () {},
                                onLongPressStart: (_) => starts++,
                                onLongPressEnd: () => stops++,
                                onLongPressCancel: () => cancels++,
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            );
            anchor.requestFocus();
            await tester.pump();
            await tester.sendKeyEvent(LogicalKeyboardKey.tab);
            await tester.pump();
            expect(_focusWithin(attachKey), isTrue);
            final container = tester.widget<AnimatedContainer>(
              find.descendant(
                of: find.byKey(attachKey),
                matching: find.byType(AnimatedContainer),
              ),
            );
            expect((container.decoration! as BoxDecoration).border, isNotNull);
            await tester.sendKeyEvent(LogicalKeyboardKey.enter);
            expect(attachments, 1);
            await tester.sendKeyEvent(LogicalKeyboardKey.space);
            expect(attachments, 2);
            await tester.sendKeyEvent(LogicalKeyboardKey.tab);
            await tester.pump();
            expect(_focusWithin(micKey), isTrue);
            await tester.sendKeyDownEvent(LogicalKeyboardKey.space);
            expect(starts, 1);
            expect(stops, 0);
            await tester.sendKeyUpEvent(LogicalKeyboardKey.space);
            expect(stops, 1);
            await tester.sendKeyDownEvent(LogicalKeyboardKey.enter);
            expect(starts, 2);
            anchor.requestFocus();
            await tester.pump();
            expect(cancels, 1);
            await tester.sendKeyUpEvent(LogicalKeyboardKey.enter);
            expect(stops, 1);
          },
        );

        testWidgets(
          'search filters keyboard and semantics ${scenario.name} $direction reduced=$reduced',
          (tester) async {
            _viewport(tester, scenario.size);
            final (:overrides, :db) = createTestOverrides();
            addTearDown(db.close);
            final conversation = MockConversationRepository();
            final message = MockMessageRepository();
            when(
              () => conversation.searchConversations(any()),
            ).thenAnswer((_) async => []);
            when(
              () => message.searchMessages(any()),
            ).thenAnswer((_) async => []);
            AppLayoutClass.debugOverride = AppLayoutClass.phone;
            addTearDown(() => AppLayoutClass.debugOverride = null);
            final semantics = tester.ensureSemantics();
            try {
              await tester.pumpWidget(
                createReducedMotionTestApp(
                  theme: scenario.theme,
                  textScale: scenario.scale,
                  overrides: [
                    ...overrides,
                    conversationRepositoryProvider.overrideWithValue(
                      conversation,
                    ),
                    messageRepositoryProvider.overrideWithValue(message),
                  ],
                  child: Builder(
                    builder: (context) => MediaQuery(
                      data: MediaQuery.of(context).copyWith(
                        disableAnimations: reduced,
                        textScaler: TextScaler.linear(scenario.scale),
                      ),
                      child: Directionality(
                        textDirection: direction,
                        child: const SearchScreen(),
                      ),
                    ),
                  ),
                ),
              );
              await tester.pumpAndSettle();
              await tester.enterText(find.byType(TextField), 'Synthetic');
              await tester.pump(const Duration(milliseconds: 350));
              await tester.pumpAndSettle();
              await tester.tap(find.byType(TextField));
              // Clear-query action precedes the first filter in reading order.
              await tester.sendKeyEvent(LogicalKeyboardKey.tab);
              await tester.pump();
              await tester.sendKeyEvent(LogicalKeyboardKey.tab);
              await tester.pump();
              expect(
                tester.getSemantics(find.text('All')).getSemanticsData(),
                isSemantics(
                  isButton: true,
                  isSelected: true,
                  hasTapAction: true,
                ),
              );
              await tester.sendKeyEvent(LogicalKeyboardKey.tab);
              await tester.pump();
              await tester.sendKeyEvent(LogicalKeyboardKey.space);
              await tester.pump();
              expect(
                tester.getSemantics(find.text('Messages')).getSemanticsData(),
                isSemantics(
                  isButton: true,
                  isSelected: true,
                  hasTapAction: true,
                ),
              );
              await tester.sendKeyEvent(LogicalKeyboardKey.tab);
              await tester.pump();
              await tester.sendKeyEvent(LogicalKeyboardKey.enter);
              await tester.pump();
              expect(
                tester
                    .getSemantics(find.text('Conversations'))
                    .getSemanticsData(),
                isSemantics(
                  isButton: true,
                  isSelected: true,
                  hasTapAction: true,
                ),
              );
            } finally {
              semantics.dispose();
            }
          },
        );
      }
    }
  }
}

void _viewport(WidgetTester tester, Size size) {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(() {
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
  });
}
