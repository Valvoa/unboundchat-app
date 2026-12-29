// SPDX-License-Identifier: MIT
import { createConnectorCore } from "../../src/core/index";
import { LoopbackDevTransport } from "../../src/core/dev-transport";
import { devToken } from "../../src/shared/security";
const dataDir = process.env.CONNECTOR_TEST_DATA!;
const dev = new LoopbackDevTransport(devToken(dataDir));
const core = createConnectorCore({
  transport: () => ({
    attach: port => dev.attach(port), fetch: request => dev.fetch(request), publish: delivery => process.send?.({ kind: "delivery", delivery }), transient: () => {
    }, close: () => dev.close()
  }),
  ...(process.env.CONNECTOR_TEST_CRASH ? {
    afterCommit: async (direction: "app" | "hermes") => {
      if (direction !== process.env.CONNECTOR_TEST_CRASH)
        return;
      process.send?.({ kind: "committed" });
      await new Promise<void>(() => {
      });
    }
  } : {}),
});
const running = await core.startConnector({ dataDir, listen: { host: "127.0.0.1", port: 0 } }).catch(error => {
  process.send?.({ kind: "child_failed", code: /^[A-Za-z_]{1,64}$/.test(error?.code) ? error.code : "child_start_failed" });
  process.exit(1);
});
process.send?.({ kind: "ready", url: running.listenUrl });
process.on("message", async (message) => {
  if (message === "stop") {
    await running.stop();
    process.exit(0);
  }
});
