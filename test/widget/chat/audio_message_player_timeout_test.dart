// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/config/interaction_budgets.dart';
import 'package:unboundchat/features/chat/presentation/widgets/audio_message_player.dart';

import '../../helpers/test_app.dart';

class _MockFile extends Mock implements File {}

void main() {
  setUp(initTestPreferences);

  testWidgets('stalled initialization reaches the existing audio error state', (
    tester,
  ) async {
    final file = _MockFile();
    when(() => file.exists()).thenAnswer((_) => Completer<bool>().future);

    await IOOverrides.runZoned(() async {
      await tester.pumpWidget(
        createTestApp(
          overrides: const [],
          child: const Scaffold(
            body: AudioMessagePlayer(
              filePath: '/stalled/audio-message.m4a',
              autoPlay: true,
            ),
          ),
        ),
      );
      await tester.pump();

      expect(find.text('Loading...'), findsOneWidget);

      await tester.pump(
        InteractionBudgets.storage + const Duration(milliseconds: 1),
      );
      await tester.pump();

      expect(find.text('Unable to play audio'), findsOneWidget);
      expect(find.byType(CircularProgressIndicator), findsNothing);
    }, createFile: (_) => file);
  });
}
