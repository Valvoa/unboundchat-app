// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/runtime/web/web_extractor.dart';
import 'package:unboundchat/services/tools/public_url_fetch_transport.dart';

class _Transport extends PublicUrlFetchTransport {
  _Transport(this.handler);

  final Future<PublicUrlFetchResponse> Function(Uri uri) handler;
  final requests = <Uri>[];

  @override
  Future<PublicUrlFetchResponse> get(
    Uri uri, {
    Future<void>? cancellationSignal,
  }) {
    requests.add(uri);
    return handler(uri);
  }
}

PublicUrlFetchResponse _response(
  Uri uri,
  String body, {
  int status = 200,
  Map<String, String> headers = const {},
}) => PublicUrlFetchResponse(
  uri: uri,
  statusCode: status,
  body: Stream.value(utf8.encode(body)),
  headerReader: (name) => headers[name.toLowerCase()],
  close: () {},
);

void main() {
  test('web extract strips navigation and scripts from HTML', () async {
    final transport = _Transport(
      (uri) async => _response(
        uri,
        '<nav>Skip me</nav><h1>Title &amp; More</h1>'
        '<p>Hello <strong>world</strong>.</p>'
        '<script>while(true){}</script>',
        headers: {'content-type': 'text/html'},
      ),
    );
    final page = (await WebExtractor(
      transport: transport,
    ).extract(['https://example.com/article'])).single;

    expect(page.status, WebExtractStatus.ok);
    expect(page.content, contains('Title & More'));
    expect(page.content, contains('Hello'));
    expect(page.content, isNot(contains('Skip me')));
    expect(page.content, isNot(contains('while(true)')));
  });

  test('web extract strips result query but fetches the raw URL', () async {
    final transport = _Transport(
      (uri) async => _response(
        uri,
        '<p>Video page</p>',
        headers: {'content-type': 'text/html'},
      ),
    );
    final page = (await WebExtractor(
      transport: transport,
    ).extract(['https://example.com/watch?v=abc123'])).single;

    expect(page.status, WebExtractStatus.ok);
    expect(page.url, 'https://example.com/watch');
    expect(transport.requests, [
      Uri.parse('https://example.com/watch?v=abc123'),
    ]);
  });

  test('web extract validates every same-host redirect hop', () async {
    final transport = _Transport((uri) async {
      if (uri.path == '/start') {
        return _response(
          uri,
          '',
          status: HttpStatus.found,
          headers: {'location': 'https://example.com/article'},
        );
      }
      return _response(
        uri,
        'Redirected article',
        headers: {'content-type': 'text/plain'},
      );
    });
    final page = (await WebExtractor(
      transport: transport,
    ).extract(['https://example.com/start'])).single;

    expect(page.status, WebExtractStatus.ok);
    expect(page.content, 'Redirected article');
    expect(transport.requests.map((uri) => uri.path), ['/start', '/article']);
  });

  test('cross-host redirect requires a separate approved read', () async {
    final transport = _Transport(
      (uri) async => _response(
        uri,
        '',
        status: HttpStatus.found,
        headers: {'location': 'https://other.example/article'},
      ),
    );
    final page = (await WebExtractor(
      transport: transport,
    ).extract(['https://example.com/start'])).single;

    expect(page.status, WebExtractStatus.error);
    expect(
      page.error,
      'Redirect needs a separate approved read of https://other.example/article.',
    );
    expect(transport.requests, hasLength(1));
  });

  test(
    'invalid schemes, userinfo and localhost never reach transport',
    () async {
      final transport = _Transport((uri) async => throw StateError('sent'));
      final pages = await WebExtractor(transport: transport).extract([
        'file:///tmp/report.txt',
        'https://user@example.com/private',
        'http://localhost:8080/',
      ]);
      expect(
        pages.every((page) => page.status == WebExtractStatus.error),
        true,
      );
      expect(transport.requests, isEmpty);
    },
  );

  test('unsupported and missing content types are rejected', () async {
    final transport = _Transport(
      (uri) async => _response(
        uri,
        'binary',
        headers: uri.path == '/binary'
            ? {'content-type': 'application/octet-stream'}
            : const {},
      ),
    );
    final pages = await WebExtractor(
      transport: transport,
    ).extract(['https://example.com/binary', 'https://example.com/untyped']);
    expect(pages.every((page) => page.status == WebExtractStatus.error), true);
  });

  const ceiling = 4 * 1024 * 1024;
  const chunkSize = 65536;
  for (final size in [600000, ceiling, ceiling + 2 * chunkSize]) {
    for (final advertised in [null, 10 * ceiling]) {
      test(
        'text read size=$size advertised=$advertised respects the 4 MiB ceiling',
        () async {
          final body = 'x' * size;
          var streamedBytes = 0;
          var closed = false;
          String? spilled;
          Stream<List<int>> stream() async* {
            for (var offset = 0; offset < size; offset += chunkSize) {
              final end = (offset + chunkSize).clamp(0, size);
              streamedBytes += end - offset;
              yield utf8.encode(body.substring(offset, end));
            }
          }

          final transport = _Transport(
            (uri) async => PublicUrlFetchResponse(
              uri: uri,
              statusCode: 200,
              body: stream(),
              headerReader: (name) => switch (name.toLowerCase()) {
                'content-type' => 'text/plain',
                'content-length' => advertised?.toString(),
                _ => null,
              },
              close: () => closed = true,
            ),
          );
          final page = (await WebExtractor(
            transport: transport,
            spillWriter: (name, content, checkCurrent) async {
              checkCurrent();
              spilled = content;
              return '/workspace/source.md';
            },
          ).extract(['https://example.com/source'], charLimit: 2000)).single;

          final cut = size > ceiling;
          final admitted = size.clamp(0, ceiling);
          expect(page.status, WebExtractStatus.ok);
          expect(page.error, isNull);
          // The char window is truncated even when all source bytes were read.
          expect(page.truncated, isTrue);
          expect(
            spilled == body.substring(0, admitted),
            isTrue,
            reason: 'Spill must equal the exact admitted prefix.',
          );
          expect(page.content!.length, lessThan(3000));
          expect(page.content!.startsWith('x' * 1500), isTrue);
          expect(page.content!.contains('x' * 500), isTrue);
          expect(
            page.content!.contains(
              '${cut ? 'Partial' : 'Full'} text saved to: /workspace/source.md',
            ),
            isTrue,
          );
          expect(
            page.content!.contains('${cut ? 'Full' : 'Partial'} text saved'),
            isFalse,
          );
          expect(
            page.content!.contains(
              '$admitted ${cut ? 'admitted clean characters (partial page)' : 'total clean characters'}',
            ),
            isTrue,
          );
          // Reading one lookahead chunk detects the cut, then closes promptly.
          expect(streamedBytes, cut ? ceiling + chunkSize : size);
          expect(closed, isTrue);
          expect(transport.requests, [Uri.parse('https://example.com/source')]);
        },
      );
    }
  }

  test('network failures hide the transport error', () async {
    final transport = _Transport(
      (_) async => throw const SocketException('private network detail'),
    );
    final page = (await WebExtractor(
      transport: transport,
    ).extract(['https://example.com/private'])).single;

    expect(page.status, WebExtractStatus.error);
    expect(page.error, isNot(contains('private network detail')));
  });

  test('refused credential URL stays out of the result', () async {
    final fakeKey = ['sk', 'abcdefgh12345678'].join('-');
    final transport = _Transport(
      (_) async => throw const SocketException('private network detail'),
    );
    final page = (await WebExtractor(
      transport: transport,
    ).extract(['https://example.com/private?api_key=$fakeKey'])).single;

    expect(page.status, WebExtractStatus.error);
    expect(page.error, isNot(contains(fakeKey)));
    expect(page.url, 'https://example.com/private');
    expect(transport.requests, isEmpty);
  });
}
