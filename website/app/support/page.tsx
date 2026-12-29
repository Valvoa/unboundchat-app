// SPDX-License-Identifier: MIT
import { Metadata } from 'next';
import Link from 'next/link';
import Image from 'next/image';
import { ArrowLeft, ChevronDown, LifeBuoy, MessageCircle } from 'lucide-react';
import ContactForm from '@/components/ContactForm';

export const metadata: Metadata = {
  title: 'Support - UnboundChat',
  description:
    'Help with pairing your Hermes agent, encrypted messages, devices, notifications, and Mailbox delivery in UnboundChat.',
};

type FaqItem = {
  question: string;
  answer: React.ReactNode;
};

const faqs: FaqItem[] = [
  {
    question:
      'What happens when I first sign in with Google to an account I already have?',
    answer: (
      <>
        If your Google address is also the email of that account, you keep the
        account, its chats, and your subscription, and Google becomes its only
        sign-in. Your old password, Apple sign-in, and any second factor are
        removed. Your other devices are signed out; sign in there with Google
        again. If you use sync, each device will need your sync passphrase, so
        make sure you remember it first. Without it, the synced copies in the
        cloud cannot be opened; chats saved on a device stay there. If you want
        a password again, wait a minute, sign out, choose Use Email, and then
        choose Forgot password. Apple sign-in cannot be added to an account
        that already exists. If your Google address differs from the
        account&apos;s email, Google opens a separate account and your chats
        stay in the first one. If you already sign in to this account with
        Google, nothing changes.
      </>
    ),
  },
  {
    question: 'What is an agent in UnboundChat?',
    answer: (
      <>
        Your agent is your own Hermes running on your server. UnboundChat is
        the app you use to talk to it. Hermes uses the models and tools you
        configure on that server. This guide covers Hermes first; OpenClaw
        guidance will follow.
      </>
    ),
  },
  {
    question: 'How do I pair my Hermes agent?',
    answer: (
      <>
        Open Settings → Agents → Pair your agent. For an existing server, the
        app gives you a one-time command to run on the server where Hermes
        runs. It installs Unbound Connector next to Hermes and pairs it with
        this device. The command expires after 10 minutes. Keep it private and
        use a fresh command if it expires or you paste it on the wrong server.
        See the{' '}
        <Link href="/connector/" className="text-primary hover:underline">
          connector setup guide
        </Link>{' '}
        for the steps. If you use the connector&apos;s separate QR pairing
        flow, compare every code group in the app and server terminal before
        confirming on both.
      </>
    ),
  },
  {
    question: 'What does Encrypted mean? Is the old relay encrypted too?',
    answer: (
      <>
        In Encrypted mode, messages and attachments are encrypted between the
        app&apos;s device keys and Unbound Connector on your server. Hermes
        talks to the connector on localhost. The hosted Mailbox carries and
        stores ciphertext, with no keys that can read the content. The older
        Simple (legacy) relay path can process readable messages on the relay.
        It does not provide this end-to-end protection. An Encrypted connection
        does not silently fall back to that path. Your agent and its chosen
        model and tool services still process the content you send them. See{' '}
        <Link href="/security/" className="text-primary hover:underline">
          how privacy works
        </Link>
        .
      </>
    ),
  },
  {
    question: 'Do push notifications contain my messages?',
    answer: (
      <>
        Agent push notifications carry a content-free wake hint. No message
        text, conversation title, or attachment goes through the push provider.
        For an Encrypted connection, the app fetches ciphertext and decrypts it
        on your device. Any message preview is built there. Delivery depends on
        notification permissions, network access, and your operating
        system&apos;s background limits. Open the app if a notification does
        not arrive.
      </>
    ),
  },
  {
    question: 'How do I add a second device?',
    answer: (
      <>
        On the device that owns the Encrypted connection, open Settings →
        Agents, choose the agent, then Devices → Add device. Follow the pairing
        steps on both devices and confirm the comparison code matches. The
        second device gets its own keys and needs the owner device&apos;s
        approval. Signing in to the same account or enabling chat sync does
        not pair it. Paired devices can receive future messages for the same
        agent. Pairing does not automatically grant access to old encrypted
        Mailbox messages.
      </>
    ),
  },
  {
    question: 'How do I remove a device or an agent?',
    answer: (
      <>
        To revoke another device, open the agent&apos;s Devices list on the
        owner device and remove it. The remaining devices must supply fresh
        keys, so an offline device can leave the change pending. Once the
        change completes, the removed device cannot decrypt future messages.
        Content it already received is not erased. To remove the agent
        connection, use Remove this agent in Settings → Agents. On the owner
        device, this deletes the hosted Mailbox for all paired devices after server
        confirmation. On a device without owner authority, it removes only
        that device&apos;s local connection. Saved local chats remain. This
        action does not uninstall Hermes or delete your server.
      </>
    ),
  },
  {
    question: 'What if the Mailbox is full?',
    answer: (
      <>
        In app version 1.5.209 and later, with a relay that supports backlog
        draining, a full Mailbox can drain itself as connected devices receive
        and acknowledge queued messages. Reserved space lets those
        acknowledgements through even when ordinary storage is full. Keep
        Hermes and the connector running, and open the app on your paired
        devices so they can catch up. New sends may pause while a quota is
        reached. If it stays full, contact support with your app and connector
        versions. Do not remove and re-pair the agent just to clear a backlog.
      </>
    ),
  },
  {
    question: 'What can the hosted relay see?',
    answer: (
      <>
        For Encrypted connections, the Mailbox sees ciphertext and delivery
        metadata. That includes connection IP addresses, device and connection
        IDs, public keys, sender and recipient lists, timing, traffic sizes,
        and whether a message requests attention. Push registration also
        exposes a delivery token. Account-linked services can link activity to
        that account. The Mailbox cannot read message text, titles, filenames,
        or attachment contents. These limits do not apply to the older Simple
        relay path. Read the{' '}
        <Link href="/security/" className="text-primary hover:underline">
          security page
        </Link>{' '}
        for the boundaries.
      </>
    ),
  },
  {
    question: 'How do I get an OpenRouter API key?',
    answer: (
      <>
        For direct model chat, you can use{' '}
        <a
          href="https://openrouter.ai"
          target="_blank"
          rel="noopener noreferrer"
          className="text-primary hover:underline"
        >
          OpenRouter
        </a>{' '}
        to access AI models. Sign up for a free account, open the{' '}
        <span className="font-mono text-sm">Keys</span>{' '}
        page, generate a new key, and paste it into UnboundChat&apos;s Settings → API Key. Your key
        is stored in protected device storage; if you enable key sync, only an
        encrypted copy is uploaded.
      </>
    ),
  },
  {
    question: 'Where is my chat data stored?',
    answer: (
      <>
        Saved conversations live in a local database on your device. Your agent
        also keeps conversation data on your server. If you turn on sync,
        content is encrypted before upload using key material established
        on your device. We do not store the key needed to read your messages,
        titles, or attachments. Recovery-phrase accounts have one limit, which
        the Security page explains. See the{' '}
        <Link href="/security/" className="text-primary hover:underline">
          Security page
        </Link>{' '}
        for full technical details.
      </>
    ),
  },
  {
    question: 'How do I sync conversations across devices?',
    answer: (
      <>
        Open Settings → Advanced Settings → Data → Cloud Sync (on desktop,
        Settings → Data → Cloud Sync) and sign in with email, Google, Apple on
        supported devices, or a recovery-phrase account. Email and provider accounts use
        the same separate sync passphrase on each device; recovery-phrase
        accounts derive their sync-key inputs from the phrase. Sync is optional;
        stored chats and settings remain available locally without it. Each
        account has a limit of 1.5 GiB for chats and other records and 15 GB
        for files. Edits and interrupted uploads can count too.
        If a limit is reached, what is in the cloud stays there and can still
        be downloaded, and changes that need more room wait on your device.
        Contact us if that happens.
      </>
    ),
  },
  {
    question: 'Why are some models marked as free?',
    answer: (
      <>
        OpenRouter offers models tagged{' '}
        <span className="font-mono text-sm">:free</span> in the model picker.
        Provider limits and policies still apply. Supported non-Apple builds
        may also offer a small app-managed free tier that routes requests
        through an UnboundChat service before OpenRouter.
      </>
    ),
  },
  {
    question: 'How do I export or back up my conversations?',
    answer: (
      <>
        Use a conversation&apos;s Export action to save that conversation as JSON,
        Markdown, plain text, or PDF. For a restorable app archive, open
        Settings → Data → Backup &amp; Restore. Backups can be protected with a
        password; an unprotected export or backup must be secured by you.
      </>
    ),
  },
  {
    question: 'What should I do before I restore a backup?',
    answer: (
      <>
        <p>
          <strong className="text-white">Update the app first.</strong>{' '}
          Restore only in version 1.5.255 or later, and update without
          uninstalling the app. In version 1.5.254 or earlier, a restore can turn
          &quot;Auto-delete Old Chats&quot; on again. Old chats can disappear
          while &quot;Restore Complete&quot; is still open, with Cloud Sync also
          in the cloud and on other devices. Turning it off before the restore
          does not help there: the backup still has it on. If the update is not
          available to you yet, wait for it. If you cannot wait, contact us before
          restoring or reopening.
        </p>
        <p className="mt-3">
          <strong className="text-white">If you use Cloud Sync, turn auto-delete off on all your devices.</strong>{' '}
          Your other devices do not know about the restore. If auto-delete is on
          there, they can delete the restored old chats everywhere.
        </p>
        <p className="mt-3">
          <strong className="text-white">Before you restore.</strong>{' '}
          A restore replaces the chats on your device.
        </p>
        <ul className="mt-3 list-disc list-inside space-y-2">
          <li>
            Copy every backup you need out of all folders and connected storage
            UnboundChat uses: it deletes its oldest backups there. Its buttons
            copy only the newest local backup; take remote ones from their
            storage. If you cannot get a copy, contact us before you make a new
            backup or restore.
          </li>
          <li>
            If you need to keep changes made since that backup, check
            &quot;Backup Targets&quot; (by default also a connected Google
            Drive), make a new backup, and copy that exact file too.
          </li>
          <li>
            Check that you know the password (&quot;Security Key&quot; in the
            app) of each encrypted backup, also the new one. If you do not, or
            cannot copy the new file, do not restore: contact us.
          </li>
        </ul>
        <p className="mt-3">
          <strong className="text-white">If &quot;Restore Complete&quot; already appeared in version 1.5.254 or earlier.</strong>{' '}
          The update does not protect a restore that you made before it. If you
          already reopened the app and auto-delete may be on from the
          backup or Cloud Sync, turn it off at once (Settings → Data; on a
          phone, Settings → Advanced Settings → Data). If you cannot reach that
          setting, close the app completely (see below). Contact us either way.
          If &quot;Restore Complete&quot; is still open, press OK, then press
          Cancel if the app asks about Cloud Sync. If the app stays open, close
          it completely. If auto-delete may be on, or chats are missing, keep
          the app closed and the backup file safe, and contact us. Otherwise,
          copy the backup file as above if you can reach it without the app, and
          update the app; if you cannot update, keep the app
          closed and contact us. Then open it and check the settings that came
          back, such as &quot;Automatic Backups&quot; and, in some versions,
          diagnostics (&quot;Help Improve UnboundChat&quot;).
        </p>
        <p className="mt-3">
          <strong className="text-white">If a restore fails or the account does not open.</strong>{' '}
          Do not uninstall the app, clear its data, sign out, or restore again
          yet. Keep a separate copy of the backup file. Close the app
          completely: on a computer, choose Quit from its tray or menu bar icon,
          if shown; on Android, press Force stop in the system settings under
          Apps. If you cannot save that copy without reopening the app, keep it
          closed and contact us. If auto-delete may be on from the backup or
          Cloud Sync, contact us before you open the app. Otherwise, update
          the app; if you cannot yet, keep it closed, and
          wait or contact us. Then open it. If chats are missing or the account
          still does not open, contact us.
        </p>
      </>
    ),
  },
  {
    question: 'How do I delete my UnboundChat account?',
    answer: (
      <>
        If you are signed in, use Settings → Advanced Settings → Danger zone →
        Delete account. You can also submit a verified request without opening
        the app on the{' '}
        <a href="/account-deletion/" className="text-primary hover:underline">
          account deletion page
        </a>
        .
      </>
    ),
  },
  {
    question: 'How do I report a bug or request a feature?',
    answer: (
      <>
        Use the contact form below. Include your platform, app version
        (Settings → About), connector version if relevant, and the error code
        or steps that led to the problem. Remove private content from
        screenshots. Never send a pairing command, API key, password, or
        recovery phrase.
      </>
    ),
  },
];

