// SPDX-License-Identifier: MIT
'use client';

import { useState } from 'react';
import { ChevronDown, MessageSquareText } from 'lucide-react';
import Badge from '@/components/badge';
import EmptyState from '@/components/ui/empty-state';
import type { DeveloperContact, SupportReasons } from '@/lib/api/admin-data';
import { formatDateTime, timeAgo } from '@/lib/utils/format';

const REASON_VARIANT: Record<string, 'red' | 'blue' | 'green' | 'yellow' | 'violet' | 'gray'> = {
  bug: 'red',
  feature_request: 'blue',
  feedback: 'green',
  bad_response: 'yellow',
};

// Every reason in the window with its count and share; a reason is also a
// one-click filter. "unspecified" (no reason sent) cannot be matched exactly,
// so it is shown but not clickable.
export function ReasonTally({
  data,
  days,
  selected,
  onSelect,
}: {
  data: SupportReasons;
  days: number;
  selected: string;
  onSelect: (reason: string) => void;
}) {
  if (data.total === 0) return null;
  return (
    <div className="card p-4">
      <p className="kicker mb-3">
        Reasons · all {data.total.toLocaleString('en-US')} submissions in {days} UTC days
      </p>
      <div className="mb-3 flex h-2 w-full gap-[2px] overflow-hidden rounded-full" aria-hidden="true">
        {data.reasons.map((row) => (
          <span key={row.key} className="h-full" style={{ flexGrow: row.count, flexBasis: 0, background: `rgb(var(--${REASON_TOKEN[row.key] ?? 's5'}))` }} />
        ))}
      </div>
      <ul className="flex flex-wrap gap-2" aria-label="Submissions by reason">
        <li>
          <button
            type="button"
            aria-pressed={selected === ''}
            onClick={() => onSelect('')}
            className={`inline-flex min-h-9 items-center gap-1.5 rounded-full border px-3 text-xs font-medium ${selected === '' ? 'border-ink bg-ink text-paper' : 'border-line-strong bg-raised text-ink-2 hover:text-ink'}`}
          >
            All <span className="num opacity-70">{data.total}</span>
          </button>
        </li>
        {data.reasons.map((row) => {
          const pressed = selected === row.key;
          const content = (
            <>
              <span className="h-2 w-2 rounded-full" style={{ background: `rgb(var(--${REASON_TOKEN[row.key] ?? 's5'}))` }} aria-hidden="true" />
              <span className="font-mono">{row.key}</span>
              <span className="num font-semibold">{row.count}</span>
              <span className="num opacity-70">{Math.round((row.count / data.total) * 100)}%</span>
            </>
          );
          return (
            <li key={row.key}>
              {row.key === 'unspecified' ? (
                <span className="inline-flex min-h-9 items-center gap-1.5 rounded-full border border-dashed border-line-strong px-3 text-xs text-ink-3" title="Submissions sent without a reason">
                  {content}
                </span>
              ) : (
                <button
                  type="button"
                  aria-pressed={pressed}
                  onClick={() => onSelect(pressed ? '' : row.key)}
                  className={`inline-flex min-h-9 items-center gap-1.5 rounded-full border px-3 text-xs font-medium ${pressed ? 'border-ink bg-ink text-paper' : 'border-line-strong bg-raised text-ink-2 hover:text-ink'}`}
                >
                  {content}
                </button>
              )}
            </li>
          );
        })}
      </ul>
    </div>
  );
}

// Categorical slots (not status colors): a reason is an identity, not a state.
const REASON_TOKEN: Record<string, string> = {
  bug: 's2',
  feature_request: 's1',
  feedback: 's3',
  bad_response: 's4',
  unspecified: 'ink-3',
};

function Pre({ label, children, max = 'max-h-64' }: { label: string; children: React.ReactNode; max?: string }) {
  return (
    <div>
      <p className="kicker mb-1">{label}</p>
      <pre className={`${max} overflow-y-auto whitespace-pre-wrap break-words rounded-lg bg-sunk p-3 font-mono text-xs leading-relaxed text-ink-2`}>{children}</pre>
    </div>
  );
}

