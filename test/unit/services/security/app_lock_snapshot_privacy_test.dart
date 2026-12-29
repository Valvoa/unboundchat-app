// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/security/app_lock_snapshot_privacy.dart';

const _channel = MethodChannel('com.marko.unboundchat/snapshot_privacy');
const _codec = StandardMethodCodec();

Future<Object?> _challenge(String scene, String nonce) {
  final result = Completer<Object?>();
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .handlePlatformMessage(
        _channel.name,
        _codec.encodeMethodCall(
          MethodCall('frameReady', {'sceneId': scene, 'nonce': nonce}),
        ),
        (reply) {
          try {
            result.complete(
              reply == null ? null : _codec.decodeEnvelope(reply),
            );
          } catch (error, stack) {
            result.completeError(error, stack);
          }
        },
      );
  return result.future;
}

class _Fixture {
  _Fixture() {
    bridge = AppLockSnapshotPrivacyBridge(
      isResolved: () => resolved,
      currentState: () => state,
      waitForFrame: () {
        final frame = Completer<void>();
        frames.add(frame);
        return frame.future;
      },
      reportUnavailable: (error) {
        unavailable++;
        unavailableError = error;
      },
    );
    bridge.start();
  }
  bool resolved = true;
  Object state = Object();
  int unavailable = 0;
  Object? unavailableError;
  final frames = <Completer<void>>[];
  late final AppLockSnapshotPrivacyBridge bridge;
}

