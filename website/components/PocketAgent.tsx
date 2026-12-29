// SPDX-License-Identifier: MIT
import Reveal from './Reveal';

const features = [
  ['Chats, files, photos, voice', 'Send and receive them the way you would in any messenger.'],
  ['One-tap approvals', 'See the exact request first. Approve or decline it.'],
  ['Questions, answered with a tap', 'When your agent needs a choice, the options are buttons.'],
  ['Notifications', 'Know when your agent replies or needs you, with the app closed.'],
  ['Every conversation is a chat', 'Search, rename and favourite them. Pick an agent like you pick a model.'],
  ['Bring your history', 'Import your earlier Hermes conversations into the app.'],
];

export default function PocketAgent() {
  return (
    <section id="agent" className="relative px-6 py-32 bg-[radial-gradient(circle_at_50%_55%,rgba(13,103,187,0.22),transparent_45%)]">
      <Reveal className="mx-auto max-w-[860px] text-center">
        <p className="eyebrow text-brand-ember">Your agent, in your pocket</p>
        <h2 className="home-heading font-display mt-6">It does the work.<br /><span className="text-white/35">You keep the say.</span></h2>
        <p className="home-lead mx-auto mt-7 max-w-[680px]">Talk to your agent like you talk to a person. See what it is doing, answer its questions with a tap, and approve anything it wants to run before it runs.</p>
      </Reveal>
      <div className="pocket-grid mx-auto mt-20 max-w-[1280px]">
        <Reveal className="pocket-phone mx-auto w-full max-w-[330px]">
          <div aria-hidden="true">
            <div className="relative mx-auto mb-4 w-full max-w-[300px] rounded-[18px] border border-white/[0.12] bg-[#1e2430]/95 px-3.5 py-2.5 text-xs shadow-[0_20px_40px_rgba(0,0,0,0.6)] lg:absolute lg:-top-[78px] lg:left-1/2 lg:-translate-x-1/2">
              <b>Hermes · home-server</b><br /><span className="text-white/60">Two fares tie at €18.50. Which one should I take?</span>
            </div>
            <div className="rounded-[46px] border border-white/15 bg-[#0b0f18] p-3 shadow-[0_60px_120px_-30px_rgba(0,0,0,0.9)]">
              <div className="overflow-hidden rounded-[36px] bg-[#070a11]">
                <div className="flex items-center gap-2.5 border-b border-white/5 px-[18px] pb-3 pt-[22px]">
                  <span className="agent-avatar">H</span><div><div className="text-sm font-semibold">Hermes · home-server</div><div className="text-[11px] text-brand-cyan">🔒 Encrypted · typing…</div></div>
                </div>
                <div className="p-4 text-[13px]">
                  <div className="agent-message !mt-0 !text-[13px]">Book the cheapest train to Zagreb on Friday</div>
                  <div className="agent-tool !text-[11px]"><span className="text-brand-ember">⚙</span> browser · comparing 6 departures</div>
                  <div className="mt-3 max-w-[86%] leading-relaxed text-white/85">Two fares tie at €18.50. Which one should I take?</div>
                  <div className="mt-2.5 flex flex-wrap gap-2 text-xs"><span className="rounded-full border border-brand-cyan/45 px-3 py-[5px] text-brand-cyan">07:12, direct</span><span className="rounded-full border border-white/20 px-3 py-[5px] text-white/60">09:40, one change</span></div>
                  <div className="agent-message !text-[13px]">07:12, direct</div>
                  <div className="mt-3 flex items-center gap-2.5 rounded-[14px] border border-white/[0.08] bg-white/[0.03] px-3 py-2.5"><span className="text-lg text-brand-cyan">▤</span><div><b className="block text-[13px] font-medium">ticket-zagreb-fri.pdf</b><small className="text-white/40">PDF · 212 KB</small></div></div>
                </div>
                <div className="border-t border-white/5 p-3"><div className="rounded-full bg-white/5 px-4 py-2.5 text-xs text-white/40">Message Hermes…</div></div>
              </div>
            </div>
          </div>
        </Reveal>
        <dl className="pocket-features">
          {features.map(([name, detail], i) => (
            <Reveal key={name} className={`pocket-feature pocket-feature-${i + 1}`}>
              <dt className="flex items-center gap-3 text-lg font-semibold"><span className="font-code text-[11px] text-brand-cyan">{String(i + 1).padStart(2, '0')}</span>{name}</dt>
              <dd className="mt-1.5 pl-[30px] text-[15px] leading-relaxed text-white/50">{detail}</dd>
            </Reveal>
          ))}
        </dl>
      </div>
    </section>
  );
}
