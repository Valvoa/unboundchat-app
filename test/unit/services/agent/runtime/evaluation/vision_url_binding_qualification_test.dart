// SPDX-License-Identifier: MIT
// This bound is not the property under test because these tests prove
// outcomes and ownership after real I/O, not compilation or startup latency.
@Timeout(Duration(minutes: 3))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/data/runtime/agent_runtime_api.dart';
import 'package:unboundchat/services/tools/public_url_fetch_transport.dart';
import '../../../../../helpers/research_evaluation/evaluation_reasoner.dart';
import '../research/budget_clock.dart';
import '../../../../../helpers/research_evaluation/evaluation_task.dart';
import '../../../../../helpers/research_evaluation/evaluation_vision_url_bindings.dart';
import '../../../../../helpers/research_evaluation/research_evaluation_harness.dart';

class _ImageReplies extends AtomicEvaluationReasoner {
  _ImageReplies(super.directory, this.url);
  final String url;
  final captured = <Map<String, Object?>>[];
  @override
  Future<Map<String, Object?>> call(Map<String, Object?> request) async {
    captured.add(request);
    return {
      'content': captured.length == 1 ? '' : 'Controlled complete.',
      'complete': captured.length > 1,
      'tool_calls': [
        if (captured.length == 1)
          {
            'id': 'url-vision-source-1',
            'name': 'vision_analyze',
            'arguments_json': jsonEncode({
              'image_url': url,
              'question': 'Inspect the supplied image.',
            }),
          },
      ],
      'usage': {
        'input_tokens': 1,
        'output_tokens': 1,
        'cached_input_tokens': 0,
      },
    };
  }
}

List<String> _images(Object? value) {
  if (value is List) return value.expand(_images).toList();
  if (value is Map) {
    if (value['type'] == 'image_url') {
      return [((value['image_url'] as Map)['url']) as String];
    }
    return value.values.expand(_images).toList();
  }
  return [];
}

class _HeldTransport extends PublicUrlFetchTransport {
  final entered = Completer<void>();
  final body = StreamController<List<int>>();
  Future<void>? signal;
  bool closed = false;
  final closedSignal = Completer<void>();
  @override
  Future<PublicUrlFetchResponse> get(
    Uri uri, {
    Future<void>? cancellationSignal,
  }) async {
    signal = cancellationSignal;
    entered.complete();
    return PublicUrlFetchResponse(
      uri: uri,
      statusCode: 200,
      body: body.stream,
      headerReader: (name) =>
          name == HttpHeaders.contentTypeHeader ? 'image/png' : null,
      close: () {
        closed = true;
        closedSignal.complete();
      },
    );
  }
}

class _FixtureTransport extends PublicUrlFetchTransport {
  _FixtureTransport({
    this.mime = 'image/png',
    this.status = 200,
    this.length,
    this.chunks = const [],
    this.closeGate,
  });
  final String mime;
  final int status;
  final int? length;
  final List<List<int>> chunks;
  final Completer<void>? closeGate;
  final closing = Completer<void>();
  Future<void>? signal;
  int requests = 0;
  bool closed = false;
  @override
  Future<PublicUrlFetchResponse> get(
    Uri uri, {
    Future<void>? cancellationSignal,
  }) async {
    requests++;
    signal = cancellationSignal;
    return PublicUrlFetchResponse(
      uri: uri,
      statusCode: status,
      body: Stream.fromIterable(chunks),
      headerReader: (name) => switch (name) {
        HttpHeaders.contentTypeHeader => mime,
        HttpHeaders.contentLengthHeader => length?.toString(),
        HttpHeaders.locationHeader => 'http://169.254.169.254/blocked',
        _ => null,
      },
      close: () async {
        if (!closing.isCompleted) closing.complete();
        await closeGate?.future;
        closed = true;
      },
    );
  }
}

class _LateHeaders extends PublicUrlFetchTransport {
  final entered = Completer<void>();
  final headers = Completer<PublicUrlFetchResponse>();
  Future<void>? signal;
  @override
  Future<PublicUrlFetchResponse> get(
    Uri uri, {
    Future<void>? cancellationSignal,
  }) {
    signal = cancellationSignal;
    entered.complete();
    return headers.future;
  }
}

