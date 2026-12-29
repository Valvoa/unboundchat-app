// SPDX-License-Identifier: MIT
'use client';

import Link from 'next/link';
import { ArrowUpRight, ScrollText } from 'lucide-react';
import ColumnChart from '@/components/viz/column-chart';
import { maxOf, pct, rampAlpha, tokenColor } from '@/components/viz/scale';
import EmptyState from '@/components/ui/empty-state';
import SectionTitle from '@/components/ui/section-title';
import { StatusPill, type Tone } from '@/components/ui/status';
import type { ErrorAnalytics, SentryIssuePage, SentryStatsWindow } from '@/lib/api/admin-data';
import { errorGroupParams } from '@/lib/api/log-filters';
import { formatDateTime, formatNumber, formatOptionalNumber, formatUtcDate, formatUtcDay, timeAgo } from '@/lib/utils/format';

function levelTone(level: string): Tone {
  return level === 'fatal' ? 'crit' : level === 'error' ? 'warn' : level === 'warning' ? 'info' : 'unknown';
}

export function SentryIssuesView({ data }: { data: SentryIssuePage }) {
  const capped = data.total === null
    ? data.rows.length >= data.limit
    : data.total > data.rows.length;
  const maxEvents = maxOf(data.rows.map((row) => row.events14d ?? 0));
  return (
    <div className="space-y-3">
      <p className={`text-sm ${capped ? 'text-warn-ink' : 'text-ink-2'}`}>
        {capped
          ? `Showing the first ${data.rows.length} unresolved issues${data.total !== null ? ` of ${formatNumber(data.total)}` : ''} (most recent activity first).`
          : `${data.rows.length} unresolved issue(s).`}
      </p>
      {data.rows.length === 0 ? <EmptyState title="No unresolved issues" hint="Sentry has nothing open for this project." /> : (
        <ol className="card divide-y divide-line">
          {data.rows.map((row, index) => {
            const events = row.events14d;
            return (
              <li key={row.id} className="grid grid-cols-[2rem_1fr] gap-x-3 gap-y-2 p-4 md:grid-cols-[2rem_1fr_11rem_6rem_6rem] md:items-center">
                <span className="num font-mono text-xs text-ink-3">{String(index + 1).padStart(2, '0')}</span>
                <div className="min-w-0">
                  <a href={row.permalink} target="_blank" rel="noopener noreferrer" className="link inline-flex items-start gap-1 break-words font-medium">
                    {row.title}
                    <ArrowUpRight className="mt-0.5 h-3.5 w-3.5 shrink-0 text-ink-3" aria-hidden="true" />
                    <span className="sr-only">(opens Sentry)</span>
                  </a>
                  <div className="mt-1 flex flex-wrap items-center gap-2">
                    <StatusPill tone={levelTone(row.level)}>{row.level}</StatusPill>
                    {row.culprit ? <span className="truncate font-mono text-xs text-ink-3">{row.culprit}</span> : null}
                  </div>
                </div>
                <div className="col-start-2 md:col-start-auto">
                  <div className="flex items-baseline justify-between text-xs">
                    <span className="text-ink-3">Events (14d)</span>
                    <span className="num font-semibold text-ink">{events === null ? <span aria-label="Events (14d) unavailable">—</span> : formatNumber(events)}</span>
                  </div>
                  <span className="mt-1 block h-1.5 overflow-hidden rounded-full bg-sunk" aria-hidden="true">
                    <span className="viz-mark block h-full rounded-full" style={{ width: `${pct(events ?? 0, maxEvents)}%`, background: tokenColor('s2') }} />
                  </span>
                </div>
                <div className="col-start-2 text-xs md:col-start-auto md:text-right">
                  <span className="num font-semibold text-ink">{formatNumber(row.userCount)}</span> <span className="text-ink-3">users</span>
                </div>
                <div className="col-start-2 text-xs text-ink-3 md:col-start-auto md:text-right">{timeAgo(row.lastSeen)}</div>
              </li>
            );
          })}
        </ol>
      )}
    </div>
  );
}

export function SentryStatsView({ data }: { data: SentryStatsWindow }) {
  const total = data.points.reduce((sum, [, count]) => sum + count, 0);
  const chart = data.points.map(([timestamp, count]) => {
    const date = new Date(timestamp * 1000).toISOString().slice(0, 10);
    return { label: formatUtcDate(date), tick: formatUtcDay(date), value: count };
  });
  const peak = chart.reduce<(typeof chart)[number] | null>((top, day) => (top === null || day.value > top.value ? day : top), null);
  return (
    <div className="card p-5 md:p-6">
      <div className="mb-4 flex flex-wrap items-baseline justify-between gap-3">
        <p className="text-sm text-ink-2">
          <span className="num text-3xl font-semibold tracking-tight text-ink">{formatNumber(total)}</span>{' '}
          events received in the last {data.days} UTC days.
        </p>
        {peak ? <p className="num text-xs text-ink-3">Peak {formatNumber(peak.value)} on {peak.label}</p> : null}
      </div>
      <ColumnChart
        label="Sentry events per UTC day"
        valueLabel="Events"
        color="s2"
        height={180}
        columns={chart}
      />
    </div>
  );
}

