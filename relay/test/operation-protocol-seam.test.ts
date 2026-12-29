// SPDX-License-Identifier: MIT
import { describe, expect, it } from "vitest";
import { isUuid as legacyIsUuid } from "../src/auth";
import {
  boundedHealthEnvelope as legacyBoundedHealthEnvelope,
  GATEWAY_QUOTA_METRICS as legacyGatewayQuotaMetrics,
  isSaneHealthInteger as legacyIsSaneHealthInteger,
} from "../src/operation-health";
import {
  boundedHealthEnvelope,
  GATEWAY_QUOTA_METRICS,
  isSaneHealthInteger,
} from "../src/operation-health-protocol";
import {
  sameOperationIdentity as legacySameOperationIdentity,
  validOperationIdentity as legacyValidOperationIdentity,
} from "../src/operation-control";
import {
  isGatewayId,
  isUuid,
  sameOperationIdentity,
  validOperationIdentity,
  type OperationIdentity,
} from "../src/operation-protocol";
import { isGatewayId as legacyIsGatewayId } from "../src/protocol";

const account: OperationIdentity = {
  kind: "account",
  accountId: "AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA",
  accountGeneration: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb",
};
const token: OperationIdentity = {
  kind: "token",
  accountId: account.accountId,
  accountGeneration: account.accountGeneration,
  tokenDoId: "c".repeat(64),
  tokenGeneration: "dddddddd-dddd-4ddd-8ddd-dddddddddddd",
  reservationId: "eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee",
};
const gateway: OperationIdentity = {
  kind: "gateway",
  accountId: account.accountId,
  accountGeneration: account.accountGeneration,
  gatewayId: `gw-${"g".repeat(117)}`,
  gatewayGeneration: "ffffffff-ffff-4fff-8fff-ffffffffffff",
};
const directory: OperationIdentity = { ...gateway, kind: "directory" };

describe("pure operation protocol compatibility seam", () => {
  it("preserves the legacy UUID predicate including uppercase input", () => {
    const candidates: unknown[] = [
      account.accountId,
      account.accountId.toLowerCase(),
      "00000000-0000-0000-0000-000000000000",
      [account.accountId],
      null,
    ];
    expect(candidates.map(isUuid)).toEqual(candidates.map(legacyIsUuid));
    expect(isUuid(account.accountId)).toBe(true);
  });

  it("preserves gateway grammar at its exact length boundaries", () => {
    const candidates = [
      "gw-a",
      `gw-${"a".repeat(117)}`,
      `gw-${"a".repeat(118)}`,
      "gw-_bad",
      "gw-bad_",
    ];
    expect(candidates.map(isGatewayId)).toEqual(
      candidates.map(legacyIsGatewayId),
    );
    expect(candidates.map(isGatewayId)).toEqual([
      true,
      true,
      false,
      false,
      false,
    ]);
  });

  it("preserves exact account, token, gateway, and directory identities", () => {
    const candidates: unknown[] = [
      account,
      token,
      gateway,
      directory,
      { ...account, extra: false },
      { ...token, tokenDoId: "C".repeat(64) },
      { ...gateway, gatewayId: "bad" },
    ];
    expect(candidates.map(validOperationIdentity)).toEqual(
      candidates.map(legacyValidOperationIdentity),
    );
    expect(candidates.slice(0, 4).every(validOperationIdentity)).toBe(true);
    expect(candidates.slice(4).some(validOperationIdentity)).toBe(false);
    expect(sameOperationIdentity(gateway, structuredClone(gateway))).toBe(true);
    expect(legacySameOperationIdentity(gateway, structuredClone(gateway)))
      .toBe(true);
    expect(sameOperationIdentity(gateway, directory)).toBe(false);
  });

  it("re-exports the same pure health contracts through the Worker module", () => {
    expect(legacyGatewayQuotaMetrics).toBe(GATEWAY_QUOTA_METRICS);
    expect(legacyIsSaneHealthInteger).toBe(isSaneHealthInteger);
    expect(legacyBoundedHealthEnvelope).toBe(boundedHealthEnvelope);
    expect(isSaneHealthInteger(0)).toBe(true);
    expect(isSaneHealthInteger(-1)).toBe(false);
  });
});
