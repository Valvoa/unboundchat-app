// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:drift/drift.dart'
    show ApplyInterceptor, QueryExecutor, QueryInterceptor, Value;
import 'package:drift/native.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_messenger.dart';
import 'package:unboundchat/features/hermes/hermes_rich_message.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

const _messageCount = 2000;

void main() {
  test(
    'measures bounded Hermes transcript reads and reprojection on grow',
    () async {
      final reads = _TranscriptReads();
      final db = AppDatabase.forTesting(
        NativeDatabase.memory().interceptWith(reads),
      );
      addTearDown(db.close);
      final repository = DriftHermesMessengerRepository(
        db,
        iconOwnerIsCurrent: () => false,
      );
      final channel = await repository.bindChannel(
        gatewayId: 'paging-fixture',
        localDeviceId: '11111111-1111-4111-8111-111111111111',
        channelId: 'transcript',
        displayName: 'Synthetic transcript',
      );
      await repository.settleIconAssignments();
      await _seed(db, channel.conversationId);

      final transcript = repository.openTranscriptWindow(
        channel.conversationId,
        hermesTranscriptWindowSize,
      );
      final snapshots = StreamIterator(transcript.messages);
      addTearDown(snapshots.cancel);
      var previous = <int, HermesConversationMessage>{};
      final summary = <String>[];
      for (final limit in [200, 400, 600, 800, 1000]) {
        reads.reset();
        if (previous.isNotEmpty) await transcript.grow();
        expect(await snapshots.moveNext(), isTrue);
        final window = snapshots.current;
        final elapsed = reads.afterSelect.elapsed;
        // Each newly projected object decodes its seeded reactions JSON.
        final projected = window
            .where((row) => !identical(previous[row.message.id], row))
            .length;
        expect(
          window.map((row) => row.message.id),
          orderedEquals(
            List.generate(limit, (index) => _messageCount - limit + index + 1),
          ),
        );
        expect(reads.queries, 1, reason: 'LIMIT $limit');
        expect(reads.rows, 200, reason: 'LIMIT $limit');
        expect(projected, 200, reason: 'LIMIT $limit');
        expect(transcript.hasMoreOlder(), isTrue);
        for (final row in window.skip(200)) {
          expect(row, same(previous[row.message.id]));
        }
        expect(window.last.reactions.single.emoji, '✅');
        final step = previous.isEmpty
            ? 'open->$limit'
            : '${previous.length}->$limit';
        summary.add(
          '$step rowsRead=${reads.rows} rowsDecodedProjected=$projected postSelectUs=${elapsed.inMicroseconds}',
        );
        previous = {for (final row in window) row.message.id: row};
      }
      reads.reset();
      await (db.update(db.messages)..where((row) => row.id.equals(1998))).write(
        const MessagesCompanion(content: Value('Edited message')),
      );
      expect(await snapshots.moveNext(), isTrue);
      final edited = snapshots.current.where((row) => row.message.id == 1998);
      expect(edited, hasLength(1));
      expect(edited.single.message.content, 'Edited message');
      expect(snapshots.current.map((row) => row.message.id), previous.keys);
      for (final row in snapshots.current.where(
        (row) => row.message.id != 1998,
      )) {
        expect(row, same(previous[row.message.id]));
      }
      // Other observers could complete after the one that emitted the edit.
      await pumpEventQueue();
      expect(reads.queries, 1);
      expect(reads.rows, 1000);
      summary.add('edit queries=${reads.queries} rowsRead=${reads.rows}');
      debugPrintSynchronously('HERMES_PAGING ${summary.join(' | ')}');
    },
  );

  test(
    'the oldest visible pending message survives an earlier relay echo',
    () async {
      for (final relayOffset in [1, -1]) {
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        final localTime = DateTime.utc(2026, 1, 1, 12);
        final repository = DriftHermesMessengerRepository(
          db,
          now: () => localTime,
          iconOwnerIsCurrent: () => false,
        );
        StreamIterator<List<HermesConversationMessage>>? snapshots;
        try {
          final channel = await _bindQaChannel(repository, 'active');
          await repository.settleIconAssignments();
          const outgoing = 'Synthetic outgoing';
          final queued = await repository.queueText(
            conversationId: channel.conversationId,
            text: outgoing,
          );
          await repository.applyRemoteEventBatch(
            gatewayId: channel.gatewayId,
            nextCursor: 1,
            events: [
              _qaEvent(
                channel.channelId,
                1,
                localTime.add(const Duration(seconds: 2)),
              ),
            ],
          );
          final window = repository.openTranscriptWindow(
            channel.conversationId,
            2,
          );
          final iterator = StreamIterator(window.messages);
          snapshots = iterator;
          final opened = await iterator.moveNext();
          final initial = opened
              ? iterator.current
              : const <HermesConversationMessage>[];
          final relayTime = localTime.add(Duration(seconds: relayOffset));
          final echo = _qaEvent(
            channel.channelId,
            2,
            relayTime,
            clientMessageId: queued.clientMessageId,
            text: outgoing,
          );
          await repository.applyRemoteEventBatch(
            gatewayId: channel.gatewayId,
            nextCursor: echo.sequence,
            events: [echo],
          );
          final refreshed = await iterator.moveNext();
          final live = refreshed
              ? iterator.current
              : const <HermesConversationMessage>[];
          final binding =
              await (db.select(db.hermesMessageBindings)..where(
                    (row) => row.localMessageId.equals(queued.localMessageId),
                  ))
                  .getSingle();
          final pending = await db.select(db.hermesOutboxItems).get();
          final relayTimeSaved =
              binding.relayCreatedAtMs == relayTime.millisecondsSinceEpoch;
          final newest = await repository
              .watchRichConversationMessages(channel.conversationId, limit: 2)
              .first;
          final liveCopies = live
              .where((row) => row.message.id == queued.localMessageId)
              .length;
          debugPrintSynchronously(
            'HERMES_QA echo offsetMs=${relayOffset * 1000} '
            'initialRows=${initial.length} liveRows=${live.length} '
            'liveCopies=$liveCopies newestRows=${newest.length} '
            'relayTimeSaved=$relayTimeSaved pending=${pending.length}',
          );
          expect(initial, hasLength(2));
          expect(initial.first.message.id, queued.localMessageId);
          expect(initial.first.message.status, MessageStatus.sending);
          expect(initial.first.relayBinding, isNull);
          expect(binding.relayCreatedAtMs, relayTime.millisecondsSinceEpoch);
          expect(binding.relayMessageId, echo.relayMessageId);
          expect(pending, isEmpty);
          expect(newest, hasLength(2));
          expect(newest.first.message.id, queued.localMessageId);
          expect(newest.first.message.status, MessageStatus.sent);
          expect(
            live.map((row) => row.message.id),
            orderedEquals(newest.map((row) => row.message.id)),
            reason: 'relay offset $relayOffset seconds',
          );
          expect(live.first.message.status, MessageStatus.sent);
        } finally {
          await snapshots?.cancel();
          await db.close();
        }
      }
    },
  );

  test('foreign writes let transcript paging and edits make progress', () async {
    const burstSize = 3;
    const editedText = 'Synthetic changed content';
    final reads = _TranscriptReads();
    final db = AppDatabase.forTesting(
      NativeDatabase.memory().interceptWith(reads),
    );
    addTearDown(db.close);
    final repository = DriftHermesMessengerRepository(
      db,
      iconOwnerIsCurrent: () => false,
    );
    final target = await _bindQaChannel(repository, 'active');
    final foreign = await _bindQaChannel(repository, 'foreign');
    await repository.settleIconAssignments();
    await _seed(db, target.conversationId);

    final window = repository.openTranscriptWindow(target.conversationId, 2);
    final snapshots = <List<HermesConversationMessage>>[];
    final opened = Completer<void>();
    final subscription = window.messages.listen((rows) {
      snapshots.add(rows);
      if (!opened.isCompleted) opened.complete();
    });
    addTearDown(subscription.cancel);
    await opened.future;
    final initial = snapshots.single;
    final holds = _HeldTranscriptResults(1 + 2 * (burstSize + 1));
    reads.onTranscriptResult = holds.hold;
    final growing = window.grow();
    final checkpoints = <String>[];
    bool sawOlderPage() =>
        snapshots.last.any((row) => row.message.id == _messageCount - 3);
    bool sawEdit() => snapshots.last.any(
      (row) =>
          row.message.id == _messageCount && row.message.content == editedText,
    );
    late final List<int> olderRead;
    late final bool loadingAtStart;
    late final bool pagedDuringBurst;
    late final bool editedDuringBurst;
    try {
      await pumpEventQueue();
      olderRead = holds.pendingRowCounts;
      loadingAtStart = window.loadingOlder();
      await (db.update(db.messages)
            ..where((row) => row.id.equals(_messageCount)))
          .write(const MessagesCompanion(content: Value(editedText)));
      // The edit invalidates the older read and starts a live read. The
      // latter stays held as grow begins its reconciliation read.
      await pumpEventQueue();
      holds.releaseFirst();
      await pumpEventQueue();
      final startRows = holds.pendingRowCounts;
      checkpoints.add('beforeForeignReads=$startRows');
      for (var sequence = 1; sequence <= burstSize; sequence++) {
        final beforeRelease = holds.pendingRowCounts;
        await repository.applyRemoteEventBatch(
          gatewayId: foreign.gatewayId,
          nextCursor: sequence,
          events: [
            _qaEvent(foreign.channelId, sequence, DateTime.utc(2026, 1, 2)),
          ],
        );
        // Drain Drift's update notification before returning the selected rows.
        await pumpEventQueue();
        holds.releaseAll();
        await pumpEventQueue();
        checkpoints.add(
          'write=$sequence released=$beforeRelease '
          'held=${holds.pendingRowCounts} frames=${snapshots.length} '
          'loading=${window.loadingOlder()} '
          'older=${sawOlderPage()} edit=${sawEdit()}',
        );
      }
      pagedDuringBurst = sawOlderPage() && !window.loadingOlder();
      editedDuringBurst = sawEdit();
    } finally {
      reads.onTranscriptResult = null;
      holds.releaseAll();
      await growing;
      await pumpEventQueue();
    }

    final current = snapshots.last;
    final foreignRows = await (db.select(
      db.messages,
    )..where((row) => row.conversationId.equals(foreign.conversationId))).get();
    debugPrintSynchronously(
      'HERMES_QA foreign start=$olderRead loadingAtStart=$loadingAtStart '
      '${checkpoints.join(' | ')} | writes=${foreignRows.length} '
      'recoveredRows=${current.length} recoveredEdit=${sawEdit()} '
      'recoveredLoading=${window.loadingOlder()}',
    );
    expect(initial.map((row) => row.message.id), [
      _messageCount - 1,
      _messageCount,
    ]);
    expect(olderRead, [2]);
    expect(loadingAtStart, isTrue);
    expect(foreign.conversationId, isNot(target.conversationId));
    expect(foreignRows, hasLength(burstSize));
    expect(
      current.every(
        (row) => row.message.conversationId == target.conversationId,
      ),
      isTrue,
    );
    expect(current.map((row) => row.message.id), [
      for (var offset = 3; offset >= 0; offset--) _messageCount - offset,
    ]);
    expect(sawEdit(), isTrue);
    expect(window.loadingOlder(), isFalse);
    expect(window.olderReadFailed(), isFalse);
    expect(
      (pagedDuringBurst, editedDuringBurst),
      (true, true),
      reason: '(older page, visible edit) before the final reads were released',
    );
  });

  for (final movedId in [5, 6]) {
    test('a moved message $movedId keeps the intervening history', () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final repository = DriftHermesMessengerRepository(
        db,
        iconOwnerIsCurrent: () => false,
      );
      final channel = await _bindQaChannel(repository, 'active');
      await repository.settleIconAssignments();
      await _seed(db, channel.conversationId, count: 7);
      final window = repository.openTranscriptWindow(channel.conversationId, 3);
      final snapshots = StreamIterator(window.messages);
      addTearDown(snapshots.cancel);
      Future<void> expectIds(List<int> ids) async {
        expect(await snapshots.moveNext(), isTrue);
        expect(snapshots.current.map((row) => row.message.id), ids);
      }

      await expectIds([5, 6, 7]);
      final earlier = DateTime.utc(2026, 1, 1, 0, 3, 30);
      await (db.update(
        db.hermesMessageBindings,
      )..where((row) => row.localMessageId.equals(movedId))).write(
        HermesMessageBindingsCompanion(
          relayCreatedAtMs: Value(earlier.millisecondsSinceEpoch),
        ),
      );
      final widened = [movedId, 4, if (movedId == 5) 6 else 5, 7];
      await expectIds(widened);
      await window.grow();
      await expectIds([1, 2, 3, ...widened]);
      // An exact-size last page needs one more grow to reach open history.
      await window.grow();
      await expectIds([1, 2, 3, ...widened]);
      expect(window.hasMoreOlder(), isFalse);

      final start = DateTime.utc(2026, 1, 1);
      await (db.update(
        db.hermesMessageBindings,
      )..where((row) => row.localMessageId.equals(7))).write(
        HermesMessageBindingsCompanion(
          relayCreatedAtMs: Value(start.millisecondsSinceEpoch),
        ),
      );
      await expectIds([7, 1, 2, 3, ...widened.take(3)]);
      expect(window.hasMoreOlder(), isFalse);
    });
  }

  test('live edits can overtake paging without a late narrow frame', () async {
    final reads = _TranscriptReads();
    final db = AppDatabase.forTesting(
      NativeDatabase.memory().interceptWith(reads),
    );
    addTearDown(db.close);
    final repository = DriftHermesMessengerRepository(
      db,
      iconOwnerIsCurrent: () => false,
    );
    final channel = await _bindQaChannel(repository, 'active');
    await repository.settleIconAssignments();
    await _seed(db, channel.conversationId, count: 6);
    final window = repository.openTranscriptWindow(channel.conversationId, 2);
    final frames = <List<HermesConversationMessage>>[];
    final subscription = window.messages.listen(frames.add);
    addTearDown(subscription.cancel);
    await pumpEventQueue();
    expect(frames.single.map((row) => row.message.id), [5, 6]);

    final holds = _HeldTranscriptResults(2);
    reads.onTranscriptResult = holds.hold;
    final growing = window.grow();
    Future<void> edit(String content) =>
        (db.update(db.messages)..where((row) => row.id.equals(6))).write(
          MessagesCompanion(content: Value(content)),
        );
    try {
      await pumpEventQueue();
      expect(holds.pendingRowCounts, [2]);
      reads.onTranscriptResult = null;
      await edit('Live while paging');
      await pumpEventQueue();
      expect(window.loadingOlder(), isTrue);
      expect(frames.last.last.message.content, 'Live while paging');

      reads.onTranscriptResult = holds.hold;
      await edit('Narrow read');
      await pumpEventQueue();
      expect(holds.pendingRowCounts, [2, 2]);
      await edit('Expanded read');
      await pumpEventQueue();
      holds.releaseFirst();
      await growing;
      await pumpEventQueue();
      expect(frames.last.map((row) => row.message.id), [3, 4, 5, 6]);
      expect(frames.last.last.message.content, 'Expanded read');
      final frameCount = frames.length;
      holds.releaseAll();
      await pumpEventQueue();
      expect(frames, hasLength(frameCount));
    } finally {
      holds.releaseAll();
      await growing;
    }
  });

  test('grow failure reaches the subscriber once and can be retried', () async {
    final reads = _TranscriptReads();
    final db = AppDatabase.forTesting(
      NativeDatabase.memory().interceptWith(reads),
    );
    addTearDown(db.close);
    final repository = DriftHermesMessengerRepository(
      db,
      iconOwnerIsCurrent: () => false,
    );
    final channel = await _bindQaChannel(repository, 'active');
    await repository.settleIconAssignments();
    await _seed(db, channel.conversationId, count: 5);
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final window = repository.openTranscriptWindow(channel.conversationId, 2);
    final frames = <List<HermesConversationMessage>>[];
    final errors = <(Object, StackTrace)>[];
    final subscription = window.messages.listen(
      frames.add,
      onError: (Object error, StackTrace stack) => errors.add((error, stack)),
    );
    addTearDown(subscription.cancel);
    await pumpEventQueue();
    final initial = frames.single;
    expect(initial.map((row) => row.message.id), [4, 5]);

    final failure = StateError('Synthetic SELECT failure');
    final origin = StackTrace.current;
    reads.onTranscriptResult = (_) async {
      reads.onTranscriptResult = null;
      Error.throwWithStackTrace(failure, origin);
    };
    await window.grow();
    await pumpEventQueue();
    expect(errors, hasLength(1));
    expect(errors.single.$1, same(failure));
    expect(errors.single.$2.toString(), origin.toString());
    expect(frames, [same(initial)]);
    expect(window.loadingOlder(), isFalse);
    expect(window.hasMoreOlder(), isTrue);
    expect(window.olderReadFailed(), isTrue);
    Iterable<String> transcriptFailures() => logs.where(
      (log) => log.contains('event=chat.hermes_transcript.failed'),
    );
    expect(transcriptFailures(), isEmpty);

    await window.grow();
    await pumpEventQueue();
    expect(frames.last.map((row) => row.message.id), [2, 3, 4, 5]);
    expect(window.olderReadFailed(), isFalse);
    expect(window.loadingOlder(), isFalse);
    expect(errors, hasLength(1));

    reads.onTranscriptResult = (_) async {
      reads.onTranscriptResult = null;
      Error.throwWithStackTrace(failure, origin);
    };
    window.refresh();
    await pumpEventQueue();
    expect(errors, hasLength(2));
    expect(errors.last.$1, same(failure));
    expect(
      transcriptFailures().single,
      contains('errorCode=async_read_failed'),
    );
    final recoveredFrom = frames.length;
    window.refresh();
    await pumpEventQueue();
    expect(frames, hasLength(recoveredFrom + 1));
    expect(frames.last.map((row) => row.message.id), [2, 3, 4, 5]);
    expect(errors, hasLength(2));
  });
}

