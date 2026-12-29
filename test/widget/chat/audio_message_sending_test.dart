// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/features/chat/presentation/widgets/audio_message_placeholder.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_media_playback.dart';
import 'package:unboundchat/features/hermes/hermes_media.dart';
import '../../helpers/test_app.dart';

class _UnusedVault implements HermesMediaVaultPort {
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('Sending must not open audio');
}

void main() {
  setUp(initTestPreferences);
  testWidgets('sending audio has a status instead of a fake timeline', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    try {
      await tester.pumpWidget(
        createTestApp(
          overrides: const [],
          child: const Scaffold(
            body: AudioMessagePlaceholder(
              sending: true,
              contentColor: Colors.black,
              playButton: Icon(Icons.play_arrow),
            ),
          ),
        ),
      );
      expect(find.text('Sending...'), findsOneWidget);
      expect(find.text('0:00'), findsNothing);
      expect(find.text('--:--'), findsNothing);
      expect(find.byType(Slider), findsNothing);
      expect(find.byIcon(Icons.play_arrow), findsNothing);
      expect(find.bySemanticsLabel('Sending...'), findsOneWidget);
    } finally {
      semantics.dispose();
    }
  });
  testWidgets('unloaded audio shows an unknown length, not 0:00', (
    tester,
  ) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: const Scaffold(
          body: AudioMessagePlaceholder(
            contentColor: Colors.black,
            playButton: Icon(Icons.play_arrow),
          ),
        ),
      ),
    );
    expect(find.text('0:00'), findsNothing);
    expect(find.text('--:--'), findsOneWidget);
    // The empty elapsed label keeps the row, so loading does not resize it.
    final unknownLength = tester.widget<Text>(find.text('--:--'));
    final elapsed = tester.widget<Text>(find.text(''));
    expect(elapsed.style, unknownLength.style);
    expect(
      tester.getSize(find.text('')).height,
      tester.getSize(find.text('--:--')).height,
    );
  });
  testWidgets('Hermes playback carries sending state and returns to Play', (
    tester,
  ) async {
    const asset = HermesStoredMedia(
      version: HermesMediaAssetVersion(
        '22222222-2222-4222-8222-222222222222',
        1,
      ),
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
    final vault = _UnusedVault();
    Future<void> show(bool sending) => tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: Scaffold(
          body: HermesMediaPlayback(
            asset: asset,
            vault: vault,
            sending: sending,
          ),
        ),
      ),
    );
    await show(true);
    expect(find.text('Sending...'), findsOneWidget);
    expect(find.byTooltip('Play'), findsNothing);
    expect(find.text('0:00'), findsNothing);
    await show(false);
    expect(find.text('Sending...'), findsNothing);
    expect(find.byTooltip('Play'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
  for (final locale in [
    const Locale('en'),
    const Locale('ru'),
    const Locale('ar'),
  ]) {
    for (final brightness in Brightness.values) {
      testWidgets(
        'sending layout wraps in $locale / $brightness at large text',
        (tester) async {
          await tester.binding.setSurfaceSize(const Size(320, 800));
          addTearDown(() => tester.binding.setSurfaceSize(null));
          await tester.pumpWidget(
            createTestApp(
              overrides: const [],
              locale: locale,
              theme: AppTheme.fromSeed(
                brightness == Brightness.light ? Colors.orange : Colors.cyan,
                brightness,
              ),
              child: Builder(
                builder: (context) => MediaQuery(
                  data: MediaQuery.of(context).copyWith(
                    textScaler: const TextScaler.linear(2),
                    disableAnimations: true,
                  ),
                  child: Scaffold(
                    body: AudioMessagePlaceholder(
                      sending: true,
                      contentColor: context.chroma.textSecondary,
                      playButton: const Icon(Icons.play_arrow),
                    ),
                  ),
                ),
              ),
            ),
          );
          final l10n = await AppLocalizations.delegate.load(locale);
          expect(find.text(l10n.sending), findsOneWidget);
          expect(tester.takeException(), isNull);
        },
      );
    }
  }
}
