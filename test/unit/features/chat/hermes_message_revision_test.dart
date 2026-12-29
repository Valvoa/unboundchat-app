// SPDX-License-Identifier: MIT
import 'package:unboundchat/features/chat/presentation/widgets/transcript_row_scope.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/presentation/helpers/hermes_message_revision.dart';
import 'package:unboundchat/features/hermes/hermes_prompt.dart';
import 'package:unboundchat/features/hermes/hermes_rich_message.dart';

import '../../../helpers/test_data_builders.dart';

void main() {
  test('fresh query objects share a revision; real edits do not', () {
    final row = buildTestMessage(
      id: 1,
      role: MessageRole.assistant,
      content: 'body',
    );
    HermesConversationMessage snapshot({
      String body = 'body',
      HermesTextFormat format = HermesTextFormat.markdown,
      String relay = 'relay',
      List<HermesReaction> reactions = const [],
    }) => HermesConversationMessage(
      message: row.copyWith(content: body),
      textFormat: format,
      reply: null,
      reactions: List.of(reactions),
      relayBinding: HermesRelayMessageBinding(relayMessageId: relay),
    );
    final first = hermesMessageRevision(snapshot());
    expect(
      sameTranscriptInputs(first, hermesMessageRevision(snapshot())),
      isTrue,
    );
    expect(
      sameTranscriptInputs(
        first,
        hermesMessageRevision(snapshot(body: 'edited')),
      ),
      isFalse,
    );
    expect(
      sameTranscriptInputs(
        first,
        hermesMessageRevision(snapshot(format: HermesTextFormat.plain)),
      ),
      isFalse,
    );
    expect(
      sameTranscriptInputs(
        first,
        hermesMessageRevision(snapshot(relay: 'replacement')),
      ),
      isFalse,
    );
    expect(
      sameTranscriptInputs(
        first,
        hermesMessageRevision(
          snapshot(
            reactions: const [
              HermesReaction(actor: HermesReactionActor.hermes, emoji: '✅'),
            ],
          ),
        ),
      ),
      isFalse,
    );
  });

  test(
    'fresh prompt objects retain controls; state and option edits invalidate',
    () {
      final row = buildTestMessage(
        id: 1,
        role: MessageRole.assistant,
        content: 'body',
      );
      HermesConversationMessage snapshot({
        HermesPromptState state = HermesPromptState.open,
        String label = 'Option',
      }) => HermesConversationMessage(
        message: row,
        textFormat: HermesTextFormat.markdown,
        reply: null,
        reactions: const [],
        relayBinding: null,
        prompt: HermesPrompt(
          body: 'Question',
          promptId: 'prompt',
          kind: HermesPromptKind.approval,
          options: [HermesPromptOption(id: 'option', label: label)],
          state: state,
          ownerEvidence: HermesPromptOwnerEvidence.matching,
          selectedOptionId: null,
        ),
      );
      final first = hermesMessageRevision(snapshot());
      expect(
        sameTranscriptInputs(first, hermesMessageRevision(snapshot())),
        isTrue,
      );
      expect(
        sameTranscriptInputs(
          first,
          hermesMessageRevision(snapshot(state: HermesPromptState.outdated)),
        ),
        isFalse,
      );
      expect(
        sameTranscriptInputs(
          first,
          hermesMessageRevision(snapshot(label: 'Edited option')),
        ),
        isFalse,
      );
    },
  );
}
