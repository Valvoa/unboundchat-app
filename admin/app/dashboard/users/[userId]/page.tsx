// SPDX-License-Identifier: MIT
'use client';

import { useEffect, useReducer, useRef, useState } from 'react';
import Link from 'next/link';
import { useParams, useRouter } from 'next/navigation';
import AsyncSection from '@/components/async-section';
import ConfirmDialog from '@/components/confirm-dialog';
import Pager from '@/components/pager';
import { AdminErrorMessage } from '@/components/admin-error';
import { ChartSkeleton, TableSkeleton } from '@/components/loading-skeleton';
import { CostEventsTable, UserDetailView } from '@/components/views/user-detail-view';
import { BucketBadge, Monogram } from '@/components/views/subscriptions-view';
import { readCostEventPage, readUserDetail } from '@/lib/api/admin-data';
import {
  AdminApiError,
  expectAdminObject,
  fetchAdminJson,
  normalizeAdminApiError,
} from '@/lib/api/client';
import { useAdminQuery } from '@/lib/hooks/use-admin-query';
import { useNow } from '@/lib/hooks/use-now';
import {
  canSubmitPromoGrant,
  initialPromoGrantState,
  promoGrantReducer,
} from '@/lib/promo-grant-state';
import {
  deletionConfirmationPhrase,
  matchesDeletionConfirmation,
} from '@/lib/user-delete-confirmation';
import { ArrowLeft, Trash2, Gift } from 'lucide-react';

const COST_PAGE = 50;

interface DeleteUserResult {
  success: boolean;
  status: string;
  operation_id: string;
  pending?: boolean;
  retry_after_seconds?: number;
  reason?: string;
  retryable?: boolean;
  hermes_cleanup?: string;
}

const MAX_DELETION_POLLS = 30;
const DELETION_REQUEST_TIMEOUT_MS = 30_000;

class DeletionRequestTimeout extends AdminApiError {
  constructor() {
    super('DELETE_SAGA_UNAVAILABLE', 503);
  }
}

// Bound the complete response, including JSON parsing. Aborting transport does
// not cancel the durable mutation; the next POST reconciles the same account.
async function requestDeletion(
  userId: string,
  retryHermesCleanup: boolean,
  lifetime: AbortSignal
): Promise<DeleteUserResult> {
  const controller = new AbortController();
  let timer: ReturnType<typeof setTimeout> | undefined;
  let onAbort = () => {};
  const interrupted = new Promise<never>((_resolve, reject) => {
    onAbort = () => {
      reject(new DOMException('Aborted', 'AbortError'));
      controller.abort();
    };
    lifetime.addEventListener('abort', onAbort, { once: true });
    if (lifetime.aborted) {
      onAbort();
      return;
    }
    timer = setTimeout(() => {
      reject(new DeletionRequestTimeout());
      controller.abort();
    }, DELETION_REQUEST_TIMEOUT_MS);
  });
  try {
    if (lifetime.aborted) return await interrupted;
    return expectAdminObject<DeleteUserResult>(await Promise.race([
      fetchAdminJson<unknown>('/api/users/delete', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ userId, retryHermesCleanup }),
        signal: controller.signal,
      }),
      interrupted,
    ]));
  } finally {
    clearTimeout(timer);
    lifetime.removeEventListener('abort', onAbort);
  }
}
const DELETION_STATUS_LABELS: Readonly<Record<string, string>> = {
  quiescing: 'Stopping new sync writes',
  external_storage: 'Deleting remote attachments',
  revenuecat: 'Removing linked entitlement metadata',
  relational: 'Deleting account records',
  hermes: 'Deleting Hermes messenger data',
  auth: 'Deleting the authentication account',
  verifying: 'Verifying that no active account data remains',
};
const PAUSED_DELETION_MESSAGES: Readonly<Record<string, string>> = {
  inventory_unqualified:
    'Hermes cleanup needs operator review because its saved inventory is not qualified.',
  automatic_retries_exhausted:
    'Automatic Hermes cleanup retries are paused. Review the operation, then retry.',
};
type PausedDeletionReason = keyof typeof PAUSED_DELETION_MESSAGES;

function isPausedDeletionReason(value: unknown): value is PausedDeletionReason {
  return (
    typeof value === 'string' &&
    Object.hasOwn(PAUSED_DELETION_MESSAGES, value)
  );
}

// Resolves after the delay, or early (false) when the page unmounts.
function wait(milliseconds: number, signal: AbortSignal): Promise<boolean> {
  return new Promise((resolve) => {
    if (signal.aborted) {
      resolve(false);
      return;
    }
    const onAbort = () => {
      clearTimeout(timer);
      resolve(false);
    };
    const timer = setTimeout(() => {
      signal.removeEventListener('abort', onAbort);
      resolve(true);
    }, milliseconds);
    signal.addEventListener('abort', onAbort, { once: true });
  });
}

