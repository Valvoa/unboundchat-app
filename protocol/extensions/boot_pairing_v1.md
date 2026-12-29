# boot_pairing_v1 — provider-trusted first-device enrollment

Status: additive extension to frozen e2e_v1 revision 2. Manual QR/SAS pairing,
trusted_add_v1, HPKE base mode and owner-only membership authority are unchanged.

## Trust and scope

Only an app-created Hetzner or DigitalOcean server may use this extension, and
only for a fresh binding's genesis device list. No console or SAS confirmation
is implied. The cloud provider's authenticated create API carries a random
32-byte, single-use boot secret in cloud-init. The mailbox never receives it.

**Anyone who reads the setup data before pairing can copy this secret and race
the real VM. The first accepted claimant can win.** A server ID or signature is
not VM attestation. The owner accepts this risk. Local cleanup cannot erase the
provider's retained user-data, backups, snapshots or metadata.

## Encoding and transcript

UCJ-1, lowercase hex, endpoint descriptors, Ed25519, SHA-256 and HMAC-SHA256 use
revision 2's definitions and limits. All objects have exactly the listed fields.
`D(label)` is the existing `UnboundChat/e2e_v1/` domain with trailing NUL.

`Setup` has `extension` = `boot_pairing_v1`, `mode` = `e2e_v1`, `url`,
`operation_id` (16 random bytes), `binding`, `pair_id` (16 random bytes), `issued`,
`expires`, `owner_key`, `device` (admin=true), `device_nonce` (32 random bytes),
and `provider` (`hetzner` or `digitalOcean`). URL is a canonical HTTPS/WSS
`/e2e/v1` URL without credentials, query or fragment. Cloud-init contains this
public setup and the boot secret, never owner/device private keys or API tokens.

The phone signs `D(boot-setup) || C(Setup)`. After the provider returns a server
ID, the phone signs `D(boot-server) || C({setup_hash, server_id})`. This challenges
the VM with the exact paid operation. It is not independent proof of VM identity.
`setup_hash` is `hex(SHA256(C(Setup)))`. Server ID is 1–80 ASCII alphanumerics,
underscores or hyphens. Connector verifies both signatures against the pinned
phone signing key before proving possession of the secret.

`BootTranscript` has exactly `setup`, `server_id`, `connector`,
`connector_nonce` (32 random bytes). Connector is a fresh non-admin endpoint.
All endpoint IDs, key IDs and signing/encryption keys must be distinct across
phone and connector. `H = SHA256(C(BootTranscript))`.

- connector proof = `HMAC-SHA256(secret, D(boot-connector) || H)`
- device proof = `HMAC-SHA256(secret, D(boot-device) || H)`
- each endpoint signs `D(boot-transcript) || C(BootTranscript)`

These are the existing pairing HMAC construction with separate labels. Neither
proof nor endpoint signature alone authorizes membership. All IDs, URL, expiry,
provider, owner and both endpoint identities/nonces are covered. Role-swapped,
manual-pairing and other-extension proofs fail. No HPKE PSK/auth mode is added.

## Sealed messages

Use the existing revision-2 HPKE base-mode bootstrap envelope, epoch=seq=1,
notify_class=silent, one recipient, bucket<=65536, frame<=150000 bytes.
Payload is `{kind:boot_pairing_v1, operation, body}`. `announce` carries the
transcript, connector proof and connector signature, encrypted to the pinned
phone. Before a connector key is known, opening is provisional: decrypt,
validate bounded shape, extract connector descriptor, verify envelope signature,
then verify setup equality, nonce, expiry, transcript signature and secret proof.
No unauthenticated field becomes a pin.

`commit` carries the exact transcript, both proofs, both signatures and the
owner-signed genesis list, encrypted to the selected connector. `result` carries
that transcript hash and the exact signed list, encrypted to the phone. A result
is not success until the phone verifies and durably pins its list and receipt.

## Mailbox and state rules

Account-authenticated admission reserves one bounded short-lived route, pinning
only the public setup, intended phone and owner. Candidate packets never claim
or overwrite the route. Rate, byte, packet and expiry limits apply before any
allocation. Candidates prove ownership of their signing key; only the phone can
check the boot-secret proof. There is no application, blob or list authority
before a valid owner-signed genesis install. The phone's signed selection binds
one exact transcript. Cancellation retires the route.

Phone must durably lock the selected transcript **before** releasing its signed
commit. A different connector or transcript is then rejected, including across
restart and cloned VMs. Connector atomically installs only the exact genesis
list, saves the receipt, consumes the pair, and erases the secret. Normal
membership additions cannot use this path. Phone pins the verified result
before advertising the agent or sending any model credentials.

The hard lifetime is at most 1800000 ms (30 minutes) from phone issuance,
including provider creation and VM install. Shorter signed setups, including
legacy 600000 ms (10-minute) setups, remain valid until their original expiry.
Neither reboot nor retry restarts it. Before every new proof/commit, require
`issued - now <= 60000` for peer-issued setups and `now < expires`, using the
shared pairing clock-skew rule (`clock_skew`, numeric `clockSkewMs`). Locally
issued setup checks remain strict. The existing thirty-minute provisioning maximum
and shorter signed windows do not change. Exact committed retries may return
the saved receipt after expiry, but can never enroll again. Changed retries fail. Pending startup
cleanup erases expired secrets; cancellation/account retirement erase pending
secrets and reject late results. Timeout means unknown, not failure or a second
paid create. Retain content-free transcript hashes and receipts for life.

