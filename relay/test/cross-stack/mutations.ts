// SPDX-License-Identifier: MIT
/** Deliberately hostile wire changes. Only the dedicated harness imports this. */
export function mutate(frame: any, attack: string): any {
  const value = structuredClone(frame);
  if (value.type === "batch" && value.envelopes.length) {
    const first = value.envelopes[0];
    if (attack === "replay") value.envelopes.splice(1, 0, structuredClone(first));
    if (attack === "reorder") value.envelopes.reverse();
    if (attack === "drop") { value.envelopes = []; value.more = false; }
    if (attack === "metadata") first.header.notify_class = first.header.notify_class === "silent" ? "answer" : "silent";
    if (attack === "downgrade") first.header.mode = "legacy";
  }
  if (value.type === "list_batch" && value.lists.length) {
    const body = value.lists[0].body;
    if (attack === "key_swap") body.connector.sign_key = "01".repeat(32);
    if (attack === "rollback") body.connector.enc_key = "02".repeat(32);
    if (attack === "device_add") body.devices.push({ ...body.devices[0], id: "ff".repeat(16) });
  }
  return value;
}
