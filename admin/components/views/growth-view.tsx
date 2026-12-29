// SPDX-License-Identifier: MIT
'use client';

import type { ReactNode } from 'react';
import ColumnChart from '@/components/viz/column-chart';
import TrendChart from '@/components/viz/trend-chart';
import { ShareBar } from '@/components/viz/marks';
import { maxOf, pct, rampAlpha, tokenColor } from '@/components/viz/scale';
import SectionTitle from '@/components/ui/section-title';
import EmptyState from '@/components/ui/empty-state';
import type { Growth } from '@/lib/api/admin-data';
import type { DauEntry } from '@/lib/api/analytics';
import { formatNumber, formatPercent, formatRatio, formatUtcDate, formatUtcDay } from '@/lib/utils/format';

const PLATFORM_COLORS = ['s1', 's2', 's3', 's4', 's5'];

function Term({ value, label, tone = 'text-ink' }: { value: string; label: string; tone?: string }) {
  return (
    <div className="flex flex-col">
      <dt className="order-2 mt-1 kicker">{label}</dt>
      <dd className={`order-1 text-4xl font-semibold tracking-tight md:text-5xl ${tone}`}>{value}</dd>
    </div>
  );
}

function Operator({ children }: { children: ReactNode }) {
  return <span aria-hidden="true" className="self-start pt-1 font-display text-4xl text-ink-3 md:text-5xl">{children}</span>;
}

// Engagement written as the equation it is: DAU ÷ MAU = stickiness.
function EngagementEquation({ data }: { data: Growth }) {
  const latest = data.engagement[data.engagement.length - 1];
  const syncs = data.signups.reduce((sum, row) => sum + row.sync_enabled, 0);
  return (
    <div className="card flex flex-wrap items-end justify-between gap-x-10 gap-y-6 p-6 md:p-8">
      <dl className="flex flex-wrap items-start gap-x-5 gap-y-3" aria-label="Engagement today (UTC)">
        <Term value={latest ? formatNumber(latest.dau) : '—'} label="DAU today" />
        <Operator>÷</Operator>
        <Term value={latest ? formatNumber(latest.mau) : '—'} label="MAU" />
        <Operator>=</Operator>
        <Term value={formatPercent(latest?.stickiness)} label="Stickiness" tone="text-signal-ink" />
      </dl>
      <dl className="grid grid-cols-2 gap-x-8 gap-y-3 border-l border-line pl-6 text-sm">
        <div>
          <dt className="kicker">WAU / MAU</dt>
          <dd className="num mt-1 text-xl font-semibold text-ink">
            {latest ? `${formatNumber(latest.wau)} / ${formatNumber(latest.mau)}` : '—'}
          </dd>
        </div>
        <div>
          <dt className="kicker">Signups, last {data.window.days} days</dt>
          <dd className="num mt-1 text-xl font-semibold text-ink">{formatNumber(data.signups_total)}</dd>
          <dd className="text-xs text-ink-3">{formatNumber(syncs)} turned on sync</dd>
        </div>
      </dl>
    </div>
  );
}

