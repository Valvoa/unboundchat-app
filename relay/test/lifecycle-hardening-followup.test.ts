// SPDX-License-Identifier: MIT
import { syntheticEnrollmentSelection, bindSyntheticTokenRoute } from "./helpers";
import {
  env,
  evictDurableObject,
  runDurableObjectAlarm,
  runInDurableObject,
  SELF,
} from "cloudflare:test";
import { describe, expect, it } from "vitest";
import type { EnrollmentToken } from "../src";
import type { ReservationFence } from "../src/relay-account";

interface IssuedToken {
  accountId: string;
  account: DurableObjectStub<import("../src").RelayAccount>;
  token: DurableObjectStub<EnrollmentToken>;
  reservation: ReservationFence & { expiresAt: number };
  secret: string;
  enrollmentToken: string;
}

async function issueToken(expiresInSeconds = 300): Promise<IssuedToken> {
  const accountId = crypto.randomUUID();
  const account = env.RELAY_ACCOUNT.getByName(accountId);
  const tokenId = env.ENROLLMENT_TOKEN.newUniqueId();
  const reserved = await account.reserveEnrollment({
    accountId,
    tokenDoId: tokenId.toString(),
    tokenGeneration: crypto.randomUUID(),
    expiresInSeconds,
    observedLifecycle: await account.getIssuanceLifecycle(accountId),
  });
  if (!reserved.ok) throw new Error("test_reservation_failed");
  const token = env.ENROLLMENT_TOKEN.get(tokenId);
  const issued = await token.issue({
    ...reserved,
    expiresInSeconds,
  });
  const secret = issued.enrollmentToken.split(".")[1];
  if (secret === undefined) throw new Error("test_token_shape_invalid");
  return {
    accountId,
    account,
    token,
    reservation: reserved,
    secret,
    enrollmentToken: issued.enrollmentToken,
  };
}

