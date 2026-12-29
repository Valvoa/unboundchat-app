// SPDX-License-Identifier: MIT
import { downgradeFingerprintFixture, legacyFingerprint } from "./fingerprint-legacy-fixture";
import {
  env,
  evictDurableObject,
  runDurableObjectAlarm,
  runInDurableObject,
} from "cloudflare:test";
import { afterEach, describe, expect, it, vi } from "vitest";
import { FcmClient, type FcmSendResult, type FcmWakeSender } from "../src";
import { openOperationalJson, type OperationalIdentity } from "../src/crypto";
import { createDescriptorFrame, stableJson } from "../src/protocol";
import type { WakePayload } from "../src/push";
import { serviceAccountJson } from "./fcm-test-helpers";
import { connectHermes, enrollGateway, withControlledGatewayAlarms, type SocketDriver } from "./helpers";

describe("durable FCM delivery", () => {
  it.each(["oauth","fcm"] as const)("settled %s refusals never accumulate durable unknown holds", async (stage) => {
    const queued = await queuedGateway();
    let oauthCalls=0, messageCalls=0;
    await setSender(queued.gateway,new FcmClient({credentialRevision:"1",serviceAccountJson:await serviceAccountJson(),fetcher:async(input)=>{
      if(String(input)==="https://oauth2.googleapis.com/token") {oauthCalls++;return stage === "oauth" ? new Response(null,{status:503}) : Response.json({access_token:"synthetic",expires_in:3600});}
      messageCalls++;return new Response(null,{status:503});
    }}));
    await enqueueForExplicitAlarm(queued,1);
    for(let i=0;i<260;i++) {
      await runInDurableObject(queued.gateway.stub,(_instance,state)=>{
        state.storage.sql.exec("UPDATE push_provider_admission SET not_before=0");
        state.storage.sql.exec("UPDATE push_deliveries SET next_attempt_at=0,lease_id=NULL,lease_until=0");
      });
      await runAlarm(queued.gateway);
      await runInDurableObject(queued.gateway.stub,(_instance,state)=>{
        expect([...state.storage.kv.list({prefix:"operation-control:v1:object:hold:"})]).toHaveLength(0);
      });
    }
    expect(oauthCalls).toBe(stage === "oauth" ? 260 : 1);expect(messageCalls).toBe(stage === "oauth" ? 0 : 260);
    await setSender(queued.gateway,new FcmClient({credentialRevision:"1",serviceAccountJson:await serviceAccountJson(),fetcher:async(input)=>
      String(input)==="https://oauth2.googleapis.com/token" ? Response.json({access_token:"synthetic",expires_in:3600}) : Response.json({name:"accepted"})}));
    await runInDurableObject(queued.gateway.stub,(_instance,state)=>{
      state.storage.sql.exec("UPDATE push_provider_admission SET not_before=0");
      state.storage.sql.exec("UPDATE push_deliveries SET next_attempt_at=0,lease_id=NULL,lease_until=0");
    });
    await runAlarm(queued.gateway);expect(await deliveryCount(queued.gateway)).toBe(0);
  },30_000);
  it("closes only the original hold after actual late cancellation and then permits retry", async () => {
    const queued=await queuedGateway();
    let release!:()=>void;
    let calls=0;
    const cancelled=new Promise<void>(resolve=>release=resolve);
    const clock = new CancellationClock();
    let settlement: Promise<void> | undefined;
    const client = new FcmClient({credentialRevision:"1",serviceAccountJson:await serviceAccountJson(),requestTimeoutMs:5,cancellationTimer:clock.schedule,fetcher:async(input)=>{
      if(String(input)==="https://oauth2.googleapis.com/token") return Response.json({access_token:"synthetic",expires_in:3600});
      calls++;
      return new Response(new ReadableStream({start(controller){controller.enqueue(new Uint8Array(20_000));},cancel(){return cancelled;}}),{status:503});
    }});
    await setSender(queued.gateway, {
      async send(...args) {
        const result = await client.send(...args);
        settlement = result.whenSettled;
        return result;
      },
    });
    await enqueueForExplicitAlarm(queued,1);
    try {
      await runInDurableObject(queued.gateway.stub, instance => clock.complete(instance.alarm()));
      await runInDurableObject(queued.gateway.stub,(_instance,state)=>{
        expect([...state.storage.kv.list({prefix:"operation-control:v1:object:hold:"})]).toHaveLength(1);
        state.storage.sql.exec("UPDATE push_provider_admission SET not_before=0");
        state.storage.sql.exec("UPDATE push_deliveries SET next_attempt_at=0,lease_id=NULL,lease_until=0");
      });
      await runAlarm(queued.gateway);expect(calls).toBe(1);
      release();
      await runInDurableObject(queued.gateway.stub,async(_instance,state)=>{
        expect(settlement).toBeDefined();
        await settlement;
        expect([...state.storage.kv.list({prefix:"operation-control:v1:object:hold:"})]).toHaveLength(0);
      });
      await setSender(queued.gateway,new FcmClient({credentialRevision:"1",serviceAccountJson:await serviceAccountJson(),fetcher:async(input)=>
        String(input)==="https://oauth2.googleapis.com/token" ? Response.json({access_token:"synthetic",expires_in:3600}) : Response.json({name:"accepted"})}));
      await runInDurableObject(queued.gateway.stub,(_instance,state)=>{
        state.storage.sql.exec("UPDATE push_provider_admission SET not_before=0");
        state.storage.sql.exec("UPDATE push_deliveries SET next_attempt_at=0,lease_id=NULL,lease_until=0");
      });
      await runAlarm(queued.gateway);expect(await deliveryCount(queued.gateway)).toBe(0);
    } finally {release();}
  });
  it("uses the GatewayRelay deployment's staging Android package", async () => {
    const serviceAccountBinding = Object.getOwnPropertyDescriptor(
      env,
      "FCM_SERVICE_ACCOUNT_JSON",
    );
    const packageBinding = Object.getOwnPropertyDescriptor(
      env,
      "FCM_ANDROID_PACKAGE",
    );
    const requestUrls: string[] = [];
    const requestBodies: string[] = [];
    const platformFetch = vi.fn(async (
      input: RequestInfo | URL,
      init?: RequestInit,
    ): Promise<Response> => {
      const request = new Request(input, init);
      requestUrls.push(request.url);
      if (request.url === "https://oauth2.googleapis.com/token") {
        return Response.json({ access_token: "short-lived", expires_in: 3600 });
      }
      requestBodies.push(await request.text());
      return Response.json({ name: "accepted" });
    });
    Reflect.set(env, "FCM_SERVICE_ACCOUNT_JSON", await serviceAccountJson());
    Reflect.set(env, "FCM_ANDROID_PACKAGE", "com.marko.unboundchat.staging");
    vi.stubGlobal("fetch", platformFetch);
    try {
      const gateway = await enrollGateway();
      const channel = await gateway.stub.createChannel({
        ...gateway.access,
        displayName: "Staging sender config",
      });
      const deviceId = crypto.randomUUID();
      await registerFcm(gateway, deviceId, primaryFid);
      await submitHermesReply(gateway, {
        ...gateway.access,
        channelId: channel.channelId,
        clientMessageId: "staging-sender-config",
        text: "content stays out of the generic wake",
      });

      await runAlarm(gateway);

      expect(platformFetch).toHaveBeenCalledTimes(2);
      expect(requestUrls).toEqual([
        "https://oauth2.googleapis.com/token",
        "https://fcm.googleapis.com/v1/projects/test-project/messages:send",
      ]);
      expect(JSON.parse(requestBodies[0]!)).toMatchObject({
        message: {
          android: {
            restricted_package_name: "com.marko.unboundchat.staging",
          },
        },
      });
    } finally {
      vi.unstubAllGlobals();
      restoreEnvBinding("FCM_ANDROID_PACKAGE", packageBinding);
      restoreEnvBinding("FCM_SERVICE_ACCOUNT_JSON", serviceAccountBinding);
    }
  });

  it("real FcmClient keeps a 429 behind the 60 second queue floor", async () => {
    const deliveryTotal = 10;
    const gateway = await enrollGateway();
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Real FCM quota",
    });
    await registerFcm(gateway, crypto.randomUUID(), primaryFid);
    await registerFcm(gateway, crypto.randomUUID(), secondaryFid);
    let fcmCalls = 0;
    const fcmCallTimes: number[] = [];
    const client = new FcmClient({
        credentialRevision: "1",
      serviceAccountJson: await serviceAccountJson(),
      fetcher: async (input) => {
        if (String(input) === "https://oauth2.googleapis.com/token") {
          return Response.json({ access_token: "short-lived", expires_in: 3600 });
        }
        fcmCalls++;
        fcmCallTimes.push(Date.now());
        return new Response(null, { status: 429 });
      },
    });
    await setSender(gateway, client);
    for (let index = 0; index < deliveryTotal / 2; index++) {
      await submitHermesReply(gateway, {
        ...gateway.access,
        channelId: (await gateway.stub.createChannel({ ...gateway.access, displayName: `Quota channel ${index}` })).channelId,
        clientMessageId: `real-fcm-429-${index}`,
        text: "content stays out of provider requests",
      });
    }
    await runAlarm(gateway);

    await runInDurableObject(gateway.stub, (_instance, state) => {
      const admission = readAdmissionFromSql(state.storage.sql);
      expect(admission.failure_count).toBe(1);
      expect(admission.not_before).toBeGreaterThanOrEqual(
        fcmCallTimes[0]! + 60_000,
      );
      // Old jobs can keep their local due time. Make one immediately due to
      // prove that the shared provider floor still guards the whole queue.
      const queued = readDeliveriesFromSql(state.storage.sql).at(-1)!;
      state.storage.sql.exec("UPDATE push_deliveries SET next_attempt_at=0 WHERE event_sequence=? AND device_id=?",queued.event_sequence,queued.device_id);
      const rows = readDeliveriesFromSql(state.storage.sql);
      expect(rows).toHaveLength(deliveryTotal);
      expect(rows.every((row) => row.lease_id === null)).toBe(true);
      expect(rows.at(-1)!.next_attempt_at).toBe(0);
      expect(_instance["projectAlarmPlan"](Date.now()).pushAttempt.due)
        .toBeGreaterThanOrEqual(admission.not_before);
    });
    expect(fcmCalls).toBe(1);

    await submitHermesReply(gateway, {
      ...gateway.access,
      channelId: channel.channelId,
      clientMessageId: "real-fcm-new-while-blocked",
      text: "new content also stays out of provider requests",
    });
    await runAlarm(gateway);
    expect(fcmCalls).toBe(1);

    await runInDurableObject(gateway.stub, (_instance, state) => {
      state.storage.sql.exec(
        "UPDATE push_provider_admission SET not_before = 0, revision = revision + 1",
      );
      state.storage.sql.exec(
        `UPDATE push_deliveries SET next_attempt_at = 0,
             lease_id = NULL, lease_until = 0`,
      );
    });
    await runAlarm(gateway);
    expect(fcmCalls).toBe(2);
    const second = await readAdmission(gateway);
    expect(second.failure_count).toBe(2);
    expect(second.not_before).toBeGreaterThanOrEqual(
      fcmCallTimes[1]! + 120_000,
    );
  });

  it("retains one unknown transport hold without replaying the same wake after restart or expiry", async () => {
    const queued = await queuedGateway();
    let calls = 0;
    const sender = new FcmClient({credentialRevision:"1",serviceAccountJson:await serviceAccountJson(),fetcher:async(input)=>{
      if(String(input)==="https://oauth2.googleapis.com/token") return Response.json({access_token:"synthetic",expires_in:3600});
      calls++; throw new Error("synthetic network failure");
    }});
    await setSender(queued.gateway,sender);
    await enqueueForExplicitAlarm(queued,1);
    for(let index=0;index<5;index++) {
      await runAlarm(queued.gateway);
      await runInDurableObject(queued.gateway.stub,(_instance,state)=>{
        expect([...state.storage.kv.list({prefix:"operation-control:v1:object:hold:"})]).toHaveLength(1);
        const row=readDeliveriesFromSql(state.storage.sql)[0]!;
        expect(row.attempt_count).toBeGreaterThan(0);
        expect(row.next_attempt_at).toBeGreaterThan(Date.now());
        expect(readAdmissionFromSql(state.storage.sql)).toMatchObject({not_before:0,failure_count:0});
        state.storage.sql.exec("UPDATE push_deliveries SET next_attempt_at=0,lease_id=NULL,lease_until=0");
      });
    }
    expect(calls).toBe(1);
    await evictDurableObject(queued.gateway.stub,{webSockets:"close"});
    await setSender(queued.gateway,sender);
    await runAlarm(queued.gateway);
    expect(calls).toBe(1);
    await runInDurableObject(queued.gateway.stub,(_instance,state)=>{
      state.storage.sql.exec("UPDATE app_events SET expires_at=0");
      state.storage.sql.exec("UPDATE push_deliveries SET expires_at=0");
    });
    await runAlarm(queued.gateway);
    await runInDurableObject(queued.gateway.stub,(_instance,state)=>{
      expect([...state.storage.kv.list({prefix:"operation-control:v1:object:hold:"})]).toHaveLength(1);
    });
  });

  it("does not launch FCM after event expiry during registration read", async () => {
    const queued = await queuedGateway();
    let oauthCalls = 0;
    let fcmCalls = 0;
    await setSender(queued.gateway, new FcmClient({
        credentialRevision: "1",
      serviceAccountJson: await serviceAccountJson(),
      fetcher: async (input) => {
        if (String(input) === "https://oauth2.googleapis.com/token") {
          oauthCalls++;
          return Response.json({ access_token: "short-lived", expires_in: 3600 });
        }
        fcmCalls++;
        return Response.json({ name: "accepted" });
      },
    }));
    await enqueueForExplicitAlarm(queued, 1);

    await runInDurableObject(queued.gateway.stub, async (instance, state) => {
      instance.testArmCryptoBarrier("decrypt");
      const alarm = instance.alarm();
      try {
        await instance.testWaitForCryptoBarrier();
        const expiredAt = Date.now() - 1;
        state.storage.sql.exec(
          "UPDATE app_events SET expires_at = ?",
          expiredAt,
        );
        state.storage.sql.exec(
          "UPDATE push_deliveries SET expires_at = ?",
          expiredAt,
        );
      } finally {
        instance.testReleaseCryptoBarrier();
      }
      await alarm;
    });

    expect(oauthCalls).toBe(0);
    expect(fcmCalls).toBe(0);
    expect(await deliveryCount(queued.gateway)).toBe(0);
  });

  it("bounds oversized FCM body when stream cancellation never settles", async () => {
    const queued = await queuedGateway();
    const clock = new CancellationClock();
    const cancellation = cancellationBarrier();
    let fcmCalls = 0;
    await setSender(queued.gateway, new FcmClient({
        credentialRevision: "1",
      serviceAccountJson: await serviceAccountJson(),
      requestTimeoutMs: 5,
      cancellationTimer: clock.schedule,
      fetcher: async (input) => {
        if (String(input) === "https://oauth2.googleapis.com/token") {
          return Response.json({ access_token: "short-lived", expires_in: 3600 });
        }
        fcmCalls++;
        return oversizedResponse(503, "360", () => cancellation.wait);
      },
    }));
    await enqueueForExplicitAlarm(queued, 1);
    const alarm = runAlarm(queued.gateway);

    try {
      await runInDurableObject(queued.gateway.stub, () => clock.complete(alarm));
    } finally {
      cancellation.release();
      await alarm;
    }

    expect(clock.elapsedMs).toBe(5);
    expect(clock.deadlines).toEqual([5]);
    expect(fcmCalls).toBe(1);
    expect((await readAdmission(queued.gateway)).not_before).toBeGreaterThan(
      Date.now() + 5 * 60_000,
    );
  });

  it.each([
    { source: "fcm", status: 429, cancel: "never" },
    { source: "fcm", status: 429, cancel: "reject" },
    { source: "fcm", status: 503, cancel: "never" },
    { source: "fcm", status: 503, cancel: "reject" },
    { source: "oauth", status: 429, cancel: "never" },
    { source: "oauth", status: 429, cancel: "reject" },
    { source: "oauth", status: 503, cancel: "never" },
    { source: "oauth", status: 503, cancel: "reject" },
  ] as const)(
    "bounds oversized $source $status body when cancellation may $cancel",
    async (testCase) => {
      const queued = await queuedGateway();
      const clock = new CancellationClock();
      const cancellation = cancellationBarrier();
      const providerNow = Date.now();
      let oauthCalls = 0;
      let fcmCalls = 0;
      const providerResponse = (): Response => oversizedResponse(
        testCase.status,
        testCase.status === 503 ? "360" : undefined,
        () => testCase.cancel === "never"
          ? cancellation.wait
          : Promise.reject(new Error("synthetic_cancel_rejected")),
      );
      await setSender(queued.gateway, new FcmClient({
        credentialRevision: "1",
        serviceAccountJson: await serviceAccountJson(),
        requestTimeoutMs: 5,
        cancellationTimer: clock.schedule,
        now: () => providerNow,
        fetcher: async (input) => {
          if (String(input) === "https://oauth2.googleapis.com/token") {
            oauthCalls++;
            return testCase.source === "oauth"
              ? providerResponse()
              : Response.json({ access_token: "short-lived", expires_in: 3600 });
          }
          fcmCalls++;
          return providerResponse();
        },
      }));
      await enqueueForExplicitAlarm(queued, 1);
      const alarm = runAlarm(queued.gateway);

      try {
        await runInDurableObject(queued.gateway.stub, () => clock.complete(alarm));
      } finally {
        cancellation.release();
        await alarm;
      }

      const admission = await readAdmission(queued.gateway);
      expect(clock.elapsedMs).toBe(testCase.cancel === "never" ? 5 : 0);
      expect(clock.deadlines).toContain(5);
      expect(oauthCalls).toBe(1);
      expect(fcmCalls).toBe(testCase.source === "fcm" ? 1 : 0);
      expect(admission.failure_count).toBe(1);
      expect(admission.not_before).toBeGreaterThanOrEqual(
        providerNow + (testCase.status === 429 ? 60_000 : 360_000),
      );
    },
  );

  it.each([
    { source: "fcm", status: 429 },
    { source: "fcm", status: 503 },
    { source: "oauth", status: 429 },
    { source: "oauth", status: 503 },
  ] as const)(
    "keeps $source $status retry evidence when timed-out cancellation rejects",
    async (testCase) => {
      const queued = await queuedGateway();
      const clock = new CancellationClock();
      const providerNow = Date.now();
      let oauthCalls = 0;
      let fcmCalls = 0;
      const providerResponse = (): Response => new Response(
        new ReadableStream<Uint8Array>({
          start() {},
          cancel() {
            return Promise.reject(new Error("synthetic_cancel_rejected"));
          },
        }),
        {
          status: testCase.status,
          headers: testCase.status === 503
            ? { "retry-after": "360" }
            : undefined,
        },
      );
      await setSender(queued.gateway, new FcmClient({
        credentialRevision: "1",
        serviceAccountJson: await serviceAccountJson(),
        now: () => providerNow,
        requestTimeoutMs: 5,
        cancellationTimer: clock.schedule,
        fetcher: async (input) => {
          if (String(input) === "https://oauth2.googleapis.com/token") {
            oauthCalls++;
            return testCase.source === "oauth"
              ? providerResponse()
              : Response.json({ access_token: "short-lived", expires_in: 3600 });
          }
          fcmCalls++;
          return providerResponse();
        },
      }));
      await enqueueForExplicitAlarm(queued, 1);

      await runInDurableObject(queued.gateway.stub, instance => clock.complete(instance.alarm()));

      const admission = await readAdmission(queued.gateway);
      expect(clock.elapsedMs).toBe(5);
      expect(clock.deadlines).toContain(5);
      expect(oauthCalls).toBe(1);
      expect(fcmCalls).toBe(testCase.source === "fcm" ? 1 : 0);
      expect(admission.failure_count).toBe(1);
      expect(admission.not_before).toBeGreaterThanOrEqual(
        providerNow + (testCase.status === 429 ? 60_000 : 360_000),
      );
    },
  );

  it("does not send stale device, profile, or token snapshots", async () => {
    for (const action of ["device", "profile", "token"] as const) {
      const queued = await queuedGateway();
      let sendCalls = 0;
      let oauthCalls = 0;
      let fcmCalls = 0;
      const client = new FcmClient({
        credentialRevision: "1",
        serviceAccountJson: await serviceAccountJson(),
        fetcher: async (input) => {
          if (String(input) === "https://oauth2.googleapis.com/token") {
            oauthCalls++;
            return Response.json({ access_token: "short-lived", expires_in: 3600 });
          }
          fcmCalls++;
          return Response.json({ name: "accepted" });
        },
      });
      await setSender(queued.gateway, {
        send: async (fid, payload) => {
          sendCalls++;
          return await client.send(fid, payload);
        },
      });
      await enqueueForExplicitAlarm(queued, 1);
      const admissionBefore = await readAdmission(queued.gateway);

      await runInDurableObject(queued.gateway.stub, async (instance, state) => {
        instance.testArmCryptoBarrier("decrypt");
        const alarm = instance.alarm();
        try {
          await instance.testWaitForCryptoBarrier();
          if (action === "device") {
            await instance.registerDevice({
              ...queued.gateway.access,
              deviceId: queued.deviceId,
            });
          } else if (action === "profile") {
            instance.putCapabilityProfile({
              ...queued.gateway.access,
              deviceId: queued.deviceId,
              deviceGeneration: queued.deviceGeneration,
              expectedRevision: 0,
              capabilities: ["reply_references"],
            });
          } else {
            await instance.registerPushToken({
              ...queued.gateway.access,
              deviceId: queued.deviceId,
              provider: "fcm",
              token: refreshedFid,
            });
          }
          expect(
            readDeliveriesFromSql(state.storage.sql),
            `${action} keeps replacement work while the old read is held`,
          ).toHaveLength(1);
          state.storage.sql.exec(
            "UPDATE push_deliveries SET next_attempt_at = ?",
            Date.now() + 60_000,
          );
        } finally {
          instance.testReleaseCryptoBarrier();
        }
        await alarm;
      });

      expect(sendCalls, action).toBe(0);
      expect(oauthCalls, action).toBe(0);
      expect(fcmCalls, action).toBe(0);
      expect(await readAdmission(queued.gateway), action).toEqual(
        admissionBefore,
      );
      await runInDurableObject(queued.gateway.stub, (_instance, state) => {
        const rows = readDeliveriesFromSql(state.storage.sql);
        expect(rows, action).toHaveLength(1);
        expect(rows[0]!.lease_id, action).toBeNull();
        expect(rows[0]!.next_attempt_at, action).toBeGreaterThan(Date.now());
        state.storage.sql.exec(
          `UPDATE push_deliveries SET next_attempt_at = 0,
               lease_id = NULL, lease_until = 0`,
        );
      });

      await runAlarm(queued.gateway);
      expect(sendCalls, action).toBe(1);
      expect(oauthCalls, action).toBe(1);
      expect(fcmCalls, action).toBe(1);
      expect(await deliveryCount(queued.gateway), action).toBe(0);
    }
  });

  it("does not launch a later batch job after its unsent lease expires", async () => {
    const queued = await queuedGateway();
    vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });
    await withControlledGatewayAlarms(queued.gateway, async (runAlarm) => {
      let firstResponse: ((response: Response) => void) | undefined;
      let firstStarted: (() => void) | undefined;
      const started = new Promise<void>((resolve) => {
        firstStarted = resolve;
      });
      let fcmCalls = 0;
      await setSender(queued.gateway, new FcmClient({
          credentialRevision: "1",
        serviceAccountJson: await serviceAccountJson(),
        requestTimeoutMs: 250,
        fetcher: async (input) => {
          if (String(input) === "https://oauth2.googleapis.com/token") {
            return Response.json({ access_token: "short-lived", expires_in: 3600 });
          }
          fcmCalls++;
          firstStarted!();
          return await new Promise<Response>((resolve) => {
            firstResponse = resolve;
          });
        },
      }));
      await enqueueForExplicitAlarm(queued, 2);

      const snapshot = await runInDurableObject(queued.gateway.stub, async (_instance, state) => {
        const alarm = runAlarm();
        try {
          await started;
          const leased = readDeliveriesFromSql(state.storage.sql);
          expect(leased).toHaveLength(2);
          expect(leased.every((row) => row.lease_id !== null)).toBe(true);
          const activeLease = leased[0]!.lease_id;
          state.storage.sql.exec(
            `UPDATE push_deliveries SET lease_until = ?
             WHERE event_sequence = ? AND device_id = ? AND lease_id = ?`,
            Date.now() - 1,
            leased[1]!.event_sequence,
            leased[1]!.device_id,
            leased[1]!.lease_id,
          );
          expect(
            readDeliveriesFromSql(state.storage.sql)[0]!.lease_id,
          ).toBe(activeLease);
        } finally {
          firstResponse?.(Response.json({ name: "accepted" }));
        }
        await alarm;
        // Read before yielding this alarm turn to another event.
        return { remaining: readDeliveriesFromSql(state.storage.sql), fcmCalls };
      });

      // Force the write a later alarm can make before a separate inspection RPC.
      const laterLease = crypto.randomUUID();
      await runInDurableObject(queued.gateway.stub, (_instance, state) => {
        state.storage.sql.exec(
          "UPDATE push_deliveries SET lease_id = ?, lease_until = ?",
          laterLease, Date.now() + 60_000,
        );
        expect(readDeliveriesFromSql(state.storage.sql)[0]!.lease_id).toBe(laterLease);
      });
      expect(snapshot.fcmCalls).toBe(1);
      expect(snapshot.remaining).toHaveLength(1);
      expect(snapshot.remaining[0]!.lease_id).toBeNull();
    });
  });

  it("removes an already-started job after its lease expires and FCM succeeds", async () => {
    const queued = await queuedGateway();
    vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });
    let releaseResponse: ((response: Response) => void) | undefined;
    const blockedResponse = new Promise<Response>((resolve) => {
      releaseResponse = resolve;
    });
    let markStarted: (() => void) | undefined;
    const sendStarted = new Promise<void>((resolve) => {
      markStarted = resolve;
    });
    let fcmCalls = 0;
    await setSender(queued.gateway, new FcmClient({
        credentialRevision: "1",
      serviceAccountJson: await serviceAccountJson(),
      requestTimeoutMs: 1_000,
      fetcher: async (input) => {
        if (String(input) === "https://oauth2.googleapis.com/token") {
          return Response.json({ access_token: "short-lived", expires_in: 3600 });
        }
        fcmCalls++;
        if (fcmCalls === 1) {
          markStarted!();
          return await blockedResponse;
        }
        return Response.json({ name: "accepted" });
      },
    }));
    await enqueueForExplicitAlarm(queued, 1);

    await runInDurableObject(queued.gateway.stub, async (instance, state) => {
      const alarm = instance.alarm();
      let startedJob: DeliveryRow | undefined;
      try {
        await sendStarted;
        const leased = readDeliveriesFromSql(state.storage.sql);
        expect(leased).toHaveLength(1);
        startedJob = leased[0]!;
        expect(startedJob.lease_id).not.toBeNull();
        const expiredLeaseUntil = Date.now() - 1;
        state.storage.sql.exec(
          `UPDATE push_deliveries SET lease_until = ?
           WHERE event_sequence = ? AND device_id = ? AND lease_id = ?`,
          expiredLeaseUntil,
          startedJob.event_sequence,
          startedJob.device_id,
          startedJob.lease_id,
        );
        expect(readDeliveriesFromSql(state.storage.sql)).toEqual([
          { ...startedJob, lease_until: expiredLeaseUntil },
        ]);
      } finally {
        releaseResponse?.(Response.json({ name: "accepted" }));
        await alarm;
      }

      expect(startedJob).toBeDefined();
      expect(
        readDeliveriesFromSql(state.storage.sql).filter(
          (row) => row.event_sequence === startedJob!.event_sequence &&
            row.device_id === startedJob!.device_id,
        ),
      ).toHaveLength(0);
    });

    await runAlarm(queued.gateway);
    expect(fcmCalls).toBe(1);
  });

  it("does not let a late 429 cross a changed capability profile", async () => {
    const queued = await queuedGateway();
    vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });
    let response: ((value: Response) => void) | undefined;
    let started: (() => void) | undefined;
    const sendStarted = new Promise<void>((resolve) => {
      started = resolve;
    });
    let fcmCalls = 0;
    await setSender(queued.gateway, new FcmClient({
        credentialRevision: "1",
      serviceAccountJson: await serviceAccountJson(),
      requestTimeoutMs: 250,
      fetcher: async (input) => {
        if (String(input) === "https://oauth2.googleapis.com/token") {
          return Response.json({ access_token: "short-lived", expires_in: 3600 });
        }
        fcmCalls++;
        started!();
        return await new Promise<Response>((resolve) => {
          response = resolve;
        });
      },
    }));
    await enqueueForExplicitAlarm(queued, 1);
    const admissionBefore = await readAdmission(queued.gateway);

    await runInDurableObject(queued.gateway.stub, async (instance, state) => {
      const alarm = instance.alarm();
      try {
        await sendStarted;
        instance.putCapabilityProfile({
          ...queued.gateway.access,
          deviceId: queued.deviceId,
          deviceGeneration: queued.deviceGeneration,
          expectedRevision: 0,
          capabilities: ["reply_references"],
        });
        state.storage.sql.exec(
          "UPDATE push_deliveries SET next_attempt_at = ?",
          Date.now() + 60_000,
        );
      } finally {
        response?.(new Response(null, { status: 429 }));
      }
      await alarm;
    });

    expect(fcmCalls).toBe(1);
    expect(await readAdmission(queued.gateway)).toEqual(admissionBefore);
    await runInDurableObject(queued.gateway.stub, (_instance, state) => {
      const rows = readDeliveriesFromSql(state.storage.sql);
      expect(rows).toHaveLength(1);
      expect(rows[0]!.lease_id).toBeNull();
      expect(rows[0]!.next_attempt_at).toBeGreaterThan(Date.now());
    });
  });

  it("resets passed provider admission only after an exact real success", async () => {
    const queued = await queuedGateway();
    let calls = 0;
    await setSender(queued.gateway, new FcmClient({
        credentialRevision: "1",
      serviceAccountJson: await serviceAccountJson(),
      fetcher: async (input) => {
        if (String(input) === "https://oauth2.googleapis.com/token") {
          return Response.json({ access_token: "short-lived", expires_in: 3600 });
        }
        calls++;
        return calls === 1
          ? new Response(null, { status: 429 })
          : Response.json({ name: "accepted" });
      },
    }));
    await enqueueForExplicitAlarm(queued, 1);
    await runAlarm(queued.gateway);
    const failed = await readAdmission(queued.gateway);
    expect(failed.failure_count).toBe(1);

    await runInDurableObject(queued.gateway.stub, (_instance, state) => {
      state.storage.sql.exec(
        `UPDATE push_provider_admission SET not_before = ?
         WHERE provider = 'fcm'`,
        Date.now() - 1,
      );
      state.storage.sql.exec(
        `UPDATE push_deliveries SET next_attempt_at = 0,
             lease_id = NULL, lease_until = 0`,
      );
    });
    await runAlarm(queued.gateway);

    expect(calls).toBe(2);
    expect(await deliveryCount(queued.gateway)).toBe(0);
    expect(await readAdmission(queued.gateway)).toEqual({
      provider: "fcm",
      not_before: 0,
      failure_count: 0,
      revision: failed.revision + 1,
    });
  });

  it.each([
    { name: "delta", retryAfter: "360", expected: "delta" },
    { name: "date", retryAfter: "date", expected: "date" },
    { name: "missing", retryAfter: undefined, expected: "local" },
    { name: "invalid signed", retryAfter: "-1", expected: "local" },
    {
      name: "invalid calendar",
      retryAfter: "Sun, 31 Feb 2026 12:00:00 GMT",
      expected: "local",
    },
    { name: "past", retryAfter: "past", expected: "local" },
    { name: "overflow", retryAfter: "9".repeat(200), expected: "maximum" },
    { name: "stalled body", retryAfter: "420", expected: "stalled" },
    { name: "unreadable body", retryAfter: "450", expected: "unreadable" },
  ])("keeps real FCM 503 $name retry evidence", async (testCase) => {
    const providerNow = Date.now();
    const retryAfter = testCase.retryAfter === "date"
      ? new Date(providerNow + 10 * 60_000).toUTCString()
      : testCase.retryAfter === "past"
      ? new Date(providerNow - 60_000).toUTCString()
      : testCase.retryAfter;
    const result = await queueRealRetry({
      now: providerNow,
      response: () => new Response(
        testCase.expected === "stalled"
          ? new ReadableStream({ start() {} })
          : testCase.expected === "unreadable"
          ? new ReadableStream({
              start(controller) {
                controller.error(new Error("synthetic unreadable body"));
              },
            })
          : "{malformed optional body",
        {
          status: 503,
          headers: retryAfter === undefined
            ? undefined
            : { "retry-after": retryAfter },
        },
      ),
      requestTimeoutMs: 5,
    });

    expect(result.fcmCalls).toBe(1);
    expect(result.admission.failure_count).toBe(1);
    if (testCase.expected === "delta") {
      expect(result.admission.not_before).toBe(providerNow + 360_000);
    } else if (testCase.expected === "date") {
      expect(result.admission.not_before).toBe(Date.parse(retryAfter!));
    } else if (testCase.expected === "maximum") {
      expect(result.admission.not_before).toBe(Number.MAX_SAFE_INTEGER);
    } else if (testCase.expected === "stalled") {
      expect(result.admission.not_before).toBe(providerNow + 420_000);
      expect(result.elapsedMs).toBe(5);
    } else if (testCase.expected === "unreadable") {
      expect(result.admission.not_before).toBe(providerNow + 450_000);
    } else {
      expect(result.admission.not_before).toBeGreaterThanOrEqual(
        result.providerCallAt + 1_000,
      );
      expect(result.admission.not_before).toBeLessThan(
        result.providerCallAt + 5_000,
      );
    }
  });

  it.each([
    { status: 429, retryAfter: undefined, floor: 60_000, body: "stalled" },
    { status: 503, retryAfter: "360", floor: 360_000, body: "stalled" },
    { status: 503, retryAfter: "420", floor: 420_000, body: "malformed" },
    { status: 503, retryAfter: "450", floor: 450_000, body: "unreadable" },
  ])("keeps OAuth $status $body body evidence", async (testCase) => {
    const providerNow = Date.now();
    const result = await queueRealRetry({
      now: providerNow,
      oauthResponse: () => new Response(
        testCase.body === "stalled"
          ? new ReadableStream({ start() {} })
          : testCase.body === "unreadable"
          ? new ReadableStream({
              start(controller) {
                controller.error(new Error("synthetic unreadable body"));
              },
            })
          : "{malformed optional body",
        {
          status: testCase.status,
          headers: testCase.retryAfter === undefined
            ? undefined
            : { "retry-after": testCase.retryAfter },
        },
      ),
      requestTimeoutMs: 5,
    });

    expect(result.fcmCalls).toBe(0);
    expect(result.oauthCalls).toBe(1);
    expect(result.elapsedMs).toBe(testCase.body === "stalled" ? 5 : 0);
    expect(result.admission.not_before).toBeGreaterThanOrEqual(
      testCase.retryAfter === undefined
        ? result.providerCallAt + testCase.floor
        : providerNow + testCase.floor,
    );
  });

  it("expires a job before a valid long provider deadline without an early send", async () => {
    const providerNow = Date.now();
    const deadline = providerNow + 10 * 60_000;
    let fcmCalls = 0;
    const gateway = await queuedGateway();
    await setSender(gateway.gateway, new FcmClient({
        credentialRevision: "1",
      serviceAccountJson: await serviceAccountJson(),
      now: () => providerNow,
      fetcher: async (input) => {
        if (String(input) === "https://oauth2.googleapis.com/token") {
          return Response.json({ access_token: "short-lived", expires_in: 3600 });
        }
        fcmCalls++;
        return new Response(null, {
          status: 503,
          headers: { "retry-after": new Date(deadline).toUTCString() },
        });
      },
    }));
    const jobExpiry = Date.now() + 5_000;
    await enqueueForExplicitAlarm(gateway, 1, jobExpiry);

    await runAlarm(gateway.gateway);

    expect(fcmCalls).toBe(1);
    expect((await readAdmission(gateway.gateway)).not_before).toBe(
      Math.floor(deadline / 1_000) * 1_000,
    );
    await runInDurableObject(gateway.gateway.stub, async (_instance, state) => {
      const delivery = readDeliveriesFromSql(state.storage.sql)[0]!;
      expect(delivery.next_attempt_at).toBe(jobExpiry);
      expect(await state.storage.getAlarm()).toBe(jobExpiry);
      state.storage.sql.exec(
        "UPDATE push_deliveries SET next_attempt_at = 0",
      );
    });
    await runAlarm(gateway.gateway);
    expect(fcmCalls).toBe(1);
    await runInDurableObject(gateway.gateway.stub, (_instance, state) => {
      state.storage.sql.exec(
        "UPDATE push_deliveries SET expires_at = ?",
        Date.now() - 1,
      );
    });
    await runAlarm(gateway.gateway);
    expect(await deliveryCount(gateway.gateway)).toBe(0);
    expect(fcmCalls).toBe(1);
  });

  it.each([
    { later: "shorter failure", expectedFailures: 2 },
    { later: "stale success", expectedFailures: 1 },
  ])("does not let a $later reduce newer provider evidence", async (testCase) => {
    const queued = await queuedGateway();
    const providerNow = Date.now();
    const longDeadline = providerNow + 10 * 60_000;
    let firstResolve: ((response: Response) => void) | undefined;
    let secondResolve: ((response: Response) => void) | undefined;
    let firstStartedResolve: (() => void) | undefined;
    let secondStartedResolve: (() => void) | undefined;
    const firstStarted = new Promise<void>((resolve) => {
      firstStartedResolve = resolve;
    });
    const secondStarted = new Promise<void>((resolve) => {
      secondStartedResolve = resolve;
    });
    let calls = 0;
    await setSender(queued.gateway, new FcmClient({
        credentialRevision: "1",
      serviceAccountJson: await serviceAccountJson(),
      now: () => providerNow,
      fetcher: async (input) => {
        if (String(input) === "https://oauth2.googleapis.com/token") {
          return Response.json({ access_token: "short-lived", expires_in: 3600 });
        }
        calls++;
        if (calls === 1) {
          firstStartedResolve!();
          return await new Promise<Response>((resolve) => {
            firstResolve = resolve;
          });
        }
        secondStartedResolve!();
        return await new Promise<Response>((resolve) => {
          secondResolve = resolve;
        });
      },
    }));
    await enqueueForExplicitAlarm(queued, 9);

    await runInDurableObject(queued.gateway.stub, async (instance) => {
      const firstAlarm = instance.alarm();
      await firstStarted;
      const secondAlarm = instance.alarm();
      await secondStarted;
      firstResolve!(new Response(null, {
        status: 503,
        headers: { "retry-after": new Date(longDeadline).toUTCString() },
      }));
      await firstAlarm;
      secondResolve!(testCase.later === "stale success"
        ? Response.json({ name: "accepted" })
        : new Response(null, {
            status: 503,
            headers: { "retry-after": "1" },
          }));
      await secondAlarm;
    });

    const admission = await readAdmission(queued.gateway);
    expect(calls).toBe(2);
    expect(admission.failure_count).toBe(testCase.expectedFailures);
    expect(admission.not_before).toBe(Math.floor(longDeadline / 1_000) * 1_000);
  });

  it.each(["renewal", "revoke", "reset"] as const)(
    "does not let a late real FCM failure cross a device %s fence",
    async (action) => {
      const queued = await queuedGateway();
      let responseResolve: ((response: Response) => void) | undefined;
      let startedResolve: (() => void) | undefined;
      const started = new Promise<void>((resolve) => {
        startedResolve = resolve;
      });
      await setSender(queued.gateway, new FcmClient({
        credentialRevision: "1",
        serviceAccountJson: await serviceAccountJson(),
        fetcher: async (input) => {
          if (String(input) === "https://oauth2.googleapis.com/token") {
            return Response.json({ access_token: "short-lived", expires_in: 3600 });
          }
          startedResolve!();
          return await new Promise<Response>((resolve) => {
            responseResolve = resolve;
          });
        },
      }));
      await enqueueForExplicitAlarm(queued, 1);
      const before = await readAdmission(queued.gateway);

      await runInDurableObject(queued.gateway.stub, async (instance) => {
        const alarm = instance.alarm();
        await started;
        if (action === "renewal") {
          await instance.registerDevice({
            ...queued.gateway.access,
            deviceId: queued.deviceId,
          });
        } else if (action === "revoke") {
          await instance.revokePushToken({
            ...queued.gateway.access,
            deviceId: queued.deviceId,
          });
        } else {
          expect(await instance.purge(queued.gateway.access)).toBe(true);
        }
        responseResolve!(new Response(null, { status: 429 }));
        await alarm;
      });

      if (action === "reset") {
        await runInDurableObject(queued.gateway.stub, (_instance, state) => {
          expect(
            state.storage.sql
              .exec<{ count: number }>(
                "SELECT COUNT(*) AS count FROM push_provider_admission",
              )
              .one().count,
          ).toBe(0);
        });
      } else {
        expect(await readAdmission(queued.gateway)).toEqual(before);
        expect(await deliveryCount(queued.gateway)).toBe(
          action === "renewal" ? 1 : 0,
        );
      }
    },
  );

  it("keeps provider admission through renewal, rotation, restart, and device deletion", async () => {
    const queued = await queuedGateway();
    let fcmCalls = 0;
    await setSender(queued.gateway, new FcmClient({
        credentialRevision: "1",
      serviceAccountJson: await serviceAccountJson(),
      fetcher: async (input) => {
        if (String(input) === "https://oauth2.googleapis.com/token") {
          return Response.json({ access_token: "short-lived", expires_in: 3600 });
        }
        fcmCalls++;
        return new Response(null, { status: 429 });
      },
    }));
    await enqueueForExplicitAlarm(queued, 1);
    await runAlarm(queued.gateway);
    const saved = await readAdmission(queued.gateway);
    expect(saved.failure_count).toBe(1);

    await queued.gateway.stub.registerDevice({
      ...queued.gateway.access,
      deviceId: queued.deviceId,
    });
    expect(await readAdmission(queued.gateway)).toEqual(saved);
    await queued.gateway.stub.registerPushToken({
      ...queued.gateway.access,
      deviceId: queued.deviceId,
      provider: "fcm",
      token: refreshedFid,
    });
    expect(await readAdmission(queued.gateway)).toEqual(saved);

    await evictDurableObject(queued.gateway.stub, { webSockets: "close" });
    const restarted = {
      ...queued.gateway,
      stub: env.GATEWAY_RELAY.getByName(queued.gateway.gatewayId),
    };
    let restartedSends = 0;
    await setSender(restarted, {
      send: async () => {
        restartedSends++;
        return { outcome: "success", ioSettlement: "settled", messageDispatched: true };
      },
    });
    await runInDurableObject(restarted.stub, (_instance, state) => {
      state.storage.sql.exec(
        `UPDATE push_deliveries SET next_attempt_at = 0,
             lease_id = NULL, lease_until = 0`,
      );
    });
    await runAlarm(restarted);
    expect(restartedSends).toBe(0);
    expect(await readAdmission(restarted)).toEqual(saved);
    expect(fcmCalls).toBe(1);
    expect(
      await restarted.stub.testReadPushRegistration({
        ...restarted.access,
        deviceId: queued.deviceId,
      }),
    ).toMatchObject({ token: refreshedFid, tokenRevision: 2 });
    expect(await deliveryCount(restarted)).toBe(1);

    expect(await restarted.stub.deleteDevice({
      ...restarted.access,
      deviceId: queued.deviceId,
    })).toBe(true);
    expect(await readAdmission(restarted)).toEqual(saved);
  });

  it("backfills an unacknowledged event when FCM registers late", async () => {
    const gateway = await enrollGateway();
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Late registration",
    });
    const deviceId = crypto.randomUUID();
    await gateway.stub.registerDevice({ ...gateway.access, deviceId });
    const submitted = await submitHermesReply(gateway, {
      ...gateway.access,
      channelId: channel.channelId,
      clientMessageId: "before-fid",
      text: "content created before the FID exists",
    });
    expect(await deliveryCount(gateway)).toBe(0);

    await gateway.stub.registerPushToken({
      ...gateway.access,
      deviceId,
      provider: "fcm",
      token: primaryFid,
    });

    expect(await deliveryCount(gateway)).toBe(1);
    expect(
      await gateway.stub.readEvents({
        ...gateway.access,
        deviceId,
        afterCursor: 0,
      }),
    ).toMatchObject({ events: [{ sequence: submitted.sequence }] });
  });

  it("creates independent wakes and one device ACK leaves the other alone", async () => {
    const gateway = await enrollGateway();
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Two devices",
    });
    const firstDevice = crypto.randomUUID();
    const secondDevice = crypto.randomUUID();
    await registerFcm(gateway, firstDevice, primaryFid);
    await registerFcm(gateway, secondDevice, secondaryFid);
    const sends: Array<{ fid: string; payload: WakePayload }> = [];
    await setSender(gateway, {
      send: async (fid, payload) => {
        sends.push({ fid, payload });
        return { outcome: "transient", ioSettlement: "settled", messageDispatched: true };
      },
    });

    const submitted = await submitHermesReply(gateway, {
      ...gateway.access,
      channelId: channel.channelId,
      clientMessageId: "private-sentinel",
      text: "sentinel private chat text",
    });
    expect(await deliveryCount(gateway)).toBe(2);
    await runAlarm(gateway);

    expect(sends.map((send) => send.fid).sort()).toEqual([
      primaryFid,
      secondaryFid,
    ]);
    expect(JSON.stringify(sends)).not.toContain("sentinel private chat text");
    await gateway.stub.acknowledge({
      ...gateway.access,
      deviceId: firstDevice,
      throughCursor: submitted.sequence,
    });
    expect(await deliveryCount(gateway)).toBe(1);
    expect(
      await gateway.stub.readEvents({
        ...gateway.access,
        deviceId: secondDevice,
        afterCursor: 0,
      }),
    ).toMatchObject({ events: [{ sequence: submitted.sequence }] });
  });

  it("retries transient work and an expired process-death lease", async () => {
    const gateway = await enrollGateway();
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Retry",
    });
    const deviceId = crypto.randomUUID();
    await registerFcm(gateway, deviceId, primaryFid);
    const outcomes: FcmSendResult[] = [
      { outcome: "transient", ioSettlement: "settled", messageDispatched: true },
      { outcome: "success", ioSettlement: "settled", messageDispatched: true },
      { outcome: "success", ioSettlement: "settled", messageDispatched: true },
    ];
    await setSender(gateway, {
      send: async () => outcomes.shift()!,
    });

    await submitHermesReply(gateway, {
      ...gateway.access,
      channelId: channel.channelId,
      clientMessageId: "retry-once",
      text: "retry content",
    });
    await runAlarm(gateway);
    await runInDurableObject(gateway.stub, (_instance, state) => {
      const row = state.storage.sql
        .exec<{ attempt_count: number }>(
          "SELECT attempt_count FROM push_deliveries",
        )
        .one();
      expect(row.attempt_count).toBe(1);
      state.storage.sql.exec(
        "UPDATE push_deliveries SET next_attempt_at = ?",
        Date.now() - 1,
      );
    });
    await runAlarm(gateway);
    expect(await deliveryCount(gateway)).toBe(0);

    const leased = await submitHermesReply(gateway, {
      ...gateway.access,
      channelId: channel.channelId,
      clientMessageId: "expired-lease",
      text: "second content",
    });
    await runInDurableObject(gateway.stub, (_instance, state) => {
      state.storage.sql.exec(
        `UPDATE push_deliveries SET lease_id = 'dead-process',
             lease_until = ?, next_attempt_at = ?`,
        Date.now() - 1,
        Date.now() - 1,
      );
    });
    await evictDurableObject(gateway.stub, { webSockets: "close" });
    const freshStub = env.GATEWAY_RELAY.getByName(gateway.gatewayId);
    const restarted = { ...gateway, stub: freshStub };
    await setSender(restarted, { send: async () => outcomes.shift()! });
    expect(await runDurableObjectAlarm(freshStub)).toBe(true);
    expect(await deliveryCount(restarted)).toBe(0);
    const replay = await freshStub.readEvents({
      ...gateway.access,
      deviceId,
      afterCursor: 0,
    });
    expect(replay.events.map((event) => event.sequence)).toContain(
      leased.sequence,
    );
  });

  it("restores a missing alarm when a durable enqueue is retried", async () => {
    const gateway = await enrollGateway();
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Enqueue recovery",
    });
    const deviceId = crypto.randomUUID();
    await registerFcm(gateway, deviceId, primaryFid);
    const input = {
      ...gateway.access,
      channelId: channel.channelId,
      clientMessageId: "crash-window",
      text: "content remains in the encrypted event",
    };
    const submitted = await gateway.stub.submitUserMessage(input);
    await runInDurableObject(gateway.stub, async (instance, state) => {
      await state.storage.deleteAlarm();
      expect(await state.storage.getAlarm()).toBeNull();
      expect(await instance.submitUserMessage(input)).toEqual(submitted);
      expect(await state.storage.getAlarm()).not.toBeNull();
    });
  });

  it("does not let an old permanent result erase a refreshed target", async () => {
    const gateway = await enrollGateway();
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Refresh fence",
    });
    const deviceId = crypto.randomUUID();
    await registerFcm(gateway, deviceId, primaryFid);
    let startSend: (() => void) | undefined;
    let finishSend: ((result: FcmSendResult) => void) | undefined;
    const started = new Promise<void>((resolve) => {
      startSend = resolve;
    });
    const finished = new Promise<FcmSendResult>((resolve) => {
      finishSend = resolve;
    });
    let sendCount = 0;
    await setSender(gateway, {
      send: async () => {
        sendCount++;
        if (sendCount > 1) return { outcome: "transient", ioSettlement: "settled", messageDispatched: true };
        startSend!();
        return await finished;
      },
    });
    await submitHermesReply(gateway, {
      ...gateway.access,
      channelId: channel.channelId,
      clientMessageId: "refresh-race",
      text: "refresh content",
    });

    await runInDurableObject(gateway.stub, async (instance) => {
      const alarm = instance.alarm();
      await started;
      await instance.registerPushToken({
        ...gateway.access,
        deviceId,
        provider: "fcm",
        token: refreshedFid,
      });
      finishSend!({ outcome: "permanent_invalid_target", ioSettlement: "settled", messageDispatched: true });
      await alarm;
    });

    expect(
      await gateway.stub.testReadPushRegistration({
        ...gateway.access,
        deviceId,
      }),
    ).toMatchObject({ token: refreshedFid, tokenRevision: 2 });
    expect(await deliveryCount(gateway)).toBe(1);
    await setSender(gateway, { send: async () => ({ outcome: "success", ioSettlement: "settled", messageDispatched: true }) });
    await runInDurableObject(gateway.stub, (_instance, state) => {
      state.storage.sql.exec(
        "UPDATE push_deliveries SET next_attempt_at = ?",
        Date.now() - 1,
      );
    });
    await runAlarm(gateway);
    expect(await deliveryCount(gateway)).toBe(0);
    await runInDurableObject(gateway.stub, (_instance, state) => {
      expect(state.storage.sql.exec(
        "SELECT COUNT(*) AS count FROM push_terminal_failure_state",
      ).one()).toEqual({ count: 0 });
    });
  });

  it("revoke wins an in-flight result and removes pending wakes", async () => {
    const gateway = await enrollGateway();
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Revoke fence",
    });
    const deviceId = crypto.randomUUID();
    await registerFcm(gateway, deviceId, primaryFid);
    let startSend: (() => void) | undefined;
    let finishSend: ((result: FcmSendResult) => void) | undefined;
    const started = new Promise<void>((resolve) => {
      startSend = resolve;
    });
    const finished = new Promise<FcmSendResult>((resolve) => {
      finishSend = resolve;
    });
    await setSender(gateway, {
      send: async () => {
        startSend!();
        return await finished;
      },
    });
    await submitHermesReply(gateway, {
      ...gateway.access,
      channelId: channel.channelId,
      clientMessageId: "revoke-race",
      text: "revoke content",
    });

    await runInDurableObject(gateway.stub, async (instance) => {
      const alarm = instance.alarm();
      await started;
      await instance.revokePushToken({ ...gateway.access, deviceId });
      finishSend!({ outcome: "success", ioSettlement: "settled", messageDispatched: true });
      await alarm;
    });

    expect(await deliveryCount(gateway)).toBe(0);
    expect(
      await gateway.stub.testReadPushRegistration({ ...gateway.access, deviceId }),
    ).toBeNull();
  });

  it("keeps work when Firebase config is missing and upgrades real v5", async () => {
    const gateway = await enrollGateway();
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Configuration",
    });
    const deviceId = crypto.randomUUID();
    await registerFcm(gateway, deviceId, primaryFid);
    await submitHermesReply(gateway, {
      ...gateway.access,
      channelId: channel.channelId,
      clientMessageId: "config-retry",
      text: "config content",
    });
    await runAlarm(gateway);
    expect(await deliveryCount(gateway)).toBe(1);

    await runInDurableObject(gateway.stub, async (_instance, state) => {
      // This historical fixture now carries an incoming stock reply.
      const contentHash = await legacyFingerprint(gateway.access, "message_content", "config content");
      const actionHash = await legacyFingerprint(gateway.access, "outbound_action", stableJson({
        op: "send", chat_id: channel.channelId, message_id: "config-retry", content: "config content",
      }));
      state.storage.sql.exec("UPDATE messages SET content_hash=?,fingerprint_key_version=0", contentHash);
      state.storage.sql.exec("UPDATE outbound_requests SET fingerprint_hash=?,fingerprint_key_version=0", actionHash);
      await downgradeFingerprintFixture(state);
      // A true v5 fixture carries legacy bytes, not a v2 envelope with its tags removed.
      const meta=state.storage.sql.exec<{ credential_revision:number; credential_format_version:1|2;credential_key_version:number;credential_nonce:ArrayBuffer;credential_ciphertext:ArrayBuffer }>("SELECT * FROM gateway_meta").one();
      const device=state.storage.sql.exec<{ device_generation:string }>("SELECT device_generation FROM devices WHERE device_id=?",deviceId).one();
      for(const [table,prefix,identity] of [
        ["gateway_meta","credential",{purpose:"active_gateway",accountId:gateway.accountId,accountGeneration:gateway.access.accountGeneration,objectId:gateway.gatewayId,generation:gateway.access.gatewayGeneration,revision:meta.credential_revision}],
        ["device_push_registrations","token",{purpose:"device_push",accountId:gateway.accountId,accountGeneration:gateway.access.accountGeneration,objectId:`${gateway.gatewayId}:${deviceId}`,generation:`${gateway.access.gatewayGeneration}:${device.device_generation}`,revision:1}],
      ] as const) {
        const row=state.storage.sql.exec<{format:1|2;version:number;nonce:ArrayBuffer;ciphertext:ArrayBuffer}>(`SELECT ${prefix}_format_version AS format,${prefix}_key_version AS version,${prefix}_nonce AS nonce,${prefix}_ciphertext AS ciphertext FROM ${table}`).one();
        const payload=await openOperationalJson({formatVersion:row.format,keyVersion:row.version,nonce:row.nonce,ciphertext:row.ciphertext},identity,env);
        const legacy=await legacyPushMigrationFixture(payload,identity);
        state.storage.sql.exec(`UPDATE ${table} SET ${prefix}_nonce=?,${prefix}_ciphertext=?`,legacy.nonce,legacy.ciphertext);
        state.storage.sql.exec(`ALTER TABLE ${table} DROP COLUMN ${prefix}_format_version`);
        state.storage.sql.exec(`ALTER TABLE ${table} DROP COLUMN ${prefix}_key_version`);
      }
      state.storage.sql.exec("DROP TABLE push_deliveries");
      state.storage.sql.exec("DROP TABLE push_provider_admission");
      for (const column of [
        "account_id",
        "account_generation",
        "operation_id",
      ]) {
        state.storage.sql.exec(
          `ALTER TABLE gateway_tombstones DROP COLUMN ${column}`,
        );
      }
      state.storage.sql.exec("DELETE FROM _sql_schema_migrations");
      state.storage.sql.exec(
        `INSERT INTO _sql_schema_migrations (version, applied_at)
         VALUES (5, ?)`,
        Date.now(),
      );
    });
    await evictDurableObject(gateway.stub, { webSockets: "close" });
    const fresh = {
      ...gateway,
      stub: env.GATEWAY_RELAY.getByName(gateway.gatewayId),
    };
    await runInDurableObject(fresh.stub, (_instance, state) => {
      expect(
        state.storage.sql
          .exec<{ version: number }>(
            "SELECT MAX(version) AS version FROM _sql_schema_migrations",
          )
          .one().version,
      ).toBe(19);
      expect(
        state.storage.sql
          .exec<{ count: number }>("SELECT COUNT(*) AS count FROM channels")
          .one().count,
      ).toBe(1);
      expect(
        state.storage.sql
          .exec<{ count: number }>(
            `SELECT COUNT(*) AS count FROM sqlite_master
             WHERE type = 'table' AND name = 'push_provider_admission'`,
          )
          .one().count,
      ).toBe(1);
      expect(
        state.storage.sql
          .exec<{ count: number }>(
            `SELECT COUNT(*) AS count FROM sqlite_master
             WHERE type = 'table' AND name = 'push_deliveries'`,
          )
          .one().count,
      ).toBe(1);
      expect(
        state.storage.sql
          .exec<{ count: number }>(
            "SELECT COUNT(*) AS count FROM push_deliveries",
          )
          .one().count,
      ).toBe(1);
    });
    await runAlarm(fresh);
    expect(await deliveryCount(fresh)).toBe(1);
  });

  it("groups a configuration backoff instead of churning each delivery", async () => {
    const deliveryTotal = 12;
    const messageTotal = deliveryTotal / 2;
    const configurationRetryFloorMs = 10 * 60_000;
    const gateway = await enrollGateway();
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Grouped configuration",
    });
    await registerFcm(gateway, crypto.randomUUID(), primaryFid);
    await registerFcm(gateway, crypto.randomUUID(), secondaryFid);
    await runInDurableObject(gateway.stub, (_instance, state) => {
      state.storage.sql.exec(
        `UPDATE push_provider_admission SET not_before = ?,
             revision = revision + 1 WHERE provider = 'fcm'`,
        Date.now() + 60_000,
      );
    });
    let sends = 0;
    await setSender(gateway, {
      send: async () => {
        sends++;
        return { outcome: "configuration", ioSettlement: "settled", messageDispatched: true };
      },
    });
    for (let index = 0; index < messageTotal; index++) {
      await submitHermesReply(gateway, {
        ...gateway.access,
        channelId: (await gateway.stub.createChannel({ ...gateway.access, displayName: `Config channel ${index}` })).channelId,
        clientMessageId: `configuration-${index}`,
        text: `configuration content ${index}`,
      });
    }
    await runInDurableObject(gateway.stub, (_instance, state) => {
      state.storage.sql.exec(
        `UPDATE push_provider_admission SET not_before = 0, failure_count = 0,
             revision = revision + 1 WHERE provider = 'fcm'`,
      );
      state.storage.sql.exec(
        `UPDATE push_deliveries SET next_attempt_at = ?,
             lease_id = NULL, lease_until = 0`,
        Date.now() - 1,
      );
      const protectedDelivery = readDeliveriesFromSql(state.storage.sql)[0]!;
      state.storage.sql.exec(
        `UPDATE push_deliveries SET lease_id = 'unknown-in-flight',
             lease_until = ? WHERE event_sequence = ? AND device_id = ?`,
        Date.now() + 60_000,
        protectedDelivery.event_sequence,
        protectedDelivery.device_id,
      );
      state.storage.sql.exec(
        `UPDATE push_provider_admission SET not_before=123456789,
         failure_count=7, revision=11 WHERE provider='apns'`,
      );
      expect(readAdmissionFromSql(state.storage.sql)).toMatchObject({
        not_before: 0,
        failure_count: 0,
      });
      expect(readDeliveriesFromSql(state.storage.sql)).toHaveLength(
        deliveryTotal,
      );
    });
    const before = Date.now();

    await runAlarm(gateway);

    expect(sends).toBe(1);
    await runInDurableObject(gateway.stub, (_instance, state) => {
      const rows = state.storage.sql
        .exec<{ next_attempt_at: number; lease_id: string | null }>(
          "SELECT next_attempt_at, lease_id FROM push_deliveries",
        )
        .toArray();
      expect(rows).toHaveLength(deliveryTotal);
      expect(rows.filter((row) => row.lease_id === "unknown-in-flight"))
        .toHaveLength(1);
      expect(rows.filter((row) => row.lease_id === null)).toHaveLength(
        deliveryTotal - 1,
      );
      // Provider admission is the shared deadline. A historical job need not
      // be rewritten to inherit it, and an unknown provider lease stays owned.
      const providerDue=readAdmissionFromSql(state.storage.sql).not_before;
      expect(rows.every(row=>row.lease_id==="unknown-in-flight" ||
        Math.max(row.next_attempt_at,providerDue)>before+configurationRetryFloorMs)).toBe(true);
      expect(_instance["projectAlarmPlan"](Date.now()).pushAttempt.due).toBeGreaterThanOrEqual(providerDue);
      expect(readAdmissionFromSql(state.storage.sql)).toMatchObject({
        provider: "fcm",
        failure_count: 1,
        not_before: expect.any(Number),
      });
      expect(readAdmissionFromSql(state.storage.sql).not_before).toBeGreaterThan(
        before + configurationRetryFloorMs,
      );
      expect(
        state.storage.sql
          .exec<AdmissionRow>(
            `SELECT provider, not_before, failure_count, revision
             FROM push_provider_admission WHERE provider = 'apns'`,
          )
          .one(),
      ).toEqual({
        provider: "apns",
        not_before: 123456789,
        failure_count: 7,
        revision: 11,
      });
    });
    await runAlarm(gateway);
    await runAlarm(gateway);
    expect(sends).toBe(1);
  });

  it("backs off an unreadable encrypted registration", async () => {
    const gateway = await enrollGateway();
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Unreadable registration",
    });
    const deviceId = crypto.randomUUID();
    await registerFcm(gateway, deviceId, primaryFid);
    await submitHermesReply(gateway, {
      ...gateway.access,
      channelId: channel.channelId,
      clientMessageId: "corrupt-registration",
      text: "content stays encrypted and out of push",
    });
    const before = Date.now();
    await runInDurableObject(gateway.stub, (_instance, state) => {
      state.storage.sql.exec(
        "UPDATE device_push_registrations SET token_ciphertext = ? WHERE device_id = ?",
        new Uint8Array([0]).buffer,
        deviceId,
      );
    });

    await runAlarm(gateway);

    await runInDurableObject(gateway.stub, (_instance, state) => {
      const row = state.storage.sql
        .exec<{
          attempt_count: number;
          next_attempt_at: number;
          lease_id: string | null;
        }>(
          `SELECT attempt_count, next_attempt_at, lease_id
           FROM push_deliveries WHERE device_id = ?`,
          deviceId,
        )
        .one();
      expect(row.attempt_count).toBe(1);
      expect(row.next_attempt_at).toBeGreaterThan(before + 10 * 60_000);
      expect(row.lease_id).toBeNull();
    });
  });
});