// Install-week cohorts × D1/D7/D30: one hue, darker = more retained.
// Cells that cannot be measured yet are hatched, never shown as zero.
function RetentionHeatmap({ rows }: { rows: Growth['retention'] }) {
  if (rows.length === 0) return <EmptyState title="No installs in these weeks" compact />;
  const cols = [
    { key: 'd1', label: 'Day 1' },
    { key: 'd7', label: 'Day 7' },
    { key: 'd30', label: 'Day 30' },
  ] as const;
  const maxInstalls = maxOf(rows.map((row) => row.installs));
  // One retention cell; hatched when the day has not come for this cohort yet.
  const retentionCell = (row: Growth['retention'][number], col: (typeof cols)[number]) => {
    const eligible = row[`${col.key}_eligible`];
    const retained = row[`${col.key}_retained`];
    if (eligible === 0) return { hatch: true as const };
    return { hatch: false as const, retained, eligible, alpha: rampAlpha(Math.min(1, retained / eligible / 0.6)) };
  };
  return (
    <div>
    {/* Phones: one card per install week, the three days side by side. */}
    <ol className="space-y-2 sm:hidden" aria-label="Install-cohort retention by week">
      {rows.map((row) => (
        <li key={row.week_start} className="rounded-lg border border-line p-3">
          <p className="flex justify-between text-xs">
            <span className="font-medium text-ink">{formatUtcDate(row.week_start)}</span>
            <span className="num text-ink-3">{formatNumber(row.installs)} installs</span>
          </p>
          <div className="mt-2 grid grid-cols-3 gap-1.5">
            {cols.map((col) => {
              const c = retentionCell(row, col);
              return c.hatch ? (
                <span key={col.key} className="hatch flex h-14 flex-col items-center justify-center rounded-md text-xs text-ink-3">
                  <span className="text-[10px] text-ink-2">{col.label}</span>—
                </span>
              ) : (
                <span key={col.key} className="viz-mark flex h-14 flex-col items-center justify-center rounded-md" style={{ background: tokenColor('s1', c.alpha) }}>
                  <span className="text-[10px] text-ink">{col.label}</span>
                  <span className="num text-sm font-semibold">{formatRatio(c.retained, c.eligible)}</span>
                  <span className="num text-[10px] text-ink">{c.retained}/{c.eligible}</span>
                </span>
              );
            })}
          </div>
        </li>
      ))}
    </ol>
    <div className="relative hidden overflow-x-auto sm:block">
      <table className="w-full border-separate border-spacing-[3px] text-sm">
        <caption className="sr-only">
          Install-cohort retention: device active exactly N UTC days after install; — until N days have passed
        </caption>
        <thead>
          <tr>
            <th scope="col" className="kicker pb-1 text-left font-normal">Install week</th>
            <th scope="col" className="kicker pb-1 text-left font-normal">Installs</th>
            {cols.map((col) => <th key={col.key} scope="col" className="kicker pb-1 text-center font-normal">{col.label}</th>)}
          </tr>
        </thead>
        <tbody>
          {rows.map((row) => (
            <tr key={row.week_start}>
              <th scope="row" className="whitespace-nowrap pr-3 text-left text-xs font-medium text-ink">{formatUtcDate(row.week_start)}</th>
              <td className="w-28 pr-2">
                <span className="flex items-center gap-2">
                  <span className="num w-7 text-right text-xs text-ink-2">{formatNumber(row.installs)}</span>
                  <span className="h-1.5 flex-1 rounded-full bg-sunk" aria-hidden="true">
                    <span className="block h-full rounded-full bg-ink-3/50" style={{ width: `${pct(row.installs, maxInstalls)}%` }} />
                  </span>
                </span>
              </td>
              {cols.map((col) => {
                const eligible = row[`${col.key}_eligible`];
                const retained = row[`${col.key}_retained`];
                if (eligible === 0) {
                  return <td key={col.key} className="hatch h-12 rounded-md text-center text-ink-3" title="Not measurable yet">—</td>;
                }
                const ratio = retained / eligible;
                const alpha = rampAlpha(Math.min(1, ratio / 0.6));
                return (
                  <td
                    key={col.key}
                    className="viz-mark h-12 rounded-md px-2 text-center"
                    style={{ background: tokenColor('s1', alpha) }}
                  >
                    <span className="num block text-sm font-semibold">{formatRatio(retained, eligible)}</span>
                    <span className={`num block text-[10px] text-ink`}>{retained}/{eligible}</span>
                  </td>
                );
              })}
            </tr>
          ))}
        </tbody>
      </table>
    </div>
      <div className="mt-3 flex items-center gap-2 text-[11px] text-ink-3" aria-hidden="true">
        <span>0%</span>
        <span className="h-2 w-28 rounded-full" style={{ background: `linear-gradient(90deg, ${tokenColor('s1', 0.1)}, ${tokenColor('s1', 0.75)})` }} />
        <span>60%+</span>
        <span className="hatch ml-4 inline-block h-2 w-5 rounded-sm" />
        <span>not measurable yet</span>
      </div>
    </div>
  );
}

