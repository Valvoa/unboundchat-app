// SPDX-License-Identifier: MIT
import { UNBOUNDCHAT_PLATFORM_HINT } from "../../../relay/src/presentation-hint";
/** protocol.ts also pulls Workerd/DO-only types into Bun. Keep its linked,
 * private-media descriptor here; parity is tested against the relay helper at runtime.
 * Contract §1–2; gateway/relay/ws_transport.py _on_descriptor, descriptor.py.
 */
export const descriptorFrame = {
  type: "descriptor",
  descriptor: {
    contract_version: 1, platform: "relay", label: "UnboundChat", max_message_length: 4096,
    supports_draft_streaming: false, supports_edit: true, supports_threads: true,
    markdown_dialect: "markdown", len_unit: "chars", pii_safe: false,
    platform_hint: UNBOUNDCHAT_PLATFORM_HINT, supports_block_formatting: true,
    supported_ops: ["send", "edit", "typing", "react", "follow_up", "get_chat_info", "prompt", "thread_create", "thread_rename", "send_media"],
  },
} as const;
export function stableJson(value: unknown): string {
  if (Array.isArray(value))
    return `[${value.map(stableJson).join(",")}]`;
  if (value !== null && typeof value === "object") {
    const record = value as Record<string, unknown>;
    return `{${Object.keys(record).sort().map(key => `${JSON.stringify(key)}:${stableJson(record[key])}`).join(",")}}`;
  }
  return JSON.stringify(value);
}
export const jsonLine = (value: unknown) => JSON.stringify(value) + "\n";