const primaryFid = "c123456789012345678901";
const secondaryFid = "d123456789012345678901";
const refreshedFid = "e123456789012345678901";

type Gateway = Awaited<ReturnType<typeof enrollGateway>>;

interface AdmissionRow extends Record<string, SqlStorageValue> {
  provider: string;
  not_before: number;
  failure_count: number;
  revision: number;
}

interface DeliveryRow extends Record<string, SqlStorageValue> {
  event_sequence: number;
  device_id: string;
  attempt_count: number;
  next_attempt_at: number;
  expires_at: number;
  target_revision: number;
  lease_id: string | null;
  lease_until: number;
}

async function queuedGateway(): Promise<{
  gateway: Gateway;
  channelId: string;
  deviceId: string;
  deviceGeneration: string;
}> {
  const gateway = await enrollGateway();
  const channel = await gateway.stub.createChannel({
    ...gateway.access,
    displayName: "Real provider queue",
  });
  const deviceId = crypto.randomUUID();
  const registered = await registerFcm(gateway, deviceId, primaryFid);
  return {
    gateway,
    channelId: channel.channelId,
    deviceId,
    deviceGeneration: registered.deviceGeneration,
  };
}

async function enqueueForExplicitAlarm(
  queued: Awaited<ReturnType<typeof queuedGateway>>,
  messageCount: number,
  deliveryExpiry?: number,
): Promise<void> {
  await runInDurableObject(queued.gateway.stub, (_instance, state) => {
    state.storage.sql.exec(
      `UPDATE push_provider_admission SET not_before = ?,
           revision = revision + 1 WHERE provider = 'fcm'`,
      Date.now() + 60_000,
    );
  });
  for (let index = 0; index < messageCount; index++) {
    await submitHermesReply(queued.gateway, {
      ...queued.gateway.access,
      channelId: index === 0 ? queued.channelId : (await queued.gateway.stub.createChannel({ ...queued.gateway.access, displayName: `Batch channel ${index}` })).channelId,
      clientMessageId: `real-provider-${index}`,
      text: "private content never enters the provider response",
    });
  }
  await runInDurableObject(queued.gateway.stub, (_instance, state) => {
    state.storage.sql.exec(
      `UPDATE push_provider_admission SET not_before = 0, failure_count = 0,
           revision = revision + 1 WHERE provider = 'fcm'`,
    );
    if (deliveryExpiry !== undefined) {
      state.storage.sql.exec(
        "UPDATE push_deliveries SET expires_at = ?",
        deliveryExpiry,
      );
    }
    state.storage.sql.exec(
      `UPDATE push_deliveries SET next_attempt_at = 0,
           lease_id = NULL, lease_until = 0`,
    );
  });
}

