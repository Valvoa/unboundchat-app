// SPDX-License-Identifier: MIT
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/accent_presets.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/features/chat/domain/conversation_list_item.dart';
import 'package:unboundchat/features/chat/domain/engine_ref.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_engine_ports.dart';
import 'package:unboundchat/features/models/presentation/widgets/model_picker_agents.dart';
import 'package:unboundchat/features/chat/presentation/widgets/conversation_list_item_row.dart';

import '../../../helpers/design_golden_harness.dart';
import '../../../helpers/test_app.dart';
import 'conversation_surfaces_test.dart' show item;

void main() {
  setUpAll(loadDesignGoldenFonts);
  // Representative fixtures, not a claim about live server/catalog state.
  for (final dark in [false, true]) {
    for (final accent in [0, 5, 7]) {
      for (final picker in [false, true]) {
        final name =
            '${picker ? 'picker' : 'list'}-${dark ? 'dark' : 'light'}-$accent';
        testWidgets('30 long rows, $name, narrow RTL with large text', (
          tester,
        ) async {
          tester.view.devicePixelRatio = 1;
          tester.view.physicalSize = const Size(320, 800);
          addTearDown(tester.view.reset);
          const longLabel = 'Home server for family travel and garden projects';
          final catalog = ChatEngineCatalog(
            agents: [
              for (var i = 1; i <= 30; i++)
                ChatAgentEngine(
                  engine: HermesEngine(gatewayId: '$i'),
                  label: '$longLabel $i',
                  availability: i.isEven
                      ? ConversationListAvailability.available
                      : ConversationListAvailability.unknown,
                  canCreateDraft: i.isEven,
                ),
            ],
          );
          final theme = AppTheme.fromSeed(
            AccentPresets.all[accent].color,
            dark ? Brightness.dark : Brightness.light,
          );
          final scroll = ScrollController();
          await tester.pumpWidget(
            createTestApp(
              overrides: [
                chatEngineCatalogProvider.overrideWith(
                  (ref) => Stream.value(catalog),
                ),
              ],
              theme: theme,
              child: RepaintBoundary(
                key: const ValueKey('preview'),
                child: MediaQuery(
                  data: const MediaQueryData(
                    size: Size(320, 800),
                    textScaler: TextScaler.linear(2),
                    disableAnimations: true,
                  ),
                  child: Directionality(
                    textDirection: TextDirection.rtl,
                    child: Scaffold(
                      backgroundColor: theme.extension<AppChroma>()!.canvas,
                      body: picker
                          ? ModelPickerAgents(
                              searchQuery: '',
                              onSelected: (_) {},
                            )
                          : ListView(
                              controller: scroll,
                              children: [
                                for (var i = 1; i <= 30; i++)
                                  ConversationListItemRow(
                                    item: ConversationListItem(
                                      localConversationId: i,
                                      kind: item(i).kind,
                                      title:
                                          'Family travel, garden plans and a long quarterly review $i',
                                      engineLabel: '$longLabel $i',
                                      activityAt: DateTime(2026, 10, 20),
                                      createdAt: DateTime(2026, 10, 20),
                                      preview:
                                          'A saved reply with next steps and a few important dates.',
                                      unread: i.isOdd,
                                      archived: i % 3 == 0,
                                      availability: item(i).availability,
                                      origin: item(i).origin,
                                      pendingMutation: i == 1
                                          ? ConversationListPendingMutation
                                                .delete
                                          : null,
                                    ),
                                    now: DateTime(2026, 10, 20),
                                    onTap: () {},
                                    onActions: () {},
                                    onBookmark: () async {},
                                    onDelete: () async {},
                                  ),
                              ],
                            ),
                    ),
                  ),
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull);
          if (Platform.environment['P1_LIST_CAPTURE'] == '1') {
            final boundary = tester.renderObject<RenderRepaintBoundary>(
              find.byKey(const ValueKey('preview')),
            );
            await tester.runAsync(() async {
              final image = await boundary.toImage(pixelRatio: 1);
              try {
                final bytes = await image.toByteData(
                  format: ui.ImageByteFormat.png,
                );
                final directory = Directory('build/p1-list-preview')
                  ..createSync(recursive: true);
                File(
                  '${directory.path}/$name.png',
                ).writeAsBytesSync(bytes!.buffer.asUint8List());
              } finally {
                image.dispose();
              }
            });
          }
          if (!picker) {
            scroll.jumpTo(scroll.position.maxScrollExtent);
            await tester.pumpAndSettle();
            expect(
              find.text(
                'Family travel, garden plans and a long quarterly review 30',
              ),
              findsOneWidget,
            );
          } else {
            await tester.scrollUntilVisible(
              find.byKey(const ValueKey('engine-agent-30')),
              500,
              scrollable: find.byType(Scrollable).last,
              maxScrolls: 40,
            );
            await tester.pumpAndSettle();
            expect(
              find.byKey(const ValueKey('engine-agent-30')).hitTestable(),
              findsOneWidget,
            );
          }
          expect(tester.takeException(), isNull);
          await tester.pumpWidget(const SizedBox.shrink());
          scroll.dispose();
        });
      }
    }
  }
}
