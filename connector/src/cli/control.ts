// SPDX-License-Identifier: MIT
import { createConnection, createServer, type Server } from "node:net";
import { chmod, lstat, unlink } from "node:fs/promises";
import { join } from "node:path";
import type { ConnectorStatus } from "../core/api";
import { CliError } from "./args";

export async function liveStatus(dataDir: string): Promise<ConnectorStatus | null> {
  return new Promise((resolve, reject) => {
    const client = createConnection(join(dataDir, "control.sock"));
    let bytes = "";
    const finish = (value: ConnectorStatus | null) => { client.destroy(); resolve(value); };
    client.setTimeout(2000, () => { client.destroy(); reject(new CliError("Status request timed out. Check the service journal.")); });
    client.on("connect", () => client.write("status\n"));
    client.on("data", chunk => {
      bytes += chunk.toString();
      if (bytes.length > 1024 * 1024) { client.destroy(); reject(new CliError("Invalid status response.")); return; }
      if (bytes.includes("\n")) {
        try {
          const result = JSON.parse(bytes.trim()) as ConnectorStatus;
          if (typeof result.version !== "string" || typeof result.uptimeMs !== "number" ||
              typeof result.listenUrl !== "string" || !Array.isArray(result.bindings) ||
              typeof result.storage?.path !== "string" || typeof result.storage.bytes !== "number") throw new Error("shape");
          finish(result);
        } catch { client.destroy(); reject(new CliError("Invalid status response.")); }
      }
    });
    client.on("error", (error: NodeJS.ErrnoException) => {
      if (["ENOENT", "ECONNREFUSED"].includes(error.code ?? "")) finish(null);
      else reject(new CliError("Cannot read live status. Check data directory ownership."));
    });
    client.on("end", () => { if (!bytes.includes("\n")) { client.destroy(); reject(new CliError("Incomplete status response.")); } });
  });
}

export async function openControl(dataDir: string, status: () => ConnectorStatus): Promise<() => Promise<void>> {
  const path = join(dataDir, "control.sock");
  if (await liveStatus(dataDir)) throw new CliError("Connector is already running for this data directory.");
  try {
    const info = await lstat(path);
    if (!info.isSocket() || info.uid !== process.getuid?.()) throw new CliError("Refusing to replace an unexpected control socket path.");
    await unlink(path);
  } catch (error) { if ((error as NodeJS.ErrnoException).code !== "ENOENT") throw error; }
  const sockets = new Set<import("node:net").Socket>();
  const server: Server = createServer(socket => {
    sockets.add(socket); socket.on("close", () => sockets.delete(socket));
    socket.on("error", () => socket.destroy());
    socket.setTimeout(2000, () => socket.destroy());
    let request = "";
    socket.on("data", data => {
      request += data.toString();
      if (request.length > 32) { socket.destroy(); return; }
      if (request.includes("\n")) {
        if (request !== "status\n") { socket.destroy(); return; }
        try { socket.end(JSON.stringify(status()) + "\n"); }
        catch { socket.destroy(); } // Caller sees an incomplete response and a nonzero exit.
      }
    });
  });
  await new Promise<void>((resolve, reject) => { server.once("error", reject); server.listen(path, () => { server.off("error", reject); resolve(); }); });
  await chmod(path, 0o600);
  return async () => {
    for (const socket of sockets) socket.destroy();
    await new Promise<void>((resolve, reject) => server.close(error => error ? reject(error) : resolve()));
  };
}

export function waitForShutdown(signal?: AbortSignal): Promise<void> {
  if (signal?.aborted) return Promise.resolve();
  return new Promise(resolve => {
    const done = () => {
      process.off("SIGINT", done); process.off("SIGTERM", done);
      signal?.removeEventListener("abort", done); resolve();
    };
    process.once("SIGINT", done); process.once("SIGTERM", done);
    signal?.addEventListener("abort", done, { once: true });
  });
}
