import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { readFile, rm, writeFile } from 'node:fs/promises';
import { createServer } from 'node:http';
import { createRequire } from 'node:module';
import { join } from 'node:path';
import { test } from 'node:test';

import { browserIsAvailable, createBrowserFixtureDirectory, driverPath, DriverClient } from './support.mjs';

const executable = process.env.UNBOUND_TEST_CHROMIUM || '/snap/bin/chromium';
const available = await browserIsAvailable(executable);
if (process.env.UNBOUND_TEST_CHROMIUM) assert.ok(available);
const options = available ? { timeout: 150_000 } :
  { skip: 'test Chromium is not executable' };

async function listen(server, host) {
  await new Promise((resolve, reject) => {
    server.once('error', reject);
    server.listen(0, host, resolve);
  });
  return `http://${host}:${server.address().port}`;
}

async function fixture() {
  const hits = [];
  const denied = createServer((request, response) => {
    hits.push(['denied', request.url, request.method]);
    request.resume();
    response.end('<title>Denied endpoint was reached</title>');
  });
  const deniedBase = await listen(denied, '127.0.0.3');
  // A different loopback site exercises Chromium's cross-site child target.
  const child = createServer((request, response) => {
    hits.push(['child', request.url, request.method]);
    response.setHeader('Content-Type', 'text/html');
    response.end(`<title>Cross-site frame</title>
      <img src="${deniedBase}/oopif-image">
      <script>fetch('${deniedBase}/oopif-fetch').catch(()=>{});</script>`);
  });
  const childBase = await listen(child, '127.0.0.2');
  const primary = createServer((request, response) => {
    const path = new URL(request.url, 'http://fixture.invalid').pathname;
    hits.push(['primary', path, request.method]);
    response.setHeader('Content-Type', 'text/html');
    if (path === '/redirect') {
      response.writeHead(302, { Location: `${deniedBase}/popup-redirect` });
      response.end();
    } else if (path === '/resources') {
      response.end(`<title>Approved popup</title>
        <img src="${deniedBase}/popup-image">
        <script>fetch('${deniedBase}/popup-fetch').catch(()=>{});</script>`);
    } else if (path === '/frames') {
      response.end(`<title>Frames</title><iframe src="${childBase}/frame"></iframe>`);
    } else if (path === '/existing-poster') {
      response.end(`<title>Existing sibling</title><form action="/post" method="post"${new URL(request.url,'http://fixture.invalid').searchParams.has('popup') ? ' target="_blank"' : ''}><input name="message" value="exact fixture payload"></form><script>addEventListener('storage',e=>{if(e.key==='submit-sibling')document.querySelector('form').requestSubmit()})</script>`);
    } else if (path === '/companion-form') {
      response.end(`<title>Companion form</title><form action="/post" method="post" target="_blank" onsubmit="event.preventDefault();localStorage.setItem('submit-sibling',String(Date.now()))"><input name="message" value="exact fixture payload"><button type="submit">Companion POST</button></form>`);
    } else if (path === '/post') {
      request.resume();
      response.end('<title>Approved POST popup</title>');
    } else if (path === '/next') {
      response.end('<title>Approved popup</title>');
    } else {
      response.end(`<title>Authority fixtures</title>
        <a href="${deniedBase}/popup-initial" target="_blank">Denied popup</a>
        <a href="/redirect" target="_blank">Redirect popup</a>
        <a href="/resources" target="_blank">Resource popup</a>
        <a href="/next" target="_blank">Approved popup</a>
        <form action="/post" method="post" target="_blank">
          <input name="message" value="exact fixture payload">
          <button type="submit">POST popup</button>
        </form>
        <form action="${deniedBase}/popup-post" method="post" target="_blank">
          <input name="message" value="exact fixture payload">
          <button type="submit">Denied POST popup</button>
        </form>`);
    }
  });
  const base = await listen(primary, '127.0.0.1');
  return { base, childBase, deniedBase, hits, async close() {
    await Promise.all([primary, child, denied].map(server => {
      server.closeAllConnections();
      return new Promise(resolve => server.close(resolve));
    }));
  } };
}

