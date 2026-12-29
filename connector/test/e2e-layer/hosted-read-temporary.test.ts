// SPDX-License-Identifier: MIT
import { expect, spyOn, test } from "bun:test";
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { DeliveryStore } from "../../src/core/store";
import { Application } from "../../src/core/application";
import { MediaService } from "../../src/core/media";
import { E2EStore } from "../../src/e2e/store";
import { HostedE2ERuntime } from "../../src/e2e/hosted-runtime";
import { WssMailboxClient } from "../../src/e2e/mailbox";
import { MailboxTrustedAddCodeChannel } from "../../src/e2e/trusted-add-code-channel";
import { MailboxTrustedAddAutoChannel } from "../../src/e2e/trusted-add-auto-channel";
import * as adapter from "../../src/e2e/trusted-add-auto-adapter-wire";
import { AutoGenerations } from "../../src/e2e/trusted-add-auto-generation";
import { createIdentity, saveIdentity } from "../../src/e2e/pairing";
import { canonical, hex, publicKey, random } from "../../src/e2e/crypto";
import { signList } from "../../src/e2e/wire";
import { AppDevice } from "../support/app-device";
import { hostedMailbox } from "../support/hosted-mailbox";

const modes = {
  code: { rpc: "add_code_rpc", result: "add_code_rpc_result", read: "add_code_read_poll", subscribe: "add_code_work_subscribe", wake: "add_code_work_available", deferred: "trusted_add_code_read_deferred" },
  auto: { rpc: "add_auto_rpc", result: "add_auto_rpc_result", read: "add_auto_read_poll", subscribe: "add_auto_work_subscribe", wake: "add_auto_work_available", deferred: "add_auto_read_deferred" },
} as const;
const realConnect = WssMailboxClient.connect.bind(WssMailboxClient);

async function until(predicate: () => boolean, ms = 20000) {
  const end = Date.now() + ms;
  while (!predicate() && Date.now() < end) await Bun.sleep(10);
  expect(predicate()).toBe(true);
}