async function queueRealRetry(input: {
  now: number;
  response?: () => Response;
  oauthResponse?: () => Response;
  requestTimeoutMs?: number;
}): Promise<{
  admission: AdmissionRow;
  elapsedMs: number;
  fcmCalls: number;
  oauthCalls: number;
  providerCallAt: number;
}> {
  const queued = await queuedGateway();
  const clock = new CancellationClock();
  let fcmCalls = 0;
  let oauthCalls = 0;
  let providerCallAt = 0;
  await setSender(queued.gateway, new FcmClient({
        credentialRevision: "1",
    serviceAccountJson: await serviceAccountJson(),
    now: () => input.now,
    requestTimeoutMs: input.requestTimeoutMs,
    cancellationTimer: clock.schedule,
    fetcher: async (request) => {
      if (String(request) === "https://oauth2.googleapis.com/token") {
        oauthCalls++;
        if (input.oauthResponse !== undefined) {
          providerCallAt = Date.now();
          return input.oauthResponse();
        }
        return Response.json({ access_token: "short-lived", expires_in: 3600 });
      }
      fcmCalls++;
      providerCallAt = Date.now();
      return input.response?.() ?? Response.json({ name: "accepted" });
    },
  }));
  await enqueueForExplicitAlarm(queued, 1);
  await runInDurableObject(queued.gateway.stub, instance => clock.complete(instance.alarm()));
  const elapsedMs = clock.elapsedMs;
  return {
    admission: await readAdmission(queued.gateway),
    elapsedMs,
    fcmCalls,
    oauthCalls,
    providerCallAt,
  };
}

