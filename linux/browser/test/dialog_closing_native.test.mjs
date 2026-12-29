import test from 'node:test';
import assert from 'node:assert/strict';
import { createServer } from 'node:http';
import { DriverClient, browserIsAvailable, NATIVE_TEST_TIMEOUT_MS, withDeadline } from './support.mjs';

const executable = process.env.UNBOUND_TEST_CHROMIUM;
const available = executable ? await browserIsAvailable(executable) : false;
if (executable) assert.ok(available, 'requested reviewed Chromium must exist');

test('buffered close fences accepting an already-held native dialog', {
  skip: !available && 'explicit pinned Chromium required',
  timeout: NATIVE_TEST_TIMEOUT_MS,
}, async t => {
  let accepted = 0;
  const server = createServer((request, response) => {
    if (request.url === '/accepted') {
      accepted += 1;
      response.end('accepted');
      return;
    }
    response.setHeader('Content-Type', 'text/html');
    response.end('<!doctype html><button onclick="if(confirm(\'Continue?\'))' +
      'location.href=\'/accepted\'">Confirm</button>');
  });
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  const client = new DriverClient({ authorize: () => ({ allow: true }) });
  t.after(async () => {
    if (client.child.exitCode === null) client.child.kill('SIGKILL');
    await client.exit; // actual UUID cgroup/stage join, never dialog reply credit
    server.closeAllConnections();
    await new Promise(resolve => server.close(resolve));
  });
  await client.start({ executable, agentName: '__ubcAx_close_dialog' });
  await client.command('navigate', { url: `http://127.0.0.1:${server.address().port}/` });
  const snapshot = (await client.command('axSnapshot', {})).result;
  const button = snapshot.nodes.find(node => node.name === 'Confirm');
  assert.ok(button);
  assert.equal((await client.command('axAct', {
    doc: snapshot.doc, ref: button.ref, action: 'click',
  })).result.code, 'NEEDS_USER');
  assert.equal((await client.command('dialogState', {})).result.type, 'confirm');
  const closeId = client.nextId++;
  const answerId = client.nextId++;
  // One physical stdin write makes ordering independent of inter-process time.
  client.writeRaw(`${JSON.stringify({ id: closeId, method: 'close', params: {} })}\n` +
    `${JSON.stringify({ id: answerId, method: 'answerDialog', params: { accept: true } })}\n`);
  const refused = await client.waitFor(message => message.id === answerId);
  assert.equal(refused.error?.code, 'browser_navigation_failed');
  assert.equal(refused.result, undefined);
  assert.deepEqual((await client.waitFor(message => message.id === closeId)).result, { closed: true });
  assert.equal((await withDeadline(client.exit, 5000)).code, 0);
  assert.equal(accepted, 0, 'close must not admit the acceptance-triggered page effect');
});