const scenarios = ["refused", "healthy", "closed"];
// grouped-*: one selected revision-6 group shares the pass; its older read is
// add_auto_legacy_recover wrapping add_code_read_poll. The suffix names which
// reads the outage refuses: none, the direct poll, the wrapped poll, or both.
const grouped = ["grouped-healthy", "grouped-direct", "grouped-wrapped", "grouped-both"];
for (const mode of ["code", "auto"] as const) test.each(mode === "auto" ? [...scenarios, ...grouped] : scenarios)(`hosted ${mode} read poll on the stock scheduler: %s`, async scenario => {
  const m = modes[mode];
  // One synthetic relay outage refuses only this mode's background read poll,
  // with the ordinary matched RPC result, on a socket that stays open.
  let outage = false, refusals = 0, served = 0, subscription: { socket: any; request_id: string } | undefined;
  let legacyRefusals = 0, legacyServed = 0;
  const group = hex(random(16)), groupPair = hex(random(16));
  const refuseDirect = !scenario.startsWith("grouped-") || ["grouped-direct", "grouped-both"].includes(scenario);
  const refuseWrapped = ["grouped-wrapped", "grouped-both"].includes(scenario);
  const host = hostedMailbox(true, true, async (socket, frame) => {
    if (frame.type === m.subscribe) subscription = { socket, request_id: frame.request_id };
    if (scenario.startsWith("grouped-") && frame.type === "add_auto_rpc" && frame.frame?.type === "add_auto_legacy_recover") {
      // The isolated group only ever reads here; correlated empty pages.
      expect(frame.frame.group_id).toBe(group); expect(frame.frame.frame.type).toBe("add_code_read_poll");
      if (outage && refuseWrapped) {
        legacyRefusals++;
        socket.send(canonical({ type: "add_auto_rpc_result", request_id: frame.request_id, response: { type: "error", code: "temporarily_unavailable" } }));
      } else {
        legacyServed++;
        socket.send(canonical({ type: "add_auto_rpc_result", request_id: frame.request_id, response: { type: "add_auto_legacy_recovered", group_id: group, response: { type: "add_code_read_requests", requests: [] } } }));
      }
      return true;
    }
    if (frame.type !== m.rpc || frame.frame?.type !== m.read) return false;
    if (!outage || !refuseDirect) { served++; return false; }
    refusals++;
    if (scenario === "closed") {
      // A genuine close while the read waits keeps the reconnect contract. The
      // connector's socket drops; a server-side close in this doubled host
      // leaves Bun's server.stop waiting.
      outage = false; const dropped = (runtime as any).transport.mailbox; setTimeout(() => void dropped.close(), 0);
      return true;
    }
    socket.send(canonical({ type: m.result, request_id: frame.request_id, response: { type: "error", code: "temporarily_unavailable" } }));
    return true;
  }, mode === "auto");
  const scratch = join(import.meta.dir, ".scratch"); mkdirSync(scratch, { recursive: true });
  const dir = mkdtempSync(join(scratch, "hosted-read-temporary-")), core = new DeliveryStore(join(dir, "connector"));
  const binding = core.createBinding("default").binding.id, wrapping = random(32);
  writeFileSync(join(dir, "connector", "e2e-wrapping.key"), wrapping, { mode: 0o600 });
  const store = new E2EStore(core.db, wrapping), self = createIdentity(), owner = random(32);
  const phone = await new AppDevice(host.url, host.cert, binding).init();
  const list = signList({ v: 1, binding, epoch: 1, previous: "00".repeat(32), owner_key: hex(publicKey("Ed25519", owner)), connector: self.device, devices: [phone.device] }, "owner", owner);
  phone.list = list; store.install(list, list.body.owner_key); saveIdentity(store, binding, self);
  store.put(binding, "boot_pair", "current", { state: "paired", secret: null, setup: {} });
  host.box.provision({ binding, connector: self.device, expires: Date.now() + 600000 });
  if (scenario.startsWith("grouped-")) {
    // A previously selected revision-6 group. It is terminal, so only its older
    // read lane runs; its context was acknowledged before this connection.
    new AutoGenerations(store, binding).transition("creation");
    const context = { selected_revision: 6, pair_id: groupPair };
    store.put(binding, "auto_group", group, { state: "committed", route: { group_id: group, expires: 0 }, context });
    store.put(binding, "auto_snapshot_ack", `${group}_context`, { hash: store.fingerprint(context) });
  }
  const connect = spyOn(WssMailboxClient, "connect").mockImplementation((url, id, identity, signal, _ca, routing, ordinary) => realConnect(url, id, identity, signal, host.cert, routing, ordinary));
  const autoEnv = process.env.UNBOUND_TRUSTED_ADD_AUTO_ENABLED;
  if (mode === "auto") process.env.UNBOUND_TRUSTED_ADD_AUTO_ENABLED = "true";
  let runtime: HostedE2ERuntime | undefined;
  const auths = () => host.frames.filter(f => f.endpoint === self.device.id && f.input.type === "auth").length;
  const codes = () => core.logs(1000).map(row => JSON.parse(row).code as string);
  try {
    // The stock one-second scheduler stays installed; nothing calls pump directly.
    runtime = await HostedE2ERuntime.start({ dataDir: join(dir, "connector"), listen: { host: "127.0.0.1", port: 0 }, e2e: { hosted: { url: host.url, binding, profile: "default" } } }, core);
    const r = runtime as any, app = new Application(core, runtime, new MediaService(core), () => {});
    runtime.attach(app);
    await until(() => !!r.transport && r.outboundReady);
    await phone.connect(); await phone.wait(message => message.operation === "device_scope");
    // The initial drain empties the queues; afterwards the client is quiet.
    // With a group but no PlanRoute, the survivor lane is ineligible: one direct poll.
    await until(() => served >= (mode === "auto" && !scenario.startsWith("grouped-") ? 2 : 1) && !!subscription && (!scenario.startsWith("grouped-") || legacyServed >= 1));
    await Bun.sleep(1500);
    const quiet = served, quietLegacy = legacyServed, transport = r.transport, mailbox = transport.mailbox, authenticated = auths();
    const conversations = async () => {
      const accept = app.profile(binding, phone.scope.deviceId, phone.scope.deviceGeneration).capabilities.join(",");
      const sent = await phone.request("conversations", { query: { protocolVersion: 3, ...phone.scope, accept, after: 0, limit: 100 } });
      expect(sent.operation).toBe("conversations_result");
      await Bun.sleep(50); await phone.fetch();
      expect(phone.messages.filter(message => message.request_id === sent.request_id)).toHaveLength(1);
    };

    outage = !scenario.endsWith("healthy");
    const started = performance.now();
    subscription!.socket.send(canonical({ type: m.wake, request_id: subscription!.request_id }));
    if (scenario === "grouped-healthy") {
      await until(() => served > quiet && legacyServed > quietLegacy);
      await conversations();
      expect(refusals + legacyRefusals).toBe(0);
    } else if (scenario.startsWith("grouped-")) {
      await until(() => refusals + legacyRefusals >= 1);
      // Ordinary chat on the same socket is answered during the outage.
      await conversations();
      await until(() => (refuseWrapped ? legacyRefusals : refusals) >= 3);
      expect(auths()).toBe(authenticated);
      expect(r.transport).toBe(transport);
      const bound = Math.ceil((performance.now() - started) / 1000) + 1;
      expect(refusals).toBeLessThanOrEqual(bound);
      expect(legacyRefusals).toBeLessThanOrEqual(bound);
      // The read lane that is not refused keeps moving during the outage.
      if (!refuseDirect) expect(served).toBeGreaterThan(quiet);
      if (!refuseWrapped) expect(legacyServed).toBeGreaterThan(quietLegacy);
      const direct = served, wrapped = legacyServed;
      outage = false;
      // Recovery drains the still-pending work without a second notification.
      await until(() => (!refuseDirect || served > direct) && (!refuseWrapped || legacyServed > wrapped));
      await conversations();
      const logged = codes();
      if (refuseDirect) expect(logged.filter(code => code === m.deferred).length).toBeGreaterThanOrEqual(1);
      if (refuseWrapped) expect(logged.filter(code => code === "add_auto_legacy_read_deferred").length).toBeGreaterThanOrEqual(3);
      expect(logged).not.toContain("add_auto_error_delivery_unknown");
    } else if (scenario === "healthy") {
      await until(() => served > quiet);
      await conversations();
      expect(refusals).toBe(0);
    } else if (scenario === "closed") {
      await until(() => refusals === 1 && auths() > authenticated);
      await until(() => r.transport && r.transport !== transport && served > quiet);
      await conversations();
      expect(codes()).toContain("hosted_reconnect_mailbox_closed");
      expect(codes()).not.toContain(m.deferred);
      // A local close is not a socket the peer ended.
      expect(mailbox.ended).toBeUndefined();
      return;
    } else {
      await until(() => refusals >= 1);
      // Ordinary chat on the same socket is answered during the outage.
      await conversations();
      await until(() => refusals >= 3);
      // Repeated matched refusals neither close, replace nor re-authenticate.
      expect(auths()).toBe(authenticated);
      expect(r.transport).toBe(transport);
      const elapsed = performance.now() - started;
      // Retries stay on the existing bounded tick, not a tight loop.
      expect(refusals).toBeLessThanOrEqual(Math.ceil(elapsed / 1000) + 1);
      expect(served).toBe(quiet);
      outage = false;
      // Recovery drains the still-pending work without a second notification.
      await until(() => served > quiet);
      await conversations();
      const logged = codes();
      expect(logged.filter(code => code === m.deferred).length).toBeGreaterThanOrEqual(3);
      expect(logged).not.toContain(mode === "code" ? "trusted_add_code_channel_delivery_unknown" : "add_auto_error_delivery_unknown");
    }
    expect(auths()).toBe(authenticated);
    expect(r.transport).toBe(transport);
    expect(r.transport.mailbox).toBe(mailbox);
    const logged = codes();
    for (const code of ["boot_pairing_transport_failed", "hosted_reconnect_transport_failed", "trusted_add_code_channel_fenced", "add_auto.read.degraded"]) expect(logged).not.toContain(code);
    if (scenario.endsWith("healthy")) for (const code of [m.deferred, "add_auto_legacy_read_deferred"]) expect(logged).not.toContain(code);
  } finally {
    if (autoEnv === undefined) delete process.env.UNBOUND_TRUSTED_ADD_AUTO_ENABLED; else process.env.UNBOUND_TRUSTED_ADD_AUTO_ENABLED = autoEnv;
    phone.close(); await runtime?.close(); connect.mockRestore(); await host.close(); core.close(); rmSync(dir, { recursive: true, force: true });
  }
}, 60000);

