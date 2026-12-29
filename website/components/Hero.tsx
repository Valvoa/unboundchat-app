// SPDX-License-Identifier: MIT
'use client';

import { ArrowDownToLine } from 'lucide-react';
import { useReducedMotion } from '@/lib/useBrowser';

// Pixels leave the bubble the way they do in the logo: up and to the right.
const pixels = [
  { size: 26, left: 62, top: 38, dx: '180px', dy: '-260px', rot: '40deg', dur: '11s', delay: '0s' },
  { size: 14, left: 68, top: 30, dx: '260px', dy: '-180px', rot: '-30deg', dur: '9s', delay: '1.2s' },
  { size: 20, left: 58, top: 44, dx: '120px', dy: '-340px', rot: '70deg', dur: '13s', delay: '2.4s' },
  { size: 10, left: 70, top: 36, dx: '320px', dy: '-120px', rot: '-60deg', dur: '8s', delay: '3.1s' },
  { size: 16, left: 64, top: 26, dx: '200px', dy: '-300px', rot: '20deg', dur: '10s', delay: '4.4s' },
  { size: 8, left: 72, top: 40, dx: '380px', dy: '-60px', rot: '90deg', dur: '12s', delay: '5.6s' },
  { size: 22, left: 60, top: 34, dx: '90px', dy: '-400px', rot: '-45deg', dur: '14s', delay: '6.5s' },
  { size: 12, left: 66, top: 42, dx: '300px', dy: '-240px', rot: '15deg', dur: '9.5s', delay: '7.7s' },
];

export default function Hero() {
  const reducedMotion = useReducedMotion();

  return (
    <section id="top" className="grain relative isolate overflow-hidden pb-[120px] pt-[110px]">
      <div aria-hidden="true" className="pixel-field absolute inset-0 -z-10" />
      <div
        aria-hidden="true"
        className="absolute -right-40 top-10 -z-10 h-[46rem] w-[46rem] rounded-full bg-[radial-gradient(circle,rgba(24,138,196,0.35),transparent_65%)] blur-2xl"
      />
      <div
        aria-hidden="true"
        className="absolute -bottom-60 -left-40 -z-10 h-[36rem] w-[36rem] rounded-full bg-[radial-gradient(circle,rgba(116,239,255,0.12),transparent_60%)] blur-2xl"
      />

      <div className="mx-auto grid w-full max-w-[1280px] items-center gap-[60px] px-6 lg:grid-cols-[1.12fr_0.88fr] xl:px-0">
        <div>
          <p className="eyebrow flex flex-wrap items-center gap-x-3 gap-y-2 text-white/55">
            <span className="inline-flex h-2 w-2 rounded-full bg-brand-cyan shadow-[0_0_12px_var(--cyan)]" />
            Hermes · OpenClaw
            <span className="text-white/25">/</span>
            Android · Windows · Linux
          </p>

          <h1 className="font-display mt-8 text-[clamp(3rem,9.17vw,8.25rem)] leading-[0.9]">
            Your own agent.
            <br />
            <span className="gradient-text">In your pocket.</span>
          </h1>

          <p className="mt-8 max-w-[600px] text-lg leading-relaxed text-white/65 md:text-[21px]">
            A private app for the AI agent that runs on your own server — Hermes or OpenClaw. Chats, files, approvals and notifications on your phone. End-to-end encrypted, and we never host your agent.
          </p>

          <div className="mt-10 flex flex-wrap items-center gap-4">
            <a
              href="#download"
              className="group inline-flex items-center gap-3 rounded-full bg-brand-cyan py-3.5 pl-6 pr-7 font-semibold text-[#04060b] shadow-[0_0_0_0_rgba(116,239,255,0.5)] transition-all hover:-translate-y-0.5 hover:shadow-[0_18px_50px_-10px_rgba(116,239,255,0.6)]"
            >
              <ArrowDownToLine className="h-5 w-5 transition-transform group-hover:translate-y-0.5" aria-hidden="true" />
              Download free
            </a>
            <a
              href="/connector/"
              className="inline-flex items-center gap-2 rounded-full px-5 py-3.5 text-white/75 transition-colors hover:text-white"
            >
              Connect your agent →
            </a>
          </div>
          <p className="mt-[22px] text-sm text-white/40">No UnboundChat account needed to connect your own agent.</p>
        </div>

        {/* The mark, letting go of its pixels, above a static agent approval. */}
        <div className="relative mx-auto w-full max-w-md" aria-hidden="true">
          <div className="relative mx-auto aspect-square w-full max-w-[340px]">
            {/* eslint-disable-next-line @next/next/no-img-element */}
            <img src="/logo.svg" alt="" className={`${reducedMotion ? '' : 'mark-breathe'} relative z-10 h-full w-full`} />
            {!reducedMotion && pixels.map((p, i) => (
              <span
                key={i}
                className="escaping-pixel"
                style={
                  {
                    width: p.size,
                    height: p.size,
                    left: `${p.left}%`,
                    top: `${p.top}%`,
                    '--dx': p.dx,
                    '--dy': p.dy,
                    '--rot': p.rot,
                    '--dur': p.dur,
                    '--delay': p.delay,
                  } as React.CSSProperties
                }
              />
            ))}
          </div>

          <div className="relative z-20 -mt-14 rounded-[26px] border border-white/10 bg-[#0a101c]/90 p-[18px] shadow-[0_30px_80px_-20px_rgba(0,0,0,0.8)]">
            <div className="flex flex-wrap items-center justify-between gap-2">
              <div className="flex items-center gap-2.5 text-sm font-semibold"><span className="agent-avatar">H</span>Hermes · home-server</div>
              <span className="rounded-full border border-brand-cyan/30 bg-brand-cyan/[0.08] px-2.5 py-1 text-xs text-brand-cyan">🔒 Encrypted</span>
            </div>
            <div className="agent-message">Clean up old Docker images on the server</div>
            <div className="agent-tool"><span className="text-brand-ember">⚙</span> terminal · found 14 unused images, 6.2 GB</div>
            <div className="mt-3 rounded-2xl border border-brand-ember/40 bg-brand-ember/[0.07] p-3.5">
              <div className="flex items-center gap-2 text-[13px] font-semibold"><span className="text-brand-ember">✋</span> Hermes wants to run a command</div>
              <code className="font-code mt-2.5 block break-words rounded-[10px] bg-black/45 px-3 py-2.5 text-xs leading-relaxed text-white/85">docker image prune -a --force</code>
              <div className="mt-3 flex gap-2"><span className="rounded-full bg-brand-cyan px-4 py-2 text-[13px] font-semibold text-brand-ink">✓ Approve</span><span className="rounded-full border border-white/20 px-4 py-2 text-[13px] text-white/70">✕ Decline</span></div>
            </div>
          </div>
        </div>
      </div>
    </section>
  );
}
