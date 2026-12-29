// SPDX-License-Identifier: MIT
'use client';

import { Suspense, useState, type ReactNode } from 'react';
import { useRouter, useSearchParams } from 'next/navigation';
import AsyncSection from '@/components/async-section';
import Masthead from '@/components/ui/masthead';
import { Search } from 'lucide-react';
import type { KeyboardEvent } from 'react';
import Pager from '@/components/pager';
import { TableSkeleton } from '@/components/loading-skeleton';
import { AdminErrorMessage } from '@/components/admin-error';
import { DevicesTable, RegisteredUsersTable } from '@/components/views/users-view';
import {
  type DeviceUser,
  RECENCY_FILTERS,
  type RecencyFilter,
  SUBSCRIPTION_BUCKETS,
  type SubscriptionBucket,
  isSubscriptionBucket,
  readDevicePage,
  readUserPage,
} from '@/lib/api/admin-data';
import { BUCKET_COLORS, BUCKET_LABELS } from '@/components/views/subscriptions-view';
import { tokenColor } from '@/components/viz/scale';
import { type AdminApiError, fetchAdminJson, normalizeAdminApiError } from '@/lib/api/client';
import { useAdminQuery } from '@/lib/hooks/use-admin-query';
import { useDebouncedValue } from '@/lib/hooks/use-debounced-value';

type Tab = 'registered' | 'devices';
const PAGE_SIZE = 50;
const DEVICE_PAGE = 200;
const SORTS = [
  { value: 'last_used', label: 'Last used' },
  { value: 'last_sync', label: 'Last sync' },
  { value: 'created', label: 'Newest account' },
  { value: 'last_sign_in', label: 'Last sign-in' },
  { value: 'email', label: 'Email' },
];
const SORT_VALUES = SORTS.map((option) => option.value);

const RECENCY_OPTIONS: { value: RecencyFilter; label: string }[] = [
  { value: 'today', label: 'Today' },
  { value: '7d', label: 'Last 7 days' },
  { value: '30d', label: 'Last 30 days' },
  { value: 'dormant', label: 'Dormant 30d+' },
  { value: 'never', label: 'Never used' },
];

function Chip({ pressed, onClick, children }: { pressed: boolean; onClick: () => void; children: ReactNode }) {
  return (
    <button
      type="button"
      aria-pressed={pressed}
      onClick={onClick}
      className={`inline-flex min-h-9 items-center gap-1.5 rounded-full border px-3 text-xs font-medium transition-colors ${
        pressed ? 'border-ink bg-ink text-paper' : 'border-line-strong bg-raised text-ink-2 hover:text-ink'
      }`}
    >
      {children}
    </button>
  );
}

