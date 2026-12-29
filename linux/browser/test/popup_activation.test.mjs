import assert from 'node:assert/strict';
import { createServer } from 'node:http';
import { setTimeout as delay } from 'node:timers/promises';
import { test } from 'node:test';

import {
  browserIsAvailable,
  DriverClient,
  NATIVE_TEST_TIMEOUT_MS,
  processDescendants,
  waitForProcessesGone,
} from './support.mjs';

const executable = process.env.UNBOUND_TEST_CHROMIUM || '/snap/bin/chromium';
const available = await browserIsAvailable(executable);
if (process.env.UNBOUND_TEST_CHROMIUM) assert.ok(available);
const options = available ? { timeout: NATIVE_TEST_TIMEOUT_MS } :
  { skip: 'test Chromium is not executable' };

for (const allowed of [true, false]) {
  test(`${allowed ? 'authorized' : 'denied'} delayed popup respects request authority`,
    options, async t => {
      const destinationHits = [];
      const destination = createServer((request, response) => {
        destinationHits.push(request.url);
        response.setHeader('Content-Type', 'text/html');
        response.end('<title>Arrived</title>');
      });
      await new Promise(resolve => destination.listen(0, '127.0.0.1', resolve));
      const destinationBase = `http://127.0.0.1:${destination.address().port}`;
      const server = createServer((request, response) => {
        response.setHeader('Content-Type', 'text/html');
        response.end(`<title>Start</title>
          <a href="${destinationBase}/next" target="_blank">Open delayed popup</a>`);
      });
      await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
      t.after(async () => {
        await Promise.all([server, destination].map(value => {
          value.closeAllConnections();
          return new Promise(resolve => value.close(resolve));
        }));
      });
      const base = `http://127.0.0.1:${server.address().port}`;
      const authorizations = [];
      const client = new DriverClient({ authorize: event => {
        authorizations.push(event);
        return new URL(event.url).origin === destinationBase && !allowed
          ? { allow: false, reason: 'blocked_url_host' } : { allow: true };
      } });
      let children = [];
      t.after(async () => {
        if (client.child.exitCode === null) await client.close();
        await waitForProcessesGone(children);
      });
      await client.start({ executable, agentName: '__ubcAx_delayed_popup' });
      children = await processDescendants(client.child.pid);
      assert.ok(children.length > 0, 'helper owns native browser children');
      await client.command('navigate', { url: base });
      const snapshot = (await client.command('axSnapshot', {})).result;
      const link = snapshot.nodes.find(node => node.name === 'Open delayed popup');
      assert.ok(link);
      // Chromium's transient activation expires after five seconds. The
      // authorized action must work without relying on earlier activation.
      await delay(6000);
      const action = await client.command('axAct', {
        doc: snapshot.doc, ref: link.ref, action: 'click',
      });
      if (allowed) assert.equal(action.result?.code, 'OK', JSON.stringify(action));
      const final = (await client.command('axSnapshot', {})).result;
      assert.ok(authorizations.some(event => event.url === destinationBase + '/next'),
        'new popup host reaches its request authorizer');
      assert.equal(final.url, base + '/',
        JSON.stringify({ action: action.result, destinationHits }));
      assert.equal(destinationHits.includes('/next'), allowed);
      assert.equal(final.title, 'Start',
        'denial never replaces the source document');
      const tabs = (await client.command('tabsList', {})).result;
      assert.equal(tabs.tabs.length, 2);
      assert.equal(action.result.new_tab_ids.length, 1);
      await client.close();
      await waitForProcessesGone(children);
    });
}