async function registerFcm(
  gateway: Gateway,
  deviceId: string,
  fid: string,
): Promise<{ deviceGeneration: string }> {
  const registered = await gateway.stub.registerDevice({
    ...gateway.access,
    deviceId,
  });
  await gateway.stub.registerPushToken({
    ...gateway.access,
    deviceId,
    provider: "fcm",
    token: fid,
  });
  return { deviceGeneration: registered.deviceGeneration };
}

async function setSender(gateway: Gateway, sender: FcmWakeSender): Promise<void> {
  await runInDurableObject(gateway.stub, (instance) => {
    instance.testSetFcmSender(sender);
  });
}

async function deliveryCount(gateway: Gateway): Promise<number> {
  return runInDurableObject(gateway.stub, (_instance, state) =>
    state.storage.sql
      .exec<{ count: number }>("SELECT COUNT(*) AS count FROM push_deliveries")
      .one().count
  );
}

async function readAdmission(gateway: Gateway): Promise<AdmissionRow> {
  return runInDurableObject(gateway.stub, (_instance, state) =>
    readAdmissionFromSql(state.storage.sql)
  );
}

function readAdmissionFromSql(sql: SqlStorage): AdmissionRow {
  return sql
    .exec<AdmissionRow>(
      `SELECT provider, not_before, failure_count, revision
       FROM push_provider_admission WHERE provider = 'fcm'`,
    )
    .one();
}

