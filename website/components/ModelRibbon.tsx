// SPDX-License-Identifier: MIT
const families = ['Hermes', 'OpenClaw', 'your server', 'your phone', 'your rules'];
const traits = ['end-to-end encrypted', 'one-tap approvals', 'files & photos', 'voice notes', 'notifications', 'history import', 'no account needed', 'Hetzner · DigitalOcean'];

function Track({ items, reverse, serif }: { items: string[]; reverse?: boolean; serif?: boolean }) {
  const doubled = [...items, ...items];
  return (
    <div className={`ribbon-track flex w-max items-center ${reverse ? 'reverse' : ''}`}>
      {doubled.map((item, i) => (
        <span key={i} className="flex items-center">
          <span className={serif ? 'font-display px-8 text-5xl md:text-6xl' : 'eyebrow px-6 text-sm'}>{item}</span>
          <span className={serif ? 'h-3 w-3 rotate-45 rounded-[2px] bg-brand-cyan' : 'h-1 w-1 rounded-full bg-current opacity-50'} />
        </span>
      ))}
    </div>
  );
}

/** Two crossing bands of model families and capabilities. Purely decorative. */
export default function ModelRibbon() {
  return (
    <div aria-hidden="true" className="ribbon relative h-56 overflow-hidden md:h-[280px]">
      <div className="absolute left-[-5%] right-[-5%] top-[36%] -translate-y-1/2 -rotate-2 border-y border-white/10 bg-[#0a101c] py-5 text-white">
        <Track items={families} serif />
      </div>
      <div className="absolute left-[-5%] right-[-5%] top-[66%] -translate-y-1/2 rotate-[3deg] bg-brand-cyan py-3 text-[#04060b] shadow-[0_20px_60px_-20px_rgba(116,239,255,0.6)]">
        <Track items={traits} reverse />
      </div>
    </div>
  );
}