Future<void> _flush() => Future<void>.delayed(Duration.zero);

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    binding.defaultBinaryMessenger.setMockMethodCallHandler(
      _channel,
      (_) async => null,
    );
  });
  tearDown(
    () =>
        binding.defaultBinaryMessenger.setMockMethodCallHandler(_channel, null),
  );

  test('failed native handshake reports its cause once to the owner', () async {
    binding.defaultBinaryMessenger.setMockMethodCallHandler(
      _channel,
      (_) async => throw PlatformException(
        code: 'bridge_unavailable',
        message: 'Synthetic private native detail',
      ),
    );
    final f = _Fixture();
    addTearDown(f.bridge.dispose);
    await _flush();
    expect(f.unavailable, 1);
    expect(
      f.unavailableError,
      isA<PlatformException>().having(
        (error) => error.code,
        'native failure code',
        'bridge_unavailable',
      ),
    );
    expect(f.frames, isEmpty);
  });

  test(
    'startup settings must resolve and render before acknowledgement',
    () async {
      final f = _Fixture()..resolved = false;
      addTearDown(f.bridge.dispose);
      var done = false;
      final pending = _challenge('scene-a', 'nonce-a').then((value) {
        done = true;
        return value;
      });
      await _flush();
      expect(f.frames, isEmpty);
      expect(done, isFalse);
      f.resolved = true;
      f.state = Object();
      f.bridge.settingsChanged();
      await _flush();
      expect(done, isFalse);
      f.frames.single.complete();
      expect(await pending, {'sceneId': 'scene-a', 'nonce': 'nonce-a'});
    },
  );

  test('a changed lock state needs its own rendered frame', () async {
    final f = _Fixture();
    addTearDown(f.bridge.dispose);
    var done = false;
    final pending = _challenge('scene-a', 'nonce-a').then((value) {
      done = true;
      return value;
    });
    await _flush();
    f.state = Object();
    f.frames.first.complete();
    await _flush();
    expect(done, isFalse);
    expect(f.frames, hasLength(2));
    f.frames.last.complete();
    expect(await pending, {'sceneId': 'scene-a', 'nonce': 'nonce-a'});
  });

  test(
    'inactive cancellation settles before an old frame or its late error',
    () async {
      final f = _Fixture();
      addTearDown(f.bridge.dispose);
      final pending = _challenge('scene-a', 'nonce-a');
      await _flush();
      binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      expect(await pending, isNull);
      f.frames.single.completeError(
        StateError('Synthetic stale frame failure'),
      );
      await _flush();
    },
  );

  test(
    'resumed background resumed ABA cannot acknowledge an old challenge',
    () async {
      final f = _Fixture();
      addTearDown(f.bridge.dispose);
      final old = _challenge('scene-a', 'old');
      await _flush();
      binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      expect(await old, isNull);
      final current = _challenge('scene-a', 'new');
      await _flush();
      f.frames.first.complete();
      f.frames.last.complete();
      expect(await current, {'sceneId': 'scene-a', 'nonce': 'new'});
    },
  );

  test(
    'a sibling scene signal is not a rendered-frame acknowledgement',
    () async {
      final f = _Fixture();
      addTearDown(f.bridge.dispose);
      var doneA = false;
      var doneB = false;
      final a = _challenge('scene-a', 'a').then((value) {
        doneA = true;
        return value;
      });
      await _flush();
      final b = _challenge('scene-b', 'b').then((value) {
        doneB = true;
        return value;
      });
      await _flush();
      expect(doneA, isFalse);
      expect(doneB, isFalse);
      // Starting B woke A's state wait, but neither can bypass the real frame.
      for (final frame in f.frames) {
        if (!frame.isCompleted) frame.complete();
      }
      expect(await a, {'sceneId': 'scene-a', 'nonce': 'a'});
      expect(await b, {'sceneId': 'scene-b', 'nonce': 'b'});
    },
  );

  test(
    'same-scene replacement settles old request and keeps the new nonce',
    () async {
      final f = _Fixture();
      addTearDown(f.bridge.dispose);
      final old = _challenge('scene-a', 'old');
      await _flush();
      final current = _challenge('scene-a', 'new');
      await _flush();
      expect(await old, isNull);
      f.frames.last.complete();
      expect(await current, {'sceneId': 'scene-a', 'nonce': 'new'});
      f.frames.first.complete();
    },
  );

  test(
    'reconstructed bridge fences old replies and old disposal preserves successor',
    () async {
      final old = _Fixture();
      final pending = _challenge('scene-a', 'old');
      await _flush();
      final current = _Fixture();
      addTearDown(current.bridge.dispose);
      expect(await pending, isNull);
      old.bridge.dispose();
      final next = _challenge('scene-a', 'new');
      await _flush();
      current.frames.single.complete();
      expect(await next, {'sceneId': 'scene-a', 'nonce': 'new'});
      old.frames.single.complete();
    },
  );

  test('disposal refuses held frames before they complete', () async {
    final f = _Fixture();
    final pending = _challenge('scene-a', 'nonce-a');
    await _flush();
    f.bridge.dispose();
    expect(await pending, isNull);
    f.frames.single.complete();
  });

  test('invalid challenge is refused before a frame', () async {
    final f = _Fixture();
    addTearDown(f.bridge.dispose);
    await expectLater(
      _challenge('', 'nonce'),
      throwsA(isA<PlatformException>()),
    );
    expect(f.frames, isEmpty);
  });

  testWidgets(
    'production frame wait acknowledges after the current widget frame',
    (tester) async {
      final state = Object();
      final bridge = AppLockSnapshotPrivacyBridge(
        isResolved: () => true,
        currentState: () => state,
        reportUnavailable: (error) =>
            fail('Native bridge unexpectedly unavailable'),
      )..start();
      addTearDown(bridge.dispose);
      await tester.pumpWidget(
        const Directionality(
          textDirection: TextDirection.ltr,
          child: Text('Synthetic lock frame'),
        ),
      );
      var done = false;
      final pending = _challenge('scene-a', 'nonce-a').then((value) {
        done = true;
        return value;
      });
      await tester.idle();
      expect(done, isFalse);
      await tester.pump();
      expect(find.text('Synthetic lock frame'), findsOneWidget);
      expect(await pending, {'sceneId': 'scene-a', 'nonce': 'nonce-a'});
    },
  );
}
