// SPDX-License-Identifier: MIT
import 'dart:async';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/code/agent_code_sandbox.dart';
import 'package:unboundchat/services/agent/code/fixed_pdf_parser.dart';
import 'package:unboundchat/services/agent/code/webview_code_sandbox.dart';

final class _PdfHandle implements FixedPdfNativeHandle {
  final started = Completer<void>();
  final parser = Completer<Map<String, dynamic>>();
  final closeEntered = Completer<void>();
  final closeRelease = Completer<void>();
  final retired = Completer<void>();
  bool failClose = false;
  @override
  Future<void> get actualRetirement => retired.future;
  @override
  Future<Map<String, dynamic>> run(
    FixedPdfRequest request,
    FixedPdfPrograms programs,
    void Function(Map<String, dynamic>) acceptChunk,
  ) {
    started.complete();
    acceptChunk({
      'type': 'pdf_chunk',
      'index': 0,
      'text': 'original',
      'utf16': 8,
      'utf8': 8,
    });
    return parser.future;
  }

  void complete() => parser.complete({
    'type': 'pdf_done',
    'category': 'complete',
    'frames': 1,
    'utf16': 8,
    'utf8': 8,
    'pages': 1,
  });
  @override
  Future<void> close() async {
    closeEntered.complete();
    await closeRelease.future;
    if (failClose) throw StateError('native close unproved');
    if (started.isCompleted && !parser.isCompleted) {
      parser.completeError(StateError('native parser closed'));
    }
    retired.complete();
  }
}

final class _CodeHandle implements CodeWebViewHandle {
  final entered = Completer<void>();
  final finish = Completer<Map<String, dynamic>>();
  final closeEntered = Completer<void>();
  final closeRelease = Completer<void>();
  final retired = Completer<void>();
  bool failClose = false;
  @override
  Future<Map<String, dynamic>> run(CodeRunRequest request) {
    entered.complete();
    return finish.future;
  }

  void complete() => finish.complete({'ok': true});
  @override
  Future<void> dispose() async {
    closeEntered.complete();
    await closeRelease.future;
    if (failClose) {
      throw CodeNativeCleanupDebt(
        owner: this,
        actualRetirement: retired.future,
      );
    }
    retired.complete();
  }
}

