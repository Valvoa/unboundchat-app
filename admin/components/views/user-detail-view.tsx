// SPDX-License-Identifier: MIT
import type { ReactNode } from 'react';
import { Laptop, Monitor, Smartphone, Tablet } from 'lucide-react';
import { BucketBadge } from '@/components/views/subscriptions-view';
import { RecencyPill } from '@/components/views/users-view';
import EmptyState from '@/components/ui/empty-state';
import type { CostEvent, UserDetail } from '@/lib/api/admin-data';
import { formatBytes, formatDateTime, formatNumber, formatUsd, timeAgo } from '@/lib/utils/format';

function Fact({ label, children }: { label: string; children: ReactNode }) {
  return (
    <div className="min-w-0">
      <dt className="text-[11px] text-ink-3">{label}</dt>
      <dd className="mt-0.5 break-words text-sm text-ink">{children}</dd>
    </div>
  );
}

function Panel({ title, accent, children, className = '' }: { title: string; accent?: string; children: ReactNode; className?: string }) {
  return (
    <section className={`card relative overflow-hidden p-5 ${className}`} aria-label={title}>
      {accent ? <span className="absolute inset-x-0 top-0 h-[3px]" style={{ background: `rgb(var(--${accent}))` }} aria-hidden="true" /> : null}
      <h2 className="kicker mb-4">{title}</h2>
      {children}
    </section>
  );
}

interface Moment {
  key: string;
  label: string;
  at: number;
  future?: boolean;
}

// The account's life on one axis: from sign-up to today, and past today to
// when the current entitlement ends. Labels alternate above and below.
function Lifeline({ data, now }: { data: UserDetail; now: number }) {
  const { user, subscription: sub } = data;
  const raw: { key: string; label: string; at: string | null }[] = [
    { key: 'created', label: 'Account created', at: user.account_created_at },
    { key: 'sync', label: 'Sync enabled', at: user.sync_enabled_at },
    { key: 'trial', label: 'Trial started', at: sub.trial_started_at },
    { key: 'paid', label: 'Paid from', at: sub.started_at },
    { key: 'promo', label: 'Promo granted', at: sub.promo_granted_at },
    { key: 'signin', label: 'Last sign-in', at: user.last_sign_in_at },
    { key: 'lastsync', label: 'Last sync', at: user.last_sync_at },
    { key: 'lastused', label: 'Last used', at: data.activity.last_used_at },
    { key: 'expires', label: sub.auto_renew_enabled ? 'Renews' : 'Paid until', at: sub.expires_at },
    { key: 'trial-end', label: 'Trial ends', at: sub.trial_expires_at && Date.parse(sub.trial_expires_at) > now ? sub.trial_expires_at : null },
    { key: 'promo-end', label: 'Promo ends', at: sub.promo_expires_at },
  ];
  const moments: Moment[] = raw
    .filter((m): m is { key: string; label: string; at: string } => m.at !== null && Number.isFinite(Date.parse(m.at)))
    .map((m) => ({ key: m.key, label: m.label, at: Date.parse(m.at), future: Date.parse(m.at) > now }))
    .sort((a, b) => a.at - b.at);
  if (moments.length === 0) return null;
  const start = Math.min(moments[0].at, now);
  const end = Math.max(moments[moments.length - 1].at, now);
  const span = Math.max(end - start, 1);
  const x = (at: number) => ((at - start) / span) * 100;
  // Moments closer than ~9% of the axis share one marker and one label stack.
  const clusters: Moment[][] = [];
  moments.forEach((moment) => {
    const last = clusters[clusters.length - 1];
    if (last && x(moment.at) - x(last[0].at) < 9) last.push(moment);
    else clusters.push([moment]);
  });
  const date = (at: number) => new Date(at).toLocaleDateString('en-US', { month: 'short', day: 'numeric', year: 'numeric', timeZone: 'UTC' });
  const tallest = clusters.reduce((max, cluster) => Math.max(max, cluster.length), 1);
  const height = 2 * (tallest * 20 + 44);
  return (
    <div className="card relative px-5 py-2 sm:px-6">
      {/* Phones: the same moments as a vertical list, never a sideways scroll. */}
      <ol className="relative my-3 space-y-3 border-l border-line-strong pl-5 sm:hidden" aria-label="Account timeline">
        {moments.map((moment, i) => {
          const nowHere = !moment.future && moments[i + 1]?.future;
          return (
            <li key={moment.key} className="relative">
              <span className={`absolute -left-[26px] top-1 h-3 w-3 rounded-full ring-2 ring-surface ${moment.future ? 'border-2 border-signal bg-surface' : 'bg-ink'}`} aria-hidden="true" />
              <span className="text-xs font-medium text-ink">{moment.label}</span>{' '}
              <span className="num text-[11px] text-ink-3">{date(moment.at)}</span>
              {nowHere ? (
                <span className="mt-3 flex items-center gap-2 font-mono text-[10px] uppercase text-signal-ink" aria-hidden="true">
                  <span className="h-px w-4 bg-signal" /> now
                </span>
              ) : null}
            </li>
          );
        })}
      </ol>
      <ol className="relative mx-6 hidden sm:block" style={{ height }} aria-label="Account timeline">
        <li aria-hidden="true" className="absolute inset-x-0 top-1/2 h-px bg-line-strong" />
        <li aria-hidden="true" className="absolute top-1/2 border-t border-dashed border-signal" style={{ left: `${x(now)}%`, right: 0 }} />
        <li aria-hidden="true" className="absolute bottom-3 top-3 w-px bg-signal/40" style={{ left: `${x(now)}%` }}>
          <span className="absolute left-1.5 top-0 font-mono text-[10px] uppercase text-signal-ink">now</span>
        </li>
        {clusters.map((cluster, i) => {
          const above = i % 2 === 0;
          const left = x(cluster[0].at);
          const align = left > 80 ? 'right-0 text-right' : left < 12 ? '-left-1' : 'left-1/2 -translate-x-1/2 text-center';
          const future = cluster.every((moment) => moment.future);
          return (
            <li key={cluster[0].key} className="absolute top-1/2" style={{ left: `${left}%` }}>
              <span className={`absolute -left-[6px] -top-[6px] h-3 w-3 rounded-full ring-2 ring-surface ${future ? 'border-2 border-signal bg-surface' : 'bg-ink'}`} aria-hidden="true" />
              <span className={`absolute left-0 w-px bg-line-strong ${above ? 'bottom-2 h-4' : 'top-2 h-4'}`} aria-hidden="true" />
              <ul className={`absolute w-max max-w-48 space-y-1 ${align} ${above ? 'bottom-7' : 'top-7'}`}>
                {cluster.map((moment) => (
                  <li key={moment.key} className="leading-tight">
                    <span className="text-xs font-medium text-ink">{moment.label}</span>{' '}
                    <span className="num text-[11px] text-ink-3">{date(moment.at)}</span>
                  </li>
                ))}
              </ul>
            </li>
          );
        })}
      </ol>
    </div>
  );
}

