// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/presentation/widgets/attachments_grid.dart';
import 'package:unboundchat/features/chat/presentation/widgets/audio_message_placeholder.dart';

import '../../helpers/test_app.dart';

class _File extends Mock implements File {}

void main() {
  setUp(initTestPreferences);

  testWidgets('repaired audio path retires the failed source state', (
    tester,
  ) async {
    final file = _File();
    when(() => file.exists()).thenAnswer((_) async => false);
    Widget subject(String path) => createTestApp(
      overrides: const [],
      child: Scaffold(
        body: AttachmentsGrid(
          attachments: [
            Attachment(
              id: 7,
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
    );
    await IOOverrides.runZoned(() async {
      await tester.pumpWidget(subject('/missing/voice.wav'));
      await tester.tap(find.byType(AudioPlayButtonSemantics));
      await tester.pumpAndSettle();
      expect(find.text('Unable to play audio'), findsOneWidget);
      await tester.pumpWidget(subject('/repaired/voice.wav'));
      await tester.pumpAndSettle();
      expect(find.text('Unable to play audio'), findsNothing);
      expect(find.byType(AudioPlayButtonSemantics), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
    }, createFile: (_) => file);
  });
}
