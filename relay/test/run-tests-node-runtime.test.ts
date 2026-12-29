// SPDX-License-Identifier: MIT
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, beforeEach, expect, it } from "vitest";
import {
  assertRelayNodeRuntime,
  RelayTestTemporaryError,
  relayTestRunnerFailure,
} from "../tool/run-tests";

let fixture: string;

beforeEach(() => {
  fixture = mkdtempSync(join(tmpdir(), "relay-test-node-runtime-"));
});

afterEach(() => {
  rmSync(fixture, { recursive: true, force: true });
});

function fakeNode(version: string): void {
  writeFileSync(join(fixture, "node"), `#!/bin/sh
[ "$#" -eq 2 ] && [ "$1" = "-p" ] && [ "$2" = "process.versions.bun ?? ''" ] || exit 2
printf '%s\\n' '${version}'
`, { mode: 0o700 });
}

it("refuses a Bun shim with the stable runner diagnostic", () => {
  fakeNode("1.2.3");
  expect.assertions(3);
  try {
    assertRelayNodeRuntime({ PATH: fixture }, fixture);
  } catch (error) {
    expect(error).toBeInstanceOf(RelayTestTemporaryError);
    expect(error).toMatchObject({ code: "relay_test_node_runtime_refused" });
    expect(relayTestRunnerFailure(error)).toBe(
      "test_runner_failed error_class=RelayTestTemporaryError code=relay_test_node_runtime_refused",
    );
  }
});

it("accepts node when the Bun version is empty", () => {
  fakeNode("");
  expect(() => assertRelayNodeRuntime({ PATH: fixture }, fixture)).not.toThrow();
});

it("refuses when node is absent from PATH", () => {
  expect(() => assertRelayNodeRuntime({ PATH: fixture }, fixture)).toThrow(
    "relay_test_node_runtime_refused",
  );
});
