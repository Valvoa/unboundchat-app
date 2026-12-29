// SPDX-License-Identifier: MIT
import { env, runInDurableObject, SELF } from "cloudflare:test";
import { describe, expect, it } from "vitest";
import { createRelayWorker } from "../src/index";
import type { AlarmFamily, AlarmPlan } from "../src/gateway-alarm-evidence";
import { enrollGateway, qualifyMediaGateway } from "./helpers";

const DELETION_TOKEN = "fake-test-relay-deletion-token";
/** Mirrors DRILL_EXPIRY_TABLES. Kept as a literal so widening the drill without
 * widening the content horizon (or the reverse) fails here. */
const DRILL_TABLES = [
  "app_control_actions", "app_events", "app_prompt_answers", "app_prompts",
  "devices", "inbound_queue", "media_actions", "media_objects", "messages",
  "outbound_requests", "user_submissions",
];
const acceptedCapabilities = [
  "typed_text_actions",
  "typed_text_events",
  "history_gaps",
  "private_media",
] as const;

type Gateway = Awaited<ReturnType<typeof enrollGateway>>;

/** The synthetic drill subjects the test deployment enumerates. One per test:
 * an account id is single-use for enrollment, and reusing one across tests
 * would couple them through the account object's issuance state. */
let drillSubjectsTaken = 0;
function drillSubject(): string {
  const index = ++drillSubjectsTaken;
  if (index > 8) throw new Error("test_drill_subject_pool_exhausted");
  return `d0000000-0000-4000-8000-00000000000${index}`;
}

/** Only the environment key under test moves; everything else stays the real
 * binding, so a refusal cannot be an accident of a hollow test environment. */
function overriddenEnv(overrides: Record<string, string | undefined>): Env {
  return new Proxy(env, {
    get(target, key, receiver) {
      return typeof key === "string" && key in overrides
        ? overrides[key]
        : Reflect.get(target, key, receiver);
    },
  });
}

/** The internal routes share the deletion-failure rate limiter, whose bucket is
 * derived from the caller address. A distinct synthetic address per call keeps
 * one test's refusals from rate-limiting the next test's admissions. */
let operatorCalls = 0;
function operatorRequest(path: string, method = "GET"): Request {
  operatorCalls++;
  return new Request(`https://relay.test${path}`, {
    method,
    headers: {
      authorization: `Bearer ${DELETION_TOKEN}`,
      "cf-connecting-ip": `203.0.113.${operatorCalls % 250}`,
    },
  });
}

function operatorFetch(path: string, method = "GET"): Promise<Response> {
  return SELF.fetch(operatorRequest(path, method));
}

function expireNowPath(gateway: Gateway): string {
  return `/internal/v1/accounts/${gateway.accountId}/gateways/${gateway.gatewayId}/expire-now`;
}

function statusPath(gateway: Gateway): string {
  return `/internal/v1/accounts/${gateway.accountId}/gateways/${gateway.gatewayId}/status`;
}

function gatewayInspectPath(gateway: Gateway): string {
  return `/internal/v1/accounts/${gateway.accountId}/gateways/${gateway.gatewayId}/inspect`;
}

function actualMediaBucket(): R2Bucket {
  const bucket = Reflect.get(env, "HERMES_MEDIA_BUCKET");
  if (bucket === null || typeof bucket !== "object") {
    throw new Error("test_media_bucket_missing");
  }
  return bucket as R2Bucket;
}

function byteStream(value: Uint8Array): ReadableStream<Uint8Array> {
  return new ReadableStream<Uint8Array>({
    start(controller) {
      controller.enqueue(value);
      controller.close();
    },
  });
}

function hex(bytes: Uint8Array): string {
  return Array.from(bytes, (byte) => byte.toString(16).padStart(2, "0")).join("");
}

async function tableCount(gateway: Gateway, table: string): Promise<number> {
  return runInDurableObject(gateway.stub, (_instance, state) =>
    state.storage.sql
      .exec<{ count: number }>(`SELECT COUNT(*) AS count FROM ${table}`)
      .one().count);
}

