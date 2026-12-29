# Local flutter_secure_storage_linux adapter

Source: flutter_secure_storage_linux 3.0.1, BSD-3-Clause; retain LICENSE here.
`linux/CMakeLists.txt` replaces the upstream plugin's compilation source and
refuses any installed upstream version other than 3.0.1. The upstream headers,
JSON library, libsecret linkage, channel, keys and stored representation remain
in use. This is a native source adapter, not a Dart dependency override.

Local patches:

- Run libsecret operations on a serial FIFO worker; send Flutter replies on
  the platform thread. OS prompts must not block the application main context.
- Return fixed `KeyringLocked`, `KeyringUnavailable` and `StorageError` channel
  codes. Do not expose backend error text or pointers owned by a released GError.
- Report failed writes and malformed records; propagate delete failures rather
  than treating them as success. Never fall back to plaintext storage.
- A fresh, available Secret Service with no default collection is empty, not
  locked. Read-only probes do not create a collection; libsecret creates one
  on the first secure write. An actual lookup error remains unavailable, and
  an unsuccessful unlock remains locked.

Offline contracts:

- `python3 tool/linux/native_tests/test_secure_storage_async.py` compiles the
  real adapter and runs an isolated backend shim, including a synchronous
  negative control. Requires installed GTK/libsecret development inputs.
- `python3 tool/linux_packaging/test_keyring_backend.py` compiles the shipped
  Secret.hpp against a deterministic Secret Service shim, testing fresh,
  missing, lookup-error, locked, unlocked and normal states. It opens no DBus
  connection and never accesses the user's keyring.

`tool/check_vendored_packages.dart` enumerates Dart packages under
`third_party/`; it does not enumerate this native adapter and has no patch
manifest/hash format. The native contracts above validate this adapter.
