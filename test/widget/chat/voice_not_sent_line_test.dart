// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/data/providers/agent_runtime_provider.dart';
import 'package:unboundchat/features/chat/presentation/screens/chat_screen.dart';
import 'package:unboundchat/features/chat/presentation/widgets/message_bubble.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/fake_agent_runtime_facade.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';
import '../../helpers/test_provider_overrides.dart';

String _voiceSend(String reason) =>
    jsonEncode({'modelId': 'gpt-4o', 'voiceSend': reason});

void main() {
  setUpAll(loadDesignGoldenFonts);
  setUp(initTestPreferences);

  testWidgets('a voice message that was not sent says why and has no Retry', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    PlatformUI.debugIsDesktopOverride = false;
    addTearDown(() => PlatformUI.debugIsDesktopOverride = null);
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(412, 915);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    final setup = createTestOverrides();
    final db = setup.db;
    final facade = FakeAgentRuntimeFacade();
    final conversation = await insertTestConversation(db, title: 'Voice');
    final untranscribed = await insertTestMessage(
      db,
      conversationId: conversation.id,
      content: '[Voice message]',
      status: MessageStatus.failed,
      requestMetadata: _voiceSend('transcription_failed'),
    );
    await db
        .into(db.attachments)
        .insert(
          AttachmentsCompanion.insert(
            messageId: untranscribed.id,
            filePath: '/fixture/voice.wav',
            fileName: 'voice.wav',
            type: AttachmentType.audio,
            fileSize: 32,
          ),
        );
    await insertTestMessage(
      db,
      conversationId: conversation.id,
      content: 'Caption with silence',
      status: MessageStatus.failed,
      requestMetadata: _voiceSend('no_speech'),
    );
    final l10n = AppLocalizationsEn();

    await tester.pumpWidget(
      createTestApp(
        overrides: [
          ...setup.overrides,
          agentRuntimeFacadeProvider.overrideWithValue(facade),
        ],
        child: ChatScreen(conversationId: conversation.id),
      ),
    );
    for (var i = 0; i < 12; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }

    expect(find.text(l10n.voiceNotSentTranscription), findsOneWidget);
    expect(find.text(l10n.voiceNotSentNoSpeech), findsOneWidget);
    expect(find.text(l10n.failedToSend), findsNothing);
    expect(find.text(l10n.retry), findsNothing);
    expect(find.bySemanticsLabel(l10n.voiceNotSentSemantics), findsOneWidget);
    expect(
      find.bySemanticsLabel(l10n.voiceNotSentNoSpeechSemantics),
      findsOneWidget,
    );
    // The recording is still there to play.
    expect(await db.select(db.attachments).get(), hasLength(1));

    semantics.dispose();
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
    await facade.dispose();
    await tester.runAsync(db.close);
  });

  for (final brightness in Brightness.values) {
    for (final noSpeech in [false, true]) {
      final variant = noSpeech ? 'no_speech' : 'transcription_failed';
      testWidgets('voice not sent line, $variant, ${brightness.name} phone', (
        tester,
      ) async {
        const boundary = ValueKey('voice-not-sent');
        final setup = createTestOverrides();
        addTearDown(() => tester.runAsync(setup.db.close));
        final l10n = AppLocalizationsEn();
        await pumpDesignGolden(
          tester,
          brightness: brightness,
          formFactor: DesignGoldenFormFactor.mobile,
          overrides: [
            ...setup.overrides,
            ...streamOverrides(settled: true),
            messageAttachmentsProvider(71).overrideWithValue(
              const AsyncData([
                Attachment(
                  id: 9,
                  messageId: 71,
                  filePath: '/fixture/voice.wav',
                  fileName: 'voice.wav',
                  type: AttachmentType.audio,
                  fileSize: 32,
                  mimeType: 'audio/wav',
                ),
              ]),
            ),
          ],
          home: Scaffold(
            body: Align(
              alignment: Alignment.topCenter,
              child: SizedBox(
                width: 360,
                child: RepaintBoundary(
                  key: boundary,
                  child: Builder(
                    builder: (context) => ColoredBox(
                      color: context.chroma.canvas,
                      child: MessageBubble(
                        message: buildTestMessage(
                          id: 71,
                          content: '[Voice message]',
                          status: MessageStatus.failed,
                          requestMetadata: _voiceSend(variant),
                        ),
                        failedLabel: noSpeech
                            ? l10n.voiceNotSentNoSpeech
                            : l10n.voiceNotSentTranscription,
                        failedSemanticsLabel: noSpeech
                            ? l10n.voiceNotSentNoSpeechSemantics
                            : l10n.voiceNotSentSemantics,
                        onDelete: () {},
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );

        expect(find.text(l10n.retry), findsNothing);
        // The reason is normal-size text: it must reach 4.5:1 on the canvas.
        final label = find.text(
          noSpeech ? l10n.voiceNotSentNoSpeech : l10n.voiceNotSentTranscription,
        );
        final ink = tester.widget<Text>(label).style!.color!;
        final canvas = tester.element(label).chroma.canvas;
        expect(AppChroma.contrastRatio(ink, canvas), greaterThanOrEqualTo(4.5));
        await expectLater(
          find.byKey(boundary),
          matchesGoldenFile(
            'goldens/voice_not_sent_${variant}_${brightness.name}_mobile.png',
          ),
        );
      });
    }
  }
}
