// SPDX-License-Identifier: MIT
import { BUILT_IN_PERSONAS, EXPORT_FORMATS, OPENROUTER_MODELS } from '@/lib/facts';
import Reveal from './Reveal';

const exportOrder = ['PDF', 'Markdown', 'JSON', 'Plain text'] as const;
const exportCopy = exportOrder.filter((format) => EXPORT_FORMATS.includes(format)).map((format) => format === 'Plain text' ? 'text' : format).join(', ');
const chips = ['Vision', 'Voice', 'Reasoning', 'PDFs & documents', 'Web search', 'Folders & search', `Export: ${exportCopy}`, `${BUILT_IN_PERSONAS.length} personas`];
const providers = [['OpenRouter', `${OPENROUTER_MODELS} models, one key`], ['OpenAI', 'direct, with your key'], ['Google Gemini', 'direct, with your key'], ['Your own server', 'Ollama, LM Studio, vLLM…']];

export default function OwnKey() {
  return (
    <section id="chat" className="px-6 py-32">
      <div className="mx-auto grid max-w-[1280px] items-center gap-[70px] lg:grid-cols-[0.9fr_1.1fr]">
        <Reveal className="min-w-0">
          <p className="eyebrow text-brand-cyan">Also inside</p>
          <h2 className="home-heading font-display mt-6">Or just chat,<br /><span className="text-white/35">with your own key.</span></h2>
          <p className="home-lead mt-7 max-w-[520px]">Paste a key and talk to hundreds of models. Requests go straight from your device to the provider, at the provider&apos;s own price. No key yet? A few free messages let you try it on Android, Windows and Linux.</p>
          <ul className="mt-7 flex flex-wrap gap-2.5">{chips.map((chip) => <li key={chip} className="home-chip">{chip}</li>)}</ul>
        </Reveal>
        <Reveal className="grid min-w-0 gap-4 lg:grid-cols-2">
          {providers.map(([name, detail]) => <div key={name} className="rounded-[14px] border border-l-4 border-white/[0.12] border-l-brand-cyan bg-[#0a101c] px-5 py-[18px]"><h3 className="text-lg font-bold">{name}</h3><p className="font-code mt-1 text-xs text-white/45">{detail}</p></div>)}
        </Reveal>
      </div>
    </section>
  );
}
