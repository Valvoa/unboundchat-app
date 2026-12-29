// SPDX-License-Identifier: MIT
import { assert, assertEquals } from "@std/assert";
import { S3Client } from "@aws-sdk/client-s3";
import type { DeletionOperation } from "./saga.ts";

const userId = "11111111-1111-4111-8111-111111111111";
function operation(): DeletionOperation {
  return {
    operation_id: "44444444-4444-4444-8444-444444444444",
    user_id: userId,
    capability_hash: "a".repeat(64),
    caller_kind: "self",
    actor_user_id: userId,
    status: "external_storage",
    quiesce_until: "2026-01-01T00:00:00.000Z",
    attempt_count: 0,
    revenuecat_customer_ids: [userId],
    hermes_policy: "pre_hermes_not_applicable",
    hermes_target_origin: null,
    hermes_inventory_baseline_id: null,
    hermes_verified: false,
    hermes_inventory_version: null,
    hermes_expected_token_count: null,
    hermes_expected_gateway_count: null,
    hermes_started_at_ms: null,
    hermes_verified_at_ms: null,
  };
}

for (const phase of ["external_storage", "verifying"] as const) {
  Deno.test(`m7zwl: hosted ${phase} checkpoints slow traversal with lease fencing and reaches terminal verification`, async () => {
    const originalGet = Deno.env.get;
    const originalServe = Deno.serve;
    const originalFetch = globalThis.fetch;
    const originalSend = S3Client.prototype.send;
    const originalNow = performance.now;
    const originalLog = console.log;
    const values: Record<string, string> = {
      SUPABASE_URL: "https://local.test",
      SUPABASE_ANON_KEY: "anon_fixture",
      REVENUECAT_SECRET_API_KEY: "fixture",
      SUPABASE_SECRET_KEYS: JSON.stringify({ default: "sb_secret_fixture" }),
      SYNC_BLOB_S3_ENDPOINT: "https://blob.test",
      SYNC_BLOB_S3_REGION: "auto",
      SYNC_BLOB_S3_ACCESS_KEY_ID: "fixture",
      SYNC_BLOB_S3_SECRET_ACCESS_KEY: "fixture",
      SYNC_BLOB_S3_BUCKET: "fixture",
      ACCOUNT_DELETION_SCHEDULER_SECRET: "scheduler_fixture".repeat(3),
    };
    let current = { ...operation(), status: phase } as DeletionOperation;
    let elapsed = 0;
    let handler: ((req: Request) => Promise<Response>) | undefined;
    const registered = new Error("server_registered");
    const logs: string[] = [];
    const listed: string[] = [];
    const saved: Array<{ elapsed: number; paths: string[] }> = [];
    let lease = "";
    let leafExists = true;
    let terminalChecks = 0;
    // Preserve the SDK's home lookup without widening the gate's sys access.
    Deno.env.get = (name) =>
      values[name] ?? (name === "HOME" ? originalGet(name) : undefined);
    Deno.serve = ((callback: (req: Request) => Promise<Response>) => {
      handler = callback;
      throw registered;
    }) as unknown as typeof Deno.serve;
    performance.now = () => elapsed;
    console.log = (...args) => logs.push(args.join(" "));
    S3Client.prototype.send = (() =>
      Promise.resolve({})) as typeof originalSend;
    globalThis.fetch = async (input, init) => {
      const request = new Request(input, init);
      const path = new URL(request.url).pathname;
      const params = request.body ? await request.json() : {};
      if (path.includes("/rest/v1/rpc/")) {
        const rpc = path.split("/").at(-1);
        switch (rpc) {
          case "purge_expired_account_deletion_receipts":
            return Response.json(null);
          case "list_due_account_deletions":
            return Response.json([current]);
          case "acquire_account_deletion_lease":
            lease = params.p_lease_token;
            current = { ...current, lease_token: lease };
            return Response.json(current);
          case "renew_account_deletion_lease":
            assertEquals(params.p_lease_token, lease);
            return Response.json(true);
          case "persist_account_deletion_progress": {
            assertEquals(params.p_lease_token, lease);
            current = {
              ...current,
              progress: { ...current.progress as object, ...params.p_progress },
            };
            const paths = params.p_progress.legacy_storage_traversal ??
              params.p_progress.verification_storage_traversal;
            if (paths) saved.push({ elapsed, paths });
            return Response.json(current);
          }
          case "release_account_deletion_lease":
            assertEquals(params.p_lease_token, lease);
            return Response.json(null);
          case "checkpoint_account_deletion":
            assertEquals(params.p_lease_token, lease);
            // Stay in this test's storage/verification scope after initial cleanup.
            current = {
              ...current,
              status: params.p_next_status === "revenuecat"
                ? "verifying"
                : params.p_next_status,
            };
            if (current.status === "completed") assert(terminalChecks > 0);
            return Response.json(current);
          case "account_deletion_relational_residuals":
            terminalChecks++;
            return Response.json({});
          default:
            throw new Error(`unexpected RPC ${rpc}`);
        }
      }
      if (path.includes("/storage/v1/object/list/")) {
        assertEquals(params.offset, 0);
        assert(
          elapsed < 140_000,
          "host would terminate before the next checkpoint",
        );
        elapsed += 14_000;
        listed.push(params.prefix);
        const depth = params.prefix.split("/").length - 1;
        if (!leafExists) return Response.json([]);
        return Response.json(
          depth < 24
            ? [{ name: "nested", id: null, metadata: null }]
            : [{ name: "file", id: "object", metadata: {} }],
        );
      }
      if (path.includes("/storage/v1/object/") && request.method === "DELETE") {
        leafExists = false;
        return Response.json(null);
      }
      // The absence probes are used only after storage has been read.
      if (new URL(request.url).hostname === "api.revenuecat.com") {
        return Response.json({}, { status: 404 });
      }
      if (path.includes("/auth/v1/admin/users/")) {
        return Response.json({}, { status: 404 });
      }
      throw new Error(`unexpected path ${path}`);
    };
    try {
      let failure: unknown;
      try {
        await import(
          new URL(
            `./index.ts?phase=${phase}`,
            import.meta.url,
          ).href
        );
      } catch (error) {
        failure = error;
      }
      assertEquals(failure, registered);
      assert(handler);
      const run = async () => {
        elapsed = 0;
        const response = await handler!(
          new Request("https://local.test/delete-user/advance-due", {
            method: "POST",
            headers: {
              authorization:
                `Bearer ${values.ACCOUNT_DELETION_SCHEDULER_SECRET}`,
            },
          }),
        );
        assertEquals(response.status, 200);
        const counts = await response.json();
        assertEquals(counts.failed, 0, logs.join("\n"));
      };
      await run();
      assertEquals(current.status, phase);
      assert(saved.length > 0);
      assert(saved[0].elapsed <= 44_000);
      assertEquals(saved[0].paths.at(-1), `${listed.at(-1)}/nested`);
      assert(
        logs.some((line) =>
          line.includes(
            phase === "verifying"
              ? "STORAGE_VERIFICATION_BUDGET_REACHED"
              : "STORAGE_BUDGET_REACHED",
          )
        ),
      );
      const nextIndex = listed.length;
      await run();
      assertEquals(listed[nextIndex], saved[0].paths.at(-1));
      assertEquals(current.status, phase);
      for (
        let attempt = 0;
        attempt < 40 && current.status !== "completed";
        attempt++
      ) await run();
      assertEquals(current.status, "completed");
      assertEquals(leafExists, false);
      assert(terminalChecks > 0);
      assert(
        saved.every((item) =>
          item.elapsed <= (phase === "verifying" ? 90_000 : 44_000)
        ),
      );
    } finally {
      Deno.env.get = originalGet;
      Deno.serve = originalServe;
      globalThis.fetch = originalFetch;
      S3Client.prototype.send = originalSend;
      performance.now = originalNow;
      console.log = originalLog;
    }
  });
}
