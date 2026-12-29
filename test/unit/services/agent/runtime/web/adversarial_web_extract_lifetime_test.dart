// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/runtime/web/web_extractor.dart';
import 'package:unboundchat/services/tools/public_url_fetch_transport.dart';

class _Transport extends PublicUrlFetchTransport {
  _Transport(this.fetch);
  final Future<PublicUrlFetchResponse> Function(Uri) fetch;
  @override
  Future<PublicUrlFetchResponse> get(
    Uri uri, {
    Future<void>? cancellationSignal,
  }) => fetch(uri);
}

void main() {
  test('slow chunks cannot refresh the whole-page deadline', () async {
    var closed = false;
    var cancelled = false;
    final body = StreamController<List<int>>(
      onCancel: () {
        cancelled = true;
      },
    );
    final ticker = Timer.periodic(const Duration(milliseconds: 10), (_) {
      if (!body.isClosed) body.add(utf8.encode('readable '));
    });
    final end = Timer(const Duration(milliseconds: 400), () => body.close());
    addTearDown(() {
      ticker.cancel();
      end.cancel();
      body.close();
    });
    final response = PublicUrlFetchResponse(
      uri: Uri.parse('https://example.org/drip'),
      statusCode: 200,
      body: body.stream,
      headerReader: (name) =>
          name == HttpHeaders.contentTypeHeader ? 'text/plain' : null,
      close: () {
        closed = true;
      },
    );
    final watch = Stopwatch()..start();
    final page = (await WebExtractor(
      transport: _Transport((_) async => response),
      totalTimeout: const Duration(milliseconds: 80),
    ).extract(['https://example.org/drip'])).single;
    expect(page.status, WebExtractStatus.timedOut);
    expect(watch.elapsedMilliseconds, lessThan(250));
    expect(closed, true);
    expect(cancelled, true);
  });

  test(
    'deadline includes all redirect hops rather than restarting per hop',
    () async {
      var requests = 0;
      var closes = 0;
      final transport = _Transport((uri) async {
        requests++;
        await Future<void>.delayed(const Duration(milliseconds: 50));
        return PublicUrlFetchResponse(
          uri: uri,
          statusCode: 302,
          body: const Stream.empty(),
          headerReader: (name) =>
              name == HttpHeaders.locationHeader ? '/next$requests' : null,
          close: () {
            closes++;
          },
        );
      });
      final watch = Stopwatch()..start();
      final page = (await WebExtractor(
        transport: transport,
        totalTimeout: const Duration(milliseconds: 80),
      ).extract(['https://example.org/first'])).single;
      expect(page.status, WebExtractStatus.timedOut);
      expect(watch.elapsedMilliseconds, lessThan(160));
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(requests, 2);
      expect(closes, 2);
    },
  );

  test(
    'a response arriving after deadline is closed without reading its body',
    () async {
      final late = Completer<PublicUrlFetchResponse>();
      var closes = 0;
      var listens = 0;
      final body = StreamController<List<int>>.broadcast(
        onListen: () {
          listens++;
        },
      );
      addTearDown(body.close);
      final run = WebExtractor(
        transport: _Transport((_) => late.future),
        totalTimeout: const Duration(milliseconds: 40),
      ).extract(['https://example.org/late']);
      final page = (await run.timeout(
        const Duration(milliseconds: 200),
      )).single;
      expect(page.status, WebExtractStatus.timedOut);
      late.complete(
        PublicUrlFetchResponse(
          uri: Uri.parse('https://example.org/late'),
          statusCode: 200,
          body: body.stream,
          headerReader: (_) => 'text/plain',
          close: () {
            closes++;
          },
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(closes, 1);
      expect(listens, 0);
    },
  );
  test(
    'deadline observed before timer callback still closes the arriving response',
    () async {
      var closes = 0;
      var listens = 0;
      final body = StreamController<List<int>>.broadcast(
        onListen: () {
          listens++;
        },
      );
      addTearDown(body.close);
      final transport = _Transport((uri) {
        // Simulate an event-loop stall during response delivery. Microtasks
        // settle the response before the overdue timer gets its event turn.
        final stalled = Stopwatch()..start();
        while (stalled.elapsed < const Duration(milliseconds: 200)) {}
        return Future.value(
          PublicUrlFetchResponse(
            uri: uri,
            statusCode: 200,
            body: body.stream,
            headerReader: (_) => 'text/plain',
            close: () {
              closes++;
            },
          ),
        );
      });
      final page = (await WebExtractor(
        transport: transport,
        totalTimeout: const Duration(milliseconds: 100),
      ).extract(['https://example.org/overdue'])).single;
      expect(page.status, WebExtractStatus.timedOut);
      expect(closes, 1);
      expect(listens, 0);
    },
  );
  test(
    'Stop mid-body closes the response and cancels its subscription',
    () async {
      final cancelled = Completer<void>();
      final received = Completer<void>();
      var closes = 0;
      var subscriptionCancelled = false;
      final body = StreamController<List<int>>(
        onListen: () {
          received.complete();
        },
        onCancel: () {
          subscriptionCancelled = true;
        },
      );
      addTearDown(body.close);
      final transport = _Transport(
        (uri) async => PublicUrlFetchResponse(
          uri: uri,
          statusCode: 200,
          body: body.stream,
          headerReader: (name) =>
              name == HttpHeaders.contentTypeHeader ? 'text/plain' : null,
          close: () {
            closes++;
          },
        ),
      );
      final run = WebExtractor(transport: transport).extract([
        'https://example.org/body',
      ], cancellationSignal: cancelled.future);
      await received.future;
      body.add(utf8.encode('partial evidence'));
      cancelled.complete();
      final page = (await run.timeout(
        const Duration(milliseconds: 200),
      )).single;
      expect(page.status, WebExtractStatus.cancelled);
      expect(closes, 1);
      expect(subscriptionCancelled, true);
    },
  );
  test(
    'Stop during get retires a late response and does not fetch the next URL',
    () async {
      final cancelled = Completer<void>();
      final entered = Completer<void>();
      final late = Completer<PublicUrlFetchResponse>();
      var requests = 0;
      var closes = 0;
      final transport = _Transport((_) {
        requests++;
        if (!entered.isCompleted) entered.complete();
        return late.future;
      });
      final run = WebExtractor(transport: transport).extract([
        'https://example.org/late',
        'https://example.org/next',
      ], cancellationSignal: cancelled.future);
      await entered.future;
      cancelled.complete();
      final pages = await run.timeout(const Duration(milliseconds: 200));
      expect(
        pages.map((page) => page.status),
        everyElement(WebExtractStatus.cancelled),
      );
      late.complete(
        PublicUrlFetchResponse(
          uri: Uri.parse('https://example.org/late'),
          statusCode: 200,
          body: const Stream.empty(),
          headerReader: (_) => 'text/plain',
          close: () {
            closes++;
          },
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(requests, 1);
      expect(closes, 1);
    },
  );
}
