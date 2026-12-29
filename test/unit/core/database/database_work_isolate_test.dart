// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database_work_isolate.dart';

int _busyLoop(int durationMilliseconds) {
  final stopwatch = Stopwatch()..start();
  var iterations = 0;
  while (stopwatch.elapsedMilliseconds < durationMilliseconds) {
    iterations++;
  }
  return iterations;
}

void main() {
  setUp(resetDatabaseWorkRunnerForTesting);
  tearDown(resetDatabaseWorkRunnerForTesting);

  test(
    'database work leaves the calling isolate event loop responsive',
    () async {
      const spinMilliseconds = 300;
      var isolatedTicks = 0;
      final isolatedTimer = Timer.periodic(
        const Duration(milliseconds: 5),
        (_) => isolatedTicks++,
      );

      final iterations = await runDatabaseWork(
        () => _busyLoop(spinMilliseconds),
      );
      isolatedTimer.cancel();

      expect(iterations, isPositive);
      expect(isolatedTicks, greaterThanOrEqualTo(10));

      // The inline control is the negative half of this property: the same CPU
      // spin starves a Timer on the calling isolate until after the work ends.
      var inlineTicks = 0;
      final inlineTimer = Timer.periodic(
        const Duration(milliseconds: 5),
        (_) => inlineTicks++,
      );
      expect(_busyLoop(spinMilliseconds), isPositive);
      inlineTimer.cancel();

      expect(inlineTicks, 0);
    },
  );
}