function readDeliveriesFromSql(sql: SqlStorage): DeliveryRow[] {
  return sql
    .exec<DeliveryRow>(
      `SELECT event_sequence, device_id, attempt_count, next_attempt_at,
              expires_at, target_revision, lease_id, lease_until
       FROM push_deliveries ORDER BY event_sequence, device_id`,
    )
    .toArray();
}

async function runAlarm(gateway: Gateway): Promise<void> {
  await runInDurableObject(gateway.stub, (instance) => instance.alarm());
}

// Use virtual deadlines, but let native crypto/SQL announce work normally.
// Advancing by zero drains the current promise turn before a deadline fires;
// an immediately available response must never be mistaken for a timeout.
class CancellationClock {
  readonly deadlines: number[] = [];
  private readonly startedAt: number;
  private changed: () => void = () => undefined;

  constructor() {
    vi.useFakeTimers({ toFake: ["Date", "setTimeout", "clearTimeout"] });
    this.startedAt = Date.now();
    const schedule = globalThis.setTimeout;
    vi.spyOn(globalThis, "setTimeout").mockImplementation((...args: Parameters<typeof setTimeout>) => {
      const timer = schedule(...args);
      this.changed();
      return timer;
    });
  }

  get elapsedMs(): number { return Date.now() - this.startedAt; }

