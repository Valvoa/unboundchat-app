// SPDX-License-Identifier: MIT
import { assert, assertEquals, assertRejects } from "@std/assert";
import {
  DeleteObjectsCommand,
  type DeleteObjectsCommandOutput,
} from "@aws-sdk/client-s3";
import {
  createSyncBlobHandler,
  type SyncBlobHandlerDependencies,
} from "./handler.ts";
import { createRequestAccessChecks } from "./request_clients.ts";
import { createS3DeleteKeys } from "./s3_delete.ts";

const OWNER = "11111111-1111-4111-8111-111111111111";
const OTHER_OWNER = "22222222-2222-4222-8222-222222222222";
const GENERATION = "9007199254740993";
const MAX_GENERATION = "9223372036854775807";
const KEY = `${OWNER}/legacy/fixture.bin`;
const PHYSICAL =
  `${OWNER}/.sync-generation/${MAX_GENERATION}/cccccccc-cccc-4ccc-8ccc-cccccccccccc/fixture.bin`;
const AUTH = "Bearer synthetic-session";
const RPC = "claim_own_sync_blob_deletion_exact";
const BODY = { action: "delete-exact", key: KEY, resetGeneration: GENERATION };

function claim(state: string, deleteRequired: boolean, pending: number) {
  return {
    key: KEY,
    resetGeneration: GENERATION,
    store: "s3",
    state,
    deleteRequired,
    pending,
  };
}

type RpcResult = { data: unknown; error: { code: string } | null };
type RpcCall = {
  headers: Record<string, string>;
  name: string;
  args: Record<string, unknown>;
};

function fixture(options: {
  rpc(call: RpcCall): RpcResult | Promise<RpcResult>;
  send?(command: DeleteObjectsCommand): DeleteObjectsCommandOutput;
  authenticatedOwner?: string | null;
  listKeys?: string[];
}) {
  const rpcCalls: RpcCall[] = [];
  const authCalls: string[] = [];
  const storeCalls: DeleteObjectsCommand[] = [];
  const listCalls: string[] = [];
  const unexpectedCalls: string[] = [];
  const events: Parameters<
    NonNullable<SyncBlobHandlerDependencies["onExactDeletionEvent"]>
  >[0][] = [];
  const unexpected = (operation: string) => () => {
    unexpectedCalls.push(operation);
    return Promise.reject(new Error("unexpected operation"));
  };
  const deleteKeys = createS3DeleteKeys(
    "fixture-bucket",
    (command, optionsForSend) => {
      assert(optionsForSend.abortSignal instanceof AbortSignal);
      assert(!optionsForSend.abortSignal.aborted);
      storeCalls.push(command);
      return Promise.resolve(
        options.send?.(command) ?? { $metadata: { httpStatusCode: 200 } },
      );
    },
  );
  const handle = (body: Record<string, unknown>) => {
    const request = new Request("https://edge.example.test/blob", {
      method: "POST",
      headers: {
        authorization: AUTH,
        "content-type": "application/json",
        "x-unbound-platform": "ios",
        "x-unbound-app-build": "100",
      },
      body: JSON.stringify(body),
    });
    const access = createRequestAccessChecks(request, (headers) => ({
      rpc: (name, args) => {
        const call = { headers, name, args };
        rpcCalls.push(call);
        return Promise.resolve(options.rpc(call));
      },
    }));
    return createSyncBlobHandler({
      ...access,
      authenticate: (header) => {
        authCalls.push(header);
        return Promise.resolve(
          options.authenticatedOwner === undefined
            ? OWNER
            : options.authenticatedOwner,
        );
      },
      headObject: unexpected("head"),
      signUpload: unexpected("signUpload"),
      signDownload: unexpected("signDownload"),
      deleteLegacyKeys: unexpected("deleteLegacyKeys"),
      recordRetirementDeletes: unexpected("recordRetirementDeletes"),
      listKeys: (prefix) => {
        listCalls.push(prefix);
        return options.listKeys === undefined
          ? Promise.reject(new Error("unexpected list"))
          : Promise.resolve({ keys: options.listKeys, truncated: false });
      },
      deleteKeys,
      onExactDeletionEvent: (event) => events.push(event),
      onError: () => unexpectedCalls.push("generic diagnostic"),
    })(request);
  };
  return {
    handle,
    rpcCalls,
    authCalls,
    storeCalls,
    listCalls,
    events,
    unexpectedCalls,
  };
}

