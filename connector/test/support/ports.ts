// SPDX-License-Identifier: MIT
import { randomInt } from "node:crypto";
import { existsSync, readdirSync, readFileSync, readlinkSync } from "node:fs";
import { createServer } from "node:net";
import { networkInterfaces } from "node:os";

// CLI configuration rejects port zero. Only use this for preconfigured ports.
const pickedPorts = new Set<number>();

/** Up to 50 new random numbers which the system never assigns by itself. */
function* randomPorts() {
  const path = "/proc/sys/net/ipv4/ip_local_port_range";
  const [low, high] = (existsSync(path) ? readFileSync(path, "utf8") : "32768 65535").trim().split(/\s+/).map(Number);
  for (let attempt = 0; attempt < 50; attempt++) {
    const port = randomInt(10000, 32768);
    if ((port >= low! && port <= high!) || pickedPorts.has(port)) continue;
    pickedPorts.add(port);
    yield port;
  }
}

/** False when the number is in use; a wildcard host covers every address of its family. */
function canListen(options: { host: string; port: number; ipv6Only?: boolean }) {
  return new Promise<boolean>((resolve, reject) => {
    const server = createServer();
    server.once("error", (error: NodeJS.ErrnoException) => error.code === "EADDRINUSE" ? resolve(false) : reject(error));
    server.listen({ ...options, exclusive: true }, () => server.close(error => error ? reject(error) : resolve(true)));
  });
}

/**
 * Doctor fails on a listener with the same number on any address. Another
 * process that asks the system for any port can get such a number even while
 * this one is held on loopback, so the number must come from outside that range.
 */
export async function freePort(candidates: Iterable<number> = randomPorts()) {
  const ipv6 = Object.values(networkInterfaces()).some(addresses => addresses?.some(address => address.family === "IPv6"));
  for (const port of candidates)
    if (await canListen({ host: "0.0.0.0", port }) && (!ipv6 || await canListen({ host: "::", port, ipv6Only: true }))) return port;
  throw Error("test_port_unavailable");
}

// A retry must never hide an unfinished stop in this process. Compare socket
// inodes, since a different process can already own the same port number.
export function assertReleased(urls: string[]) {
  if (!existsSync("/proc/net/tcp") || !existsSync("/proc/self/fd")) {
    console.warn("Skipping listener ownership check: procfs socket tables unavailable");
    return;
  }
  const ports = new Set(urls.map(url => Number(new URL(url).port)));
  const listeners = new Set<string>();
  for (const table of ["/proc/net/tcp", "/proc/net/tcp6"]) {
    if (table.endsWith("6") && !existsSync(table)) continue;
    for (const line of readFileSync(table, "utf8").trim().split("\n").slice(1)) {
      const fields = line.trim().split(/\s+/);
      if (fields[3] === "0A" && ports.has(parseInt(fields[1]!.split(":")[1]!, 16)))
        listeners.add(`socket:[${fields[9]}]`);
    }
  }
  if (!listeners.size) return;
  for (const fd of readdirSync("/proc/self/fd")) {
    let target: string;
    try { target = readlinkSync(`/proc/self/fd/${fd}`); }
    catch (error) {
      // The directory descriptor itself can close between listing and readlink.
      if ((error as NodeJS.ErrnoException).code === "ENOENT") continue;
      throw error;
    }
    if (listeners.has(target)) throw Error("connector_listener_still_open");
  }
}

/** A published address must survive restart. Retry only a transient bind collision. */
export async function rebind<T>(start: () => T | Promise<T>): Promise<T> {
  for (let attempt = 0; ; attempt++) {
    try { return await start(); }
    catch (error) {
      if ((error as NodeJS.ErrnoException)?.code !== "EADDRINUSE" || attempt >= 4) throw error;
      await Bun.sleep(25 * (attempt + 1));
    }
  }
}
