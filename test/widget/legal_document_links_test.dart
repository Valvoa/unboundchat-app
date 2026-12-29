// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/settings/data/providers/settings_service_providers.dart'
    as settings;
import 'package:unboundchat/features/onboarding/presentation/screens/onboarding_screen.dart';
import 'package:unboundchat/features/settings/presentation/providers/app_version_provider.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sections/about_section.dart';
import 'package:unboundchat/l10n/app_localizations_ar.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';
import 'package:unboundchat/l10n/app_localizations_ja.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';

import '../helpers/test_app.dart';
import '../helpers/test_provider_overrides.dart';

const _termsUrl = 'https://unboundchat.net/terms';
const _privacyUrl = 'https://unboundchat.net/privacy';
const _launcherChannel = MethodChannel('plugins.flutter.io/url_launcher');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late List<MethodCall> launcherCalls;
  late List<String> logLines;
  var shouldLaunch = true;

  setUp(() async {
    await initTestPreferences(values: {'app_locale': 'en'});
    launcherCalls = [];
    shouldLaunch = true;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_launcherChannel, (call) async {
          launcherCalls.add(call);
          return shouldLaunch;
        });
    logLines = [];
    AppLogger.instance.installSessionSink(logLines.add);
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_launcherChannel, null);
    AppLogger.instance.clearSessionSink();
  });

  testWidgets(
    'final onboarding footnote launches the exact Terms and Privacy URLs',
    (tester) async {
      final semantics = tester.ensureSemantics();
      final result = createTestOverrides(onboardingCompleted: false);
      addTearDown(result.db.close);

      await _pumpFinalOnboardingStep(tester, result.overrides);

      expect(
        find.text('By continuing you agree to our Terms and Privacy.'),
        findsOneWidget,
      );
      _expectTappableSemantics(tester, 'Terms of Service');
      _expectTappableSemantics(tester, 'Privacy Policy');

      await tester.tap(find.text('Terms of Service'));
      await tester.pump();
      expect(launcherCalls.map(_launchedUrl), [_termsUrl]);
      _expectExternalApplication(launcherCalls.single);

      await tester.tap(find.text('Privacy Policy'));
      await tester.pump();
      expect(launcherCalls.map(_launchedUrl), [_termsUrl, _privacyUrl]);
      _expectExternalApplication(launcherCalls.last);
      semantics.dispose();
    },
  );

  testWidgets('About tiles launch the exact Terms and Privacy URLs', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    await _pumpAboutSection(tester);

    _expectTappableSemantics(tester, 'Terms of Service');
    _expectTappableSemantics(tester, 'Privacy Policy');

    await tester.tap(find.text('Terms of Service'));
    await tester.pump();
    expect(launcherCalls.map(_launchedUrl), [_termsUrl]);
    _expectExternalApplication(launcherCalls.single);

    await tester.tap(find.text('Privacy Policy'));
    await tester.pump();
    expect(launcherCalls.map(_launchedUrl), [_termsUrl, _privacyUrl]);
    _expectExternalApplication(launcherCalls.last);
    semantics.dispose();
  });

  testWidgets('failed legal URL launch is visible and logged', (tester) async {
    shouldLaunch = false;
    await _pumpAboutSection(tester);

    await tester.tap(find.text('Privacy Policy'));
    await tester.pump();

    expect(
      find.text(
        AppLocalizationsEn().legalDocumentBrowserUnavailable(_privacyUrl),
      ),
      findsOneWidget,
    );
    expect(find.text(AppLocalizationsEn().copy), findsOneWidget);
    expect(
      logLines.where((line) => line.contains('event=ui.guarded_action.failed')),
      hasLength(1),
    );
    expect(
      logLines.singleWhere(
        (line) => line.contains('event=ui.guarded_action.failed'),
      ),
      allOf(
        contains('document=privacy'),
        contains('reason=browser_unavailable'),
      ),
    );
  });

  test('Japanese and Arabic legal-document labels are localized', () {
    final dynamic japanese = AppLocalizationsJa();
    final dynamic arabic = AppLocalizationsAr();

    expect(japanese.termsOfService, '利用規約');
    expect(japanese.privacyPolicy, 'プライバシーポリシー');
    expect(arabic.termsOfService, 'شروط الخدمة');
    expect(arabic.privacyPolicy, 'سياسة الخصوصية');
    expect(
      <String>[
        japanese.termsOfService as String,
        japanese.privacyPolicy as String,
        arabic.termsOfService as String,
        arabic.privacyPolicy as String,
      ],
      everyElement(
        allOf(isNotEmpty, isNot(anyOf('Terms of Service', 'Privacy Policy'))),
      ),
    );
  });
}

void _expectTappableSemantics(WidgetTester tester, String label) {
  final semantics = tester.getSemantics(find.text(label)).getSemanticsData();
  expect(semantics.label, contains(label));
  expect(semantics.hasAction(SemanticsAction.tap), isTrue);
}

Map<Object?, Object?> _launchArguments(MethodCall call) {
  expect(call.method, 'launch');
  return call.arguments as Map<Object?, Object?>;
}

String _launchedUrl(MethodCall call) {
  return _launchArguments(call)['url']! as String;
}

void _expectExternalApplication(MethodCall call) {
  final arguments = _launchArguments(call);
  expect(arguments['useWebView'], isFalse);
  expect(arguments['useSafariVC'], isFalse);
}

Future<void> _pumpFinalOnboardingStep(
  WidgetTester tester,
  List<Override> overrides,
) async {
  await tester.pumpWidget(
    createTestApp(
      overrides: overrides,
      child: Builder(
        builder: (context) => MediaQuery(
          data: MediaQuery.of(context).copyWith(disableAnimations: true),
          child: OnboardingScreen(onComplete: () {}),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  await tester.tap(find.text('Continue'));
  await tester.pumpAndSettle();
  // The start-page hero stays visible regardless of platform or tier,
  // so it identifies the last step even when choice cards are absent.
  expect(find.text(AppLocalizationsEn().onboardingHeroStart), findsOneWidget);
}

Future<void> _pumpAboutSection(WidgetTester tester) async {
  await tester.pumpWidget(
    createTestApp(
      overrides: [
        settings.analyticsEnabledProvider.overrideWithBuild(
          (ref, notifier) => false,
        ),
        appVersionProvider.overrideWith((_) async => '1.0.0+1'),
        isDebugBuildProvider.overrideWithValue(false),
      ],
      child: const Scaffold(body: SingleChildScrollView(child: AboutSection())),
    ),
  );
  await tester.pumpAndSettle();
}
