// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/chat/presentation/widgets/attachments_grid.dart';
import 'package:unboundchat/features/chat/presentation/widgets/citation_section.dart';
import 'package:unboundchat/features/chat/presentation/widgets/message_bubble.dart';
import 'package:unboundchat/features/chat/presentation/widgets/search_image_gallery.dart';
import 'package:unboundchat/features/chat/presentation/widgets/system_prompt_display.dart';
import 'package:unboundchat/features/chat/presentation/widgets/system_prompt_selector.dart';
import 'package:unboundchat/shared/widgets/app_surface.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';
import '../../helpers/test_provider_overrides.dart';

void main() {
  testWidgets('attachments and citations retain actionable semantics', (
    tester,
  ) async {
    await initTestPreferences();
    final (:overrides, :db) = createTestOverrides();
    addTearDown(db.close);
    final semantics = tester.ensureSemantics();

    const attachment = Attachment(
      id: 8,
      messageId: 22,
      filePath: '/tmp/brief.pdf',
      fileName: 'brief.pdf',
      type: AttachmentType.document,
      fileSize: 2048,
      mimeType: 'application/pdf',
    );
    final citation = buildTestCitation(
      id: 9,
      messageId: 22,
      url: 'http://[',
      title: 'Launch evidence',
      snippet: 'A bounded source summary.',
    );

    await tester.pumpWidget(
      createTestApp(
        overrides: [
          ...overrides,
          ...streamOverrides(settled: true),
          messageCitationsProvider(22).overrideWithValue(AsyncData([citation])),
        ],
        child: const Scaffold(
          body: SingleChildScrollView(
            padding: EdgeInsets.all(24),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                AttachmentsGrid(attachments: [attachment], isUser: false),
                CitationSection(messageId: 22, webSearchUsed: true),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    expect(find.bySemanticsLabel('brief.pdf'), findsOneWidget);
    expect(find.bySemanticsLabel(RegExp('Open source')), findsOneWidget);
    await tester.tap(find.bySemanticsLabel(RegExp('Expand sources')));
    await tester.pump();
    expect(find.text('SOURCES'), findsOneWidget);
    expect(find.byType(AppSurface), findsWidgets);
    expect(find.text('Launch evidence'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel(RegExp('Collapse sources')));
    await tester.pump();
    expect(find.bySemanticsLabel(RegExp('Expand sources')), findsOneWidget);
    expect(find.bySemanticsLabel(RegExp('Open source')), findsOneWidget);
    semantics.dispose();
  });

  testWidgets('inline async errors fit each message surface at narrow width', (
    tester,
  ) async {
    await initTestPreferences();
    await tester.binding.setSurfaceSize(const Size(240, 600));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final error = StateError('message surface unavailable');
    final stackTrace = StackTrace.current;
    final message = buildTestMessage(
      id: 81,
      role: MessageRole.user,
      content: 'Message with unavailable attachments',
    );
    final cases = <({Widget child, Override providerOverride})>[
      (
        child: MessageBubble(message: message),
        providerOverride: messageAttachmentsProvider(81).overrideWithValue(
          AsyncValue<List<Attachment>>.error(error, stackTrace),
        ),
      ),
      (
        child: const CitationSection(messageId: 82, webSearchUsed: true),
        providerOverride: messageCitationsProvider(82).overrideWithValue(
          AsyncValue<List<Citation>>.error(error, stackTrace),
        ),
      ),
      (
        child: const SearchImageGallery(messageId: 83),
        providerOverride: messageSearchImagesProvider(83).overrideWithValue(
          AsyncValue<List<SearchImage>>.error(error, stackTrace),
        ),
      ),
      (
        child: const SystemPromptDisplay(conversationId: 84),
        providerOverride: conversationSystemPromptProvider(
          84,
        ).overrideWithValue(AsyncValue<SystemPrompt?>.error(error, stackTrace)),
      ),
    ];

    for (final testCase in cases) {
      await tester.pumpWidget(
        createTestApp(
          overrides: [testCase.providerOverride],
          child: Scaffold(body: testCase.child),
        ),
      );
      await tester.pump();

      expect(find.text("Couldn't load this section"), findsOneWidget);
      expect(
        tester.takeException(),
        isNull,
        reason: '${testCase.child.runtimeType} should not overflow',
      );
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    }
  });
}
