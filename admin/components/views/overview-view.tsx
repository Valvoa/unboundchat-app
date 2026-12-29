// SPDX-License-Identifier: MIT
import Link from 'next/link';
import { ArrowUpRight, ChevronRight } from 'lucide-react';
import { StatusIcon, StatusPill, TONE_TOKEN, type Tone } from '@/components/ui/status';
import { ArcGauge, Meter, ShareBar, Sparkline } from '@/components/viz/marks';
import { BUCKET_COLORS, BUCKET_LABELS } from '@/components/views/subscriptions-view';
import type {
  ErrorAnalytics,
  FreeTierSummary,
  Growth,
  OpsHealth,
  RevenueHealth,
  SubscriptionSummary,
} from '@/lib/api/admin-data';
import { SUBSCRIPTION_BUCKETS } from '@/lib/api/admin-data';
import type { AggregateStats, DeviceStats } from '@/lib/api/analytics';
import {
  formatBytes,
  formatNumber,
  formatPercent,
  formatRatio,
  formatUsd,
  formatUtcDay,
} from '@/lib/utils/format';

/* ------------------------------ the watch ----------------------------- */

export interface Check {
  id: string;
  tone: Tone;
  title: string;
  detail: string;
  value: string;
  href: string;
}

export interface CheckSources {
  freeTier: FreeTierSummary | null;
  errors: ErrorAnalytics | null;
  health: OpsHealth | null;
  revenue: RevenueHealth | null;
  subscriptions: SubscriptionSummary | null;
  /** Paying accounts last used 30+ days ago (null when not loaded). */
  quietCustomers?: number | null;
}

const SEVERITY: Record<Tone, number> = { crit: 0, warn: 1, unknown: 2, info: 3, ok: 4 };

