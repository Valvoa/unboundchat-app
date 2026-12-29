// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/chat/presentation/widgets/citation_section.dart';
import 'package:unboundchat/features/chat/presentation/widgets/message_links_section.dart';
import 'package:unboundchat/features/chat/presentation/widgets/url_preview_card.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_event.dart';
import 'package:unboundchat/services/logging/log_events.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';

const _url = 'https://example.com/private-message-link';
const _urlExceptionText = 'private URL launch failure';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const launcherChannel = MethodChannel('plugins.flutter.io/url_launcher');
  late List<String> logLines;

  setUp(() async {
    await initTestPreferences();
    logLines = [];
    AppLogger.instance.installSessionSink(logLines.add);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(launcherChannel, (call) async {
          throw PlatformException(
            code: 'launch_failed',
            message: _urlExceptionText,
          );
        });
  });

  tearDown(() {
    AppLogger.instance.clearSessionSink();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(launcherChannel, null);
  });

  testWidgets('all chat link surfaces localize launcher failures', (
    tester,
  ) async {
    final citation = buildTestCitation(
      messageId: 7,
      url: _url,
      title: 'Private source title',
    );

    Future<AppLocalizations> pump(Widget child) async {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      await tester.pumpWidget(
        createTestApp(
          overrides: const [],
          child: Scaffold(body: child),
        ),
      );
      await tester.pump();
      return AppLocalizations.of(tester.element(find.byType(Scaffold)))!;
    }

    void expectFailure(AppLocalizations l10n, LogEvent event) {
      expect(
        find.text(l10n.couldNotOpenUrl(l10n.unknownError)),
        findsOneWidget,
      );
      expect(find.textContaining(_urlExceptionText), findsNothing);
      expect(
        logLines.any((line) => line.contains('event=${event.id}')),
        isTrue,
      );
    }

    var l10n = await pump(
      const MessageLinksSection(messageContent: 'Read $_url'),
    );
    await tester.tap(find.text('example.com'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expectFailure(l10n, LogEvents.chatMessageLinkChipOpenFailed);

    l10n = await pump(const MessageLinksSection(messageContent: 'Read $_url'));
    await tester.tap(find.text(l10n.links));
    await tester.pump();
    await tester.tap(find.text('example.com'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expectFailure(l10n, LogEvents.chatMessageLinkPreviewOpenFailed);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          messageCitationsProvider(
            citation.messageId,
          ).overrideWithValue(AsyncData([citation])),
        ],
        child: Scaffold(
          body: CitationSection(
            messageId: citation.messageId,
            webSearchUsed: true,
          ),
        ),
      ),
    );
    await tester.pump();
    l10n = AppLocalizations.of(tester.element(find.byType(Scaffold)))!;
    await tester.tap(find.text('example.com'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expectFailure(l10n, LogEvents.chatCitationOpenFailed);

    l10n = await pump(UrlPreviewCard(citation: citation));
    await tester.tap(find.text(citation.title!));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expectFailure(l10n, LogEvents.chatUrlPreviewOpenFailed);
  });
}
