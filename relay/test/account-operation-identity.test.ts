// SPDX-License-Identifier: MIT
import { env, runInDurableObject } from "cloudflare:test";
import { describe, expect, it } from "vitest";
import { RelayAccount } from "../src/relay-account";
async function account() {
  const accountId = crypto.randomUUID(),
    stub = env.RELAY_ACCOUNT.getByName(accountId);
  const r = await stub.reserveEnrollment({
    accountId,
    tokenDoId: env.ENROLLMENT_TOKEN.newUniqueId().toString(),
    tokenGeneration: crypto.randomUUID(),
    expiresInSeconds: 300,
    observedLifecycle: await stub.getIssuanceLifecycle(accountId),
  });
  if (!r.ok) throw new Error("fixture_reservation_failed");
  return { accountId, stub, r };
}
function snapshot(state: DurableObjectState) {
  const schema = state.storage.sql.exec<{ name: string; sql: string | null }>(
    "SELECT name,sql FROM sqlite_master WHERE type='table' ORDER BY name",
  ).toArray();
  return JSON.stringify({
    schema,
    rows: schema.filter((r) => !r.name.startsWith("_cf_")).map(
      (r) => [
        r.name,
        state.storage.sql.exec(
          `SELECT * FROM "${r.name.replaceAll('"', '""')}"`,
        ).toArray(),
      ],
    ),
    kv: [...state.storage.kv.list()],
  });
}
async function checked(state: DurableObjectState, accountId: string) {
  const alarmBefore = await state.storage.getAlarm();
  const before = snapshot(state),
    reader = new RelayAccount(state, {
      ...env,
      RELAY_OPERATIONS_MODE: "quarantine",
    });
  await state.blockConcurrencyWhile(async () => {});
  const result = reader.inspectOperationIdentity(accountId);
  expect(snapshot(state)).toBe(before);
  expect(await state.storage.getAlarm()).toBe(alarmBefore);
  expect(JSON.stringify(result).length).toBeLessThan(512);
  expect(result.inventoryQualified).toBe(false);
  return result;
}
describe("private account identity bootstrap", () => {
  it("reads active and prepared identity without changing quarantined storage", async () => {
    const f = await account();
    await runInDurableObject(f.stub, async (_instance, state) => {
      for (const prepared of [false, true]) {
        if (prepared) {
          state.storage.sql.exec(
            "UPDATE reservations SET prepared_activation_id=?,prepared_gateway_id=?,prepared_gateway_generation=?",
            crypto.randomUUID(),
            `gw-${crypto.randomUUID()}`,
            crypto.randomUUID(),
          );
        }
        expect(await checked(state, f.accountId)).toMatchObject({
          state: "KNOWN",
          schemaVersion: 5,
          identity: {
            kind: "account",
            accountId: f.accountId,
            accountGeneration: f.r.accountGeneration,
          },
        });
      }
      expect(await checked(state, crypto.randomUUID())).toMatchObject({
        state: "UNKNOWN",
        identity: null,
      });
    });
  });
  it("returns ABSENT only for untouched storage", async () => {
    const accountId = crypto.randomUUID(),
      stub = env.RELAY_ACCOUNT.getByName(accountId);
    await runInDurableObject(stub, async (_instance, state) => {
      expect(await checked(state, accountId)).toMatchObject({
        state: "ABSENT",
        identity: null,
        schemaVersion: null,
      });
      state.storage.kv.put("unexpected", { accountId });
      expect(await checked(state, accountId)).toMatchObject({
        state: "UNKNOWN",
        identity: null,
      });
      state.storage.kv.delete("unexpected");
      state.storage.sql.exec(
        "CREATE TABLE account_meta(account_id TEXT,generation TEXT)",
      );
      expect(await checked(state, accountId)).toMatchObject({
        state: "UNKNOWN",
        identity: null,
      });
    });
  });
  it("reads terminal binding without inventing identity from a tombstone", async () => {
    const f = await account();
    await runInDurableObject(f.stub, async (_instance, state) => {
      state.storage.sql.exec("DELETE FROM reservations");
      state.storage.sql.exec("DELETE FROM account_meta");
      state.storage.sql.exec(
        "INSERT INTO account_tombstones VALUES(1,?,1)",
        f.r.accountGeneration,
      );
      expect(await checked(state, f.accountId)).toMatchObject({
        state: "UNKNOWN",
        identity: null,
      });
      state.storage.sql.exec(
        "INSERT INTO terminal_account_deletions(singleton,account_id,operation_id,account_generation,state,inventory_version,expected_token_count,expected_gateway_count,started_at,pending_reason) VALUES(1,?,?,?,'PURGING',2,0,0,1,'cleanup_pending')",
        f.accountId,
        crypto.randomUUID(),
        f.r.accountGeneration,
      );
      expect(await checked(state, f.accountId)).toMatchObject({
        state: "KNOWN",
        identity: {
          accountId: f.accountId,
          accountGeneration: f.r.accountGeneration,
        },
      });
      state.storage.sql.exec(
        "UPDATE terminal_account_deletions SET state='COMPLETED',child_snapshots_json='[]'",
      );
      expect(await checked(state, f.accountId)).toMatchObject({
        state: "KNOWN",
        identity: {
          accountId: f.accountId,
          accountGeneration: f.r.accountGeneration,
        },
      });
      state.storage.sql.exec(
        "UPDATE account_tombstones SET generation=?",
        crypto.randomUUID(),
      );
      expect(await checked(state, f.accountId)).toMatchObject({
        state: "UNKNOWN",
        identity: null,
      });
    });
  });
  it("retains an account control identity after payload cleanup and bounds retained KV", async () => {
    const f = await account();
    await runInDurableObject(f.stub, async (instance, state) => {
      expect(instance.changeOperation({
        identity: {
          kind: "account",
          accountId: f.accountId,
          accountGeneration: f.r.accountGeneration,
        },
        operationId: crypto.randomUUID(),
        targetBindingHash: "a".repeat(64),
        planHash: "b".repeat(64),
        expectedRevision: 0,
        action: "pause",
      })).toMatchObject({ ok: true });
      state.storage.sql.exec("DELETE FROM reservations");
      state.storage.sql.exec("DELETE FROM account_meta");
      state.storage.sql.exec(
        "INSERT INTO account_tombstones VALUES(1,?,1)",
        f.r.accountGeneration,
      );
      expect(await checked(state, f.accountId)).toMatchObject({
        state: "KNOWN",
        identity: { accountGeneration: f.r.accountGeneration },
      });
      for (let i = 0; i < 257; i++) {
        state.storage.kv.put(`unexpected-${i}`, {
          identity: {
            kind: "account",
            accountId: f.accountId,
            accountGeneration: f.r.accountGeneration,
          },
        });
      }
      expect(await checked(state, f.accountId)).toMatchObject({
        state: "UNKNOWN",
        identity: null,
      });
    });
  });
  it("does not call an alarm-bearing empty object untouched", async () => {
    const accountId = crypto.randomUUID(),
      stub = env.RELAY_ACCOUNT.getByName(accountId);
    await runInDurableObject(stub, async (_instance, state) => {
      await state.storage.setAlarm(Date.now() + 60000);
      expect(await checked(state, accountId)).toMatchObject({
        state: "UNKNOWN",
        identity: null,
      });
    });
  });
  it("rejects future, partial and conflicting retained state without repair", async () => {
    for (const mode of ["future", "column", "control", "generation"]) {
      const f = await account();
      await runInDurableObject(f.stub, async (instance, state) => {
        if (mode === "future") {
          state.storage.sql.exec(
            "INSERT INTO _sql_schema_migrations VALUES(6,1)",
          );
        }
        if (mode === "column") {
          state.storage.sql.exec(
            "ALTER TABLE rate_windows DROP COLUMN request_count",
          );
        }
        if (mode === "generation") {
          state.storage.sql.exec(
            "UPDATE account_meta SET generation='invalid'",
          );
        }
        if (mode === "control") {
          instance.changeOperation({
            identity: {
              kind: "account",
              accountId: f.accountId,
              accountGeneration: f.r.accountGeneration,
            },
            operationId: crypto.randomUUID(),
            targetBindingHash: "a".repeat(64),
            planHash: "b".repeat(64),
            expectedRevision: 0,
            action: "pause",
          });
          state.storage.sql.exec(
            "UPDATE account_meta SET generation=?",
            crypto.randomUUID(),
          );
        }
        expect(await checked(state, f.accountId)).toMatchObject({
          state: "UNKNOWN",
          identity: null,
        });
      });
    }
  });
});
