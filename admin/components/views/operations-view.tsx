// SPDX-License-Identifier: MIT
'use client';

import { useRef, useState } from 'react';
import Link from 'next/link';
import KeyCountTable from '@/components/key-count-table';
import EmptyState from '@/components/ui/empty-state';
import { StatusPill, type Tone } from '@/components/ui/status';
import type { OpsKind, OpsRecords } from '@/lib/api/admin-data';
import { formatDateTime, formatNumber, formatUtcDate } from '@/lib/utils/format';
import { fetchAdminJson, normalizeAdminApiError } from '@/lib/api/client';

type Cell = string | number | boolean | null | undefined;

interface ColumnSpec {
  key: string;
  header: string;
  kind?: 'datetime' | 'user' | 'boolean';
}

export const OPS_COLUMNS: Record<OpsKind, ColumnSpec[]> = {
  ai_content_reports: [
    { key: 'created_at', header: 'Reported', kind: 'datetime' },
    { key: 'reason', header: 'Reason' },
    { key: 'provider', header: 'Provider' },
    { key: 'model_id', header: 'Model' },
    { key: 'message_role', header: 'Role' },
    { key: 'platform', header: 'Platform' },
    { key: 'app_version', header: 'Version' },
    { key: 'has_note', header: 'Note', kind: 'boolean' },
    { key: 'has_image', header: 'Image', kind: 'boolean' },
  ],
  admin_operation_events: [
    { key: 'created_at', header: 'Time', kind: 'datetime' },
    { key: 'action', header: 'Action' },
    { key: 'stage', header: 'Stage' },
    { key: 'error_code', header: 'Error code' },
    { key: 'target_user_id', header: 'Target account', kind: 'user' },
    { key: 'operation_id', header: 'Operation' },
  ],
  account_deletions: [
    { key: 'updated_at', header: 'Updated', kind: 'datetime' },
    { key: 'status', header: 'Status' },
    { key: 'attempt_count', header: 'Attempts' },
    { key: 'last_error_code', header: 'Last error' },
    { key: 'caller_kind', header: 'Requested by' },
    { key: 'hermes_verified', header: 'Hermes verified', kind: 'boolean' },
    { key: 'user_id', header: 'Account', kind: 'user' },
    { key: 'completed_at', header: 'Completed', kind: 'datetime' },
  ],
};

export const OPS_TITLES: Record<OpsKind, { title: string; summary: string; empty: string }> = {
  ai_content_reports: {
    title: 'AI content reports',
    summary: 'Reports by reason',
    empty: 'No AI content reports',
  },
  admin_operation_events: {
    title: 'Admin audit log',
    summary: 'Events by action and stage',
    empty: 'No admin operations recorded',
  },
  account_deletions: {
    title: 'Account deletions',
    summary: 'Deletion receipts by status',
    empty: 'No account deletion receipts',
  },
};

function renderCell(value: Cell, spec: ColumnSpec) {
  if (value === null || value === undefined || value === '') return <span className="text-ink-3">—</span>;
  if (spec.kind === 'datetime') return <span className="whitespace-nowrap text-xs">{formatDateTime(String(value))}</span>;
  if (spec.kind === 'boolean') return <span className={value ? 'text-ink' : 'text-ink-3'}>{value ? 'Yes' : 'No'}</span>;
  if (spec.kind === 'user') {
    return (
      <Link href={`/dashboard/users/${String(value)}`} title={String(value)} className="link font-mono text-xs">
        {String(value).slice(0, 8)}…
      </Link>
    );
  }
  return <span className="font-mono text-xs">{String(value)}</span>;
}

type ReportContent = {
  content_excerpt: string | null;
  user_note: string | null;
  image_url: string | null;
  content_removed: boolean;
};

