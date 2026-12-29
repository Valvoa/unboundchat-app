// SPDX-License-Identifier: MIT
import { ensure, isCount, isOptionalTimestamp, isString, isTimestamp, readRecord, rowsMatch } from './shape';

export interface FailureKey {
  source: string;
  event: string;
  error_code: string;
  rows_hour: number;
  devices_hour: number;
  rows_day: number;
  devices_day: number;
  previous_rows: number;
  first_seen: string;
  versions: string[];
  platforms: string[];
}
export interface Failures {
  top_keys: FailureKey[];
  open_incidents: FailureKey[];
  last_evaluated_at: string | null;
  unknown_deliveries: number;
}
export function readFailures(value: unknown): Failures {
  const body = readRecord(value);
  const keys = (value: unknown) => rowsMatch(value, row => (row.source === 'client' || row.source === 'proxy')
    && isString(row.event) && isString(row.error_code)
    && isCount(row.rows_hour) && isCount(row.devices_hour) && isCount(row.rows_day) && isCount(row.devices_day)
    && isCount(row.previous_rows) && isTimestamp(row.first_seen)
    && Array.isArray(row.versions) && row.versions.every(isString)
    && Array.isArray(row.platforms) && row.platforms.every(isString));
  ensure(keys(body.top_keys) && keys(body.open_incidents) && isOptionalTimestamp(body.last_evaluated_at) && isCount(body.unknown_deliveries));
  return body as unknown as Failures;
}
