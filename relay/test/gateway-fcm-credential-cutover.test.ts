// SPDX-License-Identifier: MIT
import { runInDurableObject } from "cloudflare:test";
import { afterEach, describe, expect, it, vi } from "vitest";
import type { GatewayRelay } from "../src/gateway-relay";
import type { FcmWakeSender } from "../src/fcm";
import { buildWakePayload } from "../src/push";
import { enrollGateway } from "./helpers";
import { serviceAccountJson, testFid } from "./fcm-test-helpers";

const oauth = "https://oauth2.googleapis.com/token";
const payload = buildWakePayload({ gatewayId: "gateway-1", channelId: "channel-1", eventId: "event-1", sequence: 1 });
function sender(instance: GatewayRelay): FcmWakeSender {
  return Reflect.apply(Reflect.get(instance, "getFcmSender"), instance, []);
}
function barrier() {
  let release = () => {};
  const promise = new Promise<void>(resolve => { release = resolve; });
  return { promise, release };
}
async function withCredentials(instance: GatewayRelay, work: (bindings: object, source: string) => Promise<void>) {
  const bindings = Reflect.get(instance, "env");
  const names = ["FCM_SERVICE_ACCOUNT_JSON", "FCM_CREDENTIAL_REVISION", "FCM_ANDROID_PACKAGE"];
  const before = names.map(name => [name, Reflect.get(bindings, name)] as const);
  const source = await serviceAccountJson();
  Reflect.set(bindings, names[0]!, source);
  Reflect.set(bindings, names[1]!, "1");
  Reflect.set(bindings, names[2]!, "com.marko.unboundchat.staging");
  try { await work(bindings, source); }
  finally { for (const [name, value] of before) Reflect.set(bindings, name, value); }
}

afterEach(() => vi.restoreAllMocks());

