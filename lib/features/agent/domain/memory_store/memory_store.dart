// SPDX-License-Identifier: MIT
/// Pure, bounded memory rules. Persistence and prompt assembly live elsewhere.
enum HermesMemoryTarget { memory, user }

const entryDelimiter = '\n§\n';
const memoryCharLimit = 2200;
const userCharLimit = 1375;
const _separator = '══════════════════════════════════════════════';

int _characters(String value) => value.runes.length;

String _number(int value) {
  final digits = value.toString();
  final result = StringBuffer();
  for (var i = 0; i < digits.length; i++) {
    if (i > 0 && (digits.length - i) % 3 == 0) result.write(',');
    result.write(digits[i]);
  }
  return result.toString();
}

String _usage(int count, int limit) => '${_number(count)}/${_number(limit)}';

String _usagePct(int count, int limit) =>
    '${limit > 0 ? ((count * 100) ~/ limit).clamp(0, 100) : 0}% — '
    '${_usage(count, limit)} chars';

List<String> _normalizeEntries(List<String> entries) => List.unmodifiable(
  entries
      .map((entry) => entry.trim())
      .where((entry) => entry.isNotEmpty)
      .toSet(),
);

String? renderMemoryBlock(
  HermesMemoryTarget target,
  List<String> entries, {
  int memoryLimit = memoryCharLimit,
  int userLimit = userCharLimit,
}) {
  if (entries.isEmpty) return null;
  final content = entries.join(entryDelimiter);
  final title = target == HermesMemoryTarget.user
      ? 'USER PROFILE (who the user is)'
      : 'MEMORY (your personal notes)';
  final limit = target == HermesMemoryTarget.user ? userLimit : memoryLimit;
  return '$_separator\n$title [${_usagePct(_characters(content), limit)}]\n'
      '$_separator\n$content';
}

class MemoryStoreState {
  MemoryStoreState({
    List<String> memoryEntries = const [],
    List<String> userEntries = const [],
  }) : memoryEntries = _normalizeEntries(memoryEntries),
       userEntries = _normalizeEntries(userEntries);

  MemoryStoreState._raw({
    required List<String> memoryEntries,
    required List<String> userEntries,
  }) : memoryEntries = List.unmodifiable(memoryEntries),
       userEntries = List.unmodifiable(userEntries);

  final List<String> memoryEntries;
  final List<String> userEntries;

  List<String> entriesFor(HermesMemoryTarget target) =>
      target == HermesMemoryTarget.memory ? memoryEntries : userEntries;

  MemoryStoreState withEntries(
    HermesMemoryTarget target,
    List<String> entries,
  ) => MemoryStoreState._raw(
    memoryEntries: target == HermesMemoryTarget.memory
        ? entries
        : memoryEntries,
    userEntries: target == HermesMemoryTarget.user ? entries : userEntries,
  );
}

class FrozenMemorySnapshot {
  FrozenMemorySnapshot(
    MemoryStoreState state, {
    int memoryLimit = memoryCharLimit,
    int userLimit = userCharLimit,
  }) : memoryBlock = renderMemoryBlock(
         HermesMemoryTarget.memory,
         state.memoryEntries,
         memoryLimit: memoryLimit,
         userLimit: userLimit,
       ),
       userBlock = renderMemoryBlock(
         HermesMemoryTarget.user,
         state.userEntries,
         memoryLimit: memoryLimit,
         userLimit: userLimit,
       );

  final String? memoryBlock;
  final String? userBlock;
}

sealed class MemoryOperation {
  const MemoryOperation();
}

final class AddMemoryOperation extends MemoryOperation {
  const AddMemoryOperation(this.content);
  final String content;
}

final class ReplaceMemoryOperation extends MemoryOperation {
  const ReplaceMemoryOperation(this.oldText, this.content);
  final String oldText;
  final String content;
}

final class RemoveMemoryOperation extends MemoryOperation {
  const RemoveMemoryOperation(this.oldText);
  final String oldText;
}

class MemoryToolRequest {
  const MemoryToolRequest(
    this.target,
    this.operations, {
    required this.isBatch,
  });

  final HermesMemoryTarget target;
  final List<MemoryOperation> operations;
  final bool isBatch;

