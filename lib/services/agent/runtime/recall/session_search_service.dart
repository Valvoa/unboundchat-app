// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../../../../core/database/database.dart';
import '../../../../core/database/tables.dart';
import '../../../../features/agent/domain/agent_chat_settings.dart';
import '../../../../features/chat/domain/repositories/message_repository.dart';

/// Arguments for Hermes' four session search shapes.
class SessionSearchArgs {
  const SessionSearchArgs({
    this.query,
    this.limit = 3,
    this.sort,
    this.detail = 'adaptive',
    this.after,
    this.before,
    this.excludeSessionIds = const [],
    this.sessionId,
    this.aroundMessageId,
    this.window = 5,
    this.roleFilter,
  });

  factory SessionSearchArgs.fromJson(Map<String, Object?> json) {
    String? string(Object? value) => value is String ? value : null;
    int number(Object? value, int fallback) => value is int
        ? value
        : int.tryParse(value?.toString() ?? '') ?? fallback;
    return SessionSearchArgs(
      query: string(json['query']),
      limit: number(json['limit'], 3),
      sort: string(json['sort']),
      detail: string(json['detail']) ?? 'adaptive',
      after: string(json['after']),
      before: string(json['before']),
      excludeSessionIds: json['exclude_session_ids'] is List
          ? (json['exclude_session_ids'] as List)
                .whereType<String>()
                .take(20)
                .toList(growable: false)
          : const [],
      sessionId: string(json['session_id']),
      aroundMessageId: json['around_message_id']?.toString(),
      window: number(json['window'], 5),
      roleFilter: string(json['role_filter']),
    );
  }

  final String? query;
  final int limit;
  final String? sort;
  final String detail;
  final String? after;
  final String? before;
  final List<String> excludeSessionIds;
  final String? sessionId;
  final String? aroundMessageId;
  final int window;
  final String? roleFilter;
}

/// Reads past chat messages without making a model call.
abstract interface class SessionSearchService {
  Future<Map<String, Object?>> run(
    SessionSearchArgs args, {
    required int currentConversationId,
  });
}

/// Drift-backed session search over the existing conversation history.
class DriftSessionSearchService implements SessionSearchService {
  const DriftSessionSearchService(this._db, this._messages);

  final AppDatabase _db;
  final MessageRepository _messages;

  @override
  Future<Map<String, Object?>> run(
    SessionSearchArgs args, {
    required int currentConversationId,
  }) async {
    final sessionId = args.sessionId?.trim();
    if (sessionId != null && sessionId.isNotEmpty) {
      final conversation = await _resolve(sessionId);
      if (conversation == null) return _error('session_not_found');
      if (args.aroundMessageId != null) {
        return _scroll(conversation, args);
      }
      return _read(conversation);
    }
    if (args.query?.trim().isNotEmpty == true) {
      return _discover(args, currentConversationId);
    }
    return _browse(currentConversationId);
  }

  Future<Map<String, Object?>> _discover(
    SessionSearchArgs args,
    int currentConversationId,
  ) async {
    final after = _bound(args.after);
    final before = _bound(args.before);
    if ((args.after?.trim().isNotEmpty == true && after == null) ||
        (args.before?.trim().isNotEmpty == true && before == null)) {
      return _error('invalid_time_bound');
    }
    final excluded = <int>{};
    for (final sessionId in args.excludeSessionIds.take(20)) {
      final conversation = await _resolve(sessionId);
      if (conversation != null) excluded.add(conversation.id);
    }
    final hits = await _messages.searchConversations(
      args.query!.trim(),
      limit: args.limit.clamp(1, 10),
      currentConversationId: currentConversationId,
      excludeConversationIds: excluded,
      after: after,
      before: before,
      sort: args.sort,
      roles: _roles(args.roleFilter),
    );
    final results = <Map<String, Object?>>[];
    for (final hit in hits) {
      final hydrate = args.detail == 'full' || results.isEmpty;
      final view = hydrate
          ? await _window(hit.conversation.id, hit.message, 5)
          : <Message>[hit.message];
      final bookends = hydrate
          ? await _bookends(hit.conversation.id)
          : (start: <Message>[], end: <Message>[]);
      results.add({
        'session_id': _sessionId(hit.conversation),
        'link': _link(hit.conversation),
        'title': hit.conversation.title,
        'when': hit.conversation.createdAt.toUtc().toIso8601String(),
        'match_message_id': _messageId(hit.message),
        'matched_role': hit.message.role.name,
        'snippet': _clip(hit.message.content, 1200),
        'detail': hydrate ? 'full' : 'compact',
        'messages': view
            .map((m) => _shape(m, anchor: m.id == hit.message.id))
            .toList(),
        'bookend_start': bookends.start
            .map((m) => _shape(m, maxContent: 1200))
            .toList(),
        'bookend_end': bookends.end
            .map((m) => _shape(m, maxContent: 1200))
            .toList(),
      });
    }
    return {
      'success': true,
      'mode': 'discover',
      'query': args.query!.trim(),
      'detail': args.detail,
      'results': results,
      'count': results.length,
    };
  }