async function alarmPlan(gateway: Gateway): Promise<AlarmPlan> {
  return runInDurableObject(gateway.stub, (instance) =>
    (Reflect.get(instance, "projectAlarmPlan") as (now: number) => AlarmPlan)
      .call(instance, Date.now()));
}

function minimumDue(plan: AlarmPlan, families: readonly AlarmFamily[]): number | null {
  let due: number | null = null;
  for (const family of families) {
    const candidate = plan[family].due;
    if (candidate !== null && (due === null || candidate < due)) due = candidate;
  }
  return due;
}

/** A rejected durable-object call is attached to before it is awaited, so the
 * runtime never sees it as an unhandled rejection. */
async function expectRefusal(
  pending: PromiseLike<unknown>,
  message: string,
): Promise<void> {
  const settled = Promise.resolve(pending).then(
    () => undefined,
    (error: unknown) => error,
  );
  expect(await settled).toMatchObject({ message });
}

/** The alarm is the only actor that fences and reclaims media. Draining it is
 * how a test observes the physical R2 delete the drill is supposed to produce. */
async function drainAlarms(gateway: Gateway, passes = 4): Promise<void> {
  for (let pass = 0; pass < passes; pass++) {
    await runInDurableObject(gateway.stub, (instance) => instance.alarm());
  }
}

interface TextTarget {
  gateway: Gateway;
  channelId: string;
  deviceId: string;
}

async function textTarget(accountId?: string): Promise<TextTarget> {
  const gateway = await enrollGateway(accountId);
  const channel = await gateway.stub.createChannel({
    ...gateway.access,
    displayName: "Drill subject",
  });
  const deviceId = crypto.randomUUID();
  await gateway.stub.registerDevice({ ...gateway.access, deviceId });

  await gateway.stub.submitUserMessage({
    ...gateway.access,
    channelId: channel.channelId,
    clientMessageId: crypto.randomUUID(),
    text: "drill subject content",
  });
  return { gateway, channelId: channel.channelId, deviceId };
}

interface MediaTarget extends TextTarget {
  deviceGeneration: string;
  capabilityRevision: number;
  mediaId: string;
  mediaActionId: string;
  clientMessageId: string;
  eventId: string;
  r2Key: string;
}

/** One app-submitted media message: the exact shape that links a stored media
 * object to an app event, and therefore to a channel. */
async function mediaTarget(accountId?: string): Promise<MediaTarget> {
  const gateway = await enrollGateway(accountId);
  await qualifyMediaGateway(gateway);
  const channel = await gateway.stub.createChannel({
    ...gateway.access,
    displayName: "Drill media",
  });
  const deviceId = crypto.randomUUID();
  const device = await gateway.stub.registerDevice({
    ...gateway.access,
    deviceId,
  });
  const profile = await gateway.stub.putCapabilityProfile({
    ...gateway.access,
    deviceId,
    deviceGeneration: device.deviceGeneration,
    expectedRevision: 0,
    capabilities: ["private_media"],
  });
  const body = new TextEncoder().encode("drill media bytes");
  const declaredSha256 = hex(
    new Uint8Array(await crypto.subtle.digest("SHA-256", body)),
  );
  const mediaActionId = crypto.randomUUID();
  const clientMessageId = crypto.randomUUID();
  const uploaded = await gateway.stub.uploadAppMedia({
    ...gateway.access,
    deviceId,
    deviceGeneration: device.deviceGeneration,
    capabilityRevision: profile.capabilityRevision,
    acceptedCapabilities: [...acceptedCapabilities],
    media: {
      mediaActionId,
      clientMessageId,
      channelId: channel.channelId,
      mediaKind: "document",
      mime: "application/octet-stream",
      filename: "drill.bin",
      size: body.byteLength,
      declaredSha256,
    },
    body: byteStream(body),
  });
  const mediaId = uploaded.status.mediaId;
  if (mediaId === null) throw new Error("test_media_id_missing");
  const accepted = await gateway.stub.submitUserMedia({
    ...gateway.access,
    deviceId,
    deviceGeneration: device.deviceGeneration,
    capabilityRevision: profile.capabilityRevision,
    acceptedCapabilities: [...acceptedCapabilities],
    action: {
      type: "send_media",
      channelId: channel.channelId,
      clientMessageId,
      mediaActionId,
      mediaId,
      mediaKind: "document",
      caption: "drill",
    },
  });
  const r2Key = await runInDurableObject(gateway.stub, (_instance, state) =>
    state.storage.sql
      .exec<{ r2_key: string }>(
        "SELECT r2_key FROM media_objects WHERE media_id=?",
        mediaId,
      )
      .one().r2_key);
  return {
    gateway,
    channelId: channel.channelId,
    deviceId,
    deviceGeneration: device.deviceGeneration,
    capabilityRevision: profile.capabilityRevision,
    mediaId,
    mediaActionId,
    clientMessageId,
    eventId: accepted.eventId,
    r2Key,
  };
}

