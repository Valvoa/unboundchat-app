import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { access, mkdtemp, rm } from 'node:fs/promises';
import { createServer } from 'node:http';
import { test } from 'node:test';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

import {
  browserIsAvailable,
  DriverClient,
  NATIVE_TEST_TIMEOUT_MS,
  processDescendants,
  waitForProcessesGone,
  withDeadline,
} from './support.mjs';

const executable = process.env.UNBOUND_TEST_CHROMIUM || '/snap/bin/chromium';
const available = await browserIsAvailable(executable);
if (process.env.UNBOUND_TEST_CHROMIUM) assert.ok(available, 'requested test Chromium must exist');
const nativeOptions = available ? {} : { skip: 'test Chromium is not executable' };

async function startFixtureServer(bridgeName) {
  const hits = new Map();
  const server = createServer((request, response) => {
    const path = new URL(request.url, 'http://fixture.invalid').pathname;
    hits.set(path, (hits.get(path) ?? 0) + 1);
    if (path === '/submit-form') {
      const mode = new URL(request.url, 'http://fixture.invalid').searchParams.get('mode');
      response.writeHead(200, { 'Content-Type': 'text/html; charset=utf-8' });
      response.end(`<!doctype html><form method="post" action="/received"
        ${mode === 'multipart' ? 'enctype="multipart/form-data"' : ''}>
        <input type="hidden" name="csrf" value="csrf-test-123">
        <input name="message" value="hello">
        <input type="password" name="password" value="private-test-456">
        <button type="submit">Send</button></form>
        <script>document.querySelector('form').addEventListener('submit', function() {
          if (${JSON.stringify(mode)} === 'body') this.elements.csrf.value = 'changed';
          if (${JSON.stringify(mode)} === 'target') this.action = '/changed-target';
        });</script>`);
      return;
    }
    if (path === '/received' || path === '/changed-target') {
      request.resume();
      response.writeHead(200, { 'Content-Type': 'text/html; charset=utf-8' });
      response.end('<!doctype html><title>Submitted</title>');
      return;
    }
    if (path === '/redirect') {
      response.writeHead(302, { Location: '/fixture' });
      response.end();
      return;
    }
    if (path === '/image-redirect') {
      response.writeHead(302, { Location: '/image' });
      response.end();
      return;
    }
    if (path === '/image') {
      response.writeHead(200, { 'Content-Type': 'image/png' });
      response.end(Buffer.from(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=',
        'base64',
      ));
      return;
    }
    if (path === '/set-cookie') {
      response.writeHead(200, {
        'Content-Type': 'text/html; charset=utf-8',
        'Set-Cookie': 'private_context_cookie=present; Path=/; SameSite=Lax',
      });
      response.end('<!doctype html><title>cookie set</title>');
      return;
    }
    if (path === '/set-persistent-cookie') {
      response.writeHead(200, {
        'Content-Type': 'text/html; charset=utf-8',
        'Set-Cookie': 'private_context_cookie=present; Path=/; SameSite=Lax; Max-Age=3600',
      });
      response.end('<!doctype html><title>persistent cookie set</title>');
      return;
    }
    if (path === '/cookie') {
      response.writeHead(200, { 'Content-Type': 'text/html; charset=utf-8' });
      response.end('<!doctype html><script>document.title=document.cookie||"empty"</script>');
      return;
    }
    if (path === '/takeover') {
      response.writeHead(200, { 'Content-Type': 'text/html; charset=utf-8' });
      response.end('<!doctype html><title>before</title><button style="position:absolute;left:10px;top:10px;width:120px;height:80px" onclick="document.title=\'clicked\'">Click here</button><a style="position:absolute;left:10px;top:150px" href="/download">Download</a>');
      return;
    }
    if (path === '/download') {
      response.writeHead(200, {
        'Content-Type': 'text/plain',
        'Content-Disposition': 'attachment; filename="fixture.txt"',
      });
      response.end('downloaded fixture');
      return;
    }
    if (path === '/second') {
      response.writeHead(200, { 'Content-Type': 'text/html; charset=utf-8' });
      response.end('<!doctype html><title>Second page</title><p>second</p>');
      return;
    }
    if (path === '/fixture') {
      response.writeHead(200, { 'Content-Type': 'text/html; charset=utf-8' });
      response.end(`<!doctype html>
        <meta charset="utf-8">
        <title>Fixture page</title>
        <h1>Trial page</h1>
        <form>
          <label>Name<input name="name"></label>
          <label>Password<input type="password" value="SYNTHETIC_PASSWORD_3491"></label>
          <button type="button" onclick="document.title='Clicked safely'">Try click</button>
        </form>
        <a href="/second">Next page</a>
        <img src="/image-redirect">
        <script>
          window[${JSON.stringify(bridgeName)}]={version:999};
          document.title=String(window[${JSON.stringify(bridgeName)}].version);
        </script>`);
      return;
    }
    response.writeHead(200, { 'Content-Type': 'text/html; charset=utf-8' });
    response.end('<!doctype html><title>unexpected hit</title>');
  });
  await new Promise((resolve, reject) => {
    server.once('error', reject);
    server.listen(0, '127.0.0.1', resolve);
  });
  const address = server.address();
  return {
    baseUrl: `http://127.0.0.1:${address.port}`,
    hits,
    close: () => new Promise((resolve) => {
      server.closeAllConnections();
      server.close(resolve);
    }),
  };
}

