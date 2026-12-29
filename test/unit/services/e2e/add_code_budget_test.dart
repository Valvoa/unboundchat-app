// SPDX-License-Identifier: MIT
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/e2e/add_code_budget.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/e2e/protocol/trusted_add_code.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late SecureProtocolStore store;
  late int now;
  late List<String> logs;
  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
    now = 1000000;
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
    store = SecureProtocolStore(
      identity: const LocalDataIdentity.guest(),
      binding: 'gw-budget',
      requireCurrent: () {},
    );
  });
  tearDown(AppLogger.instance.clearSessionSink);
  AddCodeBudget budget() => AddCodeBudget(store: store, now: () => now);
  Future<String> code(int symbol) =>
      TrustedAddCode.fromEntropy([symbol, symbol, ...List.filled(13, 7)]);
  void blocked() => expect(
    logs.lastWhere((line) => line.contains('stage=add_code_r6')),
    allOf(
      contains('state=submission_blocked'),
      contains('errorCode='),
      contains('errorRuntimeType='),
    ),
  );

  test('invalid code consumes no slot or protected record', () async {
    await expectLater(budget().submit('NOT-A-CODE'), throwsFormatException);
    expect((await store.readRecord()).state, ProtocolRecordState.absent);
    blocked();
  });
  test(
    'one in flight survives restart; unknown does not count as failure',
    () async {
      final input = await code(0);
      final submission = await budget().submit(input);
      final restarted = budget();
      expect((await restarted.pending())?.id, submission.id);
      await expectLater(restarted.submit(input), throwsFormatException);
      blocked();
      expect(
        (await store.readSnapshot())['addCodeBudget']['locators'],
        isEmpty,
      );
      await restarted.finish(submission, AddCodeSubmissionOutcome.cancelled);
      expect(await restarted.pending(), isNull);
    },
  );
  test('five submissions per minute across locators and restart', () async {
    for (var i = 0; i < 5; i++) {
      final submission = await budget().submit(await code(i));
      await budget().finish(submission, AddCodeSubmissionOutcome.completed);
    }
    await expectLater(budget().submit(await code(6)), throwsFormatException);
    blocked();
    now -= 60000;
    await expectLater(budget().submit(await code(6)), throwsFormatException);
    blocked();
    now += 120000;
    await budget().submit(await code(6));
  });
  test(
    'three completed failures pause the locator; changing locators cannot reset it',
    () async {
      final input = await code(0);
      for (var i = 0; i < 3; i++) {
        final submission = await budget().submit(input);
        await budget().finish(
          submission,
          AddCodeSubmissionOutcome.unsuccessful,
        );
        // Retrying completion cannot count this failure twice.
        await budget().finish(
          submission,
          AddCodeSubmissionOutcome.unsuccessful,
        );
      }
      final other = await budget().submit(await code(1));
      await budget().finish(other, AddCodeSubmissionOutcome.cancelled);
      await expectLater(budget().submit(input), throwsFormatException);
      blocked();
      now -= 1000;
      await expectLater(budget().submit(input), throwsFormatException);
      now += 61000;
      final submission = await budget().submit(input);
      await budget().finish(submission, AddCodeSubmissionOutcome.unsuccessful);
      final data = (await store.readSnapshot())['addCodeBudget'];
      expect(data['locators']['AA']['failures'], 1);
      expect(data['locators']['AA']['pauseUntil'], isNull);
      expect(logs.join(), isNot(contains(input)));
    },
  );
  test('an old completion cannot clear a newer in-flight slot', () async {
    final first = await budget().submit(await code(0));
    await budget().finish(first, AddCodeSubmissionOutcome.cancelled);
    final second = await budget().submit(await code(1));
    await expectLater(
      budget().finish(first, AddCodeSubmissionOutcome.unsuccessful),
      throwsFormatException,
    );
    expect((await budget().pending())?.id, second.id);
    expect(
      logs.lastWhere((line) => line.contains('stage=add_code_r6')),
      allOf(
        contains('state=budget_unavailable'),
        contains('errorCode='),
        contains('errorRuntimeType='),
      ),
    );
  });
}
