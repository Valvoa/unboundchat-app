// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/runtime/web/native_web_search.dart';
import 'package:unboundchat/services/agent/runtime/web/mcp_search_provider.dart';
import 'package:unboundchat/services/tools/public_url_fetch_transport.dart';

class _Transport extends PublicUrlFetchTransport {
  _Transport(this.reply);
  final Future<PublicUrlFetchResponse> Function(Uri) reply;
  var calls = 0;
  @override
  Future<PublicUrlFetchResponse> postJson(
    Uri uri, {
    required Map<String, Object?> payload,
    Future<void>? cancellationSignal,
  }) {
    calls++;
    return reply(uri);
  }
}

String _parallel(List<Map<String, Object?>> rows) => jsonEncode({
  'jsonrpc': '2.0',
  'id': 1,
  'result': {
    'content': [
      {
        'type': 'text',
        'text': jsonEncode({'results': rows}),
      },
    ],
  },
});

PublicUrlFetchResponse _response(
  Uri uri, {
  Stream<List<int>>? body,
  FutureOr<void> Function()? close,
}) => PublicUrlFetchResponse(
  uri: uri,
  statusCode: 200,
  body: body ?? Stream.value(utf8.encode(_parallel([]))),
  headerReader: (_) => 'application/json',
  close: close ?? () {},
);

void main() {
  test(
    'late close rejection is observed after Stop without unhandled errors',
    () async {
      final errors = <Object>[];
      final stop = Completer<void>();
      final headers = Completer<PublicUrlFetchResponse>();
      final closeFinished = Completer<void>();
      final work = runZonedGuarded(() async {
        final transport = _Transport((_) => headers.future);
        final pending = NativeWebSearch(transport: transport).search(
          'query',
          backend: 'parallel_mcp',
          cancellationSignal: stop.future,
        );
        await Future<void>.delayed(const Duration(milliseconds: 5));
        stop.complete();
        final result = await pending;
        expect(result['status'], 'cancelled');
        headers.complete(
          _response(
            Uri.parse('https://search.parallel.ai/mcp'),
            close: () async {
              await Future<void>.delayed(Duration.zero);
              closeFinished.complete();
              throw StateError('untrusted close text');
            },
          ),
        );
        await closeFinished.future;
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }, (error, trace) => errors.add(error));
      await work;
      expect(errors, isEmpty);
    },
  );

  test('stream cancellation rejection is observed after Stop', () async {
    final errors = <Object>[];
    final work = runZonedGuarded(() async {
      final stream = StreamController<List<int>>(
        onCancel: () async => throw StateError('untrusted cancel text'),
      );
      stream.add(utf8.encode(_parallel([])));
      final stop = Completer<void>();
      final transport = _Transport(
        (uri) async => _response(uri, body: stream.stream),
      );
      final pending = NativeWebSearch(transport: transport).search(
        'query',
        backend: 'parallel_mcp',
        cancellationSignal: stop.future,
      );
      await Future<void>.delayed(const Duration(milliseconds: 5));
      stop.complete();
      final result = await pending;
      expect(result['status'], 'cancelled');
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }, (error, trace) => errors.add(error));
    await work;
    expect(errors, isEmpty);
  });

  test(
    'empty injected provider map retains default provider before dispatch',
    () async {
      final transport = _Transport((uri) async => _response(uri));
      final result = await NativeWebSearch(
        transport: transport,
        providers: <String, NativeSearchProvider>{},
      ).search('query', backend: 'parallel_mcp');
      expect(result['status'], 'empty');
      expect(transport.calls, 1);
    },
  );

  test(
    'nonempty MCP rows with only rejected URLs never establish empty',
    () async {
      final body = _parallel([
        {
          'title': 'Invalid',
          'url': 'javascript:alert(1)',
          'excerpts': <String>[],
        },
        {
          'title': 'Credential',
          'url': 'https://user:secret@example.com/',
          'excerpts': <String>[],
        },
      ]);
      final transport = _Transport(
        (uri) async => _response(uri, body: Stream.value(utf8.encode(body))),
      );
      final result = await NativeWebSearch(
        transport: transport,
      ).search('query', backend: 'parallel_mcp');
      expect(result['status'], 'unrecognized_response');
      expect(result['results'], isNull);
      final empty = NativeWebSearch.parse(
        _parallel([]),
        backend: 'parallel_mcp',
      );
      expect(empty['status'], 'empty');
    },
  );
}
