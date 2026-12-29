// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/features/chat/presentation/widgets/audio_message_placeholder.dart';
import 'package:unboundchat/features/chat/presentation/widgets/attachments_grid.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/services/audio/audio_backend_gate.dart';

import '../../helpers/test_app.dart';

class _File extends Mock implements File {}

List<SemanticsNode> _allNodes(WidgetTester tester) {
  final nodes = <SemanticsNode>[];
  bool visit(SemanticsNode node) {
    nodes.add(node);
    node.visitChildren(visit);
    return true;
  }

  for (final view in tester.binding.renderViews) {
    visit(view.owner!.semanticsOwner!.rootSemanticsNode!);
  }
  return nodes;
}

void main() {
  setUp(initTestPreferences);

  testWidgets(
    'ordinary attachment exposes playback, seek and source retirement',
    (tester) async {
      final semantics = tester.ensureSemantics();
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      const playerChannel = MethodChannel('xyz.luan/audioplayers');
      const globalChannel = MethodChannel('xyz.luan/audioplayers.global');
      const globalEvents = MethodChannel('xyz.luan/audioplayers.global/events');
      String? playerId;
      var position = 0;
      var resumed = false;
      Completer<void>? seek;
      final sources = <String>[];
      final disposed = <String>[];
      final playerIds = <String>[];
      void event(Map<String, Object> payload) => unawaited(
        messenger.handlePlatformMessage(
          'xyz.luan/audioplayers/events/$playerId',
          const StandardMethodCodec().encodeSuccessEnvelope(payload),
          (_) {},
        ),
      );
      messenger.setMockMethodCallHandler(globalChannel, (_) async => null);
      messenger.setMockMethodCallHandler(globalEvents, (_) async => null);
      messenger.setMockMethodCallHandler(playerChannel, (call) async {
        final args = call.arguments as Map;
        switch (call.method) {
          case 'create':
            playerId = args['playerId'] as String;
            playerIds.add(playerId!);
            messenger.setMockMethodCallHandler(
              MethodChannel('xyz.luan/audioplayers/events/$playerId'),
              (_) async => null,
            );
          case 'setSourceUrl':
            sources.add(args['url'] as String);
            event({'event': 'audio.onPrepared', 'value': true});
          case 'getDuration':
            return 2880;
          case 'getCurrentPosition':
            return position;
          case 'resume':
            resumed = true;
          case 'seek':
            await seek?.future;
            event({'event': 'audio.onSeekComplete'});
            return null;
          case 'dispose':
            disposed.add(args['playerId'] as String);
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
        for (var i = 0; i < 10; i++) {
          await tester.pump(const Duration(milliseconds: 16));
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 1)),
          );
        }
      }

      SemanticsNode control() =>
          tester.getSemantics(find.byType(AudioPlayButtonSemantics));

      // This test's own gate answers "yes" without the native runner.
      final backendReady = AudioBackendGate(probe: () async => true);
      Widget subject(String path) => createTestApp(
        overrides: [audioBackendGateProvider.overrideWithValue(backendReady)],
        child: Scaffold(
          body: Center(
            child: AttachmentsGrid(
              attachments: [
                Attachment(
                  id: 1,
                  messageId: 1,
                  filePath: path,
                  fileName: 'voice.wav',
                  type: AttachmentType.audio,
                  fileSize: 100,
                ),
              ],
              isUser: false,
            ),
          ),
        ),
      );
      await IOOverrides.runZoned(() async {
        await tester.pumpWidget(subject('/synthetic/voice.wav'));
        expect(
          control(),
          matchesSemantics(
            label: 'Play',
            isButton: true,
            hasEnabledState: true,
            isEnabled: true,
            hasTapAction: true,
          ),
        );
        await tester.tap(find.byType(AudioPlayButtonSemantics));
        for (var i = 0; i < 100 && !resumed; i++) {
          await tester.pump(const Duration(milliseconds: 1));
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 1)),
          );
        }
        expect(resumed, isTrue);
        position = 1700;
        await settle();

        // Playing: the control names the next action and its change was the
        // one announcement; the time is current but stays a plain node.
        expect(
          control(),
          matchesSemantics(
            label: 'Pause',
            isButton: true,
            hasEnabledState: true,
            isEnabled: true,
            hasTapAction: true,
            isLiveRegion: true,
          ),
        );
        final nodes = _allNodes(tester);
        final timeline = nodes.where(
          (node) => node.label.contains('0:01') || node.label.contains('0:02'),
        );
        expect(
          timeline.map((node) => node.label).join(' '),
          allOf(contains('0:01'), contains('0:02')),
        );
        expect(
          timeline.where(
            (node) => node.getSemanticsData().flagsCollection.isLiveRegion,
          ),
          isEmpty,
        );
        final slider = nodes.singleWhere(
          (node) => node.getSemanticsData().flagsCollection.isSlider,
        );
        expect(slider.value, '0:01');
        expect(nodes.where((node) => node.tooltip == 'Pause'), isEmpty);

        // A semantic seek can still be in flight when sync replaces this path.
        seek = Completer<void>();
        final owner = tester.binding.renderViews.first.owner!.semanticsOwner!;
        owner.performAction(slider.id, SemanticsAction.increase);
        await settle();
        final oldId = playerId!;
        await tester.pumpWidget(subject('/synthetic/repaired.wav'));
        await settle();
        expect(disposed, isNot(contains(oldId)));
        expect(control().label, 'Play');
        seek!.complete();
        await settle();
        expect(disposed, contains(oldId));
        seek = null;
        resumed = false;
        await tester.tap(find.byType(AudioPlayButtonSemantics));
        for (var i = 0; i < 100 && !resumed; i++) {
          await tester.pump(const Duration(milliseconds: 1));
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 1)),
          );
        }
        expect(resumed, isTrue);
        expect(playerId, isNot(oldId));
        expect(sources, ['/synthetic/voice.wav', '/synthetic/repaired.wav']);
        final attachment = _allNodes(
          tester,
        ).singleWhere((node) => node.label == 'voice.wav');
        owner.performAction(attachment.id, SemanticsAction.longPress);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.text('Share'), findsOneWidget);
        Navigator.of(tester.element(find.text('Share'))).pop();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));

        await tester.pumpWidget(const SizedBox());
        await settle();
      }, createFile: (_) => file);
      semantics.dispose();
    },
  );
}