  Future<Map<String, Object?>> _read(Conversation conversation) async {
    final countRow = await _db
        .customSelect(
          "SELECT COUNT(*) AS n FROM messages WHERE conversation_id = ? "
          "AND is_deleted = 0 AND role IN ('user', 'assistant')",
          variables: [Variable.withInt(conversation.id)],
        )
        .getSingle();
    final total = countRow.read<int>('n');
    final head =
        await (_db.select(_db.messages)
              ..where(
                (m) =>
                    m.conversationId.equals(conversation.id) &
                    m.isDeleted.equals(false) &
                    m.role.isIn([
                      MessageRole.user.name,
                      MessageRole.assistant.name,
                    ]),
              )
              ..orderBy([
                (m) => OrderingTerm.asc(m.createdAt),
                (m) => OrderingTerm.asc(m.id),
              ])
              ..limit(total > 200 ? 100 : 200))
            .get();
    final truncated = total > 200;
    final tail = truncated
        ? await (_db.select(_db.messages)
                ..where(
                  (m) =>
                      m.conversationId.equals(conversation.id) &
                      m.isDeleted.equals(false) &
                      m.role.isIn([
                        MessageRole.user.name,
                        MessageRole.assistant.name,
                      ]),
                )
                ..orderBy([
                  (m) => OrderingTerm.desc(m.createdAt),
                  (m) => OrderingTerm.desc(m.id),
                ])
                ..limit(100))
              .get()
        : <Message>[];
    final shown = truncated ? [...head, ...tail.reversed] : head;
    return {
      'success': true,
      'mode': 'read',
      'session_id': _sessionId(conversation),
      'link': _link(conversation),
      'session_meta': _meta(conversation),
      'message_count': total,
      'truncated': truncated,
      'messages': shown.map(_shape).toList(),
    };
  }

  Future<Map<String, Object?>> _scroll(
    Conversation conversation,
    SessionSearchArgs args,
  ) async {
    final anchor = await _messageBySessionId(args.aroundMessageId!);
    if (anchor == null ||
        anchor.conversationId != conversation.id ||
        anchor.isDeleted ||
        !_visibleRole(anchor)) {
      return _error('message_not_found');
    }
    final window = args.window.clamp(1, 20);
    final rows = await _window(conversation.id, anchor, window);
    return {
      'success': true,
      'mode': 'scroll',
      'session_id': _sessionId(conversation),
      'link': _link(conversation),
      'around_message_id': _messageId(anchor),
      'window': window,
      'session_meta': _meta(conversation),
      'messages': rows
          .map((m) => _shape(m, anchor: m.id == anchor.id))
          .toList(),
    };
  }

  Future<Map<String, Object?>> _browse(int currentConversationId) async {
    final rows = await _db
        .customSelect(
          '''
      SELECT c.id FROM conversations c
      WHERE c.is_deleted = 0 AND c.kind = 'local' AND c.id != ?
        AND CASE WHEN json_valid(c.agent_settings)
          THEN COALESCE(json_extract(c.agent_settings, '\$.privateChat'), 0)
          ELSE 0 END != 1
      ORDER BY c.created_at DESC, c.id DESC LIMIT 10
    ''',
          variables: [Variable.withInt(currentConversationId)],
        )
        .get();
    final results = <Map<String, Object?>>[];
    for (final row in rows) {
      final conversation = await (_db.select(
        _db.conversations,
      )..where((c) => c.id.equals(row.read<int>('id')))).getSingle();
      final first =
          await (_db.select(_db.messages)
                ..where(
                  (m) =>
                      m.conversationId.equals(conversation.id) &
                      m.isDeleted.equals(false) &
                      m.role.equals(MessageRole.user.name),
                )
                ..orderBy([
                  (m) => OrderingTerm.asc(m.createdAt),
                  (m) => OrderingTerm.asc(m.id),
                ])
                ..limit(1))
              .getSingleOrNull();
      results.add({
        'session_id': _sessionId(conversation),
        'link': _link(conversation),
        'title': conversation.title,
        'started_at': conversation.createdAt.toUtc().toIso8601String(),
        'preview': first == null ? '' : _clip(first.content, 1200),
      });
    }
    return {
      'success': true,
      'mode': 'browse',
      'results': results,
      'count': results.length,
    };
  }

  Future<Conversation?> _resolve(String id) async {
    final localId = id.startsWith('local:')
        ? int.tryParse(id.substring('local:'.length))
        : null;
    final query = _db.select(_db.conversations)
      ..where(
        (c) =>
            (localId == null ? c.syncId.equals(id) : c.id.equals(localId)) &
            c.isDeleted.equals(false) &
            c.kind.equals(ConversationKind.local.name),
      );
    final conversation = await query.getSingleOrNull();
    if (conversation == null ||
        AgentChatSettingsOverride.decode(
              conversation.agentSettings,
            ).privateChat ==
            true) {
      return null;
    }
    return conversation;
  }

