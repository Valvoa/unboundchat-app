// SPDX-License-Identifier: MIT
import 'add_code_recovery_regression_test.dart' show expectConsentRace;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/e2e/add_code_deadline.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final boundary in ['challenge', 'proof', 'connect', 'storage']) {
    test('expiry during $boundary stops positive work', () async {
      await expectConsentRace(boundary, expire: true);
    });
  }

  var sequence = 0;
  late int wall, monotonic;
  late List<String> logs;
  late AddCodeDeadline deadline;
  setUp(() {
    wall = 1000000;
    monotonic = 0;
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
    deadline = AddCodeDeadline.create(
      'fake-clocks-${sequence++}',
      wall,
      wall + 600000,
      () => wall,
      monotonicNow: () => monotonic,
    );
  });
  tearDown(AppLogger.instance.clearSessionSink);

  test('sleep loses consent and logs a bounded drift bucket once', () {
    wall += 31000;
    monotonic += 1000;
    expect(deadline.remaining, Duration.zero);
    expect(deadline.expired, isFalse);
    expect(deadline.requireLive, throwsFormatException);
    expect(
      logs.where((line) => line.contains('state=consent_witness_lost')),
      hasLength(1),
    );
    expect(
      logs.join(),
      allOf(
        contains('outcome=drift_5_30s'),
        contains('errorCode=e2e_code_unavailable'),
      ),
    );
  });

  test('normal elapsed time preserves consent beyond five seconds', () {
    wall += 30000;
    monotonic += 30000;
    AddCodeDeadline.checkAll();
    expect(deadline.remaining, const Duration(seconds: 570));
    expect(logs.join(), isNot(contains('state=consent_witness_lost')));
  });

  test('a backward wall jump cannot extend the monotonic budget', () {
    wall += 30000;
    monotonic += 30000;
    expect(deadline.remaining, const Duration(seconds: 570));
    wall -= 120000;
    monotonic += 10000;
    expect(deadline.remaining, const Duration(seconds: 560));
    monotonic = 600000;
    expect(deadline.remaining, Duration.zero);
    expect(deadline.expired, isTrue);
  });

  test('forward wall jumps invalidate at every deadline accessor', () {
    wall += 5001;
    expect(deadline.expires, 1600000);
    expect(logs.join(), contains('state=consent_witness_lost'));
    expect(deadline.remaining, Duration.zero);
  });

  test('a backward wall jump cannot mask a later suspension', () {
    wall -= 120000;
    expect(deadline.remaining, const Duration(seconds: 600));
    wall += 30000;
    monotonic += 1000;
    expect(deadline.remaining, Duration.zero);
    expect(logs.join(), contains('state=consent_witness_lost'));
  });

  test(
    'five seconds is tolerated; greater drift is lost on lifecycle read',
    () {
      wall += 5000;
      expect(deadline.remaining, const Duration(milliseconds: 595000));
      wall++;
      AddCodeDeadline.checkAll();
      expect(deadline.remaining, Duration.zero);
      expect(logs.join(), contains('outcome=drift_5_30s'));
    },
  );

  test(
    'wall rollback after small drift never refunds time already consumed',
    () {
      wall += 4000;
      expect(deadline.remaining, const Duration(milliseconds: 596000));
      wall -= 4000;
      expect(deadline.remaining, const Duration(milliseconds: 596000));
      wall += 1000;
      monotonic += 1000;
      expect(deadline.remaining, const Duration(milliseconds: 595000));
      wall += 595000;
      monotonic += 595000;
      expect(deadline.remaining, Duration.zero);
      expect(deadline.expired, isTrue);
    },
  );

  test('a shorter offer cap keeps counting through a wall rollback', () {
    final same = AddCodeDeadline.recover(
      'fake-clocks-${sequence - 1}',
      wall + 10000,
      () => wall,
    );
    expect(identical(same, deadline), isTrue);
    expect(deadline.remaining, const Duration(seconds: 10));
    wall -= 30000;
    monotonic += 10000;
    expect(deadline.remaining, Duration.zero);
    expect(deadline.expired, isTrue);
  });

  test('a shorter cap received after rollback uses the original anchor', () {
    final originalWall = wall;
    wall -= 30000;
    expect(deadline.remaining, const Duration(seconds: 600));
    AddCodeDeadline.recover(
      'fake-clocks-${sequence - 1}',
      originalWall + 10000,
      () => wall,
    );
    expect(deadline.remaining, const Duration(seconds: 10));
    monotonic += 10000;
    expect(deadline.remaining, Duration.zero);
    expect(deadline.expired, isTrue);
  });
  test(
    'monotonic expiry wakes reconciliation once with timeout diagnostics',
    () async {
      var notices = 0;
      final subscription = AddCodeDeadline.losses
          .where((d) => identical(d, deadline))
          .listen((_) => notices++);
      monotonic = 600000;
      wall += 600000;
      deadline.checkWitness();
      expect(deadline.remaining, Duration.zero);
      expect(deadline.expired, isTrue);
      await Future<void>.delayed(Duration.zero);
      expect(notices, 1);
      expect(
        logs.join(),
        allOf(
          contains('event=api.add_code.timed_out'),
          contains('state=consent_deadline_elapsed'),
        ),
      );
      await subscription.cancel();
    },
  );
}
