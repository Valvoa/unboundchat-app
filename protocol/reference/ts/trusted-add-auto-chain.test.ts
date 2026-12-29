// SPDX-License-Identifier: MIT
import { expect, test } from 'bun:test';
import * as adapter from './trusted-add-auto-adapter';
import * as r7 from './trusted-add-auto';
import { C, cat, hex, unhex, sha, verify, publicKey, hpkeOpen, aesOpen } from './crypto';
import { domain, unpad, signList, type DeviceList } from './protocol';
import { trustedInvitation } from './trusted-add';

const v = await Bun.file(new URL('../../vectors/trusted-add-auto-v1-r7.json', import.meta.url)).json();
const contract = await Bun.file(new URL('../../extensions/trusted_add_auto_v1_r7_adapter.md', import.meta.url)).text();
const { device_nonce, ...hello } = v.hello;
const request = { ...hello, binding: v.request.body.binding,
  invitation_hash: await r7.hash(v.offer.body.invitation), request_id: 'f0'.repeat(16), after_epoch: 0 };
const bootstrap = (operation: string, body: any) => ({ kind: 'trusted_add_auto_v1', revision: 7, operation, body });
const vectors = await Bun.file(new URL('../../vectors/trusted-add-auto-v1-r7-adapter.json', import.meta.url)).json();
const page = await adapter.chainPage(v.offer, request, [v.predecessor]);
const clone = <T>(x: T): T => structuredClone(x);
const beforeHello = { ...vectors.context, transcript_hash: null };

test('round 4 regression: the closed Bootstrap table reaches the pre-hello chain over Pair', () => {
  expect(contract.includes('| `chain_request` | ChainRequest | B→C frozen Pair, before hello |')).toBe(true);
  expect(contract.includes('| `chain_result` | ChainResult | C→B frozen Pair, before hello |')).toBe(true);
  expect(contract.includes('only chain_request/chain_result/hello/challenge/accept/cancel consume it')).toBe(true);
  const table = contract.split('Bootstrap operation determines the **exact** body:')[1].split('No `comparison`')[0];
  const listed = [...table.matchAll(/^\| `([a-z_]+)` \|/gm)].map(match => match[1]).sort();
  expect(listed).toEqual(adapter.bootstrapOperations.toSorted());
});

test('round 4 regression: pre-hello chain request is a legal closed r7 Bootstrap', () => {
  expect(() => adapter.checkBootstrap(bootstrap('chain_request', request))).not.toThrow();
});

test('chain bodies close every nested schema, cursor and success/refusal variant', () => {
  for (const [operation, body] of [['chain_request', request], ['chain_result', page]] as const) {
    adapter.checkBootstrap(bootstrap(operation, body));
    for (const key of Object.keys(body)) {
      const missing = clone(body); delete missing[key];
      expect(() => adapter.checkBootstrap(bootstrap(operation, missing)), key).toThrow();
    }
    expect(() => adapter.checkBootstrap(bootstrap(operation, { ...body, extra: true }))).toThrow();
  }
  for (const error of ['unavailable', 'limit_exceeded', 'quota_exceeded', 'pair_expired']) {
    adapter.checkBootstrap(bootstrap('chain_result', { ...page, error, lists: [], more: false }));
    expect(() => adapter.checkBootstrap(bootstrap('chain_result', { ...page, error }))).toThrow();
    expect(() => adapter.checkBootstrap(bootstrap('chain_result', { ...page, error, lists: [], more: true }))).toThrow();
  }
  for (const after_epoch of [-0, -1, 1024, 1.5, Number.MAX_SAFE_INTEGER + 1]) {
    expect(() => adapter.checkBootstrap(bootstrap('chain_request', { ...request, after_epoch }))).toThrow();
  }
  const bodies: any = { chain_request: request, chain_result: page };
  for (const item of vectors.chain_transport.negatives) {
    const bad = clone(bodies[item.operation]); let target = bad;
    for (const key of item.path.slice(0, -1)) target = target[key];
    target[item.path.at(-1)] = clone(item.value);
    expect(() => adapter.checkBootstrap(bootstrap(item.operation, bad)), item.id).toThrow(item.error);
  }
});