function exactCall(key = KEY, generation = GENERATION): RpcCall {
  return {
    headers: { Authorization: AUTH, "x-unbound-platform": "ios" },
    name: RPC,
    args: { p_storage_key: key, p_expected_generation: generation },
  };
}

function assertDelete(command: DeleteObjectsCommand, keys: string[]) {
  assert(command instanceof DeleteObjectsCommand);
  assertEquals(command.input, {
    Bucket: "fixture-bucket",
    Delete: { Objects: keys.map((Key) => ({ Key })), Quiet: true },
  });
}

function assertEvent(state: ReturnType<typeof fixture>, code?: string) {
  assertEquals(state.unexpectedCalls, []);
  assertEquals(state.events.length, 2);
  const [start, end] = state.events;
  assert(end.outcome !== "start" && end.durationMs >= 0);
  assert(typeof start.operationId === "string" && start.operationId.length > 0);
  assertEquals(start, { operationId: end.operationId, outcome: "start" });
  assertEquals(end, {
    operationId: start.operationId,
    outcome: code === undefined ? "ok" : "failed",
    durationMs: end.durationMs,
    ...(code === undefined ? {} : { code }),
  });
}

Deno.test("exact deletion classifies each state once and sends only a fenced singleton to S3", async () => {
  for (
    const [state, deleted, pending] of [
      ["live", 0, 0],
      ["deferred", 0, 1],
      ["fenced", 1, 1],
      ["settled", 0, 0],
    ] as const
  ) {
    const key = state === "fenced" ? PHYSICAL : KEY;
    const resetGeneration = state === "fenced" ? MAX_GENERATION : GENERATION;
    const data = {
      ...claim(state, deleted === 1, pending),
      key,
      resetGeneration,
    };
    const test = fixture({ rpc: () => ({ data, error: null }) });
    const response = await test.handle({ ...BODY, key, resetGeneration });
    assertEquals(response.status, 200);
    assertEquals(await response.json(), {
      deleted,
      pending,
      receipt: { store: "s3", key, resetGeneration, state },
    });
    assertEquals(test.authCalls, [AUTH]);
    assertEquals(test.rpcCalls, [exactCall(key, resetGeneration)]);
    assertEquals(test.listCalls, []);
    assertEquals(test.storeCalls.length, deleted);
    if (deleted) assertDelete(test.storeCalls[0], [key]);
    assertEvent(test);
  }
});

