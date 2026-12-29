import { strict as assert } from 'node:assert';
import { spawn } from 'node:child_process';
import { createServer } from 'node:http';
import { once } from 'node:events';
import { readFile } from 'node:fs/promises';
import { fileURLToPath } from 'node:url';
import test from 'node:test';
import { chromium as browserEngine } from 'playwright-core';

const helper = fileURLToPath(new URL('../sandbox.mjs', import.meta.url));
const chromium = process.env.UNBOUND_TEST_CHROMIUM;

async function run(code, inputs = []) {
  const child = spawn(process.execPath, [helper], { stdio: ['pipe', 'pipe', 'pipe'] });
  let output = '';
  let diagnostics = '';
  child.stdout.setEncoding('utf8').on('data', chunk => { output += chunk; });
  child.stderr.setEncoding('utf8').on('data', chunk => { diagnostics += chunk; });
  child.stdin.end(`${JSON.stringify({ id: 1, code, inputs, chromium })}\n`);
  const [status] = await once(child, 'exit');
  assert.equal(status, 0, diagnostics);
  return JSON.parse(output.trim());
}

test('no network route reaches loopback', { skip: !chromium }, async () => {
  let hits = 0;
  const server = createServer((request, response) => { hits++; response.end('leak'); });
  server.listen(0, '127.0.0.1');
  await once(server, 'listening');
  try {
    const url = `http://127.0.0.1:${server.address().port}/`;
    const response = await run(`
      const u = ${JSON.stringify(url)};
      const results = [];
      try { await fetch(u); results.push(false); } catch { results.push(true); }
      try { const x = new XMLHttpRequest(); x.open('GET', u); await new Promise((resolve, reject) => { x.onload=resolve; x.onerror=reject; x.send(); }); results.push(false); } catch { results.push(true); }
      try { const w = new WebSocket(u.replace('http:', 'ws:')); await new Promise((resolve, reject) => { w.onopen=resolve; w.onerror=reject; }); results.push(false); } catch { results.push(true); }
      const img = document.createElement('img'); img.src=u; document.body.append(img);
      results.push(await new Promise(resolve => { img.onload=()=>resolve(false); img.onerror=()=>resolve(true); }));
      results.push(navigator.sendBeacon(u, 'x') === false);
      try { await import(u); results.push(false); } catch { results.push(true); }
      return results;
    `);
    assert.deepEqual(response.result, [true, true, true, true, true, true]);
    assert.equal(hits, 0);
  } finally {
    server.close();
  }
});

test('result, files, and console are bounded', { skip: !chromium }, async () => {
  const response = await run("console.log('hello'); const s=await ub.readText('data.csv'); ub.writeFile('../sum.txt',s); ub.writeFile('bytes.bin',new Uint8Array([0,255])); return 7;", [
    { name: 'data.csv', mime_type: 'text/csv', bytes: 3, base64: 'YSxi' },
  ]);
  assert.equal(response.ok, true);
  assert.equal(response.result, 7);
  assert.equal(response.console[0].text, 'hello');
  assert.equal(response.output_files[0].name, 'sum.txt');
  assert.equal(response.output_files[1].base64, 'AP8=');
});

test('ub is frozen and large replies are clipped', { skip: !chromium }, async () => {
  const response = await run("console.warn('x'.repeat(40000)); return {frozen:Object.isFrozen(globalThis.ub), value:'y'.repeat(40000)};");
  assert.equal(response.ok, true);
  assert.equal(response.result, '[truncated: result exceeded 32 KB]');
  assert.equal(response.console[0].level, 'warn');
  assert.ok(Buffer.byteLength(response.console[0].text) <= 32768);
  const frozen = await run('return Object.isFrozen(globalThis.ub) && Object.isFrozen(ub.files);');
  assert.equal(frozen.result, true);
});

test('the mobile WebView script runs with the same file API', { skip: !chromium }, async () => {
  const dartPath = fileURLToPath(new URL('../../../lib/services/agent/code/webview_code_sandbox.dart', import.meta.url));
  const dart = await readFile(dartPath, 'utf8');
  const script = dart.split("const codeSandboxFunctionBody = r'''\n")[1]?.split("\n''';")[0];
  assert.ok(script, 'WebView script is present');
  const browser = await browserEngine.launch({ executablePath: chromium, chromiumSandbox: true, headless: true });
  try {
    const context = await browser.newContext({ offline: true, serviceWorkers: 'block' });
    await context.route('**/*', route => route.abort());
    const page = await context.newPage();
    await page.setContent('<meta http-equiv="Content-Security-Policy" content="default-src \'none\'; script-src \'unsafe-inline\' \'unsafe-eval\'">');
    const result = await page.evaluate(async ({ script }) => {
      const inputs = [{ name: 'input.json', mime_type: 'application/json', bytes: 7, base64: btoa('{"n":3}') }];
      const code = 'const data=await ub.readJson("input.json"); ub.writeFile("report.md", String(data.n)); return data.n;';
      // Same argument list the Dart host passes; this file-API path runs
      // without tool RPC, the stdlib or pdf.js.
      return new Function('code', 'inputs', 'rpcEnabled', 'stdlibSource', 'pdfSource', 'pdfWorkerSource', 'xlsxSource', `return (async()=>{${script}})()`)(code, inputs, false, null, null, null, '');
    }, { script });
    assert.equal(result.ok, true, JSON.stringify(result.error));
    assert.equal(result.result, 3);
    assert.equal(result.output_files[0].name, 'report.md');
  } finally {
    await browser.close();
  }
});

test('the WebView script loads SheetJS when supplied', { skip: !chromium }, async () => {
  const dartPath = fileURLToPath(new URL('../../../lib/services/agent/code/webview_code_sandbox.dart', import.meta.url));
  const script = (await readFile(dartPath, 'utf8')).split("const codeSandboxFunctionBody = r'''\n")[1]?.split("\n''';")[0];
  const xlsxSource = await readFile(fileURLToPath(new URL('../../../assets/agent_code/xlsx.full.min.js', import.meta.url)), 'utf8');
  const browser = await browserEngine.launch({ executablePath: chromium, chromiumSandbox: true, headless: true });
  try {
    const page = await browser.newPage();
    await page.setContent('<meta http-equiv="Content-Security-Policy" content="default-src \'none\'; script-src \'unsafe-inline\' \'unsafe-eval\'">');
    const result = await page.evaluate(async ({ script, xlsxSource }) => {
      const code = 'const book=XLSX.utils.book_new(); XLSX.utils.book_append_sheet(book,XLSX.utils.aoa_to_sheet([[7]]),"Data"); return book.Sheets.Data.A1.v;';
      return new Function('code', 'inputs', 'rpcEnabled', 'stdlibSource', 'pdfSource', 'pdfWorkerSource', 'xlsxSource', `return (async()=>{${script}})()`)(code, [], false, '', '', '', xlsxSource);
    }, { script, xlsxSource });
    assert.equal(result.ok, true, JSON.stringify(result.error));
    assert.equal(result.result, 7);
  } finally {
    await browser.close();
  }
});
