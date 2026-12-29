// SPDX-License-Identifier: MIT
import { parseCapabilityAcceptance } from "../src/app-protocol";
import { createDescriptorFrame, MAX_FRAME_BYTES } from "../src/protocol";
import { UNBOUNDCHAT_PLATFORM_HINT, UI_BLOCKS_PLATFORM_HINT } from "../src/presentation-hint";
import { downgradeOperationalFixture } from "./operational-legacy-fixture";
import { env, evictDurableObject, runInDurableObject, SELF } from "cloudflare:test";
import { describe, expect, it } from "vitest";
import {
  effectiveAppCapabilities,
  validateCapabilityRevision,
  validateOptionalCapabilities,
} from "../src/app-capability-profile";
import { connectHermes, enrollGateway, type EnrolledGateway } from "./helpers";

const baseCapabilities = [
  "typed_text_actions",
  "typed_text_events",
  "history_gaps",
] as const;
const allCapabilities = [
  ...baseCapabilities,
  "interactive_prompts",
  "live_stop",
  "long_text",
  "reaction_snapshots",
  "reply_references",
  "rich_text_events",
  "transient_status",
  "ui_blocks_v1",
] as const;

describe("device capability profiles", () => {
  it("negotiates UI blocks while ignoring unknown discovery offers", () => {
    const accepted = parseCapabilityAcceptance([
      [...baseCapabilities, "ui_blocks_v1", "future_capability"].join(","),
    ]);
    expect(accepted?.accepted).toEqual([...baseCapabilities, "ui_blocks_v1"]);
    expect(validateOptionalCapabilities(["ui_blocks_v1"])).toEqual(["ui_blocks_v1"]);
    for (const profile of ["base", "rich", "controls", "linked"] as const) {
      for (const media of [false, true]) {
        const legacy = createDescriptorFrame(profile, media);
        expect(JSON.stringify(createDescriptorFrame(profile, media, "none")))
          .toBe(JSON.stringify(legacy));
        const enabled = createDescriptorFrame(profile, media, "v1");
        if (profile === "base") {
          expect(JSON.stringify(enabled)).toBe(JSON.stringify(legacy));
        } else {
          expect(enabled).toEqual({
            ...legacy,
            descriptor: {
              ...legacy.descriptor,
              platform_hint: UNBOUNDCHAT_PLATFORM_HINT + UI_BLOCKS_PLATFORM_HINT,
            },
          });
        }
        expect(new TextEncoder().encode(JSON.stringify(enabled)).byteLength)
          .toBeLessThan(MAX_FRAME_BYTES);
      }
    }
  });

  it("keeps each UI fence inside the per-message character limit", () => {
    expect(UI_BLOCKS_PLATFORM_HINT).toContain(
      "Keep EACH complete fenced block below 4096 characters and within ONE message, including its prose and any buttons fence",
    );
    expect(UI_BLOCKS_PLATFORM_HINT).toContain("never inside a fence");
  });

  it("adds UI guidance only when every registered device supports it", async () => {
    const gateway = await enrollGateway();
    const hint = async () => {
      const socket = await connectHermes(gateway.gatewayId, gateway.secret);
      socket.send({ type: "hello", platform: "relay", botId: "" });
      const frame = await socket.next() as { descriptor: { platform_hint: string } };
      socket.close();
      return frame.descriptor.platform_hint;
    };
    expect(await hint()).toBe(UNBOUNDCHAT_PLATFORM_HINT);
    const first = crypto.randomUUID();
    const registered = await registerV2(gateway, first);
    expect(await hint()).toBe(UNBOUNDCHAT_PLATFORM_HINT);
    const response = await putProfile(gateway, profilePath(gateway, first), {
      deviceGeneration: registered.deviceGeneration, expectedRevision: 0,
      capabilities: ["ui_blocks_v1"],
    });
    expect(response.status).toBe(200);
    expect(await response.json()).toMatchObject({ capabilities: ["ui_blocks_v1"] });
    const stored = await gateway.stub.getCapabilityProfile({
      ...gateway.access, deviceId: first,
      deviceGeneration: registered.deviceGeneration,
    });
    expect(stored.capabilities).toEqual(["ui_blocks_v1"]);
    const oldClient = await appRequest(gateway,
      `${profilePath(gateway, first)}?protocolVersion=2&accept=${baseCapabilities.join(",")}` +
      `&deviceGeneration=${registered.deviceGeneration}`);
    expect(await oldClient.json()).toMatchObject({ capabilities: [] });
    expect(await hint()).toBe(UNBOUNDCHAT_PLATFORM_HINT + UI_BLOCKS_PLATFORM_HINT);
    const second = crypto.randomUUID();
    const secondRegistration = await registerV2(gateway, second);
    expect(await hint()).toBe(UNBOUNDCHAT_PLATFORM_HINT);
    await putProfile(gateway, profilePath(gateway, second), {
      deviceGeneration: secondRegistration.deviceGeneration, expectedRevision: 0,
      capabilities: ["ui_blocks_v1"],
    });
    expect(await hint()).toBe(UNBOUNDCHAT_PLATFORM_HINT + UI_BLOCKS_PLATFORM_HINT);
    await putProfile(gateway, profilePath(gateway, first), {
      deviceGeneration: registered.deviceGeneration, expectedRevision: 1,
      capabilities: [],
    });
    expect(await hint()).toBe(UNBOUNDCHAT_PLATFORM_HINT);
    await gateway.stub.deleteDevice({ ...gateway.access, deviceId: first });
    expect(await hint()).toBe(UNBOUNDCHAT_PLATFORM_HINT + UI_BLOCKS_PLATFORM_HINT);
    await gateway.stub.deleteDevice({ ...gateway.access, deviceId: second });
    expect(await hint()).toBe(UNBOUNDCHAT_PLATFORM_HINT);
  });

  it("projects an old caller's strict profile without changing stored CAS authority", async () => {
    const gateway = await enrollGateway();
    const deviceId = crypto.randomUUID();
    const registered = await registerV2(gateway, deviceId);
    const root = profilePath(gateway, deviceId);
    const full = ["interactive_prompts", "live_stop", "reaction_snapshots", "reply_references"];
    const put = await putProfile(gateway, root, {
      deviceGeneration: registered.deviceGeneration,
      expectedRevision: 0,
      capabilities: full,
    });
    expect(put.status).toBe(200);
    const get = (accepted: readonly string[]) => appRequest(gateway,
      `${root}?protocolVersion=2&accept=${accepted.join(",")}` +
      `&deviceGeneration=${registered.deviceGeneration}`);
    const old = await get([...baseCapabilities, "reply_references"]);
    expect(old.status).toBe(200);
    // Exact keys and known optional names mirror an older strict app decoder.
    expect(await old.json()).toEqual({
      protocolVersion: 2, deviceId,
      deviceGeneration: registered.deviceGeneration,
      capabilityRevision: 1, capabilities: ["reply_references"],
    });
    expect(await (await get(allCapabilities)).json()).toEqual({
      protocolVersion: 2, deviceId,
      deviceGeneration: registered.deviceGeneration,
      capabilityRevision: 1, capabilities: full,
    });
    const stale = await putProfile(gateway, root, {
      deviceGeneration: registered.deviceGeneration,
      expectedRevision: 0, capabilities: [],
    });
    expect(stale.status).toBe(409);
    expect(await stale.json()).toEqual({ error: "stale_capability_profile" });
    await runInDurableObject(gateway.stub, (_instance, state) => {
      expect(state.storage.sql.exec(
        "SELECT capability_revision, capability_names, device_generation FROM devices WHERE device_id = ?",
        deviceId,
      ).one()).toEqual({
        capability_revision: 1, capability_names: full.join(","),
        device_generation: registered.deviceGeneration,
      });
    });
  });

  it("validates bounded revisions and exact sorted optional names", () => {
    expect(validateCapabilityRevision(0)).toBe(0);
    expect(validateCapabilityRevision(Number.MAX_SAFE_INTEGER)).toBe(
      Number.MAX_SAFE_INTEGER,
    );
    for (const value of [-1, 1.5, Number.MAX_SAFE_INTEGER + 1, "1", null]) {
      expect(() => validateCapabilityRevision(value)).toThrow(
        "invalid_capability_revision",
      );
    }
    expect(validateOptionalCapabilities([
      "reaction_snapshots",
      "reply_references",
      "rich_text_events",
      "transient_status",
    ])).toEqual([
      "reaction_snapshots",
      "reply_references",
      "rich_text_events",
      "transient_status",
    ]);
    for (const value of [
      ["reply_references", "reaction_snapshots"],
      ["reply_references", "reply_references"],
      ["future_capability"],
      ["Rich_text_events"],
      Array.from({ length: 30 }, (_, index) => `future_${index}`),
    ]) {
      expect(() => validateOptionalCapabilities(value)).toThrow(
        "invalid_capabilities",
      );
    }
  });

  it("intersects the stored profile with the request without moving base capabilities", () => {
    expect(effectiveAppCapabilities(
      ["reaction_snapshots", "reply_references", "rich_text_events"],
      [...baseCapabilities, "reply_references", "transient_status"],
    )).toEqual([...baseCapabilities, "reply_references"]);
  });

  it("supports CAS, no-op, stale and exhausted revisions without changing generation", async () => {
    const gateway = await enrollGateway();
    const deviceId = crypto.randomUUID();
    const registered = await registerV2(gateway, deviceId);
    const root = profilePath(gateway, deviceId);

    const initial = await appRequest(
      gateway,
      `${root}?protocolVersion=2&accept=${allCapabilities.join(",")}` +
        `&deviceGeneration=${registered.deviceGeneration}`,
    );
    expect(initial.status).toBe(200);
    expect(await initial.json()).toEqual({
      protocolVersion: 2,
      deviceId,
      deviceGeneration: registered.deviceGeneration,
      capabilityRevision: 0,
      capabilities: [],
    });

    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Profile isolation",
    });

    await gateway.stub.submitUserMessage({
      ...gateway.access,
      channelId: channel.channelId,
      clientMessageId: "profile-isolation-event",
      text: "profile changes preserve delivery state",
    });
    const deliveryStateBefore = await profileIndependentState(gateway, deviceId);

    const changed = await putProfile(gateway, root, {
      deviceGeneration: registered.deviceGeneration,
      expectedRevision: 0,
      capabilities: ["reply_references"],
    });
    expect(changed.status).toBe(200);
    expect(await changed.json()).toEqual({
      protocolVersion: 2,
      deviceId,
      deviceGeneration: registered.deviceGeneration,
      capabilityRevision: 1,
      capabilities: ["reply_references"],
      changed: true,
    });
    expect(await profileIndependentState(gateway, deviceId)).toEqual(
      deliveryStateBefore,
    );

    const renewed = await registerV2(gateway, deviceId);
    expect(renewed.deviceGeneration).toBe(registered.deviceGeneration);
    const noOp = await putProfile(gateway, root, {
      deviceGeneration: registered.deviceGeneration,
      expectedRevision: 1,
      capabilities: ["reply_references"],
    });
    expect(await noOp.json()).toMatchObject({
      capabilityRevision: 1,
      changed: false,
    });

    const stale = await putProfile(gateway, root, {
      deviceGeneration: registered.deviceGeneration,
      expectedRevision: 0,
      capabilities: [],
    });
    expect(stale.status).toBe(409);
    expect(await stale.json()).toEqual({ error: "stale_capability_profile" });

    await runInDurableObject(gateway.stub, (_instance, state) => {
      state.storage.sql.exec(
        `UPDATE devices SET capability_revision = ?
         WHERE device_id = ?`,
        Number.MAX_SAFE_INTEGER,
        deviceId,
      );
    });
    const exhaustedNoOp = await putProfile(gateway, root, {
      deviceGeneration: registered.deviceGeneration,
      expectedRevision: Number.MAX_SAFE_INTEGER,
      capabilities: ["reply_references"],
    });
    expect(await exhaustedNoOp.json()).toMatchObject({
      capabilityRevision: Number.MAX_SAFE_INTEGER,
      changed: false,
    });
    const exhaustedChange = await putProfile(gateway, root, {
      deviceGeneration: registered.deviceGeneration,
      expectedRevision: Number.MAX_SAFE_INTEGER,
      capabilities: [],
    });
    expect(exhaustedChange.status).toBe(409);
    expect(await exhaustedChange.json()).toEqual({
      error: "capability_revision_exhausted",
    });

    expect(await gateway.stub.deleteDevice({ ...gateway.access, deviceId }))
      .toBe(true);
    const nextGeneration = await registerV2(gateway, deviceId);
    expect(nextGeneration.deviceGeneration).not.toBe(
      registered.deviceGeneration,
    );
    expect(gateway.stub.getCapabilityProfile({
      ...gateway.access,
      deviceId,
      deviceGeneration: nextGeneration.deviceGeneration,
    })).resolves.toMatchObject({ capabilityRevision: 0, capabilities: [] });
  });

  it("returns the exact unknown-name error and migrates a real schema-v7 shape", async () => {
    const gateway = await enrollGateway();
    const deviceId = crypto.randomUUID();
    const registered = await registerV2(gateway, deviceId);
    const root = profilePath(gateway, deviceId);
    const invalid = await putProfile(gateway, root, {
      deviceGeneration: registered.deviceGeneration,
      expectedRevision: 0,
      capabilities: ["future_capability"],
    });
    expect(invalid.status).toBe(422);
    expect(await invalid.json()).toEqual({ error: "invalid_capabilities" });

    await runInDurableObject(gateway.stub, async (_instance, state) => {
      await downgradeOperationalFixture(state);
      state.storage.sql.exec("ALTER TABLE devices DROP COLUMN capability_names");
      state.storage.sql.exec("ALTER TABLE devices DROP COLUMN capability_revision");
      state.storage.sql.exec("ALTER TABLE devices DROP COLUMN rich_app_socket_nonce");
      state.storage.sql.exec("DROP TABLE push_provider_admission");
      state.storage.sql.exec("DELETE FROM _sql_schema_migrations");
      state.storage.sql.exec(
        `INSERT INTO _sql_schema_migrations (version, applied_at)
         VALUES (7, ?)`,
        Date.now(),
      );
    });
    await evictDurableObject(gateway.stub, { webSockets: "close" });
    const fresh = env.GATEWAY_RELAY.getByName(gateway.gatewayId);
    await runInDurableObject(fresh, (_instance, state) => {
      expect(state.storage.sql
        .exec<{ count: number }>(
          "SELECT COUNT(*) AS count FROM gateway_meta",
        )
        .one().count).toBe(1);
      const columns = state.storage.sql
        .exec<{ name: string }>("PRAGMA table_info(devices)")
        .toArray()
        .map((row) => row.name);
      expect(columns).toEqual(expect.arrayContaining([
        "capability_names",
        "capability_revision",
        "rich_app_socket_nonce",
      ]));
      expect(state.storage.sql
        .exec<{ version: number }>(
          "SELECT MAX(version) AS version FROM _sql_schema_migrations",
        )
        .one().version).toBe(19);
    });
    expect(await fresh.getCapabilityProfile({
      ...gateway.access,
      deviceId,
      deviceGeneration: registered.deviceGeneration,
    })).toMatchObject({ capabilityRevision: 0, capabilities: [] });
  });
});