test("matched read refusal keeps the code work pending behind the existing one-second hold", async () => {
  const logs: string[] = [], sent: any[] = [], aborted: Error[] = [];
  let now = 1000, refuse = true;
  const clock = spyOn(performance, "now").mockImplementation(() => now);
  const channel: MailboxTrustedAddCodeChannel = new MailboxTrustedAddCodeChannel(async frame => {
    sent.push(frame);
    queueMicrotask(() => {
      if (frame.type === "add_code_work_subscribe") channel.receive({ type: "add_code_work_ready", request_id: frame.request_id });
      else if (refuse) channel.receive({ type: "add_code_rpc_result", request_id: frame.request_id, response: { type: "error", code: "temporarily_unavailable" } });
      else channel.receive({ type: "add_code_rpc_result", request_id: frame.request_id, response: { type: "add_code_read_requests", requests: [] } });
    });
  }, code => logs.push(code), error => aborted.push(error));
  const polls = () => sent.filter(frame => frame.frame?.type === "add_code_read_poll").length;
  try {
    channel.listen({ snapshot: () => ({ statuses: [], plans: [] }), read: () => { throw Error("unexpected_read"); } } as any);
    expect(await channel.subscribeWork(() => {})).toBe(true);
    await channel.synchronize();
    expect(polls()).toBe(1);
    expect(logs).toContain("trusted_add_code_relay_temporarily_unavailable");
    expect(logs).toContain("trusted_add_code_read_deferred");
    expect(logs).not.toContain("trusted_add_code_channel_delivery_unknown");
    // Within the hold, other pump passes do not repeat the refused poll.
    now += 999; await channel.synchronize(); expect(polls()).toBe(1);
    // The same unspent work version retries after the hold, without a new wake.
    now += 1; refuse = false; await channel.synchronize(); expect(polls()).toBe(2);
    // Drained: an ordinary pass sends no further poll.
    now += 5000; await channel.synchronize(); expect(polls()).toBe(2);
    expect(aborted).toHaveLength(0);
  } finally { clock.mockRestore(); channel.close(); }
});

