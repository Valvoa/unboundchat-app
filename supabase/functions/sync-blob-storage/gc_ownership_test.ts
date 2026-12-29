// SPDX-License-Identifier: MIT
import { assertEquals } from "@std/assert";
import { createSyncBlobHandler } from "./handler.ts";

const OWNER = "11111111-1111-4111-8111-111111111111";
const CURRENT =
  `${OWNER}/.sync-generation/4/cccccccc-cccc-4ccc-8ccc-cccccccccccc/workspace/file/1/v3/file.bin`;

Deno.test("GC never deletes a metadata-current object behind an authorized caller", async () => {
  const deleted: string[][] = [];
  let claimed = false;
  const dependencies = {
    authenticate: () => Promise.resolve(OWNER),
    requireWriteAccess: () => Promise.resolve(true),
    requireReadAccess: () => Promise.resolve(true),
    requireDeleteAccess: () => Promise.resolve(true),
    signUpload: () =>
      Promise.resolve({
        url: "https://store.test/put",
        headers: {},
        expiresIn: 60,
      }),
    signDownload: () =>
      Promise.resolve({ url: "https://store.test/get", expiresIn: 60 }),
    listKeys: () => Promise.resolve({ keys: [CURRENT], truncated: false }),
    deleteKeys: (keys: string[]) => {
      deleted.push(keys);
      return Promise.resolve();
    },
    // The server's final decision must own the metadata/reservation lock; a
    // client-side pointer snapshot cannot authorize deletion of this key.
    claimDeletion: (_auth: string, _keys: string[]) => {
      claimed = true;
      return Promise.resolve({ keys: [], pending: 1 });
    },
  };
  const response = await createSyncBlobHandler(dependencies)(
    new Request("https://edge.test/blob", {
      method: "POST",
      headers: {
        authorization: "Bearer fixture",
        "content-type": "application/json",
      },
      body: JSON.stringify({ action: "delete", keys: [CURRENT] }),
    }),
  );
  assertEquals(response.status, 200);
  assertEquals(deleted, []);
  assertEquals(claimed, true);
});
