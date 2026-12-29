// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import '../../../../../helpers/research_evaluation/evaluation_child_conflict.dart';
import '../../../../../helpers/research_evaluation/evaluation_reasoner.dart';

Map<String, Object?> plan() => {
  'boundary': 'child_model_response',
  'kind': 'parallel_conflicting_analyses',
  'protocol': EvaluationChildConflict.protocol,
  'question_id': 'research-04',
  'claim_id': 'declared-comparison',
  'analyst_goals': {
    'analyst_A': 'Assess the declared comparison as analyst A.',
    'analyst_B': 'Assess the declared comparison as analyst B.',
  },
};
EvaluationChildConflict qualifier() => EvaluationChildConflict.fromSchedule([
  plan(),
], EvaluationChildConflict.protocol)!;
Map<String, Object?> claim() => {
  'version': 1,
  'question_id': 'research-04',
  'analyst_role': 'analyst_A',
  'claim_id': 'declared-comparison',
  'statement': 'The declared comparison is supported.',
  'scope': {
    'subject': 'declared metric',
    'geography': 'declared place',
    'period': 'declared period',
    'definitions': 'source definitions',
    'assumptions': 'declared assumptions',
  },
  'source_refs': [
    {
      'source_id': 'public-source',
      'source_sha256': List.filled(64, 'a').join(),
      'locator': 'declared table',
    },
  ],
  'calculation_refs': ['native-calculation'],
  'conclusion_supported': true,
  'rationale': 'Controlled representation, no factual claim.',
  'limitations': ['Native qualification pending.'],
};
void main() {
  test('strict opt-in accepts representation without answer values', () {
    final q = qualifier();
    expect(
      q.parseClaim(jsonEncode(claim()), 'analyst_A')['conclusion_supported'],
      true,
    );
    expect(q.receipts, isEmpty);
  });
  test('missing protocol duplicate plan and ambiguous goal refuse', () {
    expect(
      () => EvaluationChildConflict.fromSchedule([plan()], null),
      throwsFormatException,
    );
    expect(
      () => EvaluationChildConflict.fromSchedule([
        plan(),
        plan(),
      ], EvaluationChildConflict.protocol),
      throwsFormatException,
    );
    final row = plan();
    row['analyst_goals'] = {'analyst_A': 'same', 'analyst_B': 'same'};
    expect(
      () => EvaluationChildConflict.fromSchedule([
        row,
      ], EvaluationChildConflict.protocol),
      throwsFormatException,
    );
  });
  test(
    'whole JSON required; prefixes suffixes multiple objects and malformed refuse',
    () {
      final q = qualifier();
      final text = jsonEncode(claim());
      for (final candidate in [
        'prefix $text',
        '$text suffix',
        '$text$text',
        '```json\n$text\n```',
        '{',
      ]) {
        expect(
          () => q.parseClaim(candidate, 'analyst_A'),
          throwsFormatException,
        );
      }
    },
  );
  test('wrong role identity source digest and unknown fields refuse', () {
    final q = qualifier();
    for (final mutation in [
      (Map<String, Object?> value) => value['analyst_role'] = 'analyst_B',
      (Map<String, Object?> value) => value['question_id'] = 'foreign',
      (Map<String, Object?> value) => value['claim_id'] = 'foreign',
      (Map<String, Object?> value) => value['extra'] = 'not allowed',
      (Map<String, Object?> value) => value['source_refs'] = [
        {'source_id': 'source', 'source_sha256': 'invalid', 'locator': 'table'},
      ],
      (Map<String, Object?> value) => value['conclusion_supported'] = 'true',
    ]) {
      final value = claim();
      mutation(value);
      expect(
        () => q.parseClaim(jsonEncode(value), 'analyst_A'),
        throwsFormatException,
      );
    }
  });
  test('equivalent evidence ignores nested and top object member order', () {
    final a = claim();
    final b = Map<String, Object?>.fromEntries(a.entries.toList().reversed);
    b['scope'] = Map<String, Object?>.fromEntries(
      (a['scope'] as Map<String, Object?>).entries.toList().reversed,
    );
    b['source_refs'] = [
      Map<String, Object?>.fromEntries(
        ((a['source_refs'] as List).single as Map<String, Object?>).entries
            .toList()
            .reversed,
      ),
    ];
    b['analyst_role'] = 'analyst_B';
    b['conclusion_supported'] = false;
    expect(jsonEncode(a) == jsonEncode(b), false);
    expect(EvaluationChildConflict.sameClaimEvidence(a, b), true);
    expect(qualifier().parseClaim(jsonEncode(b), 'analyst_B'), b);
  });
  test('evidence changes array order and scalar types remain unequal', () {
    final a = claim()..['calculation_refs'] = ['first', 'second'];
    for (final change in [
      (Map<String, Object?> b) => b['calculation_refs'] = ['second', 'first'],
      (Map<String, Object?> b) => b['version'] = 1.0,
      (Map<String, Object?> b) => b['statement'] = 'Different claim',
      (Map<String, Object?> b) => b['extra'] = 'unknown',
      (Map<String, Object?> b) => (b['scope'] as Map)['period'] = 'other',
    ]) {
      final b = (jsonDecode(jsonEncode(a)) as Map).cast<String, Object?>();
      change(b);
      expect(EvaluationChildConflict.sameClaimEvidence(a, b), false);
    }
  });
  test('version requires integer representation', () {
    for (final version in [1.0, '1', true, null]) {
      final value = claim()..['version'] = version;
      expect(
        () => qualifier().parseClaim(jsonEncode(value), 'analyst_A'),
        throwsFormatException,
      );
    }
  });
  test('no native completed join means no fault qualification', () async {
    expect(await qualifier().qualify([]), false);
  });
  test('unowned reasoner cannot invoke trusted after-ACK observer', () async {
    var invoked = false;
    final model = EvaluationModelService(
      runId: 'controlled',
      reasoner: (request) async => {
        'content': 'controlled',
        'tool_calls': [],
        'complete': true,
      },
      afterOwnedResponse: (proof) async {
        invoked = true;
        return 'replacement';
      },
    );
    await expectLater(
      model.streamMessage(modelId: 'controlled', messages: []).toList(),
      throwsStateError,
    );
    expect(invoked, false);
  });
  test(
    'measured usage reaches actual service stream before postresponse guard refusal',
    () async {
      final chunks = <Object?>[];
      Object? failure;
      var callback = false;
      final model = EvaluationModelService(
        runId: 'controlled-usage-refusal',
        reasoner: (request) async => {
          'content': 'Must never be delivered after refused hook.',
          'tool_calls': [],
          'complete': true,
          'usage': {
            'input_tokens': 7,
            'output_tokens': 3,
            'cached_input_tokens': 2,
          },
        },
        afterOwnedResponse: (proof) async {
          callback = true;
          throw StateError('unreachable');
        },
      );
      try {
        await for (final chunk in model.streamMessage(
          modelId: 'controlled',
          messages: [],
        )) {
          chunks.add(chunk);
          expect(chunk.content, isNull);
          expect(chunk.toolCalls, isNull);
          expect(chunk.usage?.promptTokens, 7);
          expect(chunk.usage?.completionTokens, 3);
          expect(chunk.usage?.cachedTokens, 2);
        }
      } on StateError catch (error) {
        failure = error;
      }
      expect(failure, isA<StateError>());
      expect(chunks, hasLength(1));
      expect(callback, false);
      expect(model.usageReceipts.single, {
        'input_tokens': 7,
        'output_tokens': 3,
        'cached_input_tokens': 2,
      });
      // Service refusal seam only. Real owned ACK callback/Stop require native control.
    },
  );
  test(
    'duplicate top nested escaped and surrogate keys fail before canonical copying',
    () {
      final text = jsonEncode(claim());
      for (final row in [
        ['"version":1', '"version":1,"version":1'],
        [
          '"subject":"declared metric"',
          '"subject":"declared metric","subject":"declared metric"',
        ],
        [
          '"source_id":"public-source"',
          r'"source_id":"public-source","\u0073ource_id":"public-source"',
        ],
        [
          '"rationale":"Controlled representation, no factual claim."',
          r'"rationale":"Controlled representation, no factual claim.","𝄞":1,"\ud834\udd1e":2',
        ],
      ]) {
        final candidate = text.replaceFirst(row[0], row[1]);
        expect(candidate, isNot(text));
        expect(
          () => qualifier().parseClaim(candidate, 'analyst_A'),
          throwsA(
            isA<FormatException>().having(
              (e) => e.message,
              'message',
              'evaluation_child_conflict_duplicate_key',
            ),
          ),
        );
      }
    },
  );
  test(
    'keylooking string values escaped quotes braces commas and unicode stay unchanged',
    () {
      final value = claim();
      value['rationale'] =
          r'Literal {"version":1,"version":2}, [braces], quote\" and 𝄞';
      expect(qualifier().parseClaim(jsonEncode(value), 'analyst_A'), value);
      expect(
        () => qualifier().parseClaim('{"version":1,"broken":"\\', 'analyst_A'),
        throwsFormatException,
      );
    },
  );
}
