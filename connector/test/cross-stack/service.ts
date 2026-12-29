// SPDX-License-Identifier: MIT
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { createConnectorCore } from "../../src/core";
import { monotonicClock, rebaseWait } from "../../src/shared/clock";
import { RemoteEndpoint } from "./remote";

const [root, url, port, controlPort] = process.argv.slice(2);
if (!root || !url || !port || !controlPort) throw Error("harness_inputs_missing");
const config = { dataDir: join(root, "connector"), listen: { host: "127.0.0.1", port: Number(port) } };
const infoPath = join(root, "connector.json");
let endpoint!: RemoteEndpoint;
const cert = readFileSync(join(root, "tls.crt"), "utf8");
const witness = JSON.parse(readFileSync(join(root, "witness.json"), "utf8"));
const core = createConnectorCore({ transport: store => endpoint = new RemoteEndpoint(store, store.bindings()[0]!.id, root, url, cert, witness) });
const created = existsSync(infoPath) ? JSON.parse(readFileSync(infoPath, "utf8")) : await core.createBinding(config, "default");
if (!existsSync(infoPath)) writeFileSync(infoPath, JSON.stringify(created), { mode: 0o600, flag: "wx" });
const running = await core.startConnector(config);
const server = Bun.serve({ hostname: "127.0.0.1", port: Number(controlPort), async fetch(request) {
  try {
    switch (new URL(request.url).pathname) {
      case "/health": return Response.json({ instance: process.env.CROSS_STACK_INSTANCE });
      case "/offer-frame": return Response.json({ frame: endpoint.privateOffers.get(new URL(request.url).searchParams.get("endpoint")!) ?? null });
      case "/pair-status": return Response.json(endpoint.pairing.status(new URL(request.url).searchParams.get("id")!));
      case "/qr": return Response.json(await endpoint.offer());
      case "/confirm": { const body = await request.json() as any; await endpoint.confirm(body.id, body.sas); return Response.json({ confirmed: true }); }
      case "/budget": {
        const budget = endpoint.store.get<any>(created.binding.id, "budget");
        return Response.json({ decrypt: budget?.decrypt ?? 0, remainingMs: budget ? rebaseWait(budget.windowWait, monotonicClock, 60000, 60000).remaining : 0 });
      }
      case "/diagnostics": return Response.json({ phase: endpoint.phase, epoch: endpoint.store.list(created.binding.id).body.epoch, registeredEpoch: endpoint.store.get(created.binding.id, "harness_registered_epoch"), scopedEpoch: endpoint.store.get(created.binding.id, "harness_scoped_epoch"), code: endpoint.lastCode, logs: endpoint.core.logs(12).map(line => (JSON.parse(line) as { code: string }).code), inbox: endpoint.store.entries<any>(created.binding.id, "inbox").map(row => ({ operation: row.value.payload.operation, state: row.value.state, code: row.value.code ?? null })) });
      case "/latest-preview": {
        const rows = endpoint.core.db.query<{ json: string }, [string]>("SELECT json FROM events WHERE binding_id=? ORDER BY sequence DESC").all(created.binding.id);
        const event = rows.map(row => JSON.parse(row.json)).find(event => event.direction === "hermes_to_app" && event.content.startsWith("**Preview**"));
        return Response.json({ eventId: event?.eventId ?? null });
      }
      case "/list": return Response.json(endpoint.store.list(created.binding.id));
      case "/barrier": endpoint.armBarrier(); return Response.json({ armed: true });
      case "/disk-full": return Response.json(endpoint.diskFull());
      case "/state": return Response.json({ queued: running.status().bindings[0]!.queuedToHermes, actions: endpoint.store.entries<any>(created.binding.id, "ledger_action").map(r => ({ id: r.value.identity.id, state: r.value.state })), delivery: endpoint.store.db.query("SELECT through FROM e2e_acks WHERE binding=? AND sender=?").all(created.binding.id, endpoint.self.device.id) });
      default: return new Response(null, { status: 404 });
    }
  } catch (error) {
    const code = error instanceof Error && /^[a-z_]{1,64}$/.test(error.message) ? error.message : "harness_control_refused";
    return Response.json({ code }, { status: 409 });
  }
} });
process.on("SIGTERM", () => { void (async () => { await server.stop(true); await running.stop(); process.exit(0); })(); });
