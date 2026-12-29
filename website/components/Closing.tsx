// SPDX-License-Identifier: MIT
import { ArrowDownToLine } from 'lucide-react';
import Reveal from './Reveal';

export default function Closing() {
  return (
    <section aria-labelledby="closing-title" className="relative overflow-hidden px-6 py-40">
      <div className="relative mx-auto flex max-w-4xl flex-col items-center text-center">
        <div className="relative h-[170px] w-[170px]" aria-hidden="true">
          {/* eslint-disable-next-line @next/next/no-img-element */}
          <img src="/logo.svg" alt="" className="mark-breathe h-full w-full" />
        </div>

        <Reveal>
          <h2 id="closing-title" className="font-display mt-10 text-[clamp(4rem,8.34vw,7.5rem)] leading-[0.95]">
            Your agent.
            <br />
            <span className="gradient-text">Unbound.</span>
          </h2>
          <div className="mt-11 flex flex-wrap items-center justify-center gap-3.5">
          <a
            href="#download"
            className="inline-flex items-center gap-3 rounded-full bg-brand-cyan py-4 pl-7 pr-8 text-lg font-semibold text-[#04060b] transition-all hover:-translate-y-0.5 hover:shadow-[0_18px_50px_-10px_rgba(116,239,255,0.6)]"
          >
            <ArrowDownToLine className="h-5 w-5" aria-hidden="true" />
            Download UnboundChat
          </a>
          <a href="/connector/" className="inline-flex min-h-11 items-center rounded-full px-5 py-4 text-white/75">Read the setup guide →</a>
          </div>
        </Reveal>
      </div>
    </section>
  );
}
