// SPDX-License-Identifier: MIT
import { assertEquals } from "@std/assert";
import {
  createSyncBlobHandler,
  type SyncBlobHandlerDependencies,
} from "./handler.ts";
import { createRequestAccessChecks } from "./request_clients.ts";
import { listAllKeys } from "./listing.ts";

const USER = "11111111-1111-4111-8111-111111111111";
const CAP = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=";
const request = (body: Record<string, unknown>) =>
  new Request("https://edge.test", {
    method: "POST",
    headers: {
      authorization: "Bearer fixture",
      "content-type": "application/json",
    },
    body: JSON.stringify({
      action: "retirement-cleanup",
      resetGeneration: "1",
      capability: CAP,
      ...body,
    }),
  });

function fixture() {
  const primary = [`${USER}/old/file`];
  const legacy = [`${USER}/legacy/nested/file`];
  const calls: string[] = [];
  let pending = 2;
  let allowed = true;
  const dependencies: SyncBlobHandlerDependencies = {
    authenticate: () => Promise.resolve(USER),
    requireReadAccess: () => Promise.resolve(false),
    requireWriteAccess: () => Promise.resolve(false),
    requireDeleteAccess: () => Promise.resolve(false),
    retirementClaim: (_auth, generation, capability, keys) => {
      calls.push("claim");
      if (!allowed || generation !== "1" || capability !== CAP) {
        return Promise.resolve(null);
      }
      const selected = [...new Set([...keys, ...legacy])];
      return Promise.resolve({
        keys: selected,
        legacyKeys: [...legacy],
        pending,
        leases: selected.map((key) => ({
          user_id: USER,
          storage_key: key,
          lease: USER,
          lease_until: new Date(Date.now() + 120_000).toISOString(),
        })),
      });
    },
    listKeys: () => {
      calls.push("list");
      return Promise.resolve({ keys: [...primary], truncated: false });
    },
    deleteKeys: (keys) => {
      calls.push("delete");
      for (const key of keys) {
        const index = primary.indexOf(key);
        if (index >= 0) primary.splice(index, 1);
      }
      return Promise.resolve();
    },
    deleteLegacyKeys: () => {
      calls.push("legacy-delete");
      legacy.length = 0;
      return Promise.resolve();
    },
    recordRetirementDeletes: () => {
      calls.push("receipt");
      return Promise.resolve();
    },
    signUpload: () => Promise.reject(new Error("unexpected_upload")),
    signDownload: () => Promise.reject(new Error("unexpected_download")),
  };
  return {
    dependencies,
    primary,
    legacy,
    calls,
    settle: () => pending = 0,
    deny: () => allowed = false,
  };
}

for (const total of [1001, 2500]) {
  Deno.test(`retirement drains ${total} orphan objects in bounded batches`, async () => {
    const state = fixture();
    state.primary.splice(
      0,
      state.primary.length,
      ...Array.from(
        { length: total },
        (_, index) => `${USER}/orphan/${index}`,
      ),
    );
    state.legacy.length = 0;
    state.settle();
    // Exercise real pagination and overflow handling rather than a stub that
    // silently returns every object regardless of the requested limit.
    state.dependencies.listKeys = (_prefix, maxKeys, ...options) =>
      listAllKeys(
        (token, keysSoFar) => {
          const offset = token === undefined ? 0 : Number(token);
          const pageSize = Math.min(1000, maxKeys + 1 - keysSoFar);
          const end = Math.min(offset + pageSize, state.primary.length);
          return Promise.resolve({
            Contents: state.primary.slice(offset, end).map((Key) => ({ Key })),
            IsTruncated: end < state.primary.length,
            NextContinuationToken: end < state.primary.length
              ? String(end)
              : undefined,
          });
        },
        maxKeys,
        ...options,
      );
    const handler = createSyncBlobHandler(state.dependencies);
    const maxCalls = Math.ceil(total / 1000);
    let deleted = 0;
    for (let call = 0; call < maxCalls; call++) {
      const before = state.primary.length;
      const response = await handler(request({}));
      assertEquals(response.status, 200);
      const receipt = await response.json();
      assertEquals(receipt.deleted, Math.min(1000, before));
      deleted += receipt.deleted;
      assertEquals(receipt.pending, state.primary.length > 0 ? 1 : 0);
    }
    assertEquals(deleted, total);
    assertEquals(state.primary, []);
    assertEquals(await (await handler(request({}))).json(), {
      deleted: 0,
      pending: 0,
    });
  });
}

