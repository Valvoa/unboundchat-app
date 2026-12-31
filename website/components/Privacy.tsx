// SPDX-License-Identifier: MIT
import { SOURCE_CODE_URL } from '@/lib/facts';
import Reveal from './Reveal';

const ledger = [
  { where: 'Talking to your agent', what: 'Encrypted mode: encrypted on your device, decrypted on your server. Our relay stores and forwards it encrypted. Simple mode: it passes our server, which can technically read it.' },
  { where: 'On your device', what: 'Chats live in an encrypted SQLCipher database on the device.' },
  { where: 'Keys and tokens', what: "API keys and cloud tokens use your device's protected storage. Optional sync uploads encrypted copies of API keys to Supabase; we do not store the encryption key." },
  { where: 'Chatting with your own key', what: 'Requests go straight from your device to the provider. Free trial messages go through our server, because we pay for them. By default, published versions 1.5.254 and earlier also send the first message of a chat to OpenRouter to name the chat, through our server if you have no OpenRouter key and free messages are available. Newer app versions use the service that answers the chat, unless you chose another model for chat names. Voice messages go to OpenRouter to become text, unless you choose a model from another provider. You can turn off both helpers in Settings.' },
  { where: 'Ordinary chat sync, if you want it', what: 'Chats are encrypted on your device with AES-256-GCM before upload. We do not store the key. Usage-cost records, such as model, cost, and token counts, are not encrypted this way. Recovery-phrase accounts have one limit, explained on the security page.' },
  { where: 'Diagnostics', what: 'Optional. Newer app versions ask first. An "on" saved by a version that never asked or restored from a backup cannot turn reports on. In published versions 1.5.254 and earlier they are on by default. They include error codes, usage counts, and a limited settings snapshot, and are designed to exclude your messages. A crash report may include some text from an error. Targets are 30 days for logs and 210 days for usage counts. You can turn them off in Settings. On the free plan, some versions before 1.5.50 cannot turn them off; update the app first.' },
];

export default function Privacy() {
  return (
    <section id="privacy" className="paper relative overflow-hidden px-6 py-32">
      <div className="mx-auto max-w-[1280px]">
        <Reveal>
          <p className="eyebrow text-brand-rail">Privacy, itemized</p>
          <h2 className="font-display mt-6 max-w-5xl text-[clamp(3rem,6.67vw,6rem)] leading-[0.95]">
            Where your words go,<br />and who can read them.
          </h2>
        </Reveal>

        <ol className="mt-[70px] grid gap-x-[70px] gap-y-[34px] lg:grid-cols-2">
          {ledger.map((item, i) => (
            <Reveal as="li" key={item.where} delay={(i % 2) * 0.08} className="flex gap-[22px]">
              <span className="font-display w-12 shrink-0 text-5xl leading-none text-brand-rail">{i + 1}</span>
              <div>
                <h3 className="text-lg font-semibold">{item.where}</h3>
                <p className="mt-2 leading-relaxed text-brand-paperink/70">{item.what}</p>
              </div>
            </Reveal>
          ))}
        </ol>
        <Reveal className="mt-[70px] grid gap-[50px] rounded-[32px] bg-brand-paperink p-6 text-brand-paper lg:grid-cols-[1.3fr_1fr] lg:p-[52px]">
          <div>
            <p className="eyebrow text-brand-ember">The honest part</p>
            <p className="font-display mt-4 text-[clamp(2rem,3.2vw,2.875rem)] leading-[1.1]">
              Your agent and its AI provider read what you send them. Everyone in between doesn&apos;t have to.
            </p>
          </div>
          <div className="flex flex-col justify-between gap-8">
            <p className="leading-relaxed text-brand-paper/70">
              Pick Encrypted mode, run the agent on a server you control, and choose its model provider yourself. You can delete your account in the app or ask for it on this website.
            </p>
            <p className="leading-relaxed text-brand-paper/70">
              The app is open source.{' '}
              <a
                href={SOURCE_CODE_URL}
                rel="noreferrer"
                referrerPolicy="no-referrer"
                className="underline hover:text-brand-paper"
              >
                See the code or take part.
              </a>
            </p>
            <div className="flex flex-wrap gap-3">
              <a
                href="/security/"
                className="inline-flex min-h-11 items-center gap-1.5 rounded-full bg-brand-paper px-5 py-2.5 text-sm font-semibold text-brand-paperink [--accent:#74efff] hover:bg-white"
              >
                Security write-up →
              </a>
              <a
                href="/privacy/"
                className="inline-flex min-h-11 items-center gap-1.5 rounded-full border border-brand-paper/25 px-5 py-2.5 text-sm [--accent:#74efff] hover:border-brand-paper/60"
              >
                Privacy policy
              </a>
            </div>
          </div>
        </Reveal>
      </div>
    </section>
  );
}
