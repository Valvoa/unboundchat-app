// SPDX-License-Identifier: MIT
'use client';

import { useEffect, useRef, useState } from 'react';
import DataTable, { type Column } from '@/components/data-table';
import Badge from '@/components/badge';
import ConfirmDialog from '@/components/confirm-dialog';
import { TableSkeleton } from '@/components/loading-skeleton';
import { formatDateTime } from '@/lib/utils/format';
import { Gift, X } from 'lucide-react';
import Masthead from '@/components/ui/masthead';
import EmptyState from '@/components/ui/empty-state';
import { AdminErrorMessage, AdminErrorState } from '@/components/admin-error';
import {
  AdminApiError,
  expectAdminArray,
  expectAdminObject,
  fetchAdminJson,
  normalizeAdminApiError,
} from '@/lib/api/client';

interface PromoUser {
  user_id: string;
  email: string;
  promo_reason: string;
  expires_at: string | null;
  granted_by: string;
  granted_at: string;
}

interface PromoMutationResponse {
  success: unknown;
}

async function fetchUsers(): Promise<PromoUser[]> {
  const data = await fetchAdminJson<unknown>('/api/promo/list', { cache: 'no-store' });
  return expectAdminArray<PromoUser>(data);
}

function expectConfirmedMutation(value: unknown): void {
  const result = expectAdminObject<PromoMutationResponse>(value);
  if (result.success !== true) {
    throw new AdminApiError('INVALID_RESPONSE', 200);
  }
}