function appRequest(
  gateway: EnrolledGateway,
  path: string,
  init: RequestInit = {},
): Promise<Response> {
  const headers = new Headers(init.headers);
  headers.set("authorization", `Bearer test-account:${gateway.accountId}`);
  if (init.body !== undefined) headers.set("content-type", "application/json");
  return SELF.fetch(`https://relay.test${path}`, { ...init, headers });
}

async function registerV2(
  gateway: EnrolledGateway,
  deviceId: string,
): Promise<{ deviceGeneration: string }> {
  const response = await appRequest(
    gateway,
    `/v1/relay/gateways/${gateway.gatewayId}/devices?protocolVersion=2`,
    { method: "POST", body: JSON.stringify({ deviceId }) },
  );
  expect(response.status).toBe(201);
  return response.json<{ deviceGeneration: string }>();
}

function profilePath(gateway: EnrolledGateway, deviceId: string): string {
  return `/v1/relay/gateways/${gateway.gatewayId}/devices/${deviceId}` +
    "/capability-profile";
}

function putProfile(
  gateway: EnrolledGateway,
  root: string,
  body: {
    deviceGeneration: string;
    expectedRevision: number;
    capabilities: string[];
  },
): Promise<Response> {
  return appRequest(
    gateway,
    `${root}?protocolVersion=2&accept=${allCapabilities.join(",")}`,
    { method: "PUT", body: JSON.stringify(body) },
  );
}

function profileIndependentState(
  gateway: EnrolledGateway,
  deviceId: string,
): Promise<Record<string, unknown>> {
  return runInDurableObject(gateway.stub, (_instance, state) => {
    const device = state.storage.sql
      .exec<{
        device_generation: string;
        last_ack_cursor: number;
        push_revision: number;
      }>(
        `SELECT device_generation, last_ack_cursor, push_revision
         FROM devices WHERE device_id = ?`,
        deviceId,
      )
      .one();
    const count = (table: string): number =>
      state.storage.sql
        .exec<{ count: number }>(`SELECT COUNT(*) AS count FROM ${table}`)
        .one().count;
    return {
      ...device,
      eventRecipients: count("event_recipients"),
      events: count("app_events"),
      inbound: count("inbound_queue"),
      messages: count("messages"),
      pushes: count("push_deliveries"),
      submissions: count("user_submissions"),
    };
  });
}
