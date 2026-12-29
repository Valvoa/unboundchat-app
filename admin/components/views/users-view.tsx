// SPDX-License-Identifier: MIT
'use client';

import DataTable, { type Column } from '@/components/data-table';
import { InlineBar } from '@/components/viz/marks';
import { BucketBadge, Monogram } from '@/components/views/subscriptions-view';
import type { DeviceUser, Recency, UserListRow } from '@/lib/api/admin-data';
import { formatBytes, formatDateTime, formatNumber, formatUtcDate, msSince, timeAgo } from '@/lib/utils/format';

const DAY = 86_400_000;

export const RECENCY_LABELS: Record<Recency, string> = {
  today: 'Today',
  week: 'This week',
  month: 'This month',
  dormant: 'Dormant',
  never: 'Never used',
};

const RECENCY_DOT: Record<Recency, string> = {
  today: 'bg-ok',
  week: 'bg-signal',
  month: 'bg-warn',
  dormant: 'bg-ink-3/50',
  never: 'border border-ink-3 bg-transparent',
};

// Recency as a word plus a dot (never color alone), with the exact time.
export function RecencyPill({ recency, at }: { recency: Recency; at: string | null }) {
  return (
    <span className="inline-flex flex-col leading-tight" title={at ? formatDateTime(at) : 'No recorded use'}>
      <span className="inline-flex items-center gap-1.5 whitespace-nowrap text-xs font-medium text-ink">
        <span className={`h-2 w-2 rounded-full ${RECENCY_DOT[recency]}`} aria-hidden="true" />
        {RECENCY_LABELS[recency]}
      </span>
      <span className="num whitespace-nowrap text-[11px] text-ink-3">{at ? timeAgo(at) : '—'}</span>
    </span>
  );
}

// Sessions and minutes for one window, with a bar on the page's own scale.
function Usage({ sessions, minutes, max }: { sessions: number; minutes: number; max: number }) {
  if (sessions === 0 && minutes === 0) return <span className="text-ink-3">—</span>;
  return (
    <span className="flex min-w-28 flex-col gap-1">
      <span className="num whitespace-nowrap text-xs">
        <span className="font-semibold text-ink">{formatNumber(sessions)}</span> sess ·{' '}
        <span className="font-semibold text-ink">{formatNumber(minutes)}</span> min
      </span>
      <InlineBar value={minutes} max={max} />
    </span>
  );
}

// Freshness of a timestamp: a dot that cools from green to grey with age.
function Freshness({ at }: { at: string | null }) {
  const age = msSince(at);
  const tone = age < 7 * DAY ? 'bg-ok' : age < 30 * DAY ? 'bg-warn' : 'bg-line-strong';
  const word = age < 7 * DAY ? 'this week' : age < 30 * DAY ? 'this month' : at ? 'dormant' : 'never';
  return (
    <span className="inline-flex items-center gap-2 whitespace-nowrap" title={formatDateTime(at)}>
      <span className={`h-2 w-2 rounded-full ${tone}`} aria-hidden="true" />
      <span className="text-ink-2">{timeAgo(at)}</span>
      <span className="sr-only">({word})</span>
    </span>
  );
}

function registeredColumns(max7: number, max30: number): Column<UserListRow>[] {
  return [
    {
      key: 'email',
      header: 'Account',
      render: (row) => (
        <span className="inline-flex items-center gap-3">
          <Monogram email={row.email} id={row.user_id} bucket={row.bucket} />
          <span className="font-medium text-ink">{row.email ?? row.user_id}</span>
        </span>
      ),
    },
    { key: 'bucket', header: 'Entitlement', render: (row) => <BucketBadge bucket={row.bucket} /> },
    { key: 'last_used_at', header: 'Last used', render: (row) => <RecencyPill recency={row.recency} at={row.last_used_at} /> },
    { key: 'usage_7d', header: 'Last 7 days', render: (row) => <Usage sessions={row.sessions_7d} minutes={row.minutes_7d} max={max7} /> },
    { key: 'usage_30d', header: 'Last 30 days', render: (row) => <Usage sessions={row.sessions_30d} minutes={row.minutes_30d} max={max30} /> },
    {
      key: 'linked_devices',
      header: 'Devices',
      render: (row) => (
        <span className="inline-flex items-center gap-1" title={`${row.linked_devices} signed-in devices; sync reports ${row.device_count}`}>
          {Array.from({ length: Math.min(row.linked_devices, 5) }).map((_, i) => (
            <span key={i} className="h-3 w-2 rounded-[2px] border border-ink-3/60" aria-hidden="true" />
          ))}
          <span className="num ml-1 text-xs">{row.linked_devices}</span>
        </span>
      ),
    },
    {
      key: 'last_sync_at',
      header: 'Sync · sign-in',
      render: (row) => (
        <span className="flex flex-col gap-0.5 text-xs">
          <Freshness at={row.last_sync_at} />
          <span className="whitespace-nowrap text-ink-3">{row.last_sign_in_at ? `signed in ${timeAgo(row.last_sign_in_at)}` : 'never signed in'}</span>
        </span>
      ),
    },
    {
      key: 'message_count',
      header: 'Library',
      render: (row) => (
        <span className="flex flex-col text-xs">
          <span className="num whitespace-nowrap"><span className="font-semibold text-ink">{formatNumber(row.message_count)}</span> msgs · {formatNumber(row.conversation_count)} convs</span>
          <span className="whitespace-nowrap text-ink-3">{formatBytes(row.storage_bytes)}</span>
        </span>
      ),
    },
    { key: 'account_created_at', header: 'Joined', render: (row) => <span className="whitespace-nowrap text-ink-3">{timeAgo(row.account_created_at)}</span> },
  ];
}

