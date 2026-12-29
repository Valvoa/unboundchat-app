// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:drift/extensions/json1.dart';
import 'package:flutter/foundation.dart' show listEquals;

import '../../../../core/database/database.dart';
import '../../../../core/errors/exceptions.dart';
import '../../../../core/performance/ui_work_context.dart';
import '../../../../services/logging/log_events.dart';
import '../../../chat/data/conversation_store_watch.dart';
import '../../hermes_messenger.dart';
import '../../hermes_rich_message.dart';
import '../hermes_store_context.dart';
import 'hermes_store_projections.dart';

typedef _TranscriptKey = ({int time, int? sequence, int id});
typedef _TranscriptRange = (List<TypedResult>, _TranscriptKey?);
typedef _TranscriptReads = ({
  TableUpdateQuery updates,
  Future<List<TypedResult>> Function(_TranscriptKey?, int?) read,
  Future<_TranscriptRange> Function(
    _TranscriptKey?,
    List<HermesConversationMessage>,
  )
  readRange,
  _TranscriptKey Function(TypedResult) key,
  List<HermesConversationMessage> Function(List<TypedResult>, bool) project,
});

// A null boundary includes the beginning of history.
_TranscriptKey? _earlierBoundary(_TranscriptKey? a, _TranscriptKey? b) {
  if (a == null || b == null) return null;
  if (a.time != b.time) return a.time < b.time ? a : b;
  if (a.sequence == b.sequence) return a.id < b.id ? a : b;
  return b.sequence == null || (a.sequence != null && a.sequence! < b.sequence!)
      ? a
      : b;
}

/// Joined rich transcript projection with stream-local row reuse.
final class HermesRichMessageProjectionStore {
  HermesRichMessageProjectionStore(this._context);

  final HermesStoreContext _context;
  AppDatabase get _db => _context.db;
  Future<Conversation> Function(int, {bool allowDeleted})
  get _requireHermesConversation => _context.requireHermesConversation;

  HermesTranscriptWindow openTranscriptWindow(int conversationId, int size) =>
      _LiveTranscriptWindow(_db, _transcriptReads(conversationId), size).window;

  Stream<List<HermesConversationMessage>> watchRichConversationMessages(
    int conversationId, {
    int? limit,
  }) {
    final reads = _transcriptReads(conversationId);
    return watchConversationStore(
      _db,
      reads.updates,
      () => reads.read(null, limit),
      equivalent: sameJoinedRows,
      failureEvent: LogEvents.chatHermesTranscriptFailed,
      failureCode: AppErrorCode.asyncReadFailed,
      workKind: UiWorkKind.transcriptQuery,
    ).map((rows) => reads.project(rows, false));
  }

