// SPDX-License-Identifier: MIT
import { env, runInDurableObject } from "cloudflare:test";
import { afterEach, describe, expect, it, vi } from "vitest";
import { ServerAlerts, ServerAlertHealth, ALERT_STATE_KEY, isAlertQuiet, isAlertEntitled, validServerAlert, type AlertDevice, type AlertHost, type ServerAlertPayload } from "../src/server-alerts";
import { MemoryMailboxStorage, SqlMailboxStorage } from "../src/mailbox/storage";
import { canonical, digest, randomHex, type AuthChallenge, type SignedList } from "../src/mailbox/wire";
import { FcmClient, wakeCollapseKey } from "../src/fcm";
import { ApnsClient } from "../src/apns";
import type { GatewayRelay } from "../src/gateway-relay";
import { serviceAccountJson, testFid } from "./fcm-test-helpers";
import { createAlarmEvidence, encodeAlarmEvidence, readAlarmEvidence } from "../src/gateway-alarm-evidence";
import { enrollGateway, SocketDriver } from "./helpers";
import { fixture, identity, signature, type Identity } from "./mailbox-fixture";
import { setPaidCloudPlan } from "./cloud-grant-fixture";
const M = 60000;
afterEach(() => vi.restoreAllMocks());
function setup(start = Date.UTC(2026, 9, 23, 12)) {
  let time = start, online = true, available = true, healthy = true;
  const store = new MemoryMailboxStorage(), sent: { device: string; payload: ServerAlertPayload }[] = [];
  const host: AlertHost = {
    connected: () => online, available: () => available, healthy: async () => healthy,
    retired: () => false,
    send: vi.fn<AlertHost["send"]>(async (device, payload, current) => {
      expect(current()).toBe(true); sent.push({ device, payload });
      return { outcome: "success", messageDispatched: true, ioSettlement: "settled" };
    }),
  };
  let alerts = new ServerAlerts(store, host, () => time);
  alerts.configure("gw-test", { id: "device", alertEntitled: true });
  return {
    store, sent, host, get alerts() { return alerts; }, get now() { return time; },
    restore: () => { alerts = new ServerAlerts(store, host, () => time); },
    configure: (entitled = true, zone?: string) => alerts.configure("gw-test", { id: "device", alertEntitled: entitled, ...(zone ? { quietTimeZone: zone } : {}) }),
    disconnect: () => { online = false; alerts.connection(false); },
    reconnect: () => { online = true; alerts.connection(true); },
    stale: () => { online = false; },
    unavailable: () => { available = false; },
    health: (value: boolean) => { healthy = value; },
    jump: (by: number) => { time += by; },
    tick: async (minutes = 1) => { for (let i = 0; i < minutes; i++) { time += M; await alerts.alarm(); } },
  };
}