// One server page of accounts; sorting happens on the server, so the table
// does not re-sort a single page.
export function RegisteredUsersTable({ rows }: { rows: UserListRow[] }) {
  const max7 = rows.reduce((max, row) => Math.max(max, row.minutes_7d), 0);
  const max30 = rows.reduce((max, row) => Math.max(max, row.minutes_30d), 0);
  return (
    <DataTable
      data={rows}
      columns={registeredColumns(max7, max30)}
      paginate={false}
      sortable={false}
      rowHref={(row) => `/dashboard/users/${row.user_id}`}
      getRowKey={(row) => row.user_id}
      caption="Registered accounts"
      emptyText="No accounts match these filters"
    />
  );
}

const PLATFORM_TOKEN: Record<string, string> = { android: 's3', windows: 's1', ios: 's5', macos: 's4', linux: 's2' };

const deviceColumns: Column<DeviceUser>[] = [
  {
    key: 'device_id',
    header: 'Device ID',
    render: (row) => (
      <span className="inline-flex items-center gap-2">
        <span className="font-mono text-xs text-ink">{row.device_id}</span>
        {row.signed_in ? <span className="whitespace-nowrap rounded border border-signal/30 bg-signal/10 px-1 text-[10px] text-signal-ink">signed in</span> : null}
      </span>
    ),
  },
  {
    key: 'platform',
    header: 'Platform',
    render: (row) => (
      <span className="inline-flex items-center gap-1.5 font-mono text-xs text-ink">
        <span className="h-2 w-2 rounded-sm" style={{ background: `rgb(var(--${PLATFORM_TOKEN[row.platform] ?? 'ink-3'}))` }} aria-hidden="true" />
        {row.platform}
      </span>
    ),
  },
  { key: 'last_active', header: 'Last used', render: (row) => <Freshness at={row.last_active} />, sortValue: (row) => new Date(row.last_active).getTime() },
  {
    key: 'sessions_30d',
    header: 'Last 30 days',
    render: (row) => (row.sessions_30d === 0 ? <span className="text-ink-3">—</span> : (
      <span className="num whitespace-nowrap text-xs"><span className="font-semibold text-ink">{formatNumber(row.sessions_30d)}</span> sess · {formatNumber(row.minutes_30d)} min</span>
    )),
    sortValue: (row) => row.minutes_30d,
  },
  { key: 'active_days', header: 'Active days', render: (row) => <span>{row.active_days}</span>, sortValue: (row) => row.active_days },
  { key: 'total_sessions', header: 'Sessions', render: (row) => <span>{formatNumber(row.total_sessions)}</span>, sortValue: (row) => row.total_sessions },
  {
    key: 'total_duration_seconds',
    header: 'Minutes',
    render: (row) => <span>{formatNumber(Math.round(row.total_duration_seconds / 60))}</span>,
    sortValue: (row) => row.total_duration_seconds,
  },
  { key: 'total_messages', header: 'Messages', render: (row) => <span>{formatNumber(row.total_messages)}</span>, sortValue: (row) => row.total_messages },
  { key: 'latest_version', header: 'Version', render: (row) => <span className="font-mono text-xs">{row.latest_version}</span> },
  { key: 'installed_at', header: 'First seen', render: (row) => <span className="whitespace-nowrap text-ink-3">{formatUtcDate(row.installed_at)}</span>, sortValue: (row) => new Date(row.installed_at).getTime() },
];

// Devices loaded so far (keyset pages appended by "Load more").
export function DevicesTable({ rows }: { rows: DeviceUser[] }) {
  return (
    <DataTable
      data={rows}
      columns={deviceColumns}
      searchKeys={['device_id', 'platform', 'latest_version']}
      searchPlaceholder="Filter loaded devices by ID, platform, version"
      getRowKey={(row) => row.device_id}
      caption="Devices"
    />
  );
}