test('approved form body includes hidden fields and blocks later changes',
  { ...nativeOptions, timeout: NATIVE_TEST_TIMEOUT_MS }, async (t) => {
    const fixture = await startFixtureServer('__ubcAgent_submit');
    t.after(fixture.close);
    const client = new DriverClient({ authorize: () => ({ allow: true }) });
    t.after(() => {
      if (client.child.exitCode === null) client.child.kill('SIGKILL');
    });
    await client.start({ executable, bridgeName: '__ubcAgent_submit' });
    for (const [mode, expectedCode] of [
      ['body', 'browser_submit_payload_changed'],
      ['target', 'browser_submit_target_changed'],
      ['safe', null],
      ['multipart', null],
    ]) {
      await client.command('navigate', { url: `${fixture.baseUrl}/submit-form?mode=${mode}` });
      const snapshot = JSON.parse((await client.command('inspect', {
        maxTextChars: 100, maxElements: 20,
      })).result);
      const button = snapshot.elements.find((element) => element.label === 'Send');
      const prepared = JSON.parse((await client.command('submitPayload', {
        elementId: button.id,
      })).result);
      assert.equal(prepared.ok, true);
      assert.deepEqual(prepared.fields.find(([name]) => name === 'csrf'),
        ['csrf', 'csrf-test-123']);
      const digest = createHash('sha256')
        .update(JSON.stringify(prepared.fields), 'utf8').digest('hex');
      const result = await client.command('activate', {
        elementId: button.id,
        approvedSubmit: {
          url: prepared.url, method: prepared.method,
          enctype: prepared.enctype, digest,
        },
      });
      if (expectedCode) {
        assert.equal(result.error?.code, expectedCode);
      } else {
        assert.equal(result.result?.url, `${fixture.baseUrl}/received`,
          `${mode}: ${JSON.stringify(result)}`);
      }
    }
    assert.equal(fixture.hits.get('/received'), 2);
    assert.equal(fixture.hits.get('/changed-target') ?? 0, 0);
    await client.close();
  });

