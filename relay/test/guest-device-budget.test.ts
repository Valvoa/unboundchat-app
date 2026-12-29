// SPDX-License-Identifier: MIT
import { expect, test } from "vitest";
import { BootCreationBudget } from "../src/mailbox/boot-creation-budget";
import { MemoryMailboxStorage } from "../src/mailbox/storage";
import { DAY, randomHex } from "../src/mailbox/wire";

test("device rolling-day limit rejects a fourth grant even with zero pending grants, then rolls over", () => {
  let now = Date.now();
  const store = new MemoryMailboxStorage(), budget = new BootCreationBudget(store, () => now);
  const principal = { kind: "device" as const, key: randomHex(32) };
  const scope = () => ({ principal, binding: `gw-${randomHex(16)}`, setup_hash: randomHex(32), expires: now + 600000 });
  for (let i = 0; i < 3; i++) {
    budget.device(`operation:${i}`, scope(), []);
    budget.consumed(`operation:${i}`);
  }
  expect(store.scan<{ consumed: boolean }>("guest:device:", 10).every(row => row.value.consumed)).toBe(true);
  expect(() => budget.device("fourth", scope(), [])).toThrow("guest_quota_device");
  now += DAY - 1;
  expect(() => budget.device("still-fourth", scope(), [])).toThrow("guest_quota_device");
  now++;
  expect(() => budget.device("tomorrow", scope(), [])).not.toThrow();
});
