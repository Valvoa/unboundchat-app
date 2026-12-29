// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/features/chat/domain/repositories/message_repository.dart';
import 'package:unboundchat/services/chat/streaming/reasoning_aggregator.dart';

class _Repo extends Mock implements MessageRepository {}

void main() {
  test(
    'failed reasoning snapshot stays dirty and retries without new chunks',
    () async {
      final repo = _Repo();
      final reasoning = ReasoningAggregator();
      addTearDown(reasoning.dispose);
      reasoning.append('thought');
      when(
        () => repo.updateThinkingContent(1, 'thought'),
      ).thenAnswer((_) async => throw StateError('temporary failure'));
      await expectLater(reasoning.flush(repo, 1), throwsStateError);
      expect(reasoning.isDirty, isTrue);
      when(
        () => repo.updateThinkingContent(1, 'thought'),
      ).thenAnswer((_) async => true);
      expect(await reasoning.flush(repo, 1), isTrue);
      expect(reasoning.isDirty, isFalse);
      verify(() => repo.updateThinkingContent(1, 'thought')).called(2);
    },
  );

  test('only persisted reasoning revision is acknowledged', () async {
    final repo = _Repo();
    final reasoning = ReasoningAggregator();
    addTearDown(reasoning.dispose);
    final persisted = Completer<bool>();
    reasoning.append('first');
    when(
      () => repo.updateThinkingContent(1, 'first'),
    ).thenAnswer((_) => persisted.future);
    final flush = reasoning.flush(repo, 1);
    reasoning.append(' second');
    persisted.complete(true);
    await flush;
    expect(reasoning.isDirty, isTrue);
    when(
      () => repo.updateThinkingContent(1, 'first second'),
    ).thenAnswer((_) async => true);
    await reasoning.flush(repo, 1);
    expect(reasoning.isDirty, isFalse);
  });
}
