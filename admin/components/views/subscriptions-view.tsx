// SPDX-License-Identifier: MIT
import Link from 'next/link';
import { ArrowRight, FileWarning } from 'lucide-react';
import Badge from '@/components/badge';
import KeyCountTable from '@/components/key-count-table';
import EmptyState from '@/components/ui/empty-state';
import SectionTitle from '@/components/ui/section-title';
import { maxOf, pct, rampAlpha, tokenColor } from '@/components/viz/scale';
import type { RevenueHealth, SubscriptionBucket, SubscriptionRow, SubscriptionSummary } from '@/lib/api/admin-data';
import { SUBSCRIPTION_BUCKETS } from '@/lib/api/admin-data';
import { formatDateTime, formatNumber, formatPercent, formatRatio, formatUtcDate } from '@/lib/utils/format';

export const BUCKET_LABELS: Record<SubscriptionBucket, string> = {
  paying: 'Paying',
  grace: 'Grace period',
  trial: 'Trial',
  promo: 'Promo',
  free: 'Free',
};

export const BUCKET_HELP: Record<SubscriptionBucket, string> = {
  paying: 'Verified production RevenueCat billing on an allowlisted plan, not expired.',
  grace: 'Lapsed billing or promo within the 7-day sync grace window.',
  trial: 'Active app trial.',
  promo: 'Active promo grant (no expiry, or expiry in the future).',
  free: 'Every other account, including accounts with no subscription row and sandbox or stale Pro rows.',
};

// Categorical slots in validated order; "free" is the neutral remainder.
export const BUCKET_COLORS: Record<SubscriptionBucket, string> = {
  paying: 's1',
  grace: 's2',
  trial: 's3',
  promo: 's4',
  free: 'ink-3',
};

const BUCKET_BADGE: Record<SubscriptionBucket, 'green' | 'yellow' | 'blue' | 'gray' | 'red'> = {
  paying: 'blue',
  grace: 'red',
  trial: 'green',
  promo: 'yellow',
  free: 'gray',
};

export function BucketBadge({ bucket }: { bucket: SubscriptionBucket }) {
  return <Badge variant={BUCKET_BADGE[bucket]}>{BUCKET_LABELS[bucket]}</Badge>;
}

const PRO_BUCKETS = SUBSCRIPTION_BUCKETS.filter((bucket) => bucket !== 'free');

// The whole population in one ribbon, and a lens that magnifies the small
// slice with Pro access, which a single bar would render as a sliver.
function PopulationLens({ data }: { data: SubscriptionSummary }) {
  const proTotal = PRO_BUCKETS.reduce((sum, bucket) => sum + data.buckets[bucket], 0);
  const proShare = data.total_users > 0 ? proTotal / data.total_users : 0;
  const lensEdge = Math.max(proShare * 100, 1.5);
  const segment = (bucket: SubscriptionBucket, total: number) => (
    <div
      key={bucket}
      className="viz-mark h-full first:rounded-l-md last:rounded-r-md"
      style={{ flexGrow: data.buckets[bucket], flexBasis: 0, minWidth: data.buckets[bucket] > 0 ? 3 : 0, background: tokenColor(BUCKET_COLORS[bucket], bucket === 'free' ? 0.28 : 1) }}
      title={`${BUCKET_LABELS[bucket]}: ${formatNumber(data.buckets[bucket])} (${formatRatio(data.buckets[bucket], total)})`}
    />
  );
  return (
    <div aria-hidden="true">
      <div className="flex h-5 w-full gap-[2px]">
        {total(data) === 0 ? <div className="h-full w-full rounded-md bg-sunk" /> : SUBSCRIPTION_BUCKETS.filter((b) => data.buckets[b] > 0).map((b) => segment(b, data.total_users))}
      </div>
      <svg viewBox="0 0 100 30" preserveAspectRatio="none" className="h-10 w-full">
        <polygon points={`0,0 ${lensEdge},0 100,30 0,30`} fill="rgb(var(--signal) / 0.07)" />
        <line x1={lensEdge} y1="0" x2="100" y2="30" stroke="rgb(var(--line-strong))" strokeWidth="1" vectorEffect="non-scaling-stroke" />
        <line x1="0" y1="0" x2="0" y2="30" stroke="rgb(var(--line-strong))" strokeWidth="1" vectorEffect="non-scaling-stroke" />
      </svg>
      <div className="flex h-9 w-full gap-[2px]">
        {proTotal === 0 ? <div className="h-full w-full rounded-md bg-sunk" /> : PRO_BUCKETS.filter((b) => data.buckets[b] > 0).map((b) => segment(b, proTotal))}
      </div>
    </div>
  );
}

function total(data: SubscriptionSummary): number {
  return data.total_users;
}