  readonly schedule = (callback: () => void, timeoutMs: number): (() => void) => {
    this.deadlines.push(timeoutMs);
    const timer = setTimeout(callback, timeoutMs);
    return () => clearTimeout(timer);
  };

  async complete<T>(work: Promise<T>): Promise<T> {
    let settled = false;
    const finished = () => { settled = true; this.changed(); };
    void work.then(finished, finished);
    while (!settled) {
      const changed = new Promise<void>((resolve) => { this.changed = resolve; });
      await vi.advanceTimersByTimeAsync(0);
      if (settled) break;
      if (vi.getTimerCount() === 0) {
        await changed;
      } else {
        await vi.advanceTimersToNextTimerAsync();
      }
    }
    return work;
  }
}

function cancellationBarrier(): { wait: Promise<void>; release: () => void } {
  let release: () => void = () => undefined;
  const wait = new Promise<void>((resolve) => {
    release = resolve;
  });
  return { wait, release };
}

function oversizedResponse(
  status: number,
  retryAfter: string | undefined,
  cancel: () => Promise<void>,
): Response {
  return new Response(
    new ReadableStream<Uint8Array>({
      start(controller) {
        controller.enqueue(new Uint8Array(16_385));
      },
      cancel,
    }),
    {
      status,
      headers: retryAfter === undefined
        ? undefined
        : { "retry-after": retryAfter },
    },
  );
}

