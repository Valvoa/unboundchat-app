// SPDX-License-Identifier: MIT
'use client';

import { useState } from 'react';
import AsyncSection from '@/components/async-section';
import Pager from '@/components/pager';
import Masthead from '@/components/ui/masthead';
import { TableSkeleton } from '@/components/loading-skeleton';
import { OPS_TITLES, OpsRecordsView } from '@/components/views/operations-view';
import { OPS_KINDS, type OpsKind, readOpsRecords } from '@/lib/api/admin-data';
import { useAdminQuery } from '@/lib/hooks/use-admin-query';

const PAGE_SIZE = 50;

function OpsSection({ kind }: { kind: OpsKind }) {
  const [offset, setOffset] = useState(0);
  const records = useAdminQuery(
    `/api/supabase/ops-records?kind=${kind}&limit=${PAGE_SIZE}&offset=${offset}`,
    readOpsRecords
  );
  return (
    <div id={kind} className="scroll-mt-8">
      <AsyncSection
        title={OPS_TITLES[kind].title}
        loading={records.loading}
        error={records.error}
        onRetry={records.reload}
        hasData={records.data !== null}
        skeleton={<TableSkeleton />}
      >
        {records.data ? (
          <>
            <OpsRecordsView data={records.data} />
            <Pager
              offset={records.data.offset}
              limit={PAGE_SIZE}
              total={records.data.total}
              shown={records.data.rows.length}
              noun="records"
              onChange={setOffset}
              disabled={records.loading}
            />
          </>
        ) : null}
      </AsyncSection>
    </div>
  );
}

export default function OperationsPage() {
  return (
    <div>
      <Masthead
        section="Care"
        title="Operations"
        lede="The paper trail: reports about AI answers, actions taken from this console, and account deletions. Report content is shown only when you ask for it."
      >
        <nav aria-label="Operations sections" className="mt-5 flex flex-wrap gap-2">
          {OPS_KINDS.map((kind, i) => (
            <a key={kind} href={`#${kind}`} className="inline-flex min-h-9 items-center gap-2 rounded-full border border-line-strong bg-raised px-3 text-xs font-medium text-ink-2 hover:text-ink">
              <span className="font-mono text-ink-3">{String(i + 1).padStart(2, '0')}</span>
              {OPS_TITLES[kind].title}
            </a>
          ))}
        </nav>
      </Masthead>
      {OPS_KINDS.map((kind) => <OpsSection key={kind} kind={kind} />)}
    </div>
  );
}