function ReportReveal({ id, removed }: { id: string; removed: boolean }) {
  const [content, setContent] = useState<ReportContent | null>(null);
  const [loading, setLoading] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const requestNumber = useRef(0);
  const show = async () => {
    const current = ++requestNumber.current;
    setLoading(true);
    setError(null);
    try {
      const result = await fetchAdminJson<ReportContent>('/api/supabase/report-content', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ reportId: id }),
      });
      if (current === requestNumber.current) setContent(result);
    } catch (failure) {
      if (current === requestNumber.current) setError(normalizeAdminApiError(failure).message);
    } finally {
      if (current === requestNumber.current) setLoading(false);
    }
  };
  const hide = () => {
    requestNumber.current++;
    setContent(null);
    setError(null);
    setLoading(false);
  };
  const image = content?.image_url;
  const safeImage = image && /^https:\/\//i.test(image) ? image : null;
  return (
    <div className="min-w-48">
      <button type="button" onClick={content ? hide : show} disabled={loading}
          className="link min-h-11 text-xs" aria-expanded={content !== null}>
          {loading ? 'Loading…' : content ? 'Hide' : 'Show content'}
      </button>
      {removed ? <p className="text-xs text-ink-3">Content removed after 90 days</p> : null}
      {error ? <p role="alert" className="text-xs text-crit-ink">{error}</p> : null}
      {content ? <div className="mt-2 max-w-md space-y-2 whitespace-pre-wrap break-words text-xs text-ink-2">
        {content.content_removed ? <p>Content removed after 90 days</p> : <>
          <p><span className="font-semibold text-ink">Excerpt:</span> {content.content_excerpt || '—'}</p>
          <p><span className="font-semibold text-ink">Note:</span> {content.user_note || '—'}</p>
          {safeImage ? <a className="link" href={safeImage} target="_blank" rel="noopener noreferrer">Open image</a> : null}
        </>}
      </div> : null}
    </div>
  );
}

function RecordsTable({ data }: { data: OpsRecords }) {
  const columns = OPS_COLUMNS[data.kind];
  const titles = OPS_TITLES[data.kind];
  if (data.rows.length === 0) return <EmptyState title={titles.empty} compact />;
  return (
    <div className="card relative overflow-x-auto">
      <table className="ledger">
        <caption className="sr-only">{titles.title}</caption>
        <thead>
          <tr>{columns.map((column) => <th key={column.key} scope="col">{column.header}</th>)}
            {data.kind === 'ai_content_reports' ? <th scope="col">Content</th> : null}</tr>
        </thead>
        <tbody>
          {data.rows.map((row, index) => (
            <tr key={String(row.id ?? row.event_id ?? row.operation_id ?? index)}>
              {columns.map((column) => <td key={column.key}>{renderCell(row[column.key] as Cell, column)}</td>)}
              {data.kind === 'ai_content_reports' ? <td><ReportReveal
                id={String(row.id)} removed={row.content_removed === true} /></td> : null}
            </tr>
          ))}
        </tbody>
      </table>
    </div>
  );
}

function stageTone(stage: string, error: unknown): Tone {
  if (error || stage === 'failed' || stage === 'paused') return 'crit';
  if (stage === 'completed') return 'ok';
  return 'info';
}