function restoreEnvBinding(
  name: string,
  descriptor: PropertyDescriptor | undefined,
): void {
  if (descriptor === undefined) {
    Reflect.deleteProperty(env, name);
  } else {
    Object.defineProperty(env, name, descriptor);
  }
}

// Independent frozen v1 encoding for the real historical migration fixture.
async function legacyPushMigrationFixture(value:unknown,id:OperationalIdentity) {
  const e=new TextEncoder(); const context=[id.purpose,id.accountId,id.accountGeneration,id.objectId,id.generation];
  const master=await crypto.subtle.importKey("raw",e.encode(env.RELAY_INTERNAL_KEY),"HKDF",false,["deriveKey"]);
  const key=await crypto.subtle.deriveKey({name:"HKDF",hash:"SHA-256",
    salt:await crypto.subtle.digest("SHA-256",e.encode(JSON.stringify(["unbound-relay-operational-key:v1",...context]))),
    info:e.encode(`unbound-relay-operational:${id.purpose}:v1`)},master,{name:"AES-GCM",length:256},false,["encrypt"]);
  const nonce=crypto.getRandomValues(new Uint8Array(12));
  const ciphertext=await crypto.subtle.encrypt({name:"AES-GCM",iv:nonce,tagLength:128,
    additionalData:e.encode(JSON.stringify(["unbound-relay-operational-aad:v1",...context,id.revision]))},key,e.encode(JSON.stringify(value)));
  return {nonce:nonce.buffer,ciphertext};
}


