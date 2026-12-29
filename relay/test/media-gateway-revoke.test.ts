// SPDX-License-Identifier: MIT
import {
  env,
  evictDurableObject,
  runInDurableObject,
  SELF,
} from "cloudflare:test";
import { describe, expect, it } from "vitest";
import { createRelayWorker } from "../src/index";
import { isUuid, parseBearer, type AccountVerifier } from "../src/auth";
import type {
  ActivationFence,
  OrdinaryGatewayRevokeResult,
} from "../src/relay-account";
import type {
  TerminalDirectoryProof,
  TerminalGatewayProof,
} from "../src/terminal-account-purge";
import {
  type EnrolledGateway,
  enrollGateway,
  hermesAuthToken,
  qualifyMediaGateway,
  setSelfServeAdmission,
} from "./helpers";

const deletionToken = "fake-test-relay-deletion-token";
let requestSequence = 1;

/** The four seams the proof-carrying revoke adds. Named as a literal union so
 * a rename of a `DeletionFailureStep` member fails the typecheck here. */
type RevokeFailureStep =
  | "gateway_terminal_proof"
  | "directory_terminal_proof"
  | "record_gateway_proof"
  | "revoke_invalidate_token";

const verifier: AccountVerifier = async (request) => {
  const bearer = parseBearer(request.headers.get("authorization"));
  const scoped = /^test-account:([0-9a-f-]{36})$/i.exec(bearer ?? "")?.[1];
  return scoped !== undefined && isUuid(scoped)
    ? { ok: true, account: { accountId: scoped } }
    : { ok: false, status: 401, code: "unauthorized" };
};

/** The revoke runs through the real worker rather than `SELF` so a test can
 * inject a failure after an individual step without a shared test header. */
function revoke(
  gateway: EnrolledGateway,
  failAfter?: RevokeFailureStep,
): Promise<Response> {
  return createRelayWorker(verifier, {
    deletionFailureAfter: () => failAfter,
  }).fetch(
    new Request(`https://relay.test/v1/relay/gateways/${gateway.gatewayId}`, {
      method: "DELETE",
      headers: { authorization: `Bearer test-account:${gateway.accountId}` },
    }),
    env,
  );
}

function deleteAccount(
  accountId: string,
  generation: string,
): Promise<Response> {
  return SELF.fetch("https://relay.test/v1/relay/account", {
    method: "DELETE",
    headers: {
      authorization: `Bearer test-account:${accountId}`,
      "if-match": `"${generation}"`,
    },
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
      headers: new Headers({
        authorization: `Bearer ${deletionToken}`,
        "cf-connecting-ip": `192.0.2.${requestSequence++}`,
        "content-type": "application/json",
      }),
      body: JSON.stringify({ operation_id: operationId }),
    },
  );
}

function actualMediaBucket(): R2Bucket {
  const bucket = Reflect.get(env, "HERMES_MEDIA_BUCKET");
  if (bucket === null || typeof bucket !== "object") {
    throw new Error("test_media_bucket_missing");
  }
  return bucket as R2Bucket;
}

function accountStub(
  accountId: string,
): DurableObjectStub<import("../src").RelayAccount> {
  return env.RELAY_ACCOUNT.getByName(accountId);
}

async function fenceOf(gateway: EnrolledGateway): Promise<ActivationFence> {
  const fence = await accountStub(gateway.accountId).getGatewayForDeletion(
    gateway.accountId,
    gateway.gatewayId,
  );
  if (fence === null) throw new Error("test_fence_missing");
  return fence;
}

interface ReservationSnapshot extends Record<string, SqlStorageValue> {
  activation_id: string | null;
  gateway_id: string | null;
  media_proof_required: number;
  media_admission_epoch: string | null;
  media_qualification_id: string | null;
  terminal_gateway_verified: number;
  terminal_gateway_proof_json: string | null;
  terminal_directory_proof_json: string | null;
}

async function reservations(accountId: string): Promise<ReservationSnapshot[]> {
  return runInDurableObject(accountStub(accountId), (_instance, state) =>
    state.storage.sql
      .exec<ReservationSnapshot>(
        `SELECT activation_id, gateway_id, media_proof_required,
                media_admission_epoch, media_qualification_id,
                terminal_gateway_verified, terminal_gateway_proof_json,
                terminal_directory_proof_json
         FROM reservations ORDER BY created_at`,
      )
      .toArray());
}

interface TombstoneRow extends Record<string, SqlStorageValue> {
  operation_id: string | null;
  terminal_proof_json: string | null;
}

async function gatewayTombstone(
  gateway: EnrolledGateway,
): Promise<TombstoneRow | null> {
  return runInDurableObject(gateway.stub, (_instance, state) => {
    const present = state.storage.sql
      .exec<{ count: number }>(
        `SELECT COUNT(*) AS count FROM sqlite_master
         WHERE type='table' AND name='gateway_tombstones'`,
      )
      .one().count;
    if (present === 0) return null;
    return state.storage.sql
      .exec<TombstoneRow>(
        "SELECT operation_id, terminal_proof_json FROM gateway_tombstones WHERE singleton=1",
      )
      .toArray()[0] ?? null;
  });
}

async function storedGatewayProof(
  gateway: EnrolledGateway,
): Promise<TerminalGatewayProof> {
  const row = await gatewayTombstone(gateway);
  if (row?.terminal_proof_json == null) {
    throw new Error("test_terminal_proof_missing");
  }
  return JSON.parse(row.terminal_proof_json) as TerminalGatewayProof;
}

interface DirectoryRecordShape {
  state: string;
  operationId?: string | null;
}

async function directoryRecord(
  gatewayId: string,
): Promise<DirectoryRecordShape | undefined> {
  return runInDurableObject(
    env.GATEWAY_DIRECTORY.getByName(gatewayId),
    (_instance, state) => state.storage.get<DirectoryRecordShape>("directory"),
  );
}

async function tokenState(fence: ActivationFence): Promise<string> {
  const token = env.ENROLLMENT_TOKEN.get(
    env.ENROLLMENT_TOKEN.idFromString(fence.tokenDoId),
  );
  return (await token.inspect()).state;
}

