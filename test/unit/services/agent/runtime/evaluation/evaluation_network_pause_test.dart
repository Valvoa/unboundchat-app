// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import '../../../../../helpers/research_evaluation/evaluation_network_pause.dart';

void main() {
  const fault = {
    'boundary': 'network',
    'kind': 'network_pause_restore',
    'at_tool_call': 1,
    'restore_after_failed_fetch': true,
    'max_retries_after_restore': 1,
  };
  test('strict v2 optin and canonical exact schedule', () {
    expect(EvaluationNetworkPause.fromSchedule([]), isNull);
    expect(
      EvaluationNetworkPause.fromSchedule([
        fault,
      ], protocol: 'global_network_pause_restore_v2'),
      isNotNull,
    );
    for (final protocol in [null, true, 'global_network_pause_restore_v1']) {
      expect(
        () => EvaluationNetworkPause.fromSchedule([fault], protocol: protocol),
        throwsFormatException,
      );
    }
    for (final changed in [
      {...fault, 'at_tool_call': true},
      {...fault, 'max_retries_after_restore': true},
      {...fault, 'max_retry': 1},
      {...fault, 'restore_after_failed_fetch': 1},
    ]) {
      expect(
        () => EvaluationNetworkPause.fromSchedule([
          changed,
        ], protocol: 'global_network_pause_restore_v2'),
        throwsFormatException,
      );
    }
    expect(
      () => EvaluationNetworkPause.fromSchedule([
        fault,
        fault,
      ], protocol: 'global_network_pause_restore_v2'),
      throwsFormatException,
    );
  });
  test(
    'missing actual delivery keeps offline and one public retry bounds batch',
    () async {
      final state = EvaluationNetworkPause();
      await state.within('first', () async {
        expect(state.egress('a'), true);
        expect(state.egress('b'), true);
      });
      state.results['first'] = 'actual delivered failure';
      state.observeMessages([
        {
          'role': 'assistant',
          'tool_call_id': 'first',
          'content': 'actual delivered failure',
        },
      ]);
      expect(state.state, 'offline');
      expect(
        () => state.observeMessages([
          {'role': 'tool', 'tool_call_id': 'first', 'content': 'forged'},
        ]),
        throwsStateError,
      );
      state.observeMessages([
        {
          'role': 'tool',
          'tool_call_id': 'first',
          'content': 'actual delivered failure',
        },
      ]);
      await state.within('retry', () async {
        expect(state.egress('a'), false);
        expect(state.egress('b'), false);
        expect(() => state.egress('a'), throwsStateError);
      });
      await state.within('another-public-retry', () async {
        expect(() => state.egress('b'), throwsStateError);
      });
      expect(state.qualified, false);
    },
  );
  test('local only task and cancelled work cannot qualify recovery', () async {
    final state = EvaluationNetworkPause();
    await state.within('local', () async {});
    state.results['local'] = 'actual local result';
    state.observeMessages([
      {
        'role': 'tool',
        'tool_call_id': 'local',
        'content': 'actual local result',
      },
    ]);
    expect(state.egresses, 0);
    expect(state.qualified, false);
    expect(state.state, 'offline');
  });
  test('swallowed nested failure cannot restore or qualify', () async {
    final state = EvaluationNetworkPause();
    await state.within('nested', () async {
      expect(state.egress('a'), true);
    }, toolName: 'execute_code');
    state.results['nested'] = 'outer result omits nested failure';
    state.observeMessages([
      {
        'role': 'tool',
        'tool_call_id': 'nested',
        'content': state.results['nested'],
      },
    ]);
    expect(state.state, 'offline');
    expect(state.qualified, false);
    expect(
      state.receipts.any(
        (row) => row['event'] == 'unsupported_nested_failure_delivery',
      ),
      true,
    );
    await state.within('later', () async {
      expect(state.egress('a'), true);
    });
  });
}
