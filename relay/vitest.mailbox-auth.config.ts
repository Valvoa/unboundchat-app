// SPDX-License-Identifier: MIT
import { cloudflareTest } from "@cloudflare/vitest-plugin";
import { defineConfig } from "vitest/config";

const port = Number(process.env.UNBOUND_MAILBOX_AUTH_FIXTURE_PORT);
if (!Number.isInteger(port) || port < 1024 || port > 65535) throw new Error("Missing local Auth drill bridge");

export default defineConfig({
  test: {
    include: ["test/mailbox-native-auth.drill.ts"],
    testTimeout: 45_000,
  },
  plugins: [cloudflareTest({
    wrangler: { configPath: "./test/wrangler.test.jsonc" },
    miniflare: {
      serviceBindings: {
        MAILBOX_AUTH_DRILL_BRIDGE: async request => fetch(
          new URL(new URL(request.url).pathname, `http://127.0.0.1:${port}`),
          {
            method: request.method,
            headers: new Headers([...request.headers]),
            body: request.method === "GET" ? undefined : await request.text(),
            redirect: "error",
          },
        ),
      },
    },
  })],
});