describe("server alert target slots", () => {
  const newDevice = { id: "new-device", alertEntitled: false };

  function fillTargets(count = 32) {
    const f = setup();
    for (let i = 1; i < count; i++) {
      f.alerts.configure("gw-test", { id: `device-${i}`, alertEntitled: false });
    }
    return f;
  }

  it("reclaims a clean retired encrypted slot when a new device configures at the cap", () => {
    const f = fillTargets();
    f.disconnect();
    f.host.retired = id => id === "device";
    const before = f.store.get<{ targets: { id: string }[] }>(ALERT_STATE_KEY)!;

    f.alerts.configure("gw-test", newDevice);

    expect(f.store.get(ALERT_STATE_KEY)).toEqual({
      ...before,
      targets: [...before.targets.slice(1), { ...newDevice, reported: false, quietIncident: false, done: false }],
    });
  });

  it.each([
    ["job", { job: { payload: { binding: "gw-test", event: "server_offline", time: 0 }, due: 0, expires: M, attempted: true } }],
    ["reported", { reported: true }],
    ["quietIncident", { quietIncident: true }],
  ])("keeps a retired target with %s and refuses admission at the cap", (_field, evidence) => {
    const f = fillTargets();
    f.host.retired = id => id === "device";
    const before = f.store.get<{ targets: { id: string }[] }>(ALERT_STATE_KEY)!;
    Object.assign(before.targets[0]!, evidence);
    f.store.put(ALERT_STATE_KEY, before);

    expect(() => f.alerts.configure("gw-test", newDevice)).toThrow("alert_target_limit");
    expect(f.store.get(ALERT_STATE_KEY)).toEqual(before);

    Object.assign(before.targets[0]!, { done: true });
    f.store.put(ALERT_STATE_KEY, before);
    expect(() => f.alerts.configure("gw-test", newDevice)).toThrow("alert_target_limit");
    expect(f.store.get(ALERT_STATE_KEY)).toEqual(before);
  });

  it("keeps a live target after a completed incident and refuses a new target at the cap", async () => {
    const f = fillTargets();
    f.disconnect(); await f.tick(5);
    f.reconnect(); await f.tick(2);
    expect(f.sent.map(({ payload }) => payload.event)).toEqual(["server_offline", "server_recovered"]);
    const before = f.store.get<{ targets: { done: boolean }[] }>(ALERT_STATE_KEY)!;
    expect(before.targets[0]?.done).toBe(true);

    expect(() => f.alerts.configure("gw-test", newDevice)).toThrow("alert_target_limit");
    expect(f.store.get(ALERT_STATE_KEY)).toEqual(before);
  });

  it("fences a late dispatch after an uncertain retired attempt releases its slot", async () => {
    const f = fillTargets();
    const replacement = { ...newDevice, alertEntitled: true };
    let start!: (current: () => boolean) => void;
    const started = new Promise<() => boolean>(resolve => { start = resolve; });
    let finish!: () => void;
    const pending = new Promise<void>(resolve => { finish = resolve; });
    f.host.send = vi.fn<AlertHost["send"]>(async (_device, _payload, current) => {
      start(current);
      await pending;
      return { outcome: "success", messageDispatched: true, ioSettlement: "settled" };
    });

    f.disconnect(); await f.tick(4);
    const dispatch = f.tick();
    let afterAdmission: unknown;
    try {
      const current = await started;
      expect(f.host.send).toHaveBeenCalledWith("device", expect.objectContaining({ event: "server_offline" }), current);
      expect(current()).toBe(true);
      f.host.retired = id => id === "device";
      f.host.available = id => id !== "device";
      expect(() => f.alerts.configure("gw-test", replacement)).toThrow("alert_target_limit");

      // The next alarm abandons the durable attempt while its sender is still pending.
      await f.tick();
      f.alerts.configure("gw-test", replacement);
      afterAdmission = f.store.get(ALERT_STATE_KEY);
      expect(current()).toBe(false);
    } finally {
      finish();
      await dispatch;
    }

    expect(f.host.send).toHaveBeenCalledTimes(1);
    expect(afterAdmission).toMatchObject({
      targets: [...Array.from({ length: 31 }, (_, i) => ({ id: `device-${i + 1}` })),
        { ...replacement, reported: false, quietIncident: false, done: false }],
    });
    expect(f.store.get(ALERT_STATE_KEY)).toEqual(afterAdmission);
  });

  it("keeps the Simple cap with an unavailable device that can recover under the same ID", () => {
    const f = fillTargets();
    f.host.available = id => id !== "device";
    const before = f.store.get(ALERT_STATE_KEY);

    expect(() => f.alerts.configure("gw-test", newDevice)).toThrow("alert_target_limit");
    expect(f.store.get(ALERT_STATE_KEY)).toEqual(before);
    expect(() => f.configure(false)).not.toThrow();
  });

  it("updates an existing target at the cap without consulting retirement", () => {
    const f = fillTargets();
    f.host.retired = vi.fn(id => id === "device-1");
    const before = f.store.get<{ targets: { id: string }[] }>(ALERT_STATE_KEY)!;

    f.configure(false);

    expect(f.host.retired).not.toHaveBeenCalled();
    expect(f.store.get(ALERT_STATE_KEY)).toEqual({
      ...before,
      targets: [{ ...before.targets[0], alertEntitled: false }, ...before.targets.slice(1)],
    });
  });

  it("keeps an unavailable encrypted member with no retirement mark at the cap", () => {
    const f = fillTargets();
    f.host.available = id => id !== "device";
    f.host.retired = id => id === "previously-reclaimed-device";
    const before = f.store.get(ALERT_STATE_KEY);

    expect(() => f.alerts.configure("gw-test", newDevice)).toThrow("alert_target_limit");
    expect(f.store.get(ALERT_STATE_KEY)).toEqual(before);
  });

  it("keeps a clean retired encrypted target when there is already room", () => {
    const f = fillTargets(31);
    f.host.retired = vi.fn(id => id === "device");

    f.alerts.configure("gw-test", newDevice);

    expect(f.host.retired).not.toHaveBeenCalled();
    const state = f.store.get<{ targets: { id: string }[] }>(ALERT_STATE_KEY)!;
    expect(state.targets).toHaveLength(32);
    expect(state.targets[0]?.id).toBe("device");
  });
});