test('real helper uses the isolated app bridge and guards every HTTP hop', { ...nativeOptions, timeout: NATIVE_TEST_TIMEOUT_MS }, async (t) => {
  const bridgeName = '__ubcAgent_native';
  const fixture = await startFixtureServer(bridgeName);
  t.after(fixture.close);
  const authorizedUrls = [];
  const client = new DriverClient({
    authorize(message) {
      authorizedUrls.push(message.url);
      const path = new URL(message.url).pathname;
      if (path === '/must-not-hit') return { allow: false, reason: 'loopback_denied' };
      if (path === '/missing-reply') return undefined;
      return { allow: true };
    },
  });
  t.after(() => {
    if (client.child.exitCode === null) client.child.kill('SIGKILL');
  });

  await client.start({ executable, bridgeName });
  const bridgeBeforeNavigation = await client.command('inspect', {
    maxTextChars: 100,
    maxElements: 10,
  });
  assert.equal(bridgeBeforeNavigation.error, undefined);
  assert.equal(JSON.parse(bridgeBeforeNavigation.result).url, 'about:blank');
  const invalidElement = await client.command('activate', { elementId: 'bad id' });
  assert.deepEqual(invalidElement.error, { code: 'browser_invalid_request' });

  const first = await client.command('navigate', { url: `${fixture.baseUrl}/redirect` });
  assert.equal(first.result.title, '999');
  assert.equal(first.result.url, `${fixture.baseUrl}/fixture`);

  const snapshotResponse = await client.command('inspect', {
    maxTextChars: 2_000,
    maxElements: 30,
  });
  const snapshot = JSON.parse(snapshotResponse.result);
  assert.match(snapshot.text, /Trial page/);
  assert.equal(snapshot.title, '999');
  assert.equal(snapshot.elements.some((item) => item.label === 'Try click'), true);

  const formsResponse = await client.command('forms', { maxFields: 20 });
  const forms = JSON.parse(formsResponse.result);
  assert.equal(formsResponse.result.includes('SYNTHETIC_PASSWORD_3491'), false);
  const nameField = forms.fields.find((field) => field.name === 'name');
  assert.ok(nameField);
  const fillResponse = await client.command('fill', {
    values: { [nameField.id]: 'Fixture name' },
  });
  assert.deepEqual(JSON.parse(fillResponse.result), { applied: 1, failed: [] });
  const filledForms = JSON.parse((await client.command('forms', { maxFields: 20 })).result);
  assert.equal(filledForms.fields.find((field) => field.name === 'name').value, 'Fixture name');

  const button = snapshot.elements.find((item) => item.label === 'Try click');
  const activated = await client.command('activate', { elementId: button.id });
  assert.equal(activated.result.title, 'Clicked safely');

  const link = snapshot.elements.find((item) => item.label === 'Next page');
  const hrefResponse = await client.command('linkHref', { elementId: link.id });
  assert.deepEqual(JSON.parse(hrefResponse.result), {
    ok: true,
    href: `${fixture.baseUrl}/second`,
  });

  const imageResponse = await client.command('screenshot', {});
  const jpeg = Buffer.from(imageResponse.result, 'base64');
  assert.ok(jpeg.length > 100);
  assert.equal(jpeg.subarray(0, 3).toString('hex'), 'ffd8ff');
  assert.ok(jpeg.length <= 8 * 1024 * 1024);

  const second = await client.command('navigate', { url: `${fixture.baseUrl}/second` });
  assert.equal(second.result.title, 'Second page');
  const back = await client.command('back', {});
  assert.equal(back.result.url, `${fixture.baseUrl}/fixture`);
  const forward = await client.command('forward', {});
  assert.equal(forward.result.url, `${fixture.baseUrl}/second`);

  assert.ok(authorizedUrls.includes(`${fixture.baseUrl}/redirect`));
  assert.ok(authorizedUrls.includes(`${fixture.baseUrl}/fixture`));
  assert.ok(authorizedUrls.includes(`${fixture.baseUrl}/image-redirect`));
  assert.ok(authorizedUrls.includes(`${fixture.baseUrl}/image`));

  const denied = await client.command('navigate', { url: `${fixture.baseUrl}/must-not-hit` });
  assert.deepEqual(denied.error, {
    code: 'browser_navigation_blocked',
    reason: 'loopback_denied',
  });
  assert.equal(fixture.hits.get('/must-not-hit') ?? 0, 0);
  assert.ok(client.messages.some((message) =>
    message.event === 'navigationBlocked' &&
    message.reason === 'loopback_denied' &&
    message.url === `${fixture.baseUrl}/must-not-hit`));

  const missing = await client.command(
    'navigate',
    { url: `${fixture.baseUrl}/missing-reply` },
  );
  assert.deepEqual(missing.error, {
    code: 'browser_navigation_blocked',
    reason: 'authorization_timeout',
  });
  assert.equal(fixture.hits.get('/missing-reply') ?? 0, 0);
  assert.equal(client.stderr, '');
  await client.close();
});

