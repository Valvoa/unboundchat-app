// SPDX-License-Identifier: MIT
'use client';

import { useState } from 'react';
import AsyncSection from '@/components/async-section';
import DateRangePicker from '@/components/date-range-picker';
import Masthead from '@/components/ui/masthead';
import { ChartSkeleton, FigureRowSkeleton } from '@/components/loading-skeleton';
import { GrowthView, UsageView } from '@/components/views/growth-view';
import { readGrowth } from '@/lib/api/admin-data';
import { readDauAnalytics } from '@/lib/api/analytics';
import { useAdminQuery } from '@/lib/hooks/use-admin-query';
import { formatPercent } from '@/lib/utils/format';

export default function ActivityPage() {
  const [days, setDays] = useState(30);
  const growth = useAdminQuery(`/api/supabase/growth?days=${days}&weeks=8`, readGrowth);
  const usage = useAdminQuery(`/api/supabase/dau?days=${days}`, readDauAnalytics);
  const latest = growth.data?.engagement[growth.data.engagement.length - 1];

  return (
    <div>
      <Masthead
        section="People"
        title="Activity & retention"
        lede={latest
          ? `${latest.dau} devices were active today; ${formatPercent(latest.stickiness)} of the month’s devices come back daily. Cohorts below show who is still here a day, a week and a month after installing.`
          : 'Who uses the app, how often, and who is still here a day, a week and a month after installing.'}
        actions={<DateRangePicker value={days} onChange={setDays} />}
      />
      <AsyncSection
        title="Growth and engagement"
        loading={growth.loading}
        error={growth.error}
        onRetry={growth.reload}
        hasData={growth.data !== null}
        skeleton={<div className="space-y-6"><FigureRowSkeleton /><ChartSkeleton height={250} /></div>}
      >
        {growth.data ? <GrowthView data={growth.data} /> : null}
      </AsyncSection>
      <AsyncSection
        title="Usage"
        description="Days without any activity row are omitted from these charts."
        loading={usage.loading}
        error={usage.error}
        onRetry={usage.reload}
        hasData={usage.data !== null}
        skeleton={<ChartSkeleton height={170} />}
      >
        {usage.data ? <UsageView data={usage.data} /> : null}
      </AsyncSection>
    </div>
  );
}
