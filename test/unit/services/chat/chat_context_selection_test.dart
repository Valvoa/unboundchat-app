// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/services/chat/chat_streaming_service.dart';

import '../../../helpers/test_data_builders.dart';

void main() {
  final history = [
    buildTestMessage(id: 1),
    buildTestMessage(id: 2, role: MessageRole.assistant, toolCalls: '[]'),
    buildTestMessage(id: 3, role: MessageRole.tool),
    buildTestMessage(id: 4, role: MessageRole.assistant),
    buildTestMessage(id: 5),
    buildTestMessage(id: 6, role: MessageRole.assistant),
  ];
  for (final limit in [null, 0, 1, 2, 3, 4, 5, 6, 7]) {
    test('preflight reserves new user row exactly at limit $limit', () {
      final pending = buildTestMessage(id: 99);
      final before = selectChatContextMessages(
        history,
        limit,
        pendingUserMessage: true,
      );
      final after = selectChatContextMessages([...history, pending], limit);
      expect(
        before.map((item) => item.id),
        after.where((item) => item.id != 99).map((item) => item.id),
      );
    });
  }
  test('resend includes selected user; retry excludes failed response', () {
    expect(
      selectChatContextMessages(
        history,
        0,
        resendUserMessageId: 5,
      ).map((item) => item.id),
      [1, 2, 3, 4, 5],
    );
    expect(
      selectChatContextMessages(
        history,
        0,
        failedMessageId: 4,
      ).map((item) => item.id),
      [1, 2, 3],
    );
    expect(
      selectChatContextMessages(history, 1, resendUserMessageId: 5).single.id,
      5,
    );
    expect(
      selectChatContextMessages(
        history,
        2,
        failedMessageId: 4,
      ).map((item) => item.id),
      [2, 3],
    );
  });
  test('image-only path omits old history; missing replay target refuses', () {
    expect(
      selectChatContextMessages(history, 0, includeHistory: false),
      isEmpty,
    );
    expect(
      () => selectChatContextMessages(history, 0, resendUserMessageId: 404),
      throwsStateError,
    );
  });
  test('orphan tool removal matches before and after persistence', () {
    expect(selectChatContextMessages(history, 4).map((item) => item.id), [
      4,
      5,
      6,
    ]);
    expect(
      selectChatContextMessages(
        history,
        4,
        pendingUserMessage: true,
      ).map((item) => item.id),
      [4, 5, 6],
    );
  });
}
