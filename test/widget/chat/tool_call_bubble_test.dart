// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/presentation/widgets/tool_call_bubble.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';

import '../../helpers/test_app.dart';

void main() {
  final lines = <String>[];

  setUp(() {
    lines.clear();
    AppLogger.instance.installSessionSink(lines.add);
  });

  tearDown(AppLogger.instance.clearSessionSink);

  for (final malformed in [
    '[null]',
    '[42]',
    '[[]]',
    '[{"function":42}]',
    '[{"function":[]}]',
    '[{"function":{"name":42}}]',
    '[{"function":{"name":{"private-canary":"value"}}}]',
    '[{"function":{"name":"memory_store"}},null]',
    '{"private-canary":true}',
    'private-canary',
  ]) {
    testWidgets('malformed tool calls degrade inside decoder: $malformed', (
      tester,
    ) async {
      await tester.pumpWidget(
        createTestApp(
          overrides: const [],
          child: Scaffold(body: ToolCallBubble(toolCallsJson: malformed)),
        ),
      );
      expect(tester.takeException(), isNull);
      expect(find.text('Saved record'), findsNothing);
      expect(find.text('Tool executed'), findsNothing);
      expect(
        lines,
        contains(
          allOf(
            contains('event=${LogEvents.chatToolCallsDecodeDegraded.id}'),
            contains('errorRuntimeType='),
            contains('errorCode=chat_preview_invalid'),
          ),
        ),
      );
      expect(lines.join('\n'), isNot(contains('private-canary')));
    });
  }

  testWidgets('historical labels and optional fields remain supported', (
    tester,
  ) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: const Scaffold(
          body: ToolCallBubble(
            toolCallsJson: '''[
        {"function":{"name":"memory_store","arguments":"private-canary"}},
        {"function":{"name":"memory_query"}},
        {"function":{"name":"task_complete"}},
        {"function":{"name":"unknown_historical_tool"}},
        {"function":{"name":null}},
        {"function":null},
        {}
      ]''',
          ),
        ),
      ),
    );
    expect(tester.takeException(), isNull);
    expect(find.text('Saved record'), findsOneWidget);
    expect(find.text('Queried data'), findsOneWidget);
    expect(find.text('Completed task'), findsOneWidget);
    expect(find.text('Tool executed'), findsNWidgets(4));
    expect(
      lines.where(
        (line) => line.contains(LogEvents.chatToolCallsDecodeDegraded.id),
      ),
      isEmpty,
    );
    expect(lines.join('\n'), isNot(contains('private-canary')));
  });
}
