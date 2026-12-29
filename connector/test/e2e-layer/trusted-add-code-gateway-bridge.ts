// SPDX-License-Identifier: MIT
// Private test IPC exercises the production encrypted App transport. Never
// print packets or fixture authority to diagnostics.
import { createInterface } from "node:readline";
import { fixture } from "../hardening/fixtures";
import { PairingSessions } from "../../src/e2e/pairing";
import { MembershipManager } from "../../src/e2e/membership";

// Match the hosted fixture: Worker ambient types have their own TS program.
const { AddCodeRendezvous } = await import(new URL("../../../relay/src/mailbox/add-code.ts", import.meta.url).href);
const { MemoryMailboxStorage } = await import(new URL("../../../relay/src/mailbox/storage.ts", import.meta.url).href);

console.log = () => {};
const f = await fixture(), frames: unknown[] = [];
let now = Date.now();
const origin = "https://mail.test", rendezvous = new AddCodeRendezvous(new MemoryMailboxStorage(), () => now);
const principal = (connector: boolean) => ({ binding: f.binding, endpoint: connector ? f.self.device.id : f.phone.device.id, connector, admin: !connector, ip: "loopback" });
const pairing = new PairingSessions(f.store, f.binding, f.self, () => now, code => f.codes.push(code), { id: "gateway-bridge", now: () => now });
f.transport.services.pairing = pairing;
f.transport.services.membership = new MembershipManager(f.store, f.binding, f.self, pairing);
f.transport.services.pairOffers = { url: `${origin.replace("https:", "wss:")}/e2e/v1`, deliver() {} };
f.transport.services.trustedAddCode = {
  revision: 6,
  async register(route) { await rendezvous.member({ type: "add_code_ticket_register", ticket_id: route.ticket_id, header: route.header }, principal(true), origin); },
  async retire(route) { await rendezvous.member({ type: "add_code_ticket_close", ticket_id: route.ticket_id, ...(route.completed ? { completed: true } : {}) }, principal(true), origin); },
  async offer(pair_id, envelope) { frames.push({ type: "pair", pair_id, envelope }); },
  async pair(pair_id, envelope) { frames.push({ type: "add_code_notice", pair_id, envelope }); },
  async synchronize() {},
  listen() { return () => {}; },
};
await f.transport.initializeTrustedAddCode();
async function handle(operation: string, body: any): Promise<unknown> {
  if (operation === "init") return { binding: f.binding, list: f.list, scope: f.scope, now, authority: {
    signing: Buffer.from(f.phone.signing).toString("base64"), encryption: Buffer.from(f.phone.encryption).toString("base64"),
    endpoint: f.phone.device.id, keyId: f.phone.device.key_id, admin: true, ownerSeed: Buffer.from(f.owner).toString("base64"),
  } };
  if (operation === "publish") { await f.transport.receive(body.envelope); return {}; }
  if (operation === "fetch") return { frames: frames.splice(0), batch: {
    type: "batch", more: false,
    envelopes: f.store.outgoing(f.binding, f.self.device.id).filter(e => e.header.seq > body.after),
  } };
  if (operation === "frame") return rendezvous.member(body, principal(false), origin);
  if (operation === "advance") { now += body.ms; pairing.code.sweep(); return { now }; }
  if (operation === "disable") { delete f.transport.services.trustedAddCode; return {}; }
  if (operation === "inspect") return { codes: f.codes, pairs: f.store.entries(f.binding, "code_pair").map(row => ({ state: (row.value as any).state })) };
  throw Error("unsupported_operation");
}
try {
  for await (const line of createInterface({ input: process.stdin, crlfDelay: Infinity })) {
    const request = JSON.parse(line);
    try { process.stdout.write(JSON.stringify({ result: await handle(request.operation, request.body) }) + "\n"); }
    catch (error) { process.stdout.write(JSON.stringify({ error: error instanceof Error && /^[a-z][a-z0-9_]{0,63}$/.test(error.message) ? error.message : "bridge_failed" }) + "\n"); }
  }
} finally { await f.close(); }
