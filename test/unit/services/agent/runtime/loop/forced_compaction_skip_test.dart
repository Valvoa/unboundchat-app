// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';
import 'package:unboundchat/features/agent/domain/runtime/turn_event.dart';
import 'package:unboundchat/services/api/openrouter/openrouter_client.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../learning/learning_rig.dart';

/// A forced compaction after a provider context error that changes nothing
/// must say why in the exported log: the turn stops right after it.
void main() {
  late List<String> logs;
  setUp(() {
    logs = <String>[];
    final previous = debugPrint;
    debugPrint = (String? line, {int? wrapWidth}) {
      if (line != null) logs.add(line);
    };
    addTearDown(() => debugPrint = previous);
  });

  // What the user's exported support log keeps of the formatted lines.
  Iterable<String> skips() => const LineSplitter()
      .convert(AppLogger.projectSupportLogMetadata(logs.join('\n')))
      .where(
        (line) =>
            line.contains('event=agent.context_compaction.degraded') &&
            line.contains('phase=forced_skipped'),
      );

  Future<LearningRig> rigWithHistory(int pairs) async {
    final rig = await LearningRig.create();
    final session = await rig.sessions.openChatSession(rig.conversationId);
    await rig.sessions.append(session.id, [
      for (var i = 0; i < pairs; i++) ...[
        SessionMessageDraft(
          role: SessionRole.user,
          kind: SessionMessageKind.normal,
          content: [SessionTextPart('Synthetic question $i')],
        ),
        SessionMessageDraft(
          role: SessionRole.assistant,
          kind: SessionMessageKind.normal,
          content: [SessionTextPart('Synthetic answer $i')],
        ),
      ],
    ]);
    return rig;
  }

  test(
    'a short paid session logs why the forced compaction did not apply',
    () async {
      final rig = await rigWithHistory(2);
      rig.model.live.add(
        (_) => throw OpenRouterException(
          'Context too long',
          code: ApiErrorCode.contextLength,
          statusCode: 400,
        ),
      );
      final turn = await rig.liveTurn('Synthetic newest question');
      expect(turn.outcome.reason, TurnStopReason.contextOverflow);
      expect(turn.outcome.freeTierContextLimit, isFalse);
      expect(rig.model.liveRequests, hasLength(1));
      expect(skips(), [
        allOf(
          contains('reason=insufficient_messages'),
          contains('freeTier=false'),
          contains('activeCount=5'),
        ),
      ], reason: logs.join('\n'));
    },
  );

  test('a free-tier context refusal logs the skipped compaction', () async {
    final rig = await rigWithHistory(2);
    rig.model.live.add(
      (_) => throw OpenRouterException(
        'Free-tier context limit exceeded',
        code: ApiErrorCode.contextLength,
        rejectionReason: 'input_limit',
      ),
    );
    final turn = await rig.liveTurn('Synthetic newest question');
    expect(turn.outcome.reason, TurnStopReason.contextOverflow);
    expect(turn.outcome.freeTierContextLimit, isTrue);
    expect(rig.model.liveRequests, hasLength(1));
    expect(skips(), [
      allOf(
        contains('reason=free_tier'),
        contains('freeTier=true'),
        contains('activeCount=5'),
      ),
    ], reason: logs.join('\n'));
    // Nothing was condensed: no summary replaced the history.
    final active = await rig.sessions.activeMessages(turn.scope.session.id);
    expect(
      active.where((row) => row.kind == SessionMessageKind.compactionSummary),
      isEmpty,
    );
    final session = await rig.sessions.getSession(turn.scope.session.id);
    expect(session!.compressionCount, 0);
  });
}
