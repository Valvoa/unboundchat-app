// SPDX-License-Identifier: MIT
import { enrollPaidGateway, paidAccountGrant } from "./paid-cloud-fixture";
import { connectStockFixtureHermes } from "./stock-fixture";
import { dropFingerprintFixtureTags } from "./fingerprint-legacy-fixture";
import { syntheticEnrollmentSelection, bindSyntheticTokenRoute } from "./helpers";
import {
  env,
  evictDurableObject,
  runDurableObjectAlarm,
  runInDurableObject,
  SELF,
} from "cloudflare:test";
import { describe, expect, it, vi } from "vitest";
import type { ReservationFence } from "../src/relay-account";
import { fixedBaseV2Capabilities } from "../src/app-protocol";
import { deriveAbuseBucketNames, selectAbuseBucketKeys } from "../src/crypto";
import { SERVICE_DELETE_FAILURE_RATE_WINDOW_MS } from "../src/limits";
import { connectHermes, enrollGateway, qualifyMediaGateway } from "./helpers";
import { captureRelayClockOwner, pinRelayClock } from "./relay-clock";

const deletionToken = "fake-test-relay-deletion-token";
const payloadTables = [
  "media_admission_epochs",
  "media_links",
  "media_actions",
  "media_objects",
  "media_object_writes",
  "event_recipients",
  "push_dispatches",
  "push_deliveries",
  "device_push_registrations",
  "push_provider_admission",
  "app_prompts",
  "app_prompt_answers",
  "app_control_actions",
  "outbound_requests",
  "user_submissions",
  "app_events",
  "inbound_queue",
  "messages",
  "devices",
  "channels",
  "rate_windows",
  "gateway_meta",
] as const;

let requestSequence = 1;