export default function UserDetailPage() {
  const { userId } = useParams<{ userId: string }>();
  const router = useRouter();
  const now = useNow();

  const detail = useAdminQuery(
    `/api/supabase/user-detail?userId=${encodeURIComponent(userId)}`,
    readUserDetail
  );
  const [costOffset, setCostOffset] = useState(0);
  const costs = useAdminQuery(
    `/api/supabase/cost-events?userId=${encodeURIComponent(userId)}&days=90&limit=${COST_PAGE}&offset=${costOffset}`,
    readCostEventPage
  );
  const [showDelete, setShowDelete] = useState(false);
  const [deleteConfirmation, setDeleteConfirmation] = useState('');
  const [deleting, setDeleting] = useState(false);
  const [deleteError, setDeleteError] = useState<AdminApiError | null>(null);
  const [deleteProgress, setDeleteProgress] = useState<string | null>(null);
  const [deletePausedReason, setDeletePausedReason] =
    useState<PausedDeletionReason | null>(null);
  const [deleteHistorical, setDeleteHistorical] = useState(false);
  const deleteInFlightRef = useRef(false);
  const unmountRef = useRef<AbortController | null>(null);
  const [promo, dispatchPromo] = useReducer(
    promoGrantReducer,
    initialPromoGrantState
  );

  // Stop the deletion polling loop (and its state updates) when the admin
  // leaves the page; the server-side saga keeps its own durable progress.
  useEffect(() => {
    const controller = new AbortController();
    unmountRef.current = controller;
    return () => controller.abort();
  }, [userId]);

  const user = detail.data?.user ?? null;

  async function handleDelete() {
    if (deleteInFlightRef.current) return;

    const signal = unmountRef.current?.signal;
    if (!signal || signal.aborted) return;
    deleteInFlightRef.current = true;
    let retryHermesCleanup =
      deletePausedReason === 'automatic_retries_exhausted';
    setDeleteError(null);
    setDeleteProgress(
      deletePausedReason !== null
        ? 'Retrying the durable deletion process'
        : 'Starting the durable deletion process'
    );
    setDeleting(true);
    const startedAt = Date.now();
    const operationId = crypto.randomUUID();
    let outcome = 'degraded';
    let errorCode: string | undefined;
    let errorType: string | undefined;
    console.info({ event: 'admin.deletion.started', operation_id: operationId });
    try {
      for (let poll = 0; poll < MAX_DELETION_POLLS; poll += 1) {
        if (signal.aborted) return;
        const retryHermesCleanupForRequest = retryHermesCleanup;
        retryHermesCleanup = false;
        const result = await requestDeletion(
          userId, retryHermesCleanupForRequest, signal
        );
        if (signal.aborted) return;
        if (result.success === true && result.status === 'completed') {
          outcome = 'ok';
          if (result.hermes_cleanup === 'historical_unknown') {
            setDeletePausedReason(null);
            setDeleteHistorical(true);
            setDeleteProgress(
              'Account deletion is complete. This historical operation has no Hermes cleanup proof.'
            );
            return;
          }
          setShowDelete(false);
          router.push('/dashboard/users');
          return;
        }
        const retrySeconds = result.retry_after_seconds;
        if (
          result.success !== false ||
          result.pending !== true ||
          typeof retrySeconds !== 'number' ||
          !Number.isSafeInteger(retrySeconds) ||
          retrySeconds < 1 ||
          retrySeconds > 86_400
        ) {
          throw new AdminApiError('INVALID_RESPONSE', 200);
        }
        if (result.retryable === false) {
          if (!isPausedDeletionReason(result.reason)) {
            throw new AdminApiError('INVALID_RESPONSE', 200);
          }
          setDeletePausedReason(result.reason);
          setDeleteProgress(PAUSED_DELETION_MESSAGES[result.reason]);
          return;
        }
        setDeletePausedReason(null);
        setDeleteProgress(
          DELETION_STATUS_LABELS[result.status] ??
            'Continuing the durable deletion process'
        );
        if (!(await wait(retrySeconds * 1000, signal)) || signal.aborted) return;
      }
      throw new DeletionRequestTimeout();
    } catch (error: unknown) {
      outcome = error instanceof DeletionRequestTimeout ? 'timedOut' : 'failed';
      errorType = error instanceof DeletionRequestTimeout ? 'TimeoutError' : 'AdminApiError';
      const normalized = normalizeAdminApiError(error);
      errorCode = normalized.code;
      if (!signal.aborted) setDeleteError(normalized);
    } finally {
      if (signal.aborted) outcome = 'cancelled';
      const event = {
        event: `admin.deletion.${outcome}`,
        operation_id: operationId,
        elapsed_ms: Date.now() - startedAt,
        ...(errorType ? { error_type: errorType } : {}),
        ...(errorCode ? { error_code: errorCode } : {}),
      };
      if (outcome === 'ok') console.info(event);
      else if (outcome === 'failed') console.error(event);
      else console.warn(event);
      deleteInFlightRef.current = false;
      if (!signal.aborted) setDeleting(false);
    }
  }

  async function handleGrantPromo() {
    if (!user?.email || !canSubmitPromoGrant(promo)) return;

    const reason = promo.reason.trim();
    dispatchPromo({ type: 'submit' });
    try {
      const result = expectAdminObject<Record<string, unknown>>(
        await fetchAdminJson<unknown>('/api/promo/grant', {
          method: 'POST',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({ email: user.email, reason }),
        })
      );
      if (result.success !== true) {
        throw new AdminApiError('INVALID_RESPONSE', 200);
      }

      dispatchPromo({ type: 'succeeded' });
      detail.reload();
    } catch (error: unknown) {
      dispatchPromo({
        type: 'failed',
        error: normalizeAdminApiError(error),
      });
    }
  }

  function openPromoDialog() {
    dispatchPromo({ type: 'open' });
  }

  function cancelPromoDialog() {
    dispatchPromo({ type: 'cancel' });
  }

  function openDeleteDialog() {
    setDeleteConfirmation('');
    setDeleteError(null);
    setDeleteProgress(null);
    setDeletePausedReason(null);
    setDeleteHistorical(false);
    dispatchPromo({ type: 'reset' });
    setShowDelete(true);
  }

  function cancelDelete() {
    setDeleteConfirmation('');
    setDeleteError(null);
    setDeleteProgress(null);
    setDeletePausedReason(null);
    setDeleteHistorical(false);
    setShowDelete(false);
  }

  if (detail.loading && !detail.data) {
    return (
      <div aria-busy="true">
        <p role="status" className="sr-only">Loading account…</p>
        <div className="mb-8 flex items-center gap-4">
          <div className="skeleton h-16 w-16 rounded-full" />
          <div className="space-y-2">
            <div className="skeleton h-8 w-72" />
            <div className="skeleton h-3 w-48" />
          </div>
        </div>
        <ChartSkeleton height={120} />
        <div className="mt-6"><TableSkeleton rows={5} cols={5} /></div>
      </div>
    );
  }

  if (!detail.data || !user) {
    return (
      <div>
        <Link href="/dashboard/users" className="mb-4 inline-flex min-h-9 items-center gap-2 text-sm text-ink-2 hover:text-ink">
          <ArrowLeft className="h-4 w-4" aria-hidden="true" />
          Back to users
        </Link>
        <AsyncSection
          title="User detail"
          loading={detail.loading}
          error={detail.error}
          onRetry={detail.reload}
          hasData={false}
        />
      </div>
    );
  }

  return (
    <div>
      <Link
        href="/dashboard/users"
        className="mb-6 inline-flex min-h-9 items-center gap-2 text-sm text-ink-2 transition-colors hover:text-ink"
      >
        <ArrowLeft className="h-4 w-4" aria-hidden="true" />
        Back to users
      </Link>

      <header className="mb-8 flex flex-wrap items-end justify-between gap-6 animate-rise">
        <div className="flex min-w-0 items-center gap-5">
          <Monogram email={user.email} id={user.user_id} bucket={detail.data.subscription.bucket} large />
          <div className="min-w-0">
            <p className="kicker flex items-center gap-2">
              <span className="inline-block h-px w-6 bg-ink-3/60" aria-hidden="true" />
              Account dossier
            </p>
            <h1 className="mt-1 break-all font-display text-[2.2rem] leading-tight text-ink sm:text-[2.8rem]">{user.email ?? user.user_id}</h1>
            <p className="mt-1 flex flex-wrap items-center gap-2 font-mono text-xs text-ink-3">
              <BucketBadge bucket={detail.data.subscription.bucket} />
              {user.user_id}
            </p>
          </div>
        </div>
        <div className="flex gap-2">
          <button
            type="button"
            onClick={openPromoDialog}
            aria-haspopup="dialog"
            className="btn-quiet min-h-11"
          >
            <Gift className="h-4 w-4 text-warn-ink" aria-hidden="true" />
            Grant Promo
          </button>
          <button
            type="button"
            onClick={openDeleteDialog}
            aria-haspopup="dialog"
            className="btn-danger min-h-11"
          >
            <Trash2 className="h-4 w-4" aria-hidden="true" />
            Delete Data
          </button>
        </div>
      </header>

      {promo.status && (
        <div className="mb-6">
          <p
            role="status"
            className="rounded-lg border border-ok/30 bg-ok/10 p-3 text-sm text-ok-ink"
          >
            {promo.status}
          </p>
        </div>
      )}

      {detail.error ? (
        <div className="mb-4"><AdminErrorMessage error={detail.error} /></div>
      ) : null}
      <UserDetailView data={detail.data} now={now} />

      <div className="mt-12">
        <AsyncSection
          title="Cost events, last 90 UTC days"
          description="Totals above are computed over every event in the window; this list is paged."
          loading={costs.loading}
          error={costs.error}
          onRetry={costs.reload}
          hasData={costs.data !== null}
          skeleton={<TableSkeleton rows={5} cols={6} />}
        >
          {costs.data ? (
            <>
              <CostEventsTable rows={costs.data.rows} />
              <Pager
                offset={costs.data.offset}
                limit={COST_PAGE}
                total={costs.data.total}
                shown={costs.data.rows.length}
                noun="cost events"
                onChange={setCostOffset}
                disabled={costs.loading}
              />
            </>
          ) : null}
        </AsyncSection>
      </div>

      <ConfirmDialog
        open={promo.open}
        title="Grant Promo Access"
        message={`Grant Pro access to ${user.email}.`}
        confirmLabel={promo.busy ? 'Granting...' : 'Grant Access'}
        busy={promo.busy}
        confirmDisabled={!canSubmitPromoGrant(promo)}
        error={promo.error ? <AdminErrorMessage error={promo.error} /> : null}
        onConfirm={handleGrantPromo}
        onCancel={cancelPromoDialog}
      >
        <label
          htmlFor="promo-reason"
          className="mb-1 block text-sm font-medium text-ink-2"
        >
          Reason
        </label>
        <input
          id="promo-reason"
          type="text"
          value={promo.reason}
          onChange={(event) =>
            dispatchPromo({ type: 'reasonChanged', reason: event.target.value })
          }
          maxLength={64}
          disabled={promo.busy}
          className="field min-h-11 w-full disabled:cursor-not-allowed disabled:opacity-60"
        />
        <p className="mt-2 text-xs text-ink-3">
          Examples: beta_tester, friend, review
        </p>
      </ConfirmDialog>

      <ConfirmDialog
        open={showDelete}
        title="Permanently delete account and data"
        message={`This starts the durable deletion process for ${user.email}. It removes the authentication account, Hermes messenger data, remote attachments, synced records, and linked entitlement metadata, then verifies completion. This cannot be undone.`}
        confirmLabel={
          deleting
            ? 'Deleting...'
            : deleteHistorical
              ? 'Deletion complete'
              : deletePausedReason !== null
                ? 'Retry'
                : 'Delete Everything'
        }
        destructive
        busy={deleting}
        confirmDisabled={deleteHistorical || !matchesDeletionConfirmation(deleteConfirmation, user.email)}
        error={deleteError ? <AdminErrorMessage error={deleteError} /> : null}
        onConfirm={handleDelete}
        onCancel={cancelDelete}
      >
        <label
          htmlFor="delete-confirmation"
          className="mb-1 block text-sm font-medium text-ink-2"
        >
          Type {deletionConfirmationPhrase(user.email)} to confirm
        </label>
        <input
          id="delete-confirmation"
          type="text"
          value={deleteConfirmation}
          onChange={(event) => setDeleteConfirmation(event.target.value)}
          disabled={deleting}
          aria-describedby="delete-confirmation-hint"
          className="field min-h-11 w-full font-mono disabled:cursor-not-allowed disabled:opacity-60"
        />
        <p id="delete-confirmation-hint" className="mt-2 text-xs text-ink-3">
          Required before deleting this account.
        </p>
        <div className="mt-3 space-y-3 text-sm leading-6 text-ink-2">
          {deleteHistorical ? (
            <p>
              The server confirmed account deletion, but this older record
              predates Hermes cleanup proof.
            </p>
          ) : (
            <p>
              The operation is safe to retry and will remain open until the
              server confirms terminal deletion. Do not close this dialog
              while it is working.
            </p>
          )}
          {deleteProgress && (
            <p
              role="status"
              className="rounded-lg border border-signal/30 bg-signal/10 px-3 py-2 text-signal-ink"
            >
              {deleteProgress}
            </p>
          )}
        </div>
      </ConfirmDialog>
    </div>
  );
}
