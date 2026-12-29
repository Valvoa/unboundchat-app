// SPDX-License-Identifier: MIT
import 'dart:convert';

import '../../logging/app_logger.dart';
import '../../logging/log_events.dart';
import '../../logging/log_fields.dart';
import 'openrouter_errors.dart';
import 'free_tier_attachment_budget.dart';

export 'free_tier_attachment_budget.dart'
    show freeTierMaxAttachmentDataChars, freeTierMaxAggregateAttachmentChars;

/// Mirrors free-tier-proxy/request_limits.ts after message sanitization.
/// Only the wire projection is shortened; saved conversation history is intact.
Future<void> fitFreeTierContext(
  Map<String, dynamic> request, {
  bool forceTrim = false,
}) async {
  final original = (request['messages'] as List).cast<Map<String, dynamic>>();
  // The proxy normalizes a recognized frozen legacy catalog before its
  // separate system cap. Keep those bytes intact and let that owner validate.
  final system = original.where((row) => row['role'] == 'system').toList();
  final history = original.where((row) => row['role'] != 'system').toList();
  final budgetRows = history.map(_budgetMessage).toList();
  var start = 0;
  bool fits() =>
      system.length + history.length - start <= 32 &&
      jsonEncode({
            'messages': budgetRows.sublist(start),
            for (final key in const [
              'tools',
              'tool_choice',
              'plugins',
              'web_search_options',
            ])
              if (request.containsKey(key)) key: request[key],
          }).length <=
          8000;

  // User boundaries preserve whole exchanges, including assistant tool calls
  // and all their results. Never retain an orphaned tool-result suffix.
  void dropOldestTurn() {
    final next = history.indexWhere((row) => row['role'] == 'user', start + 1);
    if (next < 0) {
      throw OpenRouterException(
        'Free-tier context limit exceeded',
        code: ApiErrorCode.contextLength,
        rejectionReason: 'input_limit',
      );
    }
    start = next;
  }

  while (!fits()) {
    dropOldestTurn();
  }
  if (forceTrim) dropOldestTurn();
  await fitFreeTierAttachments([...system, ...history.skip(start)]);
  if (start == 0) return;
  final trimmed = history.take(start).toSet();
  request['messages'] = [
    for (final row in original)
      if (!trimmed.contains(row)) row,
  ];
  AppLogger.instance.event(
    LogEvents.apiProviderDegraded,
    fields: {
      'operation': LogValue.token('free_tier_context'),
      'phase': LogValue.token('history_trimmed'),
      'trimmedMessages': LogValue.count(start),
      'trimmedCharacters': LogValue.count(
        budgetRows.take(start).fold(0, (sum, row) => sum + _textLength(row)),
      ),
    },
  );
}

int _textLength(Map<String, dynamic> row) {
  final content = row['content'];
  if (content is String) return content.length;
  if (content is! List) return 0;
  return content.whereType<Map>().fold(
    0,
    (sum, part) =>
        sum + (part['type'] == 'text' ? (part['text'] as String).length : 0),
  );
}

Map<String, dynamic> _budgetMessage(Map<String, dynamic> row) => {
  'role': row['role'],
  if (row['tool_call_id'] case final Object id) 'tool_call_id': id,
  if (row['tool_calls'] case final Object calls) 'tool_calls': calls,
  if (row['content'] case final Object content)
    'content': content is! List
        ? content
        : [
            for (final part in content.cast<Map>())
              switch (part['type']) {
                'text' => {'type': 'text', 'text': part['text']},
                'image_url' => {
                  'type': 'image_url',
                  'image_url': {'url': ''},
                },
                'file' => {
                  'type': 'file',
                  'file': {
                    'filename': (part['file'] as Map)['filename'],
                    'file_data': '',
                  },
                },
                'input_audio' => {
                  'type': 'input_audio',
                  'input_audio': {
                    'data': '',
                    'format': (part['input_audio'] as Map)['format'],
                  },
                },
                _ => part,
              },
          ],
};
