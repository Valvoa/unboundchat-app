// SPDX-License-Identifier: MIT
// Naming rule — latest stock release only:
// a case named `*.latest.ts` in connector/test/e2e/stock-approval-latest/ runs
// only in the nightly's latest-release job (relay/test/run-stock-hermes.sh
// --latest-release), never in the PR gate. The name has no `.test`/`.spec`, so
// neither the gate's `connector/test/**/*.test.ts` nor a bare `bun test` finds
// it; the nightly runs each one by its explicit path and must name it in
// `stock_latest_only_cases`. That job's completion evidence names every case by
// title, and zero executed is red.
//
// This guard runs in the PR gate. It reads files only and starts no case.
import { expect, test } from 'bun:test';
import { readdirSync, readFileSync } from 'node:fs';
import { resolve } from 'node:path';

const repo = resolve(import.meta.dir, '../../../..');
const folder = 'connector/test/e2e/stock-approval-latest';
const nightly = readFileSync(resolve(repo, 'relay/test/run-stock-hermes.sh'), 'utf8');

const listed = () => {
  const block = /^stock_latest_only_cases=\(\n([^)]*)\n\)$/m.exec(nightly);
  if (!block) throw Error('stock_latest_only_cases missing from relay/test/run-stock-hermes.sh');
  return block[1]!.split('\n').map(line => line.trim()).filter(Boolean);
};
const onDisk = () => readdirSync(resolve(repo, folder)).filter(name => name.endsWith('.latest.ts')).map(name => `${folder}/${name}`);

test('every latest-only case is named in the nightly latest-release job, and every named one exists', () => {
  expect(onDisk().length).toBeGreaterThan(0);
  expect([...listed()].sort()).toEqual(onDisk().sort());
});

test('the latest-release job runs that list and checks that each one ran', () => {
  expect(nightly).toContain('"${stock_latest_only_cases[@]/#/$repo_root/}"\n    stock_latest_only_evidence ');
  expect(nightly).toContain('--reporter=junit --reporter-outfile="$run_root/latest-connector.xml"');
});

test('the folder holds no other runnable file, so the rule cannot leak into the PR gate', () => {
  const runnable = /(\.test|_test_|\.spec|_spec_)/;
  const others = readdirSync(resolve(repo, folder))
    .filter(name => name !== 'latest-only.test.ts' && name !== 'README.md' && !name.endsWith('.latest.ts'));
  expect(others).toEqual([]);
  expect(onDisk().filter(path => runnable.test(path.slice(folder.length)))).toEqual([]);
});
