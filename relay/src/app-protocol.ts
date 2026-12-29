// SPDX-License-Identifier: MIT
type AppProtocolVersion = 1 | 2 | 3;

export const fixedBaseV2Capabilities = [
  "typed_text_actions",
  "typed_text_events",
  "history_gaps",
] as const;

export const implementedAppCapabilities = [
  "typed_text_actions",
  "typed_text_events",
  "history_gaps",
  "history_gap_counts",
  "interactive_prompts",
  "linked_threads",
  "live_stop",
  "long_text",
  "private_media",
  "reaction_snapshots",
  "reply_references",
  "rich_text_events",
  "transient_status",
  "ui_blocks_v1",
  "ui_blocks_v2",
  "ui_blocks_v3",
] as const;

const implementedConversationCapabilities = ["conversation_threads",...implementedAppCapabilities] as const;

export type AppProtocolCapability =
  typeof implementedConversationCapabilities[number];

const capabilityNamePattern = /^[a-z][a-z0-9_]{0,63}$/;
const maximumCapabilityNames = 32;
const maximumCapabilityOfferCharacters = 4_096;

interface CapabilityAcceptance {
  offered: ReadonlySet<string>;
  accepted: readonly AppProtocolCapability[];
}

const appProtocolV1 = {
  protocolVersion: 1,
  capabilities: [],
  actions: ["send_text"],
  eventTypes: ["message_created", "message_edited"],
} as const;

const appProtocolV2 = {
  protocolVersion: 2,
  capabilities: implementedAppCapabilities,
  actions: ["send_text"],
  eventTypes: ["message_created", "message_edited"],
} as const;

export function parseAppProtocolVersion(
  value: string | null,
): AppProtocolVersion | null {
  if (value === null || value === "1") return 1;
  if (value === "2") return 2;
  if (value === "3") return 3;
  return null;
}

export function parseMaximumProtocolVersion(value: string | null): number | null {
  if (value === null || !/^\d+$/.test(value)) return null;
  const parsed = Number(value);
  return Number.isSafeInteger(parsed) && parsed > 0 ? parsed : null;
}

export function parseCapabilityAcceptance(
  values: readonly string[],
): CapabilityAcceptance | null {
  if (values.length === 0) {
    return {
      offered: new Set(fixedBaseV2Capabilities),
      accepted: [...fixedBaseV2Capabilities],
    };
  }
  if (values.length !== 1) return null;
  const raw = values[0] ?? "";
  if (raw.length > maximumCapabilityOfferCharacters) return null;
  const names = raw === "" ? [] : raw.split(",");
  if (names.length > maximumCapabilityNames) return null;
  const offered = new Set<string>();
  for (const name of names) {
    if (!capabilityNamePattern.test(name) || offered.has(name)) return null;
    offered.add(name);
  }
  return {
    offered,
    accepted: implementedConversationCapabilities.filter((name) => offered.has(name)),
  };
}

export function offersFixedBaseV2(
  acceptance: CapabilityAcceptance,
): boolean {
  return fixedBaseV2Capabilities.every((name) => acceptance.offered.has(name));
}

export function validateAcceptedCapabilityIntersection(
  value: unknown = fixedBaseV2Capabilities,
): readonly AppProtocolCapability[] {
  if (!Array.isArray(value) || value.length > maximumCapabilityNames) {
    throw new Error("invalid_capabilities");
  }
  const names = new Set<string>();
  for (const name of value) {
    if (
      typeof name !== "string" ||
      !capabilityNamePattern.test(name) ||
      !implementedConversationCapabilities.includes(name as AppProtocolCapability) ||
      names.has(name)
    ) {
      throw new Error("invalid_capabilities");
    }
    names.add(name);
  }
  if (!fixedBaseV2Capabilities.every((name) => names.has(name))) {
    throw new Error("invalid_capabilities");
  }
  return implementedConversationCapabilities.filter((name) => names.has(name));
}

