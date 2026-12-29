// SPDX-License-Identifier: MIT
part of 'message_repository_impl.dart';

/// Case-insensitive substring search for the whole query. SQLite LIKE folds
/// ASCII case only, so this uses drift's regexp (Dart RegExp, registered by
/// NativeDatabase) with the query escaped to a literal.
Future<List<MessageSearchResult>> _searchMessagesBySubstring(
  MessageRepositoryImpl repository,
  String query,
) async {
  final contentMatches = GenerationContext.fromDb(repository._db);
  const CustomExpression<String>('m.content')
      .regexp(RegExp.escape(query), caseSensitive: false, unicode: true)
      .writeInto(contentMatches);

  final results = await repository._db
      .customSelect(
        '''
      SELECT m.*, c.id as conv_id, c.title as conv_title
      FROM messages m
      INNER JOIN conversations c ON c.id = m.conversation_id
      WHERE ${contentMatches.sql}
        AND m.is_deleted = 0
        AND c.is_deleted = 0
        AND (c.kind != ? OR m.role IN (?, ?))
      ORDER BY m.created_at DESC, m.id DESC
      LIMIT ${MessageRepositoryImpl._searchResultLimit}
      ''',
        variables: [
          ...contentMatches.introducedVariables,
          Variable.withString(ConversationKind.hermesRelay.name),
          Variable.withString(MessageRole.user.name),
          Variable.withString(MessageRole.assistant.name),
        ],
      )
      .get();

  return results.map((row) {
    final message = repository._messageFromRow(row);
    final ranges = SearchTextRange.literalMatches(message.content, query);
    final metadata = repository._buildSearchSnippet(message.content, ranges);
    return MessageSearchResult(
      message: message,
      conversationId: row.read<int>('conv_id'),
      conversationTitle: row.read<String>('conv_title'),
      snippet: metadata.snippet,
      primaryMatchRange: metadata.primaryRange,
    );
  }).toList();
}
