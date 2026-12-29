# Threat model — E2E v1

Read with [spec.md](spec.md). This is a review draft, not a security certificate.
"Private" means content stays at the user's endpoints, not that endpoints learn
nothing about each other or that a server owner cannot read their own server.

## Assets and trusted parts

Protect chat text, conversation titles, imported sessions, commands, approvals,
previews, filenames, media bytes, hashes, keys and the right to add devices or
cause agent actions. Protect durable order, route/profile isolation and honest
status: an unknown result must never become a claimed success or failure.

Trusted plaintext parts: device app, its OS/key store, the user's connector,
Hermes/OpenClaw, and any model/tool service the user chooses to call. Sending
context to an LLM is a separate disclosure; E2E to connector does not hide it
from that model provider. Connector disk/logs/backups need endpoint at-rest
protection. E2E does not automatically encrypt those or arbitrary upstream logs.

Untrusted for content: hosted mailbox, its database/backups/operators, network,
hosted auth, push services and other tenants. TLS certificate authorities remain
transport trust, but pinned endpoint keys prevent their content impersonation.
The initial console/QR path and honest SAS comparison are bootstrap trust.

## Adversaries and results

| Adversary | What the protocol protects | What remains exposed / possible |
| --- | --- | --- |
| Passive network observer | Content and crypto keys inside TLS + E2E | IP addresses, connection timing, approximate traffic size; traffic analysis |
| Active network attacker / bad TLS intermediary | Cannot open or modify accepted envelopes or substitute pinned identity | Block, delay, reorder, replay; TLS endpoint discovery spoofing can deny access |
| Curious mailbox operator or copied mailbox database | No plaintext content or file keys; no server key able to decrypt | All public metadata below and stored ciphertext; indefinite malicious retention |
| Malicious/compromised mailbox | Cannot enroll devices, change signed recipient set, forge content/ACK, lower a surviving pin, or switch to plaintext | Suppress/fork delivery views, send false errors/gaps, spam wake hints, deny service; hide a revoke from offline members |
| Stolen phone, before first unlock after reboot | OS wrapping should keep keys unavailable | Hardware/OS exploits and weak passcode attacks; generic push hints |
| Stolen phone, unlocked once / OS compromised | After revocation and fresh epoch it gets no future wraps | Background-accessible keys, cached plaintext, current/retired ciphertext and approval rights until revocation; no biometric-per-decrypt promise |
| Compromised connector host | Other independent bindings only if host isolation still holds | All connector plaintext, stored history, live agent authority, encryption/signing keys; attacker can act as connector. E2E cannot defend its endpoint |
| Other family member on same server, no OS privilege | Separate binding/root/profile keys and route authorization block guessed session IDs and cross-profile access | Shared host traffic/resource leakage; weak file permissions or an exposed localhost API can break this boundary |
| Other family member with root/container escape | No host-level isolation claim | Can read connector/Hermes keys, DBs and model credentials for other members; use separate OS users/containers or servers |
| Compromised non-admin device | Cannot change membership by itself; sender signature prevents forging another sender | All binding content, valid actions under its own device authority, exfiltration and malicious authorized requests |
| Compromised workflow-flagged phone | Owner signature still required for membership | Content and action rights, plus QR/plan requests; cannot enroll an attacker alone |
| Compromised owner root | No protection against authorized membership abuse until trust is reset | Add attackers, revoke peers, fork signed chains; connector CAS cannot repair malicious owner authority |
| Malicious newly added device | No automatic historic key access; fresh epoch content only | All future binding content; history deliberately shared with it; membership still requires owner authority |
| Backup attacker | Mailbox backup contains no content key | Endpoint backup may contain content/root material if owner included it; total endpoint rollback cannot be detected without surviving checkpoint |

## Mailbox metadata leakage

"Authenticated" below means endpoints reject changes; it does not force the
mailbox to honor availability or retention. IDs are opaque, not anonymous.