  // `limit` is applied to the join, not to a subquery of message ids, because
  // every join leg is at most 1:1 per message and therefore cannot fan a
  // message out into several result rows:
  //   - `hermes_message_bindings` has a UNIQUE index on `local_message_id`
  //     (`hermes_local_message_unique`), so one message has one binding;
  //   - `hermes_channel_bindings` and the reply target's `messages` are
  //     joined on their primary keys;
  //   - `hermes_message_rich_states` and `hermes_message_prompt_states` have
  //     `message_binding_id` as their primary key;
  //   - the aliased reply-target binding is matched on
  //     `(channel_binding_id, relay_message_id)`, which carries the UNIQUE
  //     index `hermes_channel_relay_message_unique`.
  // One result row per message means `LIMIT n` returns exactly n messages.
  _TranscriptReads _transcriptReads(int conversationId) {
    final messages = _db.messages;
    final bindings = _db.hermesMessageBindings;
    final channels = _db.hermesChannelBindings;
    final richStates = _db.hermesMessageRichStates;
    final promptStates = _db.hermesMessagePromptStates;
    final targetBindings = _db.alias(
      _db.hermesMessageBindings,
      'hermes_reply_target_bindings',
    );
    final targetMessages = _db.alias(
      _db.messages,
      'hermes_reply_target_messages',
    );
    final order = hermesTranscriptOrder(
      messages,
      bindings,
      mode: OrderingMode.asc,
    );
    final descending = [
      for (final term in order) OrderingTerm.desc(term.expression),
    ];
    final orderMs = order.first.expression.dartCast<int>();
    Expression<bool> atOrAfter(_TranscriptKey key) {
      final byId = messages.id.isBiggerOrEqualValue(key.id);
      final sequence = key.sequence;
      final bySequence = sequence == null
          ? bindings.sequence.isNull() & byId
          : bindings.sequence.isNull() |
                bindings.sequence.isBiggerThanValue(sequence) |
                (bindings.sequence.equals(sequence) & byId);
      return orderMs.isBiggerThanValue(key.time) |
          (orderMs.equals(key.time) & bySequence);
    }

    JoinedSelectStatement<HasResultSet, dynamic> joinedTranscript(int? limit) =>
        _db.select(messages).join([
            innerJoin(bindings, bindings.localMessageId.equalsExp(messages.id)),
            innerJoin(
              channels,
              channels.id.equalsExp(bindings.channelBindingId),
              useColumns: false,
            ),
            leftOuterJoin(
              richStates,
              richStates.messageBindingId.equalsExp(bindings.id),
            ),
            leftOuterJoin(
              promptStates,
              promptStates.messageBindingId.equalsExp(bindings.id),
            ),
            leftOuterJoin(
              targetBindings,
              targetBindings.channelBindingId.equalsExp(
                    bindings.channelBindingId,
                  ) &
                  targetBindings.relayMessageId.equalsExp(
                    richStates.replyToRelayMessageId,
                  ),
            ),
            leftOuterJoin(
              targetMessages,
              targetMessages.id.equalsExp(targetBindings.localMessageId),
            ),
          ])
          ..addColumns([orderMs])
          ..where(
            messages.conversationId.equals(conversationId) &
                messages.isDeleted.equals(false) &
                channels.conversationId.equals(conversationId),
          )
          // A bounded window is the newest `limit` messages, so it has to be
          // selected from the newest end and flipped back to oldest-first in
          // Dart. The DESC branch is the exact mirror of the ASC one — every
          // key inverted, in the same order.
          ..orderBy(limit == null ? order : descending);

    Future<List<TypedResult>> read(_TranscriptKey? key, int? limit) async {
      await _requireHermesConversation(conversationId);
      final query = joinedTranscript(limit);
      if (key != null) {
        final range = atOrAfter(key);
        query.where(limit == null ? range : range.not());
      }
      if (limit == null) return query.get();
      query.limit(limit);
      return (await query.get()).reversed.toList();
    }

    _TranscriptKey key(TypedResult row) => (
      time: row.read(orderMs)!,
      sequence: row.readTable(bindings).sequence,
      id: row.readTable(messages).id,
    );

    Future<_TranscriptRange> readRange(
      _TranscriptKey? before,
      List<HermesConversationMessage> visible,
    ) async {
      final rows = await read(before, null);
      if (before == null) return (rows, null);
      final returned = {for (final row in rows) row.readTable(messages).id};
      if (visible.every((row) => returned.contains(row.message.id))) {
        return (rows, before);
      }

      // Re-read against one snapshot if a visible row may have crossed the
      // boundary. Deleted rows cannot extend it. Bind the IDs as one value
      // so a long window does not hit SQLite's parameter limit.
      return _db.transaction(() async {
        final ids = Variable(
          jsonEncode([for (final row in visible) row.message.id]),
        ).jsonEach(_db);
        final visibleIds = _db.selectOnly(ids)..addColumns([ids.atom]);
        final moved =
            await (joinedTranscript(null)
                  ..where(
                    atOrAfter(before).not() & messages.id.isInQuery(visibleIds),
                  )
                  ..limit(1))
                .getSingleOrNull();
        final boundary = moved == null ? before : key(moved);
        return (await read(boundary, null), boundary);
      });
    }

    // Reuse domain rows before decoding JSON. A page emission often edits one
    // row; recreating its neighbours also remounts their rich text renderers.
    var previous = <int, (TypedResult, HermesConversationMessage)>{};

    List<HermesConversationMessage> project(
      List<TypedResult> rows,
      bool prepend,
    ) {
      final next = <int, (TypedResult, HermesConversationMessage)>{};
      final result = List<HermesConversationMessage>.unmodifiable(
        rows.map((row) {
          final message = row.readTable(messages);
          final old = previous[message.id];
          if (old != null && sameJoinedRows([old.$1], [row])) {
            next[message.id] = (row, old.$2);
            return old.$2;
          }
          final binding = row.readTable(bindings);
          final rich = row.readTableOrNull(richStates);
          final prompt = row.readTableOrNull(promptStates);
          final replyId = rich?.replyToRelayMessageId;
          final rawTarget = row.readTableOrNull(targetMessages);
          final target =
              rawTarget != null &&
                  !rawTarget.isDeleted &&
                  rawTarget.conversationId == conversationId
              ? rawTarget
              : null;
          final projected = HermesConversationMessage(
            message: message,
            textFormat: rich?.textFormat ?? HermesTextFormat.plain,
            reply: replyId == null
                ? null
                : HermesReplyReference(
                    relayMessageId: replyId,
                    targetMessage: target,
                  ),
            reactions: _decodeHermesReactions(rich?.reactionsJson),
            relayBinding: binding.relayMessageId == null
                ? null
                : HermesRelayMessageBinding(
                    relayMessageId: binding.relayMessageId!,
                  ),
            prompt: prompt == null ? null : promptFromRow(prompt),
          );
          next[message.id] = (row, projected);
          return projected;
        }),
      );
      if (prepend) {
        previous.addAll(next);
        return result;
      }
      previous = next;
      return result;
    }

    return (
      updates: TableUpdateQuery.onAllTables([
        messages,
        bindings,
        channels,
        richStates,
        promptStates,
      ]),
      read: read,
      readRange: readRange,
      key: key,
      project: project,
    );
  }

