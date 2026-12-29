// SPDX-License-Identifier: MIT
import { parseStoredOptionalCapabilities } from "./app-capability-profile";
import { sha256 } from "./crypto";
import { UI_BLOCKS_PLATFORM_HINTS } from "./presentation-hint";

type UiBlocksGeneration = keyof typeof UI_BLOCKS_PLATFORM_HINTS;
export type UiBlocksLevel = "none" | UiBlocksGeneration;

const generations = (Object.keys(UI_BLOCKS_PLATFORM_HINTS) as UiBlocksGeneration[]).reverse();

interface BlockDeviceRow extends Record<string, SqlStorageValue> {
  device_id: string;
  capability_names: string;
}

function activeDevices(sql: SqlStorage, now: number): BlockDeviceRow[] {
  // Offline recipients can read stored answers later. Revoked/expired ones cannot.
  return sql.exec<BlockDeviceRow>(
    `SELECT device_id,capability_names FROM devices
     WHERE revoked_at IS NULL AND expires_at>? ORDER BY device_id`, now,
  ).toArray();
}

function levelFor(devices: readonly BlockDeviceRow[]): UiBlocksLevel {
  const capabilities = devices.map((row) => parseStoredOptionalCapabilities(row.capability_names));
  if (capabilities.length === 0) return "none";
  for (const generation of generations) {
    if (capabilities.every((names) => names.some((name) => name === `ui_blocks_${generation}`))) {
      return generation;
    }
  }
  return "none";
}

export function uiBlocksLevel(sql: SqlStorage, now = Date.now()): UiBlocksLevel {
  return levelFor(activeDevices(sql, now));
}

interface BlockSocketAttachment {
  role?: string;
  ready?: boolean;
  descriptorProfile?: string;
  uiBlocksLevel?: UiBlocksLevel;
}

export function refreshUiBlockDescriptors(ctx: DurableObjectState): void {
  const sockets = ctx.getWebSockets("hermes").map((socket) => ({
    socket, attachment: socket.deserializeAttachment() as BlockSocketAttachment | null,
  })).filter(({ attachment }) => attachment?.role === "hermes" && attachment.ready &&
    (attachment.descriptorProfile ?? "base") !== "base");
  if (sockets.length === 0) return;
  const level = uiBlocksLevel(ctx.storage.sql);
  for (const { socket, attachment } of sockets) {
    if (attachment === null || attachment.uiBlocksLevel === level) continue;
    // Stock transport reconnects and repeats hello after 1012. Fence stale frames
    // immediately; unacknowledged inbound work stays in the durable replay queue.
    attachment.ready = false;
    attachment.uiBlocksLevel = level;
    socket.serializeAttachment(attachment);
    socket.close(1012, "reconnected");
  }
}

export interface UiBlockSupportStatus {
  level: UiBlocksLevel;
  devices: { deviceRef: string; missingV1: boolean; missingV2: boolean; missingV3: boolean }[];
}

/** Operator-only metadata. No raw device ids, user text or credentials. */
export async function uiBlockSupportStatus(sql: SqlStorage): Promise<UiBlockSupportStatus> {
  const now = Date.now();
  const devices = activeDevices(sql, now);
  return {
    level: levelFor(devices),
    devices: await Promise.all(devices.map(async (row) => {
      const names = parseStoredOptionalCapabilities(row.capability_names);
      return {
        deviceRef: (await sha256(`ui-block-device:v1:${row.device_id}`)).slice(0, 16),
        missingV1: !names.includes("ui_blocks_v1"),
        missingV2: !names.includes("ui_blocks_v2"),
        missingV3: !names.includes("ui_blocks_v3"),
      };
    })),
  };
}