export function SubscriptionSummaryView({ data }: { data: SubscriptionSummary }) {
  const proTotal = PRO_BUCKETS.reduce((sum, bucket) => sum + data.buckets[bucket], 0);
  return (
    <div className="space-y-8">
      <div className="card p-6 md:p-8">
        <div className="mb-5 flex flex-wrap items-end justify-between gap-4">
          <dl className="flex items-baseline gap-3">
            <dt className="kicker order-2">All accounts</dt>
            <dd className="order-1 text-5xl font-semibold tracking-tight text-ink">{formatNumber(data.total_users)}</dd>
          </dl>
          <p className="text-sm text-ink-2">
            <span className="num font-semibold text-ink">{formatNumber(proTotal)}</span> with Pro access, magnified below
            <span className="num text-ink-3"> ({formatRatio(proTotal, data.total_users)})</span>
          </p>
        </div>
        <PopulationLens data={data} />
        <dl className="mt-8 grid grid-cols-1 gap-x-8 gap-y-5 sm:grid-cols-2 lg:grid-cols-5">
          {SUBSCRIPTION_BUCKETS.map((bucket) => (
            <div key={bucket} className="border-t-2 pt-3" style={{ borderColor: tokenColor(BUCKET_COLORS[bucket], bucket === 'free' ? 0.5 : 1) }}>
              <dt className="text-sm font-medium text-ink">{BUCKET_LABELS[bucket]}</dt>
              <dd className="mt-1 flex items-baseline gap-2">
                <span className="num text-2xl font-semibold text-ink">{formatNumber(data.buckets[bucket])}</span>
                <span className="num text-xs text-ink-3">{formatRatio(data.buckets[bucket], data.total_users)} of accounts</span>
              </dd>
              <dd className="mt-1.5 text-xs leading-relaxed text-ink-3">{BUCKET_HELP[bucket]}</dd>
            </div>
          ))}
        </dl>
      </div>

      <div className="grid grid-cols-1 gap-8 md:grid-cols-3">
        <KeyCountTable title="Paying by plan" keyLabel="Plan" rows={data.paying_by_plan} emptyText="No paying accounts" />
        <KeyCountTable title="Paying by store" keyLabel="Store" rows={data.paying_by_store} emptyText="No paying accounts" />
        <KeyCountTable title="Paying by status" keyLabel="Status" rows={data.paying_by_status} emptyText="No paying accounts" />
      </div>

      <aside className="flex gap-3 rounded-xl border border-dashed border-line-strong p-4" aria-label="Data integrity notes">
        <FileWarning className="mt-0.5 h-4 w-4 shrink-0 text-warn-ink" aria-hidden="true" />
        <p className="text-xs leading-relaxed text-ink-2">
          Buckets follow the server&apos;s sync entitlement check, so they always add up to all accounts.{' '}
          {data.unverified_pro_rows} row(s) are marked Pro without verified paid billing
          ({data.sandbox_rows} sandbox); {data.orphan_subscription_rows} subscription row(s) have no account.
          Apple BYOK free sync is {data.apple_byok_free_sync ? 'ON' : 'off'} (applies per request, not per account).
        </p>
      </aside>
    </div>
  );
}

function initials(email: string | null, id: string): string {
  const source = email ?? id;
  const [name] = source.split('@');
  const parts = name.split(/[._-]+/).filter(Boolean);
  return ((parts[0]?.[0] ?? '?') + (parts[1]?.[0] ?? '')).toUpperCase();
}

export function Monogram({ email, id, bucket, large = false }: { email: string | null; id: string; bucket: SubscriptionBucket; large?: boolean }) {
  return (
    <span
      aria-hidden="true"
      className={`inline-flex shrink-0 items-center justify-center rounded-full font-mono font-semibold ${large ? 'h-16 w-16 text-lg' : 'h-8 w-8 text-[11px]'}`}
      style={{ background: tokenColor(BUCKET_COLORS[bucket], bucket === 'free' ? 0.14 : 0.18), color: `rgb(var(--ink))` }}
    >
      {initials(email, id)}
    </span>
  );
}

function entitlementEnd(row: SubscriptionRow, asOf: string): string {
  switch (row.bucket) {
    case 'paying':
      return row.expires_at ? formatDateTime(row.expires_at) : '—';
    case 'promo':
      return row.promo_expires_at ? formatDateTime(row.promo_expires_at) : 'no expiry';
    case 'trial':
      return row.trial_expires_at ? formatDateTime(row.trial_expires_at) : '—';
    case 'free':
      return '—';
    case 'grace': {
      const now = Date.parse(asOf);
      const graceMs = 7 * 86_400_000;
      const paid = row.expires_at ? Date.parse(row.expires_at) : NaN;
      const promo = row.promo_expires_at ? Date.parse(row.promo_expires_at) : NaN;
      const deadlines = new Set<number>();
      if (paid <= now && paid + graceMs > now) deadlines.add(paid + graceMs);
      if (promo + graceMs > now) deadlines.add(promo + graceMs);
      // The bucket guarantees grace eligibility, but the list omits billing
      // verification and the promo flag. Distinct viable deadlines are ambiguous.
      return deadlines.size === 1
        ? formatDateTime(new Date([...deadlines][0]).toISOString())
        : '—';
    }
  }
}

