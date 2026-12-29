// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/domain/memory_store/legacy_archive_builder.dart';

void main() {
  final created = DateTime.utc(2026, 9, 1);
  final updated = DateTime.utc(2026, 9, 2);
  LegacyMemoryRecord row(
    LegacyMemoryType type,
    String title,
    String summary,
    String details, {
    LegacyMemoryScope scope = const LegacyGlobalScope(),
    String? category,
  }) => LegacyMemoryRecord(
    type: type,
    title: title,
    summary: summary,
    details: details,
    scope: scope,
    createdAt: created,
    updatedAt: updated,
    category: category,
  );

  test('routes mixed old memories without losing their text', () {
    final task = row(
      LegacyMemoryType.task,
      'Pay bill',
      'Tomorrow',
      '{"due_at":"2026-10-01T09:00:00+02:00","remind":true}',
      scope: const LegacyConversationScope(42),
    );
    final result = buildLegacyArchive([
      row(
        LegacyMemoryType.preference,
        'Style',
        'Short answers',
        'Keep details.',
      ),
      row(
        LegacyMemoryType.decision,
        'Build',
        'Use local builds',
        'The exact note',
        scope: const LegacyProjectScope(7, 'UnboundChat'),
      ),
      row(
        LegacyMemoryType.record,
        'meal',
        'Lunch',
        '{"category":"meal","data":{"name":"Soup, bread","note":"He said \\"yes\\"\\nnow","calories":250}}',
      ),
      row(
        LegacyMemoryType.record,
        'meal',
        'Dinner',
        '{"category":"meal","data":{"name":"Rice","calories":310}}',
      ),
      task,
      row(
        LegacyMemoryType.profile,
        'Person',
        'Marko',
        'Original detail',
        scope: const LegacyConversationScope(42),
      ),
    ]);
    expect(result.memoryArchiveMarkdown, contains('## preference'));
    expect(result.memoryArchiveMarkdown, contains('Short answers'));
    expect(result.memoryArchiveMarkdown, contains('Original detail'));
    expect(result.memoryArchiveMarkdown, isNot(contains('Use local builds')));
    expect(result.projectNotes[7], contains('Use local builds'));
    expect(result.projectNotes[7], isNot(contains('## Notes')));
    expect(
      result.trackerCsv['meal'],
      'date,calories,name,note\r\n'
      '2026-09-01T00:00:00.000Z,250,"Soup, bread","He said ""yes""\nnow"\r\n'
      '2026-09-01T00:00:00.000Z,310,Rice,\r\n',
    );
    expect(result.tasks, [same(task)]);
    expect(
      result.seedMemoryEntry,
      'Memories saved before the October 2026 upgrade are archived in /home/memory-archive.md.',
    );
  });

  test('empty archive means no seed, even with tasks or records', () {
    final result = buildLegacyArchive([
      row(LegacyMemoryType.task, 'Task', 'Do it', '{}'),
      row(LegacyMemoryType.record, 'water', 'Glass', '{"data":{"amount":1}}'),
    ]);
    expect(result.memoryArchiveMarkdown, isEmpty);
    expect(result.seedMemoryEntry, isNull);
    expect(result.tasks, hasLength(1));
    expect(result.trackerCsv['water'], contains('amount'));
  });

  test('keeps original text and puts an existing record date first', () {
    final result = buildLegacyArchive([
      row(LegacyMemoryType.other, 'Note', 'summary  ', 'details\n  '),
      row(
        LegacyMemoryType.record,
        'activity',
        'Walk',
        '{"data":{"date":"2026-08-31","note":"line 1\\r\\nline 2"}}',
      ),
    ]);
    expect(
      result.memoryArchiveMarkdown,
      contains('summary  \n\nDetails:\ndetails\n  '),
    );
    expect(
      result.trackerCsv['activity'],
      'date,note\r\n2026-08-31,"line 1\r\nline 2"\r\n',
    );
  });
}