// Turns the raw sources into the owner's checklist. A source that has not
// loaded (or failed) yields an "unknown" check rather than a silent pass.
export function buildChecks(sources: CheckSources): Check[] {
  const checks: Check[] = [];
  const { freeTier, errors, health, revenue, subscriptions } = sources;

  if (freeTier) {
    const days = freeTier.daily.map((day) => ({ ...day, spend: day.estimated_cost_usd + day.reserved_cost_usd }));
    const today = days[days.length - 1];
    const ratio = today ? today.spend / freeTier.caps.daily_cost_usd : 0;
    checks.push({
      id: 'spend',
      tone: ratio >= 0.9 ? 'crit' : ratio >= 0.6 ? 'warn' : 'ok',
      title: 'Free-tier spend today',
      detail: today
        ? `${formatUsd(today.spend)} of the ${formatUsd(freeTier.caps.daily_cost_usd)} daily cap · ${formatNumber(today.requests)} requests`
        : 'No spend recorded today',
      value: formatPercent(ratio, 0),
      href: '/dashboard/costs',
    });
    const capDays = days.filter((day) => day.spend >= freeTier.caps.daily_cost_usd
      || day.requests >= freeTier.caps.daily_requests).length;
    checks.push({
      id: 'cap-days',
      tone: capDays > 0 ? 'warn' : 'ok',
      title: 'Days at a free-tier cap',
      detail: capDays > 0
        ? `Free users were turned away on ${capDays} of the last ${days.length} UTC days`
        : `No cap reached in the last ${days.length} UTC days`,
      value: String(capDays),
      href: '/dashboard/costs',
    });
    checks.push({
      id: 'stuck',
      tone: freeTier.stuck_reservations.count > 0 ? 'warn' : 'ok',
      title: 'Stuck reservations',
      detail: freeTier.stuck_reservations.count > 0
        ? `${formatUsd(freeTier.stuck_reservations.reserved_cost_usd, 3)} reserved over 15 minutes and never settled`
        : 'Every reservation settled',
      value: formatNumber(freeTier.stuck_reservations.count),
      href: '/dashboard/costs',
    });
  } else {
    for (const [id, title] of [['spend', 'Free-tier spend today'], ['cap-days', 'Days at a free-tier cap'], ['stuck', 'Stuck reservations']]) {
      checks.push({ id, tone: 'unknown', title, detail: 'Current cost data is unavailable', value: '—', href: '/dashboard/costs' });
    }
  }

  if (errors) {
    const measured = errors.by_version.filter((row) => row.active_devices >= 5
      && row.errors_per_1000_active_devices !== null);
    const worst = measured.reduce<(typeof measured)[number] | null>((top, row) =>
      top === null || (row.errors_per_1000_active_devices ?? 0) > (top.errors_per_1000_active_devices ?? 0) ? row : top, null);
    const rate = worst?.errors_per_1000_active_devices ?? 0;
    checks.push({
      id: 'errors',
      tone: rate >= 5000 ? 'crit' : rate >= 1000 ? 'warn' : 'ok',
      title: 'Error hotspot',
      detail: worst
        ? `${worst.app_version} on ${worst.platform}: ${formatNumber(worst.error_count)} errors across ${worst.active_devices} active devices (last ${errors.window.days} days)`
        : `No version with 5+ active devices reported errors in ${errors.window.days} days`,
      value: worst ? `${formatNumber(Math.round(rate))}/1k` : '0',
      href: '/dashboard/crashes',
    });
  } else {
    checks.push({ id: 'errors', tone: 'unknown', title: 'Error hotspot', detail: 'Error rates have not loaded', value: '—', href: '/dashboard/crashes' });
  }

  if (health) {
    const { sync, telemetry } = health;
    checks.push({
      id: 'stale-paying',
      tone: sync.stale_paying_users > 0 ? 'warn' : 'ok',
      title: 'Paying accounts not syncing',
      detail: sync.stale_paying_users > 0
        ? `${formatRatio(sync.stale_paying_users, sync.paying_users)} of paying accounts have not synced in ${sync.stale_days}+ days`
        : `Every paying account synced within ${sync.stale_days} days`,
      value: formatNumber(sync.stale_paying_users),
      href: '/dashboard/health',
    });
    checks.push({
      id: 'decrypt',
      tone: sync.profiles_with_failed_decryption > 0 ? 'warn' : 'ok',
      title: 'Failed decryptions',
      detail: sync.profiles_with_failed_decryption > 0
        ? `${formatNumber(sync.failed_decryption_attempts)} failed attempts across ${sync.profiles_with_failed_decryption} sync profiles`
        : 'No sync profile has failed to decrypt',
      value: formatNumber(sync.profiles_with_failed_decryption),
      href: '/dashboard/health',
    });
    const budget = telemetry.app_logs_budget_bytes;
    const measured = telemetry.app_logs_measured_bytes;
    const fill = budget && measured !== null ? measured / budget : null;
    checks.push({
      id: 'log-storage',
      tone: telemetry.capacity_guard_active ? 'crit' : fill !== null && fill >= 0.85 ? 'warn' : fill === null ? 'info' : 'ok',
      title: 'Log storage',
      detail: telemetry.capacity_guard_active
        ? 'The storage guard is active: new remote logs are being refused'
        : fill !== null
          ? `${formatBytes(measured ?? 0)} of the ${formatBytes(budget ?? 0)} budget`
          : 'No log storage budget recorded',
      value: fill !== null ? formatPercent(fill, 0) : '—',
      href: '/dashboard/health',
    });
    const capDays = telemetry.daily.filter((day) => day.global_admitted >= telemetry.global_daily_cap).length;
    checks.push({
      id: 'telemetry-cap',
      tone: capDays > 0 ? 'info' : 'ok',
      title: 'Telemetry at the global cap',
      detail: capDays > 0
        ? `Logs were dropped on ${capDays} of the last ${telemetry.daily.length} days, so charts undercount those days`
        : `Under the ${formatNumber(telemetry.global_daily_cap)}/day cap every day`,
      value: String(capDays),
      href: '/dashboard/health',
    });
  } else {
    for (const [id, title] of [['stale-paying', 'Paying accounts not syncing'], ['decrypt', 'Failed decryptions'], ['log-storage', 'Log storage'], ['telemetry-cap', 'Telemetry at the global cap']]) {
      checks.push({ id, tone: 'unknown', title, detail: 'Current sync and telemetry health is unavailable', value: '—', href: '/dashboard/health' });
    }
  }

  if (revenue) {
    checks.push({
      id: 'at-risk',
      tone: revenue.at_risk.total > 0 ? 'info' : 'ok',
      title: 'Renewals at risk',
      detail: revenue.at_risk.total > 0
        ? `Paying accounts that will not renew on their own in the next ${revenue.at_risk.risk_days} days`
        : `No paying account lapses in the next ${revenue.at_risk.risk_days} days`,
      value: formatNumber(revenue.at_risk.total),
      href: '/dashboard/subscriptions',
    });
  } else {
    checks.push({ id: 'at-risk', tone: 'unknown', title: 'Renewals at risk', detail: 'Current revenue health is unavailable', value: '—', href: '/dashboard/subscriptions' });
  }
  if (subscriptions) {
    checks.push({
      id: 'grace',
      tone: subscriptions.buckets.grace > 0 ? 'warn' : 'ok',
      title: 'Billing in grace',
      detail: subscriptions.buckets.grace > 0
        ? 'Lapsed billing still inside the 7-day sync grace window'
        : 'No lapsed billing',
      value: formatNumber(subscriptions.buckets.grace),
      href: '/dashboard/subscriptions',
    });
  } else {
    checks.push({ id: 'grace', tone: 'unknown', title: 'Billing in grace', detail: 'Current subscription health is unavailable', value: '—', href: '/dashboard/subscriptions' });
  }
  if (sources.quietCustomers !== undefined && sources.quietCustomers !== null) {
    checks.push({
      id: 'quiet-customers',
      tone: sources.quietCustomers > 0 ? 'warn' : 'ok',
      title: 'Paying customers gone quiet',
      detail: sources.quietCustomers > 0
        ? 'Paying accounts whose last app use was more than 30 UTC days ago'
        : 'Every paying account used the app in the last 30 days',
      value: formatNumber(sources.quietCustomers),
      href: '/dashboard/users?bucket=paying&recency=dormant',
    });
  } else {
    checks.push({ id: 'quiet-customers', tone: 'unknown', title: 'Paying customers gone quiet', detail: 'Current customer activity is unavailable', value: '—', href: '/dashboard/users?bucket=paying&recency=dormant' });
  }

  return checks.sort((a, b) => SEVERITY[a.tone] - SEVERITY[b.tone]);
}