export function protocolDescriptor(
  maximumVersion: number,
  acceptedCapabilities: readonly AppProtocolCapability[] =
    fixedBaseV2Capabilities,
) {
  return protocolDescriptorForHermesProfile(
    maximumVersion,
    acceptedCapabilities,
    "rich",
  );
}

export function protocolDescriptorForHermesProfile(
  maximumVersion: number,
  acceptedCapabilities: readonly AppProtocolCapability[] =
    fixedBaseV2Capabilities,
  descriptorProfile: import("./protocol").HermesDescriptorProfile,
) {
  if (maximumVersion < 2) return appProtocolV1;
  const v3 = maximumVersion >= 3 && acceptedCapabilities.includes("conversation_threads");
  acceptedCapabilities = v3 ? acceptedCapabilities : acceptedCapabilities.filter(name => name !== "conversation_threads");
  const effectiveCapabilities = descriptorProfile === "linked"
    ? acceptedCapabilities
    : acceptedCapabilities.filter((name) => name !== "linked_threads");
  return {
    ...appProtocolV2,
    protocolVersion: v3 ? 3 : 2,
    capabilities: effectiveCapabilities,
    actions: [
      "send_text",
      ...(effectiveCapabilities.includes("reply_references") ? ["send_reply"] : []),
      ...(effectiveCapabilities.includes("interactive_prompts") ? ["answer_prompt"] : []),
      ...(effectiveCapabilities.includes("live_stop") ? ["stop_run"] : []),
      ...(effectiveCapabilities.includes("private_media") ? ["send_media"] : []),
    ],
  };
}

export interface SendMediaAction extends Record<string, unknown> {
  type: "send_media";
  channelId: string;
  clientMessageId: string;
  mediaActionId: string;
  mediaId: string;
  mediaKind: import("./app-event-projector").StoredMediaKind;
  caption: string;
  replyToMessageId?: string;
}

export function isSendMediaAction(
  value: Record<string, unknown>,
): value is SendMediaAction {
  const withReply = Object.hasOwn(value, "replyToMessageId");
  const expected = [
    "caption",
    "channelId",
    "clientMessageId",
    "mediaActionId",
    "mediaId",
    "mediaKind",
    ...(withReply ? ["replyToMessageId"] : []),
    "type",
  ].sort();
  const keys = Object.keys(value).sort();
  return keys.length === expected.length &&
    keys.every((key, index) => key === expected[index]) &&
    value.type === "send_media" &&
    typeof value.channelId === "string" &&
    typeof value.clientMessageId === "string" &&
    typeof value.mediaActionId === "string" &&
    typeof value.mediaId === "string" &&
    (value.mediaKind === "image" || value.mediaKind === "video" ||
      value.mediaKind === "document" || value.mediaKind === "voice" ||
      value.mediaKind === "audio") &&
    typeof value.caption === "string" &&
    (!withReply || typeof value.replyToMessageId === "string");
}

export function isSendTextAction(value: Record<string, unknown>): value is {
  type: "send_text";
  channelId: string;
  clientMessageId: string;
  text: string;
} {
  const keys = Object.keys(value).sort();
  const expected = ["channelId", "clientMessageId", "text", "type"];
  return keys.length === expected.length &&
    keys.every((key, index) => key === expected[index]) &&
    value.type === "send_text" &&
    typeof value.channelId === "string" &&
    typeof value.clientMessageId === "string" &&
    typeof value.text === "string";
}

export function isSendReplyAction(value: Record<string, unknown>): value is {
  type: "send_reply";
  channelId: string;
  clientMessageId: string;
  replyToMessageId: string;
  text: string;
} {
  const keys = Object.keys(value).sort();
  const expected = [
    "channelId",
    "clientMessageId",
    "replyToMessageId",
    "text",
    "type",
  ];
  return keys.length === expected.length &&
    keys.every((key, index) => key === expected[index]) &&
    value.type === "send_reply" &&
    typeof value.channelId === "string" &&
    typeof value.clientMessageId === "string" &&
    typeof value.replyToMessageId === "string" &&
    typeof value.text === "string";
}
