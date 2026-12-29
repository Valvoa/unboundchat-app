// SPDX-License-Identifier: MIT
'use client';

import Masthead from '@/components/ui/masthead';
import QueryBlock from '@/components/ui/query-block';
import { StatCardSkeleton } from '@/components/loading-skeleton';
import {
  AccountsInstrument,
  LedgerStrip,
  ReachInstrument,
  SpendInstrument,
  TodayFigure,
  WatchBoard,
  buildChecks,
} from '@/components/views/overview-view';
import {
  readErrorAnalytics,
  readFreeTierSummary,
  readGrowth,
  readOpsHealth,
  readRevenueHealth,
  readSubscriptionSummary,
  readUserPage,
} from '@/lib/api/admin-data';
import { readAggregateStats, readDeviceAnalytics } from '@/lib/api/analytics';
import { currentQueryData, useAdminQuery } from '@/lib/hooks/use-admin-query';

function asOfLabel(iso: string | undefined): string | null {
  if (!iso) return null;
  const date = new Date(iso);
  if (Number.isNaN(date.getTime())) return null;
  return `${date.toLocaleDateString('en-GB', { weekday: 'short', day: 'numeric', month: 'short', timeZone: 'UTC' })}, ${date.toISOString().slice(11, 16)} UTC`;
}

// Every source loads on its own: a failing one turns its own check to
// "unknown" and shows its own retry, never blanking the rest of the page.
export default function OverviewPage() {
  const devices = useAdminQuery('/api/supabase/device-stats', readDeviceAnalytics);
  const stats = useAdminQuery('/api/supabase/aggregate-stats', readAggregateStats);
  const growth = useAdminQuery('/api/supabase/growth?days=30&weeks=4', readGrowth);
  const freeTier = useAdminQuery('/api/supabase/free-tier?days=14', readFreeTierSummary);
  const errors = useAdminQuery('/api/supabase/errors?days=7', readErrorAnalytics);
  const health = useAdminQuery('/api/supabase/ops-health?days=14&staleDays=14', readOpsHealth);
  const revenue = useAdminQuery('/api/supabase/revenue-health?days=30&riskDays=14', readRevenueHealth);
  const subscriptions = useAdminQuery('/api/supabase/subscriptions?limit=1&offset=0', readSubscriptionSummary);
  const activeCustomers = useAdminQuery('/api/supabase/users?bucket=paying&recency=7d&limit=1', readUserPage);
  const quietCustomers = useAdminQuery('/api/supabase/users?bucket=paying&recency=dormant&limit=1', readUserPage);

  const checkSources = [
    { label: 'costs', query: freeTier },
    { label: 'error rates', query: errors },
    { label: 'sync health', query: health },
    { label: 'revenue health', query: revenue },
    { label: 'subscriptions', query: subscriptions },
    { label: 'customer activity', query: quietCustomers },
  ];
  const settled = checkSources.every((source) => !source.query.loading);
  const checks = buildChecks({
    freeTier: currentQueryData(freeTier),
    errors: currentQueryData(errors),
    health: currentQueryData(health),
    revenue: currentQueryData(revenue),
    subscriptions: currentQueryData(subscriptions),
    quietCustomers: currentQueryData(quietCustomers)?.total ?? null,
  });
  const failed = checkSources.filter((source) => source.query.error);

  return (
    <div>
      <Masthead
        section="Pulse"
        title="Overview"
        lede="Is everything OK, and what needs you? The watch reads costs, errors, sync and billing; the instruments below say how the product is doing today."
      />

      <div className="grid grid-cols-1 gap-6 lg:grid-cols-12">
        <div className="lg:col-span-7">
          <WatchBoard checks={checks} settled={settled} asOf={asOfLabel(currentQueryData(health)?.as_of ?? currentQueryData(subscriptions)?.as_of)} />
          {failed.length > 0 ? (
            <div className="mt-3 flex flex-wrap items-center gap-3 text-xs text-ink-2" role="status">
              <span>
                {failed.length} source{failed.length > 1 ? 's' : ''} failed to load:{' '}
                {failed.map((source) => source.label).join(', ')}.
              </span>
              <button
                type="button"
                onClick={() => failed.forEach((source) => source.query.reload())}
                className="btn-quiet min-h-8 px-2.5 text-xs"
              >
                Retry {failed.length > 1 ? 'all' : ''}
              </button>
            </div>
          ) : null}
        </div>
        <div className="card p-6 lg:col-span-5">
          <QueryBlock query={growth} label="activity" className="h-full" skeleton={<div className="space-y-4"><StatCardSkeleton /><div className="skeleton h-20" /></div>}>
            {(data) => <TodayFigure growth={data} devices={devices.data} />}
          </QueryBlock>
        </div>
      </div>

      <div className="mt-6 grid grid-cols-1 gap-6 md:grid-cols-3">
        <div className="card p-6">
          <QueryBlock query={freeTier} label="free-tier spend" skeleton={<div className="skeleton mx-auto h-44 w-44 rounded-full" />}>
            {(data) => <SpendInstrument data={data} />}
          </QueryBlock>
        </div>
        <div className="card p-6">
          <QueryBlock query={subscriptions} label="accounts" skeleton={<StatCardSkeleton />}>
            {(data) => (
              <AccountsInstrument
                data={data}
                customers={activeCustomers.data && quietCustomers.data
                  ? { active7d: activeCustomers.data.total, quiet: quietCustomers.data.total }
                  : null}
              />
            )}
          </QueryBlock>
        </div>
        <div className="card p-6">
          <QueryBlock query={devices} label="device reach" skeleton={<StatCardSkeleton />}>
            {(data) => <ReachInstrument data={data} />}
          </QueryBlock>
        </div>
      </div>

      <section className="mt-10" aria-labelledby="ledger-title">
        <h2 id="ledger-title" className="mb-3 font-display text-[1.7rem] text-ink">Synced library</h2>
        <QueryBlock query={stats} label="registered-user totals" compactError={false} skeleton={<div className="skeleton h-24" />}>
          {(data) => <LedgerStrip stats={data} />}
        </QueryBlock>
      </section>
    </div>
  );
}