| Visible item | Why it is present | Inference | Integrity / honest maximum retention |
| --- | --- | --- | --- |
| Binding ID and owner public root | Routing / membership | Link all devices of one profile; long-lived pseudonym | Signed chain + QR pin; binding lifetime + deletion ≤24 h |
| Endpoint IDs, key IDs, public keys, admin bit and list epochs | Fanout / admission | Device count, add/revoke times, admin relationships | Owner signatures; binding lifetime |
| Recipient set and sender | Delivery | Which endpoint sent, which devices can read, direction | Header + signature; 28 days per envelope |
| HPKE encapsulation, wrapped keys and signatures | Decryption/authentication | Message count and crypto suite; keys themselves remain secret | GCM/signatures; 28 days |
| Sequence, envelope ID, timestamp | Reliability | Traffic volume, offline intervals, repeated transport attempts | Signed; 28 days |
| Bucket / fixed chunk count, blob ID and chunk index | Storage | Coarse message length; file size rounded to 64 KiB and empty-file presence | Signed header / encrypted manifest; 28 days or orphan 24 h |
| notify_class | Content-free push decision | Answer vs approval/urgent event, user attention pattern | Signed; 28 days |
| Stored/fetch/erase timing, ACK envelope traffic | Queues and cleanup | User activity, reachability, rough receipt time; inner ACK fields remain encrypted | Transport only; endpoint state never trusts transport ACK; logs ≤7 days |
| IP, TLS origin, user agent if sent | Network admission | Location/network/fingerprint correlation | TLS; minimize optional headers; logs ≤7 days |
| Cloud account/entitlement and push token | Hosted auth/push | Link device/binding to account; push provider knows app/device activity | Auth checks; active enrollment, delete ≤24 h |
| Pair route ID and exchange size/time | One-use bootstrap routing | Pairing happened; no QR secret | Proof/SAS at endpoints; expiry +10 minutes |
| Conversation titles/IDs, profile names, filenames, previews, exact plaintext size/hash, import source/session IDs | **Not visible as fields** | Timing may still correlate conversations; bucketing is not anonymity | Encrypted; mailbox only retains padded ciphertext |

Retention is policy for honest hosts. An attacker can keep encrypted copies
forever. Hosted backups may extend recoverability by at most seven more days;
this is not cryptographic erasure. Push providers set their own delivery limits;
we cap hints at 24 hours and put no content in them.

## Security properties and limits

- **Confidentiality:** depends on uncompromised recipient private keys. Fresh
  content keys and per-recipient HPKE stop mailbox access, not endpoint access.
- **Authenticity:** endpoint signatures cover full header, wraps and ciphertext;
  a recipient holding CK cannot forge another sender. Owner-signed list,
  QR/SAS and peer key proposals control membership. Supabase is not that root.
- **Replay/order:** authenticated sequence plus persisted pins and action
  receipts stop mailbox replays from causing side effects. Reordered messages
  wait for the prefix. Refusing unsafe replay can reduce availability.
- **Rollback:** surviving honest pins reject old mailbox/device-list state.
  Reinstall/restore must re-enroll; a complete witnessed action chain is required before dispatch resumes. A total
  rollback including all external witnesses has no automatic proof.
- **Forward secrecy:** no per-message forward secrecy against later theft of a
  retained recipient X25519 private key. Captured wraps can be opened with it.
  Destroyed retired keys give conditional separation between epochs, only if
  copies/backups and saved file/content keys are actually gone.
- **Post-compromise recovery:** fresh independently generated keys and removal
  of attacker devices protect future epochs after endpoints are cleaned. No
  automatic healing while attacker remains in the OS/connector or knows the
  owner signing key. Root compromise needs a new trusted binding.
- **Side effects:** durable dedup prevents duplicate app delivery from dispatching
  twice. An uncooperative external tool cannot give exactly-once execution;
  a crash between execution and receipt stays unknown and is not auto-retried.

## Open risks and required follow-up tests

1. Independent crypto/protocol review before product use; fuzz canonical parser,
   lengths, low-order X25519 inputs, Unicode and key-import behavior on both stacks.
2. Atomic action/list/sequence storage, lost-response and power-loss tests at
   every commit/send boundary. Reference primitives do not prove these.
3. Native Android post-reboot/first-unlock and iOS NSE signed-device tests,
   concurrent background/foreground key-state updates and generic fallback.
4. Endpoint backup/root recovery design. Owner key storage must fit both recovery
   and host-compromise claims; avoid storing it next to always-online connector keys.
5. Every survivor must supply fresh keys for membership change. Offline devices
   can delay revoke unless explicitly removed too; user flow must explain this.
6. Console resume-admin grants are broader than one imported session. V1
   refuses exact continuation and admits only read-only import plus explicit seed.
7. Resource exhaustion remains possible; §18 pins shared quotas, dedup, one
   work lease and backoff. Notifications never authorize arbitrary fetch URLs
   or actions. Real cross-process enforcement still needs native tests.
8. Shared-host family isolation requires real OS credentials/file permissions,
   not just random profile IDs. Stock Hermes can still log content on that host.
9. Long-lived action receipts need bounded storage accounting without eviction of
   replay protection; quotas must fail admission rather than silently forget IDs.
10. No protection against future quantum attacks or a malicious app distribution
    update; no deniability or endpoint screenshot prevention is claimed.

## Adversarial review revision

Approval answers now bind the exact displayed promptVersion. Changed action,
options or owner invalidates held answers even if all Hermes IDs remain equal.
This does not prove a compromised connector showed honest text or that upstream
Hermes preserves ownership; unknown upstream ownership makes approval read-only.

Recovery hints are public signed control messages outside ordered streams. They
can ask for owner-approved rotation but cannot advance a prefix or execute.
Spoofed/repeated hints and blob proof retries stay under shared work quotas.
Background actors cache only, with no stream/event progress. Blob proofs bind
method/path/digest and one active WSS session; list changes close that session.
The reference tests contracts, not live transport or crash-safe persistence.
