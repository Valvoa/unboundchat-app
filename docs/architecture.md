# Architecture

This page explains the main parts of UnboundChat, where data is kept and what
happens when you send a message. It is a map for reading the code, not a full
specification. Links lead to the code or to a page with more detail.

- [The parts](#the-parts)
- [Inside the app](#inside-the-app)
- [Where data is kept](#where-data-is-kept)
- [How a message travels](#how-a-message-travels)
- [How the agent uses tools](#how-the-agent-uses-tools)
- [Sync](#sync)
- [Encryption in short](#encryption-in-short)
- [Chats with an agent on your computer](#chats-with-an-agent-on-your-computer)
- [Where to start reading](#where-to-start-reading)

## The parts

| Part | Where | What it does | Needed? |
| --- | --- | --- | --- |
| The app | `lib/`, with `android/`, `ios/`, `linux/`, `macos/`, `windows/` | Everything the user sees, and most of the work | Yes |
| Model provider | Not ours | Answers messages. OpenRouter, OpenAI, Google Gemini or your own server | Yes, one of them |
| Sync backend | `supabase/` | Accounts and encrypted copies of chats | No |
| Unbound Connector | `connector/` | Runs next to a Hermes or OpenClaw agent on your computer and links it to the app | No |
| Relay | `relay/` | Carries encrypted messages between the app and the connector over the internet | No |
| Protocol | `protocol/` | The description and test data of the messages that the app and connector exchange | Only with the connector |
| Website and console | `website/`, `admin/` | The public site and the operator's view | No |

The app works with a model provider alone. The other parts add features.

## Inside the app

The app is written in Flutter. The same Dart code runs on all five systems, with
small native parts in the platform folders.

- `lib/features/<name>/` holds one feature. `presentation/` has screens and
  widgets, `domain/` has the rules and data types, `data/` reads and writes the
  database.
- `lib/services/` holds the engines that are not tied to one screen: model
  requests, the agent, sync, backup, notifications.
- `lib/core/` holds the database, configuration, errors and other basics.
- `lib/shared/` holds widgets used by several features.

Parts find each other through Riverpod providers. A screen reads a provider and
does not build a service itself. A
[test](../test/unit/architecture/layering_test.dart) stops new direct imports
from screens into `lib/services/`.

The build profile decides which servers a build knows about.
[`backend_build_profile.dart`](../lib/core/config/backend_build_profile.dart)
checks it at start. With the example profile there are none.

## Where data is kept

| Data | Where |
| --- | --- |
| Chats, messages, folders, projects, agent history, the list of changes waiting for sync | A SQLite database encrypted with SQLCipher. The tables are in [`tables.dart`](../lib/core/database/tables.dart) and the `tables_*.dart` files beside it |
| The database key, API keys, connector credentials | The system's secure storage, such as Android Keystore or a Linux keyring |
| Attached files, generated images, workspace files | Ordinary files in the app's own data folder. The app does not encrypt them itself |
| Simple preferences | The platform's preferences storage |
| Logs | Text files on the device |

A guest and each signed-in account have separate databases, so switching
accounts does not mix chats. If SQLCipher is not available, the app refuses to
open the database instead of using it without encryption. See
[`database_encryption.dart`](../lib/core/database/database_encryption.dart).

Because attached files are not encrypted by the app, protect the device with a
screen lock and disk encryption.

The database has a version number. When it grows, the app runs the steps in
`lib/core/database/migrations/` once at the
next start.

## How a message travels

This is a normal chat with a provider key:

1. **The screen hands over the text.**
   [`ChatSender`](../lib/features/chat/presentation/controllers/chat_sender.dart)
   gets the text and files and picks the route.
2. **The route is chosen.** Most chats go to the agent runtime. If the model can
   use tools, it gets them. If not, the same runtime runs a plain chat. Image
   models use an older streaming path, and chats with your own Hermes or
   OpenClaw agent go through the connector. The rule is in
   [`runtime_route_selection.dart`](../lib/services/agent/runtime/facade/runtime_route_selection.dart).
3. **The message is saved first.** The user's message and an empty answer are
   written to the database before the model is called. If the app closes now, the
   message is still there.
4. **The request goes out.** The code in `lib/services/api/`
   sends it directly to the provider, or to your own server.
5. **The answer streams back.** Text is collected, shown and saved in steps
   while it arrives. The screen shows what is in the database and what is still
   streaming.
6. **The turn ends.** The final text, sources and cost are saved. If the user
   has sync, the changed records wait in the sync queue.

The provider sees the content of the request, because it has to answer it. In
builds that offer free requests, those go through a server function
(`free-tier-proxy`) instead of directly to the provider.

## How the agent uses tools

When a model asks for a tool, the app and not the model decides what happens:

1. The request for the tool is saved.
2. The app checks that the tool exists and that the arguments make sense.
3. The app checks the permission. The user's settings decide whether the action
   is allowed, refused or needs a question first. The kinds of permission are in
   [`agent_permission.dart`](../lib/features/agent/domain/agent_permission.dart).
4. The tool runs, its result is saved, and the model gets the result.

This repeats until the model gives a final answer, the user stops it or a limit
is reached. The details are in [tool execution](tool_execution.md).

Web pages and code run in a separate web view. On Linux they use a separate
Chromium process, which this source does not include as a finished file. See
[known issues](../KNOWN_ISSUES.md#only-in-builds-from-this-source).

## Sync

Sync is optional and needs an account. The app always writes to its own database
first, and works without a connection.

- **Sending.** Every local change goes into a queue in the database. When there
  is a connection, the app encrypts the changed records and sends them.
  Usage-cost records are sent without this encryption.
- **Receiving.** The app asks for records that changed since its last position,
  decrypts them and applies them. A small signal from the server tells it that
  something is new. A regular check does the same without the signal.
- **Two devices change the same thing.** Each record has a revision number. The
  server refuses a change based on an old revision. The app then compares both
  sides, and keeps a second copy where it can, so that an edit is not lost.
- **Deleting.** A deleted record stays as a marker, so other devices learn about
  it.
- **Files.** File content is encrypted and stored in S3-compatible storage. Only
  the description of the file is in the database.

Accounts with 12 words use a made-up email address with no mailbox. They work
only if email confirmation is off on the sign-in server. Without confirmation,
anyone can register an address that is not theirs, so a server that does not
offer 12-word accounts should keep it on.

The server is a Postgres database with row rules that let an account reach only
its own records, plus a few server functions. Start with
[`sync_service.dart`](../lib/services/sync/sync_service.dart) and
`supabase/migrations/`. The details are in the
[sync protocol](sync_protocol.md) and
[several devices](multi_device_coordination.md).

## Encryption in short

| What | How |
| --- | --- |
| Local database | SQLCipher with a random key from secure storage |
| Synced content, except usage-cost records | AES-256-GCM on the device. The key is made with Argon2id from the user's passphrase, or from a password derived from the 12 words. Older accounts may still use PBKDF2 |
| Backups | AES-256-GCM with a new key for each backup. That key is protected by the backup passphrase, see [backup encryption](backup_encryption.md). A backup without encryption is also possible |
| Chats through the connector | End to end between the app and the connector, see the [protocol](../protocol/README.md) |

What encryption does not hide:

- The sync server can read usage-cost records: the model, cost, token counts,
  time, the identifiers of the chat, message and request, and a short hash made
  from the API key. See
  [known issues](../KNOWN_ISSUES.md#usage-cost-records-are-synced-without-encryption).
- The sync server sees the account, the number and size of records, their
  identifiers and when they change.
- The relay sees who talks to which connector, when, and roughly how much. The
  [threat model](../protocol/threat-model.md) has the full list.
- The model provider sees what you send to the model.
- Someone who controls your unlocked device can read what the app can read.

How far you have to trust the sync server depends on the kind of account:

- **With an email or Google account**, you choose a separate sync passphrase. The
  app does not send it to the server. If it is lost, nobody can decrypt the
  synced content for you. Do not use your sign-in password as the passphrase,
  because the server receives that password when you sign in.
- **With a 12-word account**, the protection is weaker. The words stay on the
  device, but the app makes one password from them and uses it twice: to sign
  in, and to make the encryption key, together with a salt stored on the server.
  Someone who controls the sign-in server and records that password during
  sign-up or sign-in could work out the key and read the synced chats. An
  outsider cannot do this, and a stolen database alone does not contain the
  readable password. See
  [known issues](../KNOWN_ISSUES.md#with-a-12-word-account-the-sign-in-server-could-work-out-the-key).

## Chats with an agent on your computer

Hermes and OpenClaw are separate agent programs that you run yourself. The
connector runs beside them. It keeps a SQLite database and a media cache on that
computer. Only some of these records are encrypted, so protect that computer
like the device with the app.

1. You pair the app with the connector once, with a code. Both sides then know
   each other's keys.
2. The app encrypts a message for the connector and sends it through the relay.
   The relay stores it for a limited time if the other side is offline, but has
   no key to open it.
3. The connector decrypts the message, gives it to the agent and sends the
   answer back the same way. A very long answer from a stock Hermes agent is
   split into several messages. The limits are in the
   [connector's operations guide](../connector/docs/operations.md#long-hermes-answers).

The relay is a Cloudflare Worker that keeps its state in Durable Objects. It can
also ask Google's or Apple's push service to wake the app. A connector can run
its own small mailbox instead of the relay, which is what the local setup in
[`dev/`](../dev/README.md) does.

## Where to start reading

| You want to change | Start here |
| --- | --- |
| The chat screen | `lib/features/chat/presentation/` |
| What happens on send | `lib/features/chat/presentation/controllers/chat_sender.dart` |
| A model provider | `lib/services/api/` |
| The agent and its tools | `lib/services/agent/runtime/` |
| The database | `lib/core/database/` |
| Sync on the device | `lib/services/sync/` |
| Sync on the server | `supabase/migrations/`, `supabase/functions/` |
| Backups | `lib/services/backup/` |
| The connector | `connector/src/` |
| The relay | `relay/src/index.ts` |
| Texts and translations | `lib/l10n/app_en.arb` |

Tests for the app are in `test/`, mostly in folders with the same names as in
`lib/`. The code rules are in [engineering standards](engineering-standards.md).