describe("operator expire-now drill", () => {
  it("expires and purges an allow-listed synthetic subject", async () => {
    const target = await mediaTarget(drillSubject());
    expect(await tableCount(target.gateway, "app_events")).toBeGreaterThan(0);
    expect(await actualMediaBucket().head(target.r2Key)).not.toBeNull();

    const response = await operatorFetch(expireNowPath(target.gateway), "POST");
    expect(response.status).toBe(200);
    const body = await response.json() as {
      gatewayId: string;
      expiredAt: number;
      rowsExpired: Record<string, number>;
      purged: Record<string, number>;
      mediaRemaining: number;
      mediaWritersPending: number;
    };
    expect(Object.keys(body).sort()).toEqual([
      "expiredAt", "gatewayId", "mediaRemaining", "mediaWritersPending",
      "purged", "rowsExpired",
    ]);
    // Every retained-content family the status readback reports must be a
    // family the drill can bring due, or a completed drill would leave the
    // horizon pinned.
    expect(Object.keys(body.rowsExpired).sort()).toEqual(DRILL_TABLES);
    expect(Object.keys(body.purged).sort()).toEqual(DRILL_TABLES);
    expect(body.gatewayId).toBe(target.gateway.access.gatewayId);
    expect(body.rowsExpired.app_events).toBeGreaterThan(0);
    expect(body.rowsExpired.media_objects).toBe(1);
    expect(body.rowsExpired.media_actions).toBe(1);
    expect(body.rowsExpired.user_submissions).toBeGreaterThan(0);
    expect(body.purged.app_events).toBeGreaterThan(0);
    expect(body.purged.devices).toBe(1);
    expect(body.mediaWritersPending).toBe(0);

    expect(await tableCount(target.gateway, "app_events")).toBe(0);
    expect(await tableCount(target.gateway, "messages")).toBe(0);
    expect(await tableCount(target.gateway, "devices")).toBe(0);
    await drainAlarms(target.gateway);
    expect(await actualMediaBucket().head(target.r2Key)).toBeNull();
    expect(
      await runInDurableObject(target.gateway.stub, (_instance, state) =>
        state.storage.sql
          .exec<{ state: string; r2_etag: string | null }>(
            "SELECT state,r2_etag FROM media_objects",
          ).toArray()),
    ).toEqual([]);

    // The observation the drill exists to produce: nothing retained is left.
    const readback = await operatorFetch(statusPath(target.gateway));
    expect(readback.status).toBe(200);
    const drained = await readback.json() as {
      oldestContentExpiresAt: number | null;
    };
    expect(drained.oldestContentExpiresAt).toBeNull();
  });

  it("refuses an account that is not on the allow-list and changes nothing", async () => {
    const target = await textTarget();
    const before = await tableCount(target.gateway, "app_events");
    expect(before).toBeGreaterThan(0);

    const response = await operatorFetch(expireNowPath(target.gateway), "POST");
    expect(response.status).toBe(404);
    expect(await response.json()).toEqual({ error: "not_found" });
    expect(await tableCount(target.gateway, "app_events")).toBe(before);
    expect(await tableCount(target.gateway, "messages")).toBeGreaterThan(0);
  });

  it("refuses when the drill variable is absent, at the route and in the object", async () => {
    const target = await textTarget(drillSubject());
    const before = await tableCount(target.gateway, "app_events");
    const worker = createRelayWorker();

    const response = await worker.fetch(
      operatorRequest(expireNowPath(target.gateway), "POST"),
      overriddenEnv({ RELAY_DRILL_SUBJECT_ACCOUNT_IDS: undefined }),
    );
    expect(response.status).toBe(404);
    expect(await tableCount(target.gateway, "app_events")).toBe(before);

    // The object keeps its own copy of the guard: an operator route is not the
    // only thing standing between a drill and retained content.
    const refusal = await runInDurableObject(target.gateway.stub, (instance) => {
      const saved = Reflect.get(instance, "env") as Env;
      Reflect.set(instance, "env", {
        ...saved,
        RELAY_DRILL_SUBJECT_ACCOUNT_IDS: "",
      });
      return instance.operatorExpireNow(target.gateway.access).then(
        () => "admitted",
        (error: unknown) => String(error),
      ).finally(() => Reflect.set(instance, "env", saved));
    });
    expect(refusal).toContain("drill_subject_not_allowed");
    expect(await tableCount(target.gateway, "app_events")).toBe(before);
  });

  it("refuses an unlisted subject at the object as well as the route", async () => {
    const target = await textTarget();
    await expectRefusal(
      target.gateway.stub.operatorExpireNow(target.gateway.access),
      "drill_subject_not_allowed",
    );
    expect(await tableCount(target.gateway, "app_events")).toBeGreaterThan(0);
  });

  it.each(["paused", "quarantine"] as const)(
    "never admits the drill while %s",
    async (mode) => {
      const target = await textTarget(drillSubject());
      const before = await tableCount(target.gateway, "app_events");
      const worker = createRelayWorker();
      const response = await worker.fetch(
        operatorRequest(expireNowPath(target.gateway), "POST"),
        overriddenEnv({ RELAY_OPERATIONS_MODE: mode }),
      );
      expect(response.status).toBe(503);
      expect(await response.json()).toEqual({ error: "temporarily_unavailable" });
      expect(await tableCount(target.gateway, "app_events")).toBe(before);
    },
  );

  it("only shortens expiry: a row already due keeps the earlier due it carries", async () => {
    const target = await mediaTarget(drillSubject());
    // A media action is the one drilled row the sweep leaves in place, so its
    // stored expiry can be read back afterwards. Pinned far in the past: moving
    // it to `now - 1` would be an extension, which is the write under test.
    await runInDurableObject(target.gateway.stub, (_instance, state) => {
      state.storage.sql
        .exec("UPDATE media_actions SET expires_at=1000")
        .toArray();
    });

    const response = await operatorFetch(expireNowPath(target.gateway), "POST");
    expect(response.status).toBe(200);
    const body = await response.json() as {
      rowsExpired: Record<string, number>;
    };
    expect(body.rowsExpired.media_actions).toBe(0);
    expect(
      await runInDurableObject(target.gateway.stub, (_instance, state) =>
        state.storage.sql
          .exec<{ expires_at: number }>("SELECT expires_at FROM media_actions")
          .toArray()
          .map((row) => row.expires_at)),
    ).toEqual([1000]);
  });

  it("leaves a media object alone while its writer may still exist", async () => {
    const target = await mediaTarget(drillSubject());
    const before = await runInDurableObject(target.gateway.stub, (_instance, state) => {
      state.storage.sql.exec(
        `UPDATE media_object_writes SET state='IN_PROGRESS',writer_may_exist=1
         WHERE media_id=?`,
        target.mediaId,
      ).toArray();
      return state.storage.sql
        .exec<{ expires_at: number }>(
          "SELECT expires_at FROM media_objects WHERE media_id=?",
          target.mediaId,
        ).one().expires_at;
    });

    const response = await operatorFetch(expireNowPath(target.gateway), "POST");
    expect(response.status).toBe(200);
    const body = await response.json() as {
      rowsExpired: Record<string, number>;
      mediaWritersPending: number;
      mediaRemaining: number;
    };
    // Neither the object nor its action may be brought due under a live writer:
    // an in-flight compare-and-set was issued against the expiry they carry.
    expect(body.rowsExpired.media_objects).toBe(0);
    expect(body.rowsExpired.media_actions).toBe(0);
    expect(body.mediaWritersPending).toBeGreaterThan(0);
    expect(
      await runInDurableObject(target.gateway.stub, (_instance, state) =>
        state.storage.sql
          .exec<{ expires_at: number; state: string }>(
            "SELECT expires_at,state FROM media_objects WHERE media_id=?",
            target.mediaId,
          ).one()),
    ).toEqual({ expires_at: before, state: "READY_REFERENCED" });
    expect(await actualMediaBucket().head(target.r2Key)).not.toBeNull();
  });

  it("refuses a gateway that is not the named account's", async () => {
    const subject = await textTarget(drillSubject());
    const other = await textTarget();
    const before = await tableCount(other.gateway, "app_events");

    const response = await operatorFetch(
      `/internal/v1/accounts/${subject.gateway.accountId}/gateways/${other.gateway.gatewayId}/expire-now`,
      "POST",
    );
    expect(response.status).toBe(404);
    expect(await tableCount(other.gateway, "app_events")).toBe(before);
    expect(await tableCount(subject.gateway, "app_events")).toBeGreaterThan(0);
  });

  it("tells an app retrying into a drilled subject, rather than reopening it", async () => {
    const target = await mediaTarget(drillSubject());
    expect((await operatorFetch(expireNowPath(target.gateway), "POST")).status)
      .toBe(200);
    await drainAlarms(target.gateway);

    const retry = (
      deviceGeneration: string,
      capabilityRevision: number,
    ): Promise<string> =>
      runInDurableObject(target.gateway.stub, (instance) =>
        instance.uploadAppMedia({
          ...target.gateway.access,
          deviceId: target.deviceId,
          deviceGeneration,
          capabilityRevision,
          acceptedCapabilities: [...acceptedCapabilities],
          media: {
            mediaActionId: target.mediaActionId,
            clientMessageId: target.clientMessageId,
            channelId: target.channelId,
            mediaKind: "document",
            mime: "application/octet-stream",
            filename: "drill.bin",
            size: 4,
            declaredSha256: "0".repeat(64),
          },
          body: byteStream(Uint8Array.of(1, 2, 3, 4)),
        }).then(() => "admitted", (error: unknown) => String(error)));

    // The drill expired the device too, so that is what the app meets first.
    expect(await retry(target.deviceGeneration, target.capabilityRevision))
      .toContain("device_not_found");

    // Past that, the cancelled action is reported as a conflict rather than
    // quietly reopening a media lifecycle the operator just closed.
    const device = await target.gateway.stub.registerDevice({
      ...target.gateway.access,
      deviceId: target.deviceId,
    });
    const profile = await target.gateway.stub.putCapabilityProfile({
      ...target.gateway.access,
      deviceId: target.deviceId,
      deviceGeneration: device.deviceGeneration,
      expectedRevision: 0,
      capabilities: ["private_media"],
    });
    // `media_action_expired`, not `media_action_conflict`: the drill moved the
    // action's own due into the past, so the expiry check answers first. Either
    // way the app is told; neither path reopens the action.
    expect(await retry(device.deviceGeneration, profile.capabilityRevision))
      .toContain("media_action_expired");
  });

  it("rejects a malformed operator request shape", async () => {
    const target = await textTarget();
    const wrongMethod = await operatorFetch(expireNowPath(target.gateway));
    expect(wrongMethod.status).toBe(405);
    expect(wrongMethod.headers.get("allow")).toBe("POST");

    const query = await operatorFetch(
      `${expireNowPath(target.gateway)}?force=1`,
      "POST",
    );
    expect(query.status).toBe(400);
    expect(await query.json()).toEqual({ error: "invalid_request" });

    // A declared body is refused for the same reason the terminal-purge
    // readback refuses one: these routes carry no input but their path.
    const withBody = await SELF.fetch(
      new Request(`https://relay.test${expireNowPath(target.gateway)}`, {
        method: "POST",
        headers: {
          authorization: `Bearer ${DELETION_TOKEN}`,
          "cf-connecting-ip": "203.0.113.251",
          "content-type": "application/json",
        },
        body: "{}",
      }),
    );
    expect(withBody.status).toBe(400);

    const statusMethod = await operatorFetch(statusPath(target.gateway), "POST");
    expect(statusMethod.status).toBe(405);
    expect(statusMethod.headers.get("allow")).toBe("GET");
  });
});

