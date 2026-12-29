// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/features/chat/presentation/widgets/audio_message_player.dart';
import 'package:unboundchat/services/audio/audio_backend_gate.dart';

import '../../helpers/test_app.dart';

class _File extends Mock implements File {}

void main() {
  setUp(initTestPreferences);
  testWidgets('source hook waits for late native load and real disposal', (
    tester,
  ) async {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const playerChannel = MethodChannel('xyz.luan/audioplayers');
    const globalChannel = MethodChannel('xyz.luan/audioplayers.global');
    const globalEvents = MethodChannel('xyz.luan/audioplayers.global/events');
    final load = Completer<void>();
    final dispose = Completer<void>();
    String? playerId;
    final calls = <String>[];
    var loading = false;
    var disposing = false;
    var released = false;
    messenger.setMockMethodCallHandler(globalChannel, (_) async => null);
    messenger.setMockMethodCallHandler(globalEvents, (_) async => null);
    messenger.setMockMethodCallHandler(playerChannel, (call) async {
      calls.add(call.method);
      final args = call.arguments as Map;
      if (call.method == 'create') {
        playerId = args['playerId'] as String;
        messenger.setMockMethodCallHandler(
          MethodChannel('xyz.luan/audioplayers/events/$playerId'),
          (_) async => null,
        );
      } else if (call.method == 'setSourceUrl') {
        loading = true;
        await load.future;
        unawaited(
          messenger.handlePlatformMessage(
            'xyz.luan/audioplayers/events/$playerId',
            const StandardMethodCodec().encodeSuccessEnvelope({
              'event': 'audio.onPrepared',
              'value': true,
            }),
            (_) {},
          ),
        );
      } else if (call.method == 'dispose') {
        disposing = true;
        await dispose.future;
      } else if (call.method == 'getDuration' ||
          call.method == 'getCurrentPosition') {
        return 1000;
      }
      return null;
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(playerChannel, null);
      messenger.setMockMethodCallHandler(globalChannel, null);
      messenger.setMockMethodCallHandler(globalEvents, null);
      if (playerId != null) {
        messenger.setMockMethodCallHandler(
          MethodChannel('xyz.luan/audioplayers/events/$playerId'),
          null,
        );
      }
    });
    final file = _File();
    when(() => file.exists()).thenAnswer((_) async => true);
    when(() => file.length()).thenAnswer((_) async => 100);
    await IOOverrides.runZoned(() async {
      await tester.pumpWidget(
        createTestApp(
          // This test's own gate answers "yes" without the native runner.
          overrides: [
            audioBackendGateProvider.overrideWithValue(
              AudioBackendGate(probe: () async => true),
            ),
          ],
          child: Scaffold(
            body: AudioMessagePlayer(
              filePath: '/synthetic/voice.wav',
              autoPlay: true,
              onSourceReleased: () {
                released = true;
              },
            ),
          ),
        ),
      );
      for (var i = 0; i < 100 && !loading; i++) {
        await tester.pump(const Duration(milliseconds: 1));
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 1)),
        );
      }
      expect(loading, isTrue);
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
      expect(released, isFalse);
      expect(disposing, isFalse);
      load.complete();
      for (var i = 0; i < 100 && !disposing; i++) {
        await tester.pump(const Duration(milliseconds: 1));
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 1)),
        );
      }
      expect(disposing, isTrue, reason: calls.join(", "));
      expect(released, isFalse);
      dispose.complete();
      await tester.pump();
      await tester.pump();
      expect(released, isTrue);
      expect(tester.takeException(), isNull);
    }, createFile: (_) => file);
  });
}
