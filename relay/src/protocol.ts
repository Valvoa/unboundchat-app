// SPDX-License-Identifier: MIT
import type { UiBlocksLevel } from "./ui-block-capabilities";
import { UNBOUNDCHAT_PLATFORM_HINT, UI_BLOCKS_PLATFORM_HINTS } from "./presentation-hint";
import { decodeBase64Url } from "./crypto";
import { isGatewayId } from "./operation-protocol";

export { isGatewayId } from "./operation-protocol";

export const MAX_MESSAGE_LENGTH = 4096;
export const MAX_FRAME_BYTES = 64 * 1024;
export const AUTH_TTL_SECONDS = 300;

const descriptorBase = {
  type: "descriptor",
  descriptor: {
    contract_version: 1,
    platform: "relay",
    label: "UnboundChat",
    max_message_length: MAX_MESSAGE_LENGTH,
    supports_draft_streaming: false,
    supports_edit: true,
    supports_threads: false,
    markdown_dialect: "plain",
    len_unit: "chars",
    pii_safe: false,
    supported_ops: ["send", "edit", "typing", "follow_up", "get_chat_info"],
  },
} as const;

const descriptorRich = {
  type: "descriptor",
  descriptor: {
    ...descriptorBase.descriptor,
    platform_hint: UNBOUNDCHAT_PLATFORM_HINT,
    markdown_dialect: "markdown",
    supports_block_formatting: true,
    supported_ops: [
      "send",
      "edit",
      "typing",
      "react",
      "follow_up",
      "get_chat_info",
    ],
  },
} as const;

const descriptorControls = {
  ...descriptorRich,
  descriptor: {
    ...descriptorRich.descriptor,
    supported_ops: [...descriptorRich.descriptor.supported_ops, "prompt"],
  },
} as const;

const descriptorLinked = {
  ...descriptorControls,
  descriptor: {
    ...descriptorControls.descriptor,
    supports_threads: true,
    supported_ops: [
      ...descriptorControls.descriptor.supported_ops,
      "thread_create",
      "thread_rename",
    ],
  },
} as const;

export type HermesDescriptorProfile = "base" | "rich" | "controls" | "linked";

// New Hermes connections receive the accepted linked-controls profile.
export const selectedNewHermesConnectionDescriptorProfile:
  HermesDescriptorProfile = "linked";

export function createDescriptorFrame(
  profile: HermesDescriptorProfile,
  privateMedia = false,
  uiBlocks: UiBlocksLevel = "none",
) {
  const frame = profile === "linked" ? descriptorLinked
    : profile === "controls" ? descriptorControls
    : profile === "rich" ? descriptorRich : descriptorBase;
  if (!privateMedia && (uiBlocks === "none" || profile === "base")) return frame;
  return {
    ...frame,
    descriptor: {
      ...frame.descriptor,
      ...(uiBlocks !== "none" && profile !== "base"
        ? { platform_hint: UNBOUNDCHAT_PLATFORM_HINT + UI_BLOCKS_PLATFORM_HINTS[uiBlocks] }
        : {}),
      supported_ops: [...frame.descriptor.supported_ops, ...(privateMedia ? ["send_media"] : [])],
    },
  };
}

export const descriptorFrame = createDescriptorFrame(
  selectedNewHermesConnectionDescriptorProfile,
);

export interface ParsedGatewayToken {
  gatewayId: string;
  expiresAt: number;
  signature: string;
}

export function parseGatewayToken(token: string): ParsedGatewayToken | null {
  const decoded = decodeBase64Url(token);
  if (decoded === null) return null;
  const signatureSeparator = decoded.lastIndexOf(":");
  if (signatureSeparator <= 0) return null;
  const expirySeparator = decoded.lastIndexOf(":", signatureSeparator - 1);
  if (expirySeparator <= 0) return null;
  const gatewayId = decoded.slice(0, expirySeparator);
  const expiryText = decoded.slice(expirySeparator + 1, signatureSeparator);
  const signature = decoded.slice(signatureSeparator + 1);
  if (!isGatewayId(gatewayId) || !/^\d{10}$/.test(expiryText)) return null;
  if (!/^[0-9a-f]{64}$/.test(signature)) return null;
  return { gatewayId, expiresAt: Number(expiryText), signature };
}

export function jsonLine(value: unknown): string {
  return `${JSON.stringify(value)}\n`;
}

export function stableJson(value: unknown): string {
  if (Array.isArray(value)) return `[${value.map(stableJson).join(",")}]`;
  if (value !== null && typeof value === "object") {
    const record = value as Record<string, unknown>;
    return `{${Object.keys(record)
      .sort()
      .map((key) => `${JSON.stringify(key)}:${stableJson(record[key])}`)
      .join(",")}}`;
  }
  return JSON.stringify(value);
}
