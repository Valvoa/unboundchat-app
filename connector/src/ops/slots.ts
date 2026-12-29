// SPDX-License-Identifier: MIT
import { createHash, randomUUID } from "node:crypto";
import { constants } from "node:fs";
import { lstat, mkdir, open, readFile, rm } from "node:fs/promises";
import { join } from "node:path";
import { atomicJson, fileBytes, privateDirectory, requireOps, safePath, syncDirectory } from "./common";
import type { TestedPair } from "./manifest";

export interface InstalledSlot { id: string; pair: TestedPair }
/** Slots contain local, opaque artifacts. This class never executes them. */
export class LocalSlots {
  constructor(readonly directory: string) {}
  private async root(): Promise<string> { return privateDirectory(this.directory); }
  async active(): Promise<InstalledSlot> {
    const path = join(await this.root(), "active.json"); await safePath(path);
    const slot = JSON.parse(await readFile(path, "utf8")) as InstalledSlot;
    await this.verify(slot); return slot;
  }
  private validate(slot: InstalledSlot): void {
    requireOps(/^slot-[a-f0-9-]{36}$/.test(slot?.id) && slot.pair?.id, "slot_invalid");
  }
  async path(slot: InstalledSlot): Promise<string> { this.validate(slot); return safePath(join(await this.root(), slot.id, "binary")); }
  async install(pair: TestedPair, artifact: string): Promise<InstalledSlot> {
    // No URL, download, archive extraction, script, command string or shell.
    const root = await this.root(), slot = { id: "slot-" + randomUUID(), pair };
    await mkdir(join(root, slot.id), { mode: 0o700 });
    try {
      const output = await open(join(root, slot.id, "binary"), constants.O_WRONLY | constants.O_CREAT | constants.O_EXCL | constants.O_NOFOLLOW, 0o700);
      try {
        const hash = createHash("sha256"); let size = 0;
        for await (const bytes of fileBytes(artifact)) {
          size += bytes.length; requireOps(size <= pair.artifactBytes, "artifact_invalid");
          hash.update(bytes); await output.writeFile(bytes);
        }
        requireOps(size === pair.artifactBytes && hash.digest("hex") === pair.artifactSha256, "artifact_invalid"); await output.sync();
      } finally { await output.close(); }
      await atomicJson(join(root, slot.id, "pair.json"), pair); await syncDirectory(join(root, slot.id)); return slot;
    } catch (error) { await rm(join(root, slot.id), { recursive: true, force: true }); throw error; }
  }
  async switchTo(slot: InstalledSlot): Promise<void> {
    await this.verify(slot);
    await atomicJson(join(await this.root(), "active.json"), slot);
  }
  private async verify(slot: InstalledSlot): Promise<void> {
    const path = await this.path(slot);
    requireOps((await lstat(path)).isFile() && Number.isSafeInteger(slot.pair.artifactBytes) &&
      slot.pair.artifactBytes > 0 && /^[a-f0-9]{64}$/.test(slot.pair.artifactSha256), "slot_invalid");
    const hash = createHash("sha256"); let size = 0;
    for await (const bytes of fileBytes(path)) {
      size += bytes.length; requireOps(size <= slot.pair.artifactBytes, "slot_invalid"); hash.update(bytes);
    }
    requireOps(size === slot.pair.artifactBytes && hash.digest("hex") === slot.pair.artifactSha256, "slot_invalid");
  }
}