test('saved selected B, live head and pre-hello phase authorize chain without member admission', async () => {
  await adapter.checkChainAdmission(vectors.route, beforeHello, v.offer, request, v.device, v.predecessor, v.now);
  for (const patch of [{ device: { ...v.device, enc_key: 'ab'.repeat(32) } }, { group_id: 'ab'.repeat(16) },
    { binding: 'gw-another' }, { pair_id: 'ab'.repeat(16) }, { offer_hash: 'ab'.repeat(32) },
    { invitation_hash: 'ab'.repeat(32) }]) {
    await expect(adapter.checkChainAdmission(vectors.route, beforeHello, v.offer, { ...request, ...patch },
      v.device, v.predecessor, v.now)).rejects.toThrow('scope_mismatch');
  }
  await expect(adapter.checkChainAdmission(vectors.route, beforeHello, v.offer, request,
    { ...v.device, sign_key: 'ab'.repeat(32) }, v.predecessor, v.now)).rejects.toThrow('scope_mismatch');
  await expect(adapter.checkChainAdmission(vectors.route, null, v.offer, request, v.device, v.predecessor, v.now)).rejects.toThrow('unavailable');
  await expect(adapter.checkChainAdmission(vectors.route, vectors.context, v.offer, request, v.device, v.predecessor, v.now)).rejects.toThrow('pair_used');
  await expect(adapter.checkChainAdmission(vectors.route, beforeHello, v.offer, request, v.device, v.predecessor, v.now, true)).rejects.toThrow('pair_used');
  await expect(adapter.checkChainAdmission(vectors.route, beforeHello, v.offer, request, v.device, v.successor, v.now)).rejects.toThrow('stale_epoch');
  await expect(adapter.checkChainAdmission(vectors.route, beforeHello, v.offer, request, v.device, v.predecessor, v.ticket.expires)).rejects.toThrow('pair_expired');
});

test('real Pair ciphertext carries only chain retrieval, using saved B and pinned C signatures/keys', async () => {
  const f = vectors.chain_transport;
  for (const [item, operation, sender, recipient, seed] of [
    [f.request, 'chain_request', v.device, v.predecessor.body.connector, f.connector_decrypt_seed],
    [f.result, 'chain_result', v.predecessor.body.connector, v.device, f.joiner_decrypt_seed],
  ] as const) {
    expect(hex(C(item.value))).toBe(item.canonical); expect(await r7.hash(item.value)).toBe(item.hash);
    const frame = item.value, { signature, ...unsigned } = frame.envelope, h = unsigned.header;
    adapter.checkBootstrapEnvelope(frame.envelope);
    expect(frame.pair_id).toBe(request.pair_id); expect(h.sender).toBe(sender.id);
    expect(h.recipients).toEqual([{ id: recipient.id, key_id: recipient.key_id }]);
    expect(await verify(unhex(sender.sign_key), cat(domain('envelope'), C(unsigned)), unhex(signature))).toBe(true);
    expect(await verify(unhex(v.predecessor.body.devices[0].sign_key), cat(domain('envelope'), C(unsigned)), unhex(signature))).toBe(false);
    const wrap = unsigned.wraps[0];
    const key = await hpkeOpen(unhex(seed), unhex(wrap.enc), cat(domain('wrap'), await sha(C(h))),
      C({ header: h, recipient: recipient.id }), unhex(wrap.ct));
    const opened = unpad(await aesOpen(key, unhex(h.nonce), C(h), unhex(unsigned.ciphertext)));
    adapter.checkBootstrap(opened); expect(opened).toEqual(bootstrap(operation, operation === 'chain_request' ? request : page));
    if (operation === 'chain_request') expect(opened.body.request_id).toBe(h.id);
    else expect(opened.body.request_id).toBe(f.request.value.envelope.header.id);
    expect(C(frame).length).toBeLessThanOrEqual(adapter.chainPairSize(operation, opened.body));
    expect(Object.hasOwn(opened.body, 'device_nonce')).toBe(false);
    // A changed header cannot borrow either the signature or the HPKE/AAD.
    const wrong = { ...h, binding: 'gw-another' };
    await expect(hpkeOpen(unhex(seed), unhex(wrap.enc), cat(domain('wrap'), await sha(C(wrong))),
      C({ header: wrong, recipient: recipient.id }), unhex(wrap.ct))).rejects.toThrow();
  }
  expect(hex(C(f.refusal.value))).toBe(f.refusal.canonical);
  adapter.checkBootstrap(f.refusal.value);
});