function semverDesc(a: string, b: string): number {
  return b.localeCompare(a, undefined, { numeric: true });
}

// Version × platform, shaded by errors per 1,000 active devices. The table
// underneath carries every number; the matrix is for finding the hot cell.
function ErrorMatrix({ data }: { data: ErrorAnalytics }) {
  const versions = Array.from(new Set(data.by_version.map((row) => row.app_version))).sort(semverDesc);
  const platforms = Array.from(new Set(data.by_version.map((row) => row.platform)))
    .sort((a, b) => (a === 'unknown' ? 1 : b === 'unknown' ? -1 : a.localeCompare(b)));
  const maxRate = maxOf(data.by_version.map((row) => row.errors_per_1000_active_devices));
  const cell = (version: string, platform: string) =>
    data.by_version.find((row) => row.app_version === version && row.platform === platform);
  // One cell; `label` adds the platform name for the stacked phone layout.
  const renderCell = (version: string, platform: string, label = false) => {
    const row = cell(version, platform);
    const name = label ? <span className="text-[10px] uppercase tracking-wide text-ink-2">{platform}</span> : null;
    if (!row) return label ? null : <span key={platform} className="h-12 rounded-md bg-sunk/60" />;
    const rate = row.errors_per_1000_active_devices;
    if (rate === null) {
      return (
        <span key={platform} className="hatch flex h-12 flex-col items-center justify-center rounded-md text-xs text-ink-3" title="No active devices">
          {name}—
        </span>
      );
    }
    const alpha = rate === 0 ? 0.06 : rampAlpha(Math.sqrt(rate / Math.max(maxRate, 1)));
    return (
      <span
        key={platform}
        className={`viz-mark flex flex-col items-center justify-center rounded-md ${label ? 'h-14' : 'h-12'}`}
        style={{ background: tokenColor('s2', alpha) }}
        title={`${version} ${platform}: ${formatNumber(row.error_count)} errors, ${row.active_devices} active devices`}
      >
        {name}
        <span className="num text-sm font-semibold">{formatNumber(Math.round(rate))}</span>
        <span className="num text-[10px] text-ink">{row.error_count} / {row.active_devices}d</span>
      </span>
    );
  };
  return (
    <div aria-hidden="true">
      <div className="relative hidden overflow-x-auto sm:block">
        <div className="grid min-w-[560px] gap-[3px]" style={{ gridTemplateColumns: `6rem repeat(${platforms.length}, minmax(4.5rem, 1fr))` }}>
          <span />
          {platforms.map((platform) => <span key={platform} className="kicker pb-1 text-center">{platform}</span>)}
          {versions.map((version) => (
            <div key={version} className="contents">
              <span className="flex items-center font-mono text-xs text-ink">{version}</span>
              {platforms.map((platform) => renderCell(version, platform))}
            </div>
          ))}
        </div>
      </div>
      {/* Phones: one block per version with only the platforms it ran on. */}
      <ol className="space-y-3 sm:hidden">
        {versions.map((version) => (
          <li key={version}>
            <p className="mb-1 font-mono text-xs text-ink">{version}</p>
            <div className="grid grid-cols-3 gap-[3px]">
              {platforms.map((platform) => renderCell(version, platform, true))}
            </div>
          </li>
        ))}
      </ol>
      <div className="mt-3 flex flex-wrap items-center gap-2 text-[11px] text-ink-3">
        <span>errors per 1k devices: 0</span>
        <span className="h-2 w-28 rounded-full" style={{ background: `linear-gradient(90deg, ${tokenColor('s2', 0.1)}, ${tokenColor('s2', 0.75)})` }} />
        <span>{formatNumber(Math.round(maxRate))}</span>
        <span className="hatch ml-4 inline-block h-2 w-5 rounded-sm" />
        <span>no active devices</span>
        <span className="ml-4 inline-block h-2 w-5 rounded-sm bg-sunk/60" />
        <span>not seen</span>
      </div>
    </div>
  );
}

