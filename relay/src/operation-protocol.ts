// SPDX-License-Identifier: MIT
export function isUuid(value: unknown): value is string {
  return (
    typeof value === "string" &&
    /^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i.test(
      value,
    )
  );
}

export function isGatewayId(value: string): boolean {
  return (
    value.length >= 4 &&
    value.length <= 120 &&
    /^gw-[A-Za-z0-9](?:[A-Za-z0-9._-]*[A-Za-z0-9])?$/.test(value)
  );
}

export type OperationIdentity =
  | { kind: "provider"; provider: "apns"; providerDoId: string }
  | { kind: "account"; accountId: string; accountGeneration: string }
  | {
    kind: "token";
    accountId: string;
    accountGeneration: string;
    tokenDoId: string;
    tokenGeneration: string;
    reservationId: string;
  }
  | {
    kind: "gateway" | "directory";
    accountId: string;
    accountGeneration: string;
    gatewayId: string;
    gatewayGeneration: string;
  };

export interface OperationDrainStatus {
  state: "UNAVAILABLE" | "DRAINING" | "UNKNOWN" | "DRAINED";
  active: number;
  unknown: number;
  bounded: boolean;
}

export function validOperationIdentity(
  value: unknown,
): value is OperationIdentity {
  if (!value || typeof value !== "object" || Array.isArray(value)) return false;
  const v = value as Record<string, unknown>;
  if (v.kind === "provider") return Object.keys(v).length === 3 && v.provider === "apns" &&
    typeof v.providerDoId === "string" && /^[0-9a-f]{64}$/.test(v.providerDoId);
  if (!isUuid(v.accountId) || !isUuid(v.accountGeneration)) return false;
  if (v.kind === "account") return Object.keys(v).length === 3;
  if (v.kind === "token") {
    return Object.keys(v).length === 6 && typeof v.tokenDoId === "string" &&
      /^[0-9a-f]{64}$/.test(v.tokenDoId) && isUuid(v.tokenGeneration) &&
      isUuid(v.reservationId);
  }
  return (v.kind === "gateway" || v.kind === "directory") &&
    Object.keys(v).length === 5 && typeof v.gatewayId === "string" &&
    isGatewayId(v.gatewayId) && isUuid(v.gatewayGeneration);
}

export function sameOperationIdentity(
  a: OperationIdentity,
  b: OperationIdentity,
): boolean {
  return validOperationIdentity(a) && validOperationIdentity(b) &&
    Object.keys(a).length === Object.keys(b).length &&
    Object.entries(a).every(([k, v]) =>
      v === (b as unknown as Record<string, unknown>)[k]
    );
}
