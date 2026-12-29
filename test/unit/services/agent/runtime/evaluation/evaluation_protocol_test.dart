// SPDX-License-Identifier: MIT
// Protocol conformance, not autonomous reasoning measurement.
import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/agent_run_lifecycle.dart';
import 'package:unboundchat/services/api/openrouter/openrouter_client.dart';
import 'package:unboundchat/services/tools/public_url_fetch_transport.dart';

import '../../../../../helpers/research_evaluation/evaluation_reasoner.dart';
import '../../../../../helpers/research_evaluation/evaluation_task.dart';
import '../../../../../helpers/research_evaluation/evaluation_deadlines.dart';

Map<String, Object?> envelope({
  String run = 'synthetic',
  Object? payload = const {'content': 'ok', 'complete': true, 'tool_calls': []},
}) => {
  'version': 1,
  'run_id': run,
  'sequence': 1,
  'operation': 'model_response',
  'payload': payload,
};
Map<String, Object?> request() => {
  'version': 1,
  'run_id': 'synthetic',
  'sequence': 1,
  'operation': 'model_request',
  'payload': {'messages': [], 'tools': []},
};

Future<void> untilFile(File file) async {
  final elapsed = Stopwatch()..start();
  while (!await file.exists()) {
    if (elapsed.elapsed > evaluationFixtureWait) {
      throw TimeoutException('protocol_fixture_deadline');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

void main() {
  late Directory directory;
  late AtomicEvaluationReasoner bridge;
  setUp(() async {
    directory = await Directory.systemTemp.createTemp('evaluation-protocol-');
    bridge = AtomicEvaluationReasoner(
      directory,
      timeout: evaluationFixtureWait,
    );
  });
  tearDown(() => directory.delete(recursive: true));

  test('atomic exchange preserves IDs and complete response', () async {
    final pending = bridge.call(request());
    await untilFile(File('${directory.path}/model-000001.request.json'));
    await bridge.publish('model-000001.response.json', envelope());
    expect((await pending)['content'], 'ok');
    expect(
      await File('${directory.path}/model-000001.response.json.tmp').exists(),
      isFalse,
    );
  });
  test('atomic exchange survives a scheduled producer gap', () async {
    final observed = expectLater(
      bridge.call(request()),
      completion(containsPair('content', 'ok')),
    );
    await untilFile(File('${directory.path}/model-000001.request.json'));
    // A loaded shard can deschedule the response producer for longer than the
    // old 100 ms guard. This delay injects that fault; file existence, above,
    // proves admission before we hold the producer.
    await Future<void>.delayed(const Duration(milliseconds: 250));
    await bridge.publish('model-000001.response.json', envelope());
    await observed;
  });
  Map<String, Object?> retirement({String run = 'synthetic'}) => {
    'version': 1,
    'run_id': run,
    'operation': 'reasoner_terminal',
    'payload': {'fatal': true, 'failure': 'synthetic_deadline'},
  };
  test('retired reasoner refuses retries before request publication', () async {
    await bridge.publish('reasoner-terminal.json', retirement());
    await expectLater(
      bridge.call(request()),
      throwsA(isA<EvaluationReasonerTerminated>()),
    );
    expect(
      await File('${directory.path}/model-000001.request.json').exists(),
      isFalse,
    );
  });
  test('reasoner retirement settles current wait immediately', () async {
    final observed = expectLater(
      bridge.call(request()),
      throwsA(isA<EvaluationReasonerTerminated>()),
    );
    await untilFile(File('${directory.path}/model-000001.request.json'));
    await bridge.publish('reasoner-terminal.json', retirement());
    await observed;
  });
  test('committed final response wins over reasoner retirement', () async {
    final pending = bridge.call(request());
    await untilFile(File('${directory.path}/model-000001.request.json'));
    await bridge.publish('model-000001.response.json', envelope());
    await bridge.publish('reasoner-terminal.json', retirement());
    expect((await pending)['content'], 'ok');
  });
  test(
    'foreign retirement fails closed without exposing supplied failure',
    () async {
      await bridge.publish(
        'reasoner-terminal.json',
        retirement(run: 'another'),
      );
      await expectLater(
        bridge.call(request()),
        throwsA(
          isA<EvaluationReasonerTerminated>().having(
            (e) => e.code,
            'safe code',
            'evaluation_reasoner_terminal_identity',
          ),
        ),
      );
    },
  );
  test('foreign run response is refused', () async {
    final observed = expectLater(bridge.call(request()), throwsStateError);
    await untilFile(File('${directory.path}/model-000001.request.json'));
    await bridge.publish(
      'model-000001.response.json',
      envelope(run: 'other-chat'),
    );
    await observed;
  });
  test('stale prior response is refused before publishing a request', () async {
    await bridge.publish('model-000001.response.json', envelope());
    await expectLater(bridge.call(request()), throwsStateError);
    expect(
      await File('${directory.path}/model-000001.request.json').exists(),
      isFalse,
    );
  });
  test('malformed JSON does not expose response bytes in exception', () async {
    final pending = bridge.call(request());
    final observed = expectLater(
      pending,
      throwsA(
        isA<FormatException>().having(
          (e) => e.message,
          'safe code',
          'evaluation_response_json',
        ),
      ),
    );
    await untilFile(File('${directory.path}/model-000001.request.json'));
    await File(
      '${directory.path}/model-000001.response.json',
    ).writeAsString('{synthetic-private-response');
    await observed;
  });
  test('missing response has a bounded deadline', () async {
    // Only this negative control needs a short deadline; it has no producer.
    final missing = AtomicEvaluationReasoner(
      directory,
      timeout: const Duration(milliseconds: 100),
    );
    await expectLater(
      missing.call(request()),
      throwsA(isA<TimeoutException>()),
    );
  });
  test(
    'model bridge cancellation settles an indefinitely pending reasoner',
    () async {
      final pending = Completer<Map<String, Object?>>();
      final entered = Completer<void>();
      final service = EvaluationModelService(
        runId: 'cancel',
        reasoner: (_) {
          entered.complete();
          return pending.future;
        },
      );
      final token = CancelToken();
      final observed = expectLater(
        service
            .streamMessage(
              modelId: 'own',
              messages: const [ChatMessage(role: 'user', content: 'Synthetic')],
              cancelToken: token,
            )
            .drain<void>(),
        throwsA(isA<AgentRunCancelledException>()),
      );
      await entered.future;
      token.cancel();
      await observed.timeout(evaluationFixtureWait);
    },
  );
  test(
    'unavailable paid endpoint cannot escape frozen source boundary',
    () async {
      final source = FrozenSourceTransport([], []);
      await expectLater(
        source.get(Uri.parse('https://openrouter.ai/api/v1/chat/completions')),
        throwsA(isA<SocketException>()),
      );
      expect(source.receipts, isEmpty);
    },
  );
  test(
    'held frozen response is retired by production cancellation signal',
    () async {
      final source = FrozenSourceTransport(
        [
          {'url': 'https://example.org/source', 'body': 'synthetic'},
        ],
        [
          {
            'boundary': 'source',
            'source_index': 0,
            'attempt': 1,
            'kind': 'hold',
          },
        ],
      );
      final stop = Completer<void>();
      final observed = expectLater(
        source.get(
          Uri.parse('https://example.org/source'),
          cancellationSignal: stop.future,
        ),
        throwsA(isA<PublicUrlFetchCancelled>()),
      );
      stop.complete();
      await observed.timeout(evaluationFixtureWait);
    },
  );
  test('unknown fault kind never silently runs a nominal task', () {
    expect(
      () => EvaluationTask.fromJson({
        'version': 1,
        'id': 'bad',
        'question': 'Synthetic',
        'fault_schedule': [
          {
            'boundary': 'source',
            'source_index': 0,
            'attempt': 1,
            'kind': 'not_implemented',
          },
        ],
      }),
      throwsFormatException,
    );
  });
  test('zero model budget is refused before any runtime creation', () {
    expect(
      () => EvaluationTask.fromJson({
        'version': 1,
        'id': 'budget',
        'question': 'Synthetic',
        'budgets': {'model_calls': 0},
      }),
      throwsFormatException,
    );
  });
}