async function mediaTableCount(
  gateway: EnrolledGateway,
  table: string,
): Promise<number> {
  return runInDurableObject(gateway.stub, (_instance, state) => {
    const present = state.storage.sql
      .exec<{ count: number }>(
        `SELECT COUNT(*) AS count FROM sqlite_master
         WHERE type='table' AND name=?`,
        table,
      )
      .one().count;
    if (present === 0) return 0;
    return state.storage.sql
      .exec<{ count: number }>(`SELECT COUNT(*) AS count FROM ${table}`)
      .one().count;
  });
}

interface RevokedExpectation {
  absenceType: "never_admitted" | "qualified_inventory";
  /** A directory already tombstoned by the ordinary path keeps its `null`
   * operation id: `purgeTerminal` answers VERIFIED from the existing strong
   * tombstone and never rewrites the record. */
  directoryOperationId?: string | null;
}

/** Everything test 1 pins about a completed revoke. */
async function expectFullyRevoked(
  gateway: EnrolledGateway,
  fence: ActivationFence,
  expected: RevokedExpectation,
): Promise<void> {
  const tombstone = await gatewayTombstone(gateway);
  expect(tombstone?.operation_id).toBe(fence.activationId);
  const proof = await storedGatewayProof(gateway);
  expect(proof.outcome).toBe("VERIFIED");
  expect(proof.payloadAbsent).toBe(true);
  expect(proof.mediaAbsence?.type).toBe(expected.absenceType);
  expect(await directoryRecord(gateway.gatewayId)).toMatchObject({
    state: "TOMBSTONED",
    operationId: expected.directoryOperationId === undefined
      ? fence.activationId
      : expected.directoryOperationId,
  });
  expect(await reservations(gateway.accountId)).toEqual([]);
  expect(await tokenState(fence)).toBe("INVALIDATED");
  expect(await mediaTableCount(gateway, "media_admission_epochs")).toBe(0);
}


/** The gateway's own epoch row, or null. */
async function epochRow(
  gateway: EnrolledGateway,
): Promise<{ epoch_id: string; qualification_id: string } | null> {
  return runInDurableObject(gateway.stub, (_instance, state) => {
    const present = state.storage.sql
      .exec<{ count: number }>(
        `SELECT COUNT(*) AS count FROM sqlite_master
         WHERE type='table' AND name='media_admission_epochs'`,
      )
      .one().count;
    if (present === 0) return null;
    return state.storage.sql
      .exec<{ epoch_id: string; qualification_id: string }>(
        "SELECT epoch_id, qualification_id FROM media_admission_epochs WHERE singleton=1",
      )
      .toArray()[0] ?? null;
  });
}

/** The lost-reply state PR11b can produce: the ACCOUNT is latched with an
 * epoch the GATEWAY never managed to write locally. */
async function loseGatewayEpochReply(gateway: EnrolledGateway): Promise<string> {
  const latched = (await reservations(gateway.accountId))[0]
    ?.media_admission_epoch;
  if (latched === null || latched === undefined) {
    throw new Error("test_account_not_latched");
  }
  await runInDurableObject(gateway.stub, (_instance, state) => {
    state.storage.sql.exec("DELETE FROM media_admission_epochs");
  });
  expect(await epochRow(gateway)).toBeNull();
  return latched;
}

/** Everything a refusal must leave byte-identical. */
async function mediaSurface(gateway: EnrolledGateway): Promise<unknown> {
  const tables = await runInDurableObject(gateway.stub, (_instance, state) => ({
    objects: state.storage.sql
      .exec("SELECT * FROM media_objects ORDER BY media_id").toArray(),
    writes: state.storage.sql
      .exec("SELECT * FROM media_object_writes ORDER BY write_id").toArray(),
    links: state.storage.sql
      .exec("SELECT * FROM media_links ORDER BY media_id").toArray(),
    actions: state.storage.sql
      .exec("SELECT * FROM media_actions ORDER BY media_action_id").toArray(),
  }));
  const listed = await actualMediaBucket().list();
  const objects = await Promise.all(
    listed.objects.map(async (object) => {
      const head = await actualMediaBucket().head(object.key);
      return { key: object.key, etag: head?.etag ?? null, size: head?.size ?? null };
    }),
  );
  return { tables, objects };
}

/** One Hermes-side media upload: the shortest real path to an R2 payload that
 * a terminal proof must fence and erase. */
async function uploadStock(
  gateway: EnrolledGateway,
): Promise<{ mediaId: string; r2Key: string }> {
  const token = await hermesAuthToken(gateway.gatewayId, gateway.secret);
  const body = new TextEncoder().encode("revoke media bytes");
  const response = await SELF.fetch("https://relay.test/relay/media", {
    method: "POST",
    headers: {
      authorization: `Bearer ${token}`,
      "content-type": "application/octet-stream",
      "content-length": String(body.byteLength),
      "x-media-filename": "revoke.bin",
    },
    body,
  });
  expect(response.status).toBe(201);
  const uploaded = await response.json<{ id: string }>();
  const r2Key = await runInDurableObject(gateway.stub, (_instance, state) =>
    state.storage.sql
      .exec<{ r2_key: string }>(
        "SELECT r2_key FROM media_objects WHERE media_id=?",
        uploaded.id,
      )
      .one().r2_key);
  return { mediaId: uploaded.id, r2Key };
}

/** A structurally complete pair of child proofs for `fence`, as the two DOs
 * would mint them. Used only where the account RPC itself is under test. */
function handcraftedProofs(
  fence: ActivationFence,
  mediaAdmissionEpoch: string,
  qualificationId: string,
): { directoryProof: TerminalDirectoryProof; gatewayProof: TerminalGatewayProof } {
  const access = {
    accountId: fence.accountId,
    accountGeneration: fence.accountGeneration,
    gatewayId: fence.gatewayId,
    gatewayGeneration: fence.gatewayGeneration,
  };
  return {
    directoryProof: {
      ...access,
      childProofVersion: 1,
      proofKind: "directory_tombstone",
      operationId: fence.activationId,
      currentOperationId: fence.activationId,
      originalCleanupOperationId: fence.activationId,
      outcome: "VERIFIED",
      directoryTombstoned: true,
    },
    gatewayProof: {
      ...access,
      childProofVersion: 1,
      proofKind: "gateway_payload",
      operationId: fence.activationId,
      currentOperationId: fence.activationId,
      originalCleanupOperationId: fence.activationId,
      outcome: "VERIFIED",
      payloadAbsent: true,
      mediaAbsence: {
        type: "never_admitted",
        mediaAdmissionEpoch,
        qualificationId,
      },
    },
  };
}