Deno.test("exact deletion preserves interior key bytes and rejects malformed requests before SQL", async () => {
  // The multibyte key is exactly 1024 UTF-8 bytes.
  const rawKey = `${OWNER}/${"é".repeat(489)} 📎.bin`;
  const exact = fixture({
    rpc: () => ({
      data: { ...claim("fenced", true, 1), key: rawKey },
      error: null,
    }),
  });
  assertEquals((await exact.handle({ ...BODY, key: rawKey })).status, 200);
  assertEquals(exact.rpcCalls, [exactCall(rawKey)]);
  assertDelete(exact.storeCalls[0], [rawKey]);

  const invalidCases = [
    ...[
      undefined,
      null,
      3,
      ` ${KEY}`,
      `${KEY} `,
      `${KEY}\u00a0`,
      `${KEY}\uD800`,
      `${OWNER}/${"é".repeat(494)}`,
      `${KEY}\0`,
      `${OWNER}/../fixture`,
      `${OTHER_OWNER}/fixture`,
      `${OWNER}suffix/fixture`,
      `${OWNER}/${"a".repeat(1024)}`,
      `${OWNER}/a/.sync-generation/b`,
      `${OWNER}/.sync-generation/01/cccccccc-cccc-4ccc-8ccc-cccccccccccc/file`,
      PHYSICAL.replace("/fixture.bin", "//fixture.bin"),
    ].map((key) => ({
      body: { ...BODY, key },
      error: "invalid_key",
      status: 400,
    })),
    ...[
      undefined,
      null,
      0,
      "01",
      " 1",
      "1\n",
      "-1",
      "+1",
      "1.0",
      "1e1",
      "9223372036854775808",
    ].map((resetGeneration) => ({
      body: { ...BODY, resetGeneration },
      error: "invalid_reset_generation",
      status: 400,
    })),
    {
      body: { ...BODY, key: PHYSICAL },
      error: "stale_reset_generation",
      status: 409,
    },
  ];
  for (const { body, error, status } of invalidCases) {
    const test = fixture({ rpc: () => ({ data: null, error: null }) });
    const response = await test.handle(body);
    assertEquals(response.status, status);
    assertEquals(await response.json(), { error });
    assertEquals(test.authCalls, [AUTH]);
    assertEquals(test.rpcCalls, []);
    assertEquals(test.storeCalls, []);
    assertEquals(test.listCalls, []);
    assertEvent(test, error);
  }
});

Deno.test("historical exact receipts use storage encoding only for a provider delete", async () => {
  const key = `${KEY}\uFFFEx`;
  for (
    const [state, deleted, pending] of [
      ["live", 0, 0],
      ["deferred", 0, 1],
      ["settled", 0, 0],
      ["fenced", 1, 1],
    ] as const
  ) {
    const data = { ...claim(state, deleted === 1, pending), key };
    const test = fixture({ rpc: () => ({ data, error: null }) });
    const response = await test.handle({ ...BODY, key });
    assertEquals(test.rpcCalls, [exactCall(key)]);
    assertEquals(test.storeCalls, []);
    if (state === "fenced") {
      assertEquals(response.status, 400);
      assertEquals(await response.json(), {
        error: "invalid_delete_reference",
      });
    } else {
      assertEquals(response.status, 200);
      assertEquals(await response.json(), {
        deleted,
        pending,
        receipt: { key, resetGeneration: GENERATION, state, store: "s3" },
      });
    }
  }
});

Deno.test("exact deletion requires a live bearer before the claim", async () => {
  const test = fixture({
    rpc: () => ({ data: null, error: null }),
    authenticatedOwner: null,
  });
  const response = await test.handle(BODY);
  assertEquals(response.status, 401);
  assertEquals(await response.json(), { error: "invalid_token" });
  assertEquals(test.authCalls, [AUTH]);
  assertEquals(test.rpcCalls, []);
  assertEquals(test.storeCalls, []);
});

Deno.test("exact deletion rejects incomplete, contradictory and mismatched RPC evidence", async () => {
  const fenced = claim("fenced", true, 1);
  for (
    const data of [
      null,
      [fenced],
      { keys: [KEY], pending: 1 },
      ...Object.keys(fenced).map((missing) =>
        Object.fromEntries(
          Object.entries(fenced).filter(([field]) => field !== missing),
        )
      ),
      { ...fenced, keys: [KEY, `${OWNER}/extra`] },
      { ...fenced, key: `${OTHER_OWNER}/legacy/fixture.bin` },
      { ...fenced, key: `${OWNER}/legacy/other.bin` },
      { ...fenced, key: `${KEY} ` },
      { ...fenced, store: "supabase" },
      { ...fenced, resetGeneration: "9007199254740992" },
      { ...fenced, resetGeneration: Number(GENERATION) },
      { ...fenced, resetGeneration: `0${GENERATION}` },
      { ...fenced, state: "unknown" },
      { ...fenced, deleted: 1 },
      { ...fenced, deleteRequired: 1 },
      { ...fenced, deleteRequired: false },
      { ...fenced, pending: 0 },
      claim("live", true, 1),
      { ...claim("live", false, 0), claimedAt: "contradictory proof" },
      claim("deferred", false, 0),
      claim("settled", false, 1),
    ]
  ) {
    const test = fixture({ rpc: () => ({ data, error: null }) });
    const response = await test.handle(BODY);
    assertEquals(response.status, 500);
    assertEquals(await response.json(), { error: "blob_operation_failed" });
    assertEquals(test.rpcCalls, [exactCall()]);
    assertEquals(test.storeCalls, []);
    assertEquals(test.listCalls, []);
    assertEvent(test, "sync_blob_exact_receipt_invalid");
  }
});