// How the account uses the app: last used across devices, then 7 and 30 days.
function ActivityStrip({ activity }: { activity: UserDetail['activity'] }) {
  return (
    <dl className="grid grid-cols-2 gap-px overflow-hidden rounded-card border border-line bg-line md:grid-cols-4">
      <div className="bg-surface px-4 py-3.5">
        <dt className="kicker">Last used</dt>
        <dd className="mt-1.5"><RecencyPill recency={activity.recency} at={activity.last_used_at} /></dd>
      </div>
      <div className="bg-surface px-4 py-3.5">
        <dt className="kicker">Last 7 days</dt>
        <dd className="num mt-1 text-sm text-ink-2"><span className="text-xl font-semibold text-ink">{formatNumber(activity.sessions_7d)}</span> sessions · {formatNumber(activity.minutes_7d)} min</dd>
      </div>
      <div className="bg-surface px-4 py-3.5">
        <dt className="kicker">Last 30 days</dt>
        <dd className="num mt-1 text-sm text-ink-2"><span className="text-xl font-semibold text-ink">{formatNumber(activity.sessions_30d)}</span> sessions · {formatNumber(activity.minutes_30d)} min</dd>
      </div>
      <div className="bg-surface px-4 py-3.5">
        <dt className="kicker">Messages · 30 days</dt>
        <dd className="num mt-1 text-xl font-semibold text-ink">{formatNumber(activity.messages_30d)}</dd>
      </div>
    </dl>
  );
}

function DeviceGlyph({ platform }: { platform: string | null }) {
  const Icon = platform === 'android' || platform === 'ios' ? Smartphone
    : platform === 'macos' ? Laptop
    : platform === 'ipados' ? Tablet : Monitor;
  return <Icon className="h-5 w-5 text-ink-3" aria-hidden="true" />;
}