describe("enrollment lifecycle hardening", () => {
  it("does not return decrypted CLAIMED credentials after invalidation wins the race", async () => {
    const issued = await issueToken();
    const gatewayId = `gw-credential-race-${crypto.randomUUID()}`;
    await bindSyntheticTokenRoute(issued.token, gatewayId);
    expect(
      await issued.token.redeem({ envelope: syntheticEnrollmentSelection, secret: issued.secret, gatewayId }),
    ).toMatchObject({ gatewayId });

    await issued.token.testArmCredentialBarrier();
    const replay = captureRpcResult(
      issued.token.redeem({ envelope: syntheticEnrollmentSelection, secret: issued.secret, gatewayId }),
    );
    await issued.token.testWaitForCredentialBarrier();

    expect(await issued.token.invalidate(issued.reservation)).toBe(true);
    expect(await issued.token.inspect()).toMatchObject({ state: "INVALIDATED" });
    await issued.token.testReleaseCredentialBarrier();

    await expect(replay).resolves.toMatchObject({
      error: { message: "enrollment_token_lifecycle_changed" },
    });
  });

  it("preserves PREPARED state on unknown recovery and converges without purging", async () => {
    const issued = await issueToken();
    const gatewayId = `gw-recovery-unknown-${crypto.randomUUID()}`;
    await bindSyntheticTokenRoute(issued.token, gatewayId);
    expect(
      await captureRpcResult(issued.token.redeem({ envelope: syntheticEnrollmentSelection,
        secret: issued.secret,
        gatewayId,
        testFailureAfter: "register_directory",
      })),
    ).toMatchObject({ error: { message: "test_injected_lost_response" } });

    const access = await issued.account.getActiveGateway(
      issued.accountId,
      gatewayId,
    );
    if (access === null) throw new Error("test_gateway_access_missing");
    await runInDurableObject(issued.token, (_instance, state) => {
      state.storage.sql.exec(
        "UPDATE enrollment_token SET expires_at = 0 WHERE singleton = 1",
      );
    });
    await issued.token.testFailNextRecoveryStatus();

    expect(await runDurableObjectAlarm(issued.token)).toBe(true);
    expect(await issued.token.inspect()).toMatchObject({ state: "PREPARED" });
    expect(await env.GATEWAY_RELAY.getByName(gatewayId).getStatus(access))
      .toMatchObject({ state: "active" });
    expect(await env.GATEWAY_DIRECTORY.getByName(gatewayId).lookup(gatewayId))
      .toEqual(access);

    expect(await runDurableObjectAlarm(issued.token)).toBe(true);
    expect(await issued.token.inspect()).toMatchObject({ state: "EXPIRED" });
    expect(await env.GATEWAY_RELAY.getByName(gatewayId).getStatus(access))
      .toMatchObject({ state: "active" });
    expect(await env.GATEWAY_DIRECTORY.getByName(gatewayId).lookup(gatewayId))
      .toEqual(access);
  });

  it("reclaims a response-lost account commit without a redemption retry", async () => {
    const issued = await issueToken();
    const gatewayId = `gw-account-commit-loss-${crypto.randomUUID()}`;
    await bindSyntheticTokenRoute(issued.token, gatewayId);
    expect(
      await captureRpcResult(issued.token.redeem({ envelope: syntheticEnrollmentSelection,
        secret: issued.secret,
        gatewayId,
        testFailureAfter: "commit_account",
      })),
    ).toMatchObject({ error: { message: "test_injected_lost_response" } });

    const activation = await runInDurableObject(
      issued.token,
      (_instance, state) => {
        const row = state.storage.sql
          .exec<{
            activation_id: string;
            gateway_generation: string;
          }>(
            `SELECT activation_id, gateway_generation FROM enrollment_token
             WHERE singleton = 1`,
          )
          .one();
        state.storage.sql.exec(
          "UPDATE enrollment_token SET expires_at = 0 WHERE singleton = 1",
        );
        return {
          ...issued.reservation,
          activationId: row.activation_id,
          gatewayId,
          gatewayGeneration: row.gateway_generation,
        };
      },
    );
    const gateway = env.GATEWAY_RELAY.getByName(gatewayId);
    expect(await gateway.enrollmentState(activation)).toBe("PREPARED");
    expect(await issued.account.getActiveGateway(issued.accountId, gatewayId))
      .toEqual({
        accountId: issued.accountId,
        accountGeneration: issued.reservation.accountGeneration,
        gatewayId,
        gatewayGeneration: activation.gatewayGeneration,
      });

    expect(await runDurableObjectAlarm(issued.token)).toBe(true);
    await runInDurableObject(issued.token, async (_instance, state) => {
      expect(
        state.storage.sql
          .exec<{ count: number }>(
            "SELECT COUNT(*) AS count FROM enrollment_token",
          )
          .one().count,
      ).toBe(0);
      expect(await state.storage.getAlarm()).toBeNull();
    });
    expect(await issued.account.inspect(issued.accountId)).toEqual({
      gateways: 0,
      pending: 0,
      deleting: false,
    });
    expect(await gateway.enrollmentState(activation)).toBeNull();
    expect(
      await env.GATEWAY_DIRECTORY.getByName(gatewayId).lookup(gatewayId),
    ).toBeNull();
  });

  it("keeps an expired reservation until child cleanup is proved", async () => {
    const accountId = crypto.randomUUID();
    const account = env.RELAY_ACCOUNT.getByName(accountId);
    const tokenId = env.ENROLLMENT_TOKEN.newUniqueId();
    const reservation = await account.reserveEnrollment({
      accountId,
      tokenDoId: tokenId.toString(),
      tokenGeneration: crypto.randomUUID(),
      expiresInSeconds: 300,
      observedLifecycle: await account.getIssuanceLifecycle(accountId),
    });
    if (!reservation.ok) throw new Error("test_reservation_failed");
    const token = env.ENROLLMENT_TOKEN.get(tokenId);
    await token.issue({ ...reservation, expiresInSeconds: 300 });
    await token.testFailNextCleanup("account");

    await runInDurableObject(account, async (_instance, state) => {
      expect(await state.storage.getAlarm()).toBe(reservation.expiresAt);
      state.storage.sql.exec(
        "UPDATE reservations SET expires_at = 0 WHERE reservation_id = ?",
        reservation.reservationId,
      );
    });
    expect(await runDurableObjectAlarm(account)).toBe(true);
    await runInDurableObject(account, async (_instance, state) => {
      expect(
        state.storage.sql
          .exec<{ count: number }>(
            "SELECT COUNT(*) AS count FROM reservations WHERE reservation_id = ?",
            reservation.reservationId,
          )
          .one().count,
      ).toBe(1);
      expect(await state.storage.getAlarm()).not.toBeNull();
    });

    const observedLifecycle = await account.getIssuanceLifecycle(accountId);
    for (let index = 0; index < 2; index += 1) {
      const pending = await account.reserveEnrollment({
        accountId,
        tokenDoId: env.ENROLLMENT_TOKEN.newUniqueId().toString(),
        tokenGeneration: crypto.randomUUID(),
        expiresInSeconds: 300,
        observedLifecycle,
      });
      expect(pending).toMatchObject({ ok: true });
    }
    const blockedTokenId = env.ENROLLMENT_TOKEN.newUniqueId().toString();
    const blockedTokenGeneration = crypto.randomUUID();
    expect(
      await account.reserveEnrollment({
        accountId,
        tokenDoId: blockedTokenId,
        tokenGeneration: blockedTokenGeneration,
        expiresInSeconds: 300,
        observedLifecycle,
      }),
    ).toEqual({
      ok: false,
      code: "pending_enrollment_quota_exceeded",
    });

    await runInDurableObject(account, (_instance, state) => {
      state.storage.sql.exec(
        "UPDATE reservations SET cleanup_next_at = 0 WHERE reservation_id = ?",
        reservation.reservationId,
      );
    });

    expect(await runDurableObjectAlarm(account)).toBe(true);
    await runInDurableObject(account, async (_instance, state) => {
      expect(
        state.storage.sql
          .exec<{ count: number }>(
            "SELECT COUNT(*) AS count FROM reservations WHERE reservation_id = ?",
            reservation.reservationId,
          )
          .one().count,
      ).toBe(0);
      expect(await state.storage.getAlarm()).not.toBeNull();
    });
    expect(await token.inspect()).toEqual({
      state: "INVALIDATED",
      tokenGeneration: reservation.tokenGeneration,
    });
    expect(
      await account.reserveEnrollment({
        accountId,
        tokenDoId: blockedTokenId,
        tokenGeneration: blockedTokenGeneration,
        expiresInSeconds: 300,
        observedLifecycle,
      }),
    ).toMatchObject({ ok: true });
  });

  it("removes an expired reservation after immediate strong child proof", async () => {
    const accountId = crypto.randomUUID();
    const account = env.RELAY_ACCOUNT.getByName(accountId);
    const tokenId = env.ENROLLMENT_TOKEN.newUniqueId();
    const reservation = await account.reserveEnrollment({
      accountId,
      tokenDoId: tokenId.toString(),
      tokenGeneration: crypto.randomUUID(),
      expiresInSeconds: 300,
      observedLifecycle: await account.getIssuanceLifecycle(accountId),
    });
    if (!reservation.ok) throw new Error("test_reservation_failed");
    await env.ENROLLMENT_TOKEN.get(tokenId).issue({
      ...reservation,
      expiresInSeconds: 300,
    });
    await runInDurableObject(account, (_instance, state) => {
      state.storage.sql.exec(
        `UPDATE reservations SET expires_at = 0
         WHERE reservation_id = ?`,
        reservation.reservationId,
      );
    });

    expect(await runDurableObjectAlarm(account)).toBe(true);
    await runInDurableObject(account, (_instance, state) => {
      expect(
        state.storage.sql
          .exec<{ count: number }>(
            `SELECT COUNT(*) AS count FROM reservations
             WHERE reservation_id = ?`,
            reservation.reservationId,
          )
          .one().count,
      ).toBe(0);
    });
  });

  it("recovers token-alarm-first expiry without orphaning the account row", async () => {
    const issued = await issueToken();
    await runInDurableObject(issued.token, (_instance, state) => {
      state.storage.sql.exec(
        "UPDATE enrollment_token SET expires_at = 0 WHERE singleton = 1",
      );
    });
    await issued.token.testFailNextOrdinaryAccountResponse();

    expect(await runDurableObjectAlarm(issued.token)).toBe(true);
    await runInDurableObject(issued.token, async (_instance, state) => {
      expect(
        state.storage.sql
          .exec<{ count: number }>(
            "SELECT COUNT(*) AS count FROM enrollment_token",
          )
          .one().count,
      ).toBe(0);
      expect(
        state.storage.sql
          .exec<{
            token_do_id: string;
            account_id: string;
            account_generation: string;
            reservation_id: string;
          }>(
            `SELECT token_do_id, account_id, account_generation, reservation_id
             FROM token_tombstones WHERE singleton = 1`,
          )
          .one(),
      ).toEqual({
        token_do_id: issued.reservation.tokenDoId,
        account_id: issued.accountId,
        account_generation: issued.reservation.accountGeneration,
        reservation_id: issued.reservation.reservationId,
      });
      expect(await state.storage.getAlarm()).not.toBeNull();
    });
    await runInDurableObject(issued.account, (_instance, state) => {
      expect(
        state.storage.sql
          .exec<{ count: number }>(
            `SELECT COUNT(*) AS count FROM reservations
             WHERE reservation_id = ? AND token_do_id = ?
               AND token_generation = ?`,
            issued.reservation.reservationId,
            issued.reservation.tokenDoId,
            issued.reservation.tokenGeneration,
          )
          .one().count,
      ).toBe(0);
    });

    const observedLifecycle = await issued.account.getIssuanceLifecycle(
      issued.accountId,
    );
    const replacementTokenDoId = env.ENROLLMENT_TOKEN.newUniqueId().toString();
    const replacementTokenGeneration = crypto.randomUUID();
    const replacement = await issued.account.reserveEnrollment({
      accountId: issued.accountId,
      tokenDoId: replacementTokenDoId,
      tokenGeneration: replacementTokenGeneration,
      expiresInSeconds: 300,
      observedLifecycle,
    });
    expect(replacement).toMatchObject({ ok: true });

    await issued.token.testFailNextCleanup("account");
    expect(await runDurableObjectAlarm(issued.token)).toBe(true);
    await runInDurableObject(issued.token, async (_instance, state) => {
      expect(await state.storage.getAlarm()).not.toBeNull();
    });
    await runInDurableObject(issued.account, (_instance, state) => {
      expect(
        state.storage.sql
          .exec<{ count: number }>(
            `SELECT COUNT(*) AS count FROM reservations
             WHERE reservation_id = ? AND token_do_id = ?
               AND token_generation = ?`,
            issued.reservation.reservationId,
            issued.reservation.tokenDoId,
            issued.reservation.tokenGeneration,
          )
          .one().count,
      ).toBe(0);
    });

    await evictDurableObject(issued.token);
    expect(await runDurableObjectAlarm(issued.token)).toBe(true);
    await runInDurableObject(issued.token, async (_instance, state) => {
      expect(await state.storage.getAlarm()).toBeNull();
    });
    if (!replacement.ok) throw new Error("test_reservation_failed");
    const replacementToken = env.ENROLLMENT_TOKEN.get(
      env.ENROLLMENT_TOKEN.idFromString(replacementTokenDoId),
    );
    await replacementToken.issue({ ...replacement, expiresInSeconds: 300 });
    await runInDurableObject(replacementToken, (_instance, state) => {
      state.storage.sql.exec(
        "UPDATE enrollment_token SET expires_at = 0 WHERE singleton = 1",
      );
    });
    expect(await runDurableObjectAlarm(replacementToken)).toBe(true);
    await runInDurableObject(issued.account, (_instance, state) => {
      expect(
        state.storage.sql
          .exec<{ count: number }>(
            `SELECT COUNT(*) AS count FROM reservations
             WHERE reservation_id IN (?, ?)`,
            issued.reservation.reservationId,
            replacement.reservationId,
          )
          .one().count,
      ).toBe(0);
    });
  });

  it("keeps a prepared-before-account expiry until exact nested proof", async () => {
    const issued = await issueToken();
    const gatewayId = `gw-prepared-before-account-${crypto.randomUUID()}`;
    await bindSyntheticTokenRoute(issued.token, gatewayId);
    await issued.token.testArmCredentialBarrier();
    const redemption = captureRpcResult(
      issued.token.redeem({ envelope: syntheticEnrollmentSelection, secret: issued.secret, gatewayId }),
    );
    await issued.token.testWaitForCredentialBarrier();
    await runInDurableObject(issued.token, (_instance, state) => {
      state.storage.sql.exec(
        "UPDATE enrollment_token SET expires_at = 0 WHERE singleton = 1",
      );
    });
    await issued.token.testFailNextCleanup("directory");

    expect(await runDurableObjectAlarm(issued.token)).toBe(true);
    await runInDurableObject(issued.account, (_instance, state) => {
      expect(
        state.storage.sql
          .exec<{
            state: string;
            gateway_id: string | null;
            token_terminal: number;
          }>(
            `SELECT state, gateway_id, token_terminal FROM reservations
             WHERE reservation_id = ?`,
            issued.reservation.reservationId,
          )
          .one(),
      ).toEqual({ state: "PENDING", gateway_id: null, token_terminal: 0 });
    });
    await runInDurableObject(issued.token, async (_instance, state) => {
      expect(await state.storage.getAlarm()).not.toBeNull();
      await state.storage.setAlarm(Date.now() + 60_000);
    });

    const lifecycle = await issued.account.getIssuanceLifecycle(issued.accountId);
    for (let index = 0; index < 2; index += 1) {
      expect(
        await issued.account.reserveEnrollment({
          accountId: issued.accountId,
          tokenDoId: env.ENROLLMENT_TOKEN.newUniqueId().toString(),
          tokenGeneration: crypto.randomUUID(),
          expiresInSeconds: 300,
          observedLifecycle: lifecycle,
        }),
      ).toMatchObject({ ok: true });
    }
    const blockedTokenDoId = env.ENROLLMENT_TOKEN.newUniqueId().toString();
    const blockedTokenGeneration = crypto.randomUUID();
    expect(
      await issued.account.reserveEnrollment({
        accountId: issued.accountId,
        tokenDoId: blockedTokenDoId,
        tokenGeneration: blockedTokenGeneration,
        expiresInSeconds: 300,
        observedLifecycle: lifecycle,
      }),
    ).toEqual({ ok: false, code: "pending_enrollment_quota_exceeded" });

    await issued.token.testReleaseCredentialBarrier();
    await expect(redemption).resolves.not.toMatchObject({
      value: { gatewayId },
    });
    await issued.token.testFailNextOrdinaryAccountResponse();
    expect(await runDurableObjectAlarm(issued.token)).toBe(true);
    await runInDurableObject(issued.account, (_instance, state) => {
      expect(
        state.storage.sql
          .exec<{ count: number }>(
            `SELECT COUNT(*) AS count FROM reservations
             WHERE reservation_id = ?`,
            issued.reservation.reservationId,
          )
          .one().count,
      ).toBe(0);
    });
    await runInDurableObject(issued.token, async (_instance, state) => {
      expect(
        state.storage.sql
          .exec<{
            activation_id: string;
            gateway_id: string;
            gateway_generation: string;
            prepared_gateway_verified: number;
          }>(
            `SELECT activation_id, gateway_id, gateway_generation,
                    prepared_gateway_verified
             FROM token_tombstones WHERE singleton = 1`,
          )
          .one(),
      ).toMatchObject({
        activation_id: expect.any(String),
        gateway_id: gatewayId,
        gateway_generation: expect.any(String),
        prepared_gateway_verified: 0,
      });
      expect(await state.storage.getAlarm()).not.toBeNull();
    });
    expect(
      await env.GATEWAY_DIRECTORY.getByName(gatewayId).lookup(gatewayId),
    ).toBeNull();

    expect(await runDurableObjectAlarm(issued.token)).toBe(true);
    await runInDurableObject(issued.token, async (_instance, state) => {
      expect(await state.storage.getAlarm()).toBeNull();
    });
    expect(
      await issued.account.reserveEnrollment({
        accountId: issued.accountId,
        tokenDoId: blockedTokenDoId,
        tokenGeneration: blockedTokenGeneration,
        expiresInSeconds: 300,
        observedLifecycle: lifecycle,
      }),
    ).toMatchObject({ ok: true });
  }, 10_000);

  it(
    "resumes prepared-after-account cleanup after a forced cold restart",
    preparedAfterAccountExpiry,
  );

  async function preparedAfterAccountExpiry(): Promise<void> {
    const issued = await issueToken();
    const gatewayId = `gw-prepared-after-account-${crypto.randomUUID()}`;
    await bindSyntheticTokenRoute(issued.token, gatewayId);
    expect(
      await captureRpcResult(issued.token.redeem({ envelope: syntheticEnrollmentSelection,
        secret: issued.secret,
        gatewayId,
        testFailureAfter: "begin_activation",
      })),
    ).toMatchObject({ error: { message: "test_injected_lost_response" } });
    await runInDurableObject(issued.token, (_instance, state) => {
      state.storage.sql.exec(
        "UPDATE enrollment_token SET expires_at = 0 WHERE singleton = 1",
      );
    });
    await issued.token.testFailNextCleanup("gateway");

    expect(await runDurableObjectAlarm(issued.token)).toBe(true);
    await runInDurableObject(issued.account, (_instance, state) => {
      expect(
        state.storage.sql
          .exec<{
            state: string;
            gateway_id: string | null;
            token_terminal: number;
            gateway_terminal: number;
          }>(
            `SELECT state, gateway_id, token_terminal, gateway_terminal
             FROM reservations WHERE reservation_id = ?`,
            issued.reservation.reservationId,
          )
          .one(),
      ).toEqual({
        state: "ACTIVATING",
        gateway_id: gatewayId,
        token_terminal: 0,
        gateway_terminal: 0,
      });
    });
    await runInDurableObject(issued.token, async (_instance, state) => {
      expect(await state.storage.getAlarm()).not.toBeNull();
      await state.storage.setAlarm(Date.now() + 60_000);
    });

    await issued.token.testFailNextCleanup("account");
    const retryStartedAt = Date.now();
    expect(await runDurableObjectAlarm(issued.token)).toBe(true);
    const retryFinishedAt = Date.now();
    const coldRestartSentinel = "test_prepared_cleanup_old_instance";
    const persistedProof = await runInDurableObject(
      issued.token,
      async (instance, state) => {
        Reflect.set(instance, coldRestartSentinel, true);
        expect(
          state.storage.sql
            .exec<{ count: number }>(
              "SELECT COUNT(*) AS count FROM enrollment_token",
            )
            .one().count,
        ).toBe(0);
        const proof = state.storage.sql
          .exec<{
            token_do_id: string;
            account_id: string;
            account_generation: string;
            reservation_id: string;
            activation_id: string;
            gateway_id: string;
            gateway_generation: string;
            prepared_gateway_verified: number;
          }>(
            `SELECT token_do_id, account_id, account_generation,
                    reservation_id, activation_id, gateway_id,
                    gateway_generation, prepared_gateway_verified
             FROM token_tombstones WHERE singleton = 1`,
          )
          .one();
        expect(proof).toMatchObject({
          token_do_id: issued.reservation.tokenDoId,
          account_id: issued.accountId,
          account_generation: issued.reservation.accountGeneration,
          reservation_id: issued.reservation.reservationId,
          activation_id: expect.any(String),
          gateway_id: gatewayId,
          gateway_generation: expect.any(String),
          prepared_gateway_verified: 0,
        });
        const retryAlarm = await state.storage.getAlarm();
        if (retryAlarm === null) throw new Error("test_retry_alarm_missing");
        expect(retryAlarm).toBeGreaterThanOrEqual(retryStartedAt + 1_000);
        expect(retryAlarm).toBeLessThanOrEqual(retryFinishedAt + 1_000);
        await state.storage.setAlarm(Date.now() + 60_000);
        return proof;
      },
    );
    const persistedAccountRow = await runInDurableObject(
      issued.account,
      (_instance, state) =>
        state.storage.sql
          .exec<{
            state: string;
            token_do_id: string;
            token_generation: string;
            activation_id: string;
            gateway_id: string;
            gateway_generation: string;
          }>(
            `SELECT state, token_do_id, token_generation, activation_id,
                    gateway_id, gateway_generation
             FROM reservations WHERE reservation_id = ?`,
            issued.reservation.reservationId,
          )
          .one(),
    );
    expect(persistedAccountRow).toEqual({
      state: "CANCELLED",
      token_do_id: issued.reservation.tokenDoId,
      token_generation: issued.reservation.tokenGeneration,
      activation_id: persistedProof.activation_id,
      gateway_id: gatewayId,
      gateway_generation: persistedProof.gateway_generation,
    });
    expect(
      await env.GATEWAY_DIRECTORY.getByName(gatewayId).lookup(gatewayId),
    ).toBeNull();

    // A forced reset drops this instance but leaves its durable SQL untouched.
    const aborted = await captureRpcResult(
      runInDurableObject(issued.token, (instance, state) => {
        expect(Reflect.get(instance, coldRestartSentinel)).toBe(true);
        state.abort("test_forced_prepared_cleanup_restart");
      }),
    );
    expect(aborted).toMatchObject({
      error: {
        message: expect.stringContaining(
          "test_forced_prepared_cleanup_restart",
        ),
      },
    });

    const restartedToken = env.ENROLLMENT_TOKEN.get(
      env.ENROLLMENT_TOKEN.idFromString(issued.reservation.tokenDoId),
    );
    expect(restartedToken.id.equals(issued.token.id)).toBe(true);
    await runInDurableObject(restartedToken, async (instance, state) => {
      expect(Reflect.get(instance, coldRestartSentinel)).toBeUndefined();
      expect(
        state.storage.sql
          .exec<{
            token_do_id: string;
            account_id: string;
            account_generation: string;
            reservation_id: string;
            activation_id: string;
            gateway_id: string;
            gateway_generation: string;
            prepared_gateway_verified: number;
          }>(
            `SELECT token_do_id, account_id, account_generation,
                    reservation_id, activation_id, gateway_id,
                    gateway_generation, prepared_gateway_verified
             FROM token_tombstones
             WHERE singleton = 1`,
          )
          .one(),
      ).toEqual(persistedProof);
      expect(
        state.storage.sql
          .exec<{ count: number }>(
            "SELECT COUNT(*) AS count FROM enrollment_token",
          )
          .one().count,
      ).toBe(0);
      expect(await state.storage.getAlarm()).not.toBeNull();
    });
    await runInDurableObject(issued.account, (_instance, state) => {
      expect(
        state.storage.sql
          .exec<{
            state: string;
            token_do_id: string;
            token_generation: string;
            activation_id: string;
            gateway_id: string;
            gateway_generation: string;
          }>(
            `SELECT state, token_do_id, token_generation, activation_id,
                    gateway_id, gateway_generation
             FROM reservations WHERE reservation_id = ?`,
            issued.reservation.reservationId,
          )
          .one(),
      ).toEqual(persistedAccountRow);
    });

    expect(await runDurableObjectAlarm(restartedToken)).toBe(true);
    await runInDurableObject(issued.account, (_instance, state) => {
      expect(
        state.storage.sql
          .exec<{ count: number }>(
            `SELECT COUNT(*) AS count FROM reservations
             WHERE reservation_id = ?`,
            issued.reservation.reservationId,
          )
          .one().count,
        ).toBe(0);
    });
    await runInDurableObject(restartedToken, async (_instance, state) => {
      expect(await state.storage.getAlarm()).toBeNull();
    });
  }

  it("does not let a late ordinary expiry error change frozen proof", async () => {
    const issued = await issueToken();
    await runInDurableObject(issued.account, (_instance, state) => {
      state.storage.sql.exec(
        `UPDATE reservations SET state = 'EXPIRED', expires_at = 0,
             cleanup_next_at = 0
         WHERE reservation_id = ?`,
        issued.reservation.reservationId,
      );
    });
    await issued.token.testArmExpiredCleanupBarrier();
    const oldCleanup = runDurableObjectAlarm(issued.account);
    await issued.token.testWaitForExpiredCleanupBarrier();

    const operationId = crypto.randomUUID();
    expect(
      await issued.account.beginTerminalPurge({
        accountId: issued.accountId,
        operationId,
      }),
    ).toMatchObject({ state: "COMPLETED", verified: true });
    const frozen = await runInDurableObject(
      issued.account,
      (_instance, state) =>
        state.storage.sql
          .exec<{
            state: string;
            token_terminal: number;
            terminal_token_verified: number;
            cleanup_attempts: number;
            cleanup_next_at: number | null;
          }>(
            `SELECT state, token_terminal, terminal_token_verified,
                    cleanup_attempts, cleanup_next_at
             FROM reservations WHERE reservation_id = ?`,
            issued.reservation.reservationId,
          )
          .one(),
    );

    await issued.token.testReleaseExpiredCleanupBarrierWithFailure();
    expect(await oldCleanup).toBe(true);
    await runInDurableObject(issued.account, (_instance, state) => {
      expect(
        state.storage.sql
          .exec<{
            state: string;
            token_terminal: number;
            terminal_token_verified: number;
            cleanup_attempts: number;
            cleanup_next_at: number | null;
          }>(
            `SELECT state, token_terminal, terminal_token_verified,
                    cleanup_attempts, cleanup_next_at
             FROM reservations WHERE reservation_id = ?`,
            issued.reservation.reservationId,
          )
          .one(),
      ).toEqual(frozen);
    });
  });

  it("rejects a delayed epoch-A deletion after lifecycle B exists", async () => {
    const accountId = crypto.randomUUID();
    const account = env.RELAY_ACCOUNT.getByName(accountId);
    const oldTokenId = env.ENROLLMENT_TOKEN.newUniqueId();
    const oldReservation = await account.reserveEnrollment({
      accountId,
      tokenDoId: oldTokenId.toString(),
      tokenGeneration: crypto.randomUUID(),
      expiresInSeconds: 300,
      observedLifecycle: await account.getIssuanceLifecycle(accountId),
    });
    if (!oldReservation.ok) throw new Error("test_reservation_failed");
    expect(
      await account.beginDeletion(accountId, oldReservation.accountGeneration),
    ).toMatchObject({ state: "DELETING" });
    expect(await account.cancelReservation(oldReservation)).toBe(true);
    expect(
      await account.finishDeletion({
        accountId,
        accountGeneration: oldReservation.accountGeneration,
      }),
    ).toBe(true);

    const observed = await account.getIssuanceLifecycle(accountId);
    expect(observed).toEqual({
      state: "DELETED",
      accountGeneration: oldReservation.accountGeneration,
    });
    const freshTokenId = env.ENROLLMENT_TOKEN.newUniqueId();
    const freshReservation = await account.reserveEnrollment({
      accountId,
      tokenDoId: freshTokenId.toString(),
      tokenGeneration: crypto.randomUUID(),
      expiresInSeconds: 300,
      observedLifecycle: observed,
    });
    if (!freshReservation.ok) throw new Error("test_reservation_failed");
    expect(freshReservation.accountGeneration).not.toBe(
      oldReservation.accountGeneration,
    );

    expect(
      await account.beginDeletion(accountId, oldReservation.accountGeneration),
    ).toMatchObject({
      state: "PRECONDITION_FAILED",
      accountGeneration: freshReservation.accountGeneration,
    });
    expect(
      await account.finishDeletion({
        accountId,
        accountGeneration: oldReservation.accountGeneration,
      }),
    ).toBe(false);
    expect(await account.confirmTokenIssued(freshReservation)).toBe(true);
  });

  it("stores neither bearer nor decrypted gateway credentials in raw SQL values", async () => {
    const issued = await issueToken();
    const gatewayId = `gw-storage-canary-${crypto.randomUUID()}`;
    await bindSyntheticTokenRoute(issued.token, gatewayId);
    const credentials = await issued.token.redeem({ envelope: syntheticEnrollmentSelection,
      secret: issued.secret,
      gatewayId,
    });
    if (credentials === null) throw new Error("test_enrollment_failed");

    await runInDurableObject(issued.token, (_instance, state) => {
      const columns = state.storage.sql
        .exec<{ name: string }>("PRAGMA table_info(enrollment_token)")
        .toArray()
        .map((column) => column.name);
      expect(columns).not.toContain("token_secret");
      expectSqlStorageNotToContain(state.storage.sql, [
        issued.secret,
        credentials.secret,
        credentials.deliveryKey,
        credentials.tenant,
      ]);
    });
  });

  it("invalidates foreign gateway collisions and lets service reset converge", async () => {
    for (const kind of ["active", "tombstoned"] as const) {
      const gatewayId = `gw-foreign-reset-${kind}-${crypto.randomUUID()}`;
      const owner = await issueToken();
      await bindSyntheticTokenRoute(owner.token, gatewayId);
      const originalCredentials = await owner.token.redeem({ envelope: syntheticEnrollmentSelection, secret: owner.secret, gatewayId });
      expect(originalCredentials).toMatchObject({ gatewayId });
      if (originalCredentials === null) throw new Error("test_original_credentials_missing");
      const ownerAccess = await owner.account.getActiveGateway(
        owner.accountId,
        gatewayId,
      );
      if (ownerAccess === null) throw new Error("test_gateway_access_missing");
      const gateway = env.GATEWAY_RELAY.getByName(gatewayId);
      const directory = env.GATEWAY_DIRECTORY.getByName(gatewayId);
      const channel = await gateway.createChannel({
        ...ownerAccess,
        displayName: `Foreign ${kind}`,
      });
      const submittingDeviceId = crypto.randomUUID();
      await gateway.registerDevice({ ...ownerAccess, deviceId: submittingDeviceId });

      await gateway.submitUserMessage({
        ...ownerAccess,
        channelId: channel.channelId,
        clientMessageId: `foreign-${kind}`,
        text: `private foreign ${kind} content`,
      });
      const directoryBefore = kind === "active"
        ? await directory.lookup(gatewayId)
        : null;
      const statusBefore = kind === "active"
        ? await gateway.getStatus(ownerAccess)
        : null;
      const eventsBefore = kind === "active"
        ? await gateway.readEvents({ ...ownerAccess, afterCursor: 0 })
        : null;

      if (kind === "tombstoned") {
        expect(await directory.tombstone(ownerAccess)).toBe(true);
        expect(await gateway.purge(ownerAccess)).toBe(true);
      }
      const ownerAccountBefore = await owner.account.inspect(owner.accountId);
      const ownerAccessBefore = await owner.account.getActiveGateway(
        owner.accountId,
        gatewayId,
      );
      const tombstoneBefore = kind === "tombstoned"
        ? await foreignTombstoneSnapshot(gateway, directory)
        : null;

      const colliding = await issueToken();
      await bindSyntheticTokenRoute(colliding.token, gatewayId);
      expect(
        await colliding.token.redeem({ envelope: syntheticEnrollmentSelection,
          secret: colliding.secret,
          gatewayId,
        }),
      ).toBeNull();

      await colliding.token.testFailNextCleanup("gateway");
      expect(await colliding.token.invalidate(colliding.reservation)).toBe(
        true,
      );
      await runInDurableObject(colliding.token, async (_instance, state) => {
        expect(await state.storage.getAlarm()).not.toBeNull();
      });
      expect(await colliding.token.invalidate(colliding.reservation)).toBe(
        true,
      );
      expect(await colliding.token.inspect()).toMatchObject({
        state: "INVALIDATED",
        tokenGeneration: colliding.reservation.tokenGeneration,
      });

      let resetStatus = 503;
      for (let attempt = 0; attempt < 3 && resetStatus === 503; attempt += 1) {
        const response = await SELF.fetch(
          `https://relay.test/internal/v1/accounts/${colliding.accountId}/purge`,
          {
            method: "POST",
            headers: {
              authorization: "Bearer fake-test-relay-deletion-token",
              "cf-connecting-ip": kind === "active"
                ? "192.0.2.210"
                : "192.0.2.211",
              "if-match":
                `"${colliding.reservation.accountGeneration}"`,
            },
          },
        );
        resetStatus = response.status;
      }
      expect(resetStatus).toBe(204);
      expect(
        await colliding.account.getIssuanceLifecycle(colliding.accountId),
      ).toEqual({
        state: "DELETED",
        accountGeneration: colliding.reservation.accountGeneration,
      });

      expect(await owner.account.inspect(owner.accountId)).toEqual(
        ownerAccountBefore,
      );
      expect(
        await owner.account.getActiveGateway(owner.accountId, gatewayId),
      ).toEqual(ownerAccessBefore);
      if (kind === "active") {
        expect(await directory.lookup(gatewayId)).toEqual(directoryBefore);
        expect(await gateway.getStatus(ownerAccess)).toEqual(statusBefore);
        expect(
          await gateway.readEvents({ ...ownerAccess, afterCursor: 0 }),
        ).toEqual(eventsBefore);
      } else {
        expect(await foreignTombstoneSnapshot(gateway, directory)).toEqual(
          tombstoneBefore,
        );
      }
    }
  });

  it("releases a rejected activation when a gateway belongs to another lifecycle", async () => {
    for (const kind of ["active", "tombstoned"] as const) {
      const gatewayId = `gw-foreign-cleanup-${kind}-${crypto.randomUUID()}`;
      let foreignAccess: import("../src").GatewayAccess;
      if (kind === "active") {
        const owner = await issueToken();
      await bindSyntheticTokenRoute(owner.token, gatewayId);
        expect(
          await owner.token.redeem({ envelope: syntheticEnrollmentSelection, secret: owner.secret, gatewayId }),
        ).toMatchObject({ gatewayId });
        const access = await owner.account.getActiveGateway(
          owner.accountId,
          gatewayId,
        );
        if (access === null) throw new Error("test_gateway_access_missing");
        foreignAccess = access;
      } else {
        const owner = await issueToken();
      await bindSyntheticTokenRoute(owner.token, gatewayId);
        await owner.token.redeem({ envelope: syntheticEnrollmentSelection, secret: owner.secret, gatewayId });
        const access = await owner.account.getActiveGateway(owner.accountId, gatewayId);
        if (access === null) throw new Error("test_gateway_access_missing");
        foreignAccess = access;
        expect(
          await env.GATEWAY_DIRECTORY.getByName(gatewayId).tombstone(
            foreignAccess,
          ),
        ).toBe(true);
        expect(
          await env.GATEWAY_RELAY.getByName(gatewayId).purge(foreignAccess),
        ).toBe(true);
      }

      const issued = await issueToken();
      await bindSyntheticTokenRoute(issued.token, gatewayId);
      expect(
        await issued.token.redeem({ envelope: syntheticEnrollmentSelection, secret: issued.secret, gatewayId }),
      ).toBeNull();
      await runInDurableObject(issued.token, (_instance, state) => {
        state.storage.sql.exec(
          "UPDATE enrollment_token SET expires_at = 0 WHERE singleton = 1",
        );
      });
      expect(await runDurableObjectAlarm(issued.token)).toBe(true);
      await runInDurableObject(issued.token, async (_instance, state) => {
        expect(
          state.storage.sql
            .exec<{ count: number }>(
              "SELECT COUNT(*) AS count FROM enrollment_token",
            )
            .one().count,
        ).toBe(0);
        expect(await state.storage.getAlarm()).toBeNull();
      });
      expect(await issued.account.inspect(issued.accountId)).toMatchObject({
        pending: 0,
      });

      if (kind === "active") {
        expect(
          await env.GATEWAY_DIRECTORY.getByName(gatewayId).lookup(gatewayId),
        ).toEqual(foreignAccess);
        expect(
          await env.GATEWAY_RELAY.getByName(gatewayId).getStatus(foreignAccess),
        ).toMatchObject({ state: "active" });
      } else {
        expect(
          await env.GATEWAY_DIRECTORY.getByName(gatewayId).tombstone(
            foreignAccess,
          ),
        ).toBe(true);
        expect(
          await env.GATEWAY_RELAY.getByName(gatewayId).purge(foreignAccess),
        ).toBe(true);
      }
    }
  });

  it("preserves a committed gateway when expiry wins after directory registration", async () => {
    const issued = await issueToken();
    const gatewayId = `gw-register-expiry-${crypto.randomUUID()}`;
    await bindSyntheticTokenRoute(issued.token, gatewayId);
    await issued.token.testArmPostDirectoryBarrier();
    const redemption = captureRpcResult(
      issued.token.redeem({ envelope: syntheticEnrollmentSelection, secret: issued.secret, gatewayId }),
    );
    await issued.token.testWaitForPostDirectoryBarrier();

    const access = await issued.account.getActiveGateway(
      issued.accountId,
      gatewayId,
    );
    if (access === null) throw new Error("test_gateway_access_missing");
    await runInDurableObject(issued.token, (_instance, state) => {
      state.storage.sql.exec(
        "UPDATE enrollment_token SET expires_at = 0 WHERE singleton = 1",
      );
    });
    expect(await runDurableObjectAlarm(issued.token)).toBe(true);
    expect(await issued.token.inspect()).toMatchObject({ state: "EXPIRED" });
    await issued.token.testReleasePostDirectoryBarrier();
    await expect(redemption).resolves.toEqual({ value: null });

    expect(
      await env.GATEWAY_DIRECTORY.getByName(gatewayId).lookup(gatewayId),
    ).toEqual(access);
    expect(await issued.account.getActiveGateway(issued.accountId, gatewayId))
      .toEqual(access);
    expect(await env.GATEWAY_RELAY.getByName(gatewayId).getStatus(access))
      .toMatchObject({ state: "active" });
  });
});

