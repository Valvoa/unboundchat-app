// SPDX-License-Identifier: MIT
import type { UtcWindow } from './shape';

export const ERROR_LOG_LEVEL = 'error-or-fatal';
export const APP_LOG_LEVELS = ['fatal', 'error', 'warning', 'info', 'debug', ERROR_LOG_LEVEL] as const;

export interface ErrorGroupFilter {
  event: string | null;
  error_code: string | null;
  stack_digest: string | null;
}

/** A closed group tuple, never arbitrary SQL or PostgREST filter syntax. */
export function readErrorGroupFilter(raw: string | null): { ok: true; value: ErrorGroupFilter | null } | { ok: false } {
  if (raw === null) return { ok: true, value: null };
  if (raw.length > 2048) return { ok: false };
  let value: unknown;
  try { value = JSON.parse(raw); } catch { return { ok: false }; }
  if (value === null || typeof value !== 'object' || Array.isArray(value)) return { ok: false };
  const row = value as Record<string, unknown>;
  const keys = ['event', 'error_code', 'stack_digest'];
  if (Object.keys(row).length !== keys.length || keys.some(key => !Object.hasOwn(row, key))) return { ok: false };
  if (keys.some(key => row[key] !== null && (typeof row[key] !== 'string' || (row[key] as string).length > 128 || /[\u0000-\u001f\u007f]/.test(row[key] as string)))) return { ok: false };
  return { ok: true, value: row as unknown as ErrorGroupFilter };
}

export function errorGroupParams(group: ErrorGroupFilter, window: UtcWindow): URLSearchParams {
  return new URLSearchParams({ level: ERROR_LOG_LEVEL, days: String(window.days), startDate: window.start_date, endDate: window.end_date_exclusive, group: JSON.stringify({ event: group.event, error_code: group.error_code, stack_digest: group.stack_digest }) });
}

/** Pin the aggregate's UTC dates so a click across midnight queries the same rows. */
export function readGroupWindow(params: Pick<URLSearchParams, 'get'>, days: number):
  { ok: true; value: { startIso: string; endIsoExclusive: string } | null } | { ok: false } {
  const start = params.get('startDate');
  const end = params.get('endDate');
  if (start === null && end === null) return { ok: true, value: null };
  if (start === null || end === null) return { ok: false };
  const canonical = (date: string) => /^\d{4}-\d{2}-\d{2}$/.test(date)
    && Number.isFinite(Date.parse(date)) && new Date(date).toISOString().slice(0, 10) === date;
  if (!canonical(start) || !canonical(end) || (Date.parse(end) - Date.parse(start)) !== days * 86400000) return { ok: false };
  return { ok: true, value: { startIso: `${start}T00:00:00.000Z`, endIsoExclusive: `${end}T00:00:00.000Z` } };
}