describe("proof-carrying single-gateway revoke", () => {
  it("revokes an admitted gateway that holds no media objects", async () => {
    const gateway = await enrollGateway();
    await qualifyMediaGateway(gateway);
    const fence = await fenceOf(gateway);
    expect((await reservations(gateway.accountId))[0]?.media_proof_required)
      .toBe(1);

    const response = await revoke(gateway);
    expect(response.status).toBe(204);
    expect(await response.text()).toBe("");
    await expectFullyRevoked(gateway, fence, {
      absenceType: "never_admitted",
    });
  });

  it("erases the R2 payload of an admitted gateway that holds media", async () => {
    const gateway = await enrollGateway();
    await qualifyMediaGateway(gateway);
    const media = await uploadStock(gateway);
    const before = await actualMediaBucket().head(media.r2Key);
    expect(before).not.toBeNull();
    const fence = await fenceOf(gateway);

    expect((await revoke(gateway)).status).toBe(204);
    // The payload bytes are physically replaced before the tombstone is
    // written. What survives at the key is the retained terminal marker the
    // proof counts, not the payload: a settled chain keeps its evidence
    // object, so `head` is NOT null here and must not be asserted as such.
    const after = await actualMediaBucket().head(media.r2Key);
    expect(after).not.toBeNull();
    expect(after?.etag).not.toBe(before?.etag);
    expect(after?.size).toBeLessThan(before?.size ?? 0);
    const proof = await storedGatewayProof(gateway);
    expect(proof.mediaAbsence).toMatchObject({
      type: "qualified_inventory",
      payloadObjectCount: 0,
      unresolvedWriterCount: 0,
      unresolvedControlCount: 0,
      retainedMarkerCount: 1,
      matchedMarkerCount: 1,
    });
    for (const table of ["media_objects", "media_object_writes", "media_links"]) {
      expect(await mediaTableCount(gateway, table)).toBe(0);
    }
    await expectFullyRevoked(gateway, fence, {
      absenceType: "qualified_inventory",
    });
  });

  it("leaves the account ordinarily deletable after a revoke", async () => {
    const accountId = crypto.randomUUID();
    const gateway = await enrollGateway(accountId);
    await qualifyMediaGateway(gateway);
    expect((await revoke(gateway)).status).toBe(204);

    // A reservation that merely got `gateway_terminal = 1` would still carry
    // the sticky latch and `finishDeletion` would refuse for ever.
    const purged = await deleteAccount(
      accountId,
      gateway.access.accountGeneration,
    );
    expect(purged.status).toBe(204);
    expect(await accountStub(accountId).inspect(accountId)).toEqual({
      gateways: 0,
      pending: 0,
      deleting: false,
    });
    expect(await accountStub(accountId).getIssuanceLifecycle(accountId))
      .toMatchObject({ state: "DELETED" });
  });

  it("converges on 204 when the revoke is retried", async () => {
    const gateway = await enrollGateway();
    await qualifyMediaGateway(gateway);
    const fence = await fenceOf(gateway);
    expect((await revoke(gateway)).status).toBe(204);
    const settled = {
      tombstone: await gatewayTombstone(gateway),
      directory: await directoryRecord(gateway.gatewayId),
      reservations: await reservations(gateway.accountId),
      token: await tokenState(fence),
    };

    expect((await revoke(gateway)).status).toBe(204);
    expect({
      tombstone: await gatewayTombstone(gateway),
      directory: await directoryRecord(gateway.gatewayId),
      reservations: await reservations(gateway.accountId),
      token: await tokenState(fence),
    }).toEqual(settled);
  });

  // An injected failure leaves earlier steps applied, so each seam owns a
  // fresh gateway and the normal per-test deadline.
  it.each([
    "invalidate_token",
    "mark_token_terminal",
    "tombstone_directory",
    "purge_gateway",
    "mark_gateway_terminal",
  ] as const)("keeps the ordinary unqualified revoke seam: %s", async (step) => {
    const victim = await enrollGateway();
    const injected = await createRelayWorker(verifier, {
      deletionFailureAfter: () => step,
    }).fetch(
      new Request(
        `https://relay.test/v1/relay/gateways/${victim.gatewayId}`,
        {
          method: "DELETE",
          headers: {
            authorization: `Bearer test-account:${victim.accountId}`,
          },
        },
      ),
      env,
    );
    expect(injected.status).toBe(503);
    // The new branch never runs for an unqualified gateway: no proof is
    // minted and no operation id is stamped anywhere.
    expect((await gatewayTombstone(victim))?.terminal_proof_json ?? null)
      .toBeNull();
    expect((await gatewayTombstone(victim))?.operation_id ?? null).toBeNull();
  });

  it("keeps the ordinary path for a gateway that never qualified", async () => {
    const gateway = await enrollGateway();
    const fence = await fenceOf(gateway);
    expect((await revoke(gateway)).status).toBe(204);
    expect(await gatewayTombstone(gateway)).toMatchObject({
      operation_id: null,
      terminal_proof_json: null,
    });
    expect(await directoryRecord(gateway.gatewayId)).toMatchObject({
      state: "TOMBSTONED",
      operationId: null,
    });
    expect(await tokenState(fence)).toBe("INVALIDATED");
    expect((await revoke(gateway)).status).toBe(204);
  });

  it("heals a gateway bricked by the pre-PR11a delete order", async () => {
    const gateway = await enrollGateway();
    await qualifyMediaGateway(gateway);
    const fence = await fenceOf(gateway);
    const token = env.ENROLLMENT_TOKEN.get(
      env.ENROLLMENT_TOKEN.idFromString(fence.tokenDoId),
    );

    // Exactly the pre-PR11a bricking: the token invalidation tombstones the
    // directory and then fails at the ordinary gateway purge.
    expect(await token.invalidate(fence)).toBe(false);
    expect(await tokenState(fence)).toBe("INVALIDATED");
    expect(await directoryRecord(gateway.gatewayId)).toMatchObject({
      state: "TOMBSTONED",
    });
    expect(await mediaTableCount(gateway, "media_admission_epochs")).toBe(1);
    expect((await reservations(gateway.accountId))[0]?.media_proof_required)
      .toBe(1);
    expect(await gatewayTombstone(gateway)).toBeNull();

    expect((await revoke(gateway)).status).toBe(204);
    // The directory keeps the ordinary tombstone's null operation id: the
    // terminal call answers VERIFIED from the existing strong tombstone.
    await expectFullyRevoked(gateway, fence, {
      absenceType: "never_admitted",
      directoryOperationId: null,
    });
  });

  it("converges on 204 from a crash after any single step", async () => {
    for (
      const step of [
        "gateway_terminal_proof",
        "directory_terminal_proof",
        "record_gateway_proof",
        "revoke_invalidate_token",
      ] as const
    ) {
      const gateway = await enrollGateway();
      await qualifyMediaGateway(gateway);
      const fence = await fenceOf(gateway);

      expect((await revoke(gateway, step)).status).toBe(503);
      if (step === "gateway_terminal_proof") {
        // The directory must still be usable until the proof exists: this is
        // the PR11a bricking window, and it must stay closed.
        expect(await directoryRecord(gateway.gatewayId))
          .toMatchObject({ state: "ACTIVE" });
      }
      // The gateway is never left unusable with its data still present.
      expect(await mediaTableCount(gateway, "media_admission_epochs")).toBe(0);

      expect((await revoke(gateway)).status).toBe(204);
      // Every seam converges on the same end state, token included: the
      // reservation survives the proof recording, so a retry re-enters the
      // proof path instead of short-circuiting past the token.
      await expectFullyRevoked(gateway, fence, {
        absenceType: "never_admitted",
      });
    }
  });

  it("refuses an unqualifiable gateway without touching anything", async () => {
    const gateway = await enrollGateway();
    await qualifyMediaGateway(gateway);
    await uploadStock(gateway);
    const fence = await fenceOf(gateway);
    // An unresolved payload writer: `prepareTerminalMediaProof` rejects it
    // before it fences or erases a single object.
    await runInDurableObject(gateway.stub, (_instance, state) => {
      const changed = state.storage.sql.exec(
        `UPDATE media_object_writes SET state='WRITE_UNKNOWN', writer_may_exist=1
         WHERE write_kind IN ('PAYLOAD','ROTATION_PAYLOAD')`,
      );
      changed.toArray();
      if (changed.rowsWritten === 0) throw new Error("test_no_payload_write");
    });

    const refused = await revoke(gateway);
    expect(refused.status).toBe(409);
    expect(await refused.json()).toEqual({ error: "media_proof_required" });
    expect(await directoryRecord(gateway.gatewayId))
      .toMatchObject({ state: "ACTIVE" });
    expect(await tokenState(fence)).not.toBe("INVALIDATED");
    expect(await gatewayTombstone(gateway)).toBeNull();
    expect(await gateway.stub.getStatus(gateway.access))
      .toMatchObject({ gatewayId: gateway.gatewayId });
    expect((await reservations(gateway.accountId))[0]?.gateway_id)
      .toBe(gateway.gatewayId);
  });

  it("yields to an account terminal purge already in flight", async () => {
    const accountId = crypto.randomUUID();
    const gateway = await enrollGateway(accountId);
    await qualifyMediaGateway(gateway);
    const fence = await fenceOf(gateway);
    const epoch = (await reservations(accountId))[0];
    const operationId = crypto.randomUUID();
    expect((await postTerminal(accountId, operationId)).status).toBe(200);

    const proofs = handcraftedProofs(
      fence,
      epoch?.media_admission_epoch ?? "",
      epoch?.media_qualification_id ?? "",
    );
    // The account fence is checked before identity, proofs or any write, so a
    // racing single-gateway revoke can never touch a terminal reservation.
    expect(
      await accountStub(accountId).recordOrdinaryGatewayRevoke({
        fence,
        ...proofs,
      }),
    ).toBe<OrdinaryGatewayRevokeResult>("TERMINAL_FENCED");
    // Over HTTP the request never even reaches the gateway lookup: a
    // terminally deleted account is refused at the lifecycle gate.
    const refused = await revoke(gateway);
    expect(refused.status).toBe(409);
    expect(await refused.json()).toEqual({ error: "account_deleted" });

    const status = await accountStub(accountId).readTerminalPurge({
      accountId,
      operationId,
    });
    expect(status).toMatchObject({ operationId, verified: true });
  });

  /** Tombstones the gateway for real and returns the two committed proofs,
   * both branded with this fence's activation id. Nothing handcrafted: the
   * account now checks an offered proof against the gateway's own tombstone,
   * so a fixture that never purged anything is refused — correctly. */
  async function reallyPurge(
    gateway: EnrolledGateway,
    fence: ActivationFence,
    expectedMedia: { mediaAdmissionEpoch: string; qualificationId: string },
  ): Promise<{
    directoryProof: TerminalDirectoryProof;
    gatewayProof: TerminalGatewayProof;
  }> {
    const access = {
      accountId: fence.accountId,
      accountGeneration: fence.accountGeneration,
      gatewayId: fence.gatewayId,
      gatewayGeneration: fence.gatewayGeneration,
    };
    const gatewayProof = await gateway.stub.purgeTerminal({
      ...access,
      operationId: fence.activationId,
      deadlineAt: Date.now() + 5_000,
      expectedMedia,
    });
    const directoryProof = await env.GATEWAY_DIRECTORY
      .getByName(fence.gatewayId)
      .purgeTerminal({
        ...access,
        operationId: fence.activationId,
        deadlineAt: Date.now() + 5_000,
      });
    expect(gatewayProof.outcome).toBe("VERIFIED");
    expect(directoryProof.outcome).toBe("VERIFIED");
    return { directoryProof, gatewayProof };
  }

  it("records a verification only for a gateway that was really erased",
    async () => {
      const gateway = await enrollGateway();
      await qualifyMediaGateway(gateway);
      const fence = await fenceOf(gateway);
      const row = (await reservations(gateway.accountId))[0];
      const epoch = row?.media_admission_epoch ?? "";
      const qualificationId = row?.media_qualification_id ?? "";
      expect(isUuid(epoch)).toBe(true);

      // A perfectly well-formed proof for a gateway that was never purged.
      // Shape is not evidence: the account checks the gateway's tombstone.
      expect(
        await accountStub(gateway.accountId).recordOrdinaryGatewayRevoke({
          fence,
          ...handcraftedProofs(fence, epoch, qualificationId),
        }),
      ).toBe<OrdinaryGatewayRevokeResult>("MISMATCH");
      expect(await reservations(gateway.accountId)).toEqual([row]);
      expect(await gatewayTombstone(gateway)).toBeNull();

      // The same call with the gateway's own committed proofs is accepted.
      const proofs = await reallyPurge(gateway, fence, {
        mediaAdmissionEpoch: epoch,
        qualificationId,
      });
      expect(
        await accountStub(gateway.accountId).recordOrdinaryGatewayRevoke({
          fence,
          ...proofs,
        }),
      ).toBe<OrdinaryGatewayRevokeResult>("RECORDED");
      // Recorded, not deleted: the row survives until the token is invalidated.
      expect(await reservations(gateway.accountId)).toEqual([{
        ...row,
        terminal_gateway_verified: 1,
        terminal_directory_proof_json: expect.any(String),
        terminal_gateway_proof_json: expect.any(String),
      }]);
    });

  it("refuses a gateway proof minted for another media admission", async () => {
    const gateway = await enrollGateway();
    await qualifyMediaGateway(gateway);
    const fence = await fenceOf(gateway);
    const row = (await reservations(gateway.accountId))[0];
    const epoch = row?.media_admission_epoch ?? "";
    const qualificationId = row?.media_qualification_id ?? "";
    expect(isUuid(epoch)).toBe(true);
    await reallyPurge(gateway, fence, {
      mediaAdmissionEpoch: epoch,
      qualificationId,
    });

    // Re-brand the gateway's COMMITTED proof to a foreign admission epoch, so
    // the committed-evidence check passes and only the reservation
    // cross-check can refuse. This is the state FIX 1 exists to prevent; the
    // account must still never accept it.
    const foreign = crypto.randomUUID();
    await runInDurableObject(gateway.stub, (_instance, state) => {
      const stored = state.storage.sql
        .exec<{ terminal_proof_json: string }>(
          "SELECT terminal_proof_json FROM gateway_tombstones WHERE singleton=1",
        )
        .one();
      const proof = JSON.parse(stored.terminal_proof_json) as
        TerminalGatewayProof & { mediaAbsence: { mediaAdmissionEpoch: string } };
      proof.mediaAbsence.mediaAdmissionEpoch = foreign;
      state.storage.sql.exec(
        "UPDATE gateway_tombstones SET terminal_proof_json=? WHERE singleton=1",
        JSON.stringify(proof),
      );
    });
    // The tombstone is cached in memory; force a reload from storage.
    await evictDurableObject(gateway.stub);
    const committed = await gateway.stub.readTerminalGatewayProof(
      gateway.access,
    );
    expect(committed?.mediaAbsence?.mediaAdmissionEpoch).toBe(foreign);
    const directoryProof = await env.GATEWAY_DIRECTORY
      .getByName(gateway.gatewayId)
      .purgeTerminal({
        ...gateway.access,
        operationId: fence.activationId,
        deadlineAt: Date.now() + 5_000,
      });

    expect(
      await accountStub(gateway.accountId).recordOrdinaryGatewayRevoke({
        fence,
        directoryProof,
        gatewayProof: committed!,
      }),
    ).toBe<OrdinaryGatewayRevokeResult>("MISMATCH");
    // The cross-check runs before the first write.
    expect(await reservations(gateway.accountId)).toEqual([row]);
  });

  it("deletes the reservation only once the token is invalidated", async () => {
    const gateway = await enrollGateway();
    await qualifyMediaGateway(gateway);
    const fence = await fenceOf(gateway);

    // Crash right after the proofs are recorded.
    expect((await revoke(gateway, "record_gateway_proof")).status).toBe(503);
    const stranded = (await reservations(gateway.accountId))[0];
    expect(stranded?.terminal_gateway_verified).toBe(1);
    expect(stranded?.terminal_gateway_proof_json).toEqual(expect.any(String));
    // The agent is still listed, so the user's own retry is what heals it.
    expect(await tokenState(fence)).toBe("CLAIMED");

    expect((await revoke(gateway)).status).toBe(204);
    await expectFullyRevoked(gateway, fence, {
      absenceType: "never_admitted",
    });
  });

  it("lets an account terminal purge finish over a stranded revoke",
    async () => {
      const accountId = crypto.randomUUID();
      const gateway = await enrollGateway(accountId);
      await qualifyMediaGateway(gateway);

      // Crash right after the proofs are recorded, then take the OTHER exit:
      // delete the account instead of retrying "remove agent". The stranded
      // proofs carry the activation id, not the terminal operation id, so a
      // round that trusted `terminal_gateway_verified` alone would skip the
      // gateway and then fail to rebuild its own child snapshot — for ever.
      expect((await revoke(gateway, "record_gateway_proof")).status).toBe(503);
      expect((await reservations(accountId))[0]?.terminal_gateway_verified)
        .toBe(1);

      const operationId = crypto.randomUUID();
      expect((await postTerminal(accountId, operationId)).status).toBe(200);
      expect(
        await accountStub(accountId).readTerminalPurge({
          accountId,
          operationId,
        }),
      ).toMatchObject({ state: "COMPLETED", verified: true });
    });
});