// The audit log as a timeline, grouped by UTC day: what was attempted, what
// completed, and what failed, in the order it happened.
function AuditTimeline({ data }: { data: OpsRecords }) {
  if (data.rows.length === 0) return <EmptyState title={OPS_TITLES.admin_operation_events.empty} compact />;
  const days = new Map<string, typeof data.rows>();
  data.rows.forEach((row) => {
    const day = String(row.created_at ?? '').slice(0, 10) || 'Unknown day';
    days.set(day, [...(days.get(day) ?? []), row]);
  });
  return (
    <ol className="card divide-y divide-line">
      {[...days.entries()].map(([day, rows]) => (
        <li key={day} className="grid grid-cols-1 gap-3 p-4 md:grid-cols-[9rem_1fr] md:p-5">
          <p className="kicker pt-1">{day === 'Unknown day' ? day : formatUtcDate(day)}</p>
          <ol className="relative space-y-3 border-l border-line-strong pl-5">
            {rows.map((row, index) => {
              const stage = String(row.stage ?? '');
              const tone = stageTone(stage, row.error_code);
              return (
                <li key={String(row.event_id ?? index)} className="relative">
                  <span className="absolute -left-[25px] top-1.5 h-2.5 w-2.5 rounded-full ring-4 ring-surface"
                    style={{ background: `rgb(var(--${tone === 'crit' ? 'crit' : tone === 'ok' ? 'ok' : 'signal'}))` }} aria-hidden="true" />
                  <div className="flex flex-wrap items-center gap-x-3 gap-y-1 text-sm">
                    <span className="num font-mono text-xs text-ink-3">{row.created_at ? String(row.created_at).slice(11, 16) : '—'}</span>
                    <span className="font-mono text-[13px] font-medium text-ink">{String(row.action ?? '—')}</span>
                    <StatusPill tone={tone}>{stage || '—'}</StatusPill>
                    {row.error_code ? <span className="font-mono text-xs text-crit-ink">{String(row.error_code)}</span> : null}
                    {row.target_user_id ? (
                      <Link href={`/dashboard/users/${String(row.target_user_id)}`} title={String(row.target_user_id)} className="link font-mono text-xs">
                        account {String(row.target_user_id).slice(0, 8)}…
                      </Link>
                    ) : null}
                    {row.operation_id ? <span className="font-mono text-[11px] text-ink-3">op {String(row.operation_id).slice(0, 8)}</span> : null}
                  </div>
                </li>
              );
            })}
          </ol>
        </li>
      ))}
    </ol>
  );
}

// List responses contain report metadata only. Content arrives after a click.
export function OpsRecordsView({ data }: { data: OpsRecords }) {
  const titles = OPS_TITLES[data.kind];
  if (data.kind === 'admin_operation_events') {
    return (
      <div className="space-y-6">
        <div className="card p-5">
          <KeyCountTable title={titles.summary} keyLabel="Action · stage" rows={data.summary} emptyText={titles.empty} />
        </div>
        <AuditTimeline data={data} />
      </div>
    );
  }
  return (
    <div className="space-y-6">
      {data.kind === 'ai_content_reports' ? <p className="text-xs text-ink-3">
        Content retained for 90 days; {formatNumber(data.purged_count ?? 0)} purged.
      </p> : null}
      <div className="grid grid-cols-1 gap-6 lg:grid-cols-3">
        <div className={`card p-5 ${data.tombstones !== undefined ? 'lg:col-span-2' : 'lg:col-span-3'}`}>
          <KeyCountTable
            title={titles.summary}
            keyLabel={data.kind === 'account_deletions' ? 'Status' : 'Reason'}
            rows={data.summary}
            emptyText={titles.empty}
            color={data.kind === 'ai_content_reports' ? 's5' : 's1'}
          />
        </div>
        {data.tombstones !== undefined ? (
          <dl className="card flex flex-col justify-between p-5">
            <dt className="kicker">Deletion tombstones</dt>
            <dd className="mt-3 flex items-end gap-3">
              <span className="text-6xl font-semibold leading-none tracking-tight text-ink">{formatNumber(data.tombstones)}</span>
              <span className="mb-1 flex flex-wrap gap-[3px]" aria-hidden="true">
                {Array.from({ length: Math.min(data.tombstones, 40) }).map((_, i) => (
                  <span key={i} className="h-3 w-1.5 rounded-sm bg-ink-3/50" />
                ))}
              </span>
            </dd>
            <dd className="mt-2 text-xs text-ink-3">Accounts fully deleted</dd>
          </dl>
        ) : null}
      </div>
      <RecordsTable data={data} />
    </div>
  );
}
