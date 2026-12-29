// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/runtime/web/native_web_search.dart';
import 'package:unboundchat/services/tools/public_url_fetch_transport.dart';

class _McpTransport extends PublicUrlFetchTransport {
  _McpTransport(this.reply);
  final Future<PublicUrlFetchResponse> Function(Uri, Future<void>?) reply;
  final calls = <Uri>[];
  final payloads = <Map<String, Object?>>[];

  @override
  Future<PublicUrlFetchResponse> get(
    Uri uri, {
    Future<void>? cancellationSignal,
  }) => throw StateError('MCP must use POST');

  @override
  Future<PublicUrlFetchResponse> postJson(
    Uri uri, {
    required Map<String, Object?> payload,
    Future<void>? cancellationSignal,
  }) {
    calls.add(uri);
    payloads.add(payload);
    return reply(uri, cancellationSignal);
  }
}

String _envelope(Object content, {bool isError = false}) => jsonEncode({
  'jsonrpc': '2.0',
  'id': 1,
  'result': {
    'content': [
      {'type': 'text', 'text': content},
    ],
    'isError': isError,
  },
});

String _valid(
  String backend, {
  String snippet = 'Official release notes',
}) => _envelope(
  backend == 'exa_mcp'
      ? 'Title: SQLite release\nURL: https://sqlite.org/releaselog/3_48_0.html\nHighlights: $snippet'
      : jsonEncode({
          'results': [
            {
              'title': 'SQLite release',
              'url': 'https://sqlite.org/releaselog/3_48_0.html',
              'excerpts': [snippet],
            },
          ],
        }),
);

PublicUrlFetchResponse _response(
  Uri uri,
  String body, {
  int status = 200,
  String type = 'application/json',
  void Function()? close,
}) => PublicUrlFetchResponse(
  uri: uri,
  statusCode: status,
  body: Stream.value(utf8.encode(body)),
  headerReader: (name) => name == 'content-type' ? type : null,
  close: close ?? () {},
);

