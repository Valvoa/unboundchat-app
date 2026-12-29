// SPDX-License-Identifier: MIT
/**
 * PR11b: a gateway that is ACTIVE and whose media ledger is provably empty may
 * qualify itself, behind `HERMES_MEDIA_SELF_SERVE_ADMISSION`. The flag ships
 * OFF, so the first test here pins that today's deployments are unchanged.
 */
import {
  env,
  runDurableObjectAlarm,
  runInDurableObject,
  SELF,
} from "cloudflare:test";
import { describe, expect, it } from "vitest";
import {
  connectHermes,
  type EnrolledGateway,
  enrollGateway,
  hermesAuthToken,
  setSelfServeAdmission,
} from "./helpers";

const BASELINE_ID = "synthetic-test-fresh-namespace-v1";
const QUALIFICATION_ID = "synthetic-workerd-r2-v1";
const deletionToken = "fake-test-relay-deletion-token";
let requestSequence = 1;

interface EpochRow extends Record<string, SqlStorageValue> {
  epoch_id: string;
  qualification_id: string;
  inventory_baseline_id: string | null;
  admitted: number;
}

interface LatchRow extends Record<string, SqlStorageValue> {
  media_proof_required: number;
  media_admission_epoch: string | null;
  media_qualification_id: string | null;
}

function epochRows(gateway: EnrolledGateway): Promise<EpochRow[]> {
  return runInDurableObject(gateway.stub, (_instance, state) =>
    state.storage.sql
      .exec<EpochRow>(
        `SELECT epoch_id, qualification_id, inventory_baseline_id, admitted
         FROM media_admission_epochs`,
      )
      .toArray(),
  );
}

function accountLatch(gateway: EnrolledGateway): Promise<LatchRow[]> {
  return runInDurableObject(
    env.RELAY_ACCOUNT.getByName(gateway.accountId),
    (_instance, state) =>
      state.storage.sql
        .exec<LatchRow>(
          `SELECT media_proof_required, media_admission_epoch,
                  media_qualification_id
           FROM reservations WHERE gateway_id = ?`,
          gateway.gatewayId,
        )
        .toArray(),
  );
}

async function helloDescriptor(gateway: EnrolledGateway): Promise<unknown> {
  const hermes = await connectHermes(gateway.gatewayId, gateway.secret);
  try {
    hermes.send({ type: "hello", platform: "relay", botId: "" });
    return await hermes.next();
  } finally {
    hermes.close();
  }
}

const mediaCapability = {
  descriptor: { supported_ops: expect.arrayContaining(["send_media"]) },
};

/** Calls the private helper directly for the states a socket cannot reach. */
async function callSelfServe(
  gateway: EnrolledGateway,
  lifecycle?: Record<string, SqlStorageValue>,
): Promise<void> {
  await runInDurableObject(gateway.stub, async (instance, state) => {
    const row = lifecycle ??
      state.storage.sql
        .exec<Record<string, SqlStorageValue>>(
          "SELECT * FROM gateway_meta WHERE singleton = 1",
        )
        .one();
    const helper = Reflect.get(instance, "selfServeMediaQualification") as (
      value: unknown,
    ) => Promise<void>;
    await helper.call(instance, row);
  });
}

function serviceHeaders(extra: Record<string, string> = {}): Headers {
  return new Headers({
    authorization: `Bearer ${deletionToken}`,
    "cf-connecting-ip": `192.0.2.${requestSequence++}`,
    ...extra,
  });
}

function postTerminal(
  accountId: string,
  operationId: string,
): Promise<Response> {
  return SELF.fetch(
    `https://relay.test/internal/v1/accounts/${accountId}/terminal-purge`,
    {
      method: "POST",
      headers: serviceHeaders({ "content-type": "application/json" }),
      body: JSON.stringify({ operation_id: operationId }),
    },
  );
}

async function uploadStock(gateway: EnrolledGateway): Promise<Response> {
  const token = await hermesAuthToken(gateway.gatewayId, gateway.secret);
  const body = new TextEncoder().encode("self serve stock bytes");
  return SELF.fetch("https://relay.test/relay/media", {
    method: "POST",
    headers: {
      authorization: `Bearer ${token}`,
      "content-type": "application/pdf",
      "content-length": String(body.byteLength),
      "x-media-filename": "self-serve.pdf",
    },
    body,
  });
}

