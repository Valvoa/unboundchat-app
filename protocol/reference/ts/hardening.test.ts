// SPDX-License-Identifier: MIT
import { expect, test } from 'bun:test';
import { C, hex, unhex, sha, sign, cat } from './crypto';
import { buildEnvelope, domain, openEnvelope, ReplayChecker } from './protocol';
import { PromptStore } from './review';

const root = new URL('../../../', import.meta.url);
const fixture = await Bun.file(new URL('protocol/vectors/e2e-v1.json', root)).json();
const vectors = await Bun.file(new URL('test/fixtures/hermes_e2e_hardening/vectors.json', root)).json();
const manifest = await Bun.file(new URL('test/fixtures/hermes_e2e_hardening/cases.json', root)).json();
const contract = (id: string) => manifest.cases.find((c: any) => c.id === id);
const digest = async (value: unknown) => hex(await sha(C(value)));

// This composes the reference primitives; production durability is checked in Dart.
for (const direction of ['connector_to_app', 'app_to_connector']) {
  for (const vector of vectors.maliciousMailbox.filter((v: any) => v.operation !== 'stale_version')) {
    if (vector.operation === 'revoked_device' && direction !== 'app_to_connector') continue;
    test(`${vector.id} ${direction}: exact verdict and unchanged state`, async () => {
      let list = structuredClone(fixture.list);
      const fromConnector = direction === 'connector_to_app';
      const recipient = fromConnector ? list.body.devices[0].id : list.body.connector.id;
      const seed = fromConnector ? fixture.keys.devices[0].enc_seed : fixture.keys.connector_enc_seed;
      const signing = fromConnector ? fixture.keys.connector_sign_seed : fixture.keys.devices[0].sign_seed;
      const template = fixture.envelopes[fromConnector ? 1 : 0].envelope.header;
      const payload = { kind: 'hardening_canary', text: vectors.privacyCanaries[0], filename: vectors.privacyCanaries[1] };
      const envelopes = [];
      for (let seq = 1; seq <= 3; seq++) {
        envelopes.push(await buildEnvelope({ ...template, seq, id: seq.toString(16).padStart(32, '0') }, payload, list, unhex(signing), {
          key: new Uint8Array(32).fill(seq + 20),
          ephemeral: template.recipients.map((_: any, i: number) => new Uint8Array(32).fill(seq + i + 40)),
        }));
      }
      let state = new ReplayChecker(list.body.epoch);
      const received: string[] = [];
      async function receive(e: any) {
        const opened = await openEnvelope(e, recipient, unhex(seed), list);
        const h = e.header;
        const result = state.accept(h.epoch, h.seq, h.id, await digest(e));
        if (result === 'new') received.push(await digest(opened));
        return result;
      }
      const snapshot = () => ({ list, through: state.through, lastId: state.lastId, lastHash: state.lastHash, ids: [...state.ids], received });
      await receive(envelopes[0]);
      // Reload every replay receipt, not just the cursor.
      state = new ReplayChecker(state.epoch, state.through, state.lastId, state.lastHash, new Map(JSON.parse(JSON.stringify([...state.ids]))));
      let attack = structuredClone(envelopes[1]);
      switch (vector.operation) {
        case 'replay': await receive(envelopes[1]); attack = envelopes[0]; break;
        case 'duplicate': attack = envelopes[0]; break;
        case 'changed_bytes': {
          attack = structuredClone(envelopes[0]);
          attack.header.time++;
          attack = await buildEnvelope(attack.header, payload, list, unhex(signing));
          break;
        }
        case 'reorder': attack = envelopes[2]; break;
        case 'drop': break; // No call at all: a silent mailbox has no authority.
        case 'wrong_recipient': attack.header.recipients[0].key_id = 'ff'.repeat(16); break;
        case 'swapped_sender_key': {
          const { signature, ...unsigned } = attack;
          attack.signature = hex(await sign(unhex(fixture.keys.owner_seed), cat(domain('envelope'), C(unsigned))));
          break;
        }
        case 'revoked_device':
          list = structuredClone(fixture.revocation);
          attack.header.epoch = list.body.epoch;
          attack.header.sender = fixture.list.body.devices[1].id;
          attack.header.recipients = [{ id: list.body.connector.id, key_id: list.body.connector.key_id }];
          break;
        case 'old_epoch': list = structuredClone(fixture.revocation); break;
        case 'legacy': attack.header.mode = 'legacy'; break;
        case 'plaintext': attack = payload; break;
        case 'truncated': attack.ciphertext = attack.ciphertext.slice(0, -2); break;
        case 'oversized': attack.ciphertext = '00'.repeat(300001); break;
        case 'signed_metadata': attack.header.time++; break;
        case 'binding': attack.header.binding = 'gw-foreign'; break;
        default: throw Error('unhandled_case');
      }
      const before = await digest(snapshot());
      const expected = contract(vector.id);
      expect(expected).toBeDefined();
      if (expected.errorCode) await expect(receive(attack)).rejects.toThrow(new Error(expected.errorCode));
      else if (vector.operation === 'duplicate') expect(await receive(attack)).toBe('duplicate');
      expect(await digest(snapshot())).toBe(before);
      for (const e of envelopes) for (const canary of vectors.privacyCanaries) expect(JSON.stringify(e)).not.toContain(canary);
      if (['reorder', 'drop'].includes(vector.operation)) {
        expect(await receive(envelopes[1])).toBe('new');
        expect(await receive(envelopes[2])).toBe('new');
        expect(state.through).toBe(3);
        expect(received).toEqual(Array(3).fill(await digest(payload)));
        expect(await receive(envelopes[2])).toBe('duplicate');
        expect(received).toHaveLength(3);
      }
    });
  }
}

test('M07.stale_version: old rendered version rejects without changing prompt state', () => {
  const input = fixture.review.find((v: any) => v.name === 'unchanged approval').input;
  let prompts = new PromptStore();
  prompts.publish(input.review, input.version);
  prompts.publish({ ...input.review, body: 'changed reviewed action' }, 'ee'.repeat(32));
  prompts = PromptStore.load(JSON.parse(JSON.stringify(prompts.save())));
  const before = prompts.save();
  expect(() => prompts.accept(input.answer)).toThrow(new Error(contract('M07.stale_version').errorCode));
  expect(prompts.save()).toEqual(before);
  expect(prompts.accept({ ...input.answer, promptVersion: 'ee'.repeat(32) })).toBe('accepted');
});

test('I01.delete_unconfirmed / I02.rename_empty: reconciled input rules stay in both contracts', async () => {
  const copied = await Bun.file(new URL('protocol/app-v3-contract.md', root)).text();
  const current = await Bun.file(new URL('docs/hermes/app-protocol-v3.md', root)).text();
  const start = current.indexOf('The app creates a new Hermes conversation');
  const end = current.indexOf('| Error body code', start);
  expect(start).toBeGreaterThan(0);
  expect(copied).toContain(current.slice(start, end));
  expect(copied).toContain('promptVersion');
  expect(copied).toContain('## Phase 2 E2E amendment rules');
  expect(vectors.inputs.map((v: any) => v.id)).toEqual(['I01.delete_unconfirmed', 'I02.rename_empty']);
  expect(copied).toContain(`rejected('${contract('I01.delete_unconfirmed').errorCode}')`);
  expect(copied).toContain('Renaming requires a non-empty title');
});
