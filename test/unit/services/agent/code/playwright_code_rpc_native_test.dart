// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/code/agent_code_sandbox.dart';
import 'package:unboundchat/services/agent/code/playwright_code_sandbox.dart';

import '../../../../helpers/native_test_deadlines.dart';

// Each run is bounded by the product's own launch, work and retirement
// deadlines (codeSandboxRunEnvelope, 60 s at the default work deadline), which
// exceed the default 30 s test timeout. Setup, asset reads and joins form the
// harness share.
const _harness = Duration(seconds: 15);

void main() {
  final node = Platform.environment['UNBOUND_TEST_NODE'];
  final chromium = Platform.environment['UNBOUND_TEST_CHROMIUM'];
  final available = node != null && chromium != null;

  PlaywrightCodeSandbox sandbox({bool quiescence = true}) =>
      PlaywrightCodeSandbox(
        enableKernelQuiescence: quiescence,
        paths: PlaywrightCodePaths(
          node: node!,
          helper: '${Directory.current.path}/linux/browser/sandbox.mjs',
          chromium: chromium!,
        ),
      );
  final runTimeout = nativeHarnessTimeout(
    product: codeSandboxRunEnvelope(),
    harness: _harness,
  );

  // A timed-out test must neither leave its sandbox running into the next
  // test nor hang the shard: tear-downs have no deadline after a timeout.
  Future<CodeRunResult> joined(
    Future<CodeRunResult> run,
    String what, {
    int? workMs,
  }) {
    addTearDown(
      () => joinNativeWork(
        run,
        within: codeSandboxRunEnvelope(workMs: workMs),
        what: what,
      ),
    );
    return run;
  }

  test(
    'real JavaScript filters 20 RPC reads to one print',
    () async {
      var calls = 0;
      final result = await joined(
        sandbox().runWithRpc(
          CodeRunRequest(
            code: '''
const rows = [];
for (let i = 0; i < 20; i++) {
  const result = await tools.read_file({path:'/chat/' + i});
  rows.push(result.content);
}
print(rows.filter(x => x.endsWith('/19')).join(','));
''',
            rpc: true,
          ),
          (tool, args) async {
            calls++;
            return {'content': args['path']};
          },
          clockPaused: () => false,
        ),
        'twenty-read RPC run',
      );
      expect(result.ok, true, reason: result.error.toString());
      expect(calls, 20);
      expect(result.stdout, '/chat/19');
    },
    skip: !available,
    timeout: runTimeout,
  );

  test(
    'bundled CSV and math helpers run inside the sandbox',
    () async {
      final stdlib = await File('assets/agent_code/stdlib.js').readAsString();
      final result = await joined(
        sandbox().runWithRpc(
          CodeRunRequest(
            code:
                "const rows=UnboundCode.parseCsv('name,value\\na,2\\nb,3\\n'); print(UnboundCode.sum(rows.slice(1).map(row=>Number(row[1]))));",
            stdlibSource: stdlib,
            rpc: true,
          ),
          (tool, args) async => {'error': 'unexpected RPC'},
          clockPaused: () => false,
        ),
        'stdlib RPC run',
      );
      expect(result.stdout, '5');
    },
    skip: !available,
    timeout: runTimeout,
  );

  test(
    'bundled PDF.js extracts text from one page',
    () async {
      final pdfSource = await File('assets/agent_code/pdf.mjs').readAsString();
      final workerSource = await File(
        'assets/agent_code/pdf.worker.mjs',
      ).readAsString();
      const textStream = 'BT /F1 18 Tf 20 20 Td (Hello PDF) Tj ET';
      final objects = [
        '<< /Type /Catalog /Pages 2 0 R >>',
        '<< /Type /Pages /Kids [3 0 R] /Count 1 >>',
        '<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 100] /Resources << /Font << /F1 4 0 R >> >> /Contents 5 0 R >>',
        '<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>',
        '<< /Length ${textStream.length} >>\nstream\n$textStream\nendstream',
      ];
      var document = '%PDF-1.4\n';
      final offsets = <int>[0];
      for (var i = 0; i < objects.length; i++) {
        offsets.add(utf8.encode(document).length);
        document += '${i + 1} 0 obj\n${objects[i]}\nendobj\n';
      }
      final xref = utf8.encode(document).length;
      document += 'xref\n0 6\n0000000000 65535 f \n';
      for (final offset in offsets.skip(1)) {
        document += '${offset.toString().padLeft(10, '0')} 00000 n \n';
      }
      document +=
          'trailer\n<< /Size 6 /Root 1 0 R >>\nstartxref\n$xref\n%%EOF\n';
      final result = await joined(
        sandbox().runWithRpc(
          CodeRunRequest(
            code:
                "const data=await ub.readBytes('sample.pdf'); const doc=await PDFJS.getDocument({data}).promise; const page=await doc.getPage(1); print((await page.getTextContent()).items.map(item=>item.str).join(' '));",
            inputs: [
              CodeInputFile(
                name: 'sample.pdf',
                mimeType: 'application/pdf',
                data: Uint8List.fromList(utf8.encode(document)),
              ),
            ],
            pdfSource: pdfSource,
            pdfWorkerSource: workerSource,
            rpc: true,
          ),
          (tool, args) async => {'error': 'unexpected RPC'},
          clockPaused: () => false,
        ),
        'PDF.js RPC run',
      );
      expect(result.ok, true, reason: result.error.toString());
      expect(result.stdout, contains('Hello PDF'));
    },
    skip: !available,
    timeout: runTimeout,
  );

  test(
    'SheetJS writes and reads an XLSX through file RPC',
    () async {
      final xlsx = await File(
        'assets/agent_code/xlsx.full.min.js',
      ).readAsString();
      String? saved;
      final result = await joined(
        sandbox().runWithRpc(
          CodeRunRequest(
            code: '''
const book = XLSX.utils.book_new();
XLSX.utils.book_append_sheet(book, XLSX.utils.aoa_to_sheet([['name', 'count'], ['apples', 7]]), 'Data');
const encoded = XLSX.write(book, {bookType:'xlsx', type:'base64'});
await tools.write_file({path:'/chat/report.xlsx', content_base64:encoded});
const file = await tools.read_file({path:'/chat/report.xlsx', encoding:'base64'});
const bytes = Uint8Array.from(atob(file.content_base64), c => c.charCodeAt(0));
const parsed = XLSX.read(bytes, {type:'array'});
print(parsed.Sheets.Data.B2.v);
''',
            xlsxSource: xlsx,
            rpc: true,
          ),
          (tool, args) async {
            if (tool == 'write_file') {
              saved = args['content_base64'] as String;
              return {'ok': true};
            }
            return {'content_base64': saved};
          },
          clockPaused: () => false,
        ),
        'SheetJS RPC run',
      );
      expect(result.ok, true, reason: result.error.toString());
      expect(result.stdout, '7');
      expect(saved, startsWith('UEs'));
    },
    skip: !available,
    timeout: runTimeout,
  );

  test(
    'RPC sandbox keeps network blocked',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      var hits = 0;
      final subscription = server.listen((request) async {
        hits++;
        await request.response.close();
      });
      addTearDown(() async {
        await subscription.cancel();
        await server.close(force: true);
      });
      final result = await joined(
        sandbox().runWithRpc(
          CodeRunRequest(
            code:
                '''
try { await fetch('http://127.0.0.1:${server.port}/secret'); print('open'); }
catch (error) { print('blocked'); }
''',
            rpc: true,
          ),
          (tool, args) async => {'error': 'not called'},
          clockPaused: () => false,
        ),
        'network-blocked RPC run',
      );
      expect(result.stdout, 'blocked');
      expect(hits, 0);
    },
    skip: !available,
    timeout: runTimeout,
  );

  test(
    'unsupported Linux refunds approval waits and joins admitted RPC',
    () async {
      final entered = Completer<void>(), release = Completer<void>();
      var returned = false, approvalPending = true, controlReported = false;
      final run = joined(
        sandbox(quiescence: false)
            .runWithRpc(
              CodeRunRequest(
                code:
                    "await tools.read_file({path:'/chat/a'}); print('approved');",
                timeoutMs: 1000,
                rpc: true,
                onExecutionControl: (_) {
                  controlReported = true;
                },
              ),
              (tool, args) async {
                entered.complete();
                await release.future;
                return {'content': 'approved'};
              },
              clockPaused: () => approvalPending,
            )
            .then((result) {
              returned = true;
              return result;
            }),
        'approval-wait RPC run',
        workMs: 1000,
      );
      // Runs before the bounded join registered above.
      addTearDown(() {
        approvalPending = false;
        if (!release.isCompleted) release.complete();
      });
      await entered.future;
      await Future<void>.delayed(const Duration(milliseconds: 1400));
      expect(returned, false);
      expect(controlReported, false);
      approvalPending = false;
      release.complete();
      final result = await run;
      expect(result.timedOut, false);
      expect(result.cancelled, false);
      expect(result.stdout, 'approved');
    },
    skip: !available,
    // The test itself holds approval for 1.4 s of refunded work time.
    timeout: nativeHarnessTimeout(
      product: codeSandboxRunEnvelope(workMs: 1000),
      harness: _harness + const Duration(milliseconds: 1400),
    ),
  );

  test(
    'cancellation ends a pending RPC cell',
    () async {
      final cancelled = Completer<void>();
      final entered = Completer<void>(), release = Completer<void>();
      var returned = false;
      final run = joined(
        sandbox().runWithRpc(
          CodeRunRequest(
            code: "await tools.read_file({path:'/chat/a'}); print('late');",
            rpc: true,
            cancellationSignal: cancelled.future,
          ),
          (tool, args) async {
            entered.complete();
            await release.future;
            return {'content': 'late'};
          },
          clockPaused: () => false,
        ),
        'cancelled RPC run',
      );
      unawaited(
        run.then((_) {
          returned = true;
        }),
      );
      // Runs before the bounded join registered above.
      addTearDown(() {
        if (!release.isCompleted) release.complete();
      });
      await entered.future;
      cancelled.complete();
      await Future<void>.delayed(Duration.zero);
      expect(returned, false);
      release.complete();
      final result = await run;
      expect(result.cancelled, true);
    },
    skip: !available,
    timeout: runTimeout,
  );
}
