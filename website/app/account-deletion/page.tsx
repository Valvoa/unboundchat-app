// SPDX-License-Identifier: MIT
import type { Metadata } from 'next';
import Image from 'next/image';
import Link from 'next/link';
import {
  ArrowLeft,
  CheckCircle2,
  ExternalLink,
  HardDrive,
  ShieldCheck,
  Trash2,
} from 'lucide-react';

import AccountDeletionForm from '@/components/AccountDeletionForm';

export const metadata: Metadata = {
  title: 'Request Account Deletion - UnboundChat',
  description:
    'Request permanent deletion of an UnboundChat account and its associated active cloud data.',
  alternates: {
    canonical: 'https://unboundchat.net/account-deletion/',
  },
};

export default function AccountDeletionPage() {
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
              Request account deletion
            </h1>
            <p className="text-gray-400">UnboundChat, offered by the project owner, an individual</p>
          </div>
        </div>

        <p className="text-lg leading-8 text-gray-300">
          You can request permanent deletion here without reinstalling or
          opening the app. If you are already signed in, the fastest path is
          Settings → Advanced Settings → Danger zone → Delete account.
        </p>

        <div className="mt-10 grid gap-4 md:grid-cols-2">
          <section className="rounded-2xl border border-white/10 bg-white/5 p-6">
            <div className="mb-3 flex items-center gap-3">
              <CheckCircle2 className="h-5 w-5 text-green-400" />
              <h2 className="font-semibold text-white">What we delete</h2>
            </div>
            <ul className="space-y-2 text-sm leading-6 text-gray-300">
              <li>Authentication account and active account metadata</li>
              <li>Encrypted sync records and remote attachment objects</li>
              <li>Linked RevenueCat customer aliases and entitlement metadata</li>
            </ul>
          </section>

          <section className="rounded-2xl border border-white/10 bg-white/5 p-6">
            <div className="mb-3 flex items-center gap-3">
              <HardDrive className="h-5 w-5 text-amber-300" />
              <h2 className="font-semibold text-white">
                What is not automatically deleted
              </h2>
            </div>
            <ul className="space-y-2 text-sm leading-6 text-gray-300">
              <li>Local data remaining on your devices</li>
              <li>Backups stored in locations you control</li>
              <li>Store transaction records and support correspondence</li>
            </ul>
          </section>
        </div>

        <section className="mt-6 rounded-2xl border border-primary/25 bg-primary/10 p-6">
          <div className="flex items-start gap-3">
            <ShieldCheck className="mt-0.5 h-5 w-5 shrink-0 text-accent" />
            <div>
              <h2 className="font-semibold text-white">
                Retention and subscription details
              </h2>
              <p className="mt-2 text-sm leading-6 text-gray-300">
                A detailed deletion receipt is retained for 30 days. A minimal
                permanent security tombstone—account/user ID, operation
                binding, actor ID, and deletion time—prevents delayed writers
                from restoring deleted data and records terminal completion.
                Provider backups age out under provider schedules.
              </p>
              <p className="mt-3 text-sm leading-6 text-gray-300">
                Account deletion does not cancel a Google Play subscription.
                Cancel it separately in{' '}
                <a
                  href="https://play.google.com/store/account/subscriptions"
                  target="_blank"
                  rel="noopener noreferrer"
                  className="inline-flex items-center gap-1 text-primary hover:underline"
                >
                  Google Play subscriptions
                  <ExternalLink className="h-3.5 w-3.5" />
                </a>
                .
              </p>
            </div>
          </div>
        </section>

        <section className="mt-12">
          <div className="mb-6 flex items-center gap-3">
            <Trash2 className="h-6 w-6 text-primary" />
            <h2 className="text-2xl font-bold text-white">
              Submit your request
            </h2>
          </div>
          <div className="rounded-2xl border border-white/10 bg-white/5 p-6 md:p-8">
            <AccountDeletionForm />
          </div>
        </section>

        <p className="mt-8 text-sm leading-6 text-gray-400">
          We will contact you to verify ownership before fulfilling a website
          request. Read the full{' '}
          <Link href="/privacy/" className="text-primary hover:underline">
            privacy policy
          </Link>{' '}
          for additional retention and service-provider information.
        </p>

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
