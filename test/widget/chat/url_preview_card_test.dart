// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/presentation/widgets/url_preview_card.dart';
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
          // Android package visibility can refuse this probe with a browser
          // installed. Opening a citation must still attempt the launch.
          return call.method == 'canLaunch' ? false : launchResult;
        });
  });

  tearDown(() {
    AppLogger.instance.clearSessionSink();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  Future<void> tapCard(WidgetTester tester, String url, bool compact) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        locale: const Locale('de'),
        child: Scaffold(
          body: UrlPreviewCard(
            citation: buildTestCitation(url: url, title: 'Source'),
            compact: compact,
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.tap(find.text('Source'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
  }

  for (final compact in [false, true]) {
    testWidgets(
      'citation rejects unsafe schemes (compact=$compact)',
      (tester) async {
        for (final url in [
          'someapp://action/private-canary',
          'file:///private-canary',
          'intent://private-canary',
        ]) {
          calls.clear();
          logs.clear();
          await tapCard(tester, url, compact);
          expect(calls, isEmpty);
          final l10n = AppLocalizations.of(
            tester.element(find.byType(UrlPreviewCard)),
          )!;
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
        }
      },
      variant: TargetPlatformVariant.only(TargetPlatform.android),
    );

    testWidgets(
      'citation reports refused launches (compact=$compact)',
      (tester) async {
        launchResult = false;
        await tapCard(tester, 'https://example.com/private-canary', compact);
        final l10n = AppLocalizations.of(
          tester.element(find.byType(UrlPreviewCard)),
        )!;
        expect(
          find.text(l10n.couldNotOpenUrl(l10n.unknownError)),
          findsOneWidget,
        );
        expect(
          logs,
          contains(
            allOf(
              contains('event=${LogEvents.chatUrlPreviewOpenFailed.id}'),
              contains('reason=launch_refused'),
            ),
          ),
        );
        expect(logs.join('\n'), isNot(contains('private-canary')));
      },
      variant: TargetPlatformVariant.only(TargetPlatform.android),
    );

    testWidgets(
      'citation opens permitted links externally (compact=$compact)',
      (tester) async {
        for (final url in [
          'https://example.com/source',
          'http://example.com/source',
          'mailto:source@example.com',
        ]) {
          calls.clear();
          await tapCard(tester, url, compact);
          final launches = calls.where((call) => call.method == 'launch');
          expect(launches, hasLength(1));
          final arguments = launches.single.arguments as Map;
          expect(arguments['url'], url);
          expect(arguments['useWebView'], false);
          expect(arguments['useSafariVC'], false);
          expect(find.byType(SnackBar), findsNothing);
        }
      },
      variant: TargetPlatformVariant.only(TargetPlatform.android),
    );
  }
}
