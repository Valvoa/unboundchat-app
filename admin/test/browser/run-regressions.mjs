// SPDX-License-Identifier: MIT
// Pinned browser qualification, required by self-hosted gates after fast suites.
// Run from the repository root: bun run admin/test/browser/run-regressions.mjs
// See README.md for exact case selectors and completeness verification.
import assert from 'node:assert/strict';
import { readFile, access, mkdtemp, mkdir, rm } from 'node:fs/promises';
import { execFileSync } from 'node:child_process';
import path from 'node:path';
import { selectCases } from './selectors.mjs';
import { createFixtureServer } from './server.mjs';

let output;
const cases = [];
function check(id, name, run, viewport = { width: 1100, height: 900 }) {
  cases.push({ id, name, run, viewport });
}
for (const chart of ['column', 'trend']) await check(`chart-${chart}`, `${chart}: delayed 30→7→0→7 with hovered and keyboard cursor`, async page => {
  const target = page.locator(`#${chart} [role=group]`);
  const bounds = await target.boundingBox();
  await page.mouse.move(bounds.x + bounds.width - 2, bounds.y + bounds.height / 2);
  await page.locator(`#${chart} [role=status]`).filter({ hasText: 'Day 30' }).waitFor();
  await target.focus(); await target.press('End');
  await page.locator(`#${chart} [role=status]`).filter({ hasText: 'Day 30' }).waitFor();
  await page.evaluate(() => { void window.fixture.holdPoints(7); });
  await page.evaluate(() => window.fixture.releasePoints());
  await page.waitForFunction(id => document.querySelectorAll(`#${id} tbody tr`).length === 7, chart);
  assert.equal(await page.locator(`#${chart} [role=status]`).count(), 0);
  await target.press('Home');
  await page.locator(`#${chart} [role=status]`).filter({ hasText: 'Day 1' }).waitFor();
  await target.press('End');
  await page.locator(`#${chart} [role=status]`).filter({ hasText: 'Day 7' }).waitFor();
  await page.evaluate(() => window.fixture.setPoints(0));
  await page.locator(`#${chart}`).getByText(chart === 'column' ? 'No days in this window.' : 'No points in this window.').waitFor();
  await page.evaluate(() => window.fixture.setPoints(7));
  await target.waitFor(); assert.equal(await page.locator(`#${chart} [role=status]`).count(), 0);
  await target.focus(); await target.press('ArrowLeft');
  await page.locator(`#${chart} [role=status]`).filter({ hasText: 'Day 6' }).waitFor();
});
await check('pager', 'pager: last page shrink, zero reset, valid refresh preserved', async page => {
  const table = page.locator('#table');
  await table.getByRole('button', { name: 'Next', exact: true }).click();
  await table.getByRole('button', { name: 'Next', exact: true }).click();
  await table.getByText('Row 41', { exact: true }).waitFor();
  await page.evaluate(() => window.fixture.setRows(21));
  await table.getByText('Row 21', { exact: true }).waitFor();
  assert.equal(await table.locator('tbody tr').count(), 1);
  await page.evaluate(() => window.fixture.setRows(22));
  await table.getByText('Row 22', { exact: true }).waitFor();
  assert.equal(await table.locator('tbody tr').count(), 2);
  await page.evaluate(() => window.fixture.refreshRows());
  await table.getByText('Revision 1', { exact: true }).waitFor();
  await table.getByText('Row 21', { exact: true }).waitFor();
  assert.equal(await table.locator('tbody tr').count(), 2, 'Same-size replacement preserves the valid second page');
  await page.evaluate(() => window.fixture.setRows(21));
  await table.getByText('Row 21', { exact: true }).waitFor();
  assert.equal(await table.locator('tbody tr').count(), 1);
  await page.evaluate(() => window.fixture.setRows(20));
  await table.getByText('Row 1', { exact: true }).waitFor();
  assert.equal(await table.locator('tbody tr').count(), 20);
  assert.equal(await table.getByRole('button', { name: 'Next', exact: true }).count(), 0);
  await page.evaluate(() => window.fixture.setRows(0));
  await table.getByText('No data found').waitFor();
  await page.evaluate(() => window.fixture.setRows(41));
  await table.getByText('Row 1', { exact: true }).waitFor();
});
const checkDrawer = async (page, variants = false) => {
  const priorOverflow = variants ? 'auto' : '';
  await page.evaluate(overflow => { document.body.style.overflow = overflow; }, priorOverflow);
  if (variants) await page.emulateMedia({ reducedMotion: 'reduce' });
  const open = page.getByRole('button', { name: 'Open navigation', exact: true });
  await open.click();
  const dialog = page.getByRole('dialog', { name: 'Admin navigation' });
  await dialog.waitFor();
  if (variants) {
    await dialog.getByRole('radio', { name: 'Dark' }).click();
    await page.evaluate(() => { document.documentElement.style.fontSize = '200%'; });
  }
  await page.waitForFunction(() => getComputedStyle(document.querySelector('[role=dialog]')).opacity === '1');
  const drawerBounds = await dialog.boundingBox();
  const themeBounds = await dialog.getByRole('radiogroup').boundingBox();
  assert.ok(themeBounds.x + themeBounds.width <= drawerBounds.x + drawerBounds.width, 'Theme group remains inside drawer at enlarged root font');
  await page.screenshot({ path: `${output}/web-drawer-${variants ? 'dark-reduced-200pct' : 'light'}.png` });
  assert.equal(await dialog.getAttribute('aria-modal'), 'true');
  assert.equal(await page.locator('main').evaluate(element => element.inert), true);
  assert.equal(await page.evaluate(() => document.body.style.overflow), 'hidden');
  await page.locator('#background-action').evaluate(element => element.focus());
  assert.equal(await dialog.evaluate(element => element.contains(document.activeElement)), true);
  for (let i = 0; i < 26; i++) {
    await page.keyboard.press('Tab');
    assert.equal(await dialog.evaluate(element => element.contains(document.activeElement)), true);
  }
  for (let i = 0; i < 26; i++) {
    await page.keyboard.press('Shift+Tab');
    assert.equal(await dialog.evaluate(element => element.contains(document.activeElement)), true);
  }
  for (const element of await dialog.locator('nav a, button[role=radio], button').all()) {
    if (!await element.isVisible()) continue;
    const box = await element.boundingBox();
    assert.ok(box.x >= drawerBounds.x && box.x + box.width <= drawerBounds.x + drawerBounds.width + 0.001, 'Visible drawer control remains horizontally contained');
    // Chromium transform matrices can report 43.999998 for a 44px target.
    assert.ok(Math.round(box.height * 1000) / 1000 >= 44, `Mobile action has a 44px target: ${await element.getAttribute('aria-label') ?? await element.textContent()} height=${box.height}`);
  }
  await page.keyboard.press('Escape');
  await open.waitFor();
  assert.equal(await open.evaluate(element => element === document.activeElement), true);
  assert.equal(await page.locator('main').evaluate(element => element.inert), false);
  assert.equal(await page.evaluate(() => document.body.style.overflow), priorOverflow);
  await open.click(); await dialog.waitFor();
  await dialog.getByRole('button', { name: 'Close navigation', exact: true }).click();
  await open.waitFor();
  assert.equal(await open.evaluate(element => element === document.activeElement), true);
  await open.click(); await dialog.waitFor();
  await page.mouse.click(350, 300);
  await open.waitFor();
  assert.equal(await page.evaluate(() => Number(document.body.dataset.backgroundClicks ?? 0)), 0);
  assert.equal(await open.evaluate(element => element === document.activeElement), true);
  await open.click(); await dialog.waitFor();
  await page.setViewportSize({ width: 1100, height: 900 });
  await page.waitForFunction(() => !document.querySelector('main').inert);
  assert.equal(await page.getByRole('dialog').count(), 0);
  assert.equal(await page.evaluate(() => document.body.style.overflow), priorOverflow);
  await page.setViewportSize({ width: 390, height: 844 });
  await open.click(); await dialog.waitFor();
  await page.evaluate(() => window.fixture.unmountSidebar());
  await page.waitForFunction(() => !document.querySelector('main').inert);
  assert.equal(await page.evaluate(() => document.body.style.overflow), priorOverflow);
};
await check('drawer', 'drawer: modal keyboard/background/escape, close/backdrop, resize/unmount', page => checkDrawer(page), { width: 390, height: 844 });
await check('drawer-variants', 'drawer: dark, reduced motion, 200% root font/spacing and prior scroll state', page => checkDrawer(page, true), { width: 390, height: 844 });

