// SPDX-License-Identifier: MIT
// Executes the actual guest modules in isolated JS realms. This source-level
// regression does not qualify a rebuilt WASM package or guest destruction.
import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import vm from 'node:vm';
import {test} from 'node:test';

function guest() {
  const context = vm.createContext({
    __ub_clock: Date.now, __ub_timer_count: () => {},
    __ub_detach: buffers => structuredClone(null, {transfer: buffers}),
    __ub_rpc: () => {throw new Error('Unexpected RPC');}, __ub_begin_user: () => {},
    // QuickJS supplies these native primitives; these tests use no file input.
    from64: text => Uint8Array.from(Buffer.from(text, 'base64')),
    to64: bytes => Buffer.from(bytes).toString('base64'),
  });
  vm.runInContext(`Uint8Array.fromBase64 = text => from64(text);
    Uint8Array.prototype.toBase64 = function() {return to64(this);};`, context);
  for (const name of ['guest_streams.js', 'guest_abi.js']) {
    const source = readFileSync(new URL(name, import.meta.url), 'utf8').replaceAll(/^export /gm, '');
    vm.runInContext(`(() => {${source}\n${name === 'guest_abi.js' ? 'globalThis.runCell = runCell;' : ''}})()`, context);
  }
  return code => vm.runInContext(code, context, {timeout: 10000});
}

for (const rpc of [true, false]) {
  test(`console bounds empty and tiny entry allocation (rpc=${rpc})`, async () => {
    for (const text of ['', 'x']) {
      const run = guest();
      const reply = await run(`runCell({code: ${JSON.stringify(`for(let i=0;i<50000;i++) console.log(${JSON.stringify(text)});return 7;`)}, rpc:${rpc}, inputs:[]}, {})`);
      assert.equal(reply.ok, true);
      assert.equal(reply.result, 7);
      assert.ok(reply.console.length <= 1024, 'console entry count exceeds 1024');
      assert.ok(Buffer.byteLength(JSON.stringify(reply.console)) <= (rpc ? 10065536 : 131072));
      if (rpc) assert.ok(Buffer.byteLength(reply.stdout) <= 5000000);
    }
  });
}

// toJSON runs during serialization and can log before the outer entry is
// charged; the nested entries and the outer one must share both bounds.
for (const rpc of [true, false]) {
  test(`re-entrant console calls during serialization keep entry and byte bounds (rpc=${rpc})`, async () => {
    const limit = rpc ? 5_000_000 : 32768, size = rpc ? 1_000_000 : 30000;
    for (const code of [
      `const mk=d=>({toJSON(){if(d<8)console.log(mk(d+1));return 'x'.repeat(${size});}});console.log(mk(0));return 7;`,
      "for(let i=0;i<1023;i++)console.log('');const mk=d=>({toJSON(){if(d<40)console.log(mk(d+1));return d;}});console.log(mk(0));return 7;",
    ]) {
      const reply = await guest()(`runCell({code: ${JSON.stringify(code)}, rpc:${rpc}, inputs:[]}, {})`);
      assert.equal(reply.ok, true);
      assert.equal(reply.result, 7);
      assert.ok(reply.console.length <= 1024, 'console entry count exceeds 1024');
      const text = reply.console.map(x => x.text).join('\n');
      assert.ok(Buffer.byteLength(text) <= limit, `console text exceeds ${limit} bytes`);
      assert.ok(Buffer.byteLength(JSON.stringify({console: reply.console, stdout: reply.stdout})) <= limit * 2 + 65536);
      if (rpc) assert.equal(reply.stdout, text);
    }
  });
}

test('console bounds JSON escaping, duplicate stdout and separators', async () => {
  const run = guest();
  const code = "for(let i=0;i<1000;i++) console.log(String.fromCharCode(0).repeat(10000));return 7;";
  const reply = await run(`runCell({code: ${JSON.stringify(code)}, rpc:true, inputs:[]}, {})`);
  assert.equal(reply.ok, true);
  assert.ok(Buffer.byteLength(JSON.stringify({console:reply.console, stdout:reply.stdout})) <= 10065580,
    'serialized console and stdout exceed wire bound');
});

test('console preserves existing UTF8 text quota and safe truncation', async () => {
  const run = guest();
  const reply = await run(`runCell({code: "console.log('😀'.repeat(1250010));console.info('late');return 7;", rpc:true, inputs:[]}, {})`);
  assert.equal(reply.console.length, 1);
  assert.equal(Buffer.byteLength(reply.console[0].text), 4999999);
  assert.ok(reply.console[0].text.endsWith('[truncated]'));
  assert.ok(!reply.console[0].text.includes('\ufffd'));
  assert.equal(reply.stdout, reply.console[0].text);
});

test('structuredClone preserves self and mutual Error cause identity', () => {
  const run = guest();
  assert.equal(run(`(() => {
    const a = new Error('a'); a.cause = a;
    const one = structuredClone(a);
    const b = new TypeError('b'); a.cause = b; b.cause = a;
    const graph = structuredClone({a,b,again:a});
    return one !== a && one.cause === one && graph.a.cause === graph.b &&
      graph.b.cause === graph.a && graph.again === graph.a && graph.b.name === 'TypeError';
  })()`), true);
});

test('Error cause validation finishes before any transfer is detached', () => {
  const run = guest();
  assert.equal(run(`(() => {
    const buffer = new ArrayBuffer(3), error = new Error('a'); error.cause = error;
    const valid = structuredClone({error,buffer}, {transfer:[buffer]});
    const retained = new ArrayBuffer(4), invalid = new Error('invalid');
    invalid.cause = {invalid, unsupported: () => {}};
    let refused = false;
    try {structuredClone({invalid,retained}, {transfer:[retained]});}
    catch(e) {refused = e.name === 'DataCloneError';}
    return valid.error.cause === valid.error && buffer.byteLength === 0 &&
      valid.buffer.byteLength === 3 && refused && retained.byteLength === 4;
  })()`), true);
});
