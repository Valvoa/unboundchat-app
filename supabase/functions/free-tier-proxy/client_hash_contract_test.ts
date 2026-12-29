// SPDX-License-Identifier: MIT
import { assertEquals } from "@std/assert";

const source = await Deno.readTextFile(new URL("./index.ts", import.meta.url));

Deno.test("all client hashes and admission derivation use only dedicated material", () => {
  assertEquals(
    source.match(
      /getClientHash\(\s*req,\s*FREE_TIER_CLIENT_HASH_SECRET,?\s*\)/g,
    )?.length ?? 0,
    3,
  );
  assertEquals(
    /deriveAdmissionToken\(\s*deviceId,\s*nonce,\s*FREE_TIER_CLIENT_HASH_SECRET,?\s*\)/
      .test(source),
    true,
  );
  assertEquals(
    source.includes(
      "const FREE_TIER_CLIENT_HASH_SECRET = requireClientHashSecret()",
    ),
    true,
  );
});
