// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:ui' show Tristate;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/features/settings/data/providers/password_recovery_provider.dart';
import 'package:unboundchat/features/settings/presentation/screens/password_recovery_screen.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/cta_button.dart';

import '../../helpers/password_recovery_form_fixture.dart';
import '../../helpers/test_app.dart';

final class _RecoveryDisposalObserver extends ProviderObserver {
  int controllerDisposals = 0;

  @override
  void didDisposeProvider(ProviderObserverContext context) {
    if (context.provider == passwordRecoveryControllerProvider) {
      controllerDisposals++;
    }
  }
}

final _en = AppLocalizationsEn();
Finder _field(String name) => find.descendant(
  of: find.byKey(ValueKey('passwordRecovery.$name')),
  matching: find.byType(TextFormField),
);
Finder get _save =>
    find.byWidgetPredicate((w) => w is CtaButton && w.label == _en.save);
Finder get _close => find.byWidgetPredicate(
  (widget) => widget is IconButton && widget.tooltip == _en.close,
);

Future<ProviderContainer> _pump(
  WidgetTester tester,
  RecoveryFormFixture form, {
  bool dark = false,
  double textScale = 1,
  bool reducedMotion = false,
  ProviderObserver? observer,
}) async {
  final container = ProviderContainer(
    observers: [?observer],
    overrides: [
      passwordRecoveryAuthorityProvider.overrideWith(
        (ref) => ref.watch(recoveryFixtureOwnerProvider),
      ),
    ],
  );
  container.read(recoveryFixtureOwnerProvider.notifier).replace(form);
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        theme: dark ? AppTheme.dark : AppTheme.light,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(
            textScaler: TextScaler.linear(textScale),
            disableAnimations: reducedMotion,
          ),
          child: child!,
        ),
        home: const PasswordRecoveryScreen(),
      ),
    ),
  );
  await tester.pump();
  addTearDown(() async {
    await tester.pumpWidget(const SizedBox.shrink());
    container.dispose();
  });
  return container;
}

Future<void> _fill(
  WidgetTester tester, {
  String confirmation = 'fixture-password',
}) async {
  await tester.enterText(_field('password'), 'fixture-password');
  await tester.enterText(_field('confirmation'), confirmation);
}

Future<void> _pressSave(WidgetTester tester) async {
  await tester.ensureVisible(_save);
  await tester.tap(_save);
  await tester.pump();
}

