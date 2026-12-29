// SPDX-License-Identifier: MIT
import {
  fixedBaseV2Capabilities,
  type AppProtocolCapability,
} from "./app-protocol";

const optionalAppCapabilities = [
  "conversation_threads",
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
] as const satisfies readonly AppProtocolCapability[];

export type OptionalAppCapability = typeof optionalAppCapabilities[number];

export interface DeviceCapabilityProfile {
  deviceId: string;
  deviceGeneration: string;
  capabilityRevision: number;
  capabilities: readonly OptionalAppCapability[];
}

const capabilityNamePattern = /^[a-z][a-z0-9_]{0,63}$/;
const maximumOptionalCapabilities = 29;
const maximumSerializedCharacters = 4_096;

export function validateCapabilityRevision(value: unknown): number {
  if (!Number.isSafeInteger(value) || (value as number) < 0) {
    throw new Error("invalid_capability_revision");
  }
  return value as number;
}

export function validateOptionalCapabilities(
  value: unknown,
): readonly OptionalAppCapability[] {
  if (!Array.isArray(value) || value.length > maximumOptionalCapabilities) {
    throw new Error("invalid_capabilities");
  }
  const names: string[] = [];
  for (const item of value) {
    if (
      typeof item !== "string" ||
      !capabilityNamePattern.test(item) ||
      !optionalAppCapabilities.includes(item as OptionalAppCapability)
    ) {
      throw new Error("invalid_capabilities");
    }
    names.push(item);
  }
  if (
    names.join(",").length > maximumSerializedCharacters ||
    names.some((name, index) => index > 0 && names[index - 1]! >= name)
  ) {
    throw new Error("invalid_capabilities");
  }
  return names as OptionalAppCapability[];
}

export function parseStoredOptionalCapabilities(
  value: string,
): readonly OptionalAppCapability[] {
  return validateOptionalCapabilities(value === "" ? [] : value.split(","));
}

export function effectiveAppCapabilities(
  stored: readonly OptionalAppCapability[],
  requested: readonly AppProtocolCapability[],
): readonly AppProtocolCapability[] {
  const requestedSet = new Set(requested);
  return [
    ...fixedBaseV2Capabilities,
    ...stored.filter((name) => requestedSet.has(name)),
  ];
}

export function requestedOptionalCapabilities(
  capabilities: readonly AppProtocolCapability[],
): readonly OptionalAppCapability[] {
  const requested = new Set(capabilities);
  return optionalAppCapabilities.filter((name) => requested.has(name));
}
