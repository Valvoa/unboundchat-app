// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'r7_actor.dart';

void main() {
  test('durable boundaries require the production journal artifact', () {
    expect(matrixDurableBoundaries({}, true), isEmpty);
    expect(
      matrixDurableBoundaries({
        'addAuto': {'state': 'paired'},
      }, true),
      isEmpty,
    );
    expect(
      matrixDurableBoundaries({
        'addAuto': {
          'creation': {},
          'put': {},
          'stored': {},
          'ready': {},
          'approval': {},
          'start': {},
          'committedEvidence': {},
        },
      }, true),
      r7OwnerBoundaries.toSet(),
    );
    expect(
      matrixDurableBoundaries({
        'r7Joining': {'terminal': true},
        'addAuto': {
          'packet': {},
          'result': {},
          'hello': {},
          'submission': {},
          'committedEvidence': {},
        },
      }, false),
      r7JoinerBoundaries.toSet(),
    );
  });
  test('owner artifacts cannot stand in for joiner boundaries', () {
    expect(
      matrixDurableBoundaries({
        'addAuto': {
          'creation': {},
          'put': {},
          'stored': {},
          'ready': {},
          'approval': {},
          'start': {},
        },
      }, false),
      isEmpty,
    );
    expect(
      matrixDurableBoundaries({
        'r7Joining': {},
        'addAuto': {'packet': {}, 'result': {}, 'hello': {}, 'submission': {}},
      }, true),
      isEmpty,
    );
  });
  test('owner plan includes the runtime survivor journal for this group', () {
    Map<String, dynamic> state(String group) => {
      'addAuto': {'group': 'current'},
      'r7Survivors': {
        'plan': {
          'start': {
            'body': {'group_id': group},
          },
        },
      },
    };
    expect(matrixDurableBoundaries(state('current'), true), {'plan'});
    expect(matrixDurableBoundaries(state('older'), true), isEmpty);
    expect(matrixDurableBoundaries(state('current'), false), isEmpty);
  });
}