// An inbox: each submission is a letter with its reason, the user's own
// words up front, and the technical envelope folded away until opened.
export default function SupportTable({ contacts }: { contacts: DeveloperContact[] }) {
  const [expandedId, setExpandedId] = useState<string | null>(null);
  if (contacts.length === 0) {
    return <EmptyState title="No support submissions found" hint="Nothing arrived in this window with these filters." />;
  }
  return (
    <ol className="space-y-3" aria-label="Support submissions, newest first">
      {contacts.map((contact) => {
        const expanded = expandedId === contact.id;
        const panelId = `submission-${contact.id}`;
        return (
          <li key={contact.id} className={`card overflow-hidden transition-shadow ${expanded ? 'shadow-pop' : ''}`}>
            <div className="flex gap-4 p-4 md:p-5">
              <span className="mt-0.5 hidden h-9 w-9 shrink-0 items-center justify-center rounded-full bg-sunk text-ink-3 sm:flex" aria-hidden="true">
                <MessageSquareText className="h-4 w-4" />
              </span>
              <div className="min-w-0 flex-1">
                <div className="flex flex-wrap items-center gap-2">
                  <Badge variant={REASON_VARIANT[contact.reason ?? ''] ?? 'gray'}>{contact.reason ?? 'unspecified'}</Badge>
                  <span className="font-mono text-xs text-ink-3">
                    {[contact.platform, contact.app_version].filter(Boolean).join(' · ') || '—'}
                  </span>
                  {contact.provider || contact.model_id ? (
                    <span className="truncate font-mono text-xs text-ink-3">
                      {[contact.provider, contact.model_id].filter(Boolean).join(' / ')}
                    </span>
                  ) : null}
                  <span className="ml-auto whitespace-nowrap text-xs text-ink-3" title={formatDateTime(contact.created_at)}>
                    {timeAgo(contact.created_at)}
                  </span>
                </div>
                <p className={`mt-2 text-[15px] leading-relaxed ${contact.user_note ? 'text-ink' : 'italic text-ink-3'} ${expanded ? '' : 'line-clamp-2'}`}>
                  {contact.user_note ?? contact.content_excerpt ?? 'No note supplied'}
                </p>
              </div>
              <button
                type="button"
                aria-label={expanded ? 'Collapse submission' : 'Expand submission'}
                aria-expanded={expanded}
                aria-controls={panelId}
                onClick={() => setExpandedId(expanded ? null : contact.id)}
                className="inline-flex min-h-11 min-w-11 shrink-0 items-center justify-center self-start rounded-lg text-ink-3 hover:bg-sunk hover:text-ink"
              >
                <ChevronDown className={`h-4 w-4 transition-transform ${expanded ? 'rotate-180' : ''}`} aria-hidden="true" />
              </button>
            </div>
            {expanded ? (
              <div id={panelId} className="space-y-4 border-t border-dashed border-line-strong bg-paper/40 p-4 md:p-5">
                <Pre label="Full note" max="max-h-96">{contact.user_note ?? 'No note supplied'}</Pre>
                {contact.content_excerpt ? <Pre label="Content excerpt">{contact.content_excerpt}</Pre> : null}
                {contact.logs ? <Pre label="Logs">{contact.logs}</Pre> : null}
                {contact.metadata ? <Pre label="Metadata">{JSON.stringify(contact.metadata, null, 2)}</Pre> : null}
                <dl className="grid grid-cols-2 gap-x-6 gap-y-2 font-mono text-[11px] sm:grid-cols-3 lg:grid-cols-6">
                  {[
                    ['Device', contact.device_id],
                    ['Session', contact.session_id],
                    ['OS', contact.os_version],
                    ['Locale', contact.locale],
                    ['Role', contact.message_role],
                    ['Status', contact.message_status],
                  ].map(([label, value]) => (
                    <div key={label}>
                      <dt className="uppercase text-ink-3">{label}</dt>
                      <dd className="truncate text-ink-2">{value ?? 'n/a'}</dd>
                    </div>
                  ))}
                </dl>
              </div>
            ) : null}
          </li>
        );
      })}
    </ol>
  );
}
