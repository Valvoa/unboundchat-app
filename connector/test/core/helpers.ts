// SPDX-License-Identifier: MIT
import { assertReleased } from "../support/ports";
import { Database } from "bun:sqlite";
import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import { createHmac } from "node:crypto";
import { join } from "node:path";
import { createConnectorCore, type CoreOptions } from "../../src/core/index";
import type { ConnectorConfig, RunningConnector } from "../../src/core/api";
import type { ConversationDescriptor } from "../../../relay/src/conversation-protocol";
export const capabilities = ["typed_text_actions", "typed_text_events", "history_gaps", "conversation_threads", "reply_references", "interactive_prompts", "live_stop", "private_media", "reaction_snapshots", "rich_text_events", "transient_status"];
export class Hermes {
  readonly ws: WebSocket;
  private frames: any[] = [];
  private waiting: {
    resolve: (frame: any) => void;
    reject: (error: Error) => void;
    timer: ReturnType<typeof setTimeout>;
  }[] = [];
  constructor(url: string, gatewayId: string, secret: string) {
    const signed = `${gatewayId}:${Math.floor(Date.now() / 1000) + 300}`;
    const token = Buffer.from(`${signed}:${createHmac("sha256", secret).update(signed).digest("hex")}`).toString("base64url");
    this.ws = new WebSocket(url.replace("http", "ws") + "/relay", { headers: { authorization: `Bearer ${token}` } });
    this.ws.onopen = () => this.send({ type: "hello", platform: "relay", botId: "default" });
    this.ws.onmessage = event => {
      for (const line of String(event.data).trim().split("\n")) {
        const frame: unknown = JSON.parse(line), waiter = this.waiting.shift();
        if (waiter) {
          clearTimeout(waiter.timer);
          waiter.resolve(frame);
        }
        else
          this.frames.push(frame);
      }
    };
  }
  send(frame: unknown): void {
    this.ws.send(JSON.stringify(frame) + "\n");
  }
  next(): Promise<any> {
    if (this.frames.length)
      return Promise.resolve(this.frames.shift());
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        this.waiting = this.waiting.filter(w => w.timer !== timer);
        reject(new Error("frame_timeout"));
      }, 2000);
      this.waiting.push({ resolve, reject, timer });
    });
  }
  async action(action: unknown, requestId = crypto.randomUUID()): Promise<any> {
    this.send({ type: "outbound", requestId, action });
    return (await this.next()).result;
  }
}
function phoneUrls(running: RunningConnector) {
  return running.status().bindings.flatMap(binding => binding.mcpUrl ? [binding.mcpUrl] : []);
}

export async function stopAndCheckPhones(running: RunningConnector, urls = phoneUrls(running)) {
  await running.stop();
  assertReleased(urls);
}

// These fixtures never publish the phone endpoint. Let the OS assign a new
// port after shutdown. The MCP lifecycle test covers stable endpoint recovery.
export function resetPhonePort(dir: string) {
  const db = new Database(join(dir, "delivery.sqlite"));
  try { db.exec("UPDATE phone_mcp_config SET port=0"); }
  finally { db.close(); }
}

export async function harness(name: string, options: CoreOptions = {}, configOverrides: Pick<ConnectorConfig, "devPlaintext" | "hermes"> = {}) {
  const dir = mkdtempSync(join(process.env.UNBOUND_CONNECTOR_TASK_ROOT ?? import.meta.dir, `.data-${name}-`));
  let started: RunningConnector | undefined;
  try {
    const config = { devPlaintext: true, dataDir: dir, listen: { host: "127.0.0.1", port: 0 }, ...configOverrides };
    const core = createConnectorCore(options);
    const created = await core.createBinding(config, "main");
    let running: RunningConnector = started = await core.startConnector(config);
    // A caller may stop the connector and edit its saved ports before restart.
    let phones = phoneUrls(running);
    const credentials = await (await fetch(running.listenUrl + "/relay/enroll", { method: "POST", body: JSON.stringify({ enrollmentToken: created.enrollmentToken, gatewayId: created.binding.id }) })).json() as {
      gatewayId: string;
      secret: string;
    };
    const token = readFileSync(join(dir, "dev-transport.token"), "utf8");
    const deviceId = crypto.randomUUID();
    let generation = "", revision = 0;
    const prefix = `/v1/relay/gateways/${credentials.gatewayId}`;
    const query = () => `protocolVersion=3&accept=${capabilities.join(",")}&deviceId=${deviceId}&deviceGeneration=${generation}&capabilityRevision=${revision}`;
    async function request(path: string, method = "GET", body?: unknown, scoped = true): Promise<Response> {
      return fetch(running.listenUrl + prefix + path + (path.includes("?") ? "&" : "?") + (scoped ? query() : `protocolVersion=3&accept=${capabilities.join(",")}`), {
        method, headers: { authorization: `Bearer ${token}`, "content-type": "application/json" }, ...(body === undefined ? {} : { body: JSON.stringify(body) }),
      });
    }
    async function register() {
      const result = await (await request("/devices", "POST", { deviceId }, false)).json() as any;
      generation = result.deviceGeneration;
      const profile = await (await request(`/devices/${deviceId}/capability-profile`, "PUT", { deviceGeneration: generation, expectedRevision: 0, capabilities }, false)).json() as any;
      revision = profile.capabilityRevision;
    }
    return {
      dir, config, core, created, credentials, token, deviceId, request, register, query,
      get running() {
        return running;
      },
      async connect() {
        const client = new Hermes(running.listenUrl, credentials.gatewayId, credentials.secret);
        await client.next();
        return client;
      },
      async root(): Promise<ConversationDescriptor> {
        return (await (await request("/conversations?after=0")).json() as any).conversations[0];
      },
      async restart() {
        await stopAndCheckPhones(running, phones);
        resetPhonePort(dir);
        running = started = await core.startConnector(config);
        phones = phoneUrls(running);
      },
      async cleanup() {
        await running.stop();
        rmSync(dir, { recursive: true, force: true });
      },
    };
  } catch (error) {
    await started?.stop();
    rmSync(dir, { recursive: true, force: true });
    throw error;
  }
}
