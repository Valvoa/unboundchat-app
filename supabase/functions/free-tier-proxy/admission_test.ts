// SPDX-License-Identifier: MIT
import { assert, assertEquals } from "@std/assert";
import {
  deriveAdmissionToken,
  hashAdmissionToken,
  isAdmissionNonce,
  isAdmissionToken,
} from "./admission.ts";

Deno.test("admission capabilities are deterministic, secret-bound 256-bit values", async () => {
  const deviceId = "11111111-1111-4111-8111-111111111111";
  const nonce = "22222222-2222-4222-8222-222222222222";
  const first = await deriveAdmissionToken(deviceId, nonce, "secret-one");
  const retry = await deriveAdmissionToken(deviceId, nonce, "secret-one");
  const other = await deriveAdmissionToken(deviceId, nonce, "secret-two");
  assertEquals(first.length, 43);
  assert(isAdmissionToken(first));
  assertEquals(retry, first);
  assert(first !== other);
  assert(/^[0-9a-f]{64}$/.test(await hashAdmissionToken(first)));
});

Deno.test("admission parser rejects malformed capabilities", () => {
  assertEquals(isAdmissionToken(null), false);
  assertEquals(isAdmissionToken("a".repeat(42)), false);
  assertEquals(isAdmissionToken("a".repeat(44)), false);
  assertEquals(isAdmissionToken(`${"a".repeat(42)}+`), false);
});

Deno.test("admission issuance nonce requires a UUIDv4", () => {
  assert(isAdmissionNonce("22222222-2222-4222-8222-222222222222"));
  assertEquals(
    isAdmissionNonce("22222222-2222-2222-8222-222222222222"),
    false,
  );
  assertEquals(isAdmissionNonce(null), false);
});