  factory MemoryToolRequest.fromJson(Map<String, dynamic> json) {
    final targetName = json['target'] ?? 'memory';
    final target = HermesMemoryTarget.values.where(
      (value) => value.name == targetName,
    );
    if (target.isEmpty) {
      throw FormatException('Invalid memory target: $targetName');
    }
    final raw = json['operations'];
    if (raw != null && raw is! List) {
      throw const FormatException(
        'operations must be a list of {action, content?, old_text?} objects.',
      );
    }
    final isBatch = raw != null;
    final source = isBatch ? raw : [json];
    final operations = <MemoryOperation>[];
    for (final item in source) {
      if (item is! Map) {
        throw const FormatException('Operation must be an object.');
      }
      final action = item['action'];
      final rawContent = item['content'];
      // Hermes accepts the alias when content is absent, and also when a batch
      // supplies an empty content string.
      final content =
          (((!isBatch && rawContent is String) ||
                          (rawContent is String && rawContent.isNotEmpty)
                      ? rawContent
                      : item['new_text'])
                  as String?)
              ?.trim() ??
          '';
      final oldText = (item['old_text'] as String?)?.trim() ?? '';
      switch (action) {
        case 'add':
          operations.add(AddMemoryOperation(content));
        case 'replace':
          operations.add(ReplaceMemoryOperation(oldText, content));
        case 'remove':
          operations.add(RemoveMemoryOperation(oldText));
        default:
          throw FormatException(
            "Unknown action '$action'. Use: add, replace, remove",
          );
      }
    }
    return MemoryToolRequest(
      target.first,
      List.unmodifiable(operations),
      isBatch: isBatch,
    );
  }
}

class MemoryApplyResult {
  const MemoryApplyResult(this.state, this.response);
  final MemoryStoreState state;
  final Map<String, dynamic> response;
}

/// One instance belongs to one turn. Call [resetTurn] at each turn boundary.
class MemoryBatchApplier {
  MemoryBatchApplier({this.memoryCharLimit = 2200, this.userCharLimit = 1375});

  final int memoryCharLimit;
  final int userCharLimit;
  int _consecutiveFailures = 0;

  void resetTurn() => _consecutiveFailures = 0;

  MemoryApplyResult applyRequest(
    MemoryStoreState state,
    MemoryToolRequest request,
  ) => apply(
    state,
    request.target,
    request.operations,
    isBatch: request.isBatch,
  );

