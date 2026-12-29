// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/domain/memory_store/memory_store.dart';

void main() {
  final rejections = <(List<MemoryOperation>, bool, String)>[
    ([], true, 'arguments_invalid'),
    (
      [const AddMemoryOperation('a'), const AddMemoryOperation('b')],
      false,
      'arguments_invalid',
    ),
    ([const AddMemoryOperation('')], true, 'arguments_missing'),
    ([const ReplaceMemoryOperation('', 'a')], true, 'arguments_missing'),
    ([const RemoveMemoryOperation('')], true, 'arguments_missing'),
    (
      [const ReplaceMemoryOperation('alpha one', '')],
      true,
      'arguments_missing',
    ),
    ([const RemoveMemoryOperation('alpha')], true, 'arguments_invalid'),
    ([const RemoveMemoryOperation('absent')], true, 'not_found'),
    (
      [
        const RemoveMemoryOperation('alpha one'),
        const RemoveMemoryOperation('alpha two'),
      ],
      true,
      'permission_denied',
    ),
    ([AddMemoryOperation(List.filled(2201, 'x').join())], true, 'too_large'),
    (
      [
        const AddMemoryOperation('third'),
        const RemoveMemoryOperation('absent'),
      ],
      true,
      'not_found',
    ),
  ];
  for (var i = 0; i < rejections.length; i++) {
    test(
      'bounded rejection $i retains cause and atomic state after retry cap',
      () {
        final (operations, batch, code) = rejections[i];
        final initial = MemoryStoreState(
          memoryEntries: ['alpha one', 'alpha two'],
        );
        final applier = MemoryBatchApplier();
        for (var attempt = 1; attempt <= 4; attempt++) {
          final result = applier.apply(
            initial,
            HermesMemoryTarget.memory,
            operations,
            isBatch: batch,
          );
          expect(result.response['error_code'], code);
          expect(result.response['failure_reason'], switch (i) {
            6 => 'memory_match_ambiguous',
            8 => 'memory_empty_store_refused',
            _ => null,
          });
          expect(result.state, same(initial));
          expect(initial.memoryEntries, ['alpha one', 'alpha two']);
          expect(result.response['retry_exhausted'] == true, attempt == 4);
        }
      },
    );
  }

  test('checks only the final batch size', () {
    final applier = MemoryBatchApplier(memoryCharLimit: 8);
    final initial = MemoryStoreState(memoryEntries: ['12345678']);
    final result = applier.apply(initial, HermesMemoryTarget.memory, [
      const AddMemoryOperation('abcd'),
      const RemoveMemoryOperation('1234'),
    ]);
    expect(result.response['success'], true);
    expect(result.state.memoryEntries, ['abcd']);
  });

  test('renders exactly like Hermes', () {
    const separator = '══════════════════════════════════════════════';
    expect(
      renderMemoryBlock(HermesMemoryTarget.memory, ['a', 'b']),
      '$separator\nMEMORY (your personal notes) [0% — 5/2,200 chars]\n'
      '$separator\na\n§\nb',
    );
    expect(renderMemoryBlock(HermesMemoryTarget.user, []), isNull);
    expect(
      renderMemoryBlock(HermesMemoryTarget.user, ['abc'], userLimit: 4),
      '$separator\nUSER PROFILE (who the user is) [75% — 3/4 chars]\n'
      '$separator\nabc',
    );
  });

  test('ambiguous and missing old text leave the state untouched', () {
    final applier = MemoryBatchApplier();
    final initial = MemoryStoreState(memoryEntries: ['alpha one', 'alpha two']);
    final ambiguous = applier.apply(initial, HermesMemoryTarget.memory, [
      const RemoveMemoryOperation('alpha'),
    ]);
    expect(ambiguous.state, same(initial));
    expect(
      ambiguous.response['error'],
      contains('matched multiple distinct entries'),
    );
    final missing = applier.apply(initial, HermesMemoryTarget.memory, [
      const RemoveMemoryOperation('missing'),
    ]);
    expect(missing.state, same(initial));
    expect(missing.response['current_entries'], initial.memoryEntries);
  });

  test('an exact match beats a substring match', () {
    final result = MemoryBatchApplier().apply(
      MemoryStoreState(memoryEntries: ['test', 'test passes']),
      HermesMemoryTarget.memory,
      [const ReplaceMemoryOperation('test', 'new')],
    );
    expect(result.state.memoryEntries, ['new', 'test passes']);
    expect(result.response['replaced_entries'], {'1': 'test'});
  });

  test('decodes both tool shapes and gives content priority', () {
    final single = MemoryToolRequest.fromJson({
      'action': 'replace',
      'old_text': 'old',
      'content': 'new',
      'new_text': 'ignored',
    });
    expect(single.target, HermesMemoryTarget.memory);
    expect(single.isBatch, false);
    expect((single.operations.single as ReplaceMemoryOperation).content, 'new');
    final batch = MemoryToolRequest.fromJson({
      'target': 'user',
      'operations': [
        {'action': 'add', 'new_text': '  name  '},
      ],
    });
    expect(batch.target, HermesMemoryTarget.user);
    expect((batch.operations.single as AddMemoryOperation).content, 'name');
  });

  test('snapshot does not change after a write', () {
    final initial = MemoryStoreState(memoryEntries: ['old']);
    final snapshot = FrozenMemorySnapshot(initial);
    final changed = MemoryBatchApplier().apply(
      initial,
      HermesMemoryTarget.memory,
      [const ReplaceMemoryOperation('old', 'new')],
    );
    expect(changed.state.memoryEntries, ['new']);
    expect(snapshot.memoryBlock, contains('old'));
    expect(snapshot.memoryBlock, isNot(contains('new')));
  });

  test('fourth consecutive failure stops retries; success resets count', () {
    final applier = MemoryBatchApplier(memoryCharLimit: 1);
    var state = MemoryStoreState();
    for (var i = 0; i < 3; i++) {
      final failed = applier.apply(state, HermesMemoryTarget.memory, [
        const AddMemoryOperation('too long'),
      ]);
      expect(failed.response['done'], isNull);
      expect(failed.response['current_entries'], isEmpty);
    }
    final terminal = applier.apply(state, HermesMemoryTarget.memory, [
      const AddMemoryOperation('too long'),
    ]);
    expect(terminal.response['done'], true);
    final success = applier.apply(state, HermesMemoryTarget.memory, [
      const AddMemoryOperation('a'),
    ]);
    state = success.state;
    expect(
      success.response['note'],
      'Write saved. This update is complete — do not repeat it.',
    );
    final failedAgain = applier.apply(state, HermesMemoryTarget.memory, [
      const AddMemoryOperation('too long'),
    ]);
    expect(failedAgain.response['done'], isNull);
  });

  test('trims edges, skips exact duplicates, and refuses a batch wipe', () {
    final applier = MemoryBatchApplier();
    final initial = MemoryStoreState(memoryEntries: ['hello']);
    final duplicate = applier.apply(initial, HermesMemoryTarget.memory, [
      const AddMemoryOperation(' hello '),
    ], isBatch: false);
    expect(duplicate.state.memoryEntries, ['hello']);
    expect(duplicate.response['message'], contains('already exists'));
    final wipe = applier.apply(initial, HermesMemoryTarget.memory, [
      const RemoveMemoryOperation('hello'),
    ]);
    expect(wipe.response['error'], contains('Refusing to empty MEMORY.md'));
    final single = applier.apply(initial, HermesMemoryTarget.memory, [
      const RemoveMemoryOperation('hello'),
    ], isBatch: false);
    expect(single.state.memoryEntries, isEmpty);
    expect(single.response['removed_entry'], 'hello');
  });

  test('normalizes loaded entries and rolls back a later bad operation', () {
    final initial = MemoryStoreState(
      memoryEntries: ['  first  ', 'first', '', ' second '],
    );
    expect(initial.memoryEntries, ['first', 'second']);
    final result = MemoryBatchApplier().apply(
      initial,
      HermesMemoryTarget.memory,
      [
        const AddMemoryOperation('third'),
        const RemoveMemoryOperation('absent'),
      ],
    );
    expect(result.state, same(initial));
    expect(result.response['success'], false);
  });

  test('keeps similar but distinct entries, as Hermes does', () {
    final result = MemoryBatchApplier().apply(
      MemoryStoreState(memoryEntries: ['Use dark mode.']),
      HermesMemoryTarget.memory,
      [const AddMemoryOperation('Use dark mode')],
    );
    expect(result.state.memoryEntries, ['Use dark mode.', 'Use dark mode']);
  });

  test('batch responses with replaced entries are JSON-encodable', () {
    final applier = MemoryBatchApplier();
    final initial = MemoryStoreState(memoryEntries: ['alpha', 'beta']);
    final result = applier.apply(initial, HermesMemoryTarget.memory, [
      const ReplaceMemoryOperation('alpha', 'gamma'),
      const RemoveMemoryOperation('beta'),
    ]);
    expect(result.response['success'], true);
    final decoded = jsonDecode(jsonEncode(result.response)) as Map;
    expect(decoded['replaced_entries'], {'1': 'alpha'});
    expect(decoded['removed_entries'], {'2': 'beta'});
  });
}