describe("GatewayRelay server alert target slots", () => {
  interface StoredAlerts {
    next: number;
    incident: number | null;
    alerted: number[];
    targets: (AlertDevice & {
      reported: boolean;
      quietIncident: boolean;
      done: boolean;
      job?: { payload: ServerAlertPayload; due: number; expires: number; attempted: boolean };
    })[];
  }

  function encryptedSockets(stub: DurableObjectStub<GatewayRelay>, binding: string) {
    const peers: SocketDriver[] = [];
    async function connect(who: Identity) {
      const url = `https://relay.test/e2e/v1?binding=${binding}&endpoint=${who.device.id}`;
      const response = await stub.fetch(new Request(url, { headers: { upgrade: "websocket" } }));
      expect(response.status).toBe(101);
      response.webSocket!.accept();
      const peer = new SocketDriver(response.webSocket!);
      peers.push(peer);
      const challenge = await peer.next() as { type: string; body: AuthChallenge };
      expect(challenge.type).toBe("challenge");
      peer.socket.send(canonical({ type: "auth", provider: "device-key", challenge: challenge.body, token: null,
        signature: await signature(who.signing, "transport-auth", challenge.body) }));
      const auth = await peer.next() as { type: string; session: string };
      expect(auth.type).toBe("authenticated");
      return { peer, session: auth.session };
    }
    return {
      connect,
      close() { for (const peer of peers) if (peer.socket.readyState === WebSocket.OPEN) peer.close(); },
    };
  }

  async function tickAlarms(stub: DurableObjectStub<GatewayRelay>, minutes: number) {
    await runInDurableObject(stub, async (instance, state) => {
      const clock = vi.spyOn(Date, "now");
      try {
        for (let i = 0; i < minutes; i++) {
          clock.mockReturnValue(state.storage.kv.get<StoredAlerts>(ALERT_STATE_KEY)!.next);
          await instance.alarm();
        }
      } finally {
        clock.mockRestore();
        await state.storage.deleteAlarm();
      }
    });
  }

  it("reclaims a completed target after signed encrypted retirement and preserves the remaining alarm state", async () => {
    const f = await fixture();
    const stub = env.GATEWAY_RELAY.getByName(f.binding);
    const replacement = await identity();
    const removedId = f.a.device.id;
    const extra = await Promise.all(Array.from({ length: 30 }, () => identity()));
    f.list.body.devices.push(...extra.map(member => member.device));
    f.list.body.devices.sort((a, b) => a.id.localeCompare(b.id));
    f.list.signature = await signature(f.owner.signing, "device-list", { body: f.list.body, signer: "owner" });

    const sockets = encryptedSockets(stub, f.binding);
    // A register closes the registering socket with 4401, and the relay runs that
    // socket's close handler as its own event after the peer has seen 4401; a
    // client close may also reach the peer before its handler has finished. The
    // handler logs server_alert.degraded for a session register invalidated, so
    // the test waits until every close it caused has finished on the server: no
    // late close can land inside the exact alarm log window below. The spy below
    // settles a session's close with the real handler's result; an early result
    // is kept, and a missing close fails at the wait's own deadline.
    // The wait runs inside the relay object, where the spy resolves it, so the
    // test itself continues in its own I/O context.
    const closeCompletions = new Map<string | undefined, {
      done: Promise<void>;
      complete: () => void;
      reject: (error: unknown) => void;
    }>();
    function closeCompletion(session: string | undefined) {
      let entry = closeCompletions.get(session);
      if (!entry) {
        let complete!: () => void;
        let reject!: (error: unknown) => void;
        const done = new Promise<void>((resolve, rejectDone) => {
          complete = resolve;
          reject = rejectDone;
        });
        // The handler can reject before the waiter attaches or during socket cleanup.
        // Keep the original promise rejected so any waiter receives the same error.
        void done.catch(() => {});
        closeCompletions.set(session, entry = { done, complete, reject });
      }
      return entry;
    }
    const serverClosed = (session: string) => runInDurableObject(stub, async () => {
      let timer: ReturnType<typeof setTimeout> | undefined;
      const deadline = new Promise<never>((_, reject) => {
        timer = setTimeout(() => reject(new Error(`server close not observed for ${session}`)), 5_000);
      });
      try {
        await Promise.race([closeCompletion(session).done, deadline]);
      } finally {
        clearTimeout(timer);
      }
    });
    async function commitList(list: SignedList, agent?: { peer: SocketDriver; session: string }) {
      const { peer, session } = agent ?? await sockets.connect(f.connector);
      peer.socket.send(canonical({ type: "register", list }));
      expect(await peer.closed()).toMatchObject({ code: 4401, reason: "unauthenticated" });
      await serverClosed(session);
    }

    await stub.initializeMailbox({ binding: f.binding, connector: f.connector.device, expires: Date.now() + 10 * M });
    try {
      await runInDurableObject(stub, instance => {
        const close = instance.webSocketClose.bind(instance);
        vi.spyOn(instance, "webSocketClose").mockImplementation(async (socket, ...rest) => {
          const session = (socket.deserializeAttachment() as { session?: string } | null)?.session;
          const completion = closeCompletion(session);
          try {
            await close(socket, ...rest);
          } catch (error) {
            completion.reject(error);
            throw error;
          }
          completion.complete();
        });
      });
      await commitList(f.list);
      const grant = await setPaidCloudPlan(stub);
      await runInDurableObject(stub, instance => {
        Reflect.set(instance, "env", { ...Reflect.get(instance, "env"), UNBOUND_SUPABASE_SECRET_KEY: "synthetic-authority-key" });
      });
      vi.spyOn(globalThis, "fetch").mockImplementation(async () => Response.json([{
        revoked: false,
        cloud_members: { id: grant.member_id, family_id: grant.family_id, revoked: false,
          cloud_subscriptions: { id: grant.family_id, grant_version: grant.grant_version, plan: grant.plan, paid_until: grant.paid_until, revoked_at: 0 } },
      }]));
      const send = vi.spyOn(FcmClient.prototype, "sendServerAlert").mockResolvedValue({
        outcome: "success", messageDispatched: true, ioSettlement: "settled",
      });
      const agent = await sockets.connect(f.connector);
      const phone = await sockets.connect(f.a);
      await stub.setMailboxPushTarget(phone.session, { provider: "fcm", fid: testFid });
      phone.peer.close();
      await phone.peer.closed();
      await serverClosed(phone.session);
      await runInDurableObject(stub, async (instance, state) => {
        expect(instance.getBindingMode()).toBe("e2e_v1");
        for (const { id } of f.list.body.devices) {
          await instance.configureServerAlerts(f.binding, { id, alertEntitled: id === removedId });
        }
        expect(state.storage.kv.get<StoredAlerts>(ALERT_STATE_KEY)?.targets.map(target => target.id))
          .toEqual(f.list.body.devices.map(device => device.id));
        await state.storage.deleteAlarm();
      });
      agent.peer.close();
      await agent.peer.closed();
      await serverClosed(agent.session);
      await tickAlarms(stub, 8);
      expect(send.mock.calls.map(([fid, payload]) => [fid, payload.event])).toEqual([[testFid, "server_offline"]]);
      const recoveryAgent = await sockets.connect(f.connector);
      await tickAlarms(stub, 2);
      expect(send.mock.calls.map(([fid, payload]) => [fid, payload.event])).toEqual([
        [testFid, "server_offline"], [testFid, "server_recovered"],
      ]);
      await runInDurableObject(stub, (_instance, state) => {
        const capped = state.storage.kv.get<StoredAlerts>(ALERT_STATE_KEY)!;
        expect(capped.incident).toBeNull();
        expect(capped.alerted).toEqual([send.mock.calls[0]![1].time]);
        expect(capped.targets.find(target => target.id === removedId)).toEqual({
          id: removedId, alertEntitled: true, reported: false, quietIncident: false, done: true,
        });
        // Carry a live member's durable pre-dispatch evidence into the next alarm.
        capped.targets.find(target => target.id === f.b.device.id)!.job = {
          payload: { binding: f.binding, event: "server_offline", time: capped.next - M },
          due: capped.next - M, expires: capped.next + M, attempted: true,
        };
        state.storage.kv.put(ALERT_STATE_KEY, capped);
      });

      const next = structuredClone(f.list);
      next.body.epoch = 2;
      next.body.previous = await digest(f.C(f.list));
      next.body.devices = next.body.devices.filter(device => device.id !== removedId);
      for (const device of [next.body.connector, ...next.body.devices]) {
        device.key_id = randomHex(16);
        device.enc_key = randomHex(32);
      }
      next.body.devices.push(replacement.device);
      next.body.devices.sort((a, b) => a.id.localeCompare(b.id));
      next.signature = await signature(f.owner.signing, "device-list", { body: next.body, signer: "owner" });
      await commitList(next, recoveryAgent);

      await runInDurableObject(stub, async (instance, state) => {
        const store = new SqlMailboxStorage(state.storage.sql, work => state.storage.transactionSync(work));
        expect(store.get("registry")).toMatchObject({ list: next });
        expect(store.get(`retired:${removedId}`)).toBe(true);
        const before = state.storage.kv.get<StoredAlerts>(ALERT_STATE_KEY)!;
        expect(before.targets).toHaveLength(32);
        const retained = before.targets.filter(target => target.id !== removedId);
        expect(retained).toHaveLength(31);
        const device = { id: replacement.device.id, alertEntitled: false };
        const log = vi.spyOn(console, "log").mockImplementation(() => {});
        const clock = vi.spyOn(Date, "now").mockReturnValue(before.next);
        try {
          await instance.configureServerAlerts(f.binding, device);
          expect(log.mock.calls).toEqual([[JSON.stringify({ code: "server_alert.configured", enabled: false, quiet: false, muted: false })]]);
          expect(state.storage.kv.get<StoredAlerts>(ALERT_STATE_KEY)).toEqual({
            ...before,
            targets: [...retained, { ...device, reported: false, quietIncident: false, done: false }],
          });

          log.mockClear();
          await instance.alarm();
          const blocked = JSON.stringify({ code: "server_alert.blocked", errorCode: "alert_target_ineligible" });
          const alertCalls = log.mock.calls.filter(([message]) => {
            const code = JSON.parse(message)?.code;
            return typeof code === "string" && code.startsWith("server_alert.");
          });
          expect(alertCalls).toEqual([
            [JSON.stringify({ code: "server_alert.timedOut", errorType: "PushDelivery", errorCode: "alert_send_unknown",
              outcome: "abandoned", event: "server_offline" })],
            ...Array.from({ length: 32 }, () => [blocked]),
          ]);
          expect(state.storage.kv.get<StoredAlerts>(ALERT_STATE_KEY)?.next).toBe(before.next + M);
          expect(send).toHaveBeenCalledTimes(2);
        } finally {
          clock.mockRestore();
          log.mockRestore();
        }
      });
    } finally {
      sockets.close();
      await runInDurableObject(stub, (_instance, state) => state.storage.deleteAlarm());
    }
  }, 20_000);

  it("refuses a new Simple target at the cap even with a matching mailbox retirement marker", async () => {
    const { gatewayId, access, stub } = await enrollGateway();
    const removedId = crypto.randomUUID(), id = crypto.randomUUID();
    try {
      await stub.registerDevice({ ...access, deviceId: removedId });
      await stub.configureServerAlerts(gatewayId, { id: removedId, alertEntitled: false });
      expect(await stub.deleteDevice({ ...access, deviceId: removedId })).toBe(true);
      await stub.registerDevice({ ...access, deviceId: id });

      await runInDurableObject(stub, async (instance, state) => {
        expect(instance.getBindingMode()).toBe("legacy");
        const store = new SqlMailboxStorage(state.storage.sql, work => state.storage.transactionSync(work));
        store.put(`retired:${removedId}`, true);
        const capped = state.storage.kv.get<StoredAlerts>(ALERT_STATE_KEY)!;
        const removed = capped.targets[0]!;
        // Simple can accumulate historical alert slots independently of its active device cap.
        capped.targets.push(...Array.from({ length: 31 }, (_, i) => ({ ...removed, id: `historical-${i}` })));
        state.storage.kv.put(ALERT_STATE_KEY, capped);

        await expect(instance.configureServerAlerts(gatewayId, { id, alertEntitled: false })).rejects.toThrow("alert_target_limit");
        expect(state.storage.kv.get(ALERT_STATE_KEY)).toEqual(capped);
      });
    } finally {
      await runInDurableObject(stub, (_instance, state) => state.storage.deleteAlarm());
    }
  });
});

