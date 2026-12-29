// SPDX-License-Identifier: MIT
import { assertEquals } from "@std/assert";
import { CooldownTracker } from "./cooldown.ts";

const COOLDOWN_MS = 5000;

Deno.test("cooldown blocks a repeat inside the window and allows it after", () => {
  const tracker = new CooldownTracker(COOLDOWN_MS, 100);

  assertEquals(tracker.tryAcquire("device", 0), true);
  assertEquals(tracker.tryAcquire("device", COOLDOWN_MS - 1), false);
  // A blocked attempt must not extend the window.
  assertEquals(tracker.tryAcquire("device", COOLDOWN_MS), true);
  assertEquals(tracker.tryAcquire("device", COOLDOWN_MS + 1), false);
});

Deno.test("expired cooldown entries are dropped on write", () => {
  const tracker = new CooldownTracker(COOLDOWN_MS, 100);

  for (let index = 0; index < 50; index++) {
    tracker.tryAcquire(`device-${index}`, index);
  }
  assertEquals(tracker.size, 50);

  tracker.tryAcquire("late-device", COOLDOWN_MS + 50);

  assertEquals(tracker.size, 1);
  // The surviving entry still holds its cooldown.
  assertEquals(tracker.tryAcquire("late-device", COOLDOWN_MS + 51), false);
});

Deno.test("cooldown map never exceeds its cap under unique keys", () => {
  const maxEntries = 8;
  const tracker = new CooldownTracker(COOLDOWN_MS, maxEntries);

  for (let index = 0; index < 500; index++) {
    // All within one cooldown window, so nothing expires.
    tracker.tryAcquire(`device-${index}`, index % COOLDOWN_MS);
    assertEquals(tracker.size <= maxEntries, true);
  }

  assertEquals(tracker.size, maxEntries);
});

Deno.test("chat and naming have independent bounded cooldowns", () => {
  const tracker = new CooldownTracker(COOLDOWN_MS, 100);
  assertEquals(tracker.tryAcquire("device", 0, "chat"), true);
  assertEquals(tracker.tryAcquire("device", 1, "naming"), true);
  assertEquals(tracker.tryAcquire("device", 2, "naming"), false);
  assertEquals(tracker.tryAcquire("device", 2, "chat"), false);
  assertEquals(tracker.size, 2);
  assertEquals(tracker.tryAcquire("device", 5001, "naming"), true);
});

Deno.test("throttled naming does not delay chat or extend either window", () => {
  const tracker = new CooldownTracker(COOLDOWN_MS, 100);
  assertEquals(tracker.tryAcquire("device", 0, "naming"), true);
  assertEquals(tracker.tryAcquire("device", 1, "naming"), false);
  assertEquals(tracker.tryAcquire("device", 2, "chat"), true);
  assertEquals(tracker.tryAcquire("device", 4999, "naming"), false);
  assertEquals(tracker.tryAcquire("device", 5000, "naming"), true);
  assertEquals(tracker.tryAcquire("device", 5001, "chat"), false);
  assertEquals(tracker.tryAcquire("device", 5002, "chat"), true);
});

Deno.test("chat and naming share the same memory cap", () => {
  const tracker = new CooldownTracker(COOLDOWN_MS, 2);
  assertEquals(tracker.tryAcquire("device", 0, "chat"), true);
  assertEquals(tracker.tryAcquire("device", 1, "naming"), true);
  assertEquals(tracker.tryAcquire("other-device", 2, "naming"), true);
  assertEquals(tracker.size, 2);
  assertEquals(tracker.tryAcquire("device", 3, "naming"), false);
  assertEquals(tracker.tryAcquire("device", 3, "chat"), true);
  assertEquals(tracker.size, 2);
});

Deno.test("a refused acquire reports the wait left in its window", () => {
  const tracker = new CooldownTracker(COOLDOWN_MS, 100);
  assertEquals(tracker.acquire("device", 1_000), 0);
  const remaining = tracker.acquire("device", 3_000);
  assertEquals(remaining >= 1 && remaining <= COOLDOWN_MS, true);
  assertEquals(remaining, 3_000);
  assertEquals(tracker.acquire("device", 1_001), COOLDOWN_MS - 1);
  assertEquals(tracker.acquire("device", 1_000 + COOLDOWN_MS - 1), 1);
  // Refusals never extend the window.
  assertEquals(tracker.acquire("device", 1_000 + COOLDOWN_MS), 0);
  // A clock step backwards still refuses, but reports at most one window.
  assertEquals(tracker.acquire("device", 0), COOLDOWN_MS);
  // Each purpose reports its own window.
  assertEquals(tracker.acquire("device", 6_500, "naming"), 0);
  assertEquals(tracker.acquire("device", 7_000, "naming"), 4_500);
});