Deno.test("exact deletion maps claim refusals and fails closed on old SQL and stale schema cache", async () => {
  for (
    const [code, status, error, diagnostic] of [
      ["55P03", 503, "sync_owner_busy", "sync_owner_busy"],
      ["PT409", 409, "stale_reset_generation", "stale_reset_generation"],
      ["PT401", 401, "invalid_token", "invalid_token"],
      ["42501", 403, "sync_delete_denied", "sync_delete_denied"],
      ["22023", 400, "invalid_delete_reference", "invalid_delete_reference"],
      [
        "PT429",
        429,
        "sync_blob_cleanup_capacity",
        "sync_blob_cleanup_capacity",
      ],
      ["42883", 500, "blob_operation_failed", "sync_blob_exact_claim_failed"],
      [
        "PGRST202",
        500,
        "blob_operation_failed",
        "sync_blob_exact_claim_failed",
      ],
      ["XX000", 500, "blob_operation_failed", "sync_blob_exact_claim_failed"],
    ] as const
  ) {
    const test = fixture({
      // Even inconsistent transports returning both data and an error deny proof.
      rpc: () => ({ data: claim("fenced", true, 1), error: { code } }),
    });
    const response = await test.handle(BODY);
    assertEquals(response.status, status);
    assertEquals(
      response.headers.get("Retry-After"),
      code === "55P03" ? "1" : null,
    );
    assertEquals(await response.json(), { error });
    assertEquals(test.rpcCalls, [exactCall()]);
    assertEquals(test.storeCalls, []);
    assertEquals(test.listCalls, []);
    assertEvent(test, diagnostic);
  }
  const disconnected = fixture({ rpc: () => Promise.reject(new Error(KEY)) });
  const response = await disconnected.handle(BODY);
  assertEquals(response.status, 500);
  assertEquals(await response.json(), { error: "blob_operation_failed" });
  assertEquals(disconnected.rpcCalls, [exactCall()]);
  assertEquals(disconnected.storeCalls, []);
  assertEvent(disconnected, "sync_blob_exact_claim_failed");
});

Deno.test("exact deletion withholds the receipt on a real S3 command's per-key error or transport failure", async () => {
  for (const perKeyError of [true, false]) {
    const test = fixture({
      rpc: () => ({ data: claim("fenced", true, 1), error: null }),
      send: () => {
        if (!perKeyError) throw new Error(`transport body: ${KEY}`);
        return {
          $metadata: { httpStatusCode: 200 },
          Errors: [{
            Key: KEY,
            Code: "AccessDenied",
            Message: `provider body: ${AUTH}`,
          }],
        };
      },
    });
    const response = await test.handle(BODY);
    assertEquals(response.status, 500);
    assertEquals(await response.json(), { error: "blob_operation_failed" });
    assertEquals(test.rpcCalls, [exactCall()]);
    assertEquals(test.storeCalls.length, 1);
    assertDelete(test.storeCalls[0], [KEY]);
    assertEquals(test.listCalls, []);
    assertEvent(test, "sync_blob_exact_s3_delete_failed");
  }
});

