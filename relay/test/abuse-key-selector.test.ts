// SPDX-License-Identifier: MIT
import { createHmac } from "node:crypto";
import { describe, expect, it, vi } from "vitest";
import {
  abuseBucketSelectionIsCurrent,
  deriveAbuseBucketNames,
  selectAbuseBucketKeys,
} from "../src/crypto";
const current = "synthetic-current-abuse-key-at-least-32",
  previous = "synthetic-previous-abuse-key-at-least-32";
const config = {
  RELAY_ABUSE_KEY: current,
  RELAY_ABUSE_PREVIOUS_KEY: previous,
  RELAY_ABUSE_CUTOVER_AT: "10000",
};
const expected = (key: string, ip: string | null = "192.0.2.3") =>
  createHmac("sha256", key).update(
    `unbound-relay-abuse-bucket:v1\0enroll\0${ip ?? "anonymous"}`,
  ).digest("hex");
describe("fixed abuse-key overlap selection", () => {
  it("shares IPv6 /64 buckets while keeping IPv4 buckets exact", async () => {
    const selection = selectAbuseBucketKeys({ RELAY_ABUSE_KEY: current }, 100);
    const bucket = (ip: string) => deriveAbuseBucketNames(selection, "enroll", ip);
    expect(await bucket("2001:db8:abcd:42::1"))
      .toEqual(await bucket("2001:0DB8:ABCD:0042:ffff::2"));
    expect(await bucket("2001:db8:abcd:42::1"))
      .not.toEqual(await bucket("2001:db8:abcd:43::1"));
    expect(await bucket("192.0.2.1")).not.toEqual(await bucket("192.0.2.2"));
    expect(await bucket("::ffff:192.0.2.1"))
      .toEqual(await bucket("::ffff:192.0.2.2"));
  });
  it.each(
    [[9999, "before", [previous]], [10000, "overlap", [previous, current]], [
      13599,
      "overlap",
      [previous, current],
    ], [13600, "after", [current]]] as const,
  )("selects exact phase at %s", async (now, phase, keys) => {
    const selection = selectAbuseBucketKeys(config, now);
    expect(selection.phase).toBe(phase);
    expect(Object.isFrozen(selection)).toBe(true);
    expect(await deriveAbuseBucketNames(selection, "enroll", "192.0.2.3"))
      .toEqual(keys.map((k) => expected(k)));
    expect(abuseBucketSelectionIsCurrent(selection, config, now)).toBe(true);
    expect(
      await deriveAbuseBucketNames(
        selectAbuseBucketKeys(config, now),
        "enroll",
        "192.0.2.3",
      ),
    ).toEqual(keys.map((k) => expected(k)));
    expect(JSON.stringify(selection)).not.toContain(current);
    expect(JSON.stringify(selection)).not.toContain(previous);
  });
  it("preserves steady-state old derivation and anonymous identity", async () => {
    const selection = selectAbuseBucketKeys({ RELAY_ABUSE_KEY: current }, 100);
    expect(selection.phase).toBe("steady");
    expect(await deriveAbuseBucketNames(selection, "enroll", null)).toEqual([
      expected(current, null),
    ]);
    expect(
      selectAbuseBucketKeys({
        RELAY_ABUSE_KEY: current,
        RELAY_ABUSE_PREVIOUS_KEY: "",
        RELAY_ABUSE_CUTOVER_AT: "",
      }, 100).phase,
    ).toBe("steady");
  });
  it("invalidates captured selection on phase or any configuration change", async () => {
    for (const [from, to] of [[9999, 10000], [13599, 13600]]) {
      expect(
        abuseBucketSelectionIsCurrent(
          selectAbuseBucketKeys(config, from),
          config,
          to,
        ),
      ).toBe(false);
    }
    const selection = selectAbuseBucketKeys(config, 10001);
    for (
      const changed of [
        { ...config, RELAY_ABUSE_KEY: previous + "other" },
        { ...config, RELAY_ABUSE_PREVIOUS_KEY: previous + "other" },
        { ...config, RELAY_ABUSE_CUTOVER_AT: "9999" },
        { RELAY_ABUSE_KEY: current },
      ]
    ) {
      expect(abuseBucketSelectionIsCurrent(selection, changed, 10001)).toBe(
        false,
      );
    }
    expect(await deriveAbuseBucketNames(selection, "enroll", "192.0.2.3"))
      .toEqual([expected(previous), expected(current)]);
    expect(abuseBucketSelectionIsCurrent({ ...selection }, config, 10001)).toBe(
      false,
    );
  });
  it("rejects distinct strings that encode to the same authority bucket", async () => {
    const selection = selectAbuseBucketKeys({
      RELAY_ABUSE_KEY: "x".repeat(32) + "\uD800",
      RELAY_ABUSE_PREVIOUS_KEY: "x".repeat(32) + "\uD801",
      RELAY_ABUSE_CUTOVER_AT: "10000",
    }, 10001);
    await expect(deriveAbuseBucketNames(selection, "enroll", "192.0.2.3"))
      .rejects.toThrow("invalid_relay_abuse_selection");
  });
  it("keeps captured key material while hashing and rejects changed authority afterward", async () => {
    const bindings = { ...config };
    const selection = selectAbuseBucketKeys(bindings, 10001);
    const original = crypto.subtle.sign.bind(crypto.subtle);
    let entered!: () => void, release!: () => void;
    const barrier = new Promise<void>((resolve) => entered = resolve),
      held = new Promise<void>((resolve) => release = resolve);
    const spy = vi.spyOn(crypto.subtle, "sign").mockImplementation(
      async (...args) => {
        const result = await original(...args);
        entered();
        await held;
        return result;
      },
    );
    try {
      const pending = deriveAbuseBucketNames(selection, "enroll", "192.0.2.3");
      await barrier;
      bindings.RELAY_ABUSE_KEY = current + "changed";
      release();
      expect(await pending).toEqual([expected(previous), expected(current)]);
      expect(abuseBucketSelectionIsCurrent(selection, bindings, 10001)).toBe(
        false,
      );
    } finally {
      release();
      spy.mockRestore();
    }
  });
  it.each([
    { RELAY_ABUSE_KEY: "short" },
    { ...config, RELAY_ABUSE_PREVIOUS_KEY: current },
    { ...config, RELAY_ABUSE_PREVIOUS_KEY: "" },
    { ...config, RELAY_ABUSE_CUTOVER_AT: "" },
    { ...config, RELAY_ABUSE_CUTOVER_AT: "010000" },
    { ...config, RELAY_ABUSE_CUTOVER_AT: "1.0" },
    { ...config, RELAY_ABUSE_CUTOVER_AT: "9007199254740991" },
  ])("rejects partial/corrupt overlap %#", (bindings) => {
    expect(() => selectAbuseBucketKeys(bindings, 10001)).toThrow();
    expect(
      abuseBucketSelectionIsCurrent(
        selectAbuseBucketKeys(config, 10001),
        bindings,
        10001,
      ),
    ).toBe(false);
  });
  it.each([-1, NaN, Infinity, 1.5])(
    "rejects invalid authority time %s",
    (now) => {
      expect(() => selectAbuseBucketKeys(config, now)).toThrow();
    },
  );
});