describe("terminal media adoption uses the account's expectation", () => {
  const childInput = (): { operationId: string; deadlineAt: number } => ({
    operationId: crypto.randomUUID(),
    deadlineAt: Date.now() + 5_000,
  });

  it("adopts the account's latched epoch after a lost qualification reply",
    async () => {
      const accountId = crypto.randomUUID();
      const gateway = await enrollGateway(accountId);
      await qualifyMediaGateway(gateway);
      const latched = await loseGatewayEpochReply(gateway);
      await setSelfServeAdmission(gateway, true);

      const operationId = crypto.randomUUID();
      expect((await postTerminal(accountId, operationId)).status).toBe(200);
      const status = await accountStub(accountId).readTerminalPurge({
        accountId,
        operationId,
      });
      // Minting a fresh epoch here would park the operation on
      // `inventory_unqualified` for ever and leave the account undeletable.
      expect(status).toMatchObject({ state: "COMPLETED", verified: true });
      const proof = await storedGatewayProof(gateway);
      expect(proof.mediaAbsence).toMatchObject({
        type: "never_admitted",
        mediaAdmissionEpoch: latched,
      });
    });

  it("revokes a single gateway whose qualification reply was lost", async () => {
    const gateway = await enrollGateway();
    await qualifyMediaGateway(gateway);
    const latched = await loseGatewayEpochReply(gateway);
    await setSelfServeAdmission(gateway, true);
    const fence = await fenceOf(gateway);

    expect((await revoke(gateway)).status).toBe(204);
    expect((await storedGatewayProof(gateway)).mediaAbsence).toMatchObject({
      type: "never_admitted",
      mediaAdmissionEpoch: latched,
    });
    await expectFullyRevoked(gateway, fence, { absenceType: "never_admitted" });
  });

  it("still mints for a never-qualified gateway with no account latch",
    async () => {
      const accountId = crypto.randomUUID();
      const gateway = await enrollGateway(accountId);
      await setSelfServeAdmission(gateway, true);
      expect((await reservations(accountId))[0]?.media_proof_required).toBe(0);

      const operationId = crypto.randomUUID();
      expect((await postTerminal(accountId, operationId)).status).toBe(200);
      // bead chatapp-yoxm.15: this heal must not regress.
      expect(
        await accountStub(accountId).readTerminalPurge({
          accountId,
          operationId,
        }),
      ).toMatchObject({ state: "COMPLETED", verified: true });
      expect((await storedGatewayProof(gateway)).mediaAbsence)
        .toMatchObject({ type: "never_admitted" });
    });

  it("refuses to adopt a latch naming another qualification authority",
    async () => {
      const gateway = await enrollGateway();
      await setSelfServeAdmission(gateway, true);
      const before = await mediaSurface(gateway);

      const proof = await gateway.stub.purgeTerminal({
        ...gateway.access,
        ...childInput(),
        expectedMedia: {
          mediaAdmissionEpoch: crypto.randomUUID(),
          qualificationId: "some-other-deployment-authority",
        },
      });
      expect(proof).toMatchObject({ outcome: "UNQUALIFIED", payloadAbsent: false });
      expect(await epochRow(gateway)).toBeNull();
      expect(await gatewayTombstone(gateway)).toBeNull();
      expect(await mediaSurface(gateway)).toEqual(before);
    });

  it("never adopts for a caller that attests nothing", async () => {
    const gateway = await enrollGateway();
    await setSelfServeAdmission(gateway, true);

    // Exactly the enrollment token's `cleanupPreparedForProof` call shape: it
    // knows nothing about the account's latch, so it must not mint-and-erase.
    const proof = await gateway.stub.purgeTerminal({
      ...gateway.access,
      ...childInput(),
    });
    expect(proof).toMatchObject({ outcome: "UNQUALIFIED", payloadAbsent: false });
    expect(await epochRow(gateway)).toBeNull();
    expect(await gatewayTombstone(gateway)).toBeNull();
  });
});