test('new helper starts with a private cookie context', { ...nativeOptions, timeout: NATIVE_TEST_TIMEOUT_MS }, async (t) => {
  const bridgeName = '__ubcAgent_cookie';
  const fixture = await startFixtureServer(bridgeName);
  t.after(fixture.close);
  const allow = () => ({ allow: true });

  const first = new DriverClient({ authorize: allow });
  t.after(() => {
    if (first.child.exitCode === null) first.child.kill('SIGKILL');
  });
  await first.start({ executable, bridgeName });
  await first.command('navigate', { url: `${fixture.baseUrl}/set-cookie` });
  const firstCookie = await first.command('navigate', { url: `${fixture.baseUrl}/cookie` });
  assert.match(firstCookie.result.title, /private_context_cookie=present/);
  await first.close();

  const second = new DriverClient({ authorize: allow });
  t.after(() => {
    if (second.child.exitCode === null) second.child.kill('SIGKILL');
  });
  await second.start({ executable, bridgeName });
  const secondCookie = await second.command('navigate', { url: `${fixture.baseUrl}/cookie` });
  assert.equal(secondCookie.result.title, 'empty');
  await second.close();
});

test('persistent profile keeps cookies, live frames need a viewer, and takeover input works',
  { ...nativeOptions, timeout: NATIVE_TEST_TIMEOUT_MS }, async (t) => {
    const fixture = await startFixtureServer('__ubcAgent_persistent');
    t.after(fixture.close);
    const profileDir = await mkdtemp(join(dirname(fileURLToPath(import.meta.url)), 'profile-'));
    const allow = () => ({ allow: true });
    const first = new DriverClient({ authorize: allow });
    let second;
    t.after(async () => {
      for (const client of [first, second]) {
        if (client?.child.exitCode === null) client.child.kill('SIGKILL');
      }
      try {
        await Promise.all([first, second].filter(Boolean).map(
          client => withDeadline(client.exit, 5_000)));
      } finally {
        await rm(profileDir, {recursive: true, force: true});
      }
    });
    await first.start({ executable, persistent: true, profileDir });
    await first.command('navigate', {url: `${fixture.baseUrl}/set-persistent-cookie`});
    await first.close();

    second = new DriverClient({ authorize: allow });
    await second.start({ executable, persistent: true, profileDir });
    const cookie = await second.command('navigate', {url: `${fixture.baseUrl}/cookie`});
    assert.match(cookie.result.title, /private_context_cookie=present/);
    assert.equal((await second.command('live_frame')).result, null);
    await second.command('navigate', {url: `${fixture.baseUrl}/takeover`});
    await second.command('live_attach');
    // The first screencast frame arrives asynchronously after attach.
    let live = null;
    for (let attempt = 0; attempt < 20 && !live; attempt++) {
      live = (await second.command('live_frame')).result;
      if (!live) await new Promise(resolve => setTimeout(resolve, 100));
    }
    assert.ok(live, 'no live frame within 2 s of live_attach');
    assert.equal(Buffer.from(live, 'base64').subarray(0,3).toString('hex'), 'ffd8ff');
    await second.command('takeover_start');
    await second.command('user_click', {x: 50, y: 50});
    const inspected = JSON.parse((await second.command('inspect', {
      maxTextChars: 100, maxElements: 20,
    })).result);
    assert.equal(inspected.title, 'clicked');
    const downloadNav = await second.command('user_navigate', {url: `${fixture.baseUrl}/download`});
    let downloads = [];
    for (let attempt = 0; attempt < 5 && downloads.length === 0; attempt++) {
      await new Promise(resolve => setTimeout(resolve, 200));
      downloads = (await second.command('take_downloads')).result;
    }
    assert.equal(downloads.length, 1, JSON.stringify({downloadNav, hits: [...fixture.hits], events: second.messages.filter(message => message.event)}));
    assert.ok((fixture.hits.get('/download') ?? 0) >= 1);
    assert.equal(downloads[0].name, 'fixture.txt');
    assert.equal(downloads[0].bytes, 18);
    await access(downloads[0].path);
    await second.command('ack_download', {path: downloads[0].path});
    await assert.rejects(access(downloads[0].path));
    await second.command('forget_site', {domain: '127.0.0.1'});
    const forgottenCookie = await second.command('navigate', {
      url: `${fixture.baseUrl}/cookie`,
    });
    assert.equal(forgottenCookie.result.title, 'empty');
    await second.command('takeover_end');
    await second.command('live_detach');
    assert.equal((await second.command('live_frame')).result, null);
    await second.close();
  });

