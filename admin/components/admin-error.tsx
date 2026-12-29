// SPDX-License-Identifier: MIT
import Link from 'next/link';
import { RefreshCw } from 'lucide-react';
import {
  adminErrorRecoveryPath,
  normalizeAdminApiError,
} from '@/lib/api/client';

type AdminErrorStateProps = {
  error: unknown;
  onRetry: () => void;
  /** Stacked layout for narrow panels. */
  compact?: boolean;
};

// A broken trace: the "signal lost" mark used by every failed source.
function LostSignal() {
  return (
    <svg viewBox="0 0 64 24" className="h-6 w-16 shrink-0 text-crit" aria-hidden="true">
      <path d="M1 12h10l4-8 5 16 4-8h6" fill="none" stroke="currentColor" strokeWidth="2" strokeLinecap="round" strokeLinejoin="round" />
      <path d="M38 12h4M48 12h4M58 12h5" fill="none" stroke="currentColor" strokeWidth="2" strokeLinecap="round" opacity="0.5" />
    </svg>
  );
}

export function AdminErrorState({ error, onRetry, compact = false }: AdminErrorStateProps) {
  const adminError = normalizeAdminApiError(error);
  const recoveryPath = adminErrorRecoveryPath(adminError);
  const actionLabel = recoveryPath === '/login' ? 'Sign in' : 'Verify identity';
  const action = recoveryPath ? (
    <Link href={recoveryPath} className="btn-danger">
      {actionLabel}
    </Link>
  ) : (
    <button type="button" onClick={onRetry} className="btn-danger">
      <RefreshCw className="h-4 w-4" aria-hidden="true" />
      Try again
    </button>
  );

  if (compact) {
    return (
      <div role="alert" className="flex flex-col items-start gap-2 py-2">
        <LostSignal />
        <h2 className="text-sm font-semibold text-crit-ink">Could not load admin data</h2>
        <p className="text-sm text-ink-2">{adminError.message}</p>
        <p className="font-mono text-micro text-ink-3">{adminError.code}</p>
        <div className="mt-1">{action}</div>
      </div>
    );
  }

  return (
    <div
      role="alert"
      className="relative overflow-hidden rounded-card border border-crit/30 bg-crit/[0.06] p-5"
    >
      <div className="flex flex-wrap items-start gap-4">
        <LostSignal />
        <div className="min-w-0 flex-1">
          <h2 className="text-sm font-semibold text-crit-ink">Could not load admin data</h2>
          <p className="mt-1 text-sm text-ink-2">{adminError.message}</p>
          <p className="mt-1 font-mono text-micro text-ink-3">{adminError.code}</p>
        </div>
        {action}
      </div>
    </div>
  );
}

export function AdminErrorMessage({ error }: { error: unknown }) {
  const adminError = normalizeAdminApiError(error);
  const recoveryPath = adminErrorRecoveryPath(adminError);
  return (
    <div
      role="alert"
      className="rounded-lg border border-crit/30 bg-crit/[0.06] p-3 text-sm text-crit-ink"
    >
      <p>{adminError.message}</p>
      {recoveryPath && (
        <Link
          href={recoveryPath}
          className="mt-2 inline-flex min-h-11 items-center font-medium underline decoration-crit/50 underline-offset-4"
        >
          {recoveryPath === '/login' ? 'Sign in' : 'Verify identity'}
        </Link>
      )}
    </div>
  );
}
