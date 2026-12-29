import test from 'node:test';
import assert from 'node:assert/strict';
import {spawn} from 'node:child_process';
import {readFile} from 'node:fs/promises';
import {fileURLToPath} from 'node:url';

const root = new URL('../../../', import.meta.url);
const executablePath = process.env.UNBOUND_TEST_CHROMIUM;
const skill = await readFile(new URL('assets/agent_skills/productivity/pdf/SKILL.md', root), 'utf8');
const code = /```js\n([\s\S]*?)\n```/.exec(skill)?.[1];
assert.ok(code, 'bundled PDF skill must provide its actual executable example');
const pdf = await readFile(new URL('assets/agent_code/pdf.mjs', root), 'utf8');
const pdfWorker = await readFile(new URL('assets/agent_code/pdf.worker.mjs', root), 'utf8');

function documentBytes(text) {
  const stream = text ? `BT /F1 18 Tf 20 20 Td (${text}) Tj ET` : '';
  const objects = [
    '<< /Type /Catalog /Pages 2 0 R >>',
    '<< /Type /Pages /Kids [3 0 R] /Count 1 >>',
    '<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 100] /Resources << /Font << /F1 4 0 R >> >> /Contents 5 0 R >>',
    '<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>',
    `<< /Length ${Buffer.byteLength(stream)} >>\nstream\n${stream}\nendstream`,
  ];
  let data = '%PDF-1.4\n';
  const offsets = [];
  objects.forEach((object, i) => { offsets.push(Buffer.byteLength(data)); data += `${i+1} 0 obj\n${object}\nendobj\n`; });
  const xref = Buffer.byteLength(data);
  data += 'xref\n0 6\n0000000000 65535 f \n';
  offsets.forEach(offset => { data += `${String(offset).padStart(10,'0')} 00000 n \n`; });
  data += `trailer\n<< /Size 6 /Root 1 0 R >>\nstartxref\n${xref}\n%%EOF\n`;
  return Buffer.from(data);
}

async function runSkill(file) {
  const child = spawn(process.execPath, [fileURLToPath(new URL('../sandbox.mjs', import.meta.url))], {
    stdio: ['pipe','pipe','pipe'],
    env: Object.fromEntries(['PATH','HOME','LANG','LC_ALL','TMPDIR','XDG_RUNTIME_DIR']
      .filter(key => process.env[key] !== undefined).map(key => [key,process.env[key]])),
  });
  const actualExit = new Promise(resolve => child.once('exit', (code, signal) => resolve({code, signal})));
  let buffer = '', reads = 0, writes = [], settled = false;
  let rejectResult;
  const result = new Promise((resolve, reject) => {
    rejectResult = reject;
    child.stdout.setEncoding('utf8');
    child.stdout.on('data', chunk => {
      if (settled) return;
      buffer += chunk;
      if (buffer.length > 16*1024*1024) { settled=true; reject(new Error('owned_reply_limit')); return; }
      while (buffer.includes('\n')) {
        const offset = buffer.indexOf('\n');
        const line = buffer.slice(0,offset); buffer=buffer.slice(offset+1);
        try {
          const reply = JSON.parse(line);
          if (reply.type === 'tool_rpc') {
            let result;
            if (reply.tool === 'read_file') {
              assert.deepEqual(reply.args, {path:'/chat/attachments/report.pdf', encoding:'base64'});
              reads++;
              result = file ? {content_base64:file.toString('base64')} : {error:'permission_denied'};
            } else if (reply.tool === 'write_file') {
              assert.equal(reply.args.path, '/chat/extract/report-pages-1.md');
              assert.equal(typeof reply.args.content, 'string');
              assert.ok(Buffer.byteLength(reply.args.content) < 32768);
              writes.push(reply.args.content);
              result = {path:reply.args.path};
            } else throw new Error('unexpected_owned_tool');
            child.stdin.write(JSON.stringify({type:'tool_rpc_result',id:reply.id,result})+'\n');
          } else if (reply.id === 1) { settled=true; resolve(reply); }
          else if (reply.type === 'execution_control_ready') {
            // The fixture never asks to park; parser workers must keep running.
          } else if (reply.type === 'execution_control_revoked') {
            child.stdin.write(JSON.stringify({type:'execution_control_ack',id:reply.id})+'\n');
          } else throw new Error('unexpected_owned_reply');
        } catch(error) { settled=true; reject(error); }
      }
    });
    child.on('error', reject);
    child.stdin.on('error', reject);
    child.stderr.resume();
    actualExit.then(() => { if (!settled) { settled=true; reject(new Error('helper_closed_before_reply')); } });
  });
  const timeout = setTimeout(() => { rejectResult(new Error('owned_pdf_fixture_deadline')); child.kill('SIGTERM'); }, 15000);
  try {
    child.stdin.write(JSON.stringify({id:1,code,inputs:[],chromium:executablePath,rpc:true,stdlib:'',pdf,pdfWorker,xlsx:''})+'\n');
    const reply = await result;
    assert.equal(reads,1);
    return {...reply, writes};
  } finally {
    clearTimeout(timeout);
    child.kill('SIGTERM');
    await actualExit;
  }
}

for (const [name,file,expected] of [
  ['text layer',documentBytes('Hello skill PDF'),'Hello skill PDF'],
  ['empty text layer',documentBytes(''),'[No readable text layer]'],
]) {
  test(`actual bundled skill reads ${name} with bundled PDF.js/worker`, {skip:!executablePath,timeout:20000}, async () => {
    const result=await runSkill(file);
    assert.equal(result.ok,true);
    assert.deepEqual(JSON.parse(result.stdout), {pages:1, firstPage:1, lastPage:1});
    assert.equal(result.writes.length, 1);
    assert.match(result.writes[0], /## Page 1/);
    assert.ok(result.writes[0].includes(expected));
  });
}
test('actual skill refuses unavailable PDF bytes without pretending extraction', {skip:!executablePath,timeout:20000}, async () => {
  const result=await runSkill(null);
  assert.equal(result.ok,false);
  assert.equal(result.error.message,'permission_denied');
  assert.equal(result.stdout,'');
});