export function SubscriptionRowsView({ data }: { data: SubscriptionSummary }) {
  if (data.rows.length === 0) return <EmptyState title="No accounts in this bucket" />;
  return (
    <div className="card relative overflow-x-auto">
      <table className="ledger">
        <caption className="sr-only">Accounts and their entitlement</caption>
        <thead>
          <tr>
            <th scope="col">Account</th>
            <th scope="col">Bucket</th>
            <th scope="col">Plan / status</th>
            <th scope="col">Store</th>
            <th scope="col">Renews</th>
            <th scope="col">Ends</th>
            <th scope="col">Updated</th>
          </tr>
        </thead>
        <tbody>
          {data.rows.map((row) => (
            <tr key={row.user_id}>
              <td>
                <span className="flex items-center gap-3">
                  <Monogram email={row.email} id={row.user_id} bucket={row.bucket} />
                  <Link href={`/dashboard/users/${row.user_id}`} className="link truncate">
                    {row.email ?? row.user_id}
                  </Link>
                </span>
              </td>
              <td><BucketBadge bucket={row.bucket} /></td>
              <td className="whitespace-nowrap font-mono text-xs">
                {[row.plan_id, row.status, row.environment && row.environment !== 'production' ? row.environment : null]
                  .filter(Boolean).join(' · ') || '—'}
                {row.promo_reason ? ` · promo: ${row.promo_reason}` : ''}
              </td>
              <td className="text-xs">{row.store ?? '—'}</td>
              <td className="text-xs">
                {row.auto_renew_enabled === null ? '—' : row.auto_renew_enabled ? 'Yes' : 'No'}
              </td>
              <td className="whitespace-nowrap text-xs">
                {entitlementEnd(row, data.as_of)}
              </td>
              <td className="whitespace-nowrap text-xs text-ink-3">{formatDateTime(row.updated_at)}</td>
            </tr>
          ))}
        </tbody>
      </table>
    </div>
  );
}

// At-risk renewals on a countdown axis: today on the left, the risk horizon
// on the right; each account sits where its paid period ends.
function RenewalRunway({ data, now }: { data: RevenueHealth; now: number }) {
  const horizon = data.at_risk.risk_days;
  const rows = data.at_risk.rows.map((row) => ({
    ...row,
    days: row.expires_at ? Math.max(0, (Date.parse(row.expires_at) - now) / 86_400_000) : null,
  }));
  return (
    <div>
      <div className="relative mb-2 h-px bg-line-strong" aria-hidden="true">
        {Array.from({ length: horizon + 1 }, (_, day) => (
          <span key={day} className={`absolute -top-1 w-px ${day % 7 === 0 ? 'h-3 bg-ink-3' : 'h-2 bg-line-strong'}`} style={{ left: `${(day / horizon) * 100}%` }} />
        ))}
      </div>
      <div className="relative mb-6 h-4 text-[11px] text-ink-3" aria-hidden="true">
        <span className="absolute left-0">today</span>
        {horizon >= 14 ? <span className="absolute -translate-x-1/2" style={{ left: `${(7 / horizon) * 100}%` }}>+7d</span> : null}
        <span className="absolute right-0">+{horizon}d</span>
      </div>
      <ol className="space-y-3">
        {rows.map((row) => {
          const at = row.days === null ? 0 : pct(row.days, horizon);
          return (
            <li key={row.user_id}>
              <div className="relative h-3" aria-hidden="true">
                <span className="absolute inset-y-0 left-0 rounded-full bg-crit/[0.08]" style={{ width: `${at}%` }} />
                <span className="absolute top-1/2 h-3 w-3 -translate-x-1/2 -translate-y-1/2 rounded-full bg-crit ring-2 ring-surface" style={{ left: `${at}%` }} />
              </div>
              <p className="mt-1 flex flex-wrap items-baseline gap-x-2 text-xs" style={{ paddingLeft: `max(0px, min(${at}%, calc(100% - 22rem)))` }}>
                <span className="num font-semibold text-crit-ink">{row.days === null ? 'no end date' : `${row.days < 1 ? '<1' : Math.floor(row.days)}d`}</span>
                <Link href={`/dashboard/users/${row.user_id}`} className="link font-medium">{row.email ?? row.user_id}</Link>
                <span className="text-ink-3">{row.plan_id ?? '—'} · {row.status ?? '—'} · auto-renew {row.auto_renew_enabled === null ? '—' : row.auto_renew_enabled ? 'On' : 'Off'}</span>
              </p>
            </li>
          );
        })}
      </ol>
    </div>
  );
}

