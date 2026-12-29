// SPDX-License-Identifier: MIT
import '../../../support/e2e_controller_fixture.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/e2e/application/add_code_controller.dart';

import '../../../support/add_code_app_harness.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late AddCodeAppHarness h;
  setUp(() async {
    h = AddCodeAppHarness();
    await h.init();
  });
  tearDown(() => h.close());

  test('verified joiner refusal reopens as a fresh entry', () async {
    await h.comparing();
    await h.a.reject(mismatch: false);
    await h.b.check();
    expect(h.b.view.phase, AddCodePhase.unavailable);
    expect(h.b.view.outcome, AddCodeOutcome.refused);
    expect(h.b.view.isTerminal, isTrue);
    final controllerFixture =
        E2eControllerFixture<AddCodeController, AddCodeState>(
          () => AddCodeController((ref) => h.b),
        );
    final controller = controllerFixture.notifier;

    final work = controller.resumeOrReplace();
    expect(controller.view.phase, AddCodePhase.creating);
    await work;
    expect(controller.view.phase, AddCodePhase.entering);
    expect((await h.local.readSnapshot())['joining'], isNull);
    expect(h.installed, 0);
  });

  test('reopen joins a background joiner finishing its success', () async {
    await h.comparing();
    await h.confirmB();
    await h.a.match();
    final controllerFixture =
        E2eControllerFixture<AddCodeController, AddCodeState>(
          () => AddCodeController((ref) => h.b),
        );
    final controller = controllerFixture.notifier;

    Future<void>? reopening;
    controllerFixture.listen((_, _) {
      if (controller.view.phase == AddCodePhase.added && reopening == null) {
        reopening = controller.resumeOrReplace();
        expect(controller.view.phase, AddCodePhase.creating);
      }
    });
    // B's partition refresh runs independently of the controller foreground lock.
    await h.b.check();
    expect(reopening, isNotNull);
    await reopening;
    expect(controller.view.phase, AddCodePhase.entering);
    expect((await h.local.readSnapshot())['joining'], isNull);
    expect(h.installed, 1);
  });

  test('failed redemption with no pending operation reopens fresh', () async {
    await h.a.start();
    final code = h.a.view.code;
    await h.a.reject(mismatch: false);
    await h.b.submit(code);
    expect(h.b.view.phase, AddCodePhase.unavailable);
    expect(h.b.view.isTerminal, isTrue);
    final controllerFixture =
        E2eControllerFixture<AddCodeController, AddCodeState>(
          () => AddCodeController((ref) => h.b),
        );
    final controller = controllerFixture.notifier;

    final work = controller.resumeOrReplace();
    expect(controller.view.phase, AddCodePhase.creating);
    await work;
    expect(controller.view.phase, AddCodePhase.entering);
  });

  test('cancel during creating cancels the replacement offer', () async {
    await h.comparing();
    await h.confirmB();
    await h.a.match();
    await h.b.check();
    final controllerFixture =
        E2eControllerFixture<AddCodeController, AddCodeState>(
          () => AddCodeController((ref) => h.a),
        );
    final controller = controllerFixture.notifier;

    final replacing = controller.resumeOrReplace();
    expect(controller.view.phase, AddCodePhase.creating);
    final cancelling = controller.reject(mismatch: false);
    await replacing;
    await cancelling;
    expect(controller.view.phase, AddCodePhase.cancelled);
    expect(controller.view.outcome, AddCodeOutcome.refused);
    expect(controller.view.code, isEmpty);
    expect(
      (await h.ownerStore.readSnapshot())['addCodeOwner']['state'],
      'terminal',
    );
  });

  test('invalid input has no pending operation to resume', () async {
    await h.b.submit('invalid');
    expect(h.b.view.phase, AddCodePhase.invalidInput);
    expect(h.b.view.isTerminal, isTrue);
    final controllerFixture =
        E2eControllerFixture<AddCodeController, AddCodeState>(
          () => AddCodeController((ref) => h.b),
        );
    final controller = controllerFixture.notifier;

    final work = controller.resumeOrReplace();
    expect(controller.view.phase, AddCodePhase.creating);
    await work;
    expect(controller.view.phase, AddCodePhase.entering);
  });

  test(
    'owner offer failure remains retryable with its exact request',
    () async {
      h.loseOffer = true;
      await h.a.start();
      expect(h.a.view.phase, AddCodePhase.unavailable);
      expect(h.a.view.isTerminal, isFalse);
      final saved = (await h.ownerStore.readSnapshot())['addCodeOwner'];
      final controllerFixture =
          E2eControllerFixture<AddCodeController, AddCodeState>(
            () => AddCodeController((ref) => h.a),
          );
      final controller = controllerFixture.notifier;

      final work = controller.resumeOrReplace();
      expect(controller.view.phase, AddCodePhase.unavailable);
      await work;
      expect(controller.view.phase, AddCodePhase.showingCode);
      final resumed = (await h.ownerStore.readSnapshot())['addCodeOwner'];
      expect(resumed['request'], saved['request']);
    },
  );

  test('expired joiner keeps its unknown membership and redemption', () async {
    await h.a.start();
    h.loseTicket = true;
    await h.b.submit(h.a.view.code);
    final saved = await h.joining();
    await h.advance(600001);
    await h.b.check();
    expect(h.b.view.phase, AddCodePhase.unconfirmed);
    expect(h.b.view.outcome, AddCodeOutcome.timedOut);
    expect(h.b.view.isTerminal, isFalse);
    final controllerFixture =
        E2eControllerFixture<AddCodeController, AddCodeState>(
          () => AddCodeController((ref) => h.b),
        );
    final controller = controllerFixture.notifier;

    final work = controller.resumeOrReplace();
    expect(controller.view.phase, AddCodePhase.unconfirmed);
    await work;
    expect((await h.joining())['packet'], saved['packet']);
    expect(h.installed, 0);
  });

  for (final cancelled in [false, true]) {
    test(
      'confirmed owner preserves a winning cancellation or creates a fresh offer (cancel=$cancelled)',
      () async {
        await h.comparing();
        final code = h.a.view.code;
        await h.confirmB();
        await h.a.match();
        await h.b.check();
        if (cancelled) await h.a.reject(mismatch: false);
        expect(
          h.a.view.phase,
          cancelled ? AddCodePhase.addedBeforeCancel : AddCodePhase.added,
        );
        final controllerFixture =
            E2eControllerFixture<AddCodeController, AddCodeState>(
              () => AddCodeController((ref) => h.a),
            );
        final controller = controllerFixture.notifier;

        final seen = <AddCodePhase>[];
        controllerFixture.listen((_, _) => seen.add(controller.view.phase));
        final work = controller.resumeOrReplace();
        if (cancelled) {
          await work;
          expect(controller.view.phase, AddCodePhase.addedBeforeCancel);
          expect(controller.view.deviceId, isNotNull);
          return;
        }
        expect(seen, everyElement(AddCodePhase.creating));
        expect(controller.view.phase, AddCodePhase.creating);
        await work;
        expect(controller.view.phase, AddCodePhase.showingCode);
        expect(controller.view.code, isNot(code));
      },
    );
  }
}
