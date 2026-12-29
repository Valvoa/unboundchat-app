// SPDX-License-Identifier: MIT
import { createHash } from "node:crypto";
import { eventPageMembers, type AppPort } from "../core/app-transport";
import { canonicalMultipartHead, type MultipartMember } from "../core/multipart";
import { CoreError, requireValue } from "../shared/errors";
import { C, hex, random } from "./crypto";
import type { E2EStore } from "./store";
import type { E2EAppTransport } from "./transport";
import type { Identity } from "./wire";
import { sealAppPacket } from "./multipart-preview";

/** Called inside the endpoint transaction after scope reconciliation. Both
 * routes replay persisted content, including a crash before transport enqueue.
 */
export function queueAppSnapshot(store: E2EStore, binding: string, self: Identity, transport: E2EAppTransport, port: AppPort): void {
  const diagnostics: string[] = [];
  let committed = false;
  try {
    store.transaction(() => queueSnapshot(store, binding, self, transport, port, code => diagnostics.push(code)));
    committed = true;
  } catch (error) {
    diagnostics.push(error instanceof CoreError ? "app_snapshot_error_type_core" : "app_snapshot_error_type_native");
    diagnostics.push("app_snapshot_failed");
    throw error;
  } finally {
    // Diagnostics must survive rollback of staging/publication. Startup callers
    // enclosing another transaction retain their existing outer reporting owner.
    for (const code of diagnostics) if (committed || code !== "app_snapshot_queued") transport.onError(code);
  }
}

function queueSnapshot(store: E2EStore, binding: string, self: Identity, transport: E2EAppTransport, port: AppPort, report: (code: string) => void): void {
  const list = store.list(binding);
  const snapshots: { device: string; fingerprint: string; stage: string; count: number }[] = [];
  for (const device of list.body.devices) {
    const mapping = store.get<any>(binding, "scope", device.id)!;
    const scope = { protocolVersion: 3 as const, ...mapping.scope, accept: mapping.accept };
    const stage = hex(random(16));
    let count = 0;
    // Preserve the old fingerprint byte-for-byte without serializing an unbounded array.
    const digest = createHash("sha256").update(`{"epoch":${list.body.epoch},"packets":[`);
    const queue = (operation: string, body: unknown, members?: (MultipartMember | null)[]) => {
      const packet = { operation, body };
      if (count) digest.update(",");
      digest.update(C(packet));
      store.put(binding, "app_snapshot_stage", `${stage}_${count++}`, members ? { ...packet, members } : packet);
    };
    queue("device_scope", { endpoint: device.id, scope: mapping.scope });
    let pages: ReturnType<AppPort["conversations"]>[];
    report("conversation_snapshot_started");
    for (let restart = 0; ; restart++) {
      pages = [];
      let after = 0, topology: number | undefined;
      try {
        for (;;) {
          const page = port.conversations(binding, scope, after, 100, topology);
          topology ??= page.topologyRevision;
          requireValue(page.topologyRevision === topology, "topology_changed", 409);
          pages.push(page);
          if (page.nextAfter === null) break;
          after = page.nextAfter;
        }
        break;
      } catch (error) {
        // This callback writes fixed operational codes to the exported log.
        report(error instanceof CoreError ? "conversation_snapshot_error_type_core" : "conversation_snapshot_error_type_native");
        if (!(error instanceof CoreError) || error.code !== "topology_changed") {
          report("conversation_snapshot_failed");
          throw error;
        }
        report("conversation_snapshot_topology_changed");
        if (restart >= 2) {
          report("conversation_snapshot_incomplete");
          // Keep the startup transaction and its diagnostics: no final list
          // escapes, so only a later full refresh may reconcile absence.
          pages = [];
          break;
        }
      }
    }
    // A failed attempt must never publish partial rows from an older revision.
    for (const page of pages) queue("conversations_result", page);
    if (pages.length > 0) report("conversation_snapshot_ok");
    let cursor = 0;
    for (;;) {
      const page = port.events(binding, scope, cursor, 100);
      let invalidHead = false;
      const members = page[eventPageMembers]?.map(member => {
        if (member === null || canonicalMultipartHead(member.head)) return member;
        invalidHead = true;
        return null;
      });
      if (invalidHead) report("hermes_multipart_invalid_descriptor");
      queue("events_result", transport.projectPage(page), members?.some(member => member !== null) ? members : undefined);
      if (page.nextCursor === cursor) break;
      cursor = page.nextCursor;
    }
    // Session renewal is transport maintenance, not new application state.
    // The original seals stay in the durable outbox until recipient ACK/expiry.
    // Commit the fingerprint with all seals so a crash cannot suppress delivery.
    const fingerprint = digest.update("]}").digest("hex");
    if (store.get<string>(binding, "app_snapshot_last", device.id) === fingerprint) {
      for (let index = 0; index < count; index++) store.remove(binding, "app_snapshot_stage", `${stage}_${index}`);
      report("app_snapshot_unchanged");
      continue;
    }
    snapshots.push({ device: device.id, fingerprint, stage, count });
  }
  store.transaction(() => {
    // Each endpoint admits its own authenticated scope before draining history.
    // No member should traverse another member's history to find that scope.
    const publish = (snapshot: typeof snapshots[number], index: number) => {
      const id = `${snapshot.stage}_${index}`;
      const packet = store.get<{ operation: string; body: unknown; members?: (MultipartMember | null)[] }>(binding, "app_snapshot_stage", id)!;
      store.remove(binding, "app_snapshot_stage", id);
      const { members, ...message } = packet;
      sealAppPacket(store, binding, self, { ...message, request_id: hex(random(16)), preview: null }, "silent", members, report);
    };
    for (const snapshot of snapshots) publish(snapshot, 0);
    transport.refreshAgentProfile();
    for (const snapshot of snapshots) {
      for (let index = 1; index < snapshot.count; index++) publish(snapshot, index);
      store.put(binding, "app_snapshot_complete", snapshot.device, { fingerprint: snapshot.fingerprint, packets: snapshot.count, epoch: list.body.epoch });
      store.put(binding, "app_snapshot_last", snapshot.device, snapshot.fingerprint);
      report("app_snapshot_queued");
    }
  });
}
