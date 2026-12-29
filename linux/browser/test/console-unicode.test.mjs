import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import test from 'node:test';
import vm from 'node:vm';

const webview = await readFile(new URL('../../../lib/services/agent/code/webview_code_sandbox.dart', import.meta.url), 'utf8');
const webviewBody = webview.match(/const codeSandboxFunctionBody = r'''([\s\S]*?)''';/)[1];
const linux = await readFile(new URL('../sandbox.mjs', import.meta.url), 'utf8');
const linuxBody = linux.slice(linux.indexOf('      // Chromium reports'), linux.indexOf('    }, { code, inputs'));

async function run(body, code, rpc, inputs = []) {
  const context = vm.createContext({ TextEncoder, TextDecoder, performance, inputs, code,
    rpcEnabled: rpc, rpc, stdlibSource: '', pdfSource: '', pdfWorkerSource: '', xlsxSource: '',
    stdlib: '', pdf: '', pdfWorker: '', xlsx: '', Navigator: class {}, window: {},
    atob, btoa });
  return vm.runInContext(`(async () => {${body}\n})()`, context);
}

for (const [name, body] of [['WebView', webviewBody], ['Linux', linuxBody]]) {
  for (const rpc of [false, true]) {
    test(`${name} ${rpc ? 'RPC' : 'ordinary'} clips complete Unicode within remaining console bytes`, async () => {
      const budget = rpc ? 5_000_000 : 32768;
      for (const text of ['😀', '漢', 'a😀漢']) {
        for (let remainder = 0; remainder < 5; remainder++) {
          const code = `console.log('x'.repeat(${budget - 64 + remainder})); console.log(${JSON.stringify(text)}.repeat(100)); return 42;`;
          const result = await run(body, code, rpc);
          assert.equal(result.ok, true, JSON.stringify(result.error));
          assert.equal(result.result, 42);
          let total = 0;
          for (const entry of result.console) {
            const bytes = new TextEncoder().encode(entry.text);
            assert.equal(new TextDecoder('utf8', { fatal: true }).decode(bytes), entry.text);
            assert.ok(!entry.text.includes('\uFFFD'));
            total += bytes.length;
          }
          assert.ok(total <= budget, `${total} > ${budget}`);
          assert.ok(result.console.at(-1).text.endsWith('[truncated]'));
        }
      }
    });
  }
  test(`${name} clipping never changes strict input UTF-8 decoding`, async () => {
    const result = await run(body, "console.log('😀'.repeat(9000)); return await ub.readText('invalid');", false,
      [{ name: 'invalid', base64: '/w==', bytes: 1 }]);
    assert.equal(result.ok, false);
    assert.equal(result.error.name, 'TypeError');
  });
}