function captureRpcResult<T>(
  promise: PromiseLike<T>,
): Promise<{ value: T } | { error: unknown }> {
  return Promise.resolve(promise).then(
    (value) => ({ value }),
    (error: unknown) => ({ error }),
  );
}

function expectSqlStorageNotToContain(
  sql: SqlStorage,
  canaries: string[],
): void {
  const needles = canaries.map((canary) => new TextEncoder().encode(canary));
  const tables = sql
    .exec<{ name: string }>(
      "SELECT name FROM sqlite_master WHERE type = 'table'",
    )
    .toArray()
    .filter(({ name }) =>
      !name.startsWith("_cf_") && !name.startsWith("sqlite_")
    );
  for (const { name } of tables) {
    const quotedName = `"${name.replaceAll('"', '""')}"`;
    const rows = Array.from(sql.exec(`SELECT * FROM ${quotedName}`).raw());
    for (const row of rows) {
      for (const value of row) {
        const bytes = rawStorageBytes(value);
        for (const needle of needles) {
          expect(containsBytes(bytes, needle), `${name} contains a canary`).toBe(
            false,
          );
        }
      }
    }
  }
}

async function foreignTombstoneSnapshot(
  gateway: DurableObjectStub<import("../src").GatewayRelay>,
  directory: DurableObjectStub<import("../src").GatewayDirectory>,
): Promise<unknown> {
  const directoryRecord = await runInDurableObject(
    directory,
    async (_instance, state) => await state.storage.get("directory"),
  );
  const gatewayRecord = await runInDurableObject(
    gateway,
    (_instance, state) => ({
      tombstone: state.storage.sql
        .exec<Record<string, SqlStorageValue>>(
          "SELECT * FROM gateway_tombstones WHERE singleton = 1",
        )
        .one(),
      payloadRows: state.storage.sql
        .exec<{ count: number }>(
          `SELECT
             (SELECT COUNT(*) FROM channels) +
             (SELECT COUNT(*) FROM messages) +
             (SELECT COUNT(*) FROM inbound_queue) +
             (SELECT COUNT(*) FROM app_events) AS count`,
        )
        .one().count,
    }),
  );
  return { directoryRecord, gatewayRecord };
}

function rawStorageBytes(value: SqlStorageValue): Uint8Array {
  if (value === null) return new Uint8Array();
  if (value instanceof ArrayBuffer) return new Uint8Array(value);
  return new TextEncoder().encode(String(value));
}

function containsBytes(haystack: Uint8Array, needle: Uint8Array): boolean {
  if (needle.byteLength === 0 || needle.byteLength > haystack.byteLength) {
    return false;
  }
  for (let offset = 0; offset <= haystack.byteLength - needle.byteLength; offset += 1) {
    let matches = true;
    for (let index = 0; index < needle.byteLength; index += 1) {
      if (haystack[offset + index] !== needle[index]) {
        matches = false;
        break;
      }
    }
    if (matches) return true;
  }
  return false;
}
