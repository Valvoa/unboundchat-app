// SPDX-License-Identifier: MIT
import 'dart:async';

/// Keeps fixture teardown behind actual work, even after a runner timeout.
class JoinedTestBody {
  Future<void>? _settled;

  /// Returns the original future so the runner retains every failure verdict.
  Future<void> run(FutureOr<void> Function() body) {
    final work = Future<void>.sync(body);
    // This observer records settlement only. The original future reports the
    // error to the runner; cleanup must still join it before removing files.
    _settled = work.then<void>(
      (_) {},
      onError: (Object error, StackTrace stack) {},
    );
    return work;
  }

  /// Waits for the original body rather than a timed-out observer of it.
  Future<void> join() async => await _settled;
}
