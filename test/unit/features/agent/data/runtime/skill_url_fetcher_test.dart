// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/data/runtime/skill_url_fetcher.dart';
import 'package:unboundchat/services/tools/public_url_fetch_transport.dart';
import '../../../../../helpers/silent_error_log_capture.dart';

class _Reply {
  const _Reply(
    this.status, {
    this.body = '',
    this.headers = const {},
    this.decompressed = false,
  });
  final int status;
  final bool decompressed;
  final String body;
  final Map<String, String> headers;
}

class _FakeTransport extends PublicUrlFetchTransport {
  _FakeTransport(this.replies);

  final Map<String, _Reply> replies;
  final requested = <Uri>[];
  var closed = 0;

  @override
  Future<PublicUrlFetchResponse> get(
    Uri uri, {
    Future<void>? cancellationSignal,
  }) async {
    requested.add(uri);
    final reply = replies[uri.toString()] ?? const _Reply(404);
    return PublicUrlFetchResponse(
      uri: uri,
      statusCode: reply.status,
      isBodyDecompressed: reply.decompressed,
      body: Stream.value(utf8.encode(reply.body)),
      headerReader: (name) => reply.headers[name.toLowerCase()],
      close: () => closed++,
    );
  }
}

Matcher _fails(SkillUrlFetchFailure failure) => throwsA(
  isA<SkillUrlFetchException>().having((e) => e.failure, 'failure', failure),
);