describe("terminal account purge service", () => {
  it("reads completed v1 history without rewriting its saved row", async () => {
    const accountId = crypto.randomUUID();
    const operationId = crypto.randomUUID();
    expect((await postTerminal(accountId, operationId)).status).toBe(200);
    const account = env.RELAY_ACCOUNT.getByName(accountId);
    const before = await runInDurableObject(account, (_instance, state) => {
      state.storage.sql.exec(
        "UPDATE terminal_account_deletions SET inventory_version=1,child_snapshots_json=NULL",
      );
      return state.storage.sql.exec("SELECT * FROM terminal_account_deletions").one();
    });
    await evictDurableObject(account);
    const response = await postTerminal(accountId, operationId);
    expect(response.status).toBe(200);
    const value = await response.json<Record<string, unknown>>();
    expect(value.inventory_version).toBe(1);
    expect(value).not.toHaveProperty("account_generation");
    await runInDurableObject(account, (_instance, state) => {
      expect(state.storage.sql.exec("SELECT * FROM terminal_account_deletions").one())
        .toEqual(before);
    });
  });

  it("clears every unfinished v1 child proof before collecting v2 evidence", async () => {
    const issued = await issueDirect();
    const operationId = crypto.randomUUID();
    expect((await postTerminal(issued.accountId, operationId)).status).toBe(200);
    await runInDurableObject(issued.account, (_instance, state) => {
      // Recreate the old in-progress row while retaining its original identities.
      state.storage.sql.exec(`UPDATE terminal_account_deletions
        SET state='PURGING',inventory_version=1,verified_at=NULL,child_snapshots_json=NULL`);
      state.storage.sql.exec("UPDATE reservations SET terminal_token_verified=1");
    });
    await evictDurableObject(issued.account);
    await runInDurableObject(issued.account, (_instance, state) => {
      expect(state.storage.sql.exec(
        "SELECT inventory_version FROM terminal_account_deletions",
      ).one()).toEqual({ inventory_version: 2 });
      expect(state.storage.sql.exec(
        `SELECT terminal_token_verified,terminal_gateway_verified,
          terminal_token_proof_json,terminal_directory_proof_json,terminal_gateway_proof_json
         FROM reservations`,
      ).one()).toEqual({
        terminal_token_verified: 0, terminal_gateway_verified: 0,
        terminal_token_proof_json: null, terminal_directory_proof_json: null,
        terminal_gateway_proof_json: null,
      });
    });
  });

  it("enforces the strict authenticated wire contract", async (ctx) => {
    const owner = captureRelayClockOwner(ctx);
    const accountId = crypto.randomUUID();
    const operationId = crypto.randomUUID();
    const url = terminalUrl(accountId);

    expect((await SELF.fetch(url, { method: "PUT" })).status).toBe(405);
    expect((await SELF.fetch(terminalReadUrl(accountId, operationId), {
      method: "POST",
    })).status).toBe(405);
    expect((await SELF.fetch(url, {
      method: "POST",
      headers: jsonHeaders("wrong-token"),
      body: JSON.stringify({ operation_id: operationId }),
    })).status).toBe(401);
    expect((await SELF.fetch(terminalReadUrl(accountId, operationId), {
      method: "GET",
      headers: serviceHeaders({ authorization: "Bearer wrong-token" }),
    })).status).toBe(401);
    expect((await SELF.fetch(terminalUrl("not-a-uuid"), {
      method: "POST",
      headers: jsonHeaders("wrong-token"),
      body: JSON.stringify({ operation_id: operationId }),
    })).status).toBe(401);
    expect((await SELF.fetch(url, {
      method: "POST",
      headers: serviceHeaders({ "content-type": "text/plain" }),
      body: JSON.stringify({ operation_id: operationId }),
    })).status).toBe(415);
    expect((await SELF.fetch(url, {
      method: "POST",
      headers: jsonHeaders(),
      body: JSON.stringify({ operation_id: operationId, extra: true }),
    })).status).toBe(400);
    expect((await SELF.fetch(url, {
      method: "POST",
      headers: jsonHeaders(),
      body: JSON.stringify({ operation_id: "not-a-uuid" }),
    })).status).toBe(400);
    expect((await SELF.fetch(url, {
      method: "POST",
      headers: jsonHeaders(),
      body: "{",
    })).status).toBe(400);
    expect((await SELF.fetch(url, {
      method: "POST",
      headers: jsonHeaders(),
      body: JSON.stringify({ operation_id: operationId, padding: "x".repeat(70_000) }),
    })).status).toBe(413);
    expect((await SELF.fetch(`${url}?retry=true`, {
      method: "POST",
      headers: jsonHeaders(),
      body: JSON.stringify({ operation_id: operationId }),
    })).status).toBe(400);
    expect((await SELF.fetch(terminalUrl("not-a-uuid"), {
      method: "POST",
      headers: jsonHeaders(),
      body: JSON.stringify({ operation_id: operationId }),
    })).status).toBe(404);
    expect((await SELF.fetch(terminalReadUrl(accountId, operationId), {
      method: "GET",
      headers: serviceHeaders(),
    })).status).toBe(404);
    expect((await SELF.fetch(`${terminalReadUrl(accountId, operationId)}?x=1`, {
      method: "GET",
      headers: serviceHeaders(),
    })).status).toBe(400);

    const rateIp = "198.51.100.240";
    const names = await deriveAbuseBucketNames(selectAbuseBucketKeys(env),
      "service_delete_failure", rateIp);
    const stubs = names.map((name) => env.ABUSE_GUARD.getByName(name));
    const windowMs = SERVICE_DELETE_FAILURE_RATE_WINDOW_MS;
    // Keep the native cleanup alarm in the future while the JS clock is pinned.
    const edge = (Math.ceil(Date.now() / windowMs) + 60) * windowMs;
    const clock = await pinRelayClock(owner, edge - 1, stubs);
    try {
      for (let attempt = 0; attempt < 10; attempt += 1) {
        const response = await SELF.fetch(url, {
          method: "POST",
          headers: jsonHeaders("wrong-token", rateIp),
          body: JSON.stringify({ operation_id: operationId }),
        });
        expect(response.status).toBe(401);
      }
      const limited = await SELF.fetch(url, {
        method: "POST",
        headers: jsonHeaders("wrong-token", rateIp),
        body: JSON.stringify({ operation_id: operationId }),
      });
      expect(limited.status).toBe(429);
      expect(limited.headers.get("retry-after")).toBeTruthy();
    } finally {
      await clock.restore();
    }
  });

  it("fences and completes an absent qualified account", async () => {
    const accountId = crypto.randomUUID();
    const operationId = crypto.randomUUID();
    const response = await postTerminal(accountId, operationId);
    expect(response.status).toBe(200);
    expect(response.headers.get("cache-control")).toBe("no-store");
    const completed = await response.json<Record<string, unknown>>();
    expect(completed).toEqual({
      account_id: accountId,
      account_generation: null,
      operation_id: operationId,
      state: "COMPLETED",
      verified: true,
      inventory_version: 2,
      expected_token_count: 0,
      expected_gateway_count: 0,
      started_at: expect.any(Number),
      verified_at: expect.any(Number),
      inventory_baseline_id: "synthetic-test-fresh-namespace-v1",
    });

    const replay = await getTerminal(accountId, operationId);
    expect(replay.status).toBe(200);
    expect(await replay.json()).toEqual(completed);
    const mismatchedOperationId = crypto.randomUUID();
    const mismatch = await postTerminal(accountId, mismatchedOperationId);
    expect(mismatch.status).toBe(409);
    expect(await mismatch.json()).toEqual({
      error: "terminal_operation_mismatch",
    });
    const mismatchedRead = await getTerminal(accountId, mismatchedOperationId);
    expect(mismatchedRead.status).toBe(409);
    expect(await mismatchedRead.json()).toEqual({
      error: "terminal_operation_mismatch",
    });

    const admission = await SELF.fetch(
      "https://relay.test/v1/relay/enrollment-tokens",
      {
        method: "POST",
        headers: {
          authorization: `Bearer test-account:${accountId}`,
          "content-type": "application/json",
        },
        body: "{}",
      },
    );
    expect(admission.status).toBe(409);
    expect(await admission.json()).toEqual({ error: "account_deleting" });

    const ordinaryReset = await SELF.fetch(
      `https://relay.test/internal/v1/accounts/${accountId}/purge`,
      {
        method: "POST",
        headers: serviceHeaders({ "if-match": `"${crypto.randomUUID()}"` }),
      },
    );
    expect(ordinaryReset.status).toBe(204);
    expect((await getTerminal(accountId, operationId)).status).toBe(200);

    const otherAccount = crypto.randomUUID();
    const otherAdmission = await SELF.fetch(
      "https://relay.test/v1/relay/enrollment-tokens",
      {
        method: "POST",
        headers: {
          authorization: `Bearer test-account:${otherAccount}`,
          "content-type": "application/json",
        },
        body: "{}",
      },
    );
    expect(otherAdmission.status).toBe(201);
  });

  it("purges all gateway payload and saves exact frozen counts", async () => {
    const gateway = await enrollGateway();
      await qualifyMediaGateway(gateway);
    const account = env.RELAY_ACCOUNT.getByName(gateway.accountId);
    const fence = await account.getGatewayForDeletion(
      gateway.accountId,
      gateway.gatewayId,
    );
    if (fence === null) throw new Error("test_gateway_fence_missing");
    const channel = await gateway.stub.createChannel({
      ...gateway.access,
      displayName: "Terminal purge",
    });
    const deviceId = crypto.randomUUID();
    const registered = await gateway.stub.registerDevice({ ...gateway.access, deviceId });
    const profile = await gateway.stub.putCapabilityProfile({
      ...gateway.access,
      deviceId,
      deviceGeneration: registered.deviceGeneration,
      expectedRevision: 0,
      capabilities: ["interactive_prompts", "live_stop"],
    });
    await gateway.stub.registerPushToken({
      ...gateway.access,
      deviceId,
      provider: "fcm",
      token: "terminal-purge-private-push-token",
    });

    await gateway.stub.submitUserMessage({
      ...gateway.access,
      channelId: channel.channelId,
      clientMessageId: "terminal-purge-message",
      text: "secret payload",
    });
    const hermes = await connectStockFixtureHermes(gateway);
    hermes.send({ type: "hello", platform: "relay", botId: "" });
    await hermes.next();
    await hermes.next();
    hermes.send({
      type: "outbound",
      requestId: "terminal-purge-outbound-result",
      action: {
        op: "send",
        chat_id: channel.channelId,
        content: "terminal result payload",
      },
    });
    expect(await hermes.next()).toMatchObject({
      requestId: "terminal-purge-outbound-result",
      result: { success: true },
    });
    const promptId = "a1b2c3.00000001";
    hermes.send({
      type: "outbound",
      requestId: "00000000000000000000000000000001",
      action: {
        op: "prompt",
        chat_id: channel.channelId,
        content: "terminal prompt payload",
        prompt_kind: "approval",
        prompt_id: promptId,
        options: [
          { id: "once", label: "Allow Once", style: "primary" },
          { id: "deny", label: "Deny", style: "danger" },
        ],
        reply_to: null,
        metadata: {},
      },
    });
    const prompt = await hermes.next() as { result: { message_id: string } };
    const controlAdmission = {
      ...gateway.access,
      deviceId,
      deviceGeneration: registered.deviceGeneration,
      capabilityRevision: profile.capabilityRevision,
      acceptedCapabilities: [
        ...fixedBaseV2Capabilities,
        "interactive_prompts" as const,
        "live_stop" as const,
      ],
    };
    await gateway.stub.submitPromptAnswer({
      ...controlAdmission,
      type: "answer_prompt",
      channelId: channel.channelId,
      answerId: crypto.randomUUID(),
      promptMessageId: prompt.result.message_id,
      promptId,
      optionId: "once",
    });
    await gateway.stub.requestLiveStop({
      ...controlAdmission,
      type: "stop_run",
      channelId: channel.channelId,
      clientActionId: crypto.randomUUID(),
    });

    const operationId = crypto.randomUUID();
    const response = await postTerminal(gateway.accountId, operationId);
    expect(response.status).toBe(200);
    expect(await response.json()).toMatchObject({
      account_id: gateway.accountId,
      operation_id: operationId,
      state: "COMPLETED",
      verified: true,
      inventory_version: 2,
      expected_token_count: 1,
      expected_gateway_count: 1,
    });
    await expect(hermes.closed()).resolves.toMatchObject({ code: 4401 });

    await runInDurableObject(gateway.stub, (_instance, state) => {
      for (const table of payloadTables) {
        expect(
          state.storage.sql
            .exec<{ count: number }>(`SELECT COUNT(*) AS count FROM ${table}`)
            .one().count,
          table,
        ).toBe(0);
      }
      expect(
        state.storage.sql
          .exec<{
            account_id: string;
            account_generation: string;
            gateway_id: string;
            gateway_generation: string;
          }>(
            `SELECT account_id, account_generation, gateway_id,
                    gateway_generation FROM gateway_tombstones
             WHERE singleton = 1`,
          )
          .one(),
      ).toEqual({
        account_id: gateway.accountId,
        account_generation: gateway.access.accountGeneration,
        gateway_id: gateway.gatewayId,
        gateway_generation: gateway.access.gatewayGeneration,
      });
    });
    expect(
      await env.GATEWAY_DIRECTORY.getByName(gateway.gatewayId).lookup(
        gateway.gatewayId,
      ),
    ).toBeNull();
    expect(await account.cancelReservation(fence)).toBe(false);
    expect(await account.confirmTokenIssued(fence)).toBe(false);
    expect(await account.beginActivation(fence)).toBe(false);
    expect(await account.commitActivation(fence)).toBe(false);
    expect(await account.markGatewayTerminal(fence)).toBe(false);
    await runInDurableObject(account, (_instance, state) => {
      const row = state.storage.sql.exec<{
        account_generation: string;
        child_snapshots_json: string;
      }>(
        `SELECT account_generation,child_snapshots_json
         FROM terminal_account_deletions WHERE singleton=1`,
      ).one();
      const snapshots = JSON.parse(row.child_snapshots_json) as Array<{
        type: "token" | "gateway";
        proof?: { accountId: string; accountGeneration: string };
        directoryProof?: { accountId: string; accountGeneration: string };
        gatewayProof?: { accountId: string; accountGeneration: string };
      }>;
      expect(snapshots).toHaveLength(2);
      for (const snapshot of snapshots) {
        const proofs = snapshot.type === "token"
          ? [snapshot.proof]
          : [snapshot.directoryProof, snapshot.gatewayProof];
        for (const proof of proofs) {
          expect(proof).toMatchObject({
            accountId: gateway.accountId,
            accountGeneration: row.account_generation,
          });
        }
      }
    });
    expect(
      await account.finishDeletion({
        accountId: fence.accountId,
        accountGeneration: fence.accountGeneration,
      }),
    ).toBe(false);
    const tokenId = env.ENROLLMENT_TOKEN.idFromString(fence.tokenDoId);
    expect(
      await capture(env.ENROLLMENT_TOKEN.get(tokenId).issue({
        ...fence,
        expiresInSeconds: 300,
      })),
    ).toMatchObject({ error: { message: "enrollment_token_terminal" } });
  });

  it("purges a prepared gateway before the account records it", async () => {
    const active = await enrollPaidGateway();
    const issued = await issueDirect(active.accountId);
    const pending = await issueDirect(active.accountId);
    const gatewayId = `gw-prepared-terminal-${crypto.randomUUID()}`;
    await bindSyntheticTokenRoute(issued.token, gatewayId);
    await issued.token.testArmCredentialBarrier();
    const redeem = capture(
      issued.token.redeem({ envelope: syntheticEnrollmentSelection, secret: issued.secret, gatewayId }),
    );
    await issued.token.testWaitForCredentialBarrier();

    await qualifyMediaGateway(active);
    const prepared = await issued.token.readPreparedIdentity(issued.reservation);
    expect(prepared).not.toBeNull();
    if (prepared === null) throw new Error("missing_prepared_identity");
    expect(Object.keys(prepared).sort()).toEqual([
      "accountGeneration", "accountId", "activationId", "gatewayGeneration",
      "gatewayId", "reservationId", "state", "tokenDoId", "tokenGeneration",
    ].sort());
    await runInDurableObject(issued.account, (_instance, state) => {
      expect(state.storage.sql.exec(
        "SELECT state,activation_id,gateway_id,gateway_generation FROM reservations WHERE reservation_id=?",
        issued.reservation.reservationId,
      ).one()).toEqual({ state: "PENDING", activation_id: null, gateway_id: null, gateway_generation: null });
    });
    const preparedGateway = env.GATEWAY_RELAY.getByName(gatewayId);
    expect(await preparedGateway.qualifyMediaInventory({
      accountId: prepared.accountId, accountGeneration: prepared.accountGeneration,
      gatewayId: prepared.gatewayId, gatewayGeneration: prepared.gatewayGeneration,
      mediaAdmissionEpoch: crypto.randomUUID(), qualificationId: "synthetic-workerd-r2-v1",
      inventoryBaselineId: "synthetic-test-fresh-namespace-v1",
    })).toBe(true);
    await runInDurableObject(issued.account, (_instance, state) => {
      expect(state.storage.sql.exec(
        `SELECT state,activation_id,gateway_id,gateway_generation,
         prepared_activation_id,prepared_gateway_id,prepared_gateway_generation
         FROM reservations WHERE reservation_id=?`, issued.reservation.reservationId,
      ).one()).toEqual({ state: "PENDING", activation_id: null, gateway_id: null,
        gateway_generation: null, prepared_activation_id: prepared.activationId,
        prepared_gateway_id: prepared.gatewayId, prepared_gateway_generation: prepared.gatewayGeneration });
    });

    const response = await postTerminal(issued.accountId, crypto.randomUUID());
    expect(response.status).toBe(200);
    expect(await response.json()).toMatchObject({
      expected_token_count: 3,
      expected_gateway_count: 1,
      verified: true,
    });
    expect(
      await env.GATEWAY_DIRECTORY.getByName(gatewayId).lookup(gatewayId),
    ).toBeNull();
    expect(
      await env.GATEWAY_DIRECTORY.getByName(active.gatewayId).lookup(
        active.gatewayId,
      ),
    ).toBeNull();
    expect(await pending.token.inspect()).toMatchObject({ state: "INVALIDATED" });

    await issued.token.testReleaseCredentialBarrier();
    await expect(redeem).resolves.not.toMatchObject({ value: { gatewayId } });
  });

  it("retries after a child purge returned before the local checkpoint", async () => {
    for (const checkpoint of ["token", "gateway"] as const) {
      const gateway = await enrollGateway();
      await qualifyMediaGateway(gateway);
      const account = env.RELAY_ACCOUNT.getByName(gateway.accountId);
      await account.testFailNextTerminalCheckpoint(checkpoint);
      const operationId = crypto.randomUUID();
      const pending = await postTerminal(gateway.accountId, operationId);
      expect(pending.status).toBe(202);
      expect(await pending.json()).toMatchObject({
        state: "PURGING",
        verified: false,
        pending_reason: "cleanup_retry",
      });
      await runInDurableObject(account, async (_instance, state) => {
        state.storage.sql.exec(
          "UPDATE terminal_account_deletions SET next_retry_at = 0",
        );
        expect(await state.storage.getAlarm()).not.toBeNull();
      });
      await evictDurableObject(account);
      expect(await runDurableObjectAlarm(account)).toBe(true);
      const completed = await getTerminal(gateway.accountId, operationId);
      expect(completed.status).toBe(200);
      expect(await completed.json()).toMatchObject({
        state: "COMPLETED",
        verified: true,
      });
    }
  });

  it("retries a prepared token after directory proof but before gateway purge", async () => {
    const issued = await issueDirect();
    const gatewayId = `gw-terminal-directory-boundary-${crypto.randomUUID()}`;
    await bindSyntheticTokenRoute(issued.token, gatewayId);
    expect(
      await capture(issued.token.redeem({ envelope: syntheticEnrollmentSelection,
        secret: issued.secret,
        gatewayId,
        testFailureAfter: "initialize_gateway",
      })),
    ).toMatchObject({ error: { message: "test_injected_lost_response" } });
    const access = await runInDurableObject(
      env.GATEWAY_RELAY.getByName(gatewayId), (instance) => {
        const meta = Reflect.get(instance, "meta").call(instance);
        return { accountId: meta.account_id, accountGeneration: meta.account_generation,
          gatewayId: meta.gateway_id, gatewayGeneration: meta.gateway_generation };
      },
    );
    expect(await env.GATEWAY_RELAY.getByName(gatewayId).qualifyMediaInventory({
      ...access, mediaAdmissionEpoch: crypto.randomUUID(),
      qualificationId: "synthetic-workerd-r2-v1",
      inventoryBaselineId: "synthetic-test-fresh-namespace-v1",
    })).toBe(true);
    await issued.token.testFailNextCleanup("gateway");
    const operationId = crypto.randomUUID();

    const first = await postTerminal(issued.accountId, operationId);
    expect(first.status).toBe(202);
    expect(await first.json()).toMatchObject({ pending_reason: "cleanup_retry" });
    await runInDurableObject(
      env.GATEWAY_DIRECTORY.getByName(gatewayId),
      async (_instance, state) => {
        expect(await state.storage.get<{ state: string }>("directory"))
          .toMatchObject({ state: "TOMBSTONED" });
      },
    );

    await runInDurableObject(issued.account, async (_instance, state) => {
      expect(await state.storage.getAlarm()).not.toBeNull();
      state.storage.sql.exec(
        "UPDATE terminal_account_deletions SET next_retry_at = ?",
        0,
      );
    });
    await evictDurableObject(issued.account);
    expect(await runDurableObjectAlarm(issued.account)).toBe(true);
    expect((await getTerminal(issued.accountId, operationId)).status).toBe(200);
  });

  it("keeps an unknown legacy inventory paused with no hot alarm", async () => {
    const accountId = crypto.randomUUID();
    const account = env.RELAY_ACCOUNT.getByName(accountId);
    const tokenId = env.ENROLLMENT_TOKEN.newUniqueId();
    const seed = await account.reserveEnrollment({
      accountId,
      tokenDoId: tokenId.toString(),
      tokenGeneration: crypto.randomUUID(),
      expiresInSeconds: 300,
      observedLifecycle: { state: "ABSENT" },
    });
    if (!seed.ok) throw new Error("test_reservation_failed");
    await runInDurableObject(account, (_instance, state) => {
      state.storage.sql.exec(
        "DELETE FROM reservations",
      );
      state.storage.sql.exec("DELETE FROM account_meta");
      state.storage.sql.exec("DROP TABLE terminal_account_deletions");
      state.storage.sql.exec("DROP TABLE inventory_qualification");
      state.storage.sql.exec("DELETE FROM _sql_schema_migrations");
      state.storage.sql.exec(
        `INSERT INTO _sql_schema_migrations (version, applied_at)
         VALUES (3, ?)`,
        Date.now(),
      );
    });
    await evictDurableObject(account);

    expect(await account.getIssuanceLifecycle(accountId)).toEqual({
      state: "ABSENT",
    });
    await runInDurableObject(account, (_instance, state) => {
      expect(
        state.storage.sql
          .exec<{ state: string; baseline_id: string | null }>(
            `SELECT state, baseline_id FROM inventory_qualification
             WHERE singleton = 1`,
          )
          .one(),
      ).toEqual({ state: "UNKNOWN", baseline_id: null });
    });
    await evictDurableObject(account);

    const operationId = crypto.randomUUID();
    const response = await postTerminal(accountId, operationId);
    expect(response.status).toBe(202);
    expect(response.headers.get("retry-after")).toBe("1");
    expect(await response.json()).toEqual({
      account_id: accountId,
      operation_id: operationId,
      state: "PURGING",
      verified: false,
      pending_reason: "inventory_unqualified",
      inventory_version: 2,
      started_at: expect.any(Number),
    });
    await runInDurableObject(account, async (_instance, state) => {
      expect(
        state.storage.sql
          .exec<{ state: string; baseline_id: string | null }>(
            `SELECT state, baseline_id FROM inventory_qualification
             WHERE singleton = 1`,
          )
          .one(),
      ).toEqual({ state: "UNKNOWN", baseline_id: null });
      expect(await state.storage.getAlarm()).toBeNull();
    });
  });

  it("finishes known cleanup before pausing an unknown inventory", async () => {
    const first = await enrollPaidGateway();
    await qualifyMediaGateway(first);
    const second = await enrollPaidGateway(first.accountId);
    await qualifyMediaGateway(second);
    const account = env.RELAY_ACCOUNT.getByName(first.accountId);
    const sockets: Awaited<ReturnType<typeof connectHermes>>[] = [];
    for (const [index, gateway] of [first, second].entries()) {
      const channel = await gateway.stub.createChannel({
        ...gateway.access,
        displayName: `Unknown cleanup ${index}`,
      });
      const submittingDeviceId = crypto.randomUUID();
      await gateway.stub.registerDevice({ ...gateway.access, deviceId: submittingDeviceId });

      await gateway.stub.submitUserMessage({
        ...gateway.access,
        channelId: channel.channelId,
        clientMessageId: `unknown-cleanup-${index}`,
        text: `private cleanup payload ${index}`,
      });
      const socket = await connectStockFixtureHermes(gateway);
      socket.send({ type: "hello", platform: "relay", botId: "" });
      await socket.next();
      await socket.next();
      sockets.push(socket);
    }
    const tokenDoIds = await runInDurableObject(
      account,
      (_instance, state) =>
        state.storage.sql
          .exec<{ token_do_id: string }>(
            "SELECT token_do_id FROM reservations ORDER BY created_at",
          )
          .toArray()
          .map((row) => row.token_do_id),
    );
    expect(tokenDoIds).toHaveLength(2);
    const firstToken = env.ENROLLMENT_TOKEN.get(
      env.ENROLLMENT_TOKEN.idFromString(tokenDoIds[0]!),
    );
    const secondToken = env.ENROLLMENT_TOKEN.get(
      env.ENROLLMENT_TOKEN.idFromString(tokenDoIds[1]!),
    );
    await runInDurableObject(account, (_instance, state) => {
      state.storage.sql.exec("DROP TABLE terminal_account_deletions");
      state.storage.sql.exec("DROP TABLE inventory_qualification");
      state.storage.sql.exec(
        "DELETE FROM _sql_schema_migrations WHERE version >= 4",
      );
      state.storage.sql.exec(
        `INSERT OR IGNORE INTO _sql_schema_migrations (version, applied_at)
         VALUES (3, ?)`,
        Date.now(),
      );
    });
    await evictDurableObject(account);
    expect(await account.getIssuanceLifecycle(first.accountId))
      .toMatchObject({ state: "ACTIVE" });
    await firstToken.testFailNextCleanup("account");

    const operationId = crypto.randomUUID();
    const firstRound = await postTerminal(first.accountId, operationId);
    expect(firstRound.status).toBe(202);
    expect(await firstRound.json()).toMatchObject({
      state: "PURGING",
      verified: false,
      pending_reason: "cleanup_retry",
    });
    expect(await firstToken.testTerminalPurgeCallCount()).toBe(1);
    expect(await secondToken.testTerminalPurgeCallCount()).toBe(0);
    expect(await first.stub.getStatus(first.access)).toMatchObject({
      state: "active",
    });
    expect(await second.stub.getStatus(second.access)).toMatchObject({
      state: "active",
    });

    await runInDurableObject(account, async (_instance, state) => {
      expect(await state.storage.getAlarm()).not.toBeNull();
      state.storage.sql.exec(
        "UPDATE terminal_account_deletions SET next_retry_at = 0",
      );
    });
    expect(await runDurableObjectAlarm(account)).toBe(true);

    const paused = await getTerminal(first.accountId, operationId);
    expect(paused.status).toBe(202);
    expect(await paused.json()).toMatchObject({
      state: "PURGING",
      verified: false,
      pending_reason: "inventory_unqualified",
    });
    expect(await firstToken.testTerminalPurgeCallCount()).toBe(2);
    expect(await secondToken.testTerminalPurgeCallCount()).toBe(1);
    expect(await firstToken.inspect()).toMatchObject({ state: "INVALIDATED" });
    expect(await secondToken.inspect()).toMatchObject({ state: "INVALIDATED" });
    for (const [index, gateway] of [first, second].entries()) {
      await runInDurableObject(gateway.stub, (_instance, state) => {
        for (const table of payloadTables) {
          expect(
            state.storage.sql
              .exec<{ count: number }>(`SELECT COUNT(*) AS count FROM ${table}`)
              .one().count,
            `${index}:${table}`,
          ).toBe(0);
        }
      });
      expect(
        await env.GATEWAY_DIRECTORY.getByName(gateway.gatewayId).lookup(
          gateway.gatewayId,
        ),
      ).toBeNull();
      await expect(sockets[index]!.closed()).resolves.toMatchObject({
        code: 4401,
      });
    }
    await runInDurableObject(account, async (_instance, state) => {
      expect(await state.storage.getAlarm()).toBeNull();
      expect(
        state.storage.sql
          .exec<{ count: number }>(
            `SELECT COUNT(*) AS count FROM reservations
             WHERE terminal_token_verified = 1`,
          )
          .one().count,
      ).toBe(2);
    });
    expect(await runDurableObjectAlarm(account)).toBe(false);
  });

  it("preserves a weak legacy token tombstone as unqualified evidence", async () => {
    const issued = await issueDirect();
    await issued.token.testFailNextCleanup("account");
    expect(await issued.token.invalidate(issued.reservation)).toBe(false);
    await runInDurableObject(issued.token, (_instance, state) => {
      state.storage.sql.exec(
        `UPDATE token_tombstones SET token_do_id = NULL, account_id = NULL,
             account_generation = NULL, reservation_id = NULL,
             operation_id = NULL WHERE singleton = 1`,
      );
      const columns = state.storage.sql
        .exec<{ name: string }>("PRAGMA table_info(token_tombstones)")
        .toArray()
        .map((column) => column.name);
      state.storage.sql.exec(
        "DROP TRIGGER IF EXISTS token_blocks_weak_prepared_compaction",
      );
      state.storage.sql.exec(
        "DROP TRIGGER IF EXISTS token_blocks_weak_prepared_update",
      );
      for (const column of [
        "activation_id",
        "gateway_id",
        "gateway_generation",
        "prepared_gateway_verified",
        "prepared_gateway_proof_json",
      ]) {
        if (columns.includes(column)) {
          state.storage.sql.exec(
            `ALTER TABLE token_tombstones DROP COLUMN ${column}`,
          );
        }
      }
      for (const column of ["claimed_at", "envelope_format_version", "enrollment_signing_key_version", "gateway_id_key_version", "assigned_gateway_id"]) {
        state.storage.sql.exec(`ALTER TABLE enrollment_token DROP COLUMN ${column}`);
      }
      for (const prefix of ["token_secret", "credential"]) {
        state.storage.sql.exec(`ALTER TABLE enrollment_token DROP COLUMN ${prefix}_format_version`);
        state.storage.sql.exec(`ALTER TABLE enrollment_token DROP COLUMN ${prefix}_key_version`);
      }
      state.storage.sql.exec("DELETE FROM _sql_schema_migrations");
      state.storage.sql.exec(
        `INSERT INTO _sql_schema_migrations (version, applied_at)
         VALUES (5, ?)`,
        Date.now(),
      );
    });
    await evictDurableObject(issued.token);

    const response = await postTerminal(issued.accountId, crypto.randomUUID());
    expect(response.status).toBe(202);
    expect(await response.json()).toMatchObject({
      pending_reason: "inventory_unqualified",
      verified: false,
    });
    await runInDurableObject(issued.token, (_instance, state) => {
      expect(
        state.storage.sql
          .exec<{ version: number }>(
            "SELECT MAX(version) AS version FROM _sql_schema_migrations",
          )
          .one().version,
      ).toBe(10);
      expect(
        state.storage.sql
          .exec<{
            account_id: string | null;
            activation_id: string | null;
            gateway_id: string | null;
            gateway_generation: string | null;
            prepared_gateway_verified: number;
          }>(
            `SELECT account_id, activation_id, gateway_id, gateway_generation,
                    prepared_gateway_verified
             FROM token_tombstones WHERE singleton = 1`,
          )
          .one(),
      ).toEqual({
        account_id: null,
        activation_id: null,
        gateway_id: null,
        gateway_generation: null,
        prepared_gateway_verified: 0,
      });
    });
  });

  it("preserves weak legacy gateway and directory tombstones", async () => {
    const gateway = await enrollGateway();
    const directory = env.GATEWAY_DIRECTORY.getByName(gateway.gatewayId);
    expect(await directory.tombstone(gateway.access)).toBe(true);
    expect(await gateway.stub.purge(gateway.access)).toBe(true);
    await runInDurableObject(directory, async (_instance, state) => {
      await state.storage.put("directory", {
        state: "TOMBSTONED",
        gatewayId: gateway.gatewayId,
        gatewayGeneration: gateway.access.gatewayGeneration,
      });
    });
    await runInDurableObject(gateway.stub, (_instance, state) => {
      state.storage.sql.exec(
        `UPDATE gateway_tombstones SET account_id = NULL,
             account_generation = NULL, operation_id = NULL
         WHERE singleton = 1`,
      );
      dropFingerprintFixtureTags(state.storage.sql);
      for (const [table, prefix] of [["gateway_meta", "credential"], ["device_push_registrations", "token"]]) {
        state.storage.sql.exec(`ALTER TABLE ${table} DROP COLUMN ${prefix}_format_version`);
        state.storage.sql.exec(`ALTER TABLE ${table} DROP COLUMN ${prefix}_key_version`);
      }
      state.storage.sql.exec(
        "DELETE FROM _sql_schema_migrations WHERE version >= 7",
      );
    });
    await evictDurableObject(gateway.stub);

    const response = await postTerminal(gateway.accountId, crypto.randomUUID());
    expect(response.status).toBe(202);
    expect(await response.json()).toMatchObject({
      pending_reason: "inventory_unqualified",
      verified: false,
    });
    await runInDurableObject(directory, async (_instance, state) => {
      expect(await state.storage.get<Record<string, unknown>>("directory"))
        .not.toHaveProperty("accountId");
    });
    await runInDurableObject(gateway.stub, (_instance, state) => {
      expect(
        state.storage.sql
          .exec<{ account_id: string | null }>(
            "SELECT account_id FROM gateway_tombstones WHERE singleton = 1",
          )
          .one().account_id,
      ).toBeNull();
      expect(
        state.storage.sql
          .exec<{ version: number }>(
            "SELECT MAX(version) AS version FROM _sql_schema_migrations",
          )
          .one().version,
      ).toBe(14);
    });
  });

  it("fails closed when a child carries a different strong identity", async () => {
    const issued = await issueDirect();
    const differentAccountId = crypto.randomUUID();
    await runInDurableObject(issued.token, (_instance, state) => {
      state.storage.sql.exec(
        "UPDATE enrollment_token SET account_id = ? WHERE singleton = 1",
        differentAccountId,
      );
    });

    const response = await postTerminal(issued.accountId, crypto.randomUUID());
    expect(response.status).toBe(202);
    expect(await response.json()).toMatchObject({
      pending_reason: "inventory_unqualified",
      verified: false,
    });
    await runInDurableObject(issued.token, (_instance, state) => {
      expect(
        state.storage.sql
          .exec<{ account_id: string }>(
            "SELECT account_id FROM enrollment_token WHERE singleton = 1",
          )
          .one().account_id,
      ).toBe(differentAccountId);
    });
  });

  it("uses all 25 automatic rounds and their real backoff before pausing", async () => {
    const issued = await issueDirect();
    await withAccountClock(issued.account, async (clock) => {
      const operationId = crypto.randomUUID();
      await withFailedTerminalChild(issued.account, async () => {
        expect((await postTerminal(issued.accountId, operationId)).status).toBe(202);

        for (let attempt = 1; attempt <= 25; attempt += 1) {
          await runInDurableObject(issued.account, async (_instance, state) => {
            expect(await state.storage.getAlarm()).not.toBeNull();
            state.storage.sql.exec(
              "UPDATE terminal_account_deletions SET next_retry_at = 0",
            );
          });
          const before = Date.now();
          expect(await clock.runAlarm()).toBe(true);
          await runInDurableObject(issued.account, async (_instance, state) => {
            const row = state.storage.sql
              .exec<{
                automatic_attempts: number;
                next_retry_at: number | null;
                pending_reason: string;
              }>(
                `SELECT automatic_attempts, next_retry_at, pending_reason
                 FROM terminal_account_deletions WHERE singleton = 1`,
              )
              .one();
            expect(row.automatic_attempts).toBe(attempt);
            if (attempt < 25) {
              const delays = [1, 2, 4, 8, 16, 30, 60, 120, 300];
              const delay = delays[Math.min(attempt, delays.length - 1)]! * 1_000;
              expect(row.pending_reason).toBe("cleanup_retry");
              expect(row.next_retry_at).not.toBeNull();
              expect(row.next_retry_at).toBe(before + delay);
              expect(await state.storage.getAlarm()).not.toBeNull();
            } else {
              expect(row.pending_reason).toBe("automatic_retries_exhausted");
              expect(row.next_retry_at).toBeNull();
              expect(await state.storage.getAlarm()).toBeNull();
            }
          });
        }

        const exhausted = await getTerminal(issued.accountId, operationId);
        expect(exhausted.status).toBe(202);
        expect(await exhausted.json()).toMatchObject({
          pending_reason: "automatic_retries_exhausted",
        });
        await runInDurableObject(issued.account, async (_instance, state) => {
          expect(
            state.storage.sql
              .exec<{ automatic_attempts: number }>(
                `SELECT automatic_attempts FROM terminal_account_deletions
                 WHERE singleton = 1`,
              )
              .one().automatic_attempts,
          ).toBe(25);
          expect(await state.storage.getAlarm()).toBeNull();
        });
      });
      const explicit = await postTerminal(issued.accountId, operationId);
      expect(explicit.status).toBe(200);
      expect(await explicit.json()).toMatchObject({ state: "COMPLETED" });
    });
  });

  it("uses the saved one-second alarm after a settled first failure", async () => {
    const issued = await issueDirect();
    await withAccountClock(issued.account, async (clock) => {
      await withFailedTerminalChild(issued.account, async () => {
        const operationId = crypto.randomUUID();
        const before = Date.now();

        const response = await postTerminal(issued.accountId, operationId);
        expect(response.status).toBe(202);
        await runInDurableObject(issued.account, async (_instance, state) => {
          const row = state.storage.sql
            .exec<{
              automatic_attempts: number;
              next_retry_at: number;
              pending_reason: string;
            }>(
              `SELECT automatic_attempts, next_retry_at, pending_reason
               FROM terminal_account_deletions WHERE singleton = 1`,
            )
            .one();
          const alarm = await state.storage.getAlarm();
          expect(row).toMatchObject({
            automatic_attempts: 0,
            pending_reason: "cleanup_retry",
          });
          expect(row.next_retry_at).toBe(before + 1_000);
          expect(alarm).toBe(row.next_retry_at);
        });

        await runInDurableObject(issued.account, async (_instance, state) => {
          const future = Date.now() + 60_000;
          state.storage.sql.exec(
            "UPDATE terminal_account_deletions SET next_retry_at = ?",
            future,
          );
          await state.storage.setAlarm(future);
        });
        const retryBefore = Date.now();
        const retry = await postTerminal(issued.accountId, operationId);
        expect(retry.status).toBe(202);
        await runInDurableObject(issued.account, async (_instance, state) => {
          const row = state.storage.sql
            .exec<{ next_retry_at: number }>(
              `SELECT next_retry_at FROM terminal_account_deletions
               WHERE singleton = 1`,
            )
            .one();
          const alarm = await state.storage.getAlarm();
          expect(row.next_retry_at).toBe(retryBefore + 1_000);
          expect(alarm).toBe(row.next_retry_at);
        });
      });
    });
  });

  it("clears rejected local round work so the same operation can retry", async () => {
    const issued = await issueDirect();
    await issued.account.testFailNextTerminalFinish();
    const operationId = crypto.randomUUID();

    expect((await postTerminal(issued.accountId, operationId)).status).toBe(503);
    const retry = await postTerminal(issued.accountId, operationId);
    expect(retry.status).toBe(200);
    expect(await retry.json()).toMatchObject({
      state: "COMPLETED",
      verified: true,
    });
  });

  it("keeps a held child owned when post-timeout alarm scheduling fails", async () => {
    const issued = await issueDirect();
    await withAccountClock(issued.account, async (clock) => {
      await issued.token.testArmTerminalPurgeBarrier();
      try {
        const operationId = crypto.randomUUID();
        const first = postTerminal(issued.accountId, operationId);
        await issued.token.testWaitForTerminalPurgeBarrier();
        await issued.account.testFailNextTerminalSchedule();
        await clock.expireChild();

        expect((await first).status).toBe(503);
        expect((await postTerminal(issued.accountId, operationId)).status).toBe(503);
        expect(await issued.token.testTerminalPurgeCallCount()).toBe(1);

        await issued.token.testReleaseTerminalPurgeBarrier();
        // Join the owner's late-result continuation, including alarm persistence.
        await clock.joinLateWork();
        await runInDurableObject(issued.account, async (_instance, state) => {
          const retry = state.storage.sql.exec<{ next_retry_at: number }>(
            "SELECT next_retry_at FROM terminal_account_deletions WHERE singleton=1",
          ).one();
          expect(await state.storage.getAlarm()).toBe(retry.next_retry_at);
          state.storage.sql.exec(
            "UPDATE terminal_account_deletions SET next_retry_at = 0",
          );
        });
        expect(await clock.runAlarm()).toBe(true);
        expect((await getTerminal(issued.accountId, operationId)).status).toBe(200);
        expect(await issued.token.testTerminalPurgeCallCount()).toBe(2);
      } finally {
        await issued.token.testReleaseTerminalPurgeBarrier();
        await clock.joinLateWork();
      }
    });
  }, 10_000);

  it("coalesces a held child RPC and retries its unknown late result", async () => {
    const issued = await issueDirect();
    await withAccountClock(issued.account, async (clock) => {
      const observedLifecycle = await issued.account.getIssuanceLifecycle(
        issued.accountId,
      );
      await issued.token.testArmTerminalPurgeBarrier();
      try {
        const operationId = crypto.randomUUID();
        const first = postTerminal(issued.accountId, operationId);
        await issued.token.testWaitForTerminalPurgeBarrier();
        await clock.expireChild();
        await runInDurableObject(issued.account, (_instance, state) => {
          expect(
            state.storage.sql
              .exec<{ operation_id: string; expected_token_count: number }>(
                `SELECT operation_id, expected_token_count
                 FROM terminal_account_deletions WHERE singleton = 1`,
              )
              .one(),
          ).toEqual({ operation_id: operationId, expected_token_count: 1 });
        });
        expect(
          await issued.account.reserveEnrollment({
            accountId: issued.accountId,
            tokenDoId: env.ENROLLMENT_TOKEN.newUniqueId().toString(),
            tokenGeneration: crypto.randomUUID(),
            expiresInSeconds: 300,
            observedLifecycle,
          }),
        ).toEqual({ ok: false, code: "account_deleting" });
        const second = postTerminal(issued.accountId, operationId);
        const [firstResponse, secondResponse] = await Promise.all([first, second]);
        expect(firstResponse.status).toBe(202);
        expect(secondResponse.status).toBe(202);
        expect(await issued.token.testTerminalPurgeCallCount()).toBe(1);

        for (let alarm = 0; alarm < 3; alarm += 1) {
          const before = Date.now();
          await runInDurableObject(issued.account, async (_instance, state) => {
            const scheduled = await state.storage.getAlarm();
            expect(scheduled).not.toBeNull();
            expect(scheduled).toBe(before + 30_000);
          });
          expect(await clock.runAlarm()).toBe(true);
          expect(await issued.token.testTerminalPurgeCallCount()).toBe(1);
          await runInDurableObject(issued.account, async (_instance, state) => {
            expect(
              state.storage.sql
                .exec<{ automatic_attempts: number }>(
                  `SELECT automatic_attempts FROM terminal_account_deletions
                   WHERE singleton = 1`,
                )
                .one().automatic_attempts,
            ).toBe(0);
            expect(await state.storage.getAlarm()).toBe(
              before + 30_000,
            );
          });
        }

        await issued.token.testReleaseTerminalPurgeBarrier();
        // Join the owner's late-result continuation, including alarm persistence.
        await clock.joinLateWork();
        await runInDurableObject(issued.account, async (_instance, state) => {
          const retry = state.storage.sql.exec<{ next_retry_at: number }>(
            "SELECT next_retry_at FROM terminal_account_deletions WHERE singleton=1",
          ).one();
          expect(await state.storage.getAlarm()).toBe(retry.next_retry_at);
          state.storage.sql.exec(
            "UPDATE terminal_account_deletions SET next_retry_at = 0",
          );
        });
        expect(await clock.runAlarm()).toBe(true);
        expect((await getTerminal(issued.accountId, operationId)).status).toBe(200);
        expect(await issued.token.testTerminalPurgeCallCount()).toBe(2);
      } finally {
        await issued.token.testReleaseTerminalPurgeBarrier();
        await clock.joinLateWork();
      }
    });
  }, 10_000);

  it("deletes account-local operational rows before durable completion", async () => {
    const issued = await issueDirect();
    expect(
      await issued.account.consumeAppRate({
        accountId: issued.accountId,
        kind: "read",
      }),
    ).toMatchObject({ allowed: true });
    expect(
      await issued.account.consumeAppRate({
        accountId: issued.accountId,
        kind: "write",
      }),
    ).toMatchObject({ allowed: true });

    const operationId = crypto.randomUUID();
    expect((await postTerminal(issued.accountId, operationId)).status).toBe(200);
    await runInDurableObject(issued.account, (_instance, state) => {
      for (const table of ["account_meta", "rate_windows"] as const) {
        expect(
          state.storage.sql
            .exec<{ count: number }>(`SELECT COUNT(*) AS count FROM ${table}`)
            .one().count,
          table,
        ).toBe(0);
      }
      expect(
        state.storage.sql
          .exec<{ count: number }>(
            "SELECT COUNT(*) AS count FROM terminal_account_deletions",
          )
          .one().count,
      ).toBe(1);
      expect(
        state.storage.sql
          .exec<{ count: number }>(
            "SELECT COUNT(*) AS count FROM reservations",
          )
          .one().count,
      ).toBe(1);
    });

    await evictDurableObject(issued.account);
    expect((await getTerminal(issued.accountId, operationId)).status).toBe(200);
    const admission = await SELF.fetch(
      "https://relay.test/v1/relay/enrollment-tokens",
      {
        method: "POST",
        headers: {
          authorization: `Bearer test-account:${issued.accountId}`,
          "content-type": "application/json",
        },
        body: "{}",
      },
    );
    expect(admission.status).toBe(409);
  });

  it("keeps PURGING and COMPLETED fences through reset and migration replay", async () => {
    const issued = await issueDirect();
    await issued.account.testFailNextTerminalCheckpoint("token");
    const operationId = crypto.randomUUID();
    expect((await postTerminal(issued.accountId, operationId)).status).toBe(202);

    const resetWhilePurging = await SELF.fetch(
      `https://relay.test/internal/v1/accounts/${issued.accountId}/purge`,
      {
        method: "POST",
        headers: serviceHeaders({
          "if-match": `"${issued.reservation.accountGeneration}"`,
        }),
      },
    );
    expect(resetWhilePurging.status).toBe(204);
    await replayAccountMigration(issued.account);
    expect((await getTerminal(issued.accountId, operationId)).status).toBe(202);

    const completed = await postTerminal(issued.accountId, operationId);
    expect(completed.status).toBe(200);
    const body = await completed.json();
    const resetAfterCompletion = await SELF.fetch(
      `https://relay.test/internal/v1/accounts/${issued.accountId}/purge`,
      {
        method: "POST",
        headers: serviceHeaders({
          "if-match": `"${issued.reservation.accountGeneration}"`,
        }),
      },
    );
    expect(resetAfterCompletion.status).toBe(204);
    await replayAccountMigration(issued.account);
    const replay = await getTerminal(issued.accountId, operationId);
    expect(replay.status).toBe(200);
    expect(await replay.json()).toEqual(body);
    expect(
      await issued.account.reserveEnrollment({
        accountId: issued.accountId,
        tokenDoId: env.ENROLLMENT_TOKEN.newUniqueId().toString(),
        tokenGeneration: crypto.randomUUID(),
        expiresInSeconds: 300,
        observedLifecycle: await issued.account.getIssuanceLifecycle(
          issued.accountId,
        ),
      }),
    ).toEqual({ ok: false, code: "account_deleting" });
  });

  it("keeps the old reset reusable for a nonterminal account", async () => {
    const gateway = await enrollGateway();
    const reset = await SELF.fetch(
      `https://relay.test/internal/v1/accounts/${gateway.accountId}/purge`,
      {
        method: "POST",
        headers: serviceHeaders({
          "if-match": `"${gateway.access.accountGeneration}"`,
        }),
      },
    );
    expect(reset.status).toBe(204);
    const operationId = crypto.randomUUID();
    expect((await getTerminal(gateway.accountId, operationId)).status).toBe(404);
    const reused = await enrollGateway(gateway.accountId);
    expect(reused.access.accountGeneration)
      .not.toBe(gateway.access.accountGeneration);
    await qualifyMediaGateway(reused);
    const terminal = await postTerminal(gateway.accountId, operationId);
    expect(terminal.status).toBe(200);
    expect(await terminal.json()).toMatchObject({
      inventory_baseline_id: "synthetic-test-fresh-namespace-v1",
      expected_token_count: 1,
      expected_gateway_count: 1,
    });
  });

  it("binds only the real prepared identity and preserves it through restart", async () => {
    const issued = await issueDirect();
    const gatewayId = `gw-prepared-identity-${crypto.randomUUID()}`;
    await bindSyntheticTokenRoute(issued.token, gatewayId);
    await issued.token.testArmCredentialBarrier();
    const redeem = capture(issued.token.redeem({ envelope: syntheticEnrollmentSelection, secret: issued.secret, gatewayId }));
    await issued.token.testWaitForCredentialBarrier();
    try {
      const prepared = await issued.token.readPreparedIdentity(issued.reservation);
      if (prepared === null) throw new Error("missing_prepared_identity");
      for (const field of ["accountId", "accountGeneration", "reservationId", "tokenGeneration"] as const) {
        expect(await issued.token.readPreparedIdentity({ ...issued.reservation, [field]: crypto.randomUUID() })).toBeNull();
      }
      const fake = env.ENROLLMENT_TOKEN.get(env.ENROLLMENT_TOKEN.newUniqueId());
      expect(await fake.readPreparedIdentity(issued.reservation)).toBeNull();
      const gateway = env.GATEWAY_RELAY.getByName(gatewayId);
      const qualification = qualificationFor(prepared);
      expect(await gateway.qualifyMediaInventory({ ...qualification, gatewayGeneration: crypto.randomUUID() })).toBe(false);
      expect(await issued.account.recordMediaAdmission(qualification)).toBe(true);
      await runInDurableObject(gateway, (_instance, state) => {
        expect(state.storage.sql.exec<{ count: number }>(
          "SELECT COUNT(*) AS count FROM sqlite_master WHERE name='media_admission_epochs'").one().count).toBe(0);
      });
      const before = await runInDurableObject(issued.account, (_instance, state) => {
        const row = state.storage.sql.exec("SELECT * FROM reservations").one();
        expect(() => state.storage.sql.exec(
          "UPDATE reservations SET prepared_gateway_generation=NULL")).toThrow();
        return row;
      });
      await evictDurableObject(issued.account);
      expect(await gateway.qualifyMediaInventory(qualification)).toBe(true);
      expect(await gateway.qualifyMediaInventory(qualification)).toBe(true);
      expect(await gateway.qualifyMediaInventory({ ...qualification, mediaAdmissionEpoch: crypto.randomUUID() })).toBe(false);
      expect(await issued.account.beginActivation({ ...prepared, activationId: crypto.randomUUID() })).toBe(false);
      await runInDurableObject(issued.account, (_instance, state) => {
        expect(state.storage.sql.exec("SELECT * FROM reservations").one()).toEqual(before);
      });
      expect(await issued.account.getActiveGateway(issued.accountId, gatewayId)).toBeNull();
      await runInDurableObject(gateway, (instance) => {
        expect(Reflect.get(instance, "meta").call(instance)).toBeNull();
      });
    } finally { await issued.token.testReleaseCredentialBarrier(); }
    expect(await redeem).toMatchObject({ value: { gatewayId } });
  });

  it("upgrades old reservation rows without guessing a prepared identity", async () => {
    const issued = await issueDirect();
    const before = await runInDurableObject(issued.account, (_instance, state) => {
      for (const trigger of ["reservation_prepared_shape_insert", "reservation_prepared_shape_update",
        "reservation_prepared_immutable", "account_blocks_weak_media_reservation_delete"]) {
        state.storage.sql.exec(`DROP TRIGGER ${trigger}`);
      }
      for (const column of ["prepared_activation_id", "prepared_gateway_id", "prepared_gateway_generation"]) {
        state.storage.sql.exec(`ALTER TABLE reservations DROP COLUMN ${column}`);
      }
      return state.storage.sql.exec("SELECT * FROM reservations").one();
    });
    await evictDurableObject(issued.account);
    await runInDurableObject(issued.account, (_instance, state) => {
      expect(state.storage.sql.exec("SELECT * FROM reservations").one()).toEqual({ ...before,
        prepared_activation_id: null, prepared_gateway_id: null, prepared_gateway_generation: null });
      expect(() => state.storage.sql.exec("UPDATE reservations SET prepared_activation_id=?",
        crypto.randomUUID())).toThrow("invalid_prepared_identity");
    });
    await evictDurableObject(issued.account);
    expect(await issued.account.confirmTokenIssued(issued.reservation)).toBe(true);
  });

  it("keeps active gateway qualification valid after its claimed token expires", async () => {
    const issued = await issueDirect();
    const gatewayId = `gw-claimed-expiry-${crypto.randomUUID()}`;
    await bindSyntheticTokenRoute(issued.token, gatewayId);
    await issued.token.redeem({ envelope: syntheticEnrollmentSelection, secret: issued.secret, gatewayId });
    await runInDurableObject(issued.token, (_instance, state) => {
      state.storage.sql.exec("UPDATE enrollment_token SET expires_at=0");
    });
    await runDurableObjectAlarm(issued.token);
    const access = await issued.account.getActiveGateway(issued.accountId, gatewayId);
    if (access === null) throw new Error("missing_gateway");
    expect(await env.GATEWAY_RELAY.getByName(gatewayId).qualifyMediaInventory(qualificationFor(access))).toBe(true);
    expect((await postTerminal(issued.accountId, crypto.randomUUID())).status).toBe(200);
  });

  it("replays ordinary cleanup after eviction without creating terminal proof", async () => {
    const issued = await issueDirect();
    const gatewayId = `gw-reset-replay-${crypto.randomUUID()}`;
    await bindSyntheticTokenRoute(issued.token, gatewayId);
    await issued.token.redeem({ envelope: syntheticEnrollmentSelection, secret: issued.secret, gatewayId });
    const access = await issued.account.getActiveGateway(issued.accountId, gatewayId);
    if (access === null) throw new Error("missing_gateway");
    const gateway = env.GATEWAY_RELAY.getByName(gatewayId);
    await runInDurableObject(gateway, (instance) => {
      instance.testSetMediaBucket(new Proxy({} as R2Bucket, {
        get() { throw new Error("ordinary_reset_must_not_touch_r2"); },
      }));
    });
    await issued.account.beginDeletion(issued.accountId, access.accountGeneration);
    await issued.token.testFailNextOrdinaryAccountResponse();
    expect(await issued.token.invalidate(issued.reservation)).toBe(false);
    await evictDurableObject(issued.token);
    await evictDurableObject(gateway);
    expect(await issued.token.invalidate(issued.reservation)).toBe(true);
    expect(await gateway.purge(access)).toBe(true);
    const operationId = crypto.randomUUID();
    expect(await gateway.purgeTerminal({ ...access, operationId, deadlineAt: Date.now() + 5000 }))
      .toMatchObject({ outcome: "UNQUALIFIED", mediaAbsence: null });
    expect(await issued.token.purgeTerminal({ ...issued.reservation, operationId, deadlineAt: Date.now() + 5000 }))
      .toMatchObject({ outcome: "UNQUALIFIED" });
    expect(await issued.account.finishDeletion({ accountId: issued.accountId,
      accountGeneration: access.accountGeneration })).toBe(true);
    expect((await enrollGateway(issued.accountId)).access.accountGeneration).not.toBe(access.accountGeneration);
  });

  it.each(["partial", "qualified", "unknown-baseline", "malformed-identity"] as const)(
    "ordinary reset keeps %s authority and reservations", async (kind) => {
      const gateway = await enrollGateway();
      const account = env.RELAY_ACCOUNT.getByName(gateway.accountId);
      const qualification = qualificationFor(gateway.access);
      if (kind === "partial") expect(await account.recordMediaAdmission(qualification)).toBe(true);
      if (kind === "qualified") expect(await gateway.stub.qualifyMediaInventory(qualification)).toBe(true);
      if (kind === "unknown-baseline" || kind === "malformed-identity") {
        await runInDurableObject(account, (_instance, state) => {
          if (kind === "unknown-baseline") {
            state.storage.sql.exec("UPDATE inventory_qualification SET state='UNKNOWN',baseline_id=NULL");
          } else {
            state.storage.sql.exec("UPDATE reservations SET token_generation='invalid'");
          }
        });
      }
      const before = await runInDurableObject(account, (_instance, state) =>
        state.storage.sql.exec("SELECT * FROM reservations").toArray());
      // Media debt is now refused up front, before any deletion side effect;
      // the other kinds still fail mid-flight exactly as before.
      const latched = kind === "partial" || kind === "qualified";
      const refusal = latched ? 409 : 503;
      expect((await ordinaryReset(gateway.access)).status).toBe(refusal);
      await evictDurableObject(account);
      expect((await ordinaryReset(gateway.access)).status).toBe(refusal);
      await runInDurableObject(account, (_instance, state) => {
        expect(state.storage.sql.exec("SELECT * FROM reservations").toArray()).toEqual(before);
      });
      // A refused-up-front reset leaves the gateway fully serving, so its own
      // qualification still replays; a mid-flight failure still fences it.
      expect(await gateway.stub.qualifyMediaInventory(qualification)).toBe(latched);
    },
  );

  it("refuses an ordinary reset raced by a recorded qualification", async () => {
    const gateway = await enrollGateway();
    const account = env.RELAY_ACCOUNT.getByName(gateway.accountId);
    await account.testArmMediaQualificationBarrier("recorded");
    const qualify = gateway.stub.qualifyMediaInventory(qualificationFor(gateway.access));
    try {
      await account.testWaitForMediaQualificationBarrier();
      // The latch is already recorded here, so the reset is refused before it
      // can invalidate the token or tombstone the directory. The held reply
      // therefore lands on an untouched gateway instead of a half-deleted one.
      expect((await ordinaryReset(gateway.access)).status).toBe(409);
    } finally { await account.testReleaseMediaQualificationBarrier(); }
    expect(await qualify).toBe(true);
    await runInDurableObject(gateway.stub, (_instance, state) => {
      expect(state.storage.sql.exec<{ count: number }>(
        "SELECT COUNT(*) AS count FROM media_admission_epochs").one().count).toBe(1);
    });
    expect(
      await env.GATEWAY_DIRECTORY.getByName(gateway.gatewayId).lookup(gateway.gatewayId),
    ).toEqual(gateway.access);
  });

  it.each(["reset", "terminal", "invalidate", "activation"] as const)(
    "rechecks a token identity reply held across %s", async (transition) => {
      const issued = await issueDirect();
      const gatewayId = `gw-prepared-wait-${crypto.randomUUID()}`;
    await bindSyntheticTokenRoute(issued.token, gatewayId);
      await issued.token.testArmCredentialBarrier();
      const redeem = capture(issued.token.redeem({ envelope: syntheticEnrollmentSelection, secret: issued.secret, gatewayId }));
      await issued.token.testWaitForCredentialBarrier();
      const prepared = await issued.token.readPreparedIdentity(issued.reservation);
      if (prepared === null) throw new Error("missing_prepared_identity");
      await issued.account.testArmMediaQualificationBarrier("identity");
      const gateway = env.GATEWAY_RELAY.getByName(gatewayId);
      // Captured at creation: under load the held reply can reject while the
      // transitions below are still awaited, and an unobserved rejection fails
      // the whole file even when every assertion passes.
      const qualify = capture(gateway.qualifyMediaInventory(qualificationFor(prepared)));
      try {
        await issued.account.testWaitForMediaQualificationBarrier();
        if (transition === "reset") await issued.account.beginDeletion(issued.accountId, prepared.accountGeneration);
        if (transition === "terminal") await issued.account.beginTerminalPurge({
          accountId: issued.accountId, operationId: crypto.randomUUID(),
        });
        if (transition === "invalidate") {
          await issued.token.testFailNextCleanup("directory");
          expect(await issued.token.invalidate(issued.reservation)).toBe(false);
        }
        if (transition === "activation") {
          await issued.token.testReleaseCredentialBarrier();
          expect(await redeem).toMatchObject({ value: { gatewayId } });
        }
      } finally {
        await issued.account.testReleaseMediaQualificationBarrier();
        await issued.token.testReleaseCredentialBarrier();
      }
      if (transition === "activation") {
        expect(await qualify).toEqual({ value: true });
      } else {
        // The qualification must never succeed. Since a gateway object that
        // never held a lifecycle now really purges (bead chatapp-yoxm.16), the
        // `terminal` round completes while this reply is held, and the
        // account's operation identity moves underneath it: that is reported
        // as the UNKNOWN `operation_paused` rather than as a confirmed
        // refusal. Both are refusals, and neither may latch the account — the
        // assertion below is what binds.
        const settled = await qualify;
        expect("value" in settled ? settled.value : false).toBe(false);
      }
      await redeem;
      if (transition !== "activation") await runInDurableObject(issued.account, (_instance, state) => {
        expect(state.storage.sql.exec<{ count: number }>(
          "SELECT COUNT(*) AS count FROM reservations WHERE media_proof_required=1").one().count).toBe(0);
      });
    },
  );

  it("rejects future account and token schemas", async () => {
    const accountFuture = await issueDirect();
    await runInDurableObject(accountFuture.account, (_instance, state) => {
      state.storage.sql.exec(
        `INSERT INTO _sql_schema_migrations(version,applied_at)
         VALUES (6,?)`,
        Date.now(),
      );
    });
    await evictDurableObject(accountFuture.account);
    let accountError: unknown;
    try {
      await accountFuture.account.getIssuanceLifecycle(accountFuture.accountId);
    } catch (error) {
      accountError = error;
    }
    expect(accountError).toMatchObject({
      message: "unsupported_relay_account_schema",
    });

    const tokenFuture = await issueDirect();
    await runInDurableObject(tokenFuture.token, (_instance, state) => {
      state.storage.sql.exec(
        `INSERT INTO _sql_schema_migrations(version,applied_at)
         VALUES (11,?)`,
        Date.now(),
      );
    });
    await evictDurableObject(tokenFuture.token);
    expect(await capture(tokenFuture.token.inspect())).toMatchObject({
      error: { message: "unsupported_enrollment_token_schema" },
    });
  });
});

