// SPDX-License-Identifier: MIT
import { assertEquals, assertThrows } from "@std/assert";
import {
  AES_GCM_TAG_BYTES,
  ATTACHMENT_NONCE_BYTES,
  createSyncBlobHandler,
  failedDeleteKeys,
  type ListKeysResult,
  MAX_BLOB_REQUEST_BYTES,
  MAX_CIPHERTEXT_PREFIX_BYTES,
  MAX_DELETE_KEYS,
  MAX_UPLOAD_BYTES,
  MAX_UPLOAD_PLAINTEXT_BYTES,
  requireSuccessfulDeleteObjects,
  type SyncBlobHandlerDependencies,
} from "./handler.ts";

const USER = "11111111-1111-4111-8111-111111111111";

type Fixture = {
  dependencies: SyncBlobHandlerDependencies;
  writes: string[];
  reads: string[];
  deletes: string[][];
  uploads: Array<Record<string, unknown>>;
};

function fixture(options: {
  userId?: string | null;
  writeAllowed?: boolean;
  readAllowed?: boolean;
  deleteAllowed?: boolean;
  listResult?: ListKeysResult;
} = {}): Fixture {
  const writes: string[] = [];
  const reads: string[] = [];
  const deletes: string[][] = [];
  const uploads: Array<Record<string, unknown>> = [];
  return {
    writes,
    reads,
    deletes,
    uploads,
    dependencies: {
      authenticate: () => Promise.resolve(options.userId ?? USER),
      requireWriteAccess: (_auth, userId) => {
        writes.push(userId);
        return Promise.resolve(options.writeAllowed ?? true);
      },
      requireReadAccess: (_auth, userId) => {
        reads.push(userId);
        return Promise.resolve(options.readAllowed ?? true);
      },
      requireDeleteAccess: () => Promise.resolve(options.deleteAllowed ?? true),
      reserveUpload: (_auth, _key, _logical, generation) =>
        Promise.resolve({ status: "ok", resetGeneration: generation ?? "0" }),
      finalizeUpload: (_auth, _key, generation) =>
        Promise.resolve({ status: "ok", resetGeneration: generation }),
      claimDeletion: (_auth, keys) =>
        Promise.resolve({ keys, pending: keys.length }),
      signUpload: (input) => {
        uploads.push(input);
        return Promise.resolve({
          url: "https://storage.example.test/upload",
          headers: {
            "content-length": String(input.contentLength),
            "content-type": input.contentType,
          },
          expiresIn: 900,
        });
      },
      signDownload: (key) =>
        Promise.resolve({
          url: `https://storage.test/${key}`,
          expiresIn: 900,
        }),
      deleteKeys: (keys) => {
        deletes.push(keys);
        return Promise.resolve();
      },
      listKeys: () =>
        Promise.resolve(options.listResult ?? { keys: [], truncated: false }),
    },
  };
}

function request(body: unknown, headers: Record<string, string> = {}): Request {
  return new Request("https://example.test/sync-blob-storage", {
    method: "POST",
    headers: {
      authorization: "Bearer token",
      "content-type": "application/json",
      ...headers,
    },
    body: JSON.stringify(body),
  });
}

Deno.test("upload signing returns the exact required header contract", async () => {
  const state = fixture();
  const response = await createSyncBlobHandler(state.dependencies)(
    request({
      action: "sign-upload",
      key: `${USER}/attachment/file.bin`,
      contentType: "application/octet-stream",
      contentLength: 12,
    }),
  );
  assertEquals(response.status, 200);
  assertEquals(await response.json(), {
    url: "https://storage.example.test/upload",
    headers: {
      "content-length": "12",
      "content-type": "application/octet-stream",
    },
    expiresIn: 900,
  });
  assertEquals(state.writes, [USER]);
  assertEquals(state.uploads.length, 1);
});

Deno.test("body size is bounded before JSON parsing", async () => {
  const response = await createSyncBlobHandler(fixture().dependencies)(
    request(
      { action: "list", prefix: `${USER}/` },
      { "content-length": String(MAX_BLOB_REQUEST_BYTES + 1) },
    ),
  );
  assertEquals(response.status, 413);
  assertEquals(await response.json(), { error: "request_too_large" });
});

