// SPDX-License-Identifier: MIT
import { KeyRound } from 'lucide-react';
import EmptyState from '@/components/ui/empty-state';
import SectionTitle from '@/components/ui/section-title';
import { maxOf, pct, tokenColor } from '@/components/viz/scale';
import type { ActivationFunnel } from '@/lib/api/admin-data';
import { formatNumber, formatRatio, formatUtcDate } from '@/lib/utils/format';

const STEP_LABELS: Record<string, string> = {
  install: 'Installed',
  first_conversation: 'Started a conversation',
  first_message: 'Sent a message',
};

const STAGE_ALPHA = [0.45, 0.7, 1];
const BAR_W = 110;
const GAP = (1000 - BAR_W * 3) / 2;
const H = 300;

// The funnel drawn as a flow: each stage is a column as tall as its cohort,
// the retained devices ride a ribbon to the next stage, and the ones that
// left peel away below it. Numbers sit above, never inside the marks.
function FlowDiagram({ data }: { data: ActivationFunnel }) {
  const installs = data.steps[0].devices;
  const heights = data.steps.map((step) => (installs > 0 ? (step.devices / installs) * H : 0));
  const x = (i: number) => i * (BAR_W + GAP);
  return (
    <div>
      <ol className="relative grid grid-cols-3 gap-4" aria-label="Funnel steps">
        {data.steps.map((step, index) => {
          const previous = index > 0 ? data.steps[index - 1].devices : null;
          return (
            <li key={step.step} className={index === 1 ? 'md:text-center' : index === 2 ? 'md:text-right' : ''}>
              <p className="kicker">Step {index + 1}</p>
              <p className="mt-1 text-sm font-medium text-ink-2">{STEP_LABELS[step.step]}</p>
              <p className="mt-1 text-4xl font-semibold tracking-tight text-ink md:text-5xl">{formatNumber(step.devices)}</p>
              <p className="mt-1 text-xs text-ink-3">
                {previous === null
                  ? 'Install cohort'
                  : `${formatRatio(step.devices, previous)} of previous step · ${formatRatio(step.devices, installs)} of installs`}
              </p>
            </li>
          );
        })}
      </ol>
      <div className="relative mt-6 h-[160px] md:h-[210px]" aria-hidden="true">
        <svg viewBox={`0 0 1000 ${H + 30}`} preserveAspectRatio="none" className="viz-mark absolute inset-0 h-full w-full">
          <defs>
            <linearGradient id="funnel-ribbon" x1="0" y1="0" x2="1" y2="0">
              <stop offset="0" stopColor="rgb(var(--s1))" stopOpacity="0.28" />
              <stop offset="1" stopColor="rgb(var(--s1))" stopOpacity="0.1" />
            </linearGradient>
            <linearGradient id="funnel-drop" x1="0" y1="0" x2="0" y2="1">
              <stop offset="0" stopColor="rgb(var(--crit))" stopOpacity="0.16" />
              <stop offset="1" stopColor="rgb(var(--crit))" stopOpacity="0" />
            </linearGradient>
          </defs>
          {data.steps.slice(0, -1).map((step, i) => {
            const x0 = x(i) + BAR_W;
            const x1 = x(i + 1);
            const mid = (x0 + x1) / 2;
            return (
              <g key={step.step}>
                <path
                  d={`M${x0},0 L${x1},0 L${x1},${heights[i + 1]} C${mid},${heights[i + 1]} ${mid},${heights[i + 1]} ${x0},${heights[i + 1]} Z`}
                  fill="url(#funnel-ribbon)"
                />
                <path
                  d={`M${x0},${heights[i + 1]} C${mid},${heights[i + 1]} ${mid},${H + 30} ${x1 - 20},${H + 30} L${x0},${H + 30} L${x0},${heights[i]} Z`}
                  fill="url(#funnel-drop)"
                />
              </g>
            );
          })}
          {heights.map((height, i) => (
            <rect key={i} x={x(i)} y={0} width={BAR_W} height={Math.max(height, 2)} fill={tokenColor('s1', STAGE_ALPHA[i])} />
          ))}
        </svg>
        {data.steps.slice(1).map((step, i) => {
          const lost = data.steps[i].devices - step.devices;
          return (
            <span
              key={step.step}
              className="num absolute bottom-1 -translate-x-1/2 whitespace-nowrap rounded-full border border-crit/25 bg-surface px-2 py-0.5 text-[11px] font-medium text-crit-ink"
              style={{ left: `${((x(i) + BAR_W + x(i + 1)) / 2) / 10}%` }}
            >
              −{formatNumber(lost)} left
            </span>
          );
        })}
      </div>
    </div>
  );
}