void main() {
  group('address rules', () {
    test('accepts a public https address', () {
      expect(
        SkillUrlFetcher.parse(' https://example.com/skill.zip ').host,
        'example.com',
      );
    });

    test('refuses plain http, local hosts and embedded credentials', () {
      for (final raw in [
        'http://example.com/skill.zip',
        'https://localhost/skill.zip',
        'https://user:pw@example.com/skill.zip',
        'ftp://example.com/skill.zip',
        'not a url',
        '',
      ]) {
        expect(
          () => SkillUrlFetcher.parse(raw),
          _fails(SkillUrlFetchFailure.invalidAddress),
          reason: raw,
        );
      }
    });

    test('refuses an address that carries a key before any request', () {
      // Assembled at runtime so the repository secret scanner does not read
      // this obviously fake value as a leaked credential.
      final fakeKey = ['sk', 'or', 'v1', '0123456789abcdef' * 2].join('-');
      expect(
        () => SkillUrlFetcher.parse(
          'https://example.com/skill.zip?api_key=$fakeKey',
        ),
        _fails(SkillUrlFetchFailure.containsSecret),
      );
    });
  });

  group('download', () {
    test(
      'deadline cancels a stalled body and closes its exact response',
      () async {
        final logs = SilentErrorLogCapture()..install();
        addTearDown(logs.clear);
        final transport = _StalledTransport();
        addTearDown(() {
          unawaited(transport.body.close());
        });
        final fetcher = SkillUrlFetcher(
          transport: transport,
          timeout: const Duration(milliseconds: 30),
        );
        await expectLater(
          fetcher.fetch(Uri.parse('https://example.com/private-canary')),
          _fails(SkillUrlFetchFailure.network),
        );
        await pumpEventQueue();
        expect(transport.cancelled, isTrue);
        expect(transport.bodyCancelled, isTrue);
        expect(transport.closed, 1);
        expect(
          logs.lines,
          contains(
            allOf(
              contains('event=tools.url_fetch.timed_out'),
              contains('errorCode=operation_timed_out'),
              contains('errorRuntimeType='),
            ),
          ),
        );
        expect(logs.lines.join('\n'), isNot(contains('private-canary')));
        expect(logs.lines.join('\n'), isNot(contains('invalid_token')));
        final operationIds = logs.lines
            .map(
              (line) => RegExp(r'operationId=(\d+)').firstMatch(line)?.group(1),
            )
            .whereType<String>()
            .toSet();
        expect(operationIds, hasLength(1));
      },
    );

    test(
      'transport and body deadlines retain typed timeout diagnostics',
      () async {
        final logs = SilentErrorLogCapture()..install();
        addTearDown(logs.clear);
        for (final bodyTimeout in [false, true]) {
          logs.lines.clear();
          final transport = _TimeoutTransport(bodyTimeout: bodyTimeout);
          await expectLater(
            SkillUrlFetcher(
              transport: transport,
            ).fetch(Uri.parse('https://example.com/private-canary')),
            _fails(SkillUrlFetchFailure.network),
          );
          expect(transport.closed, bodyTimeout ? 1 : 0);
          expect(
            logs.lines,
            contains(
              allOf(
                contains('event=tools.url_fetch.timed_out'),
                contains('errorCode=operation_timed_out'),
                contains('errorRuntimeType=TimeoutException'),
              ),
            ),
          );
          expect(logs.lines.join('\n'), isNot(contains('private-canary')));
        }
      },
    );

    test('cleanup failures after the deadline remain diagnosable', () async {
      final logs = SilentErrorLogCapture()..install();
      addTearDown(logs.clear);
      for (final failClose in [false, true]) {
        logs.lines.clear();
        final transport = _StalledTransport(
          failClose: failClose,
          failCancel: !failClose,
        );
        addTearDown(() {
          unawaited(transport.body.close());
        });
        await expectLater(
          SkillUrlFetcher(
            transport: transport,
            timeout: const Duration(milliseconds: 30),
          ).fetch(Uri.parse('https://example.com/private-canary')),
          _fails(SkillUrlFetchFailure.network),
        );
        await pumpEventQueue();
        expect(transport.closed, 1);
        expect(transport.bodyCancelled, isTrue);
        expect(
          logs.lines,
          contains(
            allOf(
              contains('event=agent.runtime_hub_skill_import.failed'),
              contains('phase=response_cleanup'),
              contains('errorCode=operation_invalid_state'),
              contains('errorRuntimeType=StateError'),
            ),
          ),
        );
        expect(logs.lines.join('\n'), isNot(contains('private-canary')));
      }
    });

    test(
      'deadline before headers closes a late response without subscribing',
      () async {
        final transport = _StalledTransport(holdHeaders: true);
        addTearDown(() {
          unawaited(transport.body.close());
        });
        await expectLater(
          SkillUrlFetcher(
            transport: transport,
            timeout: const Duration(milliseconds: 30),
          ).fetch(Uri.parse('https://example.com/skill.zip')),
          _fails(SkillUrlFetchFailure.network),
        );
        transport.headers.complete();
        await pumpEventQueue();
        expect(transport.cancelled, isTrue);
        expect(transport.closed, 1);
        expect(transport.body.hasListener, isFalse);
      },
    );

    test(
      'deadline during redirect close cannot dispatch another request',
      () async {
        final transport = _StalledTransport(holdRedirectClose: true);
        addTearDown(() {
          unawaited(transport.body.close());
        });
        await expectLater(
          SkillUrlFetcher(
            transport: transport,
            timeout: const Duration(milliseconds: 30),
          ).fetch(Uri.parse('https://example.com/skill.zip')),
          _fails(SkillUrlFetchFailure.network),
        );
        transport.releaseClose.complete();
        await pumpEventQueue();
        expect(transport.requests, 1);
        expect(transport.closed, 1);
      },
    );

    test(
      'decompressed size is enforced independently of content length',
      () async {
        final transport = _FakeTransport({
          'https://example.com/small': const _Reply(
            200,
            body: 'ok',
            decompressed: true,
            headers: {'content-length': '100'},
          ),
          'https://example.com/big': const _Reply(
            200,
            body: '0123456789',
            decompressed: true,
            headers: {'content-length': '1'},
          ),
        });
        final fetcher = SkillUrlFetcher(transport: transport, maxBytes: 5);
        expect(
          utf8.decode(
            await fetcher.fetch(Uri.parse('https://example.com/small')),
          ),
          'ok',
        );
        await expectLater(
          fetcher.fetch(Uri.parse('https://example.com/big')),
          _fails(SkillUrlFetchFailure.tooLarge),
        );
        expect(transport.closed, 2);
      },
    );

    test('follows a same-host redirect and returns the bytes', () async {
      final transport = _FakeTransport({
        'https://example.com/latest': const _Reply(
          302,
          headers: {'location': '/skill/SKILL.md'},
        ),
        'https://example.com/skill/SKILL.md': const _Reply(
          200,
          body: '---\nname: demo\n---\n',
        ),
      });
      final fetcher = SkillUrlFetcher(transport: transport);

      final bytes = await fetcher.fetch(
        Uri.parse('https://example.com/latest'),
      );

      expect(utf8.decode(bytes), startsWith('---'));
      expect(transport.requested, hasLength(2));
      expect(transport.closed, 2);
    });

    test('refuses a redirect to another host', () async {
      final transport = _FakeTransport({
        'https://example.com/latest': const _Reply(
          301,
          headers: {'location': 'https://elsewhere.test/skill.zip'},
        ),
      });
      await expectLater(
        SkillUrlFetcher(
          transport: transport,
        ).fetch(Uri.parse('https://example.com/latest')),
        _fails(SkillUrlFetchFailure.redirect),
      );
      expect(transport.requested, hasLength(1));
    });

    test('stops after three redirects', () async {
      final transport = _FakeTransport({
        for (var i = 0; i < 5; i++)
          'https://example.com/$i': _Reply(
            302,
            headers: {'location': '/${i + 1}'},
          ),
      });
      await expectLater(
        SkillUrlFetcher(
          transport: transport,
        ).fetch(Uri.parse('https://example.com/0')),
        _fails(SkillUrlFetchFailure.redirect),
      );
    });

    test('reports a server error and an oversized body', () async {
      final transport = _FakeTransport({
        'https://example.com/missing': const _Reply(500),
        'https://example.com/big': const _Reply(200, body: '0123456789'),
      });
      final fetcher = SkillUrlFetcher(transport: transport, maxBytes: 5);
      await expectLater(
        fetcher.fetch(Uri.parse('https://example.com/missing')),
        _fails(SkillUrlFetchFailure.httpStatus),
      );
      await expectLater(
        fetcher.fetch(Uri.parse('https://example.com/big')),
        _fails(SkillUrlFetchFailure.tooLarge),
      );
      expect(transport.closed, 2);
    });
  });
}

