// SPDX-License-Identifier: MIT
import { assertEquals } from "@std/assert";
import { isRevenueCatSnapshotWriteOutcome } from "../_shared/revenuecat_billing.ts";

Deno.test("positively retired SQL account is a terminal billing outcome", () => {
  assertEquals(isRevenueCatSnapshotWriteOutcome("account_retired"), true);
  assertEquals(
    isRevenueCatSnapshotWriteOutcome("foreign_key_violation"),
    false,
  );
  assertEquals(isRevenueCatSnapshotWriteOutcome("provider_failure"), false);
});
