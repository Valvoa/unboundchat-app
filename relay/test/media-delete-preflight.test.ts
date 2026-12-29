// SPDX-License-Identifier: MIT
import { enrollPaidGateway } from "./paid-cloud-fixture";
import { env, runInDurableObject, SELF } from "cloudflare:test";
import { describe, expect, it } from "vitest";
import {
  type EnrolledGateway,
  enrollGateway,
  qualifyMediaGateway,
} from "./helpers";

function bearer(accountId: string): string {
  return `Bearer test-account:${accountId}`;
}

function deleteGateway(gateway: EnrolledGateway): Promise<Response> {
  return SELF.fetch(
    `https://relay.test/v1/relay/gateways/${gateway.gatewayId}`,
    { method: "DELETE", headers: { authorization: bearer(gateway.accountId) } },
  );
}

function deleteAccount(accountId: string, generation: string): Promise<Response> {
  return SELF.fetch("https://relay.test/v1/relay/account", {
    method: "DELETE",
    headers: {
      authorization: bearer(accountId),
      "if-match": `"${generation}"`,
    },
  });
}

async function tokenStubs(
  accountId: string,
): Promise<Array<DurableObjectStub<import("../src").EnrollmentToken>>> {
  const ids = await runInDurableObject(
    env.RELAY_ACCOUNT.getByName(accountId),
    (_instance, state) =>
      state.storage.sql
        .exec<{ token_do_id: string }>(
          "SELECT token_do_id FROM reservations ORDER BY created_at",
        )
        .toArray()
        .map((row) => row.token_do_id),
  );
  return ids.map((id) =>
    env.ENROLLMENT_TOKEN.get(env.ENROLLMENT_TOKEN.idFromString(id)),
  );
}

/** Everything a delete must leave untouched when it refuses. */
async function deletionSurface(gateway: EnrolledGateway): Promise<unknown> {
  return {
    directory: await env.GATEWAY_DIRECTORY.getByName(gateway.gatewayId).lookup(
      gateway.gatewayId,
    ),
    status: await gateway.stub.getStatus(gateway.access),
    tokens: await Promise.all(
      (await tokenStubs(gateway.accountId)).map((token) => token.inspect()),
    ),
    account: await env.RELAY_ACCOUNT.getByName(gateway.accountId).inspect(
      gateway.accountId,
    ),
  };
}

async function listedGatewayIds(accountId: string): Promise<string[]> {
  const response = await SELF.fetch("https://relay.test/v1/relay/gateways", {
    headers: { authorization: bearer(accountId) },
  });
  expect(response.status).toBe(200);
  const body = (await response.json()) as {
    gateways: Array<{ gatewayId: string }>;
  };
  return body.gateways.map((gateway) => gateway.gatewayId);
}

