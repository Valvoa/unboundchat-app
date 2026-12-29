// SPDX-License-Identifier: MIT
import { E2ERuntime } from '../../connector/src/e2e/runtime';
const hints: unknown[] = [], logs: string[] = [];
let acknowledged = false;
const runtime = {
  store: { get: () => ({ binding: 'gw-test', root: 'root', namespace: 'clientMessageId', id: 'id' }) },
  core: { acknowledgeInbound: () => { acknowledged = true; }, log: (code: string) => logs.push(code) },
  entries: new Map([['gw-test', { transport: { services: { ledger: { beginDispatch: async () => false } }, transient: (_binding: string, hint: unknown) => hints.push(hint) } }]]),
};
const admitted = await E2ERuntime.prototype.dispatchSecure.call(runtime as unknown as E2ERuntime, 'gw-test', 'buffer', () => { throw Error('repeat_dispatched'); });
if (admitted || !acknowledged || !logs.includes('secure_dispatch_outcome_unknown') || hints.length !== 1) throw Error('dispatch_contract_failed');
console.log(JSON.stringify({ type: 'live', event: hints[0] }));