for (const persistent of [true, false]) {
  test(`${persistent ? 'persistent' : 'nonpersistent'} HTTP authority covers popup and cross-site targets`,
    options, async t => {
      const site = await fixture();
      t.after(site.close);
      const profileDir = await createBrowserFixtureDirectory('browser-authority-');
      const isolatedExecutable = join(profileDir, 'chromium-site-isolation');
      const quotedExecutable = `'${executable.replaceAll("'", "'\\''")}'`;
      // Headless shell may disable site isolation by default. Force it in the
      // fixture so the driver is exercised against a real child process.
      await writeFile(isolatedExecutable,
        `#!/bin/sh\nexec ${quotedExecutable} --site-per-process "$@"\n`, { mode: 0o700 });
      const authorizations = [];
      const client = new DriverClient({ authorize: event => {
        const decision = new URL(event.url).origin === site.deniedBase
          ? { allow: false, reason: 'blocked_url_host' } : { allow: true };
        authorizations.push({ ...event, allow: decision.allow });
        return decision;
      } });
      t.after(async () => {
        if(!client.nativeOwner.cleaned) {
          const pids=Object.fromEntries(await Promise.all(['pids.peak','pids.events'].map(async name=>
            [name,(await readFile(`${client.nativeOwner.cgroup}/${name}`,'utf8')).trim()])));
          t.diagnostic(JSON.stringify(pids));
        }
        await client.close();
        await rm(profileDir, { recursive: true, force: true });
      });
      await client.start({ executable: isolatedExecutable, persistent, profileDir,
        agentName: '__ubcAx_authority' });

      async function click(name, approved = false, {reset = true} = {}) {
        if (reset) {
          const previous = (await client.command('tabsList', {})).result;
          for (const tab of previous.tabs) {
            if (!tab.active) await client.command('tabsClose', {tab_id: tab.id});
          }
          await client.command('navigate', { url: site.base });
        }
        const snapshot = (await client.command('axSnapshot', {})).result;
        const node = snapshot.nodes.find(node => node.name === name);
        assert.ok(node, name);
        let approvedSubmit;
        if (approved) {
          const effect = (await client.command('axClassify', {
            ref: node.ref, action: 'click',
          })).result;
          approvedSubmit = { url: effect.action_url, method: 'post',
            enctype: 'application/x-www-form-urlencoded',
            digest: createHash('sha256')
              .update(JSON.stringify(effect.payload_fields), 'utf8').digest('hex') };
        }
        return client.command('axAct', { doc: snapshot.doc, ref: node.ref,
          action: 'click', ...(approvedSubmit ? { approvedSubmit } : {}) }, 25_000);
      }

      // A click can finish before the popup asks for admission. Each denied
      // URL is unique here. Subresources have no navigationBlocked event.
      async function waitForDenial(path) {
        const url = site.deniedBase + path;
        const request = await client.waitFor(event =>
          event.event === 'authorize' && event.url === url, 10000);
        assert.equal(authorizations.find(event => event.requestId === request.requestId)?.allow, false);
        if (request.navigation) {
          await client.waitFor(event => event.event === 'navigationBlocked' &&
            event.url === url && event.reason === 'blocked_url_host', 10000);
        }
      }

      for (const [name, paths] of [
        ['Denied popup', ['/popup-initial']],
        ['Redirect popup', ['/popup-redirect']],
        ['Resource popup', ['/popup-image', '/popup-fetch']],
      ]) {
        await t.test(name, async () => {
          await click(name);
          await Promise.all(paths.map(waitForDenial));
          assert.equal(site.hits.filter(hit => hit[0] === 'denied').length, 0);
        });
      }
      await t.test('unapproved popup POST never dispatches', async () => {
        await click('POST popup');
        assert.equal(site.hits.filter(hit => hit[1] === '/post' && hit[2] === 'POST').length, 0);
      });
      await t.test('exact popup POST still requires host admission', async () => {
        await click('Denied POST popup', true);
        await waitForDenial('/popup-post');
        assert.equal(site.hits.filter(hit => hit[0] === 'denied').length, 0);
      });
      await t.test('ordinary approved popup is retained', async () => {
        const opened = (await click('Approved popup')).result;
        assert.equal(opened.new_tab_ids.length, 1);
        assert.equal((await client.command('axSnapshot', {})).result.url, `${site.base}/`);
        await client.command('tabsSwitch', {tab_id: opened.new_tab_ids[0]});
        assert.equal((await client.command('axSnapshot', {})).result.url, `${site.base}/next`);
        await client.command('tabsClose', {tab_id: opened.new_tab_ids[0]});
      });
      await t.test('approved target blank POST dispatches exactly once', async () => {
        await click('POST popup', true);
        assert.equal(site.hits.filter(hit => hit[1] === '/post' && hit[2] === 'POST').length, 1);
      });
      for (const childPopup of [false,true]) {
        await t.test(`existing sibling${childPopup ? ' popup' : ''} cannot borrow the acting tab approval`,async()=>{
          await client.command('navigate',{url:site.base+'/companion-form'});
          await client.command('tabsOpen',{url:site.base+'/existing-poster'+(childPopup?'?popup=1':''),activate:false});
          const before=site.hits.filter(hit=>hit[1]==='/post' && hit[2]==='POST').length;
          await click('Companion POST',true,{reset:false});
          await client.command('axSnapshot',{});
          assert.equal(site.hits.filter(hit=>hit[1]==='/post' && hit[2]==='POST').length,before);
          const listed=(await client.command('tabsList',{})).result.tabs;
          for(const tab of listed) if(!tab.active) await client.command('tabsClose',{tab_id:tab.id});
        });
      }
      await t.test('cross-site frame traffic is guarded', async () => {
        const before = authorizations.length;
        await client.command('navigate', { url: `${site.base}/frames` });
        await client.command('axSnapshot', {});
        // DOM-ready and the parent snapshot do not join a child renderer's
        // asynchronous image/fetch decisions, especially under gate load.
        for(const path of ['/oopif-image','/oopif-fetch']) {
          await client.waitFor(event=>event.event==='authorize' &&
            event.url===site.deniedBase+path,10000);
        }
        assert.ok(site.hits.some(hit => hit[0] === 'child'));
        for(const path of ['/oopif-image','/oopif-fetch']) assert.ok(authorizations.slice(before).some(event=>
          event.url===site.deniedBase+path));
        assert.equal(site.hits.filter(hit => hit[0] === 'denied').length, 0);
      });
    });
}

