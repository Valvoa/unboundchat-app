// SPDX-License-Identifier: MIT
'use client';

import Link from 'next/link';
import type { ReactNode } from 'react';
import { Info } from 'lucide-react';
import ColumnChart from '@/components/viz/column-chart';
import TrendChart from '@/components/viz/trend-chart';
import { ArcGauge, InlineBar } from '@/components/viz/marks';
import { maxOf, pct, tokenColor } from '@/components/viz/scale';
import EmptyState from '@/components/ui/empty-state';
import SectionTitle from '@/components/ui/section-title';
import type { CostAnalytics, FreeTierSummary } from '@/lib/api/admin-data';
import { formatDateTime, formatNumber, formatRatio, formatUsd, formatUtcDate, formatUtcDay } from '@/lib/utils/format';

// A printed receipt: label, dotted leader, amount. The owner's cost reads
// like a bill because it is one.
function ReceiptLine({ label, value, note, tone }: { label: string; value: ReactNode; note?: ReactNode; tone?: string }) {
  return (
    <div className="py-2">
      <dt className="flex items-baseline gap-2 font-mono text-[13px]">
        <span className="text-ink-2">{label}</span>
        <span className="flex-1 translate-y-[-3px] border-b border-dotted border-line-strong" aria-hidden="true" />
        <span className={`num font-semibold ${tone ?? 'text-ink'}`}>{value}</span>
      </dt>
      {note ? <dd className="mt-0.5 text-right font-mono text-[11px] text-ink-3">{note}</dd> : null}
    </div>
  );
}

// Settled free-tier spend over the window (reservations excluded), per the summary's daily rows.
export function freeTierWindowSpend(data: FreeTierSummary): number {
  return data.daily.reduce((sum, day) => sum + day.estimated_cost_usd, 0);
}

function spendTone(ratio: number): string {
  return ratio >= 1 ? 'crit' : ratio >= 0.6 ? 'warn' : 'signal';
}

