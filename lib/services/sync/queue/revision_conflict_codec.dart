// SPDX-License-Identifier: MIT
/// Persisted attempt and local base revision for a revision-conflict retry.
class RevisionConflictRetryState {
  const RevisionConflictRetryState({
    required this.attempt,
    required this.localBaseAtConflict,
  });

  final int attempt;
  final int localBaseAtConflict;
}

/// Encodes and parses persisted revision-conflict retry evidence.
abstract final class RevisionConflictCodec {
  static const String prefix = 'SYNC_REVISION_CONFLICT_RETRY';
  static final RegExp _pattern = RegExp(
    r'^SYNC_REVISION_CONFLICT_RETRY attempt=(\d+) local_base=(-?\d+)$',
  );

  static String encode({
    required int attempt,
    required int localBaseAtConflict,
  }) {
    return '$prefix attempt=$attempt '
        'local_base=$localBaseAtConflict';
  }

  static RevisionConflictRetryState? parse(String? error) {
    if (error == null) return null;
    final match = _pattern.firstMatch(error);
    if (match == null) return null;
    final attempt = int.tryParse(match.group(1)!);
    final localBaseAtConflict = int.tryParse(match.group(2)!);
    if (attempt == null || localBaseAtConflict == null) return null;
    return RevisionConflictRetryState(
      attempt: attempt,
      localBaseAtConflict: localBaseAtConflict,
    );
  }
}
