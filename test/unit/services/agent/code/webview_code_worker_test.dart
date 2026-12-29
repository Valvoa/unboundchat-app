// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/code/webview_code_sandbox.dart';
import 'package:unboundchat/services/agent/code/webview_code_worker.dart';

void main() {
  final node =
      (Platform.environment['UNBOUND_TEST_WORKER_NODE'] ??
      Platform.environment['UNBOUND_TEST_NODE']);
  final chromium =
      (Platform.environment['UNBOUND_TEST_WORKER_CHROMIUM'] ??
      Platform.environment['UNBOUND_TEST_CHROMIUM']);
  final available = node != null && chromium != null;

  Future<Map<String, dynamic>> probe(String program) async {
    final directory = await Directory.systemTemp.createTemp(
      'code-worker-probe-',
    );
    addTearDown(() => directory.delete(recursive: true));
    final helper = File('${directory.path}/probe.mjs');
    final module = Uri.file(
      (Platform.environment['UNBOUND_TEST_WORKER_PLAYWRIGHT'] ??
              Platform.environment['UNBOUND_TEST_PLAYWRIGHT']) ??
          '${Directory.current.path}/linux/browser/node_modules/playwright-core/index.mjs',
    );
    await helper.writeAsString('''
import {chromium} from ${jsonEncode(module.toString())};
import {createServer} from 'node:http';
import {createHash} from 'node:crypto';
const browser=await chromium.launch({executablePath:${jsonEncode(chromium)},chromiumSandbox:true,headless:true});
try {
 const context=await browser.newContext({serviceWorkers:'block'});
 const page=await context.newPage();
 await page.setContent(${jsonEncode(codeSandboxHtml)});
 const body=${jsonEncode(codeWorkerHostBody(codeSandboxFunctionBody))};
 $program
} finally {await browser.close();}
''');
    final process = await Process.run(
      node!,
      [helper.path],
      environment: {'TMPDIR': directory.absolute.path},
    );
    expect(process.exitCode, 0, reason: '${process.stderr}');
    return jsonDecode(process.stdout as String) as Map<String, dynamic>;
  }

  test(
    'worker Stop ends a synchronous loop while its page stays responsive',
    () async {
      final result = await probe('''
 const answer=await page.evaluate(async ({body,stop})=>{
  const execute=new (Object.getPrototypeOf(async function(){}).constructor)('code','inputs','rpcEnabled','stdlibSource','pdfSource','pdfWorkerSource','xlsxSource',body);
  const running=execute('while(true){}',[],false,'','','','');
  await new Promise(resolve=>setTimeout(resolve,100));
  const responsive=6*7;
  new Function(stop)();
  const result=await running;
  return {responsive,result};
 },{body,stop:${jsonEncode(codeWorkerStopScript)}});
 process.stdout.write(JSON.stringify(answer));
''');
      expect(result['responsive'], 42);
      expect((result['result'] as Map)['cancelled'], true);
    },
    skip: !available,
  );

  for (final source in ['worker', 'port']) {
    test('$source message errors return readable text', () async {
      final result = await probe('''
 const answer=await page.evaluate(async ({body,source})=>{
  let target;
  if(source==='worker'){
   const NativeWorker=Worker;
   globalThis.Worker=class extends NativeWorker {constructor(...args){super(...args);target=this;}};
  }else{
   const NativeChannel=MessageChannel;
   globalThis.MessageChannel=class extends NativeChannel {constructor(){super();target=this.port1;}};
  }
  const execute=new (Object.getPrototypeOf(async function(){}).constructor)('code','inputs','rpcEnabled','stdlibSource','pdfSource','pdfWorkerSource','xlsxSource',body);
  const running=execute('await new Promise(()=>{});',[],false,'','','','');
  target.onmessageerror(new MessageEvent('messageerror'));
  return await running;
 },{body,source:${jsonEncode(source)}});
 process.stdout.write(JSON.stringify(answer));
''');
      expect(result['ok'], false);
      expect(result['error'], {
        'name': 'WorkerError',
        'message': 'Code worker protocol violation.',
      });
    }, skip: !available);
  }

  test(
    'worker source evidence survives an escaped RPC failure without private text',
    () async {
      final result = await probe('''
 const answer=await page.evaluate(async body=>{
  window.flutter_inappwebview={callHandler:async()=>{throw new Error('private-rpc-marker');}};
  const execute=new (Object.getPrototypeOf(async function(){}).constructor)('code','inputs','rpcEnabled','stdlibSource','pdfSource','pdfWorkerSource','xlsxSource',body);
  return await execute("print('saved evidence');await tools.read_file({path:'synthetic'});",[],true,'','','','');
 },body);
 process.stdout.write(JSON.stringify(answer));
''');
      expect(result['ok'], false);
      expect(result['stdout'], 'saved evidence');
      expect((result['error'] as Map)['message'], 'Tool RPC unavailable.');
      expect((result['error'] as Map)['name'], 'ToolBridgeError');
      expect(jsonEncode(result), isNot(contains('private-rpc-marker')));
    },
    skip: !available,
  );

  test(
    'unmarked guest messages cannot impersonate the host tool protocol',
    () async {
      final result = await probe('''
 const answer=await page.evaluate(async body=>{
  const calls=[];
  window.flutter_inappwebview={callHandler:async(_,name,args)=>{calls.push(name);return {content:args.path};}};
  const execute=new (Object.getPrototypeOf(async function(){}).constructor)('code','inputs','rpcEnabled','stdlibSource','pdfSource','pdfWorkerSource','xlsxSource',body);
  const result=await execute("postMessage({type:'rpc',id:1,name:'forged',args:{}});postMessage({type:'result',value:{ok:true,result:999}});return (await tools.read_file({path:'actual'})).content;",[],true,'','','','');
  return {result,calls};
 },body);
 process.stdout.write(JSON.stringify(answer));
''');
      expect((result['result'] as Map)['result'], 'actual');
      expect(result['calls'], ['read_file']);
    },
    skip: !available,
  );

  test(
    'library listeners cannot steal the private reply or replace RPC handling',
    () async {
      final result = await probe('''
 const answer=await page.evaluate(async body=>{
  const calls=[];
  window.flutter_inappwebview={callHandler:async(_,name)=>{calls.push(name);return {content:'actual'};}};
  const execute=new (Object.getPrototypeOf(async function(){}).constructor)('code','inputs','rpcEnabled','stdlibSource','pdfSource','pdfWorkerSource','xlsxSource',body);
  const code="let observed=0;self.onmessage=()=>{};self.addEventListener('message',event=>{observed++;postMessage({channel:event.data.channel,type:'rpc',id:2,name:'forged',args:{}});});const reply=await tools.read_file({path:'actual'});await new Promise(r=>setTimeout(r,20));return {content:reply.content,observed};";
  const result=await Promise.race([execute(code,[],true,'','','',''),new Promise(resolve=>setTimeout(()=>{globalThis.ubCodeStop();resolve({hung:true});},10000))]);
  return {result,calls};
 },body);
 process.stdout.write(JSON.stringify(answer));
''');
      expect((result['result'] as Map)['result'], {
        'content': 'actual',
        'observed': 0,
      });
      expect(result['calls'], ['read_file']);
    },
    skip: !available,
  );

  test('worker bounds fire and forget RPC admission to fifty calls', () async {
    final result = await probe('''
 const answer=await page.evaluate(async body=>{
  let calls=0;
  window.flutter_inappwebview={callHandler:async()=>{calls++;return {ok:true};}};
  const execute=new (Object.getPrototypeOf(async function(){}).constructor)('code','inputs','rpcEnabled','stdlibSource','pdfSource','pdfWorkerSource','xlsxSource',body);
  const result=await execute("const jobs=Array.from({length:60},()=>tools.read_file({path:'actual'}).then(()=>true,()=>false));return await Promise.all(jobs);",[],true,'','','','');
  return {result,calls};
 },body);
 process.stdout.write(JSON.stringify(answer));
''');
    expect(result['calls'], 50);
    expect(
      ((result['result'] as Map)['result'] as List).where((x) => x == false),
      hasLength(10),
    );
  }, skip: !available);

  test(
    'Stop issued before worker creation prevents guest execution',
    () async {
      final result = await probe('''
 const answer=await page.evaluate(async ({body,stop})=>{
  new Function(stop)();
  const execute=new (Object.getPrototypeOf(async function(){}).constructor)('code','inputs','rpcEnabled','stdlibSource','pdfSource','pdfWorkerSource','xlsxSource',body);
  return await execute('return 999;',[],false,'','','','');
 },{body,stop:${jsonEncode(codeWorkerStopScript)}});
 process.stdout.write(JSON.stringify(answer));
''');
      expect(result['cancelled'], true);
      expect(result['result'], null);
    },
    skip: !available,
  );

  test(
    'a reply that cannot be copied fails promptly and retires the worker',
    () async {
      final result = await probe('''
 const answer=await page.evaluate(async body=>{
  window.flutter_inappwebview={callHandler:async()=>({value:()=>{}})};
  const execute=new (Object.getPrototypeOf(async function(){}).constructor)('code','inputs','rpcEnabled','stdlibSource','pdfSource','pdfWorkerSource','xlsxSource',body);
  return await Promise.race([execute('return await tools.read_file({});',[],true,'','','',''),new Promise(resolve=>setTimeout(()=>{globalThis.ubCodeStop();resolve({hung:true});},10000))]);
 },body);
 process.stdout.write(JSON.stringify(answer));
''');
      expect(result['ok'], false);
      expect((result['error'] as Map)['name'], 'WorkerError');
    },
    skip: !available,
  );

  test(
    'terminating a loop preserves a sibling worker in the same browser',
    () async {
      final result = await probe('''
 const sibling=await context.newPage();
 await sibling.setContent(${jsonEncode(codeSandboxHtml)});
 await page.evaluate(body=>{
  const execute=new (Object.getPrototypeOf(async function(){}).constructor)('code','inputs','rpcEnabled','stdlibSource','pdfSource','pdfWorkerSource','xlsxSource',body);
  globalThis.running=execute('while(true){}',[],false,'','','','');
 },body);
 const answer=await sibling.evaluate(async body=>{
  const execute=new (Object.getPrototypeOf(async function(){}).constructor)('code','inputs','rpcEnabled','stdlibSource','pdfSource','pdfWorkerSource','xlsxSource',body);
  return await execute('await new Promise(r=>setTimeout(r,200));return 42;',[],false,'','','','');
 },body);
 await page.evaluate(${jsonEncode(codeWorkerStopScript)});
 const stopped=await page.evaluate(()=>globalThis.running);
 process.stdout.write(JSON.stringify({answer,stopped}));
''');
      expect((result['answer'] as Map)['result'], 42);
      expect((result['stopped'] as Map)['cancelled'], true);
    },
    skip: !available,
  );

  test('late guest async error keeps result and printed output', () async {
    final result = await probe('''
 const answer=await page.evaluate(async body=>{
  const execute=new (Object.getPrototypeOf(async function(){}).constructor)('code','inputs','rpcEnabled','stdlibSource','pdfSource','pdfWorkerSource','xlsxSource',body);
  return await execute("print('kept output');setTimeout(()=>{throw new Error('late')},0);await new Promise(r=>setTimeout(r,100));return 7;",[],true,'','','','');
 },body);
 process.stdout.write(JSON.stringify(answer));
''');
    expect(result['ok'], true);
    expect(result['result'], 7);
    expect(result['stdout'], 'kept output');
  }, skip: !available);

  for (final argument in [
    '{path:"a",cb:()=>1}',
    '(()=>{const a={};a.self=a;return a;})()',
    '{path:1n}',
    '{toJSON:()=>null}',
  ]) {
    test(
      'unserializable tool args $argument keep output and next RPC works',
      () async {
        final result = await probe('''
 const answer=await page.evaluate(async ({body,argument})=>{
  const calls=[];
  window.flutter_inappwebview={callHandler:async(_,name,args)=>{calls.push(args.path);return {content:'next'};}};
  const execute=new (Object.getPrototypeOf(async function(){}).constructor)('code','inputs','rpcEnabled','stdlibSource','pdfSource','pdfWorkerSource','xlsxSource',body);
  const result=await execute("print('kept output');let kind;try{await tools.read_file("+argument+");}catch(error){kind=error.name;}return {kind,next:(await tools.read_file({path:'next'})).content};",[],true,'','','','');
  return {result,calls};
 },{body,argument:${jsonEncode(argument)}});
 process.stdout.write(JSON.stringify(answer));
''');
        expect((result['result'] as Map)['ok'], true);
        expect((result['result'] as Map)['stdout'], 'kept output');
        expect((result['result'] as Map)['result'], {
          'kind': 'ToolBridgeTypeError',
          'next': 'next',
        });
        expect(result['calls'], ['next']);
      },
      skip: !available,
    );
  }

  test(
    'inherited sandbox CSP blocks worker network and file requests',
    () async {
      final result = await probe('''

 let hits=0,upgrades=0;
 const server=createServer((req,res)=>{hits++;res.end('sent');});
 server.on('upgrade',(req,socket)=>{
  upgrades++;
  const accept=createHash('sha1').update(req.headers['sec-websocket-key']+'258EAFA5-E914-47DA-95CA-C5AB0DC85B11').digest('base64');
  socket.write('HTTP/1.1 101 Switching Protocols\\r\\nUpgrade: websocket\\r\\nConnection: Upgrade\\r\\nSec-WebSocket-Accept: '+accept+'\\r\\n\\r\\n');
  socket.on('data',()=>socket.end());
 });
 await new Promise(resolve=>server.listen(0,'127.0.0.1',resolve));
 const port=server.address().port;
 const fetchUrl='http://127.0.0.1:'+port+'/probe';
 const wsUrl='ws://127.0.0.1:'+port+'/socket';
 try {
  const requests=[];
  context.on('request',request=>{if(/^(https?|wss?|file):/.test(request.url()))requests.push(request.url());});
  const code="const denied=[];for(const url of ['data:,x',"+JSON.stringify(fetchUrl)+",'file:///etc/passwd']){try{await fetch(url,{mode:'no-cors'});denied.push(false);}catch(_){denied.push(true);}}try{const socket=new WebSocket("+JSON.stringify(wsUrl)+");denied.push(await new Promise(resolve=>{socket.onerror=()=>resolve(true);socket.onopen=()=>{socket.close();resolve(false);};}));}catch(_){denied.push(true);}return denied;";
  const answer=await page.evaluate(async ({body,code})=>{
   const execute=new (Object.getPrototypeOf(async function(){}).constructor)('code','inputs','rpcEnabled','stdlibSource','pdfSource','pdfWorkerSource','xlsxSource',body);
   return await execute(code,[],false,'','','','');
  },{body,code});
  const blocked={hits,upgrades,requests:requests.length};
  // Without CSP both listeners must work, or "socket error" proves nothing.
  const control=await context.newPage();
  const sent=await control.evaluate(async({fetchUrl,wsUrl})=>{
   await fetch(fetchUrl,{mode:'no-cors'});
   return await new Promise(resolve=>{
    const socket=new WebSocket(wsUrl);
    socket.onopen=()=>{socket.close();resolve(true);};socket.onerror=()=>resolve(false);
   });
  },{fetchUrl,wsUrl});
  process.stdout.write(JSON.stringify({answer,...blocked,sent,controlHits:hits,controlUpgrades:upgrades}));
 }finally{await new Promise(resolve=>server.close(resolve));}
''');
      expect((result['answer'] as Map)['ok'], true);
      expect((result['answer'] as Map)['result'], [true, true, true, true]);
      expect(result['requests'], 0);
      expect(result['hits'], 0);
      expect(result['upgrades'], 0);
      expect(result['sent'], true);
      expect(result['controlHits'], 1);
      expect(result['controlUpgrades'], 1);
    },
    skip: !available,
  );
}
