// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/presentation/widgets/message_bubble.dart';
import 'package:unboundchat/features/support/domain/developer_contact.dart';
import 'package:unboundchat/features/support/presentation/widgets/contact_developer_sheet.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';
import '../../helpers/test_provider_overrides.dart';

const _attachment = Attachment(
  id: 8,
  messageId: 61,
  filePath: '/tmp/picture.png',
  fileName: 'picture.png',
  type: AttachmentType.document,
  fileSize: 2048,
  mimeType: 'image/png',
);

void main() {
  setUpAll(loadDesignGoldenFonts);
  setUp(initTestPreferences);

  Future<void> pumpBubble(
    WidgetTester tester, {
    required Brightness brightness,
    required DesignGoldenFormFactor formFactor,
    required MessageRole role,
    required String content,
    required ValueKey<String> boundary,
    MessageStatus status = MessageStatus.sent,
    List<Attachment> attachments = const [_attachment],
  }) async {
    final setup = createTestOverrides();
    addTearDown(() => tester.runAsync(setup.db.close));
    await pumpDesignGolden(
      tester,
      brightness: brightness,
      formFactor: formFactor,
      overrides: [
        ...setup.overrides,
        ...streamOverrides(settled: true),
        messageAttachmentsProvider(
          61,
        ).overrideWithValue(AsyncData(attachments)),
      ],
      home: Scaffold(
        body: Align(
          alignment: Alignment.topCenter,
          child: SizedBox(
            width: formFactor.isDesktop ? 720 : 360,
            child: RepaintBoundary(
              key: boundary,
              child: Builder(
                builder: (context) => ColoredBox(
                  color: context.chroma.canvas,
                  child: MessageBubble(
                    message: buildTestMessage(
                      id: 61,
                      role: role,
                      modelId: role == MessageRole.assistant
                          ? 'openai/gpt-image'
                          : null,
                      content: content,
                      status: status,
                    ),
                    onDelete: () {},
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  for (final brightness in Brightness.values) {
    for (final formFactor in DesignGoldenFormFactor.values) {
      testWidgets('attachment-only AI reply offers Report only, '
          '${brightness.name} ${formFactor.name}', (tester) async {
        const boundary = ValueKey('attachment-only-report');
        final semantics = tester.ensureSemantics();
        await pumpBubble(
          tester,
          brightness: brightness,
          formFactor: formFactor,
          role: MessageRole.assistant,
          content: '[Image attached]',
          boundary: boundary,
        );
        final l = AppLocalizations.of(
          tester.element(find.byType(MessageBubble)),
        )!;
        expect(find.text(l.report), findsOneWidget);
        expect(find.text(l.copy), findsNothing);
        expect(find.text(l.share), findsNothing);
        expect(find.text(l.read), findsNothing);
        expect(find.text(l.info), findsNothing);
        expect(
          tester
              .getSemantics(find.bySemanticsLabel(RegExp('^${l.report}')))
              .flagsCollection
              .isButton,
          isTrue,
        );
        await expectLater(
          find.byKey(boundary),
          matchesGoldenFile(
            'goldens/message_report_attachment_only_'
            '${brightness.name}_${formFactor.name}.png',
          ),
        );

        await tester.tap(find.text(l.report));
        await tester.pumpAndSettle();
        final sheet = tester.widget<ContactDeveloperSheet>(
          find.byType(ContactDeveloperSheet),
        );
        expect(sheet.initialReason, ContactReason.reportAiContent);
        expect(sheet.contentOverride, '');
        expect(find.textContaining('[Image attached]'), findsNothing);
        semantics.dispose();
      });
    }
  }

  for (final formFactor in DesignGoldenFormFactor.values) {
    testWidgets('an empty stopped AI reply has no Report or content actions, '
        '${formFactor.name}', (tester) async {
      await pumpBubble(
        tester,
        brightness: Brightness.light,
        formFactor: formFactor,
        role: MessageRole.assistant,
        content: '',
        boundary: const ValueKey('empty-stopped-reply'),
        status: MessageStatus.cancelled,
        attachments: const [],
      );
      final l = AppLocalizations.of(
        tester.element(find.byType(MessageBubble)),
      )!;
      for (final label in [l.report, l.copy, l.share, l.info]) {
        expect(find.text(label), findsNothing);
        expect(find.byTooltip(label), findsNothing);
      }
    });

    testWidgets('a user attachment-only message gets no Report, '
        '${formFactor.name}', (tester) async {
      await pumpBubble(
        tester,
        brightness: Brightness.light,
        formFactor: formFactor,
        role: MessageRole.user,
        content: '[Image attached]',
        boundary: const ValueKey('user-attachment-only'),
      );
      final l = AppLocalizations.of(
        tester.element(find.byType(MessageBubble)),
      )!;
      expect(find.text(l.report), findsNothing);
    });

    testWidgets('a text AI reply keeps its full action row, '
        '${formFactor.name}', (tester) async {
      await pumpBubble(
        tester,
        brightness: Brightness.light,
        formFactor: formFactor,
        role: MessageRole.assistant,
        content: 'Here is the answer.',
        boundary: const ValueKey('text-reply'),
      );
      final l = AppLocalizations.of(
        tester.element(find.byType(MessageBubble)),
      )!;
      for (final label in [l.copy, l.share, l.report, l.info]) {
        expect(find.text(label), findsOneWidget);
      }
    });
  }
}