export function UserDetailView({ data, now }: { data: UserDetail; now: number }) {
  const { user, counts, subscription: sub, free_tier: free, costs, deletion } = data;
  const receipt = deletion.receipt;
  return (
    <div className="space-y-6">
      <p className="text-sm text-ink-3">
        Account created {formatDateTime(user.account_created_at)} · last sign-in {timeAgo(user.last_sign_in_at)} ·
        last sync {timeAgo(user.last_sync_at)}
      </p>
      <ActivityStrip activity={data.activity} />
      <Lifeline data={data} now={now} />

      <div className="grid grid-cols-1 gap-6 lg:grid-cols-12">
        <Panel title="Entitlement" accent="s1" className="lg:col-span-5">
          <dl className="grid grid-cols-2 gap-x-4 gap-y-3">
            <Fact label="Bucket"><BucketBadge bucket={sub.bucket} /></Fact>
            <Fact label="Plan / status"><span className="font-mono text-xs">{[sub.plan_id, sub.status].filter(Boolean).join(' · ') || '—'}</span></Fact>
            <Fact label="Store">{sub.store ?? '—'}{sub.environment && sub.environment !== 'production' ? ` (${sub.environment})` : ''}</Fact>
            <Fact label="Auto-renew">{sub.auto_renew_enabled === null ? '—' : sub.auto_renew_enabled ? 'On' : 'Off'}</Fact>
            <Fact label="Paid until">{formatDateTime(sub.expires_at)}</Fact>
            <Fact label="Trial until">{formatDateTime(sub.trial_expires_at)}</Fact>
            <div className="col-span-2">
              <Fact label="Promo">
                {sub.has_promo_access ? `${sub.promo_reason ?? 'promo'} until ${sub.promo_expires_at ? formatDateTime(sub.promo_expires_at) : 'no expiry'}` : 'None'}
              </Fact>
            </div>
          </dl>
        </Panel>

        <Panel title="Synced data" className="lg:col-span-7">
          <dl className="grid grid-cols-2 gap-x-6 gap-y-4 sm:grid-cols-4">
            {[
              ['Conversations', formatNumber(counts.conversations)],
              ['Messages', formatNumber(counts.messages)],
              ['Attachments', formatNumber(counts.attachments)],
              ['Storage', formatBytes(counts.storage_bytes)],
            ].map(([label, value]) => (
              <div key={label}>
                <dt className="text-[11px] text-ink-3">{label}</dt>
                <dd className="mt-0.5 text-2xl font-semibold tracking-tight text-ink">{value}</dd>
              </div>
            ))}
          </dl>
          <dl className="mt-5 grid grid-cols-2 gap-x-4 gap-y-3 border-t border-line pt-4 sm:grid-cols-4">
            <Fact label="Agent runs">{formatNumber(counts.agent_runs)}</Fact>
            <Fact label="Failed decryptions">
              <span className={user.failed_decryption_attempts > 0 ? 'font-semibold text-warn-ink' : ''}>{formatNumber(user.failed_decryption_attempts)}</span>
            </Fact>
            <Fact label="Sync enabled">{formatDateTime(user.sync_enabled_at)}</Fact>
            <Fact label="Support submissions">{formatNumber(counts.support_submissions)}</Fact>
          </dl>
        </Panel>

        <Panel title={`Own API spend, last ${costs.window_days} UTC days`} accent="byok" className="lg:col-span-5">
          <dl className="grid grid-cols-2 gap-x-4 gap-y-3">
            <div className="col-span-2">
              <dt className="text-[11px] text-ink-3">Total</dt>
              <dd className="num text-3xl font-semibold tracking-tight text-ink">{formatUsd(costs.cost + costs.search_cost, 4)}</dd>
            </div>
            <Fact label="Requests">{formatNumber(costs.events)}</Fact>
            <Fact label="Model">{formatUsd(costs.cost, 4)}</Fact>
            <Fact label="Web search">{formatUsd(costs.search_cost, 4)}</Fact>
            <Fact label="Prompt tokens">{formatNumber(costs.prompt_tokens)}</Fact>
            <Fact label="Completion tokens">{formatNumber(costs.completion_tokens)}</Fact>
          </dl>
          <p className="mt-3 text-[11px] text-byok-ink">Paid by the user to their provider, not by you.</p>
        </Panel>

        <Panel title="Free tier (registered devices)" accent="signal" className="lg:col-span-4">
          <dl className="grid grid-cols-2 gap-x-4 gap-y-3">
            <Fact label="Devices used it">{formatNumber(free.devices)}</Fact>
            <Fact label="Exhausted">{formatNumber(free.exhausted_devices)}</Fact>
            <Fact label="Messages">{formatNumber(free.messages_used)}</Fact>
            <Fact label="Your cost">{formatUsd(free.total_cost_usd, 4)}</Fact>
            <Fact label="Last used">{formatDateTime(free.last_used_at)}</Fact>
          </dl>
        </Panel>

        <Panel title="Account deletion" className="lg:col-span-3">
          {receipt ? (
            <dl className="grid grid-cols-2 gap-x-4 gap-y-3">
              <Fact label="Status">{receipt.status ?? '—'}</Fact>
              <Fact label="Attempts">{receipt.attempt_count ?? '—'}</Fact>
              <Fact label="Last error">{receipt.last_error_code ?? '—'}</Fact>
              <Fact label="Updated">{formatDateTime(receipt.updated_at)}</Fact>
            </dl>
          ) : (
            <p className="text-sm text-ink-2">No deletion requested{deletion.tombstoned ? ' (tombstone present)' : ''}.</p>
          )}
        </Panel>
      </div>

      <section aria-labelledby="devices-title">
        <h2 id="devices-title" className="mb-3 text-sm font-semibold text-ink">
          Registered devices <span className="font-normal text-ink-3">({user.device_count} reported by sync)</span>
        </h2>
        {data.devices.length === 0 ? <EmptyState title="No registered devices" compact /> : (
          <ul className="grid grid-cols-1 gap-3 sm:grid-cols-2 xl:grid-cols-3">
            {data.devices.map((device) => (
              <li key={device.device_id} className={`card p-4 ${device.is_active === false ? 'opacity-70' : ''}`}>
                <div className="flex items-start gap-3">
                  <DeviceGlyph platform={device.platform} />
                  <div className="min-w-0 flex-1">
                    <p className="truncate font-medium text-ink">{device.device_name ?? '—'}</p>
                    <p className="truncate font-mono text-[11px] text-ink-3">{device.device_id}</p>
                  </div>
                  <span className={`inline-flex items-center gap-1 text-[11px] ${device.is_active ? 'text-ok-ink' : 'text-ink-3'}`}>
                    <span className={`h-1.5 w-1.5 rounded-full ${device.is_active ? 'bg-ok' : 'bg-ink-3'}`} aria-hidden="true" />
                    {device.is_active === null ? '—' : device.is_active ? 'Active' : 'Inactive'}
                  </span>
                </div>
                <dl className="mt-4 grid grid-cols-2 gap-x-4 gap-y-2">
                  <Fact label="Platform">{device.platform ?? '—'}</Fact>
                  <Fact label="Version">
                    <span className="font-mono text-xs">{device.last_seen_version ?? device.app_version ?? '—'}</span>
                    {device.last_seen_version && device.app_version && device.last_seen_version !== device.app_version
                      ? <span className="ml-1 text-[11px] text-ink-3">(registered {device.app_version})</span> : null}
                  </Fact>
                  <Fact label="Last used">
                    <span title={formatDateTime(device.last_used_at)}>{device.last_used_at ? timeAgo(device.last_used_at) : 'Never'}</span>
                  </Fact>
                  <Fact label="Registered">{formatDateTime(device.first_registered_at)}</Fact>
                </dl>
                <dl className="mt-3 grid grid-cols-4 gap-2 border-t border-line pt-3 text-center">
                  {[
                    ['Sessions', device.sessions_30d],
                    ['Minutes', device.minutes_30d],
                    ['Messages', device.messages_30d],
                    ['Days', device.active_days_30d],
                  ].map(([label, value]) => (
                    <div key={label}>
                      <dt className="text-[10px] text-ink-3">{label}</dt>
                      <dd className={`num text-sm font-semibold ${value === 0 ? 'text-ink-3' : 'text-ink'}`}>{formatNumber(value as number)}</dd>
                    </div>
                  ))}
                </dl>
                <p className="mt-1 text-center text-[10px] text-ink-3">last 30 UTC days</p>
              </li>
            ))}
          </ul>
        )}
      </section>
    </div>
  );
}