describe("media erasure never precedes a permanent refusal", () => {
  it("retires committed media only under terminal erasure authority", async () => {
    const gateway = await enrollGateway();
    await qualifyMediaGateway(gateway);
    const channel = await gateway.stub.createChannel({ ...gateway.access, displayName: "Terminal media" });
    const deviceId = crypto.randomUUID();
    const device = await gateway.stub.registerDevice({ ...gateway.access, deviceId });
    const profile = await gateway.stub.putCapabilityProfile({ ...gateway.access, deviceId,
      deviceGeneration: device.deviceGeneration, expectedRevision: 0, capabilities: ["private_media"] });
    const body = new TextEncoder().encode("Synthetic committed app media");
    const sha256 = Array.from(new Uint8Array(await crypto.subtle.digest("SHA-256", body)),
      (value) => value.toString(16).padStart(2, "0")).join("");
    const admission = { ...gateway.access, deviceId, deviceGeneration: device.deviceGeneration,
      capabilityRevision: profile.capabilityRevision,
      acceptedCapabilities: ["typed_text_actions", "typed_text_events", "history_gaps", "private_media"] as const };
    const mediaActionId = crypto.randomUUID();
    const clientMessageId = crypto.randomUUID();
    const uploaded = await gateway.stub.uploadAppMedia({ ...admission,
      media: { mediaActionId, clientMessageId, channelId: channel.channelId,
        mediaKind: "document", mime: "text/plain", filename: "terminal.txt",
        size: body.byteLength, declaredSha256: sha256 },
      body: new ReadableStream({ start(controller) { controller.enqueue(body); controller.close(); } }),
    });
    expect(uploaded.status.state).toBe("ready");
    const mediaId = uploaded.status.mediaId;
    if (mediaId === null) throw new Error("synthetic_media_missing");
    await gateway.stub.submitUserMedia({ ...admission, action: {
      type: "send_media", channelId: channel.channelId, clientMessageId,
      mediaActionId, mediaId, mediaKind: "document", caption: "Synthetic media",
    } });
    expect(await runInDurableObject(gateway.stub, (_instance, state) =>
      state.storage.sql.exec<{ state: string }>(
        "SELECT state FROM media_actions WHERE media_id=?", mediaId,
      ).one().state)).toBe("committed");
    const fence = await fenceOf(gateway);
    expect((await revoke(gateway)).status).toBe(204);
    await expectFullyRevoked(gateway, fence, { absenceType: "qualified_inventory" });
  });

  it("reports retryable deletion debt when fencing fails after an earlier object", async () => {
    const gateway = await enrollGateway();
    await qualifyMediaGateway(gateway);
    const first = await uploadStock(gateway);
    const second = await uploadStock(gateway);
    await runInDurableObject(gateway.stub, (instance) => {
      const original = instance["fenceMediaObject"];
      Reflect.set(instance, "syntheticOriginalFence", original);
      let calls = 0;
      instance["fenceMediaObject"] = async (...args: Parameters<typeof original>) => {
        if (++calls === 2) return false;
        return original.apply(instance, args);
      };
    });
    try {
      const retry = await revoke(gateway);
      expect(retry.status).toBe(503);
      expect(await gatewayTombstone(gateway)).toBeNull();
      expect(await directoryRecord(gateway.gatewayId)).toMatchObject({ state: "ACTIVE" });
      const states = await runInDurableObject(gateway.stub, (_instance, state) =>
        state.storage.sql.exec<{ media_id: string; state: string }>(
          "SELECT media_id,state FROM media_objects ORDER BY created_at",
        ).toArray());
      expect(states).toEqual([
        { media_id: first.mediaId, state: "FENCED" },
        { media_id: second.mediaId, state: "READY_UNREFERENCED" },
      ]);
    } finally {
      await runInDurableObject(gateway.stub, (instance) => {
        instance["fenceMediaObject"] = Reflect.get(instance, "syntheticOriginalFence");
        Reflect.deleteProperty(instance, "syntheticOriginalFence");
      });
    }
    const fence = await fenceOf(gateway);
    expect((await revoke(gateway)).status).toBe(204);
    await expectFullyRevoked(gateway, fence, { absenceType: "qualified_inventory" });
  });

  for (const mutation of [
    "qualification_id='foreign-qualification'",
    "result_size=23",
    "writer_may_exist=1",
    "object_revision=999999",
    "condition_etag='unknown-publisher'",
  ]) {
    it(`refuses a malformed later chain before erasing any media: ${mutation}`, async () => {
      const gateway = await enrollGateway();
      await qualifyMediaGateway(gateway);
      const first = await uploadStock(gateway);
      const second = await uploadStock(gateway);
      await runInDurableObject(gateway.stub, (_instance, state) => {
        // Payload size is not a marker size, so corrupt the initial marker for
        // that case; every other mutation invalidates the real payload chain.
        const kind = mutation === "result_size=23" ? "INITIAL_MARKER" : "PAYLOAD";
        const changed = state.storage.sql.exec(
          `UPDATE media_object_writes SET ${mutation} WHERE media_id=? AND write_kind=?`,
          second.mediaId, kind,
        );
        changed.toArray();
        expect(changed.rowsWritten).toBeGreaterThan(0);
      });
      const before = await mediaSurface(gateway);
      const firstBytes = await (await actualMediaBucket().get(first.r2Key))!.arrayBuffer();
      const secondBytes = await (await actualMediaBucket().get(second.r2Key))!.arrayBuffer();
      for (let attempt = 0; attempt < 2; attempt++) {
        const response = await revoke(gateway);
        expect(response.status).toBe(409);
        expect(await response.json()).toEqual({ error: "media_proof_required" });
        expect(await mediaSurface(gateway)).toEqual(before);
        expect(await (await actualMediaBucket().get(first.r2Key))!.arrayBuffer()).toEqual(firstBytes);
        expect(await (await actualMediaBucket().get(second.r2Key))!.arrayBuffer()).toEqual(secondBytes);
        expect(await gatewayTombstone(gateway)).toBeNull();
        expect(await directoryRecord(gateway.gatewayId)).toMatchObject({ state: "ACTIVE" });
      }
    });
  }

  it("refuses a mid-loop unresolvable object without touching its media",
    async () => {
      const gateway = await enrollGateway();
      await qualifyMediaGateway(gateway);
      // Two objects: the fencing loop would erase the FIRST before it ever
      // reaches the second one's refusal. That is the damage under test.
      const first = await uploadStock(gateway);
      const second = await uploadStock(gateway);
      const fence = await fenceOf(gateway);
      const order = await runInDurableObject(gateway.stub, (_instance, state) =>
        state.storage.sql
          .exec<{ media_id: string }>(
            "SELECT media_id FROM media_objects ORDER BY created_at",
          )
          .toArray()
          .map((row) => row.media_id));
      expect(order).toEqual([first.mediaId, second.mediaId]);
      // An object with no usable etag whose writer may still exist. It passes
      // every early guard (`writer_may_exist` on a SETTLED write is not an
      // unresolved control write) and refuses inside the fencing loop.
      await runInDurableObject(gateway.stub, (_instance, state) => {
        state.storage.sql.exec(
          "UPDATE media_objects SET r2_etag=NULL WHERE media_id=?",
          second.mediaId,
        );
        const changed = state.storage.sql.exec(
          `UPDATE media_object_writes SET writer_may_exist=1
           WHERE media_id=? AND write_kind IN ('PAYLOAD','ROTATION_PAYLOAD')
             AND state='SETTLED'`,
          second.mediaId,
        );
        changed.toArray();
        if (changed.rowsWritten === 0) throw new Error("test_no_settled_payload");
      });
      const before = await mediaSurface(gateway);

      const refused = await revoke(gateway);
      expect(refused.status).toBe(409);
      expect(await refused.json()).toEqual({ error: "media_proof_required" });
      // The whole point: a refusal on a surviving agent erases nothing — not
      // even the first object, which the loop would otherwise have fenced.
      expect(await mediaSurface(gateway)).toEqual(before);
      expect(await actualMediaBucket().head(first.r2Key)).not.toBeNull();
      expect(await directoryRecord(gateway.gatewayId))
        .toMatchObject({ state: "ACTIVE" });
      expect(await tokenState(fence)).toBe("CLAIMED");
      expect(await gatewayTombstone(gateway)).toBeNull();

      // And it is stable: a second attempt damages nothing further either.
      expect((await revoke(gateway)).status).toBe(409);
      expect(await mediaSurface(gateway)).toEqual(before);
    });

  it("joins an original terminal R2 write across a real operation pause", async () => {
    const gateway = await enrollGateway();
    await qualifyMediaGateway(gateway);
    const first = await uploadStock(gateway);
    const second = await uploadStock(gateway);
    const fence = await fenceOf(gateway);
    const reservation = (await reservations(gateway.accountId))[0];
    const expectedMedia = {
      mediaAdmissionEpoch: reservation?.media_admission_epoch ?? "",
      qualificationId: reservation?.media_qualification_id ?? "",
    };
    expect(isUuid(expectedMedia.mediaAdmissionEpoch)).toBe(true);
    expect(expectedMedia.qualificationId).toMatch(/^[A-Za-z0-9._:-]{1,200}$/);
    await runInDurableObject(gateway.stub, async (instance, state) => {
      const actual = actualMediaBucket();
      let enter = () => {};
      let release = () => {};
      const entered = new Promise<void>((resolve) => { enter = resolve; });
      const held = new Promise<void>((resolve) => { release = resolve; });
      let puts = 0;
      instance.testSetMediaBucket(new Proxy(actual, {
        get(bucket, key) {
          const member = Reflect.get(bucket, key);
          if (key === "put") return async (...args: unknown[]) => {
            if (++puts === 1) { enter(); await held; }
            return Reflect.apply(member, bucket, args);
          };
          return typeof member === "function" ? member.bind(bucket) : member;
        },
      }));
      const pending = instance.purgeTerminal({
        ...gateway.access,
        operationId: fence.activationId,
        deadlineAt: Date.now() + 5_000,
        expectedMedia,
      });
      let settled = false;
      const observed = pending.finally(() => { settled = true; });
      void observed.catch(() => undefined);
      await entered;
      try {
        // These are the real preflighted chain's durable pending state and
        // original R2 promise, rather than a fabricated fence return value.
        expect(state.storage.sql.exec<{ state: string; writer_may_exist: number }>(
          "SELECT state,writer_may_exist FROM media_object_writes WHERE write_kind='TERMINAL_MARKER'",
        ).toArray()).toEqual([{ state: "IN_PROGRESS", writer_may_exist: 1 }]);
        expect(instance.changeOperation({
          identity: { kind: "gateway", ...gateway.access },
          operationId: crypto.randomUUID(),
          targetBindingHash: "a".repeat(64),
          planHash: "b".repeat(64),
          expectedRevision: 0,
          action: "pause",
        })).toMatchObject({ ok: true });
        expect(instance.drainOperation({ kind: "gateway", ...gateway.access }).active).toBeGreaterThan(0);
        expect(settled).toBe(false);
        expect(state.storage.sql.exec<{ count: number }>(
          "SELECT COUNT(*) AS count FROM media_objects",
        ).one().count).toBe(2);
        expect(await actual.head(first.r2Key)).not.toBeNull();
        expect(await actual.head(second.r2Key)).not.toBeNull();
      } finally {
        release();
        // Every assertion outcome still joins the original native write.
        try {
          expect(await observed).toMatchObject({
            outcome: "VERIFIED", payloadAbsent: true,
            mediaAbsence: {
              type: "qualified_inventory", payloadObjectCount: 0,
              unresolvedWriterCount: 0, unresolvedControlCount: 0,
              retainedMarkerCount: 2, matchedMarkerCount: 2,
            },
          });
        } finally { instance.testSetMediaBucket(actual); }
      }
    });
    await evictDurableObject(gateway.stub);
    expect((await revoke(gateway)).status).toBe(204);
    await expectFullyRevoked(gateway, fence, { absenceType: "qualified_inventory" });
    for (const object of [first, second]) {
      const retained = await actualMediaBucket().get(object.r2Key);
      expect(retained).not.toBeNull();
      const bytes = new Uint8Array(await retained!.arrayBuffer());
      expect(bytes.length).toBe(24);
      expect(bytes.slice(0, 8)).toEqual(Uint8Array.of(85, 72, 77, 70, 1, 2, 0, 0));
    }
  });

  it("converges on a retry after an attempt stopped between two objects",
    async () => {
      const gateway = await enrollGateway();
      await qualifyMediaGateway(gateway);
      const first = await uploadStock(gateway);
      await uploadStock(gateway);
      const fence = await fenceOf(gateway);
      // Exactly the durable state a revoke interrupted after its first object
      // leaves behind: one object fenced and erased, one untouched. Produced
      // by the gateway's own fencing code, not handcrafted.
      const fenced = await runInDurableObject(gateway.stub, async (instance) => {
        const lifecycle = (Reflect.get(instance, "meta") as () => unknown)
          .call(instance);
        const action = (Reflect.get(instance, "mediaObject") as (
          id: string,
        ) => { media_action_id: string } | null).call(instance, first.mediaId);
        const fence = Reflect.get(instance, "fenceMediaObject") as (
          lifecycle: unknown,
          mediaId: string,
          mediaActionId: string,
          state: string,
        ) => Promise<boolean>;
        return fence.call(
          instance,
          lifecycle,
          first.mediaId,
          action?.media_action_id ?? "",
          "cancelled",
        );
      });
      expect(fenced).toBe(true);
      expect(await runInDurableObject(gateway.stub, (_instance, state) =>
        state.storage.sql
          .exec<{ state: string }>(
            "SELECT state FROM media_objects WHERE media_id=?",
            first.mediaId,
          )
          .one().state)).toBe("FENCED");

      await evictDurableObject(gateway.stub);
      expect(await runInDurableObject(gateway.stub, (_instance, state) =>
        state.storage.sql.exec<{ state: string }>(
          "SELECT state FROM media_objects WHERE media_id=?", first.mediaId,
        ).one().state)).toBe("FENCED");

      // The retry must finish the job rather than refuse for ever over the
      // objects an earlier attempt already fenced.
      expect((await revoke(gateway)).status).toBe(204);
      await expectFullyRevoked(gateway, fence, {
        absenceType: "qualified_inventory",
      });
      // Both chains are settled in the gateway's own ledger: nothing is left
      // for a further attempt to erase.
      expect(await mediaTableCount(gateway, "media_objects")).toBe(0);
      expect(await mediaTableCount(gateway, "media_object_writes")).toBe(0);
    });
});
