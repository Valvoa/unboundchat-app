// SPDX-License-Identifier: MIT
import { expect, test } from "bun:test";
import { mkdtempSync, rmSync } from "node:fs";
import { join } from "node:path";
import { createHmac } from "node:crypto";
import { createConnectorCore } from "../../src/core/index";
import type { RunningConnector } from "../../src/core/api";
test("stock hello receives the linked descriptor after authenticated enrollment", async () => {
  const dir = mkdtempSync(join(process.env.UNBOUND_CONNECTOR_TASK_ROOT ?? import.meta.dir, ".handshake-"));
  let running: RunningConnector | undefined;
  let ws: WebSocket | undefined;
  try {
    const core = createConnectorCore();
    const config = { devPlaintext: true, dataDir: dir, listen: { host: "127.0.0.1", port: 0 } };
    const binding = await core.createBinding(config, "main");
    running = await core.startConnector(config);
    const enrolled = await fetch(`${running.listenUrl}/relay/enroll`, {
      method: "POST", headers: { "content-type": "application/json" },
      body: JSON.stringify({ enrollmentToken: binding.enrollmentToken, gatewayId: binding.binding.id }),
    });
    expect(enrolled.status).toBe(200);
    const credentials = await enrolled.json() as {
      gatewayId: string;
      secret: string;
    };
    const signed = `${credentials.gatewayId}:${Math.floor(Date.now() / 1000) + 300}`;
    const token = Buffer.from(`${signed}:${createHmac("sha256", credentials.secret).update(signed).digest("hex")}`).toString("base64url");
    ws = new WebSocket(running.listenUrl.replace("http", "ws") + "/relay", {
      headers: { authorization: `Bearer ${token}` },
    });
    const frame = await new Promise<any>((resolve, reject) => {
      const timer = setTimeout(() => reject(new Error("descriptor_timeout")), 2000);
      ws!.onopen = () => ws!.send(JSON.stringify({ type: "hello", platform: "relay", botId: "default" }));
      ws!.onmessage = event => {
        clearTimeout(timer);
        resolve(JSON.parse(String(event.data)));
      };
      ws!.onerror = () => {
        clearTimeout(timer);
        reject(new Error("socket_failed"));
      };
    });
    expect(frame.type).toBe("descriptor");
    expect(frame.descriptor).toMatchObject({
      contract_version: 1, platform: "relay", label: "UnboundChat", supports_threads: true, supports_edit: true, markdown_dialect: "markdown"
    });
    expect(frame.descriptor.supported_ops).toContain("send_media");
    expect(frame.descriptor.platform_hint).toContain("UnboundChat");
  } finally {
    ws?.close();
    await running?.stop();
    rmSync(dir, { recursive: true, force: true });
  }
});
test("local descriptor stays equal to the hosted linked private-media descriptor", async () => {
  const relayPath = "../../../relay/src/protocol.ts";
  // A runtime parity check avoids loading Workerd's type graph into Bun tsc.
  const relay = await import(relayPath);
  const { descriptorFrame } = await import("../../src/shared/wire");
  expect(descriptorFrame).toEqual(relay.createDescriptorFrame("linked", true, "none"));
});