export default function PromoPage() {
  const [users, setUsers] = useState<PromoUser[]>([]);
  const [loading, setLoading] = useState(true);
  const [listError, setListError] = useState<AdminApiError | null>(null);
  const [requestGeneration, setRequestGeneration] = useState(0);
  const [grantEmail, setGrantEmail] = useState('');
  const [grantReason, setGrantReason] = useState('promo');
  const [granting, setGranting] = useState(false);
  const [grantError, setGrantError] = useState<AdminApiError | null>(null);
  const [revokeTarget, setRevokeTarget] = useState<PromoUser | null>(null);
  const [revoking, setRevoking] = useState(false);
  const [revokeError, setRevokeError] = useState<AdminApiError | null>(null);
  const mountedRef = useRef(true);

  useEffect(() => {
    mountedRef.current = true;
    return () => {
      mountedRef.current = false;
    };
  }, []);

  useEffect(() => {
    let active = true;

    fetchUsers()
      .then((data) => {
        if (!active) return;
        setUsers(data);
        setListError(null);
      })
      .catch((requestError: unknown) => {
        if (active) setListError(normalizeAdminApiError(requestError));
      })
      .finally(() => {
        if (active) setLoading(false);
      });

    return () => {
      active = false;
    };
  }, [requestGeneration]);

  async function handleGrant(e: React.FormEvent) {
    e.preventDefault();
    if (!grantEmail || granting) return;

    setGranting(true);
    setGrantError(null);
    try {
      const data = await fetchAdminJson<unknown>('/api/promo/grant', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ email: grantEmail, reason: grantReason }),
      });
      expectConfirmedMutation(data);
      if (!mountedRef.current) return;

      setGrantEmail('');
      setGrantReason('promo');
      setRequestGeneration((generation) => generation + 1);
    } catch (requestError: unknown) {
      if (mountedRef.current) {
        setGrantError(normalizeAdminApiError(requestError));
      }
    } finally {
      if (mountedRef.current) setGranting(false);
    }
  }

  async function handleRevoke() {
    if (!revokeTarget || revoking) return;

    setRevoking(true);
    setRevokeError(null);
    try {
      const data = await fetchAdminJson<unknown>('/api/promo/revoke', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ email: revokeTarget.email }),
      });
      expectConfirmedMutation(data);
      if (!mountedRef.current) return;

      setRevokeTarget(null);
      setRequestGeneration((generation) => generation + 1);
    } catch (requestError: unknown) {
      if (mountedRef.current) {
        setRevokeError(normalizeAdminApiError(requestError));
      }
    } finally {
      if (mountedRef.current) setRevoking(false);
    }
  }

  const columns: Column<PromoUser>[] = [
    {
      key: 'email',
      header: 'Email',
      render: (row) => <span className="font-medium text-ink">{row.email}</span>,
    },
    {
      key: 'promo_reason',
      header: 'Reason',
      render: (row) => <Badge variant="yellow">{row.promo_reason}</Badge>,
    },
    {
      key: 'granted_by',
      header: 'Granted By',
      render: (row) => <span className="text-xs">{row.granted_by}</span>,
    },
    {
      key: 'granted_at',
      header: 'Granted',
      render: (row) => <span className="whitespace-nowrap text-xs">{formatDateTime(row.granted_at)}</span>,
    },
    {
      key: 'expires_at',
      header: 'Expires',
      render: (row) => (
        <span className={`whitespace-nowrap text-xs ${row.expires_at ? '' : 'text-ink-3'}`}>
          {row.expires_at ? formatDateTime(row.expires_at) : 'Never'}
        </span>
      ),
    },
    {
      key: 'actions',
      header: '',
      sortable: false,
      render: (row) => (
        <button
          type="button"
          aria-haspopup="dialog"
          aria-label={`Revoke promo access for ${row.email}`}
          onClick={(e) => {
            e.stopPropagation();
            setRevokeError(null);
            setRevokeTarget(row);
          }}
          className="btn-danger min-h-8 px-2.5 text-xs"
        >
          <X className="h-3.5 w-3.5" aria-hidden="true" />
          Revoke
        </button>
      ),
    },
  ];

  const reasons = users.reduce<Record<string, number>>((acc, user) => {
    acc[user.promo_reason] = (acc[user.promo_reason] ?? 0) + 1;
    return acc;
  }, {});

  return (
    <div>
      <Masthead
        section="Money"
        title="Promo"
        lede={loading
          ? 'Hand out Pro access by email, and take it back.'
          : `${users.length} account${users.length === 1 ? ' holds' : 's hold'} promo access. Grants and revocations are written to the audit log.`}
      />

      {/* The grant form, drawn as a voucher: the one thing on this page that gives. */}
      <section aria-labelledby="grant-title" className="relative mb-12 overflow-hidden rounded-[18px] border border-warn/40 bg-warn/[0.06]">
        <div className="absolute inset-y-0 left-[88px] hidden border-l-2 border-dashed border-warn/40 sm:block" aria-hidden="true" />
        <div className="flex flex-col gap-6 p-6 sm:flex-row sm:items-center sm:pl-0">
          <div className="hidden w-[88px] shrink-0 justify-center sm:flex" aria-hidden="true">
            <Gift className="h-8 w-8 text-warn-ink" />
          </div>
          <div className="min-w-0 flex-1 sm:pl-6">
            <h2 id="grant-title" className="font-display text-[1.7rem] leading-tight text-ink">Grant Pro access</h2>
            <p className="mt-1 text-xs text-ink-3">The account must already exist. Access starts immediately.</p>
            <form onSubmit={handleGrant} className="mt-4 flex flex-wrap items-end gap-3">
              <label className="flex min-w-[16rem] flex-1 flex-col gap-1">
                <span className="kicker">Email</span>
                <input
                  type="email"
                  value={grantEmail}
                  onChange={(e) => setGrantEmail(e.target.value)}
                  required
                  autoComplete="off"
                  placeholder="user@example.com"
                  className="field"
                />
              </label>
              <label className="flex w-48 flex-col gap-1">
                <span className="kicker">Reason</span>
                <select
                  value={grantReason}
                  onChange={(e) => setGrantReason(e.target.value)}
                  className="field"
                >
                  <option value="promo">Promo</option>
                  <option value="beta_tester">Beta Tester</option>
                  <option value="friend">Friend</option>
                  <option value="lifetime">Lifetime</option>
                  <option value="review">Review</option>
                </select>
              </label>
              <button type="submit" disabled={granting} className="btn-signal min-h-10 px-4">
                <Gift className="h-4 w-4" aria-hidden="true" />
                {granting ? 'Granting...' : 'Grant'}
              </button>
            </form>
            {grantError && (
              <div className="mt-4">
                <AdminErrorMessage error={grantError} />
              </div>
            )}
          </div>
        </div>
      </section>

      <div className="mb-4 flex flex-wrap items-end justify-between gap-3">
        <div className="flex items-baseline gap-3">
          <h2 className="font-display text-[1.7rem] leading-tight text-ink">Active promo users</h2>
          <Badge variant="yellow">{users.length}</Badge>
        </div>
        {Object.keys(reasons).length > 0 ? (
          <ul className="flex flex-wrap gap-2 text-xs" aria-label="Promo users by reason">
            {Object.entries(reasons).sort((a, b) => b[1] - a[1]).map(([reason, count]) => (
              <li key={reason} className="rounded-full border border-line-strong bg-raised px-2.5 py-1">
                <span className="font-mono text-ink-2">{reason}</span> <span className="num font-semibold text-ink">{count}</span>
              </li>
            ))}
          </ul>
        ) : null}
      </div>

      {loading ? (
        <TableSkeleton />
      ) : listError ? (
        <AdminErrorState
          error={listError}
          onRetry={() => {
            setLoading(true);
            setListError(null);
            setRequestGeneration((generation) => generation + 1);
          }}
        />
      ) : users.length === 0 ? (
        <EmptyState title="Nobody holds promo access" hint="Grants made above appear here." />
      ) : (
        <DataTable
          data={users}
          columns={columns}
          searchKeys={['email', 'promo_reason']}
          searchPlaceholder="Search promo users..."
          getRowKey={(row) => row.user_id}
          caption="Active promo users"
        />
      )}

      <ConfirmDialog
        open={!!revokeTarget}
        title="Revoke Promo Access"
        message={`Remove promo access for ${revokeTarget?.email}? They will lose their Pro features.`}
        confirmLabel={revoking ? 'Revoking...' : 'Revoke Access'}
        destructive
        busy={revoking}
        error={revokeError ? <AdminErrorMessage error={revokeError} /> : null}
        onConfirm={handleRevoke}
        onCancel={() => {
          setRevokeError(null);
          setRevokeTarget(null);
        }}
      />
    </div>
  );
}
