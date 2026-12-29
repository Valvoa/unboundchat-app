// SPDX-License-Identifier: MIT
import { Plus } from 'lucide-react';
import Reveal from './Reveal';

const faqs = [
  {
    "q": "What do I need to start?",
    "a": "A Hermes or OpenClaw agent on a server you control. No server yet? The app can create one with Hermes on your own Hetzner or DigitalOcean account."
  },
  {
    "q": "Encrypted or Simple: what's the difference?",
    "a": "Encrypted mode needs one install command on your agent's server. It installs Unbound Connector, and your messages are end-to-end encrypted between your devices and your server. Simple mode needs nothing installed and works with Hermes only, but messages pass through the UnboundChat server, which can technically read them. The app always shows which mode an agent uses, and you can switch to Encrypted any time."
  },
  {
    "q": "Can you read my messages?",
    "a": "In Encrypted mode, no: our relay only passes on encrypted data. In Simple mode, our server can technically read them. When you chat with your own key, requests go straight from your device to the provider; free trial messages go through our server, because we pay for them. Your agent and its AI provider always see what you send them."
  },
  {
    "q": "Do I need an account?",
    "a": "Not to connect your own agent. An account is only for paid features and for syncing ordinary chats, and it does not need your email: a recovery phrase is enough."
  },
  {
    "q": "Is it free?",
    "a": "The app is free to download, and connecting your agent is free. Your server and your AI usage are billed by the providers you choose. Pro is an optional subscription that adds sync of ordinary chats, encrypted on your device before upload, and the on-device agent."
  },
  {
    "q": "Can I still chat with my own API key?",
    "a": "Yes. Use your own OpenRouter, OpenAI or Google key, or a model server you run, such as Ollama or LM Studio. Requests go straight from your device to the provider, at the provider's own price."
  },
  {
    "q": "Why does the store version add a safety instruction?",
    "a": "App store rules require apps that generate AI content to guard against prohibited content. So the versions from Google Play and the Microsoft Store put a short, fixed instruction before each request, asking the model not to produce what those rules prohibit. It is sent as part of your request, to the same AI provider that answers it; no separate moderation service receives it. The APK and Linux packages from this page don't add it."
  },
  {
    "q": "Which devices does it run on?",
    "a": "Android, Windows and Linux. On Linux the app is built for Ubuntu 24.04 LTS and newer on 64-bit x86. Other distributions are not verified yet. iPhone, iPad and Mac come later."
  }
];

export default function Faq() {
  return (
    <section id="faq" aria-labelledby="faq-title" className="px-6 py-32">
      <div className="mx-auto max-w-5xl">
        <Reveal>
          <h2 id="faq-title" className="font-display home-heading">
            Straight answers.
          </h2>
        </Reveal>
        <div className="mt-14 border-b border-white/10">
          {faqs.map((item, i) => (
            <Reveal key={item.q} delay={i * 0.04}>
              <details className="group border-t border-white/10">
                <summary className="flex cursor-pointer list-none items-center gap-6 py-7 [&::-webkit-details-marker]:hidden">
                  <span className="font-code w-8 shrink-0 text-xs text-white/30">{String(i + 1).padStart(2, '0')}</span>
                  <span className="flex-1 text-2xl font-medium tracking-tight transition-colors group-hover:text-brand-cyan md:text-3xl">
                    {item.q}
                  </span>
                  <Plus
                    className="h-6 w-6 shrink-0 text-white/40 transition-transform duration-300 group-open:rotate-45 group-open:text-brand-cyan"
                    aria-hidden="true"
                  />
                </summary>
                <p className="max-w-3xl pb-8 pl-14 text-lg leading-relaxed text-white/60">{item.a}</p>
              </details>
            </Reveal>
          ))}
        </div>
        <p className="mt-8 text-white/45">
          More in <a href="/support/" className="inline-flex min-h-11 items-center text-brand-cyan underline-offset-4 hover:underline">Support</a>, or
          read the <a href="/security/" className="inline-flex min-h-11 items-center text-brand-cyan underline-offset-4 hover:underline">security write-up</a>.
        </p>
      </div>
    </section>
  );
}