class _StalledTransport extends PublicUrlFetchTransport {
  _StalledTransport({
    this.holdHeaders = false,
    this.holdRedirectClose = false,
    this.failClose = false,
    this.failCancel = false,
  }) {
    body = StreamController<List<int>>(
      onListen: () => body.add([1, 2, 3]),
      onCancel: () {
        bodyCancelled = true;
        if (failCancel) throw StateError('private-canary');
      },
    );
  }
  final bool failClose;
  final bool failCancel;
  final bool holdHeaders;
  final bool holdRedirectClose;
  final releaseClose = Completer<void>();
  int requests = 0;
  final headers = Completer<void>();
  late final StreamController<List<int>> body;
  bool cancelled = false;
  bool bodyCancelled = false;
  int closed = 0;

  @override
  Future<PublicUrlFetchResponse> get(
    Uri uri, {
    Future<void>? cancellationSignal,
  }) async {
    requests++;
    if (cancellationSignal != null) {
      unawaited(cancellationSignal.then((_) => cancelled = true));
    }
    if (holdHeaders) await headers.future;
    return PublicUrlFetchResponse(
      uri: uri,
      statusCode: holdRedirectClose ? 302 : 200,
      body: body.stream,
      headerReader: (_) => holdRedirectClose ? '/next' : null,
      close: () async {
        closed++;
        if (failClose) throw StateError('private-canary');
        if (holdRedirectClose) await releaseClose.future;
      },
    );
  }
}

class _TimeoutTransport extends PublicUrlFetchTransport {
  _TimeoutTransport({required this.bodyTimeout});
  final bool bodyTimeout;
  int closed = 0;

  @override
  Future<PublicUrlFetchResponse> get(
    Uri uri, {
    Future<void>? cancellationSignal,
  }) async {
    final error = TimeoutException('private-canary');
    if (!bodyTimeout) throw error;
    return PublicUrlFetchResponse(
      uri: uri,
      statusCode: 200,
      body: Stream.error(error),
      headerReader: (_) => null,
      close: () => closed++,
    );
  }
}