describe("gateway FCM credential cutover", () => {
  it("reuses a warm sender only within one snapshot and replaces it on revision change", async () => {
    const g = await enrollGateway();
    await runInDurableObject(g.stub, async instance => withCredentials(instance, async bindings => {
      let oauthCalls = 0;
      vi.spyOn(globalThis, "fetch").mockImplementation(async input => {
        if (String(input) === oauth) {
          oauthCalls++;
          return Response.json({ access_token: "synthetic", expires_in: 3600 });
        }
        return Response.json({ name: "accepted" });
      });
      const first = sender(instance);
      expect(await first.send(testFid, payload)).toMatchObject({ outcome: "success" });
      expect(sender(instance)).toBe(first);
      expect(await first.send(testFid, payload)).toMatchObject({ outcome: "success" });
      expect(oauthCalls).toBe(1);
      Reflect.set(bindings, "FCM_CREDENTIAL_REVISION", "2");
      const second = sender(instance);
      expect(second).not.toBe(first);
      expect(await second.send(testFid, payload)).toMatchObject({ outcome: "success" });
      expect(oauthCalls).toBe(2);
      expect(await first.send(testFid, payload)).toMatchObject({ outcome: "configuration" });
    }));
  });

  it.each(["source", "package"] as const)("requires a new revision after a same-revision %s change, even if reverted", async change => {
    const g = await enrollGateway();
    await runInDurableObject(g.stub, async instance => withCredentials(instance, async (bindings, source) => {
      const fetch = vi.spyOn(globalThis, "fetch").mockImplementation(async input => String(input) === oauth
        ? Response.json({ access_token: "synthetic", expires_in: 3600 }) : Response.json({ name: "accepted" }));
      const first = sender(instance);
      expect(await first.send(testFid, payload)).toMatchObject({ outcome: "success" });
      const field = change === "source" ? "FCM_SERVICE_ACCOUNT_JSON" : "FCM_ANDROID_PACKAGE";
      const before = Reflect.get(bindings, field);
      Reflect.set(bindings, field, change === "source" ? `${source} ` : "com.marko.unboundchat");
      const count = fetch.mock.calls.length;
      expect(await sender(instance).send(testFid, payload)).toMatchObject({ outcome: "configuration" });
      Reflect.set(bindings, field, before);
      expect(await sender(instance).send(testFid, payload)).toMatchObject({ outcome: "configuration" });
      expect(fetch.mock.calls).toHaveLength(count);
      Reflect.set(bindings, "FCM_CREDENTIAL_REVISION", "invalid");
      expect(await sender(instance).send(testFid, payload)).toMatchObject({ outcome: "configuration" });
      Reflect.set(bindings, "FCM_CREDENTIAL_REVISION", "1");
      expect(await sender(instance).send(testFid, payload)).toMatchObject({ outcome: "configuration" });
      expect(fetch.mock.calls).toHaveLength(count);
      Reflect.set(bindings, "FCM_CREDENTIAL_REVISION", "2");
      expect(await sender(instance).send(testFid, payload)).toMatchObject({ outcome: "success" });
    }));
  });

  it.each(["revision", "source", "package"] as const)("fences a held OAuth result against a %s change without another sender acquisition", async change => {
    const g = await enrollGateway();
    await runInDurableObject(g.stub, async instance => withCredentials(instance, async bindings => {
      const entered = barrier(); const held = barrier(); const requests: string[] = [];
      vi.spyOn(globalThis, "fetch").mockImplementation(async input => {
        requests.push(String(input)); entered.release(); await held.promise;
        return Response.json({ access_token: "synthetic", expires_in: 3600 });
      });
      const first = sender(instance);
      const pending = first.send(testFid, payload);
      try {
        await entered.promise;
        if (change === "revision") Reflect.set(bindings, "FCM_CREDENTIAL_REVISION", "2");
        if (change === "source") Reflect.set(bindings, "FCM_SERVICE_ACCOUNT_JSON", `${Reflect.get(bindings, "FCM_SERVICE_ACCOUNT_JSON")} `);
        if (change === "package") Reflect.set(bindings, "FCM_ANDROID_PACKAGE", "com.marko.unboundchat");
      } finally { held.release(); }
      expect(await pending).toMatchObject({ outcome: "configuration" });
      expect(requests).toEqual([oauth]);
      Reflect.set(bindings, "FCM_CREDENTIAL_REVISION", "1");
      expect(await first.send(testFid, payload)).toMatchObject({ outcome: "configuration" });
      expect(requests).toEqual([oauth]);
    }));
  });

  it.each(["success", "permanent_invalid_target"] as const)("does not publish stale provider %s into newer gateway state", async outcome => {
    const g = await enrollGateway(); const deviceId = crypto.randomUUID();
    const device = await g.stub.registerDevice({ ...g.access, deviceId });
    await g.stub.registerPushToken({ ...g.access, deviceId, provider: "fcm", token: testFid });
    if (outcome === "success") {
      await runInDurableObject(g.stub, (_instance, state) => {
        state.storage.sql.exec(
          `INSERT INTO push_terminal_failure_state
           VALUES (?,?,1,2,?,NULL,NULL)`,
          deviceId,
          device.deviceGeneration,
          Date.now(),
        );
      });
      await g.stub.registerPushToken({
        ...g.access,
        deviceId,
        provider: "fcm",
        token: testFid,
      });
    }
    const channel = await g.stub.createChannel({ ...g.access, displayName: "Credential cutover" });
    await runInDurableObject(g.stub, async (instance, state) => state.blockConcurrencyWhile(async () =>
      withCredentials(instance, async bindings => {
        const entered = barrier(); const held = barrier();
        vi.spyOn(globalThis, "fetch").mockImplementation(async input => {
          if (String(input) === oauth) return Response.json({ access_token: "synthetic", expires_in: 3600 });
          entered.release(); await held.promise;
          return outcome === "success" ? Response.json({ name: "accepted" }) : Response.json({
            error: { details: [{ "@type": "type.googleapis.com/google.firebase.fcm.v1.FcmError", errorCode: "UNREGISTERED" }] },
          }, { status: 404 });
        });
        // Use a real incoming send; the owner's own sends no longer queue wakes.
        expect(await Reflect.apply(Reflect.get(instance, "handleOutbound"), instance, ["cutover", {
          op: "send", chat_id: channel.channelId, content: "synthetic",
        }])).toMatchObject({ success: true });
        state.storage.sql.exec("UPDATE push_deliveries SET next_attempt_at=0");
        const pending = instance.alarm(); void pending.catch(() => undefined);
        await entered.promise;
        Reflect.set(bindings, "FCM_CREDENTIAL_REVISION", "2");
        state.storage.sql.exec("UPDATE push_provider_admission SET revision=17, failure_count=7, not_before=?", Date.now() + 600_000);
        const before = state.storage.sql.exec("SELECT * FROM push_provider_admission").toArray();
        const deliveryBefore = state.storage.sql.exec("SELECT * FROM push_deliveries").toArray();
        held.release(); await pending;
        expect(state.storage.sql.exec("SELECT * FROM push_provider_admission").toArray()).toEqual(before);
        expect(state.storage.sql.exec("SELECT * FROM push_deliveries").toArray()).toEqual(deliveryBefore);
        expect(state.storage.sql.exec("SELECT COUNT(*) AS count FROM device_push_registrations").one().count).toBe(1);
        expect(state.storage.sql.exec("SELECT COUNT(*) AS count FROM push_deliveries").one().count).toBe(1);
        if (outcome === "success") {
          expect(state.storage.sql.exec(
            `SELECT failed_target_revision,failed_rows,cleared_at
             FROM push_terminal_failure_state WHERE device_id=?`,
            deviceId,
          ).one()).toEqual({
            failed_target_revision: 1,
            failed_rows: 2,
            cleared_at: null,
          });
        } else {
          expect(state.storage.sql.exec(
            "SELECT COUNT(*) AS count FROM push_terminal_failure_state",
          ).one().count).toBe(0);
        }
        expect(instance.drainOperation({ kind: "gateway", ...g.access })).toMatchObject({ unknown: 0, active: 0 });
        if (outcome === "success") {
          // Actual received-response cancellation settles I/O, while the stale
          // response cannot publish success or authorize credential retirement.
          state.storage.sql.exec("UPDATE push_deliveries SET lease_until=0, lease_id=NULL, next_attempt_at=0");
          state.storage.sql.exec("UPDATE push_provider_admission SET not_before=0");
          await instance.alarm();
          expect(state.storage.sql.exec("SELECT COUNT(*) AS count FROM push_deliveries").one().count).toBe(0);
          expect(state.storage.sql.exec(
            `SELECT clear_target_revision FROM push_terminal_failure_state
             WHERE device_id=?`,
            deviceId,
          ).one()).toEqual({ clear_target_revision: 2 });
          expect(instance.drainOperation({ kind: "gateway", ...g.access })).toMatchObject({ unknown: 0, active: 0 });
        }
      }),
    ));
  });
});
