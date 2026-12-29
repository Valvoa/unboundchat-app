// SPDX-License-Identifier: MIT
'use client';

import { useState } from 'react';
import AsyncSection from '@/components/async-section';
import Masthead from '@/components/ui/masthead';
import DateRangePicker from '@/components/date-range-picker';
import FilterInput from '@/components/filter-input';
import Pager from '@/components/pager';
import { TableSkeleton } from '@/components/loading-skeleton';
import SupportTable from '@/components/views/support-view';
import { readDeveloperContactPage, readSupportReasons } from '@/lib/api/admin-data';
import QueryBlock from '@/components/ui/query-block';
import { ReasonTally } from '@/components/views/support-view';
import { useAdminQuery } from '@/lib/hooks/use-admin-query';
import { useDebouncedValue } from '@/lib/hooks/use-debounced-value';

const PAGE_SIZE = 50;

export default function SupportPage() {
  const [days, setDays] = useState(7);
  const [reason, setReason] = useState('');
  const [platform, setPlatform] = useState('');
  const [version, setVersion] = useState('');
  const [offset, setOffset] = useState(0);

  const textFilters = useDebouncedValue(JSON.stringify({ reason, platform, version }));
  const params = new URLSearchParams({ days: String(days), limit: String(PAGE_SIZE), offset: String(offset) });
  for (const [key, value] of Object.entries(JSON.parse(textFilters) as Record<string, string>)) {
    if (value.trim()) params.set(key, value.trim());
  }
  const contacts = useAdminQuery(`/api/supabase/developer-contacts?${params}`, readDeveloperContactPage);
  // Reason counts cover every submission in the window (the reason filter is
  // deliberately not applied, so every reason stays a choice).
  const reasonParams = new URLSearchParams({ days: String(days) });
  const debounced = JSON.parse(textFilters) as Record<string, string>;
  if (debounced.platform.trim()) reasonParams.set('platform', debounced.platform.trim());
  if (debounced.version.trim()) reasonParams.set('version', debounced.version.trim());
  const reasons = useAdminQuery(`/api/supabase/support-reasons?${reasonParams}`, readSupportReasons);

  const update = <T,>(setter: (value: T) => void) => (value: T) => {
    setter(value);
    setOffset(0);
  };

  return (
    <div>
      <Masthead
        section="Care"
        title="Support inbox"
        lede={contacts.data
          ? `${contacts.data.total.toLocaleString('en-US')} submission${contacts.data.total === 1 ? '' : 's'} in the last ${days} UTC days, newest first. Open one for its logs and device details.`
          : 'What people told you from inside the app, newest first.'}
        actions={<DateRangePicker value={days} onChange={update(setDays)} />}
      />
      <div className="mb-6">
        <QueryBlock query={reasons} label="support reasons" skeleton={<div className="skeleton h-16 w-full" />}>
          {(data) => (
            <ReasonTally
              data={data}
              days={days}
              selected={reason.trim()}
              onSelect={(value) => update(setReason)(value)}
            />
          )}
        </QueryBlock>
      </div>
      <div className="mb-8 flex flex-wrap items-end gap-3">
        <FilterInput label="Reason" value={reason} onChange={update(setReason)} placeholder="e.g. bug" />
        <FilterInput label="Platform" value={platform} onChange={update(setPlatform)} placeholder="e.g. android" />
        <FilterInput label="App version" value={version} onChange={update(setVersion)} placeholder="e.g. 1.5.124" />
      </div>
      <AsyncSection
        title="Submissions"
        description="Exact-match filters; newest first; whole UTC days."
        loading={contacts.loading}
        error={contacts.error}
        onRetry={contacts.reload}
        hasData={contacts.data !== null}
        skeleton={<TableSkeleton rows={6} cols={3} />}
      >
        {contacts.data ? (
          <>
            <SupportTable contacts={contacts.data.rows} />
            <Pager
              offset={contacts.data.offset}
              limit={PAGE_SIZE}
              total={contacts.data.total}
              shown={contacts.data.rows.length}
              noun="submissions"
              onChange={setOffset}
              disabled={contacts.loading}
            />
          </>
        ) : null}
      </AsyncSection>
    </div>
  );
}
