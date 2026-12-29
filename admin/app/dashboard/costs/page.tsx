// SPDX-License-Identifier: MIT
'use client';

import { useState } from 'react';
import AsyncSection from '@/components/async-section';
import DateRangePicker from '@/components/date-range-picker';
import Masthead from '@/components/ui/masthead';
import { ChartSkeleton } from '@/components/loading-skeleton';
import { ByokCostView, FreeTierView, freeTierWindowSpend } from '@/components/views/costs-view';
import { readCostAnalytics, readFreeTierSummary } from '@/lib/api/admin-data';
import { useAdminQuery } from '@/lib/hooks/use-admin-query';
import { formatUsd } from '@/lib/utils/format';

export default function CostsPage() {
  const [days, setDays] = useState(30);
  const freeTier = useAdminQuery(`/api/supabase/free-tier?days=${days}`, readFreeTierSummary);
  const byok = useAdminQuery(`/api/supabase/cost-analytics?days=${days}`, readCostAnalytics);
  const spend = freeTier.data ? freeTierWindowSpend(freeTier.data) : undefined;

  return (
    <div>
      <Masthead
        section="Money"
        title="Costs"
        lede={spend !== undefined && freeTier.data
          ? `The free tier cost you ${formatUsd(spend)} over ${freeTier.data.window.days} days against a ${formatUsd(freeTier.data.caps.daily_cost_usd)} daily cap. Users’ own API spend (violet) is theirs, not yours.`
          : 'Your free-tier spend against its daily cap, and, separately, what users spent on their own API keys.'}
        actions={<DateRangePicker value={days} onChange={setDays} />}
      />

      <AsyncSection
        title="Your cost: free tier"
        description="OpenRouter spend the app owner pays for free-tier users."
        loading={freeTier.loading}
        error={freeTier.error}
        onRetry={freeTier.reload}
        hasData={freeTier.data !== null}
        skeleton={<ChartSkeleton height={230} />}
      >
        {freeTier.data ? <FreeTierView data={freeTier.data} /> : null}
      </AsyncSection>

      <AsyncSection
        title="Users’ own API spend (BYOK)"
        description="What sync users paid their providers with their own keys. Not the app owner’s cost."
        loading={byok.loading}
        error={byok.error}
        onRetry={byok.reload}
        hasData={byok.data !== null}
        skeleton={<ChartSkeleton height={210} />}
      >
        {byok.data ? <ByokCostView data={byok.data} days={days} /> : null}
      </AsyncSection>
    </div>
  );
}