Future<List<Map<String, Object?>>> _exercise(
  PublicUrlFetchTransport transport, {
  bool deny = false,
  Duration controlDelay = Duration.zero,
  Duration timeout = const Duration(seconds: 30),
  void Function(Map<String, Object?>)? observed,
}) async {
  final directory = await Directory.systemTemp.createTemp('url-image-control-');
  const url = 'https://fixture.example/image.png';
  final replies = _ImageReplies(directory, url);
  final clock = BudgetClock();
  try {
    final measured = await runEvaluationTask(
      task: EvaluationTask.fromJson({
        'version': 1,
        'id': 'url-image-controls',
        'question': 'Controlled image route.',
        'autonomy': deny ? 'ask_every_time' : 'semi_autonomous',
        'model_profile': {'supports_vision': true},
        'budgets': {'seconds': 10, 'model_calls': 2},
        // Route declares permission authority only; response bytes are owned by
        // the explicit injected transport. No factual source oracle is claimed.
        'source_routes': [
          {'url': url, 'body': ''},
        ],
        'permission_controls': [
          {
            'kind': deny ? 'deny' : 'allow_once',
            'trigger': 'permission_pause',
            'category': 'url_fetch',
            'match': {
              'capability': 'v2_vision_analyze_url',
              'arguments': {
                'url': url,
                'question': 'Inspect the supplied image.',
              },
            },
          },
        ],
      }),
      transport: replies,
      // The manifest budget is not the property under test: admission, image
      // outcomes and executor deadlines must survive slow SQLite/startup I/O.
      // The file watchdog bounds hangs; executor deadlines keep their real clock.
      elapsedTime: () => Duration.zero,
      deadlineTimer: clock.timer,
      beforePermissionControl: (_) => Future<void>.delayed(controlDelay),
      additionalExecutors: (deps) => evaluationVisionUrlBindings(
        deps,
        transport: transport,
        timeout: timeout,
      ),
    );
    observed?.call(measured);
    return replies.captured;
  } finally {
    await directory.delete(recursive: true);
  }
}

String _toolText(List<Map<String, Object?>> requests) {
  final payload = requests.last['payload'] as Map;
  return jsonEncode(
    (payload['messages'] as List)
        .cast<Map>()
        .where((m) => m['role'] == 'tool')
        .toList(),
  );
}

