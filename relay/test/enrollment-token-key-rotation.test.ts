// SPDX-License-Identifier: MIT
import {
  env,
  evictDurableObject,
  runInDurableObject,
  SELF,
} from "cloudflare:test";
import { describe, expect, it, vi } from "vitest";
import { EnrollmentToken } from "../src/enrollment-token";
import {
  deriveAssignedGatewayId,
  type EnrollmentKeySelection,
  signSelectedEnrollmentToken,
  verifySelectedEnrollmentTokenEnvelope,
} from "../src/crypto";

const legacy = {
  formatVersion: 1,
  signingKeyVersion: 0,
  routingKeyVersion: 0,
} satisfies EnrollmentKeySelection;
async function fixture(issued = true) {
  const accountId = crypto.randomUUID();
  const account = env.RELAY_ACCOUNT.getByName(accountId);
  const id = env.ENROLLMENT_TOKEN.newUniqueId();
  const reservation = await account.reserveEnrollment({
    accountId,
    tokenDoId: id.toString(),
    tokenGeneration: crypto.randomUUID(),
    expiresInSeconds: 300,
    observedLifecycle: { state: "ABSENT" },
  });
  if (!reservation.ok) throw new Error("synthetic_reservation_failed");
  const token = env.ENROLLMENT_TOKEN.get(id);
  const input = { ...reservation, expiresInSeconds: 300 };
  const result = issued ? await token.issue(input) : null;
  return {
    accountId,
    account,
    token,
    input,
    result,
    identity: {
      kind: "token" as const,
      accountId,
      accountGeneration: reservation.accountGeneration,
      tokenDoId: reservation.tokenDoId,
      tokenGeneration: reservation.tokenGeneration,
      reservationId: reservation.reservationId,
    },
  };
}
async function verified(value: string) {
  const result = await verifySelectedEnrollmentTokenEnvelope(value, env);
  if (result === null) throw new Error("synthetic_envelope_invalid");
  return result;
}
function rotated() {
  const key = btoa(String.fromCharCode(...new Uint8Array(32).fill(9))).replace(
    /=+$/,
    "",
  );
  return {
    ...env,
    RELAY_ENROLLMENT_SIGNING_KEYS: JSON.stringify({
      ...JSON.parse(env.RELAY_ENROLLMENT_SIGNING_KEYS),
      2: key,
    }),
    RELAY_ENROLLMENT_SIGNING_KEY_VERSION: "2",
    RELAY_GATEWAY_ID_KEYS: JSON.stringify({
      ...JSON.parse(env.RELAY_GATEWAY_ID_KEYS),
      2: key,
    }),
    RELAY_GATEWAY_ID_KEY_VERSION: "2",
  };
}

