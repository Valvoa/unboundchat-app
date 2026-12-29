// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/conversation_preferences_store.dart';
import 'package:unboundchat/core/database/conversation_read_cursor_store.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/data/providers/conversation_unread_reader_provider.dart';
import 'package:unboundchat/features/chat/domain/conversation_read_boundary.dart';
import 'package:unboundchat/features/chat/domain/conversation_unread.dart';
import 'package:unboundchat/features/chat/domain/hermes_home_notice.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_messenger.dart';
import 'package:unboundchat/features/hermes/hermes_rich_message.dart';

import '../../../helpers/test_data_builders.dart';
import '../../../helpers/test_database.dart';

DateTime _at(int minute, int second, [int millisecond = 0]) =>
    DateTime.utc(2026, 12, 15, 12, minute, second, millisecond);

/// One device: a real in-memory database, a Hermes repository on an injected
/// clock, and the screen's read-mark rule.
final class _Device {
  _Device() : db = createTestDatabase() {
    hermes = DriftHermesMessengerRepository(
      db,
      now: () => clock,
      clientMessageIdGenerator: () => 'client-${++_clientIds}',
    );
    container = ProviderContainer(
      overrides: [databaseProvider.overrideWithValue(db)],
    );
  }

  final AppDatabase db;
  late final DriftHermesMessengerRepository hermes;
  late final ProviderContainer container;
  late int conversationId;
  DateTime clock = _at(0, 0);
  var _clientIds = 0;
  var _sequence = 0;

  Future<void> bind() async {
    conversationId = (await hermes.bindChannel(
      gatewayId: 'gateway',
      localDeviceId: 'device',
      channelId: 'channel',
      displayName: 'Hermes',
    )).conversationId;
  }

  Future<void> deliver(
    String relayMessageId,
    String text,
    DateTime createdAt, {
    bool edit = false,
    HermesMessageDirection direction = HermesMessageDirection.inbound,
    String? clientMessageId,
    HermesRichEventMetadata? metadata,
  }) {
    final sequence = ++_sequence;
    return hermes.applyRemoteEventBatch(
      gatewayId: 'gateway',
      nextCursor: sequence,
      events: [
        HermesRemoteEvent(
          kind: edit
              ? HermesRemoteEventKind.edit
              : HermesRemoteEventKind.message,
          channelId: 'channel',
          eventId: 'event-$sequence',
          relayMessageId: relayMessageId,
          clientMessageId: clientMessageId,
          sequence: sequence,
          direction: direction,
          text: text,
          createdAt: createdAt,
          metadata: metadata,
        ),
      ],
    );
  }

  /// A prompt from this device at [deviceTime], the send repaint's mark,
  /// and the relay echo at [echoAt] unless null.
  Future<void> ask(DateTime deviceTime, {DateTime? echoAt}) async {
    clock = deviceTime;
    final client = (await hermes.queueText(
      conversationId: conversationId,
      text: 'Question',
    )).clientMessageId;
    await mark();
    if (echoAt == null) return;
    await deliver(
      client,
      'Question',
      echoAt,
      direction: HermesMessageDirection.outbound,
      clientMessageId: client,
    );
  }

  Future<List<Message>> rows() async => [
    for (final entry
        in await hermes.watchRichConversationMessages(conversationId).first)
      entry.message,
  ];

  /// What the open Hermes screen writes after a repaint: rich rows, the
  /// newest `createdAt` clamped to `updatedAt`, then [hermesReadMark].
  Future<void> mark() async {
    final messages = await rows();
    final conversation = await (db.select(
      db.conversations,
    )..where((c) => c.id.equals(conversationId))).getSingle();
    DateTime? newest;
    for (final message in messages.where((m) => !m.isDeleted)) {
      if (newest == null || message.createdAt.isAfter(newest)) {
        newest = message.createdAt;
      }
    }
    final through = newest != null && newest.isAfter(conversation.updatedAt)
        ? conversation.updatedAt
        : newest;
    final readMark = hermesReadMark(messages, through);
    if (readMark.through case final DateTime at) {
      await hermes.markReadExact(conversationId, readMark.boundary, at);
    }
  }

