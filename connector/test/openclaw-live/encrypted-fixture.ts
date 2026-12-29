// SPDX-License-Identifier: MIT
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { OpenClawBindings } from "../../src/core/engines";
import { MediaService } from "../../src/core/media";
import { fixture } from "../hardening/fixtures";
import { bootstrap, until } from "./harness";
import { openEnvelope } from "../../src/e2e/wire";

/** Real encrypted phone envelopes and witnessed queue dispatch, against a
 * loopback Gateway. No mocked engine RPCs or approval decisions. */
export async function encryptedGateway(url: string) {
  const f = await fixture();
  f.core.db.query("INSERT INTO binding_engines VALUES(?,?)").run(f.binding, url);
  const engines = new OpenClawBindings(f.core, new MediaService(f.core), f.transport);
  f.app.engines = engines;
  let tail = Promise.resolve();
  Object.assign(f.transport, {
    async dispatchSecure(id: string, bufferId: string, send: () => void) {
      const identity = f.store.get<any>(id, "dispatch", bufferId)!;
      if (!await f.ledger.beginDispatch(identity)) { f.core.acknowledgeInbound(id, bufferId); return false; }
      send(); return true;
    },
    async acknowledgeSecure(id: string, bufferId: string) {
      const identity = f.store.get<any>(id, "dispatch", bufferId)!;
      f.store.transaction(() => { f.ledger.transition(identity, "acknowledged"); f.core.acknowledgeInbound(id, bufferId); });
      await f.ledger.mirror();
    },
  });
  Object.assign(f.app, { dispatch() {
    const work = tail.then(async () => {
      for (;;) {
        const row = f.core.firstQueued(f.binding);
        if (!row) return;
        await engines.dispatchQueued(f.app, f.binding, row);
      }
    });
    tail = work.catch(error => { f.core.log("test_dispatch_failed"); });
  } });
  const oldToken = process.env.UNBOUND_OPENCLAW_TOKEN;
  process.env.UNBOUND_OPENCLAW_TOKEN = bootstrap;
  engines.sync();
  if (oldToken === undefined) delete process.env.UNBOUND_OPENCLAW_TOKEN;
  else process.env.UNBOUND_OPENCLAW_TOKEN = oldToken;
  try { await until(() => engines.state(f.binding) === "connected", 20000); }
  catch (error) { await engines.close(); await f.close(); throw error; }
  return {
    ...f, engines,
    events: () => f.store.outgoing(f.binding, f.self.device.id).map(e => openEnvelope(e, f.phone.device.id, f.phone.encryption, f.store.list(f.binding))).filter(p => p.operation === "event").map(p => p.body),
    diagnostics() {
      const state = JSON.parse(readFileSync(join(f.dir, "openclaw", f.binding, "openclaw-state.json"), "utf8"));
      return { runs: Object.values(state.runs).map((r: any) => ({ terminal: r.terminal, seq: r.seq })), approvals: Object.values(state.approvals).map((a: any) => ({ state: a.state, executionOutcomeKnown: a.executionOutcomeKnown === true, expired: a.expiresAt <= Date.now(), runMapped: typeof a.runId === "string", runTerminal: Object.values(state.runs).some((r: any) => r.runId === a.runId && r.terminal) })), codes: f.core.logs(30).map(line => JSON.parse(line).code) };
    },
    statuses: () => f.store.outgoing(f.binding, f.self.device.id).map(e => openEnvelope(e, f.phone.device.id, f.phone.encryption, f.store.list(f.binding))).filter(p => p.operation === "live").map(p => p.body.event),
    async send(body: unknown) { const result = await f.send("actions", body); await tail; return result!; },
    async close() { await engines.close(); await tail; await f.close(); },
  };
}