export function CostEventsTable({ rows }: { rows: CostEvent[] }) {
  if (rows.length === 0) return <EmptyState title="No cost events in this window" compact />;
  return (
    <div className="card relative overflow-x-auto">
      <table className="ledger">
        <caption className="sr-only">Cost events, newest first</caption>
        <thead>
          <tr>
            <th scope="col">Model</th>
            <th scope="col">Cost</th>
            <th scope="col">Web search</th>
            <th scope="col">Prompt tokens</th>
            <th scope="col">Completion tokens</th>
            <th scope="col">Time</th>
          </tr>
        </thead>
        <tbody>
          {rows.map((row, index) => (
            <tr key={`${row.event_created_at}:${index}`}>
              <td className="font-mono text-xs text-ink">{row.model_id ?? '—'}</td>
              <td>{row.cost === null ? '—' : formatUsd(row.cost, 4)}</td>
              <td>{row.search_cost === null ? '—' : formatUsd(row.search_cost, 4)}</td>
              <td>{row.prompt_tokens === null ? '—' : formatNumber(row.prompt_tokens)}</td>
              <td>{row.completion_tokens === null ? '—' : formatNumber(row.completion_tokens)}</td>
              <td className="whitespace-nowrap text-xs">{formatDateTime(row.event_created_at)}</td>
            </tr>
          ))}
        </tbody>
      </table>
    </div>
  );
}
