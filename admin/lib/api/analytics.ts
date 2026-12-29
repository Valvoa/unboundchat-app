// SPDX-License-Identifier: MIT
import { invalidResponse, isCount, isDate, isRecord, rowsMatch } from '@/lib/api/shape';

// Readers for the admin_get_analytics kinds that still back the Overview,
// Activity and Features pages. The costs kind is read by readCostAnalytics in
// lib/api/admin-data.ts.

export interface DauEntry {
  date: string;
  dau: number;
  sessions: number;
  messages: number;
  avg_duration_min: number;
}

// Validate the SQL contract before replying: an unreadable aggregate is not zero.
export function readDauAnalytics(value: unknown): DauEntry[] {
  if (!rowsMatch(value, row => isDate(row.date) && isCount(row.dau)
    && isCount(row.sessions) && isCount(row.messages) && isCount(row.avg_duration_min))) {
    invalidResponse();
  }
  return value as DauEntry[];
}

export interface FeatureStat {
  feature: string;
  unique_users: number;
  total_usage: number;
}

export function readFeatureAnalytics(value: unknown): FeatureStat[] {
  if (!rowsMatch(value, row => typeof row.feature === 'string'
    && isCount(row.unique_users) && isCount(row.total_usage))) {
    invalidResponse();
  }
  return value as FeatureStat[];
}

export interface DeviceStats {
  dau_today: number;
  active_devices_7d: number;
  active_devices_30d: number;
  total_devices: number;
  new_installs_today: number;
  new_installs_week: number;
}

export function readDeviceAnalytics(value: unknown): DeviceStats {
  const fields = [
    'dau_today', 'active_devices_7d', 'active_devices_30d',
    'total_devices', 'new_installs_today', 'new_installs_week',
  ];
  if (!isRecord(value) || !fields.every(field => isCount(value[field]))) {
    invalidResponse();
  }
  return value as unknown as DeviceStats;
}

export interface AggregateStats {
  total_users: number;
  users_with_data: number;
  active_users_7d: number;
  active_users_30d: number;
  total_conversations: number;
  total_messages: number;
  total_attachments: number;
  total_storage_bytes: number;
  total_storage_mb: number;
}

// The Overview's registered-user totals (admin_get_aggregate_stats row).
export function readAggregateStats(value: unknown): AggregateStats {
  const counts = [
    'total_users', 'users_with_data', 'active_users_7d', 'active_users_30d',
    'total_conversations', 'total_messages', 'total_attachments', 'total_storage_bytes',
  ];
  if (!isRecord(value) || !counts.every((field) => isCount(value[field]))
    || typeof value.total_storage_mb !== 'number' || !Number.isFinite(value.total_storage_mb)) {
    invalidResponse();
  }
  return value as unknown as AggregateStats;
}