async function issueDirect(accountId = crypto.randomUUID()): Promise<{
  accountId: string;
  account: DurableObjectStub<import("../src").RelayAccount>;
  token: DurableObjectStub<import("../src").EnrollmentToken>;
  reservation: ReservationFence & { expiresAt: number };
  secret: string;
}> {
  const serviceGrant = paidAccountGrant(accountId);
  const account = env.RELAY_ACCOUNT.getByName(accountId);
  const tokenId = env.ENROLLMENT_TOKEN.newUniqueId();
  const reservation = await account.reserveEnrollment({
    serviceGrant,
    accountId,
    tokenDoId: tokenId.toString(),
    tokenGeneration: crypto.randomUUID(),
    expiresInSeconds: 300,
    observedLifecycle: await account.getIssuanceLifecycle(accountId),
  });
  if (!reservation.ok) throw new Error("test_reservation_failed");
  const token = env.ENROLLMENT_TOKEN.get(tokenId);
  const issued = await token.issue({ ...reservation, expiresInSeconds: 300, serviceGrant });
  const secret = issued.enrollmentToken.split(".")[1];
  if (secret === undefined) throw new Error("test_token_shape_invalid");
  return { accountId, account, token, reservation, secret };
}

function terminalUrl(accountId: string): string {
  return `https://relay.test/internal/v1/accounts/${accountId}/terminal-purge`;
}

