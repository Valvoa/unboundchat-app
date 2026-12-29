// SPDX-License-Identifier: MIT
import type { Metadata } from 'next';
import Image from 'next/image';
import Link from 'next/link';
import { ArrowLeft } from 'lucide-react';

export const metadata: Metadata = {
  title: 'Delete Your Data - UnboundChat',
  description:
    'How to delete chats and synced data in UnboundChat while keeping your account.',
  alternates: {
    canonical: 'https://unboundchat.net/data-deletion/',
  },
};

export default function DataDeletionPage() {
  return (
    <main className="min-h-screen py-24 px-6">
      <div className="max-w-3xl mx-auto">
        <Link
          href="/"
          className="inline-flex items-center gap-2 text-gray-400 hover:text-white transition-colors mb-8"
        >
          <ArrowLeft className="w-4 h-4" />
          Back to Home
        </Link>

        <div className="flex items-center gap-4 mb-8">
          <Image
            src="/icon.png"
            alt="UnboundChat"
            width={48}
            height={48}
            className="rounded-xl"
          />
          <div>
            <h1 className="text-3xl font-bold text-white">
              Delete some of your data without deleting your account
            </h1>
            <p className="text-gray-400">UnboundChat · Developer: project owner, an individual</p>
          </div>
        </div>

        <div className="prose prose-invert prose-gray max-w-none">
          <p className="text-lg text-gray-300">
            These controls in the UnboundChat app let you delete data while
            keeping your account.
          </p>

          <section className="mt-10">
            <h2 className="text-2xl font-bold text-white mb-4">
              Delete chats
            </h2>
            <ul className="list-disc list-inside text-gray-300 space-y-2">
              <li>
                One chat, including an agent chat: in the chat list, open
                the chat&apos;s menu → Delete → Delete to confirm. Agent
                chat deletion normally also asks for removal of the remote
                conversation.
              </li>
              <li>
                All ordinary conversations: Settings → Advanced Settings →
                Danger Zone → Delete Ordinary Chats. Type DELETE and choose
                Delete All. On desktop, open Settings → Danger Zone instead.
                Delete agent chats individually from the chat list.
              </li>
              <li>
                With Cloud Sync, ordinary chat deletions reach the cloud and
                other devices when sync completes. Encrypted deletion records
                can remain on the server. Usage-cost records of a deleted
                chat (model, cost, token counts, time, and identifiers) also
                remain and are readable by us. Use Wipe Cloud Data below to
                remove both.
              </li>
            </ul>
          </section>

          <section className="mt-10">
            <h2 className="text-2xl font-bold text-white mb-4">
              Delete synced data and uploaded media
            </h2>
            <p className="text-gray-300 mb-4">
              Open Settings → Advanced Settings → Data → Cloud Sync. On
              desktop, open Settings → Data → Cloud Sync.
            </p>
            <ul className="list-disc list-inside text-gray-300 space-y-2">
              <li>
                Synced chat attachments: turn off Sync Attachments and confirm
                Delete. This removes uploaded chat attachments when the
                operation succeeds; messages remain synced, and so do
                workspace files. A sync on this device, or on another
                device where the switch is on, can still upload attachments
                afterwards.
              </li>
              <li>
                Synced records and attachments: choose Danger Zone → Wipe Cloud
                Data → Wipe &amp; Sign Out All. When cleanup succeeds, cloud
                sync records and uploaded sync attachments are removed. Your
                account and this device&apos;s local data are kept; all devices
                are signed out.
              </li>
            </ul>
          </section>

          <section className="mt-10">
            <h2 className="text-2xl font-bold text-white mb-4">
              Stop remote diagnostics
            </h2>
            <p className="text-gray-300">
              In Settings → About, turn off Help Improve UnboundChat.
              Turning remote diagnostics off stops future usage statistics
              and crash reports from that installation; it does not recall
              data already delivered. A crash before reporting has fully shut
              down may still be sent. Published versions 1.5.254 and earlier
              still send one last technical message, and their crash reports
              from Windows and Linux can contain data from the app&apos;s
              memory (see the Privacy Policy). Structured log events have a 30-day
              target that starts when the server receives them, not when
              they happened on your device. Daily usage counters, feature
              counts, and milestones use a separate cutoff of 210 UTC days.
              These are targets, not exact deletion times. Newer app
              versions ask first and send no usage statistics or crash
              reports until you agree. An &quot;on&quot; saved by a version that never asked
              or restored from a backup cannot turn reports on. In
              published versions 1.5.254 and earlier they are on by default. Some
              versions before 1.5.50 could not turn them off on the free
              plan and saved &quot;on&quot; by themselves; update the app,
              then check the setting. This setting does not control requests
              that a feature needs to work, such as the free tier.
            </p>
          </section>

          <section className="mt-10">
            <h2 className="text-2xl font-bold text-white mb-4">
              What is kept and for how long
            </h2>
            <ul className="list-disc list-inside text-gray-300 space-y-2">
              <li>
                Messages on our relay and mailbox expire. Today, Simple-mode
                messages and Encrypted-mode envelopes are kept for up to 28
                days; if you buy a plan with longer history, its stated
                period applies. An encrypted mailbox that none of your
                devices has used for 90 days is deleted with its data.
                Simple-mode chat titles and security and operational
                metadata can be kept longer.
              </li>
              <li>
                Support email is retained as needed for support, security,
                operations, and legal obligations. If a native support
                report was also saved in our database, that copy has a
                target of 365 days, or 30 days after we close the request;
                we can hold it longer for support, security, or legal
                reasons. Already-delivered diagnostics follow the targets of
                30 days for log events and 210 days for usage counts. Crash
                reports at Sentry follow the retention schedule of our
                Sentry plan. Infrastructure or provider backups may age out
                under the relevant provider&apos;s retention schedule.
              </li>
              <li>
                Deleting chats does not delete copies held by your agent&apos;s
                server, its AI providers, or its tools. Backups in your own
                storage remain under your control.
              </li>
            </ul>
          </section>

          <p className="mt-10 text-gray-300">
            To delete your account and its active cloud data, use the{' '}
            <a href="/account-deletion/" className="text-primary hover:underline">
              account deletion page
            </a>
            . Read the{' '}
            <Link href="/privacy/" className="text-primary hover:underline">
              privacy policy
            </Link>{' '}
            for the full retention and service-provider details.
          </p>
        </div>

        <div className="mt-16 border-t border-white/10 pt-8">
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