test("matched auto read refusal keeps serving grouped-r6 legacy reads during the hold", async () => {
  const logs: string[] = [], delivered: string[] = [], legacy: any[] = [];
  let now = 1000, refuse = false, polls = 0, subscription = "";
  const clock = spyOn(performance, "now").mockImplementation(() => now);
  const channel: MailboxTrustedAddAutoChannel = new MailboxTrustedAddAutoChannel(async outer => {
    if (outer.type === "add_auto_recovery_subscribe") { channel.receive(adapter.RECOVERY_READY); return; }
    if (outer.type === "add_auto_work_subscribe") { subscription = outer.request_id; channel.receive({ type: "add_auto_work_ready", request_id: subscription }); return; }
    const frame = outer.frame; let response: any;
    if (frame.type === "add_auto_terminal_probe") response = { type: "add_auto_terminal_ready", revision: 7, disposition: "no_admissions" };
    else if (frame.type === "add_auto_packet_probe") response = { type: "add_auto_packet_ready", revision: 7 };
    else if (frame.type === "add_auto_read_poll") {
      polls++; response = refuse ? { type: "error", code: "temporarily_unavailable" } : { type: "add_auto_read_requests", channel: frame.channel, requests: [] };
    } else throw Error("unexpected_rpc");
    channel.receive({ type: "add_auto_rpc_result", request_id: outer.request_id, response });
  }, code => logs.push(code));
  // One selected_revision 6 group shares the pass with the r7 read lane.
  const auto = { binding: "binding", generations: { current: () => ({ generation: 1 }) }, sweep() {}, admitRpc() {}, suspend() {},
    store: { entries: (_binding: string, kind: string) => kind === "auto_group" ? [{ id: "group", value: { state: "published", context: { selected_revision: 6, pair_id: "pair" } } }] : [], get: () => undefined },
    legacyRead: (_group: string, job: any) => job.request } as any;
  channel.legacyRequest = async (_auto, _group, frame) => {
    if (frame.type === "add_code_read_poll") return { requests: legacy.splice(0) };
    delivered.push(frame.request_id); return {};
  };
  for (const step of ["metadata", "groupTerminals", "legacyNotices", "notices", "packetWork", "ticketOutbox"]) (channel as any)[step] = async () => {};
  const job = (request_id: string) => ({ request: { pair_id: "pair", request_id } });
  try {
    expect(await channel.initialize(false, () => {})).toBe(true);
    // A completed pass serves the legacy slice first, so the next one serves it last.
    await channel.synchronize(auto);
    expect(polls).toBe(1);
    refuse = true; legacy.push(job("a"));
    channel.receive({ type: "add_auto_work_available", request_id: subscription });
    // The refused r7 poll still lets that pass serve its pending legacy read.
    await channel.synchronize(auto);
    expect(polls).toBe(2);
    expect(logs).toContain("add_auto_read_deferred");
    expect(delivered).toEqual(["a"]);
    // Within the hold, the r7 poll is not repeated but legacy reads keep flowing.
    legacy.push(job("b")); now += 500; await channel.synchronize(auto);
    expect(polls).toBe(2);
    expect(delivered).toEqual(["a", "b"]);
    // After the hold, the same work version retries the poll and drains.
    refuse = false; now += 600; await channel.synchronize(auto);
    expect(polls).toBe(3);
    await channel.synchronize(auto);
    expect(polls).toBe(3);
  } finally { clock.mockRestore(); channel.close(); }
});

