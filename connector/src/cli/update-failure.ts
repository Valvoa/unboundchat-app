// SPDX-License-Identifier: MIT
const kinds = ["fs", "spawn", "socket", "parse", "timeout", "other"] as const;
const errnos = [
  "ENOENT", "EACCES", "EPERM", "EEXIST", "ENOTDIR", "EISDIR", "ENOSPC",
  "EIO", "EROFS", "ELOOP", "EWOULDBLOCK", "EAGAIN", "ECONNREFUSED",
  "EPIPE", "ETIMEDOUT", "other",
] as const;

export interface UpdateFailureDiagnostic {
  readonly errorKind: typeof kinds[number];
  readonly errno: typeof errnos[number];
}

const fileSyscalls = new Set([
  "access", "chmod", "chown", "close", "fchmod", "fchown", "fdatasync",
  "flock", "fstat", "fsync", "ftruncate", "link", "lstat", "mkdir", "open",
  "read", "readdir", "readlink", "realpath", "rename", "rmdir", "stat",
  "truncate", "unlink", "write",
]);
const socketSyscalls = new Set([
  "accept", "bind", "connect", "getaddrinfo", "listen", "recv", "recvfrom",
  "send", "sendto", "socket",
]);

export function errorProperty(value: unknown, key: string): unknown {
  if (value === null || typeof value !== "object" && typeof value !== "function") return undefined;
  try { return Reflect.get(value, key); } catch { return undefined; }
}

export function isErrorType(error: unknown, type: abstract new (...args: never[]) => Error): boolean {
  try { return error instanceof type; } catch { return false; }
}

export function readUpdateDiagnostic(error: unknown): UpdateFailureDiagnostic | undefined {
  const diagnostic = errorProperty(error, "diagnostic");
  const kind = errorProperty(diagnostic, "errorKind"), code = errorProperty(diagnostic, "errno");
  const errorKind = kinds.find(value => value === kind), errno = errnos.find(value => value === code);
  if (errorKind && errno) return { errorKind, errno };
}

export function classifyUpdateFailure(error: unknown, timedOut: boolean, lockStage: boolean): UpdateFailureDiagnostic {
  const code = errorProperty(error, "code");
  const errno = errnos.find(value => value === code) ?? "other";
  if (timedOut) return { errorKind: "timeout", errno };
  if (isErrorType(error, SyntaxError)) return { errorKind: "parse", errno };
  const syscall = errorProperty(error, "syscall");
  if (typeof syscall === "string") {
    if (syscall === "spawn" || syscall === "spawnSync" || syscall === "posix_spawn" || syscall.startsWith("spawn ")) {
      return { errorKind: "spawn", errno };
    }
    if (socketSyscalls.has(syscall)) return { errorKind: "socket", errno };
    if (fileSyscalls.has(syscall)) return { errorKind: "fs", errno };
  }
  return { errorKind: lockStage && errno === "EWOULDBLOCK" ? "fs" : "other", errno };
}