test('multi-page chain reaches the full r7 pre-hello gate; partial chain never does', async () => {
  const fixture = vectors.chain_pagination, { offer, chain } = fixture;
  const ticketRequest = v.ticket_request;
  let prefix: DeviceList[] = [];
  expect(fixture.expected_pages.length).toBeGreaterThan(1);
  const pages = [];
  for (const expected of fixture.expected_pages) {
    const req = { ...fixture.request, request_id: expected.request_id, after_epoch: prefix.length };
    const result = await adapter.chainPage(offer, req, chain); pages.push(result);
    expect({ request_id: result.request_id, after_epoch: result.after_epoch, epochs: result.lists.map((l: any) => l.body.epoch), more: result.more }).toEqual(expected);
    expect(C(result).length).toBeLessThanOrEqual(49152); expect(result.lists.length).toBeLessThanOrEqual(32);
    if (prefix.length) await expect(r7.verifyTicketResult(fixture.ticket_result, v.ticket, ticketRequest,
      prefix, v.now)).rejects.toThrow('list_rollback');
    prefix = await adapter.verifyChainPage(offer, req, result, prefix);
    // Lost response/reconnect replays the deterministic page unchanged.
    expect(await adapter.chainPage(offer, clone(req), clone(chain))).toEqual(result);
  }
  adapter.checkChainBudget(pages);
  expect(prefix).toEqual(chain);
  await r7.verifyTicketResult(fixture.ticket_result, v.ticket, ticketRequest, prefix, v.now);
});

test('no partial append on wrong cursor/scope, missing/reordered lists, false more or bad signatures', async () => {
  const f = vectors.chain_pagination;
  const first = await adapter.chainPage(f.offer, f.request, f.chain);
  const prefix = await adapter.verifyChainPage(f.offer, f.request, first, []);
  const req = { ...f.request, after_epoch: prefix.length };
  const next = await adapter.chainPage(f.offer, req, f.chain);
  const before = hex(C(prefix));
  const variants = [
    { ...next, after_epoch: 0 }, { ...next, request_id: 'ab'.repeat(16) }, { ...next, invitation_hash: 'ab'.repeat(32) },
    { ...next, group_id: 'ab'.repeat(16) }, { ...next, offer_hash: 'ab'.repeat(32) },
    { ...next, pair_id: 'ab'.repeat(16) }, { ...next, more: true },
    { ...next, lists: [] }, { ...next, lists: next.lists.slice(1) },
  ];
  const tampered = clone(next); tampered.lists[0].signature = '00'.repeat(64); variants.push(tampered);
  for (const bad of variants) await expect(adapter.verifyChainPage(f.offer, req, bad, prefix)).rejects.toThrow();
  await expect(adapter.verifyChainPage(f.offer, f.request, { ...first, lists: first.lists.toReversed() }, [])).rejects.toThrow();
  expect(hex(C(prefix))).toBe(before);
  await expect(adapter.verifyChainPage(v.offer, request, { ...page, more: true }, [])).rejects.toThrow('list_rollback');
  await expect(adapter.chainPage(v.offer, { ...request, after_epoch: 1 }, [v.predecessor])).rejects.toThrow('list_rollback');
  await expect(adapter.chainPage(f.offer, f.request, f.chain.slice(1))).rejects.toThrow('list_rollback');
  const alternate = await signList({ ...v.predecessor.body, binding: 'gw-alternate' }, 'owner', unhex(v.seeds.owner));
  await expect(adapter.verifyChainPage(v.offer, request, { ...page, lists: [alternate] }, [])).rejects.toThrow('scope_mismatch');
  const wrongHead = await signList({ ...v.predecessor.body, devices: v.predecessor.body.devices.slice(1) }, 'owner', unhex(v.seeds.owner));
  await expect(adapter.verifyChainPage(v.offer, request, { ...page, lists: [wrongHead] }, [])).rejects.toThrow('list_rollback');
});

