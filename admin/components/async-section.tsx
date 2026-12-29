// SPDX-License-Identifier: MIT
import type { ReactNode } from 'react';
import { AdminErrorState } from '@/components/admin-error';
import type { AdminApiError } from '@/lib/api/client';

interface AsyncSectionProps {
  title: string;
  description?: ReactNode;
  loading: boolean;
  error: AdminApiError | null;
  onRetry: () => void;
  hasData: boolean;
  skeleton?: ReactNode;
  actions?: ReactNode;
  children?: ReactNode;
  /** Visually hide the heading (it stays for assistive tech). */
  quietTitle?: boolean;
}

// One independently loading block of a page: its own heading, loading state,
// error state with retry, and content. When a reload is in flight over data
// that is already shown, a sweeping rule and a status line say so instead of
// silently showing stale numbers as current.
export default function AsyncSection({
  title,
  description,
  loading,
  error,
  onRetry,
  hasData,
  skeleton,
  actions,
  children,
  quietTitle = false,
}: AsyncSectionProps) {
  const updating = loading && hasData;
  return (
    <section className="relative mb-12 animate-rise" aria-busy={loading}>
      <div className={`mb-4 flex flex-wrap items-end justify-between gap-3 ${quietTitle ? 'sr-only' : ''}`}>
        <div className="min-w-0">
          <h2 className="font-display text-[1.7rem] leading-tight text-ink">{title}</h2>
          {description ? <p className="mt-1 max-w-3xl text-[13px] leading-relaxed text-ink-3">{description}</p> : null}
        </div>
        {!quietTitle && actions ? <div className="flex flex-wrap items-end gap-3">{actions}</div> : null}
      </div>
      {quietTitle && actions ? <div className="mb-4 flex flex-wrap items-end justify-end gap-3">{actions}</div> : null}
      <div className="relative mb-3 h-px overflow-hidden bg-line" aria-hidden="true">
        {loading ? <div className="absolute inset-y-0 w-1/3 animate-sweep bg-signal" /> : null}
      </div>
      {error ? (
        <div className="mb-4">
          <AdminErrorState error={error} onRetry={onRetry} />
        </div>
      ) : null}
      {updating ? (
        <p role="status" className="mb-3 inline-flex items-center gap-2 rounded-full bg-signal/10 px-2.5 py-0.5 text-xs font-medium text-signal-ink">
          <span className="h-1.5 w-1.5 animate-breathe rounded-full bg-signal" aria-hidden="true" />
          Updating…
        </p>
      ) : null}
      {loading && !hasData ? (
        <div>
          <p role="status" className="sr-only">Loading {title}…</p>
          {skeleton ?? <div className="skeleton h-40 w-full" />}
        </div>
      ) : hasData ? (
        <div className={updating ? 'opacity-60 transition-opacity' : 'transition-opacity'}>{children}</div>
      ) : null}
    </section>
  );
}
