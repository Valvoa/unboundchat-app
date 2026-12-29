// SPDX-License-Identifier: MIT
import { assertEquals, assertRejects } from "@std/assert";
import { createRequestAccessChecks } from "./request_clients.ts";

function request(platform?: string) {
  return new Request("https://edge.example.test", {
    headers: platform === undefined ? {} : { "x-unbound-platform": platform },
  });
}

Deno.test("all upload and access RPCs retain the exact request platform and caller", async () => {
  for (
    const platform of ["ios", "macos", "android", "windows", "linux", undefined]
  ) {
    const calls: Array<{ headers: Record<string, string>; name: string }> = [];
    const checks = createRequestAccessChecks(request(platform), (headers) => ({
      rpc: (name) => {
        calls.push({ headers, name });
        return Promise.resolve({
          data: name === "authorize_own_sync_blob_upload" ? "7" : true,
          error: null,
        });
      },
    }));
    assertEquals(await checks.authorizeUpload("Bearer fixture", "7"), {
      status: "ok",
      resetGeneration: "7",
    });
    assertEquals(
      await checks.requireWriteAccess("Bearer fixture", "owner"),
      true,
    );
    assertEquals(
      await checks.requireReadAccess("Bearer fixture", "owner"),
      true,
    );
    assertEquals(
      await checks.requireDeleteAccess("Bearer fixture", "owner"),
      true,
    );
    assertEquals(calls.map((call) => call.name), [
      "authorize_own_sync_blob_upload",
      "can_user_sync",
      "is_sync_profile_active",
      "is_sync_read_format_compatible",
      "is_sync_read_format_compatible",
      "is_current_sync_session_generation",
      "is_sync_write_format_compatible",
    ]);
    for (const call of calls) {
      assertEquals(call.headers, {
        Authorization: "Bearer fixture",
        ...(platform === undefined ? {} : { "x-unbound-platform": platform }),
      });
    }
  }
});

Deno.test("invalid platform is dropped rather than forwarded", async () => {
  for (const platform of ["IOS", "ios,macos", "invalid", "", "hostile'value"]) {
    let forwarded: Record<string, string> | undefined;
    const checks = createRequestAccessChecks(request(platform), (headers) => {
      forwarded = headers;
      return { rpc: () => Promise.resolve({ data: "0", error: null }) };
    });
    await checks.authorizeUpload("Bearer fixture", "0");
    assertEquals(forwarded, { Authorization: "Bearer fixture" });
  }
});

Deno.test("concurrent request scopes cannot share platform or auth headers", async () => {
  const calls: Record<string, string>[] = [];
  const construct = (headers: Record<string, string>) => {
    calls.push(headers);
    return { rpc: () => Promise.resolve({ data: "0", error: null }) };
  };
  const apple = createRequestAccessChecks(request("ios"), construct);
  const desktop = createRequestAccessChecks(request("windows"), construct);
  await Promise.all([
    apple.authorizeUpload("Bearer A", "0"),
    desktop.authorizeUpload("Bearer B", "0"),
    apple.authorizeUpload("Bearer C", "0"),
  ]);
  assertEquals(calls, [
    { Authorization: "Bearer A", "x-unbound-platform": "ios" },
    { Authorization: "Bearer B", "x-unbound-platform": "windows" },
    { Authorization: "Bearer C", "x-unbound-platform": "ios" },
  ]);
});

Deno.test("reservation capacity SQL state stays an explicit admission refusal", async () => {
  const checks = createRequestAccessChecks(request("ios"), () => ({
    rpc: () => Promise.resolve({ data: null, error: { code: "PT429" } }),
  }));
  assertEquals(
    await checks.reserveUpload("Bearer fixture", "key", "logical", "4", 32),
    {
      status: "capacity",
    },
  );
});

Deno.test("a full account is told apart from a denied one and the signed length reaches SQL", async () => {
  for (
    const [message, status] of [
      ["sync_storage_limit_reached", "full"],
      ["permission denied", "denied"],
    ] as const
  ) {
    const calls: { name: string; args: Record<string, unknown> }[] = [];
    const checks = createRequestAccessChecks(request("android"), () => ({
      rpc: (name, args) => {
        calls.push({ name, args });
        return Promise.resolve({
          data: null,
          error: { code: "42501", message },
        });
      },
    }));
    assertEquals(
      await checks.reserveUpload("Bearer fixture", "key", "logical", "4", 32),
      { status },
    );
    assertEquals(calls, [{
      name: "reserve_own_sync_blob_upload_sized",
      args: {
        p_storage_key: "key",
        p_logical_key: "logical",
        p_reset_generation: "4",
        p_content_length: 32,
      },
    }]);
  }
});

Deno.test("a database without the sized reservation still accepts uploads", async () => {
  const calls: { name: string; args: Record<string, unknown> }[] = [];
  let older: { data: unknown; error: { code: string } | null } = {
    data: { resetGeneration: "4" },
    error: null,
  };
  const checks = createRequestAccessChecks(request("android"), () => ({
    rpc: (name, args) => {
      calls.push({ name, args });
      return Promise.resolve(
        name.endsWith("_sized")
          ? { data: null, error: { code: "PGRST202" } }
          : older,
      );
    },
  }));
  const reserve = () =>
    checks.reserveUpload("Bearer fixture", "key", "logical", "4", 32);
  assertEquals(await reserve(), { status: "ok", resetGeneration: "4" });
  assertEquals(calls[1], {
    name: "reserve_own_sync_blob_upload",
    args: {
      p_storage_key: "key",
      p_logical_key: "logical",
      p_reset_generation: "4",
    },
  });
  // The older function's own refusals stay refusals, and a second missing
  // function is an error, not a loop.
  older = { data: null, error: { code: "PT429" } };
  assertEquals(await reserve(), { status: "capacity" });
  older = { data: null, error: { code: "PGRST202" } };
  await assertRejects(reserve, Error, "sync_blob_reservation_failed");
  assertEquals(calls.length, 6);
});

Deno.test("DELETE refuses readable ciphertext when ordinary writes are format-incompatible", async () => {
  const calls: string[] = [];
  const checks = createRequestAccessChecks(request("android"), () => ({
    rpc: (name) => {
      calls.push(name);
      return Promise.resolve({
        data: name !== "is_sync_write_format_compatible",
        error: null,
      });
    },
  }));
  assertEquals(
    await checks.requireDeleteAccess("Bearer fixture", "owner"),
    false,
  );
  assertEquals(calls.includes("can_user_sync"), false);
});

Deno.test("compatible DELETE remains available without paid entitlement and fails closed on format RPC error", async () => {
  for (const error of [null, { code: "fixture_error" }]) {
    const calls: string[] = [];
    const checks = createRequestAccessChecks(request("windows"), () => ({
      rpc: (name) => {
        calls.push(name);
        return Promise.resolve({
          data: name !== "can_user_sync",
          error: name === "is_sync_write_format_compatible" ? error : null,
        });
      },
    }));
    assertEquals(
      await checks.requireDeleteAccess("Bearer fixture", "owner"),
      error === null,
    );
    assertEquals(calls.includes("can_user_sync"), false);
  }
});
