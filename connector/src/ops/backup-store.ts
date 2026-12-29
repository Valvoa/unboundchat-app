// SPDX-License-Identifier: MIT
import { randomUUID } from "node:crypto";
import { constants } from "node:fs";
import { open, rename, rm } from "node:fs/promises";
import { join } from "node:path";
import { fileBytes, privateDirectory, requireOps, syncDirectory, type ByteStream } from "./common";

export interface BackupStore {
  /** Local stores expose their root so capture cannot recursively include itself. */
  readonly localDirectory?: string;
  /** Return only after ciphertext is fully committed. No partial object can be read. */
  put(ciphertext: ByteStream): Promise<string>;
  get(id: string): ByteStream;
}
export class LocalBackupStore implements BackupStore {
  constructor(readonly localDirectory: string, private readonly maxBytes = 8 * 1024 ** 3) {}
  async put(input: ByteStream): Promise<string> {
    const root = await privateDirectory(this.localDirectory), id = randomUUID();
    const partial = join(root, id + ".partial");
    try {
      const file = await open(partial, constants.O_WRONLY | constants.O_CREAT | constants.O_EXCL | constants.O_NOFOLLOW, 0o600);
      try {
        let total = 0;
        for await (const bytes of input) {
          total += bytes.length; requireOps(total <= this.maxBytes, "backup_store_limit");
          await file.writeFile(bytes);
        }
        await file.sync();
      } finally { await file.close(); }
      await rename(partial, join(root, id + ".ubbackup")); await syncDirectory(root); return id;
    } finally { await rm(partial, { force: true }); }
  }
  async *get(id: string): ByteStream {
    requireOps(/^[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}$/.test(id), "backup_id_invalid");
    const root = await privateDirectory(this.localDirectory);
    yield* fileBytes(join(root, id + ".ubbackup"));
  }
}
