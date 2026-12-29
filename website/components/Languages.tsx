// SPDX-License-Identifier: MIT
import { INTERFACE_LANGUAGES } from '@/lib/facts';
import Reveal from './Reveal';

// Deterministic variety, so the wall reads as typography rather than a list.
const sizes = ['text-3xl', 'text-5xl', 'text-2xl', 'text-6xl', 'text-4xl', 'text-3xl', 'text-5xl'];
const tones = ['text-white', 'text-white/40', 'text-brand-cyan', 'text-white/70', 'text-white/25', 'text-white/85'];

export default function Languages() {
  return (
    <section aria-labelledby="languages-title" className="relative overflow-hidden px-6 py-32">
      <div className="mx-auto max-w-7xl">
        <Reveal className="flex flex-wrap items-end justify-between gap-6">
          <h2 id="languages-title" className="font-display text-6xl leading-[0.95] md:text-7xl">
            Speaks your language.
            <br />
            <span className="text-white/35">{INTERFACE_LANGUAGES.length} of them.</span>
          </h2>
          <p className="max-w-xs text-white/50">
            The whole interface is translated, including right-to-left layouts for Arabic, Hebrew and Persian.
          </p>
        </Reveal>

        <Reveal delay={0.1}>
          <ul className="mt-16 flex flex-wrap items-baseline gap-x-7 gap-y-4" aria-label="Interface languages">
            {INTERFACE_LANGUAGES.map((lang, i) => (
              <li key={lang.code} className="group relative">
                <span
                  lang={lang.code.replace('_', '-')}
                  dir={'rtl' in lang && lang.rtl ? 'rtl' : undefined}
                  aria-hidden="true"
                  className={`font-display inline-block leading-none transition-colors duration-300 group-hover:text-brand-cyan ${sizes[i % sizes.length]} ${tones[(i * 5) % tones.length]}`}
                >
                  {lang.hello}
                </span>
                <span className="font-code pointer-events-none absolute -bottom-5 left-0 whitespace-nowrap text-[10px] uppercase tracking-widest text-white/0 transition-colors group-hover:text-white/50">
                  {lang.name}
                </span>
                <span className="sr-only">{lang.name}</span>
              </li>
            ))}
          </ul>
        </Reveal>
      </div>
    </section>
  );
}