  List<HermesReaction> _decodeHermesReactions(String? encoded) {
    if (encoded == null) return const [];
    try {
      final value = jsonDecode(encoded);
      if (value is! List) throw const FormatException();
      final reactions = <HermesReaction>[];
      for (final item in value) {
        if (item is! Map ||
            item.length != 2 ||
            item['actor'] != 'hermes' ||
            item['emoji'] is! String) {
          throw const FormatException();
        }
        reactions.add(
          HermesReaction(
            actor: HermesReactionActor.hermes,
            emoji: item['emoji'] as String,
          ),
        );
      }
      validateHermesReactionSnapshot(reactions);
      return List.unmodifiable(reactions);
    } on Object {
      throw const HermesMessengerException(
        HermesMessengerFailure.inconsistentRemoteEvent,
      );
    }
  }
}

final class _LiveTranscriptWindow {
  _LiveTranscriptWindow(this._db, this._reads, this._size) : assert(_size > 0);

  final AppDatabase _db;
  final _TranscriptReads _reads;
  final int _size;
  late final _stream = StreamController<List<HermesConversationMessage>>(
    onListen: _observe,
    onCancel: () {
      _closed = true;
      return _observer?.cancel();
    },
  );
  StreamSubscription<void>? _observer;
  _TranscriptKey? _before;
  List<HermesConversationMessage>? _messages;
  int _generation = 0;
  int _applied = -1;
  int _observerRevision = 0;
  Completer<void>? _expansion;
  bool _failed = false;
  bool _loadingOlder = false;
  bool _olderReadFailed = false;
  bool _closed = false;

  HermesTranscriptWindow get window => (
    messages: _stream.stream,
    hasMoreOlder: () => _before != null,
    loadingOlder: () => _loadingOlder,
    olderReadFailed: () => _olderReadFailed,
    grow: grow,
    refresh: refresh,
  );

  void _observe() {
    final revision = _observerRevision;
    _observer ??=
        watchConversationStore(
          _db,
          _reads.updates,
          () => _refresh(revision),
          onInvalidate: () => _generation++,
          failureEvent: LogEvents.chatHermesTranscriptFailed,
          failureCode: AppErrorCode.asyncReadFailed,
          workKind: UiWorkKind.transcriptQuery,
        ).listen(
          null,
          onError: _stream.addError,
          onDone: () {
            _closed = true;
            _observer = null;
            unawaited(_stream.close());
          },
        );
  }

