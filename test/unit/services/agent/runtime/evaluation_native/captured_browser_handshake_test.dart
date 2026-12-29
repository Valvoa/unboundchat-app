// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  for (final mode in [
    'download',
    'ws',
    'download_hold',
    'extras_hold',
    'download_dialog',
    'extras_dialog',
  ]) {
    test(
      '$mode fixture waits for native completion rather than host time',
      () async {
        final root = await Directory.systemTemp.createTemp('native-handshake-');
        try {
          final script = File('${root.path}/handshake.mjs');
          await script.writeAsString(_script);
          final result = await Process.run(
            Platform.environment['UNBOUND_RESEARCH_TEST_NODE'] ?? 'node',
            [script.path, mode, Directory.current.path],
          );
          expect(
            result.exitCode,
            0,
            reason: '${result.stdout}\n${result.stderr}',
          );
        } finally {
          await root.delete(recursive: true);
        }
      },
    );
  }
}

// Execute the actual fixture hooks with controlled CDP and filesystem seams.
// Virtual timer callbacks drain immediately while native completion stays held.
const _script = r'''
import assert from 'node:assert/strict';
import {readFile} from 'node:fs/promises';
import {createHash} from 'node:crypto';
import {EventEmitter} from 'node:events';
const [mode, repo] = process.argv.slice(2);
const AsyncFunction = Object.getPrototypeOf(async function(){}).constructor;
const turn = () => new Promise(resolve => setImmediate(resolve));
const timer = callback => queueMicrotask(callback);
const records = [];
let release;
const native = new Promise(resolve => { release = resolve; });
const session = new EventEmitter();
if (mode.endsWith('_hold')) {
  const variant = mode.split('_')[0];
  const source = await readFile(repo+'/test/helpers/research_native/captured_browser_templates/'+variant+'_command.inc.mjs','utf8');
  const files = {
    readFile: async () => JSON.stringify({mode:'held_extras',hold_method:'axExtract',hold_occurrence:1}),
    appendFile: async (_, text) => { records.push(JSON.parse(text)); },
  };
  let closing = false;
  let time = 0;
  const assertOpen = () => { if (closing) throw new Error('native_closed'); };
  const factory = new Function('capturedFixtureRoot','fakeFs','createHash',
    'setTimeout','Date','capturedShutdown','assertOpen','hostDialogTriggered',
    'heldCommandOccurrence','closing',
    source.replace("await import('node:fs/promises')",'fakeFs')+'\nreturn instrumentDeclared;');
  const instrument = factory('/fixture',files,createHash,timer,
    {now:()=>time+=20001},native,assertOpen,false,0,false);
  let outcome;
  const work = instrument({id:1,method:'axExtract',params:{}}).then(
    ()=>{outcome='success';},error=>{outcome=error.message;});
  await turn();
  const premature = outcome;
  closing = true;
  release();
  await work;
  assert.equal(premature,undefined,'Held native dispatch escaped before shutdown');
  assert.equal(outcome,'native_closed','Held command must observe genuine shutdown');
} else if (mode.endsWith('_dialog')) {
  const variant = mode.split('_')[0];
  const source = await readFile(repo+'/test/helpers/research_native/captured_browser_templates/'+variant+'_command.inc.mjs','utf8');
  const files = {
    readFile: async () => JSON.stringify({native_dialog:true}),
    appendFile: async (_, text) => { records.push(JSON.parse(text)); },
  };
  const page = new EventEmitter();
  const pageSession = {send:async()=>{}};
  const factory = new Function('capturedFixtureRoot','fakeFs','page','pageSession',
    'setTimeout','hostDialogTriggered',
    source.replace("await import('node:fs/promises')",'fakeFs')+'\nreturn instrumentDeclared;');
  const instrument = factory('/fixture',files,page,pageSession,timer,false);
  const work = instrument({id:1,method:'dialogState',params:{}});
  await turn();
  const premature = records.some(row=>row.kind==='host_synthetic_dialog_triggered');
  page.emit('dialog',{type:()=> 'alert'});
  await work;
  assert.equal(premature,false,'Dialog setup completed before native dialog arrival');
  assert.equal(records.filter(row=>row.kind==='actual_native_dialog').length,1);
} else if (mode === 'download') {
  const route = {url:'https://fixture.example/download.bin'};
  const files = {
    readFile: async path => JSON.stringify(path.endsWith('control.json')
      ? {synthetic_download:true} : route),
    appendFile: async (_, text) => { records.push(JSON.parse(text)); },
  };
  const downloads = {completed:[], tasks:new Set()};
  const copying = native.then(() => { downloads.completed.push({bytes:52}); });
  downloads.tasks.add(copying);
  const page = {send: async () => {
    session.emit('Browser.downloadWillBegin', {guid:'synthetic-guid',url:route.url});
    session.emit('Browser.downloadProgress', {guid:'synthetic-guid',state:'completed'});
  }};
  const source = await readFile(repo+'/test/helpers/research_native/captured_browser_templates/download_command.inc.mjs','utf8');
  const factory = new Function('capturedFixtureRoot','downloads','browserSession',
    'pageSession','tabState','fakeFs','setTimeout','hostDialogTriggered',
    source.replace("await import('node:fs/promises')", 'fakeFs')+'\nreturn instrumentDeclared;');
  const instrument = factory('/fixture',downloads,session,page,()=>({pageSession:page}),files,timer,false);
  const work = instrument({id:1,method:'take_downloads',params:{}});
  await turn();
  const premature = records.some(row => row.kind === 'actual_download_ready');
  release();
  await work;
  assert.equal(premature,false,'Download setup published ready before the native copy settled');
  assert.equal(records.find(row=>row.kind==='actual_download_ready').count,1);
} else {
  const body = Buffer.from('controlled document');
  const route = {url:'https://fixture.example/document',bytes:body.length,
    sha256:createHash('sha256').update(body).digest('hex'),status:200,headers:{}};
  const files = {
    readFile: async path => path.endsWith('captured.html') ? body : JSON.stringify(
      path.endsWith('control.json') ? {mode:'ws'} : route),
    appendFile: async () => {}, writeFile: async () => {}, rename: async () => {},
  };
  const http = {createServer: () => ({on(){},listen(_port,_host,done){done();},
    address(){return {port:12345};},close(done){done();}})};
  let evaluated = false;
  let documentReady = false;
  const pageSession = {send: async () => { evaluated = true; return {}; }};
  const page = {waitForURL: async (url, options) => {
    assert.equal(url,route.url);
    assert.equal(options.waitUntil,'domcontentloaded');
    await native;
    documentReady = true;
  }};
  session.send = async () => {};
  const source = await readFile(repo+'/test/helpers/research_native/captured_browser_templates/captured_route.inc.mjs','utf8');
  const execute = new AsyncFunction('capturedFixtureRoot','fakeFs','fakeHttp',
    'createHash','rawUrl','method','event','browserSession','pageSession','tabState','setTimeout',
    source.replace("await import('node:fs/promises')",'fakeFs')
      .replace("await import('node:http')",'fakeHttp'));
  const work = execute('/fixture',files,http,createHash,route.url,'get',
    {requestId:1},session,pageSession,()=>({page,pageSession}),timer);
  await turn();
  const premature = evaluated && !documentReady;
  release();
  await work;
  assert.equal(premature,false,'WebSocket probe evaluated before its document committed');
  assert.equal(evaluated,true);
}
''';
