// SPDX-License-Identifier: MIT
import { bindSyntheticTokenRoute, syntheticEnrollmentSelection } from "./helpers";
import { env, evictDurableObject, runDurableObjectAlarm, runInDurableObject } from "cloudflare:test";
import { describe, expect, it } from "vitest";
import type { EnrollmentToken } from "../src/enrollment-token";
import type { OperationIdentity } from "../src/operation-control";

type TokenStub = DurableObjectStub<EnrollmentToken>;

async function issue(expiresInSeconds = 300) {
  const accountId = crypto.randomUUID();
  const account = env.RELAY_ACCOUNT.getByName(accountId);
  const tokenId = env.ENROLLMENT_TOKEN.newUniqueId();
  const reservation = await account.reserveEnrollment({
    accountId, tokenDoId: tokenId.toString(), tokenGeneration: crypto.randomUUID(),
    expiresInSeconds, observedLifecycle: await account.getIssuanceLifecycle(accountId),
  });
  if (!reservation.ok) throw new Error("test_reservation_failed");
  const token = env.ENROLLMENT_TOKEN.get(tokenId);
  const issued = await token.issue({ ...reservation, expiresInSeconds });
  const identity: OperationIdentity = {
    kind: "token", accountId, accountGeneration: reservation.accountGeneration,
    tokenDoId: reservation.tokenDoId, tokenGeneration: reservation.tokenGeneration,
    reservationId: reservation.reservationId,
  };
  return { accountId, account, token, reservation, identity, secret: issued.enrollmentToken.split(".")[1]! };
}

/**
 * Drive the token past its deadline through the production alarm path. The
 * deadline stays a real past timestamp: a zeroed one would make the retained
 * envelope unreadable and report UNKNOWN for reasons unrelated to coverage.
 */
async function deadlinePassed(token: TokenStub) {
  await runInDurableObject(token, (_instance, state) => {
    state.storage.sql.exec(
      "UPDATE enrollment_token SET expires_at = ? WHERE singleton = 1",
      Date.now() - 1_000,
    );
  });
}

async function expireNow(token: TokenStub) {
  await deadlinePassed(token);
  expect(await runDurableObjectAlarm(token)).toBe(true);
}

/**
 * The abandoned-enrollment shape seen in the fleet: a token that allocated a
 * gateway, was never claimed, expired, and had that prepared gateway cleaned up
 * through the ordinary reset path. Redemption is fenced by cancelling the
 * reservation while preparation is parked at the credential barrier, so the
 * attempt gives up on its own terms (`beginActivation` refuses) and its hold
 * settles — the object carries no unknown work and drain reflects coverage
 * alone.
 */
async function preparedThenExpired() {
  const f = await issue();
  const gatewayId = `gw-prepared-${crypto.randomUUID()}`;
  await bindSyntheticTokenRoute(f.token, gatewayId);
  await f.token.testArmCredentialBarrier();
  const redeem = runInDurableObject(f.token, (instance) =>
    instance.redeem({ envelope: syntheticEnrollmentSelection, secret: f.secret, gatewayId }));
  await f.token.testWaitForCredentialBarrier();
  expect(await f.account.cancelReservation(f.reservation)).toBe(true);
  await f.token.testReleaseCredentialBarrier();
  expect(await redeem).toBeNull();
  expect(await f.token.inspectOperation(f.identity)).toMatchObject({ state: "PREPARED" });
  expect(await f.token.drainOperation(f.identity)).toMatchObject({ unknown: 0, active: 0 });
  await expireNow(f.token);
  expect(await f.token.inspect()).toMatchObject({ state: "EXPIRED" });
  // The real cleanup path retains the prepared gateway unverified, proving it
  // only through the ordinary-reset blob it writes once the directory tombstone
  // and the gateway purge have both succeeded.
  const tombstone = await runInDurableObject(f.token, (_instance, state) =>
    state.storage.sql
      .exec<{ gateway_id: string | null; prepared_gateway_verified: number; prepared_gateway_proof_json: string | null }>(
        "SELECT gateway_id,prepared_gateway_verified,prepared_gateway_proof_json FROM token_tombstones WHERE singleton=1",
      )
      .one());
  expect(tombstone.gateway_id).toBe(gatewayId);
  expect(tombstone.prepared_gateway_verified).toBe(0);
  expect(JSON.parse(tombstone.prepared_gateway_proof_json!)).toMatchObject({ preparedGateway: { gatewayId } });
  return { ...f, gatewayId };
}