function verdict(checks: Check[], settled: boolean): { headline: string; tone: Tone } {
  const attention = checks.filter((check) => check.tone === 'crit' || check.tone === 'warn');
  const crit = attention.some((check) => check.tone === 'crit');
  if (attention.length === 0) {
    if (!settled) return { headline: 'Taking readings…', tone: 'unknown' };
    return checks.some((check) => check.tone === 'unknown')
      ? { headline: 'Some readings are missing.', tone: 'unknown' }
      : { headline: 'All quiet.', tone: 'ok' };
  }
  const count = attention.length === 1 ? 'One thing needs' : `${attention.length} things need`;
  return { headline: `${count} a look.`, tone: crit ? 'crit' : 'warn' };
}

export function WatchBoard({ checks, settled, asOf }: { checks: Check[]; settled: boolean; asOf: string | null }) {
  const { headline, tone } = verdict(checks, settled);
  const attention = checks.filter((check) => check.tone === 'crit' || check.tone === 'warn' || check.tone === 'unknown');
  const notes = checks.filter((check) => check.tone === 'info');
  const passing = checks.filter((check) => check.tone === 'ok');
  return (
    <section aria-labelledby="watch-title" className="card relative overflow-hidden p-6 md:p-8">
      <div
        aria-hidden="true"
        className="pointer-events-none absolute -right-24 -top-24 h-64 w-64 rounded-full blur-3xl"
        style={{ background: `rgb(var(--${TONE_TOKEN[tone]}) / 0.14)` }}
      />
      <p className="kicker flex items-center gap-2">
        <span className={`h-2 w-2 rounded-full ${tone === 'ok' ? 'bg-ok' : tone === 'crit' ? 'bg-crit' : tone === 'warn' ? 'bg-warn' : 'bg-ink-3'} ${settled ? '' : 'animate-breathe'}`} aria-hidden="true" />
        The watch{asOf ? ` · as of ${asOf}` : ''}
      </p>
      <h2 id="watch-title" className="mt-3 font-display text-[2.6rem] leading-none text-ink md:text-[3.2rem]">
        {headline}
      </h2>
      <p className="mt-2 text-sm text-ink-3">
        {checks.length} checks across costs, errors, sync and billing · {passing.length} passing
        {notes.length > 0 ? ` · ${notes.length} to note` : ''}
      </p>

      {attention.length > 0 ? (
        <ul className="mt-6 divide-y divide-line border-y border-line">
          {attention.map((check) => (
            <li key={check.id}>
              <Link href={check.href} className="group -mx-2 flex items-center gap-4 rounded-lg px-2 py-3.5 transition-colors hover:bg-sunk/70">
                <StatusIcon tone={check.tone} className="h-5 w-5" />
                <span className="min-w-0 flex-1">
                  <span className="block text-sm font-semibold text-ink">{check.title}</span>
                  <span className="block text-xs leading-relaxed text-ink-3">{check.detail}</span>
                </span>
                <span className="num text-right text-lg font-semibold text-ink">{check.value}</span>
                <ChevronRight className="h-4 w-4 shrink-0 text-ink-3 transition-transform group-hover:translate-x-0.5" aria-hidden="true" />
              </Link>
            </li>
          ))}
        </ul>
      ) : null}

      {notes.length > 0 ? (
        <ul className="mt-5 flex flex-wrap gap-2" aria-label="Notes">
          {notes.map((check) => (
            <li key={check.id}>
              <Link href={check.href} title={check.detail} className="inline-flex rounded-full">
                <StatusPill tone="info">
                  <span className="text-ink-2">{check.title}</span>
                  <span className="num">{check.value}</span>
                </StatusPill>
              </Link>
            </li>
          ))}
        </ul>
      ) : null}

      {passing.length > 0 ? (
        <ul className={`${notes.length > 0 ? 'mt-2' : 'mt-5'} flex flex-wrap gap-2`} aria-label="Passing checks">
          {passing.map((check) => (
            <li key={check.id}>
              <Link href={check.href} title={check.detail} className="inline-flex rounded-full">
                <StatusPill tone="ok">
                  <span className="text-ink-2">{check.title}</span>
                  <span className="num text-ok-ink">{check.value}</span>
                </StatusPill>
              </Link>
            </li>
          ))}
        </ul>
      ) : null}
    </section>
  );
}