describe("stored enrollment signing and routing versions", () => {
  it("keeps additive v10 rows readable without rewriting their claim clock", async () => {
    const f = await fixture();
    await runInDurableObject(f.token, (_instance, state) => {
      const sql = state.storage.sql;
      const columns = sql.exec<{ name: string }>("PRAGMA table_info(enrollment_token)").toArray();
      if (!columns.some((column) => column.name === "claimed_at")) {
        sql.exec("ALTER TABLE enrollment_token ADD COLUMN claimed_at INTEGER");
        sql.exec("INSERT INTO _sql_schema_migrations(version, applied_at) VALUES (10, ?)", Date.now());
      }
      sql.exec("UPDATE enrollment_token SET claimed_at=123");
    });
    await evictDurableObject(f.token);
    expect(await f.token.issue(f.input)).toEqual(f.result);
    expect(await f.token.inspectOperation(f.identity)).toMatchObject({ schemaVersion: 10, schemaStatus: "SUPPORTED", enrollmentKeysKnown: true });
    expect(await runInDurableObject(f.token, (_instance, state) =>
      state.storage.sql.exec("SELECT claimed_at FROM enrollment_token").one(),
    )).toEqual({ claimed_at: 123 });
  });

  it("writes the deployment schema on fresh creation", async () => {
    const f = await fixture();
    expect(await runInDurableObject(f.token, (_instance, state) =>
      state.storage.sql.exec("SELECT MAX(version) AS version FROM _sql_schema_migrations").one(),
    )).toEqual({ version: 10 });
  });

  it("issues an opaque v2 token, ignores the caller hostname and keeps public enrollment stable", async () => {
    const f = await fixture();
    const envelope = await verified(f.result!.enrollmentToken);
    expect(f.result!.enrollmentToken.split(".")).toHaveLength(6);
    const assigned = await deriveAssignedGatewayId(
      f.input.tokenDoId,
      envelope,
      env,
    );
    const responses = [];
    for (const hostname of ["gw-first-host", "gw-other-host"]) {
      const response = await SELF.fetch("https://relay.test/relay/enroll", {
        method: "POST",
        headers: {
          authorization: "Bearer synthetic-enroll",
          "content-type": "application/json",
          "cf-connecting-ip": "192.0.2.211",
        },
        body: JSON.stringify({
          enrollmentToken: f.result!.enrollmentToken,
          gatewayId: hostname,
        }),
      });
      expect(response.status).toBe(200);
      responses.push(await response.json());
    }
    expect(responses[0]).toMatchObject({ gatewayId: assigned });
    expect(responses[1]).toEqual(responses[0]);
  });

  it("keeps issued bytes and assigned route through active-version changes and real eviction", async () => {
    const f = await fixture();
    const before = await runInDurableObject(
      f.token,
      (_instance, state) =>
        state.storage.sql.exec("SELECT * FROM enrollment_token").one(),
    );
    await runInDurableObject(f.token, async (_instance, state) => {
      const replica = new EnrollmentToken(state, rotated());
      expect(await replica.issue(f.input)).toEqual(f.result);
      expect(state.storage.sql.exec("SELECT * FROM enrollment_token").one())
        .toEqual(before);
    });
    await evictDurableObject(f.token);
    expect(await f.token.issue(f.input)).toEqual(f.result);
    const envelope = await verified(f.result!.enrollmentToken);
    const gatewayId = String(before.assigned_gateway_id);
    expect(
      await f.token.redeem({ secret: envelope.secret, envelope, gatewayId }),
    ).toMatchObject({ gatewayId });
  });

  it("captures both versions before held first-issuance crypto and keeps assignment separate from activation", async () => {
    const f = await fixture(false);
    await runInDurableObject(f.token, async (instance, state) => {
      const bindings = Reflect.get(instance, "env");
      const originalSigning = Reflect.get(
        bindings,
        "RELAY_ENROLLMENT_SIGNING_KEY_VERSION",
      );
      const originalRouting = Reflect.get(
        bindings,
        "RELAY_GATEWAY_ID_KEY_VERSION",
      );
      instance.testArmCredentialBarrier();
      const pending = instance.issue(f.input);
      void pending.catch(() => undefined);
      await instance.testWaitForCredentialBarrier();
      try {
        Reflect.set(bindings, "RELAY_ENROLLMENT_SIGNING_KEY_VERSION", "2");
        Reflect.set(bindings, "RELAY_GATEWAY_ID_KEY_VERSION", "2");
        instance.testReleaseCredentialBarrier();
        const result = await pending;
        expect(await verified(result.enrollmentToken)).toMatchObject({
          formatVersion: 2,
          signingKeyVersion: 1,
          routingKeyVersion: 1,
        });
        expect(
          state.storage.sql.exec(
            "SELECT gateway_id,gateway_generation,envelope_format_version,enrollment_signing_key_version,gateway_id_key_version,assigned_gateway_id FROM enrollment_token",
          ).one(),
        ).toMatchObject({
          gateway_id: null,
          gateway_generation: null,
          envelope_format_version: 2,
          enrollment_signing_key_version: 1,
          gateway_id_key_version: 1,
          assigned_gateway_id: expect.stringMatching(/^gw-[a-f0-9]{64}$/),
        });
        expect(instance.readPreparedIdentity(f.input)).toBeNull();
      } finally {
        instance.testReleaseCredentialBarrier();
        Reflect.set(
          bindings,
          "RELAY_ENROLLMENT_SIGNING_KEY_VERSION",
          originalSigning,
        );
        Reflect.set(bindings, "RELAY_GATEWAY_ID_KEY_VERSION", originalRouting);
      }
    });
  });

  it.each(["legacy", "signing", "routing", "missing", "null", "malformed", "gateway"] as const)(
    "rejects %s binding without changing the issued row",
    async (change) => {
      const f = await fixture();
      const envelope = await verified(f.result!.enrollmentToken);
      await runInDurableObject(f.token, async (instance, state) => {
        const before = state.storage.sql.exec("SELECT * FROM enrollment_token")
          .one();
        const selected = change === "legacy" ? legacy : {
          ...envelope,
          signingKeyVersion: change === "signing" ? 2 : 1,
          routingKeyVersion: change === "routing" ? 2 : 1,
        };
        const request = {
          secret: envelope.secret,
          envelope: change === "missing" ? undefined : change === "null" ? null
            : change === "malformed" ? { formatVersion: 2 } : selected,
          gatewayId: change === "gateway"
            ? "gw-not-assigned"
            : String(before.assigned_gateway_id),
        };
        expect(await Reflect.apply(instance.redeem, instance, [request]))
          .toBeNull();
        expect(state.storage.sql.exec("SELECT * FROM enrollment_token").one())
          .toEqual(before);
        expect(instance.readPreparedIdentity(f.input)).toBeNull();
      });
    },
  );

  it("migrates a genuine legacy issued envelope without deriving from the current routing ring", async () => {
    const f = await fixture();
    const original = await verified(f.result!.enrollmentToken);
    const legacyToken = await signSelectedEnrollmentToken(
      f.input.tokenDoId,
      original.secret,
      legacy,
      env,
    );
    const assigned = await deriveAssignedGatewayId(
      f.input.tokenDoId,
      legacy,
      env,
    );
    await runInDurableObject(f.token, (_instance, state) => {
      for (
        const name of [
          "claimed_at",
          "envelope_format_version",
          "enrollment_signing_key_version",
          "gateway_id_key_version",
          "assigned_gateway_id",
        ]
      ) {
        state.storage.sql.exec(
          `ALTER TABLE enrollment_token DROP COLUMN ${name}`,
        );
      }
      state.storage.sql.exec(
        "DELETE FROM _sql_schema_migrations WHERE version>=9",
      );
    });
    await evictDurableObject(f.token);
    expect(await f.token.issue(f.input)).toEqual({
      ...f.result,
      enrollmentToken: legacyToken,
    });
    await runInDurableObject(f.token, async (instance, state) => {
      const before = state.storage.sql.exec("SELECT * FROM enrollment_token").one();
      const beforeStorage = await state.storage.list();
      const beginIo = vi.spyOn(Reflect.get(instance, "operation"), "beginIo");
      try {
        await expect(Reflect.apply(instance.redeem, instance, [{
          secret: original.secret, gatewayId: assigned,
        }])).rejects.toThrow("operation_paused");
        expect(beginIo).not.toHaveBeenCalled();
        expect(state.storage.sql.exec("SELECT * FROM enrollment_token").one()).toEqual(before);
        expect(await state.storage.list()).toEqual(beforeStorage);
      } finally { beginIo.mockRestore(); }
    });
    await runInDurableObject(f.token, async instance => {
      await expect(instance.redeem({ secret: original.secret, envelope: legacy,
        gatewayId: assigned, testFailureAfter: "initialize_gateway" }))
        .rejects.toThrow("test_injected_lost_response");
    });
    const prepared = await f.token.readPreparedIdentity(f.input);
    expect(prepared).not.toBeNull();
    await runInDurableObject(f.token, async instance => {
      await expect(Reflect.apply(instance.redeem, instance, [{ secret: original.secret,
        gatewayId: assigned }])).rejects.toThrow("operation_paused");
    });
    expect(await f.token.readPreparedIdentity(f.input)).toEqual(prepared);
    const result = await f.token.redeem({
      secret: original.secret,
      envelope: legacy,
      gatewayId: assigned,
    });
    expect(await f.token.redeem({secret: original.secret, envelope: legacy,
      gatewayId: assigned})).toEqual(result);
    expect(await f.token.readPreparedIdentity(f.input)).toEqual({ ...prepared, state: "CLAIMED" });
    expect(result).toMatchObject({ gatewayId: assigned });
    expect(await f.token.inspectOperation(f.identity)).toMatchObject({
      schemaVersion: 10,
      enrollmentKeysKnown: true,
      enrollmentKeys: [{
        formatVersion: 1,
        signingKeyVersion: 0,
        routingKeyVersion: 0,
        recordCount: 1,
        state: "CLAIMED",
      }],
    });
  });

  it("rejects a changed signing tuple after held prepared-credential decrypt", async () => {
    const f = await fixture();
    const envelope = await verified(f.result!.enrollmentToken);
    const gatewayId = await deriveAssignedGatewayId(
      f.input.tokenDoId,
      envelope,
      env,
    );
    await f.token.redeem({ secret: envelope.secret, envelope, gatewayId });
    await runInDurableObject(f.token, async (instance, state) => {
      instance.testArmCredentialBarrier();
      const pending = instance.redeem({
        secret: envelope.secret,
        envelope,
        gatewayId,
      });
      void pending.catch(() => undefined);
      await instance.testWaitForCredentialBarrier();
      state.storage.sql.exec(
        "UPDATE enrollment_token SET enrollment_signing_key_version=2",
      );
      instance.testReleaseCredentialBarrier();
      await expect(pending).rejects.toThrow(
        "enrollment_token_lifecycle_changed",
      );
    });
  });

  it("rechecks the stored tuple at final claimed-result publication after decryption returns", async () => {
    const f = await fixture();
    const envelope = await verified(f.result!.enrollmentToken);
    const gatewayId = await deriveAssignedGatewayId(
      f.input.tokenDoId,
      envelope,
      env,
    );
    await f.token.redeem({ secret: envelope.secret, envelope, gatewayId });
    await runInDurableObject(f.token, async (instance, state) => {
      const original = Reflect.get(instance, "preparedCredentials");
      Reflect.set(instance, "preparedCredentials", async (row: unknown) => {
        const result = await Reflect.apply(original, instance, [row]);
        state.storage.sql.exec(
          "UPDATE enrollment_token SET gateway_id_key_version=2",
        );
        return result;
      });
      try {
        await expect(
          instance.redeem({ secret: envelope.secret, envelope, gatewayId }),
        ).rejects.toThrow("enrollment_token_lifecycle_changed");
      } finally {
        Reflect.set(instance, "preparedCredentials", original);
      }
    });
  });

  it.each(["changed_expiry", "at_deadline", "after_deadline"] as const)(
    "stops activation publication during a held account commit: %s",
    async (mode) => {
      const f = await fixture();
      const envelope = await verified(f.result!.enrollmentToken);
      const gatewayId = await deriveAssignedGatewayId(
        f.input.tokenDoId,
        envelope,
        env,
      );
      await runInDurableObject(f.token, async (instance, state) => {
        const originalEnv = Reflect.get(instance, "env");
        const account = env.RELAY_ACCOUNT.getByName(f.accountId);
        let entered!: () => void;
        let release!: () => void;
        const held = new Promise<void>((resolve) => {
          entered = resolve;
        });
        const resumed = new Promise<void>((resolve) => {
          release = resolve;
        });
        const proxy = new Proxy(account, {
          get(target, property) {
            if (property === "commitActivation") {
              return async (...args: unknown[]) => {
                const result = await Reflect.apply(
                  target.commitActivation,
                  target,
                  args,
                );
                entered();
                await resumed;
                return result;
              };
            }
            const value = Reflect.get(target, property);
            return typeof value === "function"
              ? (...args: unknown[]) => Reflect.apply(value, target, args)
              : value;
          },
        });
        Reflect.set(instance, "env", {
          ...originalEnv,
          RELAY_ACCOUNT: { getByName: () => proxy },
        });
        const pending = instance.redeem({
          secret: envelope.secret,
          envelope,
          gatewayId,
        });
        void pending.catch(() => undefined);
        let clock: ReturnType<typeof vi.spyOn> | undefined;
        try {
          await held;
          const savedExpiry = state.storage.sql.exec<{ expires_at: number }>(
            "SELECT expires_at FROM enrollment_token",
          ).one().expires_at;
          if (mode === "changed_expiry") {
            state.storage.sql.exec(
              "UPDATE enrollment_token SET expires_at=?",
              Date.now() - 1,
            );
          } else {
            clock = vi.spyOn(Date, "now").mockReturnValue(
              savedExpiry + (mode === "after_deadline" ? 1 : 0),
            );
            expect(
              state.storage.sql.exec<{ expires_at: number }>(
                "SELECT expires_at FROM enrollment_token",
              ).one().expires_at,
            ).toBe(savedExpiry);
          }
          release();
          expect(await pending).toBeNull();
          clock?.mockRestore();
          const prepared = instance.readPreparedIdentity(f.input);
          expect(prepared).not.toBeNull();
          expect(
            await env.GATEWAY_RELAY.getByName(gatewayId).enrollmentState(
              prepared!,
            ),
          ).toBe("PREPARED");
          expect(
            await env.GATEWAY_DIRECTORY.getByName(gatewayId).lookup(gatewayId),
          ).toBeNull();
        } finally {
          clock?.mockRestore();
          release();
          Reflect.set(instance, "env", originalEnv);
        }
      });
    },
  );

  it("reports malformed or absent assignment unknown without repairing it", async () => {
    const f = await fixture();
    await runInDurableObject(f.token, (instance, state) => {
      state.storage.sql.exec(
        "UPDATE enrollment_token SET assigned_gateway_id=NULL",
      );
      const before = state.storage.sql.exec("SELECT total_changes() AS n")
        .one();
      expect(instance.inspectOperation(f.identity)).toMatchObject({
        state: "UNKNOWN",
        enrollmentKeysKnown: false,
        enrollmentKeys: null,
        inventoryQualified: false,
      });
      expect(state.storage.sql.exec("SELECT total_changes() AS n").one())
        .toEqual(before);
    });
  });
});