await check('health', 'health: retained successful query becomes unknown during failed refresh, then recovers', async (page, state) => {
  await page.locator('#health').getByText('All quiet.', { exact: true }).waitFor();
  let settle;
  state.setHealthResponse(() => new Promise(resolve => { settle = resolve; }));
  await page.getByRole('button', { name: 'Reload health' }).click();
  await page.locator('#health').getByText('All quiet.', { exact: true }).waitFor({ state: 'hidden' });
  await page.waitForTimeout(50);
  assert.ok(settle, 'Held actual fetch entered');
  settle(Response.json({ error: 'SUPABASE_QUERY_FAILED' }, { status: 500 }));
  await page.locator('#health').getByText('Taking readings…', { exact: true }).waitFor({ state: 'hidden' });
  assert.equal(await page.locator('#health').getByText('All quiet.', { exact: true }).count(), 0);
  state.setHealthResponse(() => Response.json(state.healthyHealth));
  await page.getByRole('button', { name: 'Reload health' }).click();
  await page.locator('#health').getByText('All quiet.', { exact: true }).waitFor();
});
await check('logs-exact', 'logs: UI forwards exact null group and original UTC dates', async page => {
  const group = { event: null, error_code: null, stack_digest: null };
  const params = new URLSearchParams({ level: 'error-or-fatal', days: '7', group: JSON.stringify(group), startDate: '2026-09-01', endDate: '2026-09-08' });
  const request = page.waitForRequest(request => request.url().includes('/api/supabase/app-logs?'));
  await page.goto(`${new URL(page.url()).origin}/logs?${params}`);
  const url = new URL((await request).url());
  assert.equal(url.searchParams.get('level'), 'error-or-fatal');
  assert.deepEqual(JSON.parse(url.searchParams.get('group')), group);
  assert.equal(url.searchParams.get('startDate'), '2026-09-01');
  assert.equal(url.searchParams.get('endDate'), '2026-09-08');
  await page.getByText('Exact error group:', { exact: false }).waitFor();
  await page.getByText('UTC window: 2026-09-01 to 2026-09-08 (exclusive).', { exact: true }).waitFor();
  await page.getByRole('button', { name: 'All levels', exact: true }).click();
  await page.getByText('Exact error group:', { exact: false }).waitFor({ state: 'hidden' });
});
await check('logs-invalid', 'logs: invalid closed tuple never broadens a request', async page => {
  let requests = 0;
  page.on('request', request => { if (request.url().includes('/api/supabase/app-logs?')) requests++; });
  await page.goto(`${new URL(page.url()).origin}/logs?level=error-or-fatal&group=%7B%7D`);
  await page.getByText('This error-group link is invalid. Clear the filters to continue.').waitFor();
  assert.equal(requests, 0);
  await page.getByRole('button', { name: /Clear/ }).click();
  await page.getByText('This error-group link is invalid. Clear the filters to continue.').waitFor({ state: 'hidden' });
  await page.waitForFunction(() => document.querySelector('table') !== null || document.body.textContent.includes('No logs'));
  assert.equal(requests, 1);
});
await check('website-download', 'website: Windows is Store-only, Android and Linux keep supported direct channels', async page => {
  await page.goto(`${new URL(page.url()).origin}/download`);
  await page.getByRole('tab', { name: 'Windows', exact: false }).click();
  const windows = page.locator('#panel-windows');
  assert.equal(await windows.locator('a[download]').count(), 0);
  assert.equal(await windows.locator('a[href*="apps.microsoft.com/detail/9n9173g2d9f7"]').count(), 1);
  assert.equal(await page.locator('a[href*=".exe"], a[href*=".msix"]').count(), 0);
  await page.getByRole('tab', { name: 'Android', exact: false }).click();
  assert.equal(await page.locator('#panel-android a[download][href$=".apk"]').count(), 1);
  await page.getByRole('tab', { name: 'Linux', exact: false }).click();
  assert.equal(await page.locator('#panel-linux a[download][href$=".deb"]').count(), 1);
});