// What the free tier (paid by the app owner) cost, against the daily cap.
export function FreeTierView({ data }: { data: FreeTierSummary }) {
  const cap = data.caps.daily_cost_usd;
  const daily = data.daily.map((day) => ({
    ...day,
    spend: day.estimated_cost_usd + day.reserved_cost_usd,
  }));
  const today = daily[daily.length - 1];
  const windowSpend = freeTierWindowSpend(data);
  const windowRequests = daily.reduce((sum, day) => sum + day.requests, 0);
  const capHitDays = daily.filter((day) => day.spend >= cap
    || day.requests >= data.caps.daily_requests).length;
  const failSafe = data.reservations.filter((row) => row.state === 'fail_safe_charged');
  const todayRatio = today ? today.spend / cap : 0;
  const peak = daily.reduce<(typeof daily)[number] | null>((top, day) => (top === null || day.spend > top.spend ? day : top), null);

  return (
    <div className="space-y-6">
      <div className="grid grid-cols-1 gap-6 lg:grid-cols-12">
        <div className="card flex flex-col items-center justify-center p-6 lg:col-span-4">
          <ArcGauge
            ratio={todayRatio}
            tone={spendTone(todayRatio)}
            size={250}
            label={today ? `Today ${formatUsd(today.spend)} of the ${formatUsd(cap)} daily cost cap` : 'No spend today'}
          >
            <span className="kicker">Today (UTC)</span>
            <span className="num mt-1 text-5xl font-semibold tracking-tight text-ink">{today ? formatUsd(today.spend) : '—'}</span>
            {today ? (
              <span className="mt-1 max-w-40 text-xs leading-snug text-ink-3">
                {formatRatio(today.spend, cap)} of cost cap · {formatNumber(today.requests)} requests
              </span>
            ) : null}
          </ArcGauge>
          <p className="num -mt-1 text-sm font-medium text-ink-2">
            {formatUsd(Math.max(0, cap - (today?.spend ?? 0)))} headroom left today
          </p>
        </div>
        <div className="card p-5 md:p-6 lg:col-span-8">
          <SectionTitle
            title="Spend against the ceiling"
            note="Settled estimate plus in-flight reservations, per UTC day. Amber from 60% of the cap, red at the cap."
            aside={peak ? <span className="num text-xs text-ink-3">peak {formatUsd(peak.spend)} on {formatUtcDate(peak.date)}</span> : null}
          />
          <ColumnChart
            label="Free-tier spend per UTC day against the daily cost cap"
            valueLabel="Spend"
            height={230}
            format={(v) => formatUsd(v)}
            axisFormat={(v) => `$${v}`}
            ceiling={{ value: cap, label: `cap ${formatUsd(cap)}` }}
            highlightLast
            columns={daily.map((day) => ({
              label: formatUtcDate(day.date),
              tick: formatUtcDay(day.date),
              value: day.spend,
              tone: spendTone(day.spend / cap),
              details: [
                { label: 'Requests', value: `${formatNumber(day.requests)} / ${formatNumber(data.caps.daily_requests)}` },
                { label: 'Reserved', value: formatUsd(day.reserved_cost_usd, 3) },
              ],
            }))}
          />
        </div>
      </div>

      <div className="grid grid-cols-1 gap-6 lg:grid-cols-12">
        <section className="card relative p-6 lg:col-span-5" aria-label="Free-tier receipt">
          <div className="absolute inset-x-6 top-0 h-2 bg-[radial-gradient(circle_at_6px_0,transparent_5px,rgb(var(--line-strong))_5.5px,transparent_6px)] bg-[length:12px_8px]" aria-hidden="true" />
          <p className="kicker mb-2 text-center">Receipt · last {data.window.days} UTC days</p>
          <dl>
            <ReceiptLine label={`Spend, last ${data.window.days} days`} value={formatUsd(windowSpend)} note={`${formatNumber(windowRequests)} requests`} />
            <ReceiptLine label="Days at a cap" value={String(capHitDays)} note="Cost or request cap reached" tone={capHitDays > 0 ? 'text-warn-ink' : undefined} />
            <ReceiptLine
              label="Stuck reservations"
              value={formatNumber(data.stuck_reservations.count)}
              tone={data.stuck_reservations.count > 0 ? 'text-warn-ink' : undefined}
              note={data.stuck_reservations.oldest_created_at
                ? `Oldest ${formatDateTime(data.stuck_reservations.oldest_created_at)}`
                : 'Reserved over 15 minutes ago and never settled'}
            />
            <ReceiptLine
              label="Fail-safe charges"
              value={formatNumber(failSafe.reduce((sum, row) => sum + row.count, 0))}
              note={formatUsd(failSafe.reduce((sum, row) => sum + row.actual_cost_usd, 0), 4)}
            />
            <ReceiptLine
              label="Devices"
              value={formatNumber(data.devices.active_in_window)}
              note={`active in window · ${formatNumber(data.devices.exhausted)} exhausted of ${formatNumber(data.devices.total)}`}
            />
            <ReceiptLine
              label="Install clients"
              value={formatNumber(data.clients.active_in_window)}
              note={`active in window · ${formatNumber(data.clients.exhausted)} exhausted of ${formatNumber(data.clients.total)}`}
            />
          </dl>
          <p className="mt-4 flex gap-2 border-t border-dashed border-line-strong pt-3 text-[11px] leading-relaxed text-ink-3">
            <Info className="mt-0.5 h-3.5 w-3.5 shrink-0" aria-hidden="true" />
            <span>
              Daily cap: {formatUsd(cap)} and {formatNumber(data.caps.daily_requests)} requests
              ({data.caps.source === 'environment' ? 'from this deployment’s FREE_TIER_GLOBAL_DAILY_* settings' : 'proxy defaults; set FREE_TIER_GLOBAL_DAILY_* here if production differs'}).
              Spend is settled estimate plus in-flight reservations, per UTC day.
            </span>
          </p>
        </section>

        <div className="card relative overflow-x-auto lg:col-span-7">
          <table className="ledger">
            <caption className="px-4 pt-4 text-left text-sm font-semibold text-ink">
              Reservations created in window
            </caption>
            <thead>
              <tr>
                <th scope="col">State</th>
                <th scope="col">Kind</th>
                <th scope="col">Count</th>
                <th scope="col">Reserved</th>
                <th scope="col">Actual</th>
              </tr>
            </thead>
            <tbody>
              {data.reservations.map((row) => (
                <tr key={`${row.state}:${row.kind}`}>
                  <td className="font-mono text-xs text-ink">{row.state}</td>
                  <td className="font-mono text-xs">{row.kind}</td>
                  <td>{formatNumber(row.count)}</td>
                  <td>{formatUsd(row.reserved_cost_usd, 4)}</td>
                  <td className="font-medium text-ink">{formatUsd(row.actual_cost_usd, 4)}</td>
                </tr>
              ))}
              {data.reservations.length === 0 ? (
                <tr><td colSpan={5} className="py-8 text-center text-ink-3">No free-tier requests in this window</td></tr>
              ) : null}
            </tbody>
          </table>
        </div>
      </div>
    </div>
  );
}

