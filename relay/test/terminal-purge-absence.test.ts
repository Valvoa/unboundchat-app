// SPDX-License-Identifier: MIT
/**
 * Terminal purge of gateways that hold nothing.
 *
 * bead chatapp-yoxm.16: a gateway object the account believes is activated but
 * which never held a lifecycle answered UNQUALIFIED, so Supabase `delete-user`
 * parked on `inventory_unqualified` with no state anywhere that could clear it.
 * bead chatapp-yoxm.15: an ACTIVE gateway that was never media-approved must
 * purge through the same delete-user path.
 */
import {
  env,
  evictDurableObject,
  runDurableObjectAlarm,
  runInDurableObject,
  SELF,
} from "cloudflare:test";
import { describe, expect, it } from "vitest";
import { enrollGateway, setSelfServeAdmission } from "./helpers";
import type { GatewayAccess } from "../src/types";

const deletionToken = "fake-test-relay-deletion-token";
const QUALIFICATION_ID = "synthetic-workerd-r2-v1";
let requestSequence = 1;
let objectSequence = 0;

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

/** A gateway object nothing has ever written to, plus the access an account
 * that believes it activated it would present. */
function untouchedGateway(): {
  access: GatewayAccess;
  stub: DurableObjectStub<import("../src").GatewayRelay>;
} {
  const gatewayId = `gw-never-initialised-${++objectSequence}`;
  return {
    access: {
      accountId: crypto.randomUUID(),
      accountGeneration: crypto.randomUUID(),
      gatewayId,
      gatewayGeneration: crypto.randomUUID(),
    },
    stub: env.GATEWAY_RELAY.getByName(gatewayId),
  };
}

function childInput(): { operationId: string; deadlineAt: number } {
  return { operationId: crypto.randomUUID(), deadlineAt: Date.now() + 5_000 };
}

describe("terminal purge of a never-initialised gateway", () => {
  it("proves absence and tombstones instead of answering UNQUALIFIED",
    async () => {
      const { access, stub } = untouchedGateway();
      expect(await stub.terminalMediaProofResolvable({
        ...access,
        expectedMedia: null,
      })).toBe(true);

      const proof = await stub.purgeTerminal({
        ...access,
        ...childInput(),
        expectedMedia: null,
      });
      expect(proof).toMatchObject({
        outcome: "VERIFIED",
        payloadAbsent: true,
        mediaAbsence: {
          type: "never_admitted",
          qualificationId: QUALIFICATION_ID,
        },
      });
      const tombstoned = await runInDurableObject(stub, (_instance, state) =>
        state.storage.sql
          .exec<{ count: number }>(
            "SELECT COUNT(*) AS count FROM gateway_tombstones",
          )
          .one().count);
      expect(tombstoned).toBe(1);
    });

  it("adopts the account's latched epoch rather than minting a new one",
    async () => {
      const { access, stub } = untouchedGateway();
      const mediaAdmissionEpoch = crypto.randomUUID();
      const proof = await stub.purgeTerminal({
        ...access,
        ...childInput(),
        expectedMedia: {
          mediaAdmissionEpoch,
          qualificationId: QUALIFICATION_ID,
        },
      });
      expect(proof.mediaAbsence).toEqual({
        type: "never_admitted",
        mediaAdmissionEpoch,
        qualificationId: QUALIFICATION_ID,
      });
    });

  it("refuses a caller that attests nothing and a foreign authority",
    async () => {
      const unattested = untouchedGateway();
      expect(await unattested.stub.purgeTerminal({
        ...unattested.access,
        ...childInput(),
      })).toMatchObject({ outcome: "UNQUALIFIED", payloadAbsent: false });
      expect(await unattested.stub.terminalMediaProofResolvable(
        unattested.access,
      )).toBe(false);

      const foreign = untouchedGateway();
      expect(await foreign.stub.purgeTerminal({
        ...foreign.access,
        ...childInput(),
        expectedMedia: {
          mediaAdmissionEpoch: crypto.randomUUID(),
          qualificationId: "some-other-deployment-authority",
        },
      })).toMatchObject({ outcome: "UNQUALIFIED", payloadAbsent: false });
    });

  it("stays UNQUALIFIED for an object that lost its meta row but kept content",
    async () => {
      const { access, stub } = untouchedGateway();
      // Migrate the schema, then leave a payload row behind with no meta row:
      // a real inconsistency, never "there was nothing to erase".
      await runInDurableObject(stub, (instance, state) => {
        (Reflect.get(instance, "migrate") as () => void).call(instance);
        state.storage.sql.exec(
          `INSERT INTO rate_windows (scope, window_start, request_count)
           VALUES ('stock', 1, 1)`,
        );
      });
      expect(await stub.terminalMediaProofResolvable({
        ...access,
        expectedMedia: null,
      })).toBe(false);
      expect(await stub.purgeTerminal({
        ...access,
        ...childInput(),
        expectedMedia: null,
      })).toMatchObject({ outcome: "UNQUALIFIED", payloadAbsent: false });
    });

  it("completes delete-user for an account whose gateway object is empty",
    async () => {
      const gateway = await enrollGateway();
      await setSelfServeAdmission(gateway, true);
      // The account keeps its ACTIVE_GATEWAY reservation; the gateway object
      // holds nothing at all. Eviction forces a cold constructor, exactly as a
      // never-initialised object would be reached.
      await runInDurableObject(gateway.stub, async (_instance, state) => {
        await state.storage.deleteAll();
      });
      await evictDurableObject(gateway.stub);

      const operationId = crypto.randomUUID();
      const response = await postTerminal(gateway.accountId, operationId);
      expect(response.status).toBe(200);
      expect(await response.json()).toMatchObject({
        state: "COMPLETED",
        verified: true,
      });
    });
});

