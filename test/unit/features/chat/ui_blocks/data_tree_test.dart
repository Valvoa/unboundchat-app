// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block_state.dart';
import 'data_blocks_test.dart' show fixture, parse, rejects;

Map<String, dynamic> chain(int depth) => {
  'label': 'level $depth',
  if (depth > 1) 'children': [chain(depth - 1)],
};

void main() {
  for (final field in ['title', 'nodes']) {
    test('tree requires typed $field', () {
      rejects(
        fixture('files')..remove(field),
        UiBlockInvalidReason.missingField,
      );
      rejects(
        fixture('files')..[field] = false,
        UiBlockInvalidReason.wrongType,
      );
    });
  }
  test('tree accepts six levels and rejects seven without truncating', () {
    expect(
      (parse(fixture('files')..['nodes'] = [chain(6)]) as UiTreeBlock).allNodes,
      hasLength(6),
    );
    rejects(
      fixture('files')..['nodes'] = [chain(7)],
      UiBlockInvalidReason.tooMany,
    );
  });
  test('tree counts all branches together; accepts 120 and rejects 121', () {
    final branch = {
      'label': 'root',
      'children': List.generate(119, (i) => {'label': 'file $i'}),
    };
    expect(
      (parse(fixture('files')..['nodes'] = [branch]) as UiTreeBlock).allNodes,
      hasLength(120),
    );
    rejects(
      fixture('files')
        ..['nodes'] = [
          branch,
          {'label': '121st'},
        ],
      UiBlockInvalidReason.tooMany,
    );
    rejects(
      fixture('files')..['nodes'] = List.filled(121, {'label': 'file'}),
      UiBlockInvalidReason.tooMany,
    );
    rejects(fixture('files')..['nodes'] = [], UiBlockInvalidReason.outOfRange);
  });
  test('tree expansion depth is an integer from zero through six', () {
    final defaults = parse(fixture('files')) as UiTreeBlock;
    expect(defaults.expanded, 2);
    expect(defaults.mono, isTrue);
    for (var i = 0; i <= 6; i++) {
      expect(
        (parse(fixture('files')..['expanded'] = i) as UiTreeBlock).expanded,
        i,
      );
    }
    for (final value in [-1, 7]) {
      rejects(
        fixture('files')..['expanded'] = value,
        UiBlockInvalidReason.outOfRange,
      );
    }
    for (final value in [1.5, '2']) {
      rejects(
        fixture('files')..['expanded'] = value,
        UiBlockInvalidReason.wrongType,
      );
    }
    expect(
      (parse(fixture('files')..['expanded'] = null) as UiTreeBlock).expanded,
      2,
    );
    rejects(fixture('files')..['mono'] = 1, UiBlockInvalidReason.wrongType);
    expect((parse(fixture('org')) as UiTreeBlock).mono, isFalse);
  });
  test('tree rejects bad nested fields and overlong text', () {
    for (final (field, cap) in [('label', 120), ('detail', 160)]) {
      expect(
        parse(
          fixture('files')
            ..['nodes'] = [
              {'label': 'file', field: '😀' * cap},
            ],
        ),
        isA<UiTreeBlock>(),
      );
      rejects(
        fixture('files')
          ..['nodes'] = [
            {'label': 'file', field: '😀' * (cap + 1)},
          ],
        UiBlockInvalidReason.outOfRange,
      );
      rejects(
        fixture('files')
          ..['nodes'] = [
            {'label': 'file', field: 1},
          ],
        UiBlockInvalidReason.wrongType,
      );
    }
    rejects(
      fixture('files')..['nodes'] = [{}],
      UiBlockInvalidReason.missingField,
    );
    rejects(
      fixture('files')..['nodes'] = [false],
      UiBlockInvalidReason.wrongType,
    );
    rejects(
      fixture('files')
        ..['nodes'] = [
          {'label': 'x', 'children': false},
        ],
      UiBlockInvalidReason.wrongType,
    );
    rejects(
      fixture('files')..['title'] = 'x' * 201,
      UiBlockInvalidReason.outOfRange,
    );
  });
  test(
    'tree state restores only branches and distinguishes absent and empty',
    () {
      final block = parse(fixture('files')) as UiTreeBlock;
      expect(
        UiBlockState.validate(block, {
          'open': [0, 1, 5, 99, -1, '2', 1],
        }),
        {
          'open': [0, 1],
        },
      );
      expect(UiBlockState.validate(block, {'open': []}), {'open': []});
      expect(UiBlockState.validate(block, {'open': false}), isEmpty);
      expect(UiBlockState.validate(block, {}), isEmpty);
      expect(
        (parse(fixture('files')..['expanded'] = 0) as UiTreeBlock).defaultOpen,
        isEmpty,
      );
      expect(block.defaultOpen, {0, 1, 6});
    },
  );
}