test('valid owner signature cannot bypass required survivor rotation', async () => {
  const f = vectors.chain_pagination;
  const badSecond = await signList({ ...f.chain[1].body, connector: f.chain[0].body.connector }, 'owner', unhex(v.seeds.owner));
  const bad = { ...await adapter.chainPage(f.offer, f.request, f.chain), lists: [f.chain[0], badSecond], more: true };
  await expect(adapter.verifyChainPage(f.offer, f.request, bad, [])).rejects.toThrow('rotation_required');
});

test('largest fitting page stops at the body byte ceiling before the 32-list count', async () => {
  const devices = [...v.predecessor.body.devices];
  for (let i = devices.length; i < 32; i++) {
    const seed = await sha(C({ fixture: 'wide_chain_signing', index: i }));
    devices.push({ ...v.device, id: (100 + i).toString(16).padStart(32, '0'), admin: false,
      sign_key: hex(await publicKey('Ed25519', seed)) });
  }
  devices.sort((a, b) => a.id < b.id ? -1 : 1);
  const chain: DeviceList[] = [];
  for (let epoch = 1; epoch <= 7; epoch++) {
    const rotated = await Promise.all([v.predecessor.body.connector, ...devices].map(async (d, i) => ({ ...d,
      key_id: (1000 + epoch * 33 + i).toString(16).padStart(32, '0'),
      enc_key: hex(await publicKey('X25519', await sha(C({ fixture: 'wide_chain_encryption', epoch, endpoint: d.id })))) })));
    chain.push(await signList({ ...v.predecessor.body, epoch, previous: epoch === 1 ? '00'.repeat(32) : await r7.hash(chain.at(-1)),
      connector: rotated[0], devices: rotated.slice(1) }, 'owner', unhex(v.seeds.owner)));
  }
  const head = chain.at(-1)!;
  const qr = { ...v.offer.body.invitation.body.qr, connector_key_id: head.body.connector.key_id, connector_enc: head.body.connector.enc_key };
  const invitation = await trustedInvitation(qr, head, false, { device: head.body.connector, signing: unhex(v.seeds.connector) });
  const ownerRequest = await r7.signMessage('offer-request', { ...v.request.body, predecessor_epoch: head.body.epoch,
    predecessor_hash: await r7.hash(head) }, unhex(v.seeds.owner));
  const { commitment: oldCommitment, ...base } = v.offer.body;
  const offerBase = { ...base, invitation, request_hash: await r7.hash(ownerRequest) };
  const offer = await r7.signMessage('offer', { ...offerBase,
    commitment: await r7.commitment(offerBase, v.connector_nonce) }, unhex(v.seeds.connector));
  const req = { ...request, offer_hash: await r7.hash(offer), invitation_hash: await r7.hash(invitation) };
  const result = await adapter.chainPage(offer, req, chain);
  expect(result.lists.length).toBeGreaterThan(0); expect(result.lists.length).toBeLessThan(7);
  expect(result.more).toBe(true); expect(C(result).length).toBeLessThanOrEqual(49152);
  const withNext = { ...result, lists: chain.slice(0, result.lists.length + 1), more: result.lists.length + 1 < chain.length };
  expect(C(withNext).length).toBeGreaterThan(49152);
  const prefix = await adapter.verifyChainPage(offer, req, result, []);
  const nextReq = { ...req, request_id: 'a1'.repeat(16), after_epoch: prefix.length };
  const next = await adapter.chainPage(offer, nextReq, chain);
  expect(await adapter.verifyChainPage(offer, nextReq, next, prefix)).toEqual(chain);
  adapter.checkChainBudget([result, next]);
});