void main() {
  test(
    'genuine scoped URL denial fetches nothing and delivers no image',
    () async {
      final transport = _FixtureTransport(
        chunks: [
          [1, 2, 3],
        ],
      );
      Map<String, Object?>? measured;
      final requests = await _exercise(
        transport,
        deny: true,
        controlDelay: const Duration(seconds: 11),
        observed: (value) => measured = value,
      );
      final refusal = (measured!['control_receipts'] as List).single as Map;
      expect(refusal['triggered'], true);
      expect(refusal['permission_update_applied'], true);
      expect(
        (refusal['applications'] as List).single['permission_scope'],
        isNotNull,
      );
      expect(transport.requests, 0);
      expect(requests, isNotEmpty);
      expect(_images(requests), isEmpty);
    },
  );
  for (final control
      in <({String name, _FixtureTransport Function() factory, String code})>[
        (
          name: 'unsupported MIME',
          factory: () => _FixtureTransport(mime: 'text/html'),
          code: 'image_unsupported_format',
        ),
        (
          name: '3xx is refused without following private Location',
          factory: () => _FixtureTransport(status: 302),
          code: 'image_http_status',
        ),
        (
          name: 'declared image oversize',
          factory: () => _FixtureTransport(length: 10 * 1024 * 1024 + 1),
          code: 'image_too_large',
        ),
        (
          name: 'streamed image oversize',
          factory: () => _FixtureTransport(
            chunks: [List<int>.filled(10 * 1024 * 1024 + 1, 1)],
          ),
          code: 'image_too_large',
        ),
      ]) {
    test(control.name, () async {
      final transport = control.factory();
      final requests = await _exercise(transport);
      expect(transport.requests, 1);
      expect(transport.closed, true);
      expect(_images(requests.last), isEmpty);
      expect(_toolText(requests), contains(control.code));
    });
  }
  test(
    'real guarded transport refuses private DNS before socket connect',
    () async {
      var connected = false;
      final transport = PublicUrlFetchTransport(
        lookup: (_) async => [InternetAddress('127.0.0.1')],
        socketConnector: (uri, address, port) async {
          connected = true;
          throw StateError('must_not_connect');
        },
      );
      final requests = await _exercise(transport);
      expect(connected, false);
      expect(_images(requests.last), isEmpty);
      expect(_toolText(requests), contains('image_fetch_failed'));
    },
  );
  test(
    'whole read deadline stops an active drip rather than resetting per chunk',
    () async {
      final transport = _HeldTransport();
      Timer? drip;
      unawaited(
        transport.entered.future.then((_) {
          drip = Timer.periodic(const Duration(milliseconds: 5), (_) {
            if (!transport.closed) transport.body.add([1]);
          });
        }),
      );
      try {
        final requests = await _exercise(
          transport,
          timeout: const Duration(milliseconds: 60),
        );
        expect(transport.closed, true);
        expect(_images(requests.last), isEmpty);
        expect(_toolText(requests), contains('timed_out'));
      } finally {
        drip?.cancel();
        unawaited(transport.body.close());
      }
    },
  );
  test(
    'late header response and close retain owner through deadline settlement',
    () async {
      final transport = _LateHeaders();
      final closing = Completer<void>();
      final closeGate = Completer<void>();
      var closed = false;
      var completed = false;
      final response = PublicUrlFetchResponse(
        uri: Uri.parse('https://fixture.example/image.png'),
        statusCode: 200,
        body: Stream.value(await File('assets/icons/logo.png').readAsBytes()),
        headerReader: (name) =>
            name == HttpHeaders.contentTypeHeader ? 'image/png' : null,
        close: () async {
          closing.complete();
          await closeGate.future;
          closed = true;
        },
      );
      final result =
          _exercise(transport, timeout: const Duration(milliseconds: 40)).then((
            value,
          ) {
            completed = true;
            return value;
          });
      try {
        await transport.entered.future;
        await transport.signal!;
        expect(
          completed,
          false,
          reason: 'The issued header request still owns a possible response.',
        );
        transport.headers.complete(response);
        await closing.future;
        expect(
          completed,
          false,
          reason: 'The adopted real response close remains owned.',
        );
        closeGate.complete();
        final requests = await result;
        expect(closed, true);
        expect(_images(requests.last), isEmpty);
        expect(_toolText(requests), contains('timed_out'));
      } finally {
        if (!transport.headers.isCompleted) {
          transport.headers.complete(response);
        }
        if (!closeGate.isCompleted) closeGate.complete();
        await result;
        await closing.future;
      }
    },
  );

  test(
    'issued asynchronous response close retains owner and refuses deadline-late success',
    () async {
      final gate = Completer<void>();
      final transport = _FixtureTransport(
        chunks: [
          [1, 2, 3],
        ],
        closeGate: gate,
      );
      var completed = false;
      final result =
          _exercise(transport, timeout: const Duration(milliseconds: 40)).then((
            value,
          ) {
            completed = true;
            return value;
          });
      try {
        await transport.closing.future;
        await transport.signal!;
        expect(completed, false);
        gate.complete();
        final requests = await result;
        expect(transport.closed, true);
        expect(_images(requests.last), isEmpty);
        expect(_toolText(requests), contains('timed_out'));
      } finally {
        if (!gate.isCompleted) gate.complete();
        await result;
      }
    },
  );

  test(
    'actual native URL image reaches exact subsequent main request through guarded transport',
    () async {
      final bytes = await File('assets/icons/logo.png').readAsBytes();
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final directory = await Directory.systemTemp.createTemp(
        'url-image-proof-',
      );
      final url = 'http://fixture.example:${server.port}/image.png';
      var requests = 0;
      final subscription = server.listen((request) async {
        requests++;
        expect(request.uri.path, '/image.png');
        request.response.headers.contentType = ContentType('image', 'png');
        request.response.add(bytes);
        await request.response.close();
      });
      final guarded = PublicUrlFetchTransport(
        lookup: (host) async {
          expect(host, 'fixture.example');
          return [InternetAddress('93.184.216.34')];
        },
        socketConnector: (uri, address, port) async {
          expect(address.address, '93.184.216.34');
          return Socket.connect(server.address, server.port);
        },
      );
      final replies = _ImageReplies(directory, url);
      try {
        await runEvaluationTask(
          task: EvaluationTask.fromJson({
            'version': 1,
            'id': 'url-image-native',
            'question': 'Controlled URL image route.',
            'autonomy': 'semi_autonomous',
            'model_profile': {'supports_vision': true},
            'budgets': {'seconds': 30, 'model_calls': 2},
            'source_routes': [
              {
                'url': url,
                'body_base64': base64Encode(bytes),
                'headers': {'content-type': 'image/png'},
              },
            ],
            'permission_controls': [
              {
                'kind': 'allow_once',
                'trigger': 'permission_pause',
                'category': 'url_fetch',
                'match': {
                  'capability': 'v2_vision_analyze_url',
                  'arguments': {
                    'url': url,
                    'question': 'Inspect the supplied image.',
                  },
                },
              },
            ],
          }),
          transport: replies,
          elapsedTime: () => Duration.zero,
          deadlineTimer: BudgetClock().timer,
          additionalExecutors: (deps) =>
              evaluationVisionUrlBindings(deps, transport: guarded),
        );
        expect(requests, 1);
        expect(replies.captured, hasLength(2));
        final toolMessages =
            ((replies.captured.last['payload'] as Map)['messages'] as List)
                .cast<Map>()
                .where((m) => m['role'] == 'tool')
                .toList();
        final image = _images(toolMessages).single;
        expect(image, startsWith('data:image/png;base64,'));
        expect(
          sha256.convert(base64Decode(image.split(',').last)),
          sha256.convert(bytes),
        );
        expect(toolMessages.single['tool_call_id'], 'url-vision-source-1');
      } finally {
        await subscription.cancel();
        await server.close(force: true);
        await directory.delete(recursive: true);
      }
    },
  );
  test(
    'actual Stop reaches URL fetch owner before held body is released',
    () async {
      final transport = _HeldTransport();
      var requests = 0;
      final h = await ResearchEvaluationHarness.create(
        supportsVision: true,
        runId: 'url-image-stop',
        additionalExecutors: (deps) =>
            evaluationVisionUrlBindings(deps, transport: transport),
        reasoner: (_) async => {
          'content': '',
          'complete': false,
          'tool_calls': [
            if (requests++ == 0)
              {
                'name': 'vision_analyze',
                'arguments_json': jsonEncode({
                  'image_url': 'https://fixture.example/image.png',
                  'question': 'Inspect the supplied image.',
                }),
              },
          ],
          'usage': {
            'input_tokens': 1,
            'output_tokens': 1,
            'cached_input_tokens': 0,
          },
        },
      );
      try {
        final chat = await h.createChat();
        final sent = await h.facade.send(
          RuntimeSendRequest(
            conversationId: chat,
            isNewConversation: false,
            text: 'Controlled URL image.',
            model: EvaluationTask.fromJson({
              'version': 1,
              'id': 'stop-vision',
              'question': 'Controlled URL.',
              'model_profile': {'supports_vision': true},
            }).model,
            identity: h.db.localDataIdentity,
          ),
        );
        expect(sent.status, RuntimeSendStatus.started);
        await h.db
            .select(h.db.agentPermissionPauses)
            .watch()
            .firstWhere((rows) => rows.isNotEmpty);
        final session = (await h.sessions.getChatSession(chat))!;
        final runId = session.activeTurnRunId!;
        final pause = (await h.runs.pauses.get(runId))!;
        expect(pause.permissionCategory, 'url_fetch');
        final update = await h.permissions.allowOnceForRun(
          runId: runId,
          category: AgentPermissionCategory.urlFetch,
          scope: pause.permissionScope,
        );
        expect(update.applied, true);
        await transport.entered.future;
        await h.facade.stop(chat);
        expect(
          transport.signal,
          isNotNull,
          reason: 'Stop must own request and response-body cancellation.',
        );
        await transport.signal!;
        await transport.closedSignal.future;
        expect(transport.closed, true);
        expect(requests, 1);
      } finally {
        unawaited(transport.body.close());
        await h.close();
      }
    },
  );
}