// Spend that users pay on their OWN provider keys (BYOK), synced by paid-sync
// users. This is not the app owner's cost, so it wears its own color.
export function ByokCostView({ data, days }: { data: CostAnalytics; days: number }) {
  const total = data.total_cost + data.total_search_cost;
  const byModel = data.by_model
    .map((row) => ({ ...row, total: row.cost + row.search_cost }))
    .sort((a, b) => b.total - a.total);
  const modelMax = maxOf(byModel.map((row) => row.total));
  const userMax = maxOf(data.by_user.map((row) => row.cost + row.search_cost));
  return (
    <div className="space-y-6 rounded-[20px] border border-byok/25 bg-byok/[0.035] p-4 md:p-6">
      <div className="flex flex-wrap items-end justify-between gap-6">
        <dl>
          <dt className="kicker text-byok-ink">Total user spend</dt>
          <dd className="mt-1 text-5xl font-semibold tracking-tight text-ink">{formatUsd(total, 2)}</dd>
          <dd className="mt-1 text-xs text-ink-3">
            {formatUsd(data.total_cost, 2)} model + {formatUsd(data.total_search_cost, 2)} web search
          </dd>
        </dl>
        <dl className="flex flex-wrap gap-x-8 gap-y-3 text-sm">
          <div>
            <dt className="kicker">Tokens</dt>
            <dd className="num mt-1 text-xl font-semibold text-ink">{formatNumber(data.total_tokens)}</dd>
            <dd className="text-xs text-ink-3">{formatNumber(data.event_count)} requests</dd>
          </div>
          <div>
            <dt className="kicker">Users with spend</dt>
            <dd className="num mt-1 text-xl font-semibold text-ink">{formatNumber(data.unique_users)}</dd>
            <dd className="text-xs text-ink-3">Synced cost events, last {days} UTC days</dd>
          </div>
          <div>
            <dt className="kicker">Models used</dt>
            <dd className="num mt-1 text-xl font-semibold text-ink">{formatNumber(data.unique_models)}</dd>
          </div>
        </dl>
      </div>

      <div className="grid grid-cols-1 gap-6 lg:grid-cols-5">
        <div className="card p-5 lg:col-span-3">
          <SectionTitle title="User spend per UTC day" note="Model plus web search, what users paid their providers" />
          <TrendChart
            label="BYOK user spend per UTC day"
            height={210}
            format={(v) => formatUsd(v)}
            axisFormat={(v) => `$${v}`}
            labels={data.daily_cost.map((row) => formatUtcDate(row.date))}
            ticks={data.daily_cost.map((row) => formatUtcDay(row.date))}
            series={[{ key: 'total', label: 'Spend', color: 'byok', area: true, values: data.daily_cost.map((row) => row.cost + row.search_cost) }]}
          />
        </div>
        <div className="card p-5 lg:col-span-2">
          <SectionTitle title="Spend by model" note="Top 15 by total" />
          {byModel.length === 0 ? <EmptyState title="No models used" compact /> : (
            <ol className="space-y-2.5">
              {byModel.map((row) => (
                <li key={row.model}>
                  <div className="flex items-baseline justify-between gap-3 text-xs">
                    <span className="truncate font-mono text-ink">{row.model}</span>
                    <span className="num shrink-0 font-semibold text-ink">{formatUsd(row.total)}</span>
                  </div>
                  <div className="mt-1 flex items-center gap-2">
                    <span className="h-1.5 flex-1 overflow-hidden rounded-full bg-byok/10" aria-hidden="true">
                      <span className="viz-mark block h-full rounded-full" style={{ width: `${pct(row.total, modelMax)}%`, background: tokenColor('byok') }} />
                    </span>
                    <span className="num w-12 text-right text-[11px] text-ink-3">{formatRatio(row.total, total)}</span>
                  </div>
                </li>
              ))}
            </ol>
          )}
        </div>
      </div>

      <div className="card relative overflow-x-auto">
        <table className="ledger">
          <caption className="px-4 pt-4 text-left text-sm font-semibold text-ink">Top 25 users by spend</caption>
          <thead>
            <tr>
              <th scope="col">User</th>
              <th scope="col">Model</th>
              <th scope="col">Web search</th>
              <th scope="col">Total</th>
              <th scope="col"><span className="sr-only">Share of top spender</span></th>
              <th scope="col">Requests</th>
            </tr>
          </thead>
          <tbody>
            {data.by_user.map((row) => (
              <tr key={row.user_id}>
                <td>
                  <Link href={`/dashboard/users/${row.user_id}`} className="link font-mono text-xs">
                    {row.user_id}
                  </Link>
                </td>
                <td>{formatUsd(row.cost, 4)}</td>
                <td>{formatUsd(row.search_cost, 4)}</td>
                <td className="font-semibold text-ink">{formatUsd(row.cost + row.search_cost, 4)}</td>
                <td className="w-28"><InlineBar value={row.cost + row.search_cost} max={userMax} color="byok" /></td>
                <td>{formatNumber(row.events)}</td>
              </tr>
            ))}
            {data.by_user.length === 0 ? (
              <tr><td colSpan={6} className="py-8 text-center text-ink-3">No synced cost events in this window</td></tr>
            ) : null}
          </tbody>
        </table>
      </div>
      <p className="text-xs text-ink-3">
        Window: {formatUtcDate(data.daily_cost[0]?.date ?? null)} onward, whole UTC days.
      </p>
    </div>
  );
}
