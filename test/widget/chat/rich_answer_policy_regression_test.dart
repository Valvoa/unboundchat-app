// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/tables.dart' show MessageStatus;
import 'package:unboundchat/features/agent/data/providers/agent_chat_settings_provider.dart';
import 'package:unboundchat/features/agent/domain/agent_chat_settings.dart';
import 'package:unboundchat/features/chat/presentation/widgets/bubbles/text_bubble.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_blocks/ui_block_view.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_blocks/ui_block_skeleton.dart';

import '../../helpers/silent_error_log_capture.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';

class _FewerSettings extends AgentChatSettingsNotifier {
  @override
  AgentChatSettings build() =>
      AgentChatSettings.defaults().copyWith(visualsLevel: VisualsLevel.less);
}

void main() {
  testWidgets('T6 Fewer does not build a second visual while streaming', (
    tester,
  ) async {
    await initTestPreferences();
    final logs = SilentErrorLogCapture()..install();
    addTearDown(logs.clear);
    await tester.pumpWidget(
      createTestApp(
        overrides: [agentChatSettingsProvider.overrideWith(_FewerSettings.new)],
        child: Scaffold(
          body: TextBubble(
            message: buildTestMessage(
              status: MessageStatus.streaming,
              content:
                  '```ui\n{"type":"stats","items":[{"label":"A","value":"2"}]}\n```\n```ui\n{',
            ),
            isUser: false,
          ),
        ),
      ),
    );
    await tester.pump();
    expect(find.byType(UiBlockView), findsOneWidget);
    expect(find.byType(UiBlockSkeleton), findsNothing);
    expect(
      logs.lines,
      contains(
        allOf(
          contains('event=chat.visual_policy.degraded'),
          contains('blockCount=2'),
          contains('renderedCount=1'),
          contains('errorCode=chat_preview_invalid'),
          contains('errorRuntimeType=StateError'),
        ),
      ),
    );
  });

  testWidgets('T6 Fewer renders one block and retains all answer text', (
    tester,
  ) async {
    await initTestPreferences();
    final logs = SilentErrorLogCapture()..install();
    addTearDown(logs.clear);
    await tester.pumpWidget(
      createTestApp(
        overrides: [agentChatSettingsProvider.overrideWith(_FewerSettings.new)],
        child: Scaffold(
          body: TextBubble(
            message: buildTestMessage(
              content: [
                for (final label in ['Alpha', 'Beta', 'Gamma'])
                  '```ui\n{"type":"stats","items":[{"label":"$label","value":"2"}]}\n```',
              ].join('\n'),
            ),
            isUser: false,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(UiBlockView), findsOneWidget);
    expect(find.textContaining('Beta', findRichText: true), findsWidgets);
    expect(find.textContaining('Gamma', findRichText: true), findsWidgets);
    expect(
      logs.lines,
      contains(
        allOf(
          contains('event=chat.visual_policy.degraded'),
          contains('policy=less'),
          contains('blockCount=3'),
          contains('renderedCount=1'),
          contains('limit=1'),
          contains('errorCode=chat_preview_invalid'),
          contains('errorRuntimeType=StateError'),
        ),
      ),
    );
    expect(logs.lines.join(), isNot(contains('Alpha')));
    expect(tester.takeException(), isNull);
  });
}