Erase boot material from process env and local input files on every terminal
path, including invalid input, failure, cancel and expiry. Resume only from
protected state and stable IDs; never mint another binding after an uncertain
create or enrollment. Local cloud-init cleanup is best effort and must be
logged without content. A missing off-host witness still blocks agent actions.

## Security considerations: cloud-init retention

The Ubuntu 24.04 bootstrap uses ASCII user-data. Cloud-init keeps both raw and
processed user-data in `user-data.txt*`, the merged `cloud-config.txt`, and the
serialized datasource `obj.pkl` under `/var/lib/cloud/instances/<instance>/`
(`instance` is a symlink). The datasource includes `userdata_raw`, processed
MIME `userdata`, and, for the DigitalOcean datasource, `metadata_full.user_data`.
DigitalOcean images can instead use ConfigDrive. Merged configuration also
appears in `/run/cloud-init/combined-cloud-config.json` and
`instance-data-sensitive.json`; seed copies can exist under `/var/lib/cloud`.

The outer bootstrap owner reads the secret and optional candidate credential
from the private boot input and retains matchers only in memory. Before any
network installer and again when that installer exits, it overwrites matching
ASCII values in regular files throughout `/var/lib/cloud` and `/run/cloud-init`
with equal-length zeroes. This preserves pickle framing, JSON/MIME syntax,
file modes, instance IDs, symlinks and once-per-instance semaphores. It never
unpickles as root, deletes instance state, or uses `cloud-init clean`. Read-back
verification is required. A scrub error blocks installation or returns a
nonzero bootstrap result, with fixed codes and counts only in logs. Installer
failure also removes the boot input. Connector import retires that input after
protected state is saved.

This is logical redaction, not secure physical erasure. Residual copies can
remain in provider metadata, a provider's read-only ConfigDrive device, earlier
disk blocks, snapshots, backups or support bundles taken before cleanup. The
running cloud-init parent can also retain its original datasource in memory;
later provider metadata refreshes can recreate local copies. Removing that
provider state or deleting cloud-init's instance state is unsafe: it can break
reboot networking or replay user-data. Local cleanup does not claim to erase
those copies. A copied secret can race pairing only before the signed setup
expiry (at most thirty minutes) and before the one permitted commit. Commit
atomically erases the protected secret and candidate credential. Re-import and new announcements
with a spent secret are refused; only an exact saved commit receipt may be
returned again. Possession of an old input cannot create another enrollment.

## Hosted bootstrap transport

POST the canonical UCJ-1 object `{extension:boot_pairing_v1, operation, body}`
to the setup URL over HTTPS with exactly one `binding` query parameter. That
query is public routing data, never a secret. No redirects are followed. The
request is at most 160000 bytes. Ordinary revision-2 WSS transport remains
unchanged after genesis.

| operation | exact body fields | authority / reply |
| --- | --- | --- |
| reserve | setup, setup_signature | Authenticated account admission and phone `boot-setup` signature; `type=reserved`. Secret fields are rejected. |
| server | setup_hash, server_id, signature | Phone `boot-server` signature; `type=server_bound`. Exact retry only. |
| challenge | connector, signature | Candidate signs `D(boot-challenge) || C({connector,setup_hash})`; reply `type=boot_challenge`, setup, setup_signature, server (or null). Does not claim a route. |
| announce | connector, envelope | Candidate's signed sealed announcement to pinned phone; `type=announced`. Exact duplicate is free of new allocation. |
| poll | endpoint, expires, signature | Endpoint signs `D(boot-poll) || C({endpoint,expires})`; expiry is within 60000 ms. Phone receives `type=boot_state`, candidates, receipt (or null). Announced connector receives `type=boot_state`, server (or null), commit (or null). |
| select | connector, transcript_hash, envelope, signature | Phone signs `D(boot-select) || C({connector,transcript_hash,envelope})`; `type=selected`. Stores exactly one choice and sealed commit. It grants only provisional connector registration, never app access. |
| result | envelope | Selected connector's signed sealed result; only after owner-signed genesis registration; `type=completed`. |
| cancel | signature | Phone signs `D(boot-cancel) || C({pair_id})`; `type=cancelled`. Revokes provisional sessions too. |

There are at most eight immutable candidate announcements per route. The
transport response is bounded at 1500000 bytes. Request-level abuse admission
also applies to candidate challenges, which allocate no stored rows. Responses
contain public metadata and sealed packets only. A registered genesis must
match the setup's owner, exact phone and selected connector before a result
can be published. Reservation and selection recheck state after each async
signature/account check, under the original storage transaction.

Pending packets expire with the setup. Unfinished route metadata is retained
for at most another ten minutes for cleanup. Registered genesis retains its
selection until receipt recovery, including a crash before publication. A completed sealed receipt is
retained until binding erasure and can be fetched with a fresh endpoint read
signature after setup expiry. This is receipt recovery only: it cannot create
another selection, proof, commit or enrollment. An app with a durably selected
commit may verify and pin its exact signed receipt after expiry. A cancelled
or retired app owner never accepts it.