describe("operator expiry readback", () => {
  it("reports the plan's minimum dues with content-free retained-work status", async () => {
    const target = await textTarget();
    const plan = await alarmPlan(target.gateway);
    const contentFamilies: readonly AlarmFamily[] = [
      "messages", "inbound_queue", "app_events", "user_submissions",
      "app_prompts", "app_prompt_answers", "app_control_actions", "mediaExpiry",
    ];
    const everyFamily = Object.keys(plan) as AlarmFamily[];

    const response = await operatorFetch(statusPath(target.gateway));
    expect(response.status).toBe(200);
    const status = await response.json() as Record<string, unknown>;
    expect(status.oldestContentExpiresAt).toBe(minimumDue(plan, contentFamilies));
    expect(status.nextExpiryAt).toBe(minimumDue(plan, everyFamily));
    expect(status.oldestContentExpiresAt).not.toBeNull();
    expect(status.gatewayId).toBe(target.gateway.access.gatewayId);

    const app = await SELF.fetch(
      `https://relay.test/v1/relay/gateways/${target.gateway.gatewayId}`,
      { headers: { authorization: `Bearer test-account:${target.gateway.accountId}` } },
    );
    expect(app.status).toBe(200);
    const appStatus = await app.json() as Record<string, unknown>;
    expect(Object.keys(appStatus).sort()).toEqual([
      "channelCount", "connected", "createdAt", "deviceCount", "gatewayId",
      "queuedMessageCount", "state", "undeliveredBytes", "undeliveredEventCount",
    ]);
    for (const key of [
      "activeDispatchBytes", "activeDispatchCount", "retainedBytes",
      "retainedEventCount", "retainedReceiptCount",
    ]) {
      expect(status[key]).toEqual(expect.any(Number));
      expect(Number.isSafeInteger(status[key])).toBe(true);
      expect(status[key]).toBeGreaterThanOrEqual(0);
      expect(appStatus).not.toHaveProperty(key);
    }
    expect(Object.keys(status).sort()).toEqual([
      ...Object.keys(appStatus), "nextExpiryAt", "oldestContentExpiresAt", "uiBlocks",
      "activeDispatchBytes", "activeDispatchCount", "retainedBytes",
      "retainedEventCount", "retainedReceiptCount",
    ].sort());
  });

  it.each(["paused", "quarantine"] as const)(
    "refuses the readback while %s",
    async (mode) => {
      const target = await textTarget();
      const worker = createRelayWorker();
      const response = await worker.fetch(
        operatorRequest(statusPath(target.gateway)),
        overriddenEnv({ RELAY_OPERATIONS_MODE: mode }),
      );
      expect(response.status).toBe(503);
      expect(await response.json()).toEqual({ error: "temporarily_unavailable" });
    },
  );

  it("refuses the readback without the deletion token", async () => {
    const target = await textTarget();
    const response = await SELF.fetch(
      `https://relay.test${statusPath(target.gateway)}`,
    );
    expect(response.status).toBe(401);
  });
});

