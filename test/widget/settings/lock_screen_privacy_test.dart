// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/settings/presentation/screens/lock_screen.dart';
import 'package:unboundchat/services/security/app_lock_service.dart';
import 'package:unboundchat/shared/widgets/lock_overlay.dart';

import '../../helpers/test_app.dart';

class _BiometricLock extends AppLockService {
  _BiometricLock(this.onAuthenticate);

  final VoidCallback onAuthenticate;

  @override
  AppLockState build() => const AppLockState(
    settings: AppLockSettings(mode: AppLockMode.biometric),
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
  Future<int> getPinLength() async => 4;

  @override
  Future<bool> authenticateWithBiometrics() {
    onAuthenticate();
    return Completer<bool>().future;
  }
}

class _PaintProbe extends SingleChildRenderObjectWidget {
  const _PaintProbe({required this.onPaint, required super.child});

  final VoidCallback onPaint;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _ProbeRenderBox(onPaint);
}

class _ProbeRenderBox extends RenderProxyBox {
  _ProbeRenderBox(this.onPaint);

  final VoidCallback onPaint;

  @override
  void paint(PaintingContext context, Offset offset) {
    onPaint();
    super.paint(context, offset);
  }
}

void main() {
  testWidgets('fingerprint prompt starts after the lock cover paints', (
    tester,
  ) async {
    var lockPainted = false;
    var promptCalls = 0;
    var promptStartedBeforePaint = false;
    final coverKey = GlobalKey();

    await tester.pumpWidget(
      createTestApp(
        overrides: [
          appLockServiceProvider.overrideWith(
            () => _BiometricLock(() {
              promptCalls++;
              promptStartedBeforePaint = !lockPainted;
            }),
          ),
        ],
        child: RepaintBoundary(
          key: coverKey,
          child: LockOverlay(
            locked: true,
            lock: (_) => _PaintProbe(
              onPaint: () => lockPainted = true,
              child: LockScreen(onUnlock: () {}),
            ),
            child: const ColoredBox(
              color: Colors.red,
              child: Center(child: Text('private chat')),
            ),
          ),
        ),
      ),
    );

    await tester.pump();
    expect(promptCalls, 1);
    expect(
      promptStartedBeforePaint,
      isFalse,
      reason: 'Android shows the last chat frame behind an early prompt',
    );

    final boundary =
        coverKey.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    final (image, pixels) = (await tester.runAsync(() async {
      final image = await boundary.toImage();
      final pixels = (await image.toByteData(
        format: ui.ImageByteFormat.rawRgba,
      ))!;
      return (image, pixels);
    }))!;
    for (final (x, y) in [
      (8, 8),
      (image.width - 8, 8),
      (8, image.height - 8),
      (image.width - 8, image.height - 8),
    ]) {
      final offset = (y * image.width + x) * 4;
      expect(
        [
          pixels.getUint8(offset),
          pixels.getUint8(offset + 1),
          pixels.getUint8(offset + 2),
        ],
        isNot([255, 0, 0]),
        reason: 'chat color must not show through the lock cover',
      );
    }
    image.dispose();
  });
}
