// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/presentation/widgets/transcript_row_scope.dart';

void main() {
  test('fresh button and gap collections keep exact row revisions', () {
    List<Object?> inputs({int pressed = 1, int gap = 2}) => [
      [1, 'body'],
      {0: (pressed, 'sent')},
      {gap, 3},
    ];
    expect(sameTranscriptInputs(inputs(), inputs()), isTrue);
    expect(sameTranscriptInputs(inputs(), inputs(pressed: 2)), isFalse);
    expect(sameTranscriptInputs(inputs(), inputs(gap: 4)), isFalse);
    expect(
      sameTranscriptInputs(
        [
          {1, 2},
        ],
        [
          {2, 1},
        ],
      ),
      isTrue,
    );
  });

  testWidgets('layout, identical snapshots, one edit, and an older page', (
    tester,
  ) async {
    final rows = TranscriptRows();
    addTearDown(rows.dispose);
    var source = <(int, String)>[(1, 'older'), (2, 'newest')];
    var width = 400.0;
    var builds = 0;
    late StateSetter update;
    Widget render(BuildContext context, int id) {
      builds++;
      return Text(source.singleWhere((entry) => entry.$1 == id).$2);
    }

    await tester.pumpWidget(
      MaterialApp(
        home: StatefulBuilder(
          builder: (_, change) {
            update = change;
            rows.retain(source.map((entry) => entry.$1));
            return SizedBox(
              width: width,
              child: Column(
                children: [
                  for (final (id, text) in source)
                    rows.item(id, [id, text], render),
                ],
              ),
            );
          },
        ),
      ),
    );
    expect(builds, 2);
    update(() => width = 300);
    await tester.pump();
    expect(builds, 2, reason: 'constraints do not publish message changes');
    update(() => source = [...source]);
    await tester.pump();
    expect(builds, 2);
    update(() => source = [(1, 'older'), (2, 'edited')]);
    await tester.pump();
    expect(builds, 3);
    expect(find.text('edited'), findsOneWidget);
    update(() => source = [(0, 'page two'), ...source]);
    await tester.pump();
    expect(builds, 4, reason: 'paging does not rebuild retained rows');
    expect(find.text('page two'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });
}
