// SPDX-License-Identifier: MIT
import { Metadata } from 'next';
import Link from 'next/link';
import Image from 'next/image';
import {
  ArrowLeft,
  Database,
  Lock,
  EyeOff,
  Shield,
  Key,
  Cloud,
  UserX,
  Bot,
  FileText,
  Trash2,
  Smartphone,
  Monitor,
  ShieldCheck,
  ArrowRight,
} from 'lucide-react';

export const metadata: Metadata = {
  title: 'How Privacy Works - UnboundChat',
  description:
    "How UnboundChat pairs your agent, encrypts messages through the Mailbox, handles device access and notifications, and separates the older relay path.",
};

const trustCards = [
  {
    icon: Database,
    title: 'Local-First',
    description: 'Conversation history is stored on-device by default',
  },
  {
    icon: Lock,
    title: 'Encrypted Agent Messages',
    description: 'Encrypted mode protects content between the app and your connector',
  },
  {
    icon: EyeOff,
    title: 'Device Keys',
    description: 'Each paired device holds its own private keys',
  },
];

const summaryItems = [
  {
    what: 'Local conversations',
    how: 'Stored on-device by default',
  },
  {
    what: 'Encrypted agent connection',
    how: 'Content encrypted between paired devices and your connector; Mailbox sees delivery metadata',
  },
  {
    what: 'Cloud sync data',
    how: 'Chats and settings encrypted on your device before upload; usage-cost records are not; recovery-phrase accounts have one limit, explained above',
  },
  {
    what: 'Simple (legacy) relay',
    how: 'Relay can process readable messages; no app-to-connector end-to-end protection',
  },
  {
    what: 'Agent push notifications',
    how: 'Content-free wake hints; Encrypted previews are built on your device',
  },
];