Deno.test("upload length and content type are strict", async () => {
  for (
    const body of [
      { contentLength: "12", contentType: "application/octet-stream" },
      { contentLength: -1, contentType: "application/octet-stream" },
      { contentLength: 12, contentType: "text/plain\r\nx-evil: true" },
      { contentLength: 12, contentType: "text/pläin" },
    ]
  ) {
    const state = fixture();
    const response = await createSyncBlobHandler(state.dependencies)(
      request({
        action: "sign-upload",
        key: `${USER}/attachment/file.bin`,
        ...body,
      }),
    );
    assertEquals(response.status, 400);
    assertEquals(state.writes, []);
    assertEquals(state.uploads, []);
  }
});

Deno.test("upload limit covers the complete 50 MiB encrypted wire envelope", async () => {
  const expectedWireBytes = ATTACHMENT_NONCE_BYTES +
    MAX_CIPHERTEXT_PREFIX_BYTES +
    4 * Math.ceil(
        (MAX_UPLOAD_PLAINTEXT_BYTES + AES_GCM_TAG_BYTES) / 3,
      );
  assertEquals(MAX_UPLOAD_BYTES, expectedWireBytes);
  assertEquals(MAX_UPLOAD_BYTES, 69_905_103);

  const accepted = fixture();
  const acceptedResponse = await createSyncBlobHandler(accepted.dependencies)(
    request({
      action: "sign-upload",
      key: `${USER}/attachment/file.bin`,
      contentLength: MAX_UPLOAD_BYTES,
    }),
  );
  assertEquals(acceptedResponse.status, 200);
  assertEquals(accepted.uploads[0]?.contentLength, MAX_UPLOAD_BYTES);

  const rejected = fixture();
  const rejectedResponse = await createSyncBlobHandler(rejected.dependencies)(
    request({
      action: "sign-upload",
      key: `${USER}/attachment/file.bin`,
      contentLength: MAX_UPLOAD_BYTES + 1,
    }),
  );
  assertEquals(rejectedResponse.status, 400);
  assertEquals(await rejectedResponse.json(), {
    error: "invalid_content_length",
  });
  assertEquals(rejected.uploads, []);
});

Deno.test("delete arrays are unique, owner-bound, and capped", async () => {
  const cases: unknown[] = [
    Array.from(
      { length: MAX_DELETE_KEYS + 1 },
      (_, index) => `${USER}/${index}`,
    ),
    [`${USER}/same`, `${USER}/same`],
    ["22222222-2222-4222-8222-222222222222/file"],
  ];
  for (const keys of cases) {
    const state = fixture();
    const response = await createSyncBlobHandler(state.dependencies)(
      request({ action: "delete", keys }),
    );
    assertEquals(response.status, 400);
    assertEquals(state.deletes, []);
  }
});

Deno.test("HTTP 200 multi-delete object errors are treated as failures", () => {
  assertEquals(
    failedDeleteKeys({
      Errors: [
        {
          Key: `${USER}/attachment/failed.bin`,
          Code: "AccessDenied",
          Message: "denied",
        },
      ],
    }),
    [`${USER}/attachment/failed.bin`],
  );
  assertEquals(failedDeleteKeys({}), []);
  assertThrows(
    () =>
      requireSuccessfulDeleteObjects({
        Errors: [{ Key: `${USER}/attachment/failed.bin` }],
      }),
    Error,
    "S3 multi-delete failed for 1 object(s)",
  );
  requireSuccessfulDeleteObjects({});
});

