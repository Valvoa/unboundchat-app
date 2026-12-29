// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/features/chat/presentation/widgets/audio_message_placeholder.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_media_playback.dart';
import 'package:unboundchat/features/hermes/hermes_media.dart';
import 'package:unboundchat/services/audio/audio_backend_gate.dart';

import '../../helpers/test_app.dart';

class _File extends Mock implements File {}

class _Vault implements HermesMediaVaultPort {
  @override
  Future<T> withTemporaryFile<T>({
    HermesMediaAssetVersion? version,
    required String extension,
    required void Function() onCancel,
    required Future<T> Function(String path) action,
  }) => action('/synthetic/voice.wav');

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}

const _asset = HermesStoredMedia(
  version: HermesMediaAssetVersion('22222222-2222-4222-8222-222222222222', 1),
  direction: HermesMessageDirection.outbound,
  kind: HermesMediaKind.voice,
  mimeType: 'audio/wav',
  displayName: 'voice.wav',
  state: HermesMediaAssetState.ready,
  size: 100,
  sha256: null,
  ciphertextSize: null,
  ciphertextSha256: null,
);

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

  testWidgets('a playing Hermes recording reads Pause and its position', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const playerChannel = MethodChannel('xyz.luan/audioplayers');
    const globalChannel = MethodChannel('xyz.luan/audioplayers.global');
    const globalEvents = MethodChannel('xyz.luan/audioplayers.global/events');
    String? playerId;
    var position = 0;
    var resumed = false;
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
          messenger.setMockMethodCallHandler(
            MethodChannel('xyz.luan/audioplayers/events/$playerId'),
            (_) async => null,
          );
        case 'setSourceUrl':
          event({'event': 'audio.onPrepared', 'value': true});
        case 'getDuration':
          return 2880;
        case 'getCurrentPosition':
          return position;
        case 'resume':
          resumed = true;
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
            body: Center(
              child: HermesMediaPlayback(asset: _asset, vault: _Vault()),
            ),
          ),
        ),
      );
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

      // Finished: back to Play, announced once more.
      position = 0;
      event({'event': 'audio.onComplete'});
      await settle();
      expect(
        control(),
        matchesSemantics(
          label: 'Play',
          isButton: true,
          hasEnabledState: true,
          isEnabled: true,
          hasTapAction: true,
          isLiveRegion: true,
        ),
      );

      await tester.pumpWidget(const SizedBox());
      await settle();
    }, createFile: (_) => file);
    semantics.dispose();
  });
}
