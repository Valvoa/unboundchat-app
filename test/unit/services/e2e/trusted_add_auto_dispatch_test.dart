// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/e2e/application/add_code_controller.dart';
import 'package:unboundchat/services/e2e/protocol/trusted_add_auto_discovery.dart';
import 'package:unboundchat/services/e2e/trusted_add_auto_dispatch.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

class _Actions extends Fake
    implements AddCodeActions, AddCodeForegroundActions {
  Future<void> Function()? onSubmit;
  int submissions = 0, starts = 0, checks = 0;
  bool? foreground;
  @override
  void setForeground(bool visible) => foreground = visible;
  @override
  Future<void> newCode() async {}
  @override
  AddCodeView get view => const AddCodeView(AddCodePhase.entering);
  @override
  set onChanged(void Function() callback) {}
  @override
  Future<void> start() async => starts++;
  @override
  Future<void> check() async => checks++;
  @override
  Future<void> submit(String input) async {
    submissions++;
    await onSubmit?.call();
  }

  @override
  Future<void> close() async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late List<String> logs;
  setUp(() {
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
  });
  tearDown(AppLogger.instance.clearSessionSink);
  testWidgets(
    'owner preselection retries automatically, with a finite budget',
    (tester) async {
      final legacy = _Actions(), auto = _Actions();
      var decisions = 0, recover = false;
      final dispatch = TrustedAddAutoDispatch(
        legacy: legacy,
        makeAuto: () => auto,
        owner: true,
        savedAuto: () async => false,
        savedLegacy: () async => false,
        available: () async {
          decisions++;
          if (!recover) throw const FormatException('temporarily_unavailable');
          return true;
        },
      );
      addTearDown(dispatch.close);
      await expectLater(dispatch.start(), throwsFormatException);
      for (var second = 0; second < 90; second++) {
        await tester.pump(const Duration(seconds: 1));
      }
      expect(decisions, 4);
      expect(legacy.starts, 0);
      expect(dispatch.view.phase, AddCodePhase.unavailable);
      expect(dispatch.view.outcome, AddCodeOutcome.timedOut);
      recover = true;
      await dispatch.start();
      expect(auto.starts, 1);
      expect(logs.join(), contains('errorCode=temporarily_unavailable'));
      await dispatch.close();
    },
  );

  testWidgets(
    'owner retry reports failed protected mode instead of pinning legacy',
    (tester) async {
      var broken = false;
      final dispatch = TrustedAddAutoDispatch(
        legacy: _Actions(),
        makeAuto: () => _Actions(),
        owner: true,
        savedAuto: () async {
          if (broken) throw StateError('synthetic_private_sentinel');
          return false;
        },
        savedLegacy: () async => false,
        available: () async =>
            throw const FormatException('temporarily_unavailable'),
      );
      addTearDown(dispatch.close);
      await expectLater(dispatch.start(), throwsFormatException);
      broken = true;
      await tester.pump(const Duration(seconds: 1));
      expect(dispatch.view.phase, AddCodePhase.unavailable);
      expect(logs.join(), contains('errorCode=local_store_failed'));
      expect(logs.join(), isNot(contains('synthetic_private_sentinel')));
      await dispatch.close();
    },
  );

  test(
    'new code retries owner preselection without invoking legacy creation',
    () async {
      final legacy = _Actions(), auto = _Actions();
      var decisions = 0;
      final dispatch = TrustedAddAutoDispatch(
        legacy: legacy,
        makeAuto: () => auto,
        owner: true,
        savedAuto: () async => false,
        savedLegacy: () async => false,
        available: () async {
          if (++decisions == 1) {
            throw const FormatException('temporarily_unavailable');
          }
          return true;
        },
      );
      addTearDown(dispatch.close);
      await expectLater(dispatch.start(), throwsFormatException);
      await dispatch.newCode();
      expect(auto.starts, 1);
      expect(legacy.starts, 0);
    },
  );

  test('owner start and recovery check share pending preselection', () async {
    final legacy = _Actions(), auto = _Actions();
    final ready = Completer<bool>();
    var decisions = 0;
    final dispatch = TrustedAddAutoDispatch(
      legacy: legacy,
      makeAuto: () => auto,
      owner: true,
      savedAuto: () async => false,
      savedLegacy: () async => false,
      available: () {
        decisions++;
        return ready.future;
      },
    );
    addTearDown(dispatch.close);
    final start = dispatch.start();
    final check = dispatch.check();
    ready.complete(true);
    await Future.wait([start, check]);
    expect(decisions, 1);
    expect(auto.starts, 1);
    expect(legacy.starts, 0);
  });

  test('owner check retries a failed current capability decision', () async {
    final legacy = _Actions(), auto = _Actions();
    var decisions = 0;
    final dispatch = TrustedAddAutoDispatch(
      legacy: legacy,
      makeAuto: () => auto,
      owner: true,
      savedAuto: () async => false,
      savedLegacy: () async => false,
      available: () async {
        if (++decisions == 1) {
          throw const FormatException('request_in_flight');
        }
        return true;
      },
    );
    await expectLater(dispatch.start(), throwsFormatException);
    expect(dispatch.view.phase, AddCodePhase.unavailable);
    expect(dispatch.view.outcome, AddCodeOutcome.timedOut);
    await dispatch.check();
    expect(auto.starts, 1);
    expect(auto.checks, 0);
    expect(legacy.checks, 0);
    expect(decisions, 2);
    expect(logs.join(), contains('errorCode=request_in_flight'));
    await dispatch.close();
  });
  test(
    'availability transport uncertainty has no uncertain mutation',
    () async {
      final legacy = _Actions(), auto = _Actions();
      final dispatch = TrustedAddAutoDispatch(
        legacy: legacy,
        makeAuto: () => auto,
        owner: false,
        savedAuto: () async => false,
        savedLegacy: () async => false,
        available: () async =>
            throw const FormatException('temporarily_unavailable'),
      );
      await expectLater(dispatch.submit('synthetic'), throwsFormatException);
      expect(dispatch.view.isTerminal, true);
      expect(dispatch.view.outcome, AddCodeOutcome.timedOut);
      expect(legacy.submissions, 0);
      expect(auto.submissions, 0);
      expect(logs.join(), contains('errorCode=temporarily_unavailable'));
      await dispatch.close();
    },
  );
  test('late availability refusal cannot terminalize saved r7 work', () async {
    final legacy = _Actions(), auto = _Actions();
    var saved = false;
    final dispatch = TrustedAddAutoDispatch(
      legacy: legacy,
      makeAuto: () => auto,
      owner: false,
      savedAuto: () async => saved,
      savedLegacy: () async => false,
      available: () async {
        saved = true;
        throw const FormatException('quota_exceeded');
      },
    );
    await expectLater(dispatch.submit('synthetic'), throwsFormatException);
    expect(dispatch.view.isTerminal, false);
    await dispatch.start();
    expect(auto.starts, 1);
    expect(legacy.starts, 0);
    expect(logs.join(), contains('errorCode=quota_exceeded'));
    await dispatch.close();
  });
  test(
    'availability refusal projects terminal preselection without pinning r6',
    () async {
      final legacy = _Actions(), auto = _Actions();
      var refused = true;
      final dispatch = TrustedAddAutoDispatch(
        legacy: legacy,
        makeAuto: () => auto,
        owner: false,
        savedAuto: () async => false,
        savedLegacy: () async => false,
        available: () async {
          if (refused) throw const FormatException('quota_exceeded');
          return true;
        },
      );
      await expectLater(dispatch.submit('synthetic'), throwsFormatException);
      expect(dispatch.view.isTerminal, true);
      expect(dispatch.view.outcome, AddCodeOutcome.refused);
      expect(legacy.submissions, 0);
      expect(auto.submissions, 0);
      expect(logs.join(), contains('errorCode=quota_exceeded'));
      refused = false;
      await dispatch.submit('synthetic');
      expect(auto.submissions, 1);
      expect(dispatch.view.isTerminal, false);
      await dispatch.close();
    },
  );
  test(
    'foreground survives delayed action selection and reselection',
    () async {
      final legacy = _Actions();
      final autos = <_Actions>[];
      final dispatch = TrustedAddAutoDispatch(
        legacy: legacy,
        owner: true,
        makeAuto: () {
          final a = _Actions();
          autos.add(a);
          return a;
        },
        savedAuto: () async => false,
        savedLegacy: () async => false,
        available: () async => true,
      );
      dispatch.setForeground(true);
      await dispatch.start();
      expect(autos.single.foreground, true);
      await dispatch.newCode();
      expect(autos.last.foreground, true);
      dispatch.setForeground(false);
      expect(autos.last.foreground, false);
      await dispatch.close();
    },
  );
  for (final code in ['unavailable', 'unsupported_operation']) {
    test(
      'late $code callback loses to a saved r7 context, including restart',
      () async {
        var saved = false, discoveries = 0;
        final legacy = _Actions(), auto = _Actions();
        auto.onSubmit = () async {
          saved = true;
          throw AddAutoDiscoveryFallback(code);
        };
        TrustedAddAutoDispatch dispatch() => TrustedAddAutoDispatch(
          legacy: legacy,
          makeAuto: () => auto,
          owner: false,
          savedAuto: () async => saved,
          savedLegacy: () async => false,
          available: () async {
            discoveries++;
            return true;
          },
        );
        final first = dispatch();
        await first.submit('synthetic_private_sentinel');
        expect(legacy.submissions, 0);
        expect(auto.starts, 1);
        expect(logs.last, contains('event=add_auto.discover.blocked'));
        expect(logs.last, contains('errorCode=upgrade_required'));
        await first.close();
        final restored = dispatch();
        await restored.start();
        expect(auto.starts, 2);
        expect(discoveries, 1);
        expect(logs.join(), isNot(contains('synthetic_private_sentinel')));
        await restored.close();
      },
    );
  }
  test(
    'failed protected-mode read blocks fallback and reports local store failure',
    () async {
      var reads = 0;
      final legacy = _Actions(), auto = _Actions();
      auto.onSubmit = () async =>
          throw const AddAutoDiscoveryFallback('unavailable');
      final dispatch = TrustedAddAutoDispatch(
        legacy: legacy,
        makeAuto: () => auto,
        owner: false,
        savedAuto: () async {
          if (++reads > 1) throw StateError('synthetic_private_sentinel');
          return false;
        },
        savedLegacy: () async => false,
        available: () async => true,
      );
      await expectLater(
        dispatch.submit('synthetic_private_sentinel'),
        throwsStateError,
      );
      expect(legacy.submissions, 0);
      expect(logs.last, contains('event=add_auto.discover.blocked'));
      expect(logs.last, contains('errorCode=local_store_failed'));
      expect(logs.join(), isNot(contains('synthetic_private_sentinel')));
      await dispatch.close();
    },
  );
}