Deno.test("replay of a lost exact response reuses the saved tuple before and after settlement", async () => {
  let settled = false;
  const test = fixture({
    rpc: () => ({
      data: settled ? claim("settled", false, 0) : claim("fenced", true, 1),
      error: null,
    }),
  });
  // Abandon the first response without acknowledging the receipt.
  await test.handle(BODY);
  const retry = await test.handle(BODY);
  assertEquals(await retry.json(), {
    deleted: 1,
    pending: 1,
    receipt: {
      store: "s3",
      key: KEY,
      resetGeneration: GENERATION,
      state: "fenced",
    },
  });
  settled = true;
  const afterSettlement = await test.handle(BODY);
  assertEquals(await afterSettlement.json(), {
    deleted: 0,
    pending: 0,
    receipt: {
      store: "s3",
      key: KEY,
      resetGeneration: GENERATION,
      state: "settled",
    },
  });
  assertEquals(test.rpcCalls, [exactCall(), exactCall(), exactCall()]);
  assertEquals(test.storeCalls.length, 2);
  for (const command of test.storeCalls) assertDelete(command, [KEY]);
  assertEquals(test.listCalls, []);
  assertEquals(test.unexpectedCalls, []);
});

Deno.test("legacy delete and workspace cleanup retain access checks and byte-exact mixed-key aggregates", async () => {
  const live = `${OWNER}/workspace/fixture/live.bin`;
  const fenced = `${OWNER}/workspace/fixture/fenced.bin`;
  const deferred = `${OWNER}/workspace/fixture/deferred.bin`;
  const access = [
    "is_sync_read_format_compatible",
    "is_current_sync_session_generation",
    "is_sync_write_format_compatible",
  ];
  for (const action of ["delete", "forget-workspace"]) {
    const mixed = [live, fenced, deferred];
    const test = fixture({
      listKeys: [live, fenced],
      rpc: ({ name, args }) => {
        if (access.includes(name)) return { data: true, error: null };
        if (name === "list_own_workspace_blob_candidates") {
          assertEquals(args, { p_sync_id: "fixture" });
          return { data: [live, deferred], error: null };
        }
        assertEquals(name, "claim_own_sync_blob_deletion");
        assertEquals(args, { p_keys: mixed });
        return { data: { keys: [fenced], pending: 2 }, error: null };
      },
    });
    const response = await test.handle({
      action,
      keys: mixed,
      syncId: "fixture",
    });
    assertEquals(response.status, 200);
    assertEquals(await response.text(), '{"deleted":1,"pending":2}');
    assertEquals(test.rpcCalls.map(({ name }) => name), [
      ...access,
      ...(action === "forget-workspace"
        ? ["list_own_workspace_blob_candidates"]
        : []),
      "claim_own_sync_blob_deletion",
    ]);
    assertEquals(test.storeCalls.length, 1);
    assertDelete(test.storeCalls[0], [fenced]);
    assertEquals(
      test.listCalls,
      action === "forget-workspace" ? [`${OWNER}/workspace/fixture/`] : [],
    );
    assertEquals(test.events, []);
  }
});

Deno.test("the S3 sender keeps the multi-delete batch limit and stops at a failed batch", async () => {
  const keys = Array.from(
    { length: 2001 },
    (_, index) => `${OWNER}/file-${index}`,
  );
  const batches: DeleteObjectsCommand[] = [];
  const deleteKeys = createS3DeleteKeys("fixture-bucket", (command) => {
    batches.push(command);
    return Promise.resolve({
      $metadata: { httpStatusCode: 200 },
      ...(batches.length === 2 ? { Errors: [{ Code: "AccessDenied" }] } : {}),
    });
  });
  await deleteKeys([]);
  assertEquals(batches, []);
  await assertRejects(
    () => deleteKeys(keys),
    Error,
    "S3 multi-delete failed for 1 object(s)",
  );
  assertEquals(batches.length, 2);
  assertDelete(batches[0], keys.slice(0, 1000));
  assertDelete(batches[1], keys.slice(1000, 2000));
});