export function ErrorAnalyticsView({ data }: { data: ErrorAnalytics }) {
  const maxOccurrences = maxOf(data.top_groups.map((group) => group.occurrences));
  return (
    <div className="space-y-8">
      <p className="max-w-3xl text-xs leading-relaxed text-ink-3">
        Errors = error/fatal app logs. Active devices = devices with an activity row on that version in the same
        {` ${data.window.days}`} UTC days; errors from devices without one ({formatNumber(data.unmatched_error_count)})
        are not in any rate. “—” means no active devices, not zero errors.
      </p>

      {data.by_version.length === 0 ? <EmptyState title="No active devices in this window" /> : (
        <div className="card p-5 md:p-6">
          <SectionTitle title="Where errors concentrate" note="Errors per 1,000 active devices, by version and platform" />
          <ErrorMatrix data={data} />
          <details className="group mt-5">
            <summary className="inline-flex min-h-9 cursor-pointer list-none items-center gap-2 rounded-lg text-xs font-medium text-signal-ink [&::-webkit-details-marker]:hidden">
              <span className="transition-transform group-open:rotate-90" aria-hidden="true">▸</span>
              Every number as a table
            </summary>
            <div className="mt-3 relative overflow-x-auto rounded-lg border border-line">
              <table className="ledger">
                <caption className="sr-only">Errors per 1,000 active devices, by version and platform</caption>
                <thead>
                  <tr>
                    <th scope="col">Version</th>
                    <th scope="col">Platform</th>
                    <th scope="col">Active devices</th>
                    <th scope="col">Errors</th>
                    <th scope="col">Devices with errors</th>
                    <th scope="col">Errors / 1k devices</th>
                  </tr>
                </thead>
                <tbody>
                  {data.by_version.map((row) => (
                    <tr key={`${row.app_version}:${row.platform}`}>
                      <td className="font-mono text-xs text-ink">{row.app_version}</td>
                      <td>{row.platform}</td>
                      <td>{formatNumber(row.active_devices)}</td>
                      <td>{formatNumber(row.error_count)}</td>
                      <td>{formatNumber(row.devices_with_errors)}</td>
                      <td className="font-semibold text-ink">{formatOptionalNumber(row.errors_per_1000_active_devices)}</td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </div>
          </details>
        </div>
      )}

      <div>
        <SectionTitle title="Top error groups" note="Grouped by event, error code and stack digest. Open one to see its logs." />
        {data.top_groups.length === 0 ? <EmptyState title="No errors in this window" hint="Nothing at error or fatal level was logged." /> : (
          <ol className="grid grid-cols-1 gap-3 lg:grid-cols-2">
            {data.top_groups.map((group, index) => {
              const params = errorGroupParams(group, data.window);
              return (
                <li key={`${group.event}:${group.error_code}:${group.stack_digest}`} className="card relative overflow-hidden p-4">
                  <span className="absolute inset-y-0 left-0 w-1" style={{ background: tokenColor('s2', rampAlpha(group.occurrences / Math.max(maxOccurrences, 1))) }} aria-hidden="true" />
                  <div className="flex items-start justify-between gap-3">
                    <div className="min-w-0">
                      <p className="kicker">#{index + 1} · {group.error_code ?? 'no code'}</p>
                      <Link href={`/dashboard/logs?${params}`} className="link mt-1 inline-flex items-center gap-1.5 font-mono text-sm font-medium">
                        <ScrollText className="h-3.5 w-3.5 shrink-0 text-ink-3" aria-hidden="true" />
                        {group.event ?? '(no event)'}
                      </Link>
                      {group.stack_digest ? <p className="mt-0.5 font-mono text-xs text-ink-3">{group.stack_digest}</p> : null}
                    </div>
                    <div className="text-right">
                      <p className="num text-2xl font-semibold leading-none text-ink">{formatNumber(group.occurrences)}</p>
                      <p className="mt-1 text-[11px] text-ink-3">{formatNumber(group.devices)} devices</p>
                    </div>
                  </div>
                  <span className="mt-3 block h-1 overflow-hidden rounded-full bg-sunk" aria-hidden="true">
                    <span className="block h-full rounded-full" style={{ width: `${pct(group.occurrences, maxOccurrences)}%`, background: tokenColor('s2') }} />
                  </span>
                  <div className="mt-3 flex flex-wrap items-center gap-1.5 text-xs">
                    {group.versions.length > 0 ? group.versions.map((version) => (
                      <span key={version} className="rounded border border-line bg-sunk px-1.5 py-0.5 font-mono text-[11px] text-ink-2">{version}</span>
                    )) : <span className="text-ink-3">—</span>}
                    <span className="ml-auto text-ink-3">Last seen {formatDateTime(group.last_seen)}</span>
                  </div>
                </li>
              );
            })}
          </ol>
        )}
      </div>
    </div>
  );
}
