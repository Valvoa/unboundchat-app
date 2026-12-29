// SPDX-License-Identifier: MIT
import { cloudflareTest } from "@cloudflare/vitest-plugin";
import { configDefaults, defineConfig } from "vitest/config";

const fakeSecrets = {
  SUPABASE_PUBLISHABLE_KEY: "fake-test-publishable-key",
  RELAY_DATA_KEYS: '{"1":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"}',
  RELAY_OPERATIONAL_KEYS: '{"1":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"}',
  RELAY_OPERATIONAL_KEY_VERSION: "1",
  FCM_CREDENTIAL_REVISION: "1",
  RELAY_ENROLLMENT_SIGNING_KEYS:
    '{"1":"AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQE"}',
  RELAY_ENROLLMENT_SIGNING_KEY_VERSION: "1",
  RELAY_GATEWAY_ID_KEYS: '{"1":"AgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgI"}',
  RELAY_GATEWAY_ID_KEY_VERSION: "1",
  RELAY_INTERNAL_PROOF_KEYS:
    '{"1":"AwMDAwMDAwMDAwMDAwMDAwMDAwMDAwMDAwMDAwMDAwM"}',
  RELAY_INTERNAL_PROOF_KEY_VERSION: "1",
  RELAY_INVENTORY_BASELINE_ID: "synthetic-test-fresh-namespace-v1",
  RELAY_DELETION_TOKEN: "fake-test-relay-deletion-token",
  RELAY_INTERNAL_KEY: "fake-test-internal-key-that-is-at-least-32-bytes",
  RELAY_FINGERPRINT_KEYS: '{"1":"BAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQ"}',
  RELAY_FINGERPRINT_KEY_VERSION: "1",
  RELAY_ABUSE_KEY: "fake-test-abuse-key-that-is-at-least-32-bytes",
  HERMES_PRIVATE_MEDIA_ENABLED: "true",
  HERMES_MEDIA_SELF_SERVE_ADMISSION: "false",
  HERMES_MEDIA_QUALIFICATION_ID: "synthetic-workerd-r2-v1",
  HERMES_MEDIA_PUBLIC_ORIGIN: "https://relay.test",
} as const;

for (const [name, value] of Object.entries(fakeSecrets)) {
  process.env[name] = value;
}

export default defineConfig({
  cacheDir: process.env.UNBOUND_RELAY_VITE_CACHE,
  test: {
    projects: [
      {
        plugins: [
          cloudflareTest({
            wrangler: { configPath: "./test/wrangler.test.jsonc" },
            miniflare: { bindings: { ...fakeSecrets } },
          }),
        ],
        test: {
          name: "relay",
          provide: {
            mailboxSqliteEndpoint: process.env.UNBOUND_MAILBOX_SQLITE_ENDPOINT,
          },
          exclude: [
            "test/retention-source-coverage.test.ts",
            ...configDefaults.exclude,
            "test/relay-app-contract.test.ts",

            "test/hermes-operations-legacy-port.test.ts",
            "test/hermes-operations-ram-admission.test.ts",






            "test/run-tests-node-runtime.test.ts",
            "test/stock-server-ownership.test.ts",
            "test/stock-release-tag.test.ts",









          ],
        },
      },
      {
        plugins: [
          cloudflareTest({
            wrangler: { configPath: "./test/wrangler.test.jsonc" },
            miniflare: {
              bindings: {
                ...fakeSecrets,
                // Isolated synthetic keys exercise the optional public mint
                // route without changing the disabled-preview tests.
                RELAY_PREVIEW_KEYS: JSON.stringify({
                  active: "k1",
                  keys: { k1: "eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHg=" },
                }),
              },
            },
          }),
        ],
        test: {
          name: "app-contract",
          include: ["test/relay-app-contract.test.ts"],
        },
      },
    ],
  },
});