  Future<Message?> _messageBySessionId(String id) {
    final localId = id.startsWith('m') ? int.tryParse(id.substring(1)) : null;
    return (_db.select(_db.messages)..where(
          (m) => localId == null ? m.syncId.equals(id) : m.id.equals(localId),
        ))
        .getSingleOrNull();
  }

  Future<List<Message>> _window(
    int conversationId,
    Message anchor,
    int width,
  ) async {
    final earlier =
        await (_db.select(_db.messages)
              ..where(
                (m) =>
                    m.conversationId.equals(conversationId) &
                    m.isDeleted.equals(false) &
                    m.role.isIn([
                      MessageRole.user.name,
                      MessageRole.assistant.name,
                    ]) &
                    (m.createdAt.isSmallerThanValue(anchor.createdAt) |
                        (m.createdAt.equals(anchor.createdAt) &
                            m.id.isSmallerThanValue(anchor.id))),
              )
              ..orderBy([
                (m) => OrderingTerm.desc(m.createdAt),
                (m) => OrderingTerm.desc(m.id),
              ])
              ..limit(width))
            .get();
    final later =
        await (_db.select(_db.messages)
              ..where(
                (m) =>
                    m.conversationId.equals(conversationId) &
                    m.isDeleted.equals(false) &
                    m.role.isIn([
                      MessageRole.user.name,
                      MessageRole.assistant.name,
                    ]) &
                    (m.createdAt.isBiggerThanValue(anchor.createdAt) |
                        (m.createdAt.equals(anchor.createdAt) &
                            m.id.isBiggerThanValue(anchor.id))),
              )
              ..orderBy([
                (m) => OrderingTerm.asc(m.createdAt),
                (m) => OrderingTerm.asc(m.id),
              ])
              ..limit(width))
            .get();
    return [...earlier.reversed, anchor, ...later];
  }

  Future<({List<Message> start, List<Message> end})> _bookends(
    int conversationId,
  ) async {
    final start =
        await (_db.select(_db.messages)
              ..where(
                (m) =>
                    m.conversationId.equals(conversationId) &
                    m.isDeleted.equals(false) &
                    m.role.isIn([
                      MessageRole.user.name,
                      MessageRole.assistant.name,
                    ]),
              )
              ..orderBy([
                (m) => OrderingTerm.asc(m.createdAt),
                (m) => OrderingTerm.asc(m.id),
              ])
              ..limit(3))
            .get();
    final end =
        await (_db.select(_db.messages)
              ..where(
                (m) =>
                    m.conversationId.equals(conversationId) &
                    m.isDeleted.equals(false) &
                    m.role.isIn([
                      MessageRole.user.name,
                      MessageRole.assistant.name,
                    ]),
              )
              ..orderBy([
                (m) => OrderingTerm.desc(m.createdAt),
                (m) => OrderingTerm.desc(m.id),
              ])
              ..limit(3))
            .get();
    return (start: start, end: end.reversed.toList(growable: false));
  }

  static bool _visibleRole(Message message) =>
      message.role == MessageRole.user || message.role == MessageRole.assistant;
  static String _sessionId(Conversation c) => c.syncId ?? 'local:${c.id}';
  static String _messageId(Message m) => m.syncId ?? 'm${m.id}';
  static String _link(Conversation c) => '@session:${_sessionId(c)}';
  static Map<String, Object?> _meta(Conversation c) => {
    'title': c.title,
    'when': c.createdAt.toUtc().toIso8601String(),
  };
  static String _clip(String text, int limit) =>
      text.length <= limit ? text : '${text.substring(0, limit)}…';
  static Map<String, Object?> _shape(
    Message m, {
    bool anchor = false,
    int maxContent = 4000,
  }) => {
    'id': _messageId(m),
    'role': m.role.name,
    'content': _clip(m.content, maxContent),
    'timestamp': m.createdAt.toUtc().toIso8601String(),
    if (anchor) 'anchor': true,
    if (m.content.length > maxContent) 'content_truncated': true,
  };
  static Map<String, Object?> _error(String code) => {
    'success': false,
    'error': code,
  };

  static Set<MessageRole> _roles(String? filter) {
    if (filter == null || filter.trim().isEmpty) {
      return const {MessageRole.user, MessageRole.assistant};
    }
    final parts = filter.split(',').map((part) => part.trim()).toSet();
    return {
      if (parts.contains('user')) MessageRole.user,
      if (parts.contains('assistant')) MessageRole.assistant,
    };
  }

  static DateTime? _bound(String? raw) {
    final text = raw?.trim();
    if (text == null || text.isEmpty) return null;
    final relative = RegExp(
      r'^(\d+)\s*([hdw])$',
      caseSensitive: false,
    ).firstMatch(text);
    if (relative != null) {
      final amount = int.tryParse(relative.group(1)!);
      if (amount == null || amount > 1000000) return null;
      final hours = switch (relative.group(2)!.toLowerCase()) {
        'h' => amount,
        'd' => amount * 24,
        _ => amount * 168,
      };
      return DateTime.now().toUtc().subtract(Duration(hours: hours));
    }
    final iso = RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(text)
        ? '${text}T00:00:00Z'
        : text;
    return DateTime.tryParse(iso)?.toUtc();
  }
}