function CohortRows({ cohorts }: { cohorts: ActivationFunnel['cohorts'] }) {
  if (cohorts.length === 0) return <EmptyState title="No installs in this window" compact />;
  const max = maxOf(cohorts.map((cohort) => cohort.installs));
  return (
    <div className="relative overflow-x-auto">
      <table className="ledger">
        <caption className="sr-only">Weekly install cohorts (weeks start Monday, UTC)</caption>
        <thead>
          <tr>
            <th scope="col">Week of</th>
            <th scope="col" className="w-[40%]">Installs → conversation → message</th>
            <th scope="col">Installs</th>
            <th scope="col">Conversation</th>
            <th scope="col">Message</th>
            <th scope="col">Install → message</th>
            <th scope="col">Own API key</th>
          </tr>
        </thead>
        <tbody>
          {cohorts.map((cohort) => (
            <tr key={cohort.week_start}>
              <td className="whitespace-nowrap font-medium text-ink">{formatUtcDate(cohort.week_start)}</td>
              <td aria-hidden="true">
                <span className="relative block h-4">
                  {[cohort.installs, cohort.first_conversation, cohort.first_message].map((value, i) => (
                    <span
                      key={i}
                      className="viz-mark absolute inset-y-0 left-0 rounded-r-sm"
                      style={{ width: `${pct(value, max)}%`, background: tokenColor('s1', STAGE_ALPHA[i]) }}
                    />
                  ))}
                </span>
              </td>
              <td>{formatNumber(cohort.installs)}</td>
              <td>{formatNumber(cohort.first_conversation)}</td>
              <td>{formatNumber(cohort.first_message)}</td>
              <td className="font-semibold text-ink">{formatRatio(cohort.first_message, cohort.installs)}</td>
              <td>{formatNumber(cohort.api_key_added)}</td>
            </tr>
          ))}
        </tbody>
      </table>
    </div>
  );
}

// Install-cohort funnel: every step is a subset of the one before it, so each
// conversion is between 0% and 100% by construction.
export default function FunnelView({ data }: { data: ActivationFunnel }) {
  const installs = data.steps[0].devices;
  return (
    <div className="space-y-8">
      <div className="card p-6 md:p-8">
        <p className="mb-6 text-sm text-ink-3">
          Devices whose first install falls between {formatUtcDate(data.window.start_date)} and{' '}
          {formatUtcDate(data.window.end_date_exclusive)} (exclusive, UTC), followed to each later
          step.
        </p>
        {installs === 0 ? (
          <EmptyState title="No installs in this window" hint="The flow appears as soon as a device installs the app." />
        ) : (
          <FlowDiagram data={data} />
        )}
        <div className="mt-6 flex items-start gap-3 rounded-xl border border-dashed border-line-strong bg-sunk/50 p-4">
          <KeyRound className="mt-0.5 h-4 w-4 shrink-0 text-byok-ink" aria-hidden="true" />
          <p className="text-sm text-ink-2">
            Added their own API key: <span className="num font-semibold text-ink">{formatNumber(data.api_key_added)}</span>{' '}
            ({formatRatio(data.api_key_added, installs)} of installs). Free-tier devices can message without a key, so
            this is reported beside the funnel, not as a step.
          </p>
        </div>
      </div>
      <div>
        <SectionTitle title="Weekly install cohorts" note="Weeks start Monday, UTC. Bars share one scale across weeks." />
        <div className="card">
          <CohortRows cohorts={data.cohorts} />
        </div>
      </div>
    </div>
  );
}