test('close cancels a waiting request and removes browser children', { ...nativeOptions, timeout: NATIVE_TEST_TIMEOUT_MS }, async (t) => {
  const client = new DriverClient({ authorize: () => undefined });
  t.after(() => {
    if (client.child.exitCode === null) client.child.kill('SIGKILL');
  });
  await client.start({ executable });
  const children = await processDescendants(client.child.pid);
  assert.ok(children.length > 0, 'helper must own browser child processes');

  client.command('navigate', { url: 'http://127.0.0.1:9/never' }).catch(() => undefined);
  await client.waitFor((message) => message.event === 'authorize');
  const started = Date.now();
  await client.close();
  assert.ok(Date.now() - started < 5_000, 'close must bypass the command queue');
  await waitForProcessesGone(children);
});

test('stdin EOF closes the browser and removes browser children', { ...nativeOptions, timeout: NATIVE_TEST_TIMEOUT_MS }, async (t) => {
  const client = new DriverClient({ authorize: () => ({ allow: true }) });
  t.after(() => {
    if (client.child.exitCode === null) client.child.kill('SIGKILL');
  });
  await client.start({ executable });
  const children = await processDescendants(client.child.pid);
  assert.ok(children.length > 0, 'helper must own browser child processes');
  client.child.stdin.end();
  const outcome = await withDeadline(client.exit, 5_000);
  assert.equal(outcome.code, 0);
  await waitForProcessesGone(children);
  for (const pid of children) {
    await assert.rejects(access(`/proc/${pid}`));
  }
});


test('activation waits for navigation while its authorization is pending', { ...nativeOptions, timeout: NATIVE_TEST_TIMEOUT_MS }, async (t) => {
  const bridgeName = '__ubcAgent_delayed_navigation';
  const fixture = await startFixtureServer(bridgeName);
  t.after(() => fixture.close());
  const client = new DriverClient({ authorize: async (request) => {
    if (request.url.endsWith('/second')) {
      await new Promise(resolve => setTimeout(resolve, 1200));
    }
    return { allow: true };
  }});
  t.after(() => client.close());
  await client.start({ executable, bridgeName });
  await client.command('navigate', {url: `${fixture.baseUrl}/fixture`});
  const inspected = await client.command('inspect', {maxTextChars: 5000, maxElements: 100});
  const link = JSON.parse(inspected.result).elements.find(element => element.label === 'Next page');
  const activated = await client.command('activate', {elementId: link.id});
  assert.equal(activated.result?.title, 'Second page');
  assert.equal(activated.result?.url, `${fixture.baseUrl}/second`);
});
