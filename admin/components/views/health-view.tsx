// SPDX-License-Identifier: MIT
'use client';

import Link from 'next/link';
import type { ReactNode } from 'react';
import ColumnChart from '@/components/viz/column-chart';
import { Meter, Ring } from '@/components/viz/marks';
import { pct, tokenColor } from '@/components/viz/scale';
import EmptyState from '@/components/ui/empty-state';
import SectionTitle from '@/components/ui/section-title';
import { StatusIcon, type Tone } from '@/components/ui/status';
import type { InactiveUser, OpsHealth } from '@/lib/api/admin-data';
import type { Page } from '@/lib/api/shape';
import { formatBytes, formatDateTime, formatNumber, formatPercent, formatRatio, formatUtcDate, formatUtcDay, timeAgo } from '@/lib/utils/format';

// A status board row: lamp, what it measures, the reading.
function Lamp({ tone, title, value, note }: { tone: Tone; title: string; value: ReactNode; note?: ReactNode }) {
  const glow = tone === 'crit' ? 'crit' : tone === 'warn' ? 'warn' : tone === 'ok' ? 'ok' : 'ink-3';
  return (
    <div className="flex items-start gap-4 py-4">
      <span className="relative mt-1 flex h-3 w-3 shrink-0" aria-hidden="true">
        {tone === 'crit' || tone === 'warn' ? <span className="absolute inset-0 animate-breathe rounded-full" style={{ background: tokenColor(glow, 0.5) }} /> : null}
        <span className="relative h-3 w-3 rounded-full ring-4" style={{ background: tokenColor(glow), ['--tw-ring-color' as string]: tokenColor(glow, 0.15) }} />
      </span>
      <dl className="grid min-w-0 flex-1 grid-cols-[1fr_auto] gap-x-4">
        <dt className="col-start-1 row-start-1 flex items-center gap-1.5 text-sm font-medium text-ink">
          {title}
          <StatusIcon tone={tone} className="h-3.5 w-3.5" />
        </dt>
        <dd className="num col-start-2 row-span-2 row-start-1 self-center text-2xl font-semibold tracking-tight text-ink">{value}</dd>
        {note ? <dd className="col-start-1 row-start-2 mt-0.5 text-xs text-ink-3">{note}</dd> : null}
      </dl>
    </div>
  );
}

export function SyncHealthView({ data }: { data: OpsHealth }) {
  const { sync } = data;
  const now = Date.parse(data.as_of);
  const oldest = sync.stale_rows.reduce((max, row) => Math.max(max, row.last_sync_at ? now - Date.parse(row.last_sync_at) : 0), 0);
  return (
    <div className="space-y-6">
      <div className="grid grid-cols-1 gap-6 lg:grid-cols-12">
        <div className="card flex flex-col items-center justify-center gap-4 p-6 sm:flex-row lg:col-span-5">
          <Ring ratio={sync.profiles > 0 ? sync.synced_7d / sync.profiles : 0} tone="s1" size={150}
            label={`${sync.synced_7d} of ${sync.profiles} sync profiles synced in the last 7 days`}>
            <span className="num text-3xl font-semibold text-ink">{formatRatio(sync.synced_7d, sync.profiles, 0)}</span>
            <span className="text-[11px] text-ink-3">synced 7d</span>
          </Ring>
          <dl>
            <dt className="kicker">Sync profiles</dt>
            <dd className="num mt-1 text-4xl font-semibold tracking-tight text-ink">{formatNumber(sync.profiles)}</dd>
            <dd className="mt-1 text-sm text-ink-2">{formatNumber(sync.synced_7d)} synced in the last 7 days</dd>
          </dl>
        </div>
        <div className="card divide-y divide-line px-6 lg:col-span-7">
          <Lamp
            tone={sync.profiles_with_failed_decryption > 0 ? 'warn' : 'ok'}
            title="Failed decryptions"
            value={formatNumber(sync.profiles_with_failed_decryption)}
            note={`profiles affected · ${formatNumber(sync.failed_decryption_attempts)} attempts total`}
          />
          <Lamp tone="ok" title="Paying accounts" value={formatNumber(sync.paying_users)} note="Verified paid billing, as of now" />
          <Lamp
            tone={sync.stale_paying_users > 0 ? 'warn' : 'ok'}
            title={`Paying, no sync in ${sync.stale_days}+ days`}
            value={formatNumber(sync.stale_paying_users)}
            note={`${formatRatio(sync.stale_paying_users, sync.paying_users)} of paying accounts`}
          />
        </div>
      </div>

      <div className="card p-5 md:p-6">
        <SectionTitle title="Paying accounts that stopped syncing" note="Oldest first, up to 50. The bar is time since the last sync." />
        {sync.stale_rows.length === 0 ? <EmptyState title="Every paying account synced recently" compact /> : (
          <table className="w-full text-sm">
            <caption className="sr-only">Paying accounts that stopped syncing (oldest first, up to 50)</caption>
            <thead className="sr-only"><tr><th scope="col">Account</th><th scope="col">Last sync</th></tr></thead>
            <tbody>
              {sync.stale_rows.map((row) => {
                const age = row.last_sync_at ? now - Date.parse(row.last_sync_at) : oldest;
                return (
                  <tr key={row.user_id} className="border-b border-line/70 last:border-0">
                    <td className="py-2.5 pr-4 sm:w-1/2">
                      <Link href={`/dashboard/users/${row.user_id}`} className="link">{row.email ?? row.user_id}</Link>
                    </td>
                    <td className="py-2.5">
                      <span className="flex items-center gap-3">
                        <span className="hidden h-1.5 flex-1 rounded-full bg-sunk sm:block" aria-hidden="true">
                          <span className="block h-full rounded-full" style={{ width: `${pct(age, oldest)}%`, background: tokenColor('warn') }} />
                        </span>
                        <span className="num ml-auto text-right text-xs text-ink-2 sm:w-44">{row.last_sync_at ? formatDateTime(row.last_sync_at) : 'Never'}</span>
                      </span>
                    </td>
                  </tr>
                );
              })}
            </tbody>
          </table>
        )}
      </div>
    </div>
  );
}

