// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/runtime/web/native_web_search.dart';
import 'package:unboundchat/services/tools/public_url_fetch_transport.dart';

class _Transport extends PublicUrlFetchTransport {
  _Transport(this.fetch);
  final Future<PublicUrlFetchResponse> Function(Uri, Future<void>?) fetch;
  @override
  Future<PublicUrlFetchResponse> get(
    Uri uri, {
    Future<void>? cancellationSignal,
  }) => fetch(uri, cancellationSignal);
}

const _html =
    '<table><tr><td><a class="result-link" href="//duckduckgo.com/l/?uddg=https%3A%2F%2Fexample.org%2Fpaper%3Fx%3D1%26y%3D2">A &amp; B</a></td></tr></table>';
PublicUrlFetchResponse _response(
  Uri uri,
  String body, {
  int status = 200,
  String type = 'text/html',
  void Function()? closed,
}) => PublicUrlFetchResponse(
  uri: uri,
  statusCode: status,
  body: Stream.value(utf8.encode(body)),
  headerReader: (name) => name == 'content-type' ? type : null,
  close: closed ?? () {},
);

void main() {
  test(
    'synchronous body and close stalls retire response without evidence',
    () async {
      for (final phase in ['body', 'close']) {
        var closed = 0;
        Stream<List<int>> body() async* {
          if (phase == 'body') {
            final stalled = Stopwatch()..start();
            while (stalled.elapsedMilliseconds < 250) {}
          }
          yield utf8.encode(_html);
        }

        final search = NativeWebSearch(
          totalTimeout: const Duration(milliseconds: 100),
          transport: _Transport(
            (uri, signal) async => PublicUrlFetchResponse(
              uri: uri,
              statusCode: 200,
              body: body(),
              headerReader: (name) =>
                  name == 'content-type' ? 'text/html' : null,
              close: () {
                closed++;
                if (phase == 'close') {
                  final stalled = Stopwatch()..start();
                  while (stalled.elapsedMilliseconds < 250) {}
                }
              },
            ),
          ),
        );
        final result = await search.search('paper', backend: 'duckduckgo_lite');
        expect(result['status'], 'timed_out', reason: phase);
        expect(result, isNot(contains('results')), reason: phase);
        expect(closed, 1, reason: phase);
      }
    },
  );

  test(
    'synchronous transport stalls cannot publish search evidence after deadline',
    () async {
      var closed = 0;
      final search = NativeWebSearch(
        totalTimeout: const Duration(milliseconds: 20),
        transport: _Transport((uri, signal) async {
          final stalled = Stopwatch()..start();
          while (stalled.elapsedMilliseconds < 60) {}
          return _response(uri, _html, closed: () => closed++);
        }),
      );
      final result = await search.search('paper', backend: 'duckduckgo_lite');
      expect(result['status'], 'timed_out');
      expect(result, isNot(contains('results')));
      expect(closed, 1);
    },
  );

  test('DDG links are unwrapped and search metadata is explicitly scoped', () {
    final result = NativeWebSearch.parse(_html, backend: 'duckduckgo_lite');
    expect(result['status'], 'ok');
    expect(result['results'], [
      {
        'title': 'A & B',
        'url': 'https://example.org/paper?x=1&y=2',
        'description': '',
      },
    ]);
    expect(result['evidence_scope'], 'search_result_metadata_only');
  });
  test('challenge login and unknown HTML never become empty results', () {
    for (final body in [
      '<form id="challenge-form">',
      '<input name="password">',
      '<html>unrecognized</html>',
    ]) {
      expect(
        NativeWebSearch.parse(body, backend: 'duckduckgo_lite')['status'],
        isNot('empty'),
      );
    }
    expect(
      NativeWebSearch.parse(
        'No results found',
        backend: 'duckduckgo_lite',
      )['status'],
      'empty',
    );
  });
  test('legitimate CAPTCHA research result is not a challenge', () {
    final result = NativeWebSearch.parse(
      '<a class="result-link" href="https://example.org/captcha">CAPTCHA research: verify you are human</a>',
      backend: 'duckduckgo_lite',
    );
    expect(result['status'], 'ok');
  });
  test('Unicode metadata is explicitly bounded below tool clipping budget', () {
    final description = '😀' * 20000;
    final items = List.generate(
      10,
      (i) =>
          '<item><title>Result $i</title><link>https://example.org/$i</link><description>$description</description></item>',
    ).join();
    final result = NativeWebSearch.parse(
      '<rss><channel>$items</channel></rss>',
      backend: 'bing_rss',
      limit: 10,
    );
    expect(utf8.encode(jsonEncode(result)).length, lessThan(32768));
    expect(
      (result['results'] as List).every(
        (item) => (item as Map)['truncated'] == true,
      ),
      true,
    );
    expect(result['truncated'], true);
    expect(jsonEncode(result), isNot(contains('\uFFFD')));
  });
  test('RSS parses bounded unique public URLs and rejects unrelated XML', () {
    final result = NativeWebSearch.parse(
      '<rss><channel><item><title>One</title><link>https://example.org/</link><description>Snippet</description></item><item><link>file:///private</link></item></channel></rss>',
      backend: 'bing_rss',
    );
    expect(result['results'], hasLength(1));
    expect(
      () => NativeWebSearch.parse('<html/>', backend: 'bing_rss'),
      throwsFormatException,
    );
  });
  test(
    'invalid arguments and already cancelled calls cause zero requests',
    () async {
      var requests = 0;
      final search = NativeWebSearch(
        transport: _Transport((uri, signal) async {
          requests++;
          return _response(uri, _html);
        }),
      );
      expect(
        (await search.search('x', limit: 11))['status'],
        'invalid_arguments',
      );
      expect(
        (await search.search('x', backend: 'unknown'))['status'],
        'invalid_arguments',
      );
      final stop = Completer<void>()..complete();
      expect(
        (await search.search(
          'x',
          backend: 'duckduckgo_lite',
          cancellationSignal: stop.future,
        ))['status'],
        'cancelled',
      );
      expect(requests, 0);
    },
  );
  test(
    'HTTP failures never auto-request a second backend; restoration recovers',
    () async {
      var requests = 0;
      var status = 503;
      final hosts = <String>[];
      final search = NativeWebSearch(
        transport: _Transport((uri, signal) async {
          requests++;
          hosts.add(uri.host);
          return _response(uri, _html, status: status);
        }),
      );
      expect(
        (await search.search('paper', backend: 'duckduckgo_lite'))['status'],
        'http_error',
      );
      expect(requests, 1);
      status = 200;
      expect(
        (await search.search('paper', backend: 'duckduckgo_lite'))['status'],
        'ok',
      );
      expect(hosts, ['lite.duckduckgo.com', 'lite.duckduckgo.com']);
      status = 429;
      expect(
        (await search.search('paper', backend: 'duckduckgo_lite'))['status'],
        'blocked',
      );
    },
  );
  test('malformed RSS and binary are typed failures', () async {
    var type = 'application/rss+xml';
    final search = NativeWebSearch(
      transport: _Transport(
        (uri, signal) async => _response(uri, '<rss', type: type),
      ),
    );
    expect(
      (await search.search('paper', backend: 'bing_rss'))['status'],
      'unrecognized_response',
    );
    type = 'application/octet-stream';
    expect(
      (await search.search('paper', backend: 'duckduckgo_lite'))['status'],
      'unsupported_response',
    );
  });
  test('slow stream has total deadline and closes response', () async {
    var closed = false;
    final body = StreamController<List<int>>();
    final ticker = Timer.periodic(
      const Duration(milliseconds: 5),
      (_) => body.add(utf8.encode('x')),
    );
    addTearDown(() {
      ticker.cancel();
      body.close();
    });
    final search = NativeWebSearch(
      totalTimeout: const Duration(milliseconds: 40),
      transport: _Transport(
        (uri, signal) async => PublicUrlFetchResponse(
          uri: uri,
          statusCode: 200,
          body: body.stream,
          headerReader: (name) => name == 'content-type' ? 'text/html' : null,
          close: () {
            closed = true;
          },
        ),
      ),
    );
    expect(
      (await search.search('paper', backend: 'duckduckgo_lite'))['status'],
      'timed_out',
    );
    expect(closed, true);
  });
}
