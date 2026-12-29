// SPDX-License-Identifier: MIT
import { Check } from 'lucide-react';
import Reveal from './Reveal';

interface Ticket {
  kicker: string;
  name: string;
  price: string;
  priceNote: string;
  where: string;
  lines: string[];
  footnote: string;
  featured?: boolean;
  tilt: string;
}

const tickets: Ticket[] = [
  {
    kicker: 'Admit one', name: 'Your agent', price: 'Free',
    priceNote: 'no account needed for your agent', where: 'Android · Windows · Linux',
    lines: ['Your Hermes or OpenClaw agent, Encrypted or Simple', 'One-click server on your cloud account', 'Chat with your own keys, every model they reach', 'Web search, backups, export, app lock', 'Folders, custom prompts, usage stats'],
    footnote: 'No key yet? A few free messages let you try chat first.', tilt: 'lg:-rotate-2',
  },
  {
    kicker: 'All access', name: 'Pro', price: 'Subscription',
    priceNote: 'priced in your currency in the app', where: 'Android · Windows · Linux',
    lines: ['Everything in Free', 'Sync of ordinary chats, encrypted on your device', 'On-device agent with approvals'],
    footnote: 'Needs an account, which does not need your email. Billed through Google Play on Android, and through checkout in your browser on Windows and Linux.',
    featured: true, tilt: 'lg:-translate-y-[22px]',
  },
];

function Perforation({ tone }: { tone: string }) {
  return (
    <div aria-hidden="true" className="relative my-6 h-px">
      <div className={`absolute -left-11 -top-3 h-6 w-6 rounded-full ${tone}`} />
      <div className={`absolute -right-11 -top-3 h-6 w-6 rounded-full ${tone}`} />
      <div className="h-px border-t-2 border-dashed border-current opacity-15" />
    </div>
  );
}

export default function Plans() {
  return (
    <section id="plans" className="relative px-6 py-32">
      <Reveal className="mx-auto max-w-[1280px] text-center">
        <p className="eyebrow text-brand-cyan">Plans</p>
        <h2 className="font-display mt-6 home-heading">
          Your agent is free to connect.
        </h2>
        <p className="mx-auto mt-6 max-w-xl text-lg text-white/55">
          The app is free to download. Your server and your AI usage are billed by the providers you choose.
        </p>
      </Reveal>

      <div className="mx-auto mt-20 grid max-w-[980px] items-start gap-[34px] lg:grid-cols-2">
        {tickets.map((t, i) => (
          <Reveal key={t.name} delay={i * 0.1}>
            <article
              className={`relative rounded-[28px] p-9 transition-transform duration-500 hover:rotate-0 ${t.tilt} ${
                t.featured
                  ? 'bg-brand-cyan text-[#04060b] shadow-[0_40px_100px_-30px_rgba(116,239,255,0.55)]'
                  : 'border border-white/10 bg-[#0a101c] text-white'
              }`}
            >
              <p className={`eyebrow ${t.featured ? 'text-[#04060b]/60' : 'text-white/40'}`}>{t.kicker}</p>
              <h3 className="font-display mt-3 text-[56px]">{t.name}</h3>
              <p className={`mt-1 text-sm ${t.featured ? 'text-[#04060b]/70' : 'text-white/45'}`}>{t.where}</p>

              <Perforation tone="bg-[#04060b]" />

              <p className="text-3xl font-semibold tracking-tight">{t.price}</p>
              <p className={`text-sm ${t.featured ? 'text-[#04060b]/65' : 'text-white/45'}`}>{t.priceNote}</p>

              <ul className="font-code mt-6 space-y-2.5 text-[13px]">
                {t.lines.map((line) => (
                  <li key={line} className="flex gap-2.5">
                    <Check className={`mt-0.5 h-4 w-4 shrink-0 ${t.featured ? 'text-[#04060b]' : 'text-brand-cyan'}`} aria-hidden="true" />
                    {line}
                  </li>
                ))}
              </ul>

              <Perforation tone="bg-[#04060b]" />

              <p className={`text-xs leading-relaxed ${t.featured ? 'text-[#04060b]/65' : 'text-white/40'}`}>{t.footnote}</p>
            </article>
          </Reveal>
        ))}
      </div>
    </section>
  );
}