/* ------------------------------ instruments ---------------------------- */

export function TodayFigure({ growth, devices }: { growth: Growth; devices: DeviceStats | null }) {
  const latest = growth.engagement[growth.engagement.length - 1];
  const dau = growth.engagement.map((row) => row.dau);
  const previous = growth.engagement.length > 7 ? growth.engagement[growth.engagement.length - 8] : null;
  const delta = latest && previous ? latest.dau - previous.dau : null;
  return (
    <div className="flex h-full flex-col">
      <p className="kicker">Active today · UTC</p>
      <div className="mt-2 flex items-end gap-3">
        <span className="text-7xl font-semibold leading-[0.85] tracking-tight text-ink">
          {latest ? formatNumber(latest.dau) : '—'}
        </span>
        <span className="pb-1 text-sm leading-tight text-ink-2">
          devices
          <br />
          {delta !== null ? (
            <span className={delta >= 0 ? 'text-ok-ink' : 'text-crit-ink'}>
              {delta >= 0 ? '▲' : '▼'} {Math.abs(delta)} vs a week ago
            </span>
          ) : null}
        </span>
      </div>
      <div className="mt-6 flex min-h-0 flex-1 flex-col">
        <div className="min-h-0 flex-1">
          <Sparkline values={dau} label={`Daily active devices, last ${dau.length} UTC days`} height={110} fill />
        </div>
        <div className="mt-1.5 flex justify-between text-[11px] text-ink-3">
          <span>{growth.engagement[0] ? formatUtcDay(growth.engagement[0].date) : ''}</span>
          <span>{dau.length} days</span>
          <span>today</span>
        </div>
      </div>
      <dl className="mt-5 grid grid-cols-3 gap-3 border-t border-line pt-4">
        <div>
          <dt className="kicker">WAU</dt>
          <dd className="num mt-1 text-lg font-semibold text-ink">{latest ? formatNumber(latest.wau) : '—'}</dd>
        </div>
        <div>
          <dt className="kicker">MAU</dt>
          <dd className="num mt-1 text-lg font-semibold text-ink">{latest ? formatNumber(latest.mau) : '—'}</dd>
        </div>
        <div>
          <dt className="kicker">Stickiness</dt>
          <dd className="num mt-1 text-lg font-semibold text-ink">{formatPercent(latest?.stickiness, 0)}</dd>
        </div>
      </dl>
      {devices ? (
        <p className="mt-3 text-xs text-ink-3">
          <span className="num font-medium text-ink-2">{formatNumber(devices.new_installs_today)}</span> new installs today ·{' '}
          <span className="num font-medium text-ink-2">{formatNumber(devices.new_installs_week)}</span> this week
        </p>
      ) : null}
    </div>
  );
}