  void refresh() {
    if (_closed || !_stream.hasListener) return;
    _generation++;
    _observerRevision++;
    unawaited(_observer?.cancel());
    _observer = null;
    _observe();
  }

  Future<List<TypedResult>> _read(_TranscriptKey? key, int? limit) =>
      UiWorkContext.measureAsync(
        UiWorkKind.transcriptQuery,
        () => _reads.read(key, limit),
      );

  Future<_TranscriptRange> _open() async {
    final rows = await _reads.read(null, _size);
    return (rows, rows.length == _size ? _reads.key(rows.first) : null);
  }

  Future<void> _refresh(int revision) async {
    bool active() => !_closed && revision == _observerRevision;
    while (active()) {
      final expansion = _expansion;
      if (expansion != null) {
        await expansion.future;
        continue;
      }
      final generation = _generation;
      if (_applied == generation) return;
      final before = _before;
      final visible = _messages;
      bool rangeChanged() =>
          _expansion != null || before != _before || visible != _messages;
      try {
        final (rows, boundary) = await (visible == null
            ? _open()
            : _reads.readRange(before, visible));
        if (!active()) return;
        if (rangeChanged()) continue;
        final next = _reads.project(rows, false);
        _before = boundary;
        if (_failed || !listEquals(next, visible)) _publish(next);
        _applied = generation;
        return;
      } catch (_) {
        if (!active()) return;
        if (rangeChanged()) continue;
        _failed = true;
        _applied = generation;
        rethrow;
      }
    }
  }

  Future<void> grow() async {
    final before = _before;
    if (_closed || _loadingOlder || before == null) return;
    _loadingOlder = true;
    _observe();
    try {
      final started = _generation;
      final older = await _read(before, _size);
      if (_closed) return;
      var boundary = older.length == _size ? _reads.key(older.first) : null;
      final olderIds = {for (final row in older) _reads.key(row).id};
      final reconcile =
          started != _generation ||
          _applied != _generation ||
          before != _before ||
          _failed ||
          _messages!.any((row) => olderIds.contains(row.message.id));
      final generation = _generation;
      var rows = older;
      if (reconcile) {
        // Live reads can publish during the older-page SELECT. Once a widened
        // read starts, it owns publication until it succeeds or fails. Dirty
        // notifications still schedule a follow-up through the observer.
        _expansion = Completer<void>();
        (rows, boundary) = await UiWorkContext.measureAsync(
          UiWorkKind.transcriptQuery,
          () =>
              _reads.readRange(_earlierBoundary(boundary, _before), _messages!),
        );
        if (_closed) return;
      }
      final projected = _reads.project(rows, !reconcile);
      _applied = generation;
      _before = boundary;
      _olderReadFailed = false;
      _publish(
        reconcile
            ? projected
            : List.unmodifiable([...projected, ..._messages!]),
      );
      // log-hygiene: ignore The chat transcript listener logs the original error and stack.
    } catch (error, stack) {
      _olderReadFailed = true;
      if (!_closed) _stream.addError(error, stack);
    } finally {
      _loadingOlder = false;
      _expansion?.complete();
      _expansion = null;
    }
  }

  void _publish(List<HermesConversationMessage> next) {
    _failed = false;
    _messages = next;
    _stream.add(next);
  }
}

void validateHermesReactionSnapshot(List<HermesReaction> reactions) {
  if (reactions.length > hermesMaximumReactionPairs) {
    throw const HermesMessengerException(
      HermesMessengerFailure.inconsistentRemoteEvent,
    );
  }
  String? previous;
  for (final reaction in reactions) {
    final emoji = reaction.emoji;
    if (reaction.actor != HermesReactionActor.hermes ||
        emoji.isEmpty ||
        emoji.runes.length > hermesMaximumReactionEmojiCharacters ||
        utf8.encode(emoji).length > hermesMaximumReactionEmojiBytes ||
        (previous != null && previous.compareTo(emoji) >= 0)) {
      throw const HermesMessengerException(
        HermesMessengerFailure.inconsistentRemoteEvent,
      );
    }
    previous = emoji;
  }
}