// Filters live in the URL, so "paying customers who went quiet" is a link.
function RegisteredTab() {
  const initial = useSearchParams();
  const router = useRouter();
  const initialBucket = initial.get('bucket');
  const initialRecency = initial.get('recency');
  const [search, setSearch] = useState(initial.get('search') ?? '');
  const [sort, setSort] = useState(SORT_VALUES.includes(initial.get('sort') ?? '') ? initial.get('sort')! : 'last_used');
  const [bucket, setBucket] = useState<SubscriptionBucket | ''>(isSubscriptionBucket(initialBucket) ? initialBucket : '');
  const [recency, setRecency] = useState<RecencyFilter | ''>(
    (RECENCY_FILTERS as readonly string[]).includes(initialRecency ?? '') ? (initialRecency as RecencyFilter) : ''
  );
  const [offset, setOffset] = useState(0);
  const debouncedSearch = useDebouncedValue(search.trim());
  const params = new URLSearchParams({ sort, limit: String(PAGE_SIZE), offset: String(offset) });
  if (debouncedSearch) params.set('search', debouncedSearch);
  if (bucket) params.set('bucket', bucket);
  if (recency) params.set('recency', recency);
  const users = useAdminQuery(`/api/supabase/users?${params}`, readUserPage);

  function apply(next: { bucket?: SubscriptionBucket | ''; recency?: RecencyFilter | ''; sort?: string }) {
    const nextBucket = next.bucket ?? bucket;
    const nextRecency = next.recency ?? recency;
    const nextSort = next.sort ?? sort;
    setBucket(nextBucket);
    setRecency(nextRecency);
    setSort(nextSort);
    setOffset(0);
    const url = new URLSearchParams();
    if (nextBucket) url.set('bucket', nextBucket);
    if (nextRecency) url.set('recency', nextRecency);
    if (nextSort !== 'last_used') url.set('sort', nextSort);
    router.replace(`/dashboard/users${url.size ? `?${url}` : ''}`, { scroll: false });
  }

  const quiet = bucket === 'paying' && recency === 'dormant';

  return (
    <AsyncSection
      title="Registered accounts"
      quietTitle
      loading={users.loading}
      error={users.error}
      onRetry={users.reload}
      hasData={users.data !== null}
      skeleton={<TableSkeleton rows={10} cols={8} />}
      actions={
        <div className="flex w-full flex-col gap-4">
          <div className="flex flex-wrap items-end justify-between gap-3">
            <div className="flex flex-wrap items-end gap-3">
              <label className="flex flex-col gap-1">
                <span className="kicker">Search email</span>
                <span className="relative">
                  <Search className="pointer-events-none absolute left-3 top-1/2 h-4 w-4 -translate-y-1/2 text-ink-3" aria-hidden="true" />
                  <input
                    type="search"
                    value={search}
                    maxLength={254}
                    onChange={(event) => {
                      setSearch(event.target.value);
                      setOffset(0);
                    }}
                    className="field w-64 max-w-full pl-9"
                  />
                </span>
              </label>
              <label className="flex flex-col gap-1">
                <span className="kicker">Sort by</span>
                <select value={sort} onChange={(event) => apply({ sort: event.target.value })} className="field">
                  {SORTS.map((option) => <option key={option.value} value={option.value}>{option.label}</option>)}
                </select>
              </label>
            </div>
            <button
              type="button"
              aria-pressed={quiet}
              onClick={() => apply(quiet ? { bucket: '', recency: '' } : { bucket: 'paying', recency: 'dormant' })}
              className={`btn min-h-9 border text-xs ${quiet ? 'border-warn bg-warn/15 text-warn-ink' : 'border-warn/40 bg-warn/5 text-warn-ink hover:bg-warn/10'}`}
            >
              Paying customers who went quiet
            </button>
          </div>
          <div className="flex flex-col gap-2">
            <div className="flex flex-wrap items-center gap-1.5" role="group" aria-label="Entitlement">
              <span className="kicker mr-1 w-20">Entitlement</span>
              <Chip pressed={bucket === ''} onClick={() => apply({ bucket: '' })}>All</Chip>
              {SUBSCRIPTION_BUCKETS.map((value) => (
                <Chip key={value} pressed={bucket === value} onClick={() => apply({ bucket: value })}>
                  <span className="h-2 w-2 rounded-full" style={{ background: tokenColor(BUCKET_COLORS[value]) }} aria-hidden="true" />
                  {BUCKET_LABELS[value]}
                </Chip>
              ))}
            </div>
            <div className="flex flex-wrap items-center gap-1.5" role="group" aria-label="Last used">
              <span className="kicker mr-1 w-20">Last used</span>
              <Chip pressed={recency === ''} onClick={() => apply({ recency: '' })}>Any time</Chip>
              {RECENCY_OPTIONS.map((option) => (
                <Chip key={option.value} pressed={recency === option.value} onClick={() => apply({ recency: option.value })}>
                  {option.label}
                </Chip>
              ))}
            </div>
          </div>
        </div>
      }
    >
      {users.data ? (
        <>
          <p className="mb-3 text-sm text-ink-2" role="status">
            <span className="num font-semibold text-ink">{users.data.total.toLocaleString('en-US')}</span>{' '}
            account{users.data.total === 1 ? '' : 's'}
            {bucket ? ` · ${BUCKET_LABELS[bucket].toLowerCase()}` : ''}
            {recency ? ` · last used ${RECENCY_OPTIONS.find((option) => option.value === recency)?.label.toLowerCase()}` : ''}
          </p>
          <RegisteredUsersTable rows={users.data.rows} />
          <Pager
            offset={users.data.offset}
            limit={PAGE_SIZE}
            total={users.data.total}
            shown={users.data.rows.length}
            noun="accounts"
            onChange={setOffset}
            disabled={users.loading}
          />
        </>
      ) : null}
    </AsyncSection>
  );
}

