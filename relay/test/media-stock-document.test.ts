// SPDX-License-Identifier: MIT
import { SELF, runInDurableObject } from "cloudflare:test";
import { afterEach, describe, expect, it, vi } from "vitest";
import { fixedBaseV2Capabilities } from "../src/app-protocol";
import { createDescriptorFrame } from "../src/protocol";
import { enrollGateway, hermesAuthToken, qualifyMediaGateway } from "./helpers";
import { connectStockFixtureHermes, fixtureClientIp } from "./stock-fixture";
import stock from "./stock-media-v2026.9.24.json";

afterEach(() => vi.restoreAllMocks());

describe("incident release stock document boundary", () => {
  for (const capture of stock.captures) {
    for (const scheduled of [false, true]) {
      it(`stores and projects the adapter's ${capture.caller} document: ${capture.filename} (scheduled=${scheduled})`, async () => {
        const gateway = await enrollGateway();
        await qualifyMediaGateway(gateway);
        const channel = await gateway.stub.createChannel({ ...gateway.access, displayName: "Documents" });
        const deviceId = crypto.randomUUID();
        const device = await gateway.stub.registerDevice({ ...gateway.access, deviceId });
        const profile = await gateway.stub.putCapabilityProfile({
          ...gateway.access, deviceId, deviceGeneration: device.deviceGeneration,
          expectedRevision: 0, capabilities: ["private_media"],
        });
        const hermes = await connectStockFixtureHermes(gateway);
        try {
          hermes.send({ type: "hello", platform: "relay", botId: "" });
          expect(await hermes.next()).toEqual(createDescriptorFrame("linked", true));
          const userMessageId = crypto.randomUUID();
          const warm = await gateway.stub.submitUserMessage({
            ...gateway.access, channelId: channel.channelId,
            clientMessageId: userMessageId, text: "stock boundary",
          });
          const inbound = await hermes.next() as { event: { source: { user_id: string } }; bufferId: string };
          hermes.send({ type: "inbound_ack", bufferId: inbound.bufferId });
          const bytes = new Uint8Array(capture.bytes);
          const token = await hermesAuthToken(gateway.gatewayId, gateway.secret);
          const upload = await SELF.fetch("https://relay.test/relay/media", {
            method: "POST",
            headers: {
              ...capture.uploadHeaders,
              authorization: `Bearer ${token}`,
              "cf-connecting-ip": fixtureClientIp(gateway.accountId),
              "content-length": String(bytes.byteLength),
              // The incident stock release emits raw Unicode, which Python's HTTP
              // client cannot encode. Exercise the supported encoded HTTP boundary
              // for that name; the captured WS frame remains byte-for-byte stock.
              "x-media-filename": encodeURIComponent(capture.uploadHeaders["x-media-filename"]),
            },
            body: bytes,
          });
          expect(upload.status).toBe(201);
          const stored = await upload.json() as { id: string };
          const action = {
            ...capture.action, chat_id: channel.channelId,
            source_url: `https://relay.test/relay/media/${stored.id}`,
            metadata: { ...capture.action.metadata, user_id: inbound.event.source.user_id },
          };
          expect(stock.cacheState).toEqual({ user: { CHAT: "OWNER" }, chatType: { CHAT: "dm" }, scope: {}, profile: {} });
          expect(capture.action.metadata).toEqual({
            notify: true, _relay_logical_platform: "relay", user_id: "OWNER",
          });
          if (!scheduled) Reflect.deleteProperty(action.metadata, "_relay_logical_platform");
          const log = vi.spyOn(console, "log").mockImplementation(() => {});
          const send = async (value: Record<string, unknown>, requestId = crypto.randomUUID().replaceAll("-", "")) => {
            hermes.send({ type: "outbound", requestId, action: value });
            return await hermes.next();
          };
          const refuse = async (value: Record<string, unknown>, reason: string,
            errorCode = "invalid_action", metadataKey?: string, requestId?: string) => {
            log.mockClear();
            expect(await send(value, requestId)).toMatchObject({
              result: { success: false, error: errorCode === "invalid_action" ? "Action rejected" : errorCode },
            });
            const records = log.mock.calls.map(([line]) => JSON.parse(String(line)))
              .filter(record => record.code === "cloud.mediaAdmission.blocked" && record.phase === "preparation");
            expect(records).toHaveLength(1);
            expect(records[0]).toMatchObject({ reason, errorCode,
              ...(metadataKey === undefined ? {} : { metadataKey }),
            });
            if (requestId !== undefined) {
              const standard = requestId.length >= 1 && requestId.length <= 64 && !/[^A-Za-z0-9_.-]/.test(requestId);
              expect(records[0].requestId).toBe(standard ? requestId : "nonstandard");
              if (!standard) expect(JSON.stringify(records[0])).not.toContain(requestId);
            }
            return records[0];
          };
          if (!scheduled) {
            // Every preparation refusal leaves the upload usable by the valid frame.
            for (const [key, value] of [
              ["scope_id", "SCOPE"], ["profile", "default"], ["hermes_profile", "default"],
              ["parent_chat_id", crypto.randomUUID()], ["chat_type", "unknown"], ["format_hints", {}],
              ["_relay_logical_platform", "telegram"], ["job_id", {}], ["notify", "yes"],
              ["user_id", crypto.randomUUID()], ["thread_id", {}],
            ] as const) {
              await refuse({ ...action, metadata: { ...action.metadata, [key]: value } }, "metadata", "invalid_action", key);
            }
            const sentinel = "PRIVATE_SENTINEL<>/ request";
            await refuse({ ...action, metadata: { ...action.metadata, [sentinel]: sentinel } },
              "metadata", "invalid_action", "other", sentinel);
            expect(log.mock.calls.flat().join(" ")).not.toContain(sentinel);
            for (const requestId of ["a".repeat(65), "newline\n", "Safe_Req.123-".padEnd(64, "x")]) {
              await refuse({ ...action, unknown_top_level: true }, "shape", "invalid_action", undefined, requestId);
            }
            // Known refused keys report the first key only, never a value.
            const first = await refuse({ ...action, metadata: { scope_id: sentinel, profile: sentinel } },
              "metadata", "invalid_action", "scope_id");
            expect(JSON.stringify(first)).not.toContain(sentinel);
            for (const op of ["send", "edit"]) {
              expect(await send({ op, chat_id: channel.channelId, message_id: userMessageId,
                content: "text", metadata: { _relay_logical_platform: "relay" } }))
                .toMatchObject({ result: { success: false, error: "Action rejected" } });
            }
            await refuse({ ...action, unknown_top_level: true }, "shape");
            await refuse({ ...action, chat_id: crypto.randomUUID() }, "authority");
            const foreign = await enrollGateway();
            const foreignChannel = await foreign.stub.createChannel({ ...foreign.access, displayName: "Foreign" });
            await refuse({ ...action, chat_id: foreignChannel.channelId }, "authority");
            await gateway.stub.patchChannel({ ...gateway.access, channelId: channel.channelId, archived: true });
            await refuse(action, "authority");
            await gateway.stub.patchChannel({ ...gateway.access, channelId: channel.channelId, archived: false });
            await refuse({ ...action, source_url: "https://elsewhere.invalid/media" }, "source", "unsupported_media_source");
            await refuse({ ...action, source_url: `https://relay.test/relay/media/${crypto.randomUUID()}` },
              "object_or_recipient", "unsupported_media_source");
            await refuse({ ...action, message_id: userMessageId }, "message_conflict");
            await refuse({ ...action, filename: "mismatch.pdf" }, "upload_intent", "unsupported_media_source");
            // Simulate missing upload-action state without altering the uploaded object.
            const originalActionId = await runInDurableObject(gateway.stub, (_instance, state) => {
              const original = state.storage.sql.exec<{ media_action_id: string }>(
                "SELECT media_action_id FROM media_objects WHERE media_id = ?", stored.id,
              ).one().media_action_id;
              state.storage.sql.exec("UPDATE media_objects SET media_action_id = ? WHERE media_id = ?", crypto.randomUUID(), stored.id);
              return original;
            });
            try {
              await refuse(action, "upload_action");
            } finally {
              await runInDurableObject(gateway.stub, (_instance, state) => {
                state.storage.sql.exec("UPDATE media_objects SET media_action_id = ? WHERE media_id = ?", originalActionId, stored.id);
              });
            }
          }
          const delivered = await send(action) as { result: unknown };
          expect(delivered.result).toEqual({ success: true, message_id: expect.any(String) });
          const page = await gateway.stub.readEventsV2({
            ...gateway.access, deviceId, deviceGeneration: device.deviceGeneration,
            capabilityRevision: profile.capabilityRevision,
            acceptedCapabilities: [...fixedBaseV2Capabilities, "private_media"],
            afterCursor: warm.sequence, limit: 10,
          });
          const sha256 = Array.from(new Uint8Array(await crypto.subtle.digest("SHA-256", bytes)))
            .map(byte => byte.toString(16).padStart(2, "0")).join("");
          expect(page.kind).toBe("events");
          expect(page.events).toHaveLength(1);
          expect(page.events[0]).toMatchObject({ metadata: {
            contentKind: "media", media: { mediaId: stored.id, kind: "document",
              filename: capture.filename, size: bytes.byteLength, sha256 },
          } });
          await runInDurableObject(gateway.stub, (_instance, state) => {
            expect(state.storage.sql.exec<{ count: number }>(
              "SELECT COUNT(*) AS count FROM messages WHERE direction = 'hermes'",
            ).one().count).toBe(1);
          });
          expect(log.mock.calls.flat().join(" ")).not.toContain(capture.filename);
          expect(log.mock.calls.flat().join(" ")).not.toContain("SCOPE");
        } finally { hermes.close(); }
      });
    }
  }
});
