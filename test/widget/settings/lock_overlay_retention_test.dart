// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/app_icons.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/features/settings/presentation/screens/lock_screen.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/security/app_lock_service.dart';
import 'package:unboundchat/shared/widgets/lock_overlay.dart';

class _Svc extends AppLockService {
  _Svc({this.mode = AppLockMode.pin, this.holdBiometrics = false});

  final AppLockMode mode;
  final bool holdBiometrics;
  final biometricResults = <Completer<bool>>[];
  int attempts = 0;
  int biometricPrompts = 0;
  @override
  AppLockState build() => AppLockState(
    settings: AppLockSettings(mode: mode),
    isLocked: true,
    isResolved: true,
    authenticationAvailabilityKnown: true,
    biometricsAvailable: true,
  );
  // These tests own prompt timing/errors; real capability recovery is covered
  // by lock_screen_fallback_test with the real service and platform boundary.
  @override
  Future<bool> recoverUnprotectedBiometricLock() async => false;

  @override
  Future<int> getPinLength() async => 6;
  @override
  Future<bool> unlock({
    String? pin,
    bool biometricAuthenticated = false,
  }) async {
    attempts++;
    if (pin == '123456' || biometricAuthenticated) {
      state = state.copyWith(isLocked: false);
      return true;
    }
    return false;
  }

  @override
  void lock() => state = state.copyWith(isLocked: true);

  @override
  Future<bool> authenticateWithBiometrics() async {
    biometricPrompts++;
    if (holdBiometrics) {
      final result = Completer<bool>();
      biometricResults.add(result);
      return result.future;
    }
    return true;
  }
}

Widget _app(
  _Svc svc,
  GlobalKey boundaryKey, {
  VoidCallback? onChatTap,
  VoidCallback? onUnlock,
  bool reduceMotion = false,
  bool accessibleNavigation = false,
}) => ProviderScope(
  overrides: [appLockServiceProvider.overrideWith(() => svc)],
  child: MaterialApp(
    localizationsDelegates: AppLocalizations.localizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
    theme: AppTheme.light,
    builder: (context, child) => MediaQuery(
      data: MediaQuery.of(context).copyWith(
        disableAnimations: reduceMotion,
        accessibleNavigation: accessibleNavigation,
      ),
      child: child!,
    ),
    home: Consumer(
      builder: (context, ref, _) => RepaintBoundary(
        key: boundaryKey,
        child: LockOverlay(
          locked: ref.watch(isAppLockedProvider),
          lock: (_) => LockScreen(onUnlock: onUnlock ?? () {}),
          child: ColoredBox(
            color: Colors.red,
            child: Center(
              child: TextButton(
                onPressed: onChatTap ?? () {},
                child: const Text('private chat'),
              ),
            ),
          ),
        ),
      ),
    ),
  ),
);

Future<void> _enter(WidgetTester tester) async {
  for (final d in '123456'.split('')) {
    await tester.tap(find.text(d));
    await tester.pump();
  }
}

Future<bool> _redAtCorners(WidgetTester tester, GlobalKey key) async {
  final boundary =
      key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  final res = await tester.runAsync(() async {
    final image = await boundary.toImage();
    final px = (await image.toByteData(format: ui.ImageByteFormat.rawRgba))!;
    var red = false;
    for (final (x, y) in [(8, 8), (image.width - 8, image.height - 8)]) {
      final o = (y * image.width + x) * 4;
      if (px.getUint8(o) > 200 &&
          px.getUint8(o + 1) < 60 &&
          px.getUint8(o + 2) < 60) {
        red = true;
      }
    }
    image.dispose();
    return red;
  });
  return res!;
}