Deno.test("every storage action retains its authorization gate", async () => {
  const deniedUpload = fixture({ writeAllowed: false });
  assertEquals(
    (await createSyncBlobHandler(deniedUpload.dependencies)(
      request({
        action: "sign-upload",
        key: `${USER}/file`,
        contentLength: 1,
      }),
    )).status,
    403,
  );
  assertEquals(deniedUpload.uploads, []);

  const deniedRead = fixture({ readAllowed: false });
  assertEquals(
    (await createSyncBlobHandler(deniedRead.dependencies)(
      request({ action: "sign-download", key: `${USER}/file` }),
    )).status,
    403,
  );
  assertEquals(deniedRead.reads, [USER]);

  const deniedDelete = fixture({ deleteAllowed: false });
  assertEquals(
    (await createSyncBlobHandler(deniedDelete.dependencies)(
      request({ action: "delete", keys: [`${USER}/file`] }),
    )).status,
    403,
  );
  assertEquals(deniedDelete.deletes, []);
});

Deno.test("truncated listings fail instead of returning partial cleanup data", async () => {
  const state = fixture({
    listResult: { keys: [`${USER}/partial`], truncated: true },
  });
  const response = await createSyncBlobHandler(state.dependencies)(
    request({ action: "list", prefix: `${USER}/` }),
  );
  assertEquals(response.status, 409);
  assertEquals(await response.json(), { error: "list_limit_exceeded" });
});

// Structural extras let these tests exercise the old public factory in the red
// phase: ignoring resetGeneration must fail behavior, not type checking.
function generationFixture() {
  const state = fixture();
  let generation = "7";
  let rpcFailure = false;
  let headFailure = false;
  let resetDuringHead = false;
  const objects = new Set<string>();
  const checks: string[] = [];
  const heads: string[] = [];
  const dependencies = {
    ...state.dependencies,
    authorizeUpload: (_auth: string, requested: string) => {
      checks.push(requested);
      if (rpcFailure) return Promise.reject(new Error("rpc unavailable"));
      return Promise.resolve(
        requested === generation
          ? { status: "ok" as const, resetGeneration: generation }
          : { status: "stale" as const },
      );
    },
    headObject: async (key: string) => {
      heads.push(key);
      await Promise.resolve();
      if (resetDuringHead) generation = "8";
      if (headFailure || !objects.has(key)) {
        return Promise.reject(new Error("storage unavailable"));
      }
      return Promise.resolve();
    },
  };
  return {
    ...state,
    checks,
    heads,
    objects,
    handler: createSyncBlobHandler(dependencies),
    reset: () => {
      generation = "8";
    },
    failRpc: () => {
      rpcFailure = true;
    },
    failHead: () => {
      headFailure = true;
    },
    raceHead: () => {
      resetDuringHead = true;
    },
  };
}

const UPLOAD = {
  action: "sign-upload",
  key: `${USER}/attachment/v3/file.bin`,
  contentLength: 12,
  resetGeneration: "7",
};
const PHYSICAL =
  `${USER}/.sync-generation/7/aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa/attachment/v3/file.bin`;

Deno.test("protected signing binds the server generation and physical key", async () => {
  const state = generationFixture();
  const response = await state.handler(request(UPLOAD));
  assertEquals(response.status, 200);
  const body = await response.json();
  assertEquals(body.resetGeneration, "7");
  assertEquals(body.storageKey.startsWith(`${USER}/.sync-generation/7/`), true);
  assertEquals(body.storageKey.endsWith("/attachment/v3/file.bin"), true);
  assertEquals(state.uploads[0].key, body.storageKey);
  assertEquals(state.checks, ["7"]);
  const again = await (await state.handler(request(UPLOAD))).json();
  assertEquals(again.storageKey === body.storageKey, false);
});

Deno.test("invalid or stale generation never signs, including explicit null", async () => {
  for (
    const resetGeneration of [
      null,
      7,
      "",
      "00",
      "-1",
      "1.5",
      " 7",
      "7 ",
      "9223372036854775808",
      {},
      "8",
    ]
  ) {
    const state = generationFixture();
    const response = await state.handler(
      request({ ...UPLOAD, resetGeneration }),
    );
    assertEquals(response.status, resetGeneration === "8" ? 409 : 400);
    assertEquals(state.uploads, []);
  }
  const state = generationFixture();
  state.failRpc();
  assertEquals((await state.handler(request(UPLOAD))).status, 500);
  assertEquals(state.uploads, []);
});

