// SPDX-License-Identifier: MIT
import { expect, test } from 'bun:test';
import { C, hex, unhex } from '../../src/e2e/crypto';
import { openBootstrap } from '../../src/e2e/wire';
import * as adapter from '../../src/e2e/trusted-add-auto-adapter-wire';
import * as r7 from '../../src/e2e/trusted-add-auto-wire';
import * as r6 from '../../src/e2e/trusted-add-code-wire';
const v = await Bun.file(new URL('../../../protocol/vectors/trusted-add-auto-v1-r7-adapter.json', import.meta.url)).json();
const base = await Bun.file(new URL('../../../protocol/vectors/trusted-add-auto-v1-r7.json', import.meta.url)).json();

test('round 6 inventory: every decoder rejects unknown names and prefix/suffix lookalikes', () => {
  for (const item of v.frames) for (const type of [`x${item.value.type}`, `${item.value.type}_x`])
    expect(() => adapter.checkFrame({ ...item.value, type })).toThrow('unknown_operation');
  for (const item of v.bootstraps) for (const operation of [`x${item.value.operation}`, `${item.value.operation}_x`])
    expect(() => adapter.checkBootstrap({ ...item.value, operation })).toThrow('unknown_operation');
  for (const item of v.apps) for (const operation of [`x${item.value.operation}`, `${item.value.operation}_x`])
    expect(() => adapter.checkAppBody(operation, item.value.body)).toThrow('unknown_operation');
  expect([...adapter.legacyRecoveryTypes].sort()).toEqual(['add_code_status_register', 'add_code_plan_register', 'add_code_ticket_result', 'add_code_read_poll', 'add_code_read_result', 'add_code_notice'].sort());
  for (const pair of v.recovery.legacy_pairs) {
    adapter.checkLegacyReply(pair.request, pair.reply);
    for (const type of [`x${pair.request.frame.type}`, `${pair.request.frame.type}_x`])
      expect(() => adapter.checkFrame({ ...pair.request, frame: { ...pair.request.frame, type } })).toThrow('unknown_operation');
    const changed = structuredClone(pair.reply); changed.group_id = 'ff'.repeat(16);
    expect(() => adapter.checkLegacyReply(pair.request, changed)).toThrow();
  }
});

test('33-epoch shared archive partitions at exact scope/cursor/size bounds', () => {
  const x = v.chain_pagination;
  let prefix: any[] = [], req = x.request;
  const pages: any[] = [];
  for (const expected of x.expected_pages) {
    req = { ...req, request_id: expected.request_id, after_epoch: expected.after_epoch };
    const page = adapter.chainPage(x.offer, req, x.chain); pages.push(page);
    expect(page.lists.map((list: any) => list.body.epoch)).toEqual(expected.epochs);
    expect(page.more).toBe(expected.more);
    prefix = adapter.verifyChainPage(x.offer, req, page, prefix);
  }
  expect(prefix).toEqual(x.chain); adapter.checkChainBudget(pages);
  expect(() => adapter.checkChainBudget(pages, 10)).toThrow('limit_exceeded');
  const bad = structuredClone(pages[0]); bad.lists[0].signature = '00'.repeat(64);
  expect(() => adapter.verifyChainPage(x.offer, { ...x.request, request_id: pages[0].request_id }, bad, [])).toThrow();
});

test('genuinely sealed chain Pair fixtures decrypt to exact closed pages/refusals and canonical bytes', () => {
  const x = v.chain_transport;
  for (const [kind, item] of Object.entries(x) as [string, any][]) {
    if (!['request', 'result', 'refusal'].includes(kind)) continue;
    expect(hex(C(item.value))).toBe(item.canonical); expect(r6.codeHash(item.value)).toBe(item.hash);
    if (!item.value.envelope) { adapter.checkBootstrap(item.value); continue; }
    const envelope = item.value.envelope, isRequest = kind === 'request';
    const self = { device: isRequest ? base.predecessor.body.connector : base.device,
      signing: new Uint8Array(32), encryption: unhex(isRequest ? x.connector_decrypt_seed : x.joiner_decrypt_seed) };
    const body = openBootstrap(envelope, base.predecessor.body.binding, self, isRequest ? base.device : base.predecessor.body.connector);
    adapter.checkBootstrap(body);
    if (isRequest) expect(body.body.request_id).toBe(envelope.header.id);
    else expect(body.body.request_id).toBe(v.bootstraps.find((b: any) => b.value.operation === 'chain_request').value.body.request_id);
  }
});

test('coherent grouped-r6 lifecycle reproduces every canonical wrapper byte and frozen signature', () => {
  const x = v.grouped_r6_lifecycle;
  for (const step of x.steps) {
    for (const item of [step.request, step.reply]) {
      expect(hex(C(item.value))).toBe(item.canonical); expect(r6.codeHash(item.value)).toBe(item.hash);
      adapter.checkFrame(item.value);
    }
    if (step.request.value.type === 'add_auto_legacy_recover') adapter.checkLegacyReply(step.request.value, step.reply.value);
  }
  r6.verifyCodeMessage('joiner-comparison', x.comparison, x.context.joiner.sign_key);
  r6.verifyCodeMessage('approve', x.approval, x.successor.body.owner_key);
  r6.verifyCodeMessage('commit-receipt', x.receipt, x.successor.body.connector.sign_key);
  expect(x.receipt.body.list_hash).toBe(r6.codeHash(x.successor));
});
