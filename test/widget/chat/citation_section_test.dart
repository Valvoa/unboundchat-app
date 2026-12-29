// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/chat/presentation/widgets/citation_section.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';

void main() {
  const channel = MethodChannel('plugins.flutter.io/url_launcher');
  final calls = <MethodCall>[];
  final logs = <String>[];
  var launchResult = true;

  setUp(() async {
    await initTestPreferences();
    calls.clear();
    logs.clear();
    launchResult = true;
    AppLogger.instance.installSessionSink(logs.add);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          calls.add(call);
          return call.method == 'canLaunch' ? false : launchResult;
        });
  });

  tearDown(() {
    AppLogger.instance.clearSessionSink();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  Future<AppLocalizations> tapCitation(WidgetTester tester, String url) async {
    await tester.pumpWidget(const SizedBox.shrink());
    final citation = buildTestCitation(url: url, title: 'Source');
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          messageCitationsProvider(
            citation.messageId,
          ).overrideWithValue(AsyncData([citation])),
        ],
        locale: const Locale('de'),
        child: Scaffold(
          body: CitationSection(
            messageId: citation.messageId,
            webSearchUsed: true,
          ),
        ),
      ),
    );
    await tester.pump();
    final l10n = AppLocalizations.of(
      tester.element(find.byType(CitationSection)),
    )!;
    await tester.tap(
      find.bySemanticsLabel(RegExp(RegExp.escape(l10n.openSourceUrl(url)))),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    return l10n;
  }

  for (final url in [
    'javascript:private-canary',
    'file:///private-canary',
    'intent://private-canary',
    'someapp://action/private-canary',
  ]) {
    testWidgets(
      'citation chip rejects $url with existing feedback',
      (tester) async {
        final l10n = await tapCitation(tester, url);
        expect(calls, isEmpty);
        expect(
          find.text(l10n.couldNotOpenUrl(l10n.unknownError)),
          findsOneWidget,
        );
        expect(
          logs,
          contains(
            allOf(
              contains('event=${LogEvents.chatMessageLinkOpenDegraded.id}'),
              contains('reason=scheme_not_allowed'),
            ),
          ),
        );
        expect(logs.join('\n'), isNot(contains('private-canary')));
      },
      variant: TargetPlatformVariant.only(TargetPlatform.android),
    );
  }

  testWidgets(
    'citation chip reports refused launches',
    (tester) async {
      launchResult = false;
      final l10n = await tapCitation(
        tester,
        'https://example.com/private-canary',
      );
      expect(
        find.text(l10n.couldNotOpenUrl(l10n.unknownError)),
        findsOneWidget,
      );
      expect(
        logs,
        contains(
          allOf(
            contains('event=${LogEvents.chatCitationOpenFailed.id}'),
            contains('reason=launch_refused'),
          ),
        ),
      );
      expect(logs.join('\n'), isNot(contains('private-canary')));
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  testWidgets(
    'citation chip opens permitted links externally without a capability probe',
    (tester) async {
      for (final url in [
        'https://example.com/source',
        'http://example.com/source',
        'mailto:source@example.com',
      ]) {
        calls.clear();
        await tapCitation(tester, url);
        expect(calls.map((call) => call.method), ['launch']);
        final arguments = calls.single.arguments as Map;
        expect(arguments['url'], url);
        expect(arguments['useWebView'], false);
        expect(arguments['useSafariVC'], false);
        expect(find.byType(MaterialBanner), findsNothing);
      }
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );
}