export function SpendInstrument({ data }: { data: FreeTierSummary }) {
  const days = data.daily.map((day) => day.estimated_cost_usd + day.reserved_cost_usd);
  const today = days[days.length - 1] ?? 0;
  const ratio = today / data.caps.daily_cost_usd;
  const tone = ratio >= 0.9 ? 'crit' : ratio >= 0.6 ? 'warn' : 'signal';
  const windowSpend = data.daily.reduce((sum, day) => sum + day.estimated_cost_usd, 0);
  return (
    <div>
      <p className="kicker">Your free-tier spend</p>
      <ArcGauge ratio={ratio} tone={tone} label={`Today ${formatUsd(today)} of a ${formatUsd(data.caps.daily_cost_usd)} daily cap`} size={210}>
        <span className="num text-4xl font-semibold tracking-tight text-ink">{formatUsd(today)}</span>
        <span className="mt-1 text-xs text-ink-3">of {formatUsd(data.caps.daily_cost_usd)} today</span>
        <span className="num mt-0.5 text-xs font-medium text-ink-2">{formatUsd(Math.max(0, data.caps.daily_cost_usd - today))} headroom</span>
      </ArcGauge>
      <p className="-mt-2 text-center text-xs text-ink-3">
        <span className="num font-medium text-ink-2">{formatUsd(windowSpend)}</span> over {data.window.days} days
      </p>
    </div>
  );
}

export interface CustomerSignal {
  /** Paying accounts with any app activity in the last 7 UTC days. */
  active7d: number;
  /** Paying accounts last used more than 30 UTC days ago. */
  quiet: number;
}

export function AccountsInstrument({ data, customers }: { data: SubscriptionSummary; customers?: CustomerSignal | null }) {
  const paid = data.buckets.paying;
  const pro = SUBSCRIPTION_BUCKETS.filter((bucket) => bucket !== 'free');
  const proTotal = pro.reduce((sum, bucket) => sum + data.buckets[bucket], 0);
  return (
    <div>
      <p className="kicker">Accounts</p>
      <div className="mt-2 flex items-baseline gap-2">
        <span className="text-5xl font-semibold tracking-tight text-ink">{formatNumber(paid)}</span>
        <span className="text-sm text-ink-2">paying</span>
        <span className="num ml-auto text-sm text-ink-3">of {formatNumber(data.total_users)}</span>
      </div>
      <p className="mt-4 text-xs text-ink-3">
        <span className="num font-medium text-ink-2">{formatNumber(proTotal)}</span> have Pro access ({formatRatio(proTotal, data.total_users)});{' '}
        <span className="num font-medium text-ink-2">{formatNumber(data.buckets.free)}</span> are free.
      </p>
      <div className="mt-3">
        <ShareBar
          label="Accounts with Pro access, by entitlement"
          total={proTotal}
          shares={pro.map((bucket) => ({
            key: bucket, label: BUCKET_LABELS[bucket], value: data.buckets[bucket], color: BUCKET_COLORS[bucket],
          }))}
        />
      </div>
      {customers ? (
        <div className="mt-5 border-t border-line pt-4">
          <p className="kicker">Active customers</p>
          <Link href="/dashboard/users?bucket=paying&recency=7d" className="group mt-1.5 flex items-baseline gap-2 rounded">
            <span className="num text-2xl font-semibold text-ink">{formatNumber(customers.active7d)}</span>
            <span className="text-xs text-ink-2">of {formatNumber(paid)} paying used the app in 7 days</span>
            <ArrowUpRight className="h-3.5 w-3.5 self-center text-ink-3 group-hover:text-ink" aria-hidden="true" />
          </Link>
          <div className="mt-2">
            <Meter ratio={paid > 0 ? customers.active7d / paid : 0} tone="ok" label="Paying accounts active in the last 7 days" />
          </div>
          {customers.quiet > 0 ? (
            <Link href="/dashboard/users?bucket=paying&recency=dormant" className="mt-2 inline-flex items-center gap-1 text-xs font-medium text-warn-ink hover:underline">
              {formatNumber(customers.quiet)} went quiet (30+ days) <ArrowUpRight className="h-3.5 w-3.5" aria-hidden="true" />
            </Link>
          ) : null}
        </div>
      ) : null}
      <Link href="/dashboard/subscriptions" className="mt-4 inline-flex items-center gap-1 text-xs font-medium text-signal-ink hover:underline">
        Revenue health <ArrowUpRight className="h-3.5 w-3.5" aria-hidden="true" />
      </Link>
    </div>
  );
}

