// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/presentation/widgets/bubbles/image_bubble.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';

const _marker = 'PRIVATE_SYNC_IMAGE_DECODE_MARKER';

void main() {
  late List<String> logLines;

  setUp(() async {
    await initTestPreferences();
    logLines = [];
    AppLogger.instance.installSessionSink(logLines.add);
  });

  tearDown(() {
    AppLogger.instance.clearSessionSink();
  });

  testWidgets('synchronous base64 failure is localized and logged once', (
    tester,
  ) async {
    const imageUrl = 'data:image/png;base64,$_marker!';
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: Scaffold(
          body: GeneratedImageBubble(
            message: buildTestMessage(
              role: MessageRole.assistant,
              content: imageUrl,
            ),
            imageUrl: imageUrl,
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    final l10n = AppLocalizations.of(
      tester.element(find.byType(GeneratedImageBubble)),
    )!;

    expect(find.text(l10n.failedToLoadImage), findsOneWidget);
    expect(find.textContaining(_marker), findsNothing);

    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    final matchingEvents = logLines
        .where(
          (line) => line.contains(
            'event=${LogEvents.chatGeneratedImageDecodeFailed.id}',
          ),
        )
        .length;
    expect(matchingEvents, 1);
  });
}
