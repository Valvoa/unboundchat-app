// SPDX-License-Identifier: MIT
interface NeverAdmittedMediaAuthority {
  type: "never_admitted";
  mediaAdmissionEpoch: string;
  qualificationId: string;
}

interface QualifiedMediaAuthority {
  type: "qualified_inventory";
  mediaAdmissionEpoch: string;
  qualificationId: string;
  payloadObjectCount: 0;
  unresolvedWriterCount: 0;
  unresolvedControlCount: 0;
  retainedMarkerCount: number;
  matchedMarkerCount: number;
}

type MediaAbsenceAuthority =
  | NeverAdmittedMediaAuthority
  | QualifiedMediaAuthority;

export function validMediaAbsenceAuthority(
  value: unknown,
): value is MediaAbsenceAuthority {
  if (value === null || typeof value !== "object" || Array.isArray(value)) {
    return false;
  }
  const record = value as Record<string, unknown>;
  if (record.type === "never_admitted") {
    return exactKeys(record, [
      "mediaAdmissionEpoch",
      "qualificationId",
      "type",
    ]) && validUuid(record.mediaAdmissionEpoch) &&
      validQualificationId(record.qualificationId);
  }
  return record.type === "qualified_inventory" && exactKeys(record, [
    "matchedMarkerCount",
    "mediaAdmissionEpoch",
    "payloadObjectCount",
    "qualificationId",
    "retainedMarkerCount",
    "type",
    "unresolvedControlCount",
    "unresolvedWriterCount",
  ]) && validUuid(record.mediaAdmissionEpoch) &&
    validQualificationId(record.qualificationId) &&
    record.payloadObjectCount === 0 && record.unresolvedWriterCount === 0 &&
    record.unresolvedControlCount === 0 &&
    nonnegativeSafeInteger(record.retainedMarkerCount) &&
    nonnegativeSafeInteger(record.matchedMarkerCount) &&
    record.retainedMarkerCount === record.matchedMarkerCount;
}

export function assertMediaAbsenceAuthority(
  value: unknown,
): MediaAbsenceAuthority {
  if (!validMediaAbsenceAuthority(value)) {
    throw new Error("invalid_media_absence_authority");
  }
  return value;
}

function exactKeys(
  value: object,
  expected: readonly string[],
): boolean {
  const keys = Object.keys(value).sort();
  const sorted = [...expected].sort();
  return keys.length === sorted.length &&
    keys.every((key, index) => key === sorted[index]);
}

function validQualificationId(value: unknown): value is string {
  return typeof value === "string" && /^[A-Za-z0-9._:-]{1,200}$/.test(value);
}

function validUuid(value: unknown): value is string {
  return typeof value === "string" &&
    /^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i
      .test(value);
}

function nonnegativeSafeInteger(value: unknown): value is number {
  return Number.isSafeInteger(value) && (value as number) >= 0;
}
import type { GatewayAccess } from "./types";
import { isGatewayId } from "./protocol";

export interface MediaInventoryQualification extends GatewayAccess {
  mediaAdmissionEpoch: string;
  qualificationId: string;
  inventoryBaselineId: string;
}

export function validMediaInventoryQualification(
  value: MediaInventoryQualification,
): boolean {
  return value !== null && typeof value === "object" && exactKeys(value, [
    "accountId", "accountGeneration", "gatewayId", "gatewayGeneration",
    "mediaAdmissionEpoch", "qualificationId", "inventoryBaselineId",
  ]) && validUuid(value.accountId) && validUuid(value.accountGeneration) &&
    typeof value.gatewayId === "string" && isGatewayId(value.gatewayId) &&
    validUuid(value.gatewayGeneration) && validUuid(value.mediaAdmissionEpoch) &&
    validQualificationId(value.qualificationId) &&
    validQualificationId(value.inventoryBaselineId);
}

/** Known API identity; the saved gateway generation is deliberately not input. */
export type MediaIdentityInput = Pick<GatewayAccess, "accountId" | "accountGeneration" | "gatewayId">;
export interface GatewayMediaIdentity extends GatewayAccess {
  lifecycle: string;
  terminal: boolean;
}
export interface AccountMediaIdentity extends GatewayAccess {
  accountState: string;
  reservationId: string;
  reservationState: string;
  activationId: string;
  tokenTerminal: number;
  gatewayTerminal: number;
  terminal: boolean;
  inventory: { state: string; baselineId: string | null } | null;
}
export function validMediaIdentityInput(value: unknown): value is MediaIdentityInput {
  if (value === null || typeof value !== "object" || Array.isArray(value)) return false;
  const row = value as Record<string, unknown>;
  return exactKeys(row, ["accountId", "accountGeneration", "gatewayId"]) &&
    validUuid(row.accountId) && validUuid(row.accountGeneration) &&
    typeof row.gatewayId === "string" && isGatewayId(row.gatewayId);
}
export function validGatewayMediaIdentity(value: GatewayMediaIdentity | null,
  input: MediaIdentityInput): value is GatewayMediaIdentity {
  return value !== null && exactKeys(value, ["accountId", "accountGeneration", "gatewayId",
    "gatewayGeneration", "lifecycle", "terminal"]) && sameMediaIdentity(value, input) &&
    validUuid(value.gatewayGeneration) && value.lifecycle === "ACTIVE" && value.terminal === false;
}
export function validGatewayMediaOwnerIdentity(value: unknown,
  gatewayId: string): value is GatewayMediaIdentity {
  if (value === null || typeof value !== "object" || Array.isArray(value)) return false;
  const row = value as GatewayMediaIdentity;
  return row.gatewayId === gatewayId && validUuid(row.accountId) &&
    validUuid(row.accountGeneration) && validGatewayMediaIdentity(row, {
      accountId: row.accountId, accountGeneration: row.accountGeneration, gatewayId,
    });
}
export function validAccountMediaIdentity(value: AccountMediaIdentity | null,
  input: MediaIdentityInput): value is AccountMediaIdentity {
  return value !== null && exactKeys(value, ["accountId", "accountGeneration", "gatewayId",
    "gatewayGeneration", "accountState", "reservationId", "reservationState", "activationId",
    "tokenTerminal", "gatewayTerminal", "terminal", "inventory"]) &&
    sameMediaIdentity(value, input) && validUuid(value.gatewayGeneration) &&
    validUuid(value.reservationId) && validUuid(value.activationId) &&
    value.accountState === "ACTIVE" && value.reservationState === "ACTIVE_GATEWAY" &&
    (value.tokenTerminal === 0 || value.tokenTerminal === 1) && value.gatewayTerminal === 0 &&
    value.terminal === false && (value.inventory === null ||
      (exactKeys(value.inventory, ["state", "baselineId"]) &&
        (value.inventory.state === "UNKNOWN" || value.inventory.state === "COMPLETE") &&
        (value.inventory.baselineId === null || validQualificationId(value.inventory.baselineId))));
}
function sameMediaIdentity(value: GatewayAccess, input: MediaIdentityInput): boolean {
  return value.accountId === input.accountId && value.accountGeneration === input.accountGeneration &&
    value.gatewayId === input.gatewayId;
}
