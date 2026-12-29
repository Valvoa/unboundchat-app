// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/accent_presets.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/config/spacing.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_message_history.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_blocks/ui_block_shell.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_blocks/ui_block_unavailable.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_blocks/ui_block_view.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_blocks/ui_chart.dart';
import 'package:unboundchat/features/hermes/hermes_rich_message.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';
import 'ui_blocks_fixtures.dart';

void main() {
  setUpAll(initTestPreferences);
  setUp(() => PlatformUI.debugIsDesktopOverride = true);
  tearDown(() => PlatformUI.debugIsDesktopOverride = null);

  testWidgets(
    'Hermes history and its bubble render through the shared registry',
    (tester) async {
      final controller = HermesMessageHistoryController();
      addTearDown(controller.dispose);
      for (final source in [
        uiBlockSources['chart']!,
        '{"type":"future_v2_type","text":"Original source"}',
      ]) {
        await tester.pumpWidget(
          createTestApp(
            overrides: const [],
            child: Scaffold(
              body: HermesMessageHistory(
                key: ValueKey(source),
                messages: const [],
                controller: controller,
                richMessages: [
                  HermesConversationMessage(
                    message: buildTestMessage(
                      id: 7,
                      role: MessageRole.assistant,
                      content: 'Key facts in prose.\n\n```ui\n$source\n```',
                    ),
                    textFormat: HermesTextFormat.markdown,
                    reply: null,
                    reactions: const [],
                    relayBinding: null,
                  ),
                ],
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(
          find.descendant(
            of: find.byType(HermesMessageHistory),
            matching: find.byType(UiBlockView),
          ),
          findsOneWidget,
        );
        if (source == uiBlockSources['chart']) {
          expect(find.byType(UiChart), findsOneWidget);
          expect(find.byType(UiBlockUnavailable), findsNothing);
        } else {
          expect(find.byType(UiBlockUnavailable), findsOneWidget);
          expect(
            tester
                .widget<UiBlockUnavailable>(find.byType(UiBlockUnavailable))
                .source,
            '$source\n',
          );
        }
        expect(tester.takeException(), isNull);
      }
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('shell supports a header control and edge-to-edge media', (
    tester,
  ) async {
    var presses = 0;
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: Scaffold(
          body: UiBlockShell(
            title: 'Recipe',
            padding: EdgeInsets.zero,
            trailing: IconButton(
              tooltip: 'More portions',
              onPressed: () => presses++,
              icon: const Icon(Icons.add),
            ),
            child: const SizedBox(
              key: ValueKey('media'),
              width: double.infinity,
              height: 120,
            ),
          ),
        ),
      ),
    );
    final shell = tester.getRect(find.byType(UiBlockShell));
    final media = tester.getRect(find.byKey(const ValueKey('media')));
    expect(media.left, shell.left);
    expect(media.right, shell.right);
    await tester.tap(find.byTooltip('More portions'));
    expect(presses, 1);
    expect(tester.takeException(), isNull);
  });

  for (final brightness in Brightness.values) {
    for (final width in [320.0, 760.0, 1280.0]) {
      testWidgets(
        'shell ${brightness.name} at $width handles RTL, scale and accent extremes',
        (tester) async {
          tester.view.physicalSize = Size(width, 900);
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.resetPhysicalSize);
          addTearDown(tester.view.resetDevicePixelRatio);
          final semantics = tester.ensureSemantics();
          try {
            for (final accent in [
              AccentPresets.all.first.color,
              AccentPresets.all[5].color,
            ]) {
              for (final header in [true, false]) {
                final theme = AppTheme.fromSeed(accent, brightness);
                await tester.pumpWidget(
                  createTestApp(
                    overrides: const [],
                    theme: theme,
                    child: Scaffold(
                      body: MediaQuery(
                        data: const MediaQueryData(
                          textScaler: TextScaler.linear(2),
                          disableAnimations: true,
                        ),
                        child: Directionality(
                          textDirection: TextDirection.rtl,
                          child: SingleChildScrollView(
                            child: UiBlockShell(
                              title: header
                                  ? 'A long title that must wrap and remain readable'
                                  : null,
                              kicker: header
                                  ? 'Verified source · 2026-10-17'
                                  : null,
                              child: const Text('Key facts stay readable.'),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                );
                await tester.pumpAndSettle();
                final material = tester.widget<Material>(
                  find
                      .descendant(
                        of: find.byType(UiBlockShell),
                        matching: find.byType(Material),
                      )
                      .first,
                );
                final chroma = theme.extension<AppChroma>()!;
                expect(material.color, chroma.surface);
                final shape = material.shape! as RoundedRectangleBorder;
                expect(shape.borderRadius, AppRadius.rM);
                expect(shape.side.color, chroma.borderSubtle);
                if (header) {
                  final title = find.text(
                    'A long title that must wrap and remain readable',
                  );
                  expect(tester.widget<Text>(title).style!.fontSize, 14);
                  expect(
                    tester.widget<Text>(title).style!.fontWeight,
                    FontWeight.w600,
                  );
                  expect(
                    tester.getSemantics(title).flagsCollection.isHeader,
                    isTrue,
                  );
                }
                expect(tester.takeException(), isNull);
              }
            }
          } finally {
            semantics.dispose();
          }
        },
      );
    }
  }
}
