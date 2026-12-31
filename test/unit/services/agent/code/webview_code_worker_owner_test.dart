// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/code/agent_code_sandbox.dart';
import 'package:unboundchat/services/agent/code/webview_code_sandbox.dart';

import '../../../../helpers/code_rpc_join_clock.dart';
import '../../../../helpers/controlled_deadline_clock.dart';
import 'fixed_pdf_native_test.dart' show pdf;
import 'worker_browser_handle.dart';

/// Each case starts real Chromium twice. The case moves the work clock itself,
/// so only this limit depends on the host, and it only ends a hang.
const _browserCaseLimit = Timeout(Duration(minutes: 3));

/// Work clock for tool-call cases, which read elapsed time on every tick.
final class _SteppedClock {
  Duration now = Duration.zero;
  int _reads = 0;

  Duration read() {
    _reads++;
    return now;
  }

  /// Waits until the deadline has looked at [now], or has [expired].
  Future<void> observed(bool Function() expired) async {
    final until = _reads + 2;
    while (_reads < until && !expired()) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }
}

void main() {
  final available = WorkerBrowserHandle.available;
  Future<CodeRunResult> run(CodeRunRequest request, [CodeRpcHandler? rpc]) {
    final view = WorkerBrowserHandle();
    final sandbox = WebViewCodeSandbox(
      factory: () => view,
      rpcElapsedTime: () => Duration.zero,
    );
    // The clock never moves: the result must come from the code itself.
    if (rpc != null) {
      return sandbox.runWithRpc(request, rpc, clockPaused: () => false);
    }
    return ControlledDeadlineClock().runWithDeadline(
      Duration(milliseconds: request.timeoutMs),
      () => sandbox.run(request),
    );
  }

  Future<void> freshOwnerRuns() async {
    final result = await run(CodeRunRequest(code: 'return 42;'));
    expect(result.ok, true, reason: '${result.error}');
    expect(result.result, 42);
  }

  test(
    'fresh owners complete date math promptly without tools',
    () async {
      final guestMs = <int>[];
      for (var i = 0; i < 2; i++) {
        final result = await run(
          CodeRunRequest(
            code: "return new Date('2026-10-06T00:00:00Z').getUTCDate()+1;",
            stdlibSource: await File(
              'assets/agent_code/stdlib.js',
            ).readAsString(),
            timeoutMs: 10000,
          ),
        );
        expect(result.result, 7);
        expect(result.ok, true);
        guestMs.add(result.elapsedMs);
      }
      // Time inside the guest, without browser start. Slow code is slow in both
      // runs; a host that stands still once is not.
      expect(guestMs.reduce(min), lessThan(10000));
    },
    skip: !available,
    timeout: _browserCaseLimit,
  );

  for (final timeout in [false, true]) {
    for (final module in [false, true]) {
      test(
        '${module ? 'stalled module' : 'endless loop'} ends on ${timeout ? 'deadline' : 'Stop'} and recovers',
        () async {
          final view = WorkerBrowserHandle();
          final cancel = Completer<void>();
          final clock = ControlledDeadlineClock();
          var expired = false;
          final running = clock.runWithDeadline(
            const Duration(seconds: 10),
            () => WebViewCodeSandbox(factory: () => view).run(
              CodeRunRequest(
                code: module
                    ? 'return 1;'
                    : '${WorkerBrowserHandle.guestEntry} while(true){}',
                pdfSource: module
                    ? '${WorkerBrowserHandle.guestEntry} await new Promise(()=>{}); export const GlobalWorkerOptions={};'
                    : '',
                timeoutMs: 10000,
                cancellationSignal: cancel.future,
                onWorkTimeout: () => expired = true,
              ),
            ),
          );
          try {
            await Future.any<void>([view.guestEntered.future, running]);
            expect(view.guestEntered.isCompleted, true);
            if (timeout) {
              clock.elapse(const Duration(milliseconds: 9999));
              await pumpEventQueue();
              expect(expired, false);
              clock.elapse(const Duration(milliseconds: 1));
              await pumpEventQueue();
              expect(expired, true, reason: 'The deadline is 10 seconds.');
            } else {
              cancel.complete();
            }
            final result = await running;
            expect(result.ok, false);
            expect(result.timedOut, timeout);
            expect(result.cancelled, !timeout);
          } finally {
            if (!cancel.isCompleted) cancel.complete();
          }
          expect(view.stopped.isCompleted, true);
          expect(view.disposed, true);
          await freshOwnerRuns();
        },
        skip: !available,
        timeout: _browserCaseLimit,
      );
    }
    test(
      'held RPC joins its effect before disposal on ${timeout ? 'deadline' : 'Stop'} and recovers',
      () async {
        final view = WorkerBrowserHandle();
        final cancel = Completer<void>();
        final entered = Completer<void>();
        final effect = Completer<Map<String, Object?>>();
        var settled = false;
        final clock = _SteppedClock();
        var expired = false;
        final sandbox = WebViewCodeSandbox(
          factory: () => view,
          rpcElapsedTime: clock.read,
        );
        final joinClock = CodeRpcJoinClock();
        final running = joinClock
            .run(
              () => sandbox.runWithRpc(
                CodeRunRequest(
                  code: 'return await tools.read_file({path:"held"});',
                  rpc: true,
                  timeoutMs: 10000,
                  cancellationSignal: cancel.future,
                  onWorkTimeout: () => expired = true,
                ),
                (_, _) {
                  entered.complete();
                  return effect.future;
                },
                clockPaused: () => false,
              ),
            )
            .then((value) {
              settled = true;
              return value;
            });
        try {
          await Future.any<void>([entered.future, running]);
          expect(entered.isCompleted, true);
          if (timeout) {
            clock.now = const Duration(milliseconds: 9999);
            await clock.observed(() => expired);
            expect(expired, false);
            clock.now = const Duration(seconds: 10);
            await clock.observed(() => expired);
            expect(expired, true, reason: 'The deadline is 10 seconds.');
          } else {
            cancel.complete();
          }
          await view.stopped.future;
          await joinClock.advancePastCellLifetime();
          expect(view.disposed, false);
          expect(settled, false);
          effect.complete({'content': 'effect settled'});
          final result = await running;
          expect(result.ok, false);
          expect(result.cancelled, !timeout);
          expect(result.timedOut, timeout);
          expect(view.disposed, true);
        } finally {
          if (!cancel.isCompleted) cancel.complete();
          if (!effect.isCompleted) effect.complete({'content': 'cleanup'});
          await running;
        }
        await freshOwnerRuns();
      },
      skip: !available,
      timeout: _browserCaseLimit,
    );
  }

  test(
    'corrupt module fails clearly before deadline and recovers',
    () async {
      final result = await run(
        CodeRunRequest(
          code: 'return 1;',
          pdfSource: 'export const = invalid;',
          timeoutMs: 10000,
        ),
      );
      expect(result.ok, false);
      expect(result.timedOut, false);
      expect(result.error?['name'], 'SyntaxError');
      await freshOwnerRuns();
    },
    skip: !available,
    timeout: _browserCaseLimit,
  );

  test(
    'bundled PDF text and XLSX roundtrip work with RPC afterwards',
    () async {
      var calls = 0;
      final result = await run(
        CodeRunRequest(
          code:
              "const doc=await PDFJS.getDocument({data:await ub.readBytes('proof.pdf'),disableFontFace:true}).promise;const text=await(await doc.getPage(1)).getTextContent();await doc.destroy();const wb=XLSX.utils.book_new();XLSX.utils.book_append_sheet(wb,XLSX.utils.aoa_to_sheet([[42]]),'Data');const bytes=XLSX.write(wb,{type:'array',bookType:'xlsx'});const restored=XLSX.read(bytes,{type:'array'});const reply=await tools.read_file({path:'after-libraries'});return {text:text.items.map(x=>x.str).join(' '),value:restored.Sheets.Data.A1.v,rpc:reply.content,dom:typeof document,window:typeof window,native:typeof flutter_inappwebview};",
          rpc: true,
          inputs: [
            CodeInputFile(
              name: 'proof.pdf',
              mimeType: 'application/pdf',
              data: pdf(text: 'Worker text'),
            ),
          ],
          pdfSource: await File('assets/agent_code/pdf.mjs').readAsString(),
          pdfWorkerSource: await File(
            'assets/agent_code/pdf.worker.mjs',
          ).readAsString(),
          xlsxSource: await File(
            'assets/agent_code/xlsx.full.min.js',
          ).readAsString(),
        ),
        (_, _) async {
          calls++;
          return {'content': 'actual'};
        },
      );
      expect(result.ok, true, reason: '${result.error}');
      expect(result.result, {
        'text': 'Worker text',
        'value': 42,
        'rpc': 'actual',
        'dom': 'undefined',
        'window': 'undefined',
        'native': 'undefined',
      });
      expect(calls, 1);
      await freshOwnerRuns();
    },
    skip: !available,
    timeout: _browserCaseLimit,
  );
}