const replySockets = new Map<Gateway, SocketDriver>();
afterEach(() => {
  vi.restoreAllMocks();
  vi.useRealTimers();
  for (const socket of replySockets.values()) socket.close();
  replySockets.clear();
});

/** Queue tests need incoming replies now: the owner's own sends are silent.
 * Age only this new wake past its debounce; provider holds stay intact.
 */
async function submitHermesReply(gateway: Gateway, input: {
  channelId: string; clientMessageId: string; text: string;
  accountId: string; accountGeneration: string; gatewayId: string; gatewayGeneration: string;
}): Promise<{ sequence: number; eventId: string }> {
  let socket = replySockets.get(gateway);
  if (socket === undefined) {
    socket = await connectHermes(gateway.gatewayId, gateway.secret);
    socket.send({ type: "hello", platform: "relay", botId: "" });
    expect(await socket.next()).toEqual(createDescriptorFrame("linked"));
    replySockets.set(gateway, socket);
  }
  socket.send({ type: "outbound", requestId: input.clientMessageId, action: {
    op: "send", chat_id: input.channelId, message_id: input.clientMessageId, content: input.text,
  } });
  expect(await socket.next()).toMatchObject({ result: { success: true } });
  return runInDurableObject(gateway.stub, (_instance, state) => {
    const event = state.storage.sql.exec<{ sequence: number; event_id: string }>(
      "SELECT sequence,event_id FROM app_events WHERE channel_id=? AND message_id=?",
      input.channelId, input.clientMessageId,
    ).one();
    state.storage.sql.exec(
      `UPDATE push_deliveries SET next_attempt_at=MAX(?, COALESCE((
         SELECT not_before FROM push_provider_admission WHERE provider='fcm'
       ), 0)) WHERE event_sequence=?`, Date.now(), event.sequence,
    );
    return { sequence: event.sequence, eventId: event.event_id };
  });
}