const selected = selectCases(cases, process.argv.slice(2));
if (process.argv.includes('--list-cases')) {
  console.log(JSON.stringify(selected.map(({ id, name }) => ({ id, name }))));
} else {
  await executeCases(selected);
}

async function executeCases(selected) {
  let browser;
  let failed = 0;
  let passed = 0;
  try {
    const { chromium } = await import('../../../linux/browser/node_modules/playwright-core/index.mjs');
    const root = path.resolve(import.meta.dirname, '../../..');
    await mkdir(path.join(root, 'build'), { recursive: true });
    output = await mkdtemp(path.join(root, 'build', 'web-regressions-'));
    execFileSync(process.execPath, [path.join(root, 'admin/node_modules/tailwindcss/lib/cli.js'), '-i', 'app/globals.css', '-o', `${output}/style.css`], { cwd: path.join(root, 'admin'), stdio: 'pipe' });
    const red = process.argv.includes('--source-red');
    const originals = new Set(['admin/components/viz/column-chart.tsx', 'admin/components/viz/trend-chart.tsx', 'admin/components/data-table.tsx', 'admin/components/sidebar.tsx', 'website/components/Download.tsx', 'website/lib/releases.ts']);
    const adapters = { 'next/navigation': path.join(import.meta.dirname, 'navigation.fixture.ts'), '@/lib/supabase/client': path.join(import.meta.dirname, 'supabase.fixture.ts') };
    const plugin = { name: 'deterministic-local-fixture', setup(build) {
      build.onResolve({ filter: /^(next\/navigation|@\/lib\/supabase\/client)$/ }, args => ({ path: adapters[args.path] }));
      if (red) build.onLoad({ filter: /\.(tsx|ts)$/ }, async args => {
        const relative = path.relative(root, args.path);
        if (!originals.has(relative)) return;
        return { contents: execFileSync('git', ['show', `afb0ca9d817541b9f452e95a8e9261f8941c191a:${relative}`], { cwd: root, encoding: 'utf8' }), loader: args.path.endsWith('.tsx') ? 'tsx' : 'ts' };
      });
    } };
    for (const [name, entry] of [['admin', 'admin/test/browser/ui-state.fixture.tsx'], ['website', 'website/test/browser/download.fixture.tsx']]) {
      const result = await Bun.build({ entrypoints: [path.join(root, entry)], outdir: `${output}/${name}`, target: 'browser', plugins: [plugin], define: { 'process.env': '{"NODE_ENV":"development"}' } });
      if (!result.success) throw new AggregateError(result.logs, 'Fixture bundle failed');
    }
    // Read synthetic fixture data through a server-only, pure payload module.
    const { opsHealthPayload } = await import('../fixtures/admin-payloads.ts');
    const healthyHealth = { ...opsHealthPayload, sync: { ...opsHealthPayload.sync, profiles_with_failed_decryption: 0, stale_paying_users: 0 }, telemetry: { ...opsHealthPayload.telemetry, capacity_guard_active: false, app_logs_measured_bytes: 10, daily: [] } };

    const executablePath = process.env.PLAYWRIGHT_CHROMIUM_EXECUTABLE_PATH ?? chromium.executablePath();
    await access(executablePath);
    const pinned = JSON.parse(await readFile(path.join(root, 'linux/browser/node_modules/playwright-core/browsers.json'), 'utf8')).browsers.find(browser => browser.name === 'chromium');
    assert.equal(pinned.revision, '1243');
    browser = await chromium.launch({ headless: true, executablePath, chromiumSandbox: true });
    assert.equal(browser.version(), pinned.browserVersion);

    for (const { name, run, viewport } of selected) {
      const state = { ...createFixtureServer({ root, output, healthyHealth }), healthyHealth };
      let page;
      try {
        page = await browser.newPage({ viewport });
        page.setDefaultTimeout(5000);
        const errors = [];
        page.on('console', message => { if (message.type() === 'error') console.error('FIXTURE CONSOLE:', message.text().slice(0, 500)); });
        page.on('requestfailed', request => console.error('FIXTURE REQUEST:', new URL(request.url()).pathname, request.failure()?.errorText));
        page.on('pageerror', error => { errors.push(error.message); console.error('FIXTURE ERROR:', error.message); });
        await page.goto(`http://127.0.0.1:${state.server.port}/`);
        await page.locator('#background-action').waitFor();
        await page.evaluate(() => document.fonts.ready);
        await run(page, state);
        assert.deepEqual(errors, [], 'No uncaught component error');
        console.log(`PASS ${name}`); passed++;
      } catch (error) { console.log(`FAIL ${name}: ${error.message}`); failed++; }
      finally {
        try { await page?.close(); } finally { state.server.stop(true); }
      }
    }
    assert.equal(passed + failed, selected.length, 'Every selected case completed');
    console.log(JSON.stringify({ source: red ? 'original' : 'current', chromiumRevision: pinned.revision, chromiumVersion: pinned.browserVersion, passed, failed, cases: selected.map(({ id }) => id) }));
    process.exitCode = failed ? 1 : 0;
  } finally {
    try { await browser?.close(); }
    finally { if (output) await rm(output, { recursive: true, force: true }); }
  }
}
