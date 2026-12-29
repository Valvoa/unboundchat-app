// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/e2e/application/add_code_controller.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../../support/add_code_app_harness.dart';

/// Revision 6 charges every chain page to the frozen 16-packet Pair route.
/// With one connector and one device per list, a page carries 32 epochs.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late List<String> logs;
  AddCodeAppHarness? h;

  Future<AddCodeAppHarness> open(int epochs) async {
    final harness = h = AddCodeAppHarness(epochs: epochs);
    await harness.init();
    return harness;
  }

  setUp(() {
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
  });
  tearDown(() async {
    await h?.close();
    h = null;
    AppLogger.instance.clearSessionSink();
  });

  test(
    'a history needing a sixth chain page ends with its own outcome',
    () async {
      final h = await open(161);
      await h.a.start();
      await h.b.submit(h.a.view.code);
      expect(h.b.view.phase, AddCodePhase.unavailable);
      expect(h.b.view.isTerminal, isTrue);
      expect(h.b.view.endReason, AddCodeEndReason.historyTooLong);
      // Five chain requests; neither a sixth page nor hello is spent.
      expect(h.pairFrames, hasLength(5));
      final text = logs.join('\n');
      expect(text, contains('operation=chain state=blocked'));
      expect(text, contains('reason=pair_history_too_long'));
      expect(text, contains('state=history_too_long'));

      // Restart restores the saved outcome without touching the Pair route.
      await h.b.close();
      h.b = h.joiner();
      await h.b.start();
      expect(h.b.view.endReason, AddCodeEndReason.historyTooLong);
      expect(h.b.view.isTerminal, isTrue);
      expect(h.pairFrames, hasLength(5));

      // The user can still leave this attempt for a new code.
      await h.b.newCode();
      expect(h.b.view.phase, AddCodePhase.entering);
      expect(h.b.view.endReason, isNull);
    },
  );

  test(
    'a history that fits in five chain pages still adds the device',
    () async {
      final h = await open(160);
      await h.comparing();
      await h.confirmB();
      await h.a.match();
      await h.b.check();
      expect(h.a.view.phase, AddCodePhase.added);
      expect(h.b.view.phase, AddCodePhase.added);
      expect(logs.join('\n'), isNot(contains('pair_history_too_long')));
    },
  );

  test('another limit_exceeded refusal is not called a long history', () async {
    final h = await open(1);
    await h.a.start();
    // The single chain page succeeds; the connector then refuses hello.
    h.pairError = 'limit_exceeded';
    h.pairErrorSkip = 1;
    await h.b.submit(h.a.view.code);
    expect(h.b.view.endReason, isNull);
    expect(h.b.view.isTerminal, isFalse);
    final text = logs.join('\n');
    expect(text, contains('reason=limit_exceeded'));
    expect(text, isNot(contains('pair_history_too_long')));
    expect((await h.joining())['historyTooLong'], isNull);
  });
}