test('six exchanges and conservative packet/byte reserve cannot consume the handshake budget', () => {
  adapter.checkChainBudget([page]);
  const bytes = 10000 + adapter.chainPairSize('chain_result', page);
  adapter.checkChainBudget([page], 10, 1048576 - 600000 - bytes);
  expect(() => adapter.checkChainBudget([page], 11, 0)).toThrow('limit_exceeded');
  expect(() => adapter.checkChainBudget([page], 0, 1048576 - 600000 - bytes + 1)).toThrow('limit_exceeded');
  expect(() => adapter.checkChainBudget(Array(7).fill(page))).toThrow();
  const f = vectors.chain_pagination;
  const big = clone({ ...page, lists: f.chain.slice(0, 32), more: true });
  big.lists[0].body.devices = Array.from({ length: 32 }, (_, i) => ({ ...v.device, id: (500 + i).toString(16).padStart(32, '0') }));
  expect(() => adapter.checkBootstrap(bootstrap('chain_result', big))).toThrow('limit_exceeded');
});

test('durable cursor journal restores exact replay; refusals never advance or authorize hello', () => {
  const policy = new adapter.ChainCursorPolicy(1);
  const refusal = vectors.chain_transport.refusal.value.body;
  expect(() => policy.requireHello()).toThrow('list_rollback');
  const req = (id: string) => ({ ...request, request_id: id });
  const reply = (body: any, id: string) => ({ ...body, request_id: id });
  const firstId = '10'.repeat(16), secondId = '11'.repeat(16);
  policy.record(firstId, req(firstId), reply(refusal, firstId));
  expect(policy.servedThrough).toBe(0);
  const restarted = new adapter.ChainCursorPolicy(1, policy.snapshot());
  expect(restarted.record(firstId, req(firstId), reply(refusal, firstId))).toEqual(reply(refusal, firstId));
  expect(restarted.snapshot()).toHaveLength(1);
  expect(() => restarted.record(firstId, req(firstId), reply(page, firstId))).toThrow('idempotency_conflict');
  expect(() => restarted.record(firstId, { ...req(firstId), device: { ...request.device, enc_key: 'ab'.repeat(32) } }, reply(refusal, firstId))).toThrow('idempotency_conflict');
  // Old refusal cannot answer a fresh request at the same unadvanced cursor.
  expect(() => restarted.record(secondId, req(secondId), reply(refusal, firstId))).toThrow('scope_mismatch');
  restarted.record(secondId, req(secondId), reply(page, secondId)); restarted.requireHello();
  expect(restarted.record(secondId, req(secondId), reply(page, secondId))).toEqual(reply(page, secondId));
  const thirdId = '12'.repeat(16);
  expect(() => restarted.record(thirdId, req(thirdId), reply(page, thirdId))).toThrow('list_rollback');
  const saturated = new adapter.ChainCursorPolicy(1);
  for (let i = 0; i < 6; i++) {
    const id = i.toString(16).padStart(32, '0');
    saturated.record(id, req(id), reply(refusal, id));
  }
  const id = 'ff'.repeat(16);
  expect(() => saturated.record(id, req(id), reply(page, id))).toThrow('limit_exceeded');
  expect(saturated.servedThrough).toBe(0);
});

test('chain refusals are fixed retrieval errors and cannot provide a page or completion', async () => {
  for (const error of ['unavailable', 'limit_exceeded', 'quota_exceeded', 'pair_expired']) {
    await expect(adapter.verifyChainPage(v.offer, request, { ...page, error, lists: [], more: false }, [])).rejects.toThrow(error);
  }
  expect(Object.hasOwn(request, 'device_nonce')).toBe(false);
  expect(Object.hasOwn(page, 'device_nonce')).toBe(false);
  expect(contract.includes('Diagnostics are add_auto.chain.*')).toBe(true);
  expect(contract.includes('Every refusal/timeout/local-store failure leaves nonce/content blocked')).toBe(true);
  expect(contract.includes('Each table row requires an event assertion')).toBe(true);
});