void main() {
  for (final mode in [AppLockMode.pin, AppLockMode.biometric]) {
    for (final policy in ['normal', 'reduced', 'accessible']) {
      testWidgets('$mode $policy chat takes input within 150ms of success', (
        tester,
      ) async {
        final svc = _Svc(mode: mode, holdBiometrics: true);
        final key = GlobalKey();
        var taps = 0;
        var unlocks = 0;
        await tester.pumpWidget(
          _app(
            svc,
            key,
            onChatTap: () => taps++,
            onUnlock: () => unlocks++,
            reduceMotion: policy == 'reduced',
            accessibleNavigation: policy == 'accessible',
          ),
        );
        await tester.pump();
        await tester.tap(find.text('private chat'), warnIfMissed: false);
        expect(taps, 0);
        expect(await _redAtCorners(tester, key), isFalse);
        if (mode == AppLockMode.pin) {
          await _enter(tester);
        } else {
          // The OS prompt may take any length of time; time only its success.
          await tester.pump(const Duration(seconds: 2));
          expect(svc.attempts, 0);
          svc.biometricResults.single.complete(true);
          await tester.pump();
        }
        expect(svc.attempts, 1);
        if (policy == 'normal') {
          await tester.pump(const Duration(milliseconds: 60));
          expect(await _redAtCorners(tester, key), isFalse);
          await tester.tap(find.text('private chat'), warnIfMissed: false);
          expect(taps, 0);
          await tester.pump(const Duration(milliseconds: 90));
        }
        await tester.pump();
        expect(find.byType(LockScreen), findsNothing);
        await tester.tap(find.text('private chat'));
        expect(taps, 1, reason: 'chat must take input by 150ms after success');
        expect(unlocks, 1);
        await tester.pump(const Duration(seconds: 3));
        expect(unlocks, 1);
      });
    }
  }

  testWidgets(
    'declined fingerprint stays covered and manual retry exits fast',
    (tester) async {
      final svc = _Svc(mode: AppLockMode.biometric, holdBiometrics: true);
      final key = GlobalKey();
      var taps = 0;
      await tester.pumpWidget(_app(svc, key, onChatTap: () => taps++));
      await tester.pump();
      svc.biometricResults.single.complete(false);
      await tester.pump();
      await tester.pump(const Duration(seconds: 2));
      expect(svc.attempts, 0);
      expect(await _redAtCorners(tester, key), isFalse);
      await tester.tap(find.text('private chat'), warnIfMissed: false);
      expect(taps, 0);

      await tester.tap(find.byIcon(AppIcons.fingerprint));
      await tester.pump();
      expect(svc.biometricPrompts, 2);
      svc.biometricResults.last.complete(true);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 150));
      await tester.pump();
      expect(find.byType(LockScreen), findsNothing);
      await tester.tap(find.text('private chat'));
      expect(taps, 1);
      await tester.pump(const Duration(seconds: 3));
    },
  );

  testWidgets('verified unlock keeps its cover until the exit completes', (
    tester,
  ) async {
    var locked = true;
    var taps = 0;
    final focusNode = FocusNode();
    addTearDown(focusNode.dispose);
    VoidCallback? release;
    await tester.pumpWidget(
      MaterialApp(
        home: StatefulBuilder(
          builder: (context, setState) => LockOverlay(
            locked: locked,
            child: Align(
              alignment: Alignment.topLeft,
              child: TextButton(
                focusNode: focusNode,
                onPressed: () => taps++,
                child: const Text('private content'),
              ),
            ),
            lock: (context) => Material(
              child: Center(
                child: TextButton(
                  onPressed: () {
                    release = LockOverlay.retain(context);
                    setState(() => locked = false);
                  },
                  child: const Text('finish unlock'),
                ),
              ),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('finish unlock'));
    await tester.pump();
    expect(find.text('finish unlock'), findsOneWidget);
    expect(find.text('private content'), findsOneWidget);
    final semantics = tester.ensureSemantics();
    expect(find.bySemanticsLabel('private content'), findsNothing);
    expect(tester.getSemantics(find.text('private content')).label, isEmpty);
    await tester.tap(find.text('private content'), warnIfMissed: false);
    expect(taps, 0);
    focusNode.requestFocus();
    await tester.pump();
    expect(focusNode.hasFocus, isFalse);

    release!();
    release!();
    await tester.pump();
    expect(find.text('finish unlock'), findsNothing);
    semantics.dispose();
  });

  testWidgets('retain outside an overlay is a no-op', (tester) async {
    late VoidCallback release;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) {
            release = LockOverlay.retain(context);
            return const Text('open');
          },
        ),
      ),
    );
    release();
    release();
    expect(find.text('open'), findsOneWidget);
  });

  testWidgets('content hidden during the exit animation', (tester) async {
    final svc = _Svc();
    final key = GlobalKey();
    await tester.pumpWidget(_app(svc, key));
    await tester.pump();
    await _enter(tester);
    for (final ms in [60, 59]) {
      await tester.pump(Duration(milliseconds: ms));
      expect(await _redAtCorners(tester, key), isFalse, reason: 'at +$ms');
      expect(find.text('Enter your PIN'), findsOneWidget);
    }
    await tester.pump(const Duration(milliseconds: 1));
    await tester.pump();
    expect(
      find.text('Enter your PIN'),
      findsNothing,
      reason: 'overlay released',
    );
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('relock during the exit animation can still be unlocked', (
    tester,
  ) async {
    final svc = _Svc();
    final key = GlobalKey();
    var unlocks = 0;
    await tester.pumpWidget(_app(svc, key, onUnlock: () => unlocks++));
    await tester.pump();
    await _enter(tester);
    expect(svc.attempts, 1);
    await tester.pump(const Duration(milliseconds: 60));
    // App backgrounded and resumed with "Immediately" delay -> relock.
    svc.lock();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 90));
    expect(unlocks, 0, reason: 'the cancelled exit must not finish unlock');
    expect(await _redAtCorners(tester, key), isFalse);
    expect(
      find.text('Enter your PIN'),
      findsOneWidget,
      reason: 'lock surface shown',
    );
    // Try to unlock again.
    await _enter(tester);
    expect(
      svc.attempts,
      2,
      reason: 'PIN pad must accept a new attempt after relock',
    );
    await tester.pump(const Duration(milliseconds: 150));
    await tester.pump();
    expect(find.byType(LockScreen), findsNothing);
    expect(unlocks, 1);
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('relock during biometric exit starts a fresh prompt', (
    tester,
  ) async {
    final svc = _Svc(mode: AppLockMode.biometric, holdBiometrics: true);
    final key = GlobalKey();
    var unlocks = 0;
    var taps = 0;
    await tester.pumpWidget(
      _app(svc, key, onUnlock: () => unlocks++, onChatTap: () => taps++),
    );
    await tester.pump();
    expect(svc.biometricPrompts, 1);
    svc.biometricResults.first.complete(true);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 60));
    svc.lock();
    await tester.pump();
    await tester.pump();
    expect(svc.biometricPrompts, 2);
    await tester.pump(const Duration(milliseconds: 90));
    expect(unlocks, 0);
    expect(await _redAtCorners(tester, key), isFalse);
    await tester.tap(find.text('private chat'), warnIfMissed: false);
    expect(taps, 0);
    svc.biometricResults.last.complete(true);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 150));
    await tester.pump();
    expect(find.byType(LockScreen), findsNothing);
    await tester.tap(find.text('private chat'));
    expect(taps, 1);
    expect(unlocks, 1);
    await tester.pump(const Duration(seconds: 3));
  });
}