function DevicesTab() {
  const first = useAdminQuery(`/api/supabase/device-users?limit=${DEVICE_PAGE}`, readDevicePage);
  const [more, setMore] = useState<{ rows: DeviceUser[]; nextAfter: string | null } | null>(null);
  const [loadingMore, setLoadingMore] = useState(false);
  const [moreError, setMoreError] = useState<AdminApiError | null>(null);

  const rows = [...(first.data?.rows ?? []), ...(more?.rows ?? [])];
  const nextAfter = more ? more.nextAfter : first.data?.next_after ?? null;

  async function loadMore() {
    if (!nextAfter || loadingMore) return;
    setLoadingMore(true);
    setMoreError(null);
    try {
      const page = readDevicePage(await fetchAdminJson<unknown>(
        `/api/supabase/device-users?limit=${DEVICE_PAGE}&after=${encodeURIComponent(nextAfter)}`,
        { cache: 'no-store' }
      ));
      setMore((previous) => ({
        rows: [...(previous?.rows ?? []), ...page.rows],
        nextAfter: page.next_after,
      }));
    } catch (error) {
      setMoreError(normalizeAdminApiError(error));
    } finally {
      setLoadingMore(false);
    }
  }

  return (
    <AsyncSection
      title="All devices"
      quietTitle
      description="Every device with an activity row, in device-ID order. Filters apply to the devices loaded so far."
      loading={first.loading}
      error={first.error}
      onRetry={() => {
        setMore(null);
        first.reload();
      }}
      hasData={first.data !== null}
      skeleton={<TableSkeleton rows={10} cols={8} />}
    >
      <DevicesTable rows={rows} />
      <div className="mt-4 flex flex-wrap items-center gap-3 text-sm text-ink-2">
        <span className="num">
          {rows.length} devices loaded{nextAfter ? ' (more records available)' : ' (all devices)'}
        </span>
        {nextAfter ? (
          <button
            type="button"
            onClick={loadMore}
            disabled={loadingMore}
            className="btn-quiet min-h-9"
          >
            {loadingMore ? 'Loading…' : `Load ${DEVICE_PAGE} more`}
          </button>
        ) : null}
      </div>
      {moreError ? <div className="mt-3"><AdminErrorMessage error={moreError} /></div> : null}
    </AsyncSection>
  );
}

export default function UsersPage() {
  const [tab, setTab] = useState<Tab>('registered');
  const tabs: { id: Tab; label: string; note: string }[] = [
    { id: 'registered', label: 'Registered accounts', note: 'People with an account' },
    { id: 'devices', label: 'All devices', note: 'Every install, signed in or not' },
  ];

  function onKeyDown(event: KeyboardEvent<HTMLDivElement>) {
    if (event.key !== 'ArrowRight' && event.key !== 'ArrowLeft') return;
    event.preventDefault();
    const next: Tab = tab === 'registered' ? 'devices' : 'registered';
    setTab(next);
    document.getElementById(`tab-${next}`)?.focus();
  }

  return (
    <div>
      <Masthead
        section="People"
        title="Users"
        lede="Accounts are people who signed up; devices are every install, including the many who never create an account. Last used is the latest app activity from any of an account’s devices."
      />
      <div role="tablist" aria-label="User lists" onKeyDown={onKeyDown} className="mb-8 flex flex-wrap gap-x-8 gap-y-2 border-b border-line">
        {tabs.map((item) => {
          const selected = tab === item.id;
          return (
            <button
              key={item.id}
              type="button"
              role="tab"
              id={`tab-${item.id}`}
              aria-selected={selected}
              aria-controls={`panel-${item.id}`}
              tabIndex={selected ? 0 : -1}
              onClick={() => setTab(item.id)}
              className={`relative -mb-px border-b-2 pb-3 text-left transition-colors ${
                selected ? 'border-ink text-ink' : 'border-transparent text-ink-3 hover:text-ink-2'
              }`}
            >
              <span className="block font-display text-2xl leading-tight">{item.label}</span>
              <span className="block text-xs">{item.note}</span>
            </button>
          );
        })}
      </div>
      <div role="tabpanel" id={`panel-${tab}`} aria-labelledby={`tab-${tab}`}>
        {tab === 'registered' ? (
          <Suspense fallback={<TableSkeleton rows={10} cols={8} />}>
            <RegisteredTab />
          </Suspense>
        ) : <DevicesTab />}
      </div>
    </div>
  );
}
