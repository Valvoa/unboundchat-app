// SPDX-License-Identifier: MIT
import '../../../support/e2e_controller_fixture.dart';
import 'dart:async';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/e2e/application/add_code_controller.dart';
import 'package:unboundchat/services/e2e/add_code_deadline.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import '../../../support/add_code_actions.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'add code preserves repeated notifications and busy snapshots',
    () async {
      final actions = TestAddCodeActions()..waiting = Completer<void>();
      final phases = <AddCodePhase?>[];
      final fixture = E2eControllerFixture<AddCodeController, AddCodeState>(
        () => AddCodeController(
          (_) => actions,
          onChanged: (_, previous, _) => phases.add(previous),
        ),
      );
      final seen = <AddCodeState>[];
      fixture.listen((_, next) => seen.add(next));
      final work = fixture.notifier.match();
      actions.onChanged();
      actions.onChanged();
      actions.waiting!.complete();
      await work;
      expect(seen.map((state) => state.busy), [true, true, true, false]);
      expect(phases, [null, ...List.filled(3, AddCodePhase.entering)]);
      expect(seen.first.busy, isTrue);
      fixture.container.dispose();
      actions.onChanged();
      expect(seen, hasLength(4));
      expect(actions.closes, 1);
    },
  );

  for (final phase in [
    AddCodePhase.added,
    AddCodePhase.addedBeforeCancel,
    AddCodePhase.cancelled,
    AddCodePhase.rejected,
    AddCodePhase.invalidInput,
    AddCodePhase.unavailable,
  ]) {
    test('newCode publishes creating synchronously from $phase', () async {
      final actions = _ReplacementActions()
        ..view = AddCodeView(
          phase,
          code: 'old-code',
          sas: 'old-sas',
          terminal: true,
        );
      final controllerFixture =
          E2eControllerFixture<AddCodeController, AddCodeState>(
            () => AddCodeController((ref) => actions),
          );
      final controller = controllerFixture.notifier;

      final seen = <AddCodeView>[];
      controllerFixture.listen((_, _) => seen.add(controller.view));
      final work = controller.newCode();
      expect(seen, isNotEmpty);
      expect(
        seen.map((view) => view.phase),
        everyElement(AddCodePhase.creating),
      );
      expect(controller.view.code, isEmpty);
      expect(controller.view.sas, isEmpty);
      expect(controller.view.outcome, AddCodeOutcome.pending);
      expect(actions.release.isCompleted, isFalse);
      actions.release.complete();
      await work;
      expect(controller.view.phase, AddCodePhase.entering);
    });
  }
  for (final phase in [
    AddCodePhase.creating,
    AddCodePhase.showingCode,
    AddCodePhase.comparingWaiting,
    AddCodePhase.comparing,
    AddCodePhase.waiting,
    AddCodePhase.unknown,
    AddCodePhase.entering,
    AddCodePhase.checking,
    AddCodePhase.unavailable,
    AddCodePhase.upgradeRequired,
    AddCodePhase.unconfirmed,
  ]) {
    test('open resumes $phase without replacing its evidence', () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final previous = AddCodeView(
        phase,
        code: 'retained-code',
        sas: 'retained',
      );
      final actions = _ReplacementActions()..view = previous;
      final controllerFixture =
          E2eControllerFixture<AddCodeController, AddCodeState>(
            () => AddCodeController((ref) => actions),
          );
      final controller = controllerFixture.notifier;

      final work = controller.resumeOrReplace();
      expect(controller.view, same(previous));
      await work;
      expect(controller.view, same(previous));
      expect(actions.starts, 1);
      expect(actions.newCodes, 0);
      expect(
        logs.join(),
        isNot(contains('event=api.add_code_reopen.observed')),
      );
    });
  }
  test('reopen joins terminal cleanup and coalesces repeated opens', () async {
    final actions = _ReplacementActions()..waiting = Completer<void>();
    final controllerFixture =
        E2eControllerFixture<AddCodeController, AddCodeState>(
          () => AddCodeController((ref) => actions),
        );
    final controller = controllerFixture.notifier;

    final finishing = controller.match();
    actions.view = const AddCodeView(AddCodePhase.added);
    final seen = <AddCodePhase>[];
    controllerFixture.listen((_, _) => seen.add(controller.view.phase));
    final work = controller.resumeOrReplace();
    expect(controller.view.phase, AddCodePhase.creating);
    expect(controller.resumeOrReplace(), same(work));
    expect(controller.newCode(), same(work));
    expect(actions.newCodes, 0);
    // Cleanup/background observers may emit the old result again.
    actions.onChanged();
    expect(seen, everyElement(AddCodePhase.creating));
    actions.waiting!.complete();
    await finishing;
    await actions.started.future;
    expect(actions.newCodes, 1);
    expect(seen, everyElement(AddCodePhase.creating));
    actions.release.complete();
    await work;
    expect(controller.view.phase, AddCodePhase.entering);
  });
  test('failed replacement restores the service outcome and logs it', () async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    const previous = AddCodeView(AddCodePhase.cancelled);
    final actions = _ReplacementActions()
      ..view = previous
      ..fail = true;
    final controllerFixture =
        E2eControllerFixture<AddCodeController, AddCodeState>(
          () => AddCodeController((ref) => actions),
        );
    final controller = controllerFixture.notifier;

    final work = controller.newCode();
    expect(controller.view.phase, AddCodePhase.creating);
    actions.release.complete();
    await work;
    expect(controller.view, same(previous));
    expect(controller.busy, isFalse);
    expect(
      logs,
      contains(
        allOf(
          contains('event=api.add_code.blocked'),
          contains('errorRuntimeType=StateError'),
          contains('errorCode=e2e_code_unavailable'),
        ),
      ),
    );
  });
  test('pending, refusal, timeout and confirmation stay distinct', () {
    for (final phase in [
      AddCodePhase.checking,
      AddCodePhase.waiting,
      AddCodePhase.unknown,
      AddCodePhase.comparing,
      AddCodePhase.comparingWaiting,
    ]) {
      expect(AddCodeView(phase).outcome, AddCodeOutcome.pending);
    }
    expect(
      const AddCodeView(AddCodePhase.unavailable).outcome,
      AddCodeOutcome.refused,
    );
    expect(
      const AddCodeView(AddCodePhase.unconfirmed).outcome,
      AddCodeOutcome.timedOut,
    );
    expect(
      const AddCodeView(AddCodePhase.added).outcome,
      AddCodeOutcome.confirmed,
    );
  });
  test('painting reaches the service while foreground work is busy', () async {
    final actions = _DisplayActions()..waiting = Completer<void>();
    final controllerFixture =
        E2eControllerFixture<AddCodeController, AddCodeState>(
          () => AddCodeController((ref) => actions),
        );
    final controller = controllerFixture.notifier;
    final work = controller.match();
    expect(controller.busy, isTrue);
    await controller.presented();
    expect(actions.displays, 1);
    actions.waiting!.complete();
    await work;
    controllerFixture.container.dispose();
  });
  test(
    'rejection reaches the fence while approval is awaiting transport',
    () async {
      final actions = TestAddCodeActions()..waiting = Completer<void>();
      final controllerFixture =
          E2eControllerFixture<AddCodeController, AddCodeState>(
            () => AddCodeController((ref) => actions),
          );
      final controller = controllerFixture.notifier;
      final approval = controller.match();
      expect(controller.busy, isTrue);
      await controller.reject(mismatch: true);
      expect(actions.rejections, 1);
      actions.waiting!.complete();
      await approval;
      controllerFixture.container.dispose();
    },
  );
  test(
    'deadline cannot renew after rollback, restart or lifecycle uncertainty',
    () {
      var now = 1000000;
      final deadline = AddCodeDeadline.create(
        'clock-test',
        now,
        now + 600000,
        () => now,
      );
      final before = deadline.remaining;
      now -= 100000;
      expect(deadline.remaining, lessThanOrEqualTo(before));
      expect(
        AddCodeDeadline.recover(
          'missing-witness',
          now + 600000,
          () => now,
        ).remaining,
        Duration.zero,
      );
      AddCodeDeadline.invalidateAll();
      expect(deadline.remaining, Duration.zero);
      expect(deadline.expired, isFalse);
      expect(deadline.requireLive, throwsFormatException);
    },
  );
  test(
    'clipboard is explicit and failures log without clipboard content',
    () async {
      final calls = <String>[], logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        calls.add(call.method);
        if (call.method == 'Clipboard.getData') {
          return {'text': 'clipboard-private-canary'};
        }
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );
      final actions = TestAddCodeActions();
      final controllerFixture =
          E2eControllerFixture<AddCodeController, AddCodeState>(
            () => AddCodeController((ref) => actions),
          );
      final controller = controllerFixture.notifier;
      await controller.start();
      expect(calls, isEmpty);
      await controller.copy();
      expect(calls, isEmpty);
      actions.view = const AddCodeView(
        AddCodePhase.showingCode,
        code: 'private-code-canary',
      );
      await controller.copy();
      expect(calls, ['Clipboard.setData']);
      expect(await controller.paste(), 'clipboard-private-canary');
      messenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (_) async => throw PlatformException(code: 'clipboard_canary'),
      );
      expect(await controller.paste(), isNull);
      expect(
        logs.join(),
        allOf(
          contains('operation=clipboard'),
          contains('state=unavailable'),
          contains('errorCode='),
          isNot(contains('clipboard-private-canary')),
          isNot(contains('private-code-canary')),
        ),
      );
      controllerFixture.container.dispose();
    },
  );
  test('authoritative offer expiry can only shorten the original deadline', () {
    const now = 1000000;
    final deadline = AddCodeDeadline.create(
      'deadline-cap-test',
      now,
      now + 600000,
      () => now,
    );
    final before = deadline.remaining;
    expect(
      AddCodeDeadline.recover(
        'deadline-cap-test',
        now + 1200000,
        () => now,
      ).remaining,
      lessThanOrEqualTo(before),
    );
    expect(
      AddCodeDeadline.recover(
        'deadline-cap-test',
        now + 10000,
        () => now,
      ).expires,
      now + 10000,
    );
    expect(deadline.remaining, lessThanOrEqualTo(const Duration(seconds: 10)));
  });
}

class _DisplayActions extends TestAddCodeActions {
  int displays = 0;
  @override
  Future<void> presented() async => displays++;
}

class _ReplacementActions extends TestAddCodeActions {
  final release = Completer<void>();
  final started = Completer<void>();
  int newCodes = 0;
  bool fail = false;
  @override
  Future<void> newCode() async {
    newCodes++;
    started.complete();
    await release.future;
    if (fail) throw StateError('replacement-storage-unavailable');
    view = const AddCodeView(AddCodePhase.entering);
    onChanged();
  }
}