function WebhookMatrix({ rows }: { rows: RevenueHealth['webhook_totals'] }) {
  if (rows.length === 0) return <EmptyState title="No webhook events in this window" compact />;
  const types = Array.from(new Set(rows.map((row) => row.event_type)));
  const outcomes = Array.from(new Set(rows.map((row) => row.outcome))).sort();
  const max = maxOf(rows.map((row) => row.count));
  const count = (type: string, outcome: string) => rows.find((row) => row.event_type === type && row.outcome === outcome)?.count ?? 0;
  const tone = (outcome: string) => (outcome === 'failed' || outcome === 'error' ? 'crit' : outcome === 'applied' ? 's1' : 'ink-3');
  return (
    <div className="relative overflow-x-auto">
      <table className="w-full border-separate border-spacing-[3px] text-sm">
        <caption className="sr-only">RevenueCat webhook events in window (by type and processing outcome)</caption>
        <thead>
          <tr>
            <th scope="col" className="kicker pb-1 text-left font-normal">Event type</th>
            {outcomes.map((outcome) => <th key={outcome} scope="col" className="kicker pb-1 text-center font-normal">{outcome}</th>)}
          </tr>
        </thead>
        <tbody>
          {types.map((type) => (
            <tr key={type}>
              <th scope="row" className="pr-3 text-left font-mono text-xs font-normal text-ink">{type}</th>
              {outcomes.map((outcome) => {
                const value = count(type, outcome);
                const alpha = value === 0 ? 0 : rampAlpha(value / max);
                return (
                  <td key={outcome} className="num h-9 min-w-16 rounded-md text-center text-xs font-semibold"
                    style={{ background: value === 0 ? 'rgb(var(--sunk))' : tokenColor(tone(outcome), alpha), color: value === 0 ? 'rgb(var(--ink-3))' : undefined }}>
                    {value === 0 ? '·' : formatNumber(value)}
                  </td>
                );
              })}
            </tr>
          ))}
        </tbody>
      </table>
    </div>
  );
}

export function RevenueHealthView({ data, now }: { data: RevenueHealth; now: number }) {
  const { churn, trials } = data;
  return (
    <div className="space-y-8">
      <p className="text-xs text-ink-3">
        Counts only: prices are not stored, so nothing here is a revenue amount. Window:{' '}
        {formatUtcDate(data.window.start_date)} – {formatUtcDate(data.window.end_date_exclusive)} (exclusive, UTC).
      </p>

      <div className="grid grid-cols-1 gap-6 lg:grid-cols-2">
        <div className="card p-6">
          <p className="kicker">Churn</p>
          <p className="mt-3 text-[15px] leading-relaxed text-ink-2">
            <span className="text-4xl font-semibold tracking-tight text-ink">{formatNumber(churn.churned_in_window)}</span>{' '}
            churned in the window, <span className="num font-semibold text-ink">{formatPercent(churn.churn_rate)}</span> of paying + churned.
            <span className="mt-1 block text-xs text-ink-3">{formatNumber(churn.paying_now)} paying now.</span>
          </p>
        </div>
        <div className="card p-6">
          <p className="kicker">Trials</p>
          <div className="mt-3 flex flex-wrap items-center gap-3">
            <span className="text-4xl font-semibold tracking-tight text-ink">{formatNumber(trials.started_in_window)}</span>
            <span className="text-sm text-ink-2">started</span>
            <ArrowRight className="h-5 w-5 text-ink-3" aria-hidden="true" />
            <span className="text-4xl font-semibold tracking-tight text-signal-ink">{formatNumber(trials.converted)}</span>
            <span className="text-sm text-ink-2">paid</span>
          </div>
          <p className="mt-1 text-xs text-ink-3">
            {formatRatio(trials.converted, trials.started_in_window)} of trials started · {formatNumber(trials.still_trialing)} still trialing
          </p>
        </div>
      </div>

      <div className="card p-6">
        <SectionTitle
          title={`Renewal runway · next ${data.at_risk.risk_days} days`}
          note={`${formatNumber(data.at_risk.total)} paying account(s) will not renew on their own`}
        />
        {data.at_risk.rows.length === 0 ? <EmptyState title="No renewals at risk" compact /> : <RenewalRunway data={data} now={now} />}
      </div>

      <div className="card p-6">
        <SectionTitle title="RevenueCat webhooks" note="Events in the window by type and processing outcome" />
        <WebhookMatrix rows={data.webhook_totals} />
      </div>
    </div>
  );
}
