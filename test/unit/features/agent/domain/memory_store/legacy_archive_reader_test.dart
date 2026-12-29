// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/domain/memory_store/legacy_archive_builder.dart';
import 'package:unboundchat/features/agent/domain/memory_store/legacy_archive_reader.dart';

LegacyMemoryRecord _record(
  LegacyMemoryType type,
  String title,
  String summary, {
  String details = '',
  DateTime? at,
}) => LegacyMemoryRecord(
  type: type,
  title: title,
  summary: summary,
  details: details,
  scope: const LegacyGlobalScope(),
  createdAt: at ?? DateTime.utc(2026, 3, 2, 8),
  updatedAt: at ?? DateTime.utc(2026, 3, 2, 8),
);

void main() {
  test('reads back every fact the storage migration archived', () {
    final archive = buildLegacyArchive([
      _record(
        LegacyMemoryType.preference,
        'Coffee order',
        'Takes coffee black, no sugar.',
        details: 'Mentioned at the offsite.',
      ),
      _record(
        LegacyMemoryType.decision,
        'Hosting',
        'Chose Hetzner over AWS.\n\nCosts stay predictable.',
        details: 'Latency to Zagreb was fine.',
        at: DateTime.utc(2026, 5, 14),
      ),
      _record(LegacyMemoryType.digest, 'Week 12', 'Shipped the sync pager.'),
    ]).memoryArchiveMarkdown;

    final facts = parseRuntimeMemoryArchive(archive);

    // The archive groups facts by type in the builder's type order.
    expect(facts.map((fact) => fact.title), [
      'Hosting',
      'Coffee order',
      'Week 12',
    ]);
    final coffee = facts[1];
    expect(coffee.type, 'preference');
    expect(coffee.summary, 'Takes coffee black, no sugar.');
    expect(coffee.details, 'Mentioned at the offsite.');
    expect(coffee.createdAt, DateTime.utc(2026, 3, 2, 8));
    // A blank line inside a summary does not end it.
    expect(
      facts[0].summary,
      'Chose Hetzner over AWS.\n\nCosts stay predictable.',
    );
    expect(facts[0].memoryText, facts[0].summary);
    expect(facts[2].type, 'digest');
  });

  test('tolerates an archive the user edited by hand', () {
    const edited = '''# Memory archive

## preference

### Units
Prefers metric units.

### Only a title

### 
Created: not a date
Summary:

## other
Stray text before any fact is ignored.
''';

    final facts = parseRuntimeMemoryArchive(edited);

    expect(facts.map((fact) => fact.memoryText), [
      'Prefers metric units.',
      'Only a title',
    ]);
    expect(facts.first.createdAt, isNull);
  });

  test('no archive means no facts', () {
    expect(parseRuntimeMemoryArchive(null), isEmpty);
    expect(parseRuntimeMemoryArchive('   \n'), isEmpty);
  });

  group('removeRuntimeArchivedFacts', () {
    final archive = buildLegacyArchive([
      _record(
        LegacyMemoryType.preference,
        'Coffee order',
        'Takes coffee black, no sugar.',
        details: 'Mentioned at the offsite.',
      ),
      _record(
        LegacyMemoryType.decision,
        'Hosting',
        'Chose Hetzner over AWS.',
        at: DateTime.utc(2026, 5, 14),
      ),
      _record(
        LegacyMemoryType.decision,
        'Newsletter',
        'Goes out every second Thursday.',
        at: DateTime.utc(2026, 6, 1),
      ),
    ]).memoryArchiveMarkdown;

    bool titled(RuntimeArchivedFact fact, Set<String> titles) =>
        titles.contains(fact.title);

    test('cuts one fact and keeps the rest exactly as written', () {
      final edited = removeRuntimeArchivedFacts(
        archive,
        (fact) => titled(fact, {'Hosting'}),
      )!;

      expect(edited, isNot(contains('Hosting')));
      expect(edited, isNot(contains('Hetzner')));
      expect(
        parseRuntimeMemoryArchive(edited),
        parseRuntimeMemoryArchive(
          archive,
        ).where((fact) => fact.title != 'Hosting').toList(),
      );
      // Only the fact's own block went; the neighbours are byte-for-byte.
      expect(
        edited,
        archive.replaceFirst(
          RegExp(r'### Hosting\n.*?(?=### Newsletter)', dotAll: true),
          '',
        ),
      );
    });

    test('drops a type heading whose last fact went', () {
      final edited = removeRuntimeArchivedFacts(
        archive,
        (fact) => titled(fact, {'Coffee order'}),
      )!;

      expect(edited, isNot(contains('## preference')));
      expect(edited, contains('## decision'));
      expect(edited, startsWith('$legacyArchiveTitle\n\n$legacyArchiveIntro'));
    });

    test('an archive left with no facts is empty', () {
      expect(removeRuntimeArchivedFacts(archive, (_) => true), isNull);
    });

    test('keeps what the user wrote outside the facts', () {
      final edited = removeRuntimeArchivedFacts(
        '$archive\n## other\nMy own note about these.\n',
        (_) => true,
      );

      expect(edited, isNotNull);
      expect(parseRuntimeMemoryArchive(edited), isEmpty);
      expect(edited, contains('My own note about these.'));
    });

    test('selecting nothing returns the text untouched', () {
      expect(
        identical(removeRuntimeArchivedFacts(archive, (_) => false), archive),
        isTrue,
      );
    });

    test('top-level user sections end fact spans and survive erasure', () {
      const note = '# My separate note\nKeep this prose\n';
      final single = buildLegacyArchive([
        _record(LegacyMemoryType.preference, 'Coffee', 'Private fact'),
      ]).memoryArchiveMarkdown;
      final source = '$single\n$note';
      final facts = parseRuntimeMemoryArchive(source);
      expect(facts.single.summary, 'Private fact');
      final edited = removeRuntimeArchivedFacts(source, (_) => true);
      expect(edited, isNotNull);
      expect(edited, endsWith(note));
      expect(edited, isNot(contains('Private fact')));
      expect(edited, isNot(contains('## preference')));
      expect(parseRuntimeMemoryArchive(edited), isEmpty);
      expect(
        removeRuntimeArchivedFacts('$note\n$source', (_) => true),
        startsWith(note),
      );
    });
  });
}
