import assert from 'node:assert/strict';
import test from 'node:test';
import { CodeOwnerInputFramer } from '../code_process_owner.mjs';

function reader(limit) {
  const lines = [];
  const state = { closing: false };
  const input = new CodeOwnerInputFramer(line => lines.push(line), () => state.closing, limit);
  return { input, lines, state };
}

test('fragmented UTF8 and several lines preserve byte identity and original replacement decoding', () => {
  const { input, lines } = reader();
  const source = Buffer.concat([Buffer.from('{"text":"中😀"}\n'), Buffer.from([0xff, 10])]);
  for (const byte of source) input.push(Buffer.from([byte]));
  assert.equal(lines.length, 2);
  assert.equal(JSON.parse(lines[0].toString('utf8')).text, '中😀');
  assert.equal(lines[1].toString('utf8'), '\ufffd');
});

test('aggregate pending plus entire incoming chunk refuses before any otherwise valid line dispatch', () => {
  const { input, lines } = reader(8);
  input.push(Buffer.from('1234'));
  assert.throws(() => input.push(Buffer.from('\na\nxyz')), /owner-input-bound/);
  assert.equal(lines.length, 0);
});

test('exact cap includes newline and a later oversized partial tail is refused', () => {
  const { input, lines } = reader(8);
  input.push(Buffer.from('1234567\n'));
  assert.equal(lines[0].toString(), '1234567');
  input.push(Buffer.from('12345678'));
  assert.throws(() => input.push(Buffer.from('\n')), /owner-input-bound/);
  assert.equal(lines.length, 1);
});

test('EOF discards an unterminated JSON tail and never dispatches it', () => {
  const { input, lines } = reader();
  input.push(Buffer.from('{"type":"close"}'));
  input.end();
  assert.equal(lines.length, 0);
  assert.equal(input.pendingBytes, 0);
  input.push(Buffer.from('{}\n'));
  assert.equal(lines[0].toString(), '{}');
});

test('closing after first line prevents all remaining lines and future input', () => {
  let closing = false;
  const lines = [];
  const input = new CodeOwnerInputFramer(line => { lines.push(line.toString()); closing = true; }, () => closing);
  input.push(Buffer.from('close\ninput\npause\n'));
  input.push(Buffer.from('resume\n'));
  assert.deepEqual(lines, ['close']);
});

test('blank lines, split delimiters and retained complete lines keep original bytes', () => {
  const { input, lines } = reader();
  input.push(Buffer.from('\none'));
  input.push(Buffer.from('\ntwo\n'));
  input.push(Buffer.from('three\n'));
  assert.deepEqual(lines.map(line => line.toString()), ['', 'one', 'two', 'three']);
});

test('maximum permitted fragmented input copies and searches bytes linearly', t => {
  const maximum = 64 * 1024 * 1024;
  const source = Buffer.alloc(maximum, 0x78);
  source[maximum - 1] = 10;
  const { input, lines } = reader();
  let copied = 0, searched = 0;
  const concatenate = Buffer.concat;
  const search = Buffer.prototype.indexOf;
  t.mock.method(Buffer, 'concat', function (parts, size) {
    copied += size ?? parts.reduce((sum, part) => sum + part.length, 0);
    return concatenate.call(this, parts, size);
  });
  t.mock.method(Buffer.prototype, 'indexOf', function (value, start = 0, ...rest) {
    const result = search.call(this, value, start, ...rest);
    if (value === 10) searched += result < 0 ? this.length - start : result - start + 1;
    return result;
  });
  for (let offset = 0; offset < source.length; offset += 8192) {
    input.push(source.subarray(offset, Math.min(offset + 8192, source.length)));
  }
  assert.equal(lines.length, 1);
  assert.equal(lines[0].length, maximum - 1);
  assert.ok(lines[0].equals(source.subarray(0, maximum - 1)));
  assert.ok(copied <= source.length, `copied bytes ${copied} exceed source ${source.length}`);
  assert.ok(searched <= source.length, `searched bytes ${searched} exceed source ${source.length}`);
});