describe("paid server alert policy", () => {
  it("reports after five minutes and recovers once after two stable minutes across eviction", async () => {
    const f = setup(); f.disconnect(); await f.tick(4); expect(f.sent).toEqual([]);
    f.restore(); await f.tick(); expect(f.sent.map(s => s.payload.event)).toEqual(["server_offline"]);
    f.reconnect(); await f.tick(); expect(f.sent).toHaveLength(1);
    await f.tick(4); expect(f.sent.map(s => s.payload.event)).toEqual(["server_offline", "server_recovered"]);
  });
  it("requires three transport misses before stale detection starts its five-minute delay", async () => {
    const f = setup(); f.stale(); await f.tick(7); expect(f.sent).toEqual([]);
    await f.tick(); expect(f.sent[0]?.payload.event).toBe("server_offline");
  });
  it("cancels on reconnect and ignores short sleep/flapping without a recovery notice", async () => {
    const f = setup();
    for (let i = 0; i < 4; i++) { f.disconnect(); await f.tick(4); f.reconnect(); await f.tick(); }
    await f.tick(5); expect(f.sent).toEqual([]);
  });
  it("flapping during recovery does not report the same incident twice", async () => {
    const f = setup(); f.disconnect(); await f.tick(5); f.reconnect(); await f.tick();
    f.disconnect(); await f.tick(7); expect(f.sent).toHaveLength(1);
    f.reconnect(); await f.tick(2); expect(f.sent.map(s => s.payload.event)).toEqual(["server_offline", "server_recovered"]);
  });
  it("caps incidents per server, not per target, in a rolling 24-hour window", async () => {
    const f = setup(); f.alerts.configure("gw-test", { id: "second", alertEntitled: true });
    for (let i = 0; i < 5; i++) { f.disconnect(); await f.tick(5); f.reconnect(); await f.tick(2); }
    expect(f.sent.filter(s => s.payload.event === "server_offline")).toHaveLength(8);
    f.jump(24 * 60 * M); await f.tick(); f.disconnect(); await f.tick(5);
    expect(f.sent.filter(s => s.payload.event === "server_offline")).toHaveLength(10);
  });
  it("free targets never schedule or consume the paid incident budget", async () => {
    const log = vi.spyOn(console, "log"), f = setup(); f.configure(false); f.disconnect(); await f.tick(20);
    expect(f.sent).toEqual([]); expect(f.store.get<{ alerted: number[] }>(ALERT_STATE_KEY)?.alerted).toEqual([]);
    expect(log).toHaveBeenCalledWith(expect.stringContaining("alert_target_ineligible"));
    expect(isAlertEntitled({ id: "gw-test" }, { id: "device", alertEntitled: false })).toBe(false);
  });
  it("rechecks entitlement after quiet hours and before provider dispatch", async () => {
    const f = setup(Date.UTC(2026, 9, 23, 7, 50)); f.configure(true, "UTC"); f.disconnect(); await f.tick(5);
    f.configure(false, "UTC"); await f.tick(10); expect(f.sent).toEqual([]);
  });
  it("keeps a single quiet summary for an outage that ends overnight", async () => {
    const f = setup(Date.UTC(2026, 9, 23, 7, 40)); f.configure(true, "UTC"); f.disconnect(); await f.tick(5);
    f.reconnect(); await f.tick(14); expect(f.sent).toEqual([]);
    f.restore(); await f.tick(2); expect(f.sent.map(s => s.payload.event)).toEqual(["server_outage_summary"]);
    await f.tick(5); expect(f.sent).toHaveLength(1);
  });
  it("summarizes a recovery held by quiet hours after an already reported outage", async () => {
    const f = setup(Date.UTC(2026, 9, 22, 21, 50)); f.configure(true, "UTC");
    f.disconnect(); await f.tick(10); expect(f.sent.map(s => s.payload.event)).toEqual(["server_offline"]);
    f.reconnect(); await f.tick(600);
    expect(f.sent.map(s => s.payload.event)).toEqual(["server_offline", "server_outage_summary"]);
  });
  it("sends one still-offline alert at quiet end without bypass", async () => {
    const f = setup(Date.UTC(2026, 9, 23, 7, 50)); f.configure(true, "UTC"); f.disconnect(); await f.tick(9); expect(f.sent).toEqual([]);
    await f.tick(); expect(f.sent.map(s => s.payload.event)).toEqual(["server_offline"]);
    f.reconnect(); await f.tick(2); expect(f.sent.at(-1)?.payload.event).toBe("server_recovered");
  });
  it("evaluates target-local time including DST and the exact 22:00/08:00 bounds", () => {
    expect(isAlertQuiet("Europe/Zagreb", Date.UTC(2026, 9, 23, 20))).toBe(true);
    expect(isAlertQuiet("Europe/Zagreb", Date.UTC(2026, 9, 23, 6))).toBe(false);
    expect(isAlertQuiet("Europe/Zagreb", Date.UTC(2026, 9, 25, 7))).toBe(false);
    expect(isAlertQuiet("UTC", Date.UTC(2026, 9, 23, 21, 59))).toBe(false);
    expect(() => setup().configure(true, "bad-zone")).toThrow();
  });
  it("suppresses a relay outage and restarts the full wait after health returns", async () => {
    const log = vi.spyOn(console, "log"), f = setup(); f.health(false); f.disconnect(); await f.tick(10); expect(f.sent).toEqual([]);
    f.health(true); await f.tick(4); expect(f.sent).toEqual([]); await f.tick(); expect(f.sent).toHaveLength(1);
    expect(log).toHaveBeenCalledWith(expect.stringContaining("alert_relay_outage"));
  });
  it("does not count a late relay wake as server downtime", async () => {
    const f = setup(); f.disconnect(); f.jump(60 * M); await f.tick(); expect(f.sent).toEqual([]);
    await f.tick(5); expect(f.sent).toHaveLength(1);
  });
  it("fails closed and logs if relay health cannot be read", async () => {
    const log = vi.spyOn(console, "log"), f = setup(); f.host.healthy = async () => { throw Error("private-canary"); };
    f.disconnect(); await f.tick(5); expect(f.sent).toEqual([]);
    expect(log).toHaveBeenCalledWith(expect.stringContaining("alert_health_unavailable"));
    expect(JSON.stringify(log.mock.calls)).not.toContain("private-canary");
    f.host.healthy = async () => true;
    await f.tick(4); expect(f.sent).toEqual([]);
    await f.tick(); expect(f.sent).toHaveLength(1);
  });
  it("keeps unknown dispatches deduplicated across process loss", async () => {
    const log = vi.spyOn(console, "log"), f = setup();
    f.host.send = async () => ({ outcome: "transient", messageDispatched: true, ioSettlement: "unknown" });
    const send = vi.spyOn(f.host, "send"); f.disconnect(); await f.tick(5); f.restore(); await f.tick(5);
    expect(send).toHaveBeenCalledTimes(1); expect(log).toHaveBeenCalledWith(expect.stringContaining("alert_send_unknown"));
  });
  it.each(["server_offline", "server_recovered", "server_outage_summary"] as const)("reconciles a persisted %s attempt after process loss so later incidents can alert", async event => {
    const log = vi.spyOn(console, "log"), f = event === "server_outage_summary"
      ? setup(Date.UTC(2026, 9, 23, 7, 50)) : setup();
    if (event === "server_outage_summary") f.configure(true, "UTC");
    f.disconnect();
    if (event !== "server_offline") { await f.tick(5); f.reconnect(); }
    let checkpoint: unknown;
    f.host.send = vi.fn<AlertHost["send"]>(async (_device, payload) => {
      expect(payload.event).toBe(event);
      // Restore precisely the durable pre-I/O state, without the completion
      // cleanup that a real lost process could never execute.
      checkpoint = f.store.get(ALERT_STATE_KEY);
      return { outcome: "transient", messageDispatched: true, ioSettlement: "unknown" };
    });
    await f.tick(event === "server_recovered" ? 2 : 5);
    expect(checkpoint).toMatchObject({ targets: [{ job: { attempted: true, payload: { event } } }] });
    f.store.put(ALERT_STATE_KEY, checkpoint); f.restore();
    f.host.send = vi.fn<AlertHost["send"]>(async (device, payload, current) => {
      expect(current()).toBe(true); f.sent.push({ device, payload });
      return { outcome: "success", messageDispatched: true, ioSettlement: "settled" };
    });
    await f.tick();
    if (event === "server_offline") f.reconnect();
    await f.tick(2); f.restore();
    f.disconnect(); await f.tick(5);
    expect(f.host.send).toHaveBeenCalledTimes(1);
    expect(f.sent.at(-1)?.payload.event).toBe("server_offline");
    expect(log).toHaveBeenCalledWith(JSON.stringify({ code: "server_alert.timedOut", errorType: "PushDelivery", errorCode: "alert_send_unknown", outcome: "abandoned", event }));
  });
  it("keeps the same retry job and configuration backoff when enabled configuration is reapplied", async () => {
    const f = setup();
    f.host.send = vi.fn<AlertHost["send"]>()
      .mockResolvedValueOnce({ outcome: "configuration", messageDispatched: false, ioSettlement: "settled" })
      .mockResolvedValue({ outcome: "success", messageDispatched: true, ioSettlement: "settled" });
    f.disconnect(); await f.tick(5);
    const checkpoint = f.store.get(ALERT_STATE_KEY);
    f.configure();
    expect(f.store.get(ALERT_STATE_KEY)).toEqual(checkpoint);
    f.restore(); await f.tick(14); expect(f.host.send).toHaveBeenCalledTimes(1);
    await f.tick(); expect(f.host.send).toHaveBeenCalledTimes(2);
    expect(vi.mocked(f.host.send).mock.calls[1]?.[1]).toEqual(vi.mocked(f.host.send).mock.calls[0]?.[1]);
  });
  it("never resends a quiet summary with unknown delivery settlement", async () => {
    const f = setup(Date.UTC(2026, 9, 23, 7, 50)); f.configure(true, "UTC");
    f.disconnect(); await f.tick(5); f.reconnect();
    f.host.send = vi.fn<AlertHost["send"]>(async () => ({ outcome: "transient", messageDispatched: true, ioSettlement: "unknown" }));
    await f.tick(8); f.restore(); await f.tick(2);
    expect(f.host.send).toHaveBeenCalledTimes(1);
  });
  it("keeps in-flight admission and deduplication evidence on identical configuration", async () => {
    const f = setup();
    f.host.send = vi.fn<AlertHost["send"]>(async (_device, _payload, current) => {
      f.configure(); expect(current()).toBe(true);
      return { outcome: "success", messageDispatched: true, ioSettlement: "settled" };
    });
    f.disconnect(); await f.tick(5); f.restore(); await f.tick(2);
    expect(f.host.send).toHaveBeenCalledTimes(1);
    expect(f.store.get(ALERT_STATE_KEY)).toMatchObject({ targets: [{ reported: true }] });
  });
  it("cancels a retained retry immediately on opt-out", async () => {
    const f = setup();
    f.host.send = vi.fn<AlertHost["send"]>(async () => ({ outcome: "configuration", messageDispatched: false, ioSettlement: "settled" }));
    f.disconnect(); await f.tick(5); f.configure(false);
    expect(f.store.get<{ targets: { job?: unknown }[] }>(ALERT_STATE_KEY)?.targets[0]?.job).toBeUndefined();
    f.restore(); await f.tick(20); expect(f.host.send).toHaveBeenCalledTimes(1);
  });
  it("retries only a proved pre-dispatch failure, and cancels it on reconnect", async () => {
    const log = vi.spyOn(console, "log"), f = setup();
    f.host.send = vi.fn<AlertHost["send"]>(async () => ({ outcome: "transient", messageDispatched: false, ioSettlement: "settled" }));
    f.disconnect(); await f.tick(6); expect(f.host.send).toHaveBeenCalledTimes(2);
    f.reconnect(); await f.tick(3); expect(f.host.send).toHaveBeenCalledTimes(2);
    expect(log).toHaveBeenCalledWith(expect.stringContaining("alert_send_retry"));
  });
  it("logs a thrown push sender without leaking its error", async () => {
    const log = vi.spyOn(console, "log"), f = setup(); f.host.send = async () => { throw Error("private-canary"); };
    f.disconnect(); await f.tick(5); expect(log).toHaveBeenCalledWith(expect.stringContaining("alert_send_unknown"));
    expect(JSON.stringify(log.mock.calls)).not.toContain("private-canary");
  });
  it("fences entitlement revoked during async send admission", async () => {
    const f = setup(); f.host.send = async (_device, _payload, current) => {
      f.configure(false); expect(current()).toBe(false);
      return { outcome: "configuration", messageDispatched: false, ioSettlement: "settled" };
    };
    f.disconnect(); await f.tick(5); expect(f.sent).toEqual([]);
  });
  it("drops deleted targets and maintenance-mutes without backlogs", async () => {
    const f = setup(); f.unavailable(); f.disconnect(); await f.tick(8); expect(f.sent).toEqual([]);
    const g = setup(); g.alerts.configure("gw-test", { id: "device", alertEntitled: true }, g.now + 10 * M);
    g.disconnect(); await g.tick(10); expect(g.sent).toEqual([]); await g.tick(5); expect(g.sent).toHaveLength(1);
    g.alerts.clear(); expect(g.alerts.nextAlarm()).toBeNull();
  });
  it("detects five distinct drops without counting repeated reports or renewing the suppression forever", () => {
    let now = Date.now(); const health = new ServerAlertHealth(new MemoryMailboxStorage(), () => now);
    for (let i = 0; i < 4; i++) expect(health.observe(`gw-${i}`, true)).toBe(true);
    expect(health.observe("gw-0", true)).toBe(true); expect(health.observe("gw-4", true)).toBe(false);
    now += 9 * M; expect(health.observe("gw-0", true)).toBe(false);
    now += 2 * M; expect(health.observe("gw-0", true)).toBe(true);
  });
  it("reads pre-alert canonical alarm evidence without losing its old obligations", () => {
    const value = createAlarmEvidence({ accountId: crypto.randomUUID(), accountGeneration: crypto.randomUUID(), gatewayId: "gw-test", gatewayGeneration: crypto.randomUUID() }, Date.now(), true);
    const old = JSON.parse(encodeAlarmEvidence(value)); delete old.plan.serverAlerts;
    expect(readAlarmEvidence(JSON.stringify(old))?.plan.serverAlerts).toEqual({ due: null, count: 0, generation: 0 });
  });
});

