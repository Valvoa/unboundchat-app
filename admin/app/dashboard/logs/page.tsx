// SPDX-License-Identifier: MIT
'use client';

import { Suspense, useState } from 'react';
import { useSearchParams } from 'next/navigation';
import AsyncSection from '@/components/async-section';
import DateRangePicker from '@/components/date-range-picker';
import FilterInput from '@/components/filter-input';
import Pager from '@/components/pager';
import Masthead from '@/components/ui/masthead';
import { TableSkeleton } from '@/components/loading-skeleton';
import LogsTable, { LEVEL_TOKEN } from '@/components/views/logs-view';
import { readAppLogPage } from '@/lib/api/admin-data';
import { useAdminQuery } from '@/lib/hooks/use-admin-query';
import { useDebouncedValue } from '@/lib/hooks/use-debounced-value';
import { AdminApiError } from '@/lib/api/client';
import { APP_LOG_LEVELS, ERROR_LOG_LEVEL, readErrorGroupFilter, readGroupWindow } from '@/lib/api/log-filters';

const LEVELS: readonly string[] = APP_LOG_LEVELS;
const PAGE_SIZE = 100;
const PRESET_DAYS = [7, 14, 30, 90];

function LogsPageContent() {
  const initial = useSearchParams();
  const initialGroup = readErrorGroupFilter(initial.get('group'));
  const [group, setGroup] = useState(initialGroup.ok ? initialGroup.value : null);
  const initialDays = Number(initial.get('days'));
  const [days, setDays] = useState(PRESET_DAYS.includes(initialDays) ? initialDays : 7);
  const initialWindow = readGroupWindow(initial, PRESET_DAYS.includes(initialDays) ? initialDays : 7);
  const [invalidGroup, setInvalidGroup] = useState(!initialGroup.ok || !initialWindow.ok || initialGroup.value === null && initialWindow.value !== null);
  const [pinnedWindow, setPinnedWindow] = useState(initialGroup.ok && initialGroup.value !== null && initialWindow.ok ? initialWindow.value : null);
  const [level, setLevel] = useState(LEVELS.includes(initial.get('level') ?? '') ? initial.get('level')! : '');
  const [version, setVersion] = useState(initial.get('version') ?? '');
  const [event, setEvent] = useState(initial.get('event') ?? '');
  const [errorCode, setErrorCode] = useState(initial.get('errorCode') ?? '');
  const [stackDigest, setStackDigest] = useState(initial.get('stackDigest') ?? '');
  const [offset, setOffset] = useState(0);

  // Debounce one string, not an object, so the value is stable between renders.
  const textFilters = useDebouncedValue(JSON.stringify({ version, event, errorCode, stackDigest }));
  const params = new URLSearchParams({ days: String(days), limit: String(PAGE_SIZE), offset: String(offset) });
  if (level) params.set('level', level);
  for (const [key, value] of Object.entries(JSON.parse(textFilters) as Record<string, string>)) {
    if (group !== null && key !== 'version') continue;
    if (value.trim()) params.set(key, value.trim());
  }
  if (group !== null) params.set('group', JSON.stringify(group));
  if (pinnedWindow !== null && group !== null) {
    params.set('startDate', pinnedWindow.startIso.slice(0, 10));
    params.set('endDate', pinnedWindow.endIsoExclusive.slice(0, 10));
  }
  const logs = useAdminQuery(invalidGroup ? null : `/api/supabase/app-logs?${params}`, readAppLogPage);
  const active = [level, version, event, errorCode, stackDigest].filter(Boolean).length + (group === null ? 0 : 3) + (invalidGroup ? 1 : 0);

  const update = <T,>(setter: (value: T) => void) => (value: T) => {
    if (setter === setLevel || setter === setEvent || setter === setErrorCode || setter === setStackDigest) setGroup(null);
    if (setter === setDays) setPinnedWindow(null);
    setInvalidGroup(false);
    setter(value);
    setOffset(0);
  };

  function clearFilters() {
    setInvalidGroup(false);
    setGroup(null);
    setPinnedWindow(null);
    setLevel('');
    setVersion('');
    setEvent('');
    setErrorCode('');
    setStackDigest('');
    setOffset(0);
  }

  return (
    <div>
      <Masthead
        section="Reliability"
        title="App logs"
        lede={logs.data
          ? `${logs.data.total.toLocaleString('en-US')} log lines match ${active > 0 ? `${active} filter${active > 1 ? 's' : ''}` : 'no filters'} over the last ${days} UTC days, newest first.`
          : 'Remote app logs, newest first. Filters are exact matches over whole UTC days.'}
      />
      <div className="card mb-8 space-y-4 p-4 md:p-5">
        <div className="flex flex-wrap items-end justify-between gap-4">
          <div className="flex flex-col gap-1">
            <span className="kicker" id="level-label">Level</span>
            <div className="flex flex-wrap gap-1.5" role="group" aria-labelledby="level-label">
              {['', ...LEVELS].map((value) => {
                const pressed = level === value;
                return (
                  <button
                    key={value || 'all'}
                    type="button"
                    aria-pressed={pressed}
                    onClick={() => update(setLevel)(value)}
                    className={`inline-flex min-h-9 items-center gap-1.5 rounded-md border px-2.5 font-mono text-xs uppercase transition-colors ${
                      pressed ? 'border-ink bg-ink text-paper' : 'border-line-strong bg-raised text-ink-2 hover:text-ink'
                    }`}
                  >
                    {value ? <span className="h-1.5 w-1.5 rounded-full" style={{ background: `rgb(var(--${LEVEL_TOKEN[value] ?? LEVEL_TOKEN.error}))` }} aria-hidden="true" /> : null}
                    {value === ERROR_LOG_LEVEL ? 'Error / fatal' : value || 'All levels'}
                  </button>
                );
              })}
            </div>
          </div>
          <DateRangePicker value={days} onChange={update(setDays)} />
        </div>
        <div className="flex flex-wrap items-end gap-3 border-t border-line pt-4">
          {invalidGroup ? <p role="alert" className="w-full text-xs text-crit-ink">This error-group link is invalid. Clear the filters to continue.</p> : null}
          {pinnedWindow !== null && group !== null ? <p className="w-full text-xs text-ink-2">UTC window: {pinnedWindow.startIso.slice(0, 10)} to {pinnedWindow.endIsoExclusive.slice(0, 10)} (exclusive).</p> : null}
          {group !== null ? <p className="w-full text-xs text-ink-2">Exact error group: event {group.event === null ? '(no event)' : JSON.stringify(group.event)}, code {group.error_code === null ? '(no code)' : JSON.stringify(group.error_code)}, digest {group.stack_digest === null ? '(no digest)' : JSON.stringify(group.stack_digest)}.</p> : null}
          <FilterInput label="Event" value={event} onChange={update(setEvent)} maxLength={128} width="w-48" placeholder="e.g. sync_push_failed" />
          <FilterInput label="Error code" value={errorCode} onChange={update(setErrorCode)} maxLength={128} placeholder="e.g. HTTP_429" />
          <FilterInput label="App version" value={version} onChange={update(setVersion)} placeholder="e.g. 1.5.124" />
          <FilterInput label="Stack digest" value={stackDigest} onChange={update(setStackDigest)} maxLength={128} placeholder="e.g. a91f03c2" />
          {active > 0 ? (
            <button type="button" onClick={clearFilters} className="btn-quiet min-h-10 text-xs">
              Clear {active} filter{active > 1 ? 's' : ''}
            </button>
          ) : null}
        </div>
      </div>
      <AsyncSection
        title="Matching logs"
        description="Exact-match filters; newest first; whole UTC days."
        loading={logs.loading}
        error={invalidGroup ? new AdminApiError('INVALID_ERROR_GROUP', 400) : logs.error}
        onRetry={logs.reload}
        hasData={logs.data !== null}
        skeleton={<TableSkeleton rows={10} cols={6} />}
      >
        {logs.data ? (
          <>
            <LogsTable logs={logs.data.rows} />
            <Pager
              offset={logs.data.offset}
              limit={PAGE_SIZE}
              total={logs.data.total}
              shown={logs.data.rows.length}
              noun="logs"
              onChange={setOffset}
              disabled={logs.loading}
            />
          </>
        ) : null}
      </AsyncSection>
    </div>
  );
}

export default function LogsPage() {
  return (
    <Suspense fallback={<TableSkeleton rows={10} cols={6} />}>
      <LogsPageContent />
    </Suspense>
  );
}
