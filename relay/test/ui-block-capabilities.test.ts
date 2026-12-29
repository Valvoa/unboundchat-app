// SPDX-License-Identifier: MIT
import { setPaidCloudPlan } from "./cloud-grant-fixture";
import { evictDurableObject, runInDurableObject } from "cloudflare:test";
import { describe, expect, it, vi } from "vitest";
import { validateOptionalCapabilities, type OptionalAppCapability } from "../src/app-capability-profile";
import { parseCapabilityAcceptance, fixedBaseV2Capabilities } from "../src/app-protocol";
import { createDescriptorFrame, MAX_FRAME_BYTES } from "../src/protocol";
import { uiBlocksLevel, type UiBlocksLevel } from "../src/ui-block-capabilities";
import { UI_BLOCKS_PLATFORM_HINT, UI_BLOCKS_V2_PLATFORM_HINT, UI_BLOCKS_V3_PLATFORM_HINT, UNBOUNDCHAT_PLATFORM_HINT } from "../src/presentation-hint";
import { connectHermes, enrollGateway, type EnrolledGateway, type SocketDriver } from "./helpers";

const v1 = ["ui_blocks_v1"] as const;
const v2 = ["ui_blocks_v2"] as const;
const both = [...v1, ...v2];
const v3 = ["ui_blocks_v3"] as const;
const all = [...both, ...v3];
const hintFor = (level: UiBlocksLevel) => level === "v3" ? UI_BLOCKS_V3_PLATFORM_HINT :
  level === "v2" ? UI_BLOCKS_V2_PLATFORM_HINT : level === "v1" ? UI_BLOCKS_PLATFORM_HINT : "";

async function device(gateway: EnrolledGateway, capabilities: readonly OptionalAppCapability[]) {
  const deviceId = crypto.randomUUID();
  const registered = await gateway.stub.registerDevice({ ...gateway.access, deviceId });
  const profile = await gateway.stub.putCapabilityProfile({ ...gateway.access, deviceId,
    deviceGeneration: registered.deviceGeneration, expectedRevision: 0, capabilities });
  return { deviceId, registered, profile };
}

async function connected(gateway: EnrolledGateway, hint: string) {
  const socket = await connectHermes(gateway.gatewayId, gateway.secret);
  // This is the unmodified stock hello. No gateway patch or custom command.
  socket.send({ type: "hello", platform: "relay", botId: "" });
  expect(await socket.next()).toMatchObject({ type: "descriptor",
    descriptor: { platform_hint: UNBOUNDCHAT_PLATFORM_HINT + hint } });
  return socket;
}

async function reconnectClose(socket: SocketDriver) {
  let timer: ReturnType<typeof setTimeout> | undefined;
  try {
    return await Promise.race([
      socket.closed(),
      new Promise<never>((_resolve, reject) => {
        timer = setTimeout(() => reject(new Error("ui_capability_reconnect_timeout")), 2_000);
      }),
    ]);
  } finally { if (timer !== undefined) clearTimeout(timer); }
}

