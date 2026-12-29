// SPDX-License-Identifier: MIT
'use client';

import { useState } from 'react';
import AsyncSection from '@/components/async-section';
import DateRangePicker from '@/components/date-range-picker';
import Masthead from '@/components/ui/masthead';
import FunnelView from '@/components/views/funnel-view';
import { ChartSkeleton } from '@/components/loading-skeleton';
import { readActivationFunnel } from '@/lib/api/admin-data';
import { useAdminQuery } from '@/lib/hooks/use-admin-query';
import { formatRatio } from '@/lib/utils/format';

export default function FunnelPage() {
  const [days, setDays] = useState(30);
  const funnel = useAdminQuery(`/api/supabase/funnel?days=${days}`, readActivationFunnel);
  const steps = funnel.data?.steps;

  return (
    <div>
      <Masthead
        section="People"
        title="Onboarding funnel"
        lede={steps && steps[0].devices > 0
          ? `${formatRatio(steps[2].devices, steps[0].devices)} of new installs reach their first message. The widest drop is where the ribbon thins most.`
          : 'From install to first conversation to first message, for devices that installed in the window.'}
        actions={<DateRangePicker value={days} onChange={setDays} />}
      />
      <AsyncSection
        title="Install cohort"
        quietTitle
        loading={funnel.loading}
        error={funnel.error}
        onRetry={funnel.reload}
        hasData={funnel.data !== null}
        skeleton={<ChartSkeleton height={260} />}
      >
        {funnel.data ? <FunnelView data={funnel.data} /> : null}
      </AsyncSection>
    </div>
  );
}