test("matched temporary refusal of a mutating code RPC still fails without a retry", async () => {
  const logs: string[] = [], sent: any[] = [];
  const channel: MailboxTrustedAddCodeChannel = new MailboxTrustedAddCodeChannel(async frame => {
    sent.push(frame);
    queueMicrotask(() => {
      if (frame.type === "add_code_work_subscribe") channel.receive({ type: "add_code_work_ready", request_id: frame.request_id });
      else channel.receive({ type: "add_code_rpc_result", request_id: frame.request_id, response: { type: "error", code: "temporarily_unavailable" } });
    });
  }, code => logs.push(code));
  try {
    expect(await channel.subscribeWork(() => {})).toBe(true);
    const route = { pair_id: hex(random(16)), ticket_id: hex(random(16)), expires: Date.now() + 600000, header: {} };
    await expect(channel.register(route)).rejects.toThrow("temporarily_unavailable");
    expect(sent.filter(frame => frame.frame?.type === "add_code_ticket_register")).toHaveLength(1);
    expect(logs).toContain("trusted_add_code_channel_delivery_unknown");
    expect(logs).not.toContain("trusted_add_code_read_deferred");
  } finally { channel.close(); }
});

test("a socket the relay ended after its last reply fails the idle transport on the next scheduler tick", async () => {
  // The relay answered, then closed: no RPC is pending, the outbox is quiet and
  // no wake follows. Only the ended socket of the current transport may act.
  const logs: string[] = [], mailbox: { ended?: Error } = {};
  let closes = 0, flushes = 0;
  const runtime = Object.assign(Object.create(HostedE2ERuntime.prototype), {
    core: { log: (code: string) => logs.push(code) }, binding: "binding", config: {},
    chain: Promise.resolve(), stopped: false, queued: false, activeEpoch: 1, renewAt: Date.now() + 600000,
    session: { expire() {}, state: () => ({}) }, pairing: { expire() {} }, expirePairResults() {},
    store: { get: () => true, list: () => ({ body: { epoch: 1, devices: [] } }) },
    enroll: async () => true, drainPairs: async () => false, port: {}, mailboxPump: { run: async () => {} },
    transport: { mailbox, async close() { closes++; }, async drain() {}, async flush() { flushes++; } },
  });
  try {
    // An idle tick on a live socket keeps it.
    runtime.schedule(); await runtime.chain;
    expect(flushes).toBe(1); expect(closes).toBe(0);
    mailbox.ended = Error("mailbox_closed");
    runtime.schedule(); await runtime.chain;
    expect(closes).toBe(1); expect(flushes).toBe(1);
    expect(runtime.transport).toBeUndefined();
    expect(logs).toContain("hosted_reconnect_mailbox_closed");
    // An intentional stop never reconnects from an ended socket.
    const stopped = { mailbox: { ended: Error("mailbox_closed") }, async close() { closes++; } };
    runtime.transport = stopped; runtime.stopped = true;
    runtime.schedule(); await runtime.chain;
    expect(closes).toBe(1); expect(runtime.transport).toBe(stopped);
  } finally { runtime.stopped = true; }
});
