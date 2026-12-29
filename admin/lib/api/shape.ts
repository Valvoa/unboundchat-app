// SPDX-License-Identifier: MIT
import { AdminApiError } from '@/lib/api/client';

// Small runtime checks shared by every reader. A reader either returns a
// value of the declared type or throws INVALID_RESPONSE: a payload with the
// wrong shape must surface as an error state, never render as zero or crash.

export type Json = Record<string, unknown>;

export function invalidResponse(): never {
  throw new AdminApiError('INVALID_RESPONSE', 200);
}

export function isRecord(value: unknown): value is Json {
  return value !== null && typeof value === 'object' && !Array.isArray(value);
}

export function isNumber(value: unknown): value is number {
  return typeof value === 'number' && Number.isFinite(value);
}

export function isCount(value: unknown): value is number {
  return isNumber(value) && Number.isInteger(value) && value >= 0;
}

export function isString(value: unknown): value is string {
  return typeof value === 'string';
}

export function isOptionalString(value: unknown): value is string | null {
  return value === null || value === undefined || typeof value === 'string';
}

export function isOptionalNumber(value: unknown): value is number | null {
  return value === null || value === undefined || isNumber(value);
}

export function isOptionalBoolean(value: unknown): value is boolean | null {
  return value === null || value === undefined || typeof value === 'boolean';
}

export function isDate(value: unknown): value is string {
  return typeof value === 'string' && /^\d{4}-\d{2}-\d{2}$/.test(value)
    && Number.isFinite(Date.parse(value))
    && new Date(value).toISOString().slice(0, 10) === value;
}

export function isTimestamp(value: unknown): value is string {
  return typeof value === 'string' && Number.isFinite(Date.parse(value));
}

export function isOptionalTimestamp(value: unknown): value is string | null {
  return value === null || value === undefined || isTimestamp(value);
}

export function rowsMatch(value: unknown, check: (row: Json) => boolean): boolean {
  return Array.isArray(value) && value.every((row) => isRecord(row) && check(row));
}

export function ensure(condition: boolean): void {
  if (!condition) invalidResponse();
}

export function readRecord(value: unknown): Json {
  if (!isRecord(value)) invalidResponse();
  return value;
}

export interface KeyCount {
  key: string;
  count: number;
}

export function isKeyCounts(value: unknown): value is KeyCount[] {
  return rowsMatch(value, (row) => isString(row.key) && isCount(row.count));
}

export interface UtcWindow {
  days: number;
  start_date: string;
  end_date_exclusive: string;
}

export function isUtcWindow(value: unknown): value is UtcWindow {
  return isRecord(value) && isCount(value.days)
    && isDate(value.start_date) && isDate(value.end_date_exclusive);
}

export interface Page<T> {
  rows: T[];
  total: number;
  limit: number;
  offset: number;
}

export function readPage<T>(value: unknown, check: (row: Json) => boolean): Page<T> {
  const body = readRecord(value);
  ensure(rowsMatch(body.rows, check) && isCount(body.total)
    && isCount(body.limit) && isCount(body.offset));
  return body as unknown as Page<T>;
}
