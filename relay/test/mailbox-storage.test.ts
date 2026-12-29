// SPDX-License-Identifier: MIT
import { expect, it, vi } from "vitest";
import { MemoryMailboxStorage } from "../src/mailbox/storage";

it("does not clone retained payloads when a transaction deletes another key", () => {
  const store = new MemoryMailboxStorage();
  store.put("blob", { bytes: new Uint8Array([1, 2]) });
  store.put("expired", 1);
  const clone = vi.spyOn(globalThis, "structuredClone");
  try {
    store.transaction(() => store.delete("expired"));
    expect(clone).not.toHaveBeenCalled();
  } finally {
    clone.mockRestore();
  }
  expect(store.get("blob")).toEqual({ bytes: new Uint8Array([1, 2]) });
  expect(store.get("expired")).toBeUndefined();
});

it("lists an ordered, bounded key range without reading values", () => {
  const store = new MemoryMailboxStorage();
  for (const key of ["q:b", "q:a", "q:c", "q:", "r:a"]) store.put(key, { bytes: new Uint8Array([1]) });
  const clone = vi.spyOn(globalThis, "structuredClone");
  try {
    expect([store.keys("q:", "q:c", 10), store.keys("q:a", "r:", 2), store.keys("q:d", "q:z", 10)]).toEqual([["q:", "q:a", "q:b"], ["q:a", "q:b"], []]);
    expect(clone).not.toHaveBeenCalled();
  } finally {
    clone.mockRestore();
  }
});

it("isolates stored values from the writer and from get and scan results", () => {
  const store = new MemoryMailboxStorage();
  const value = { bytes: new Uint8Array([1, 2]) };
  store.put("blob", value);
  value.bytes[0] = 3;
  store.get<typeof value>("blob")!.bytes[0] = 4;
  store.scan<typeof value>("bl", 1)[0]!.value.bytes[1] = 5;
  expect(store.get("blob")).toEqual({ bytes: new Uint8Array([1, 2]) });
});

it("restores values and expiry after a failed transaction, including nested commits", () => {
  const store = new MemoryMailboxStorage();
  store.put("a", { count: 1 }, 10);
  store.put("b", 2);
  const failure = new Error("outer failure");
  expect(() => store.transaction(() => {
    const row = store.get<{ count: number }>("a")!;
    row.count++;
    store.put("a", row, 30);
    store.delete("b");
    store.transaction(() => store.put("c", 3, 5));
    throw failure;
  })).toThrow(failure);
  expect(store.scan("", 3)).toEqual([
    { key: "a", value: { count: 1 } },
    { key: "b", value: 2 },
  ]);
  expect(store.expired(9, 3)).toEqual([]);
  expect(store.expired(10, 3)).toEqual(["a"]);
});

it("can commit the outer transaction after rolling back an inner one", () => {
  const store = new MemoryMailboxStorage();
  store.put("a", 1);
  const result = store.transaction(() => {
    store.put("a", 2);
    expect(() => store.transaction(() => {
      store.put("a", 3);
      throw new Error("inner failure");
    })).toThrow("inner failure");
    store.put("b", 4);
    return store.get("a");
  });
  expect(result).toBe(2);
  expect(store.scan("", 2)).toEqual([{ key: "a", value: 2 }, { key: "b", value: 4 }]);
});