async function rewriteCleanupProof(token: TokenStub, rewrite: (proof: Record<string, unknown>) => Record<string, unknown> | null) {
  await runInDurableObject(token, (_instance, state) => {
    const current = state.storage.sql
      .exec<{ prepared_gateway_proof_json: string }>(
        "SELECT prepared_gateway_proof_json FROM token_tombstones WHERE singleton=1",
      )
      .one().prepared_gateway_proof_json;
    const next = rewrite(JSON.parse(current) as Record<string, unknown>);
    state.storage.sql.exec(
      "UPDATE token_tombstones SET prepared_gateway_proof_json = ? WHERE singleton = 1",
      next === null ? null : JSON.stringify(next),
    );
  });
  await evictDurableObject(token);
}

describe("enrollment token drain coverage", () => {
  it("drains a tombstoned expired token that owes no cleanup", async () => {
    const f = await issue();
    await expireNow(f.token);
    expect(await f.token.inspect()).toMatchObject({ state: "EXPIRED" });
    // Eviction proves coverage is decided from the retained records, not memory.
    await evictDurableObject(f.token);
    expect(await f.token.inspectOperation(f.identity)).toMatchObject({ state: "EXPIRED", cleanupDebt: 0 });
    expect(await f.token.drainOperation(f.identity)).toMatchObject({ state: "DRAINED", active: 0, unknown: 0, cleanupDebt: 0 });
  });

  it("drains an abandoned enrollment whose prepared gateway was cleaned up", async () => {
    const f = await preparedThenExpired();
    await evictDurableObject(f.token);
    expect(await f.token.inspectOperation(f.identity)).toMatchObject({ state: "EXPIRED", cleanupDebt: 0 });
    expect(await f.token.drainOperation(f.identity)).toMatchObject({ state: "DRAINED", active: 0, unknown: 0, cleanupDebt: 0 });
  });

  it("withholds coverage when the prepared gateway cleanup proof is absent", async () => {
    const f = await preparedThenExpired();
    await rewriteCleanupProof(f.token, () => null);
    expect(await f.token.inspectOperation(f.identity)).toMatchObject({ state: "EXPIRED", cleanupDebt: 1 });
    expect(await f.token.drainOperation(f.identity)).toMatchObject({ state: "UNAVAILABLE", cleanupDebt: 1 });
  });

  it("withholds coverage when the cleanup proof names a different gateway", async () => {
    const f = await preparedThenExpired();
    await rewriteCleanupProof(f.token, (proof) => ({
      ...proof,
      preparedGateway: {
        ...(proof.preparedGateway as Record<string, unknown>),
        gatewayId: `gw-other-${crypto.randomUUID()}`,
      },
    }));
    expect(await f.token.inspectOperation(f.identity)).toMatchObject({ state: "EXPIRED", cleanupDebt: 1 });
    expect(await f.token.drainOperation(f.identity)).toMatchObject({ state: "UNAVAILABLE", cleanupDebt: 1 });
  });

  it("withholds coverage from a live expired row that has not been tombstoned", async () => {
    const f = await issue();
    const gatewayId = `gw-drain-${crypto.randomUUID()}`;
    await bindSyntheticTokenRoute(f.token, gatewayId);
    await f.token.redeem({ envelope: syntheticEnrollmentSelection, secret: f.secret, gatewayId });
    // The account leg of expiry cleanup fails once, so the row stays live in EXPIRED.
    await f.token.testFailNextCleanup("account");
    await expireNow(f.token);
    expect(await f.token.inspect()).toMatchObject({ state: "EXPIRED" });
    await runInDurableObject(f.token, (_instance, state) => {
      expect(state.storage.sql.exec("SELECT 1 FROM token_tombstones WHERE singleton=1").toArray()).toHaveLength(0);
    });
    expect(await f.token.inspectOperation(f.identity)).toMatchObject({ state: "EXPIRED", cleanupDebt: 1 });
    expect(await f.token.drainOperation(f.identity)).toMatchObject({ state: "UNAVAILABLE", cleanupDebt: 1 });
  });

  it("keeps certifying coverage for a live issued token", async () => {
    const f = await issue();
    expect(await f.token.inspectOperation(f.identity)).toMatchObject({ state: "ISSUED", cleanupDebt: 0 });
    expect(await f.token.drainOperation(f.identity)).toMatchObject({ state: "DRAINED", active: 0, unknown: 0, cleanupDebt: 0 });
  });
});
