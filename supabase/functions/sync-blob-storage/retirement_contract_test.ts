// SPDX-License-Identifier: MIT
import { assertEquals } from "@std/assert";
import {
  createSyncBlobHandler,
  type SyncBlobHandlerDependencies,
} from "./handler.ts";
import { createRequestAccessChecks } from "./request_clients.ts";
import fixture from "../../../test/fixtures/sync_reset_retirement_contract.json" with {
  type: "json",
};

Deno.test("retirement cleanup matches the shared wire contract", async () => {
  for (
    const [expectedStatus, expectedBody] of Object.entries(fixture.responses)
  ) {
    const status = Number(expectedStatus);
    const { method, path, headers, body } = fixture.request;
    const request = new Request(new URL(path, "https://edge.test"), {
      method,
      headers,
      body: JSON.stringify(
        status === 400 ? { ...body, resetGeneration: 8 } : body,
      ),
    });
    const access = createRequestAccessChecks(request, (rpcHeaders) => ({
      rpc(name, args) {
        assertEquals(name, "claim_own_retired_sync_blob_cleanup");
        assertEquals(rpcHeaders, {
          Authorization: headers.authorization,
          "x-unbound-app-build": headers["x-unbound-app-build"],
        });
        assertEquals(args, {
          p_reset_generation: body.resetGeneration,
          p_capability: body.capability,
          p_keys: [],
        });
        if (status === 423 || status === 426) {
          return Promise.resolve({
            data: null,
            error: { code: `PT${status}` },
          });
        }
        if (status === 500) {
          return Promise.resolve({ data: null, error: { code: "XX000" } });
        }
        if (status === 403) {
          return Promise.resolve({ data: null, error: { code: "42501" } });
        }
        return Promise.resolve({
          data: { keys: [], legacyKeys: [], pending: 0, leases: [] },
          error: null,
        });
      },
    }));
    const dependencies: SyncBlobHandlerDependencies = {
      authenticate: () =>
        Promise.resolve("11111111-1111-4111-8111-111111111111"),
      requireReadAccess: () => Promise.resolve(false),
      requireWriteAccess: () => Promise.resolve(false),
      requireDeleteAccess: () => Promise.resolve(false),
      retirementClaim: access.retirementClaim,
      listKeys: () => Promise.resolve({ keys: [], truncated: false }),
      deleteKeys: () => Promise.reject(new Error("unexpected_delete")),
      deleteLegacyKeys: () => Promise.reject(new Error("unexpected_delete")),
      signUpload: () => Promise.reject(new Error("unexpected_upload")),
      signDownload: () => Promise.reject(new Error("unexpected_download")),
    };
    const response = await createSyncBlobHandler(dependencies)(request);
    assertEquals(response.status, status);
    assertEquals(await response.json(), expectedBody);
  }
});
