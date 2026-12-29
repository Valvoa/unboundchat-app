// SPDX-License-Identifier: MIT
'use client';

import { FailuresView } from '@/components/views/failures-view';
import { readFailures } from '@/lib/api/failures';
import AsyncSection from '@/components/async-section';
import Masthead from '@/components/ui/masthead';
import { ChartSkeleton, TableSkeleton } from '@/components/loading-skeleton';
import { ErrorAnalyticsView, SentryIssuesView, SentryStatsView } from '@/components/views/crashes-view';
import { readErrorAnalytics, readSentryIssuePage, readSentryStatsWindow } from '@/lib/api/admin-data';
import { useAdminQuery } from '@/lib/hooks/use-admin-query';

const WINDOW_DAYS = 30;
const ISSUE_LIMIT = 50;

// Three independent sources: a Sentry outage or missing Sentry configuration
// never hides the app-log error rates, and vice versa.
export default function CrashesPage() {
  const failures = useAdminQuery('/api/supabase/failures', readFailures);
  const errors = useAdminQuery(`/api/supabase/errors?days=${WINDOW_DAYS}`, readErrorAnalytics);
  const stats = useAdminQuery(`/api/sentry/stats?days=${WINDOW_DAYS}`, readSentryStatsWindow);
  const issues = useAdminQuery(`/api/sentry/issues?limit=${ISSUE_LIMIT}`, readSentryIssuePage);

  return (
    <div>
      <Masthead
        section="Reliability"
        title="Crashes & errors"
        lede={errors.data
          ? `${errors.data.top_groups.reduce((sum, group) => sum + group.occurrences, 0).toLocaleString('en-US')} errors in the top groups over ${WINDOW_DAYS} days. The darker the cell, the more errors each active device on that build hits.`
          : 'Error rates from app logs by version and platform, plus Sentry volume and open issues. Each source loads on its own.'}
      />
      <AsyncSection title="Failures" loading={failures.loading} error={failures.error}
        onRetry={failures.reload} hasData={failures.data !== null} skeleton={<TableSkeleton />}>
        {failures.data ? <FailuresView data={failures.data} /> : null}
      </AsyncSection>
      <AsyncSection
        title={`App-log errors, last ${WINDOW_DAYS} UTC days`}
        loading={errors.loading}
        error={errors.error}
        onRetry={errors.reload}
        hasData={errors.data !== null}
        skeleton={<ChartSkeleton height={240} />}
      >
        {errors.data ? <ErrorAnalyticsView data={errors.data} /> : null}
      </AsyncSection>
      <AsyncSection
        title="Sentry event volume"
        loading={stats.loading}
        error={stats.error}
        onRetry={stats.reload}
        hasData={stats.data !== null}
        skeleton={<ChartSkeleton />}
      >
        {stats.data ? <SentryStatsView data={stats.data} /> : null}
      </AsyncSection>
      <AsyncSection
        title="Unresolved Sentry issues"
        loading={issues.loading}
        error={issues.error}
        onRetry={issues.reload}
        hasData={issues.data !== null}
        skeleton={<TableSkeleton />}
      >
        {issues.data ? <SentryIssuesView data={issues.data} /> : null}
      </AsyncSection>
    </div>
  );
}