describe("media pre-flight before ordinary deletion", () => {
  // Superseded by PR11c: the pre-flight no longer ends in a 409 for a single
  // gateway, it routes the delete into the proof-carrying revoke. The refusal
  // itself is pinned by `media-gateway-revoke.test.ts`; what this file still
  // owns is that the ordinary path is never the one that runs.
  it("routes a media-qualified gateway away from the ordinary path", async () => {
    const gateway = await enrollGateway();
    await qualifyMediaGateway(gateway);
    // The ordinary purge can never erase it; only the terminal proof can.
    expect(await gateway.stub.ordinaryPurgePreflight(gateway.access))
      .toBe("media_proof_required");

    const deleted = await deleteGateway(gateway);
    expect(deleted.status).toBe(204);
    expect(await listedGatewayIds(gateway.accountId)).not.toContain(
      gateway.gatewayId,
    );
    // An erased gateway no longer answers `getStatus`, so the idempotency
    // surface is the directory record and the account inventory.
    const settled = {
      directory: await env.GATEWAY_DIRECTORY.getByName(gateway.gatewayId)
        .lookup(gateway.gatewayId),
      account: await env.RELAY_ACCOUNT.getByName(gateway.accountId).inspect(
        gateway.accountId,
      ),
    };
    expect(settled.directory).toBeNull();

    const retried = await deleteGateway(gateway);
    expect(retried.status).toBe(204);
    expect({
      directory: await env.GATEWAY_DIRECTORY.getByName(gateway.gatewayId)
        .lookup(gateway.gatewayId),
      account: await env.RELAY_ACCOUNT.getByName(gateway.accountId).inspect(
        gateway.accountId,
      ),
    }).toEqual(settled);
  });

  it("still deletes a never-qualified gateway and stays idempotent", async () => {
    const gateway = await enrollGateway();
    const deleted = await deleteGateway(gateway);
    expect(deleted.status).toBe(204);
    expect(
      await env.GATEWAY_DIRECTORY.getByName(gateway.gatewayId).lookup(
        gateway.gatewayId,
      ),
    ).toBeNull();
    const retried = await deleteGateway(gateway);
    expect(retried.status).toBe(204);
  });

  it("refuses an account purge when one gateway is qualified", async () => {
    const accountId = crypto.randomUUID();
    const qualified = await enrollPaidGateway(accountId);
    const plain = await enrollPaidGateway(accountId);
    await qualifyMediaGateway(qualified);
    const before = [
      await deletionSurface(qualified),
      await deletionSurface(plain),
    ];

    const refused = await deleteAccount(
      accountId,
      plain.access.accountGeneration,
    );
    expect([
      await deletionSurface(qualified),
      await deletionSurface(plain),
    ]).toEqual(before);
    expect(refused.status).toBe(409);
    expect(await refused.json()).toEqual({ error: "media_proof_required" });
    expect((await listedGatewayIds(accountId)).sort()).toEqual(
      [qualified.gatewayId, plain.gatewayId].sort(),
    );
  });

  it("still purges an account whose gateways never qualified", async () => {
    const accountId = crypto.randomUUID();
    const first = await enrollPaidGateway(accountId);
    const second = await enrollPaidGateway(accountId);
    const purged = await deleteAccount(
      accountId,
      second.access.accountGeneration,
    );
    expect(purged.status).toBe(204);
    for (const gateway of [first, second]) {
      expect(
        await env.GATEWAY_DIRECTORY.getByName(gateway.gatewayId).lookup(
          gateway.gatewayId,
        ),
      ).toBeNull();
    }
    expect(await env.RELAY_ACCOUNT.getByName(accountId).inspect(accountId))
      .toEqual({ gateways: 0, pending: 0, deleting: false });
  });

  it("keeps purge refusing media latched after a clear pre-flight", async () => {
    const gateway = await enrollGateway();
    // The pre-flight is advisory: this is the race it cannot close.
    expect(await gateway.stub.ordinaryPurgePreflight(gateway.access))
      .toBe("clear");
    await qualifyMediaGateway(gateway);
    expect(await gateway.stub.purge(gateway.access)).toBe(false);
    expect(
      await env.GATEWAY_DIRECTORY.getByName(gateway.gatewayId).lookup(
        gateway.gatewayId,
      ),
    ).toEqual(gateway.access);
  });

  it("reports a clear verdict for an unknown or mismatched gateway", async () => {
    const gateway = await enrollGateway();
    expect(await gateway.stub.ordinaryPurgePreflight(gateway.access))
      .toBe("clear");
    expect(
      await gateway.stub.ordinaryPurgePreflight({
        ...gateway.access,
        gatewayGeneration: crypto.randomUUID(),
      }),
    ).toBe("mismatch");
    expect(
      await env.RELAY_ACCOUNT.getByName(gateway.accountId)
        .readOrdinaryGatewayMediaLatch({
          ...gateway.access,
          gatewayGeneration: crypto.randomUUID(),
        }),
    ).toBe("mismatch");
    expect(await deleteGateway(gateway)).toMatchObject({ status: 204 });
    // An erased gateway owes no media: the idempotent path is unchanged.
    expect(await gateway.stub.ordinaryPurgePreflight(gateway.access))
      .toBe("clear");
  });
});