Deno.test("reserved paths cannot downgrade or nest and expanded keys are bounded", async () => {
  for (
    const key of [
      PHYSICAL,
      `${USER}/.sync-generation/broken`,
      `${USER}/nested/.sync-generation/broken`,
      `${USER}/.sync-generation`,
      "22222222-2222-4222-8222-222222222222/file",
    ]
  ) {
    for (const protectedRequest of [true, false]) {
      const state = generationFixture();
      const body: Record<string, unknown> = { ...UPLOAD, key };
      if (!protectedRequest) delete body.resetGeneration;
      assertEquals((await state.handler(request(body))).status, 400);
      assertEquals(state.uploads, []);
    }
  }
  const state = generationFixture();
  assertEquals(
    (await state.handler(request({
      ...UPLOAD,
      key: `${USER}/${"a".repeat(950)}`,
    }))).status,
    400,
  );
  assertEquals(state.uploads, []);
});

Deno.test("finalize is repeatable only for an existing current protected object", async () => {
  const state = generationFixture();
  state.objects.add(PHYSICAL);
  for (let i = 0; i < 2; i++) {
    const response = await state.handler(request({
      action: "finalize-upload",
      storageKey: PHYSICAL,
      resetGeneration: "7",
    }));
    assertEquals(response.status, 200);
    assertEquals(await response.json(), {
      storageKey: PHYSICAL,
      resetGeneration: "7",
    });
  }
  assertEquals(state.checks, ["7", "7", "7", "7"]);
  assertEquals(state.heads, [PHYSICAL, PHYSICAL]);
});

Deno.test("late PUT after reset cannot finalize even with current write access", async () => {
  const state = generationFixture();
  const signed = await (await state.handler(request(UPLOAD))).json();
  state.reset();
  state.objects.add(signed.storageKey);
  const response = await state.handler(request({
    action: "finalize-upload",
    storageKey: signed.storageKey,
    resetGeneration: "7",
  }));
  assertEquals(response.status, 409);
  assertEquals(await response.json(), { error: "stale_reset_generation" });
  assertEquals(state.heads, []);
});

Deno.test("reset during HEAD is caught by the second SQL check", async () => {
  const state = generationFixture();
  state.objects.add(PHYSICAL);
  state.raceHead();
  const response = await state.handler(request({
    action: "finalize-upload",
    storageKey: PHYSICAL,
    resetGeneration: "7",
  }));
  assertEquals(response.status, 409);
  assertEquals(await response.json(), { error: "stale_reset_generation" });
  assertEquals(state.checks, ["7", "7"]);
  assertEquals(state.heads, [PHYSICAL]);
});

Deno.test("finalize rejects malformed, foreign and mismatched requests before HEAD", async () => {
  for (
    const body of [
      { storageKey: PHYSICAL },
      { storageKey: PHYSICAL, resetGeneration: null },
      { storageKey: PHYSICAL, resetGeneration: "8" },
      { storageKey: `${USER}/file`, resetGeneration: "7" },
      {
        storageKey: PHYSICAL.replace(
          USER,
          "22222222-2222-4222-8222-222222222222",
        ),
        resetGeneration: "7",
      },
      { storageKey: PHYSICAL.replace("/7/", "/07/"), resetGeneration: "7" },
      { resetGeneration: "7" },
    ]
  ) {
    const state = generationFixture();
    assertEquals(
      (await state.handler(request({ action: "finalize-upload", ...body })))
        .status,
      400,
    );
    assertEquals(state.heads, []);
  }
});

Deno.test("finalize storage and RPC failures cannot succeed", async () => {
  for (const failure of ["missing", "storage", "rpc"]) {
    const state = generationFixture();
    if (failure !== "missing") state.objects.add(PHYSICAL);
    if (failure === "storage") state.failHead();
    if (failure === "rpc") state.failRpc();
    assertEquals(
      (await state.handler(request({
        action: "finalize-upload",
        storageKey: PHYSICAL,
        resetGeneration: "7",
      }))).status,
      500,
    );
  }
});