it("sends content-free alert payloads using both existing providers and separate collapse keys", async () => {
  const payload: ServerAlertPayload = { binding: "gw-test", event: "server_offline", time: Date.now() };
  const bodies: Record<string, unknown>[] = [];
  const fetcher: typeof fetch = async (input, init) => {
    if (String(input).includes("oauth2")) return Response.json({ access_token: "synthetic", expires_in: 3600 });
    bodies.push(JSON.parse(String(init?.body)));
    return String(input).includes("api.sandbox.push.apple.com") ? new Response(null, { status: 200 }) : Response.json({ name: "accepted" });
  };
  const fcm = new FcmClient({ serviceAccountJson: await serviceAccountJson(), credentialRevision: "1", fetcher });
  expect((await fcm.sendServerAlert(testFid, payload)).outcome).toBe("success");
  expect((bodies[0] as { message: { data: unknown } }).message.data).toEqual({ binding: payload.binding, event: payload.event, time: String(payload.time) });
  const apns = new ApnsClient({ environment: "sandbox", topic: "com.marko.unboundchat", configurationHash: "hash", isCurrent: () => true, fetcher,
    issue: async () => ({ token: "aaa.bbb.ccc", configurationHash: "hash", issuedAt: Date.now(), reuseUntil: Date.now() + 600000 }) });
  expect((await apns.sendServerAlert({ token: "a".repeat(64), environment: "sandbox", topic: "com.marko.unboundchat" }, payload, { expiresAt: Date.now() + M, requestId: crypto.randomUUID() })).outcome).toBe("success");
  expect(bodies[1]).toEqual({ aps: { alert: { title: "UnboundChat" }, sound: "default", "content-available": 1 }, ...payload });
  expect(validServerAlert({ ...payload, content: "private-canary" } as ServerAlertPayload)).toBe(false);
  expect(await wakeCollapseKey(payload, "needs_input")).not.toBe(await wakeCollapseKey({ eventType: "unbound_relay_event", gatewayId: "gw-test", channelId: "channel", eventId: "event", cursor: 1 }, "needs_input"));
});

it("rejects an invalid quiet-hours zone without exposing its value in logs or errors", () => {
  const log = vi.spyOn(console,"log").mockImplementation(() => {});
  expect(() => isAlertQuiet("private-zone-canary",Date.now())).toThrow("invalid_alert_configuration");
  expect(JSON.stringify(log.mock.calls)).toContain("alert_timezone_invalid");
  expect(JSON.stringify(log.mock.calls)).not.toContain("private-zone-canary");
});
