// SPDX-License-Identifier: MIT
import { Metadata } from 'next';
import Link from 'next/link';
import Image from 'next/image';
import { ArrowLeft } from 'lucide-react';

export const metadata: Metadata = {
  title: 'Privacy Policy - UnboundChat',
  description:
    "How UnboundChat handles your agent's messages, AI requests, optional accounts, diagnostics, and support.",
};

const servicePolicies = [
  ['OpenRouter', 'https://openrouter.ai/privacy'],
  ['OpenAI', 'https://openai.com/privacy'],
  ['Exa', 'https://exa.ai/privacy-policy'],
  ['Parallel', 'https://parallel.ai/privacy-policy'],
  ['DuckDuckGo', 'https://duckduckgo.com/privacy'],
  [
    'Microsoft (Bing search)',
    'https://privacy.microsoft.com/privacystatement',
  ],
  ['mermaid.ink (diagram drawing)', 'https://mermaid.ink/'],
  ['Mistral', 'https://legal.mistral.ai/terms/privacy-policy/'],
  [
    'Google (including Firebase Cloud Messaging)',
    'https://policies.google.com/privacy',
  ],
  ['Apple', 'https://www.apple.com/legal/privacy/'],
  ['Supabase', 'https://supabase.com/privacy'],
  [
    'Cloudflare (including Workers AI)',
    'https://www.cloudflare.com/privacypolicy/',
  ],
  ['Backblaze (B2)', 'https://www.backblaze.com/company/policy/privacy'],
  ['Sentry', 'https://sentry.io/privacy/'],
  ['RevenueCat', 'https://www.revenuecat.com/privacy'],
  ['Stripe', 'https://stripe.com/privacy'],
  ['Reddit', 'https://www.reddit.com/policies/privacy-policy'],
  [
    'Hetzner (only if you use one-click setup with your own account)',
    'https://www.hetzner.com/legal/privacy-policy',
  ],
  ['DigitalOcean (same)', 'https://www.digitalocean.com/legal/privacy-policy'],
] as const;