  MemoryApplyResult apply(
    MemoryStoreState state,
    HermesMemoryTarget target,
    List<MemoryOperation> operations, {
    bool isBatch = true,
  }) {
    final original = state.entriesFor(target);
    final working = [...original];
    final limit = target == HermesMemoryTarget.memory
        ? memoryCharLimit
        : userCharLimit;
    final usage = _usage(_characters(original.join(entryDelimiter)), limit);
    MemoryApplyResult failure(
      String message,
      String code, {
      bool includeEntries = false,
      String? reason,
    }) {
      _consecutiveFailures++;
      if (_consecutiveFailures > 3) {
        return MemoryApplyResult(state, {
          'success': false,
          'error_code': code,
          if (code == 'permission_denied') 'policy_denied': true,
          'failure_reason': ?reason,
          'done': true,
          'retry_exhausted': true,
          'error':
              'Memory consolidation failed $_consecutiveFailures times this turn. '
              'Stop retrying memory calls — leave memory unchanged for now and '
              'continue with your reply to the user. The fact can be saved in a later turn.',
        });
      }
      return MemoryApplyResult(state, {
        'success': false,
        'error_code': code,
        if (code == 'permission_denied') 'policy_denied': true,
        'failure_reason': ?reason,
        'error': isBatch
            ? '$message No operations were applied (batch is all-or-nothing).'
            : message,
        'usage': usage,
        if (includeEntries) 'current_entries': original,
      });
    }

    if (operations.isEmpty) {
      return failure('operations list is empty.', 'arguments_invalid');
    }
    if (!isBatch && operations.length != 1) {
      return failure(
        'A single memory call needs exactly one operation.',
        'arguments_invalid',
      );
    }
    // String keys: the response is JSON-encoded into a tool result.
    final replaced = <String, String>{};
    final removed = <String, String>{};
    for (var i = 0; i < operations.length; i++) {
      final operation = operations[i];
      final action = switch (operation) {
        AddMemoryOperation() => 'add',
        ReplaceMemoryOperation() => 'replace',
        RemoveMemoryOperation() => 'remove',
      };
      final prefix = 'Operation ${i + 1} ($action)';
      final content = switch (operation) {
        AddMemoryOperation(:final content) => content.trim(),
        ReplaceMemoryOperation(:final content) => content.trim(),
        RemoveMemoryOperation() => '',
      };
      if (operation is AddMemoryOperation) {
        if (content.isEmpty) {
          return failure('$prefix: content is required.', 'arguments_missing');
        }
        if (!working.contains(content)) working.add(content);
        continue;
      }
      final oldText = switch (operation) {
        ReplaceMemoryOperation(:final oldText) => oldText.trim(),
        RemoveMemoryOperation(:final oldText) => oldText.trim(),
        AddMemoryOperation() => '',
      };
      if (oldText.isEmpty) {
        return failure('$prefix: old_text is required.', 'arguments_missing');
      }
      if (operation is ReplaceMemoryOperation && content.isEmpty) {
        return failure(
          "$prefix: content is required (use action='remove' to delete).",
          'arguments_missing',
        );
      }
      final exact = <int>[
        for (var j = 0; j < working.length; j++)
          if (working[j] == oldText) j,
      ];
      final matches = exact.isNotEmpty
          ? exact
          : <int>[
              for (var j = 0; j < working.length; j++)
                if (working[j].contains(oldText)) j,
            ];
      if (matches.map((index) => working[index]).toSet().length > 1) {
        return failure(
          "$prefix: '$oldText' matched multiple distinct entries -- be more specific.",
          'arguments_invalid',
          reason: 'memory_match_ambiguous',
        );
      }
      if (matches.isEmpty) {
        return failure(
          "$prefix: no entry matched '$oldText'.",
          'not_found',
          includeEntries: true,
        );
      }
      final previous = working[matches.first];
      if (operation is ReplaceMemoryOperation) {
        working[matches.first] = content;
        replaced['${i + 1}'] = previous;
      } else {
        working.removeAt(matches.first);
        removed['${i + 1}'] = previous;
      }
    }
    if (isBatch && original.isNotEmpty && working.isEmpty) {
      final label = target == HermesMemoryTarget.memory
          ? 'MEMORY.md'
          : 'USER.md';
      return failure(
        'Refusing to empty $label: this batch would remove every entry from a '
            'previously non-empty store. Keep at least one entry — merge overlapping '
            'entries into a shorter one instead of removing the last one. To delete '
            'the final entry deliberately, use single remove() calls.',
        'permission_denied',
        reason: 'memory_empty_store_refused',
      );
    }
    final count = _characters(working.join(entryDelimiter));
    if (count > limit) {
      return failure(
        'After applying all ${operations.length} operations, memory would be at '
            '${_usage(count, limit)} chars -- over the limit. Remove or shorten more '
            'entries in the same batch, then retry.',
        'too_large',
        includeEntries: true,
      );
    }
    _consecutiveFailures = 0;
    final next = state.withEntries(target, working);
    return MemoryApplyResult(next, {
      'success': true,
      'done': true,
      'target': target.name,
      'usage': _usagePct(count, limit),
      'entry_count': working.length,
      'message': isBatch
          ? 'Applied ${operations.length} operation(s).'
          : switch (operations.single) {
              AddMemoryOperation() =>
                working.length == original.length
                    ? 'Entry already exists (no duplicate added).'
                    : 'Entry added.',
              ReplaceMemoryOperation() => 'Entry replaced.',
              RemoveMemoryOperation() => 'Entry removed.',
            },
      if (replaced.isNotEmpty)
        if (isBatch)
          'replaced_entries': replaced
        else
          'replaced_entry': replaced.values.first,
      if (removed.isNotEmpty)
        if (isBatch)
          'removed_entries': removed
        else
          'removed_entry': removed.values.first,
      'note': 'Write saved. This update is complete — do not repeat it.',
    });
  }
}