export function ReachInstrument({ data }: { data: DeviceStats }) {
  const rungs = [
    { label: 'Ever seen', value: data.total_devices },
    { label: 'Active 30 days', value: data.active_devices_30d },
    { label: 'Active 7 days', value: data.active_devices_7d },
    { label: 'Active today', value: data.dau_today },
  ];
  return (
    <div>
      <p className="kicker">Device reach</p>
      <ol className="mt-4 space-y-3">
        {rungs.map((rung, i) => (
          <li key={rung.label}>
            <div className="mb-1 flex items-baseline justify-between text-xs">
              <span className="text-ink-2">{rung.label}</span>
              <span>
                <span className="num text-sm font-semibold text-ink">{formatNumber(rung.value)}</span>
                {i > 0 ? <span className="num ml-2 text-ink-3">{formatRatio(rung.value, data.total_devices)}</span> : null}
              </span>
            </div>
            <Meter ratio={data.total_devices > 0 ? rung.value / data.total_devices : 0} tone={i === 0 ? 'ink-3' : 's1'} label={`${rung.label} devices`} />
          </li>
        ))}
      </ol>
    </div>
  );
}

export function LedgerStrip({ stats }: { stats: AggregateStats }) {
  const entries = [
    { label: 'Accounts', value: formatNumber(stats.total_users), note: `${formatNumber(stats.users_with_data)} with a sync profile` },
    { label: 'Synced · 7 days', value: formatNumber(stats.active_users_7d), note: `${formatRatio(stats.active_users_7d, stats.total_users)} of accounts` },
    { label: 'Synced · 30 days', value: formatNumber(stats.active_users_30d), note: `${formatRatio(stats.active_users_30d, stats.total_users)} of accounts` },
    { label: 'Conversations', value: formatNumber(stats.total_conversations), note: 'synced, not deleted' },
    { label: 'Messages', value: formatNumber(stats.total_messages), note: `${(stats.total_messages / Math.max(stats.total_conversations, 1)).toFixed(1)} per conversation` },
    { label: 'Attachments', value: formatNumber(stats.total_attachments), note: 'synced files' },
    { label: 'Storage', value: formatBytes(stats.total_storage_bytes), note: `${formatBytes(stats.users_with_data > 0 ? stats.total_storage_bytes / stats.users_with_data : 0)} per sync profile` },
  ];
  return (
    <dl className="grid grid-cols-2 gap-px overflow-hidden rounded-card border border-line bg-line sm:grid-cols-4 xl:grid-cols-7">
      {entries.map((entry) => (
        <div key={entry.label} className="bg-surface px-4 py-4 last:col-span-2 xl:last:col-span-1">
          <dt className="kicker">{entry.label}</dt>
          <dd className="mt-1.5 text-2xl font-semibold tracking-tight text-ink">{entry.value}</dd>
          <dd className="mt-0.5 text-[11px] text-ink-3">{entry.note}</dd>
        </div>
      ))}
    </dl>
  );
}
