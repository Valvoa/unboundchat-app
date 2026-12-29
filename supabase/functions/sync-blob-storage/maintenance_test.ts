// SPDX-License-Identifier: MIT
import { assertEquals } from "@std/assert";
import {
  type CleanupLease,
  createBlobCleanupWorker,
  createCleanupAuthenticator,
} from "./maintenance.ts";

const owner = "11111111-1111-4111-8111-111111111111";
const job: CleanupLease = {
  user_id: owner,
  storage_key:
    `${owner}/.sync-generation/0/cccccccc-cccc-4ccc-8ccc-cccccccccccc/workspace/file/1/v3/file.bin`,
  lease: "dddddddd-dddd-4ddd-8ddd-dddddddddddd",
};
function request(body: unknown = {}) {
  return new Request("https://edge.test/blob/maintenance", {
    method: "POST",
    headers: {
      authorization: "Bearer synthetic-worker",
      "content-type": "application/json",
    },
    body: JSON.stringify(body),
  });
}

Deno.test("worker retains unknown PUT owner after successful deletion and purges late completion again", async () => {
  const objects = new Set([job.storage_key]);
  let attempts = 0;
  let receipts = 0;
  const handler = createBlobCleanupWorker({
    authorize: () => "synthetic-worker",
    claim: () => Promise.resolve([job]),
    deleteKeys: (keys) => {
      attempts++;
      for (const key of keys) objects.delete(key);
      return Promise.resolve();
    },
    record: (_auth, jobs, succeeded) => {
      assertEquals(jobs, [job]);
      assertEquals(succeeded, true);
      receipts++;
      return Promise.resolve(1);
    },
  });
  const first = await handler(request());
  assertEquals(first.status, 200);
  assertEquals((await first.json()).pending, 1);
  assertEquals(objects.size, 0);
  // An admitted PUT finishes after the first purge. URL expiry would not have
  // settled this capability; durable scheduling must retain and retry its key.
  objects.add(job.storage_key);
  const second = await handler(request());
  assertEquals(second.status, 200);
  assertEquals((await second.json()).pending, 1);
  assertEquals(objects.size, 0);
  assertEquals(attempts, 2);
  assertEquals(receipts, 2);
});

Deno.test("worker records failed deletion and exposes lost lease without false completion", async () => {
  let recordedSuccess: boolean | undefined;
  const handler = createBlobCleanupWorker({
    authorize: () => "synthetic-worker",
    claim: () => Promise.resolve([job]),
    deleteKeys: () => Promise.reject(new Error("synthetic delete failure")),
    record: (_auth, _jobs, succeeded) => {
      recordedSuccess = succeeded;
      return Promise.resolve(0);
    },
  });
  const response = await handler(request());
  assertEquals(recordedSuccess, false);
  assertEquals(response.status, 409);
  assertEquals(await response.json(), {
    attempted: 1,
    recorded: 0,
    pending: 1,
  });
});

Deno.test("worker accepts no caller job identity and rejects unowned or excessive SQL lease inventory", async () => {
  let claims = 0;
  let deletes = 0;
  const deps = {
    authorize: () => "synthetic-worker",
    claim: () => {
      claims++;
      return Promise.resolve([job]);
    },
    deleteKeys: () => {
      deletes++;
      return Promise.resolve();
    },
    record: () => Promise.resolve(1),
  };
  assertEquals(
    (await createBlobCleanupWorker(deps)(request({ userId: owner }))).status,
    400,
  );
  assertEquals(claims, 0);
  assertEquals(
    (await createBlobCleanupWorker({
      ...deps,
      claim: () => Promise.resolve(Array(101).fill(job)),
    })(request())).status,
    503,
  );
  assertEquals(
    (await createBlobCleanupWorker({
      ...deps,
      claim: () =>
        Promise.resolve([{ ...job, storage_key: "other-owner/private" }]),
    })(request())).status,
    503,
  );
  assertEquals(deletes, 0);
});

Deno.test("maintenance authenticates configured secrets and legacy role before any privileged call", async () => {
  const originalGet = Deno.env.get;
  const originalError = console.error;
  const events: string[] = [];
  const secret = "sb_secret_FAKE_MAINTENANCE";
  const rotated = "sb_secret_FAKE_ROTATED";
  const legacy = "FAKE_LEGACY_ROLE";
  let calls = 0;
  console.error = (line: string) => {
    events.push(line);
  };
  try {
    for (const generation of ["legacy", "new", "coexistence"]) {
      Deno.env.get = (name) =>
        ({
          ...(generation !== "legacy"
            ? {
              SUPABASE_SECRET_KEYS: JSON.stringify({
                default: secret,
                rotated,
              }),
            }
            : {}),
          ...(generation !== "new"
            ? { SUPABASE_SERVICE_ROLE_KEY: legacy }
            : {}),
        } as Record<string, string>)[name];
      const handler = createBlobCleanupWorker({
        authorize: createCleanupAuthenticator(),
        claim: (key) => {
          calls++;
          assertEquals([secret, rotated, legacy].includes(key), true);
          return Promise.resolve([]);
        },
        deleteKeys: () => {
          throw new Error("unexpected_delete");
        },
        record: () => {
          throw new Error("unexpected_record");
        },
      });
      const allowed: Record<string, string>[] = [
        ...(generation !== "legacy"
          ? [{ apikey: secret }, { apikey: rotated }]
          : []),
        ...(generation !== "new"
          ? [{ authorization: `Bearer ${legacy}` }, { apikey: legacy }]
          : []),
      ];
      for (const headers of allowed) {
        assertEquals(
          (await handler(
            new Request("https://edge.test/maintenance", {
              method: "POST",
              headers,
              body: "{}",
            }),
          )).status,
          200,
        );
      }
      const before = calls;
      for (
        const headers of [
          {},
          { apikey: "sb_publishable_FAKE_PUBLIC" },
          { authorization: "Bearer FAKE_USER_JWT" },
          { apikey: "sb_secret_FAKE_WRONG" },
          { authorization: `Bearer ${secret}` },
          { authorization: "Basic FAKE_WRONG" },
        ]
      ) {
        assertEquals(
          (await handler(
            new Request("https://edge.test/maintenance", {
              method: "POST",
              headers: headers as Record<string, string>,
              body: "{}",
            }),
          )).status,
          401,
        );
        assertEquals(
          events.at(-1),
          JSON.stringify({
            event: "sync_blob.cleanup.blocked",
            errorType: "AuthorizationError",
            errorCode: "worker_denied",
          }),
        );
      }
      assertEquals(calls, before);
    }
    assertEquals(events.some((line) => line.includes("FAKE_")), false);
  } finally {
    Deno.env.get = originalGet;
    console.error = originalError;
  }
});
