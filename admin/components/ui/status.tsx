// SPDX-License-Identifier: MIT
import { CircleAlert, CircleCheck, CircleDashed, Info, OctagonAlert } from 'lucide-react';

export type Tone = 'ok' | 'warn' | 'crit' | 'info' | 'unknown';

export const TONE_TEXT: Record<Tone, string> = {
  ok: 'text-ok-ink',
  warn: 'text-warn-ink',
  crit: 'text-crit-ink',
  info: 'text-signal-ink',
  unknown: 'text-ink-3',
};

export const TONE_TOKEN: Record<Tone, string> = {
  ok: 'ok',
  warn: 'warn',
  crit: 'crit',
  info: 'signal',
  unknown: 'ink-3',
};

const TONE_WORD: Record<Tone, string> = {
  ok: 'OK',
  warn: 'Watch',
  crit: 'Act now',
  info: 'Note',
  unknown: 'Unknown',
};

export function StatusIcon({ tone, className = 'h-4 w-4' }: { tone: Tone; className?: string }) {
  const Icon = tone === 'ok' ? CircleCheck
    : tone === 'warn' ? CircleAlert
    : tone === 'crit' ? OctagonAlert
    : tone === 'info' ? Info : CircleDashed;
  return <Icon className={`${className} shrink-0 ${TONE_TEXT[tone]}`} aria-hidden="true" />;
}

// Status is never color alone: icon + word, tinted.
export function StatusPill({ tone, children }: { tone: Tone; children?: React.ReactNode }) {
  const bg = tone === 'ok' ? 'bg-ok/10 border-ok/25'
    : tone === 'warn' ? 'bg-warn/10 border-warn/30'
    : tone === 'crit' ? 'bg-crit/10 border-crit/30'
    : tone === 'info' ? 'bg-signal/10 border-signal/25' : 'bg-sunk border-line';
  return (
    <span className={`inline-flex items-center gap-1 rounded-full border px-2 py-0.5 text-xs font-medium ${bg} ${TONE_TEXT[tone]}`}>
      <StatusIcon tone={tone} className="h-3.5 w-3.5" />
      {children ?? TONE_WORD[tone]}
    </span>
  );
}
