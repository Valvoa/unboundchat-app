// Actual compiled QuickJS guest corpus. NO host vm/eval/polyfill substitute.
// Node Worker.terminate has an actual joined future only for this Node fixture;
// it supplies no normal WebView/browser native retirement evidence.
import assert from 'node:assert/strict';
import {readFile} from 'node:fs/promises';
import path from 'node:path';
import {pathToFileURL, fileURLToPath} from 'node:url';
import {Worker, isMainThread, parentPort, workerData} from 'node:worker_threads';
import {test} from 'node:test';
import {OwnedWasmWorkerAdapter} from './owned_worker_adapter.mjs';
const root = path.dirname(fileURLToPath(import.meta.url));
const owner = 981, nonce = 'd'.repeat(32);
const manifest = JSON.parse(await readFile(path.join(root, 'source_manifest.json'), 'utf8'));
const corpus = JSON.parse(await readFile(path.join(root, 'guest_parity_corpus.json'), 'utf8'));

if (!isMainThread) {
  const guestModules = await Promise.all(manifest.guestRegistry.map(async entry => ({name: entry.name,
    source: await readFile(path.resolve(root, entry.path), 'utf8')})));
  if (workerData.tamper) guestModules[0].source = 'X' + guestModules[0].source.slice(1);
  const factory = (await import(pathToFileURL(path.join(workerData.directory, 'owned_runtime.mjs')).href)).default;
  const adapter = new OwnedWasmWorkerAdapter({factory,
    wasmBinary: await readFile(path.join(workerData.directory, 'owned_runtime.wasm')),
    owner, nonce, guestModules, emit: message => parentPort.postMessage(message)});
  parentPort.on('message', message => {
    try {
      if (message.kind === 'run') adapter.runRequest(message.request).catch(() => parentPort.postMessage({owner,nonce,kind:'fixture_fault'}));
      else if (message.kind === 'late_install') {
        const outcome = adapter.module.ccall('ubq_install_module', 'number', ['number','number','number'], [0,0,0]);
        parentPort.postMessage({owner,nonce,kind:'late_install',outcome});
      } else adapter.receive(message);
    } catch {parentPort.postMessage({owner,nonce,kind:'fixture_fault'});}
  });
  try {await adapter.initialize();}
  catch {parentPort.postMessage({owner,nonce,kind:'initialization_refused',destroyed:adapter.closed});}
} else {
  const directory = process.env.UNBOUND_QUICKJS_ARTIFACT_DIR;
  assert.ok(directory, 'explicit detached freshly built artifact required');
  const request = (code, fields = {}) => ({code, rpc:true, inputs:[], pdf:false, xlsx:false, stdlib:false, ...fields});
  async function fixture(t, {tamper = false} = {}) {
    const worker = new Worker(new URL(import.meta.url), {workerData:{directory,tamper}});
    const events = [], waiting = new Set(); let exited = false;
    const next = kind => {
      const prior = events.find(event => event.kind === kind && !event.used);
      if (prior) {prior.used = true; return Promise.resolve(prior);}
      const fault = events.find(event => event.kind === 'fixture_fault' || event.kind === 'fault');
      if (fault) return Promise.reject(new Error('actual_guest_fault'));
      return new Promise((resolve,reject) => waiting.add({kind,resolve,reject}));
    };
    worker.on('message', event => {
      assert.equal(event.owner,owner);assert.equal(event.nonce,nonce);assert.ok(events.length<512);
      events.push(event);
      for (const wait of [...waiting]) {
        if (wait.kind === event.kind) {waiting.delete(wait);event.used=true;wait.resolve(event);}
        else if (['fixture_fault','fault'].includes(event.kind)) {waiting.delete(wait);wait.reject(new Error('actual_guest_fault'));}
      }
    });
    worker.on('error', error => {for (const wait of waiting) wait.reject(error);waiting.clear();});
    worker.on('exit', code => {exited=true;for (const wait of waiting) wait.reject(new Error('joined_worker_exit_'+code));waiting.clear();});
    const send = fields => worker.postMessage({owner,nonce,...fields});
    t.after(async () => {
      if (!exited) {send({kind:'cancel'});await worker.terminate();}
      assert.equal(exited,true);assert.equal(waiting.size,0);
    });
    if (!tamper) {const ready=await next('ready');assert.equal(ready.guestAbi,1);assert.equal(ready.guestProfile,manifest.guestProfileDigest);}
    return {send,next,events};
  }
  async function execute(t, original) {
    const f=await fixture(t);f.send({kind:'run',request:original});
    const terminal=await f.next('terminal');
    assert.equal(terminal.status,1);assert.equal(terminal.cancelled,false);assert.equal(terminal.cooperativeDestroyed,true);
    return terminal.reply;
  }
  for (const entry of corpus.cases) test(entry.name, {timeout:10000}, async t => {
    const reply=await execute(t, request(entry.code,{stdlib:entry.stdlib===true}));
    if (entry.errorMessage) {assert.equal(reply.ok,false);assert.equal(reply.error.message,entry.errorMessage);}
    else {
      assert.equal(reply.ok,true);
      if ('expected' in entry) assert.deepEqual(reply.result,entry.expected);
      if (entry.resultLength) assert.equal(reply.result.length,entry.resultLength);
      if (entry.console) assert.deepEqual(reply.console,entry.console);
    }
  });
  test('RPC console retains exact 5MB UTF8 bound and truncates on a code point', {timeout:15000}, async t => {
    const reply=await execute(t,request("console.log('😀'.repeat(1250010));console.info('late');return 7;"));
    assert.equal(reply.ok,true);assert.equal(reply.result,7);assert.equal(reply.console.length,1);
    const text=reply.console[0].text;
    assert.equal(Buffer.byteLength(text),4_999_999);assert.ok(text.endsWith('[truncated]'));
    assert.equal(text.includes('\ufffd'),false);assert.equal(reply.stdout,text);
  });
  test('console allocation and serialized overhead stay bounded for empty and escaped entries', {timeout:15000}, async t => {
    const reply=await execute(t,request("for(let i=0;i<50000;i++) console.log('');return 7;"));
    assert.equal(reply.ok,true);assert.equal(reply.result,7);
    assert.ok(reply.console.length<=1024,'console entry count exceeds 1024');
    assert.ok(Buffer.byteLength(reply.stdout)<=5_000_000);
    assert.ok(Buffer.byteLength(JSON.stringify({console:reply.console,stdout:reply.stdout}))<=10_065_580);
  });
  test('re-entrant console calls during serialization keep entry and byte bounds', {timeout:15000}, async t => {
    for (const code of ["const mk=d=>({toJSON(){if(d<8)console.log(mk(d+1));return 'x'.repeat(30000);}});console.log(mk(0));return 7;",
      "for(let i=0;i<1023;i++)console.log('');const mk=d=>({toJSON(){if(d<40)console.log(mk(d+1));return d;}});console.log(mk(0));return 7;"]) {
      const reply=await execute(t,request(code,{rpc:false}));
      assert.equal(reply.ok,true);assert.equal(reply.result,7);
      assert.ok(reply.console.length<=1024,'console entry count exceeds 1024');
      assert.ok(Buffer.byteLength(reply.console.map(x=>x.text).join('\n'))<=32768,'console text exceeds 32768 bytes');
    }
  });
  test('cyclic Error causes preserve identity and cooperative destruction', {timeout:10000}, async t => {
    const reply=await execute(t,request("const a=new Error('a');a.cause=a;const self=structuredClone(a);const b=new Error('b');a.cause=b;b.cause=a;const graph=structuredClone({a,b});const buffer=new ArrayBuffer(4);let refused=false;try{structuredClone({a,unsupported:()=>{}},{transfer:[buffer]});}catch(e){refused=e.name==='DataCloneError';}return {self:self.cause===self,mutual:graph.a.cause===graph.b&&graph.b.cause===graph.a,refused,retained:buffer.byteLength};"));
    assert.equal(reply.ok,true);assert.deepEqual(reply.result,{self:true,mutual:true,refused:true,retained:4});
  });
  test('original input bytes/text/JSON metadata and nonRPC output ABI roundtrip', {timeout:10000}, async t => {
    const text='{"name":"Ž💩"}', data=Buffer.from(text);
    const reply=await execute(t,request("const b=await ub.readBytes('a.json');const j=await ub.readJson('a.json');const s=await ub.readText('a.json');ub.writeFile('../out.txt',s,'text/plain');return {j,bytes:[...b],files:ub.files,frozen:Object.isFrozen(ub.files)&&Object.isFrozen(ub.files[0])};",
      {rpc:false,inputs:[{name:'a.json',mime_type:'application/json',bytes:data.length,base64:data.toString('base64')}]}));
    assert.equal(reply.ok,true);assert.deepEqual(reply.result.j,{name:'Ž💩'});assert.deepEqual(reply.result.bytes,[...data]);
    assert.deepEqual(reply.result.files,[{name:'a.json',mime_type:'application/json',bytes:data.length}]);assert.equal(reply.result.frozen,true);
    assert.equal(reply.stdout,null);assert.deepEqual(reply.output_files,[{name:'out.txt',mime_type:'text/plain',bytes:data.length,base64:data.toString('base64'),is_text:true}]);
  });
  test('maximum declared 20MB input preserves bytes without changing public bound', {timeout:20000}, async t => {
    const data=Buffer.alloc(20*1024*1024);data[0]=17;data[data.length-1]=93;
    const reply=await execute(t,request("const data=await ub.readBytes('max.bin');return {length:data.length,first:data[0],last:data[data.length-1],declared:ub.files[0].bytes};",
      {inputs:[{name:'max.bin',mime_type:'application/octet-stream',bytes:data.length,base64:data.toString('base64')}]}));
    assert.equal(reply.ok,true);assert.deepEqual(reply.result,{length:20*1024*1024,first:17,last:93,declared:20*1024*1024});
  });
  test('strict malformed UTF8 input rejects and output quota retains original failure', {timeout:15000}, async t => {
    const input={name:'bad.txt',mime_type:'text/plain',bytes:2,base64:Buffer.from([0xc0,0xaf]).toString('base64')};
    const reply=await execute(t,request("return await ub.readText('bad.txt');",{inputs:[input]}));
    assert.equal(reply.ok,false);assert.equal(reply.error.name,'TypeError');assert.deepEqual(reply.output_files,[]);
  });
  test('nonRPC output quota fails without publishing prior partial outputs', {timeout:15000}, async t => {
    const reply=await execute(t,request("ub.writeFile('a.bin',new Uint8Array(10*1024*1024));ub.writeFile('b.bin',new Uint8Array(1));",{rpc:false}));
    assert.equal(reply.ok,false);assert.equal(reply.error.message,'Output files exceed 10 MB');assert.deepEqual(reply.output_files,[]);
  });
  test('guest default reader backpressure/cancel and Abort are actual job-owned operations', {timeout:10000}, async t => {
    const reply=await execute(t,request("let pulled=0,cancelled=false;const ac=new AbortController();let aborted=0;ac.signal.addEventListener('abort',()=>aborted++,{once:true});const stream=new ReadableStream({pull(c){c.enqueue(++pulled);},async cancel(){await Promise.resolve();cancelled=true;}});const reader=stream.getReader();const first=await reader.read();await reader.cancel(new Error('fixture'));await reader.closed;reader.releaseLock();ac.abort();ac.abort();return {first:first.value,cancelled,aborted,locked:stream.locked};"));
    assert.equal(reply.ok,true);assert.deepEqual(reply.result,{first:1,cancelled:true,aborted:1,locked:false});
  });
  test('same guest structured transfer detaches originals and preserves cycle/map/view', {timeout:10000}, async t => {
    const reply=await execute(t,request("const b=new Uint8Array([4,5]);const x={map:new Map([['a',7]]),view:b};x.self=x;const y=structuredClone(x,{transfer:[b.buffer]});let refused=false;const z=new ArrayBuffer(2);try{structuredClone({z},{transfer:[z,z]});}catch{refused=true;}return {original:b.byteLength,copy:[...y.view],cycle:y.self===y,map:y.map.get('a'),refused,retained:z.byteLength};"));
    assert.equal(reply.ok,true, 'Synthetic guest refusal: '+String(reply.error?.name)+': '+String(reply.error?.message));assert.deepEqual(reply.result,{original:0,copy:[4,5],cycle:true,map:7,refused:true,retained:2});
  });
  test('original SheetJS actual XLSX bytes roundtrip with sheets and Unicode', {timeout:20000}, async t => {
    const reply=await execute(t,request("const book=XLSX.utils.book_new();XLSX.utils.book_append_sheet(book,XLSX.utils.aoa_to_sheet([['Name','Value'],['Ž💩',7],['a,b',9]]),'Data');XLSX.utils.book_append_sheet(book,XLSX.utils.json_to_sheet([{ok:true,n:3}]),'Second');const binary=XLSX.write(book,{type:'array',bookType:'xlsx'});const decoded=XLSX.read(binary,{type:'array'});return {version:XLSX.version,names:decoded.SheetNames,rows:XLSX.utils.sheet_to_json(decoded.Sheets.Data,{header:1}),second:XLSX.utils.sheet_to_json(decoded.Sheets.Second),magic:[...new Uint8Array(binary).slice(0,2)]};",{xlsx:true}));
    assert.equal(reply.ok,true);assert.deepEqual(reply.result,{version:'0.20.3',names:['Data','Second'],rows:[['Name','Value'],['Ž💩',7],['a,b',9]],second:[{ok:true,n:3}],magic:[80,75]});
  });

  test('original shipped SheetJS cell writes and reads real XLSX through original RPC', {timeout:20000}, async t => {
    const f=await fixture(t);
    f.send({kind:'run',request:request(`
const book = XLSX.utils.book_new();
XLSX.utils.book_append_sheet(book, XLSX.utils.aoa_to_sheet([['name', 'count'], ['apples', 7]]), 'Data');
const encoded = XLSX.write(book, {bookType:'xlsx', type:'base64'});
await tools.write_file({path:'/chat/report.xlsx', content_base64:encoded});
const file = await tools.read_file({path:'/chat/report.xlsx', encoding:'base64'});
const bytes = Uint8Array.from(atob(file.content_base64), c => c.charCodeAt(0));
const parsed = XLSX.read(bytes, {type:'array'});
print(parsed.Sheets.Data.B2.v);
`,{xlsx:true})});
    const write=await f.next('rpc');assert.equal(write.tool,'write_file');
    assert.equal(write.arguments.path,'/chat/report.xlsx');
    const saved=write.arguments.content_base64;assert.ok(saved.startsWith('UEs'));
    f.send({kind:'reply',id:write.id,value:{ok:true}});await f.next('delivered');
    const read=await f.next('rpc');assert.equal(read.tool,'read_file');
    assert.deepEqual(read.arguments,{path:'/chat/report.xlsx',encoding:'base64'});
    f.send({kind:'reply',id:read.id,value:{content_base64:saved}});
    const terminal=await f.next('terminal');assert.equal(terminal.cancelled,false);
    assert.equal(terminal.reply.ok,true);assert.equal(terminal.reply.stdout,'7');
    assert.equal(f.events.filter(event=>event.kind==='rpc').length,2);
    assert.equal(f.events.filter(event=>event.kind==='delivered').length,2);
  });
  // Real local PDF corpus with exact byte offsets, not a parser mock/result stub.
  function pdfBytes() {
    const objects=[
      '<< /Type /Catalog /Pages 2 0 R >>',
      '<< /Type /Pages /Kids [3 0 R 6 0 R] /Count 2 >>',
      '<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 4 0 R >> >> /Contents 5 0 R >>',
      '<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>',
      null,
      '<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 4 0 R >> >> /Contents 7 0 R >>',
      null,
    ];
    for (const [index,text] of [[4,'BT /F1 12 Tf 72 720 Td (Hello PDF) Tj 0 -20 Td (Second line) Tj ET'],[6,'BT /F1 12 Tf 72 720 Td (Page two) Tj ET']])
      objects[index]='<< /Length '+Buffer.byteLength(text)+' >>\nstream\n'+text+'\nendstream';
    let body='%PDF-1.4\n', offsets=[0];
    objects.forEach((object,i)=>{offsets.push(Buffer.byteLength(body));body+=(i+1)+' 0 obj\n'+object+'\nendobj\n';});
    const xref=Buffer.byteLength(body);
    body+='xref\n0 8\n0000000000 65535 f \n'+offsets.slice(1).map(offset=>String(offset).padStart(10,'0')+' 00000 n \n').join('')+
      'trailer\n<< /Size 8 /Root 1 0 R >>\nstartxref\n'+xref+'\n%%EOF\n';
    return Buffer.from(body);
  }
  test('original PDF.js actual two-page text/geometry/EOL and document destroy', {timeout:20000}, async t => {
    const data=pdfBytes();
    const reply=await execute(t,request("const bytes=await ub.readBytes('a.pdf');const doc=await PDFJS.getDocument({data:bytes}).promise;try{const pages=[];for(let n=1;n<=doc.numPages;n++){const page=await doc.getPage(n);const text=await page.getTextContent();pages.push(text.items.map(x=>({str:x.str,eol:x.hasEOL,geometry:x.transform.length})));}return {version:PDFJS.version,count:doc.numPages,pages};}finally{await doc.destroy();}",
      {pdf:true,inputs:[{name:'a.pdf',mime_type:'application/pdf',bytes:data.length,base64:data.toString('base64')}]}));
    assert.equal(reply.ok,true, 'Synthetic guest refusal: '+String(reply.error?.name)+': '+String(reply.error?.message));assert.equal(reply.result.version,'5.6.205');assert.equal(reply.result.count,2);
    assert.equal(reply.result.pages[0].map(x=>x.str).join('').includes('Hello PDF'),true);
    assert.equal(reply.result.pages[0].map(x=>x.str).join('').includes('Second line'),true);
    assert.equal(reply.result.pages[1].map(x=>x.str).join(''),'Page two');
    assert.ok(reply.result.pages.flat().every(x=>x.geometry===6));assert.ok(reply.result.pages[0].some(x=>x.eol));
  });
  test('real QuickJS runtime throw retains exact user line and numeric column', {timeout:10000}, async t => {
    const code = "const first = 1;\n  throw new Error('fixture_runtime');";
    const reply = await execute(t, request(code));
    assert.equal(reply.ok, false);
    assert.equal(reply.error.name, 'Error');
    assert.equal(reply.error.message, 'fixture_runtime');
    assert.equal(reply.error.line, 2, 'Synthetic runtime coordinates: '+JSON.stringify(reply.error));
    assert.ok(Number.isInteger(reply.error.column) && reply.error.column >= 1 &&
      reply.error.column <= code.split('\n')[1].length);
    assert.deepEqual(Object.keys(reply.error).sort(), ['column','line','message','name']);
  });
  test('real QuickJS syntax refusal retains exact user line and numeric column', {timeout:10000}, async t => {
    const code = 'const first = 1;\nconst value = ;';
    const reply = await execute(t, request(code));
    assert.equal(reply.ok, false);
    assert.equal(reply.error.name, 'SyntaxError');
    assert.equal(reply.error.line, 2, 'Synthetic syntax coordinates: '+JSON.stringify(reply.error));
    assert.ok(Number.isInteger(reply.error.column) && reply.error.column >= 1 &&
      reply.error.column <= code.split('\n')[1].length);
    assert.deepEqual(Object.keys(reply.error).sort(), ['column','line','message','name']);
  });
  test('tampered trusted module is actually refused by compiled SHA before READY', {timeout:10000}, async t => {
    const f=await fixture(t,{tamper:true});const refused=await f.next('initialization_refused');
    assert.equal(refused.destroyed,true);assert.equal(f.events.some(event=>event.kind==='ready'||event.kind==='rpc'),false);
  });
  test('compiled fixed registry refuses late installation after actual READY', {timeout:10000}, async t => {
    const f=await fixture(t);f.send({kind:'late_install'});assert.equal((await f.next('late_install')).outcome,-1);
    f.send({kind:'run',request:request('return 42;')});assert.equal((await f.next('terminal')).reply.result,42);
  });
}