  Future<bool> unread() async =>
      (await container
              .read(conversationUnreadReaderProvider)
              .watchUnseenHermesConversationIds()
              .first)
          .contains(conversationId);

  Future<ConversationReadCursor?> cursor() => (db.select(
    db.conversationReadCursors,
  )..where((r) => r.conversationId.equals(conversationId))).getSingleOrNull();

  /// The read state every failure message carries (seconds are Unix).
  Future<String> state() async {
    final conversation = await (db.select(
      db.conversations,
    )..where((c) => c.id.equals(conversationId))).getSingle();
    final row = await cursor();
    return 'last_read_at=${conversation.lastReadAt?.toUtc()} '
        'cursor id=${row?.messageId} second=${row?.messageCreatedAt} '
        'identity=${row?.messageIdentity} '
        'pending=${row?.pendingMessageId}/${row?.pendingIdentity} '
        'read_cursor_json=${row?.seenIdentitiesJson}';
  }

  Future<void> expectUnread(bool expected, String step) async {
    expect(
      await unread(),
      expected,
      reason:
          '$step: ${expected ? 'unread' : 'read'} expected; '
          '${await state()}',
    );
  }

  Future<void> dispose() async {
    container.dispose();
    await db.close();
  }
}

/// A row [second]s after 12:05:00.
Message _row(
  int id,
  MessageRole role,
  int second, {
  String content = 'text',
  bool? eligible,
  MessageStatus status = MessageStatus.sent,
  bool deleted = false,
}) => buildTestMessage(
  id: id,
  role: role,
  createdAt: _at(5, 0).add(Duration(seconds: second)),
  content: content,
  status: status,
).copyWith(hermesUnreadEligible: Value(eligible), isDeleted: deleted);

Message _user(int id, int second, {MessageStatus? status, bool? eligible}) =>
    _row(
      id,
      MessageRole.user,
      second,
      eligible: eligible,
      status: status ?? MessageStatus.sent,
    );

Message _bot(int id, int second, {bool? eligible, MessageStatus? status}) =>
    _row(
      id,
      MessageRole.assistant,
      second,
      eligible: eligible,
      status: status ?? MessageStatus.sent,
    );

Message _draftRow(int id, int second) => _row(
  id,
  MessageRole.assistant,
  second,
  content: '💬 Thinking',
  eligible: false,
);

