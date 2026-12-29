// SPDX-License-Identifier: MIT
import { assertEquals, assertMatch, assertStringIncludes } from "@std/assert";

const indexSource = await Deno.readTextFile(
  new URL("./index.ts", import.meta.url),
);
const handlerSource = await Deno.readTextFile(
  new URL("./handler.ts", import.meta.url),
);
const signingSource = await Deno.readTextFile(
  new URL("./signing.ts", import.meta.url),
);

Deno.test("released single-PUT clients retain a length-bound upload contract", () => {
  assertStringIncludes(handlerSource, 'action === "sign-upload"');
  assertStringIncludes(signingSource, "new PutObjectCommand({");
  assertStringIncludes(signingSource, "ContentLength: options.contentLength");
  assertStringIncludes(signingSource, '"content-length"');
  assertMatch(
    handlerSource,
    /sign-upload[\s\S]*requireWriteAccess\(authHeader, userId\)[\s\S]*signUpload/,
  );
  assertStringIncludes(indexSource, "Deno.serve(handler)");
});

import { createSyncBlobHandler } from "./handler.ts";

Deno.test("legacy PUT stays exact after reset while read-only sessions can download and list", async () => {
  const user = "11111111-1111-4111-8111-111111111111";
  const key = `${user}/attachment/v2/file.bin`;
  let currentSession = true;
  const uploads: string[] = [];
  const response = {
    url: "https://storage.test/put",
    expiresIn: 900,
    headers: {
      "content-length": "12",
      "content-type": "application/octet-stream",
    },
  };
  const dependencies = {
    authenticate: () => Promise.resolve(user),
    requireWriteAccess: () => Promise.resolve(currentSession),
    requireReadAccess: () => Promise.resolve(true),
    requireDeleteAccess: () => Promise.resolve(currentSession),
    reserveUpload: () =>
      Promise.resolve({ status: "ok" as const, resetGeneration: "0" }),
    authorizeUpload: () =>
      Promise.reject(new Error("legacy must not call generation RPC")),
    signUpload: (input: { key: string }) => {
      uploads.push(input.key);
      return Promise.resolve(response);
    },
    signDownload: () =>
      Promise.resolve({ url: "https://storage.test/get", expiresIn: 900 }),
    listKeys: () => Promise.resolve({ keys: [key], truncated: false }),
    deleteKeys: () => Promise.resolve(),
  };
  const handler = createSyncBlobHandler(dependencies);
  const call = (body: unknown) =>
    handler(
      new Request("https://edge.test", {
        method: "POST",
        headers: {
          authorization: "Bearer current-generation-7",
          "content-type": "application/json",
        },
        body: JSON.stringify(body),
      }),
    );
  const upload = { action: "sign-upload", key, contentLength: 12 };
  const signed = await call(upload);
  assertEquals(signed.status, 200);
  assertEquals(await signed.json(), response);
  assertEquals(uploads, [key]);
  currentSession = false;
  assertEquals((await call(upload)).status, 403);
  assertEquals((await call({ action: "sign-download", key })).status, 200);
  const listed = await call({ action: "list", prefix: `${user}/` });
  assertEquals(listed.status, 200);
  assertEquals(await listed.json(), { keys: [key] });
  assertEquals((await call({ action: "delete", keys: [key] })).status, 403);
  assertEquals(uploads, [key]);
});

// This test also runs against the pinned pre-exact handler without any new
// imports or dependencies.
Deno.test("Edge without exact-delete support rejects the action before any mutation", async () => {
  const owner = "11111111-1111-4111-8111-111111111111";
  const visited: string[] = [];
  const unexpected = () => {
    visited.push("unexpected operation");
    return Promise.reject(new Error("unsupported action dispatched"));
  };
  const handler = createSyncBlobHandler({
    authenticate: () => {
      visited.push("authenticate");
      return Promise.resolve(owner);
    },
    requireWriteAccess: unexpected,
    requireReadAccess: unexpected,
    requireDeleteAccess: unexpected,
    claimDeletion: unexpected,
    cleanupStatus: unexpected,
    headObject: unexpected,
    signUpload: unexpected,
    signDownload: unexpected,
    listKeys: unexpected,
    deleteKeys: unexpected,
    deleteLegacyKeys: unexpected,
  });
  const response = await handler(
    new Request("https://edge.example.test/blob", {
      method: "POST",
      headers: {
        authorization: "Bearer fixture",
        "content-type": "application/json",
      },
      body: JSON.stringify({
        action: "delete-exact",
        key: `${owner}/legacy/fixture.bin`,
        resetGeneration: "0",
      }),
    }),
  );
  assertEquals(response.status, 400);
  assertEquals(await response.text(), '{"error":"unknown_action"}');
  assertEquals(visited, ["authenticate"]);
});