export function TelemetryHealthView({ data }: { data: OpsHealth }) {
  const { telemetry } = data;
  const capDays = telemetry.daily.filter((day) => day.global_admitted >= telemetry.global_daily_cap).length;
  const cappedDevices = telemetry.daily.reduce((sum, day) => sum + day.devices_at_cap, 0);
  const budget = telemetry.app_logs_budget_bytes;
  const measured = telemetry.app_logs_measured_bytes;
  const fill = budget !== null && measured !== null && budget > 0 ? measured / budget : null;
  const guardTone: Tone = telemetry.capacity_guard_active ? 'crit' : fill !== null && fill >= 0.85 ? 'warn' : 'ok';
  return (
    <div className="space-y-6">
      <p className="max-w-3xl text-xs leading-relaxed text-ink-3">
        Remote app logs are admitted up to {formatNumber(telemetry.global_daily_cap)} per UTC day overall and{' '}
        {formatNumber(telemetry.device_daily_cap)} per device. Logs past a cap are dropped, so charts elsewhere undercount on those days.
      </p>
      <div className="grid grid-cols-1 gap-6 lg:grid-cols-12">
        <div className={`card p-6 lg:col-span-4 ${guardTone === 'crit' ? 'border-crit/40' : ''}`}>
          <dl>
            <dt className="kicker">Storage guard</dt>
            <dd className="mt-2 flex items-center gap-2">
              <StatusIcon tone={guardTone} className="h-6 w-6" />
              <span className={`font-mono text-3xl font-semibold tracking-tight ${guardTone === 'crit' ? 'text-crit-ink' : 'text-ink'}`}>
                {telemetry.capacity_guard_active ? 'ACTIVE' : 'off'}
              </span>
            </dd>
            <dd className="mt-4">
              {fill !== null ? (
                <>
                  <Meter ratio={fill} tone={guardTone === 'ok' ? 's1' : guardTone} label="Log storage used of budget" height={8} />
                  <p className="num mt-2 text-xs text-ink-2">
                    {formatBytes(measured ?? 0)} of {formatBytes(budget ?? 0)} log budget · {formatPercent(fill, 0)}
                  </p>
                </>
              ) : <p className="text-xs text-ink-3">No log storage budget recorded</p>}
            </dd>
          </dl>
          <dl className="mt-6 grid grid-cols-2 gap-4 border-t border-line pt-4">
            <div>
              <dt className="text-xs text-ink-3">Days at the global cap</dt>
              <dd className="num mt-1 text-xl font-semibold text-ink">{capDays}</dd>
              <dd className="text-[11px] text-ink-3">of the last {telemetry.daily.length} UTC days</dd>
            </div>
            <div>
              <dt className="text-xs text-ink-3">Device-days at the device cap</dt>
              <dd className="num mt-1 text-xl font-semibold text-ink">{formatNumber(cappedDevices)}</dd>
            </div>
          </dl>
        </div>
        <div className="card p-5 md:p-6 lg:col-span-8">
          <SectionTitle title="Logs admitted per UTC day" note="Red columns hit the global cap; hover for devices reporting and at their cap." />
          <ColumnChart
            label="Telemetry logs admitted per UTC day against the global cap"
            valueLabel="Logs admitted"
            height={220}
            color="s3"
            axisFormat={(v) => formatNumber(v)}
            ceiling={{ value: telemetry.global_daily_cap, label: `global cap ${formatNumber(telemetry.global_daily_cap)}` }}
            columns={telemetry.daily.map((day) => ({
              label: formatUtcDate(day.date),
              tick: formatUtcDay(day.date),
              value: day.global_admitted,
              tone: day.global_admitted >= telemetry.global_daily_cap ? 'crit' : undefined,
              details: [
                { label: 'Share of cap', value: formatRatio(day.global_admitted, telemetry.global_daily_cap) },
                { label: 'Devices reporting', value: formatNumber(day.devices_reporting) },
                { label: 'Devices at cap', value: formatNumber(day.devices_at_cap) },
              ],
            }))}
          />
          <details className="group mt-4">
            <summary className="inline-flex min-h-9 cursor-pointer list-none items-center gap-2 text-xs font-medium text-signal-ink [&::-webkit-details-marker]:hidden">
              <span className="transition-transform group-open:rotate-90" aria-hidden="true">▸</span>
              Every day as a table
            </summary>
            <div className="mt-2 relative overflow-x-auto rounded-lg border border-line">
              <table className="ledger">
                <caption className="sr-only">Telemetry ingestion per UTC day</caption>
                <thead>
                  <tr>
                    <th scope="col">UTC day</th>
                    <th scope="col">Logs admitted</th>
                    <th scope="col">Share of global cap</th>
                    <th scope="col">Devices reporting</th>
                    <th scope="col">Devices at cap</th>
                  </tr>
                </thead>
                <tbody>
                  {[...telemetry.daily].reverse().map((day) => (
                    <tr key={day.date}>
                      <td className="text-ink">{formatUtcDate(day.date)}</td>
                      <td>{formatNumber(day.global_admitted)}</td>
                      <td>{formatRatio(day.global_admitted, telemetry.global_daily_cap)}</td>
                      <td>{formatNumber(day.devices_reporting)}</td>
                      <td>{formatNumber(day.devices_at_cap)}</td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </div>
          </details>
        </div>
      </div>
    </div>
  );
}

export function InactiveUsersView({ data, days }: { data: Page<InactiveUser>; days: number }) {
  if (data.rows.length === 0) return <EmptyState title="No inactive accounts" hint={`Every account synced or signed in within ${days} days.`} />;
  const maxDays = data.rows.reduce((max, row) => Math.max(max, row.days_inactive ?? 0), 0);
  return (
    <div className="card relative overflow-x-auto">
      <table className="ledger">
        <caption className="px-4 pt-4 text-left text-xs text-ink-3">
          Accounts with no sync (or, without sync, no account activity) for {days}+ days, longest inactive first
        </caption>
        <thead>
          <tr>
            <th scope="col">Account</th>
            <th scope="col">Days inactive</th>
            <th scope="col">Last sync</th>
            <th scope="col">Last sign-in</th>
            <th scope="col">Messages</th>
            <th scope="col">Storage</th>
          </tr>
        </thead>
        <tbody>
          {data.rows.map((row) => (
            <tr key={row.user_id}>
              <td>
                <Link href={`/dashboard/users/${row.user_id}`} className="link">
                  {row.email ?? row.user_id}
                </Link>
              </td>
              <td>
                <span className="flex items-center gap-2">
                  <span className="num w-10 font-semibold text-ink">{row.days_inactive ?? '—'}</span>
                  <span className="h-1 w-20 rounded-full bg-sunk" aria-hidden="true">
                    <span className="block h-full rounded-full bg-ink-3/60" style={{ width: `${pct(row.days_inactive ?? 0, maxDays)}%` }} />
                  </span>
                </span>
              </td>
              <td className="text-xs">{row.last_sync_at ? formatDateTime(row.last_sync_at) : 'Never'}</td>
              <td className="text-xs" title={formatDateTime(row.last_sign_in_at)}>{timeAgo(row.last_sign_in_at)}</td>
              <td>{formatNumber(row.message_count)}</td>
              <td>{formatBytes(row.storage_bytes)}</td>
            </tr>
          ))}
        </tbody>
      </table>
    </div>
  );
}
