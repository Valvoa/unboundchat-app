// SPDX-License-Identifier: MIT
'use client';

import { useState } from 'react';
import AsyncSection from '@/components/async-section';
import DateRangePicker from '@/components/date-range-picker';
import Pager from '@/components/pager';
import Masthead from '@/components/ui/masthead';
import { ChartSkeleton, TableSkeleton } from '@/components/loading-skeleton';
import {
  BUCKET_COLORS,
  BUCKET_LABELS,
  RevenueHealthView,
  SubscriptionRowsView,
  SubscriptionSummaryView,
} from '@/components/views/subscriptions-view';
import {
  SUBSCRIPTION_BUCKETS,
  type SubscriptionBucket,
  readRevenueHealth,
  readSubscriptionSummary,
} from '@/lib/api/admin-data';
import { useAdminQuery } from '@/lib/hooks/use-admin-query';
import { useNow } from '@/lib/hooks/use-now';
import { formatNumber } from '@/lib/utils/format';
import { tokenColor } from '@/components/viz/scale';

const PAGE_SIZE = 50;

export default function SubscriptionsPage() {
  const [bucket, setBucket] = useState<SubscriptionBucket | ''>('');
  const [offset, setOffset] = useState(0);
  const [days, setDays] = useState(30);
  const now = useNow();

  const params = new URLSearchParams({ limit: String(PAGE_SIZE), offset: String(offset) });
  if (bucket) params.set('bucket', bucket);
  const summary = useAdminQuery(`/api/supabase/subscriptions?${params}`, readSubscriptionSummary);
  const health = useAdminQuery(`/api/supabase/revenue-health?days=${days}`, readRevenueHealth);
  const counts = summary.data?.buckets;

  const choose = (next: SubscriptionBucket | '') => {
    setBucket(next);
    setOffset(0);
  };

  return (
    <div>
      <Masthead
        section="Money"
        title="Subscriptions"
        lede={counts
          ? `${formatNumber(counts.paying)} paying, ${formatNumber(counts.trial)} on trial, ${formatNumber(counts.grace)} in grace. Every account sits in exactly one bucket, so the numbers always add up.`
          : 'Every account in exactly one entitlement bucket, plus churn, trials and renewals at risk.'}
      />

      <AsyncSection
        title="Entitlement"
        description="Every account in exactly one bucket, as of now."
        loading={summary.loading}
        error={summary.error}
        onRetry={summary.reload}
        hasData={summary.data !== null}
        skeleton={<ChartSkeleton height={120} />}
      >
        {summary.data ? <SubscriptionSummaryView data={summary.data} /> : null}
      </AsyncSection>

      <AsyncSection
        title="Accounts"
        loading={summary.loading}
        error={null}
        onRetry={summary.reload}
        hasData={summary.data !== null}
        skeleton={<TableSkeleton />}
        actions={
          <div className="flex flex-wrap gap-1.5" role="group" aria-label="Bucket">
            {(['', ...SUBSCRIPTION_BUCKETS] as const).map((value) => {
              const active = bucket === value;
              return (
                <button
                  key={value || 'all'}
                  type="button"
                  aria-pressed={active}
                  onClick={() => choose(value)}
                  className={`inline-flex min-h-9 items-center gap-1.5 rounded-full border px-3 text-xs font-medium transition-colors ${
                    active ? 'border-ink bg-ink text-paper' : 'border-line-strong bg-raised text-ink-2 hover:text-ink'
                  }`}
                >
                  {value ? <span className="h-2 w-2 rounded-full" style={{ background: tokenColor(BUCKET_COLORS[value]) }} aria-hidden="true" /> : null}
                  {value ? BUCKET_LABELS[value] : 'All accounts'}
                  {counts ? (
                    <span className={`num ${active ? 'text-paper/70' : 'text-ink-3'}`}>
                      {formatNumber(value ? counts[value] : summary.data?.total_users ?? 0)}
                    </span>
                  ) : null}
                </button>
              );
            })}
          </div>
        }
      >
        {summary.data ? (
          <>
            <SubscriptionRowsView data={summary.data} />
            <Pager
              offset={summary.data.offset}
              limit={PAGE_SIZE}
              total={summary.data.rows_total}
              shown={summary.data.rows.length}
              noun="accounts"
              onChange={setOffset}
              disabled={summary.loading}
            />
          </>
        ) : null}
      </AsyncSection>

      <AsyncSection
        title="Subscription health"
        loading={health.loading}
        error={health.error}
        onRetry={health.reload}
        hasData={health.data !== null}
        skeleton={<ChartSkeleton height={160} />}
        actions={<DateRangePicker value={days} onChange={setDays} />}
      >
        {health.data ? <RevenueHealthView data={health.data} now={now} /> : null}
      </AsyncSection>
    </div>
  );
}
