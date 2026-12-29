// SPDX-License-Identifier: MIT
'use client';

import { Fragment, useState } from 'react';
import { ChevronRight } from 'lucide-react';
import type { AppLog } from '@/lib/api/admin-data';
import EmptyState from '@/components/ui/empty-state';

export const LEVEL_TOKEN: Record<string, string> = {
  fatal: 'crit',
  error: 's2',
  warning: 'warn',
  info: 'signal',
  debug: 'ink-3',
};

function hasDetail(log: AppLog): boolean {
  return Boolean(log.message || log.stack_trace || log.stack_digest || log.error || log.fields || log.extra_data);
}

function time(iso: string): { day: string; clock: string } {
  const date = new Date(iso);
  return {
    day: date.toLocaleDateString('en-US', { month: 'short', day: 'numeric' }),
    clock: date.toLocaleTimeString('en-GB', { hour: '2-digit', minute: '2-digit', second: '2-digit' }),
  };
}

function Block({ label, children, tone = 'text-[#d6dae3]' }: { label: string; children: React.ReactNode; tone?: string }) {
  return (
    <div>
      <p className="mb-1 font-mono text-[10px] uppercase tracking-wider text-[#8b93a3]">{label}</p>
      <pre className={`max-h-72 overflow-auto whitespace-pre-wrap break-words rounded-lg bg-black/30 p-3 font-mono text-xs leading-relaxed ${tone}`}>{children}</pre>
    </div>
  );
}

// A console, not a spreadsheet: level as a colored gutter, mono everywhere,
// and details that open into a terminal panel (dark in both themes).
export default function LogsTable({ logs }: { logs: AppLog[] }) {
  const [expandedId, setExpandedId] = useState<string | null>(null);
  if (logs.length === 0) {
    return <EmptyState title="No logs match these filters" hint="Filters are exact matches. Try a wider window or clear a filter." />;
  }
  return (
    <div className="card relative overflow-x-auto">
      <table className="w-full border-collapse text-left font-mono text-xs">
        <caption className="sr-only">App logs, newest first</caption>
        <thead>
          <tr className="border-b border-line text-[10px] uppercase tracking-wider text-ink-3">
            <th scope="col" className="w-10 py-2.5 pl-3 font-normal"><span className="sr-only">Details</span></th>
            <th scope="col" className="py-2.5 pr-3 font-normal">Time</th>
            <th scope="col" className="py-2.5 pr-3 font-normal">Level</th>
            <th scope="col" className="py-2.5 pr-3 font-normal">Event</th>
            <th scope="col" className="py-2.5 pr-3 font-normal">Error code</th>
            <th scope="col" className="py-2.5 pr-3 font-normal">Message</th>
            <th scope="col" className="py-2.5 pr-3 font-normal">Version</th>
            <th scope="col" className="py-2.5 pr-4 font-normal">Device</th>
          </tr>
        </thead>
        <tbody>
          {logs.map((log) => {
            const expanded = expandedId === log.id;
            const token = LEVEL_TOKEN[log.level] ?? 'ink-3';
            const t = time(log.created_at);
            return (
              <Fragment key={log.id}>
                <tr className={`h-9 border-b border-line/60 transition-colors hover:bg-sunk/60 ${expanded ? 'bg-sunk/60' : ''}`}>
                  <td className="relative py-1.5 pl-3" style={{ boxShadow: `inset 3px 0 0 rgb(var(--${token}))` }}>
                    {hasDetail(log) ? (
                      <button
                        type="button"
                        aria-expanded={expanded}
                        aria-label={expanded ? 'Hide log details' : 'Show log details'}
                        onClick={() => setExpandedId(expanded ? null : log.id)}
                        className="inline-flex h-7 w-7 items-center justify-center rounded-md text-ink-3 hover:bg-line/60 hover:text-ink"
                      >
                        <ChevronRight className={`h-4 w-4 transition-transform ${expanded ? 'rotate-90' : ''}`} aria-hidden="true" />
                      </button>
                    ) : null}
                  </td>
                  <td className="whitespace-nowrap py-1.5 pr-3 text-ink-3" title={log.created_at}>
                    <span className="text-ink-2">{t.clock}</span> {t.day}
                  </td>
                  <td className="py-1.5 pr-3">
                    <span className="inline-flex items-center gap-1.5 font-semibold uppercase text-ink">
                      <span className="h-1.5 w-1.5 rounded-full" style={{ background: `rgb(var(--${token}))` }} aria-hidden="true" />
                      {log.level}
                    </span>
                  </td>
                  <td className="max-w-[14rem] truncate py-1.5 pr-3 text-ink">{log.event ?? '—'}</td>
                  <td className="max-w-[10rem] truncate py-1.5 pr-3 text-ink-2">{log.error_code ?? '—'}</td>
                  <td className="max-w-md truncate py-1.5 pr-3 font-sans text-[13px] text-ink-2">{log.message || '—'}</td>
                  <td className="whitespace-nowrap py-1.5 pr-3 text-ink-3">{log.app_version ?? '—'}</td>
                  <td className="whitespace-nowrap py-1.5 pr-4 text-ink-3">{log.device_model ?? '—'}</td>
                </tr>
                {expanded ? (
                  <tr>
                    <td colSpan={8} className="bg-[#0b0e13] px-5 py-4 text-[#d6dae3]">
                      <div className="grid gap-3 lg:grid-cols-2">
                        {log.message ? <Block label="Message">{log.message}</Block> : null}
                        {log.error ? <Block label="Error" tone="text-[#ff9a95]">{log.error}</Block> : null}
                        {log.stack_digest ? <Block label="Stack digest">{log.stack_digest}</Block> : null}
                        {log.stack_trace ? <div className="lg:col-span-2"><Block label="Stack trace">{log.stack_trace}</Block></div> : null}
                        {log.fields ? <Block label="Fields">{JSON.stringify(log.fields, null, 2)}</Block> : null}
                        {log.extra_data ? <Block label="Extra data">{JSON.stringify(log.extra_data, null, 2)}</Block> : null}
                      </div>
                      <div className="mt-3 flex flex-wrap gap-x-6 gap-y-1 font-mono text-[11px] text-[#8b93a3]">
                        <span>Device ID: {log.device_id ?? 'n/a'}</span>
                        <span>OS: {log.os_version ?? 'n/a'}</span>
                        <span>Model: {log.device_model ?? 'n/a'}</span>
                        <span>Time: {log.created_at}</span>
                      </div>
                    </td>
                  </tr>
                ) : null}
              </Fragment>
            );
          })}
        </tbody>
      </table>
    </div>
  );
}