describe("channel deletion and media links", () => {
  it("unlinks and reclaims media whose only link was the deleted channel", async () => {
    const target = await mediaTarget();
    expect(await actualMediaBucket().head(target.r2Key)).not.toBeNull();

    expect(
      await target.gateway.stub.deleteChannel({
        ...target.gateway.access,
        channelId: target.channelId,
      }),
    ).toBe(true);

    expect(
      await runInDurableObject(target.gateway.stub, (_instance, state) =>
        state.storage.sql
          .exec<{ count: number }>(
            "SELECT COUNT(*) AS count FROM media_links WHERE link_kind='app_event'",
          )
          .one().count),
    ).toBe(0);
    await drainAlarms(target.gateway);
    // The bytes are the obligation. The fenced metadata row is retained until
    // its own media action expires, exactly as expiry-driven reclaim retains it.
    expect(await actualMediaBucket().head(target.r2Key)).toBeNull();
    expect(
      await runInDurableObject(target.gateway.stub, (_instance, state) =>
        state.storage.sql
          .exec<{ state: string }>(
            "SELECT state FROM media_objects WHERE media_id=?",
            target.mediaId,
          )
          .one().state),
    ).toBe("FENCED");
  });

  it("expires media the retention sweep unlinks, not only the channel path", async () => {
    const target = await mediaTarget();
    expect(await actualMediaBucket().head(target.r2Key)).not.toBeNull();
    // Ordinary expiry of the event and the queued buffer, with the media object
    // left on its own untouched horizon: the sweep must notice it is now
    // unreachable rather than leave it for a horizon 28 days out.
    const horizon = await runInDurableObject(target.gateway.stub, (_instance, state) => {
      const past = Date.now() - 1;
      state.storage.sql.exec("UPDATE app_events SET expires_at=?", past).toArray();
      state.storage.sql.exec("UPDATE inbound_queue SET expires_at=?", past).toArray();
      return state.storage.sql
        .exec<{ expires_at: number }>(
          "SELECT expires_at FROM media_objects WHERE media_id=?",
          target.mediaId,
        ).one().expires_at;
    });
    expect(horizon).toBeGreaterThan(Date.now());

    await drainAlarms(target.gateway);
    expect(await actualMediaBucket().head(target.r2Key)).toBeNull();
  });

  it("leaves media alone while a writer for it may still exist", async () => {
    const target = await mediaTarget();
    // A writer that may still be publishing is the one case where bringing the
    // due forward would race a live upload's compare-and-set.
    await runInDurableObject(target.gateway.stub, (_instance, state) => {
      state.storage.sql.exec(
        `UPDATE media_object_writes SET state='IN_PROGRESS',writer_may_exist=1
         WHERE media_id=?`,
        target.mediaId,
      );
    });
    const before = await runInDurableObject(target.gateway.stub, (_instance, state) =>
      state.storage.sql
        .exec<{ expires_at: number }>(
          "SELECT expires_at FROM media_objects WHERE media_id=?",
          target.mediaId,
        )
        .one().expires_at);

    expect(
      await target.gateway.stub.deleteChannel({
        ...target.gateway.access,
        channelId: target.channelId,
      }),
    ).toBe(true);

    const after = await runInDurableObject(target.gateway.stub, (_instance, state) =>
      state.storage.sql
        .exec<{ expires_at: number }>(
          "SELECT expires_at FROM media_objects WHERE media_id=?",
          target.mediaId,
        )
        .one().expires_at);
    expect(after).toBe(before);
    expect(await actualMediaBucket().head(target.r2Key)).not.toBeNull();
  });
});

