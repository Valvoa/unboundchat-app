# What is not open

## What we publish

The public repository is a source copy of the Project's own code: the app,
Unbound Connector, Mailbox relay, push gateway, and the protocol and
UI-block specification. All of it is published under the MIT licence in
LICENSE. Private operations, such as deployment settings, signing material
and internal workflows, are not part of that copy.

Third-party components keep their own licences and notices, listed in
THIRD_PARTY_NOTICES.md and docs/oss/asset-licenses.md.

The code being open does not mean that every service we operate is free
to use, or that every production secret is public.

## What stays private

The code is open. That includes billing and entitlement checks, the owner
console, and the limits that protect our servers. The keys, the data and the
production settings that this code runs with are not open:

- Production data: accounts, payment records, stored messages, logs and
  statistics.

- Production settings: deployment files, account and project numbers, and
  the values we choose for our own servers.

- Production push credentials: secret credentials used to send
  notifications through our production push accounts. Publishing them
  could let others misuse those accounts.

- Private attestation keys and related credentials: the secrets used to
  establish which builds our production services accept. Publishing
  them could let another build pretend to be an official one.

- Signing keys and store accounts for official builds.

- Internal operations: our build machines, release and signing settings, task
  lists and working notes. The build scripts themselves are in this copy, but
  they expect files that are not.

Public verification keys are different from private signing keys.
We will publish verification material where the public implementation
needs it.

Keeping a secret private is not the same as keeping the code private.

## What self-hosters get

The source of the connector and the mailbox relay is here, with their
dependencies and a place for your own configuration and credentials.
There is no complete setup guide yet, and we have not tried a full
installation from this copy. docs/building.md says what exists and what
is missing, including the witness service that secure actions need.

You do not need our production keys, data or settings to run those
services for yourself.

You supply your own hosting, keys and any third-party accounts you use.
Our paid subscriptions do not automatically apply to your own service.

Our aim is that private systems are not hidden build requirements for
the public release. We will not withhold code or installation information that the
applicable open-source licence requires us to provide.

## Official services and forks

Our hosted Mailbox relay and push gateway are meant for official builds
only. They may check that a build is accepted as official; this check is
called attestation.

A fork can run its own services. It cannot use our production service
access or identity just because its code came from this repository.

The UnboundChat name and logo are reserved. Distributed forks must
rebrand as explained in TRADEMARKS.md. These brand rules are not
conditions of the MIT licence and do not limit what it lets you do with
the code.