// Versions as a release staircase: newest on top, bar = share of active devices.
function VersionStairs({ rows, total }: { rows: Growth['distribution']['app_version']; total: number }) {
  if (rows.length === 0) return <EmptyState title="No versions seen" compact />;
  const sorted = [...rows].sort((a, b) => b.key.localeCompare(a.key, undefined, { numeric: true }));
  return (
    <table className="w-full text-sm">
      <caption className="mb-3 text-left text-xs font-semibold text-ink">App version (latest seen)</caption>
      <thead className="sr-only"><tr><th scope="col">Version</th><th scope="col">Devices</th><th scope="col">Share</th></tr></thead>
      <tbody>
        {sorted.map((row, i) => (
          <tr key={row.key}>
            <th scope="row" className="w-20 py-1 pr-3 text-left font-mono text-xs font-normal text-ink">
              {row.key}
              {i === 0 ? <span className="ml-1.5 rounded bg-signal/10 px-1 text-[10px] text-signal-ink">latest</span> : null}
            </th>
            <td className="py-1" style={{ paddingLeft: `${i * 6}px` }}>
              <span className="flex items-center gap-2">
                <span className="h-3 rounded-sm" style={{ width: `${Math.max(2, pct(row.count, total))}%`, background: tokenColor(i === 0 ? 's1' : 'ink-3', i === 0 ? 1 : 0.45) }} aria-hidden="true" />
                <span className="num text-xs font-semibold text-ink">{formatNumber(row.count)}</span>
                <span className="num text-[11px] text-ink-3">{formatRatio(row.count, total)}</span>
              </span>
            </td>
          </tr>
        ))}
      </tbody>
    </table>
  );
}

function LocaleCloud({ rows, total }: { rows: Growth['distribution']['locale']; total: number }) {
  if (rows.length === 0) return <EmptyState title="No locales seen" compact />;
  const max = maxOf(rows.map((row) => row.count));
  return (
    <div>
      <p className="mb-3 text-xs font-semibold text-ink">Locale</p>
      <ul className="flex flex-wrap items-baseline gap-x-4 gap-y-2">
        {rows.map((row) => (
          <li key={row.key} className="flex items-baseline gap-1">
            <span className="font-display leading-none text-ink" style={{ fontSize: `${0.95 + (row.count / max) * 1.35}rem` }}>{row.key}</span>
            <span className="num text-[11px] text-ink-3">{formatNumber(row.count)} · {formatRatio(row.count, total)}</span>
          </li>
        ))}
      </ul>
    </div>
  );
}

export function GrowthView({ data }: { data: Growth }) {
  const labels = data.engagement.map((row) => formatUtcDate(row.date));
  const ticks = data.engagement.map((row) => formatUtcDay(row.date));
  const mix = data.distribution;
  return (
    <div className="space-y-8">
      <EngagementEquation data={data} />

      <div className="card p-5 md:p-6">
        <SectionTitle title="Active devices" note="DAU, WAU and MAU per UTC day" />
        <TrendChart
          label="Active devices per UTC day"
          labels={labels}
          ticks={ticks}
          height={250}
          endLabels
          series={[
            { key: 'mau', label: 'MAU', color: 's2', values: data.engagement.map((row) => row.mau) },
            { key: 'wau', label: 'WAU', color: 's3', values: data.engagement.map((row) => row.wau) },
            { key: 'dau', label: 'DAU', color: 's1', values: data.engagement.map((row) => row.dau), area: true },
          ]}
        />
      </div>

      <div className="grid grid-cols-1 gap-6 xl:grid-cols-5">
        <div className="card p-5 md:p-6 xl:col-span-3">
          <SectionTitle title="Install-cohort retention" note="Share of each install week active exactly 1, 7 and 30 UTC days later" />
          <RetentionHeatmap rows={data.retention} />
        </div>
        <div className="card p-5 md:p-6 xl:col-span-2">
          <SectionTitle title="Signups per UTC day" note="New accounts; dots mark new sync profiles" />
          <ColumnChart
            label="Signups per UTC day"
            valueLabel="Accounts"
            markerLabel="Sync enabled"
            markerColor="s2"
            color="s1"
            height={210}
            columns={data.signups.map((row) => ({
              label: formatUtcDate(row.date), tick: formatUtcDay(row.date), value: row.signups, marker: row.sync_enabled,
            }))}
          />
        </div>
      </div>

      <div className="card p-5 md:p-6">
        <SectionTitle
          title="Who is active"
          note={`Mix of the ${formatNumber(mix.active_devices_30d)} devices active in the last 30 UTC days`}
        />
        <div className="mb-8">
          <p className="mb-3 text-xs font-semibold text-ink">Platform</p>
          {mix.platform.length === 0 ? <EmptyState title="No platforms seen" compact /> : (
            <ShareBar
              label="Platform"
              height={22}
              total={mix.active_devices_30d}
              shares={mix.platform.slice(0, 5).map((row, i) => ({ key: row.key, label: row.key, value: row.count, color: PLATFORM_COLORS[i] }))}
            />
          )}
        </div>
        <div className="grid grid-cols-1 gap-8 lg:grid-cols-2">
          <VersionStairs rows={mix.app_version} total={mix.active_devices_30d} />
          <LocaleCloud rows={mix.locale} total={mix.active_devices_30d} />
        </div>
      </div>
    </div>
  );
}

