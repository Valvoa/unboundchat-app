// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:isolate';

import 'package:flutter/foundation.dart';

/// Runs a database computation and returns its result.
typedef DatabaseWorkRunner =
    Future<R> Function<R>(FutureOr<R> Function() computation);

Future<R> _runDatabaseWorkInIsolate<R>(FutureOr<R> Function() computation) =>
    Isolate.run(computation);

/// Test seam used to observe or inline database work.
@visibleForTesting
DatabaseWorkRunner databaseWorkRunnerForTesting = _runDatabaseWorkInIsolate;

/// Restores [databaseWorkRunnerForTesting] to the production isolate runner.
@visibleForTesting
void resetDatabaseWorkRunnerForTesting() {
  databaseWorkRunnerForTesting = _runDatabaseWorkInIsolate;
}

/// Runs native database work off the root isolate.
Future<R> runDatabaseWork<R>(FutureOr<R> Function() computation) =>
    databaseWorkRunnerForTesting<R>(computation);
