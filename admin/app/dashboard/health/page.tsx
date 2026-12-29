// SPDX-License-Identifier: MIT
'use client';

import { useState } from 'react';
import AsyncSection from '@/components/async-section';
import Masthead from '@/components/ui/masthead';
import Pager from '@/components/pager';
import { ChartSkeleton, TableSkeleton } from '@/components/loading-skeleton';
import { InactiveUsersView, SyncHealthView, TelemetryHealthView } from '@/components/views/health-view';
import { readInactiveUsers, readOpsHealth } from '@/lib/api/admin-data';
import { useAdminQuery } from '@/lib/hooks/use-admin-query';

const STALE_OPTIONS = [7, 14, 30];
const INACTIVE_OPTIONS = [30, 60, 90, 180];
const PAGE_SIZE = 50;

export default function HealthPage() {
  const [staleDays, setStaleDays] = useState(14);
  const [inactiveDays, setInactiveDays] = useState(90);
  const [offset, setOffset] = useState(0);
  const health = useAdminQuery(`/api/supabase/ops-health?days=14&staleDays=${staleDays}`, readOpsHealth);
  const inactive = useAdminQuery(
    `/api/supabase/inactive-users?days=${inactiveDays}&limit=${PAGE_SIZE}&offset=${offset}`,
    readInactiveUsers
  );
  const cards = <ChartSkeleton height={150} />;
  const sync = health.data?.sync;

  return (
    <div>
      <Masthead
        section="Reliability"
        title="Sync & telemetry"
        lede={sync
          ? `${sync.synced_7d.toLocaleString('en-US')} of ${sync.profiles.toLocaleString('en-US')} sync profiles synced this week. ${sync.stale_paying_users > 0 ? `${sync.stale_paying_users} paying account${sync.stale_paying_users > 1 ? 's have' : ' has'} gone quiet.` : 'Every paying account is syncing.'}`
          : 'Is sync healthy for paying accounts, and is remote logging inside its caps?'}
      />
      <AsyncSection
        title="Sync"
        loading={health.loading}
        error={health.error}
        onRetry={health.reload}
        hasData={health.data !== null}
        skeleton={cards}
        actions={
          <label className="flex flex-col gap-1">
            <span className="kicker">Stale after</span>
            <select
              value={staleDays}
              onChange={(event) => setStaleDays(Number(event.target.value))}
              className="field min-h-9 py-1"
            >
              {STALE_OPTIONS.map((value) => <option key={value} value={value}>{value} days</option>)}
            </select>
          </label>
        }
      >
        {health.data ? <SyncHealthView data={health.data} /> : null}
      </AsyncSection>
      <AsyncSection
        title="Telemetry ingestion, last 14 UTC days"
        loading={health.loading}
        error={null}
        onRetry={health.reload}
        hasData={health.data !== null}
        skeleton={cards}
      >
        {health.data ? <TelemetryHealthView data={health.data} /> : null}
      </AsyncSection>
      <AsyncSection
        title="Inactive accounts"
        loading={inactive.loading}
        error={inactive.error}
        onRetry={inactive.reload}
        hasData={inactive.data !== null}
        skeleton={<TableSkeleton />}
        actions={
          <label className="flex flex-col gap-1">
            <span className="kicker">Inactive for</span>
            <select
              value={inactiveDays}
              onChange={(event) => {
                setInactiveDays(Number(event.target.value));
                setOffset(0);
              }}
              className="field min-h-9 py-1"
            >
              {INACTIVE_OPTIONS.map((value) => <option key={value} value={value}>{value}+ days</option>)}
            </select>
          </label>
        }
      >
        {inactive.data ? (
          <>
            <InactiveUsersView data={inactive.data} days={inactiveDays} />
            <Pager
              offset={inactive.data.offset}
              limit={PAGE_SIZE}
              total={inactive.data.total}
              shown={inactive.data.rows.length}
              noun="accounts"
              onChange={setOffset}
              disabled={inactive.loading}
            />
          </>
        ) : null}
      </AsyncSection>
    </div>
  );
}