Future<void> _seed(
  AppDatabase db,
  int conversationId, {
  int count = _messageCount,
}) async {
  final channel = await (db.select(
    db.hermesChannelBindings,
  )..where((row) => row.conversationId.equals(conversationId))).getSingle();
  final start = DateTime.utc(2026, 1, 1);
  const finding =
      '- Check the first result and confirm it with another source.\n';
  await db.batch((batch) {
    for (var id = 1; id <= count; id++) {
      final user = id % 4 == 1;
      final content = switch (id % 4) {
        1 => 'Can you summarize example $id?',
        2 => 'Here are the factors to check for example $id. ' * 6,
        3 => '## Findings for example $id\n\n${finding * 40}',
        _ => 'Done. The sample is ready.',
      };
      batch.insert(
        db.messages,
        MessagesCompanion.insert(
          id: Value(id),
          conversationId: conversationId,
          role: user ? MessageRole.user : MessageRole.assistant,
          content: content,
          status: MessageStatus.sent,
          createdAt: Value(start.add(Duration(minutes: id))),
        ),
      );
      batch.insert(
        db.hermesMessageBindings,
        HermesMessageBindingsCompanion.insert(
          id: Value(id),
          channelBindingId: channel.id,
          localMessageId: id,
          author: user
              ? HermesMessageAuthor.user
              : HermesMessageAuthor.assistant,
          direction: user
              ? HermesMessageDirection.outbound
              : HermesMessageDirection.inbound,
          relayMessageId: Value('fixture-$id'),
          sequence: Value(id),
        ),
      );
      batch.insert(
        db.hermesMessageRichStates,
        HermesMessageRichStatesCompanion.insert(
          messageBindingId: Value(id),
          textFormat: const Value(HermesTextFormat.markdown),
          updatedAt: Value(start),
          replyToRelayMessageId: Value(
            id % 5 == 0 ? 'fixture-${id - 1}' : null,
          ),
          reactionsJson: Value(
            id % 10 == 0 ? '[{"actor":"hermes","emoji":"✅"}]' : '[]',
          ),
        ),
      );
    }
  });
}

