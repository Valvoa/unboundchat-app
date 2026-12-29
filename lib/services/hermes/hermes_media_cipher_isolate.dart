// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:isolate';

import 'package:flutter/foundation.dart';

/// Runs one bounded Hermes media cipher job and returns its result.
typedef HermesMediaCipherRunner =
    Future<R> Function<R>(FutureOr<R> Function() job);

Future<R> _runCipherInIsolate<R>(FutureOr<R> Function() job) =>
    Isolate.run(job);

/// Test seam used to observe or inline the media cipher job.
@visibleForTesting
HermesMediaCipherRunner hermesMediaCipherRunnerForTesting = _runCipherInIsolate;

/// Restores [hermesMediaCipherRunnerForTesting] to the production runner.
@visibleForTesting
void resetHermesMediaCipherRunnerForTesting() {
  hermesMediaCipherRunnerForTesting = _runCipherInIsolate;
}

/// Runs one media decrypt off the calling isolate.
///
/// The job is bounded by the media size limit, so the worker always exits on
/// its own; there is nothing to cancel and nothing to keep alive between
/// calls. Key material crosses only as bytes inside [job]'s captured request.
Future<R> runHermesMediaCipher<R>(FutureOr<R> Function() job) =>
    hermesMediaCipherRunnerForTesting<R>(job);
