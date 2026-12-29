// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_streaming_controller.dart';
import 'package:unboundchat/services/chat/chat_streaming_service.dart';

import '../../../../../helpers/mock_services.dart';
import '../../../../../helpers/test_models.dart';

void main() {
  late MockChatStreamingService service;
  late ProviderContainer container;
  late ChatStreamingController controller;
  late StreamingSession session;

  setUp(() {
    service = MockChatStreamingService();
    session = StreamingSession(
      conversationId: 1,
      assistantMessageId: 10,
      model: testModelGpt4o,
    )..content = 'partial answer';
    when(() => service.getSession(1)).thenReturn(session);
    when(() => service.getSession(2)).thenReturn(null);
    container = ProviderContainer(
      overrides: [chatStreamingServiceProvider.overrideWithValue(service)],
    );
    controller = container.read(chatStreamingControllerProvider.notifier);
  });

  tearDown(() {
    container.dispose();
    session.dispose();
  });

  ChatStreamingState read() => container.read(chatStreamingControllerProvider);

  void expectIdle() {
    final state = read();
    expect(state.isStreaming, isFalse);
    expect(state.streamingContent, '');
    expect(state.streamingThinkingContent, '');
    expect(state.streamingModelId, isNull);
    expect(state.preprocessingLabel, isNull);
    expect(state.thinkingStartedAt, isNull);
  }

  void bindA() {
    controller.bind(1);
    expect(read().isStreaming, isTrue);
    expect(read().streamingContent, 'partial answer');
    expect(read().streamingModelId, testModelGpt4o.id);
    controller.setStreamingThinkingContent('partial thought');
    controller.setPreprocessingLabel('Searching');
  }

  testWidgets('Live B clears A tool label and reasoning clock', (tester) async {
    final b = StreamingSession(
      conversationId: 2,
      assistantMessageId: 20,
      model: testModelClaude35,
    )..content = 'B answer';
    b.reasoning.append('B thought');
    addTearDown(b.dispose);
    when(() => service.getSession(2)).thenReturn(b);
    controller.bind(1);
    session.addToolStatus('A tool');
    session.reasoning.append('A thought');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 150));
    expect(read().preprocessingLabel, 'A tool');
    expect(read().thinkingStartedAt, isNotNull);

    controller.bind(2);
    expect(read().isStreaming, isTrue);
    expect(read().streamingContent, 'B answer');
    expect(read().streamingModelId, testModelClaude35.id);
    expect(read().streamingThinkingContent, 'B thought');
    expect(read().preprocessingLabel, isNull);
    expect(read().thinkingStartedAt, isNull);

    b.addToolStatus('B tool');
    b.updateContent('B continued');
    b.reasoning.append(' continued');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 150));
    expect(read().preprocessingLabel, 'B tool');
    expect(read().streamingContent, 'B continued');
    expect(read().streamingThinkingContent, 'B thought continued');
    expect(read().thinkingStartedAt, isNotNull);
    final beforeLateA = read();
    session.addToolStatus('late A tool');
    session.updateContent('late A content');
    session.reasoning.append(' late A thought');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 150));
    expect(read(), same(beforeLateA));
    expect(session.isCancelled, isFalse);
    expect(b.isCancelled, isFalse);
    controller.reset();
  });

  test('A to idle B leaves no streaming residue', () {
    bindA();
    controller.bind(2);
    expectIdle();
    expect(session.isCancelled, isFalse);
  });

  test('A completed session is also idle', () {
    final completed = StreamingSession(
      conversationId: 2,
      assistantMessageId: 20,
      model: testModelGpt4o,
    )..isComplete = true;
    addTearDown(completed.dispose);
    when(() => service.getSession(2)).thenReturn(completed);
    bindA();
    controller.bind(2);
    expectIdle();
  });

  test('Returning to A reattaches to its live session', () async {
    bindA();
    controller.bind(2);
    session.content = 'answer continued in background';
    controller.bind(1);
    expect(read().isStreaming, isTrue);
    expect(read().streamingContent, 'answer continued in background');
    session.updateContent('answer after returning');
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(read().streamingContent, 'answer after returning');
  });

  test('Account switch resets and allows binding the same id again', () {
    bindA();
    container
        .read(localDataIdentityProvider.notifier)
        .setForTesting(LocalDataIdentity.authenticated('user-a'));
    expectIdle();
    final replacement = StreamingSession(
      conversationId: 1,
      assistantMessageId: 30,
      model: testModelGpt4o,
      localDataIdentity: LocalDataIdentity.authenticated('user-a'),
    )..content = 'new account answer';
    addTearDown(replacement.dispose);
    when(() => service.getSession(1)).thenReturn(replacement);
    controller.bind(1);
    expect(read().streamingContent, 'new account answer');
    expect(read().isStreaming, isTrue);
  });

  test('New conversation send window stays streaming when session binds', () {
    controller.markStreamingStarted(modelId: 'm');
    expect(read().isStreaming, isTrue);
    final started = StreamingSession(
      conversationId: 7,
      assistantMessageId: 70,
      model: testModelGpt4o,
    )..content = 'first chunk';
    addTearDown(started.dispose);
    when(() => service.getSession(7)).thenReturn(started);
    controller.bind(7);
    expect(read().isStreaming, isTrue);
    expect(read().streamingContent, 'first chunk');
    expect(read().streamingModelId, testModelGpt4o.id);
  });

  test('revisions pull current content only on the throttle tick', () async {
    controller.bind(1);
    final before = session.contentMaterializations;
    session.appendContent(' first');
    session.appendContent(' second');
    await Future<void>.delayed(Duration.zero);
    expect(read().streamingContent, 'partial answer');
    expect(session.contentMaterializations, before);
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(read().streamingContent, 'partial answer first second');
    expect(session.contentMaterializations, before + 1);
  });

  test('reset drops pending revisions and detaches the old session', () async {
    controller.bind(1);
    session.appendContent(' pending');
    await Future<void>.delayed(Duration.zero);
    controller.reset();
    final before = session.contentMaterializations;
    session.appendContent(' after reset');
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expectIdle();
    expect(session.contentMaterializations, before);
    controller.bind(1);
    expect(read().streamingContent, 'partial answer pending after reset');
  });

  test('disposal drops pending and later revisions', () async {
    final ownedContainer = ProviderContainer(
      overrides: [chatStreamingServiceProvider.overrideWithValue(service)],
    );
    final notifier = ownedContainer.read(
      chatStreamingControllerProvider.notifier,
    );
    notifier.bind(1);
    session.appendContent(' pending');
    await Future<void>.delayed(Duration.zero);
    ownedContainer.dispose();
    final before = session.contentMaterializations;
    session.appendContent(' after disposal');
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(session.contentMaterializations, before);
  });

  test('Binding null clears the projection', () {
    bindA();
    controller.bind(null);
    expectIdle();
  });

  test('A cancelled session is also idle', () {
    final cancelled = StreamingSession(
      conversationId: 2,
      assistantMessageId: 20,
      model: testModelGpt4o,
    )..isCancelled = true;
    addTearDown(cancelled.dispose);
    when(() => service.getSession(2)).thenReturn(cancelled);
    bindA();
    controller.bind(2);
    expectIdle();
  });

  for (final terminal in [
    StreamingStatus.completed,
    StreamingStatus.cancelled,
    StreamingStatus.failed,
  ]) {
    testWidgets('offscreen $terminal clears the current projection', (
      tester,
    ) async {
      controller.bind(1);
      final host = session.statusStream.listen((_) => controller.reset());
      session.reasoning.append('thought');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 150));
      final startedAt = read().thinkingStartedAt;
      expect(startedAt, isNotNull);
      unawaited(host.cancel()); // The screen leaves; generation continues.
      await tester.pump();
      expect(session.isCancelled, isFalse);
      session.updateStatus(terminal);
      await tester.pump();
      expectIdle();
      final before = session.contentMaterializations;
      session.appendContent(' late');
      session.reasoning.append(' late');
      await tester.pump(const Duration(milliseconds: 150));
      expectIdle();
      expect(session.contentMaterializations, before);
      // The host can still consume the timestamp after controller cleanup.
      expect(controller.reset(), startedAt);
      expect(controller.reset(), isNull);
      controller.bind(1);
      expectIdle();
    });
  }

  test('same-chat binding revalidates terminal flags and replacements', () {
    controller.bind(1);
    session.isComplete = true;
    controller.bind(1);
    expectIdle();
    final next = StreamingSession(
      conversationId: 1,
      assistantMessageId: 11,
      model: testModelGpt4o,
    )..content = 'replacement';
    addTearDown(next.dispose);
    when(() => service.getSession(1)).thenReturn(next);
    controller.bind(1);
    expect(read().isStreaming, isTrue);
    expect(read().streamingContent, 'replacement');
  });

  test('Binding the same live conversation keeps its projection', () {
    bindA();
    final before = read();
    controller.bind(1);
    expect(read(), same(before));
    verify(() => service.getSession(1)).called(2);
  });
}
