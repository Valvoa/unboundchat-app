// SPDX-License-Identifier: MIT
// Subprocess fixture: abrupt exit while SQLite owns a write transaction. Never
// print the fixture's synthetic private state or exception material.
import { Database } from "bun:sqlite";
import { E2EStore } from "../../src/e2e/store";
import { loadIdentity, PairingSessions } from "../../src/e2e/pairing";
import { MembershipManager } from "../../src/e2e/membership";
import { unhex } from "../../src/e2e/crypto";
const input = await Bun.file(process.argv[2]!).json();
const db = new Database(input.path), store = new E2EStore(db, unhex(input.key));
const self = loadIdentity(store, input.binding);
const sessions = new PairingSessions(store, input.binding, self, () => input.now, () => {}, { id: input.clock, now: () => input.mono });
const manager = new MembershipManager(store, input.binding, self, sessions);
const put = store.put.bind(store);
store.put = (binding, kind, id, value) => {
  put(binding, kind, id, value);
  if (kind === input.fault) process.exit(91);
};
switch (input.operation) {
  case "offer": sessions.code.offer(input.sender, input.request, "wss://mail.test/e2e/v1"); break;
  case "ticket": sessions.code.redeem(input.packet); break;
  case "pair": sessions.receive(input.pair_id, input.packet); break;
  case "approve": sessions.code.approve(input.sender, input.request); break;
  case "prepare": manager.prepare(input.sender, input.request); break;
  case "stage": manager.stageConnector(input.plan_id); break;
  case "cancel": sessions.code.cancel(input.sender, input.request); break;
  case "commit": manager.commit(input.plan_id, input.list, input.sender); break;
  default: process.exit(92);
}
process.exit(93);
