// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import '_harness/perf_fixtures.dart';
import '_harness/perf_budgets.dart';
import '_harness/perf_world.dart';

void main() {
  for (final fixture in PerfFixture.values) {
    testWidgets('offline baseline ${fixture.name}', (tester) async {
      final records = await runPerfWorkload(tester, fixture);
      expect(records.map((r) => r['phase']), [
        'coldListeners',
        'mount',
        'streamUpdates',
      ]);
      for (final record in records) {
        expect(record['fixture'], fixture.name);
        expect(record['rowsReadDefinition'], isNotEmpty);
        final queries = record['queries']! as Map<String, int>;
        expect(queries.values, everyElement(isNonNegative));
        final builds = record['builds']! as Map<String, Map<String, int>>;
        expect(
          builds.keys,
          containsAll([
            'ChatMessageList',
            'AnimatedMessageBubble',
            'StreamingIndicator',
          ]),
        );
        expect(
          builds.values.expand((v) => v.values),
          everyElement(isNonNegative),
        );
        stdout.writeln(jsonEncode(record));
      }
      for (final record in records.take(2)) {
        expect((record['queries']! as Map)['selects'], greaterThan(0));
        expect((record['queries']! as Map)['rowsRead'], greaterThan(0));
      }
      expect(
        ((records[1]['builds']! as Map)['AnimatedMessageBubble']
            as Map)['mount'],
        greaterThan(0),
      );
      expect(
        ((records[2]['builds']! as Map)['StreamingIndicator'] as Map)['update'],
        greaterThan(0),
      );
      checkPerfBudget(fixture, records);
      if (fixture == PerfFixture.streaming500) {
        stdout.writeln(
          '500-message timing: ${jsonEncode(records[2]['timing'])}',
        );
      }
    });
  }

  testWidgets('deliberately slowed fixture breaks its budget', (tester) async {
    final records = await runPerfWorkload(tester, PerfFixture.streaming500);
    final tick = records[2]['timing']! as Map<String, Object>;
    records[2]['timing'] = {...tick, 'afterTickMaxUs': 1000001};
    expect(
      () => checkPerfBudget(PerfFixture.streaming500, records),
      throwsA(
        isA<StateError>().having(
          (error) => error.message,
          'message',
          'tick frame maximum us: 1000001 exceeds budget 1000000',
        ),
      ),
    );
  });
}
