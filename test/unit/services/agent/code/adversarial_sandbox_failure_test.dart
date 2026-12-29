// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/code/agent_code_sandbox.dart';
import 'package:unboundchat/services/agent/code/code_sandbox_process_owner.dart';
import 'package:unboundchat/services/agent/code/playwright_code_sandbox.dart';
import 'package:unboundchat/services/agent/code/webview_code_sandbox.dart';

void main() {
  final node = Platform.environment['UNBOUND_TEST_NODE'];
  final chromium = Platform.environment['UNBOUND_TEST_CHROMIUM'];
  final available = node != null && chromium != null;
  PlaywrightCodeSandbox sandbox() => PlaywrightCodeSandbox(
    paths: PlaywrightCodePaths(
      node: node!,
      chromium: chromium!,
      helper: '${Directory.current.path}/linux/browser/sandbox.mjs',
    ),
  );
  Future<CodeRunResult> cell(String code, {String pdf = ''}) =>
      sandbox().runWithRpc(
        CodeRunRequest(code: code, rpc: true, pdfSource: pdf),
        (tool, args) async => {'content': args['path'], 'ok': true},
        clockPaused: () => false,
      );

  test(
    'research keeps completed source evidence when a later source fails',
    () async {
      final result = await sandbox().runWithRpc(
        CodeRunRequest(
          code:
              "print((await tools.read_file({path:'source-a'})).content); await tools.read_file({path:'missing'});",
          rpc: true,
        ),
        (tool, args) async => args['path'] == 'missing'
            ? {'error': 'Source unavailable'}
            : {'content': 'verified-source-a'},
        clockPaused: () => false,
      );
      expect(result.ok, false);
      expect(result.stdout, 'verified-source-a');
      expect(result.error?['message'], 'Source unavailable');
    },
    skip: !available,
  );

  for (final scenario in <String, String>{
    'cyclic research result':
        'const r={}; r.self=r; print("completed"); return r;',
    'BigInt aggregate': 'print("completed"); return 2n;',
    'malformed analysis program': 'const = invalid;',
    'corrupt PDF module': 'print("unreachable");',
  }.entries) {
    test(
      '${scenario.key} fails and the next research cell recovers',
      () async {
        final failed = await cell(
          scenario.value,
          pdf: scenario.key == 'corrupt PDF module'
              ? 'export const = invalid;'
              : '',
        );
        expect(failed.ok, false);
        expect(failed.timedOut, false);
        expect(failed.error, isNotNull);
        final recovered = await cell(
          "print((await tools.read_file({path:'recovered'})).content);",
        );
        expect(recovered.ok, true);
        expect(recovered.stdout, 'recovered');
      },
      skip: !available,
    );
  }

  test(
    'stalled tool RPC times out and a fresh analysis cell recovers',
    () async {
      final pending = Completer<Map<String, Object?>>();
      final entered = Completer<void>();
      final deadline = Completer<void>();
      final nativeOwner = Completer<CodeSandboxProcessOwner>();
      var elapsed = Duration.zero;
      final engine = PlaywrightCodeSandbox(
        paths: sandbox().paths,
        rpcElapsedTime: () => elapsed,
        onOwnerReady: (owner) async => nativeOwner.complete(owner),
      );
      final run = engine.runWithRpc(
        CodeRunRequest(
          code: "await tools.read_file({path:'stalled'});",
          rpc: true,
          timeoutMs: 1000,
          onWorkTimeout: deadline.complete,
        ),
        (_, _) {
          entered.complete();
          return pending.future;
        },
        clockPaused: () => false,
      );
      var returned = false;
      unawaited(
        run.then<void>(
          (_) {
            returned = true;
          },
          onError: (Object error, StackTrace stack) {
            returned = true; // Original run remains joined below/at teardown.
          },
        ),
      );
      addTearDown(() async {
        if (!pending.isCompleted) pending.complete({'ok': true});
        await run;
      });
      await entered.future;
      // The deadline proof starts after real admission, regardless of how long
      // this host takes to launch Chromium and deliver the first RPC.
      elapsed = const Duration(seconds: 2);
      await deadline.future;
      // Coalesces the product's close and joins its actual kernel/child cleanup.
      await (await nativeOwner.future).close();
      await Future<void>.value();
      expect(pending.isCompleted, false);
      expect(
        returned,
        false,
        reason: 'Native retirement cannot detach the admitted held RPC effect.',
      );
      pending.complete({'ok': true});
      final failed = await run;
      expect(failed.timedOut, true);
      expect((await cell('return 42;')).result, 42);
    },
    skip: !available,
  );

  test(
    'stalled PDF initialization never reaches RPC and a fresh cell recovers',
    () async {
      var calls = 0;
      final result = await sandbox().runWithRpc(
        CodeRunRequest(
          code: "await tools.read_file({path:'unreached'});",
          rpc: true,
          timeoutMs: 1000,
          pdfSource:
              'await new Promise(()=>{}); export const GlobalWorkerOptions = {};',
        ),
        (_, _) async {
          calls++;
          return {'ok': true};
        },
        clockPaused: () => false,
      );
      expect(result.timedOut, true);
      expect(calls, 0);
      expect((await cell('return 44;')).result, 44);
    },
    skip: !available,
  );

  test('cancelled cell ignores a late completed tool RPC', () async {
    final entered = Completer<void>();
    final pending = Completer<Map<String, Object?>>();
    final cancelled = Completer<void>();
    final nativeOwner = Completer<CodeSandboxProcessOwner>();
    final engine = PlaywrightCodeSandbox(
      paths: sandbox().paths,
      rpcElapsedTime: () => Duration.zero,
      onOwnerReady: (owner) async => nativeOwner.complete(owner),
    );
    final running = engine.runWithRpc(
      CodeRunRequest(
        code: "await tools.read_file({path:'slow'});",
        rpc: true,
        cancellationSignal: cancelled.future,
      ),
      (_, _) {
        entered.complete();
        return pending.future;
      },
      clockPaused: () => false,
    );
    var returned = false;
    unawaited(
      running.then<void>(
        (_) {
          returned = true;
        },
        onError: (Object error, StackTrace stack) {
          returned = true; // Original run remains joined below/at teardown.
        },
      ),
    );
    addTearDown(() async {
      if (!cancelled.isCompleted) cancelled.complete();
      if (!pending.isCompleted) pending.complete({'content': 'late'});
      await running;
    });
    await entered.future;
    cancelled.complete();
    await cancelled.future;
    // Cancellation retires native work, while the admitted Dart RPC stays held.
    await (await nativeOwner.future).close();
    await Future<void>.value();
    expect(pending.isCompleted, false);
    expect(
      returned,
      false,
      reason: 'Cancellation cannot detach the admitted held RPC effect.',
    );
    pending.complete({'content': 'late'});
    expect((await running).cancelled, true);
    expect((await cell('return 43;')).result, 43);
  }, skip: !available);

  test(
    'native WebView console truncation accepts a split UTF-8 character',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'ub-native-source-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final helper = File('${directory.path}/probe.mjs');
      final module = Uri.file(
        '${Directory.current.path}/linux/browser/node_modules/playwright-core/index.mjs',
      );
      await helper.writeAsString('''
import {chromium} from ${jsonEncode(module.toString())};
const browser = await chromium.launch({executablePath:${jsonEncode(chromium)},chromiumSandbox:true,headless:true});
try {
 const page = await browser.newPage();
 const result = await page.evaluate(async body => {
   return await new (Object.getPrototypeOf(async function(){}).constructor)('code','inputs','rpcEnabled','stdlibSource','pdfSource','pdfWorkerSource','xlsxSource',body)("console.log('a'.repeat(32756)+'😀'.repeat(10)); return 42;",[],false,'','','','');
 }, ${jsonEncode(codeSandboxFunctionBody)});
 process.stdout.write(JSON.stringify(result));
} finally { await browser.close(); }
''');
      final process = await Process.run(node!, [helper.path]);
      expect(process.exitCode, 0, reason: '${process.stderr}');
      final result = CodeRunResult.fromPayload(
        jsonDecode(process.stdout as String) as Map<String, dynamic>,
      );
      expect(result.ok, true, reason: '${result.error}');
      expect(result.result, 42);
      expect(result.console.single['text'], endsWith('[truncated]'));
    },
    skip: !available,
  );
  test(
    'shipped PDF skill persists page evidence through native sandbox body',
    () async {
      final skill = await File(
        'assets/agent_skills/productivity/pdf/SKILL.md',
      ).readAsString();
      final code = RegExp(
        r'```js\n([\s\S]*?)\n```',
      ).firstMatch(skill)!.group(1)!;
      final pdf = await File('assets/agent_code/pdf.mjs').readAsString();
      final worker = await File(
        'assets/agent_code/pdf.worker.mjs',
      ).readAsString();
      const stream =
          'BT /F1 18 Tf 20 20 Td (Verified research evidence 3) Tj '
          '/F2 18 Tf (.) Tj /F1 18 Tf (5 days) Tj ET';
      final objects = [
        '<< /Type /Catalog /Pages 2 0 R >>',
        '<< /Type /Pages /Kids [3 0 R] /Count 1 >>',
        '<< /Type /Page /Parent 2 0 R /MediaBox [0 0 400 100] /Resources << /Font << /F1 4 0 R /F2 6 0 R >> >> /Contents 5 0 R >>',
        '<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>',
        '<< /Length ${stream.length} >>\nstream\n$stream\nendstream',
        '<< /Type /Font /Subtype /Type1 /BaseFont /Times-Roman >>',
      ];
      var document = '%PDF-1.4\n';
      final offsets = <int>[0];
      for (var i = 0; i < objects.length; i++) {
        offsets.add(utf8.encode(document).length);
        document += '${i + 1} 0 obj\n${objects[i]}\nendobj\n';
      }
      final xref = utf8.encode(document).length;
      document += 'xref\n0 ${objects.length + 1}\n0000000000 65535 f \n';
      for (final offset in offsets.skip(1)) {
        document += '${offset.toString().padLeft(10, '0')} 00000 n \n';
      }
      document +=
          'trailer\n<< /Size ${objects.length + 1} /Root 1 0 R >>\nstartxref\n$xref\n%%EOF\n';
      final directory = await Directory.systemTemp.createTemp('ub-pdf-skill-');
      addTearDown(() => directory.delete(recursive: true));
      final helper = File('${directory.path}/probe.mjs');
      final module = Uri.file(
        '${Directory.current.path}/linux/browser/node_modules/playwright-core/index.mjs',
      );
      await helper.writeAsString('''
import {chromium} from ${jsonEncode(module.toString())};
const browser = await chromium.launch({executablePath:${jsonEncode(chromium)},chromiumSandbox:true,headless:true});
try {
 const context=await browser.newContext({offline:true,serviceWorkers:'block'});
 await context.route('**/*',route=>route.abort());
 const page=await context.newPage();
 await page.setContent(${jsonEncode(codeSandboxHtml)});
 const result=await page.evaluate(async ({body,code,pdf,worker,base64})=>{
   const writes=[];
   window.flutter_inappwebview={callHandler:async (_,tool,args)=>{
     if(tool==='read_file') return {content_base64:base64};
     if(tool==='write_file') {writes.push(args);return {ok:true};}
     throw new Error('Unexpected tool');
   }};
   const value=await new (Object.getPrototypeOf(async function(){}).constructor)('code','inputs','rpcEnabled','stdlibSource','pdfSource','pdfWorkerSource','xlsxSource',body)(code,[],true,'',pdf,worker,'');
   return {value,writes};
 },${jsonEncode({'body': codeSandboxFunctionBody, 'code': code, 'pdf': pdf, 'worker': worker, 'base64': base64Encode(utf8.encode(document))})});
 process.stdout.write(JSON.stringify(result));
} finally {await browser.close();}
''');
      final process = await Process.run(node!, [helper.path]);
      expect(process.exitCode, 0, reason: '${process.stderr}');
      final payload =
          jsonDecode(process.stdout as String) as Map<String, dynamic>;
      final result = CodeRunResult.fromPayload(
        payload['value'] as Map<String, dynamic>,
      );
      expect(result.ok, true, reason: '${result.error}');
      expect(jsonDecode(result.stdout!), {
        'pages': 1,
        'firstPage': 1,
        'lastPage': 1,
      });
      final writes = payload['writes'] as List;
      expect(writes.single['path'], '/chat/extract/report-pages-1.md');
      expect(writes.single['content'], contains('## Page 1'));
      expect(
        writes.single['content'],
        contains('Verified research evidence 3.5 days'),
      );
    },
    skip: !available,
  );
}
