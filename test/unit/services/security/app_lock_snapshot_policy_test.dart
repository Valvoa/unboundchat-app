// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/services/security/app_lock_service.dart';

const _privacy = MethodChannel('com.marko.unboundchat/snapshot_privacy');
const _storage = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
const _codec = StandardMethodCodec();

Future<Object?> _challenge(String nonce) {
  final result = Completer<Object?>();
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .handlePlatformMessage(
        _privacy.name,
        _codec.encodeMethodCall(
          MethodCall('frameReady', {
            'sceneId': 'synthetic-scene',
            'nonce': nonce,
          }),
        ),
        (reply) => result.complete(
          reply == null ? null : _codec.decodeEnvelope(reply),
        ),
      );
  return result.future.timeout(const Duration(seconds: 2));
}

Future<void> _flush() => Future<void>.delayed(Duration.zero);

class _PolicyFixture {
  _PolicyFixture() {
    container = ProviderContainer(
      overrides: [
        appLockServiceProvider.overrideWith(
          () => AppLockService(
            snapshotPrivacyChannel: _privacy,
            waitForPrivacyFrame: () {
              final frame = Completer<void>();
              frames.add(frame);
              return frame.future;
            },
          ),
        ),
      ],
    );
    service = container.read(appLockServiceProvider.notifier);
    addTearDown(container.dispose);
  }

  late final ProviderContainer container;
  late final AppLockService service;
  final frames = <Completer<void>>[];

  Future<void> resolved() async {
    await (() async {
      while (!container.read(appLockServiceProvider).isResolved) {
        await _flush();
      }
    })().timeout(const Duration(seconds: 2));
  }

  Future<void> enabledUnlocked({Duration delay = Duration.zero}) async {
    await resolved();
    await service.setMode(AppLockMode.biometric);
    await service.setLockDelay(delay);
    expect(await service.unlock(biometricAuthenticated: true), isTrue);
  }

  Future<void> renderAcknowledgement(String nonce) async {
    var acknowledged = false;
    final response = _challenge(nonce).then((value) {
      acknowledged = true;
      return value;
    });
    await _flush();
    expect(acknowledged, isFalse);
    frames.last.complete();
    expect(await response, {'sceneId': 'synthetic-scene', 'nonce': nonce});
  }
}

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  Completer<void>? storageGate;
  setUp(() {
    storageGate = null;
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    SharedPreferences.setMockInitialValues({});
    binding.defaultBinaryMessenger.setMockMethodCallHandler(
      _privacy,
      (_) async => null,
    );
    binding.defaultBinaryMessenger.setMockMethodCallHandler(_storage, (
      _,
    ) async {
      await storageGate?.future;
      return null;
    });
  });
  tearDown(() {
    binding.defaultBinaryMessenger.setMockMethodCallHandler(_privacy, null);
    binding.defaultBinaryMessenger.setMockMethodCallHandler(_storage, null);
  });

  test(
    'real provider keeps startup covered through held settings and frame',
    () async {
      storageGate = Completer<void>();
      final f = _PolicyFixture();
      var done = false;
      final response = _challenge('startup').then((value) {
        done = true;
        return value;
      });
      await _flush();
      expect(f.container.read(appLockServiceProvider).isResolved, isFalse);
      expect(f.frames, isEmpty);
      expect(done, isFalse);
      storageGate!.complete();
      await f.resolved();
      await _flush();
      expect(done, isFalse);
      f.frames.single.complete();
      expect(await response, {
        'sceneId': 'synthetic-scene',
        'nonce': 'startup',
      });
    },
  );

  test(
    'real lifecycle reconciles zero-delay lock before rendered acknowledgement',
    () async {
      final f = _PolicyFixture();
      await f.enabledUnlocked();
      binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      expect(f.service.isLocked, isTrue);
      await f.renderAcknowledgement('locked');
      expect(f.service.isLocked, isTrue);
    },
  );

  test('lock delay never replaces current snapshot frame admission', () async {
    final f = _PolicyFixture();
    await f.enabledUnlocked(delay: const Duration(seconds: 60));
    binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    expect(f.service.isLocked, isFalse);
    await f.renderAcknowledgement('delayed');
    expect(f.service.isLocked, isFalse);
  });

  test(
    'picker and biometric return preserve unlock with their own current frame',
    () async {
      final f = _PolicyFixture();
      await f.enabledUnlocked();
      await f.service.runTrustedPlatformInteraction(() async {
        binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
        binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        expect(f.service.isLocked, isFalse);
        await f.renderAcknowledgement('picker');
      });
      f.service.beginBiometricPromptForTest();
      binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      expect(f.service.isLocked, isFalse);
      await f.renderAcknowledgement('biometric');
      binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      expect(f.service.isLocked, isTrue);
      await f.renderAcknowledgement('later-background');
    },
  );
}