void main() {
  test(
    'authentic Exa no-results response is empty without implicit fallback',
    () async {
      // Lossless JSON string keeps the authentic SSE terminal blank line.
      final body =
          jsonDecode(
                File(
                  'test/fixtures/web_search/exa_no_results.sse.json',
                ).readAsStringSync(),
              )
              as String;
      var closes = 0;
      final transport = _McpTransport(
        (uri, _) async => _response(
          uri,
          body,
          type: 'text/event-stream',
          close: () => closes++,
        ),
      );
      final result = await NativeWebSearch(
        transport: transport,
      ).search('no match');
      expect(result['backend'], 'exa_mcp');
      expect(result['status'], 'empty');
      expect(result['results'], isEmpty);
      expect(transport.calls, hasLength(1));
      expect(closes, 1);
    },
  );

  test(
    'Exa empty recognition preserves error and malformed-response refusals',
    () async {
      const text = 'No search results found. Please try a different query.';
      for (final body in [
        _envelope(''),
        _envelope('$text\nProvider failed.'),
        _envelope('$text\nTitle: Broken\nURL:'),
        _envelope(text).replaceFirst('"id":1', '"id":2'),
      ]) {
        final transport = _McpTransport((uri, _) async => _response(uri, body));
        expect(
          (await NativeWebSearch(
            transport: transport,
          ).search('no match'))['status'],
          'unrecognized_response',
        );
        expect(transport.calls, hasLength(1));
      }
      final error = _McpTransport(
        (uri, _) async => _response(uri, _envelope(text, isError: true)),
      );
      expect(
        (await NativeWebSearch(transport: error).search('no match'))['status'],
        'provider_error',
      );
      expect(error.calls, hasLength(1));
    },
  );

  test(
    'omitted backend sends one guarded Exa POST and never falls back implicitly',
    () async {
      final transport = _McpTransport(
        (uri, _) async => _response(uri, _valid('exa_mcp')),
      );
      final search = NativeWebSearch(transport: transport);
      final result = await search.search('release');
      expect(NativeWebSearch.defaultBackend, 'exa_mcp');
      expect(result['backend'], 'exa_mcp');
      expect(result['status'], 'ok');
      expect(transport.calls.map((u) => u.host), ['mcp.exa.ai']);
      final failed = _McpTransport(
        (uri, _) async => _response(uri, '', status: 503),
      );
      expect(
        (await NativeWebSearch(transport: failed).search('release'))['status'],
        'http_error',
      );
      expect(failed.calls.map((u) => u.host), ['mcp.exa.ai']);
    },
  );
  test(
    'explicit provider fallback makes at most two requests with truthful provenance',
    () async {
      for (final secondaryStatus in [200, 503]) {
        var closes = 0;
        final transport = _McpTransport(
          (uri, _) async => _response(
            uri,
            _valid('parallel_mcp'),
            status: uri.host == 'mcp.exa.ai' ? 503 : secondaryStatus,
            close: () => closes++,
          ),
        );
        final result = await NativeWebSearch(transport: transport).search(
          'release',
          backend: 'exa_mcp',
          fallbackBackend: 'parallel_mcp',
        );
        expect(transport.calls.map((uri) => uri.host), [
          'mcp.exa.ai',
          'search.parallel.ai',
        ]);
        expect(result['backend'], 'parallel_mcp');
        expect(result['status'], secondaryStatus == 200 ? 'ok' : 'http_error');
        expect(closes, 2);
      }
    },
  );

  test(
    'successful primary and invalid fallback pairs dispatch no fallback',
    () async {
      final transport = _McpTransport(
        (uri, _) async => _response(uri, _valid('exa_mcp')),
      );
      final search = NativeWebSearch(transport: transport);
      expect(
        (await search.search(
          'release',
          backend: 'exa_mcp',
          fallbackBackend: 'parallel_mcp',
        ))['status'],
        'ok',
      );
      expect(transport.calls, hasLength(1));
      for (final fallback in [
        'exa_mcp',
        'bing_rss',
        'duckduckgo_lite',
        'unknown',
      ]) {
        expect(
          (await search.search(
            'release',
            backend: 'exa_mcp',
            fallbackBackend: fallback,
          ))['status'],
          'invalid_arguments',
        );
      }
      expect(transport.calls, hasLength(1));
    },
  );

  test(
    'fallback cannot reset elapsed deadline after synchronous primary delay',
    () async {
      var closes = 0;
      final transport = _McpTransport((uri, _) async {
        final clock = Stopwatch()..start();
        while (clock.elapsedMilliseconds < 60) {}
        return _response(uri, '', status: 503, close: () => closes++);
      });
      final result = await NativeWebSearch(
        transport: transport,
        totalTimeout: const Duration(milliseconds: 20),
      ).search('release', backend: 'exa_mcp', fallbackBackend: 'parallel_mcp');
      expect(result['status'], 'timed_out');
      expect(result, isNot(contains('results')));
      expect(transport.calls, hasLength(1));
      expect(closes, 1);
    },
  );

  for (final backend in ['exa_mcp', 'parallel_mcp']) {
    group(backend, () {
      test(
        'JSON and SSE preserve backend and scope without claiming page evidence',
        () {
          for (final body in [
            _valid(backend),
            'event: message\ndata: ${_valid(backend)}\n\n',
          ]) {
            final result = NativeWebSearch.parse(body, backend: backend);
            expect(result['status'], 'ok');
            expect(result['backend'], backend);
            expect(result['evidence_scope'], 'search_result_metadata_only');
            expect(
              (result['results'] as List).single,
              containsPair('url', 'https://sqlite.org/releaselog/3_48_0.html'),
            );
          }
        },
      );

      test(
        'malformed envelopes and unknown tool text cannot claim empty evidence',
        () async {
          for (final body in [
            '{',
            'data: {\n\n',
            '{}',
            _envelope('unrecognized output'),
          ]) {
            var closes = 0;
            final transport = _McpTransport(
              (uri, _) async => _response(uri, body, close: () => closes++),
            );
            final result = await NativeWebSearch(
              transport: transport,
            ).search('release', backend: backend);
            expect(result['status'], 'unrecognized_response', reason: body);
            expect(result, isNot(contains('results')));
            expect(closes, 1);
            expect(transport.calls, hasLength(1));
          }
        },
      );

      test(
        'MCP tool error is a failure even when text contains a plausible URL',
        () async {
          final transport = _McpTransport(
            (uri, _) async => _response(
              uri,
              _envelope(
                'Title: Fake\nURL: https://example.org\nHighlights: unavailable',
                isError: true,
              ),
            ),
          );
          final result = await NativeWebSearch(
            transport: transport,
          ).search('release', backend: backend);
          expect(result['status'], 'provider_error');
          expect(result, isNot(contains('results')));
        },
      );

      test(
        'HTTP failures and challenge HTML close once with no implicit request',
        () async {
          for (final status in [429, 503, 200]) {
            var closes = 0;
            final transport = _McpTransport(
              (uri, _) async => _response(
                uri,
                '<form id="challenge-form"></form>',
                status: status,
                type: 'text/html',
                close: () => closes++,
              ),
            );
            final result = await NativeWebSearch(
              transport: transport,
            ).search('release', backend: backend);
            expect(
              result['status'],
              status == 503
                  ? 'http_error'
                  : status == 200
                  ? 'unsupported_response'
                  : 'blocked',
            );
            expect(result['backend'], backend);
            expect(result, isNot(contains('results')));
            expect(closes, 1);
            expect(transport.calls, hasLength(1));
          }
        },
      );

      test(
        'body budget and invalid UTF8 fail without publishing partial results',
        () async {
          for (final bytes in [
            List<int>.filled(512 * 1024 + 1, 32),
            [0xff],
          ]) {
            var closes = 0;
            final transport = _McpTransport(
              (uri, _) async => PublicUrlFetchResponse(
                uri: uri,
                statusCode: 200,
                body: Stream.value(bytes),
                headerReader: (_) => 'application/json',
                close: () => closes++,
              ),
            );
            final result = await NativeWebSearch(
              transport: transport,
            ).search('release', backend: backend);
            expect(
              result['status'],
              bytes.length > 1 ? 'oversized' : 'unrecognized_response',
            );
            expect(result, isNot(contains('results')));
            expect(closes, 1);
          }
        },
      );

      test('Unicode snippets clip on code points below tool output budget', () {
        final result = NativeWebSearch.parse(
          _valid(backend, snippet: '😀' * 20000),
          backend: backend,
        );
        expect(result['status'], 'ok');
        expect(utf8.encode(jsonEncode(result)).length, lessThan(32768));
        expect(jsonEncode(result), isNot(contains('\uFFFD')));
        expect(result['truncated'], true);
      });

      test('Stop during stalled body retires owned response', () async {
        final stop = Completer<void>();
        final body = StreamController<List<int>>();
        var closes = 0;
        final transport = _McpTransport((uri, _) async {
          scheduleMicrotask(stop.complete);
          return PublicUrlFetchResponse(
            uri: uri,
            statusCode: 200,
            body: body.stream,
            headerReader: (_) => 'application/json',
            close: () => closes++,
          );
        });
        final result = await NativeWebSearch(transport: transport).search(
          'release',
          backend: backend,
          fallbackBackend: backend == 'exa_mcp' ? 'parallel_mcp' : 'exa_mcp',
          cancellationSignal: stop.future,
        );
        expect(result['status'], 'cancelled');
        expect(result, isNot(contains('results')));
        expect(closes, 1);
        await body.close();
      });

      test(
        'late transport response is closed after whole deadline expires',
        () async {
          final pending = Completer<PublicUrlFetchResponse>();
          var closes = 0;
          final transport = _McpTransport((_, _) => pending.future);
          final result = await NativeWebSearch(
            transport: transport,
            totalTimeout: const Duration(milliseconds: 20),
          ).search('release', backend: backend);
          expect(result['status'], 'timed_out');
          pending.complete(
            _response(
              transport.calls.single,
              _valid(backend),
              close: () => closes++,
            ),
          );
          await Future<void>.delayed(Duration.zero);
          expect(closes, 1);
        },
      );

      test(
        'deadline includes response close and cannot publish expired evidence',
        () async {
          var closes = 0;
          final transport = _McpTransport(
            (uri, _) async => _response(
              uri,
              _valid(backend),
              close: () {
                closes++;
                final clock = Stopwatch()..start();
                while (clock.elapsedMilliseconds < 60) {}
              },
            ),
          );
          final result =
              await NativeWebSearch(
                transport: transport,
                totalTimeout: const Duration(milliseconds: 20),
              ).search(
                'release',
                backend: backend,
                fallbackBackend: backend == 'exa_mcp'
                    ? 'parallel_mcp'
                    : 'exa_mcp',
              );
          expect(result['status'], 'timed_out');
          expect(result, isNot(contains('results')));
          expect(transport.calls, hasLength(1));
          expect(closes, 1);
        },
      );

      test('preexisting Stop dispatches no request', () async {
        final transport = _McpTransport(
          (uri, _) async => _response(uri, _valid(backend)),
        );
        final stop = Completer<void>()..complete();
        final result = await NativeWebSearch(transport: transport).search(
          'release',
          backend: backend,
          fallbackBackend: backend == 'exa_mcp' ? 'parallel_mcp' : 'exa_mcp',
          cancellationSignal: stop.future,
        );
        expect(result['status'], 'cancelled');
        expect(transport.calls, isEmpty);
      });
    });
  }
}