export default function SecurityPage() {
  return (
    <main className="min-h-screen py-24 px-6">
      <div className="max-w-4xl mx-auto">
        {/* Back link */}
        <Link
          href="/"
          className="inline-flex items-center gap-2 text-gray-400 hover:text-white transition-colors mb-8"
        >
          <ArrowLeft className="w-4 h-4" />
          Back to Home
        </Link>

        {/* Header */}
        <div className="flex items-center gap-4 mb-6">
          <Image
            src="/icon.png"
            alt="UnboundChat"
            width={48}
            height={48}
            className="rounded-xl"
          />
          <div>
            <h1 className="text-3xl font-bold text-white">How Privacy Works</h1>
            <p className="text-gray-400">
              Your agent, device keys, and the hosted Mailbox
            </p>
          </div>
        </div>

        {/* Trust Overview Cards */}
        <div className="grid grid-cols-1 md:grid-cols-3 gap-4 mb-12">
          {trustCards.map((card, index) => (
            <div
              key={index}
              className="p-6 rounded-2xl bg-gradient-to-br from-emerald-500/10 to-emerald-500/5 border border-emerald-500/20"
            >
              <div className="w-12 h-12 rounded-xl bg-emerald-500/20 flex items-center justify-center mb-4">
                <card.icon className="w-6 h-6 text-emerald-400" />
              </div>
              <h3 className="text-lg font-semibold text-white mb-1">
                {card.title}
              </h3>
              <p className="text-gray-400 text-sm">{card.description}</p>
            </div>
          ))}
        </div>

        {/* Section Divider */}
        <div className="section-divider mb-12" />

        {/* Local-First Architecture */}
        <section className="mb-12">
          <div className="flex items-center gap-3 mb-4">
            <div className="w-10 h-10 rounded-xl bg-blue-500/20 flex items-center justify-center">
              <Database className="w-5 h-5 text-blue-400" />
            </div>
            <h2 className="text-2xl font-bold text-white">
              Local-First Architecture
            </h2>
          </div>
          <p className="text-lg text-emerald-300 mb-4">
            Your conversation history lives on your device by default.
          </p>
          <ul className="space-y-3 text-gray-300">
            <li className="flex items-start gap-3">
              <span className="text-emerald-400 mt-1">•</span>
              <span>
                Local database stored in your device&apos;s protected app
                storage
              </span>
            </li>
            <li className="flex items-start gap-3">
              <span className="text-emerald-400 mt-1">•</span>
              <span>
                Selected content leaves your device for features that need a
                network service, such as AI requests, sync, remote backups,
                connectors, diagnostics, or support
              </span>
            </li>
            <li className="flex items-start gap-3">
              <span className="text-emerald-400 mt-1">•</span>
              <span>
                Stored conversations and settings remain available offline;
                remote AI and connected features require their services
              </span>
            </li>
            <li className="flex items-start gap-3">
              <span className="text-emerald-400 mt-1">•</span>
              <span>
                Local deletion controls are available in the app; operating
                system backup and uninstall behavior varies by platform
              </span>
            </li>
          </ul>
        </section>

        {/* API Keys Protection */}
        <section className="mb-12">
          <div className="flex items-center gap-3 mb-4">
            <div className="w-10 h-10 rounded-xl bg-blue-500/20 flex items-center justify-center">
              <Key className="w-5 h-5 text-blue-400" />
            </div>
            <h2 className="text-2xl font-bold text-white">
              Your API Keys Are Protected
            </h2>
          </div>
          <p className="text-lg text-emerald-300 mb-4">
            Your API keys are stored using your device&apos;s built-in security
            features.
          </p>
          <div className="grid grid-cols-1 md:grid-cols-2 gap-4 mb-4">
            <div className="p-4 rounded-xl bg-white/5 border border-white/10">
              <div className="flex items-center gap-2 mb-2">
                <Smartphone className="w-5 h-5 text-blue-400" />
                <span className="font-semibold text-white">Android</span>
              </div>
              <p className="text-gray-400 text-sm">
                Uses Android&apos;s protected keystore-backed storage, with the
                exact hardware protection determined by the device
              </p>
            </div>
            <div className="p-4 rounded-xl bg-white/5 border border-white/10">
              <div className="flex items-center gap-2 mb-2">
                <Monitor className="w-5 h-5 text-blue-400" />
                <span className="font-semibold text-white">Windows</span>
              </div>
              <p className="text-gray-400 text-sm">
                Uses the operating system&apos;s encrypted credential storage
              </p>
            </div>
          </div>
          <ul className="space-y-2 text-gray-300">
            <li className="flex items-start gap-3">
              <span className="text-emerald-400 mt-1">•</span>
              <span>
                The app sends readable keys to the provider endpoint that
                uses them and is designed not to add them to support or
                diagnostic payloads
              </span>
            </li>
            <li className="flex items-start gap-3">
              <span className="text-emerald-400 mt-1">•</span>
              <span>
                If you enable sync, keys are encrypted with your personal
                encryption key before upload
              </span>
            </li>
          </ul>
        </section>

        {/* Agent pairing and encryption */}
        <section className="mb-12">
          <div className="flex items-center gap-3 mb-4">
            <div className="w-10 h-10 rounded-xl bg-blue-500/20 flex items-center justify-center">
              <ShieldCheck className="w-5 h-5 text-blue-400" />
            </div>
            <h2 className="text-2xl font-bold text-white">Pairing and Device Keys</h2>
          </div>
          <p className="text-lg text-emerald-300 mb-4">
            Encrypted mode pairs your app with Unbound Connector on your server.
          </p>
          <ul className="space-y-3 text-gray-300">
            <li className="flex items-start gap-3">
              <span className="text-emerald-400 mt-1">•</span>
              <span>
                <strong className="text-white">Your server:</strong>{' '}
                Unbound Connector runs next to your own Hermes. Hermes connects
                over localhost. The app encrypts messages and attachments for
                the connector, which decrypts them for the agent. Replies are
                encrypted for your paired devices.
              </span>
            </li>
            <li className="flex items-start gap-3">
              <span className="text-emerald-400 mt-1">•</span>
              <span>
                <strong className="text-white">Pairing:</strong>{' '}
                Each app device creates its own keys. The one-time setup
                command carries a short-lived secret to your server; keep it
                private. The app checks endpoint proofs and pins the verified
                keys. The separate console QR flow requires matching codes
                and confirmation in the app and server terminal. The Mailbox
                cannot approve a device or read the sealed pairing exchange.
              </span>
            </li>
            <li className="flex items-start gap-3">
              <span className="text-emerald-400 mt-1">•</span>
              <span>
                <strong className="text-white">Adding a device:</strong>{' '}
                Use the agent&apos;s Devices → Add device flow on the owner
                device. New membership needs the owner&apos;s signature and
                fresh encryption keys. A shared account or sync passphrase
                does not grant agent access. New devices receive future
                content; they do not automatically get old Mailbox keys.
              </span>
            </li>
            <li className="flex items-start gap-3">
              <span className="text-emerald-400 mt-1">•</span>
              <span>
                <strong className="text-white">Separate from cloud sync:</strong>{' '}
                Agent pairing uses device and connector keys. Optional chat
                sync has its own encryption and account setup, described
                below. Neither replaces the other.
              </span>
            </li>
          </ul>
        </section>

        {/* Cloud Sync Security */}
        <section className="mb-12">
          <div className="flex items-center gap-3 mb-4">
            <div className="w-10 h-10 rounded-xl bg-blue-500/20 flex items-center justify-center">
              <Cloud className="w-5 h-5 text-blue-400" />
            </div>
            <h2 className="text-2xl font-bold text-white">
              Cloud Sync Security
            </h2>
            <span className="px-2 py-1 rounded-full bg-gray-500/20 text-gray-400 text-xs">
              Optional Feature
            </span>
          </div>
          <p className="text-lg text-emerald-300 mb-4">
            If you choose to sync, your chats and settings are encrypted on
            your device before upload.
          </p>
          <ul className="space-y-3 text-gray-300 mb-6">
            <li className="flex items-start gap-3">
              <span className="text-emerald-400 mt-1">•</span>
              <span>
                Usage-cost records are uploaded without this encryption:
                model, cost, token counts, time, record identifiers, and a
                short hash made from the API key
              </span>
            </li>
            <li className="flex items-start gap-3">
              <span className="text-emerald-400 mt-1">•</span>
              <span>
                Synced content fields are uploaded as ciphertext; Supabase
                separately sees account and operational metadata
              </span>
            </li>
            <li className="flex items-start gap-3">
              <span className="text-emerald-400 mt-1">•</span>
              <span>
                Email, Google, and Apple accounts use a separate sync
                passphrase; recovery-phrase accounts derive sync-key inputs
                from the phrase
              </span>
            </li>
            <li className="flex items-start gap-3">
              <span className="text-emerald-400 mt-1">•</span>
              <span>
                For a recovery-phrase account, the password that the app
                derives for sign-in is also used to make the sync key, so
                protection of synced content from us depends on our sign-in
                service not recording that password; a separate sync
                passphrase does not have this limit
              </span>
            </li>
            <li className="flex items-start gap-3">
              <span className="text-emerald-400 mt-1">•</span>
              <span>
                Database access rules are used to isolate accounts from each
                other
              </span>
            </li>
            <li className="flex items-start gap-3">
              <span className="text-emerald-400 mt-1">•</span>
              <span>
                Account deletion uses a durable server-side cleanup flow and is
                reported complete only after the service confirms removal
              </span>
            </li>
          </ul>

          {/* Conceptual Diagram */}
          <div className="p-6 rounded-xl bg-white/5 border border-white/10">
            <h4 className="text-sm font-semibold text-gray-400 uppercase tracking-wide mb-4">
              How It Works
            </h4>
            <div className="flex flex-col md:flex-row items-center justify-between gap-4 text-sm">
              <div className="text-center p-4 rounded-lg bg-blue-500/10 border border-blue-500/20 flex-1">
                <p className="font-semibold text-white mb-2">Your Device</p>
                <p className="text-gray-400 text-xs">
                  Decryption material → Key → Encrypt
                </p>
              </div>
              <ArrowRight className="w-6 h-6 text-gray-500 hidden md:block" />
              <div className="text-center text-gray-500 md:hidden">↓</div>
              <div className="text-center p-4 rounded-lg bg-emerald-500/10 border border-emerald-500/20 flex-1">
                <p className="font-semibold text-white mb-2">Encrypted Blob</p>
                <p className="text-gray-400 text-xs">Unreadable without your key</p>
              </div>
              <ArrowRight className="w-6 h-6 text-gray-500 hidden md:block" />
              <div className="text-center text-gray-500 md:hidden">↓</div>
              <div className="text-center p-4 rounded-lg bg-white/5 border border-white/10 flex-1">
                <p className="font-semibold text-white mb-2">Our Servers</p>
                <p className="text-gray-400 text-xs">
                  Chats and settings arrive encrypted
                </p>
              </div>
            </div>
          </div>
        </section>

        {/* Accounts Without an Email */}
        <section className="mb-12">
          <div className="flex items-center gap-3 mb-4">
            <div className="w-10 h-10 rounded-xl bg-blue-500/20 flex items-center justify-center">
              <UserX className="w-5 h-5 text-blue-400" />
            </div>
            <h2 className="text-2xl font-bold text-white">Accounts Without an Email</h2>
          </div>
          <p className="text-lg text-emerald-300 mb-4">
            You don&apos;t need to give us your email to use cloud sync.
          </p>
          <ul className="space-y-3 text-gray-300">
            <li className="flex items-start gap-3">
              <span className="text-emerald-400 mt-1">•</span>
              <span>
                Create an account using a 12-word recovery phrase (same standard
                used by cryptocurrency wallets)
              </span>
            </li>
            <li className="flex items-start gap-3">
              <span className="text-emerald-400 mt-1">•</span>
              <span>
                Your phrase is processed on your device to create account
                credentials and sync-key inputs
              </span>
            </li>
            <li className="flex items-start gap-3">
              <span className="text-emerald-400 mt-1">•</span>
              <span>
                No email address or phone number required
              </span>
            </li>
            <li className="flex items-start gap-3">
              <span className="text-emerald-400 mt-1">•</span>
              <span>
                Same phrase = same account on any device (for recovery)
              </span>
            </li>
            <li className="flex items-start gap-3">
              <span className="text-emerald-400 mt-1">•</span>
              <span>
                Account setup and recovery do not transmit the phrase; only
                derived credentials are used with Supabase
              </span>
            </li>
          </ul>
        </section>

        {/* What Happens When You Chat */}
        <section className="mb-12">
          <div className="flex items-center gap-3 mb-4">
            <div className="w-10 h-10 rounded-xl bg-blue-500/20 flex items-center justify-center">
              <Bot className="w-5 h-5 text-blue-400" />
            </div>
            <h2 className="text-2xl font-bold text-white">
              Encrypted and Simple Connections
            </h2>
          </div>
          <p className="text-lg text-emerald-300 mb-4">
            Check the connection mode before sending private content.
          </p>
          <ul className="space-y-3 text-gray-300">
            <li className="flex items-start gap-3">
              <span className="text-emerald-400 mt-1">•</span>
              <span>
                <strong className="text-white">Encrypted:</strong>{' '}
                The hosted Mailbox routes and stores ciphertext. It has no
                content decryption keys. Message text, conversation titles,
                filenames, and attachment contents stay encrypted through it.
              </span>
            </li>
            <li className="flex items-start gap-3">
              <span className="text-emerald-400 mt-1">•</span>
              <span>
                <strong className="text-white">Simple (legacy):</strong>{' '}
                The older relay path can process readable messages on the
                relay. TLS protects network transport but does not give this
                path app-to-connector end-to-end encryption. An Encrypted
                connection refuses a silent downgrade. Moving from the old
                path requires explicit pairing of a new Encrypted connection.
              </span>
            </li>
            <li className="flex items-start gap-3">
              <span className="text-emerald-400 mt-1">•</span>
              <span>
                <strong className="text-white">Your endpoints:</strong>{' '}
                Your devices, connector, agent, and the model or tool services
                it calls can process content. Protect your server, its logs,
                and its backups. This encryption cannot protect content on a
                compromised device or server.
              </span>
            </li>
            <li className="flex items-start gap-3">
              <span className="text-emerald-400 mt-1">•</span>
              <span>
                <strong className="text-white">Notifications:</strong>{' '}
                Agent push carries a content-free wake hint, with no message
                text, conversation title, or attachment. For an Encrypted
                connection, the app fetches and decrypts locally before building
                a preview. Push providers can see delivery activity.
                Permissions and operating system background limits affect
                when notifications arrive.
              </span>
            </li>
            <li className="flex items-start gap-3">
              <span className="text-emerald-400 mt-1">•</span>
              <span>
                Bring-your-own-key requests go from the app to providers such as
                OpenRouter, OpenAI, Google, or your configured endpoint
              </span>
            </li>
            <li className="flex items-start gap-3">
              <span className="text-emerald-400 mt-1">•</span>
              <span>
                On supported non-Apple builds, limited free-tier requests pass
                through an UnboundChat Supabase Edge Function before OpenRouter
              </span>
            </li>
            <li className="flex items-start gap-3">
              <span className="text-emerald-400 mt-1">•</span>
              <span>
                To name a chat, newer app versions send your first message to
                the service that answers the chat, unless you chose another
                model for chat names (the old default has to be chosen again).
                Published versions 1.5.254 and earlier
                send it to OpenRouter by default, even if you use your own
                server. Without an OpenRouter key, and while free messages are
                available to you, it passes through our function. You can turn
                chat names by AI off in Settings, under Helper Models
              </span>
            </li>
            <li className="flex items-start gap-3">
              <span className="text-emerald-400 mt-1">•</span>
              <span>
                The selected prompt, attachments, and context are processed
                by the route used for that request
              </span>
            </li>
            <li className="flex items-start gap-3">
              <span className="text-emerald-400 mt-1">•</span>
              <span>
                <strong className="text-white">Zero Data Retention mode:</strong>{' '}
                Filter to endpoints represented by OpenRouter as supporting its
                Zero Data Retention policy
              </span>
            </li>
          </ul>
        </section>

        {/* Privacy-Respecting Diagnostics */}
        <section className="mb-12">
          <div className="flex items-center gap-3 mb-4">
            <div className="w-10 h-10 rounded-xl bg-blue-500/20 flex items-center justify-center">
              <FileText className="w-5 h-5 text-blue-400" />
            </div>
            <h2 className="text-2xl font-bold text-white">
              Privacy-Respecting Diagnostics
            </h2>
          </div>
          <p className="text-lg text-emerald-300 mb-4">
            Our logging is designed to help troubleshoot without recording
            your conversations.
          </p>
          <div className="grid grid-cols-1 md:grid-cols-2 gap-4 mb-4">
            <div className="p-4 rounded-xl bg-emerald-500/10 border border-emerald-500/20">
              <p className="font-semibold text-emerald-300 mb-2">What we log</p>
              <ul className="text-gray-400 text-sm space-y-1">
                <li>• App startup</li>
                <li>• Feature usage patterns</li>
                <li>• Errors for debugging</li>
              </ul>
            </div>
            <div className="p-4 rounded-xl bg-red-500/10 border border-red-500/20">
              <p className="font-semibold text-red-300 mb-2">
                What our logs are designed to exclude
              </p>
              <ul className="text-gray-400 text-sm space-y-1">
                <li>• Your conversations</li>
                <li>• API keys</li>
                <li>• File contents</li>
              </ul>
            </div>
          </div>
          <p className="text-gray-300 mb-4">
            Structured events are designed to exclude conversation text and raw
            exception messages. A crash report may still include some text from
            the error. Content or a diagnostic tail that you explicitly attach
            to a support report is sent as part of that report.
          </p>
          <ul className="space-y-2 text-gray-300">
            <li className="flex items-start gap-3">
              <span className="text-emerald-400 mt-1">•</span>
              <span>
                Remote diagnostics are optional. Newer app versions ask
                first and send no usage statistics or crash reports until
                you agree. An &quot;on&quot; saved by a version that never asked
                or restored from a backup cannot turn reports on. In published versions 1.5.254 and
                earlier they are on by default. You can turn them off in
                Settings. Published versions 1.5.254 and earlier then still
                send one last technical message without chats, and their crash
                reports from Windows and Linux can contain data from the
                app&apos;s memory (see the Privacy Policy). On
                the free plan, some versions before 1.5.50 cannot turn them
                off; update the app first
              </span>
            </li>
            <li className="flex items-start gap-3">
              <span className="text-emerald-400 mt-1">•</span>
              <span>
                A random installation identifier is used instead of an account
                ID; it can correlate diagnostics and free-tier quota activity
                for that installation
              </span>
            </li>
          </ul>
        </section>

        {/* Mailbox content and metadata boundary */}
        <section className="mb-12">
          <div className="p-6 rounded-2xl bg-gradient-to-br from-red-500/10 to-red-500/5 border border-red-500/20">
            <div className="flex items-center gap-3 mb-4">
              <div className="w-10 h-10 rounded-xl bg-red-500/20 flex items-center justify-center">
                <Shield className="w-5 h-5 text-red-400" />
              </div>
              <h2 className="text-2xl font-bold text-white">
                What the Mailbox Cannot Read
              </h2>
            </div>
            <p className="text-gray-300 mb-4">
              For Encrypted agent connections, these items pass through the
              hosted Mailbox only inside encrypted content:
            </p>
            <ul className="space-y-3">
              <li className="flex items-center gap-3 text-gray-300">
                <span className="text-red-400 text-xl">✗</span>
                <span>
                  Message text and conversation titles
                </span>
              </li>
              <li className="flex items-center gap-3 text-gray-300">
                <span className="text-red-400 text-xl">✗</span>
                <span>
                  Commands and approval details
                </span>
              </li>
              <li className="flex items-center gap-3 text-gray-300">
                <span className="text-red-400 text-xl">✗</span>
                <span>Filenames and attachment contents</span>
              </li>
              <li className="flex items-center gap-3 text-gray-300">
                <span className="text-red-400 text-xl">✗</span>
                <span>
                  Message previews
                </span>
              </li>
              <li className="flex items-center gap-3 text-gray-300">
                <span className="text-red-400 text-xl">✗</span>
                <span>
                  Model credentials sent through the encrypted agent connection
                </span>
              </li>
            </ul>
            <p className="text-gray-300 mt-4">
              Encryption does not hide account and operational metadata. The
              Mailbox sees connection and device IDs, public keys, device
              membership changes, senders and recipients, timing, sequence
              numbers, and ciphertext sizes. It also sees whether delivery is
              silent, an answer, or an attention request. The service receives
              connection IP addresses and registered push targets. Where an
              account is used, hosted authentication can link it to activity.
              This is content privacy, not anonymity. The older Simple relay
              path has access to readable message content.
            </p>
          </div>
        </section>

        {/* You're In Control */}
        <section className="mb-12">
          <div className="flex items-center gap-3 mb-4">
            <div className="w-10 h-10 rounded-xl bg-blue-500/20 flex items-center justify-center">
              <Trash2 className="w-5 h-5 text-blue-400" />
            </div>
            <h2 className="text-2xl font-bold text-white">
              You&apos;re In Control
            </h2>
          </div>
          <p className="text-lg text-emerald-300 mb-4">
            Device revocation, agent removal, and deleting saved chats are
            separate actions.
          </p>
          <ul className="space-y-3 text-gray-300">
            <li className="flex items-start gap-3">
              <span className="text-emerald-400 mt-1">•</span>
              <span>
                Remove another device from the agent&apos;s Devices list on
                the owner device. Remaining devices must supply fresh keys;
                offline devices can leave the change pending. After completion,
                the removed device cannot decrypt future messages. Copies it
                already received remain outside that control.
              </span>
            </li>
            <li className="flex items-start gap-3">
              <span className="text-emerald-400 mt-1">•</span>
              <span>
                Remove this agent on the owner device requests deletion of the
                hosted Mailbox for all paired devices. A device without owner
                authority removes only its local connection. Saved local
                conversations remain. Removing the connection does not
                uninstall Hermes or delete your server.
              </span>
            </li>
            <li className="flex items-start gap-3">
              <span className="text-emerald-400 mt-1">•</span>
              <span>
                The app waits for server confirmation before reporting hosted
                Mailbox deletion complete. An unconfirmed deletion retains
                authority for retry. Local chat deletion and cloud-account
                deletion have separate controls.
              </span>
            </li>
            <li className="flex items-start gap-3">
              <span className="text-emerald-400 mt-1">•</span>
              <span>
                A full Mailbox can drain itself in app version 1.5.209 and
                later with a relay that supports backlog draining. Reserved
                space lets delivery acknowledgements through at capacity.
                Connected devices can receive queued messages and release
                their delivery copies. New sends may pause at a quota;
                offline devices can delay cleanup. Backups you control must
                be deleted separately.
              </span>
            </li>
          </ul>
        </section>

        {/* Security Summary Table */}
        <section className="mb-12">
          <h2 className="text-2xl font-bold text-white mb-6">
            Security Summary
          </h2>
          <div className="overflow-hidden rounded-xl border border-white/10">
            <table className="w-full">
              <thead>
                <tr className="bg-white/5">
                  <th className="px-4 py-3 text-left text-sm font-semibold text-gray-300">
                    What
                  </th>
                  <th className="px-4 py-3 text-left text-sm font-semibold text-gray-300">
                    How We Protect It
                  </th>
                </tr>
              </thead>
              <tbody>
                {summaryItems.map((item, index) => (
                  <tr
                    key={index}
                    className="border-t border-white/10 hover:bg-white/5"
                  >
                    <td className="px-4 py-3 text-white">{item.what}</td>
                    <td className="px-4 py-3 text-gray-400">{item.how}</td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        </section>

        {/* Footer Links */}
        <div className="pt-8 border-t border-white/10">
          <div className="flex flex-col md:flex-row justify-between items-start md:items-center gap-4">
            <Link
              href="/"
              className="inline-flex items-center gap-2 text-gray-400 hover:text-white transition-colors"
            >
              <ArrowLeft className="w-4 h-4" />
              Back to Home
            </Link>
            <div className="flex items-center gap-6">
              <Link
                href="/privacy/"
                className="text-gray-400 hover:text-white transition-colors"
              >
                Full Privacy Policy
              </Link>
              <a
                href="mailto:support@example.org"
                className="text-gray-400 hover:text-white transition-colors"
              >
                Security Questions?
              </a>
            </div>
          </div>
        </div>
      </div>
    </main>
  );
}
