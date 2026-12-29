// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart' show Value;
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/chat/presentation/providers/conversation_unread_providers.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_input.dart';
import 'package:unboundchat/features/chat/presentation/widgets/conversation_row.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';
import '../../helpers/test_models.dart';
import '../../helpers/test_provider_overrides.dart';

Future<void> Function()? _closeDatabaseOwner;

final _handles = <SemanticsHandle>[];
void _probeWidgets(String name, WidgetTesterCallback body) {
  testWidgets(name, (tester) async {
    try {
      await body(tester);
    } finally {
      await _unmount(tester);
      for (final handle in _handles) {
        handle.dispose();
      }
      _handles.clear();
      final close = _closeDatabaseOwner;
      _closeDatabaseOwner = null;
      if (close != null) await tester.runAsync(close);
    }
  });
}

Future<void> _mount(
  WidgetTester tester,
  Widget child, {
  bool dark = false,
  double scale = 1,
  Future<void> Function(AppDatabase db)? seed,
}) async {
  await initTestPreferences(values: {'helper_transcription_enabled': false});
  final fixture = createTestOverrides(models: [testModelClaude35]);
  _closeDatabaseOwner = fixture.db.close;
  addTearDown(fixture.db.close);
  await seed?.call(fixture.db);
  final semantics = tester.ensureSemantics();
  _handles.add(semantics);
  tester.platformDispatcher.textScaleFactorTestValue = scale;
  addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
  await tester.pumpWidget(
    createTestApp(
      theme: dark ? AppTheme.dark : AppTheme.light,
      overrides: [
        ...fixture.overrides,
        // A seeded probe reads the real unread projection, not a stub.
        for (final override in streamOverrides())
          if (seed == null ||
              override.origin != unseenLocalConversationIdsProvider)
            override,
        selectedModelKeyProvider.overrideWithBuild(
          (_, notifier) => testModelClaude35.uniqueKey,
        ),
      ],
      child: Scaffold(
        body: Align(alignment: Alignment.bottomCenter, child: child),
      ),
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
}

Future<void> _unmount(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump(const Duration(milliseconds: 1));
}

Finder _label(String text) =>
    find.bySemanticsLabel(RegExp(RegExp.escape(text)));
void _actionable(WidgetTester tester, String label) {
  final node = tester.getSemantics(_label(label));
  expect(node.getSemanticsData().hasAction(SemanticsAction.tap), isTrue);
  expect(node.getSemanticsData().flagsCollection.isButton, isTrue);
}

void _tapNode(SemanticsNode node) =>
    node.owner!.performAction(node.id, SemanticsAction.tap);

void main() {
  for (final dark in [false, true]) {
    for (final scale in [1.0, 2.0]) {
      for (final state in ['empty', 'text', 'generation']) {
        _probeWidgets('Q21 semantics dark=$dark scale=$scale state=$state', (
          tester,
        ) async {
          var sends = 0;
          var stops = 0;
          await _mount(
            tester,
            ChatInput(
              onSend: (_, _, {onAccepted}) {
                sends++;
                return true;
              },
              onStop: () => stops++,
              isLoading: state == 'generation',
            ),
            dark: dark,
            scale: scale,
          );
          final field = find.byType(EditableText);
          expect(field, findsOneWidget);
          expect(
            tester
                .getSemantics(field)
                .getSemanticsData()
                .flagsCollection
                .isTextField,
            isTrue,
          );
          final l10n = AppLocalizations.of(
            tester.element(find.byType(ChatInput)),
          )!;
          if (state == 'text') {
            await tester.enterText(field, 'synthetic');
            await tester.pump(const Duration(milliseconds: 300));
            _actionable(tester, l10n.sendMessage);
            _tapNode(tester.getSemantics(_label(l10n.sendMessage)));
            await tester.pump();
            expect(sends, 1);
          } else if (state == 'generation') {
            _actionable(tester, l10n.stopGenerating);
            _tapNode(tester.getSemantics(_label(l10n.stopGenerating)));
            await tester.pump();
            expect(stops, 1);
          }
          expect(tester.takeException(), isNull);
          await _unmount(tester);
        });
      }
    }
  }

  _probeWidgets(
    'Q21 ConversationRow label and activation retain conversation identity',
    (tester) async {
      final conversation = buildTestConversation(
        id: 17,
        title: 'Synthetic row',
      );
      int? opened;
      await _mount(
        tester,
        ConversationRow(
          conversation: conversation,
          onTap: () => opened = conversation.id,
          onContextMenu: (_) {},
          onDelete: () async => false,
        ),
      );
      _actionable(tester, conversation.title);
      _tapNode(tester.getSemantics(_label(conversation.title)));
      await tester.pump();
      expect(opened, 17);
      expect(tester.takeException(), isNull);
      await _unmount(tester);
    },
  );

  _probeWidgets('Q21 unread row announces unread state', (tester) async {
    final readAt = DateTime(2025, 1, 15, 10, 30);
    // Unread means a reply the reader has not seen, so both rows need one.
    Future<void> seed(AppDatabase db) async {
      for (final (id, lastReadAt) in [(18, null), (19, readAt)]) {
        await db
            .into(db.conversations)
            .insert(
              ConversationsCompanion.insert(
                id: Value(id),
                title: 'Row $id',
                lastReadAt: Value(lastReadAt),
              ),
            );
        await db
            .into(db.messages)
            .insert(
              MessagesCompanion.insert(
                conversationId: id,
                content: 'Reply',
                role: MessageRole.assistant,
                status: MessageStatus.sent,
                createdAt: Value(readAt),
              ),
            );
      }
    }

    await _mount(
      tester,
      seed: seed,
      Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (final conversation in [
            buildTestConversation(id: 18, title: 'Unread row'),
            buildTestConversation(
              id: 19,
              title: 'Read row',
              lastReadAt: readAt,
            ),
          ])
            ConversationRow(
              conversation: conversation,
              onTap: () {},
              onContextMenu: (_) {},
              onDelete: () async => false,
            ),
        ],
      ),
    );
    final l10n = AppLocalizations.of(
      tester.element(find.byType(ConversationRow).first),
    )!;
    final unread = tester.getSemantics(_label('Unread row')).label;
    final read = tester.getSemantics(_label('Read row')).label;
    expect(unread, contains(l10n.hermesUnreadDivider));
    expect(read, isNot(contains(l10n.hermesUnreadDivider)));
  });

  for (final action in ['send', 'stop']) {
    _probeWidgets('Q21 Tab reaches and activates $action', (tester) async {
      var sends = 0;
      var stops = 0;
      await _mount(
        tester,
        ChatInput(
          onSend: (_, _, {onAccepted}) {
            sends++;
            return true;
          },
          onStop: () => stops++,
          isLoading: action == 'stop',
        ),
      );
      final field = find.byType(EditableText);
      if (action == 'send') {
        await tester.enterText(field, 'synthetic');
      } else {
        await tester.tap(field);
      }
      await tester.pump();
      final actionFocus = find.byKey(
        const ValueKey('chat-composer-action-focus'),
      );
      bool actionHasFocus() => Focus.of(
        tester.element(
          find.descendant(
            of: actionFocus,
            matching: find.byKey(const ValueKey('chat-composer-send')),
          ),
        ),
      ).hasFocus;
      for (var i = 0; i < 20 && !actionHasFocus(); i++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pump();
      }
      expect(actionHasFocus(), isTrue);
      await tester.sendKeyEvent(
        action == 'send' ? LogicalKeyboardKey.enter : LogicalKeyboardKey.space,
      );
      await tester.pump();
      expect(sends, action == 'send' ? 1 : 0);
      expect(stops, action == 'stop' ? 1 : 0);
    });
  }

  _probeWidgets(
    'Q21 focused editor Enter inserts newline and Shift+Enter sends once',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      PlatformUI.debugIsDesktopOverride = true;
      try {
        var calls = 0;
        await _mount(
          tester,
          ChatInput(
            onSend: (_, _, {onAccepted}) {
              calls++;
              return true;
            },
          ),
        );
        final field = find.byType(EditableText);
        await tester.enterText(field, 'synthetic');
        await tester.pump();
        final editor = tester.widget<EditableText>(field);
        expect(editor.focusNode.hasFocus, isTrue);
        expect(
          await tester.sendKeyEvent(
            LogicalKeyboardKey.enter,
            platform: 'linux',
          ),
          isFalse,
        );
        final value = editor.controller.value;
        tester.testTextInput.updateEditingValue(
          value.replaced(value.selection, '\n'),
        );
        await tester.pump();
        expect(calls, 0);
        expect(editor.controller.text, 'synthetic\n');
        await tester.sendKeyDownEvent(
          LogicalKeyboardKey.shiftLeft,
          platform: 'linux',
        );
        await tester.sendKeyEvent(LogicalKeyboardKey.enter, platform: 'linux');
        await tester.sendKeyUpEvent(
          LogicalKeyboardKey.shiftLeft,
          platform: 'linux',
        );
        await tester.pump();
        expect(calls, 1);
        expect(tester.takeException(), isNull);
      } finally {
        debugDefaultTargetPlatformOverride = null;
        PlatformUI.debugIsDesktopOverride = null;
      }
    },
  );
}