describe("terminal purge of an active never-media-approved gateway", () => {
  it("completes delete-user by self-serve adoption (bead chatapp-yoxm.15)",
    async () => {
      const gateway = await enrollGateway();
      await setSelfServeAdmission(gateway, true);
      const latch = await runInDurableObject(
        env.RELAY_ACCOUNT.getByName(gateway.accountId),
        (_instance, state) =>
          state.storage.sql
            .exec<{ media_proof_required: number }>(
              "SELECT media_proof_required FROM reservations WHERE gateway_id = ?",
              gateway.gatewayId,
            )
            .one(),
      );
      expect(latch.media_proof_required).toBe(0);

      const operationId = crypto.randomUUID();
      const response = await postTerminal(gateway.accountId, operationId);
      expect(response.status).toBe(200);
      expect(await response.json()).toMatchObject({
        state: "COMPLETED",
        verified: true,
      });
      const tombstone = await runInDurableObject(
        gateway.stub,
        (_instance, state) =>
          state.storage.sql
            .exec<{ terminal_proof_json: string | null }>(
              "SELECT terminal_proof_json FROM gateway_tombstones WHERE singleton = 1",
            )
            .one(),
      );
      expect(
        JSON.parse(tombstone.terminal_proof_json ?? "null") as {
          outcome: string;
          mediaAbsence: { type: string };
        },
      ).toMatchObject({
        outcome: "VERIFIED",
        mediaAbsence: { type: "never_admitted" },
      });
    });
});

describe("expired reservation cleanup", () => {
  it("removes an expired reservation whose gateway the cleanup erased",
    async () => {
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
      // The gateway really is gone: the row's only reason to exist is over.
      const tombstoned = await runInDurableObject(
        gateway.stub,
        (_instance, state) =>
          state.storage.sql
            .exec<{ count: number }>(
              "SELECT COUNT(*) AS count FROM gateway_tombstones",
            )
            .one().count,
      );
      expect(tombstoned).toBe(1);
      // bead chatapp-yoxm.16: this row used to end CANCELLED and stay for
      // ever, so the account could never certify drain coverage again.
      const rows = await runInDurableObject(account, (_instance, state) =>
        state.storage.sql
          .exec<{ state: string; gateway_id: string | null }>(
            "SELECT state, gateway_id FROM reservations",
          )
          .toArray());
      expect(rows).toEqual([]);
    });

  it("keeps an expired reservation whose gateway was never proved gone",
    async () => {
      const gateway = await enrollGateway();
      const account = env.RELAY_ACCOUNT.getByName(gateway.accountId);
      // The token's own activation record is what makes it purge the gateway
      // and carry the nested proof. Without it the gateway is a separate
      // frozen child: the row must survive rather than forget it.
      await runInDurableObject(account, (_instance, state) => {
        state.storage.sql.exec(
          `UPDATE reservations SET state = 'EXPIRED', expires_at = 0,
             cleanup_next_at = 0
           WHERE gateway_id = ?`,
          gateway.gatewayId,
        );
      });
      const tokenDoId = await runInDurableObject(account, (_instance, state) =>
        state.storage.sql
          .exec<{ token_do_id: string }>(
            "SELECT token_do_id FROM reservations WHERE gateway_id = ?",
            gateway.gatewayId,
          )
          .one().token_do_id);
      await runInDurableObject(
        env.ENROLLMENT_TOKEN.get(env.ENROLLMENT_TOKEN.idFromString(tokenDoId)),
        (_instance, state) => {
          state.storage.sql.exec(
            `UPDATE enrollment_token SET activation_id = NULL, gateway_id = NULL,
               gateway_generation = NULL WHERE singleton = 1`,
          );
        },
      );

      expect(await runDurableObjectAlarm(account)).toBe(true);
      const rows = await runInDurableObject(account, (_instance, state) =>
        state.storage.sql
          .exec<{ gateway_id: string | null }>(
            "SELECT gateway_id FROM reservations",
          )
          .toArray());
      expect(rows).toEqual([{ gateway_id: gateway.gatewayId }]);
    });
});
