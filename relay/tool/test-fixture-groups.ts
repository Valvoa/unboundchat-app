// SPDX-License-Identifier: MIT
import { strict as assert } from 'node:assert';
import { mkdtempSync, mkdirSync, writeFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { createHash } from 'node:crypto';
import { checkGroups, registrations } from './check-fixture-groups';
const root = mkdtempSync(join(tmpdir(), 'relay-group-contract-'));
try {
  mkdirSync(join(root, 'test'));
  const a = 'describe("fixture", () => { it("a", () => expect(1).toBe(1)); });';
  const b = 'describe("fixture", () => { it.each([1, 2])("b %s", () => {}); });';
  const manifest = [{suite: 'synthetic', selectors: ['test/a.test.ts', 'test/b.test.ts'], registrations: [...registrations(a), ...registrations(b)]}];
  const save = () => writeFileSync(join(root, 'test/fixture-groups.json'), JSON.stringify(manifest));
  writeFileSync(join(root, 'test/a.test.ts'), a);
  writeFileSync(join(root, 'test/b.test.ts'), b);
  save();
  checkGroups(root);
  writeFileSync(join(root, 'test/b.test.ts'), b.replace('it.each([1, 2])', 'it.each([1])'));
  assert.throws(() => checkGroups(root), /union_mismatch/);
  writeFileSync(join(root, 'test/b.test.ts'), a);
  assert.throws(() => checkGroups(root), /union_mismatch/);
  writeFileSync(join(root, 'test/b.test.ts'), '');
  assert.throws(() => checkGroups(root), /empty_fixture_selector/);
  manifest[0]!.selectors.pop(); save();
  assert.throws(() => checkGroups(root), /union_mismatch/);
  manifest[0]!.selectors.push('test/a.test.ts'); save();
  assert.throws(() => checkGroups(root), /duplicate_fixture_selector/);
  console.log('fixture_group_contract_ok: altered parameter matrix, duplicate/missing registrations, empty/duplicate selectors refused');

  const source = 'export function retentionInvariantWalk() { it.each([1,2])("keeps the oracle %s", () => {}); }';
  writeFileSync(join(root, 'test/walk.ts'), source);
  const parts = ['premigration', 'active', 'prompt', 'global', 'bytes'];
  const selectors = parts.map(part => `test/walk-${part}.test.ts`);
  const wrapper = (part: string) => `import { retentionInvariantWalk } from "./retention-invariant-walk";\nretentionInvariantWalk(undefined, true, undefined, "${part}");`;
  const invariant = { suite: 'invariants', selectors, source: 'test/walk.ts',
    sourceSha256: createHash('sha256').update(source).digest('hex'),
    registrations: registrations(source), parts };
  const saveInvariant = () => writeFileSync(join(root, 'test/fixture-groups.json'), JSON.stringify([invariant]));
  for (const [index, part] of parts.entries()) writeFileSync(join(root, selectors[index]!), wrapper(part));
  saveInvariant(); checkGroups(root);
  writeFileSync(join(root, selectors[1]!), wrapper('premigration'));
  assert.throws(() => checkGroups(root), /union_mismatch/);
  writeFileSync(join(root, selectors[1]!), wrapper('active').replace('undefined, true', '3, true'));
  assert.throws(() => checkGroups(root), /invalid_invariant_fixture_selector/);
  writeFileSync(join(root, selectors[1]!), wrapper('active'));
  writeFileSync(join(root, 'test/walk.ts'), source.replace('[1,2]', '[1]'));
  assert.throws(() => checkGroups(root), /union_mismatch/);
  writeFileSync(join(root, 'test/walk.ts'), source);
  invariant.selectors = selectors.slice(1); saveInvariant();
  assert.throws(() => checkGroups(root), /union_mismatch/);
  console.log('invariant_group_contract_ok: duplicate/missing parts, weakened seed budget and changed oracle refused');
} finally {
  rmSync(root, {recursive: true});
}

// Synthetic rejection cases cannot detect a stale pin in a shipped group.
checkGroups(join(dirname(fileURLToPath(import.meta.url)), '..'));
console.log('repository_fixture_groups_ok');