export default function SupportPage() {
  return (
    <main className="min-h-screen py-24 px-6">
      <div className="max-w-3xl mx-auto">
        {/* Back link */}
        <Link
          href="/"
          className="inline-flex items-center gap-2 text-gray-400 hover:text-white transition-colors mb-8"
        >
          <ArrowLeft className="w-4 h-4" />
          Back to Home
        </Link>

        {/* Header */}
        <div className="flex items-center gap-4 mb-8">
          <Image
            src="/icon.png"
            alt="UnboundChat"
            width={48}
            height={48}
            className="rounded-xl"
          />
          <div>
            <h1 className="text-3xl font-bold text-white">Support</h1>
            <p className="text-gray-400">
              We&apos;re here to help. Find quick answers below or message us
              directly.
            </p>
          </div>
        </div>

        <p className="text-lg text-gray-300 mb-12">
          Most questions are covered in the FAQ. If you can&apos;t find what
          you&apos;re looking for, send us a note and we&apos;ll do our best to
          respond.
        </p>

        {/* FAQ */}
        <section className="mb-16">
          <div className="flex items-center gap-3 mb-6">
            <LifeBuoy className="w-6 h-6 text-primary" />
            <h2 className="text-2xl font-bold text-white">
              Frequently asked questions
            </h2>
          </div>

          <div className="space-y-3">
            {faqs.map((faq) => (
              <details
                key={faq.question}
                className="group rounded-xl border border-white/10 bg-white/5 p-5 open:bg-white/[0.07] transition-colors"
              >
                <summary className="flex items-center justify-between gap-4 cursor-pointer list-none font-semibold text-white">
                  <span>{faq.question}</span>
                  <ChevronDown className="w-5 h-5 text-gray-400 shrink-0 transition-transform group-open:rotate-180" />
                </summary>
                <div className="mt-3 text-gray-300 leading-relaxed">
                  {faq.answer}
                </div>
              </details>
            ))}
          </div>
        </section>

        {/* Contact */}
        <section>
          <div className="flex items-center gap-3 mb-6">
            <MessageCircle className="w-6 h-6 text-primary" />
            <h2 className="text-2xl font-bold text-white">Contact us</h2>
          </div>

          <div className="rounded-2xl border border-white/10 bg-white/5 p-6 md:p-8">
            <ContactForm />
          </div>
        </section>

        {/* Back link bottom */}
        <div className="mt-16">
          <Link
            href="/"
            className="inline-flex items-center gap-2 text-gray-400 hover:text-white transition-colors"
          >
            <ArrowLeft className="w-4 h-4" />
            Back to Home
          </Link>
        </div>
      </div>
    </main>
  );
}
