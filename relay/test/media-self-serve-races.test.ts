// SPDX-License-Identifier: MIT
/**
 * PR11b races. Self-serve admission runs on a path that can be entered twice
 * concurrently and that can lose its reply, and it must never weaken PR11a's
 * refusal to delete a gateway that holds media.
 */
import {
  env,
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

async function upgrade(gateway: EnrolledGateway): Promise<Response> {
  const token = await hermesAuthToken(gateway.gatewayId, gateway.secret);
  return SELF.fetch("https://relay.test/relay", {
    headers: { upgrade: "websocket", authorization: `Bearer ${token}` },
  });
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

describe("self-serve media admission races", () => {
  it("keeps one epoch when two accepts admit at once", async () => {
    const gateway = await enrollGateway();
    await setSelfServeAdmission(gateway, true);
    const responses = await Promise.all([upgrade(gateway), upgrade(gateway)]);
    for (const response of responses) {
      expect(response.status).toBe(101);
      response.webSocket?.accept();
      response.webSocket?.close(1000, "test_done");
    }
    const rows = await epochRows(gateway);
    expect(rows).toHaveLength(1);
    expect(await accountLatch(gateway)).toEqual([
      {
        media_proof_required: 1,
        media_admission_epoch: rows[0]!.epoch_id,
        media_qualification_id: QUALIFICATION_ID,
      },
    ]);
  });

  it("adopts the account's epoch after a lost qualification reply", async () => {
    const gateway = await enrollGateway();
    await setSelfServeAdmission(gateway, true);
    expect(await helloDescriptor(gateway)).toMatchObject(mediaCapability);
    const latched = await accountLatch(gateway);
    expect(latched).toMatchObject([{ media_proof_required: 1 }]);
    const accountEpoch = latched[0]!.media_admission_epoch;
    expect(accountEpoch).not.toBeNull();
    // The reply was lost: the account is latched forever, the gateway is not.
    await runInDurableObject(gateway.stub, (_instance, state) => {
      state.storage.sql.exec("DELETE FROM media_admission_epochs");
    });
    expect(await epochRows(gateway)).toEqual([]);

    expect(await helloDescriptor(gateway)).toMatchObject(mediaCapability);
    const rows = await epochRows(gateway);
    expect(rows).toHaveLength(1);
    expect(rows[0]!.epoch_id).toBe(accountEpoch);
    expect(await accountLatch(gateway)).toMatchObject([
      { media_admission_epoch: accountEpoch },
    ]);
  });

  it("refuses admission once the ordinary account purge has begun", async () => {
    const gateway = await enrollGateway();
    await setSelfServeAdmission(gateway, true);
    // `beginDeletion` flips the account to DELETING, after which
    // `recordMediaAdmissionAdmitted`'s exact-active-meta check refuses.
    await env.RELAY_ACCOUNT.getByName(gateway.accountId).beginDeletion(
      gateway.accountId,
      gateway.access.accountGeneration,
    );
    expect(await helloDescriptor(gateway)).not.toMatchObject(mediaCapability);
    expect(await epochRows(gateway)).toEqual([]);
    expect(await accountLatch(gateway)).toMatchObject([
      { media_proof_required: 0 },
    ]);
    const purge = await SELF.fetch("https://relay.test/v1/relay/account", {
      method: "DELETE",
      headers: {
        authorization: `Bearer test-account:${gateway.accountId}`,
        "if-match": `"${gateway.access.accountGeneration}"`,
      },
    });
    expect(purge.status).toBe(204);
  });

  it("keeps PR11a's ordinary purge refusal after an admission", async () => {
    const gateway = await enrollGateway();
    expect(await gateway.stub.ordinaryPurgePreflight(gateway.access)).toBe(
      "clear",
    );
    await setSelfServeAdmission(gateway, true);
    expect(await helloDescriptor(gateway)).toMatchObject(mediaCapability);
    expect(await gateway.stub.ordinaryPurgePreflight(gateway.access)).toBe(
      "media_proof_required",
    );
    expect(await gateway.stub.purge(gateway.access)).toBe(false);
  });

  it("answers hello promptly while the account is held at a barrier", async () => {
    const gateway = await enrollGateway();
    await setSelfServeAdmission(gateway, true);
    const hermes = await connectHermes(gateway.gatewayId, gateway.secret);
    try {
      hermes.send({ type: "hello", platform: "relay", botId: "" });
      expect(await hermes.next()).toMatchObject(mediaCapability);
      await env.RELAY_ACCOUNT.getByName(gateway.accountId)
        .testArmMediaQualificationBarrier("recorded");
      // A second hello on the attached socket must not take an account RPC.
      hermes.send({ type: "hello", platform: "relay", botId: "" });
      expect(await hermes.next()).toMatchObject(mediaCapability);
    } finally {
      await env.RELAY_ACCOUNT.getByName(gateway.accountId)
        .testReleaseMediaQualificationBarrier();
      hermes.close();
    }
  });
});
