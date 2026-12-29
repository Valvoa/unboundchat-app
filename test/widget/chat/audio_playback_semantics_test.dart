// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/presentation/widgets/audio_message_placeholder.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_media_playback.dart';
import 'package:unboundchat/features/hermes/hermes_media.dart';

import '../../helpers/test_app.dart';

class _UnusedVault implements HermesMediaVaultPort {
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('Semantics checks must not open audio');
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

  testWidgets('idle Hermes recording reads as a Play control only', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    try {
      await tester.pumpWidget(
        createTestApp(
          overrides: const [],
          child: Scaffold(
            body: Center(
              child: HermesMediaPlayback(asset: _asset, vault: _UnusedVault()),
            ),
          ),
        ),
      );
      final nodes = _allNodes(tester);
      // Nothing is loaded: no fake "0:00 / --:--" timeline and no slider.
      expect(
        nodes.where(
          (node) =>
              node.label.contains('0:00') ||
              node.label.contains('--:--') ||
              node.getSemanticsData().flagsCollection.isSlider,
        ),
        isEmpty,
      );
      expect(
        nodes.where((node) => node.tooltip == 'Play'),
        isEmpty,
        reason: 'The control is named once, by its label',
      );
      // The tooltip still names the button for pointer users.
      expect(find.byTooltip('Play'), findsOneWidget);
      expect(
        tester.getSemantics(find.byType(AudioPlayButtonSemantics)),
        matchesSemantics(
          label: 'Play',
          isButton: true,
          hasEnabledState: true,
          isEnabled: true,
          hasTapAction: true,
        ),
      );
    } finally {
      semantics.dispose();
    }
  });

  testWidgets(
    'play control follows the playback state and announces only changes',
    (tester) async {
      final semantics = tester.ensureSemantics();
      try {
        var playing = false;
        var taps = 0;
        VoidCallback? onPressed = () => taps++;
        late StateSetter setOuter;
        await tester.pumpWidget(
          createTestApp(
            overrides: const [],
            child: Scaffold(
              body: Center(
                child: StatefulBuilder(
                  builder: (context, setState) {
                    setOuter = setState;
                    return AudioPlayButtonSemantics(
                      playing: playing,
                      onPressed: onPressed,
                      child: const SizedBox.square(dimension: 48),
                    );
                  },
                ),
              ),
            ),
          ),
        );
        SemanticsNode node() =>
            tester.getSemantics(find.byType(AudioPlayButtonSemantics));
        Matcher control(String label, {required bool live}) => matchesSemantics(
          label: label,
          isButton: true,
          hasEnabledState: true,
          isEnabled: true,
          hasTapAction: true,
          isLiveRegion: live,
        );

        // A recording that appears, or rebuilds for a new position, is quiet.
        expect(node(), control('Play', live: false));
        setOuter(() {});
        await tester.pump();
        expect(node(), control('Play', live: false));

        setOuter(() => playing = true);
        await tester.pump();
        expect(node(), control('Pause', live: true));
        setOuter(() {});
        await tester.pump();
        expect(node(), control('Pause', live: true));

        setOuter(() => playing = false);
        await tester.pump();
        expect(node(), control('Play', live: true));

        tester.semantics.tap(find.semantics.byLabel('Play'));
        expect(taps, 1);

        // A player that first appears already playing announces that start.
        await tester.pumpWidget(
          createTestApp(
            overrides: const [],
            child: Scaffold(
              body: Center(
                child: AudioPlayButtonSemantics(
                  key: const ValueKey('replacement player'),
                  playing: true,
                  onPressed: () {},
                  child: const SizedBox.square(dimension: 48),
                ),
              ),
            ),
          ),
        );
        expect(node(), control('Pause', live: true));

        await tester.pumpWidget(
          createTestApp(
            overrides: const [],
            child: Scaffold(
              body: Center(
                child: StatefulBuilder(
                  builder: (context, setState) {
                    setOuter = setState;
                    return AudioPlayButtonSemantics(
                      playing: playing,
                      onPressed: onPressed,
                      child: const SizedBox.square(dimension: 48),
                    );
                  },
                ),
              ),
            ),
          ),
        );
        // A fresh idle control is quiet again; without a handler it is a
        // disabled button with no tap action.
        expect(node(), control('Play', live: false));
        setOuter(() => onPressed = null);
        await tester.pump();
        expect(
          node(),
          matchesSemantics(
            label: 'Play',
            isButton: true,
            hasEnabledState: true,
            isLiveRegion: false,
          ),
        );
      } finally {
        semantics.dispose();
      }
    },
  );

  testWidgets('slider semantics read the time, not a per-frame percentage', (
    tester,
  ) async {
    const length = Duration(milliseconds: 2880);
    expect(audioPositionSemantics(length)(0), '0:00');
    expect(audioPositionSemantics(length)(.6), '0:01');
    expect(audioPositionSemantics(length)(.61), '0:01');
    expect(audioPositionSemantics(length)(1), '0:02');
    expect(
      formatAudioPosition(const Duration(minutes: 12, seconds: 5)),
      '12:05',
    );

    final semantics = tester.ensureSemantics();
    try {
      await tester.pumpWidget(
        createTestApp(
          overrides: const [],
          child: Scaffold(
            body: Slider(
              value: .6,
              onChanged: (_) {},
              semanticFormatterCallback: audioPositionSemantics(length),
            ),
          ),
        ),
      );
      final slider = _allNodes(
        tester,
      ).singleWhere((node) => node.getSemanticsData().flagsCollection.isSlider);
      expect(slider.value, '0:01');
      expect(slider.increasedValue, '0:01');
      expect(slider.decreasedValue, '0:01');
    } finally {
      semantics.dispose();
    }
  });
}
