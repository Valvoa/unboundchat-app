// SPDX-License-Identifier: MIT
import { describe, expect, it } from "vitest";
import { isV3Contract } from "../src/conversation-protocol";
interface Fixture { keys: string[]; sample: Record<string, unknown>; contract: string }
const files = {
  ...import.meta.glob("./fixtures/app-contract/v3-*.json", { eager: true, import: "default" }),
  ...import.meta.glob("./fixtures/app-contract/connector-produced/v3-*.json", { eager: true, import: "default" }),
} as Record<string, Omit<Fixture, "contract">>;
const contracts: Record<string, string> = {
  "ack-media-failed-request": "AckRequest",
  "ack-media-failed-result": "AckResult",
  "ack-media-request": "AckRequest",
  "ack-media-result": "AckResult",
  "ack-request": "AckRequest",
  "ack-result": "AckResult",
  "address": "ConversationAddress",
  "answer-prompt": "AnswerPromptAction",
  "capability-profile-request": "CapabilityProfileRequest",
  "capability-profile-update": "CapabilityProfile",
  "capability-profile": "CapabilityProfile",
  "conversation-list-last-page": "ConversationListPage",
  "conversation-list-page": "ConversationListPage",
  "delete-request": "DeleteConversationRequest",
  "delete-result": "ConversationDescriptor",
  "descriptor-agent-thread": "ConversationDescriptor",
  "descriptor-child": "ConversationDescriptor",
  "descriptor-cron": "ConversationDescriptor",
  "descriptor-deleted": "ConversationDescriptor",
  "descriptor-legacy-root": "ConversationDescriptor",
  "descriptor-thread": "ConversationDescriptor",
  "device-registration-request": "DeviceRegistrationRequest",
  "device-registration": "DeviceRegistration",
  "durable-event-metadata-media": "DurableEvent",
  "durable-event-metadata-prompt": "DurableEvent",
  "durable-event-metadata-rich-reactions": "DurableEvent",
  "durable-event-metadata-rich-reply": "DurableEvent",
  "durable-event-metadata-rich": "DurableEvent",
  "durable-event": "DurableEvent",
  "durable-frame": "DurableFrame",
  "error-conversation-deleted": "ConversationError",
  "error-conversation-identity-quota-exceeded": "ConversationError",
  "error-conversation-not-found": "ConversationError",
  "error-conversation-quota-exceeded": "ConversationError",
  "error-idempotency-conflict": "ConversationError",
  "error-revision-conflict": "ConversationError",
  "error-topology-changed": "ConversationError",
  "events-empty": "EventPage",
  "events-gap": "EventPage",
  "events-page": "EventPage",
  "events-query": "EventsQuery",
  "gap-complete": "HistoryGap",
  "gap-incomplete": "HistoryGap",
  "list-query-next": "ConversationListQuery",
  "list-query": "ConversationListQuery",
  "live-clear": "TransientStatusClear",
  "live-frame-with-turn-id": "LiveFrame",
  "live-frame": "LiveFrame",
  "live-reset": "TransientStatusReset",
  "live-status": "TransientStatus",
  "media-download-query": "MediaDownloadQuery",
  "media-status-unknown": "MediaActionStatus",
  "media-status": "MediaActionStatus",
  "media-upload-intent": "MediaUploadIntent",
  "message-accepted": "MessageAccepted",
  "patch-clear-title": "PatchConversationRequest",
  "patch-request": "PatchConversationRequest",
  "patch-result": "ConversationDescriptor",
  "preview-read": "PreviewReadQuery",
  "prompt-answer-accepted": "PromptAnswerAccepted",
  "protocol": "ProtocolDescriptor",
  "scoped-query": "ScopedQuery",
  "send-media-reply": "SendMediaAction",
  "send-media": "SendMediaAction",
  "send-reply": "SendReplyAction",
  "send-text": "SendTextAction",
  "stop-requested": "StopRequested",
  "stop-run": "StopRunAction",
  "topology-hint": "TopologyChanged",
  "upload-headers": "UploadHeaders"
};
const fixtures = Object.entries(files).map(([path, f]) => {
  const name = path.split("/").at(-1)!.slice(3, -5);
  const contract = contracts[name];
  if (!contract) throw new Error("unmapped_contract_fixture");
  return [path, { ...f, contract }] as const;
});
function sample(suffix: string): Fixture {
  const fixture = fixtures.find(([path]) => path.endsWith(`/v3-${suffix}.json`))?.[1];
  if (!fixture) throw new Error("missing_contract_fixture");
  return fixture;
}
function rejects(contract: string, value: unknown) { expect(isV3Contract(contract, value)).toBe(false); }
describe("frozen conversation protocol v3", () => {
  it("has the shared corpus", () => expect(fixtures.length).toBeGreaterThan(50));
  for (const [path, f] of fixtures) {
    it(`${path}: exact keys and strict value checks`, () => {
      expect(Object.keys(f.sample).sort()).toEqual([...f.keys].sort());
      expect(isV3Contract(f.contract, f.sample)).toBe(true);
      rejects(f.contract, { ...f.sample, unexpected: true });
      for (const key of f.keys) {
        const optional = ["missed", "changed", "mediaDispositions", "limit"].includes(key) ||
          key === "replyToMessageId" && f.contract === "SendMediaAction" ||
          key === "topologyRevision" && f.contract === "ConversationListQuery" && f.sample.after === 0;
        if (!optional) {
          const missing = { ...f.sample }; delete missing[key]; rejects(f.contract, missing);
        }
        rejects(f.contract, { ...f.sample, [key]: {} });
        if ((key.endsWith("Id") && !["gatewayId", "promptId", "optionId", "replyToMessageId", "messageId", "promptMessageId", "jobId"].includes(key)) || key.endsWith("Generation")) rejects(f.contract, { ...f.sample, [key]: "bad-uuid" });
      }
      if ("protocolVersion" in f.sample) rejects(f.contract, { ...f.sample, protocolVersion: 2 });
    });
  }
  it("validates an optional opaque turn ID in the nested active status", () => {
    const { contract, sample: frame } = sample("live-frame-with-turn-id");
    const { turnId, ...event } = frame.event as Record<string, unknown>;
    expect(isV3Contract(contract, { ...frame, event })).toBe(true);
    for (const value of [turnId, "a".repeat(200), "🧵".repeat(100)]) {
      expect(isV3Contract(contract, { ...frame, event: { ...event, turnId: value } })).toBe(true);
    }
    for (const value of [null, "", 7, "\ud800", "\udc00", "a".repeat(201), "🧵".repeat(100) + "a"]) {
      rejects(contract, { ...frame, event: { ...event, turnId: value } });
    }
    rejects(contract, { ...frame, event: { ...event, turnId, unexpected: true } });
    rejects(contract, { ...frame, turnId });
    for (const name of ["live-clear", "live-reset", "topology-hint"]) {
      rejects(contract, { ...frame, event: { ...sample(name).sample, turnId } });
    }
  });
  it("rejects an extra key mutation", () => {
    const f = sample("send-text"); rejects(f.contract, { ...f.sample, extra: true });
  });
  it("counts title scalars, rejects 121 and malformed Unicode", () => {
    const f = sample("descriptor-thread");
    expect(isV3Contract(f.contract, { ...f.sample, title: "🧵".repeat(120) })).toBe(true);
    rejects(f.contract, { ...f.sample, title: "🧵".repeat(121) });
    rejects(f.contract, { ...f.sample, title: "\ud800" });
    const patch = sample("patch-request"); rejects(patch.contract, { ...patch.sample, title: "x".repeat(121) });
  });
  it("rejects nested mismatches and false exact counts", () => {
    const f = sample("durable-event");
    rejects(f.contract, { ...f.sample, conversationId: "44444444-4444-4444-8444-444444444444" });
    rejects(f.contract, { ...f.sample, metadata: { ...(f.sample.metadata as object), extra: true } });
    const gap = sample("gap-complete"); rejects(gap.contract, { ...gap.sample, countsComplete: false });
    const page = sample("list-query-next"); const missing = { ...page.sample }; delete missing.topologyRevision; rejects(page.contract, missing);
    const media = sample("media-status"); const bad = JSON.parse(JSON.stringify(media.sample));
    bad.sendIntent.conversationId = "44444444-4444-4444-8444-444444444444"; rejects(media.contract, bad);
    const deleted = sample("descriptor-deleted");
    rejects(deleted.contract, { ...deleted.sample, title: "retained title" });
    rejects(deleted.contract, { ...deleted.sample, jobId: "retained-job" });
  });
  it("rejects nonobjects, unsafe revisions and null optional fields", () => {
    for (const value of [null, [], "text", 3, true]) rejects("SendTextAction", value);
    const f = sample("patch-request");
    for (const value of [-1, 0, 1.5, Number.MAX_SAFE_INTEGER + 1]) rejects(f.contract, { ...f.sample, expectedRevision: value });
    const media = sample("send-media"); rejects(media.contract, { ...media.sample, replyToMessageId: null });
  });
});
