// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/data/runtime/agent_runtime_api.dart';
import 'package:unboundchat/features/chat/data/repositories/conversation_repository_impl.dart';
import 'package:unboundchat/features/chat/data/repositories/message_repository_impl.dart';
import 'package:unboundchat/services/agent/runtime/session/drift_session_store.dart';
import 'package:unboundchat/services/api/streaming_chunk.dart';

import '../../../../../helpers/test_database.dart';
import 'runtime_facade_harness.dart';

void main() {
  test(
    'queued user input waits for actual predecessor title settlement',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final conversations = ConversationRepositoryImpl(db);
      final conversation = await conversations.createConversation(
        title: 'Synthetic queued input',
      );
      final titleEntered = Completer<void>();
      final releaseTitle = Completer<void>();
      final releaseModel = Completer<void>();
      final successorEntered = Completer<void>();
      final model = ScriptedModel([
        () async* {
          yield const StreamingChunk(content: 'Synthetic first');
          await releaseModel.future;
        },
        () async* {
          successorEntered.complete();
          yield const StreamingChunk(content: 'Synthetic successor');
        },
      ]);
      final facade = buildHarnessFacade(
        db: db,
        sessions: DriftSessionStore(db),
        runs: AgentRunRepository(db),
        messages: MessageRepositoryImpl(db),
        conversations: conversations,
        model: model,
        gateway: CountingGateway(),
        onOwnedTitle: (_, _, _, _, _, _, _, _) async {
          if (titleEntered.isCompleted) return;
          titleEntered.complete();
          await releaseTitle.future;
        },
      );
      addTearDown(facade.dispose);
      RuntimeSendRequest request(String text) => RuntimeSendRequest(
        conversationId: conversation.id,
        isNewConversation: true,
        text: text,
        model: harnessModel,
        identity: db.localDataIdentity,
      );
      await facade.send(request('Synthetic first input'));
      await titleEntered.future.timeout(const Duration(seconds: 3));
      final owner = await facade.watchTurn(conversation.id).first;
      final terminal = Completer<void>();
      final observer = facade.watchTurn(conversation.id).listen((state) {
        if (!state.active &&
            state.runId == owner.runId &&
            !terminal.isCompleted) {
          terminal.complete();
        }
      });
      var stopped = false;
      Future<void>? stop;
      try {
        expect(
          (await facade.send(request('Synthetic next input'))).status,
          RuntimeSendStatus.queuedAsSteer,
        );
        stop = facade.stop(conversation.id).then((_) {
          stopped = true;
        });
        releaseModel.complete();
        await terminal.future.timeout(const Duration(seconds: 3));
        expect(model.seen, hasLength(1));
        expect(stopped, isFalse);
        releaseTitle.complete();
        await stop.timeout(const Duration(seconds: 3));
        await successorEntered.future.timeout(const Duration(seconds: 3));
        expect(model.seen, hasLength(2));
      } finally {
        if (!releaseModel.isCompleted) releaseModel.complete();
        if (!releaseTitle.isCompleted) releaseTitle.complete();
        await stop;
        await facade.stop(conversation.id);
        await observer.cancel();
      }
    },
  );

  test('paused observer resumes only the latest owned snapshot', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final conversations = ConversationRepositoryImpl(db);
    final conversation = await conversations.createConversation(
      title: 'Synthetic paused stream',
    );
    final messages = MessageRepositoryImpl(db);
    const revisions = 20;
    const chunk = 'segment\n';
    final answer = List.filled(revisions, chunk).join();
    final observed = List.generate(revisions, (_) => Completer<void>());
    final titleEntered = Completer<void>();
    final releaseTitle = Completer<void>();
    final model = ScriptedModel([
      () async* {
        for (var i = 0; i < revisions; i++) {
          yield const StreamingChunk(content: chunk);
          // Each real facade text publication has happened before the next
          // model delta. This cannot pass merely because a burst coalesced.
          await observed[i].future;
        }
      },
    ]);
    final facade = buildHarnessFacade(
      db: db,
      sessions: DriftSessionStore(db),
      runs: AgentRunRepository(db),
      messages: messages,
      conversations: conversations,
      model: model,
      gateway: CountingGateway(),
      onOwnedTitle: (_, _, _, _, _, _, _, _) async {
        titleEntered.complete();
        await releaseTitle.future;
      },
    );
    addTearDown(facade.dispose);
    final initial = Completer<void>();
    final resumedTerminal = Completer<void>();
    final replay = <RuntimeTurnState>[];
    var paused = false;
    final heldObserver = facade.watchTurn(conversation.id).listen((state) {
      if (!paused) {
        if (!initial.isCompleted) initial.complete();
        return;
      }
      replay.add(state);
      if (!state.active &&
          state.streamingText == answer &&
          !resumedTerminal.isCompleted) {
        resumedTerminal.complete();
      }
    });
    await initial.future;
    paused = true;
    heldObserver.pause();
    final liveTerminal = Completer<void>();
    final liveObserver = facade.watchTurn(conversation.id).listen((state) {
      if (!state.active &&
          state.streamingText == answer &&
          !liveTerminal.isCompleted) {
        liveTerminal.complete();
      }
      final count = (state.streamingText?.length ?? 0) ~/ chunk.length;
      if (count > 0 && count <= revisions && !observed[count - 1].isCompleted) {
        observed[count - 1].complete();
      }
    });
    try {
      final sent = await facade.send(
        RuntimeSendRequest(
          conversationId: conversation.id,
          isNewConversation: true,
          text: 'Synthetic request',
          model: harnessModel,
          identity: db.localDataIdentity,
        ),
      );
      await titleEntered.future.timeout(const Duration(seconds: 3));
      await liveTerminal.future.timeout(const Duration(seconds: 3));
      expect(facade.hasActiveTurns, isTrue);
      expect(
        (await messages.getMessage(sent.assistantMessageId!))?.content,
        answer,
      );
      heldObserver.resume();
      await resumedTerminal.future.timeout(const Duration(seconds: 2));
      // ignore: avoid_print
      print(
        jsonEncode({
          'measurement': 'synthetic_paused_runtime_observer',
          'publishedTextRevisions': revisions,
          'replayedSnapshots': replay.length,
          'replayedUtf16BytesProxy': replay.fold<int>(
            0,
            (sum, state) => sum + (state.streamingText?.length ?? 0) * 2,
          ),
          'latestUtf16BytesProxy': answer.length * 2,
        }),
      );
      // The snapshot stream is distinct from durable events/accounting. It
      // must not keep every full prefix for an observer which was paused.
      expect(replay, hasLength(1));
      expect(replay.single.streamingText, answer);
      expect(replay.single.active, isFalse);
    } finally {
      if (heldObserver.isPaused) heldObserver.resume();
      releaseTitle.complete();
      for (final publication in observed) {
        if (!publication.isCompleted) publication.complete();
      }
      await facade.stop(conversation.id);
      await liveObserver.cancel();
      await heldObserver.cancel();
    }
  });

  test(
    'burst revisions coalesce and retired unobserved turns release text',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final conversations = ConversationRepositoryImpl(db);
      final conversation = await conversations.createConversation(
        title: 'Synthetic stream',
      );
      final messages = MessageRepositoryImpl(db);
      const deltas = 4000;
      const chunk = 'segment\n';
      final answer = List.filled(deltas, chunk).join();
      final heldTitle = Completer<void>();
      final titleEntered = Completer<void>();
      final model = ScriptedModel([
        () async* {
          for (var i = 0; i < deltas; i++) {
            yield const StreamingChunk(content: chunk);
          }
        },
      ]);
      final facade = buildHarnessFacade(
        db: db,
        sessions: DriftSessionStore(db),
        runs: AgentRunRepository(db),
        messages: messages,
        conversations: conversations,
        model: model,
        gateway: CountingGateway(),
        onOwnedTitle: (_, _, _, _, _, _, _, _) async {
          titleEntered.complete();
          await heldTitle.future;
        },
      );
      addTearDown(facade.dispose);
      final states = <RuntimeTurnState>[];
      final terminal = Completer<void>();
      final listener = facade.watchTurn(conversation.id).listen((state) {
        states.add(state);
        if (!state.active &&
            state.streamingText == answer &&
            !terminal.isCompleted) {
          terminal.complete();
        }
      });
      final rssBefore = ProcessInfo.currentRss;
      final clock = Stopwatch()..start();
      final sent = await facade.send(
        RuntimeSendRequest(
          conversationId: conversation.id,
          isNewConversation: true,
          text: 'Synthetic request',
          model: harnessModel,
          identity: db.localDataIdentity,
        ),
      );
      await titleEntered.future.timeout(const Duration(seconds: 2));
      try {
        await terminal.future.timeout(const Duration(seconds: 5));
        final materialized = states
            .where((s) => s.streamingText?.isNotEmpty ?? false)
            .toList();
        expect(materialized.length, lessThan(deltas));
        expect(states.last.streamingText, answer);
        expect(
          (await messages.getMessage(sent.assistantMessageId!))?.content,
          answer,
        );
        // Model terminal is not owner terminal: full text remains while the
        // dispatched title and a current observer still belong to this turn.
        expect(facade.hasActiveTurns, isTrue);
        expect(
          (await facade.watchTurn(conversation.id).first).streamingText,
          answer,
        );
        final utf16PublishedProxy = materialized.fold<int>(
          0,
          (sum, s) => sum + (s.streamingText?.length ?? 0) * 2,
        );
        // ignore: avoid_print
        print(
          jsonEncode({
            'measurement': 'synthetic_runtime_stream',
            'deltas': deltas,
            'publications': materialized.length,
            'utf16PublishedBytesProxy': utf16PublishedProxy,
            'perDeltaPrefixBytesProxy': chunk.length * deltas * (deltas + 1),
            'elapsedMicros': clock.elapsedMicroseconds,
            'rssBefore': rssBefore,
            'rssAfter': ProcessInfo.currentRss,
          }),
        );
      } finally {
        heldTitle.complete();
        await facade.stop(conversation.id);
        await listener.cancel();
      }
      expect(facade.hasActiveTurns, isFalse);
      expect(
        (await facade.watchTurn(conversation.id).first).streamingText,
        isNull,
      );
      expect(
        (await messages.getMessage(sent.assistantMessageId!))?.content,
        answer,
      );
    },
  );

  for (final characters in [100000, 1000000]) {
    test(
      'large $characters-character answer coalesces without losing SQL or reasoning',
      () async {
        final db = createTestDatabase();
        addTearDown(db.close);
        final conversations = ConversationRepositoryImpl(db);
        final conversation = await conversations.createConversation(
          title: 'Synthetic large stream',
        );
        final messages = MessageRepositoryImpl(db);
        final answer = List.filled(characters, 'x').join();
        const chunkSize = 1024;
        const reasoning = 'Synthetic reasoning';
        final releaseModel = Completer<void>();
        final progress = Completer<void>();
        final terminal = Completer<void>();
        final model = ScriptedModel([
          () async* {
            yield const StreamingChunk(reasoning: reasoning);
            for (var offset = 0; offset < answer.length; offset += chunkSize) {
              final end = (offset + chunkSize).clamp(0, answer.length);
              yield StreamingChunk(content: answer.substring(offset, end));
            }
            await releaseModel.future;
          },
        ]);
        final facade = buildHarnessFacade(
          db: db,
          sessions: DriftSessionStore(db),
          runs: AgentRunRepository(db),
          messages: messages,
          conversations: conversations,
          model: model,
          gateway: CountingGateway(),
        );
        addTearDown(facade.dispose);
        var textPublications = 0;
        var publishedUtf16Bytes = 0;
        final clock = Stopwatch()..start();
        final subscription = facade.watchTurn(conversation.id).listen((state) {
          final text = state.streamingText;
          if (text?.isNotEmpty ?? false) {
            textPublications++;
            publishedUtf16Bytes += text!.length * 2;
          }
          if (state.active &&
              text == answer &&
              state.reasoningText == reasoning &&
              !progress.isCompleted) {
            progress.complete();
          }
          if (!state.active && text == answer && !terminal.isCompleted) {
            terminal.complete();
          }
        });
        final rssBefore = ProcessInfo.currentRss;
        try {
          final sent = await facade.send(
            RuntimeSendRequest(
              conversationId: conversation.id,
              isNewConversation: true,
              text: 'Synthetic input',
              model: harnessModel,
              identity: db.localDataIdentity,
            ),
          );
          await progress.future.timeout(const Duration(seconds: 10));
          expect(facade.isTurnActive(conversation.id), isTrue);
          releaseModel.complete();
          await terminal.future.timeout(const Duration(seconds: 10));
          await facade.stop(conversation.id);
          expect(
            (await messages.getMessage(sent.assistantMessageId!))?.content,
            answer,
          );
          expect(textPublications, lessThan((characters / chunkSize).ceil()));
          // Numeric publication/RSS measurements are proxies, not allocation or frame timings.
          // ignore: avoid_print
          print(
            jsonEncode({
              'measurement': 'synthetic_large_runtime_stream',
              'characters': characters,
              'chunkSize': chunkSize,
              'textPublications': textPublications,
              'publishedUtf16BytesProxy': publishedUtf16Bytes,
              'elapsedMicros': clock.elapsedMicroseconds,
              'rssBefore': rssBefore,
              'rssAfter': ProcessInfo.currentRss,
            }),
          );
        } finally {
          if (!releaseModel.isCompleted) releaseModel.complete();
          await facade.stop(conversation.id);
          await subscription.cancel();
        }
        expect(
          (await facade.watchTurn(conversation.id).first).streamingText,
          isNull,
        );
      },
    );
  }

  test(
    'idle conversation observations do not retain old answer revisions',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final conversations = ConversationRepositoryImpl(db);
      final messages = MessageRepositoryImpl(db);
      const conversationsToVisit = 100;
      final padding = List.filled(100000, 'x').join();
      String answer(int index) => 'Synthetic answer $index\n$padding';
      final model = ScriptedModel([
        for (var i = 0; i < conversationsToVisit; i++) textReply(answer(i)),
      ]);
      final facade = buildHarnessFacade(
        db: db,
        sessions: DriftSessionStore(db),
        runs: AgentRunRepository(db),
        messages: messages,
        conversations: conversations,
        model: model,
        gateway: CountingGateway(),
      );
      addTearDown(facade.dispose);
      for (var i = 0; i < conversationsToVisit; i++) {
        final conversation = await conversations.createConversation(
          title: 'Synthetic $i',
        );
        final done = Completer<void>();
        final subscription = facade.watchTurn(conversation.id).listen((state) {
          if (!state.active &&
              state.streamingText != null &&
              !done.isCompleted) {
            done.complete();
          }
        });
        final sent = await facade.send(
          RuntimeSendRequest(
            conversationId: conversation.id,
            isNewConversation: true,
            text: 'Synthetic input',
            model: harnessModel,
            identity: db.localDataIdentity,
          ),
        );
        await done.future.timeout(const Duration(seconds: 2));
        await facade.stop(conversation.id);
        await subscription.cancel();
        expect(
          (await facade.watchTurn(conversation.id).first).streamingText,
          isNull,
        );
        expect(
          (await messages.getMessage(sent.assistantMessageId!))?.content,
          answer(i),
        );
      }
    },
  );
}
