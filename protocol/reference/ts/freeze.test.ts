// SPDX-License-Identifier: MIT
import { expect, test } from 'bun:test';
import { readdir } from 'node:fs/promises';
import { createHash } from 'node:crypto';
import { extensionPins, unfrozenExtensions } from './freeze-inventory';

const root = new URL('../../../', import.meta.url);
const directories = ['protocol/vectors/', 'test/fixtures/protocol/', 'test/fixtures/hermes_e2e_hardening/'];
const wire = ['protocol/extensions/trusted_add_auto_v1_r7_adapter.md', 'protocol/extensions/trusted_add_auto_v1_r7.md', 'protocol/extensions/trusted_add_code_v1.md', 'protocol/extensions/manual_pairing_v1.md', 'protocol/extensions/agent_credentials_v1.md', 'protocol/extensions/history_import_v1.md', 'protocol/spec.md', 'protocol/app-v3-contract.md', 'protocol/extensions/trusted_add_v1.md', 'protocol/extensions/desktop_stream_v1.md', 'protocol/extensions/boot_pairing_v1.md'];
wire.push('protocol/extensions/membership_removal_v1.md');

test('extension freeze inventory: every file is pinned or explicitly unfrozen', async () => {
  const pinned = [...wire.filter(path => path.startsWith('protocol/extensions/')), ...Object.keys(extensionPins)];
  const unfrozen = Object.keys(unfrozenExtensions);
  const classified = [...pinned, ...unfrozen];
  expect(new Set(classified).size, 'each extension must have exactly one classification').toBe(classified.length);
  for (const [path, reason] of Object.entries(unfrozenExtensions)) {
    expect(reason.trim().length, `${path}: explain why this extension is unfrozen/draft`).toBeGreaterThan(0);
  }
  const files: string[] = [];
  for (const file of await readdir(new URL('protocol/extensions/', root), { recursive: true, withFileTypes: true })) {
    if (file.isFile()) {
      const path = new URL(file.name, new URL(`${file.parentPath}/`, 'file:///'));
      files.push(path.pathname.slice(root.pathname.length));
    }
  }
  const unclassified = files.filter(path => !classified.includes(path));
  expect(unclassified, 'Unclassified extensions: add a reviewed SHA-256 pin in freeze-inventory.ts, or explicitly list each as unfrozen/draft with a reason').toEqual([]);
  expect(classified.sort(), 'Remove stale inventory entries only after reviewing extension removal').toEqual(files.sort());
});

test('extension freeze: independently captured baseline digests match', async () => {
  for (const [path, pin] of Object.entries(extensionPins)) {
    expect(wire, `${path}: keep existing CHANGELOG pins authoritative`).not.toContain(path);
    const bytes = await Bun.file(new URL(path, root)).arrayBuffer();
    const digest = createHash('sha256').update(new Uint8Array(bytes)).digest('hex');
    expect(digest, `${path}: frozen bytes changed; require a reviewed protocol amendment and baseline update`).toBe(pin);
  }
});

test('wire/vector freeze: every current file digest has an explicit CHANGELOG entry', async () => {
  const changelog = await Bun.file(new URL('protocol/CHANGELOG.md', root)).text();
  const entries = [...changelog.matchAll(/^\| `([^`]+)` \| `([a-f0-9]{64})` \|$/gm)];
  const pins = new Map(entries.map(m => [m[1], m[2]]));
  const files = [...wire];
  for (const dir of directories) {
    for (const file of await readdir(new URL(dir, root), { recursive: true, withFileTypes: true })) {
      if (file.isFile()) {
        const path = new URL(file.name, new URL(`${file.parentPath}/`, 'file:///'));
        files.push(path.pathname.slice(root.pathname.length));
      }
    }
  }
  expect([...pins.keys()].sort()).toEqual([...files].sort());
  for (const path of files) {
    const bytes = await Bun.file(new URL(path, root)).arrayBuffer();
    const digest = createHash('sha256').update(new Uint8Array(bytes)).digest('hex');
    expect(digest, `${path}: add a reviewed CHANGELOG entry for changed bytes`).toBe(pins.get(path)!);
  }
});

test('case manifest covers the design rows with unique IDs, owners and explicit verdicts', async () => {
  const m = await Bun.file(new URL('test/fixtures/hermes_e2e_hardening/cases.json', root)).json();
  const v = await Bun.file(new URL('test/fixtures/hermes_e2e_hardening/vectors.json', root)).json();
  const ids = m.cases.map((c: any) => c.id);
  expect(new Set(ids).size).toBe(ids.length);
  const faults = ['F_vm_crash', 'F_connector_kill', 'F_connector_update', 'F_app_offline', 'F_android_doze', 'F_reboot_locked', 'F_disk_full', 'F_clock_skew', 'F_relay_restart'];
  for (const id of [...Array.from({ length: 13 }, (_, i) => `M${String(i + 1).padStart(2, '0')}`), ...faults, ...v.maliciousMailbox.map((c: any) => c.id), ...v.inputs.map((c: any) => c.id)]) expect(ids).toContain(id);
  for (const c of m.cases) {
    expect(['connector', 'mailbox', 'app', 'harness']).toContain(c.owner);
    expect(c.expectedOutcome.length).toBeGreaterThan(15);
    expect(c.errorCode === null || /^[a-z][a-z0-9_]{0,63}$/.test(c.errorCode)).toBe(true);
  }
});
