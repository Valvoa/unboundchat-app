// SPDX-License-Identifier: MIT
import { CONNECTOR_VERSION } from '@/lib/connectorRelease';
import Reveal from './Reveal';

export default function GetStarted() {
  return (
    <section id="start" className="border-t border-white/[0.06] px-6 py-32">
      <div className="mx-auto max-w-[1280px]">
        <Reveal>
          <p className="eyebrow text-brand-cyan">Get started</p>
          <h2 className="home-heading font-display mt-6">Have a server? One command.<br /><span className="text-white/35">No server? A few taps.</span></h2>
        </Reveal>
        <div className="mt-[70px] grid gap-7 lg:grid-cols-2">
          <Reveal className="min-w-0 rounded-[32px] border border-white/10 bg-[#0a101c] p-6 lg:p-10">
            <p className="text-[15px] text-white/50">Already run Hermes or OpenClaw?</p>
            <h3 className="font-display mt-2.5 text-[clamp(2.5rem,4vw,3.25rem)] leading-none">Pair it in three steps.</h3>
            <ol className="mt-7 space-y-3">
              {['Open the app and ask for a command.', 'Run it on your server.', 'Start chatting, end-to-end encrypted.'].map((step, i) => <li key={step} className="flex items-baseline gap-3.5 text-white/75"><span className="font-code w-[18px] shrink-0 text-xs text-brand-cyan">{i + 1}</span>{step}</li>)}
            </ol>
            <pre className="font-code mt-[22px] whitespace-pre-wrap break-words rounded-2xl border border-white/[0.07] bg-black/45 px-[18px] py-4 text-[13px] leading-relaxed text-white/85"><code><span className="text-white/35"># Example. Copy your own command from the app.</span>{'\n'}curl -fsSL https://unboundchat.net/connector/install.sh | sh -s -- \{'\n'}  --version {CONNECTOR_VERSION} --user --pair <span className="text-brand-cyan">&apos;YOUR-ONE-TIME-CODE&apos;</span></code></pre>
            <a className="mt-6 inline-flex min-h-11 items-center font-medium text-brand-cyan" href="/connector/">Read the setup guide →</a>
          </Reveal>
          <Reveal delay={0.1} className="min-w-0 rounded-[32px] border border-white/10 bg-[#0a101c] p-6 lg:p-10">
            <p className="text-[15px] text-white/50">No server yet?</p>
            <h3 className="font-display mt-2.5 text-[clamp(2.5rem,4vw,3.25rem)] leading-none">The app sets one up.</h3>
            <p className="mt-5 leading-relaxed text-white/60">It creates a server with Hermes on your own Hetzner or DigitalOcean account, pairs it in Encrypted mode and checks that your chosen model answers. Your cloud provider bills you directly.</p>
            <ul aria-hidden="true" className="mt-6 space-y-3 text-[15px] text-white/75">
              {['Creating your server', 'Starting your server', 'Installing Hermes and connecting', 'Checking that your model answers…'].map((step, i) => <li className="flex items-center gap-3" key={step}><span className={`flex h-5 w-5 shrink-0 items-center justify-center rounded-full text-[11px] text-brand-cyan ${i === 3 ? 'border-2 border-brand-cyan border-r-transparent' : 'bg-brand-cyan/[0.16]'}`}>{i < 3 ? '✓' : ''}</span>{step}</li>)}
            </ul>
            <div className="mt-[22px] flex flex-wrap gap-2.5"><span className="home-chip">Hetzner</span><span className="home-chip">DigitalOcean</span></div>
            <p className="mt-5 text-[13px] leading-relaxed text-white/40">Your cloud token stays on your phone. The cloud provider can access servers that run on its platform.</p>
          </Reveal>
        </div>
      </div>
    </section>
  );
}