void main() {
  late _Device device;

  setUp(() async {
    device = _Device();
    await device.bind();
    // An earlier, read exchange: the row before every prompt below.
    await device.deliver('earlier', 'Earlier answer', _at(0, 0));
    await device.mark();
    await device.expectUnread(false, 'baseline');
  });
  tearDown(() => device.dispose());

  test(
    'U1 a draft in the prompt second becomes unread when answered',
    () async {
      await device.ask(_at(5, 0, 200), echoAt: _at(5, 0, 400));
      await device.deliver('answer', '💬 Thinking', _at(5, 0, 700));
      await device.mark();
      await device.expectUnread(false, 'draft painted');
      await device.deliver('answer', 'Final answer', _at(5, 9), edit: true);
      await device.expectUnread(true, 'after the edit');
    },
  );

  test('U2 a draft a second later becomes unread when answered', () async {
    await device.ask(_at(5, 0, 200), echoAt: _at(5, 0, 400));
    await device.deliver('answer', '💬 Thinking', _at(5, 2));
    await device.mark();
    await device.expectUnread(false, 'draft painted');
    await device.deliver('answer', 'Final answer', _at(5, 9), edit: true);
    await device.expectUnread(true, 'after the edit');
  });

  test(
    'U3 a draft marked while the prompt is still sending becomes unread',
    () async {
      await device.ask(_at(5, 0, 200));
      await device.deliver('answer', '💬 Thinking', _at(5, 2));
      await device.mark();
      await device.expectUnread(false, 'draft painted');
      await device.deliver('answer', 'Final answer', _at(5, 9), edit: true);
      await device.expectUnread(true, 'after the edit');
    },
  );

  test('U4 an answer edited in before the next mark is read there', () async {
    await device.ask(_at(5, 0, 200), echoAt: _at(5, 0, 400));
    await device.deliver('answer', '💬 Thinking', _at(5, 2));
    await device.mark();
    await device.deliver('answer', 'Final answer', _at(5, 9), edit: true);
    await device.mark();
    await device.expectUnread(false, 'answer painted');
    final cursor = await device.db
        .select(device.db.conversationReadCursors)
        .getSingle();
    expect(cursor.messageIdentity, 'answer', reason: await device.state());
  });

  test('U5 an answer already read never lights again', () async {
    await device.ask(_at(5, 0, 200), echoAt: _at(5, 0, 400));
    await device.deliver('answer', 'Here it is', _at(5, 2));
    await device.mark();
    await device.expectUnread(false, 'answer read');
    final steps = <(String, String, HermesRichEventMetadata?)>[
      ('edit', 'Here it is, revised', null),
      (
        'reaction',
        'Here it is, revised',
        const HermesRichEventMetadata(
          version: 2,
          textFormat: HermesTextFormat.plain,
          reactions: HermesMetadataField.present([
            HermesReaction(actor: HermesReactionActor.hermes, emoji: '♥'),
          ]),
        ),
      ),
      ('progress', '💬 Working', null),
      ('text again', 'Here it is, final', null),
    ];
    for (final (index, (step, text, metadata)) in steps.indexed) {
      await device.deliver(
        'answer',
        text,
        _at(5, 10 + index),
        edit: true,
        metadata: metadata,
      );
      await device.expectUnread(false, '$step before a mark');
      await device.mark();
      await device.expectUnread(false, '$step after a mark');
    }
  });

  test(
    'U6 a trailing lifecycle ack after an answer leaves no pending row',
    () async {
      await device.ask(_at(5, 0, 200), echoAt: _at(5, 0, 400));
      await device.deliver('answer', 'Here it is', _at(5, 2));
      await device.deliver('ack', '❌ Cancelled', _at(5, 3));
      final messages = await device.rows();
      final through = _at(5, 3);
      final readMark = hermesReadMark(messages, through);
      expect(readMark.boundary.pendingMessageId, isNull);
      expect(readMark.through, through);
      expect(readMark.boundary, readBoundaryFor(messages));
    },
  );

  test(
    'U7 a cursor taken on the draft by another device leaves the answer unread',
    () async {
      final other = _Device();
      addTearDown(other.dispose);
      await other.bind();
      // A already holds the earlier answer from setUp.
      await other.deliver('earlier', 'Earlier answer', _at(0, 0));
      for (final peer in [device, other]) {
        await peer.deliver('prior', 'Prior answer', _at(4, 0));
        await peer.deliver(
          'prompt',
          'Question',
          _at(5, 0, 200),
          direction: HermesMessageDirection.outbound,
        );
        await peer.deliver('answer', '💬 Thinking', _at(5, 0, 700));
      }
      // Only B (other) reads the prior answer and watches the draft; its
      // cursor JSON reaches A (device), which moves on that import alone.
      await other.mark();
      await device.expectUnread(true, 'A before the import');
      expect(
        (await device.cursor())?.messageIdentity,
        'earlier',
        reason: await device.state(),
      );
      await ConversationReadCursorStore(device.db).resolve(
        device.conversationId,
        ConversationPreferencesStore.mergeCursorJson(
          (await device.cursor())?.seenIdentitiesJson,
          (await other.cursor())?.seenIdentitiesJson,
        ),
      );
      await device.expectUnread(false, 'A after the import');
      final imported = await device.cursor();
      expect(imported?.messageIdentity, 'prompt', reason: await device.state());
      expect(
        imported?.seenIdentitiesJson,
        isNot(contains('"answer"')),
        reason: await device.state(),
      );
      for (final peer in [device, other]) {
        await peer.deliver('answer', 'Final answer', _at(5, 9), edit: true);
      }
      await device.expectUnread(true, 'A after the edit');
      await other.expectUnread(true, 'B after the edit');

      // A reads the answer; its cursor JSON reaches B.
      await device.mark();
      await device.expectUnread(false, 'A after reading');
      await ConversationReadCursorStore(other.db).resolve(
        other.conversationId,
        ConversationPreferencesStore.mergeCursorJson(
          (await other.cursor())?.seenIdentitiesJson,
          (await device.cursor())?.seenIdentitiesJson,
        ),
      );
      await other.expectUnread(false, 'B after A read');
    },
  );

  group('U8 pure rules', () {
    final t = _at(5, 0);

    test('without an awaiting row the mark equals readBoundaryFor', () {
      final lists = <List<Message>>[
        // Local chat: flags are null.
        [_user(1, 0), _bot(2, 1), _user(3, 2, status: MessageStatus.sending)],
        [_user(1, 0), _bot(2, 0, status: MessageStatus.streaming)],
        // Hermes: an eligible answer, and an answer after a progress row.
        [_user(1, 0, eligible: false), _bot(2, 0, eligible: true)],
        [_user(1, 0), _draftRow(2, 1), _bot(3, 2, eligible: true)],
        [],
      ];
      for (final messages in lists) {
        for (final through in [t.add(const Duration(seconds: 5)), null]) {
          final readMark = hermesReadMark(messages, through);
          expect(readMark.boundary, readBoundaryFor(messages));
          expect(readMark.through, through);
        }
      }
    });

    test('a stuck draft followed by a new prompt keeps pending on it', () {
      final draftAt = t.add(const Duration(seconds: 2));
      // A sending prompt keeps today's branch: the run starts the pending
      // exchange, and through still stops before the draft.
      for (final (status, boundary) in [
        (MessageStatus.sent, (messageId: 2, pendingMessageId: 3)),
        (MessageStatus.sending, (messageId: 1, pendingMessageId: 2)),
      ]) {
        final messages = [
          _bot(1, 0, eligible: true),
          _user(2, 1),
          _draftRow(3, 2),
          _user(4, 3, status: status),
        ];
        final readMark = hermesReadMark(
          messages,
          t.add(const Duration(seconds: 3)),
        );
        expect(readMark.boundary, boundary);
        expect(readMark.through, draftAt.subtract(const Duration(seconds: 1)));
      }
    });

    test('a draft an answer followed after a sending prompt is not held', () {
      // The sending prompt fixes the pending row early; the draft behind it
      // was already answered, so the answer the reader saw stays read.
      final messages = [
        _bot(1, 0, eligible: true),
        _user(2, 10, status: MessageStatus.sending),
        _draftRow(3, 15),
        _bot(4, 20, eligible: true),
      ];
      final through = t.add(const Duration(seconds: 20));
      final readMark = hermesReadMark(messages, through);
      expect(readMark.boundary, readBoundaryFor(messages));
      expect(readMark.boundary, (messageId: 1, pendingMessageId: 2));
      expect(readMark.through, through);
    });

    test('the cursor stops on the prompt and through never grows', () {
      final messages = [_bot(1, -60), _user(2, 0), _draftRow(3, 2)];
      final early = t.subtract(const Duration(seconds: 30));
      expect(hermesReadMark(messages, early).through, early);
      expect(hermesReadMark(messages, null).through, isNull);
      final readMark = hermesReadMark(
        messages,
        t.add(const Duration(minutes: 1)),
      );
      expect(readMark.boundary, (messageId: 2, pendingMessageId: 3));
      expect(readMark.through, t.add(const Duration(seconds: 1)));
    });

    test('only an answer already read in the draft second keeps it read', () {
      final before = t.subtract(const Duration(seconds: 1));
      final later = t.add(const Duration(seconds: 5));
      final earlier = _bot(1, -60, eligible: true);
      for (final (name, middle, boundary, through) in [
        (
          'a read answer',
          [_user(2, 0), _bot(3, 0, eligible: true)],
          (messageId: 3, pendingMessageId: 4),
          t,
        ),
        (
          'a read answer before a prompt sending in that second',
          [
            _bot(2, 0, eligible: true),
            _user(3, 0, status: MessageStatus.sending),
          ],
          (messageId: 2, pendingMessageId: 3),
          t,
        ),
        (
          'a prompt alone',
          [_user(3, 0)],
          (messageId: 3, pendingMessageId: 4),
          before,
        ),
        (
          'an answer one second earlier',
          [_bot(3, -1, eligible: true)],
          (messageId: 3, pendingMessageId: 4),
          before,
        ),
        (
          'an answer behind a sending prompt',
          [
            _user(2, -30, status: MessageStatus.sending),
            _bot(3, 0, eligible: true),
          ],
          (messageId: 1, pendingMessageId: 2),
          before,
        ),
      ]) {
        final messages = [earlier, ...middle, _draftRow(4, 0)];
        final readMark = hermesReadMark(messages, later);
        expect(readMark.boundary, boundary, reason: name);
        expect(readMark.through, through, reason: name);
        // The input still bounds the mark.
        final early = t.subtract(const Duration(seconds: 30));
        expect(hermesReadMark(messages, early).through, early, reason: name);
      }
    });

    test('hermesAwaitsAnswer', () {
      bool awaits(
        String content, {
        bool? eligible = false,
        MessageRole role = MessageRole.assistant,
        bool deleted = false,
        MessageStatus status = MessageStatus.sent,
      }) => ConversationUnread.hermesAwaitsAnswer(
        _row(
          1,
          role,
          0,
          content: content,
          eligible: eligible,
        ).copyWith(isDeleted: deleted, status: status),
      );

      expect(awaits('💬 Working'), isTrue);
      expect(awaits('💬 Working', eligible: null), isFalse);
      expect(awaits('❌ Cancelled'), isFalse);
      expect(awaits('⏳ Working — 2 min'), isFalse);
      expect(awaits(stockHermesRelayHomeNotice), isFalse);
      expect(awaits('Final answer', eligible: true), isFalse);
      expect(awaits('Question', role: MessageRole.user), isFalse);
      expect(awaits('💬 Working', deleted: true), isFalse);
      expect(awaits('💬 Working', status: MessageStatus.streaming), isFalse);
    });
  });

  group('named limits', () {
    test('limit: a device clock 3 s ahead of the relay stays read', () async {
      await device.ask(_at(5, 3), echoAt: _at(5, 0, 200));
      await device.deliver('answer', '💬 Thinking', _at(5, 1, 500));
      await device.mark();
      await device.deliver('answer', 'Final answer', _at(5, 9), edit: true);
      await device.expectUnread(false, 'after the edit');
    });

    test('limit: a final row after the draft leaves the draft read', () async {
      await device.ask(_at(5, 0, 200), echoAt: _at(5, 0, 400));
      await device.deliver('draft', '💬 Thinking', _at(5, 2));
      await device.deliver('final', 'Final answer', _at(5, 4));
      await device.mark();
      await device.deliver('draft', 'Late answer', _at(5, 9), edit: true);
      await device.expectUnread(false, 'after the draft edit');
    });

    test(
      'limit: prompt and answer in one second after the reader left stays read',
      () async {
        await device.ask(_at(5, 0, 200), echoAt: _at(5, 0, 400));
        await device.deliver('answer', 'Final answer', _at(5, 0, 800));
        await device.expectUnread(false, 'answer in the prompt second');
      },
    );
  });
}
