// SPDX-License-Identifier: MIT
import { env } from "cloudflare:test";
import { expect, it, vi } from "vitest";
import { createRelayWorker } from "../src/index";

it("logs only a fixed failure reason when the top-level route throws", async () => {
  const privateMessage = "private prompt and token must stay hidden";
  const log = vi.spyOn(console, "log").mockImplementation(() => {});
  try {
    const worker = createRelayWorker(async () => { throw new Error(privateMessage); });
    const response = await worker.fetch(new Request("https://relay.test/v1/relay/protocol", {
      headers: { "cf-connecting-ip": "192.0.2.42" },
    }), env);
    expect(response.status).toBe(503);
    expect(log).toHaveBeenCalledWith(JSON.stringify({
      kind: "worker_failure", reason: "unexpected_error",
    }));
    expect(JSON.stringify(log.mock.calls)).not.toContain(privateMessage);
    expect(JSON.stringify(log.mock.calls)).not.toContain("192.0.2.42");
  } finally {
    log.mockRestore();
  }
});
