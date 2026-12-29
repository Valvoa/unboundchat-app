// SPDX-License-Identifier: MIT
import { Database } from 'bun:sqlite';
import { random, unhex } from '../src/e2e/crypto';
import { MembershipManager } from '../src/e2e/membership';
import { PairingSessions } from '../src/e2e/pairing';
import { E2EStore } from '../src/e2e/store';
import type { Identity } from '../src/e2e/wire';

const f = await Bun.file(new URL('fixtures/protocol/e2e-v1.json', import.meta.url)).json();
const db = new Database(':memory:'), store = new E2EStore(db, random(32));
const binding = f.list.body.binding;
const self: Identity = { device: f.list.body.connector, signing: unhex(f.keys.connector_sign_seed), encryption: unhex(f.keys.connector_enc_seed) };
store.install(f.list, f.list.body.owner_key);
const manager = new MembershipManager(store, binding, self, new PairingSessions(store, binding, self));
const publicPlan = (p: ReturnType<MembershipManager['plan']>) => ({ plan_id: p.plan_id, clientActionId: p.clientActionId, next_epoch: p.next_epoch, previous: p.previous, remove: p.remove, added: p.added, proposals: p.proposals, candidate_hash: p.candidate_hash });
try {
  console.log(JSON.stringify({ ready: true }));
  for await (const line of console) {
    const r = JSON.parse(line);
    try {
      let result: unknown;
      if (r.operation === 'membership_prepare') {
        const plan = manager.prepare(f.list.body.devices[0].id, r.body);
        manager.stageConnector(plan.plan_id);
        result = publicPlan(manager.plan(plan.plan_id));
      } else if (r.operation === 'key_proposal') {
        manager.propose(f.list.body.devices[0].id, r.body.plan_id, r.body.proposal);
        result = publicPlan(manager.plan(r.body.plan_id));
      } else if (r.operation === 'membership_cancel') {
        result = publicPlan(manager.cancelPrepared(f.list.body.devices[0].id, r.body));
      } else if (r.operation === 'membership_commit') {
        result = { list: manager.commit(r.body.plan_id, r.body.list, f.list.body.devices[0].id) };
      } else throw Error('unsupported_operation');
      console.log(JSON.stringify({ id: r.id, result }));
    } catch (error) {
      // Only the fixture's protocol codes cross this private test pipe.
      console.log(JSON.stringify({ id: r.id, error: error instanceof Error ? error.message : 'invalid_shape' }));
    }
  }
} finally { store.destroy(); db.close(); }
