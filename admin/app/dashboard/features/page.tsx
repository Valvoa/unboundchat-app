// SPDX-License-Identifier: MIT
'use client';

import { useState } from 'react';
import AsyncSection from '@/components/async-section';
import DateRangePicker from '@/components/date-range-picker';
import DataTable, { type Column } from '@/components/data-table';
import Masthead from '@/components/ui/masthead';
import EmptyState from '@/components/ui/empty-state';
import { TableSkeleton } from '@/components/loading-skeleton';
import { pct, tokenColor } from '@/components/viz/scale';
import { type FeatureStat, readFeatureAnalytics } from '@/lib/api/analytics';
import { useAdminQuery } from '@/lib/hooks/use-admin-query';
import { formatNumber } from '@/lib/utils/format';

type RankedFeature = FeatureStat & { rank: number; perUser: number };

function columnsFor(maxUsers: number, maxUsage: number): Column<RankedFeature>[] {
  return [
    {
      key: 'rank',
      header: '#',
      render: (row) => <span className="num font-mono text-xs text-ink-3">{String(row.rank).padStart(2, '0')}</span>,
      sortValue: (row) => row.rank,
    },
    {
      key: 'feature',
      header: 'Feature',
      render: (row) => <span className="font-mono text-[13px] font-medium text-ink">{row.feature}</span>,
    },
    {
      key: 'unique_users',
      header: 'Unique users',
      render: (row) => (
        <span className="flex min-w-48 items-center gap-3">
          <span className="relative h-2 flex-1" aria-hidden="true">
            <span className="absolute inset-y-[3px] left-0 right-0 rounded-full bg-sunk" />
            <span className="absolute inset-y-[3px] left-0 rounded-full" style={{ width: `${pct(row.unique_users, maxUsers)}%`, background: tokenColor('s1', 0.35) }} />
            <span className="absolute top-1/2 h-2.5 w-2.5 -translate-x-1/2 -translate-y-1/2 rounded-full ring-2 ring-surface" style={{ left: `${pct(row.unique_users, maxUsers)}%`, background: tokenColor('s1') }} />
          </span>
          <span className="num w-10 text-right font-semibold text-ink">{formatNumber(row.unique_users)}</span>
        </span>
      ),
      sortValue: (row) => row.unique_users,
    },
    {
      key: 'total_usage',
      header: 'Total usage',
      render: (row) => (
        <span className="flex items-center gap-2">
          <span className="num w-12 text-right">{formatNumber(row.total_usage)}</span>
          <span className="h-3 w-16 rounded-sm bg-sunk" aria-hidden="true">
            <span className="block h-full rounded-sm" style={{ width: `${pct(row.total_usage, maxUsage)}%`, background: tokenColor('s3', 0.7) }} />
          </span>
        </span>
      ),
      sortValue: (row) => row.total_usage,
    },
    {
      key: 'avg',
      header: 'Avg usage / user',
      render: (row) => <span className="num">{row.unique_users > 0 ? row.perUser.toFixed(1) : '0'}</span>,
      sortValue: (row) => row.perUser,
    },
  ];
}

// The top three as a podium: the headline features at a glance.
function Podium({ rows }: { rows: RankedFeature[] }) {
  const top = rows.slice(0, 3);
  const heights = ['h-28', 'h-20', 'h-14'];
  const order = [1, 0, 2].filter((i) => i < top.length);
  return (
    <ol className="grid grid-cols-3 items-end gap-3 md:gap-6" aria-label="Top features by unique users">
      {order.map((i) => {
        const row = top[i];
        return (
          <li key={row.feature} className="flex flex-col items-center text-center">
            <span className="font-mono text-xs text-ink-2 md:text-sm">{row.feature}</span>
            <span className="num mt-1 text-2xl font-semibold tracking-tight text-ink md:text-4xl">{formatNumber(row.unique_users)}</span>
            <span className="text-[11px] text-ink-3">users · {formatNumber(row.total_usage)} uses</span>
            <span
              className={`mt-3 flex w-full items-start justify-center rounded-t-lg pt-2 font-display text-3xl text-ink ${heights[i]}`}
              style={{ background: tokenColor('s1', 0.3 - i * 0.07) }}
              aria-hidden="true"
            >
              {i + 1}
            </span>
          </li>
        );
      })}
    </ol>
  );
}

export default function FeaturesPage() {
  const [days, setDays] = useState(30);
  const features = useAdminQuery(`/api/supabase/feature-usage?days=${days}`, readFeatureAnalytics);
  const ranked: RankedFeature[] = [...(features.data ?? [])]
    .sort((a, b) => b.unique_users - a.unique_users || b.total_usage - a.total_usage)
    .map((row, index) => ({
      ...row,
      rank: index + 1,
      perUser: row.unique_users > 0 ? row.total_usage / row.unique_users : 0,
    }));
  const maxUsers = ranked.reduce((max, row) => Math.max(max, row.unique_users), 0);
  const maxUsage = ranked.reduce((max, row) => Math.max(max, row.total_usage), 0);

  return (
    <div>
      <Masthead
        section="Product"
        title="Features"
        lede={ranked[0]
          ? `${ranked[0].feature} reaches the most people (${formatNumber(ranked[0].unique_users)} in ${days} days). Reach is the dot; total usage is the bar beside it.`
          : 'Which features people actually use, ranked by how many people use them.'}
        actions={<DateRangePicker value={days} onChange={setDays} />}
      />
      <AsyncSection
        title="Leaderboard"
        description={`Last ${days} UTC days. Sort any column; search filters the list.`}
        loading={features.loading}
        error={features.error}
        onRetry={features.reload}
        hasData={features.data !== null}
        skeleton={<TableSkeleton rows={8} cols={4} />}
      >
        {ranked.length === 0 ? (
          <EmptyState title="No feature usage in this window" />
        ) : (
          <div className="space-y-8">
            <div className="card px-6 pt-6"><Podium rows={ranked} /></div>
            <DataTable
              data={ranked}
              columns={columnsFor(maxUsers, maxUsage)}
              searchKeys={['feature']}
              searchPlaceholder="Search features..."
              getRowKey={(row) => row.feature}
              caption="Feature usage"
            />
          </div>
        )}
      </AsyncSection>
    </div>
  );
}
