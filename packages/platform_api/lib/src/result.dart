// SPDX-License-Identifier: MIT
/// An outcome that never exposes a vendor exception or treats timeout as failure.
enum PlatformStatus {
  /// The operation completed.
  ok,

  /// This distribution does not offer the operation; hide its UI.
  unsupported,

  /// The operation exists but is not currently ready.
  unavailable,

  /// The user declined the operation.
  cancelled,

  /// Completion is unknown. Do not infer failure or retry side effects blindly.
  timedOut,

  /// The platform reported a confirmed error.
  failed,
}

/// A vendor-free operation result. Failure details stay inside the adapter.
final class PlatformResult<T> {
  /// Returns data from a completed operation.
  const PlatformResult.ok(this.value) : status = PlatformStatus.ok;

  /// Returns a non-success outcome without data.
  const PlatformResult.withStatus(this.status)
    : assert(status != PlatformStatus.ok),
      value = null;

  /// The operation's outcome, including unknown completion after timeout.
  final PlatformStatus status;

  /// Data from a successful operation; never a vendor object.
  final T? value;
}
