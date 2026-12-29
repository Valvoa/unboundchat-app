// SPDX-License-Identifier: MIT
import { expect, test } from "bun:test";
import { harness } from "./helpers";
import { LoopbackDevTransport } from "../../src/core/dev-transport";
import { devToken } from "../../src/shared/security";
import type { OutboundDelivery } from "../../src/core/app-transport";
test("transport gets classification, safe previews, cron and button display processing", async () => {
  const deliveries: OutboundDelivery[] = [];
  const h = await harness("content", {
    transport: store => {
      const dev = new LoopbackDevTransport(devToken(store.dataDir));
      return {
        attach: port => dev.attach(port), fetch: request => dev.fetch(request), publish: delivery => {
          deliveries.push(delivery);
        }, transient: () => {
        }, close: () => dev.close()
      };
    }
  });
  try {
    await h.register();
    const root = await h.root(), hermes = await h.connect();
    await hermes.action({ op: "send", chat_id: root.channelId, content: "Cronjob Response: Weather\n(job_id: job-42)\n-------------\n\nSunny **today**.\n\n```buttons\n[[{\"text\":\"Details\",\"send\":\"show details\"}]]\n```" });
    expect(deliveries.at(-1)).toMatchObject({
      notify_class: "final", preview: "Sunny today.", displayText: "Sunny **today**.", cron: { jobId: "job-42" }
    });
    await hermes.action({ op: "send", chat_id: root.channelId, content: "🔎 Searching the web" });
    expect(deliveries.at(-1)!.notify_class).toBe("silent");
    await hermes.action({ op: "send", chat_id: root.channelId, content: "😀".repeat(100) });
    expect(deliveries.at(-1)!.preview!.length).toBe(160);
    expect(deliveries.at(-1)!.preview!.endsWith("😀")).toBe(true);
    await hermes.action({
      op: "prompt", chat_id: root.channelId, prompt_id: "abcdef.12345678", prompt_kind: "approval", content: "Approve?", options: [{ id: "once", label: "Allow Once", style: "primary" }, { id: "deny", label: "Deny", style: "danger" }], reply_to: null, metadata: {}
    });
    expect(deliveries.at(-1)).toMatchObject({ notify_class: "needs_input", preview: "Approve?" });
    // Wrapper job IDs are display evidence, never route authority.
    const list = await (await h.request("/conversations?after=0")).json() as any;
    expect(list.conversations).toHaveLength(1);
  }
  finally {
    await h.cleanup();
  }
});