Deno.test("retired capability cleans both stores on a generation-denied session; queued is pending", async () => {
  const state = fixture();
  const handler = createSyncBlobHandler(state.dependencies);
  let response = await handler(request({}));
  assertEquals(response.status, 200);
  assertEquals(await response.json(), { deleted: 2, pending: 2 });
  assertEquals(state.primary, []);
  assertEquals(state.legacy, []);
  assertEquals(state.calls, [
    "claim",
    "legacy-delete",
    "delete",
    "receipt",
    "list",
    "claim",
    "legacy-delete",
    "delete",
    "receipt",
    "claim",
  ]);
  state.settle();
  response = await handler(request({}));
  assertEquals(await response.json(), { deleted: 0, pending: 0 });
  for (const action of ["list", "delete", "cleanup-status", "sign-download"]) {
    response = await handler(
      request({
        action,
        prefix: `${USER}/`,
        keys: [`${USER}/file`],
        key: `${USER}/file`,
      }),
    );
    assertEquals(response.status, 403);
  }
});

Deno.test("absent, wrong and consumed capabilities never reach privileged storage", async () => {
  for (
    const body of [{ capability: undefined }, {
      capability: "AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQE=",
    }, { resetGeneration: "0" }]
  ) {
    const state = fixture();
    const response = await createSyncBlobHandler(state.dependencies)(
      request(body),
    );
    assertEquals([400, 403].includes(response.status), true);
    assertEquals(state.calls.includes("list"), false);
    assertEquals(state.calls.includes("legacy-delete"), false);
  }
  const state = fixture();
  state.deny();
  assertEquals(
    (await createSyncBlobHandler(state.dependencies)(request({}))).status,
    403,
  );
  assertEquals(state.calls, ["claim"]);
});

Deno.test("legacy removal failure is terminal and content-free; no false receipt", async () => {
  const state = fixture();
  const errors: unknown[] = [];
  state.dependencies.deleteLegacyKeys = () =>
    Promise.reject(new Error("storage_delete_failed"));
  state.dependencies.onError = (action) => errors.push(action);
  const response = await createSyncBlobHandler(state.dependencies)(request({}));
  assertEquals(response.status, 500);
  assertEquals(await response.json(), { error: "blob_operation_failed" });
  assertEquals(errors, ["retirement-cleanup"]);
  assertEquals(state.calls, ["claim"]);
});

Deno.test("capability RPC retains caller and platform, rejects malformed receipts", async () => {
  const calls: unknown[] = [];
  const checks = createRequestAccessChecks(
    new Request("https://edge.test", {
      headers: { "x-unbound-platform": "linux", "x-unbound-app-build": "638" },
    }),
    (headers) => ({
      rpc: (name, args) => {
        calls.push({ headers, name, args });
        return Promise.resolve({
          data: { keys: [], legacyKeys: [], pending: 1, leases: [] },
          error: null,
        });
      },
    }),
  );
  assertEquals(await checks.retirementClaim("Bearer fixture", "1", CAP, []), {
    keys: [],
    legacyKeys: [],
    pending: 1,
    leases: [],
  });
  assertEquals(calls, [{
    headers: {
      Authorization: "Bearer fixture",
      "x-unbound-platform": "linux",
      "x-unbound-app-build": "638",
    },
    name: "claim_own_retired_sync_blob_cleanup",
    args: { p_reset_generation: "1", p_capability: CAP, p_keys: [] },
  }]);
});

Deno.test("expired lease responses cannot dispatch external deletes", async () => {
  const state = fixture();
  const original = state.dependencies.retirementClaim!;
  state.dependencies.retirementClaim = async (...args) => {
    const selected = await original(...args);
    if (selected) {
      for (const lease of selected.leases) {
        lease.lease_until = new Date(0).toISOString();
      }
    }
    return selected;
  };
  const errors: unknown[] = [];
  state.dependencies.onError = (action) => errors.push(action);
  const response = await createSyncBlobHandler(state.dependencies)(request({}));
  assertEquals(response.status, 500);
  assertEquals(await response.json(), { error: "blob_operation_failed" });
  assertEquals(state.calls, ["claim"]);
  assertEquals(errors, ["retirement-cleanup"]);
});

