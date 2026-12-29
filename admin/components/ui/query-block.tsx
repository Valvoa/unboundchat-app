// SPDX-License-Identifier: MIT
import type { ReactNode } from 'react';
import { AdminErrorState } from '@/components/admin-error';
import type { AdminQuery } from '@/lib/hooks/use-admin-query';

// Renders one query's states in place: skeleton, error with retry, or data
// (dimmed while a reload is in flight). Used where a page composes several
// independent sources into one layout, so one failure never blanks the rest.
export default function QueryBlock<T>({
  query,
  skeleton,
  label,
  className = '',
  compactError = true,
  children,
}: {
  query: AdminQuery<T>;
  skeleton?: ReactNode;
  label: string;
  className?: string;
  /** Stacked error layout for narrow panels (default). */
  compactError?: boolean;
  children: (data: T) => ReactNode;
}) {
  if (query.error && !query.data) {
    return <AdminErrorState error={query.error} onRetry={query.reload} compact={compactError} />;
  }
  if (!query.data) {
    return (
      <div aria-busy="true">
        <p role="status" className="sr-only">Loading {label}…</p>
        {skeleton ?? <div className="skeleton h-32 w-full" />}
      </div>
    );
  }
  return (
    <div aria-busy={query.loading} className={`${className} ${query.loading ? 'opacity-60 transition-opacity' : 'transition-opacity'}`}>
      {query.error ? <div className="mb-3"><AdminErrorState error={query.error} onRetry={query.reload} /></div> : null}
      {children(query.data)}
    </div>
  );
}