function terminalReadUrl(accountId: string, operationId: string): string {
  return `${terminalUrl(accountId)}/${operationId}`;
}

function postTerminal(accountId: string, operationId: string): Promise<Response> {
  return SELF.fetch(terminalUrl(accountId), {
    method: "POST",
    headers: jsonHeaders(),
    body: JSON.stringify({ operation_id: operationId }),
  });
}

function getTerminal(accountId: string, operationId: string): Promise<Response> {
  return SELF.fetch(terminalReadUrl(accountId, operationId), {
    method: "GET",
    headers: serviceHeaders(),
  });
}

function serviceHeaders(extra: Record<string, string> = {}): Headers {
  return new Headers({
    authorization: `Bearer ${deletionToken}`,
    "cf-connecting-ip": `192.0.2.${requestSequence++}`,
    ...extra,
  });
}

function jsonHeaders(
  token = deletionToken,
  ip = `192.0.2.${requestSequence++}`,
): Headers {
  return new Headers({
    authorization: `Bearer ${token}`,
    "cf-connecting-ip": ip,
    "content-type": "application/json",
  });
}

function capture<T>(
  promise: PromiseLike<T>,
): Promise<{ value: T } | { error: unknown }> {
  return Promise.resolve(promise).then(
    (value) => ({ value }),
    (error: unknown) => ({ error }),
  );
}

