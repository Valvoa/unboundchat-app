// SPDX-License-Identifier: MIT
'use client';

import { useState } from 'react';
import { useReducedMotion } from '@/lib/useBrowser';
import Reveal from './Reveal';

function Wire({ encrypted, reducedMotion }: { encrypted: boolean; reducedMotion: boolean }) {
  return (
    <div className={`connect-wire ${encrypted ? 'text-brand-cyan' : 'text-white/55'}`}>
      <span className="font-code absolute left-1/2 top-[-26px] -translate-x-1/2 whitespace-nowrap text-[11px]">{encrypted ? 'x9#Lq…' : 'Clean up…'}</span>
      <svg aria-hidden="true" width="100%" height="100%"><line x1="0" y1="50%" x2="100%" y2="50%" stroke="currentColor" strokeWidth="2" strokeDasharray="6 10" className={reducedMotion ? '' : 'packet-line'} /></svg>
    </div>
  );
}

export default function Connect() {
  const [encrypted, setEncrypted] = useState(true);
  const reducedMotion = useReducedMotion();
  return (
    <section id="connect" className="px-6 py-32">
      <div className="mx-auto grid max-w-[1280px] gap-16 lg:grid-cols-[0.8fr_1.2fr] lg:gap-[70px]">
        <Reveal className="min-w-0">
          <p className="eyebrow text-brand-cyan">Two ways to connect</p>
          <h2 className="home-heading font-display mt-6">You choose<br />who can read.</h2>
          <p className="home-lead mt-[30px] max-w-[470px]">Encrypted mode needs one install command on your agent&apos;s server. Simple mode needs nothing, but our server passes your messages on in the clear. The app always shows which mode an agent uses, and you can switch to Encrypted any time.</p>
          <div className="mt-9 inline-flex rounded-full border border-white/10 p-[5px]" role="group" aria-label="Connection mode">
            {[true, false].map((mode) => (
              <button key={String(mode)} type="button" aria-pressed={encrypted === mode} aria-controls="connection-panel" onClick={() => setEncrypted(mode)} className={`min-h-11 rounded-full px-[22px] text-[15px] ${encrypted === mode ? 'bg-brand-cyan font-semibold text-brand-ink' : 'text-white/60'}`}>
                {mode ? '🔒 Encrypted' : 'Simple'}
              </button>
            ))}
          </div>
          <p className="mt-7 max-w-[470px] border-l border-white/20 pl-4 text-sm leading-relaxed text-white/40">Encrypted mode protects the path between your devices and your server. Your agent, and the AI provider it uses, still see your messages. That is why the agent runs on your server, with the provider you pick.</p>
        </Reveal>
        <Reveal className="min-w-0">
          <div id="connection-panel" role="region" aria-label={encrypted ? 'Encrypted mode' : 'Simple mode'} className="rounded-[28px] border border-white/10 bg-[#070b14] px-7 py-[26px]">
            <h3 className="flex flex-wrap items-center justify-between gap-3 text-[15px] font-semibold">
              <span>{encrypted ? '🔒 Encrypted mode · Hermes or OpenClaw' : 'Simple mode · Hermes only'}</span>
              <span className={`font-code text-xs font-normal ${encrypted ? 'text-brand-cyan' : 'text-brand-ember'}`}>{encrypted ? 'recommended' : 'nothing to install'}</span>
            </h3>
            <div className="connect-path mt-[34px]" aria-hidden="true">
              <div className="connect-node">Your phone{encrypted && <small>encrypts here</small>}</div>
              <Wire encrypted={encrypted} reducedMotion={reducedMotion} />
              <div className="rounded-2xl border border-dashed border-white/20 p-3 text-center text-[13px] text-white/70">UnboundChat {encrypted ? 'relay' : 'server'}<small className={`font-code mt-1 block text-[11px] ${encrypted ? 'text-brand-cyan' : 'text-brand-ember'}`}>{encrypted ? "can't read it" : 'can technically read it'}</small></div>
              <Wire encrypted={encrypted} reducedMotion={reducedMotion} />
              <div className="connect-node !text-left">Your server<br />{encrypted && <span className="connect-pill bg-brand-cyan/[0.12] text-brand-cyan">Unbound Connector</span>}<span className="connect-pill bg-brand-ember/[0.14] text-brand-ember">{encrypted ? 'agent' : 'Hermes'}</span></div>
            </div>
            <p className="mt-5 text-[15px] leading-relaxed text-white/60">{encrypted ? 'Run one command on the server. It installs Unbound Connector, which decrypts on your server and hands the message to your agent.' : 'Sign in with your Hermes gateway and start chatting. Good for trying it out.'}</p>
          </div>
        </Reveal>
      </div>
    </section>
  );
}
