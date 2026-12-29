// SPDX-License-Identifier: MIT
import { createServer } from 'node:http';
import { resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { describe, expect, it } from 'vitest';
import { withMailboxSqliteFixture } from '../tool/run-tests';

describe("canonical test routing", () => {
  it("starts the SQLite fixture while the old control port is occupied", async () => {
    const occupied = createServer((_request, response) => response.end("owned-by-test"));
    // Another concurrent regression run may already own the old port.
    const ownsOldPort = await new Promise<boolean>((done, reject) => {
      occupied.once("error", (error: NodeJS.ErrnoException) => {
        if (error.code === "EADDRINUSE") done(false);
        else reject(error);
      });
      occupied.listen(18746, "127.0.0.1", () => done(true));
    });
    try {
      const root = resolve(fileURLToPath(import.meta.url), "../..");
      let bridge = "";
      await withMailboxSqliteFixture(root, process.env, async environment => {
        bridge = environment.UNBOUND_MAILBOX_SQLITE_ENDPOINT!;
        expect(new URL(bridge).port).not.toBe("18746");
        expect(await (await fetch(bridge + "/health")).json()).toEqual({ fixture: "mailbox-hardening-v1" });
        if (ownsOldPort) expect(await (await fetch("http://127.0.0.1:18746")).text()).toBe("owned-by-test");
      });
      await expect(fetch(bridge)).rejects.toThrow();
      if (ownsOldPort) {
        expect(occupied.listening).toBe(true);
        expect(await (await fetch("http://127.0.0.1:18746")).text()).toBe("owned-by-test");
      }
    } finally {
      if (ownsOldPort) await new Promise<void>((done, reject) => occupied.close(error => error ? reject(error) : done()));
    }
  }, 30_000);
});
