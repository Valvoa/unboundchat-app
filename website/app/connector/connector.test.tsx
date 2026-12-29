// SPDX-License-Identifier: MIT
import { expect, test } from 'bun:test';
import { readFileSync } from 'node:fs';
import { renderToStaticMarkup } from 'react-dom/server';
import ConnectorPage from './page';
import { CONNECTOR_VERSION } from '../../lib/connectorRelease';

const html = () => renderToStaticMarkup(<ConnectorPage />);
test('uninstall disables and removes every installed unit before removing the executable', () => {
  const updater = readFileSync(new URL('../../../connector/src/cli/auto-update.ts', import.meta.url), 'utf8');
  const AUTO_SERVICE = updater.match(/export const AUTO_SERVICE = "([^"]+)"/)?.[1] ?? '';
  const AUTO_TIMER = updater.match(/export const AUTO_TIMER = "([^"]+)"/)?.[1] ?? '';
  expect(AUTO_SERVICE).not.toBe('');
  expect(AUTO_TIMER).not.toBe('');
  const body = html();
  const commands = body.split('<h3>Uninstall</h3>')[1].split('</code>')[0];
  const main = readFileSync(new URL('../../../connector/packaging/unbound-connector.service', import.meta.url), 'utf8');
  expect(main).toContain('ExecStart=');
  const disable = commands.indexOf(`systemctl --user disable --now ${AUTO_TIMER} ${AUTO_SERVICE}`);
  expect(disable).toBeGreaterThan(-1);
  const reload = commands.indexOf('systemctl --user daemon-reload');
  for (const unit of ['unbound-connector.service', AUTO_SERVICE, AUTO_TIMER]) {
    const removed = commands.indexOf(`~/.config/systemd/user/${unit}`);
    expect(removed).toBeGreaterThan(disable);
    expect(reload).toBeGreaterThan(removed);
  }
  expect(commands.indexOf('rm ~/.local/bin/unbound-connector')).toBeGreaterThan(reload);
  expect(body).toContain('This keeps the connector');
});
test('guide version matches trusted app pins and packaged connector', () => {
  const pins = readFileSync(new URL('../../../lib/features/byoc/data/byoc_release_pins.dart', import.meta.url), 'utf8');
  expect(pins).toContain(`_connectorVersion = '${CONNECTOR_VERSION}'`);
  const manifest = JSON.parse(readFileSync(new URL('../../../connector/package.json', import.meta.url), 'utf8'));
  expect(CONNECTOR_VERSION).toBe(manifest.version);
});
test('approved guide keeps the one-command route and service prerequisite', () => {
  const body = html();
  for (const copy of ['Hermes running as a service', 'hermes gateway install', 'Connect my agent', 'Settings', 'Pair your agent', '10 minutes', 'YOUR-ONE-TIME-CODE', 'Get a new command', 'unbound-connector update', '--no-auto-update', 'systemctl --user daemon-reload', 'This cannot be undone.', 'Settings → Agents']) expect(body).toContain(copy);
  expect(body).not.toContain('http-equiv="refresh"');
  expect(body).toContain('aria-label="Copy: hermes gateway install"');
  expect(body).toContain('aria-label="Copy the uninstall commands"');
  const example = body.split('Example of the app')[1].split('</div>')[0];
  expect(example).not.toContain('<button');
  for (const doc of ['install.md', 'e2e.md', 'SIGNING.md']) expect(body).toContain(`/connector/docs/${doc}`);
});

test('automatic updates are turned off with the installed program, not the download script', () => {
  const body = html();
  for (const command of ['unbound-connector install --user --no-auto-update', 'sudo unbound-connector install --system --no-auto-update']) {
    expect(body).toContain(`>${command}</code>`);
  }
  // A server the app set up keeps its config outside the system default path.
  const updater = readFileSync(new URL('../../../connector/src/cli/auto-update.ts', import.meta.url), 'utf8');
  const cloudConfig = updater.match(/export const cloudConfig = "([^"]+)"/)?.[1] ?? '';
  expect(cloudConfig).not.toBe('');
  expect(body).toContain(`>--config ${cloudConfig}</code>`);
  expect(body).toContain('can install an update and restart the service');
  // install.sh stops with its usage text on this option, so it may not stand alone.
  expect(body.match(/--no-auto-update/g)).toHaveLength(2);
  const script = readFileSync(new URL('../../../connector/packaging/install.sh', import.meta.url), 'utf8');
  expect(script).not.toContain('--no-auto-update');
});

test('home-target explanation matches automatic configuration and notice filtering', () => {
  const body = html();
  expect(body).toContain('Where do Hermes scheduled jobs and reports go?');
  expect(body).toContain('For Encrypted-mode Hermes connections');
  expect(body).toContain('configures an UnboundChat home target automatically');
  expect(body).toContain('unless you already chose a Relay home target');
  expect(body).toContain('picks up the new target after it restarts');
  expect(body).toContain('The app hides Hermes&#x27;s stock &quot;No home channel&quot; notice.');
  expect(body).not.toContain('/sethome');
  expect(body).not.toContain('Ignore it for ordinary chat');
  expect(body).not.toMatch(/TODO|TBD|\[placeholder\]/i);
});
