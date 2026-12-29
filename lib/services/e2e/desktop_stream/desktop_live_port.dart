// SPDX-License-Identifier: MIT
import '../../../features/desktop_takeover/domain/desktop_viewer.dart';
import 'desktop_protocol.dart';

/// Volatile recovery alias on the original authenticated phone connection.
/// It grants only reconnect and Hand back, never input or a reused setup.
final class DesktopRecovery {
  const DesktopRecovery(this.streamId, {required this.humanMayHold});
  final String streamId;
  final bool humanMayHold;
}

/// Integration seam for the separate, volatile desktop live lane.
///
/// Implementations negotiate desktop_stream_v1 explicitly. Control requests
/// perform exact T3 review and fresh biometric-only proof (no PIN fallback) for this target, generation,
/// current stream, membership and expiry. Only a confirmed stock human lease
/// produces a control setup. No ticket, viewer ID or bytes enter durable chat.
abstract interface class DesktopLivePort {
  /// Current phone/membership checked, in-memory alias for this exact target.
  /// Keep it across route close; discard on loss of the original connection.
  DesktopRecovery? recovery(DesktopHelpTarget target);

  /// Atomically persists a per-binding floor BEFORE signing any request.
  /// Failed requests spend their generation too. Never derive this from setup.
  Future<int> reserveGeneration(String binding);

  /// Returns verified CURRENT owner-signed membership, never network claims.
  /// Throw when the original authenticated identity/connection is no longer current.
  DesktopContext context(int sessionEpoch);

  Future<List<int>> request({
    required DesktopHelpTarget target,
    required int generation,
    required bool control,
    required String? previousStream,
  });

  /// True only after the exact pending ack is admitted by the connector.
  Future<bool> acknowledge(String streamId, Map<String, dynamic> ack);

  /// Pull-based, serialized live I/O. Each direction including tunnel queues
  /// stays <=1 MiB. A write retains at most one exact pending frame until drain.
  /// Chat and approval admission never wait on this writer.
  Future<List<int>> read(String streamId);
  Future<void> write(String streamId, List<int> frame);

  /// Synchronously stopLive() on this writer and erase its volatile queue.
  /// Wake pending reads/writes; abnormal stock close (1011), never lease release.
  /// A replacement setup MUST receive a fresh writer.
  void retire(String streamId);

  /// Synchronously fences a pending request, including one whose reply is lost.
  /// Late setup/stock work must retire abnormally without enabling input.
  void retirePending(int generation);

  /// Works on the exact retained authenticated phone/control connection even
  /// after expiry. True means stock confirmed holder=agent, not merely sent.
  Future<bool> release(String recoveryHandle);
}

/// Take over must retain the acknowledged stock Watch until its exact T3
/// review is checked. Its local writer is fenced immediately; cancellation
/// retires stock abnormally. This never grants control by itself.
abstract interface class DesktopTransitionRetirement {
  void retireForTransition(String streamId);
  void cancelTransition();
}

/// Native biometric UI briefly owns focus without backgrounding the app.
abstract interface class DesktopBiometricLifecycle {
  bool get biometricPromptActive;
}
