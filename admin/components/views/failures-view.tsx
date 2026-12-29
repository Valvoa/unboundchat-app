// SPDX-License-Identifier: MIT
'use client';

import Link from 'next/link';
import EmptyState from '@/components/ui/empty-state';
import SectionTitle from '@/components/ui/section-title';
import type { FailureKey, Failures } from '@/lib/api/failures';
import { formatNumber } from '@/lib/utils/format';

function zagrebTime(value: string): string {
  return new Date(value).toLocaleString('hr-HR', { timeZone: 'Europe/Zagreb', hour12: false });
}

function FailureTable({ rows, title }: { rows: FailureKey[]; title: string }) {
  return (
    <div>
      <SectionTitle title={title} />
      {rows.length === 0 ? <EmptyState title="No failures in this window" /> : (
        <div className="relative overflow-x-auto rounded-lg border border-line">
          <table className="ledger">
            <caption className="sr-only">{title}</caption>
            <thead><tr>
              <th scope="col">Source / event / code</th>
              <th scope="col">Devices (1h / 24h)</th>
              <th scope="col">Rows (1h / 24h)</th>
              <th scope="col">Change vs previous day</th>
              <th scope="col">Versions / platforms</th>
              <th scope="col">First seen</th>
            </tr></thead>
            <tbody>{rows.map(row => (
              <tr key={`${row.source}:${row.event}:${row.error_code}`}>
                <td className="font-mono text-xs text-ink">
                  {row.source}{' / '}
                  {row.source === 'client' ? <Link className="link" href={`/dashboard/logs?${new URLSearchParams({ event: row.event, errorCode: row.error_code })}`}>{row.event} / {row.error_code}</Link> : <span>{row.event} / {row.error_code}</span>}
                </td>
                <td>{row.source === 'proxy' ? '—' : `${formatNumber(row.devices_hour)} / ${formatNumber(row.devices_day)}`}</td>
                <td>{formatNumber(row.rows_hour)} / {formatNumber(row.rows_day)}</td>
                <td>{row.rows_day - row.previous_rows >= 0 ? '+' : ''}{formatNumber(row.rows_day - row.previous_rows)}</td>
                <td>{row.versions.join(', ') || '—'} / {row.platforms.join(', ') || '—'}</td>
                <td>{zagrebTime(row.first_seen)}</td>
              </tr>
            ))}</tbody>
          </table>
        </div>
      )}
    </div>
  );
}
export function FailuresView({ data }: { data: Failures }) {
  return (
    <div className="space-y-8">
      <p className="text-xs text-ink-3">
        Last evaluated: {data.last_evaluated_at ? zagrebTime(data.last_evaluated_at) : 'Never'}.{' '}
        Email attempts requiring review: {formatNumber(data.unknown_deliveries)}.
      </p>
      <FailureTable rows={data.open_incidents} title="Open incidents" />
      <FailureTable rows={data.top_keys} title="Top 10 failure keys, last 24 hours" />
    </div>
  );
}
