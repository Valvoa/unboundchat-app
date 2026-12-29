# device_profiles_v1 — display-only device metadata

This additive capability uses the existing encrypted App request port and scope
fence. The owner-signed committed device list remains the sole membership and
trust authority. Metadata never affects enrollment, authorization or revocation.

The app includes `device_profiles_v1` in `protocol.accept`. The connector records
`device_profiles_capable` for the authenticated sender and advertises the
capability in `protocol_result.capabilities`. Both operations below require that
sender's opt-in. With an older connector, the app sends neither operation and
shows local identity plus short-code fallbacks for other devices.

| Request | Exact body | Result | Exact body |
| --- | --- | --- | --- |
| `device_profile_set` | `{name:string,platform:"android"\|"ios"\|"macos"\|"windows"\|"linux"}` | `device_profile_set_result` | `{}` |
| `device_profiles` | `{}` | `device_profiles_result` | `{devices:[{id:hex16,name?:string,platform?:string,added_at?:uint,last_seen_at?:uint}]}` |

A set labels only the authenticated sender. An `id` or any other extra field is
rejected. Names have C0/C1 controls removed and surrounding whitespace trimmed;
the resulting name must contain 1–64 Unicode code points. The app truncates to
64 code points; the connector rejects longer names and unknown platforms.
The app publishes once after negotiation for each connection, then only when
the name or platform changes. An uncertain set is not retried unchanged within
that connection. Results carry `scope:null` and `preview:null`.

Profiles are returned only for current signed-list device IDs, in that list's
order. Optional times are epoch milliseconds. The connector updates activity on
accepted authenticated envelopes (including requests and delivery ACKs), with
at most one activity update per device per 60 seconds. Enrollment is recorded
when a signed enrollment/membership commit becomes durable. Existing devices
have no enrollment date unless it was durably known; migration never invents
one. Removing a member deletes its profile and timestamps atomically with list
installation.

The connector uses its encrypted, quota-bounded state store. The app retains
decoded profiles only in memory; its existing protocol queue retains encrypted
wire/replay evidence, with profile-result bodies decoded on demand. Names never
enter logs, Sentry, Supabase or relay plaintext fields. Relay traffic remains
ciphertext under the existing envelope contract.