Deno.test("protected paths still use read access and physical cleanup keys", async () => {
  const state = fixture({
    writeAllowed: false,
    listResult: { keys: [PHYSICAL], truncated: false },
  });
  const handler = createSyncBlobHandler(state.dependencies);
  const read = await handler(
    request({ action: "sign-download", key: PHYSICAL }),
  );
  assertEquals(read.status, 200);
  assertEquals((await read.json()).url, `https://storage.test/${PHYSICAL}`);
  const list = await handler(request({ action: "list", prefix: `${USER}/` }));
  assertEquals(await list.json(), { keys: [PHYSICAL] });
  assertEquals(
    (await handler(request({ action: "delete", keys: [PHYSICAL] }))).status,
    200,
  );
  assertEquals(state.deletes, [[PHYSICAL]]);
});

Deno.test("finalize requires auth and write access even when generation matches", async () => {
  const state = fixture({ writeAllowed: false });
  let heads = 0;
  const handler = createSyncBlobHandler({
    ...state.dependencies,
    authorizeUpload: () =>
      Promise.resolve({ status: "ok", resetGeneration: "7" }),
    headObject: () => {
      heads++;
      return Promise.resolve();
    },
  });
  const body = {
    action: "finalize-upload",
    storageKey: PHYSICAL,
    resetGeneration: "7",
  };
  assertEquals(
    (await handler(request(body, { authorization: "" }))).status,
    401,
  );
  assertEquals((await handler(request(body))).status, 403);
  assertEquals(heads, 0);
  const missingRpc = createSyncBlobHandler(fixture().dependencies);
  assertEquals((await missingRpc(request(UPLOAD))).status, 500);
  assertEquals((await missingRpc(request(body))).status, 500);
});

Deno.test("protected signing handles generation changes and the exact key limit", async () => {
  const state = generationFixture();
  state.reset();
  const signed = await state.handler(
    request({ ...UPLOAD, resetGeneration: "8" }),
  );
  assertEquals(signed.status, 200);
  const body = await signed.json();
  assertEquals(body.resetGeneration, "8");
  assertEquals(body.storageKey.startsWith(`${USER}/.sync-generation/8/`), true);
  for (const [length, status] of [[931, 200], [932, 400]]) {
    const response = await state.handler(request({
      ...UPLOAD,
      resetGeneration: "8",
      key: `${USER}/${"a".repeat(length)}`,
    }));
    assertEquals(response.status, status);
    if (status === 200) {
      assertEquals((await response.json()).storageKey.length, 1024);
    }
  }
});

Deno.test("a failed second RPC cannot finalize a successful HEAD", async () => {
  const state = fixture();
  let calls = 0;
  const handler = createSyncBlobHandler({
    ...state.dependencies,
    authorizeUpload: () => {
      if (++calls === 2) return Promise.reject(new Error("rpc unavailable"));
      return Promise.resolve({ status: "ok", resetGeneration: "7" });
    },
    headObject: () => Promise.resolve(),
  });
  assertEquals(
    (await handler(request({
      action: "finalize-upload",
      storageKey: PHYSICAL,
      resetGeneration: "7",
    }))).status,
    500,
  );
  assertEquals(calls, 2);
});

Deno.test("reservation capacity refuses before issuing any PUT capability", async () => {
  const f = fixture();
  f.dependencies.reserveUpload = () => Promise.resolve({ status: "capacity" });
  const response = await createSyncBlobHandler(f.dependencies)(request({
    action: "sign-upload",
    key: `${USER}/attachment/v3/file.bin`,
    contentType: "application/octet-stream",
    contentLength: 32,
  }));
  assertEquals(response.status, 429);
  assertEquals(await response.json(), { error: "sync_blob_cleanup_capacity" });
  assertEquals(f.uploads, []);
});

Deno.test("a full account gets a named refusal and no PUT capability", async () => {
  const f = fixture();
  const lengths: number[] = [];
  const blocked: string[] = [];
  f.dependencies.reserveUpload = (_auth, _key, _logical, _gen, length) => {
    lengths.push(length);
    return Promise.resolve({ status: "full" });
  };
  f.dependencies.onUploadBlocked = (code) => blocked.push(code);
  const response = await createSyncBlobHandler(f.dependencies)(request({
    action: "sign-upload",
    key: `${USER}/attachment/v3/file.bin`,
    contentType: "application/octet-stream",
    contentLength: 32,
  }));
  assertEquals(response.status, 403);
  assertEquals(await response.json(), { error: "sync_storage_limit_reached" });
  assertEquals(f.uploads, []);
  assertEquals(lengths, [32]);
  assertEquals(blocked, ["sync_storage_limit_reached"]);
});

