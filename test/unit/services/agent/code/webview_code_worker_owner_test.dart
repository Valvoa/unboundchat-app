// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/code/agent_code_sandbox.dart';
import 'package:unboundchat/services/agent/code/webview_code_sandbox.dart';

import 'fixed_pdf_native_test.dart' show pdf;
import 'worker_browser_handle.dart';

void main() {
  final available = WorkerBrowserHandle.available;
  Future<CodeRunResult> run(CodeRunRequest request, [CodeRpcHandler? rpc]) {
    final view = WorkerBrowserHandle();
    final sandbox = WebViewCodeSandbox(factory: () => view);
    return rpc == null
        ? sandbox.run(request)
        : sandbox.runWithRpc(request, rpc, clockPaused: () => false);
  }

  Future<void> freshOwnerRuns() async {
    final result = await run(CodeRunRequest(code: 'return 42;'));
    expect(result.ok, true, reason: '${result.error}');
    expect(result.result, 42);
  }

  test('fresh owners complete date math promptly without tools', () async {
    for (var i = 0; i < 2; i++) {
      final timer = Stopwatch()..start();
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
      expect(timer.elapsedMilliseconds, lessThan(15000));
    }
  }, skip: !available);

  for (final timeout in [false, true]) {
    for (final module in [false, true]) {
      test(
        '${module ? 'stalled module' : 'endless loop'} ends on ${timeout ? 'deadline' : 'Stop'} and recovers',
        () async {
          final view = WorkerBrowserHandle();
          final cancel = Completer<void>();
          final running = WebViewCodeSandbox(factory: () => view).run(
            CodeRunRequest(
              code: module ? 'return 1;' : 'while(true){}',
              pdfSource: module
                  ? 'await new Promise(()=>{}); export const GlobalWorkerOptions={};'
                  : '',
              timeoutMs: 10000,
              cancellationSignal: cancel.future,
            ),
          );
          await view.started.future;
          if (!timeout) {
            await Future<void>.delayed(const Duration(milliseconds: 100));
            cancel.complete();
          }
          final result = await running;
          expect(result.timedOut, timeout);
          expect(result.cancelled, !timeout);
          expect(view.stopped.isCompleted, true);
          expect(view.disposed, true);
          await freshOwnerRuns();
        },
        skip: !available,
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
        final running = WebViewCodeSandbox(factory: () => view)
            .runWithRpc(
              CodeRunRequest(
                code: 'return await tools.read_file({path:"held"});',
                rpc: true,
                timeoutMs: 10000,
                cancellationSignal: cancel.future,
              ),
              (_, _) {
                entered.complete();
                return effect.future;
              },
              clockPaused: () => false,
            )
            .then((value) {
              settled = true;
              return value;
            });
        try {
          await entered.future;
          if (!timeout) cancel.complete();
          await view.stopped.future;
          expect(view.disposed, false);
          expect(settled, false);
          effect.complete({'content': 'effect settled'});
          final result = await running;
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
    );
  }

  test('corrupt module fails clearly before deadline and recovers', () async {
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
  }, skip: !available);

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
  );
}