describe("operator inspection routes", () => {
  it("projects the account and gateway inspections behind the deletion token", async () => {
    const target = await textTarget();

    const account = await operatorFetch(
      `/internal/v1/accounts/${target.gateway.accountId}/inspect`,
    );
    expect(account.status).toBe(200);
    const accountBody = await account.json() as Record<string, unknown>;
    expect(accountBody.objectKind).toBe("account");
    expect(accountBody.identity).toMatchObject({
      kind: "account",
      accountId: target.gateway.accountId,
    });
    expect(accountBody.schemaStatus).toBe("SUPPORTED");
    expect(Object.keys(accountBody).sort()).toEqual([
      "control", "counts", "deploymentMode", "drain", "identity",
      "inventoryQualified", "keyPurposes", "matches", "objectKind",
      "schemaStatus", "schemaVersion", "state", "version",
    ]);

    const gateway = await operatorFetch(gatewayInspectPath(target.gateway));
    expect(gateway.status).toBe(200);
    const gatewayBody = await gateway.json() as {
      inspection: Record<string, unknown>;
      drain: Record<string, unknown>;
    };
    expect(Object.keys(gatewayBody).sort()).toEqual(["drain", "inspection"]);
    expect(Object.keys(gatewayBody.inspection).sort()).toEqual([
      "control", "counts", "identity", "keyVersions", "knownSchema",
      "schemaVersion",
    ]);
    expect(gatewayBody.inspection.knownSchema).toBe(true);
    expect(gatewayBody.inspection.identity).toMatchObject({
      kind: "gateway",
      gatewayId: target.gateway.access.gatewayId,
    });
    expect(gatewayBody.drain).toMatchObject({ providerProof: false });
  });

  it("answers inspection while paused and refuses it under quarantine", async () => {
    const target = await textTarget();
    const worker = createRelayWorker();
    for (
      const path of [
        `/internal/v1/accounts/${target.gateway.accountId}/inspect`,
        gatewayInspectPath(target.gateway),
      ]
    ) {
      expect(
        (await worker.fetch(
          operatorRequest(path),
          overriddenEnv({ RELAY_OPERATIONS_MODE: "paused" }),
        )).status,
      ).toBe(200);
      expect(
        (await worker.fetch(
          operatorRequest(path),
          overriddenEnv({ RELAY_OPERATIONS_MODE: "quarantine" }),
        )).status,
      ).toBe(503);
    }
  });

  it("does not spend the deletion saga's rate budget", async () => {
    const target = await textTarget();
    const ip = "198.51.100.7";
    const saga = (path: string, method: string) =>
      SELF.fetch(
        new Request(`https://relay.test${path}`, {
          method,
          headers: {
            authorization: "Bearer wrong-token",
            "cf-connecting-ip": ip,
          },
        }),
      );
    const read = (path: string) =>
      SELF.fetch(
        new Request(`https://relay.test${path}`, {
          headers: {
            authorization: `Bearer ${DELETION_TOKEN}`,
            "cf-connecting-ip": ip,
          },
        }),
      );
    const inspectPath = gatewayInspectPath(target.gateway);

    // Twenty operator reads from one address: more than the deletion saga's
    // whole failure budget, and they must not touch it.
    for (let call = 0; call < 20; call++) {
      expect((await read(inspectPath)).status).toBe(200);
    }
    // The saga's own budget is intact: it still takes its documented number of
    // failures to exhaust, and it exhausts on its own bucket.
    const sagaPath =
      `/internal/v1/accounts/${target.gateway.accountId}/terminal-purge`;
    let sagaRefusals = 0;
    while (sagaRefusals < 12) {
      const status = (await saga(sagaPath, "POST")).status;
      if (status === 429) break;
      expect(status).toBe(401);
      sagaRefusals++;
    }
    expect(sagaRefusals).toBeGreaterThanOrEqual(10);
    // An exhausted saga bucket must not take operator inspection down with it.
    expect((await read(inspectPath)).status).toBe(200);
  });

  it("refuses a gateway that does not belong to the named account", async () => {
    const target = await textTarget();
    const response = await operatorFetch(
      `/internal/v1/accounts/22222222-2222-4222-8222-222222222222/gateways/${target.gateway.gatewayId}/inspect`,
    );
    expect(response.status).toBe(404);
  });
});
