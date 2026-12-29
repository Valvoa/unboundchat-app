// SPDX-License-Identifier: MIT
/// Expose account-free hosted setup only after relay admission is enabled.
/// Builds opt in with `--dart-define=UNBOUND_GUEST_ADMISSION=true`.
const bool kGuestAdmissionEnabled = bool.fromEnvironment(
  'UNBOUND_GUEST_ADMISSION',
  defaultValue: false,
);
