// SPDX-License-Identifier: MIT
import { C, hex, sha } from "./crypto";
import { exact, type DeviceList } from "./wire";
import type { MailboxClient } from "./mailbox";

async function next(client: MailboxClient, within: number): Promise<any> {
  let timer: ReturnType<typeof setTimeout> | undefined;
  try {
    return await Promise.race([client.receive(), new Promise((_, reject) => {
      timer = setTimeout(() => reject(Error("mailbox_timeout_unknown")), within);
    })]);
  } finally { if (timer) clearTimeout(timer); }
}

/** Register closes old sessions on commit. A close/timeout is not a receipt:
 * reconnect and verify the exact owner-signed list before admitting app traffic.
 */
export async function hostedGenesis(connect: (ordinary?: boolean) => Promise<MailboxClient>, list: DeviceList, log: (code: string) => void, knownRegistered = false, within = 15000): Promise<MailboxClient> {
  log("boot_registration_started");
  if (!knownRegistered) {
    const registration = await connect();
    try {
      await registration.send({ type: "register", list });
      await next(registration, within);
    } catch (error) {
      // The normal committed close and an uncertain network close are both
      // reconciled below. Neither grants authority on its own.
      log("boot_registration_unknown");
    } finally { await registration.close(); }
  }
  // Only this socket carries ordinary publication on the established binding;
  // the registration socket above never offers publish refusal.
  const client = await connect(true);
  try {
    await client.send({ type: "lists", after_epoch: list.body.epoch - 1, limit: 1 });
    const frame = await next(client, within);
    exact(frame, ["type", "lists", "more"]);
    if (frame.type !== "list_batch" || frame.more !== false || !Array.isArray(frame.lists) || frame.lists.length !== 1 || C(frame).length > 40960 || hex(sha(C(frame.lists[0]))) !== hex(sha(C(list)))) throw Error("boot_registration_mismatch");
    // The reply must match the locally verified owner-signed list exactly.
    // Never derive blob authority from an unchecked relay epoch.
    client.pinEpoch?.(list.body.epoch);
    log("boot_registration_ok"); return client;
  } catch (error) {
    log("boot_registration_failed"); await client.close(); throw error;
  }
}
