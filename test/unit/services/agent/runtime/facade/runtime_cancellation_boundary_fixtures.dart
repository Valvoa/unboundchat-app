// SPDX-License-Identifier: MIT
part of 'runtime_transcript_linkage_regression_test.dart';

void _registerCancellationBoundaryTests() {
  for (final phase in [
    'pending tool',
    'reasoning only',
    'length continuation',
  ]) {
    test('Stop during $phase preserves only a proven answer', () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final conversations = ConversationRepositoryImpl(db);
      final messages = MessageRepositoryImpl(db);
      final sessions = DriftSessionStore(db);
      final gateway = CountingGateway();
      final release = Completer<void>();
      final entered = Completer<void>();
      final model = ScriptedModel([
        if (phase == 'length continuation')
          () => Stream.value(
            const StreamingChunk(
              content: 'Earlier answer segment',
              finishReason: 'length',
            ),
          ),
        () async* {
          yield phase == 'pending tool'
              ? const StreamingChunk(
                  content: 'Interim planning text',
                  toolCallStarted: 'read_file',
                )
              : phase == 'reasoning only'
              ? const StreamingChunk(reasoning: 'Synthetic reasoning')
              : const StreamingChunk(content: 'Current answer segment');
          entered.complete();
          await release.future;
          throw const SocketException('Synthetic cancelled stream');
        },
      ]);
      final facade = buildHarnessFacade(
        db: db,
        sessions: sessions,
        runs: AgentRunRepository(db),
        messages: messages,
        conversations: conversations,
        model: model,
        gateway: gateway,
      );
      final chat = await conversations.createConversation(
        title: 'Cancellation boundary',
      );
      final completed = facade
          .watchTurn(chat.id)
          .firstWhere(
            (state) =>
                !state.active &&
                state.lastStopReason == TurnStopReason.cancelled,
          );
      expect(
        (await facade.send(
          RuntimeSendRequest(
            conversationId: chat.id,
            isNewConversation: false,
            text: 'Synthetic request',
            model: harnessModel,
            identity: db.localDataIdentity,
          ),
        )).status,
        RuntimeSendStatus.started,
      );
      await entered.future.timeout(const Duration(seconds: 2));
      var stopJoined = false;
      final stopping = facade.stop(chat.id).then((_) => stopJoined = true);
      await Future<void>.delayed(Duration.zero);
      // The fixture deliberately owns a response that ignores cancellation.
      // Release it after Stop requests cancellation, then join actual cleanup.
      expect(stopJoined, isFalse);
      release.complete();
      await stopping.timeout(const Duration(seconds: 2));
      await completed.timeout(const Duration(seconds: 2));
      final visible = (await messages.getMessages(
        chat.id,
      )).where((row) => row.role == MessageRole.assistant).single;
      expect(visible.status, MessageStatus.cancelled);
      expect(gateway.invoked, isEmpty);
      expect(visible.content, isNot(contains('Interim planning text')));
      expect(visible.content, isNot(contains('Synthetic reasoning')));
      final session = (await sessions.getChatSession(chat.id))!;
      final active = await sessions.activeMessages(session.id);
      expect(
        active.where(
          (row) =>
              row.role == SessionRole.assistant &&
              row.text == 'Interim planning text',
        ),
        isEmpty,
      );
      if (phase == 'length continuation') {
        expect(visible.content, contains('Earlier answer segment'));
        expect(visible.content, contains('Current answer segment'));
        expect(
          active.where(
            (row) =>
                row.role == SessionRole.assistant &&
                row.text == 'Current answer segment',
          ),
          hasLength(1),
        );
      }
      expect(model.seen, hasLength(phase == 'length continuation' ? 2 : 1));
    });
  }

  for (final network in [false, true]) {
    test(
      '${network ? 'network' : 'output length'} exhaustion survives reconstruction with its qualification',
      () async {
        final db = createTestDatabase();
        addTearDown(db.close);
        final conversations = ConversationRepositoryImpl(db);
        final messages = MessageRepositoryImpl(db);
        final sessions = DriftSessionStore(db);
        final runs = AgentRunRepository(db);
        final reason = network
            ? TurnStopReason.networkInterrupted
            : TurnStopReason.outputLimit;
        final model = ScriptedModel([
          for (var i = 0; i < 4; i++)
            network
                ? () async* {
                    yield StreamingChunk(content: 'Synthetic segment $i');
                    throw const SocketException(
                      'Synthetic network interruption',
                    );
                  }
                : () => Stream.value(
                    StreamingChunk(
                      content: 'Synthetic segment $i',
                      finishReason: 'length',
                    ),
                  ),
          textReply('Next answer'),
        ]);
        build() => buildHarnessFacade(
          db: db,
          sessions: sessions,
          runs: runs,
          messages: messages,
          conversations: conversations,
          model: model,
          gateway: CountingGateway(),
        );
        final chat = await conversations.createConversation(
          title: 'Incomplete answer',
        );
        final facade = build();
        final done = facade
            .watchTurn(chat.id)
            .firstWhere(
              (state) => !state.active && state.lastStopReason == reason,
            );
        await facade.send(
          RuntimeSendRequest(
            conversationId: chat.id,
            isNewConversation: false,
            text: 'Synthetic request',
            model: harnessModel,
            identity: db.localDataIdentity,
          ),
        );
        await done.timeout(const Duration(seconds: 2));
        final before = (await messages.getMessages(
          chat.id,
        )).where((row) => row.role == MessageRole.assistant).single;
        expect(before.status, MessageStatus.failed);
        for (var i = 0; i < 4; i++) {
          expect(before.content, contains('Synthetic segment $i'));
        }
        final run = (await runs.watchConversationRuns(chat.id).first).single;
        expect(
          runs.decodeMetadata(run.metadata)[AgentRunLifecycle.statusReason],
          reason.name,
        );
        final reconstructed = build();
        final finished = reconstructed
            .watchTurn(chat.id)
            .skipWhile((state) => !state.active)
            .firstWhere(
              (state) =>
                  !state.active &&
                  state.lastStopReason == TurnStopReason.completed,
            );
        await reconstructed.send(
          RuntimeSendRequest(
            conversationId: chat.id,
            isNewConversation: false,
            text: 'Next question',
            model: harnessModel,
            identity: db.localDataIdentity,
          ),
        );
        await finished.timeout(const Duration(seconds: 2));
        final after = (await messages.getMessages(
          chat.id,
        )).firstWhere((row) => row.id == before.id);
        expect(after.status, MessageStatus.failed);
        expect(after.content, before.content);
        for (var i = 0; i < 4; i++) {
          expect(
            model.seen.last.where(
              (row) =>
                  row.role == 'assistant' &&
                  row.content == 'Synthetic segment $i',
            ),
            hasLength(1),
          );
        }
        expect(model.seen, hasLength(5));
      },
    );
  }
}
