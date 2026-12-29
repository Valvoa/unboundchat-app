// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/features/chat/presentation/widgets/audio_message_placeholder.dart';
import 'package:unboundchat/features/chat/presentation/widgets/audio_message_player.dart';

import '../../helpers/silent_error_log_capture.dart';
import '../../helpers/test_app.dart';

class _File extends Mock implements File {}

// On Linux the audioplayers plugin aborts the whole app
// when GStreamer cannot build playbin. A voice message must ask the runner
// first and, on "no", build no player and show the existing failure state.
void main() {
  setUp(initTestPreferences);

  testWidgets(
    'tapping a voice message with no audio backend builds no player',
    (tester) async {
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      const desktop = MethodChannel('com.marko.unboundchat/desktop');
      const playerChannel = MethodChannel('xyz.luan/audioplayers');
      const globalChannel = MethodChannel('xyz.luan/audioplayers.global');
      const globalEvents = MethodChannel('xyz.luan/audioplayers.global/events');
      final playerCalls = <String>[];
      final probes = <String>[];
      messenger.setMockMethodCallHandler(desktop, (call) async {
        probes.add(call.method);
        if (call.method != 'audioBackendAvailable') {
          throw MissingPluginException(call.method);
        }
        return false;
      });
      messenger.setMockMethodCallHandler(globalChannel, (_) async => null);
      messenger.setMockMethodCallHandler(globalEvents, (_) async => null);
      messenger.setMockMethodCallHandler(playerChannel, (call) async {
        playerCalls.add(call.method);
        return null;
      });
      final log = SilentErrorLogCapture()..install();
      addTearDown(() {
        log.clear();
        messenger.setMockMethodCallHandler(desktop, null);
        messenger.setMockMethodCallHandler(playerChannel, null);
        messenger.setMockMethodCallHandler(globalChannel, null);
        messenger.setMockMethodCallHandler(globalEvents, null);
      });
      final file = _File();
      when(() => file.exists()).thenAnswer((_) async => true);
      when(() => file.length()).thenAnswer((_) async => 100);

      await IOOverrides.runZoned(() async {
        await tester.pumpWidget(
          createTestApp(
            overrides: const [],
            child: const Scaffold(
              body: AudioMessagePlayer(filePath: '/synthetic/voice.m4a'),
            ),
          ),
        );
        await tester.tap(find.byType(AudioPlayButtonSemantics));
        for (var i = 0; i < 20; i++) {
          await tester.pump(const Duration(milliseconds: 1));
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 1)),
          );
        }
      }, createFile: (_) => file);

      expect(playerCalls, isEmpty, reason: 'no audioplayers call at all');
      expect(probes, ['audioBackendAvailable']);
      expect(find.text('Unable to play audio'), findsOneWidget);
      final unavailable = log.lines
          .where((line) => line.contains('event=ui.audio_backend.degraded'))
          .toList();
      expect(unavailable, hasLength(1));
      expect(unavailable.single, contains('reason=playbin_missing'));
    },
    skip: !Platform.isLinux,
  );
}