final class _TranscriptReads extends QueryInterceptor {
  int queries = 0;
  int rows = 0;
  final afterSelect = Stopwatch();
  Future<void> Function(int)? onTranscriptResult;

  void reset() {
    queries = rows = 0;
    afterSelect
      ..stop()
      ..reset();
  }

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    final result = await executor.runSelect(statement, args);
    if (statement.contains('hermes_reply_target_bindings')) {
      queries++;
      rows += result.length;
      // This interval includes Drift row mapping and stream delivery.
      afterSelect.start();
      final onResult = onTranscriptResult;
      if (onResult != null) await onResult(result.length);
    }
    return result;
  }
}

Future<HermesConversationBinding> _bindQaChannel(
  DriftHermesMessengerRepository repository,
  String channelId,
) => repository.bindChannel(
  gatewayId: 'refresh-fixture',
  localDeviceId: '11111111-1111-4111-8111-111111111111',
  channelId: channelId,
  displayName: 'Synthetic $channelId transcript',
);

HermesRemoteEvent _qaEvent(
  String channelId,
  int sequence,
  DateTime createdAt, {
  String? clientMessageId,
  String text = 'Synthetic incoming',
}) => HermesRemoteEvent(
  kind: HermesRemoteEventKind.message,
  channelId: channelId,
  eventId: 'qa-event-$sequence',
  relayMessageId: 'qa-relay-$sequence',
  sequence: sequence,
  direction: clientMessageId == null
      ? HermesMessageDirection.inbound
      : HermesMessageDirection.outbound,
  text: text,
  createdAt: createdAt,
  clientMessageId: clientMessageId,
);

final class _HeldTranscriptResults {
  _HeldTranscriptResults(this._remaining);

  int _remaining;
  final _pending = <(int, Completer<void>)>[];

  List<int> get pendingRowCounts => [for (final (rows, _) in _pending) rows];

  Future<void> hold(int rows) async {
    if (_remaining == 0) return;
    _remaining--;
    final gate = Completer<void>();
    _pending.add((rows, gate));
    await gate.future;
  }

  void releaseFirst() {
    if (_pending.isNotEmpty) _pending.removeAt(0).$2.complete();
  }

  void releaseAll() {
    for (final (_, gate) in _pending) {
      gate.complete();
    }
    _pending.clear();
  }
}