Future<void> turn() => Future<void>.delayed(Duration.zero);
FixedPdfRequest request({Future<void>? cancel, void Function()? guard}) =>
    FixedPdfRequest(
      bytes: Uint8List.fromList([1]),
      cancellationSignal: cancel,
      checkCurrent: guard,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() {
    // Read the genuine fixed bundled programs; the handle alone is a local fake.
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMessageHandler('flutter/assets', (message) async {
          final path = utf8.decode(
            message!.buffer.asUint8List(
              message.offsetInBytes,
              message.lengthInBytes,
            ),
          );
          return ByteData.sublistView(await File(path).readAsBytes());
        });
  });
  for (final failure in <Object>[
    const ProcessException('chromium', [], 'missing library', 127),
    StateError('Chromium cannot start'),
    const FormatException('Invalid PDF terminal receipt.'),
    TimeoutException('native startup'),
  ]) {
    test(
      'reader runtime failure is unavailable, never malformed: $failure',
      () async {
        final handle = _PdfHandle();
        final events = <String>[];
        AppLogger.instance.installBreadcrumbSink((
          event, {
          category,
          type,
          data,
        }) {
          events.add(event);
        });
        addTearDown(AppLogger.instance.clearBreadcrumbSink);
        final work = runOwnedFixedPdf(request(), handle);
        await handle.started.future;
        handle.parser.completeError(failure);
        await handle.closeEntered.future;
        handle.closeRelease.complete();
        final result = await work;
        expect(
          result.category,
          failure is TimeoutException
              ? FixedPdfCategory.timeout
              : FixedPdfCategory.unavailable,
        );
        expect(result.text, isEmpty);
        expect(
          events,
          contains(
            failure is TimeoutException
                ? 'agent.code_observation.timed_out'
                : 'agent.code_observation.degraded',
          ),
        );
      },
    );
  }
  test('a parser malformed receipt still describes a malformed file', () async {
    final handle = _PdfHandle();
    final work = runOwnedFixedPdf(request(), handle);
    await handle.started.future;
    handle.parser.complete({
      'type': 'pdf_done',
      'category': 'malformed',
      'frames': 1,
      'utf16': 8,
      'utf8': 8,
      'pages': 0,
    });
    await handle.closeEntered.future;
    handle.closeRelease.complete();
    expect((await work).category, FixedPdfCategory.malformed);
  });
  test(
    'completed text cannot publish until original native close settles',
    () async {
      final handle = _PdfHandle();
      var published = false;
      final work = runOwnedFixedPdf(request(), handle).then((result) {
        published = true;
        return result;
      });
      await handle.started.future;
      handle.complete();
      await handle.closeEntered.future;
      await turn();
      expect(published, false);
      expect(handle.retired.isCompleted, false);
      handle.closeRelease.complete();
      expect((await work).text, 'original');
      expect(handle.retired.isCompleted, true);
    },
  );
  test(
    'cancel joins held parser and native close before ordinary result',
    () async {
      final handle = _PdfHandle(), cancel = Completer<void>();
      var settled = false;
      final work = runOwnedFixedPdf(request(cancel: cancel.future), handle)
          .then((result) {
            settled = true;
            return result;
          });
      await handle.started.future;
      cancel.complete();
      await handle.closeEntered.future;
      await turn();
      expect(settled, false);
      handle.closeRelease.complete();
      expect((await work).category, FixedPdfCategory.canceled);
    },
  );
  test(
    'identity A-to-B-to-A while close held cannot publish old result',
    () async {
      final handle = _PdfHandle();
      var generation = 1;
      final work = runOwnedFixedPdf(
        request(
          guard: () {
            if (generation != 1) throw StateError('stale owner');
          },
        ),
        handle,
      );
      await handle.started.future;
      handle.complete();
      await handle.closeEntered.future;
      generation = 3;
      handle.closeRelease.complete();
      final result = await work;
      expect(result.category, FixedPdfCategory.canceled);
      expect(result.text, isEmpty);
    },
  );
  test(
    'cancellation arriving during completed parser close still wins publication',
    () async {
      final handle = _PdfHandle(), cancel = Completer<void>();
      final work = runOwnedFixedPdf(request(cancel: cancel.future), handle);
      await handle.started.future;
      handle.complete();
      await handle.closeEntered.future;
      cancel.complete();
      await turn();
      handle.closeRelease.complete();
      expect((await work).category, FixedPdfCategory.canceled);
    },
  );
  test(
    'two held native closes consume both slots and queued cancel never launches',
    () async {
      final first = _PdfHandle(), second = _PdfHandle(), third = _PdfHandle();
      final one = LimitedCodeSandbox(
        WebViewCodeSandbox(pdfFactory: () => first),
      ).readPdfText(request());
      final two = LimitedCodeSandbox(
        WebViewCodeSandbox(pdfFactory: () => second),
      ).readPdfText(request());
      await Future.wait([first.started.future, second.started.future]);
      first.complete();
      second.complete();
      await Future.wait([
        first.closeEntered.future,
        second.closeEntered.future,
      ]);
      final cancel = Completer<void>();
      final queued = LimitedCodeSandbox(
        WebViewCodeSandbox(pdfFactory: () => third),
      ).readPdfText(request(cancel: cancel.future));
      await turn();
      expect(third.started.isCompleted, false);
      cancel.complete();
      expect((await queued).category, FixedPdfCategory.canceled);
      first.closeRelease.complete();
      second.closeRelease.complete();
      await Future.wait([one, two]);
      expect(third.started.isCompleted, false);
    },
  );
  test(
    'public code unknown close keeps original permit until actual proof',
    () async {
      final first = _CodeHandle()..failClose = true;
      final second = _CodeHandle();
      final third = _CodeHandle();
      final one = LimitedCodeSandbox(
        WebViewCodeSandbox(factory: () => first),
      ).run(CodeRunRequest(code: 'return 1'));
      final debt = expectLater(one, throwsA(isA<CodeNativeCleanupDebt>()));
      final two = LimitedCodeSandbox(
        WebViewCodeSandbox(factory: () => second),
      ).run(CodeRunRequest(code: 'return 2'));
      await Future.wait([first.entered.future, second.entered.future]);
      first.complete();
      second.complete();
      first.closeRelease.complete();
      await debt;
      final three = LimitedCodeSandbox(
        WebViewCodeSandbox(factory: () => third),
      ).run(CodeRunRequest(code: 'return 3'));
      await turn();
      expect(third.entered.isCompleted, false);
      expect(first.retired.isCompleted, false);
      first.retired.complete();
      await third.entered.future;
      third.complete();
      third.closeRelease.complete();
      second.closeRelease.complete();
      await Future.wait([two, three]);
    },
  );
  test(
    'generic execution failure with actual clean close releases public slot',
    () async {
      final first = _CodeHandle();
      final work = LimitedCodeSandbox(
        WebViewCodeSandbox(factory: () => first),
      ).run(CodeRunRequest(code: 'throw 1'));
      await first.entered.future;
      first.finish.completeError(StateError('execution failure'));
      await first.closeEntered.future;
      first.closeRelease.complete();
      expect((await work).ok, false);
      expect(first.retired.isCompleted, true);
      final next = _CodeHandle();
      final second = LimitedCodeSandbox(
        WebViewCodeSandbox(factory: () => next),
      ).run(CodeRunRequest(code: 'return 1'));
      await next.entered.future;
      next.complete();
      next.closeRelease.complete();
      expect((await second).ok, true);
    },
  );
  test(
    'invalid original owner refuses native launch but still joins owned handle close',
    () async {
      final handle = _PdfHandle();
      final work = runOwnedFixedPdf(
        request(guard: () => throw StateError('foreign owner')),
        handle,
      );
      await handle.closeEntered.future;
      expect(handle.started.isCompleted, false);
      handle.closeRelease.complete();
      expect((await work).category, FixedPdfCategory.canceled);
      expect(handle.retired.isCompleted, true);
    },
  );
  test(
    'PDF debt and held public close cannot admit a third native graph',
    () async {
      final pdf = _PdfHandle()..failClose = true;
      final code = _CodeHandle(), next = _CodeHandle();
      final pdfWork = LimitedCodeSandbox(
        WebViewCodeSandbox(pdfFactory: () => pdf),
      ).readPdfText(request());
      final debt = expectLater(pdfWork, throwsA(isA<CodeNativeCleanupDebt>()));
      final codeWork = LimitedCodeSandbox(
        WebViewCodeSandbox(factory: () => code),
      ).run(CodeRunRequest(code: 'return 1'));
      await Future.wait([pdf.started.future, code.entered.future]);
      pdf.complete();
      code.complete();
      pdf.closeRelease.complete();
      await debt;
      await code.closeEntered.future;
      final nextWork = LimitedCodeSandbox(
        WebViewCodeSandbox(factory: () => next),
      ).run(CodeRunRequest(code: 'return 2'));
      await turn();
      expect(next.entered.isCompleted, false);
      expect(pdf.retired.isCompleted, false);
      pdf.retired.complete();
      await next.entered.future;
      next.complete();
      next.closeRelease.complete();
      code.closeRelease.complete();
      await Future.wait([codeWork, nextWork]);
    },
  );
  test(
    'PDF unknown native close retains exact handle and original settlement future',
    () async {
      final handle = _PdfHandle()..failClose = true;
      final work = runOwnedFixedPdf(request(), handle);
      final error = expectLater(
        work,
        throwsA(
          isA<CodeNativeCleanupDebt>()
              .having(
                (debt) => debt.owner,
                'original native owner',
                same(handle),
              )
              .having(
                (debt) => debt.actualRetirement,
                'original retirement',
                same(handle.retired.future),
              ),
        ),
      );
      await handle.started.future;
      handle.complete();
      handle.closeRelease.complete();
      await error;
      expect(handle.retired.isCompleted, false);
      handle.retired.complete();
    },
  );
}
