// SPDX-License-Identifier: MIT
// Synthetic native execution qualification, never a replay of private content.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:unboundchat/services/agent/code/agent_code_sandbox.dart';
import 'package:unboundchat/services/agent/code/webview_code_sandbox.dart';
import 'package:unboundchat/services/agent/code/fixed_pdf_parser.dart';

import 'diagnostic_package_guard.dart';

const _syntheticPdf =
    "%PDF-1.4\n1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n2 0 obj\n<< /Type /Pages /Kids [3 0 R] /Count 1 >>\nendobj\n3 0 obj\n<< /Type /Page /Parent 2 0 R /MediaBox [0 0 400 100] /Resources << /Font << /F1 4 0 R >> >> /Contents 5 0 R >>\nendobj\n4 0 obj\n<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>\nendobj\n5 0 obj\n<< /Length 55 >>\nstream\nBT /F1 18 Tf 20 20 Td (Synthetic phone PDF proof) Tj ET\nendstream\nendobj\nxref\n0 6\n0000000000 65535 f \n0000000009 00000 n \n0000000058 00000 n \n0000000115 00000 n \n0000000241 00000 n \n0000000311 00000 n \ntrailer\n<< /Size 6 /Root 1 0 R >>\nstartxref\n416\n%%EOF\n";

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    expect(Platform.isAndroid, true);
    expect(const bool.fromEnvironment('UNBOUND_RESEARCH_DIAGNOSTIC'), true);
    await requireDiagnosticPackage();
  });
  final receipts = <Map<String, Object?>>[];
  binding.reportData = {
    'classification': 'synthetic_native_only',
    'cases': receipts,
  };

  Future<void> guard(WidgetTester tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(body: Center(child: Text('Native research diagnostic'))),
      ),
    );
  }

  Future<CodeRunResult> cell(
    String code, {
    String pdf = '',
    int timeout = 15000,
  }) {
    return WebViewCodeSandbox().runWithRpc(
      CodeRunRequest(code: code, rpc: true, pdfSource: pdf, timeoutMs: timeout),
      (name, arguments) async => {'content': 'synthetic-source', 'ok': true},
      clockPaused: () => false,
    );
  }

  void record(String id, CodeRunResult result, {int? calls, int? elapsedMs}) {
    receipts.add({
      'id': id,
      'ok': result.ok,
      'timed_out': result.timedOut,
      'cancelled': result.cancelled,
      'elapsed_ms': elapsedMs ?? result.elapsedMs,
      'rpc_calls': ?calls,
    });
  }

  testWidgets('the weather date probe completes on cold and warm renderers', (
    tester,
  ) async {
    await guard(tester);
    final stdlib = await rootBundle.loadString('assets/agent_code/stdlib.js');
    for (final id in ['date_probe_cold', 'date_probe_warm']) {
      var calls = 0;
      final timer = Stopwatch()..start();
      final result = await WebViewCodeSandbox().runWithRpc(
        CodeRunRequest(
          code: 'console.log(new Date().toISOString())',
          rpc: true,
          stdlibSource: stdlib,
          timeoutMs: 15000,
        ),
        (_, _) async {
          calls++;
          return {'ok': true};
        },
        clockPaused: () => false,
      );
      record(id, result, calls: calls, elapsedMs: timer.elapsedMilliseconds);
      expect(timer.elapsedMilliseconds, lessThan(6000));
      expect(result.timedOut, false);
      expect(result.ok, true);
      expect(calls, 0);
      expect(result.console, hasLength(1));
      expect(
        DateTime.tryParse(result.console.single['text'] as String),
        isNotNull,
      );
    }
  });

  Future<CodeRunResult> enteredLoop() async {
    var entered = false;
    final result = await WebViewCodeSandbox().runWithRpc(
      CodeRunRequest(
        code: "await tools.read_file({path:'loop-entered'});while(true){}",
        rpc: true,
        timeoutMs: 10000,
      ),
      (_, _) async {
        entered = true;
        return {'ok': true};
      },
      clockPaused: () => false,
    );
    expect(
      entered,
      true,
      reason: 'The loop must start before its work deadline.',
    );
    return result;
  }

  testWidgets('a synchronous infinite loop times out and a new owner runs', (
    tester,
  ) async {
    await guard(tester);
    final timed = await enteredLoop();
    record('synchronous_loop_timeout', timed, calls: 1);
    expect(timed.timedOut, true);
    final recovered = await cell('return 45;');
    record('synchronous_loop_recovery', recovered);
    expect(recovered.result, 45);
  });

  testWidgets('Stop terminates a running loop and the next worker works', (
    tester,
  ) async {
    await guard(tester);
    final entered = Completer<void>(), cancel = Completer<void>();
    final running = WebViewCodeSandbox().runWithRpc(
      CodeRunRequest(
        code: "await tools.read_file({path:'loop-start'});while(true){}",
        rpc: true,
        cancellationSignal: cancel.future,
      ),
      (_, _) {
        entered.complete();
        return Future.value({'ok': true});
      },
      clockPaused: () => false,
    );
    try {
      await entered.future.timeout(const Duration(seconds: 10));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      cancel.complete();
      final result = await running.timeout(const Duration(seconds: 5));
      record('synchronous_loop_cancelled', result, calls: 1);
      expect(result.cancelled, true);
      expect(result.timedOut, false);
    } finally {
      if (!cancel.isCompleted) cancel.complete();
      await running;
    }
    final recovered = await cell('return 46;');
    record('stopped_loop_recovery', recovered);
    expect(recovered.result, 46);
  });

  testWidgets('a timed out loop leaves another native owner working', (
    tester,
  ) async {
    await guard(tester);
    final entered = Completer<void>(), cancelled = Completer<void>();
    final pending = Completer<Map<String, Object?>>();
    final sibling = WebViewCodeSandbox().runWithRpc(
      CodeRunRequest(
        code: "return (await tools.read_file({path:'sibling'})).content;",
        rpc: true,
        timeoutMs: 30000,
        cancellationSignal: cancelled.future,
      ),
      (_, _) {
        entered.complete();
        return pending.future;
      },
      clockPaused: () => false,
    );
    try {
      await entered.future.timeout(const Duration(seconds: 15));
      final timed = await enteredLoop();
      record('sibling_loop_timeout', timed);
      expect(timed.timedOut, true);
      pending.complete({'content': 'sibling survived'});
      final answer = await sibling.timeout(const Duration(seconds: 5));
      record('sibling_survives_loop', answer, calls: 1);
      expect(answer.result, 'sibling survived');
    } finally {
      cancelled.complete();
      if (!pending.isCompleted) pending.complete({'content': 'cleanup'});
      await sibling;
    }
  });
  testWidgets('the real PDF and spreadsheet libraries work in the worker', (
    tester,
  ) async {
    await guard(tester);
    final pdf = await WebViewCodeSandbox().runWithRpc(
      CodeRunRequest(
        code:
            "const doc=await PDFJS.getDocument({data:await ub.readBytes('proof.pdf'),disableFontFace:true}).promise; const page=await doc.getPage(1); const content=await page.getTextContent(); return content.items.map(x=>x.str).join(' ');",
        inputs: [
          CodeInputFile(
            name: 'proof.pdf',
            mimeType: 'application/pdf',
            data: utf8.encode(_syntheticPdf),
          ),
        ],
        pdfSource: await rootBundle.loadString('assets/agent_code/pdf.mjs'),
        pdfWorkerSource: await rootBundle.loadString(
          'assets/agent_code/pdf.worker.mjs',
        ),
        rpc: true,
        timeoutMs: 15000,
      ),
      (_, _) async => {'ok': true},
      clockPaused: () => false,
    );
    record('real_pdf_library', pdf);
    expect(pdf.ok, true, reason: '${pdf.error}');
    expect(pdf.result, contains('Synthetic phone PDF proof'));
    final sheet = await WebViewCodeSandbox().runWithRpc(
      CodeRunRequest(
        code:
            "const wb=XLSX.utils.book_new();XLSX.utils.book_append_sheet(wb,XLSX.utils.aoa_to_sheet([[42]]),'Data');const data=XLSX.write(wb,{type:'array',bookType:'xlsx'});const restored=XLSX.read(data,{type:'array'});return restored.Sheets.Data.A1.v;",
        xlsxSource: await rootBundle.loadString(
          'assets/agent_code/xlsx.full.min.js',
        ),
        rpc: true,
        timeoutMs: 15000,
      ),
      (_, _) async => {'ok': true},
      clockPaused: () => false,
    );
    record('real_sheet_library', sheet);
    expect(sheet.ok, true, reason: '${sheet.error}');
    expect(sheet.result, 42);
  });
  testWidgets('fixed PDF backend reads its original bytes on Android', (
    tester,
  ) async {
    await guard(tester);
    final timer = Stopwatch()..start();
    final result = await WebViewCodeSandbox().readPdfText(
      FixedPdfRequest(bytes: utf8.encode(_syntheticPdf)),
    );
    receipts.add({
      'id': 'fixed_pdf_bytes',
      'ok': result.category == FixedPdfCategory.complete,
      'timed_out': result.category == FixedPdfCategory.timeout,
      'cancelled': result.category == FixedPdfCategory.canceled,
      'elapsed_ms': timer.elapsedMilliseconds,
    });
    expect(result.category, FixedPdfCategory.complete);
    expect(result.pages, 1);
    expect(result.text, contains('Synthetic phone PDF proof'));
  });
  testWidgets('worker code cannot fetch a network or device file', (
    tester,
  ) async {
    await guard(tester);
    final listener = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    var requests = 0;
    final listening = listener.listen((request) {
      requests++;
      request.response.write('sent');
      unawaited(request.response.close());
    });
    try {
      final local = 'http://127.0.0.1:${listener.port}/egress';
      final result = await cell(
        "const denied=[];for(const url of ['data:,x','https://example.com/',${jsonEncode(local)},'file:///etc/passwd']){try{await fetch(url,{mode:'no-cors'});denied.push(false);}catch(_){denied.push(true);}}return denied;",
      );
      record('native_network_denied', result);
      expect(result.ok, true);
      expect(result.result, [true, true, true, true]);
      expect(
        requests,
        0,
        reason: 'A sent request must reach the local listener.',
      );
    } finally {
      await listener.close(force: true);
      await listening.cancel();
    }
  });
  testWidgets('native bootstrap and RPC execute, then recover', (tester) async {
    await guard(tester);
    var calls = 0;
    final result = await WebViewCodeSandbox().runWithRpc(
      CodeRunRequest(
        code: "return (await tools.read_file({path:'synthetic'})).content;",
        rpc: true,
        timeoutMs: 15000,
      ),
      (name, arguments) async {
        calls++;
        expect(name, 'read_file');
        return {'content': 'synthetic-source', 'ok': true};
      },
      clockPaused: () => false,
    );
    record('bootstrap_rpc', result, calls: calls);
    expect(result.ok, true);
    expect(result.result, 'synthetic-source');
    expect(calls, 1);
    final recovered = await cell('return 42;');
    record('bootstrap_recovery', recovered);
    expect(recovered.result, 42);
  });

  testWidgets('stalled initialization reaches zero RPC and recovers', (
    tester,
  ) async {
    await guard(tester);
    expect((await cell('return 41;')).ok, true);
    var calls = 0;
    final stalled = await WebViewCodeSandbox().runWithRpc(
      CodeRunRequest(
        code: "await tools.read_file({path:'unreached'});",
        rpc: true,
        timeoutMs: 3000,
        pdfSource:
            'await new Promise(()=>{}); export const GlobalWorkerOptions = {};',
      ),
      (_, _) async {
        calls++;
        return {'ok': true};
      },
      clockPaused: () => false,
    );
    record('zero_rpc_initialization_stall', stalled, calls: calls);
    expect(stalled.timedOut, true);
    expect(calls, 0);
    final recovered = await cell('return 43;');
    record('initialization_recovery', recovered);
    expect(recovered.result, 43);
  });

  testWidgets('Stop joins a pending native RPC before returning', (
    tester,
  ) async {
    await guard(tester);
    final entered = Completer<void>();
    final pending = Completer<Map<String, Object?>>();
    final cancellation = Completer<void>();
    final running = WebViewCodeSandbox().runWithRpc(
      CodeRunRequest(
        code: "return await tools.read_file({path:'pending'});",
        rpc: true,
        cancellationSignal: cancellation.future,
        timeoutMs: 15000,
      ),
      (_, _) {
        entered.complete();
        return pending.future;
      },
      clockPaused: () => false,
    );
    try {
      await entered.future.timeout(const Duration(seconds: 15));
      cancellation.complete();
      var settled = false;
      final observed = running.then((result) {
        settled = true;
        return result;
      });
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(settled, false, reason: 'Stop must join the admitted RPC effect.');
      pending.complete({'content': 'late synthetic result'});
      final stopped = await observed.timeout(const Duration(seconds: 5));
      record('pending_rpc_cancelled', stopped, calls: 1);
      expect(stopped.cancelled, true);
    } finally {
      if (!cancellation.isCompleted) cancellation.complete();
      if (!pending.isCompleted) {
        pending.complete({'content': 'late synthetic result'});
      }
      await running;
    }
    final recovered = await cell('return 44;');
    record('cancellation_recovery', recovered);
    expect(recovered.result, 44);
  });

  testWidgets(
    'native initialization failure is bounded and a new renderer runs',
    (tester) async {
      await guard(tester);
      final failed = await cell('return 1;', pdf: 'export const = invalid;');
      record('corrupt_module', failed);
      expect(failed.ok, false);
      expect(failed.timedOut, false);
      final recovered = await cell('return 45;');
      record('corrupt_module_recovery', recovered);
      expect(recovered.result, 45);
    },
  );
}
