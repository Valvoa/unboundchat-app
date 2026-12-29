# boot_pairing_v1 — required admission and rejection supplement

This security supplement replaces the admission, candidate upload and candidate
retention rules in `boot_pairing_v1.md`. Shared transcript vectors remain
byte-identical; the setup lifetime ceiling is now thirty minutes. Setup,
BootTranscript, proofs, sealed payloads and owner-signed genesis bytes do not
change. Manual SAS is unchanged.

Provider-backed setups use the longer window for cloud creation and install.
Manual clipboard delivery still issues ten-minute setups to match its separate
capability limit; manual QR/SAS windows also remain unchanged.

## Relay allocation grants

Before reserving, the app obtains a relay-issued allocation grant with its
signed setup. Grants bind the authenticated account, exact binding, setup hash
and original expiry. BYOC bindings use `gw-byoc-<operation_id>`; this route cannot
allocate arbitrary manual gateway IDs outside that namespace.

The existing per-account abuse object owns and serializes the grant ledger.
At most eight allocations (unused grants plus consumed grants) may exist for
one account. The setup lifetime is at most 1800000 ms from phone issuance,
including provider creation and installation; grants accept no expiry more than
that far in the future. Shorter setups (including legacy ten-minute setups) keep
their original signed expiry, which mint/reserve retries never refresh. An unused
grant expires with the setup. A consumed allocation continues to count after
cancellation or expiry because its mode pins remain permanent. Otherwise,
repeated unused setups could mint unlimited permanent
pins. The charge is durable before either permanent pin is written. A grant
allocates only one exact setup; exact retries recover interrupted pins without
another allocation. No cloud operation or VM attestation is implied.

The reply also carries a separate random 32-byte `candidate_token`. Only this
upload token goes into cloud-init, alongside the original boot input; neither
the allocation grant nor account credential goes to the VM. The mailbox stores
only its SHA-256 hash in route state. Announcements require this token before
candidate verification or allocation. It is not the boot secret or a membership
proof. Candidate polling responses never include it. The connector protects it
with its boot state and clears it on success, cancellation and expiry.

## Changed hosted operations

The existing HTTPS POST URL, canonical request wrapper, thirty-minute maximum
setup lifetime, response limits and authentication requirements still apply.
All byte strings below use lowercase hex.

| operation | exact body fields | authority / reply |
| --- | --- | --- |
| grant | setup, setup_signature | Authenticated account and phone `boot-setup` signature; `type=boot_grant`, grant, candidate_token. No mode pin is written. Exact mint retries return the same credentials. |
| reserve | setup, setup_signature, grant | Same authenticated account, unexpired relay grant for this exact signed setup, and phone `boot-setup` signature; `type=reserved`. Boot secret fields are rejected. |
| announce | connector, envelope, candidate_token | Upload token plus candidate's signed sealed announcement to pinned phone; `type=announced`. Only connector and envelope are stored. Exact duplicate is free of new allocation. |
| reject | candidate_hash, signature | Phone signs `D(boot-reject) || C({candidate_hash})`, where hash is SHA-256 of the exact canonical `{connector,envelope}` candidate. `type=rejected`. Deletes only that packet and frees its slot. Exact retries are safe. |

## Candidate rejection and replacement

There are at most eight live immutable candidate announcements per route.
Before selection, phone-signed rejection deletes one exact candidate and records
its hash until setup expiry. Replayed rejected packets cannot reclaim slots;
another packet can use the freed slot. There are at most 64 rejection hashes.
A rejection cannot delete a concurrently replaced packet or a selected
candidate. Only holders of the private upload token can submit replacements.

Expected decrypt, format, signature and boot-proof errors become the fixed
`candidate_rejected` outcome on the phone. It logs this content-free code,
posts the signed rejection, and continues with the next candidate. Protected
key-store, persistence and transport failures remain terminal or unknown.

The relay still sees only public metadata and ciphertext, never the boot
secret, HMAC proofs, sealed payloads or private device/owner keys. Secret clearing
and genesis installation remain atomic. None of these operations grants
membership without the original owner-signed genesis checks.