async function replayAccountMigration(
  account: DurableObjectStub<import("../src").RelayAccount>,
): Promise<void> {
  await runInDurableObject(account, (_instance, state) => {
    state.storage.sql.exec(
      "DELETE FROM _sql_schema_migrations WHERE version >= 4",
    );
    state.storage.sql.exec(
      `INSERT OR IGNORE INTO _sql_schema_migrations (version, applied_at)
       VALUES (3, ?)`,
      Date.now(),
    );
  });
  await evictDurableObject(account);
}

function qualificationFor(access: import("../src").GatewayAccess) {
  return { accountId: access.accountId, accountGeneration: access.accountGeneration,
    gatewayId: access.gatewayId, gatewayGeneration: access.gatewayGeneration,
    mediaAdmissionEpoch: crypto.randomUUID(), qualificationId: "synthetic-workerd-r2-v1",
    inventoryBaselineId: "synthetic-test-fresh-namespace-v1" };
}

function ordinaryReset(access: import("../src").GatewayAccess) {
  return SELF.fetch(`https://relay.test/internal/v1/accounts/${access.accountId}/purge`, {
    method: "POST", headers: serviceHeaders({ "if-match": `"${access.accountGeneration}"` }),
  });
}

/** Virtualize only this account's alarm storage; native alarm dispatch otherwise
 * races inspections whenever the host spends a second on another worker.
 */
