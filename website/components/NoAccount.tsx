// SPDX-License-Identifier: MIT
import Reveal from './Reveal';

const words = ['harbor', 'velvet', 'orbit', 'maple', 'lantern', 'quiet', 'ember', 'tide', 'summit', 'linen', 'cobalt', 'fable'];

export default function NoAccount() {
  return (
    <section className="border-y border-white/10 bg-[#070b14] px-6 py-[90px]">
      <Reveal className="mx-auto grid max-w-[1280px] items-center gap-12 lg:grid-cols-2 lg:gap-20">
        <div>
          <h2 className="font-display text-[clamp(3rem,5.3vw,4.75rem)] leading-[0.95]">No account needed.</h2>
          <p className="home-lead mt-6 max-w-[520px]">Connecting your own agent needs no UnboundChat account. An account is only for paid features and for syncing ordinary chats, and it does not need your email: a recovery phrase is enough.</p>
        </div>
        <div aria-hidden="true" className="grid grid-cols-2 gap-2.5 sm:grid-cols-4">{words.map((word, i) => <span key={word} className="font-code rounded-xl border border-white/10 px-3 py-2.5 text-[13px] text-white/70"><span className="mr-2 text-white/30">{i + 1}</span>{word}</span>)}</div>
      </Reveal>
    </section>
  );
}
