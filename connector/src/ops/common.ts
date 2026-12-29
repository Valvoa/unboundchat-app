// SPDX-License-Identifier: MIT
import { randomUUID } from "node:crypto";
import { constants } from "node:fs";
import { lstat, mkdir, open, readdir, realpath, rename, rm } from "node:fs/promises";
import { dirname, isAbsolute, join, parse, relative, resolve } from "node:path";

export type ByteStream = AsyncIterable<Uint8Array>;
export type OpsEvent = "heartbeat.ok" | "heartbeat.failed" | "backup.ok" | "backup.failed" | "backup.blocked" | "restore.ok" | "restore.failed" |
  "update.commit_resume" | "update.rollback_resume" | "update.ok" | "update.blocked" | "update.rolled_back" | "update.recovery_required";
/** Codes only. Never pass errors, paths, filenames, profile names or content. */
export type OpsLog = (event: OpsEvent) => void;
export class OpsError extends Error {
  constructor(readonly code: string) { super(code); }
}
export function requireOps(value: unknown, code: string): asserts value {
  if (!value) throw new OpsError(code);
}
export function token(value: unknown): value is string {
  return typeof value === "string" && /^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$/.test(value) && !/(?:^|[._-])latest(?:$|[._-])/i.test(value);
}
export function childPath(root: string, path: string): string {
  requireOps(typeof path === "string" && path.length <= 4096 && !path.includes("\\") && !path.includes("\0") &&
    !isAbsolute(path) && path.split("/").every(p => p !== "" && p !== "." && p !== ".."), "unsafe_path");
  const target = resolve(root, path);
  requireOps(relative(resolve(root), target).split(/[\\/]/)[0] !== "..", "unsafe_path");
  return target;
}
/** Refuse symlinks in every existing component, including parents of a root. */
export async function safePath(path: string): Promise<string> {
  const absolute = resolve(path);
  let current = parse(absolute).root;
  for (const part of relative(current, absolute).split(/[\\/]/).filter(Boolean)) {
    current = join(current, part);
    requireOps(!(await lstat(current)).isSymbolicLink(), "unsafe_path");
  }
  return realpath(absolute);
}
export async function privateDirectory(path: string): Promise<string> {
  await safePath(dirname(resolve(path)));
  await mkdir(path, { recursive: true, mode: 0o700 });
  const target = await safePath(path);
  const info = await lstat(target);
  requireOps(info.isDirectory() && (info.mode & 0o077) === 0, "unsafe_directory");
  return target;
}
export async function atomicJson(path: string, value: unknown): Promise<void> {
  await safePath(dirname(path));
  const temp = path + "." + randomUUID() + ".partial";
  try {
    const file = await open(temp, constants.O_WRONLY | constants.O_CREAT | constants.O_EXCL | constants.O_NOFOLLOW, 0o600);
    try { await file.writeFile(JSON.stringify(value)); await file.sync(); } finally { await file.close(); }
    await rename(temp, path);
    await syncDirectory(dirname(path));
  } finally { await rm(temp, { force: true }); }
}
export async function syncDirectory(path: string): Promise<void> {
  const file = await open(path, constants.O_RDONLY);
  try { await file.sync(); } finally { await file.close(); }
}
export async function syncTree(path: string): Promise<void> {
  const info = await lstat(path); requireOps(!info.isSymbolicLink(), "unsafe_path");
  if (info.isDirectory()) {
    for (const entry of await readdir(path)) await syncTree(join(path, entry));
  } else requireOps(info.isFile() && info.nlink === 1, "unsafe_file");
  await syncDirectory(path);
}
export async function* fileBytes(path: string): ByteStream {
  await safePath(path);
  const file = await open(path, constants.O_RDONLY | constants.O_NOFOLLOW);
  try {
    const info = await file.stat();
    requireOps(info.isFile() && info.nlink === 1, "unsafe_file");
    const buffer = Buffer.alloc(64 * 1024);
    for (;;) {
      const { bytesRead } = await file.read(buffer, 0, buffer.length, null);
      if (!bytesRead) break;
      yield Buffer.from(buffer.subarray(0, bytesRead));
    }
  } finally { await file.close(); }
}
export async function* lines(input: ByteStream, maxLine = 128 * 1024): AsyncIterable<string> {
  let rest = Buffer.alloc(0);
  for await (const bytes of input) {
    // Process oversized upstream chunks without ever holding the whole stream.
    for (let offset = 0; offset < bytes.length; offset += 65536) {
      rest = Buffer.concat([rest, bytes.subarray(offset, offset + 65536)]);
      let end: number;
      while ((end = rest.indexOf(10)) !== -1) {
        requireOps(end <= maxLine, "archive_limit");
        yield rest.subarray(0, end).toString("utf8"); rest = rest.subarray(end + 1);
      }
      requireOps(rest.length <= maxLine, "archive_limit");
    }
  }
  requireOps(rest.length === 0, "archive_truncated");
}
export function line(value: unknown): Buffer { return Buffer.from(JSON.stringify(value) + "\n"); }
