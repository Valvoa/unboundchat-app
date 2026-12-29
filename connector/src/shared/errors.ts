// SPDX-License-Identifier: MIT
export class CoreError extends Error {
  constructor(readonly code: string, readonly status = 422) {
    super(code);
  }
}
export function requireValue(condition: unknown, code: string, status = 422): asserts condition {
  if (!condition)
    throw new CoreError(code, status);
}
export function record(value: unknown): value is Record<string, unknown> {
  return value !== null && typeof value === "object" && !Array.isArray(value);
}
