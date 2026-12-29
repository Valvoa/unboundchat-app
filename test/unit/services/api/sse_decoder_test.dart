// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/api/openrouter/sse_parser.dart';
import 'package:unboundchat/services/api/openrouter/openrouter_errors.dart';
import 'package:unboundchat/services/api/sse/sse_decoder.dart';
import '../../../helpers/service_failure_logs.dart';

void main() {
  for (final timeout in [false, true]) {
    // The decoder only propagates: the stream's consumer logs the failure
    // exactly once (openrouter_stream_retry_logging_test pins that count).
    test(
      'SSE read propagates the same error unlogged; timeout=$timeout',
      () async {
        final failureLogs = captureServiceFailureLogs();
        final error = timeout
            ? TimeoutException('private-failure-content')
            : StateError('private-failure-content');
        await expectLater(
          decodeSseDataPayloads(Stream<List<int>>.error(error)).drain<void>(),
          throwsA(same(error)),
        );
        expect(failureLogs, isEmpty);
      },
    );
  }

  group('decodeSseDataPayloads', () {
    test('joins multiline JSON at every byte boundary', () async {
      final bytes = utf8.encode('data: {"choices":\ndata: []}\n\n');
      for (var cut = 0; cut <= bytes.length; cut++) {
        final stream = Stream<List<int>>.fromIterable([
          bytes.sublist(0, cut),
          bytes.sublist(cut),
        ]);
        final payloads = await decodeSseDataPayloads(stream).toList();
        expect(payloads, ['{"choices":\n[]}'], reason: 'byte cut $cut');
        expect(jsonDecode(payloads.single), {'choices': []});
      }
    });

    for (final ending in ['\n', '\r\n', '\r']) {
      test(
        'dispatches complete events before EOF with ${ending.codeUnits}',
        () async {
          final source = StreamController<List<int>>();
          final first = decodeSseDataPayloads(source.stream).first;
          source.add(utf8.encode('data: ready$ending$ending'));
          try {
            expect(await first.timeout(const Duration(seconds: 1)), 'ready');
          } finally {
            await source.close();
          }
        },
      );
    }

    test('joins data across split CRLF without dispatching early', () async {
      final bytes = utf8.encode('data: one\r\ndata: two\r\n\r\n');
      final stream = Stream<List<int>>.fromIterable([
        for (final byte in bytes) [byte],
      ]);
      expect(await decodeSseDataPayloads(stream).toList(), ['one\ntwo']);
    });

    test('bounds assembled events even when every line fits', () async {
      final stream = Stream<List<int>>.value(
        utf8.encode('data: 1234\ndata: 5678\ndata: 90ab\n\n'),
      );
      await expectLater(
        decodeSseDataPayloads(stream, maxLineLength: 10).toList(),
        throwsA(isA<SseProtocolException>()),
      );
    });

    test(
      'preserves data spaces, empty fields and interleaved comments',
      () async {
        final stream = Stream<List<int>>.value(
          utf8.encode('data:  one \n: ping\nevent: message\ndata\ndata:\n\n'),
        );
        expect(await decodeSseDataPayloads(stream).toList(), [' one \n\n']);
      },
    );

    test('resets the assembled event bound after dispatch', () async {
      final stream = Stream<List<int>>.value(
        utf8.encode('data: 1234\ndata: 56789\n\ndata: abcd\ndata: efghi\n\n'),
      );
      expect(await decodeSseDataPayloads(stream, maxLineLength: 11).toList(), [
        '1234\n56789',
        'abcd\nefghi',
      ]);
    });

    test('retains the larger finite image event limit', () async {
      final payload = 'x' * (openRouterSseMaxLineLength + 1);
      final bytes = utf8.encode('data: $payload\n\n');
      await expectLater(
        decodeSseDataPayloads(Stream.value(bytes)).toList(),
        throwsA(isA<SseProtocolException>()),
      );
      expect(
        await decodeSseDataPayloads(
          Stream.value(bytes),
          maxLineLength: openRouterImageSseMaxLineLength,
        ).toList(),
        [payload],
      );
    });

    test('constructs the transform chain only when listened to', () async {
      final source = _ListenTrackingStream(
        Stream<List<int>>.value(utf8.encode('data: lazy\n')),
      );

      final decoded = decodeSseDataPayloads(source);

      expect(source.listenCount, 0);
      expect(await decoded.toList(), ['lazy']);
      expect(source.listenCount, 1);
    });

    test('preserves a multibyte character split across byte chunks', () async {
      final bytes = utf8.encode('data: hello 😀\n');
      final emojiStart = bytes.indexOf(0xF0);
      final stream = Stream<List<int>>.fromIterable([
        bytes.sublist(0, emojiStart + 2),
        bytes.sublist(emojiStart + 2),
      ]);

      expect(await decodeSseDataPayloads(stream).toList(), ['hello 😀']);
    });

    test('replaces an invalid byte and continues with later events', () async {
      final stream = Stream<List<int>>.fromIterable([
        [...utf8.encode('data: invalid '), 0xFF],
        utf8.encode('\n\ndata: {"later":true}\n\n'),
      ]);

      expect(await decodeSseDataPayloads(stream).toList(), [
        'invalid �',
        '{"later":true}',
      ]);
    });

    test('accepts data fields with and without a space', () async {
      final stream = Stream<List<int>>.value(
        utf8.encode('data:{"a":1}\n\ndata: {"a":1}\n\n'),
      );

      expect(await decodeSseDataPayloads(stream).toList(), [
        '{"a":1}',
        '{"a":1}',
      ]);
    });

    test('emits a final event without a trailing newline', () async {
      final stream = Stream<List<int>>.value(utf8.encode('data: final'));

      expect(await decodeSseDataPayloads(stream).toList(), ['final']);
    });

    test('ignores keepalive comments and blank lines', () async {
      final stream = Stream<List<int>>.value(
        utf8.encode(':keepalive\n\n  \ndata: value\n'),
      );

      expect(await decodeSseDataPayloads(stream).toList(), ['value']);
    });

    test('leaves the done sentinel for the caller', () async {
      final stream = Stream<List<int>>.value(utf8.encode('data: [DONE]\n'));

      expect(await decodeSseDataPayloads(stream).toList(), ['[DONE]']);
    });

    test('supports CRLF line endings', () async {
      final stream = Stream<List<int>>.value(
        utf8.encode('data: first\r\n\r\ndata:second\r\n\r\n'),
      );

      expect(await decodeSseDataPayloads(stream).toList(), ['first', 'second']);
    });

    test('throws a protocol exception when a line is too long', () async {
      final stream = Stream<List<int>>.fromIterable([
        utf8.encode('data: 1234'),
        utf8.encode('5'),
      ]);

      expect(
        decodeSseDataPayloads(stream, maxLineLength: 10).toList(),
        throwsA(isA<SseProtocolException>()),
      );
    });

    test('propagates cancellation to a source that remains open', () async {
      final sourceCancelled = Completer<void>();
      final source = StreamController<List<int>>(
        onCancel: sourceCancelled.complete,
      );
      late StreamSubscription<String> subscription;
      subscription = decodeSseDataPayloads(source.stream).listen((payload) {
        if (payload == '[DONE]') {
          unawaited(subscription.cancel());
        }
      });

      source.add(utf8.encode('data: [DONE]\n\n'));

      await sourceCancelled.future.timeout(const Duration(seconds: 1));
      expect(source.hasListener, isFalse);
    });
  });

  group('parseSseEvents', () {
    test(
      'invalid byte in malformed JSON refuses all later publication',
      () async {
        final canceled = Completer<void>();
        final source = StreamController<List<int>>(onCancel: canceled.complete);
        final decoded = <Map<String, dynamic>>[];
        final parser = parseSseEvents(source.stream).map((event) {
          decoded.add(event);
          return event;
        });
        final refused = expectLater(
          parser.toList(),
          throwsA(
            isA<OpenRouterException>()
                .having((error) => error.code, 'code', ApiErrorCode.apiError)
                .having(
                  (error) => error.message,
                  'sanitized message',
                  isNot(contains('private-canary')),
                ),
          ),
        );
        source.add([
          ...utf8.encode('data: {"private-canary":'),
          0xFF,
          ...utf8.encode('}\n\n'),
        ]);
        source.add(utf8.encode('data: {"later":true}\n\n'));
        await refused;
        await canceled.future.timeout(const Duration(seconds: 1));
        expect(decoded, isEmpty);
        expect(source.hasListener, isFalse);
        await source.close();
      },
    );

    test('done completes and cancels a source that remains open', () async {
      final sourceCancelled = Completer<void>();
      final source = StreamController<List<int>>(
        onCancel: sourceCancelled.complete,
      );

      final events = parseSseEvents(source.stream).toList();
      source.add(utf8.encode('data: {"before":true}\n\ndata: [DONE]\n\n'));

      expect(await events.timeout(const Duration(seconds: 1)), [
        {'before': true},
      ]);
      await sourceCancelled.future.timeout(const Duration(seconds: 1));
      expect(source.hasListener, isFalse);
    });
  });
}

final class _ListenTrackingStream extends Stream<List<int>> {
  _ListenTrackingStream(this._delegate);

  final Stream<List<int>> _delegate;
  int listenCount = 0;

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int> event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) {
    listenCount++;
    return _delegate.listen(
      onData,
      onError: onError,
      onDone: onDone,
      cancelOnError: cancelOnError,
    );
  }
}
