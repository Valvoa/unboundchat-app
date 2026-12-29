// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/features/chat/presentation/widgets/audio_message_placeholder.dart';
import 'package:unboundchat/features/chat/presentation/widgets/audio_message_player.dart';
import 'package:unboundchat/services/audio/audio_backend_gate.dart';

import '../../helpers/test_app.dart';

class _File extends Mock implements File {}

void main() {
  // Each test gets its own gate that answers "yes" without the native runner.
  late AudioBackendGate backendReady;
  setUp(() async {
    backendReady = AudioBackendGate(probe: () async => true);
    await initTestPreferences();
  });

  Future<void> show(
    WidgetTester tester,
    String path, {
    bool autoPlay = false,
    VoidCallback? onSourceReleased,
  }) => tester.pumpWidget(
    createTestApp(
      overrides: [audioBackendGateProvider.overrideWithValue(backendReady)],
      child: Scaffold(
        body: AudioMessagePlayer(
          filePath: path,
          autoPlay: autoPlay,
          onSourceReleased: onSourceReleased,
        ),
      ),
    ),
  );

  testWidgets('a new source clears the previous missing-file error', (
    tester,
  ) async {
    final file = _File();
    when(() => file.exists()).thenAnswer((_) async => false);
    await IOOverrides.runZoned(() async {
      await show(tester, '/missing.m4a', autoPlay: true);
      await tester.pump();
      expect(find.text('Unable to play audio'), findsOneWidget);

      await show(tester, '/replacement.m4a');
      expect(find.text('Unable to play audio'), findsNothing);
      expect(find.byType(AudioMessagePlaceholder), findsOneWidget);
    }, createFile: (_) => file);
  });

  testWidgets('late initialization cannot change the replacement source', (
    tester,
  ) async {
    final exists = Completer<bool>();
    final file = _File();
    when(() => file.exists()).thenAnswer((_) => exists.future);
    await IOOverrides.runZoned(() async {
      await show(tester, '/old.m4a', autoPlay: true);
      await tester.pump();
      expect(find.byType(CircularProgressIndicator), findsOneWidget);

      await show(tester, '/replacement.m4a');
      exists.complete(false);
      await tester.pump();
      expect(find.text('Unable to play audio'), findsNothing);
      expect(find.byType(AudioMessagePlaceholder), findsOneWidget);
    }, createFile: (_) => file);
  });

  testWidgets(
    'replacement releases the old player and autoplays a new player',
    (tester) async {
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      const playerChannel = MethodChannel('xyz.luan/audioplayers');
      const globalChannel = MethodChannel('xyz.luan/audioplayers.global');
      const globalEvents = MethodChannel('xyz.luan/audioplayers.global/events');
      final sources = <String, String>{};
      final resumed = <String>[];
      final disposed = <String>[];
      final playerIds = <String>[];
      final oldDuration = Completer<int>();
      var oldReleased = 0;
      var newReleased = 0;
      messenger.setMockMethodCallHandler(globalChannel, (_) async => null);
      messenger.setMockMethodCallHandler(globalEvents, (_) async => null);
      messenger.setMockMethodCallHandler(playerChannel, (call) async {
        final args = call.arguments as Map;
        final id = args['playerId'] as String;
        switch (call.method) {
          case 'create':
            playerIds.add(id);
            messenger.setMockMethodCallHandler(
              MethodChannel('xyz.luan/audioplayers/events/$id'),
              (_) async => null,
            );
          case 'setSourceUrl':
            sources[id] = args['url'] as String;
            await messenger.handlePlatformMessage(
              'xyz.luan/audioplayers/events/$id',
              const StandardMethodCodec().encodeSuccessEnvelope({
                'event': 'audio.onPrepared',
                'value': true,
              }),
              (_) {},
            );
          case 'getDuration':
            if (id == playerIds.first) return oldDuration.future;
            return 5000;
          case 'resume':
            resumed.add(id);
          case 'dispose':
            disposed.add(id);
        }
        return null;
      });
      addTearDown(() {
        messenger.setMockMethodCallHandler(playerChannel, null);
        messenger.setMockMethodCallHandler(globalChannel, null);
        messenger.setMockMethodCallHandler(globalEvents, null);
        for (final id in playerIds) {
          messenger.setMockMethodCallHandler(
            MethodChannel('xyz.luan/audioplayers/events/$id'),
            null,
          );
        }
      });
      final file = _File();
      when(() => file.exists()).thenAnswer((_) async => true);
      when(() => file.length()).thenAnswer((_) async => 100);
      Future<void> settle() async {
        for (var i = 0; i < 20; i++) {
          await tester.pump(const Duration(milliseconds: 1));
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 1)),
          );
        }
      }

      await IOOverrides.runZoned(() async {
        await show(
          tester,
          '/old.m4a',
          autoPlay: true,
          onSourceReleased: () => oldReleased++,
        );
        await settle();
        expect(sources.values, ['/old.m4a']);
        await show(
          tester,
          '/new.m4a',
          autoPlay: true,
          onSourceReleased: () => newReleased++,
        );
        await settle();
        expect(sources.values, ['/old.m4a', '/new.m4a']);
        expect(resumed, [playerIds.last]);
        expect(oldReleased, 0, reason: 'native work still owns the old source');
        expect(disposed, isEmpty);

        oldDuration.complete(99000);
        await settle();
        expect(disposed, [playerIds.first]);
        expect(oldReleased, 1);
        expect(newReleased, 0);
        expect(resumed, [playerIds.last]);
        expect(find.text('1:39'), findsNothing);
        expect(find.text('0:05'), findsOneWidget);

        // Rebuilding the same source keeps its player alive.
        await show(tester, '/new.m4a', onSourceReleased: () => newReleased++);
        await settle();
        expect(playerIds, hasLength(2));
        await tester.pumpWidget(const SizedBox());
        await settle();
        expect(newReleased, 1);
        expect(disposed, playerIds);
      }, createFile: (_) => file);
    },
  );
}
