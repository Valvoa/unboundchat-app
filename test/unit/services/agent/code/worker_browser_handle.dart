// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/code/agent_code_sandbox.dart';
import 'package:unboundchat/services/agent/code/webview_code_sandbox.dart';
import 'package:unboundchat/services/agent/code/webview_code_worker.dart';

/// Exercises the production Dart deadline/effect owner with its actual JS body.
/// This substitutes Chromium for the Android plugin, not for device proof.
final class WorkerBrowserHandle
    implements CodeRpcWebViewHandle, CodeStoppingWebViewHandle {
  /// Guest code logs this to the real console as its first statement.
  static const guestEntry = "globalThis.console.log('guest-entered');";

  /// Completes when the browser reports [guestEntry], so only running guest
  /// code can complete it; a sent command cannot.
  final guestEntered = Completer<void>();
  final stopped = Completer<void>();
  final reply = Completer<Map<String, dynamic>>();
  Process? _process;
  Directory? _directory;
  bool _stopRequested = false;
  bool disposed = false;
  Future<void>? _closing;

  static String get _playwright =>
      Platform.environment['UNBOUND_TEST_WORKER_PLAYWRIGHT'] ??
      Platform.environment['UNBOUND_TEST_PLAYWRIGHT'] ??
      '${Directory.current.path}/linux/browser/node_modules/playwright-core/index.mjs';

  static bool get available =>
      (Platform.environment['UNBOUND_TEST_WORKER_NODE'] ??
              Platform.environment['UNBOUND_TEST_NODE']) !=
          null &&
      (Platform.environment['UNBOUND_TEST_WORKER_CHROMIUM'] ??
              Platform.environment['UNBOUND_TEST_CHROMIUM']) !=
          null &&
      File(_playwright).existsSync();

  @override
  Future<Map<String, dynamic>> run(CodeRunRequest request) => _run(request);

  @override
  Future<Map<String, dynamic>> runWithRpc(
    CodeRunRequest request,
    CodeRpcHandler handler,
  ) => _run(request, handler);

  Future<Map<String, dynamic>> _run(
    CodeRunRequest request, [
    CodeRpcHandler? handler,
  ]) async {
    final directory = _directory = await Directory.systemTemp.createTemp(
      'code-worker-owner-',
    );
    addTearDown(() async {
      if (await directory.exists()) await directory.delete(recursive: true);
    });
    final module = Uri.file(_playwright);
    final helper = File('${directory.path}/owner.mjs');
    final arguments = [
      request.code,
      request.inputs.map((input) => input.toPayload()).toList(),
      handler != null,
      request.stdlibSource,
      request.pdfSource,
      request.pdfWorkerSource,
      request.xlsxSource,
    ];
    await helper.writeAsString('''
import {chromium} from ${jsonEncode(module.toString())};
import {createInterface} from 'node:readline';
const emit=value=>process.stdout.write(JSON.stringify(value)+'\\n');
let page,stop=false;
const pending=new Map();
const browser=await chromium.launch({executablePath:${jsonEncode((Platform.environment['UNBOUND_TEST_WORKER_CHROMIUM'] ?? Platform.environment['UNBOUND_TEST_CHROMIUM']))},chromiumSandbox:true,headless:true});
const lines=createInterface({input:process.stdin});
lines.on('line',async line=>{
 const msg=JSON.parse(line);
 if(msg.type==='rpc_reply'){pending.get(msg.id)?.(msg.reply);pending.delete(msg.id);}
 if(msg.type==='stop'){
  stop=true;
  if(page){await page.evaluate(${jsonEncode(codeWorkerStopScript)});emit({type:'stopped'});}
 }
 if(msg.type==='close'){await browser.close();lines.close();}
});
try {
 const context=await browser.newContext({serviceWorkers:'block'});
 page=await context.newPage();
 page.on('console',message=>{if(message.text()==='guest-entered')emit({type:'guest_entered'});});
 await page.setContent(${jsonEncode(codeSandboxHtml)});
 let id=0;
 await page.exposeFunction('nativeTool',async(name,args)=>{
  const key=++id;
  const answer=new Promise(resolve=>pending.set(key,resolve));
  emit({type:'rpc',id:key,name,args});
  return await answer;
 });
 await page.evaluate(()=>{window.flutter_inappwebview={callHandler:(_,name,args)=>window.nativeTool(name,args)};});
 if(stop){await page.evaluate(${jsonEncode(codeWorkerStopScript)});emit({type:'stopped'});}
 const running=page.evaluate(async({body,args})=>{
  const execute=new (Object.getPrototypeOf(async function(){}).constructor)('code','inputs','rpcEnabled','stdlibSource','pdfSource','pdfWorkerSource','xlsxSource',body);
  return await execute(...args);
 },{body:${jsonEncode(codeWorkerHostBody(codeSandboxFunctionBody))},args:${jsonEncode(arguments)}});
 emit({type:'result',value:await running});
} catch(error){emit({type:'error',message:String(error)});await browser.close();lines.close();}
''');
    final process = _process = await Process.start(
      (Platform.environment['UNBOUND_TEST_WORKER_NODE'] ??
          Platform.environment['UNBOUND_TEST_NODE'])!,
      [helper.path],
      environment: {'TMPDIR': directory.absolute.path},
    );
    // A case that stops early must not leave its browser running.
    addTearDown(() async {
      process.kill();
      await process.exitCode;
    });
    final errors = <String>[];
    process.stderr.transform(utf8.decoder).listen(errors.add);
    process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen((line) async {
          final row = jsonDecode(line) as Map<String, dynamic>;
          switch (row['type']) {
            case 'guest_entered':
              if (!guestEntered.isCompleted) guestEntered.complete();
            case 'stopped':
              if (!stopped.isCompleted) stopped.complete();
            case 'result':
              if (!reply.isCompleted) {
                reply.complete(Map<String, dynamic>.from(row['value'] as Map));
              }
            case 'error':
              if (!reply.isCompleted) {
                reply.completeError(StateError(row['message'] as String));
              }
            case 'rpc':
              Map<String, Object?> answer;
              try {
                answer = await handler!(
                  row['name'] as String,
                  Map<String, Object?>.from(row['args'] as Map),
                );
              } catch (error) {
                answer = {'error': 'Test tool effect failed.'};
              }
              if (!disposed) {
                process.stdin.writeln(
                  jsonEncode({
                    'type': 'rpc_reply',
                    'id': row['id'],
                    'reply': answer,
                  }),
                );
              }
          }
        });
    unawaited(
      process.exitCode.then((code) {
        if (!reply.isCompleted) {
          reply.completeError(
            StateError('Worker test process exited $code: $errors'),
          );
        }
      }),
    );
    if (_stopRequested) _sendStop();
    return reply.future;
  }

  void _sendStop() => _process?.stdin.writeln('{"type":"stop"}');

  @override
  void stopExecution() {
    if (_stopRequested) return;
    _stopRequested = true;
    _sendStop();
  }

  @override
  Future<void> dispose() => _closing ??= _dispose();

  Future<void> _dispose() async {
    disposed = true;
    final process = _process;
    if (process != null) {
      await stopped.future;
      await reply.future;
      process.stdin.writeln('{"type":"close"}');
      final exit = await process.exitCode;
      if (exit != 0) throw StateError('Worker browser close failed: $exit');
    }
    await _directory?.delete(recursive: true);
  }
}
