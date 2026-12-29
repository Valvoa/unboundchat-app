// SPDX-License-Identifier: MIT
'use client';

import { ChevronLeft, ChevronRight } from 'lucide-react';

interface PagerProps {
  offset: number;
  limit: number;
  total: number;
  shown: number;
  noun?: string;
  onChange: (offset: number) => void;
  disabled?: boolean;
}

// Server pagination control: the total always refers to the full filtered set.
export default function Pager({
  offset,
  limit,
  total,
  shown,
  noun = 'records',
  onChange,
  disabled = false,
}: PagerProps) {
  const first = total === 0 ? 0 : offset + 1;
  const last = offset + shown;
  const hasPrev = offset > 0;
  const hasNext = last < total;
  const progress = total > 0 ? last / total : 1;
  return (
    <nav
      aria-label={`${noun} pages`}
      className="mt-4 flex flex-wrap items-center justify-between gap-3 text-sm"
    >
      <div className="flex min-w-0 items-center gap-3">
        <span className="h-1 w-16 overflow-hidden rounded-full bg-sunk" aria-hidden="true">
          <span className="block h-full rounded-full bg-ink-3" style={{ width: `${Math.max(4, progress * 100)}%` }} />
        </span>
        <span className="num text-ink-2">
          Showing {first}–{last} of {total} {noun}
          {hasNext ? <span className="text-warn-ink"> (more records available)</span> : ''}
        </span>
      </div>
      <div className="flex gap-2">
        <button
          type="button"
          onClick={() => onChange(Math.max(0, offset - limit))}
          disabled={disabled || !hasPrev}
          className="btn-quiet min-h-9 px-2.5"
        >
          <ChevronLeft className="h-4 w-4" aria-hidden="true" />
          Previous
        </button>
        <button
          type="button"
          onClick={() => onChange(offset + limit)}
          disabled={disabled || !hasNext}
          className="btn-quiet min-h-9 px-2.5"
        >
          Next
          <ChevronRight className="h-4 w-4" aria-hidden="true" />
        </button>
      </div>
    </nav>
  );
}