export default function PrivacyPolicy() {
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
            <h1 className="text-3xl font-bold text-white">Privacy Policy</h1>
            <p className="text-gray-400">Last Updated: December 29, 2026</p>
          </div>
        </div>

        <div className="prose prose-invert prose-gray max-w-none">
          <p className="text-lg text-gray-300">
            UnboundChat (&quot;we&quot;, &quot;our&quot;, or &quot;the
            app&quot;) is a private app for talking to your own AI agent —
            such as Hermes or OpenClaw running on your own server — and for
            chatting with AI models using your own API keys. Your agent runs
            on your server; we never host it. This policy explains which
            features contact us or third parties, what we can and cannot
            read, and what choices you have.
          </p>

          <section className="mt-10">
            <h2 className="text-2xl font-bold text-white mb-4">
              0. Who We Are
            </h2>
            <p className="text-gray-300">
              The controller of the personal data described in this policy
              is [left out of this copy: put your own name and postal address here].
              Contact:{' '}
              <a
                href="mailto:support@example.org"
                className="text-primary hover:underline"
              >
                support@example.org (an example: put your own email address here)
              </a>
              .
            </p>
          </section>

          <section className="mt-10">
            <h2 className="text-2xl font-bold text-white mb-4">
              1. Stored on Your Device by Default
            </h2>
            <p className="text-gray-300 mb-4">
              Conversation history, attachments, app settings, and other app
              data are stored in the app&apos;s local storage by default.
              API keys you add are kept in platform-protected secure
              storage.
            </p>
            <p className="text-gray-300">
              Data leaves your device when needed for a feature you use.
              Common examples are sending a message to your agent, sending a
              prompt to an AI provider, setting up a server on your cloud
              account, enabling cloud sync or a remote backup, connecting an
              external service, sending a support request, purchasing a
              subscription, or having remote diagnostics turned on. We do not
              sell your personal data, show ads, or track precise location.
            </p>
            <p className="text-gray-300 mb-4 mt-4">
              <strong>App versions.</strong>{' '}
              This policy describes app versions 1.5.249 and later. &quot;Newer app versions&quot;
              means published versions after 1.5.254, and an app built from
              the source code we publish. An app built without a server of its
              own has no remote diagnostics and does not ask.
            </p>
            <p className="text-gray-300">
              Older versions could work differently. Before 1.5.50, remote
              diagnostics could not be turned off on the free plan in some
              versions, some of those versions also saved the setting as
              &quot;on&quot; by themselves (section 8), and a restored
              backup could leave crash reports on even if it turned usage
              statistics off. Before 1.5.199, a restored backup could copy
              the installation identifier to another device. Before 1.5.227,
              a Mermaid diagram was sent to mermaid.ink as soon as it was
              shown, without asking. Before 1.5.249, &quot;Report
              problem&quot; could turn on the log text by default, and some
              versions sent reports without a reply address. If you use an
              older version, please update the app.
            </p>
          </section>

          <section className="mt-10">
            <h2 className="text-2xl font-bold text-white mb-4">
              2. Your Own Agent: Simple Mode and Encrypted Mode
            </h2>
            <p className="text-gray-300 mb-4">
              You can connect your agent in one of two modes. The app shows
              the mode of each agent in its settings and in the chat.
            </p>
            <p className="text-gray-300 mb-4">
              <strong>Simple mode</strong> (Hermes only; nothing to install
              on your server). Messages, replies, and attachments pass
              through the UnboundChat relay hosted on Cloudflare, between
              the Hermes server you connect and your devices. The relay
              processes message content and account, device, gateway,
              conversation, and delivery identifiers to route messages and
              deliver them to your devices, so it can technically read that
              content. Relay content is encrypted at rest with keys
              available to the relay; this is separate from the cloud-sync
              content described in section 6, which is encrypted on your
              device. To name a new chat automatically, the relay sends the
              first message and the first reply of that chat, each cut to at
              most 600 characters, to an AI model run by Cloudflare Workers
              AI, our hosting provider. The relay saves the short title as the
              chat name. Simple mode pairs with a one-use code and needs no
              Nous account. Notification previews are built by
              the relay and fetched by the app after a push that carries no
              message content.
            </p>
            <p className="text-gray-300 mb-4">
              <strong>Encrypted mode</strong>{' '}
              (Hermes or OpenClaw; you install Unbound Connector on your
              agent&apos;s server). Messages, files, titles, and previews
              are end-to-end encrypted between your devices and the
              connector. Our mailbox stores and forwards message content
              only in encrypted form and cannot read it. To deliver it, the
              mailbox does see: the agent link and device identifiers,
              public device keys and signed device lists, message sequence
              numbers and times, an approximate size, and whether a message
              should notify you. Push messages carry identifiers and
              delivery details, not message content; your device decrypts
              the content itself. Adding a new device uses a one-time short
              code that expires within minutes. To limit misuse of these
              codes, the relay stores a value made from your exact IP
              address together with recent attempt times. Depending on the
              relay version in use, the value is a plain hash or a hash made
              with a secret key. An open Encrypted mode connection can carry
              the same value. Neither version stores the IP address itself
              for these limits. Limits can also use account, device, agent
              link, and code identifiers.
            </p>
            <p className="text-gray-300 mb-4">
              <strong>What end-to-end encryption does not cover.</strong>{' '}
              Your agent&apos;s server, the connector on it, and the AI
              providers and tools your agent is configured to use
              necessarily process your content. Anyone who controls that
              server — you, or the server owner if you use someone
              else&apos;s — can read data stored on it. Your agent&apos;s
              server can keep its own history after you delete a chat in the
              app (section 11).
            </p>
            <p className="text-gray-300">
              <strong>Connector downloads and updates.</strong> Unbound
              Connector is downloaded from, and checks for updates at,
              unboundchat.net. Cloudflare receives normal request
              information, such as IP address and user agent, for those
              requests.
            </p>
          </section>

          <section className="mt-10">
            <h2 className="text-2xl font-bold text-white mb-4">
              3. Using Agents Without an Account
            </h2>
            <p className="text-gray-300">
              You can connect your own agent without an UnboundChat account.
              Your device then identifies itself with a key it creates; your
              agent&apos;s connector has its own key. To stop abuse, the
              relay limits how many new agent links a device and a network
              can create. For this it stores the device key and a keyed hash
              of your IP address and IPv6 network prefix, not the IP address
              itself, together with counters for the limit windows. These
              limits apply to creating agent links. Adding a device with a
              short code uses the separate limits described in section 2.
            </p>
          </section>

          <section className="mt-10">
            <h2 className="text-2xl font-bold text-white mb-4">
              4. Setting Up a Server on Your Cloud Account
            </h2>
            <p className="text-gray-300 mb-4">
              If you use one-click setup, the app talks directly to Hetzner
              or DigitalOcean with the cloud API token you provide. The
              token is never sent to us. If you choose &quot;Remember&quot;,
              it is kept in your device&apos;s protected storage. The cloud
              provider creates the server in your account, bills you
              directly, and processes data under its own policy. The cloud
              provider can technically access servers on its platform,
              including what your agent stores there.
            </p>
            <p className="text-gray-300">
              The server&apos;s start-up configuration contains a one-time
              pairing secret and public keys. The secret links the server to
              your phone in Encrypted mode. The AI model key you choose for
              the server is sent to it end-to-end encrypted; we cannot read
              it. At the end of setup the server sends a small test request
              to your AI model provider to prove that the model answers.
            </p>
          </section>

          <section className="mt-10">
            <h2 className="text-2xl font-bold text-white mb-4">
              5. AI Requests and API Keys
            </h2>
            <p className="text-gray-300 mb-4">
              When you use an AI feature, the app sends the data needed for
              that request to the configured AI provider or endpoint. This
              can include your prompt, relevant conversation history and
              instructions, selected attachments, audio, and context from
              tools or memory. Depending on your configuration, the
              recipient may be OpenRouter, OpenAI, Google, or a self-hosted
              endpoint. OpenRouter routes requests onward to the model
              provider used for the request. The recipient&apos;s terms,
              retention settings, and privacy policy apply.
            </p>
            <p className="text-gray-300 mb-4">
              When search or PDF processing is used, OpenRouter may also
              send relevant queries or documents to processing services such
              as Exa for search, Mistral for OCR, or Cloudflare Workers AI for
              PDF
              conversion, depending on the selected processing route.
            </p>
            <p className="text-gray-300 mb-4">
              Depending on the selected model and AI provider, the
              app&apos;s own agent can also search the web from your device.
              It then sends the search query directly to Exa by default, or
              to Parallel or DuckDuckGo if the agent selects one of them. If
              a search fails, the agent can send the same query to a second
              service, so both can receive it: Exa and Parallel can stand in
              for each other, also when the first one finds nothing, and
              Microsoft Bing is used only after a failed DuckDuckGo search.
              These requests use no account, but each search service that is
              used receives the query and your IP address. Parallel also
              receives a random search-session identifier, which can link
              several of your searches. When the agent reads a web page,
              your device can also contact that website directly.
            </p>
            <p className="text-gray-300 mb-4">
              If search results from an AI provider include images, the app
              loads and shows them by default. The websites that host those
              images then receive your IP address. You can turn this off
              with &quot;Show search images&quot; in the agent settings.
            </p>
            <p className="text-gray-300 mb-4">
              The app can draw Mermaid diagrams that appear in a chat. It
              shows where the drawing happens and waits until you choose
              &quot;Show diagram.&quot; It then sends the text of that
              diagram to mermaid.ink, which also receives your IP address.
              Your choice covers that diagram until the app session ends, so
              the app can send it again without asking, for example after
              you change the theme.
            </p>
            <p className="text-gray-300 mb-4">
              Enabled helper features can also make AI requests, including
              conversation titles, audio transcription, and speech
              generation. Agent features may send conversation context, tool
              results, or memory to their configured model providers while
              carrying out your task. These requests can occur as part of
              ongoing work without a separate message typed for each
              request.
            </p>
            <p className="text-gray-300 mb-4">
              <strong>Chat names.</strong>{' '}
              To name a new chat, the app sends your first message to an AI
              model. In newer app versions it goes to the same service that
              answers the chat, unless you chose another model for chat names.
              If you had chosen the old default, Gemini 3 Flash Preview on
              OpenRouter, yourself, choose it again after the update to keep it.
              A title that OpenRouter makes without a key of yours goes
              through our free-tier function, which chooses the model itself.
              If that service gives no usable name, the app makes one on your
              device from the first words of your message.
            </p>
            <p className="text-gray-300 mb-4">
              In published versions 1.5.254 and earlier, your first message
              goes to OpenRouter by default, even if your own server, OpenAI,
              or Google answers the chat. Without an OpenRouter key in the app,
              and while free messages are available to you, it passes through
              our free-tier function described below. You
              can turn chat names by AI off in Settings, under Helper Models.
            </p>
            <p className="text-gray-300 mb-4">
              Turning a voice message into text is a separate helper. In all
              versions the recording goes to OpenRouter by default, also when
              another service answers the chat. You can choose a model from
              another provider or turn it off in the same place.
            </p>
            <ul className="list-disc list-inside text-gray-300 space-y-2">
              <li>
                For ordinary bring-your-own-key AI requests, the app sends
                data directly to the configured provider using your key.
              </li>
              <li>
                On supported non-Apple builds, the limited free tier sends
                the request through an UnboundChat Supabase Edge Function and
                then to
                OpenRouter using an app-managed key. OpenRouter receives the
                content of those requests — messages, photos, files, and
                voice — and processes it under its own terms and privacy
                policy.
              </li>
              <li>
                The free-tier route uses a persistent random installation
                identifier and receives normal network metadata. For quota,
                cost, and abuse controls, it retains per-installation usage
                and a server-keyed client bucket derived from your network
                address, together with counts, cost, status, and
                first/last-use timestamps. The server also issues an access
                token for your installation. It keeps a hash of that token
                with the installation identifier, the client bucket, and the
                times it was issued and last used. This operational
                processing applies even when optional remote diagnostics are
                off. The route uses the same installation identifier that
                remote diagnostics use (section 8).
              </li>
              <li>
                The app is designed not to add user-provided API keys to
                analytics or support payloads. Do not paste a key into
                support text or include one in content you choose to attach.
                If you enable sync, an encrypted copy can be included in
                synced data.
              </li>
              <li>
                OpenRouter&apos;s Zero Data Retention filter limits choices
                to endpoints represented by OpenRouter as ZDR-compatible;
                the provider&apos;s current policy remains controlling.
              </li>
              <li>
                The app does not send messages for your own agent to an AI
                provider. Your agent&apos;s server decides which AI provider
                to use. In Simple mode, our relay also uses an AI model to
                name chats (section 2).
              </li>
            </ul>
          </section>

          <section className="mt-10">
            <h2 className="text-2xl font-bold text-white mb-4">
              6. Optional Accounts and Cloud Sync
            </h2>
            <p className="text-gray-300 mb-4">
              You can use the app without an UnboundChat account, including
              with your own agent. An account is needed for paid features,
              so a purchase follows you to a new device, and for syncing
              ordinary chats between devices. If you create an account,
              Supabase processes authentication and account metadata.
              Available sign-in methods include email and password, Google,
              Sign in with Apple on supported Apple devices, and a
              recovery-phrase
              account that does not require your personal email address.
            </p>
            <p className="text-gray-300 mb-4">
              A recovery-phrase account derives a synthetic identifier and
              authentication credentials locally using PBKDF2-SHA256. The
              phrase itself is not transmitted, but the derived credentials
              are used with Supabase. Keep the phrase safe: we cannot recreate
              it.
            </p>
            <p className="text-gray-300 mb-4">
              For email, Google, and Apple accounts, cloud sync uses a
              separate encryption passphrase. For recovery-phrase accounts,
              the phrase deterministically derives both the Supabase
              credentials and sync key inputs. Sync content is encrypted on
              your device with authenticated encryption before upload.
              Current key material uses a versioned Argon2id-based
              derivation with legacy PBKDF2 compatibility. Supabase stores
              account metadata plus encrypted conversations, messages,
              settings, favourites, and encrypted API-key material.
              Cloud Sync also encrypts folders, projects, chat preferences and
              read status, citations, tool calls and results, memories, completed
              agent runs and steps, tasks, skills and their files, and personas
              on your device. Record IDs, times, revisions, deletion flags and
              some links between records remain readable. Optional attachments
              and the files in your Home, chat and project workspaces are
              encrypted on your device too and go to Backblaze (B2), our
              storage provider for synced files, which receives your IP
              address, the encrypted size, and a path with your account
              identifier. Cloud Sync uploads standalone workspace files up to
              25 MiB, including images, even when Sync Attachments is off.
              The app does not add larger files to a workspace; larger ones
              kept from older versions stay on the device. Chat attachments
              sync when Sync Attachments is on. After you turn it off, a sync
              that is already running can still upload attachments. When the
              encryption format of your synced data is upgraded, a device can
              also download attachments that are already in the cloud and
              upload them again in the new format, even when Sync Attachments
              is off on that device.
              Workspace metadata and extracted text are encrypted too.
              Supabase keeps a record of each attachment; its size, storage
              path, and the identifiers of your account and the message are
              readable. Encrypted attachments from older app versions can
              still be stored at Supabase itself. We do not store the key needed to decrypt that sync
              content. Usage-cost records are different: sync
              uploads them without this encryption. Each one holds the model
              id, cost, token counts, time, identifiers of the chat,
              message, and AI request, and a short hash made from the API
              key. Deleting a chat does not delete its usage-cost records;
              wiping cloud data or deleting the account does.
            </p>
            <p className="text-gray-300 mb-4">
              Recovery-phrase accounts have one limit. The app derives a
              password from the phrase, sends it to our sign-in service when
              you create the account or sign in, and also makes the sync key
              from it. For these accounts, protection of synced content from
              us therefore depends on the sign-in service not recording that
              password. A separate encryption passphrase does not have this
              limit, because the app does not send it to us. With an email
              account, choose one that differs from your account password.
            </p>
            <p className="text-gray-300 mb-4">
              If you configure SSH targets, their addresses, host-key pins,
              credentials, and per-chat grants are stored locally. Signed-in
              users with sync enabled also store these details in a separate
              encrypted sync record. When signed in, you need sync and a current
              cloud grant to start an SSH command or connection. Guest SSH
              targets and grants are not synced.
            </p>
            <p className="text-gray-300">
              Account identifiers, authentication records, subscription
              state, provider profile fields such as email, display name,
              and avatar, and encryption salts and version metadata are
              service metadata, not encrypted chat content. When you are
              signed in, we also store a list of your devices: an
              identifier, the device name (on Windows, the computer name),
              the platform, and when it was last active. For the Cloud Sync
              limit, we store running size totals for your account. They cover
              your synced records and files, and can also include edits and
              unfinished uploads. When Google sign-in is first
              added to an account you already have, it replaces your earlier
              password, second factor, and other sign-ins, and we store the
              time. For one minute it blocks older sign-ins and a change of
              password, email, or phone. We delete it
              when a later sign-in of this kind clears old entries, and both
              records at the latest with your account. The exact profile
              fields depend on what the selected sign-in
              provider supplies. Row-level access controls are also used to
              isolate accounts.
            </p>
          </section>

          <section className="mt-10">
            <h2 className="text-2xl font-bold text-white mb-4">
              7. Backups and Connected Services
            </h2>
            <p className="text-gray-300 mb-4">
              Backups are optional. New protected backups use AES-256-GCM
              with a random archive key and versioned Argon2id-based passphrase
              wrapping;
              older PBKDF2 backup formats remain readable for migration.
              Depending on your choice, encrypted backup files may remain
              local or be sent to Google Drive, an S3-compatible service such as
              R2,
              S3, or B2, or an SMB network share. The destination provider sees
              the
              encrypted file and normal account/network metadata.
            </p>
            <p className="text-gray-300 mb-4">
              If you choose an unprotected backup or export, its contents are
              not encrypted by
              UnboundChat. Protect the file and its destination yourself
              before copying or sharing it.
            </p>
            <p className="text-gray-300 mb-4">
              Backups that include settings can also include your remote
              diagnostics setting (section 8). When a newer app version
              restores it, a saved &quot;off&quot; in the backup or on the
              device always wins. Permission to send reports stays on
              the device where you agreed. A backup without a saved choice
              changes nothing. Published versions 1.5.249 to 1.5.254 use the setting from the
              backup instead, or their default, which is on, if the backup
              has none. Check the setting after a restore in those versions.
            </p>
            <p className="text-gray-300 mb-4">
              If you connect Google Drive, Gmail, Calendar, or Contacts,
              Google processes the OAuth sign-in and the data requested
              through those APIs. The app requests service-specific scopes
              and stores connection secrets in protected local storage. Only
              connect an account if you accept the provider&apos;s terms and
              permissions.
            </p>
            <p className="text-gray-300 mb-4">
              When you grant a chat access to a saved SSH target, its model
              can run commands, use interactive shells and file transfer,
              and open loopback-bound SSH forwards without approving each
              individual payload. The remote account can expose other
              machines through forwarding. Commands, transferred files, and
              remote output go to the chosen machine and tool results can
              enter your chat and AI model context. Configure a limited
              remote account and revoke the chat grant when access is no
              longer needed. Remote diagnostics are designed to exclude SSH
              payloads and credentials.
            </p>
            <p className="text-gray-300">
              On supported platforms, push services such as Firebase Cloud
              Messaging receive device and delivery identifiers to notify
              the app of new activity. Push messages from UnboundChat do not
              carry message content. In Simple mode, where notification
              previews are enabled, the app fetches the preview from the
              relay and shows it in an operating-system notification. In
              Encrypted mode, your device decrypts the preview itself.
            </p>
          </section>

          <section className="mt-10">
            <h2 className="text-2xl font-bold text-white mb-4">
              8. App Diagnostics
            </h2>
            <p className="text-gray-300 mb-4">
              Remote diagnostics are optional. Newer app versions ask on one
              of the first screens whether you want to send usage statistics
              and crash reports, unless you already answered in a newer
              version or saved a refusal. A saved &quot;off&quot; stays off.
              The reports also stay off until you
              answer, if you choose not to send, and if the app cannot read
              your saved choice. An &quot;on&quot; saved by a version that
              never asked or restored from a backup cannot turn reports on.
              On the free plan, some
              versions before 1.5.50 cannot turn them off; update the app
              first. You can change your choice in Settings → About → Help
              Improve UnboundChat. This setting does not control requests
              that a feature needs to work, such as the free tier (section
              5).
            </p>
            <p className="text-gray-300 mb-4">
              Published versions 1.5.254 and earlier do not ask. In those versions
              remote diagnostics are on by default until you turn them off
              in the same setting. If only that default was in use, a newer
              version asks after the update, and these reports stay off
              until you answer.
            </p>
            <p className="text-gray-300 mb-4">
              Some versions before 1.5.50 saved &quot;on&quot; by themselves
              on the free plan, even over an earlier &quot;off&quot;. Since
              a newer version cannot tell this from your own choice, it
              asks again and keeps reports off until you agree.
            </p>
            <p className="text-gray-300 mb-4">
              When you turn remote diagnostics off, newer app versions create
              and send no further usage statistics or crash reports. Reports
              created before you turned them off can still arrive. Published
              versions 1.5.254 and earlier still send Sentry one last
              technical message that the current app session has ended. It
              contains the random installation identifier, a random session
              identifier, the app version, when the session started, how long
              it lasted, and the number of errors, but no chats or other
              content.
            </p>
            <p className="text-gray-300 mb-4">
              In published versions 1.5.254 and earlier, a crash report from
              Windows or Linux can also contain data from the app&apos;s
              memory, such as your user name, folder names, or other settings
              of your computer. On Windows, if the app crashes after you turn
              the reports off and before you close it, that report can still be
              sent.
              Update the app.
            </p>
            <p className="text-gray-300 mb-4">
              When remote diagnostics are on, allowlisted structured events
              are sent to Supabase and crash reports are sent to Sentry.
              They can include a random installation identifier, an
              app-session identifier made from the time the session started,
              app/build version, platform, operating-system and device
              model, feature milestones, safe error codes and categories,
              and reduced stack-frame information. The free tier uses the
              same installation identifier (section 5). Events about chats
              and other AI requests, including failed ones, can also include
              the model id. When the first part of a reply arrives, an event
              can include a provider label and rough ranges for the waiting
              time, the prompt size, and the number of tool calls.
              Diagnostics also include agent tool failure reports: tool
              name, error code, stage, model id, timing, and whether the
              task still succeeded. These reports are designed to exclude
              prompts, answers, page text, files, URLs, tool arguments, and
              raw error messages.
            </p>
            <p className="text-gray-300 mb-4">
              In app versions with usage counters, these diagnostics also
              count daily sessions, time spent in sessions, messages sent,
              and features used. Milestones record steps such as
              installation, the first API key added, the first message, and
              agent setup. With diagnostics on, we count pairing attempts,
              successful pairing and use, including the first message.
              They can include a fixed label such as the
              provider name. The counters are designed to exclude agent
              names, addresses, and chat text.
            </p>
            <p className="text-gray-300 mb-4">
              The app can also send a limited settings snapshot once per app
              session. It uses fixed labels and yes-or-no values for app
              lock, backup, sync, notifications, appearance, plan, and agent
              features. It shows whether items such as SSH targets,
              connected services, signed-in browser sites, schedules, saved
              skills, memory notes, open tasks, or projects are present. It
              is designed to exclude their names, addresses, contents, and
              credentials. Structured events can also carry a short
              diagnostic trail of recent event names and the time between
              them.
            </p>
            <p className="text-gray-300 mb-4">
              Structured log events have a 30-day target that starts when
              the server receives them, not when they happened on your
              device. Cleanup works in daily groups, so an event can stay
              somewhat longer. When storage is under pressure, older events
              can be removed sooner. To limit duplicates and volume, the
              server also keeps retry identifiers for about 31 days and
              daily event counts per installation for about 7 days.
            </p>
            <p className="text-gray-300 mb-4">
              Daily usage counters, feature counts, and milestones use a
              separate cutoff of 210 UTC days. Expired records are removed
              in batches, so cleanup can take more than one pass. Our server
              has used these cleanup rules since November 2026. They are
              targets, not exact deletion times. They do not cover Sentry,
              support messages, or other service data. The free-tier request
              counters in section 5 are also separate and continue when
              optional diagnostics are off.
            </p>
            <p className="text-gray-300 mb-4">
              We watch these error codes for spikes on our own services,
              such as the free tier, relay, sign-in, and pairing, and
              receive email alerts and a daily summary. These alerts contain
              event names, error codes, counts, dates, app versions, and
              platforms.
            </p>
            <p className="text-gray-300">
              Structured events and usage counters are designed to exclude
              prompts, message text, API keys, file contents, and raw
              exception messages. The app filters the crash reports it
              prepares. The Sentry library can also send native crash and
              hang reports with a stack and device details. In published
              versions 1.5.254 and earlier it also sends a record of when app
              sessions start and end. A crash report may still
              include some text from the error. Screenshots and view
              hierarchies are not attached. Local diagnostic files hold a
              more detailed record that is designed to exclude message text.
              You can share them, for example with &quot;Report
              problem&quot;. Although the app sends no GPS coordinates or
              geo field, Sentry can infer approximate country, city, or
              region from the connecting IP address at ingest. Turning
              remote diagnostics off stops future usage statistics and crash
              reports from that installation, except the one last message of
              older versions described above; it does not recall data already
              delivered. A
              crash before reporting has fully shut
              down may still be sent. If a restored backup turns them off, this
              takes full effect the next time the app starts.
            </p>
          </section>

          <section className="mt-10">
            <h2 className="text-2xl font-bold text-white mb-4">
              9. Website and Support
            </h2>
            <p className="text-gray-300 mb-4">
              Cloudflare hosts and protects this website and may process
              normal request information such as IP address, device/browser
              headers, requested URL, timing, and security signals. The
              website support form sends your name, reply email, subject,
              message, and a Turnstile verification token to our
              Cloudflare Worker. Turnstile helps distinguish legitimate requests
              from automated abuse.
            </p>
            <p className="text-gray-300 mb-4">
              Native support reports are user-initiated and sent without an
              account identifier, although Cloudflare still receives normal
              network metadata. You can open them from Settings or with
              &quot;Report problem&quot; next to an error. The app contact
              form requires a reply email address, which is included with
              your request so we can respond. Depending on the report and
              your choices, the subject and message can include your note,
              app/platform/OS/locale, provider/model/message status, a
              bounded excerpt of the selected message, an image URL, and two
              separate attachments. &quot;Attach diagnostics&quot; adds
              recent event names, error codes, and timings without message
              text; &quot;Report problem&quot; turns it on by default, and
              you can turn it off before sending. &quot;Also attach log
              text&quot; adds an optional bounded diagnostic-log tail and is
              off unless you turn it on. If remote diagnostics are on, the
              report also includes the installation and app-session
              identifiers, so we can match it with diagnostics from the same
              installation. If they are off, the report does not add these
              identifiers, but log text that you attach can still contain
              the app-session identifier.
            </p>
            <p className="text-gray-300 mb-4">
              Cloudflare Email Service forwards accepted support messages to
              our Gmail inbox. For native reports, our server then also
              tries to save a copy in our Supabase database. If we do not
              get confirmation that it was saved, the report may be only in
              the inbox or in both places. The copy contains the message as
              sent, including your reply address and any log text you
              attached, and the identifiers and app details listed above. We
              use the content to respond and handle the request. Do not
              include API keys, recovery phrases, passwords, or unnecessary
              chat content.
            </p>
            <p className="text-gray-300 mb-4">
              The website account-deletion form sends the UnboundChat account
              identifier,
              account type, reply email, permanent-deletion confirmation,
              and Turnstile token through the same protected Cloudflare
              path. We use those fields to locate the account, verify
              ownership, fulfill the deletion request, and document its
              completion. The form does not ask for a password, recovery
              phrase, sync passphrase, backup password, or API key.
            </p>
            <p className="text-gray-300">
              The website also offers optional Reddit advertising
              measurement. The Reddit pixel is not loaded until you choose
              &quot;Allow Reddit analytics.&quot; If allowed, Reddit can
              receive page, referral, browser, device, network,
              cookie/identifier, and PageVisit or download/store-link
              conversion information. Your choice is saved in local storage
              or a first-party preference cookie and can be changed using
              &quot;Privacy choices.&quot;
            </p>
          </section>

          <section className="mt-10">
            <h2 className="text-2xl font-bold text-white mb-4">
              10. Subscriptions and Payments
            </h2>
            <p className="text-gray-300">
              RevenueCat manages purchase and entitlement status. It
              receives a customer identifier, which is your UnboundChat
              account identifier when you are signed in, product and
              entitlement details, purchase/renewal status, dates, and
              platform information. Paid features are linked to an
              UnboundChat account so they work on all your devices; that
              account can be a recovery-phrase account without your email
              address. Android purchases use Google Play. Desktop builds may
              use RevenueCat&apos;s Stripe-powered web billing where it is
              offered. Apple builds do not offer a Pro subscription. Their
              optional consumable App Store tip jar does not unlock features
              or provide AI usage. Payment providers process billing details
              under their own policies. They do not receive chat content or
              your AI API keys from UnboundChat.
            </p>
          </section>

          <section className="mt-10">
            <h2 className="text-2xl font-bold text-white mb-4">
              11. Retention and Deletion
            </h2>
            <ul className="list-disc list-inside text-gray-300 space-y-2">
              <li>
                You can delete local data in the app. Automatic chat
                cleanup, if you turn it on, also deletes older chats. Device
                backup or uninstall behavior can vary by platform.
              </li>
              <li>
                You can delete individual local items, clear local data, or
                request deletion of an UnboundChat account and its active
                cloud records from Settings. You can also submit a request
                without opening the app through the dedicated{' '}
                <a
                  href="/account-deletion/"
                  className="text-primary hover:underline"
                >
                  account deletion page
                </a>{' '}
                (<code>/account-deletion/</code>).
              </li>
              <li>
                Account deletion uses a durable server-side cleanup process and
                is not reported
                complete until the service confirms the active account data
                and authentication record were removed.
              </li>
              <li>
                The detailed server-side deletion receipt is retained for 30
                days. A minimal permanent security tombstone containing the
                account/user ID, operation binding, deletion actor ID, and
                completion time is retained to prevent delayed writers from
                recreating deleted data and to prove terminal deletion.
              </li>
              <li>
                Support email is retained as needed for support, security,
                operations, and legal obligations. If a native support
                report was also saved in our database, that copy has a
                target of 365 days, or 30 days after we close the request;
                we can hold it longer for support, security, or legal
                reasons. Already-delivered diagnostics follow the targets of
                30 days for log events and 210 days for usage counts
                (section 8). Crash reports at Sentry follow the retention
                schedule of our Sentry plan. Infrastructure or provider
                backups may age out under the relevant provider&apos;s
                retention schedule.
              </li>
              <li>
                Backups stored in your own Google Drive, S3-compatible
                storage, network share, or local folders remain under your
                control and are not removed by deleting an UnboundChat
                account.
              </li>
              <li>
                Messages on our relay and mailbox expire. Today, Simple-mode
                messages and Encrypted-mode envelopes are kept for up to 28
                days; if you buy a plan with longer history, its stated
                period applies. An encrypted mailbox that none of your
                devices has used for 90 days is deleted with its data.
                Deleting an agent chat in the app normally also asks our
                servers and your agent to delete it. If the app no longer
                has rights to that connection, only the copy on your device
                is deleted. Encrypted copies can wait on our mailbox until
                they are received or expire. Simple-mode chat titles and
                security and operational metadata can be kept longer.
                Deleting chats does not delete copies held by your
                agent&apos;s server, its AI providers, or its tools.
              </li>
              <li>
                Removing an agent in the app removes its connection from
                that device. In Encrypted mode, the owner device also asks
                our server to delete the mailbox. To remove a server created
                with one-click setup, delete it in your cloud
                provider&apos;s console; we cannot.
              </li>
              <li>
                Account deletion does not cancel a Google Play subscription.
                Cancel store subscriptions
                separately through the store account that purchased them.
                Store transaction records remain under the applicable
                store&apos;s retention rules.
              </li>
            </ul>
          </section>

          <section className="mt-10">
            <h2 className="text-2xl font-bold text-white mb-4">
              12. Service Providers
            </h2>
            <p className="text-gray-300 mb-4">
              Third-party services process data under their own terms and
              policies. Which ones apply depends on the features you choose:
            </p>
            <ul className="list-disc list-inside text-gray-300 space-y-1">
              {servicePolicies.map(([name, url]) => (
                <li key={name}>
                  <a
                    href={url}
                    target="_blank"
                    rel="noopener noreferrer"
                    className="break-words text-primary hover:underline"
                  >
                    {name} — {url}
                  </a>
                </li>
              ))}
            </ul>
          </section>

          <section className="mt-10">
            <h2 className="text-2xl font-bold text-white mb-4">
              13. Security
            </h2>
            <p className="text-gray-300">
              We use protected platform storage, authenticated encryption,
              end-to-end encryption in Encrypted mode, TLS, server-side
              authorization, bounded support inputs, abuse controls, and
              minimized diagnostics. No system is perfectly secure. Protect
              your device, account credentials, recovery phrase, encryption
              passphrase, backup password, cloud tokens,
              provider keys, and the server your agent runs on. See our{' '}
              <Link href="/security/" className="text-primary hover:underline">
                security overview
              </Link>{' '}
              (<code>/security/</code>) for more detail.
            </p>
          </section>

          <section className="mt-10">
            <h2 className="text-2xl font-bold text-white mb-4">
              14. Legal Bases (EEA and UK)
            </h2>
            <p className="text-gray-300 mb-4">
              Where the GDPR applies, we rely on:
            </p>
            <ul className="list-disc list-inside text-gray-300 space-y-2">
              <li>
                <strong>performance of a contract</strong> — to deliver
                messages to and from your agent, run the features you use,
                sync, the free tier, and purchases;
              </li>
              <li>
                <strong>legitimate interests</strong>{' '}
                — to keep the service secure and prevent abuse (rate limits, hashed IP
                addresses). This is also the basis for remote diagnostics in
                published versions 1.5.254 and earlier. You can
                object by turning remote diagnostics off; if your older
                version does not allow that, update the app first;
              </li>
              <li>
                <strong>consent</strong> — for remote diagnostics when you
                chose to send them in a newer app version, for the optional
                Reddit website measurement, and for sending your diagnostic
                log with a support report; you can withdraw it for the
                future at any time;
              </li>
              <li>
                <strong>legal obligation</strong> — for records we must
                keep, such as deletion receipts and store transaction
                records.
              </li>
            </ul>
            <p className="text-gray-300">
              Our providers may process data outside the EEA, including in
              the United States. Where they do, transfers rely on the EU–US
              Data Privacy Framework where the provider is certified, or on
              the European Commission&apos;s standard contractual clauses.
              You can also lodge a complaint with your local data protection
              authority; in Croatia that is AZOP (azop.hr).
            </p>
          </section>

          <section className="mt-10">
            <h2 className="text-2xl font-bold text-white mb-4">
              15. Children&apos;s Privacy
            </h2>
            <p className="text-gray-300">
              UnboundChat is not intended for children under 13, and we do
              not knowingly collect personal information from children under
              13. AI providers and stores may impose higher minimum ages in
              their terms.
            </p>
          </section>

          <section className="mt-10">
            <h2 className="text-2xl font-bold text-white mb-4">
              16. Your Choices and Rights
            </h2>
            <p className="text-gray-300 mb-4">
              Depending on your jurisdiction, you may have rights to access,
              correct, export, restrict, object to, or delete personal data.
              In the app you can manage local data, remote diagnostics,
              connected services, sync, backups, your agents and their mode,
              and account deletion. Website Reddit consent is managed
              through &quot;Privacy choices.&quot;
            </p>
            <p className="text-gray-300">
              To delete an UnboundChat account and its associated active
              cloud data, use the{' '}
              <a
                href="/account-deletion/"
                className="text-primary hover:underline"
              >
                account deletion request form
              </a>{' '}
              (<code>/account-deletion/</code>) or
              its prepared email fallback. For access, correction, export,
              restriction, objection, or another request concerning data we
              control, use the{' '}
              <Link href="/support/" className="text-primary hover:underline">
                support form
              </Link>{' '}
              (<code>/support/</code>) or email{' '}
              <a
                href="mailto:support@example.org"
                className="text-primary hover:underline"
              >
                support@example.org (an example: put your own email address here)
              </a>
              . We may need enough information to verify and
              locate the relevant account or correspondence.
            </p>
          </section>

          <section className="mt-10">
            <h2 className="text-2xl font-bold text-white mb-4">
              17. Changes to This Policy
            </h2>
            <p className="text-gray-300">
              We may update this policy as the product or its service
              providers change. We will update the date above and provide
              any additional notice required by applicable law. Review the
              current policy before using a newly introduced connected
              feature.
            </p>
          </section>
        </div>

        <div className="mt-16 pt-8 border-t border-white/10">
          <Link
            href="/"
            className="inline-flex items-center gap-2 text-gray-400
            hover:text-white transition-colors"
          >
            <ArrowLeft className="w-4 h-4" />
            Back to Home
          </Link>
        </div>
      </div>
    </main>
  );
}
