// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/settings/data/providers/password_recovery_provider.dart';

import '../../../../../helpers/password_recovery_form_fixture.dart';

void main() {
  late ProviderContainer container;
  late RecoveryFormFixture form;
  late PasswordRecoveryController controller;

  setUp(() {
    form = RecoveryFormFixture();
    container = ProviderContainer(
      overrides: [
        passwordRecoveryAuthorityProvider.overrideWith(
          (ref) => ref.watch(recoveryFixtureOwnerProvider),
        ),
      ],
    );
    container.read(recoveryFixtureOwnerProvider.notifier).replace(form);
    container.listen(passwordRecoveryControllerProvider, (_, _) {});
    controller = container.read(passwordRecoveryControllerProvider.notifier);
  });
  tearDown(() => container.dispose());

  test(
    'held submit owns busy until actual completion and refuses second PUT or Close',
    () async {
      final release = Completer<PasswordRecoveryResult>();
      form.submitResult = release.future;
      final submitted = controller.submit('fixture-password');
      expect(container.read(passwordRecoveryControllerProvider).busy, isTrue);
      expect(
        await controller.submit('fixture-repeat'),
        PasswordRecoveryResult.unavailable,
      );
      expect(await controller.dismiss(), isFalse);
      expect(form.submissions, 1);
      expect(form.dismissals, 0);
      var settled = false;
      unawaited(submitted.then((_) => settled = true));
      await Future<void>.delayed(Duration.zero);
      expect(settled, isFalse);
      release.complete(PasswordRecoveryResult.success);
      expect(await submitted, PasswordRecoveryResult.success);
      expect(container.read(passwordRecoveryControllerProvider).busy, isFalse);
    },
  );

  test(
    'unavailable owner retains exact Close and refusal remains visible',
    () async {
      form.current = false;
      container.invalidate(passwordRecoveryControllerProvider);
      controller = container.read(passwordRecoveryControllerProvider.notifier);
      form.dismissalResult = Future.value(false);
      expect(
        container.read(passwordRecoveryControllerProvider).available,
        isFalse,
      );
      expect(await controller.dismiss(), isFalse);
      expect(form.dismissals, 1);
      expect(
        container.read(passwordRecoveryControllerProvider).result,
        PasswordRecoveryResult.unavailable,
      );
      expect(
        await controller.submit('fixture-password'),
        PasswordRecoveryResult.unavailable,
      );
      expect(form.submissions, 0);
    },
  );

  test(
    'held dismissal joins before busy clears and cannot start password update',
    () async {
      final release = Completer<bool>();
      form.dismissalResult = release.future;
      final dismissed = controller.dismiss();
      expect(container.read(passwordRecoveryControllerProvider).busy, isTrue);
      expect(await controller.dismiss(), isFalse);
      expect(
        await controller.submit('fixture-password'),
        PasswordRecoveryResult.unavailable,
      );
      expect(form.dismissals, 1);
      expect(form.submissions, 0);
      release.complete(false);
      expect(await dismissed, isFalse);
      expect(container.read(passwordRecoveryControllerProvider).busy, isFalse);
      expect(
        container.read(passwordRecoveryControllerProvider).result,
        PasswordRecoveryResult.unavailable,
      );
    },
  );

  test(
    'stale submit cannot publish success into a replacement owner',
    () async {
      final release = Completer<PasswordRecoveryResult>();
      form.submitResult = release.future;
      final submitted = controller.submit('fixture-password');
      final next = RecoveryFormFixture();
      container.read(recoveryFixtureOwnerProvider.notifier).replace(next);
      expect(container.read(passwordRecoveryControllerProvider).result, isNull);
      release.complete(PasswordRecoveryResult.success);
      await submitted;
      expect(container.read(passwordRecoveryControllerProvider).result, isNull);
      expect(
        container.read(passwordRecoveryControllerProvider).available,
        isTrue,
      );
      expect(next.submissions, 0);
    },
  );

  test('stale Close cannot publish or dismiss a replacement owner', () async {
    final release = Completer<bool>();
    form.dismissalResult = release.future;
    final dismissed = controller.dismiss();
    final next = RecoveryFormFixture();
    container.read(recoveryFixtureOwnerProvider.notifier).replace(next);
    container.read(passwordRecoveryControllerProvider);
    release.complete(true);
    expect(await dismissed, isTrue);
    expect(next.dismissals, 0);
    expect(
      container.read(passwordRecoveryControllerProvider).available,
      isTrue,
    );
    expect(container.read(passwordRecoveryControllerProvider).result, isNull);
  });

  test(
    'invalid owner cannot dispatch and failure publishes a category only',
    () async {
      form.current = false;
      expect(
        await controller.submit('fixture-password'),
        PasswordRecoveryResult.unavailable,
      );
      expect(form.submissions, 0);
      form.current = true;
      form.submitResult = Future.error(StateError('fixture-private-error'));
      expect(
        await controller.submit('fixture-password'),
        PasswordRecoveryResult.failed,
      );
      final state = container.read(passwordRecoveryControllerProvider);
      expect(state.result, PasswordRecoveryResult.failed);
      expect(state.busy, isFalse);
      expect(state.available, isTrue);
    },
  );

  // The service reopens the form after these refusals, so the link stays usable.
  for (final refusal in [
    PasswordRecoveryResult.samePassword,
    PasswordRecoveryResult.failed,
  ]) {
    test(
      '${refusal.name} submit keeps the form available for another password',
      () async {
        form.submitResult = Future.value(refusal);
        expect(await controller.submit('fixture-password'), refusal);
        final state = container.read(passwordRecoveryControllerProvider);
        expect(state.available, isTrue);
        expect(state.busy, isFalse);
        expect(state.result, refusal);
        form.submitResult = null;
        expect(
          await controller.submit('fixture-other-password'),
          PasswordRecoveryResult.success,
        );
        expect(form.submissions, 2);
        expect(
          container.read(passwordRecoveryControllerProvider).result,
          PasswordRecoveryResult.success,
        );
      },
    );
  }

  test('a throwing Close reports failed and keeps the form open', () async {
    form.dismissalResult = Future.error(StateError('fixture-private-error'));
    expect(await controller.dismiss(), isFalse);
    final state = container.read(passwordRecoveryControllerProvider);
    expect(state.result, PasswordRecoveryResult.failed);
    expect(state.busy, isFalse);
    expect(state.available, isTrue);
    expect(form.dismissals, 1);
  });

  test(
    'disposed controller observes held effect without late publication',
    () async {
      final release = Completer<PasswordRecoveryResult>();
      form.submitResult = release.future;
      final submitted = controller.submit('fixture-password');
      container.dispose();
      release.complete(PasswordRecoveryResult.success);
      expect(await submitted, PasswordRecoveryResult.success);
      // Replacement avoids invoking dispose twice in tearDown.
      container = ProviderContainer();
    },
  );
}