describe("UI block capability generations", () => {
  it("requires ui fence language and a JSON type in the v2 hint", () => {
    expect(UI_BLOCKS_V2_PLATFORM_HINT).toContain(
      'The fence language is always ui, never the type name; the JSON always includes "type".',
    );
    expect(UI_BLOCKS_V2_PLATFORM_HINT).toContain(
      '```ui\n{"type":"recipe","title":"Eggs","servings":1,"ingredients":[{"qty":1,"name":"egg"}],"steps":["Cook."]}\n```',
    );
  });

  it("keeps compact v2/v3 hints complete, bounded and correctly scoped", () => {
    for (const [hint, count, ceiling] of [
      [UI_BLOCKS_V2_PLATFORM_HINT, 24, 12500],
      [UI_BLOCKS_V3_PLATFORM_HINT, 33, 18300],
    ] as const) {
      expect(hint.length).toBeLessThanOrEqual(ceiling);
      expect(hint).toContain("feelings, emotional support, small talk");
      if (count === 33) expect(hint).toContain("user-supplied or tool-returned market quote snapshots");
      expect(hint).toContain("\n\nStart EVERY answer with 1–3 plain sentences");
      expect(hint).toContain("Never append unasked follow-up menus");
      expect(hint).toContain("If open is supplied, now is required");
      expect(hint).toContain("Close EVERY fence");
      expect(hint).toContain("within ONE message");
      const entries = [...hint.matchAll(/^- "([a-z]+)": /gm)].map((m) => m[1]);
      expect(entries).toHaveLength(count);
      expect(new Set(entries).size).toBe(count);
      const examples = [...hint.matchAll(/^\s*(\{[^\n]+\})\s*$/gm)]
        .map((m) => JSON.parse(m[1]!) as { type: string });
      expect(examples).toHaveLength(count + 1);
      expect(examples.slice(1).map((e) => e.type)).toEqual(entries);
    }
    for (const type of ["ticker", "booking", "news"]) {
      expect(UI_BLOCKS_V2_PLATFORM_HINT).not.toContain(type);
    }
    for (const type of ["news", "quote", "score", "booking", "flight", "contact", "ticker", "progress", "tree"]) {
      expect(UI_BLOCKS_V2_PLATFORM_HINT).not.toContain(`- "${type}":`);
      expect(UI_BLOCKS_V3_PLATFORM_HINT).toContain(`- "${type}":`);
    }
  });

  it("negotiates v3 discovery and stores all generations", () => {
    const offered = [...fixedBaseV2Capabilities, ...all];
    const accepted = parseCapabilityAcceptance([[...offered, "future_capability"].join(",")]);
    expect(accepted?.accepted).toEqual(offered);
    expect(validateOptionalCapabilities(all)).toEqual(all);
  });

  it("adds the right hint to every rich descriptor, preserving base and media", () => {
    for (const profile of ["base", "rich", "controls", "linked"] as const) {
      for (const media of [false, true]) {
        for (const level of ["none", "v1", "v2", "v3"] as const) {
          const frame = createDescriptorFrame(profile, media, level);
          if (profile === "base") expect(frame.descriptor).not.toHaveProperty("platform_hint");
          else expect(frame.descriptor).toHaveProperty("platform_hint", UNBOUNDCHAT_PLATFORM_HINT +
            hintFor(level));
          expect(new Set<string>(frame.descriptor.supported_ops).has("send_media")).toBe(media);
          expect(new TextEncoder().encode(JSON.stringify(frame)).byteLength).toBeLessThan(MAX_FRAME_BYTES);
        }
      }
    }
  });

  const selections: { devices: readonly (readonly OptionalAppCapability[])[]; level: UiBlocksLevel }[] = [
    { devices: [], level: "none" },
    { devices: [all, all], level: "v3" },
    { devices: [v3], level: "v3" },
    { devices: [all, both], level: "v2" },
    { devices: [all, v1], level: "v1" },
    { devices: [all, []], level: "none" },
    { devices: [v3, v1], level: "none" },
    { devices: [[]], level: "none" },
    { devices: [v1], level: "v1" },
    { devices: [v2], level: "v2" },
    { devices: [both], level: "v2" },
    { devices: [both, v1], level: "v1" },
    { devices: [both, v2], level: "v2" },
    { devices: [v1, v2], level: "none" },
    { devices: [both, []], level: "none" },
  ];
  for (const [index, selection] of selections.entries()) {
    it(`selects ${selection.level} for recipient set ${index}`, async () => {
      const gateway = await enrollGateway();
      for (const capabilities of selection.devices) await device(gateway, capabilities);
      expect(await runInDurableObject(gateway.stub, (_instance, state) =>
        uiBlocksLevel(state.storage.sql))).toBe(selection.level);
      const socket = await connected(gateway, hintFor(selection.level));
      socket.close();
    });
  }

  it("re-handshakes after upgrades, downgrades and a newly registered old device", async () => {
    const gateway = await enrollGateway();
    const first = await device(gateway, []);
    let socket = await connected(gateway, "");
    try {
      await gateway.stub.putCapabilityProfile({ ...gateway.access, deviceId: first.deviceId,
        deviceGeneration: first.registered.deviceGeneration, expectedRevision: 0, capabilities: v1 });
      expect(await reconnectClose(socket)).toEqual({ code: 1012, reason: "reconnected" });
      socket = await connected(gateway, UI_BLOCKS_PLATFORM_HINT);
      await gateway.stub.putCapabilityProfile({ ...gateway.access, deviceId: first.deviceId,
        deviceGeneration: first.registered.deviceGeneration, expectedRevision: 1, capabilities: both });
      expect((await reconnectClose(socket)).code).toBe(1012);
      socket = await connected(gateway, UI_BLOCKS_V2_PLATFORM_HINT);
      const second = await gateway.stub.registerDevice({ ...gateway.access, deviceId: crypto.randomUUID() });
      expect((await reconnectClose(socket)).code).toBe(1012);
      socket = await connected(gateway, "");
      await gateway.stub.deleteDevice({ ...gateway.access, deviceId: second.deviceId });
      expect((await reconnectClose(socket)).code).toBe(1012);
      socket = await connected(gateway, UI_BLOCKS_V2_PLATFORM_HINT);
      await gateway.stub.putCapabilityProfile({ ...gateway.access, deviceId: first.deviceId,
        deviceGeneration: first.registered.deviceGeneration, expectedRevision: 2, capabilities: v1 });
      expect((await reconnectClose(socket)).code).toBe(1012);
      socket = await connected(gateway, UI_BLOCKS_PLATFORM_HINT);
    } finally { socket.close(); }
  });

  it("re-handshakes v2 to v3 when the last v2-only recipient is removed", async () => {
    const gateway = await enrollGateway();
    await device(gateway, all);
    const blocker = await device(gateway, both);
    let socket = await connected(gateway, UI_BLOCKS_V2_PLATFORM_HINT);
    try {
      await gateway.stub.deleteDevice({ ...gateway.access, deviceId: blocker.deviceId });
      expect(await reconnectClose(socket)).toEqual({ code: 1012, reason: "reconnected" });
      socket = await connected(gateway, UI_BLOCKS_V3_PLATFORM_HINT);
    } finally { socket.close(); }
  });

  it("re-handshakes v3 to v2 when a v2-only recipient connects", async () => {
    const gateway = await enrollGateway();
    await device(gateway, all);
    expect(await runInDurableObject(gateway.stub, (_instance, state) =>
      uiBlocksLevel(state.storage.sql))).toBe("v3");
    let socket = await connected(gateway, UI_BLOCKS_V3_PLATFORM_HINT);
    try {
      // Registration first has unknown support; its profile then selects v2.
      await device(gateway, both);
      expect(await reconnectClose(socket)).toEqual({ code: 1012, reason: "reconnected" });
      socket = await connected(gateway, UI_BLOCKS_V2_PLATFORM_HINT);
    } finally { socket.close(); }
  });

  it("re-handshakes directly from v3 to v2 when a recipient drops v3", async () => {
    const gateway = await enrollGateway();
    const first = await device(gateway, all);
    let socket = await connected(gateway, UI_BLOCKS_V3_PLATFORM_HINT);
    try {
      await gateway.stub.putCapabilityProfile({ ...gateway.access, deviceId: first.deviceId,
        deviceGeneration: first.registered.deviceGeneration, expectedRevision: 1, capabilities: both });
      expect(await reconnectClose(socket)).toEqual({ code: 1012, reason: "reconnected" });
      socket = await connected(gateway, UI_BLOCKS_V2_PLATFORM_HINT);
    } finally { socket.close(); }
  });

  it("keeps the socket for renewals, no-op profiles and unrelated capability changes", async () => {
    const gateway = await enrollGateway();
    const first = await device(gateway, both);
    const blocker = await device(gateway, []);
    const socket = await connected(gateway, "");
    try {
      await gateway.stub.registerDevice({ ...gateway.access, deviceId: first.deviceId });
      const unchanged = await gateway.stub.putCapabilityProfile({ ...gateway.access, deviceId: first.deviceId,
        deviceGeneration: first.registered.deviceGeneration, expectedRevision: 1, capabilities: both });
      expect(unchanged.changed).toBe(false);
      await gateway.stub.putCapabilityProfile({ ...gateway.access, deviceId: first.deviceId,
        deviceGeneration: first.registered.deviceGeneration, expectedRevision: 1,
        capabilities: ["interactive_prompts", ...both] });
      // A recipient changes its generation support, but the gateway stays none.
      await gateway.stub.putCapabilityProfile({ ...gateway.access, deviceId: first.deviceId,
        deviceGeneration: first.registered.deviceGeneration, expectedRevision: 2, capabilities: v1 });
      expect(blocker.deviceId).not.toBe(first.deviceId);
      socket.send({ type: "hello", platform: "relay", botId: "" });
      expect(await socket.next()).toMatchObject({ descriptor: { platform_hint: UNBOUNDCHAT_PLATFORM_HINT } });
    } finally { socket.close(); }
  });

  it("retains the selected level across socket hibernation", async () => {
    const gateway = await enrollGateway();
    const first = await device(gateway, both);
    let socket = await connected(gateway, UI_BLOCKS_V2_PLATFORM_HINT);
    try {
      await evictDurableObject(gateway.stub, { webSockets: "hibernate" });
      await gateway.stub.registerDevice({ ...gateway.access, deviceId: first.deviceId });
      socket.send({ type: "hello", platform: "relay", botId: "" });
      expect(await socket.next()).toMatchObject({ descriptor: {
        platform_hint: UNBOUNDCHAT_PLATFORM_HINT + UI_BLOCKS_V2_PLATFORM_HINT,
      } });
      await evictDurableObject(gateway.stub, { webSockets: "hibernate" });
      await gateway.stub.putCapabilityProfile({ ...gateway.access, deviceId: first.deviceId,
        deviceGeneration: first.registered.deviceGeneration, expectedRevision: 1, capabilities: v1 });
      expect((await reconnectClose(socket)).code).toBe(1012);
      socket = await connected(gateway, UI_BLOCKS_PLATFORM_HINT);
      await gateway.stub.deleteDevice({ ...gateway.access, deviceId: first.deviceId });
      expect((await reconnectClose(socket)).code).toBe(1012);
      socket = await connected(gateway, "");
    } finally { socket.close(); }
  });

  it("ignores revoked and expired recipients and re-handshakes when a blocker expires", async () => {
    const gateway = await enrollGateway();
    await device(gateway, both);
    const revoked = await device(gateway, []);
    await gateway.stub.deleteDevice({ ...gateway.access, deviceId: revoked.deviceId });
    const expired = await device(gateway, []);
    const expiry = Date.now() + 60_000;
    await runInDurableObject(gateway.stub, (_instance, state) => {
      state.storage.sql.exec("UPDATE devices SET expires_at=? WHERE device_id=?", expiry, expired.deviceId);
    });
    const socket = await connected(gateway, "");
    const clock = vi.spyOn(Date, "now").mockReturnValue(expiry + 1);
    try {
      await gateway.stub.getStatus(gateway.access);
      expect((await reconnectClose(socket)).code).toBe(1012);
      const next = await connected(gateway, UI_BLOCKS_V2_PLATFORM_HINT);
      next.close();
    } finally { clock.mockRestore(); socket.close(); }
  });

  it("reports missing support through ops with hashed device references only", async () => {
    const gateway = await enrollGateway();
    await setPaidCloudPlan(gateway.stub);
    const current = await device(gateway, all);
    const previous = await device(gateway, both);
    const old = await device(gateway, v1);
    const legacy = await device(gateway, []);
    const revoked = await device(gateway, []);
    await gateway.stub.deleteDevice({ ...gateway.access, deviceId: revoked.deviceId });
    const status = (await gateway.stub.operatorStatus(gateway.access)).uiBlocks;
    expect(status.level).toBe("none");
    expect(status.devices).toHaveLength(4);
    expect(status.devices.map(({ missingV1, missingV2, missingV3 }) => [missingV1, missingV2, missingV3]))
      .toEqual(expect.arrayContaining([[false, false, false], [false, false, true], [false, true, true], [true, true, true]]));
    for (const row of status.devices) expect(row.deviceRef).toMatch(/^[a-f0-9]{16}$/);
    for (const raw of [current.deviceId, previous.deviceId, old.deviceId, legacy.deviceId, revoked.deviceId])
      expect(JSON.stringify(status)).not.toContain(raw);
  });

  it("replays unacknowledged stock work after the capability reconnect", async () => {
    const gateway = await enrollGateway();
    const first = await device(gateway, v1);
    const channel = await gateway.stub.createChannel({ ...gateway.access, displayName: "Synthetic UI replay" });
    let socket = await connected(gateway, UI_BLOCKS_PLATFORM_HINT);
    try {
      const result = await gateway.stub.submitUserMessage({ ...gateway.access, channelId: channel.channelId,
        clientMessageId: "ui-capability-replay", text: "Synthetic replay" });
      const original = await socket.next();
      expect(original).toMatchObject({ type: "inbound", bufferId: result.bufferId });
      await gateway.stub.putCapabilityProfile({ ...gateway.access, deviceId: first.deviceId,
        deviceGeneration: first.registered.deviceGeneration, expectedRevision: 1, capabilities: both });
      expect((await reconnectClose(socket)).code).toBe(1012);
      socket = await connected(gateway, UI_BLOCKS_V2_PLATFORM_HINT);
      expect(await socket.next()).toEqual(original);
      socket.send({ type: "inbound_ack", bufferId: result.bufferId });
    } finally { socket.close(); }
  });
});
