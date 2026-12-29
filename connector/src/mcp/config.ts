// SPDX-License-Identifier: MIT
import { constants, closeSync, openSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { DeliveryStore } from "../core/store";
import { hash, privateFile } from "../shared/security";
import { requireValue } from "../shared/errors";
import { PhoneStore, type PhoneConfig } from "./store";

export function phoneTokenVariable(bindingId: string): string {
  return `UNBOUND_PHONE_MCP_${hash(bindingId).slice(0, 16).toUpperCase()}`;
}
/** JSON is also YAML. The printed snippet contains a secret reference, never the secret. */
export function hermesPhoneConfig(config: PhoneConfig) {
  requireValue(Number.isInteger(config.port) && config.port >= 1 && config.port <= 65535, "phone_mcp_not_started");
  return { mcp_servers: { unbound_phone: {
    url: `http://127.0.0.1:${config.port}/mcp/phone`,
    headers: { Authorization: `Bearer \${${phoneTokenVariable(config.bindingId)}}` },
    connect_timeout: 5,
    timeout: 20,
    supports_parallel_tool_calls: false,
    tools: { resources: true, prompts: false },
  } } };
}
export function printHermesPhoneConfig(dataDir: string, bindingId: string, print: (text: string) => void): void {
  const core = new DeliveryStore(dataDir);
  try { print(JSON.stringify(hermesPhoneConfig(new PhoneStore(core, bindingId).config()), null, 2)); }
  finally { core.close(); }
}
/** Writes connector-owned exports only. The CLI must not echo or log the .env contents. */
export function writeHermesPhoneConfig(dataDir: string, bindingId: string): { configPath: string; envPath: string } {
  const core = new DeliveryStore(dataDir);
  try {
    const config = new PhoneStore(core, bindingId).config();
    const snippet = JSON.stringify(hermesPhoneConfig(config), null, 2) + "\n";
    const stem = `phone-mcp-${hash(bindingId).slice(0, 16)}`;
    const configPath = join(dataDir, stem + ".json"), envPath = join(dataDir, stem + ".env");
    writePrivate(envPath, `${phoneTokenVariable(bindingId)}=${config.token}\n`);
    writePrivate(configPath, snippet);
    return { configPath, envPath };
  } finally { core.close(); }
}
function writePrivate(path: string, content: string) {
  privateFile(path);
  const fd = openSync(path, constants.O_WRONLY | constants.O_TRUNC | constants.O_NOFOLLOW);
  try { writeFileSync(fd, content); }
  finally { closeSync(fd); }
}