async function withAccountClock<T>(
  account: Awaited<ReturnType<typeof issueDirect>>["account"],
  test: (clock: { runAlarm: () => Promise<boolean>; joinLateWork: () => Promise<void>; expireChild: () => Promise<void> }) => Promise<T>,
): Promise<T> {
  vi.useFakeTimers({ toFake: ["Date", "setTimeout", "clearTimeout"] });
  const restore = await runInDurableObject(account, async (_instance, state) => {
    await state.storage.deleteAlarm();
    let alarm: number | null = null;
    const get = vi.spyOn(state.storage, "getAlarm").mockImplementation(async () => alarm);
    const set = vi.spyOn(state.storage, "setAlarm").mockImplementation(async (when) => {
      alarm = typeof when === "number" ? when : when.getTime();
    });
    const remove = vi.spyOn(state.storage, "deleteAlarm").mockImplementation(async () => { alarm = null; });
    const late: Promise<unknown>[] = [];
    const waitUntil = state.waitUntil.bind(state);
    const wait = vi.spyOn(state, "waitUntil").mockImplementation((work) => {
      late.push(work);
      waitUntil(work);
    });
    return {
      runAlarm: async () => {
        if (alarm === null) return false;
        alarm = null;
        await _instance.alarm();
        return true;
      },
      joinLateWork: async () => { await Promise.all(late); },
      finish: () => { get.mockRestore(); set.mockRestore(); remove.mockRestore(); wait.mockRestore(); },
    };
  });
  try {
    return await test({
      runAlarm: () => runInDurableObject(account, () => restore.runAlarm()),
      joinLateWork: () => runInDurableObject(account, () => restore.joinLateWork()),
      expireChild: () => runInDurableObject(account, async () => { await vi.advanceTimersByTimeAsync(5_000); }),
    });
  } finally {
    try {
      await runInDurableObject(account, async (_instance, state) => {
        restore.finish();
        await state.storage.deleteAlarm();
      });
    } finally {
      vi.useRealTimers();
    }
  }
}

/** Backoff owns a settled child failure, independently of child proof crypto.
 * The held-RPC cases above retain the real child and its ownership barriers.
 */
async function withFailedTerminalChild<T>(
  account: Awaited<ReturnType<typeof issueDirect>>["account"],
  test: () => Promise<T>,
): Promise<T> {
  const restore = await runInDurableObject(account, () => {
    const child = {
      async purgeTerminal() { throw new Error("test_injected_terminal_child_failure"); },
    } as unknown as ReturnType<typeof env.ENROLLMENT_TOKEN.get>;
    const get = vi.spyOn(env.ENROLLMENT_TOKEN, "get").mockReturnValue(child);
    return () => get.mockRestore();
  });
  try {
    return await test();
  } finally {
    await runInDurableObject(account, restore);
  }
}
