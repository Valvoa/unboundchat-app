// SPDX-License-Identifier: MIT
import { Metadata } from 'next';
import Link from 'next/link';
import Image from 'next/image';
import { ArrowLeft } from 'lucide-react';

export const metadata: Metadata = {
  title: 'Terms of Service - UnboundChat',
  description:
    'UnboundChat Terms of Service. Read our terms and conditions for using the app.',
};

export default function TermsOfService() {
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
            <h1 className="text-3xl font-bold text-white">Terms of Service</h1>
            <p className="text-gray-400">Last Updated: December 29, 2026</p>
          </div>
        </div>

        {/* Content */}
        <div className="prose prose-invert prose-gray max-w-none">
          <p className="text-lg text-gray-300">
            These Terms of Service (&quot;Terms&quot;) govern your use of
            UnboundChat (&quot;the app&quot;, &quot;we&quot;, &quot;our&quot;,
            or &quot;us&quot;). By using UnboundChat, you agree to these Terms.
          </p>

          <section className="mt-10">
            <h2 className="text-2xl font-bold text-white mb-4">
              1. Acceptance of Terms
            </h2>
            <p className="text-gray-300">
              By downloading, installing, or using UnboundChat, you agree to be
              bound by these Terms. If you do not agree to these Terms, do not
              use the app.
            </p>
          </section>

          <section className="mt-10">
            <h2 className="text-2xl font-bold text-white mb-4">
              2. Description of Service
            </h2>
            <p className="text-gray-300">
              UnboundChat is an AI chat application that allows you to interact
              with various AI models through third-party API providers. The app
              operates on a local-first model, storing your data primarily on
              your device. Optional cloud sync and subscription features are
              available.
            </p>
          </section>

          <section className="mt-10">
            <h2 className="text-2xl font-bold text-white mb-4">
              3. User Accounts
            </h2>
            <p className="text-gray-300 mb-4">
              UnboundChat can be used without creating an account. Optional
              accounts are available for cloud sync and subscription management:
            </p>
            <ul className="list-disc list-inside text-gray-300 space-y-2">
              <li>
                You may create an account using email, Google, Sign in with
                Apple on supported devices, or a recovery phrase without an email
              </li>
              <li>
                You are responsible for maintaining the security of your account
                credentials and recovery phrase
              </li>
              <li>
                If you lose your recovery phrase, we cannot recover your account
                or encrypted data
              </li>
            </ul>
          </section>

          <section className="mt-10">
            <h2 className="text-2xl font-bold text-white mb-4">
              4. API Keys and Third-Party Services
            </h2>
            <p className="text-gray-300 mb-4">
              UnboundChat connects to third-party AI providers using keys you
              provide or, where offered, a limited app-managed free-tier route:
            </p>
            <ul className="list-disc list-inside text-gray-300 space-y-2">
              <li>
                You are responsible for obtaining and managing your own API keys
                when you use bring-your-own-key features
              </li>
              <li>
                You must comply with the terms of service of each API provider
                you use (OpenRouter, OpenAI, Google, etc.)
              </li>
              <li>
                You are responsible for any costs incurred through your API usage
              </li>
              <li>
                Free-tier availability, model access, and limits may change or
                be withdrawn; provider terms still apply
              </li>
              <li>
                We are not liable for any issues arising from third-party API
                services, including outages, data handling, or billing disputes
              </li>
            </ul>
          </section>

          <section className="mt-10">
            <h2 className="text-2xl font-bold text-white mb-4">
              5. Subscriptions and Payments
            </h2>

            <h3 className="text-xl font-semibold text-white mt-6 mb-2">
              a) UnboundChat Pro
            </h3>
            <p className="text-gray-300 mb-4">
              UnboundChat Pro is an optional subscription on platforms where it
              is offered. Android purchases use Google Play. Windows web billing
              may be offered when configured. Apple builds do not offer Pro:
              they are bring-your-own-key apps with all features unlocked and
              may offer an optional consumable Tip Jar that unlocks nothing.
            </p>

            <h3 className="text-xl font-semibold text-white mt-6 mb-2">
              b) Billing
            </h3>
            <ul className="list-disc list-inside text-gray-300 space-y-2">
              <li>
                Subscriptions are billed on a recurring basis (monthly or
                yearly) depending on the plan you select
              </li>
              <li>
                Android subscription payments are processed through Google Play;
                Windows subscription payments use Stripe-powered RevenueCat web
                billing where offered
              </li>
              <li>
                Apple Tip Jar purchases are optional, non-recurring App Store
                consumables and do not change app features
              </li>
              <li>
                Prices are displayed in your local currency and may vary by
                region
              </li>
            </ul>

            <h3 className="text-xl font-semibold text-white mt-6 mb-2">
              c) Free Trials
            </h3>
            <p className="text-gray-300">
              On subscription platforms, we may offer free trial periods for
              Pro features. Trial eligibility is limited to one trial per user
              account. At the end of the trial period, access to Pro features
              will be restricted unless you subscribe.
            </p>

            <h3 className="text-xl font-semibold text-white mt-6 mb-2">
              d) Cancellation and Refunds
            </h3>
            <ul className="list-disc list-inside text-gray-300 space-y-2">
              <li>
                You may cancel your subscription at any time through your
                platform store account settings or the Stripe billing portal
              </li>
              <li>
                Cancellation takes effect at the end of the current billing
                period
              </li>
              <li>
                Refund policies are governed by the respective platform store
                (Google Play for subscriptions, Apple for tips) or Stripe
              </li>
              <li>
                After cancellation, you retain access to Pro features until the
                end of the paid period, followed by a short grace period for
                data migration
              </li>
            </ul>
          </section>

          <section className="mt-10">
            <h2 className="text-2xl font-bold text-white mb-4">
              6. Acceptable Use
            </h2>
            <p className="text-gray-300 mb-4">You agree not to:</p>
            <ul className="list-disc list-inside text-gray-300 space-y-2">
              <li>
                Use the app for any unlawful purpose or in violation of any
                applicable laws
              </li>
              <li>
                Interfere with or disrupt the app&apos;s services or servers
              </li>
              <li>
                Use the app to generate content that violates the terms of the
                underlying AI providers
              </li>
              <li>
                Share or redistribute your subscription access to unauthorized
                users
              </li>
              <li>
                Abuse the cloud sync service (e.g., using it as general-purpose
                file storage)
              </li>
            </ul>
          </section>

          <section className="mt-10">
            <h2 className="text-2xl font-bold text-white mb-4">
              7. Intellectual Property
            </h2>
            <p className="text-gray-300 mb-4">
              UnboundChat and its original content, features, and functionality
              are owned by UnboundChat and are protected by copyright and other
              intellectual property laws.
            </p>
            <p className="text-gray-300 mb-4">
              You may use, change, and redistribute the source code that we
              publish under the MIT License, and apps you build from it, as
              that license allows. Nothing in these Terms limits those rights:
              the Terms cover the apps we publish and our services. The UnboundChat name, logo,
              and app icon remain ours; the trademark policy published with the
              source code (TRADEMARKS.md) explains how you may use them.
            </p>
            <p className="text-gray-300">
              Content you create using the app (conversations, generated text,
              images) belongs to you, subject to the terms of the AI providers
              used to generate that content.
            </p>
          </section>

          <section className="mt-10">
            <h2 className="text-2xl font-bold text-white mb-4">
              8. Your Data
            </h2>
            <ul className="list-disc list-inside text-gray-300 space-y-2">
              <li>
                Your conversations and data are stored locally on your device by
                default
              </li>
              <li>
                If you enable cloud sync, your content is encrypted on your
                device before being transmitted
              </li>
              <li>
                You retain your rights in content you provide, subject to
                applicable law and the terms of any provider used to process it
              </li>
              <li>
                The app provides controls to export supported local data,
                delete local items, and request cloud-account deletion
              </li>
              <li>
                Refer to our{' '}
                <Link href="/privacy" className="text-primary hover:underline">
                  Privacy Policy
                </Link>{' '}
                for detailed information on data handling
              </li>
            </ul>
          </section>

          <section className="mt-10">
            <h2 className="text-2xl font-bold text-white mb-4">
              9. Disclaimer of Warranties
            </h2>
            <p className="text-gray-300 mb-4">
              UnboundChat is provided &quot;as is&quot; and &quot;as
              available&quot; without warranties of any kind, either express or
              implied, including but not limited to:
            </p>
            <ul className="list-disc list-inside text-gray-300 space-y-2">
              <li>
                The accuracy, reliability, or completeness of AI-generated
                content
              </li>
              <li>
                Uninterrupted or error-free operation of the app or third-party
                services
              </li>
              <li>The security of data transmitted to third-party AI providers</li>
              <li>
                Compatibility with all devices, operating systems, or
                configurations
              </li>
            </ul>
            <div className="mt-4 p-4 bg-yellow-500/10 border border-yellow-500/20 rounded-lg">
              <p className="text-yellow-200 font-medium">Important:</p>
              <p className="text-gray-300 mt-2">
                AI-generated content may contain errors, biases, or inaccurate
                information. Always verify important information independently.
                Do not rely solely on AI outputs for medical, legal, financial,
                or other critical decisions.
              </p>
            </div>
          </section>

          <section className="mt-10">
            <h2 className="text-2xl font-bold text-white mb-4">
              10. Limitation of Liability
            </h2>
            <p className="text-gray-300">
              To the maximum extent permitted by applicable law, UnboundChat and
              its developers shall not be liable for any indirect, incidental,
              special, consequential, or punitive damages, including but not
              limited to loss of data, loss of profits, or damages resulting
              from your use of third-party API services, regardless of the cause
              of action or theory of liability.
            </p>
          </section>

          <section className="mt-10">
            <h2 className="text-2xl font-bold text-white mb-4">
              11. Service Modifications
            </h2>
            <p className="text-gray-300">
              We reserve the right to modify, suspend, or discontinue any part
              of the app at any time, with or without notice. We will make
              reasonable efforts to notify subscribers of significant changes
              that affect paid features. Any cancellation or refund is handled
              under the applicable store or billing-provider rules and
              mandatory law.
            </p>
          </section>

          <section className="mt-10">
            <h2 className="text-2xl font-bold text-white mb-4">
              12. Termination
            </h2>
            <p className="text-gray-300">
              We may terminate or suspend your access to the cloud services at
              any time if you violate these Terms. Upon termination, your right
              to use cloud sync and subscription features will cease. Local data
              is governed by the app&apos;s local identity and deletion controls;
              export anything you need before deleting an account or changing
              identity.
            </p>
          </section>

          <section className="mt-10">
            <h2 className="text-2xl font-bold text-white mb-4">
              13. Changes to Terms
            </h2>
            <p className="text-gray-300">
              We may update these Terms from time to time. We will notify you of
              material changes by updating the &quot;Last Updated&quot; date at
              the top. Continued use of the app after changes constitutes
              acceptance of the updated Terms.
            </p>
          </section>

          <section className="mt-10">
            <h2 className="text-2xl font-bold text-white mb-4">
              14. Governing Law
            </h2>
            <p className="text-gray-300">
              These Terms shall be governed by and construed in accordance with
              applicable laws. Any disputes arising from these Terms or your use
              of the app shall be resolved through good-faith negotiation first.
            </p>
          </section>

          <section className="mt-10">
            <h2 className="text-2xl font-bold text-white mb-4">
              15. Contact Us
            </h2>
            <p className="text-gray-300">
              If you have any questions about these Terms, please contact us
              at:{' '}
              <a
                href="mailto:support@example.org"
                className="text-primary hover:underline"
              >
                support@example.org
              </a>
            </p>
          </section>
        </div>

        {/* Back to home */}
        <div className="mt-16 pt-8 border-t border-white/10">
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