// Qualify the target type as well as the driver's endpoint-hit evidence above.
// Resolve the exact engine alongside the tested helper, including staged runs.
test('browser-wide Fetch intercepts an actual out-of-process child target',
  options, async t => {
    const { chromium } = createRequire(driverPath)('playwright-core');
    const site = await fixture();
    t.after(site.close);
    const profileDir = await createBrowserFixtureDirectory('browser-oopif-authority-');
    const context = await chromium.launchPersistentContext(profileDir, {
      executablePath: executable, chromiumSandbox: true, headless: true,
      args: ['--site-per-process'],
      serviceWorkers: 'block', permissions: [],
    });
    t.after(async () => {
      await context.close();
      await rm(profileDir, { recursive: true, force: true });
    });
    const browser = context.browser();
    assert.ok(browser, 'pinned persistent Chromium exposes its owner');
    const session = await browser.newBrowserCDPSession();
    const blocked = [];
    const pending = new Set();
    const failures = [];
    session.on('Fetch.requestPaused', event => {
      const task = (async () => {
        const deny = new URL(event.request.url).origin === site.deniedBase;
        if (deny) blocked.push(event.request.url);
        await session.send(deny ? 'Fetch.failRequest' : 'Fetch.continueRequest', {
          requestId: event.requestId,
          ...(deny ? { errorReason: 'BlockedByClient' } : {}),
        });
      })();
      pending.add(task);
      task.then(() => pending.delete(task), error => {
        pending.delete(task);
        failures.push(error);
      });
    });
    await session.send('Fetch.enable', {
      patterns: [{ urlPattern: '*', requestStage: 'Request' }],
    });
    const page = context.pages()[0] ?? await context.newPage();
    await page.goto(`${site.base}/frames`);
    await Promise.all([...pending]);
    assert.deepEqual(failures, []);
    const { targetInfos } = await session.send('Target.getTargets');
    assert.ok(targetInfos.some(target => target.type === 'iframe' &&
      target.url === `${site.childBase}/frame`), 'fixture must create a real OOPIF');
    assert.ok(blocked.some(url => url.endsWith('/oopif-image')));
    assert.ok(blocked.some(url => url.endsWith('/oopif-fetch')));
    assert.equal(site.hits.filter(hit => hit[0] === 'denied').length, 0);
  });
