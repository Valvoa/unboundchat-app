// SPDX-License-Identifier: MIT
import { expect, it } from "vitest";
import { appCutEndpoints } from "./hosted-worker";

it("cuts live app sockets and reconnecting mailboxes, excluding retired Pair-only endpoints", () => {
  expect(appCutEndpoints({
    connector: { active: 1, input: { auth: 1 } },
    null: { active: 1, input: {} },
    owner: { active: 0, input: { auth: 1, fetch: 10 } },
    joiner: { active: 1, input: { pair: 3 } },
    retired: { active: 0, input: { pair: 3 } },
  }, "connector")).toEqual(["owner", "joiner"]);
  expect(appCutEndpoints({}, "connector")).toEqual([]);
});