describe("self-serve media admission", () => {
  it("admits nothing with the flag at its shipped default", async () => {
    const gateway = await enrollGateway();
    expect(await helloDescriptor(gateway)).not.toMatchObject(mediaCapability);
    expect(await epochRows(gateway)).toEqual([]);
    expect(await accountLatch(gateway)).toEqual([
      {
        media_proof_required: 0,
        media_admission_epoch: null,
        media_qualification_id: null,
      },
    ]);
  });

  it("qualifies a fresh gateway at socket accept when the flag is on", async () => {
    const gateway = await enrollGateway();
    await setSelfServeAdmission(gateway, true);
    expect(await helloDescriptor(gateway)).toMatchObject(mediaCapability);
    const rows = await epochRows(gateway);
    expect(rows).toEqual([
      {
        epoch_id: expect.any(String),
        qualification_id: QUALIFICATION_ID,
        inventory_baseline_id: BASELINE_ID,
        admitted: 0,
      },
    ]);
    expect(await accountLatch(gateway)).toEqual([
      {
        media_proof_required: 1,
        media_admission_epoch: rows[0]!.epoch_id,
        media_qualification_id: QUALIFICATION_ID,
      },
    ]);
  });

  it("gives an attached socket nothing until Hermes reconnects", async () => {
    const gateway = await enrollGateway();
    const hermes = await connectHermes(gateway.gatewayId, gateway.secret);
    try {
      hermes.send({ type: "hello", platform: "relay", botId: "" });
      expect(await hermes.next()).not.toMatchObject(mediaCapability);
      await setSelfServeAdmission(gateway, true);
      // Nothing pushes a new descriptor: admission happens at accept time.
      await expect(hermes.next(250)).rejects.toThrow("websocket_frame_timeout");
      expect(await epochRows(gateway)).toEqual([]);
    } finally {
      hermes.close();
    }
    expect(await helloDescriptor(gateway)).toMatchObject(mediaCapability);
  });

  it("refuses a lifecycle that is not ACTIVE", async () => {
    const gateway = await enrollGateway();
    await setSelfServeAdmission(gateway, true);
    await runInDurableObject(gateway.stub, (_instance, state) => {
      state.storage.sql.exec(
        "UPDATE gateway_meta SET state = 'PREPARED' WHERE singleton = 1",
      );
    });
    await callSelfServe(gateway);
    expect(await epochRows(gateway)).toEqual([]);
    expect(await accountLatch(gateway)).toMatchObject([
      { media_proof_required: 0 },
    ]);
  });

  it("refuses a tombstoned gateway", async () => {
    const gateway = await enrollGateway();
    await setSelfServeAdmission(gateway, true);
    const lifecycle = await runInDurableObject(
      gateway.stub,
      (_instance, state) =>
        state.storage.sql
          .exec<Record<string, SqlStorageValue>>(
            "SELECT * FROM gateway_meta WHERE singleton = 1",
          )
          .one(),
    );
    expect(await gateway.stub.purge(gateway.access)).toBe(true);
    await callSelfServe(gateway, lifecycle);
    expect(await epochRows(gateway)).toEqual([]);
  });

  it.each([
    [
      "media_objects",
      `INSERT INTO media_objects (media_id,media_action_id,r2_key,state,
        direction,plaintext_size,encoded_size,physical_attempt_id,
        envelope_key_version,created_at,expires_at,revision)
       VALUES ('m1','a1','k1','PREPARING','app_to_hermes',1,1,'p1',1,1,1,1)`,
    ],
    [
      "media_object_writes",
      `INSERT INTO media_object_writes (write_id,media_id,r2_key,write_kind,
        state,writer_may_exist,qualification_id,lifecycle_revision,
        object_revision,created_at)
       VALUES ('w1','m1','k1','PAYLOAD','PREPARED',0,'q1',1,1,1)`,
    ],
    [
      "media_links",
      `INSERT INTO media_links (media_id,link_kind,link_id,expires_at)
       VALUES ('m1','app_event','l1',1)`,
    ],
    [
      "media_actions",
      `INSERT INTO media_actions (media_action_id,state,device_id,
        device_generation,created_at,expires_at,revision)
       VALUES ('a1','ready','d1','g1',1,1,1)`,
    ],
  ])("refuses a gateway holding a %s row", async (_table, insert) => {
    const gateway = await enrollGateway();
    await setSelfServeAdmission(gateway, true);
    await runInDurableObject(gateway.stub, (_instance, state) => {
      state.storage.sql.exec(insert);
    });
    expect(await helloDescriptor(gateway)).not.toMatchObject(mediaCapability);
    expect(await epochRows(gateway)).toEqual([]);
    expect(await accountLatch(gateway)).toMatchObject([
      { media_proof_required: 0 },
    ]);
  });

  it("refuses a gateway with an orphan media write", async () => {
    const gateway = await enrollGateway();
    await setSelfServeAdmission(gateway, true);
    await runInDurableObject(gateway.stub, (_instance, state) => {
      state.storage.sql.exec(
        `INSERT INTO media_object_writes (write_id,media_id,r2_key,write_kind,
          state,writer_may_exist,qualification_id,lifecycle_revision,
          object_revision,created_at)
         VALUES ('orphan','missing-media','k1','PAYLOAD','PREPARED',1,'q1',1,1,1)`,
      );
      expect(
        state.storage.sql
          .exec<{ count: number }>(
            "SELECT COUNT(*) AS count FROM media_objects",
          )
          .one().count,
      ).toBe(0);
    });
    expect(await helloDescriptor(gateway)).not.toMatchObject(mediaCapability);
    expect(await epochRows(gateway)).toEqual([]);
  });

  it("never backfills a legacy epoch row with a NULL baseline", async () => {
    const gateway = await enrollGateway();
    await setSelfServeAdmission(gateway, true);
    const legacyEpoch = crypto.randomUUID();
    await runInDurableObject(gateway.stub, (_instance, state) => {
      state.storage.sql.exec(
        `INSERT INTO media_admission_epochs (singleton,account_id,
          account_generation,gateway_id,gateway_generation,epoch_id,
          qualification_id,admitted,created_at,inventory_baseline_id)
         VALUES (1,?,?,?,?,?,?,0,1,NULL)`,
        gateway.access.accountId,
        gateway.access.accountGeneration,
        gateway.access.gatewayId,
        gateway.access.gatewayGeneration,
        legacyEpoch,
        QUALIFICATION_ID,
      );
    });
    expect(await helloDescriptor(gateway)).not.toMatchObject(mediaCapability);
    expect(await epochRows(gateway)).toEqual([
      {
        epoch_id: legacyEpoch,
        qualification_id: QUALIFICATION_ID,
        inventory_baseline_id: null,
        admitted: 0,
      },
    ]);
    expect(await accountLatch(gateway)).toMatchObject([
      { media_proof_required: 0 },
    ]);
  });

  it("refuses an account whose inventory baseline is not COMPLETE", async () => {
    const gateway = await enrollGateway();
    await setSelfServeAdmission(gateway, true);
    await runInDurableObject(
      env.RELAY_ACCOUNT.getByName(gateway.accountId),
      (_instance, state) => {
        state.storage.sql.exec(
          "UPDATE inventory_qualification SET state = 'UNKNOWN' WHERE singleton = 1",
        );
      },
    );
    expect(await helloDescriptor(gateway)).not.toMatchObject(mediaCapability);
    expect(await epochRows(gateway)).toEqual([]);
    expect(await accountLatch(gateway)).toMatchObject([
      { media_proof_required: 0 },
    ]);
  });

  it("refuses when private media is disabled, flag on", async () => {
    const gateway = await enrollGateway();
    await runInDurableObject(gateway.stub, (instance) => {
      const instanceEnv = Reflect.get(instance, "env") as Record<
        string,
        unknown
      >;
      Reflect.set(instance, "env", {
        ...instanceEnv,
        HERMES_MEDIA_SELF_SERVE_ADMISSION: "true",
        HERMES_PRIVATE_MEDIA_ENABLED: "false",
      });
    });
    expect(await helloDescriptor(gateway)).not.toMatchObject(mediaCapability);
    expect(await epochRows(gateway)).toEqual([]);
  });

  it("keeps Hermes connected when the account RPC fails", async () => {
    const gateway = await enrollGateway();
    await runInDurableObject(gateway.stub, (instance) => {
      const instanceEnv = Reflect.get(instance, "env") as Record<
        string,
        unknown
      >;
      const accounts = Reflect.get(
        instanceEnv,
        "RELAY_ACCOUNT",
      ) as DurableObjectNamespace<import("../src").RelayAccount>;
      Reflect.set(instance, "env", {
        ...instanceEnv,
        HERMES_MEDIA_SELF_SERVE_ADMISSION: "true",
        RELAY_ACCOUNT: new Proxy(accounts, {
          get(target, property, receiver) {
            if (property !== "getByName") {
              const inherited: unknown = Reflect.get(target, property, receiver);
              return typeof inherited === "function"
                ? inherited.bind(target)
                : inherited;
            }
            return (name: string) =>
              new Proxy(target.getByName(name), {
                get(stub, method, stubReceiver) {
                  if (method === "getMediaIdentity") {
                    return () => Promise.reject(new Error("account_rpc_failed"));
                  }
                  const value: unknown = Reflect.get(stub, method, stubReceiver);
                  return typeof value === "function" ? value.bind(stub) : value;
                },
              });
          },
        }),
      });
    });
    expect(await helloDescriptor(gateway)).not.toMatchObject(mediaCapability);
    expect(await epochRows(gateway)).toEqual([]);
  });

  it("self-serves on the upload path without any socket", async () => {
    const gateway = await enrollGateway();
    await setSelfServeAdmission(gateway, true);
    const uploaded = await uploadStock(gateway);
    expect(uploaded.status).toBe(201);
    expect(await epochRows(gateway)).toEqual([
      {
        epoch_id: expect.any(String),
        qualification_id: QUALIFICATION_ID,
        inventory_baseline_id: BASELINE_ID,
        admitted: 1,
      },
    ]);
  });

  it("keeps an admitted upload usable after the flag is rolled back", async () => {
    const gateway = await enrollGateway();
    expect((await uploadStock(gateway)).status).not.toBe(201);
    await setSelfServeAdmission(gateway, true);
    expect((await uploadStock(gateway)).status).toBe(201);
    const before = await epochRows(gateway);
    expect(before).toHaveLength(1);
    await setSelfServeAdmission(gateway, false);
    expect((await uploadStock(gateway)).status).toBe(201);
    expect(await epochRows(gateway)).toEqual(before.map((row) => ({ ...row, admitted: 1 })));
    expect(await accountLatch(gateway)).toMatchObject([
      { media_proof_required: 1, media_admission_epoch: before[0]!.epoch_id },
    ]);
  });

  it("mints exactly one epoch across reconnects and uploads", async () => {
    const gateway = await enrollGateway();
    await setSelfServeAdmission(gateway, true);
    expect(await helloDescriptor(gateway)).toMatchObject(mediaCapability);
    const first = await epochRows(gateway);
    expect(first).toHaveLength(1);
    expect((await uploadStock(gateway)).status).toBe(201);
    expect(await helloDescriptor(gateway)).toMatchObject(mediaCapability);
    const rows = await epochRows(gateway);
    expect(rows).toHaveLength(1);
    expect(rows[0]!.epoch_id).toBe(first[0]!.epoch_id);
    expect(await accountLatch(gateway)).toEqual([
      {
        media_proof_required: 1,
        media_admission_epoch: first[0]!.epoch_id,
        media_qualification_id: QUALIFICATION_ID,
      },
    ]);
  });

  it("parks the terminal purge on inventory_unqualified with the flag off", async () => {
    const gateway = await enrollGateway();
    const response = await postTerminal(gateway.accountId, crypto.randomUUID());
    expect(response.status).toBe(202);
    expect(await response.json()).toMatchObject({
      state: "PURGING",
      verified: false,
      pending_reason: "inventory_unqualified",
    });
  });

  it("completes the terminal purge by local adoption with the flag on", async () => {
    const gateway = await enrollGateway();
    await setSelfServeAdmission(gateway, true);
    const account = env.RELAY_ACCOUNT.getByName(gateway.accountId);
    const proofs = await runInDurableObject(account, (_instance, state) =>
      state.storage.sql
        .exec<{ terminal_gateway_proof_json: string | null }>(
          "SELECT terminal_gateway_proof_json FROM reservations WHERE gateway_id = ?",
          gateway.gatewayId,
        )
        .toArray(),
    );
    expect(proofs).toEqual([{ terminal_gateway_proof_json: null }]);
    const response = await postTerminal(gateway.accountId, crypto.randomUUID());
    expect(response.status).toBe(200);
    expect(await response.json()).toMatchObject({
      state: "COMPLETED",
      verified: true,
    });
    const saved = await runInDurableObject(account, (_instance, state) =>
      state.storage.sql
        .exec<{ child_snapshots_json: string | null }>(
          "SELECT child_snapshots_json FROM terminal_account_deletions WHERE singleton = 1",
        )
        .one(),
    );
    expect(saved.child_snapshots_json).not.toBeNull();
    const snapshots = JSON.parse(saved.child_snapshots_json!) as {
      type: string;
      gatewayProof?: { mediaAbsence?: { type?: string } };
    }[];
    const gatewaySnapshot = snapshots.find((entry) => entry.type === "gateway");
    expect(gatewaySnapshot?.gatewayProof?.mediaAbsence?.type).toBe(
      "never_admitted",
    );
  });

  it("refuses to latch a reservation whose expired cleanup is in flight",
    async () => {
      const gateway = await enrollGateway();
      await setSelfServeAdmission(gateway, true);
      const account = env.RELAY_ACCOUNT.getByName(gateway.accountId);
      const token = await runInDurableObject(account, (_instance, state) => {
        state.storage.sql.exec(
          `UPDATE reservations SET state = 'EXPIRED', expires_at = 0,
             cleanup_next_at = 0
           WHERE gateway_id = ?`,
          gateway.gatewayId,
        );
        return state.storage.sql
          .exec<{ token_do_id: string }>(
            "SELECT token_do_id FROM reservations WHERE gateway_id = ?",
            gateway.gatewayId,
          )
          .one().token_do_id;
      });
      expect(await accountLatch(gateway)).toMatchObject([
        { media_proof_required: 0 },
      ]);

      // Suspend the cleanup mid-flight, with the account's input gate open —
      // exactly the window in which it has already attested "no latch" to the
      // gateway but the gateway has not answered yet.
      const tokenStub = env.ENROLLMENT_TOKEN.get(
        env.ENROLLMENT_TOKEN.idFromString(token),
      );
      await tokenStub.testArmExpiredCleanupBarrier();
      const cleanup = runDurableObjectAlarm(account);
      await tokenStub.testWaitForExpiredCleanupBarrier();

      // Latching now would leave the account expecting an epoch the gateway
      // was told did not exist: permanently unmatchable, account undeletable.
      expect(
        await account.recordMediaAdmission({
          ...gateway.access,
          mediaAdmissionEpoch: crypto.randomUUID(),
          qualificationId: QUALIFICATION_ID,
          inventoryBaselineId: BASELINE_ID,
        }),
      ).toBe(false);
      expect(await accountLatch(gateway)).toMatchObject([
        { media_proof_required: 0, media_admission_epoch: null },
      ]);

      await tokenStub.testReleaseExpiredCleanupBarrierWithFailure();
      expect(await cleanup).toBe(true);
      // Whatever the cleanup did, it can never have erased under a foreign
      // epoch: the account never acquired one.
      expect(await accountLatch(gateway)).toMatchObject([
        { media_proof_required: 0, media_admission_epoch: null },
      ]);
    });

  it("never latches the account from the ordinary expired-token cleanup", async () => {
    const gateway = await enrollGateway();
    await setSelfServeAdmission(gateway, true);
    const account = env.RELAY_ACCOUNT.getByName(gateway.accountId);
    await runInDurableObject(account, (_instance, state) => {
      state.storage.sql.exec(
        `UPDATE reservations SET state = 'EXPIRED', expires_at = 0,
           cleanup_next_at = 0
         WHERE gateway_id = ?`,
        gateway.gatewayId,
      );
    });
    expect(await runDurableObjectAlarm(account)).toBe(true);
    // The adoption ran on this path: the gateway carries a local, account-free
    // `never_admitted` proof.
    const tombstoned = await runInDurableObject(gateway.stub, (_instance, state) =>
      state.storage.sql
        .exec<{ terminal_proof_json: string | null }>(
          "SELECT terminal_proof_json FROM gateway_tombstones WHERE singleton = 1",
        )
        .one(),
    );
    expect(
      JSON.parse(tombstoned.terminal_proof_json!) as {
        outcome: string;
        mediaAbsence: { type: string };
      },
    ).toMatchObject({
      outcome: "VERIFIED",
      mediaAbsence: { type: "never_admitted" },
    });
    // A latch here would make `removeOrdinaryPreparedReservation` abort on the
    // `account_blocks_weak_media_reservation_delete` trigger, forever. There is
    // none, and since bead chatapp-yoxm.16 the cleanup disposes of the row
    // itself once the gateway's own proof says it is erased — it used to end
    // CANCELLED and stay resident for ever. Either way the account is unlatched,
    // which is what this test pins.
    expect(await accountLatch(gateway)).toEqual([]);
    // The reservation must still be removable: `account_blocks_weak_media_
    // reservation_delete` only aborts when the adoption latched the account.
    await runInDurableObject(account, (_instance, state) => {
      expect(() =>
        state.storage.sql.exec(
          "DELETE FROM reservations WHERE gateway_id = ?",
          gateway.gatewayId,
        )
      ).not.toThrow();
    });
    expect(await accountLatch(gateway)).toEqual([]);
  });
});