void main() {
  setUp(initTestPreferences);

  testWidgets('recovery passwords retain secure input after reveal', (
    tester,
  ) async {
    await _pump(tester, RecoveryFormFixture());
    void check(bool hidden) {
      for (final field in tester.widgetList<EditableText>(
        find.byType(EditableText),
      )) {
        expect(field.obscureText, hidden);
        expect(field.keyboardType, TextInputType.visiblePassword);
        expect(field.autocorrect, isFalse);
        expect(field.enableSuggestions, isFalse);
        expect(field.enableIMEPersonalizedLearning, isFalse);
      }
    }

    check(true);
    await tester.tap(find.bySemanticsLabel(_en.showPassword).first);
    await tester.pump();
    check(false);
  });

  testWidgets('empty short and mismatched passwords never enter the adapter', (
    tester,
  ) async {
    final form = RecoveryFormFixture();
    await _pump(tester, form);
    await _pressSave(tester);
    expect(find.text(_en.passwordRequired), findsOneWidget);
    await tester.enterText(_field('password'), 'short');
    await _pressSave(tester);
    expect(find.text(_en.passwordTooShort), findsOneWidget);
    await _fill(tester, confirmation: 'different-password');
    await _pressSave(tester);
    expect(find.text(_en.passwordsDoNotMatch), findsOneWidget);
    expect(form.submissions, 0);
  });

  testWidgets('held submit disables Save Close and keyboard resubmission', (
    tester,
  ) async {
    final form = RecoveryFormFixture();
    final release = Completer<PasswordRecoveryResult>();
    form.submitResult = release.future;
    final container = await _pump(tester, form);
    await _fill(tester);
    await _pressSave(tester);
    try {
      expect(container.read(passwordRecoveryControllerProvider).busy, isTrue);
      expect(tester.widget<IconButton>(_close).onPressed, isNull);
      expect(tester.widget<CtaButton>(_save).onPressedAsync, isNull);
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pump();
      expect(form.submissions, 1);
      expect(form.dismissals, 0);
      expect(find.text(_en.passwordChanged), findsNothing);
    } finally {
      release.complete(PasswordRecoveryResult.success);
    }
    await tester.pump();
    expect(container.read(passwordRecoveryControllerProvider).busy, isFalse);
  });

  testWidgets('unavailable form retains exact Close and refusal feedback', (
    tester,
  ) async {
    final form = RecoveryFormFixture()..current = false;
    final release = Completer<bool>();
    form.dismissalResult = release.future;
    final container = await _pump(tester, form);
    expect(find.text(_en.passwordRecoveryUnavailable), findsOneWidget);
    expect(tester.widget<CtaButton>(_save).onPressedAsync, isNull);
    await tester.tap(_close);
    await tester.pump();
    try {
      expect(container.read(passwordRecoveryControllerProvider).busy, isTrue);
      expect(tester.widget<IconButton>(_close).onPressed, isNull);
      expect(form.dismissals, 1);
      expect(form.submissions, 0);
    } finally {
      release.complete(false);
    }
    await tester.pump();
    expect(find.text(_en.passwordRecoveryUnavailable), findsOneWidget);
    expect(container.read(passwordRecoveryControllerProvider).busy, isFalse);
    expect(tester.widget<IconButton>(_close).onPressed, isNotNull);
  });

  testWidgets('failure exposes localized category rather than the raw error', (
    tester,
  ) async {
    final form = RecoveryFormFixture();
    // Create the failing future only when the adapter is actually invoked.
    final release = Completer<PasswordRecoveryResult>();
    form.submitResult = release.future;
    await _pump(tester, form);
    await _fill(tester);
    await _pressSave(tester);
    release.completeError(StateError('fixture-private-error'));
    await tester.pump();
    expect(find.text(_en.passwordRecoveryUpdateFailed), findsOneWidget);
    expect(find.textContaining('fixture-private-error'), findsNothing);
    expect(form.submissions, 1);
  });

  testWidgets(
    'same-password refusal names the reason and keeps the form open',
    (tester) async {
      final form = RecoveryFormFixture();
      final release = Completer<PasswordRecoveryResult>();
      form.submitResult = release.future;
      await _pump(tester, form);
      await _fill(tester);
      await _pressSave(tester);
      release.complete(PasswordRecoveryResult.samePassword);
      await tester.pump();
      expect(find.text(_en.passwordRecoverySamePassword), findsOneWidget);
      expect(find.text(_en.passwordRecoveryUnavailable), findsNothing);
      expect(find.text(_en.passwordRecoveryUpdateFailed), findsNothing);
      expect(tester.widget<CtaButton>(_save).onPressedAsync, isNotNull);
      form.submitResult = null;
      await _pressSave(tester);
      await tester.pump();
      expect(form.submissions, 2);
      expect(find.text(_en.passwordRecoverySamePassword), findsNothing);
    },
  );

  testWidgets(
    'replacement clears local secrets and cannot publish old success',
    (tester) async {
      final form = RecoveryFormFixture();
      final release = Completer<PasswordRecoveryResult>();
      form.submitResult = release.future;
      final container = await _pump(tester, form);
      await _fill(tester);
      await _pressSave(tester);
      container
          .read(recoveryFixtureOwnerProvider.notifier)
          .replace(RecoveryFormFixture());
      await tester.pump();
      final password = tester.widget<TextFormField>(_field('password'));
      final confirmation = tester.widget<TextFormField>(_field('confirmation'));
      expect(password.controller!.text, isEmpty);
      expect(confirmation.controller!.text, isEmpty);
      release.complete(PasswordRecoveryResult.success);
      await tester.pump();
      expect(find.text(_en.passwordChanged), findsNothing);
      expect(container.read(passwordRecoveryControllerProvider).result, isNull);
    },
  );

  testWidgets(
    'unmounted form keeps admitted completion observed without late feedback',
    (tester) async {
      final form = RecoveryFormFixture();
      final release = Completer<PasswordRecoveryResult>();
      form.submitResult = release.future;
      final observer = _RecoveryDisposalObserver();
      final container = await _pump(tester, form, observer: observer);
      await _fill(tester);
      await _pressSave(tester);
      expect(form.submissions, 1);
      expect(container.read(passwordRecoveryControllerProvider).busy, isTrue);
      await tester.pumpWidget(const SizedBox.shrink());
      // This fixture owns the container exposed by UncontrolledProviderScope.
      // Retire it on unmount, as the app's managed ProviderScope would do.
      container.dispose();
      expect(observer.controllerDisposals, 1);
      var closed = false;
      final closing = form.close().then((_) => closed = true);
      try {
        await tester.pump();
        expect(closed, isFalse);
        expect(form.submissions, 1);
      } finally {
        release.complete(PasswordRecoveryResult.success);
      }
      await closing;
      await tester.pump();
      expect(closed, isTrue);
      expect(find.text(_en.passwordChanged), findsNothing);
      // Actual controller disposal cannot abandon the admitted form operation.
      expect(observer.controllerDisposals, 1);
    },
  );

  testWidgets('keyboard Next reaches confirmation and Done submits once', (
    tester,
  ) async {
    final form = RecoveryFormFixture();
    await _pump(tester, form);
    await tester.enterText(_field('password'), 'fixture-password');
    await tester.testTextInput.receiveAction(TextInputAction.next);
    await tester.pump();
    final focused = tester.widget<EditableText>(
      find.descendant(
        of: _field('confirmation'),
        matching: find.byType(EditableText),
      ),
    );
    expect(focused.focusNode.hasFocus, isTrue);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.pump();
    expect(FocusManager.instance.primaryFocus, isNotNull);
    expect(focused.focusNode.hasFocus, isFalse);
    await tester.enterText(_field('confirmation'), 'fixture-password');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();
    expect(form.submissions, 1);
    await tester.pump();
    // Visibility remains a keyboard action; ordering it after both fields must
    // not remove the accessible Show/Hide control from traversal.
    await tester.tap(_field('password'));
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    expect(focused.focusNode.hasFocus, isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    final semantics = tester.ensureSemantics();
    try {
      expect(
        tester
            .getSemantics(find.bySemanticsLabel(_en.showPassword))
            .flagsCollection
            .isFocused,
        Tristate.isTrue,
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(find.bySemanticsLabel(_en.hidePassword), findsOneWidget);
    } finally {
      semantics.dispose();
    }
  });

  for (final scenario in [
    (false, const Size(390, 844)),
    (true, const Size(1440, 900)),
  ]) {
    final dark = scenario.$1;
    testWidgets(
      'accessible form ${dark ? 'dark' : 'light'} large text reduced motion',
      (tester) async {
        tester.view.physicalSize = scenario.$2;
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final semantics = tester.ensureSemantics();
        try {
          await _pump(
            tester,
            RecoveryFormFixture(),
            dark: dark,
            textScale: 2,
            reducedMotion: true,
          );
          expect(find.bySemanticsLabel(_en.showPassword), findsOneWidget);
          await tester.tap(find.bySemanticsLabel(_en.showPassword));
          await tester.pump();
          expect(find.bySemanticsLabel(_en.hidePassword), findsOneWidget);
          expect(tester.getSize(_close).width, greaterThanOrEqualTo(44));
          expect(tester.getSize(_close).height, greaterThanOrEqualTo(44));
          await tester.ensureVisible(_save);
          expect(tester.getSize(_save).height, greaterThanOrEqualTo(44));
          expect(tester.takeException(), isNull);
        } finally {
          semantics.dispose();
        }
      },
    );
  }
}