// Minutes per device as a dot strip: no bars, just where each day landed.
function DotStrip({ data }: { data: DauEntry[] }) {
  const max = Math.max(1, maxOf(data.map((row) => row.avg_duration_min)) * 1.15);
  const mean = data.reduce((sum, row) => sum + row.avg_duration_min, 0) / Math.max(data.length, 1);
  return (
    <figure className="m-0">
      <div className="relative h-[170px] border-b border-line-strong" role="img"
        aria-label={`Minutes per active device per UTC day, average ${mean.toFixed(1)}`}>
        <div className="absolute inset-x-0 border-t border-dashed border-ink-3/40" style={{ bottom: `${pct(mean, max)}%` }} aria-hidden="true">
          <span className="absolute -top-4 left-0 rounded bg-surface/90 px-1 text-[10px] text-ink-3">avg {mean.toFixed(1)} min</span>
        </div>
        {data.map((row, i) => (
          <span
            key={row.date}
            title={`${formatUtcDate(row.date)}: ${row.avg_duration_min} min`}
            className="viz-mark absolute h-2.5 w-2.5 -translate-x-1/2 translate-y-1/2 rounded-full ring-2 ring-surface"
            style={{ left: `${((i + 0.5) / data.length) * 100}%`, bottom: `${pct(row.avg_duration_min, max)}%`, background: tokenColor('s4') }}
          />
        ))}
      </div>
      <div className="mt-2 flex justify-between text-[11px] text-ink-3" aria-hidden="true">
        <span>{data[0] ? formatUtcDay(data[0].date) : ''}</span>
        <span>{data.length ? formatUtcDay(data[data.length - 1].date) : ''}</span>
      </div>
    </figure>
  );
}

export function UsageView({ data }: { data: DauEntry[] }) {
  if (data.length === 0) return <EmptyState title="No activity rows in this window" hint="Usage appears once devices report sessions." />;
  const messages = data.reduce((sum, row) => sum + row.messages, 0);
  const sessions = data.reduce((sum, row) => sum + row.sessions, 0);
  return (
    <div className="grid grid-cols-1 gap-6 lg:grid-cols-3">
      <div className="card p-5">
        <SectionTitle title="Messages sent" note={`${formatNumber(messages)} in the window`} />
        <ColumnChart
          label="Messages sent per UTC day"
          valueLabel="Messages"
          color="s1"
          height={170}
          columns={data.map((row) => ({ label: formatUtcDate(row.date), tick: formatUtcDay(row.date), value: row.messages }))}
        />
      </div>
      <div className="card p-5">
        <SectionTitle title="Sessions" note={`${formatNumber(sessions)} in the window`} />
        <TrendChart
          label="Sessions per UTC day"
          height={170}
          labels={data.map((row) => formatUtcDate(row.date))}
          ticks={data.map((row) => formatUtcDay(row.date))}
          series={[{ key: 'sessions', label: 'Sessions', color: 's3', values: data.map((row) => row.sessions), area: true }]}
        />
      </div>
      <div className="card p-5">
        <SectionTitle title="App time per active device" note="Foreground minutes ÷ active devices, per UTC day" />
        <DotStrip data={data} />
      </div>
    </div>
  );
}
