// SPDX-License-Identifier: MIT
import { CliError } from "../cli/args";
import { createServer, createConnection, type Socket } from "node:net";
import { chmod, lstat, unlink } from "node:fs/promises";
import { join } from "node:path";
import { setTimeout as delay } from "node:timers/promises";
import { C, parseCanonical, utf8 } from "./crypto";
import { bytes, exact, type Envelope } from "./wire";
import { PairingSessions } from "./pairing";
/** Separate private console socket: pairing secrets never enter HTTP status or hosted transport. */
export async function startPairingControl(options: {
  dataDir: string;
  sessions: PairingSessions | (() => PairingSessions);
  /** Hosted bootstrap can provision only an offer requested by a current admin. */
  allowStart?: boolean;
  offered?: (qr: import("./wire").QR, sessions: PairingSessions) => void;
  url: string;
  emit: (pairId: string, envelope: Envelope) => Promise<void>;
  onError: (code: string) => void;
}): Promise<() => Promise<void>> {
  const directory = await lstat(options.dataDir);
  if (!directory.isDirectory() || directory.isSymbolicLink() || directory.mode & 0o077 || directory.uid !== process.getuid?.())
    throw Error("unsafe_data_directory");
  const path = join(options.dataDir, "pairing.sock"), sockets = new Set<Socket>(), active = new Map<string, PairingSessions>();
  const server = createServer(socket => {
    sockets.add(socket);
    socket.on("close", () => sockets.delete(socket));
    socket.on("error", () => { options.onError("pair_control_failed"); socket.destroy(); });
    socket.setTimeout(2000, () => socket.destroy());
    let data = "", handled = false;
    socket.on("data", chunk => {
      data += chunk.toString("utf8");
      if (Buffer.byteLength(data) > 16384) {
        socket.destroy();
        return;
      }
      if (handled || !data.endsWith("\n"))
        return;
      handled = true;
      void (async () => {
        try {
          const request = parseCanonical(utf8(data.slice(0, -1)), 16384);
          let result: unknown;
          if (request.operation === "start") {
            exact(request, ["operation"]);
            if (options.allowStart === false) throw Error("hosted_console_pair_unsupported");
            const sessions = typeof options.sessions === "function" ? options.sessions() : options.sessions;
            const qr = sessions.offer(options.url, true);
            options.offered?.(qr, sessions);
            active.set(qr.pair_id, sessions);
            result = qr;
          }
          else {
            if (request.operation === "confirm")
              exact(request, ["operation", "pair_id", "confirmed"]);
            else
              exact(request, ["operation", "pair_id"]);
            bytes(request.pair_id, 16);
            // An admin-created QR uses the same local SAS approval as a console QR.
            const sessions = active.get(request.pair_id) ?? (typeof options.sessions === "function" ? options.sessions() : options.sessions);
            if (!sessions.store.get(sessions.binding, "pair", request.pair_id))
              throw Error("pair_used");
            active.set(request.pair_id, sessions);
            if (request.operation === "status")
              result = sessions.status(request.pair_id);
            else if (request.operation === "confirm") {
              if (typeof request.confirmed !== "boolean")
                throw Error("invalid_shape");
              const response = sessions.confirmConsole(request.pair_id, request.confirmed);
              if (response)
                await options.emit(request.pair_id, response);
              result = { ok: true };
            }
            else if (request.operation === "cancel") {
              sessions.cancel(request.pair_id);
              result = { ok: true };
            }
            else
              throw Error("invalid_shape");
          }
          socket.end(Buffer.concat([C({ ok: true, result }), Buffer.from("\n")]));
        }
        catch (error) {
          const code = error instanceof Error && error.message === "hosted_console_pair_unsupported" ? "hosted_console_pair_unsupported" : "pair_control_failed";
          options.onError(code);
          socket.end(C({ ok: false, code }));
        }
      })();
    });
  });
  await new Promise<void>((resolve, reject) => { server.once("error", reject); server.listen(path, () => { server.off("error", reject); resolve(); }); });
  await chmod(path, 0o600);
  const expiry = setInterval(() => {
    try {
      for (const sessions of new Set(active.values())) sessions.expire();
    }
    catch (error) {
      options.onError("pair_expiry_failed");
    }
  }, 10000);
  expiry.unref();
  return async () => {
    clearInterval(expiry);
    for (const [id, sessions] of active) {
      const s = sessions.store.get<any>(sessions.binding, "pair", id);
      if (s && s.secret !== null)
        sessions.cancel(id);
    }
    for (const socket of sockets)
      socket.destroy();
    await new Promise<void>((resolve, reject) => server.close(error => error ? reject(error) : resolve()));
    try {
      await unlink(path);
    }
    catch (error) {
      if ((error as NodeJS.ErrnoException).code !== "ENOENT")
        throw error;
    }
  };
}
async function request(dataDir: string, body: unknown): Promise<any> {
  const path = join(dataDir, "pairing.sock"), info = await lstat(path);
  if (!info.isSocket() || info.mode & 0o077 || info.uid !== process.getuid?.())
    throw Error("unsafe_control_socket");
  return new Promise((resolve, reject) => {
    const socket = createConnection(path);
    let response = "", done = false;
    const fail = (error: Error) => {
      if (!done) {
        done = true;
        socket.destroy();
        reject(error);
      }
    };
    socket.setTimeout(2000, () => fail(Error("pair_control_timeout_unknown")));
    socket.on("error", () => fail(Error("pair_service_unavailable")));
    socket.on("connect", () => socket.write(Buffer.concat([C(body), Buffer.from("\n")])));
    socket.on("data", data => {
      response += data.toString("utf8");
      if (Buffer.byteLength(response) > 16384)
        fail(Error("limit_exceeded"));
    });
    socket.on("end", () => {
      if (done)
        return;
      try {
        const reply = parseCanonical(utf8(response.trim()), 16384);
        if (reply.ok !== true) {
          if (reply.code === "hosted_console_pair_unsupported")
            throw new CliError("hosted_console_pair_unsupported: Start Add device from a current admin device.", 1, "hosted_console_pair_unsupported");
          throw Error("pair_control_failed");
        }
        done = true;
        resolve(reply.result);
      }
      catch (error) {
        fail(error instanceof Error ? error : Error("invalid_shape"));
      }
    });
  });
}
/** Drop-in CLI provider, speaking only to the same user's running connector. */
export class ControlPairingProvider {
  #id: string | undefined;
  async payload(dataDir: string): Promise<Readonly<Record<string, string | number>>> {
    const qr = await request(dataDir, { operation: "start" });
    bytes(qr.pair_id, 16);
    this.#id = qr.pair_id;
    return qr;
  }
  async finish(dataDir: string, confirm: (question: string) => Promise<boolean>, signal?: AbortSignal): Promise<void> {
    if (!this.#id)
      throw Error("pair_used");
    try {
      for (;;) {
        if (signal?.aborted)
          throw Error("pair_cancelled");
        const status = await request(dataDir, { operation: "status", pair_id: this.#id });
        if (status.state === "paired")
          return;
        if (["cancelled", "expired"].includes(status.state))
          throw Error("pair_cancelled");
        if (status.state === "comparing" && !status.consoleConfirmed) {
          if (typeof status.sas !== "string" || !/^[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}$/.test(status.sas))
            throw Error("invalid_shape");
          const confirmed = await confirm(`Compare all groups on the app: ${status.sas}. Do they match?`);
          await request(dataDir, { operation: "confirm", pair_id: this.#id, confirmed });
          if (!confirmed)
            throw Error("pair_cancelled");
        }
        await delay(200, undefined, signal ? { signal } : undefined);
      }
    }
    catch (error) {
      try {
        await request(dataDir, { operation: "cancel", pair_id: this.#id });
      }
      catch (cancelError) {
        throw new AggregateError([error, cancelError], "pair_cleanup_pending_expiry");
      }
      throw error;
    }
  }
}
