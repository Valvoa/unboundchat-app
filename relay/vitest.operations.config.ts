// SPDX-License-Identifier: MIT
import { defineConfig } from "vitest/config";
export default defineConfig({
  cacheDir: process.env.UNBOUND_RELAY_VITE_CACHE,
  test: {
    name: "operations-cli",
    environment: "node",
    pool: "forks",
    maxWorkers: 1,
    include: [
      "test/retention-source-coverage.test.ts",

      "test/hermes-operations-legacy-port.test.ts",
      "test/hermes-operations-ram-admission.test.ts",






      "test/run-tests-node-runtime.test.ts",
      "test/stock-server-ownership.test.ts",
      "test/stock-release-tag.test.ts",











    ],
  },
});