Deno.test("native/server callers need no CORS for success, errors or OPTIONS", async () => {
  // No browser origins are allowed, including our own website.
  for (
    const origin of [null, "https://foreign.invalid", "https://unboundchat.net"]
  ) {
    for (const method of ["POST", "GET", "OPTIONS"]) {
      const handler = createSyncBlobHandler(fixture().dependencies);
      const incoming = method === "POST"
        ? request({
          action: "sign-upload",
          key: `${USER}/attachment/file.bin`,
          contentType: "application/octet-stream",
          contentLength: 12,
        })
        : new Request("https://example.test", { method });
      if (origin !== null) incoming.headers.set("Origin", origin);
      const response = await handler(incoming);
      assertEquals(
        response.status,
        method === "POST" ? 200 : method === "GET" ? 405 : 204,
      );
      for (
        const header of [
          "Access-Control-Allow-Origin",
          "Access-Control-Allow-Methods",
          "Access-Control-Allow-Headers",
          "Access-Control-Allow-Credentials",
        ]
      ) {
        assertEquals(response.headers.get(header), null);
      }
      await response.text();
    }
  }
});

for (const build of [434, 435, 637]) {
  Deno.test(`shipped build ${build} ordinary blob request shapes work without a reset build header`, async () => {
    const key = `${USER}/attachment/file.bin`;
    const workspaceKey = `${USER}/workspace/fixture/file.bin`;
    const state = fixture({
      listResult: { keys: [workspaceKey], truncated: false },
    });
    state.dependencies.authorizeUpload = (_auth, generation) =>
      Promise.resolve({ status: "ok", resetGeneration: generation });
    state.dependencies.headObject = () => Promise.resolve();
    state.dependencies.workspaceCandidates = () =>
      Promise.resolve([workspaceKey]);
    state.dependencies.cleanupStatus = () => Promise.resolve(1);
    state.dependencies.retirementClaim = () => {
      throw new Error("ordinary blob request entered retirement");
    };
    const handler = createSyncBlobHandler(state.dependencies);
    const headers: Record<string, string> = build === 637
      ? { "x-unbound-platform": "android" }
      : {};
    const run = async (action: string, body: Record<string, unknown> = {}) => {
      const response = await handler(request({ action, ...body }, headers));
      assertEquals(response.status, 200, action);
      return await response.json();
    };
    const upload = {
      key,
      contentType: "application/octet-stream",
      contentLength: 12,
    };
    const signed = await run("sign-upload", upload);
    assertEquals(signed.headers, {
      "content-type": upload.contentType,
      "content-length": "12",
    });
    assertEquals(signed.storageKey, undefined);
    assertEquals(await run("sign-download", { key }), {
      url: `https://storage.test/${key}`,
      expiresIn: 900,
    });
    assertEquals(await run("list", { prefix: `${USER}/` }), {
      keys: [workspaceKey],
    });
    assertEquals(await run("delete", { keys: [key] }), {
      deleted: 1,
      pending: 1,
    });
    if (build === 637) {
      const protectedUpload = await run("sign-upload", {
        ...upload,
        resetGeneration: "0",
      });
      assertEquals(protectedUpload.resetGeneration, "0");
      assertEquals(typeof protectedUpload.storageKey, "string");
      assertEquals(
        await run("finalize-upload", {
          resetGeneration: "0",
          storageKey: protectedUpload.storageKey,
        }),
        {
          resetGeneration: "0",
          storageKey: protectedUpload.storageKey,
        },
      );
      assertEquals(await run("cleanup-status"), { pending: 1 });
      assertEquals(await run("forget-workspace", { syncId: "fixture" }), {
        deleted: 1,
        pending: 1,
      });
    }
  });
}
