// SPDX-License-Identifier: MIT
import type { AppTransport } from "../core/app-transport";
import type { DeliveryStore } from "../core/store";
import { startPhoneMcp } from "./server";
import type { PhoneAppTransport } from "./transport";

export { startPhoneMcp } from "./server";
export { hermesPhoneConfig, printHermesPhoneConfig, writeHermesPhoneConfig } from "./config";
export type { PhoneAppPort, PhoneAppTransport, PhoneRequestEvent, PhoneAnswer, PhoneReceipt } from "./transport";

/** The core calls this once after attaching AppTransport, before accepting traffic.
 * A transport without the negotiated phone extension stays offline, with durable receipts.
 */
export function startBindingPhoneMcp(store: DeliveryStore, transport: AppTransport & Partial<PhoneAppTransport>) {
  const channel = transport.attachPhone && transport.publishPhone ? transport as AppTransport & PhoneAppTransport : undefined;
  const servers = new Map<string, ReturnType<typeof startPhoneMcp>>();
  const closing = new Set<Promise<void>>();
  function sync() {
    const bindings = store.bindings();
    for (const [id, server] of servers) if (!bindings.some(b => b.id === id)) {
      servers.delete(id);
      const task = server.stop().catch(() => store.log("phone_mcp_stop_failed"));
      closing.add(task); void task.then(() => closing.delete(task));
    }
    for (const binding of bindings) if (!servers.has(binding.id))
      servers.set(binding.id, startPhoneMcp({ store, bindingId: binding.id, ...(channel ? { transport: channel } : {}) }));
  }
  try { sync(); }
  catch (error) { for (const server of servers.values()) void server.stop(); throw error; }
  return { get servers() { return [...servers.values()]; }, get(id: string) { return servers.get(id); }, sync, async stop() { for (const server of servers.values()) await server.stop(); servers.clear(); await Promise.all(closing); } };
}