for (const fault of ["s3", "receipt"]) {
  Deno.test(`retirement ${fault} failure never returns a completion receipt`, async () => {
    const state = fixture();
    if (fault === "s3") {
      state.dependencies.deleteKeys = () =>
        Promise.reject(new Error("storage_delete_failed"));
    } else {
      state.dependencies.recordRetirementDeletes = () =>
        Promise.reject(new Error("receipt_failed"));
    }
    const errors: unknown[] = [];
    state.dependencies.onError = (action) => errors.push(action);
    const response = await createSyncBlobHandler(state.dependencies)(
      request({}),
    );
    assertEquals(response.status, 500);
    assertEquals(await response.json(), { error: "blob_operation_failed" });
    assertEquals(errors, ["retirement-cleanup"]);
  });
}

Deno.test("malformed retirement RPC receipts fail closed with categorical errors", async () => {
  const receipts: unknown[] = [
    null,
    { keys: [], legacyKeys: [], pending: 0 },
    { keys: [], legacyKeys: [], leases: [], pending: -1 },
    { keys: [], legacyKeys: [], leases: [], pending: 4098 },
    { keys: [12], legacyKeys: [], leases: [], pending: 0 },
    { keys: [], legacyKeys: [], leases: [{ user_id: USER }], pending: 0 },
  ];
  for (const data of receipts) {
    const checks = createRequestAccessChecks(
      new Request("https://edge.test", {
        headers: { "x-unbound-app-build": "638" },
      }),
      () => ({
        rpc: () => Promise.resolve({ data, error: null }),
      }),
    );
    let message = "";
    try {
      await checks.retirementClaim("Bearer fixture", "1", CAP, []);
    } catch (error) {
      message = error instanceof Error ? error.message : "unexpected_error";
    }
    assertEquals(message, "sync_blob_retirement_claim_failed");
  }
});

for (
  const [build, code, status, message] of [
    [undefined, "PT426", 426, "sync_reset_update_required"],
    ["638, 638", "PT426", 426, "sync_reset_update_required"],
    ["9223372036854775808", "PT426", 426, "sync_reset_update_required"],
    ["637", "PT426", 426, "sync_reset_update_required"],
    ["638", "PT423", 423, "sync_reset_account_deleting"],
    [undefined, "PT423", 423, "sync_reset_account_deleting"],
    ["invalid", "PT423", 423, "sync_reset_account_deleting"],
  ] as const
) {
  Deno.test(`retirement ${build ?? "missing build"} receives ${status} before storage`, async () => {
    const state = fixture();
    const edgeRequest = request({});
    for (const value of build?.split(", ") ?? []) {
      edgeRequest.headers.append("x-unbound-app-build", value);
    }
    const observed: Array<Record<string, string>> = [];
    const diagnostics: string[] = [];
    const access = createRequestAccessChecks(edgeRequest, (headers) => ({
      rpc(name) {
        assertEquals(name, "claim_own_retired_sync_blob_cleanup");
        observed.push(headers);
        return Promise.resolve({ data: null, error: { code } });
      },
    }));
    state.dependencies.retirementClaim = access.retirementClaim;
    state.dependencies.onError = (action, error) => {
      assertEquals(action, "retirement-cleanup");
      diagnostics.push(error instanceof Error ? error.message : String(error));
    };
    const response = await createSyncBlobHandler(state.dependencies)(
      edgeRequest,
    );
    assertEquals(response.status, status);
    assertEquals(await response.json(), { error: message });
    assertEquals(state.calls, []);
    assertEquals(diagnostics, [code]);
    assertEquals(
      observed,
      build === "638" || build === "637"
        ? [{
          Authorization: "Bearer fixture",
          "x-unbound-app-build": build,
        }]
        : [{ Authorization: "Bearer fixture" }],
    );
  });
}
